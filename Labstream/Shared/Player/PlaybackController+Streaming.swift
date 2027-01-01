import AVFoundation
#if !os(macOS)
import AVKit
#endif
import Foundation
import os
import PMSKit
#if DEBUG
import CryptoKit
#endif

extension PlaybackController {
    /// `stoppingPreviousTranscode` is true on every in-place RESTART (quality/audio reload,
    /// final-target rebuild) unless failure cleanup already stopped the session: PMS proved
    /// unreliable at reaping the superseded job on its own — a live pile-up of software
    /// transcoders OOM-killed the server pod (8Gi cgroup) during the #25 stall testing.
    /// Explicitly stop the old job first (see `stopPreviousTranscode`).
    /// `keepingSession` is for the first start and the startup-deadline retry, which joins the
    /// job already running. Every other start gets its own session id (#529).
    func beginStreaming(resumeOffsetMsOverride: Int? = nil,
                                stoppingPreviousTranscode: Bool = true,
                                keepingSession: Bool = false,
                                finalTargetRebuildGeneration: Int? = nil) {
        videoTranscodeConsent.generation = nil
        systemPaused = false // As in `reopenRemoteStream`.
        beginItemPreparation()
        playbackTask?.cancel()
        if finalTargetRebuildGeneration == nil { plexSeekHoldGeneration = nil }
        // As in `reopenRemoteStream`: the old timer could end the new stream at once.
        if reconnectInProgress { beginReconnectStatus(afterPlexSeek: finalTargetRebuildGeneration != nil) }
        if let activeFinalTargetRebuildGeneration {
            finalTargetRebuildPolicy.cancelRebuild(generation: activeFinalTargetRebuildGeneration)
            self.activeFinalTargetRebuildGeneration = nil
        }
        playbackGeneration += 1
        let generation = playbackGeneration
        activeFinalTargetRebuildGeneration = finalTargetRebuildGeneration
        restartInFlightGeneration = generation
        lastRestartUptime = ProcessInfo.processInfo.systemUptime
        // #527: every Plex start goes through here, and the start it makes is a new transcode
        // (a restart stops the previous job first). Re-arm the final stop for it, or a stop already
        // sent by surfaceFailure would suppress Close's stop for a transcode a quality/track change
        // started from the error overlay.
        sentTranscodeStop = false
        sentFinalPlexStops = false
        plexLateStart.startReplaced(at: ProcessInfo.processInfo.systemUptime)
        playbackTask = Task { [weak self] in
            guard let self else { return }
            defer { self.endRestartInFlight(generation: generation) }
            await self.startStreaming(resumeOffsetMsOverride: resumeOffsetMsOverride,
                                      stoppingPreviousTranscode: stoppingPreviousTranscode,
                                      keepingSession: keepingSession,
                                      generation: generation)
            if let finalTargetRebuildGeneration {
                self.finalTargetRebuildPolicy.finishRebuild(generation: finalTargetRebuildGeneration)
                if self.activeFinalTargetRebuildGeneration == finalTargetRebuildGeneration {
                    self.activeFinalTargetRebuildGeneration = nil
                }
                if let pendingTarget = self.finalTargetRebuildPolicy.consumePendingTarget(),
                   self.isStreaming,
                   !self.playbackError.isFailed {
                    self.scheduleFinalTargetRebuild(pendingTarget)
                }
            }
        }
    }

    /// Tell PMS to kill this session's current transcoder before a replacement starts. The wait
    /// for the answer is bounded to 2s: over a dead network an unbounded await would stall the
    /// rebuild behind URLSession's 60s timeout. Neither that bound nor a newer restart cancels the
    /// request: PMS applies a stop even after the client hung up, and it only names old ids.
    func stopPreviousTranscode(server: URL, token: String) async {
        let (answered, end) = AsyncStream<Void>.makeStream()
        let stops = unconfirmedPlexStops.union([sessionID]).map { id in
            if let running = plexStopsInFlight[id] { return running }
            let stop = sendPlexStop(of: id, server: server, token: token, within: Self.plexStopTimeout)
            plexStopsInFlight[id] = stop
            return stop
        }
        let timeout = stopPreviousTranscodeTimeout
        Task {
            for stop in stops { await stop.value }
            end.finish()
        }
        let timer = Task { try? await Task.sleep(for: timeout); end.finish() }
        for await _ in answered {}  // Also ends when this restart is cancelled.
        timer.cancel()
    }

    /// How long a restart's unanswered stop may hold one of the client's few connections to the server.
    /// `unconfirmedPlexStops` keeps the session for the next stop.
    static let plexStopTimeout: TimeInterval = 10

    /// Send one stop. `id` stays in `unconfirmedPlexStops` until Plex confirms it.
    func sendPlexStop(of id: String, server: URL, token: String,
                      within timeout: TimeInterval?) -> Task<Void, Never> {
        let req = TranscodeRequest.stop(server: server, token: token, identity: identity, sessionID: id)
        let client = self.client
        unconfirmedPlexStops.insert(id)
        return Task { [weak self] in
            let send: @MainActor () async -> Bool = {
                do { try await client.send(req) } catch PlexError.http(404) {} catch { return false }
                return true
            }
            let confirmed = if let timeout { await Self.firstResult(within: timeout, send) } else { await send() }
            self?.plexStopsInFlight[id] = nil
            if confirmed { self?.unconfirmedPlexStops.remove(id) }
        }
    }

    /// Stop `sessions` again on `plexLateStart`'s schedule (#525).
    func repeatPlexStops(of sessions: Set<String>, server: URL, token: String) -> Task<Void, Never> {
        let requests = sessions.map {
            TranscodeRequest.stop(server: server, token: token, identity: identity, sessionID: $0)
        }
        let client = self.client, delays = plexLateStart.resendDelays, timeout = Self.plexStopTimeout
        recordPlaybackDiagnostic("playback.stop_resends_scheduled", fields: [
            "count": .int(delays.count), "sessions": .int(requests.count),
        ])
        return Task.detached {
            // Bounded, so an unreachable server cannot hold the task for long.
            let bounded = client.withTimeoutBound(timeout)
            defer { bounded.finishAndInvalidate() }
            await PlexLateStartPolicy.resend(after: delays) {
                await withTaskGroup(of: Void.self) { group in
                    for request in requests { group.addTask { _ = try? await bounded.send(request) } }
                }
            }
        }
    }

    static func newPlexSessionID() -> String { "visionplay-" + UUID().uuidString }

    /// Give the transcode about to start its own session id (#529).
    func renewPlexSession() {
        sessionID = Self.newPlexSessionID()
    }

