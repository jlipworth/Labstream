import Foundation
import PMSKit
import os

// GH #135 Stage 5c: the Emby download ENTRY POINT, split out of the DownloadManager god-object into
// its own file (symmetric with +Jellyfin; the convert-then-download server-prep half already lives in
// +EmbyConvert). Behavior-unchanged — the same @MainActor methods (an extension of a @MainActor class
// inherits its isolation), relocated verbatim: downloadEmby negotiates an authoritative download
// PlaybackInfo verdict, classifies the route via EmbyDownloadRouter (.original static / .compatibleRemux
// / reroute-to-convert for .transcode), seeds the row, caches side assets, and starts the transfer.

extension DownloadManager {

    /// Send an Emby request that changes nothing, and once more if Emby answers HTTP 500.
    ///
    /// Emby can fail a request because the app dropped a different one (#709, #737). `mayRepeat` is
    /// asked after the 500 and must say whether the caller still owns its row. Never use this for a
    /// request that creates or deletes a Convert job: Emby can answer 500 and still have done it.
    func sendEmbyRead(_ request: URLRequest, for ratingKey: String, phase: String,
                      mayRepeat: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await MediaBrowserRequestExecutor(session: embyConvertSession).sendRepeatingServerError(request) {
            guard mayRepeat() else { return false }
            self.recordDownloadDiagnostic("downloads.emby_read_repeated", for: ratingKey, fields: [
                "phase": .label(phase), "status_code": .int(500),
            ])
            return true
        }
    }

