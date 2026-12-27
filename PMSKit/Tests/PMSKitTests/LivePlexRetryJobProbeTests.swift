import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Opt-in probe for #478: what a real Plex server answers when Retry looks for, reuses and cancels
/// a row's own conversion. It sends the app's own requests and reads the answers with the app's own
/// parsers and policies.
///
/// It creates and removes conversions, so it runs only against a throwaway server on loopback that
/// is not signed in to an account. PLEX_LIVE_RETRY_JOB_PROBE must repeat that server's address, so
/// a script that points PLEX_LIVE_SERVER at the shared fixture never starts this probe:
///   PLEX_LIVE_RETRY_JOB_PROBE=http://127.0.0.1:PORT PLEX_LIVE_SERVER=http://127.0.0.1:PORT PLEX_LIVE_TOKEN=x \
///   PLEX_LIVE_RETRY_KEY=<ratingKey> PLEX_LIVE_RETRY_OTHER_KEY=<ratingKey> \
///   swift test --package-path PMSKit --filter LivePlexRetryJobProbe
/// Start with an empty conversion queue and films without a converted version, both in one library. Both need enough
/// video to keep the server busy for several seconds. A freshly started server waits two minutes
/// before its first conversion.
struct LivePlexRetryJobProbeTests {
    private struct BadStatus: Error { let code: Int? }

