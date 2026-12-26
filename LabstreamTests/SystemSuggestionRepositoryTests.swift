import Foundation
import Testing
@testable import Labstream
@testable import PMSKit

/// Counts what Siri and Shortcuts suggestions cost the server (#719).
@Suite("System suggestion repository", .timeLimit(.minutes(1)))
@MainActor
struct SystemSuggestionRepositoryTests {
    @Test(arguments: MediaBackendKind.allCases)
    func aLaunchBurstCostsOneRequest(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: backend, server: server)

        let burst = (0..<8).map { _ in Task { try await fixture.titles() } }
        for call in burst { #expect(try await call.value == ["Item"]) }
        #expect(server.count == 1)

        // A later request in the same launch, after the first answer has arrived.
        fixture.clock.advance(.seconds(9))
        #expect(try await fixture.titles() == ["Item"])
        #expect(server.count == 1)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func theSharedResultIsShortLived(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: backend, server: server)
        _ = try await fixture.titles()

        server.title.withValue { $0 = "Newer" }
        fixture.clock.advance(SystemSuggestionRepositoryTests.lifetime)
        #expect(try await fixture.titles() == ["Newer"])
        #expect(server.count == 2)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func nextUpFallbackIsSharedToo(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        server.resumeIsEmpty.withValue { $0 = true }
        let fixture = Fixture(backend: backend, server: server)

        let burst = (0..<8).map { _ in Task { try await fixture.titles() } }
        for call in burst { #expect(try await call.value == ["Item"]) }
        #expect(server.count == 2, "one for in-progress items, one for Next Up")
    }

    @Test(arguments: MediaBackendKind.allCases)
    func aFailureIsReportedAndNotKept(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: backend, server: server)
        server.status.withValue { $0 = 503 }
        await #expect(throws: (any Error).self) { try await fixture.titles() }
        #expect(server.count == 1, "a failed in-progress request must not pass for an empty list")

        server.status.withValue { $0 = 200 }
        #expect(try await fixture.titles() == ["Item"])
        #expect(server.count == 2)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func oneCancelledCallerDoesNotFailTheOthers(backend: MediaBackendKind) async throws {
        let held = TestHeldURLRequests()
        let fixture = Fixture(backend: backend, stub: TestURLProtocolStub(route: .header, holding: held))

        let first = Task { try await fixture.titles() }
        let request = try #require(await held.waitForFirst())
        let second = Task { try await fixture.titles() }
        await Task.yield()
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        request.finish(status: 200, body: SuggestionServer.body(for: request.request, title: "Item"))
        #expect(try await second.value == ["Item"])
        #expect(held.count == 1)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func aRunningRequestNeverReachesTheNextAccount(backend: MediaBackendKind) async throws {
        let held = TestHeldURLRequests()
        let fixture = Fixture(backend: backend, stub: TestURLProtocolStub(route: .header, holding: held))

        let old = Task { try await fixture.titles() }
        let oldRequest = try #require(await held.waitForFirst())
        fixture.signIn(as: "second")
        let new = Task { try await fixture.titles() }
        let requests = await held.waitForCount(2)
        try #require(requests.count == 2)

        // The new account answers first, then the old answer arrives late.
        requests[1].finish(status: 200, body: SuggestionServer.body(for: requests[1].request, title: "New"))
        #expect(try await new.value == ["New"])
        oldRequest.finish(status: 200, body: SuggestionServer.body(for: oldRequest.request, title: "Old"))
        await #expect(throws: (any Error).self) { try await old.value }
        #expect(try await fixture.titles() == ["New"])
        #expect(held.count == 2)
    }

    /// Plex restores a login first and fetches the account profile afterwards.
    @Test func aLatePlexProfileKeepsTheRunningRequestAndItsResult() async throws {
        let held = TestHeldURLRequests()
        let fixture = Fixture(backend: .plex, stub: TestURLProtocolStub(route: .header, holding: held))

        let burst = Task { try await fixture.titles() }
        let request = try #require(await held.waitForFirst())
        fixture.model.plexAccountProfile = PlexAccountProfile(uuid: "plex-user-1")
        request.finish(status: 200, body: SuggestionServer.body(for: request.request, title: "Item"))
        #expect(try await burst.value == ["Item"])
        #expect(try await fixture.titles() == ["Item"])
        #expect(held.count == 1)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func signOutDropsTheResult(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: backend, server: server)
        #expect(try await fixture.titles() == ["Item"])

        fixture.model.clearBrowseSession(for: backend)
        #expect(try await fixture.titles() == [])
        #expect(server.count == 1)

        // The same user signing in again is still a new session.
        fixture.signIn(as: "first")
        #expect(try await fixture.titles() == ["Item"])
        #expect(server.count == 2)
    }