    /// Emby download entry point. Mirrors `downloadJellyfin`'s structure, with the Emby-specific
    /// corrections proven live against the worst-case MKV item:
    ///
    /// - The route is decided by an AUTHORITATIVE download PlaybackInfo POST (the naked-item
    ///   `SupportsDirectPlay` is optimistic garbage). We advertise a Static-mp4 DOWNLOAD device
    ///   profile (NOT the HLS playback profile) so the negotiated transcode URL is a single
    ///   downloadable file rather than a `.m3u8` playlist.
    /// - Original ⇔ negotiated `SupportsDirectPlay && isLocallyPlayableOriginal(container)`.
    ///   Original uses the static `stream.{container}?static=true` GET (HTTP 206, resumable);
    ///   expected bytes = `MediaSource.Size` (Emby's `Part.size` is always nil).
    /// - Everything else downloads the SERVER-MINTED `TranscodingUrl` (you cannot hand-build it —
    ///   Emby requires the PlaybackInfo-minted `PlaySessionId`). Transcoded streams are not
    ///   range-resumable, so they restart on failure (like Jellyfin), expected bytes are the
    ///   quality×runtime estimate, and the minted `PlaySessionId` is persisted so the FFmpeg
    ///   encoder is torn down on every terminal transition (`releaseInFlight`).
    public func downloadEmby(_ item: MediaItem, choice: DownloadChoice,
                             mediaIndex: Int = 0,
                             partIndex: Int = 0,
                             audioStreamIndex: Int? = nil,
                             mediaSourceIDOverride: String? = nil,
                             textSubtitleSourceMediaSourceIDOverride: String? = nil,
                             deferStaticStartWhenQueuePaused: Bool = false,
                             requestedProfileLabelOverride: String? = nil,
                             allowReplacingExistingActiveRow: Bool = false) async {
        let itemId = item.ratingKey
        let ratingKey = DownloadRecordIdentity.recordKey(for: itemId, backend: .emby)
        // #84: capture the Emby session from its own lane; never re-read `appModel.emby*` or
        // `activeBackend` for the rest of this job.
        // (Named `backendSession` to avoid shadowing the instance `session` URLSession wrapper.)
        guard let backendSession = appModel.backendSession(for: .emby),
              let userId = backendSession.userID else {
            recordDownloadDiagnostic("downloads.enqueue_failed", fields: [
                "backend": .label("Emby"),
                "reason": .label("not_authenticated"),
            ])
            lastError[ratingKey] = .notAuthenticated
            return
        }
        let server = backendSession.baseURL
        let token = backendSession.token
        let previousRecord = store.record(for: ratingKey)
        let previousMetadata = previousRecord?.metadata.flatMap {
            backendSession.matchesPersistedServer($0) ? $0 : nil
        }
        let existingOriginalPath = previousMetadata?.resolvedDownloadLane() == .original
            ? previousRecord?.localURL.lastPathComponent : nil
        guard let startAttempt = acquireStartAttempt(ratingKey: ratingKey,
                                                     backend: "Emby",
                                                     allowReplacingExistingActiveRow: allowReplacingExistingActiveRow) else { return }
        let attemptKey = DownloadAttemptKey(
            ratingKey: ratingKey, attemptID: startAttempt.attemptID)
        lastError[ratingKey] = nil
        // No `defer { activeJobs.remove }` — same in-flight-lifetime contract as the other lanes:
        // `session.start` only kicks off the transfer, so protection (and the encoder-teardown
        // PlaySessionId) is released terminally from `refreshRecords`/`releaseInFlight`.

        if recordStorageRefusal(ratingKey: ratingKey, backend: "Emby",
                                    expectedBytes: estimatedBytes(for: item, choice: choice,
                                                                  mediaIndex: mediaIndex,
                                                                  partIndex: partIndex,
                                                                  backend: .emby)) {
            if let previousRecord, previousRecord.status.isActiveWork, let owner = self.attemptKey(for: previousRecord) {
                _ = await applyServerPrepFailure(.storage, for: owner, context: "emby_storage_limit")
                if store.ownsAttempt(owner) { clearStaticRangePendingResume(ratingKey: ratingKey) }
            }
            releaseInFlight(for: attemptKey)
            return
        }

        let selection = DownloadMediaSelectionPolicy.selection(item: item, mediaIndex: mediaIndex, partIndex: partIndex)
        let media = selection.media
        let part = selection.part
        let resolutionLabel = DownloadPresetPolicy.displayResolutionLabel(choice: choice, chosenMedia: media)
        // Pre-decision media-source hint; the authoritative id (from PlaybackInfo) is persisted
        // onto the row after the decision is known (see below).
        let embyMediaSourceHint = mediaSourceIDOverride ?? selection.mediaSourceID
        var metadata = DownloadOfflineMetadataBuilder.metadata(from: item, resolutionLabel: resolutionLabel,
                                            requestedProfileLabel: requestedProfileLabelOverride
                                                ?? DownloadChoicePolicy.requestedProfileLabel(for: choice),
                                            mediaIndex: mediaIndex, partIndex: partIndex,
                                            optimizeTargetName: {
                                                if case .optimize(let targetName) = choice { return targetName }
                                                return nil
                                            }(),
                                            session: backendSession,
                                            mediaSourceID: embyMediaSourceHint,
                                            audioStreamIndex: audioStreamIndex,
                                            downloadLane: DownloadChoicePolicy.downloadLane(for: choice),
                                            serverPreparedVersion: DownloadChoicePolicy.isServerPreparedVersion(for: choice))
        metadata.textSubtitleSourceMediaSourceID = textSubtitleSourceMediaSourceIDOverride
            ?? previousMetadata?.textSubtitleSourceMediaSourceID
            ?? (previousMetadata?.isServerPreparedVersion == true ? nil : embyMediaSourceHint)
        let seedDestination = store.destinationURL(ratingKey: ratingKey, ext: "mp4")
        guard await persistAttemptSeed(
            DownloadRecord(ratingKey: ratingKey, attemptID: startAttempt.attemptID,
                           title: item.title, localURL: seedDestination,
                           bytes: 0, progress: 0, metadata: metadata),
            for: startAttempt,
            backend: "Emby"
        ) else {
            releaseInFlight(for: attemptKey)
            return
        }
        recordDownloadDiagnostic("downloads.enqueue", fields: downloadDiagnosticFields(
            item: item,
            choice: choice,
            backend: "Emby",
            backendKind: .emby,
            mediaIndex: mediaIndex,
            partIndex: partIndex
        ))
        guard mediaBrowserSessionIsCurrent(backendSession),
              startAttemptStillCurrent(startAttempt, backend: "Emby", phase: "seed_committed") else { return }
        let identity = appModel.identity.emby
        // Authoritative negotiation: POST the DOWNLOAD device profile and read the negotiated
        // verdict. ~200 Mbps ceiling so a high-bitrate-but-compatible file still qualifies for an
        // original download — a bitrate cap must NEVER force a transcode verdict for a download.
        let decision: EmbyPlayback.EmbyDownloadPlaybackDecision
        do {
            let infoReq: URLRequest
            if case .optimizeCompatible = choice {
                // #83: keep the normal download profile conservative for the forced-transcode lane,
                // but use a remux profile here so HEVC stream-copy eligibility is visible.
                infoReq = try EmbyPlayback.compatibleRemuxDownloadPlaybackInfoRequest(
                    server: server, token: token, identity: identity,
                    userId: userId, itemId: itemId,
                    mediaSourceId: embyMediaSourceHint,
                    maxStaticBitrate: 200_000_000,
                    audioStreamIndex: audioStreamIndex)
            } else {
                infoReq = try EmbyPlayback.downloadPlaybackInfoRequest(
                    server: server, token: token, identity: identity,
                    userId: userId, itemId: itemId,
                    mediaSourceId: embyMediaSourceHint,
                    maxStaticBitrate: 200_000_000,
                    audioStreamIndex: audioStreamIndex)
            }
            decision = try await MediaBrowserDownloadNegotiator.negotiate(
                request: { infoReq },
                // A failed answer carries no play session and starts no encoder, so only the
                // answer decoded here owns one (#737).
                send: { request in
                    try await self.sendEmbyRead(request, for: ratingKey, phase: "playback_info") {
                        self.mediaBrowserSessionIsCurrent(backendSession)
                            && self.startAttemptStillCurrent(startAttempt, backend: "Emby",
                                                             phase: "playback_info_repeat")
                    }
                },
                decode: EmbyPlaybackInfoResponse.decode,
                decide: { try EmbyPlayback.downloadDecision(response: $0,
                    preferredMediaSourceId: embyMediaSourceHint, audioStreamIndex: audioStreamIndex) })
        } catch {
            // Owning the attempt is not enough: Pause then Resume keeps it until the new start
            // seeds its own, and this older failure must not decide that row (#622).
            guard mediaBrowserSessionIsCurrent(backendSession),
                  startAttemptStillCurrent(startAttempt, backend: "Emby",
                                           phase: "negotiation_failed") else { return }
            recordDownloadDiagnostic("downloads.start_failed", for: ratingKey,
                fields: ["backend": .label("Emby"), "phase": .label("playback_info"), "error": .error(error)])
            lastError[ratingKey] = (error as? DownloadError) ?? .transferFailed(
                DiagnosticRedactor.safeUserFacingErrorMessage(error, operation: "Transfer"))
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyLifecycleEvent(
                .transferFailed((error as? DownloadError).map(Self.lifecycleFailureReason) ?? .server),
                for: attemptKey, context: "emby_playback_info")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearStaticRangePendingResume(ratingKey: ratingKey)
            releaseInFlight(for: attemptKey)
            refreshRecords()
            return
        }

        // Lens 6 F2: the PlaybackInfo POST above is an await with NO currency check — a
        // delete/pause landing during it used to be fully undone (the row was re-seeded, the
        // minted PlaySessionId persisted, and the transfer started). Exit WITHOUT touching the
        // store; best-effort release of the session the negotiation just minted.
        guard mediaBrowserSessionIsCurrent(backendSession),
              startAttemptStillCurrent(startAttempt, backend: "Emby",
                                       phase: "playback_info") else {
            await stopSupersededMediaBrowserEncoder(attemptKey: attemptKey, ratingKey: ratingKey,
                                              playSessionID: decision.playSessionId,
                                              backendKind: .emby,
                                              backendSession: backendSession)
            return
        }

        // EMBY-F6: `.existingVersion` and relaunch/retry handoffs carry an explicit persisted
        // MediaSource id. Emby PlaybackInfo can silently fall back to another source when that
        // version vanished; accepting it would download a different rendition under the old row's
        // intent. Ordinary negotiation (no explicit override) may still use the server's choice.
        guard EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: mediaSourceIDOverride,
            decidedMediaSourceID: decision.mediaSourceId
        ) else {
            await stopSupersededMediaBrowserEncoder(attemptKey: attemptKey, ratingKey: ratingKey,
                                              playSessionID: decision.playSessionId,
                                              backendKind: .emby,
                                              backendSession: backendSession)
            guard mediaBrowserSessionIsCurrent(backendSession),
                  startAttemptStillCurrent(startAttempt, backend: "Emby", phase: "cleanup_handoff") else { return }
            recordDownloadDiagnostic("downloads.start_failed", for: ratingKey,
                fields: ["backend": .label("Emby"), "phase": .label("media_source_override_mismatch")])
            lastError[ratingKey] = .transferFailed(
                "The requested server version is no longer available. Choose another version and retry.")
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyLifecycleEvent(
                .transferFailed(.sourceMissing), for: attemptKey, context: "emby_source_mismatch")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearStaticRangePendingResume(ratingKey: ratingKey)
            releaseInFlight(for: attemptKey)
            refreshRecords()
            return
        }