    /// The app target's `PlexClient` in short: any answer outside 2xx is an error.
    @discardableResult
    private static func send(_ request: PlexRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request.urlRequest())
        let code = (response as? HTTPURLResponse)?.statusCode
        guard let code, (200..<300).contains(code) else { throw BadStatus(code: code) }
        return data
    }

    private static func send<T: Decodable>(_ request: PlexRequest, as type: T.Type) async throws -> T {
        try JSONDecoder().decode(type, from: try await send(request))
    }

    private struct Probe {
        let cfg: LiveProbeConfig
        let queueKey: String

        func send<T: Decodable>(_ request: PlexRequest, as type: T.Type) async throws -> T {
            try await LivePlexRetryJobProbeTests.send(request, as: type)
        }

        var queueRequest: PlexRequest { cfg.plexRequest(path: queueKey) }
        func queue() async throws -> PlexOptimizeQueue { try await send(queueRequest, as: PlexOptimizeQueue.self) }
        func cleanupQueue() async throws -> BackgroundProcessingItems {
            try await send(queueRequest, as: BackgroundProcessingItems.self)
        }
        func item(_ ratingKey: String) async throws -> MediaItem {
            let response = try await send(cfg.plexRequest(path: "/library/metadata/\(ratingKey)"), as: MetadataResponse.self)
            return try #require(response.mediaContainer.metadata.first)
        }

        /// The app's create, with the same preset fields `triggerOptimize` sends.
        func create(_ ratingKey: String, title: String, section: String) async throws {
            let preset = try #require(DownloadPresetPolicy.customDownloadProfile(named: LivePlexRetryJobProbeTests.target))
            try await LivePlexRetryJobProbeTests.send(OptimizeRequest.createOnPlaylist(
                server: cfg.server, token: cfg.token, identity: cfg.identity,
                backgroundProcessingKey: queueKey, ratingKey: ratingKey,
                sourceURI: "library://\(section)/item/%2Flibrary%2Fmetadata%2F\(ratingKey)",
                title: title, targetTagID: nil, targetName: "Custom: \(preset.deviceProfile)",
                deviceProfile: preset.deviceProfile, mediaSettings: preset.settings))
        }

        /// The cleanup runner's cancel: only an exact title in a cancellable state.
        func cancel(_ title: String) async throws {
            let outcome = try await cleanupQueue().cleanupOutcome(queueTitle: title)
            guard case .cancellable(let id) = outcome else {
                Issue.record("Expected a cancellable job, got \(outcome)")
                return
            }
            try await LivePlexRetryJobProbeTests.send(OptimizeRequest.removeBackgroundItem(
                server: cfg.server, token: cfg.token, identity: cfg.identity,
                backgroundProcessingKey: queueKey, itemID: id))
        }
    }

    /// The jobs the server is converting right now. The queue itself says "pending" throughout.
    private struct Converting: Decodable {
        struct Container: Decodable {
            let jobs: [Job]?
            enum CodingKeys: String, CodingKey { case jobs = "TranscodeJob" }
        }
        struct Job: Decodable { let generatorID: Int? }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
        var ids: [Int] { (container.jobs ?? []).compactMap(\.generatorID) }
    }

    private struct Identity: Decodable {
        struct Container: Decodable { let claimed: Bool }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    private struct Sections: Decodable {
        struct Container: Decodable {
            let directories: [Directory]
            enum CodingKeys: String, CodingKey { case directories = "Directory" }
        }
        struct Directory: Decodable { let key: String; let uuid: String }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    static let target = "1080p 8 Mbps"

    private static func retry(_ job: PlexPrepJobPolicy.Job, sent: Double) -> PlexPrepJobPolicy.Retry {
        PlexPrepJobPolicy.retry(job: job, outputProvenMissing: false, createDispatchedAt: sent, now: sent + 3_600)
    }

    @Test(.timeLimit(.minutes(20))) func retryFindsReusesAndCancelsOnlyItsOwnJob() async throws {
        guard let cfg = LiveProbeConfig(), cfg.envString("PLEX_LIVE_RETRY_JOB_PROBE") == cfg.server.absoluteString,
              let key = cfg.envString("PLEX_LIVE_RETRY_KEY"),
              let otherKey = cfg.envString("PLEX_LIVE_RETRY_OTHER_KEY") else {
            print(">>> LIVE skipped: PLEX_LIVE_RETRY_JOB_PROBE does not name this server.")
            return
        }
        try #require(["127.0.0.1", "::1", "localhost"].contains(cfg.server.host ?? ""),
                     "This probe creates and removes conversions. Loopback servers only.")
        let identity = try await Self.send(cfg.plexRequest(path: "/identity"), as: Identity.self)
        try #require(identity.container.claimed == false, "Never run this against a signed-in server.")
        let playlist = try await Self.send(OptimizeRequest.backgroundProcessingRequest(
            server: cfg.server, token: cfg.token, identity: cfg.identity), as: BackgroundProcessingPlaylist.self)
        let probe = Probe(cfg: cfg, queueKey: try #require(playlist.key))
        let sections = try await probe.send(cfg.plexRequest(path: "/library/sections"), as: Sections.self)
        let sectionID = try #require(try await probe.item(key).librarySectionID).description
        let section = try #require(sections.container.directories.first { $0.key == sectionID }?.uuid)

        // An empty queue proves absence.
        try #require(try await probe.queue().items.isEmpty, "Start with an empty conversion queue.")
        let run = UUID().uuidString.prefix(8)
        let mine = "Probe [Labstream \(run)-a]", other = "Probe [Labstream \(run)-b]"
        #expect(try await probe.queue().job(titled: mine) == .absent)

        // Other first, so the row's own job has to be picked out of the list.
        let baseline = Set((try await probe.item(key).media ?? []).flatMap(\.part).map(\.id))
        let sent = Date().timeIntervalSince1970
        try await probe.create(otherKey, title: other, section: section)
        try await probe.create(key, title: mine, section: section)

        // Unfinished: found by exact title, and Retry goes on with it instead of creating another.
        let listed = try await probe.queue()
        let job = listed.job(titled: mine)
        print(">>> LIVE states: \(listed.items.map { $0.status?.state ?? "nil" })")
        guard case .unfinished(let itemID?) = job else {
            Issue.record("Expected an unfinished job with an id, got \(job)")
            return
        }
        #expect(Self.retry(job, sent: sent) == .reattach)
        #expect(listed.items.filter { $0.title == mine }.count == 1)
        #expect(listed.items.count == 2)

        // Cancelling one job leaves the other alone, before either has started.
        let doomed = "Probe [Labstream \(run)-c]"
        try await probe.create(otherKey, title: doomed, section: section)
        try await probe.cancel(doomed)
        #expect(try await probe.queue().items.compactMap(\.title).sorted() == [mine, other])
        #expect(Self.retry(try await probe.queue().job(titled: doomed), sent: sent) == .replace)

        // Cancel the other job while the server is converting it. The row's own one must survive.
        guard case .unfinished(let otherID?) = listed.job(titled: other) else {
            Issue.record("Expected the other job to be unfinished")
            return
        }
        try await waitUntilConverting(otherID, probe)
        #expect(try await probe.queue().job(titled: other) == .unfinished(itemID: otherID))
        try await probe.cancel(other)
        #expect(try await probe.queue().job(titled: other) == .absent)
        #expect(try await probe.queue().job(titled: mine) == .unfinished(itemID: itemID))

        // Still converting, for real: Retry finds it and does not need a second job.
        try await waitUntilConverting(itemID, probe)
        #expect(Self.retry(try await probe.queue().job(titled: mine), sent: sent) == .reattach)
        #expect(try await probe.queue().items.map(\.title) == [mine])

        var state = job
        var seen: [String] = []
        while case .unfinished = state {
            let queue = try await probe.queue()
            state = queue.job(titled: mine)
            let label = queue.item(titled: mine)?.status?.state ?? "nil"
            if seen.last != label { seen.append(label) }
            if case .unfinished = state { try await Task.sleep(for: .seconds(1)) }
        }
        print(">>> LIVE own job states: \(seen)")
        #expect(state == .finished(itemID: itemID))
        #expect(Self.retry(state, sent: sent) == .reattach)

        var part: Part?
        for attempt in 0..<120 where part == nil {
            part = PlexOptimizePrepPolicy.candidate(
                from: try await probe.item(key).media ?? [], baselinePartIDs: baseline,
                targetName: Self.target, sourceHeight: nil, ownJobID: itemID)
            if part == nil { try await Task.sleep(for: .seconds(1)) } else {
                print(">>> LIVE version listed after \(attempt) s")
            }
        }
        let rendered = try #require(part, "The finished version was never listed.")
        #expect(OptimizedVersionMatch.renderJobID(of: rendered) == itemID)
        #expect(PlexPrepJobPolicy.handoff(job: state, createWasDispatched: true, adopted: rendered) == .nothingOwed)
        var download = URLRequest(url: OptimizeRequest.downloadURL(
            server: cfg.server, token: cfg.token, partKey: rendered.key))
        download.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: download)
        #expect((response as? HTTPURLResponse)?.statusCode == 206)
        #expect(data.count == 1_024)

        // The cleanup never cancels a finished job. Someone else deleting it reads as missing, and
        // so does the empty queue that is left.
        #expect(try await probe.cleanupQueue().cleanupOutcome(queueTitle: mine) == .completed)
        try await Self.send(OptimizeRequest.removeBackgroundItem(
            server: cfg.server, token: cfg.token, identity: cfg.identity,
            backgroundProcessingKey: probe.queueKey, itemID: String(itemID)))
        let empty = try await probe.queue()
        #expect(empty.items.isEmpty)
        #expect(empty.job(titled: mine) == .absent)
        #expect(Self.retry(.absent, sent: sent) == .replace)
    }

    private func waitUntilConverting(_ id: Int, _ probe: Probe) async throws {
        for _ in 0..<240 {
            let running = try await probe.send(probe.cfg.plexRequest(path: "/status/sessions/background"), as: Converting.self)
            if running.ids.contains(id) { return }
            try await Task.sleep(for: .seconds(1))
        }
        Issue.record("The server never started converting job \(id)")
    }
}
