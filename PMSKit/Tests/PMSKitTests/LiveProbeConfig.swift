import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Shared opt-in config for Plex live probes.
///
/// Centralizes the boilerplate every `Live*Probe` repeats: parse `PLEX_LIVE_SERVER` /
/// `PLEX_LIVE_TOKEN`, build the standard `ClientIdentity`, expose common env accessors, and return
/// nil (→ the probe no-ops with a skip line) when creds are absent. This keeps plain `swift test`
/// and CI hermetic.
struct LiveProbeConfig {
    let server: URL
    let token: String
    let identity: ClientIdentity
    let env: [String: String]

    /// Returns nil when `PLEX_LIVE_SERVER` / `PLEX_LIVE_TOKEN` are missing — the caller prints a
    /// skip line and returns, so nothing hits the network. `deviceName` lets each probe keep its
    /// own label in Plex's device list while still sharing this env-parse + identity build.
    init?(_ env: [String: String] = ProcessInfo.processInfo.environment,
          deviceName: String = "Labstream Live Probe") {
        guard let serverString = env["PLEX_LIVE_SERVER"], let server = URL(string: serverString),
              let token = env["PLEX_LIVE_TOKEN"], !token.isEmpty
        else { return nil }
        self.server = server
        self.token = token
        self.env = env
        self.identity = ClientIdentity(
            clientIdentifier: env["PLEX_LIVE_CLIENT_ID"] ?? "labstream-live-probe",
            product: "Labstream",
            version: "0.1.0",
            deviceName: deviceName)
    }

    func envString(_ key: String) -> String? {
        guard let value = env[key], !value.isEmpty else { return nil }
        return value
    }

    func envInt(_ key: String) -> Int? {
        env[key].flatMap(Int.init)
    }

    func envInt(_ key: String, default fallback: Int) -> Int {
        envInt(key) ?? fallback
    }

    func envDouble(_ key: String, default fallback: Double) -> Double {
        env[key].flatMap(Double.init) ?? fallback
    }

    static func metadataPath(_ raw: String) -> String {
        raw.hasPrefix("/") ? raw : "/library/metadata/\(raw)"
    }

    static func ratingKey(_ raw: String) -> String {
        raw.split(separator: "/").last.map(String.init) ?? raw
    }

    var metadataKey: String? { envString("PLEX_LIVE_METADATA_KEY") }
    var maxVideoBitrateKbps: Int { envInt("PLEX_LIVE_MAX_KBPS", default: 200_000) }
    var mediaIndex: Int { envInt("PLEX_LIVE_MEDIA_INDEX", default: 0) }
    var partIndex: Int { envInt("PLEX_LIVE_PART_INDEX", default: 0) }

    func plexRequest(path: String, method: String = "GET", query: [URLQueryItem] = []) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent(path),
                    method: method,
                    queryItems: query,
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    func redact(_ string: String) -> String {
        Self.redact(string, token: token, server: server)
    }