        metadata.mediaSourceID = decision.mediaSourceId
        if mediaSourceIDOverride == nil, previousMetadata?.isServerPreparedVersion != true {
            metadata.textSubtitleSourceMediaSourceID = decision.mediaSourceId
        }
        // The resolution label built above came from the item's PRIMARY media — wrong for a
        // server-prepared version, which downloads the CONVERTED source (e.g. a 1080p-class
        // 1920x800 copy of a 4K original). Persist the negotiated source's width-aware canonical
        // label so the existing-version menu and every Offline-row phase classify identical facts
        // identically. Genuine originals retain their primary-media label.
        metadata.resolutionLabel = EmbyDownloadResolutionPolicy.persistedLabel(
            choice: choice,
            currentLabel: metadata.resolutionLabel,
            negotiatedWidth: decision.width,
            negotiatedHeight: decision.height
        )

        // Three-way route detection against the AUTHORITATIVE negotiated verdict:
        //   .original          ⇔ negotiated DirectPlay AND locally playable container
        //   .compatibleRemux   ⇔ user chose it AND source video copyable (#83)
        //   .transcode         ⇔ otherwise (forced h264/aac re-encode)
        // The user's `.optimize` choice always forces the transcode lane.
        let containerGate = EmbyDownloadRouter.containerGate(part: part, negotiatedContainer: decision.container)
        let remuxEligibility = OfflineDownloadDecision.compatibleRemuxEligibility(
            videoCodec: decision.videoCodec, audioCodec: decision.audioCodec,
            sourceContainer: decision.container)
        // #135 Stage 5a: the three-way route decision (#112/#126 existing-version + #83 compatible
        // remux, all against the AUTHORITATIVE negotiated verdict) lives in the pure, tested
        // `EmbyDownloadRouter`. `.original`/`.existingVersion` negotiate identically (a directly
        // playable local-container file downloads byte-for-byte, else transcode); `.optimizeCompatible`
        // stays a remux only while the source video is stream-copy eligible; `.optimize` always transcodes.
        let intent = EmbyDownloadRouter.intent(for: choice)
        let route = EmbyDownloadRouter.route(intent: intent,
                                             supportsDirectPlay: decision.supportsDirectPlay,
                                             container: decision.container,
                                             videoCodec: decision.videoCodec,
                                             audioCodec: decision.audioCodec,
                                             part: part)
        recordDownloadDiagnostic("downloads.emby_decision", for: ratingKey, fields: [
            "negotiated_direct_play": .bool(decision.supportsDirectPlay),
            "negotiated_direct_stream": .bool(decision.supportsDirectStream),
            "container": .label(decision.container ?? "unknown"),
            "container_gate": .bool(containerGate),
            "route": .label(route == .original ? "original" : route == .compatibleRemux ? "compatible_remux" : "transcode"),
            "reasons": .label(decision.transcodeReasons.joined(separator: ",")),
        ])

