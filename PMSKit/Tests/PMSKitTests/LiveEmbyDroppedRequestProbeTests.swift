import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Drops a few Emby reads, then sends a download's `PlaybackInfo`, and counts how often Emby answers
/// HTTP 500 because of it (#737). Search and item details are measured the same way (#709). This
/// stresses the server, so it is opt-in: set `EMBY_LIVE_DROP_SECONDS` (30 finds several failures)
/// and prefer an Emby server nobody else is testing against.
///
///   set -a; source EMBY-ENV-FILE; set +a
///   EMBY_LIVE_DROP_SECONDS=30 swift test --package-path PMSKit --filter LiveEmbyDroppedRequestProbe
@Suite(.serialized)
struct LiveEmbyDroppedRequestProbeTests {
    private actor Tally {
        private(set) var statuses: [Int] = []
        func add(_ status: Int) { statuses.append(status) }
        func take() -> [Int] {
            defer { statuses = [] }
            return statuses
        }
    }

    @Test func aDownloadAsksOnceMoreWhenEmbyFailsIt() async throws {
        guard let cfg = LiveMediaBrowserConfig.emby(),
              let seconds = ProcessInfo.processInfo.environment["EMBY_LIVE_DROP_SECONDS"].flatMap(Double.init),
              seconds > 0 else {
            print(">>> EMBY-DROP VERDICT: SKIP — set EMBY_LIVE_* and EMBY_LIVE_DROP_SECONDS")
            return
        }
        let request = try EmbyPlayback.downloadPlaybackInfoRequest(
            server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
            userId: cfg.userId, itemId: cfg.itemId, maxStaticBitrate: cfg.maxStaticBitrate)
        let tally = Tally()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let executor = MediaBrowserRequestExecutor { request in
            let (data, response) = try await session.serverData(for: request)
            await tally.add((response as? HTTPURLResponse)?.statusCode ?? 0)
            return (data, response)
        }

        let busyBefore = try await busySessions(cfg)
        var tries = 0, firstFailures = 0, finalFailures = 0
        var playSessions: Set<String> = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try await dropReads(cfg)
            tries += 1
            do {
                let data = try await executor.sendRepeatingServerError(request)
                let decision = try EmbyPlayback.downloadDecision(response: .decode(from: data),
                                                                 preferredMediaSourceId: nil)
                #expect(playSessions.insert(decision.playSessionId).inserted, "each answer owns its own play session")
            } catch MediaBrowserRequestError.httpStatus {
                finalFailures += 1
            }
            let statuses = await tally.take()
            if statuses.first == 500 { firstFailures += 1 }
            #expect(statuses.count == (statuses.first == 500 ? 2 : 1))
        }
        let busy = try await busySessions(cfg) - busyBefore
        print(">>> EMBY-DROP tries=\(tries) failedWithoutRepeat=\(firstFailures) failedWithRepeat=\(finalFailures) busySessions=\(busy)")
        if firstFailures == 0 { print(">>> EMBY-DROP VERDICT: INCONCLUSIVE — Emby failed no request; run it longer") }
        #expect(Self.isRare(finalFailures, of: firstFailures))
        #expect(busy <= 0, "no request may leave a playing or transcoding session behind")
    }

    enum Screen: String, CaseIterable, Sendable { case search, details }

    /// Changing the search text drops one search per library. Opening another page drops its reads.
    @Test(arguments: Screen.allCases)
    func aBrowseReadAsksOnceMoreWhenEmbyFailsIt(screen: Screen) async throws {
        guard let cfg = LiveMediaBrowserConfig.emby(),
              let seconds = ProcessInfo.processInfo.environment["EMBY_LIVE_DROP_SECONDS"].flatMap(Double.init),
              seconds > 0 else {
            print(">>> EMBY-DROP VERDICT: SKIP — set EMBY_LIVE_* and EMBY_LIVE_DROP_SECONDS")
            return
        }
        let tally = Tally()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let executor = MediaBrowserRequestExecutor { request in
            let (data, response) = try await session.serverData(for: request)
            await tally.add((response as? HTTPURLResponse)?.statusCode ?? 0)
            return (data, response)
        }
        let details = try MediaBrowserLibrary(dialect: .emby).itemRequest(
            server: cfg.server, token: cfg.token, identity: cfg.embyIdentity,
            userId: cfg.userId, itemId: cfg.itemId)

        var tries = 0, firstFailures = 0, finalFailures = 0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            switch screen {
            case .search: try await drop((0..<4).map { _ in try search(cfg) })
            case .details: try await dropReads(cfg)
            }
            tries += 1
            do {
                _ = try await executor.sendRepeatingServerError(screen == .search ? search(cfg) : details)
            } catch MediaBrowserRequestError.httpStatus {
                finalFailures += 1
            }
            let statuses = await tally.take()
            if statuses.first == 500 { firstFailures += 1 }
            #expect(statuses.count == (statuses.first == 500 ? 2 : 1))
        }
        print(">>> EMBY-DROP \(screen.rawValue) tries=\(tries) failedWithoutRepeat=\(firstFailures) failedWithRepeat=\(finalFailures)")
        if firstFailures == 0 { print(">>> EMBY-DROP VERDICT: INCONCLUSIVE — Emby failed no request; run it longer") }
        #expect(Self.isRare(finalFailures, of: firstFailures))
    }

    /// Emby fails about 1 in 50 repeats the same way, with or without a pause first (#709).
    private static func isRare(_ finalFailures: Int, of firstFailures: Int) -> Bool {
        finalFailures <= max(1, firstFailures / 5)
    }

    private func search(_ cfg: LiveMediaBrowserConfig) throws -> URLRequest {
        try MediaBrowserLibrary(dialect: .emby).itemsRequest(
            server: cfg.server, token: cfg.token, identity: cfg.embyIdentity, userId: cfg.userId,
            recursive: true, limit: 50, searchTerm: String("abcdefghilmnoprst".randomElement()!),
            fields: MediaBrowserMetadataFieldProfiles.search.fields)
    }

    /// Start library, Home and artwork reads and abandon them within 10 ms.
    private func dropReads(_ cfg: LiveMediaBrowserConfig) async throws {
        let sort = ["SortName", "DateCreated", "PremiereDate", "Random"].randomElement()!
        let library = [URLQueryItem(name: "Recursive", value: "true"), URLQueryItem(name: "SortBy", value: sort),
                       URLQueryItem(name: "Limit", value: "200"),
                       URLQueryItem(name: "Fields", value: "Overview,MediaStreams,People")]
        let reads = try [
            read(cfg, "/Users/\(cfg.userId)/Items", library),
            read(cfg, "/Users/\(cfg.userId)/Items/Resume", [URLQueryItem(name: "Limit", value: "20")]),
            read(cfg, "/Shows/NextUp", [URLQueryItem(name: "UserId", value: cfg.userId)]),
            read(cfg, "/Items/\(cfg.itemId)/Images/Primary",
                 [URLQueryItem(name: "maxWidth", value: String(Int.random(in: 100...900)))]),
        ]
        try await drop(reads)
    }

    private func drop(_ reads: [URLRequest]) async throws {
        // A session per round: cancelling it closes the connections, which is what Emby reacts to.
        let session = URLSession(configuration: .ephemeral)
        for read in reads { session.dataTask(with: read).resume() }
        try await Task.sleep(for: .milliseconds(Int.random(in: 0...10)))
        session.invalidateAndCancel()
    }

    private func read(_ cfg: LiveMediaBrowserConfig, _ path: String, _ query: [URLQueryItem] = []) throws -> URLRequest {
        var parts = URLComponents(url: try EmbyPlayback.embyURL(server: cfg.server, path: path),
                                  resolvingAgainstBaseURL: false)!
        parts.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: parts.url!)
        EmbyAuth.applyAuth(to: &request, identity: cfg.embyIdentity, userId: cfg.userId, token: cfg.token)
        return request
    }

    private func busySessions(_ cfg: LiveMediaBrowserConfig) async throws -> Int {
        let (data, _) = try await URLSession.shared.serverData(for: read(cfg, "/Sessions"))
        let sessions = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return sessions.filter { $0["NowPlayingItem"] != nil || $0["TranscodingInfo"] != nil }.count
    }
}