    /// The app's own `start.m3u8` request ended, and AVPlayer or another request for the same session
    /// follows. Without an answer the first one may still reach Plex, whatever the next one gets (#827).
    func plexStartEnded(answered: Bool) {
        if answered {
            plexLateStart.startAnswered()
        } else {
            plexLateStart.startReplaced(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    // MARK: - Streaming path

    /// Build (or rebuild) the streaming player item. `resumeOffsetMsOverride` lets a
    /// bitrate reload resume at the live playhead instead of the item's saved viewOffset.
    func startStreaming(resumeOffsetMsOverride: Int? = nil,
                                stoppingPreviousTranscode: Bool = true,
                                keepingSession: Bool = false,
                                generation: Int) async {
        guard let server, let token else { return }
        guard !Task.isCancelled, generation == playbackGeneration else { return }
        if stoppingPreviousTranscode {
            // #27: kill the old transcoder before requesting a new start.m3u8, so superseded jobs
            // can't pile up and OOM the server. Persisted so a restart storm is diagnosable from
            // the log after the fact.
            playbackLog.notice("transcode: stopping previous job before in-place restart")
            recordTranscodeDiagnostic("transcode.stop_previous", fields: [
                "reason": .label("in_place_restart"),
            ])
            await stopPreviousTranscode(server: server, token: token)
            guard !Task.isCancelled, generation == playbackGeneration else { return }
            // GH #196: detach the now-dead item immediately. A zombie item whose session was
            // just stopped keeps 404-retrying its segments — and, observed live on a seek
            // rebuild, its pending media request (at the OLD playhead) landed on the RESTARTED
            // session (then under the same id) and yanked the fresh transcoder to that offset, so
            // the new session's first segments never appeared and the rebuild died on startup
            // deadlines. Once the transcode is stopped the old item can only ever 404; cut its
            // network now.
            if player.currentItem != nil {
                captionAppearance.stopPreview()
                removeObservers()
                player.replaceCurrentItem(with: nil)
            }
        }
        let metadataKey = item.key ?? "/library/metadata/\(item.ratingKey)"

        // "Original (Direct Stream)" (the no-cap sentinel) maps to a very high ceiling so PMS still
        // emits a playable HLS rendition rather than rejecting an absent cap — the same
        // ceiling "Maximum (Transcode)" uses, and the transcode fallback when an Original
        // pick can't be copied.
        let requestedCap = maxVideoBitrateKbps <= 0 ? StreamingQuality.maxTranscodedKbps : maxVideoBitrateKbps

        // Resume position. Tell PMS to PRIME the transcode here (seconds) so it emits
        // `#EXT-X-START:TIME-OFFSET` and the first segment at the playhead is produced
        // immediately. Without this PMS transcodes from 0 and a deep client seek stalls
        // waiting on a segment the transcoder hasn't reached yet.
        let resumeMs = resumeOffsetMsOverride ?? item.viewOffset

        // A copy session needs it too (#678): PMS takes 2 to 3 seconds to move a running job to
        // the playhead. AVPlayer was once seen decoding a single frame at `#EXT-X-START` and then
        // abandoning the sole variant (-12880, #196). `load` now seeks the item before it is
        // attached, and the startup-deadline retry starts at 0 as before.
        let isCopy = maxVideoBitrateKbps <= 0 && !videoTranscodeApprovedForCurrentItem
        let offsetSeconds: Int? = if isCopy && !startsPlexCopyAtResumeOffset {
            nil
        } else if let resumeMs, resumeMs > 0 {
            resumeMs / 1000
        } else {
            nil
        }
        let burnSubtitleStreamID = selectedBurnSubtitleStreamIDForCurrentPreferences()

        // #118: PMS ignores the `subtitles=burn`/`subtitleStreamID` query params on the
        // transcode URL for image-based (PGS/VOBSUB) subtitles — it only burns a subtitle that
        // is *selected on the part*. So when we intend to burn, PUT the selection onto the part
        // first (same mechanic as `selectAudioStream`), then build the transcode below.
        //
        // Off is the same mechanic in reverse. Plex part-level selection is ACCOUNT-STICKY and
        // shared with every other Plex client, and `subtitles=auto` burns a part-selected text
        // subtitle into the video (proven live by LiveSubtitleOffProbeTests: a selected
        // forced/default SRT flipped the copy-lane decision to `video=transcode`, with the app's
        // picker showing "Off" the whole time). So when the effective preference is "no
        // subtitles", PUT `subtitleStreamID=0` to deselect — otherwise a selection left behind
        // by another client (or our own burn path) keeps burning subtitles into every session.
        // When subtitles ARE wanted (auto-select modes) we leave the part selection alone so
        // `subtitles=auto` can serve/burn the chosen stream.
        if let part = sourcePartForCurrentMedia() {
            let subtitlePut: (streamID: Int, successLog: String, failurePrefix: String)? =
                if let subtitleSelectionOverride {
                    (subtitleSelectionOverride.plexWireValue,
                     "LabstreamSubtitles: applied Plex metadata streamID=\(subtitleSelectionOverride.plexWireValue) before transcode build",
                     "LabstreamSubtitles: Plex metadata selection PUT failed")
                } else if let burnSubtitleStreamID {
                    (burnSubtitleStreamID,
                     "PlaybackController: #118 selected burn subtitle stream \(burnSubtitleStreamID) on part \(part.id) before transcode build",
                     "PlaybackController: subtitle burn selection PUT failed")
                } else if subtitlesOffForNewStream() {
                    (BackendSubtitleSelection.off.plexWireValue,
                     "PlaybackController: deselected part \(part.id) subtitle stream (subtitles off) before transcode build",
                     "PlaybackController: subtitle off deselection PUT failed")
                } else {
                    nil
                }
            // A restart of this player does not repeat a choice the server already accepted.
            if let subtitlePut, acceptedPlexSubtitle != .init(partID: part.id, streamID: subtitlePut.streamID) {
                acceptedPlexSubtitle = nil
                do {
                    try await client.send(StreamSelectionRequest.selectSubtitleStream(
                        server: server,
                        token: token,
                        identity: identity,
                        partID: part.id,
                        subtitleStreamID: subtitlePut.streamID))
                    guard !Task.isCancelled, generation == playbackGeneration else { return }
                    acceptedPlexSubtitle = .init(partID: part.id, streamID: subtitlePut.streamID)
                    NSLog("%@", subtitlePut.successLog)
                } catch {
                    guard !Task.isCancelled, generation == playbackGeneration else { return }
                    // Non-fatal: fall through and still request the transcode.
                    NSLog("%@: %@", subtitlePut.failurePrefix, Self.safeErrorSummary(error))
                }
            }
        }

        // Apply the "Preferred Audio" language at launch — the Plex twin of the Jellyfin/Emby
        // initial `AudioStreamIndex` (MediaBrowserPlaybackPreferencePolicy.initialSelection).
        // PMS muxes only the part-selected track into the transcode, so the preference must be
        // PUT on the part before the build (same account-sticky mechanic as the subtitle PUTs
        // above and the manual Audio-tab switch). Skipped when the user already switched audio
        // this session (`audioStreamIDOverride`) or the preferred track is already selected —
        // no redundant account-wide writes.
        if audioStreamIDOverride == nil,
           let part = sourcePartForCurrentMedia(),
           let preferredAudioID = MediaBrowserPlaybackPreferencePolicy.preferredAudioStreamIndex(for: item,
                                                                                                 mediaIndex: mediaIndex, defaults: trackPreferenceDefaults),
           part.audioStreams.first(where: { $0.selected == true })?.id != preferredAudioID {
            do {
                try await client.send(StreamSelectionRequest.selectAudioStream(server: server,
                                                                               token: token,
                                                                               identity: identity,
                                                                               partID: part.id,
                                                                               audioStreamID: preferredAudioID))
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                audioStreamIDOverride = preferredAudioID
                NSLog("PlaybackController: selected preferred-language audio stream %d on part %d before transcode build",
                      preferredAudioID, part.id)
            } catch {
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                // Non-fatal: the stream still starts on the server-default track (the
                // pre-fix behavior).
                NSLog("PlaybackController: preferred audio selection PUT failed: %@", Self.safeErrorSummary(error))
            }
        }

        // GH #196 DV P5 guard: a fallback-less DV stream must not travel a copy lane
        // (unguarded live result on Plex: decoder-not-found, no picture at all).
        if case .forceToneMapTranscode(let reason) = DolbyVisionGuard.verdict(for: item,
                                                                              mediaIndex: mediaIndex) {
            dvGuardReason = reason
            NSLog("PlaybackController: DV P5 guard forcing tone-map transcode (%@)", reason)
        } else {
            dvGuardReason = nil
        }
        diagnostics.dvSignallingActive = false

        let productionMustForceVideoTranscode = PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: maxVideoBitrateKbps,
            directPlayProductionFallback: videoTranscodeApprovedForCurrentItem,
            dolbyVisionGuardActive: dvGuardReason != nil)
        if !keepingSession { renewPlexSession() }
        let directPlayTranscode = TranscodeRequest(server: server,
                                                   token: token,
                                                   identity: identity,
                                                   metadataKey: metadataKey,
                                                   maxVideoBitrateKbps: requestedCap,
                                                   sessionID: sessionID,
                                                   playbackSessionID: playbackSessionID,
                                                   mediaIndex: mediaIndex,
                                                   partIndex: 0,
                                                   burnSubtitleStreamID: burnSubtitleStreamID,
                                                   startOffsetSeconds: offsetSeconds,
                                                   forceTranscode: dvGuardReason != nil,
                                                   advertiseDolbyVision: DolbyVisionGuard.shouldAdvertiseDolbyVision(for: item,
                                                                                                                     mediaIndex: mediaIndex),
                                                   prefersTransportStream: maxVideoBitrateKbps <= 0
                                                       && item.media?[safe: mediaIndex]?.videoCodec?.lowercased() == "h264")
        // Video encoding is forced only for explicit quality intent, an approved fallback,
        // or the DV safety guard (which itself requires consent under Original).
        let transcode = directPlayTranscode.withForceTranscode(productionMustForceVideoTranscode)
        if AppDiagnostics.isEnabled {
            var requestFields: [String: DiagnosticFieldValue] = [
                "requested_cap_kbps": .int(requestedCap),
                "selected_quality": .label(StreamingQuality.label(kbps: maxVideoBitrateKbps)),
                "resume": .millisecondsBucket(resumeMs),
                "start_offset": .secondsBucket(offsetSeconds.map(Double.init)),
                "part_index": .int(0),
                "profile": .label("visionos-hls"),
                "stop_previous": .bool(stoppingPreviousTranscode),
                "subtitle_auto_select": .label(UserDefaults.standard.string(forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode) ?? SubtitleAutoSelectMode.manual.rawValue),
                "subtitle_burn_mode": .label(UserDefaults.standard.string(forKey: PlaybackPreferences.Keys.subtitleBurnMode) ?? SubtitleBurnMode.automatic.rawValue),
                "burning_subtitles": .bool(burnSubtitleStreamID != nil),
                "dv_guard": .bool(dvGuardReason != nil),
                "production_force_video_transcode": .bool(productionMustForceVideoTranscode),
            ]
            requestFields.merge(sourceDiagnosticFields()) { _, new in new }
            recordPlaybackDiagnostic("playback.start_streaming", fields: requestFields)
            recordTranscodeDiagnostic("transcode.request", fields: requestFields)
        }

        var decision: DecisionResponse?
        var streamURL = transcode.startM3U8URL()
        // Original means video copy, not a literal directPlay=1 HLS request. PMS can
        // remux the container and convert audio without re-encoding the video.
        directPlayFallbackArmed = false
        let copyFailed = suppressDirectPlayProbe
        suppressDirectPlayProbe = false
        if maxVideoBitrateKbps <= 0 && !videoTranscodeApprovedForCurrentItem &&
            (copyFailed || dvGuardReason != nil || burnSubtitleStreamID != nil) {
            await requestVideoTranscodeConsent(resumeMs: resumeMs, generation: generation)
            return
        }

        if decision == nil {
            do {
                let response = try await client.send(transcode.decisionRequest(), as: DecisionResponse.self)
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                decision = response
                recordTranscodeDiagnostic("transcode.decision", fields: decisionDiagnosticFields(response))
                if case .unsupported(let code) = response.decision, code >= 0 {
                    recordTranscodeDiagnostic("transcode.unsupported", fields: decisionDiagnosticFields(response))
                    let failure = PlaybackFailure(code: .backendUnsupported, backendDecision: code)
                    if undoFailedUpshift(failure) { return }
                    surfaceFailure(failure)
                    return
                }
            } catch {
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                let failure = PlaybackFailure.classify(error)
                if failure.code != .unknown {
                    if undoFailedUpshift(failure) { return }
                    surfaceFailure(failure)
                    return
                }
                recordTranscodeDiagnostic("transcode.decision_failed", fields: [
                    "error": .error(error),
                    "fallback": .label("attempt_start_m3u8"),
                ])
                NSLog("PlaybackController: decision call failed (%@); attempting start.m3u8 anyway", Self.safeErrorSummary(error))
            }
        }

        if VideoTranscodeConsentPolicy.requiresConsent(
            selectedQualityKbps: maxVideoBitrateKbps,
            approvedForCurrentItem: videoTranscodeApprovedForCurrentItem,
            videoDecision: decision?.videoDecision,
            forcesVideoEncoding: productionMustForceVideoTranscode) {
            await requestVideoTranscodeConsent(resumeMs: resumeMs, generation: generation)
            return
        }
        var copyMaster: String?
        if maxVideoBitrateKbps <= 0 && !videoTranscodeApprovedForCurrentItem {
            plexLateStart.startSent(session: sessionID)
            do {
                let data = try await client.send(PlexRequest(url: streamURL, method: "GET",
                    headers: PlexHeaders.media(identity: identity, token: token)))
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                plexLateStart.startAnswered()
                copyMaster = String(data: data, encoding: .utf8)
                directPlayFallbackArmed = true
            } catch {
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                if case PlexError.http = error { plexLateStart.startAnswered() }
                await requestVideoTranscodeConsent(resumeMs: resumeMs, generation: generation)
                return
            }
        }

        diagnostics.applyStatic(item: item,
                                mediaIndex: mediaIndex,
                                decision: decision,
                                server: server,
                                targetBitrateKbps: maxVideoBitrateKbps,
                                subtitleBurnRequested: burnSubtitleStreamID != nil,
                                dolbyVisionGuardActive: dvGuardReason != nil,
                                decisionUnavailableMeansTranscode: true)
        lastPlexDecision = decision
        if AppDiagnostics.isEnabled {
            var selectedFields: [String: DiagnosticFieldValue] = [
                "stream_url_shape": .urlShape(streamURL),
                "direct_play_fallback_armed": .bool(directPlayFallbackArmed),
                "decision_present": .bool(decision != nil),
            ]
            if let decision {
                selectedFields.merge(decisionDiagnosticFields(decision)) { _, new in new }
            }
            selectedFields.merge(playbackExplanationDiagnosticFields()) { _, new in new }
            recordPlaybackDiagnostic("playback.stream_selected", fields: selectedFields)
        }

        // GH #196 copy-lane startup hardening: on Original (Direct Stream) the PMS session emits
        // 10s / tens-of-MB fMP4 segments in a single-variant playlist, and on a cold session
        // the transcoder only starts once the child playlist is fetched — so AVPlayer's hard
        // startup deadlines (-12889/-16830) can fire before the first segment exists, and with
        // one variant the miss is terminal (-12880). Warm the session ourselves: fetch the
        // playlists (starting the transcoder) and wait until PMS actually serves the init
        // header + first segment byte before attaching AVPlayer. Soft-fail: on timeout we
        // attach anyway and the error-log auto-retry below is the backstop.
        if maxVideoBitrateKbps <= 0 {
            // With no master from above (an approved conversion), the prewarm requests start.m3u8.
            if copyMaster == nil { plexLateStart.startSent(session: sessionID) }
            let startAnswered = OSAllocatedUnfairLock(initialState: false)
            let prewarm = await HLSSessionPrewarmer.prewarm(
                startURL: streamURL,
                headers: PlexHeaders.media(identity: identity, token: token),
                master: copyMaster, targetMs: offsetSeconds.map { $0 * 1000 }, together: true,
                observe: { if $0.phase == .master, $0.httpStatus != nil { startAnswered.withLock { $0 = true } } })
            guard !Task.isCancelled, generation == playbackGeneration else { return }
            if copyMaster == nil { plexStartEnded(answered: startAnswered.withLock { $0 }) }
            recordTranscodeDiagnostic("transcode.prewarm", fields: [
                "outcome": .label(prewarm.outcome.rawValue),
                "elapsed_ms": .int(Int(prewarm.elapsedSeconds * 1000)),
                "polls": .int(prewarm.polls),
            ])
            NSLog("PlaybackController: copy-lane prewarm %@ after %.1fs (%d polls) (#196)",
                  prewarm.outcome.rawValue, prewarm.elapsedSeconds, prewarm.polls)
        }

        #if DEBUG
        if let copyMaster {
            await DebugPlexHDREvidence.capture(master: copyMaster, baseURL: streamURL,
                headers: PlexHeaders.media(identity: identity, token: token))
            guard !Task.isCancelled, generation == playbackGeneration else { return }
        }
        #endif
        let copyMasterURL = streamURL
        diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)
        var hdrMaster = copyMaster
        // A limited or converted HDR film needs the same choice (#680). An item from a play queue can
        // lack its stream details, so treat that as possible HDR. If this request fails, AVPlayer
        // opens the master and reports the error itself.
        let sourceVideo = item.media?[safe: mediaIndex]?.part.first?.videoStreams.first
        let mayConvertHDR = copyMaster == nil
            && (sourceVideo == nil || (sourceVideo?.hdrMetadata?.format ?? .sdr) != .sdr)
        if mayConvertHDR {
            plexLateStart.startSent(session: sessionID)
            do {
                let data = try await client.send(PlexRequest(url: streamURL, method: "GET",
                    headers: PlexHeaders.media(identity: identity, token: token)))
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                plexLateStart.startAnswered()
                hdrMaster = String(data: data, encoding: .utf8)
            } catch {
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                switch error {
                case PlexError.http, PlexError.unauthorized: plexStartEnded(answered: true)
                default: plexStartEnded(answered: false)
                }
            }
        }
        if let hdrMaster,
           let child = PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: hdrMaster,
               baseURL: streamURL, hdrDisplayEligible: diagnostics.playerDisplayHDREligible,
               undeclaredHDRPossible: mayConvertHDR) {
            streamURL = child
            recordTranscodeDiagnostic("transcode.media_playlist_selected", fields: [
                "reason": .label(hdrMaster.contains("VIDEO-RANGE=")
                    ? "single_hdr_variant_sdr_display" : "hdr_source_undeclared_range"),
                "stream_url_shape": .urlShape(child),
            ])
        }

        // Plex Universal HLS can rely on the X-Plex identity headers in addition to the
        // token-bearing query string. In particular the Generic profile path that lets PMS
        // remux/copy 10-bit HEVC at Original (Direct Stream) has been observed to 400 on the
        // same URL when fetched without the standard X-Plex headers. Thread the headers into
        // AVFoundation so the media-plane request matches our successful control preflight.
        let assetOptions: [String: Any] = [
            "AVURLAssetHTTPHeaderFieldsKey": PlexHeaders.media(identity: identity, token: token),
        ]

        #if DEBUG && os(macOS)
        // #316 candidate acceptance only: not a user preference or shipping default.
        // Validate both authoritative selected-source metadata and delivered initialization.
        if ProcessInfo.processInfo.arguments.contains("--vp-probe-p7-hdr10-candidate"),
           ProcessInfo.processInfo.arguments.contains("--vp-probe-allow-live"),
           maxVideoBitrateKbps <= 0,
           decision?.videoDecision?.lowercased() == "copy",
           let media = item.media, media.indices.contains(mediaIndex),
           media[mediaIndex].part.count == 1,
           let dv = media[mediaIndex].part.first?.videoStreams.first?.hdrMetadata?.dolbyVision,
           dv.profile == 7, dv.level == 6, dv.blCompatibilityID == 6,
           dv.blPresent == true, dv.elPresent == true, dv.rpuPresent == true,
           let copyMaster,
           let child = PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: copyMaster,
               baseURL: copyMasterURL, hdrDisplayEligible: false) {
            let proxy = MediaSessionProxy(p7HDR10Fallback: true,
                extraUpstreamHeaders: PlexHeaders.media(identity: identity, token: token))
            do {
                guard let localURL = try await installRemoteHLSProxy(proxy, forStream: child, generation: generation) else {
                    return
                }
                streamURL = localURL
                recordPlaybackDiagnostic("playback.p7_hdr10_candidate_open", fields: [
                    "output_intent": .label("hdr10_base_not_dolby_vision"),
                ])
            } catch {
                recordPlaybackDiagnostic("playback.p7_hdr10_candidate_failed", fields: ["error": .error(error)])
            }
        }
        #endif