    @Test func switchingServerDropsTheResult() async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: .jellyfin, server: server)
        fixture.signIn(as: "first", on: .emby)
        #expect(try await fixture.titles() == ["Item"])

        server.title.withValue { $0 = "Emby" }
        fixture.model.activeBackend = .emby
        #expect(try await fixture.titles() == ["Emby"])
        #expect(server.count == 2)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func turningSuggestionsOffTakesEffectAtOnce(backend: MediaBackendKind) async throws {
        let held = TestHeldURLRequests()
        let fixture = Fixture(backend: backend, stub: TestURLProtocolStub(route: .header, holding: held))

        let running = Task { try await fixture.titles() }
        let request = try #require(await held.waitForFirst())
        fixture.enabled.withValue { $0 = false }
        #expect(try await fixture.titles() == [])
        request.finish(status: 200, body: SuggestionServer.body(for: request.request, title: "Item"))
        #expect(try await running.value == [])
        #expect(try await fixture.titles() == [])
        #expect(held.count == 1)
    }

    @Test(arguments: MediaBackendKind.allCases)
    func finishingAFilmDropsTheResult(backend: MediaBackendKind) async throws {
        let server = SuggestionServer()
        let fixture = Fixture(backend: backend, server: server)
        _ = try await fixture.titles()

        fixture.notifications.post(name: .labstreamVideoPlaybackDidStop, object: nil)
        _ = try await fixture.titles()
        #expect(server.count == 2)

        // The server may not have recorded the final position yet, so that answer is not kept
        // past the moment Home reads its own rails again.
        fixture.clock.advance(HomeInPlaceRefreshPolicy.afterPlaybackDelay)
        server.title.withValue { $0 = "Next episode" }
        #expect(try await fixture.titles() == ["Next episode"])
        #expect(try await fixture.titles() == ["Next episode"])
        #expect(server.count == 3)
    }

    static let lifetime: Duration = .seconds(10)
}

@MainActor
private final class Fixture {
    let model: AppModel
    let repository: SystemSuggestionRepository
    let clock = SuggestionClock()
    let enabled = TestLockedBox(true)
    let notifications = NotificationCenter()
    private let backend: MediaBackendKind
    private let stub: TestURLProtocolStub

    convenience init(backend: MediaBackendKind, server: SuggestionServer) {
        self.init(backend: backend, stub: TestURLProtocolStub(handler: { try server.answer($0) }))
    }

    init(backend: MediaBackendKind, stub: TestURLProtocolStub) {
        self.backend = backend
        self.stub = stub
        let session = URLSession(configuration: stub.configuration)
        let identity = ClientIdentity(clientIdentifier: "suggestion-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        model = AppModel(identity: identity, activeBackend: backend,
                         client: PlexClient(session: session, identity: identity))
        repository = SystemSuggestionRepository(urlSession: session,
                                                notificationCenter: notifications,
                                                isEnabled: { [enabled] in enabled.value },
                                                now: { [clock] in clock.now })
        signIn(as: "first")
    }

    func titles() async throws -> [String] {
        try await repository.suggestions(appModel: model).map(\.title)
    }

    func signIn(as user: String) {
        signIn(as: user, on: backend)
    }

    func signIn(as user: String, on backend: MediaBackendKind) {
        let url = URL(string: "https://\(backend.rawValue).example.test")!
        guard backend == .plex else {
            model.applyMediaBrowserSession(backend: backend, server: url, token: "token-\(user)",
                                           userID: user, serverID: "server")
            return
        }
        model.token = "token-\(user)"
        model.serverToken = "server-token-\(user)"
        model.serverBaseURL = url
    }
}

@MainActor
private final class SuggestionClock {
    private(set) var now = ContinuousClock.now
    func advance(_ duration: Duration) { now = now.advanced(by: duration) }
}

/// Answers every suggestion request at once and counts them.
private final class SuggestionServer: Sendable {
    let title = TestLockedBox("Item")
    let status = TestLockedBox(200)
    let resumeIsEmpty = TestLockedBox(false)
    private let requests = TestLockedBox(0)

    var count: Int { requests.value }

    func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        requests.withValue { $0 += 1 }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: status.value,
                                                    httpVersion: "HTTP/1.1", headerFields: nil))
        let isEmpty = resumeIsEmpty.value && url.path.contains("Resume")
        return (response, Self.body(for: request, title: isEmpty ? nil : title.value))
    }

    static func body(for request: URLRequest, title: String?) -> Data {
        let isPlex = request.url?.host?.hasPrefix("plex") == true
        let items = title.map {
            isPlex ? #"{"ratingKey":"1","title":"\#($0)","type":"movie"}"#
                : #"{"Id":"1","Name":"\#($0)","Type":"Movie"}"#
        } ?? ""
        return Data((isPlex ? #"{"MediaContainer":{"size":1,"Metadata":[\#(items)]}}"#
                         : #"{"Items":[\#(items)],"TotalRecordCount":1}"#).utf8)
    }
}