        // Emby convert-then-download (default for non-direct downloads): live transcodes are
        // ephemeral/non-resumable, so optimizer choices reroute to a persistent server Convert job,
        // while static-only choices fail closed instead of silently accepting a forward-only stream.
        switch EmbyDownloadRoutePlan.action(route: route, choice: choice) {
        case .startTransfer:
            break
        case .rerouteConvert(let targetName):
            // P4.5: a Convert is server-prep work; it needs room in the prep lane.
            guard admissionMayEnterServerPrep(ratingKey) else {
                releaseInFlight(for: attemptKey)
                return
            }
            await triggerConvertAndDownload(item: item, targetName: targetName,
                                            metadata: metadata, session: backendSession,
                                            attemptKey: attemptKey,
                                            audioStreamIndex: audioStreamIndex)
            return
        case .fail(let reason):
            if AppDiagnostics.isEnabled {
                var fields: [String: DiagnosticFieldValue] = [
                    "download_id": .identifier(ratingKey),
                    "phase": .label(reason.rawValue),
                    "reasons": .label(decision.transcodeReasons.joined(separator: ",")),
                ]
                let event: String
                switch reason {
                case .convertedNotDirectlyDownloadable:
                    event = "downloads.convert_failed"
                case .originalNotDirectlyDownloadable:
                    event = "downloads.start_failed"
                    fields["backend"] = .label("Emby")
                }
                recordDownloadDiagnostic(event, fields: fields)
            }
            lastError[ratingKey] = .transferFailed(reason.userMessage)
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyLifecycleEvent(
                .transferFailed(.server), for: attemptKey, context: "emby_route_rejected")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearStaticRangePendingResume(ratingKey: ratingKey)
            releaseInFlight(for: attemptKey)
            refreshRecords()
            return
        }

