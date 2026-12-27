import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #687: a Plex server's address can change while the app runs.
@MainActor
struct PlexAddressChangeTests {
    @Test func leavingHomeMovesToTheRemoteAddressWithoutLookingLikeAnotherServer() async throws {
        let f = Fixture()
        f.answers.reachable = [f.remote]
        let before = try #require(f.model.activeAuthenticatedBrowseSession)
        let sessionKey = f.model.activeBrowseSessionKey
        let stableKey = f.model.activeStableServerUserKey
        #expect(f.model.activeStreamingQualityDefaultsKey == PlaybackPreferences.Keys.homeQualityKbps)

        await f.changeNetwork()

        let after = try #require(f.model.activeAuthenticatedBrowseSession)
        #expect(after.session.baseURL == f.remote)
        #expect(f.model.activeStreamingQualityDefaultsKey == PlaybackPreferences.Keys.remoteQualityKbps)
        // Navigation, caches and the music queue compare these.
        #expect(after.authority == before.authority)
        #expect(f.model.activeBrowseSessionKey == sessionKey)
        #expect(f.model.activeStableServerUserKey == stableKey)
        #expect(after.session.token == before.session.token)
        #expect(after.session.serverID == before.session.serverID)
        #expect(f.model.token == "account")

        f.answers.reachable = [f.lan, f.remote]
        await f.changeNetwork()
        #expect(f.model.serverBaseURL == f.lan)
        #expect(f.model.activeStreamingQualityDefaultsKey == PlaybackPreferences.Keys.homeQualityKbps)
    }

    @Test func theAddressStaysWhenItStillAnswersOrNothingDoes() async {
        let f = Fixture()
        f.answers.reachable = [f.lan, f.remote]
        await f.changeNetwork()
        #expect(f.model.serverBaseURL == f.lan)
        f.answers.reachable = []
        await f.changeNetwork()
        #expect(f.answers.calls.count == 2)
        #expect(f.model.serverBaseURL == f.lan)
        #expect(f.model.isBrowseReady)
    }

    @Test func onlyTheSelectedServersOwnAddressesAndIdentityAreTested() async {
        let f = Fixture()
        await f.changeNetwork()
        #expect(f.answers.calls.first?.uris == [f.lan, f.remote].map(\.absoluteString))
        #expect(f.answers.calls.first?.serverID == "server-1")
    }

    @Test func signingOutDuringACheckDiscardsItsAnswer() async {
        let f = Fixture()
        f.answers.reachable = [f.remote]
        f.answers.gate = TestGate()
        await f.changeNetwork(waits: false)
        await f.answers.waitForCalls(1)
        f.manager.signOut()
        await f.answers.gate?.open()
        await f.settle()
        #expect(f.model.serverBaseURL == nil)
        #expect(f.model.token == nil)
    }

    @Test func choosingAnotherServerDuringACheckDiscardsItsAnswer() async throws {
        let f = Fixture()
        let authority = try #require(f.model.activeAuthenticatedBrowseSession?.authority)
        f.answers.reachable = [f.remote, f.otherServer]
        let gate = TestGate()
        f.answers.gate = gate
        await f.changeNetwork(waits: false)
        await f.answers.waitForCalls(1)
        f.answers.gate = nil
        try await f.manager.selectPlexServer(id: "server-2")
        #expect(f.model.serverBaseURL == f.otherServer)
        await gate.open()
        await f.settle()
        #expect(f.model.serverBaseURL == f.otherServer)
        #expect(f.model.selectedServer?.clientIdentifier == "server-2")
        #expect(f.model.activeAuthenticatedBrowseSession?.authority != authority)
    }

    @Test func anOlderCheckThatEndsLastDoesNotUndoANewerOne() async {
        let f = Fixture()
        let gate = TestGate()
        // The older check saw only the remote address. The newer one finds the LAN address again.
        f.answers.reachable = [f.remote]
        f.answers.gate = gate
        await f.changeNetwork(waits: false)
        await f.answers.waitForCalls(1)

        f.answers.gate = nil
        f.answers.reachable = [f.lan]
        await f.changeNetwork()
        #expect(f.answers.calls.count == 2)
        await gate.open()
        await f.settle()
        #expect(f.model.serverBaseURL == f.lan)
    }

