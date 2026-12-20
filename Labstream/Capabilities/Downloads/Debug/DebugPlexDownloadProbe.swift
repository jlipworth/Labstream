#if DEBUG
import Foundation
import os
import PMSKit

/// Launch-argument driven simulator probe for Plex download routing.
///
/// This runs inside the signed-in app process, so it exercises the app's real
/// `DownloadManager` path and Keychain/restored server context without exposing tokens.
/// It is inert unless explicitly launched with `--vp-probe-plex-download`.
@MainActor
enum DebugPlexDownloadProbe {
    private static let log = Logger(subsystem: "org.labstream.Labstream", category: "DownloadProbe")

    static func runIfRequested(appModel: AppModel, downloadManager: DownloadManager) async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--vp-probe-plex-download") else { return }

        let priorDiagnosticsEnabled = AppDiagnostics.isEnabled
        AppDiagnostics.setEnabled(true)
        defer { AppDiagnostics.setEnabled(priorDiagnosticsEnabled) }

        let ratingKey = DebugLaunchArguments.value(after: "--vp-probe-rating-key", in: arguments)
            ?? ProcessInfo.processInfo.environment["LABSTREAM_PROBE_RATING_KEY"]
        let query = DebugLaunchArguments.value(after: "--vp-probe-query", in: arguments)
            ?? ProcessInfo.processInfo.environment["LABSTREAM_PROBE_QUERY"]
        let mediaIndex = DebugLaunchArguments.intValue(after: "--vp-probe-media-index", in: arguments) ?? 0
        let partIndex = DebugLaunchArguments.intValue(after: "--vp-probe-part-index", in: arguments) ?? 0
        let startDownload = arguments.contains("--vp-probe-start-download")
        let useExistingVersion = arguments.contains("--vp-probe-existing-version")
        let listVersions = arguments.contains("--vp-probe-list-versions")
        let rangeCheck = arguments.contains("--vp-probe-range-check")
        let pauseResume = arguments.contains("--vp-probe-pause-resume")
        let pauseOnly = arguments.contains("--vp-probe-pause-only")
        let deleteDuringTransfer = arguments.contains("--vp-probe-delete-during-transfer")
        let observeOnly = arguments.contains("--vp-probe-observe-record")
        let deleteExisting = arguments.contains("--vp-probe-delete-existing")
        let deleteAfterObserve = arguments.contains("--vp-probe-delete-after-observe")
        let preset = DebugLaunchArguments.value(after: "--vp-probe-download-preset", in: arguments)
            ?? PlaybackPreferences.defaultDownloadQuality
        let pauseAfterSeconds = DebugLaunchArguments.intValue(after: "--vp-probe-pause-after-seconds", in: arguments) ?? 8
        let deleteAfterSeconds = DebugLaunchArguments.intValue(
            after: "--vp-probe-delete-after-seconds", in: arguments) ?? 2
        let observeSeconds = DebugLaunchArguments.intValue(after: "--vp-probe-observe-seconds", in: arguments) ?? (startDownload ? 90 : 5)

        log.notice("probe.start backend=\(appModel.activeBackend.rawValue, privacy: .public) hasRatingKey=\(ratingKey != nil, privacy: .public) start=\(startDownload, privacy: .public) existing=\(useExistingVersion, privacy: .public) pauseResume=\(pauseResume, privacy: .public) observeOnly=\(observeOnly, privacy: .public)")
        var startFields: [String: DiagnosticFieldValue] = [
            "download_id": .identifier(ratingKey),
            "start": .bool(startDownload),
            "existing_version": .bool(useExistingVersion),
            "pause_resume": .bool(pauseResume),
            "observe_only": .bool(observeOnly),
        ]
        startFields.merge(DiagnosticRedactor.probeQueryFields(query)) { _, new in new }
        AppDiagnostics.record(.downloads, "probe.plex_download.start", fields: startFields)