        // GH #196 spike (b): with the experimental DV-signalling setting on and a DV P8
        // source, route the Plex HLS session through the loopback proxy so the master
        // playlist gains SUPPLEMENTAL-CODECS/VIDEO-RANGE. Failure falls back to the direct
        // URL — this lane must never be worse than today.
        // It has nothing to add to once a media playlist was chosen.
        if streamURL == copyMasterURL,
           let injection = DolbyVisionGuard.playlistInjection(for: item, mediaIndex: mediaIndex) {
            let proxy = MediaSessionProxy(dolbyVisionInjection: injection,
                                          extraUpstreamHeaders: PlexHeaders.media(identity: identity,
                                                                                  token: token))
            do {
                guard let localURL = try await installRemoteHLSProxy(proxy, forStream: streamURL, generation: generation) else {
                    return
                }
                streamURL = localURL
                diagnostics.dvSignallingActive = true
                recordPlaybackDiagnostic("playback.dv_injection_proxy_open", fields: [
                    "supplemental_codecs": .label(injection.supplementalCodecs),
                    "video_range": .label(injection.videoRange),
                ])
                NSLog("PlaybackController: DV signalling injection active (%@ / %@) (#196)",
                      injection.supplementalCodecs, injection.videoRange)
            } catch {
                recordPlaybackDiagnostic("playback.dv_injection_proxy_failed", fields: [
                    "error": .error(error),
                ])
                NSLog("PlaybackController: DV injection proxy failed, using direct URL (%@)",
                      Self.safeErrorSummary(error))
            }
        }