    @Test func aBrowseRequestThatCannotReachTheOldAddressIsSentToTheNewOneOnce() async throws {
        let f = Fixture()
        f.answers.reachable = [f.remote]
        f.manager.networkChanged(.init(isOnline: true, fingerprint: "start"))
        let service = try PlexBrowseService(appModel: f.model)

        #expect(try await service.libraries().isEmpty)

        #expect(f.requests.value.map(\.host) == [f.lan.host, f.remote.host])
        #expect(f.requests.value.map(\.path) == ["/library/sections", "/library/sections"])
        #expect(f.requests.value.allSatisfy { $0.timeout == PlexRequest.browseTimeout })
        #expect(f.model.serverBaseURL == f.remote)

        // A service made before the move goes straight to the new address, without another check.
        #expect(try await service.libraries().isEmpty)
        #expect(f.requests.value.map(\.host) == [f.lan.host, f.remote.host, f.remote.host])
        #expect(f.answers.calls.count == 1)
    }

    @Test func slowListsAndDownloadPlanningKeepALongerLimit() async throws {
        let f = Fixture()
        f.model.movePlexServerAddress(to: f.remote, isLocal: false)
        _ = try? await PlexBrowseService(appModel: f.model).randomTracks(sectionKey: "1")
        _ = try? await PlexBrowseService(appModel: f.model, timeout: PlexRequest.slowBrowseTimeout)
            .metadata(ratingKey: "1")
        #expect(f.requests.value.map(\.timeout) == [60, 60])
    }

    /// A song loaded again is still one listen.
    @Test func aReporterThatTakesOverDoesNotCountTheSongAgain() async throws {
        let f = Fixture()
        func reporter() -> TimelineReporter {
            TimelineReporter(item: MediaItem(ratingKey: "a", title: "A", type: "track", duration: 60_000),
                             server: f.remote, token: "server-token", identity: f.model.identity,
                             client: f.model.client, player: AVPlayer())
        }
        func marks() -> Int { f.requests.value.filter { $0.path?.hasSuffix("scrobble") == true }.count }
        let first = reporter(), second = reporter()
        first.scrobble(trigger: .nearEnd)
        second.continueListen(from: first)
        second.scrobble(trigger: .playedToEnd)
        for _ in 0..<500 where marks() == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(marks() == 1)
    }

    /// The old address refused both attempts, so the new reporter still has to count the song.
    @Test func aReporterThatTakesOverCountsASongTheOldAddressCouldNot() async throws {
        let f = Fixture()
        func reporter(_ server: URL) -> TimelineReporter {
            TimelineReporter(item: MediaItem(ratingKey: "a", title: "A", type: "track", duration: 60_000),
                             server: server, token: "server-token", identity: f.model.identity,
                             client: f.model.client, player: AVPlayer())
        }
        func marks(_ server: URL) -> Int {
            f.requests.value.filter { $0.host == server.host && $0.path?.hasSuffix("scrobble") == true }.count
        }
        let first = reporter(f.lan), second = reporter(f.remote)
        first.scrobble(trigger: .nearEnd)
        for _ in 0..<500 where marks(f.lan) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(marks(f.lan) == 2)
        try await Task.sleep(for: .milliseconds(200))
        second.continueListen(from: first)
        second.scrobble(trigger: .playedToEnd)
        for _ in 0..<500 where marks(f.remote) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(marks(f.remote) == 1)
    }