        guard appModel.activeBackend == .plex,
              appModel.isBrowseReady,
              let server = appModel.serverBaseURL,
              let token = appModel.serverToken else {
            log.error("probe.fail reason=not_plex_or_not_ready")
            AppDiagnostics.record(.downloads, "probe.plex_download.fail", fields: [
                "download_id": .identifier(ratingKey),
                "reason": .label("not_plex_or_not_ready"),
            ])
            return
        }

        do {
            let item = try await resolveItem(ratingKey: ratingKey, query: query, appModel: appModel,
                                             server: server, token: token)
            let ratingKey = item.ratingKey
            if deleteExisting {
                downloadManager.delete(ratingKey: ratingKey)
                log.notice("probe.deleted ratingKey=\(ratingKey, privacy: .public)")
                AppDiagnostics.record(.downloads, "probe.plex_download.deleted", fields: [
                    "download_id": .identifier(ratingKey),
                ])
                return
            }

            if listVersions {
                logVersions(item: item)
                if !startDownload && !observeOnly && !rangeCheck { return }
            }

            if observeOnly {
                await DebugDownloadProbeSupport.observe(recordKey: ratingKey, manager: downloadManager,
                                                        seconds: observeSeconds, backend: .plex, log: log,
                                                        label: "observe_only")
                if deleteAfterObserve {
                    downloadManager.delete(ratingKey: ratingKey)
                    log.notice("probe.deleted_after_observe ratingKey=\(ratingKey, privacy: .public)")
                    AppDiagnostics.record(.downloads, "probe.plex_download.deleted", fields: [
                        "download_id": .identifier(ratingKey),
                    ])
                }
                return
            }

            let probe = await downloadManager.directPlayProbe(for: item, server: server, token: token,
                                                              mediaIndex: mediaIndex, partIndex: partIndex)
            let selectedMediaIndex = useExistingVersion
                ? (DebugLaunchArguments.intValue(after: "--vp-probe-media-index", in: arguments)
                   ?? firstExistingVersionMediaIndex(item: item)
                   ?? mediaIndex)
                : mediaIndex
            let part = item.media?[safe: selectedMediaIndex]?.part[safe: partIndex]
                ?? probe.part
                ?? item.media?[safe: mediaIndex]?.part[safe: partIndex]
            let originalEligible = probe.direct && OfflineDownloadDecision.isLocallyPlayableOriginal(part: part)
            let choice: DownloadManager.DownloadChoice
            let route: String
            if useExistingVersion {
                choice = .existingVersion
                route = "existing_version"
            } else {
                choice = originalEligible ? .original : .optimize(targetName: preset)
                route = originalEligible ? "original" : "optimize"
            }
            let reason = originalEligible ? "direct_local_playable" : optimizeReason(direct: probe.direct, part: part)

            let targetLabel = useExistingVersion ? "existing_media_\(selectedMediaIndex)" : (originalEligible ? "raw_original" : preset)
            let partSize = part?.size ?? 0
            log.notice("probe.route route=\(route, privacy: .public) reason=\(reason, privacy: .public) mediaIndex=\(selectedMediaIndex, privacy: .public) container=\(OfflineDownloadDecision.containerLabel(part: part), privacy: .public) target=\(targetLabel, privacy: .public) direct=\(probe.direct, privacy: .public) size=\(partSize, privacy: .public)")
            AppDiagnostics.record(.downloads, "probe.plex_download.route", fields: [
                "download_id": .identifier(ratingKey),
                "route": .label(route),
                "reason": .label(reason),
                "media_index": .int(selectedMediaIndex),
                "container": .label(OfflineDownloadDecision.containerLabel(part: part)),
                "target": .label(targetLabel),
                "direct": .bool(probe.direct),
                "size_bytes": .int(partSize),
                "start": .bool(startDownload),
            ])

            if rangeCheck, let partKey = part?.key {
                await probeRange(server: server, token: token, identity: appModel.identity,
                                 partKey: partKey, ratingKey: ratingKey)
                if !startDownload { return }
            }

            guard startDownload else {
                log.notice("probe.pass dry_run=true")
                AppDiagnostics.record(.downloads, "probe.plex_download.pass", fields: [
                    "download_id": .identifier(ratingKey),
                    "dry_run": .bool(true),
                ])
                return
            }

            await downloadManager.download(item, choice: choice, mediaIndex: selectedMediaIndex, partIndex: partIndex)
            if deleteDuringTransfer {
                try? await Task.sleep(for: .seconds(deleteAfterSeconds))
                downloadManager.delete(ratingKey: ratingKey)
                let rowMissing = await waitForMissingRecord(ratingKey: ratingKey,
                                                            manager: downloadManager,
                                                            seconds: 10)
                log.notice("probe.deleted_during_transfer rowMissing=\(rowMissing, privacy: .public)")
                AppDiagnostics.record(.downloads, "probe.plex_download.deleted_during_transfer", fields: [
                    "download_id": .identifier(ratingKey),
                    "row_missing": .bool(rowMissing),
                ])
                return
            }
            if pauseResume || pauseOnly {
                let beforePause: DebugDownloadProbeSupport.Observation
                if pauseOnly {
                    // The drain-race probe needs a true sub-five-second pause. `observe` samples on
                    // a five-second cadence, which otherwise widens `--pause-after-seconds 1` to
                    // five seconds and misses the deliberately slowed held-drain window.
                    try? await Task.sleep(for: .seconds(pauseAfterSeconds))
                    beforePause = DebugDownloadProbeSupport.observation(
                        forRecordKey: ratingKey, in: downloadManager)
                } else {
                    beforePause = await DebugDownloadProbeSupport.observe(
                        recordKey: ratingKey, manager: downloadManager, seconds: pauseAfterSeconds,
                        backend: .plex, log: log, label: "pre_pause")
                }
                downloadManager.pause(ratingKey: ratingKey)
                let paused = await waitForStatus(ratingKey: ratingKey, manager: downloadManager,
                                                 statusText: "paused", seconds: 15)
                let pausedProgress = DebugDownloadProbeSupport.observation(forRecordKey: ratingKey, in: downloadManager)
                log.notice("probe.paused reached=\(paused, privacy: .public) before=\(beforePause.progress, privacy: .public) pausedProgress=\(pausedProgress.progress, privacy: .public) bytes=\(pausedProgress.bytes, privacy: .public)")
                AppDiagnostics.record(.downloads, "probe.plex_download.paused", fields: [
                    "download_id": .identifier(ratingKey),
                    "reached": .bool(paused),
                    "progress_pct": .int(Int((pausedProgress.progress * 100).rounded())),
                    "bytes": .int(pausedProgress.bytes),
                ])
                if pauseOnly { return }
                downloadManager.retry(ratingKey: ratingKey)
                try? await Task.sleep(for: .milliseconds(500))
                let resumeStart = DebugDownloadProbeSupport.observation(forRecordKey: ratingKey, in: downloadManager)
                let afterResume = await DebugDownloadProbeSupport.observe(
                    recordKey: ratingKey, manager: downloadManager, seconds: observeSeconds,
                    backend: .plex, log: log, label: "post_resume")
                let resumedAtCheckpoint = pausedProgress.bytes > 0 && resumeStart.bytes >= pausedProgress.bytes
                let keptProgress = resumedAtCheckpoint
                    && afterResume.bytes >= pausedProgress.bytes
                    && afterResume.progress >= max(0, pausedProgress.progress * 0.95)
                log.notice("probe.resume_check keptProgress=\(keptProgress, privacy: .public) resumedAtCheckpoint=\(resumedAtCheckpoint, privacy: .public) paused=\(pausedProgress.progress, privacy: .public) after=\(afterResume.progress, privacy: .public) bytes=\(afterResume.bytes, privacy: .public)")
                AppDiagnostics.record(.downloads, "probe.plex_download.resume_check", fields: [
                    "download_id": .identifier(ratingKey),
                    "kept_progress": .bool(keptProgress),
                    "resumed_at_checkpoint": .bool(resumedAtCheckpoint),
                    "paused_pct": .int(Int((pausedProgress.progress * 100).rounded())),
                    "after_pct": .int(Int((afterResume.progress * 100).rounded())),
                    "paused_bytes": .int(pausedProgress.bytes),
                    "resume_start_bytes": .int(resumeStart.bytes),
                    "bytes": .int(afterResume.bytes),
                ])
            } else {
                await DebugDownloadProbeSupport.observe(
                    recordKey: ratingKey, manager: downloadManager, seconds: observeSeconds,
                    backend: .plex, log: log, label: "started")
            }
            if deleteAfterObserve {
                downloadManager.delete(ratingKey: ratingKey)
                log.notice("probe.deleted_after_observe ratingKey=\(ratingKey, privacy: .public)")
                AppDiagnostics.record(.downloads, "probe.plex_download.deleted", fields: [
                    "download_id": .identifier(ratingKey),
                ])
            }
        } catch {
            log.error("probe.fail error=\(DiagnosticRedactor.safeErrorSummary(error), privacy: .public)")
            AppDiagnostics.record(.downloads, "probe.plex_download.fail", fields: [
                "download_id": .identifier(ratingKey),
                "error": .error(error),
            ])
        }
    }

    private static func resolveItem(ratingKey: String?, query: String?, appModel: AppModel,
                                    server: URL, token: String) async throws -> MediaItem {
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let episodeTarget = parseEpisodeTarget(query)
            let searchQuery = episodeTarget?.show ?? query
            let req = PlexBrowseRequest.search(server: server, token: token, identity: appModel.identity, query: searchQuery)
            let response = try await appModel.client.send(req, as: HubsResponse.self)
            let matches = response.mediaContainer.hub.flatMap(\.metadata).filter { !$0.isContainer && !$0.isMusic }
            if let target = episodeTarget,
               let episode = matches.first(where: {
                   $0.type == "episode"
                   && ($0.grandparentTitle ?? "").localizedCaseInsensitiveCompare(target.show) == .orderedSame
                   && $0.parentIndex == target.season
                   && $0.index == target.episode
               }) {
                return try await fetchItem(ratingKey: episode.ratingKey, appModel: appModel, server: server, token: token)
            }
            let skinny = matches.first { $0.title.localizedCaseInsensitiveCompare(query) == .orderedSame }
                ?? matches.first { $0.title.localizedCaseInsensitiveContains(query) }
                ?? matches.first
            if let skinny {
                return try await fetchItem(ratingKey: skinny.ratingKey, appModel: appModel, server: server, token: token)
            }
            throw ProbeError.itemNotFound
        }
        guard let ratingKey, !ratingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProbeError.missingTarget
        }
        return try await fetchItem(ratingKey: ratingKey, appModel: appModel, server: server, token: token)
    }

    private static func parseEpisodeTarget(_ raw: String) -> (show: String, season: Int, episode: Int)? {
        let pattern = #"(?i)^\s*(.*?)\s+s(\d+)e(\d+)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges == 4,
              let showRange = Range(match.range(at: 1), in: raw),
              let seasonRange = Range(match.range(at: 2), in: raw),
              let episodeRange = Range(match.range(at: 3), in: raw),
              let season = Int(raw[seasonRange]),
              let episode = Int(raw[episodeRange]) else { return nil }
        let show = String(raw[showRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !show.isEmpty else { return nil }
        return (show, season, episode)
    }

    private static func logVersions(item: MediaItem) {
        let media = item.media ?? []
        log.notice("probe.versions count=\(media.count, privacy: .public)")
        AppDiagnostics.record(.downloads, "probe.plex_download.versions", fields: [
            "download_id": .identifier(item.ratingKey),
            "count": .int(media.count),
        ])
        for (idx, media) in media.enumerated() {
            let part = media.part.first
            let playable = OfflineDownloadDecision.existingVersionPlayableOffline(
                container: media.container ?? part?.container,
                videoCodec: media.videoCodec ?? part?.videoStreams.first?.codec)
            log.notice("probe.version index=\(idx, privacy: .public) playable=\(playable, privacy: .public) container=\((media.container ?? part?.container ?? "nil"), privacy: .public) width=\(media.width ?? 0, privacy: .public) height=\(media.height ?? 0, privacy: .public) bitrate=\(media.bitrate ?? 0, privacy: .public) size=\(part?.size ?? 0, privacy: .public)")
            AppDiagnostics.record(.downloads, "probe.plex_download.version", fields: [
                "download_id": .identifier(item.ratingKey),
                "index": .int(idx),
                "playable": .bool(playable),
                "container": .label(media.container ?? part?.container ?? "nil"),
                "width": .int(media.width ?? 0),
                "height": .int(media.height ?? 0),
                "bitrate": .int(media.bitrate ?? 0),
                "size_bytes": .int(part?.size ?? 0),
            ])
        }
    }

    private static func firstExistingVersionMediaIndex(item: MediaItem) -> Int? {
        for (idx, media) in (item.media ?? []).enumerated() where idx != 0 {
            let part = media.part.first
            if OfflineDownloadDecision.existingVersionPlayableOffline(
                container: media.container ?? part?.container,
                videoCodec: media.videoCodec ?? part?.videoStreams.first?.codec) {
                return idx
            }
        }
        return item.media?.indices.dropFirst().first
    }

    private static func probeRange(server: URL, token: String, identity: ClientIdentity,
                                   partKey: String, ratingKey: String) async {
        var req = URLRequest(url: OptimizeRequest.downloadURL(server: server, token: token, partKey: partKey))
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        do {
            // Header-only evidence. `data(for:)` buffers the entire response and a server that
            // ignores Range turns this 1 KiB check into a multi-gigabyte foreground download,
            // preventing the actual Phase-6 transfer from ever starting. Dropping AsyncBytes
            // without iterating cancels the body after URLSession has delivered the response.
            let (_, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges") ?? "nil"
            let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? "nil"
            let contentLength = http.value(forHTTPHeaderField: "Content-Length") ?? "nil"
            log.notice("probe.range status=\(http.statusCode, privacy: .public) acceptRanges=\(acceptRanges, privacy: .public) contentRange=\(contentRange, privacy: .public) contentLength=\(contentLength, privacy: .public)")
            AppDiagnostics.record(.downloads, "probe.plex_download.range", fields: [
                "download_id": .identifier(ratingKey),
                "status_code": .int(http.statusCode),
                "accept_ranges": .label(acceptRanges),
                "has_content_range": .bool(contentRange != "nil"),
                "content_length": .label(contentLength),
            ])
        } catch {
            log.error("probe.range_fail error=\(DiagnosticRedactor.safeErrorSummary(error), privacy: .public)")
            AppDiagnostics.record(.downloads, "probe.plex_download.range_fail", fields: [
                "download_id": .identifier(ratingKey),
                "error": .error(error),
            ])
        }
    }

    private static func fetchItem(ratingKey: String, appModel: AppModel,
                                  server: URL, token: String) async throws -> MediaItem {
        let req = PlexBrowseRequest.metadata(server: server, token: token,
                                             identity: appModel.identity, ratingKey: ratingKey)
        let response = try await appModel.client.send(req, as: MetadataResponse.self)
        if let item = response.mediaContainer.metadata.first { return item }
        throw ProbeError.itemNotFound
    }

    private static func optimizeReason(direct: Bool, part: Part?) -> String {
        if direct && !OfflineDownloadDecision.isLocallyPlayableOriginal(part: part) {
            return "container_not_playable"
        }
        return direct ? "not_original_eligible" : "needs_transcode"
    }

    private static func waitForStatus(ratingKey: String, manager: DownloadManager,
                                      statusText: String, seconds: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            let status = DebugDownloadProbeSupport.observation(forRecordKey: ratingKey, in: manager).status
            if status == statusText { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return DebugDownloadProbeSupport.observation(forRecordKey: ratingKey, in: manager).status == statusText
    }

    private static func waitForMissingRecord(ratingKey: String, manager: DownloadManager,
                                             seconds: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if !manager.records.contains(where: { $0.ratingKey == ratingKey }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !manager.records.contains(where: { $0.ratingKey == ratingKey })
    }

    private enum ProbeError: Error {
        case missingTarget
        case itemNotFound
    }
}
#endif