        let asset = AVURLAsset(url: streamURL, options: assetOptions)
        let playerItem = AVPlayerItem(asset: asset)
        guard !Task.isCancelled, generation == playbackGeneration else { return }
        plexLateStart.startSent(session: sessionID) // AVPlayer requests start.m3u8 itself.
        load(playerItem, resumeOffsetMs: resumeMs)
    }

    // MARK: - Local-file path

    func loadLocalFile(_ url: URL) {
        // Seed static facts for the Stats overlay; offline playback is always a local
        // direct file (no transcode decision, no remote host).
        diagnostics.applyStatic(item: item,
                                decision: nil,
                                server: nil,
                                targetBitrateKbps: 0)
        diagnostics.connectionHost = PlaybackConnectionRoute.downloadedHost
        if AppDiagnostics.isEnabled {
            var fields: [String: DiagnosticFieldValue] = [
                "path_mode": .label("local_file"),
                "stream_url_shape": .urlShape(url),
            ]
            fields.merge(sourceDiagnosticFields()) { _, new in new }
            recordPlaybackDiagnostic("playback.start_path", fields: fields)
        }

        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        // Offline content resumes from the same `viewOffset` if present.
        load(playerItem, resumeOffsetMs: item.viewOffset)
    }

    func loadRemoteStream(_ url: URL, headers: [String: String], resumeOffsetMs: Int? = nil) {
        // Seed static facts for the Stats overlay. The stream has already been resolved by the
        // backend, so there is no Plex decision/proxy state to report here.
        diagnostics.applyStatic(item: item,
                                mediaIndex: mediaIndex,
                                decision: nil,
                                server: url,
                                targetBitrateKbps: maxVideoBitrateKbps)
        if let remoteSourceMetadata, let remotePlayMethod {
            diagnostics.applyMediaBrowserSource(remoteSourceMetadata,
                                                playMethod: remotePlayMethod,
                                                transcodeReasons: remoteTranscodeReasons,
                                                dolbyVisionGuardActive: dvGuardReason != nil)
        }
        if mediaBrowserVideoCopyEnforced {
            diagnostics.isTranscoding = false
            diagnostics.modeText = "Direct Stream"
            diagnostics.decisionText = "video copy · audio copy/conversion"
            diagnostics.playbackExplanation = .mediaBrowser(playMethod: .directStream,
                transcodeReasons: remoteTranscodeReasons, maxVideoBitrateKbps: maxVideoBitrateKbps,
                dolbyVisionGuardActive: false)
        }
        diagnostics.usesLocalMediaProxy = Self.isLoopback(url)
        if diagnostics.usesLocalMediaProxy,
           let upstream = remoteStreamURL,
           !Self.isLoopback(upstream),
           let host = upstream.host {
            diagnostics.connectionHost = upstream.port.map { "\(host):\($0)" } ?? host
        } else {
            diagnostics.connectionHost = url.host ?? "Remote stream"
        }
        if AppDiagnostics.isEnabled {
            var fields: [String: DiagnosticFieldValue] = [
                "path_mode": .label("remote_stream"),
                "stream_url_shape": .urlShape(url),
                "play_method": .label(remotePlayMethod?.rawValue),
                "headers_present": .bool(!headers.isEmpty),
            ]
            fields.merge(sourceDiagnosticFields()) { _, new in new }
            fields.merge(mediaBrowserSourceDiagnosticFields(remoteSourceMetadata)) { _, new in new }
            fields.merge(playbackExplanationDiagnosticFields()) { _, new in new }
            recordPlaybackDiagnostic("playback.start_path", fields: fields)
        }

        var options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        if startsItemAtResumeOffset { options[AVURLAssetHTTPUserAgentKey] = streamUserAgent }
        let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)
        let playerItem = AVPlayerItem(asset: asset)
        startConversionAtResumePoint(url, headers: headers, resumeOffsetMs: resumeOffsetMs ?? item.viewOffset)
        load(playerItem, resumeOffsetMs: resumeOffsetMs ?? item.viewOffset)
    }

    func beginRemoteStream(_ url: URL,
                                   headers: [String: String],
                                   resumeOffsetMs: Int?,
                                   playMethod: MediaBrowserPlayMethod?) {
        beginItemPreparation()
        let generation = playbackGeneration
        playbackTask?.cancel()
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let playableURL = await self.playableRemoteStreamURL(url,
                                                                       headers: headers,
                                                                       resumeOffsetMs: resumeOffsetMs,
                                                                       playMethod: playMethod,
                                                                       generation: generation),
                  RemoteStreamLifecyclePolicy.acceptsReopenResult(
                      capturedGeneration: generation,
                      currentGeneration: self.playbackGeneration,
                      isCancelled: Task.isCancelled) else {
                return
            }
            self.loadRemoteStream(playableURL, headers: headers, resumeOffsetMs: resumeOffsetMs)
        }
    }

    /// Jellyfin keeps one conversion per user agent, so AVPlayer has to send the same one as
    /// `startConversionAtResumePoint`. Otherwise the server converts the segment twice.
    var streamUserAgent: String { "\(identity.product)/\(identity.version)" }

    /// AVPlayer asks for the stream's header and the segment at the resume point together. When the
    /// header arrives first, Jellyfin starts converting at zero and has to start again at the
    /// target (#380). This asks for the target segment while AVPlayer is still setting up, so that
    /// request arrives first and the header joins the same conversion. Playback never waits for it,
    /// and if it fails the player still starts at the resume point. Whatever detaches the player
    /// cancels it, so it cannot restart a conversion on a stopped session.
    func startConversionAtResumePoint(_ url: URL, headers: [String: String], resumeOffsetMs: Int?) {
        cancelTargetConversion()
        guard startsItemAtResumeOffset, let resumeOffsetMs, resumeOffsetMs > 0 else { return }
        let headers = headers.merging(["User-Agent": streamUserAgent]) { _, new in new }
        let durationMs = item.duration
        targetConversionTask = Task.detached {
            guard let segment = await HLSSessionPrewarmer.jellyfinTargetSegmentURL(
                playlistURL: url, targetMs: resumeOffsetMs, durationMs: durationMs, headers: headers, budgetSeconds: 8),
                !Task.isCancelled else { return }
            await HLSSessionPrewarmer.requestSegment(segment, headers: headers)
        }
    }

    func cancelTargetConversion() {
        targetConversionTask?.cancel()
        targetConversionTask = nil
    }

    func playableRemoteStreamURL(_ url: URL,
                                         headers: [String: String],
                                         resumeOffsetMs: Int?,
                                         playMethod: MediaBrowserPlayMethod?,
                                         generation: Int,
                                         sourceMetadata: MediaBrowserPlaybackSourceMetadata? = nil,
                                         transcodeReasons: [String]? = nil) async -> URL? {
        guard let prepared = await prepareRemoteStreamURL(
            url, headers: headers, resumeOffsetMs: resumeOffsetMs, playMethod: playMethod,
            generation: generation, sourceMetadata: sourceMetadata, transcodeReasons: transcodeReasons),
            !Task.isCancelled, generation == playbackGeneration else { return nil }
        #if DEBUG
        // Capture only after copy-child selection and all delivery rewrites. A negotiated
        // master before those steps is not evidence of the resource given to AVPlayer.
        if let backend = mediaBrowserSession?.backend {
            await DebugMediaBrowserHDREvidence.capture(url: prepared, headers: headers,
                                                      backend: backend.rawValue, generation: generation)
            guard !Task.isCancelled, generation == playbackGeneration else { return nil }
        }
        #endif
        return prepared
    }

    func prepareRemoteStreamURL(_ url: URL,
                                         headers: [String: String],
                                         resumeOffsetMs: Int?,
                                         playMethod: MediaBrowserPlayMethod?,
                                         generation: Int,
                                         sourceMetadata: MediaBrowserPlaybackSourceMetadata? = nil,
                                         transcodeReasons: [String]? = nil) async -> URL? {
        guard !Task.isCancelled, generation == playbackGeneration else { return nil }
        usesEmbyHEVCSDRNativeTimeline = false
        var url = url
        #if DEBUG
        // Explicit diagnostic transport comparison against the same server via a caller-owned
        // loopback port-forward. Never accepts arbitrary remote hosts or persists credentials.
        let args = ProcessInfo.processInfo.arguments
        if mediaBrowserSession?.backend == .emby,
           let index = args.firstIndex(of: "--vp-probe-emby-loopback-port"),
           args.indices.contains(index + 1), let port = Int(args[index + 1]),
           (1024...65535).contains(port),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = port
            if let loopbackURL = components.url { url = loopbackURL }
            playbackLog.notice("remote.emby_loopback_comparison active=true")
        }
        if mediaBrowserSession?.backend == .emby, playMethod == .directPlay,
           args.contains("--vp-probe-byte-ranges") {
            for offset in [0, 1_048_576, 1_073_741_824, 12_884_901_888] {
                var request = URLRequest(url: url)
                request.timeoutInterval = 5
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                request.setValue("bytes=\(offset)-\(offset + 65_535)", forHTTPHeaderField: "Range")
                if let (data, response) = try? await URLSession.shared.data(for: request) {
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    playbackLog.notice("remote.range_probe offset=\(offset, privacy: .public) bytes=\(data.count, privacy: .public) status=\(status, privacy: .public) sha256=\(digest, privacy: .public)")
                }
            }
            guard !Task.isCancelled, generation == playbackGeneration else { return nil }
        }
        #endif
        mediaBrowserVideoCopyEnforced = false
        playbackLog.notice("remote.prepare method=\(playMethod?.rawValue ?? "unknown", privacy: .public) original=\(self.maxVideoBitrateKbps <= 0, privacy: .public)")
        if let backend = mediaBrowserSession?.backend,
           backend == .jellyfin || backend == .emby, maxVideoBitrateKbps <= 0,
           !videoTranscodeApprovedForCurrentItem {
            if playMethod == .directPlay { return url }
            let metadata = sourceMetadata ?? remoteSourceMetadata
            let reasons = transcodeReasons ?? remoteTranscodeReasons
            // Emby's AC-3 copy fMP4 path stalled in the signed Mac app on deep resume.
            // Convert only that audio track; the video remains explicitly copy-only.
            let forceAAC = backend == .emby && (metadata?.audioCodec?.lowercased() == "ac3" || preferEmbyVideoCopyHLS)
            // H.264 static recovery uses self-contained TS segments: Emby's dynamic
            // fMP4 remux can replace a shared init while adjacent fragments reset timestamps.
            let useMPEGTS = backend == .emby && EmbyVideoCopyPolicy.usesTransportStreamRecovery(
                videoCodec: metadata?.videoCodec, prefersStaticRecovery: preferEmbyVideoCopyHLS)
            let subtitle = effectiveRemoteSubtitleStreamIndex()
            let selectedStream = sourcePartForCurrentMedia()?.streams?.first { $0.id == subtitle }
            let needsBurn = subtitle.map { $0 >= 0 } == true &&
                (backend == .emby || Self.isImageSubtitleCodec(selectedStream?.codec))
            guard JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: metadata?.videoCodec,
                    transcodeReasons: reasons, requiresVideoTransform: dvGuardReason != nil || needsBurn),
                  let copyMaster = backend == .emby ? EmbyVideoCopyPolicy.copyURL(url, forceAAC: forceAAC, useMPEGTS: useMPEGTS) : JellyfinVideoCopyPolicy.copyURL(url) else {
                await requestVideoTranscodeConsent(resumeMs: resumeOffsetMs, generation: generation)
                return nil
            }
            do {
                let deliveryMaster = useMPEGTS
                    ? (EmbyVideoCopyPolicy.fullTimelineURL(copyMaster) ?? copyMaster) : copyMaster
                var request = URLRequest(url: deliveryMaster)
                request.timeoutInterval = 15
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                let (data, response) = try await ServerSession.shared.serverData(for: request)
                guard !Task.isCancelled, generation == playbackGeneration else { return nil }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      response.url?.host == copyMaster.host, data.count < 2_000_000,
                      let master = String(data: data, encoding: .utf8),
                      let child = backend == .emby
                        ? EmbyVideoCopyPolicy.copyChild(in: master, baseURL: deliveryMaster, forceAAC: forceAAC, useMPEGTS: useMPEGTS)
                        : JellyfinVideoCopyPolicy.copyChild(in: master, baseURL: copyMaster) else {
                    await requestVideoTranscodeConsent(resumeMs: resumeOffsetMs, generation: generation)
                    return nil
                }
                playbackLog.notice("remote.copy_child_verified backend=\(backend.rawValue, privacy: .public)")
                mediaBrowserVideoCopyEnforced = true
                // This VOD child spans the full timeline. Seek AVPlayer on readiness;
                // StartTimeTicks is illegal on Jellyfin segment requests.
                if backend == .jellyfin { return child }
                // The prewarmer expects a master, not this already-validated media child.
                // Static-file recovery instead keeps the VOD timeline and seeks natively.
                if useMPEGTS { return EmbyVideoCopyPolicy.fullTimelineURL(child) }
                url = child
            } catch {
                await requestVideoTranscodeConsent(resumeMs: resumeOffsetMs, generation: generation)
                return nil
            }
        }
        // Jellyfin VOD manifests span the full timeline for both copy and encode.
        // Client-seek on readiness; never prime segment URLs with StartTimeTicks.
        if mediaBrowserSession?.backend == .jellyfin { return url }
        // #305: a cold AV1 encoder needed longer than CoreMedia's three-second
        // media deadline. Client disconnects made Emby stop and restart the encoder
        // before it could emit its first segment. Warm the same session, not a new
        // retry, and leave direct/copy, other codecs, and positive-offset handling alone.
        if mediaBrowserSession?.backend == .emby,
           EmbyStartupPrewarmPolicy.shouldPrewarm(isTranscode: playMethod == .transcode,
                videoCodec: (sourceMetadata ?? remoteSourceMetadata)?.videoCodec,
                resumeMilliseconds: resumeOffsetMs) {
            let warm = await HLSSessionPrewarmer.prewarm(startURL: url, headers: headers,
                budgetSeconds: EmbyStartupPrewarmPolicy.budgetSeconds)
            guard !Task.isCancelled, generation == playbackGeneration else { return nil }
            recordPlaybackDiagnostic("playback.remote_prewarm", fields: [
                "outcome": .label(warm.outcome.rawValue),
                "elapsed_ms": .int(Int(warm.elapsedSeconds * 1000)),
                "polls": .int(warm.polls),
                "target": .millisecondsBucket(0),
            ])
            return url
        }
        if mediaBrowserSession?.backend == .emby,
           EmbyHEVCSDRTimelinePolicy.shouldUseNativeTimeline(url: url, playMethod: playMethod,
                source: sourceMetadata ?? remoteSourceMetadata,
                videoCopyEnforced: mediaBrowserVideoCopyEnforced,
                bitrateCeilingKbps: maxVideoBitrateKbps,
                requiresVideoTransform: dvGuardReason != nil || (effectiveRemoteSubtitleStreamIndex().map { $0 >= 0 } == true)) {
            usesEmbyHEVCSDRNativeTimeline = true
            recordPlaybackDiagnostic("playback.emby_native_hevc_sdr_timeline", fields: [
                "native_resume": .bool(true),
            ])
            return EmbyVideoCopyPolicy.fullTimelineURL(url)
        }
        guard playMethod == .transcode,
              let resumeOffsetMs, resumeOffsetMs > 0,
              let primedURL = jellyfinHLSURL(url, startTimeTicks: resumeOffsetMs * 10_000)
        else { return url }

        // GH #196: same startup-deadline hazard as the Plex copy lane, MediaBrowser flavor —
        // a deep-offset reopen makes the server restart its transcoder at the target, and
        // Emby was observed live serving NOTHING for the first media file within
        // AVFoundation's deadline (-12889 "No response for media file in 6s"), repeatedly.
        // Fetching the playlists starts the transcoder and polling the first segment holds
        // the attach until media exists. Soft-fail: on timeout we attach anyway and the
        // one-shot deadline retry is the backstop. Budget is deliberately short: Emby serves
        // within ~1-2s once its transcoder starts, while Jellyfin never satisfies the poll
        // (its ticks-primed playlist names segments it mints only on demand — verified live:
        // prewarm timed out yet playback resumed fine) — so a long budget would only add
        // latency to every JF deep seek.
        let observer: (@Sendable (HLSSessionPrewarmer.Observation) -> Void)?
        if AppDiagnostics.isEnabled {
            observer = { Self.recordRemotePrewarmObservation($0) }
        } else {
            observer = nil
        }
        // Serve the segment at the target, never segment 0. Emby numbers segments over the full
        // timeline, so segment 0 is the opening of the title. For a copied stream it would also
        // start a transcode that races the target (#421). For an encoded one Emby would convert
        // the opening, throw it away and start again at the target (#380).
        let copiesVideo = mediaBrowserVideoCopyEnforced
        let warm = await HLSSessionPrewarmer.warmTargetSegment(
            playlistURL: EmbyVideoCopyPolicy.fullTimelineURL(url) ?? url,
            targetMs: resumeOffsetMs, headers: headers, budgetSeconds: 8, observe: observer)
        guard !Task.isCancelled, generation == playbackGeneration else { return nil }
        playbackLog.notice("remote.emby_target_warm copy=\(copiesVideo, privacy: .public) outcome=\(warm.outcome.rawValue, privacy: .public) polls=\(warm.polls, privacy: .public)")
        recordPlaybackDiagnostic(copiesVideo ? "playback.emby_copy_target_warm" : "playback.remote_prewarm", fields: [
            "outcome": .label(warm.outcome.rawValue),
            "elapsed_ms": .int(Int(warm.elapsedSeconds * 1000)),
            "polls": .int(warm.polls),
            "target": .millisecondsBucket(resumeOffsetMs),
        ])

        let proxy = MediaSessionProxy(strippedPlaylistQueryItemNames: ["starttimeticks"],
                                      injectedPlaylistStartTimeOffsetSeconds: Double(resumeOffsetMs) / 1000.0)
        do {
            guard let localURL = try await installRemoteHLSProxy(proxy, forStream: primedURL, generation: generation) else {
                return nil
            }
            recordPlaybackDiagnostic("playback.remote_hls_proxy_open", fields: [
                "target": .millisecondsBucket(resumeOffsetMs),
                "strips_start_time_ticks": .bool(true),
            ])
            return localURL
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, generation == playbackGeneration else {
                return nil
            }
            recordPlaybackDiagnostic("playback.remote_hls_proxy_failed", fields: [
                "target": .millisecondsBucket(resumeOffsetMs),
                "error": .error(error),
            ])
            return url
        }
    }

    /// Stand up `proxy` and make it this playback's proxy, or stop it if the attempt is no longer
    /// current. Nothing may be awaited between the check and the write: Close, a failure or a newer
    /// restart in such a gap left a proxy without an owner (#524). Whoever takes a proxy out of the
    /// slot stops it.
    func installRemoteHLSProxy(_ proxy: MediaSessionProxy,
                               forStream url: URL,
                               generation: Int) async throws -> URL? {
        let handle = try await proxy.standUpLoopback(forStream: url)
        guard !Task.isCancelled, generation == playbackGeneration else {
            await proxy.stop(generation: handle.generation)
            return nil
        }
        stopRemoteHLSProxyIfNeeded()
        remoteHLSProxy = proxy
        remoteHLSProxyGeneration = handle.generation
        return handle.localURL
    }

    func stopRemoteHLSProxyIfNeeded() {
        guard let proxy = remoteHLSProxy, let generation = remoteHLSProxyGeneration else { return }
        pendingStopTasks.append(Task { await proxy.stop(generation: generation) })
        remoteHLSProxy = nil
        remoteHLSProxyGeneration = nil
    }

    func jellyfinHLSURL(_ url: URL, startTimeTicks: Int) -> URL? {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name.caseInsensitiveCompare("StartTimeTicks") == .orderedSame }
        items.append(URLQueryItem(name: "StartTimeTicks", value: String(startTimeTicks)))
        comps.queryItems = items
        return comps.url
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    // MARK: - visionOS Video Now Playing / remote commands (#197)

    func activateVideoNowPlayingSessionIfNeeded() {
        #if os(visionOS)
        if videoNowPlayingCoordinator == nil {
            videoNowPlayingCoordinator = VideoNowPlayingCoordinator(controller: self)
        }
        #endif
    }

    func stopVideoNowPlayingSession() {
        #if os(visionOS)
        videoNowPlayingCoordinator?.stop()
        videoNowPlayingCoordinator = nil
        #endif
    }

    /// Registers the process-wide iOS/macOS publisher as an observer of canonical playback
    /// metadata events. The token prevents delayed teardown from removing a newer publisher.
    @discardableResult
    func observeVideoNowPlayingMetadata(
        _ observer: @escaping VideoNowPlayingMetadataObserverRegistry.Observer
    ) -> VideoNowPlayingMetadataObserverRegistry.Token {
        videoNowPlayingMetadataObservers.observe(observer)
    }

    func removeVideoNowPlayingMetadataObserver(
        _ token: VideoNowPlayingMetadataObserverRegistry.Token
    ) {
        videoNowPlayingMetadataObservers.remove(token)
    }

    func refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: Int? = nil,
                                        playbackRateOverride: Double? = nil) {
        #if os(visionOS)
        if let videoNowPlayingCoordinator {
            videoNowPlayingCoordinator.refreshDynamicMetadata(
                mediaItem: item,
                durationMilliseconds: knownDurationMs,
                elapsedMilliseconds: elapsedMillisecondsOverride ?? currentResumeMs,
                playbackRate: playbackRateOverride ?? currentNowPlayingPlaybackRate,
                defaultPlaybackRate: Double(playbackSpeed))
        }
        #endif
        videoNowPlayingMetadataObservers.publish(.init(
            elapsedMillisecondsOverride: elapsedMillisecondsOverride,
            playbackRateOverride: playbackRateOverride))
    }

    var videoNowPlayingDurationMilliseconds: Int? { knownDurationMs }

    /// Apply a validated system-transport intent through the same app-owned user-seek paths as
    /// the custom chrome. Platform coordinators own publishing, not seek behavior.
    func performVideoNowPlayingCommand(_ intent: VideoNowPlayingCommandPolicy.Intent) {
        switch intent {
        case .seek(let targetMilliseconds):
            // The system can send a run of positions while its own scrubber moves.
            performUserSeek(toMs: targetMilliseconds, mayRepeat: true)
        case .skip(let deltaSeconds):
            performRelativeUserSeek(bySeconds: deltaSeconds)
        }
    }

    #if os(visionOS)
    var currentNowPlayingPlaybackRate: Double {
        guard !userWantsPaused, player.timeControlStatus == .playing else { return 0 }
        let rate = Double(player.rate)
        return rate > 0 ? rate : Double(playbackSpeed)
    }
    #endif

    // MARK: - Now Playing / cinema chrome metadata (R5)

    /// Build the textual `externalMetadata` items for the player chrome (Now Playing /
    /// Control Center / the visionOS cinema title card) from the `MediaItem`. Title, an
    /// optional subtitle (year, used as lightweight context since `MediaItem` doesn't carry
    /// show/episode names), and the summary as the description. Artwork is fetched separately
    /// and appended asynchronously (see `attachExternalMetadata`).
    ///
    /// `@MainActor` because `AVMetadataItem` construction is done here alongside the player.
    func textExternalMetadata() -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        items.append(Self.metadataItem(identifier: .commonIdentifierTitle, value: item.title))

        // Release year for the system ⓘ Info card (shown after the runtime). Without this the
        // card falls back to the transcode stream's creation date — today's year (seen live as
        // "2026" on a 2013 film). The card only honors `.commonIdentifierCreationDate` with an
        // NSDate-typed value: STRING values under it and every other plausible date identifier
        // (quickTime/id3/iTunes) were proven ignored live. See docs/DEVELOPMENT.md.
        if let year = item.year,
           let date = DateComponents(calendar: Calendar(identifier: .gregorian),
                                     year: year, month: 1, day: 1).date {
            let dateItem = AVMutableMetadataItem()
            dateItem.identifier = .commonIdentifierCreationDate
            dateItem.value = date as NSDate
            dateItem.extendedLanguageTag = "und"
            items.append(dateItem)
        }
        if let summary = item.summary, !summary.isEmpty {
            items.append(Self.metadataItem(identifier: .commonIdentifierDescription,
                                           value: Self.infoPanelSummary(summary)))
        }
        return items
    }

    /// Cap the description fed to the system ⓘ Info tab. That card gives the description as
    /// many lines as the text wants and pushes the TITLE off the top of the panel when a Plex
    /// summary runs long (verified live) — the system only ellipsizes well past the point
    /// where the layout has already broken. 240 still clipped the title (5 wrapped lines);
    /// 150 keeps it to ~3 so the whole card fits. Word-boundary cut, then an ellipsis.
    static func infoPanelSummary(_ summary: String, limit: Int = 150) -> String {
        guard summary.count > limit else { return summary }
        let cut = summary.prefix(limit)
        let trimmed = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)
        return trimmed + "…"
    }

    /// Construct a single string-valued `AVMetadataItem` for the given common identifier.
    static func metadataItem(identifier: AVMetadataIdentifier, value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        return item
    }

    /// Configure the one artwork request used by AVPlayerItem metadata and visionOS Now Playing.
    /// Called before `start()`; the immutable descriptor carries the exact authenticated/local
    /// ownership generation and the pipeline joins matching system-surface consumers.
    func configureExternalArtwork(descriptor: ArtworkRequestDescriptor?,
                                  pipeline: ArtworkPipeline?) {
        externalArtworkDescriptor = descriptor
        externalArtworkPipeline = pipeline
    }

    /// Build an artwork `AVMetadataItem` from original encoded bytes. Preserve the true ImageIO
    /// type instead of claiming all bytes are JPEG (PNG/WebP inputs must never be mislabeled).
    static func artworkMetadataItem(data: Data,
                                            typeIdentifier: String?) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierArtwork
        item.value = data as NSData
        item.dataType = typeIdentifier
        item.extendedLanguageTag = "und"
        return item
    }

    /// Populate `playerItem.externalMetadata` so the player chrome / Now Playing shows the
    /// real title + artwork instead of a filename. Sets the text items synchronously, then
    /// fetches the poster image off the main actor (best-effort) and appends it once it
    /// arrives. Never blocks playback: on any failure the chrome simply shows no artwork.
    ///
    /// Streaming sessions fetch through `/photo/:/transcode`; downloaded playback reads the
    /// poster side asset already cached beside the media file. Older downloads without a cached
    /// poster keep the text-only fallback.
    func attachExternalMetadata(to playerItem: AVPlayerItem,
                                        observedPlaybackGeneration: Int) {
        #if os(macOS)
        // `externalMetadata` is unavailable on native macOS AVPlayerItem; keep playback
        // functional and let the Mac playback slice design Now Playing/player metadata.
        return
        #else
        let textItems = textExternalMetadata()
        playerItem.externalMetadata = textItems
        #if os(visionOS)
        videoNowPlayingCoordinator?.applyInitialMetadata(to: playerItem,
                                                         mediaItem: item,
                                                         durationMilliseconds: knownDurationMs,
                                                         elapsedMilliseconds: currentResumeMs,
                                                         playbackRate: currentNowPlayingPlaybackRate,
                                                         defaultPlaybackRate: Double(playbackSpeed))
        #endif

        guard let descriptor = externalArtworkDescriptor,
              let pipeline = externalArtworkPipeline else { return }

        Task { [weak self, weak playerItem] in
            #if os(visionOS)
            // The system session needs only the picture, so it must not wait for the original bytes.
            guard let image = try? await pipeline.fetch(descriptor, priority: .visible).image else { return }
            if let self, let playerItem,
               self.canPublishArtwork(descriptor, to: playerItem, generation: observedPlaybackGeneration) {
                self.videoNowPlayingCoordinator?.applyInitialMetadata(
                    to: playerItem,
                    mediaItem: self.item,
                    durationMilliseconds: self.knownDurationMs,
                    elapsedMilliseconds: self.currentResumeMs,
                    playbackRate: self.currentNowPlayingPlaybackRate,
                    defaultPlaybackRate: Double(self.playbackSpeed),
                    artworkImage: image)
            }
            #endif
            guard let response = try? await pipeline.fetch(descriptor, priority: .visible, includeEncodedData: true),
                  let encodedData = response.encodedData,
                  let self,
                  let playerItem,
                  self.canPublishArtwork(descriptor, to: playerItem, generation: observedPlaybackGeneration)
            else { return }
            playerItem.externalMetadata = textItems + [Self.artworkMetadataItem(
                data: encodedData,
                typeIdentifier: response.encodedTypeIdentifier)]
        }
        #endif
    }

    /// Artwork can arrive after the player has moved to another item or stopped.
    private func canPublishArtwork(_ descriptor: ArtworkRequestDescriptor,
                                   to playerItem: AVPlayerItem,
                                   generation: Int) -> Bool {
        !Task.isCancelled
            && isCurrentPlaybackLifecycle(generation)
            && externalArtworkDescriptor?.taskIdentity == descriptor.taskIdentity
            && player.currentItem === playerItem
    }

    /// Builds a request for a chapter thumbnail key, sized 16:9 landscape. Plex images
    /// authenticate in the transcode URL; MediaBrowser chapter images authenticate through the
    /// same headers that opened the remote stream, so tokens stay out of image URLs.
    ///
    /// The Chapters info-tab rail can't use `PosterImage` (which reads `AppModel`
    /// from the SwiftUI environment): AVKit hosts each info tab in its own
    /// `UIHostingController`, outside that environment. The controller already
    /// holds the server + token, so it vends the URL directly instead.
    func chapterThumbnailRequest(for imagePath: String?, chapterIndex: Int) -> URLRequest? {
        // Offline playback (#88): there is no server to transcode against, so resolve the chapter's
        // cached local image keyed by its index (the position in `chapters`, the same enumeration
        // the download-time cache used). A `file://` URL loads in `AsyncImage` exactly like a remote
        // one. Index-keying covers Plex too, whose chapter `thumb` key carries no index.
        if sessionSource.kind == .offline {
            return offlineChapterImageURLs[chapterIndex].map { URLRequest(url: $0) }
        }

        guard let imagePath, !imagePath.isEmpty else { return nil }

        // Jellyfin chapters are carried through PMSKit's shared `Chapter.thumb` as a synthetic
        // stable key. The player is the only place that has the resolved remote HLS URL, so it
        // derives the server base here and asks Jellyfin's native chapter-image endpoint for a
        // 16:9 thumbnail. Keep this purely an image URL translation; do not touch playback state.
        if MediaBrowserSyntheticChapterImageRef.parse(imagePath, scheme: JellyfinFlavor.syntheticScheme) != nil,
           let base = remoteStreamURL.flatMap(jellyfinServerBaseURL(from:)) {
            guard let url = try? JellyfinLibrary.chapterImageRequestURL(syntheticRef: imagePath,
                                                                        server: base,
                                                                        width: 480,
                                                                        height: 270) else { return nil }
            return mediaBrowserChapterImageRequest(url: url)
        }

        // Emby mirrors the Jellyfin synthetic-chapter scheme (`emby://item/{id}/Chapter/{index}?tag=`).
        // Resolve it through Emby's native chapter-image endpoint, deriving the server base from the
        // resolved remote HLS URL exactly as the Jellyfin branch does (the /videos/ + /items/ split is
        // case-insensitive and already covers Emby's lowercase playable paths).
        if MediaBrowserSyntheticChapterImageRef.parse(imagePath, scheme: EmbyFlavor.syntheticScheme) != nil,
           let base = remoteStreamURL.flatMap(jellyfinServerBaseURL(from:)) {
            guard let url = try? EmbyLibrary.chapterImageRequestURL(syntheticRef: imagePath,
                                                                    server: base,
                                                                    width: 480,
                                                                    height: 270) else { return nil }
            return mediaBrowserChapterImageRequest(url: url)
        }

        guard let server, let token else { return nil }
        return PlexPhotoTranscode.url(server: server,
                                      token: token,
                                      imagePath: imagePath,
                                      width: 480,
                                      height: 270).map { URLRequest(url: $0) }
    }

    func mediaBrowserChapterImageRequest(url: URL?) -> URLRequest? {
        guard let url else { return nil }
        var req = URLRequest(url: url)
        for (field, value) in remoteHTTPHeaders {
            req.setValue(value, forHTTPHeaderField: field)
        }
        req.setValue("image/jpeg,*/*", forHTTPHeaderField: "Accept")
        return req
    }

    func jellyfinServerBaseURL(from streamURL: URL) -> URL? {
        guard var comps = URLComponents(url: streamURL, resolvingAgainstBaseURL: false) else { return nil }
        let lowerPath = comps.percentEncodedPath.lowercased()
        if let range = lowerPath.range(of: "/videos/") {
            comps.percentEncodedPath = String(comps.percentEncodedPath[..<range.lowerBound])
        } else if let range = lowerPath.range(of: "/items/") {
            comps.percentEncodedPath = String(comps.percentEncodedPath[..<range.lowerBound])
        } else {
            comps.percentEncodedPath = ""
        }
        comps.percentEncodedQuery = nil
        comps.fragment = nil
        return comps.url
    }

}