    /// Siri and Shortcuts suggestions belong to a login. Another address is the same login.
    @Test func suggestionsSurviveAMoveWhileTheyLoad() async throws {
        let f = Fixture()
        f.answers.reachable = [f.remote]
        let suggestions = SystemSuggestionRepository(notificationCenter: NotificationCenter(), isEnabled: { true })
        #expect(try await suggestions.suggestions(appModel: f.model).isEmpty)
        #expect(f.model.serverBaseURL == f.remote)
        #expect(f.requests.value.map(\.host) == [f.lan.host, f.remote.host])
        // The answer is shared with a request made after the move.
        #expect(try await suggestions.suggestions(appModel: f.model).isEmpty)
        #expect(f.requests.value.count == 2)
    }

    @Test func aBrowseRequestFailsWithoutARetryWhenTheAddressStays() async throws {
        let f = Fixture()
        f.answers.reachable = [f.lan]
        let service = try PlexBrowseService(appModel: f.model)
        await #expect(throws: PlexError.self) { try await service.libraries() }
        #expect(f.requests.value.count == 1)
        #expect(f.answers.calls.count == 1)
    }

    @Test func requestsOutsideBrowsingKeepTheirOwnTimeLimitAndStartNoCheck() async {
        let f = Fixture()
        let request = PlexRequest(url: f.lan.appendingPathComponent("video/decision"), method: "GET")
        await #expect(throws: PlexError.self) { try await f.model.client.send(request) }
        #expect(f.requests.value.first?.timeout == URLRequest(url: f.lan).timeoutInterval)
        #expect(f.answers.calls.isEmpty)
    }

    @Test func savedLinksAreAcceptedForEveryKnownAddressOfTheServerOnly() {
        let f = Fixture()
        f.model.movePlexServerAddress(to: f.remote, isLocal: false)
        #expect(f.model.isServerNamespace(BackendScopedMediaID.serverNamespace(f.lan), for: .plex))
        #expect(f.model.isServerNamespace(BackendScopedMediaID.serverNamespace(f.remote), for: .plex))
        #expect(!f.model.isServerNamespace(BackendScopedMediaID.serverNamespace(f.otherServer), for: .plex))
        #expect(!f.model.isServerAddress(f.otherServer, for: .plex))
        #expect(!f.model.isServerNamespace(BackendScopedMediaID.serverNamespace(f.lan), for: .emby))
    }

    @Test func artworkKeepsItsIdentityAndUsesTheNewAddress() async throws {
        let f = Fixture()
        func art() -> ArtworkRequestDescriptor? {
            MediaArtwork.descriptor(path: "/library/metadata/1/thumb/2", appModel: f.model,
                                    pixelWidth: 100, pixelHeight: 150)
        }
        let before = try #require(art())
        f.model.movePlexServerAddress(to: f.remote, isLocal: false)
        let after = try #require(art())
        #expect(before.taskIdentity == after.taskIdentity)
        // The stub's answer is not an image, so only the addresses asked matter here.
        let pipeline = ArtworkPipeline(session: f.session)
        _ = try? await pipeline.fetch(before)
        _ = try? await pipeline.fetch(after)
        #expect(f.requests.value.map(\.host) == [f.lan.host, f.remote.host])
        #expect(f.requests.value.allSatisfy { $0.timeout == PlexRequest.browseTimeout })
    }