        var request: URLRequest
        var destination: URL
        var expectedBytes: Int?
        // Both the transcode and compatible-remux lanes are encoder-served, forward-only, and mint a
        // server-side session that MUST be torn down on a terminal transition.
        let useServerSession = EmbyDownloadRoutePlan.useServerSession(for: route)
        do {
            switch route {
            case .original:
                let ext = existingOriginalPath.flatMap {
                    let ext = ($0 as NSString).pathExtension
                    return ext.isEmpty ? nil : ext
                } ?? MediaBrowserDownloadContainer.token(decision.container)
                    ?? DownloadMediaSelectionPolicy.containerExtension(selection: selection)
                destination = store.destinationURL(ratingKey: ratingKey, ext: ext)
                request = try EmbyLibrary.downloadOriginalRequest(
                    server: server, token: token, identity: identity, userId: userId,
                    itemId: itemId, mediaSourceId: decision.mediaSourceId, container: ext)
                // Emby's Part.size is nil — MediaSource.Size is the only storage signal.
                expectedBytes = decision.size

            case .compatibleRemux:
                // #83: copy the original video into MP4, transcode audio→AAC as needed. Output keeps
                // original video bytes → expected size ≈ source size (the AVPlayer probe + HEVC tag
                // fixup are the correctness gate; a server copy failure falls to a retry, not silent
                // corruption).
                destination = store.destinationURL(ratingKey: ratingKey, ext: "mp4")
                request = try EmbyLibrary.compatibleRemuxDownloadRequest(
                    server: server, token: token, identity: identity, userId: userId,
                    itemId: itemId, mediaSourceId: decision.mediaSourceId,
                    playSessionId: decision.playSessionId,
                    videoCodec: remuxEligibility.videoCodec ?? "h264",
                    audioCodec: remuxEligibility.audioCodec,
                    copyAudio: remuxEligibility.copiesAudio,
                    audioBitrate: 192_000,
                    audioStreamIndex: audioStreamIndex)
                expectedBytes = decision.size

            case .transcode:
                // Emby mints a codecless `/videos/{id}/stream` URL that ffmpeg stream-COPIES and
                // fails on (HTTP 500) for HEVC/DTS sources; build the EXPLICIT static `stream.mp4`
                // transcode URL with the minted PlaySessionId instead (see transcodedDownloadRequest).
                destination = store.destinationURL(ratingKey: ratingKey, ext: "mp4")
                // Transcode is rendered as it downloads → estimate, no Content-Length.
                let profile = DownloadPresetPolicy.jellyfinTranscodeProfile(named: {
                    if case .optimize(let targetName) = choice { return targetName }
                    return DownloadPresetPolicy.jellyfinDefaultDownloadPreset
                }())
                request = try EmbyLibrary.transcodedDownloadRequest(
                    server: server, token: token, identity: identity, userId: userId,
                    itemId: itemId, mediaSourceId: decision.mediaSourceId,
                    playSessionId: decision.playSessionId,
                    videoBitrate: profile.videoBitrateBps,
                    audioBitrate: 192_000,
                    audioStreamIndex: audioStreamIndex)
                expectedBytes = TranscodeSizeEstimator.bytes(durationMs: item.duration,
                                                             videoBitrateBps: profile.videoBitrateBps)
            }
        } catch {
            guard mediaBrowserSessionIsCurrent(backendSession), store.ownsAttempt(attemptKey) else { return }
            recordDownloadDiagnostic("downloads.start_failed", for: ratingKey,
                fields: ["backend": .label("Emby"), "error": .error(error)])
            lastError[ratingKey] = (error as? DownloadError) ?? .transferFailed(
                DiagnosticRedactor.safeUserFacingErrorMessage(error, operation: "Transfer"))
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyLifecycleEvent(
                .transferFailed((error as? DownloadError).map(Self.lifecycleFailureReason)
                                ?? .internalError),
                for: attemptKey, context: "emby_request_build")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearStaticRangePendingResume(ratingKey: ratingKey)
            releaseInFlight(for: attemptKey)
            refreshRecords()
            return
        }

