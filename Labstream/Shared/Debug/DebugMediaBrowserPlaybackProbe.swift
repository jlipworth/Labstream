#if DEBUG
import Foundation
import os
import PMSKit

private protocol PlaybackProbeService: MediaBrowserBrowseFacade {
    func metadata(itemId: String) async throws -> MediaItem
    func probeSourceBinding(itemId: String) async throws -> Data
}

extension JellyfinBrowseService: PlaybackProbeService {}
extension EmbyBrowseService: PlaybackProbeService {}

/// Use the requested backend's restored session and the same playback path as Detail.
@MainActor
enum DebugMediaBrowserPlaybackProbe {
    static func runIfRequested(appModel: AppModel) async {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--vp-probe-jellyfin-playback") {
            await DebugPlaybackProbeSupport.withTemporaryDiagnosticsEnabled {
                await run(arguments, appModel: appModel, backend: .jellyfin,
                          service: JellyfinBrowseService(appModel: appModel), fields: JellyfinLibrary.fullItemFields)
            }
        }
        if arguments.contains("--vp-probe-emby-playback") {
            await DebugPlaybackProbeSupport.withTemporaryDiagnosticsEnabled {
                await run(arguments, appModel: appModel, backend: .emby,
                          service: EmbyBrowseService(appModel: appModel), fields: EmbyLibrary.fullItemFields)
            }
        }
    }

    private static func run(_ arguments: [String], appModel: AppModel, backend: MediaBackendKind,
                            service: some PlaybackProbeService, fields: String) async {
        let log = Logger(subsystem: "org.labstream.Labstream", category: backend.displayName + "Probe")
        let name = backend.rawValue
        guard let options = DebugPlaybackProbeSupport.launchOptions(from: arguments,
                                                                    defaultBitrateKbps: 0) else {
            log.error("probe.fail reason=missing_probe_query")
            DebugPlaybackScenario.blocked(arguments, reason: .invalidOptions)
            DebugPlaybackProbeSupport.recordMissingQuery(eventName: "probe.\(name).fail")
            return
        }
        guard DebugPlaybackScenario.admitted(arguments, bitrateKbps: options.bitrateKbps) else { return }
        guard DebugPlaybackProbeSupport.prepareSourceBindingDiscovery(backend: name, arguments: arguments) else {
            DebugPlaybackScenario.blocked(arguments, reason: .evidenceUnavailable)
            return
        }
        let query = options.query
        let bitrateKbps = options.bitrateKbps
        let seekMs = options.seekMs

        let querySummary = DebugPlaybackProbeSupport.querySummary(query)
        log.notice("probe.start backend=\(appModel.activeBackend.rawValue, privacy: .public) query=\(querySummary, privacy: .public) bitrate_kbps=\(bitrateKbps, privacy: .public) seek_ms=\(seekMs, privacy: .public)")
        AppDiagnostics.record(.playback, "probe.\(name).start", fields: DebugPlaybackProbeSupport.startFields(
            backend: appModel.activeBackend.rawValue,
            query: query,
            bitrateKbps: bitrateKbps,
            seekMs: seekMs
        ))

        guard appModel.activeBackend == backend, appModel.isBrowseReady else {
            log.error("probe.fail reason=not_\(name, privacy: .public)_or_not_ready")
            DebugPlaybackScenario.blocked(arguments, reason: .missingAuth)
            return
        }

        var scenarioOwnsCleanup = false
        do {
            let item = try await resolveItem(query: query, service: service, fields: fields,
                expectedItemID: DebugLaunchArguments.value(after: "--vp-probe-expected-item-id", in: arguments))
            let detailed = try await service.metadata(itemId: item.ratingKey)
            if arguments.contains("--vp-probe-discover-source") {
                let sourceData = try await service.probeSourceBinding(itemId: detailed.ratingKey)
                if try DebugPlaybackProbeSupport.exportSourceBindingIfRequested(detailed, backend: name,
                    arguments: arguments, sourceData: sourceData) { return }
            }
            let mediaIndex = DebugLaunchArguments.intValue(after: "--vp-probe-media-index", in: arguments) ?? 0
            guard detailed.media?.indices.contains(mediaIndex) == true else {
                throw DebugPlaybackScenario.Blocked(reason: .invalidOptions)
            }
            for (flag, actual) in [
                ("--vp-probe-expected-item-id", Optional(detailed.ratingKey)),
                ("--vp-probe-expected-source-id", MediaBrowserPlaybackPreferencePolicy.mediaSourceID(for: detailed, mediaIndex: mediaIndex))
            ] where arguments.contains(flag) {
                guard PlaybackProbeSelection.matchesExpectedIdentity(
                    DebugLaunchArguments.value(after: flag, in: arguments), actual: actual) else {
                    throw DebugPlaybackScenario.Blocked(reason: .invalidOptions)
                }
            }
            log.notice("probe.item_resolved type=\(detailed.type, privacy: .public) duration_ms=\(detailed.duration ?? 0, privacy: .public) chapters=\((detailed.chapters?.count ?? 0), privacy: .public)")

            let opened = try await DetailPlaybackLauncher.open(item: detailed,
                                                               backend: backend,
                                                               appModel: appModel,
                                                               mediaIndex: mediaIndex,
                                                               maxVideoBitrateKbps: bitrateKbps)
            let playback = DetailPlaybackLauncher.playbackController(
                remote: opened.playback,
                item: detailed,
                appModel: appModel,
                maxVideoBitrateKbps: bitrateKbps,
                qualityDefaultsKey: appModel.activeStreamingQualityDefaultsKey)
            scenarioOwnsCleanup = true
            try await DebugPlaybackScenario.run(playback, options: options, arguments: arguments,
                backendIsCurrent: { appModel.activeBackend == backend && appModel.isBrowseReady }, log: log)
            log.notice("probe.pass scenario_completed=true")
        } catch {
            if !scenarioOwnsCleanup { DebugPlaybackScenario.blocked(arguments, reason: .playbackFailed) }
            log.error("probe.fail error=\(DiagnosticRedactor.safeErrorSummary(error), privacy: .public)")
            AppDiagnostics.record(.playback, "probe.\(name).fail", fields: [
                "error": .error(error),
            ])
        }
    }

    private static func resolveItem(query: String, service: some PlaybackProbeService, fields: String,
                                    expectedItemID: String?) async throws -> MediaItem {
        let items = try await service.browseCore().items(MediaBrowserItemsQuery(
            parentID: nil, recursive: true, limit: 20, searchTerm: query,
            includeItemTypes: "Movie,Episode", fields: fields))
        let playable = items.filter { !$0.isContainer && !$0.isMusic }
        if let index = PlaybackProbeSelection.mediaBrowserItemIndex(
            items: playable, query: query, expectedItemID: expectedItemID) {
            return playable[index]
        }
        throw DebugPlaybackProbeSupport.ProbeError.itemNotFound(query)
    }
}
#endif