    /// The resolver refuses every track, so nothing plays. It records the address each attempt used.
    @Test(arguments: [true, false])
    func aTrackThatCannotReachTheServerIsTriedAgainOnlyIfTheServerMoved(moves: Bool) async {
        let f = Fixture()
        f.answers.reachable = [moves ? f.remote : f.lan]
        let attempts = TestLockedBox<[String]>([])
        let player = MusicPlayerController(appModel: f.model, artworkPipeline: ArtworkPipeline()) { track, model in
            attempts.withValue { $0.append("\(track.ratingKey)@\(model.serverBaseURL?.host ?? "")") }
            throw MusicStreamResolver.ResolveError.noPlayableFile
        }
        defer { player.stop() }
        player.play(tracks: [MediaItem(ratingKey: "a", title: "A", type: "track")], startingAt: 0)
        #expect(attempts.value == ["a@lan.example.test"])

        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [
            NSUnderlyingErrorKey: URLError(.cannotConnectToHost) as NSError,
        ])
        player.handleTrackFailure(wrapped)
        await f.answers.waitForCalls(1)
        await f.settle()
        #expect(f.answers.calls.count == 1)
        #expect(attempts.value == ["a@lan.example.test"] + (moves ? ["a@remote.example.test"] : []))
        #expect(player.queue.map(\.ratingKey) == ["a"])
    }

    @Test func skippingWhileTheAddressIsTestedKeepsTheUsersChoice() async throws {
        let f = Fixture()
        f.answers.reachable = [f.remote]
        let gate = TestGate()
        f.answers.gate = gate
        let attempts = TestCounterBox()
        let player = MusicPlayerController(appModel: f.model, artworkPipeline: ArtworkPipeline()) { _, _ in
            attempts.count += 1
            throw MusicStreamResolver.ResolveError.noPlayableFile
        }
        player.play(tracks: [MediaItem(ratingKey: "a", title: "A", type: "track")], startingAt: 0)
        player.handleTrackFailure(URLError(.timedOut))
        await f.answers.waitForCalls(1)
        player.stop()
        await gate.open()
        try await waitForObservedState { f.model.serverBaseURL == f.remote }
        await f.settle()
        #expect(attempts.count == 1)
        #expect(player.queue.isEmpty)
    }

    /// "b" fails while the user edits the queue. The retry must still be for "b".
    @Test func removingAnotherTrackDuringTheWaitKeepsTheFailedTrack() async throws {
        let f = Fixture()
        let (player, attempts, gate) = try await waitingPlayer(f, reachable: f.remote)
        defer { player.stop() }
        player.remove(at: 0)
        await gate.open()
        try await waitForObservedState { f.model.serverBaseURL == f.remote }
        await f.settle()
        #expect(attempts.value == ["a", "b", "b"])
        #expect(player.current?.ratingKey == "b")
    }

    @Test(arguments: [true, false])
    func aPauseDuringTheWaitStopsTheNextTrackFromStarting(pauses: Bool) async throws {
        let f = Fixture()
        let (player, attempts, gate) = try await waitingPlayer(f, reachable: f.lan)
        defer { player.stop() }
        player.addToQueue([MediaItem(ratingKey: "c", title: "C", type: "track")])
        #expect(player.isPlaying)
        if pauses { player.togglePlayPause() }
        #expect(player.isPlaying == !pauses)
        await gate.open()
        await f.settle()
        #expect(attempts.value == ["a", "b"] + (pauses ? [] : ["c"]))
        #expect(!player.isPlaying)
    }

    /// Two tracks the resolver refuses, so nothing plays. The second is current and waits for the check.
    private func waitingPlayer(_ f: Fixture, reachable: URL) async throws
        -> (MusicPlayerController, TestLockedBox<[String]>, TestGate) {
        f.answers.reachable = [reachable]
        let gate = TestGate()
        f.answers.gate = gate
        let attempts = TestLockedBox<[String]>([])
        let player = MusicPlayerController(appModel: f.model, artworkPipeline: ArtworkPipeline()) { track, _ in
            attempts.withValue { $0.append(track.ratingKey) }
            throw MusicStreamResolver.ResolveError.noPlayableFile
        }
        player.play(tracks: ["a", "b"].map { MediaItem(ratingKey: $0, title: $0, type: "track") }, startingAt: 0)
        #expect(player.current?.ratingKey == "b")
        player.handleTrackFailure(URLError(.cannotConnectToHost))
        await f.answers.waitForCalls(1)
        try #require(f.answers.calls.count == 1)
        return (player, attempts, gate)
    }

    @Test func onlyConnectionErrorsCountAsAnUnreachableServer() {
        #expect(MusicPlayerController.isConnectionFailure(URLError(.timedOut)))
        #expect(!MusicPlayerController.isConnectionFailure(URLError(.badServerResponse)))
        #expect(!MusicPlayerController.isConnectionFailure(NSError(domain: "AVFoundationErrorDomain", code: -11828)))
        #expect(!MusicPlayerController.isConnectionFailure(nil))
    }

    // MARK: - Fixture

    @MainActor final class TestCounterBox { var count = 0 }

    /// Stands in for the address test: which addresses answer, and what was asked.
    @MainActor
    final class Answers {
        struct Call { let uris: [String]; let serverID: String }
        var reachable: Set<URL> = []
        var gate: TestGate?
        private(set) var calls: [Call] = []

        func resolve(_ ranked: [PlexConnection], _ serverID: String) async -> (url: URL, isLocal: Bool)? {
            calls.append(Call(uris: ranked.map(\.uri), serverID: serverID))
            // The answer belongs to the network at the time of the test, however late it arrives.
            let reachable = reachable
            await gate?.wait()
            return ranked.lazy.compactMap { connection in
                URL(string: connection.uri).map { ($0, connection.local) }
            }.first { reachable.contains($0.0) }
        }

        func waitForCalls(_ count: Int) async {
            for _ in 0..<10_000 where calls.count < count { await Task.yield() }
        }
    }

    struct Sent: Sendable { let host: String?; let path: String?; let timeout: TimeInterval }

    @MainActor
    final class Fixture {
        let lan = URL(string: "https://lan.example.test:32400")!
        let remote = URL(string: "https://remote.example.test:32400")!
        let otherServer = URL(string: "https://other.example.test:32400")!
        let answers = Answers()
        let requests = TestLockedBox<[Sent]>([])
        let session: URLSession
        let model: AppModel
        let manager: AuthManager
        private let stub: TestURLProtocolStub
        private var networks = 0

        init() {
            let requests = requests
            stub = TestURLProtocolStub { request in
                requests.withValue {
                    $0.append(Sent(host: request.url?.host, path: request.url?.path, timeout: request.timeoutInterval))
                }
                guard request.url?.host == "remote.example.test" else { throw URLError(.cannotConnectToHost) }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(#"{"MediaContainer":{"Directory":[]}}"#.utf8))
            }
            session = URLSession(configuration: stub.configuration)
            let identity = ClientIdentity(clientIdentifier: "device", product: "Labstream", version: "1",
                                          deviceName: "Test")
            model = AppModel(identity: identity,
                             client: PlexClient(session: session,
                                                identity: identity))
            let answers = answers
            manager = AuthManager(
                appModel: model,
                keychain: KeychainStore(service: "com.labstream.tests.address.\(UUID().uuidString)",
                                        synchronizesPlexToken: false, writeInterceptor: { _, _ in true }),
                plexConnectionResolver: { await answers.resolve($0, $1) },
                authSleep: { _ in try Task.checkCancellation() })
            let server = PlexDevice(name: "One", clientIdentifier: "server-1", provides: "server",
                                    accessToken: "server-token",
                                    connections: [.init(uri: remote.absoluteString, local: false, relay: false),
                                                  .init(uri: lan.absoluteString, local: true, relay: false)])
            let other = PlexDevice(name: "Two", clientIdentifier: "server-2", provides: "server",
                                   accessToken: "other-token",
                                   connections: [.init(uri: otherServer.absoluteString, local: true, relay: false)])
            model.applyPlexBrowseSession(accountToken: "account", servers: [server, other], selectedServer: server,
                                         serverToken: "server-token", baseURL: lan, isLocal: true, accountProfile: nil)
        }

        /// Report a network the app has not seen yet and, by default, wait for the check it causes.
        func changeNetwork(waits: Bool = true) async {
            if networks == 0 { manager.networkChanged(.init(isOnline: true, fingerprint: "start")) }
            networks += 1
            let expected = answers.calls.count + 1
            manager.networkChanged(.init(isOnline: true, fingerprint: "network-\(networks)"))
            guard waits else { return }
            await answers.waitForCalls(expected)
            await settle()
        }

        func settle() async {
            for _ in 0..<100 { await Task.yield() }
        }
    }
}