        // B56 (P5): the negotiated MediaSource's size is authoritative for a static original or a
        // converted copy (a Convert handoff downloads a different file than the item's primary
        // source), so it replaces the item-derived size that completeness checks would read.
        if route == .original, let negotiatedSize = decision.size, negotiatedSize > 0 {
            metadata.sourcePartSize = negotiatedSize
        }
        guard await persistEmbyAttemptRecord(
            DownloadRecord(ratingKey: ratingKey, attemptID: startAttempt.attemptID,
                           title: item.title,
                           localURL: destination, bytes: 0, progress: 0,
                           metadata: metadata),
            for: attemptKey, context: "resolved_destination") else {
            releaseInFlight(for: attemptKey)
            return
        }
        // #84: the authoritative media-source id comes from the PlaybackInfo decision; persist it
        // (replacing the pre-decision hint) so a retry can re-issue without re-deriving.
        if !decision.mediaSourceId.isEmpty, decision.mediaSourceId != embyMediaSourceHint {
            guard await updateEmbyAttemptMetadata(
                for: attemptKey, context: "media_source", mutate: {
                    $0.mediaSourceID = decision.mediaSourceId
                }) else {
                releaseInFlight(for: attemptKey)
                return
            }
        }
        guard mediaBrowserSessionIsCurrent(backendSession),
              startAttemptStillCurrent(startAttempt, backend: "Emby", phase: "side_assets") else { return }
        refreshRecords()
        // #102: cache the poster locally (best-effort) so artwork shows offline. The Emby image
        // endpoint needs the authenticated request (token + userId in the header), unlike Plex.
        cacheEmbyPoster(for: attemptKey, item: item, server: server,
                        token: token, identity: identity, userId: userId)
        cacheEmbyBIF(for: attemptKey, itemId: itemId,
                     mediaSourceId: decision.mediaSourceId,
                     server: server, token: token, identity: identity, userId: userId)
        // #88/#89: cache per-chapter images for the offline Chapters rail AND the Emby offline
        // scrubber. This is a static `/Items/{id}/Images/Chapter/{index}` GET — no PlaySessionId /
        // encoder negotiation — so it is safe to fire here independent of the media transfer.
        cacheChapterImages(for: attemptKey, item: item, backend: .emby,
                           server: server, token: token, userID: userId)
        // Emby optimized/converted downloads are often handed off as a new static MediaSource that
        // does not carry subtitle streams. Cache compatible text sidecars from the source
        // MediaSource when this call is a convert-then-static override; otherwise use the
        // negotiated download source. This mirrors Jellyfin's sidecar path without relying on the
        // server to bake subtitles into the optimized MP4.
        if let subtitlePart = Self.subtitleRepairPart(item: item, metadata: metadata) {
            cacheEmbyTextSubtitles(for: attemptKey, itemId: itemId,
                mediaSourceId: Self.subtitleSourceID(metadata), part: subtitlePart,
                server: server, token: token, identity: identity, userId: userId)
        } else if let record = store.record(for: attemptKey) {
            _ = rehydrateMissingOptionalSideAssets(record: record, attemptKey: attemptKey,
                                                   kinds: [.textSubtitles], reason: "resolved_source")
        }