    /// Redact the token, the live `scheme://host[:port]`, and any credential query value from a
    /// string before logging it. The repo is public — log the URL shape (path + query keys), never
    /// the real host or any credential.
    ///
    /// This is the single source of truth for probe scrubbing — every `Live*Probe` (Plex AND Emby)
    /// routes log output through it, so tightening the scrub here covers all of them at once.
    /// `credentialKeys` defaults to both backends' token query params so one impl serves both.
    static func redact(_ string: String, token: String, server: URL,
                       credentialKeys: [String] = [
                        "X-Plex-Token", "api_key",
                        "DeviceId", "MediaSourceId", "PlaySessionId", "UserId",
                       ]) -> String {
        var out = string
        if !token.isEmpty {
            out = out.replacingOccurrences(of: token, with: "<redacted-token>")
        }
        if let host = server.host {
            if let scheme = server.scheme {
                let port = server.port.map { ":\($0)" } ?? ""
                // Case-insensitive so a differently-cased host in a logged URL is still scrubbed.
                out = out.replacingOccurrences(of: "\(scheme)://\(host)\(port)", with: "<server>",
                                               options: [.caseInsensitive])
            }
            out = out.replacingOccurrences(of: host, with: "<host>", options: [.caseInsensitive])
        }
        for key in credentialKeys {
            let escaped = NSRegularExpression.escapedPattern(for: key)
            out = out.replacingOccurrences(of: "(?i)(\(escaped)=)[^&\\s\"]+",
                                           with: "$1<redacted>", options: .regularExpression)
        }
        // Server-relative playback URLs can still carry raw item ids in path segments even after
        // the host and query identifiers are scrubbed (for example `/emby/videos/<item>/...`).
        // Keep the route shape, not the live media/user id.
        out = out.replacingOccurrences(
            of: #"(?i)(/(?:videos|items|users|library/metadata|photo/:/transcode)/)[^/?#\s"]+"#,
            with: "$1<id>",
            options: .regularExpression)
        return out
    }
}

/// Shared opt-in config for Emby and Jellyfin live probes.
struct LiveMediaBrowserConfig {
    let server: URL
    let token: String
    let userId: String
    let itemId: String
    let maxStreamingBitrate: Int
    let maxStaticBitrate: Int
    let timelineOffsetTicks: Int?
    let allowsTimelineWrite: Bool
    let requestedMediaSourceId: String?
    let device: String
    let deviceId: String

    var embyIdentity: EmbyClientIdentity {
        EmbyClientIdentity(client: "Labstream", device: device, deviceId: deviceId, version: "0.1.0")
    }

    var jellyfinIdentity: JellyfinClientIdentity {
        JellyfinClientIdentity(client: "Labstream", device: device, deviceId: deviceId, version: "0.1.0")
    }

    func redact(_ string: String) -> String {
        LiveProbeConfig.redact(string, token: token, server: server)
    }

    static func emby(
        device: String = "Apple Vision Pro",
        defaultDeviceId: String = "labstream-emby-live-probe",
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> LiveMediaBrowserConfig? {
        guard let serverString = env["EMBY_LIVE_SERVER"],
              let server = try? EmbyServerURL.normalized(serverString),
              let token = env["EMBY_LIVE_TOKEN"], !token.isEmpty,
              let userId = env["EMBY_LIVE_USER_ID"], !userId.isEmpty,
              let itemId = env["EMBY_LIVE_ITEM_ID"], !itemId.isEmpty
        else { return nil }
        let maxStreamingBitrate = env["EMBY_LIVE_MAX_BITRATE"].flatMap(Int.init) ?? 200_000_000
        return LiveMediaBrowserConfig(
            server: server,
            token: token,
            userId: userId,
            itemId: itemId,
            maxStreamingBitrate: maxStreamingBitrate,
            maxStaticBitrate: env["EMBY_LIVE_MAX_STATIC_BITRATE"].flatMap(Int.init) ?? maxStreamingBitrate,
            timelineOffsetTicks: env["EMBY_LIVE_TIMELINE_OFFSET_SECONDS"]
                .flatMap(Int.init)
                .map { max(0, $0) * 10_000_000 },
            allowsTimelineWrite: env["EMBY_LIVE_ALLOW_TIMELINE_WRITE"] == "1",
            requestedMediaSourceId: env["EMBY_LIVE_MEDIA_SOURCE_ID"].flatMap { $0.isEmpty ? nil : $0 },
            device: device,
            deviceId: env["EMBY_LIVE_DEVICE_ID"] ?? defaultDeviceId)
    }

    static func jellyfin(
        device: String = "Apple Vision Pro",
        defaultDeviceId: String = "labstream-jellyfin-live-probe",
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> LiveMediaBrowserConfig? {
        guard let serverString = env["JELLYFIN_SERVER_URL"],
              let server = try? JellyfinServerURL.normalized(serverString),
              let token = env["JELLYFIN_ACCESS_TOKEN"], !token.isEmpty,
              let userId = env["JELLYFIN_USER_ID"], !userId.isEmpty,
              let itemId = env["JELLYFIN_LIVE_ITEM_ID"], !itemId.isEmpty
        else { return nil }
        return LiveMediaBrowserConfig(
            server: server,
            token: token,
            userId: userId,
            itemId: itemId,
            maxStreamingBitrate: 200_000_000,
            maxStaticBitrate: 200_000_000,
            timelineOffsetTicks: env["JELLYFIN_LIVE_TIMELINE_OFFSET_SECONDS"]
                .flatMap(Int.init)
                .map { max(0, $0) * 10_000_000 },
            allowsTimelineWrite: env["JELLYFIN_LIVE_ALLOW_TIMELINE_WRITE"] == "1",
            requestedMediaSourceId: nil,
            device: device,
            deviceId: env["JELLYFIN_LIVE_DEVICE_ID"] ?? defaultDeviceId)
    }
}

/// Shared transport for opt-in live probes. It deliberately returns only response status and
/// bytes so probe logs can stay shape-only and avoid printing request URLs/headers by accident.
struct LiveProbeTransport {
    func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? -1)
    }
}