        // emby-33: a Convert handoff parks while the queue is paused, unless the user resumed this
        // row during the pause (P4.6 exemption).
        if deferStaticStartWhenQueuePaused, isQueuePaused, route == .original,
           !admission.isExempt(ratingKey) {
            guard await applyQueuePause(for: attemptKey, context: "emby_queue_paused") else { return }
            lastError[ratingKey] = .interruptedResumable
            releaseInFlight(for: attemptKey)
            recordDownloadDiagnostic("downloads.start_deferred_queue_paused", for: ratingKey, fields: [
                "backend": .label("Emby"),
                "choice": .label("existing_version"),
                "reason": .label("convert_handoff"),
                "expected_bytes": .bytes(expectedBytes),
            ])
            refreshRecords()
            return
        }

        if useServerSession {
            // Transcode/remux download: rate is encoder-gated (served as it renders), forward-only
            // (not range-resumable), and the minted PlaySessionId MUST be torn down on terminal
            // transition. #84: persist it onto the row so a hard app kill can still tear the
            // encoder down on next launch.
            transcodeSourcedDownloads.insert(attemptKey)
            embyPlaySessionByAttempt[attemptKey] = decision.playSessionId
            guard await updateEmbyAttemptMetadata(
                for: attemptKey, context: "play_session", mutate: {
                    $0.playSessionID = decision.playSessionId
                }) else {
                return
            }
        }
        guard mediaBrowserSessionIsCurrent(backendSession),
              startAttemptStillCurrent(startAttempt, backend: "Emby", phase: "transfer_persistence") else { return }
        beginBackgroundTransfer(DownloadTransferStartPlan(
            attemptKey: attemptKey,
            backendLabel: "Emby",
            choiceLabel: EmbyDownloadRoutePlan.diagnosticChoiceLabel(
                route: route,
                choice: choice,
                choiceLabel: DownloadChoicePolicy.diagnosticChoiceLabel(choice)),
            urlShape: request.url,
            expectedBytes: expectedBytes,
            releaseInFlightOnFailure: true
        )) {
            guard mediaBrowserSessionIsCurrent(backendSession) else { throw CancellationError() }
            try session.start(ratingKey: ratingKey,
                              with: request,
                              expectedBytes: expectedBytes,
                              byteRangeCheckpoint: EmbyDownloadRoutePlan.usesByteRangeCheckpoint(for: route),
                              resetRangeRestartCounters: !consumeRangeRestartCounterPreservation(ratingKey: ratingKey))
            if useServerSession {
                // The row now has its persisted PlaySessionId and the transfer is registered.
                // Refresh starts the compatible-remux keepalive from the same relaunch-safe
                // candidate path used when a background task is reattached after process death.
                refreshRecords()
            }
        }
    }

    @discardableResult
    func updateEmbyAttemptMetadata(
        for key: DownloadAttemptKey,
        context: String,
        mutate: (inout OfflineMetadata) -> Void
    ) async -> Bool {
        let fence = managerActionGenerations[key.ratingKey, default: 0]
        switch await store.updateMetadataAsync(for: key, mutate: mutate) {
        case .applied, .noChange:
            return managerContinuationIsCurrent(key, fence: fence)
        case .staleOrMissing:
            recordDownloadDiagnostic("downloads.emby_metadata_owner_stale", for: key.ratingKey,
                fields: ["context": .label(context)])
            return false
        case .persistenceFailed:
            recordDownloadDiagnostic("downloads.emby_metadata_persist_failed", for: key.ratingKey,
                fields: ["context": .label(context)])
            return false
        }
    }

    @discardableResult
    func persistEmbyAttemptRecord(
        _ record: DownloadRecord,
        for key: DownloadAttemptKey,
        context: String
    ) async -> Bool {
        let fence = managerActionGenerations[key.ratingKey, default: 0]
        switch await store.createAttemptOwnedRecordAsync(record, attemptID: key.attemptID) {
        case .committed:
            return managerContinuationIsCurrent(key, fence: fence)
        case .rejectedOwnership:
            recordDownloadDiagnostic("downloads.emby_record_owner_stale", for: key.ratingKey,
                fields: ["context": .label(context)])
            return false
        case .failed:
            recordDownloadDiagnostic("downloads.emby_record_persist_failed", for: key.ratingKey,
                fields: ["context": .label(context)])
            return false
        }
    }

}