/// Shared safe formatting for live probes. Any raw server/user/media labels should pass through
/// here before printing to public terminal logs.
enum LiveProbeLogger {
    static func serverNameSummary(_ serverName: String?) -> String {
        guard let serverName, !serverName.isEmpty else { return "nil" }
        return "set(sig=\(DiagnosticRedactor.stableIdentifier(for: serverName)))"
    }

    static func idPresence(_ value: String?) -> String {
        (value?.isEmpty == false) ? "<set>" : "nil"
    }
}

/// Chunk-based `URLSessionDataDelegate` observer shared by long-running download/keepalive live
/// probes. Counts whole `Data` chunks without persisting media bytes and supports deterministic
/// completion awaiting.
final class LiveStreamObserver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Completion: Sendable, Equatable {
        case finished
        case cancelled
        case failed(domain: String, code: Int)

        var label: String {
            switch self {
            case .finished: "eof"
            case .cancelled: "cancelled"
            case .failed(let domain, let code): "error_\(domain)_\(code)"
            }
        }
    }

    struct Snapshot: Sendable {
        let statusCode: Int?
        let contentType: String?
        let bytes: Int
        let completion: Completion?
    }

    private let lock = NSLock()
    private var _statusCode: Int?
    private var _contentType: String?
    private var _byteCount = 0
    private var _completion: Completion?
    private var completionWaiters: [CheckedContinuation<Completion, Never>] = []

    var bytes: Int { lock.lock(); defer { lock.unlock() }; return _byteCount }
    var statusCode: Int? { lock.lock(); defer { lock.unlock() }; return _statusCode }
    var completion: Completion? { lock.lock(); defer { lock.unlock() }; return _completion }
    var completionLabel: String { completion?.label ?? "none" }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        if let http = response as? HTTPURLResponse {
            _statusCode = http.statusCode
            _contentType = http.value(forHTTPHeaderField: "Content-Type")
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        _byteCount += data.count
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Completion
        if let nsError = error as NSError? {
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                outcome = .cancelled
            } else {
                outcome = .failed(domain: nsError.domain, code: nsError.code)
            }
        } else {
            outcome = .finished
        }

        lock.lock()
        if _completion == nil { _completion = outcome }
        let finalOutcome = _completion ?? outcome
        let waiters = completionWaiters
        completionWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume(returning: finalOutcome) }
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(statusCode: _statusCode, contentType: _contentType,
                        bytes: _byteCount, completion: _completion)
    }

    func waitForCompletion() async -> Completion {
        if let completion = snapshot().completion { return completion }
        return await withCheckedContinuation { continuation in
            lock.lock()
            if let completion = _completion {
                lock.unlock()
                continuation.resume(returning: completion)
            } else {
                completionWaiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// Shared Phase 3D/4A browse + real-PlaybackInfo timeline + mandatory restoration probe runner
/// shared by `LiveEmbyProbeTests` and `LiveJellyfinBrowseTimelineProbeTests`.
struct LiveMediaBrowserBrowseTimelineRunner {
    enum Backend {
        case emby
        case jellyfin

        var logPrefix: String {
            switch self {
            case .emby: "EMBY-SHARED"
            case .jellyfin: "JELLYFIN"
            }
        }

        var displayName: String {
            switch self {
            case .emby: "Emby"
            case .jellyfin: "Jellyfin"
            }
        }

        var missingCredsHint: String {
            switch self {
            case .emby: "EMBY_LIVE_SERVER / EMBY_LIVE_TOKEN / EMBY_LIVE_USER_ID / EMBY_LIVE_ITEM_ID"
            case .jellyfin: "JELLYFIN_SERVER_URL / JELLYFIN_ACCESS_TOKEN / JELLYFIN_USER_ID / JELLYFIN_LIVE_ITEM_ID"
            }
        }

        var timelineWriteHint: String {
            switch self {
            case .emby: "EMBY_LIVE_ALLOW_TIMELINE_WRITE=1 and EMBY_LIVE_TIMELINE_OFFSET_SECONDS"
            case .jellyfin: "JELLYFIN_LIVE_ALLOW_TIMELINE_WRITE=1 and JELLYFIN_LIVE_TIMELINE_OFFSET_SECONDS"
            }
        }
    }

    enum ProbeFailure: Error {
        case badHTTP
        case invalidFixture
        case resumeReadback
        case restoration
        case targetSessionCleanup
    }

    private struct TimelineSequenceFailure: Error {
        let playingAccepted: Bool
        let stoppedAccepted: Bool
        let errorType: String
    }

    let backend: Backend
    let transport = LiveProbeTransport()

    func run(_ cfg: LiveMediaBrowserConfig?) async throws {
        guard let cfg else {
            print(">>> \(backend.logPrefix) VERDICT: SKIP — set \(backend.missingCredsHint) to run.")
            return
        }

        try await proveBrowse(cfg)
        print(">>> \(backend.logPrefix) [browse] VERDICT: PASS — shared views/items/metadata wrappers decoded live responses.")

        let (originalTicks, durationTicks) = try await fetchItemTiming(cfg)
        guard cfg.allowsTimelineWrite, let targetTicks = cfg.timelineOffsetTicks else {
            print(">>> \(backend.logPrefix) VERDICT: SKIP — timeline acceptance mutates a TEST ACCOUNT; set \(backend.timelineWriteHint).")
            return
        }
        guard targetTicks != originalTicks,
              let duration = durationTicks,
              targetTicks >= 30 * 10_000_000,
              targetTicks < duration * 8 / 10 else {
            Issue.record("\(backend.displayName) timeline offset must be distinct, at least 30 seconds, and below 80% of the configured test item")
            throw ProbeFailure.invalidFixture
        }

        let targetPlayback = try await negotiatePlayback(cfg, startTimeTicks: targetTicks)
        var primaryError: (any Error)?
        do {
            try await reportTimeline(positionTicks: targetTicks, playback: targetPlayback, cfg: cfg)
            let observed = try await waitForPosition(targetTicks, cfg: cfg)
            let readbackMatched = observed == targetTicks
            #expect(readbackMatched, "\(backend.displayName) resume readback did not observe the requested test offset")
            if !readbackMatched { throw ProbeFailure.resumeReadback }
        } catch let sequenceFailure as TimelineSequenceFailure {
            if sequenceFailure.playingAccepted && !sequenceFailure.stoppedAccepted {
                do {
                    try await stopFailedTargetSession(positionTicks: targetTicks,
                                                      playback: targetPlayback,
                                                      cfg: cfg)
                } catch {
                    Issue.record("\(backend.displayName) failed-target session cleanup was not accepted; server session cleanup requires manual verification")
                    primaryError = ProbeFailure.targetSessionCleanup
                }
            }
            if primaryError == nil { primaryError = sequenceFailure }
        } catch {
            primaryError = error
        }

        // Restoration is mandatory even when the target request or readback failed. Never suppress
        // a restoration error: the operator must know the TEST ACCOUNT may retain the probe offset.
        do {
            let restorePlayback = try await negotiatePlayback(cfg, startTimeTicks: originalTicks)
            try await reportTimeline(positionTicks: originalTicks,
                                     playback: restorePlayback,
                                     cfg: cfg,
                                     label: "restore")
            let restored = try await waitForPosition(originalTicks, cfg: cfg)
            let restoreMatched = restored == originalTicks
            #expect(restoreMatched, "\(backend.displayName) probe did not restore the original resume offset")
            if !restoreMatched { throw ProbeFailure.restoration }
        } catch {
            Issue.record("\(backend.displayName) TEST ACCOUNT resume restoration failed; manual verification is required")
            throw ProbeFailure.restoration
        }

        if let primaryError { throw primaryError }
        print(">>> \(backend.logPrefix) VERDICT: PASS — shared browse and real-PlaybackInfo timeline requests passed 2xx, resume readback, and verified restoration.")
    }

    private func proveBrowse(_ cfg: LiveMediaBrowserConfig) async throws {
        let viewsRequest: URLRequest = switch backend {
        case .emby:
            try EmbyLibrary.userViewsRequest(server: cfg.server, token: cfg.token,
                                             identity: cfg.embyIdentity, userId: cfg.userId)
        case .jellyfin:
            try JellyfinLibrary.userViewsRequest(server: cfg.server, token: cfg.token,
                                                 identity: cfg.jellyfinIdentity, userId: cfg.userId)
        }
        let (viewsData, viewsStatus) = try await transport.send(viewsRequest)
        print(">>> \(backend.logPrefix) [views] HTTP \(viewsStatus), \(viewsData.count) bytes")
        let views2xx = (200..<300).contains(viewsStatus)
        #expect(views2xx, "\(backend.displayName) views expected 2xx")
        guard views2xx else { throw ProbeFailure.badHTTP }
        let hasViews: Bool = switch backend {
        case .emby:
            !(try JSONDecoder().decode(MediaBrowserUserViewsResponse<EmbyFlavor>.self, from: viewsData)).items.isEmpty
        case .jellyfin:
            !(try JSONDecoder().decode(MediaBrowserUserViewsResponse<JellyfinFlavor>.self, from: viewsData)).items.isEmpty
        }
        #expect(hasViews, "\(backend.displayName) test account should expose at least one user view")
        guard hasViews else { throw ProbeFailure.invalidFixture }

        let itemsRequest: URLRequest = switch backend {
        case .emby:
            try EmbyLibrary.itemsRequest(server: cfg.server, token: cfg.token,
                                         identity: cfg.embyIdentity, userId: cfg.userId,
                                         recursive: true, limit: 5,
                                         includeItemTypes: "Movie,Episode,Video")
        case .jellyfin:
            try JellyfinLibrary.itemsRequest(server: cfg.server, token: cfg.token,
                                             identity: cfg.jellyfinIdentity, userId: cfg.userId,
                                             recursive: true, limit: 5,
                                             includeItemTypes: "Movie,Episode,Video")
        }
        let (itemsData, itemsStatus) = try await transport.send(itemsRequest)
        print(">>> \(backend.logPrefix) [items] HTTP \(itemsStatus), \(itemsData.count) bytes")
        let items2xx = (200..<300).contains(itemsStatus)
        #expect(items2xx, "\(backend.displayName) items expected 2xx")
        guard items2xx else { throw ProbeFailure.badHTTP }
        let mappingComplete: Bool
        switch backend {
        case .emby:
            let page = try EmbyItemsResponse.decode(from: itemsData)
            mappingComplete = !page.items.isEmpty && page.items.compactMap { $0.toMediaItem() }.count == page.items.count
        case .jellyfin:
            let page = try JellyfinItemsResponse.decode(from: itemsData)
            mappingComplete = !page.items.isEmpty && page.items.compactMap { $0.toMediaItem() }.count == page.items.count
        }
        #expect(mappingComplete, "\(backend.displayName) requested video rows should all map to MediaItem")
        guard mappingComplete else { throw ProbeFailure.invalidFixture }

        _ = try await fetchItemTiming(cfg)
    }

    private func fetchItemTiming(_ cfg: LiveMediaBrowserConfig) async throws -> (positionTicks: Int, durationTicks: Int?) {
        let request: URLRequest = switch backend {
        case .emby:
            try EmbyLibrary.itemRequest(server: cfg.server, token: cfg.token,
                                        identity: cfg.embyIdentity, userId: cfg.userId,
                                        itemId: cfg.itemId)
        case .jellyfin:
            try JellyfinLibrary.itemRequest(server: cfg.server, token: cfg.token,
                                            identity: cfg.jellyfinIdentity, userId: cfg.userId,
                                            itemId: cfg.itemId)
        }
        let (data, status) = try await transport.send(request)
        print(">>> \(backend.logPrefix) [metadata] HTTP \(status), \(data.count) bytes")
        let succeeded = (200..<300).contains(status)
        #expect(succeeded, "\(backend.displayName) metadata expected 2xx")
        guard succeeded else { throw ProbeFailure.badHTTP }
        switch backend {
        case .emby:
            let dto = try JSONDecoder().decode(EmbyBaseItemDto.self, from: data)
            return (dto.userData?.playbackPositionTicks ?? 0, dto.runTimeTicks)
        case .jellyfin:
            let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: data)
            return (dto.userData?.playbackPositionTicks ?? 0, dto.runTimeTicks)
        }
    }

    private func negotiatePlayback(_ cfg: LiveMediaBrowserConfig,
                                   startTimeTicks: Int) async throws -> MediaBrowserPlaybackOpenResult {
        let request: URLRequest = switch backend {
        case .emby:
            try EmbyPlayback.playbackInfoRequest(server: cfg.server, token: cfg.token,
                                                 identity: cfg.embyIdentity, userId: cfg.userId,
                                                 itemId: cfg.itemId, startTimeTicks: startTimeTicks,
                                                 maxStreamingBitrate: cfg.maxStreamingBitrate)
        case .jellyfin:
            try JellyfinPlayback.playbackInfoRequest(server: cfg.server, token: cfg.token,
                                                     identity: cfg.jellyfinIdentity, itemId: cfg.itemId,
                                                     userId: cfg.userId, startTimeTicks: startTimeTicks,
                                                     maxStreamingBitrate: cfg.maxStreamingBitrate)
        }
        let (data, status) = try await transport.send(request)
        print(">>> \(backend.logPrefix) [playbackInfo] HTTP \(status), \(data.count) bytes")
        let succeeded = (200..<300).contains(status)
        #expect(succeeded, "\(backend.displayName) PlaybackInfo expected 2xx")
        guard succeeded else { throw ProbeFailure.badHTTP }
        switch backend {
        case .emby:
            let response = try EmbyPlaybackInfoResponse.decode(from: data)
            return try EmbyPlayback.resolveMediaBrowserStream(
                response: response, server: cfg.server, identity: cfg.embyIdentity,
                token: cfg.token, userId: cfg.userId, itemId: cfg.itemId,
                startTimeTicks: startTimeTicks, maxVideoBitrate: cfg.maxStreamingBitrate)
        case .jellyfin:
            let response = try JellyfinPlaybackInfoResponse.decode(from: data)
            return try JellyfinPlayback.resolveMediaBrowserStream(
                response: response, server: cfg.server, identity: cfg.jellyfinIdentity,
                token: cfg.token, itemId: cfg.itemId,
                startTimeTicks: startTimeTicks, maxVideoBitrate: cfg.maxStreamingBitrate)
        }
    }

    private func timelineRequests(positionTicks: Int,
                                  playback: MediaBrowserPlaybackOpenResult,
                                  cfg: LiveMediaBrowserConfig) throws -> [(String, URLRequest)] {
        switch backend {
        case .emby:
            return try [
                ("playing", EmbyPlayback.playingRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks)),
                ("progress", EmbyPlayback.progressRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks, isPaused: false)),
                ("paused", EmbyPlayback.progressRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks, isPaused: true)),
                ("stopped", EmbyPlayback.stoppedRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks)),
            ]
        case .jellyfin:
            return try [
                ("playing", JellyfinPlayback.playingRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.jellyfinIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks)),
                ("progress", JellyfinPlayback.progressRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.jellyfinIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks, isPaused: false)),
                ("paused", JellyfinPlayback.progressRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.jellyfinIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks, isPaused: true)),
                ("stopped", JellyfinPlayback.stoppedRequest(
                    server: cfg.server, token: cfg.token, identity: cfg.jellyfinIdentity,
                    userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                    playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                    positionTicks: positionTicks)),
            ]
        }
    }

    private func reportTimeline(positionTicks: Int,
                                playback: MediaBrowserPlaybackOpenResult,
                                cfg: LiveMediaBrowserConfig,
                                label: String = "timeline") async throws {
        let requests = try timelineRequests(positionTicks: positionTicks, playback: playback, cfg: cfg)
        var playingAccepted = false
        var stoppedAccepted = false
        for (event, request) in requests {
            do {
                let (_, status) = try await transport.send(request)
                print(">>> \(backend.logPrefix) [\(label).\(event)] HTTP \(status)")
                let succeeded = (200..<300).contains(status)
                #expect(succeeded, "\(backend.displayName) timeline event expected 2xx")
                guard succeeded else {
                    throw TimelineSequenceFailure(playingAccepted: playingAccepted,
                                                  stoppedAccepted: stoppedAccepted,
                                                  errorType: "http")
                }
                if event == "playing" { playingAccepted = true }
                if event == "stopped" { stoppedAccepted = true }
            } catch let failure as TimelineSequenceFailure {
                throw failure
            } catch {
                throw TimelineSequenceFailure(playingAccepted: playingAccepted,
                                              stoppedAccepted: stoppedAccepted,
                                              errorType: String(reflecting: type(of: error)))
            }
        }
    }

    private func stopFailedTargetSession(positionTicks: Int,
                                         playback: MediaBrowserPlaybackOpenResult,
                                         cfg: LiveMediaBrowserConfig) async throws {
        let request: URLRequest = switch backend {
        case .emby:
            try EmbyPlayback.stoppedRequest(
                server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
                userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                positionTicks: positionTicks)
        case .jellyfin:
            try JellyfinPlayback.stoppedRequest(
                server: cfg.server, token: cfg.token, identity: cfg.jellyfinIdentity,
                userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                positionTicks: positionTicks)
        }
        let (_, status) = try await transport.send(request)
        print(">>> \(backend.logPrefix) [target-cleanup.stopped] HTTP \(status)")
        let succeeded = (200..<300).contains(status)
        #expect(succeeded, "\(backend.displayName) failed-target Stopped cleanup expected 2xx")
        guard succeeded else { throw ProbeFailure.targetSessionCleanup }
    }

    private func waitForPosition(_ expected: Int, cfg: LiveMediaBrowserConfig) async throws -> Int {
        var observed = -1
        for attempt in 0..<8 {
            observed = try await fetchItemTiming(cfg).positionTicks
            if observed == expected { return observed }
            if attempt < 7 { try await Task.sleep(for: .milliseconds(500)) }
        }
        return observed
    }
}
