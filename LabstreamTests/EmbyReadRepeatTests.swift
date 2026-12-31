import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Counts the browse requests that leave the app when Emby answers HTTP 500 because a different
/// request was dropped (#709).
@Suite("Emby read repeat")
@MainActor
struct EmbyReadRepeatTests {
    typealias Read = @MainActor @Sendable (MediaBrowserBrowseService) async throws -> Void

    /// One read per way out of the service: the shared core, the service's own page decoding, and a
    /// captured session.
    private nonisolated static let reads: [String: Read] = [
        "search": { service in
            let views = [MediaBrowserLibraryLink(id: "movies", title: "Movies", collectionType: "movies")]
            let found = try await service.searchResults(query: "a", views: views)
            #expect(!found.groups.isEmpty)
        },
        "details": { try await #expect($0.metadata(itemId: "1").ratingKey == "1") },
        "details of a captured session": { service in
            let session = BackendSession(kind: service.backend, baseURL: url, token: "token", userID: "user")
            _ = try await service.metadata(itemId: "1", session: session, identity: identity)
        },
        "show episodes": { try await #expect($0.showEpisodes(seriesId: "1").count == 1) },
        "collection": { try await #expect($0.collectionItemsPage(collectionId: "1").items.count == 1) },
        "music artists": { try await #expect($0.albumArtistsPage(parentId: "1").items.count == 1) },
    ]

    @Test(arguments: reads.keys.sorted())
    func aReadIsSentOnceMoreAfterAServerError(name: String) async throws {
        let server = ReadServer(failures: 1)
        let read = try #require(Self.reads[name])
        try await read(service(.emby, server))
        #expect(server.requests.count == 2)
        #expect(Set(server.requests).count == 1, "the same request is sent twice")
    }

    @Test(arguments: reads.keys.sorted())
    func aRealServerErrorIsReportedAfterTheSecondTry(name: String) async throws {
        let server = ReadServer(failures: .max)
        let read = try #require(Self.reads[name])
        let error = await #expect(throws: EmbyBrowseService.ServiceError.self) {
            try await read(service(.emby, server))
        }
        guard case .http(500) = error else { Issue.record("Unexpected error: \(String(describing: error))"); return }
        #expect(server.requests.count == 2)
    }

    /// These hide their error, so a stray 500 showed as a missing row.
    @Test func optionalDetailRowsSurviveOneServerError() async {
        let similar = ReadServer(failures: 1)
        #expect(await service(.emby, similar).similarItems(itemId: "1").count == 1)
        let extras = ReadServer(failures: 1, body: ReadServer.list)
        #expect(await service(.emby, extras).relatedMedia(itemId: "1").count == 2)
        #expect(extras.requests.count == 3)
    }

    @Test(arguments: reads.keys.sorted())
    func jellyfinIsAskedOnce(name: String) async throws {
        let server = ReadServer(failures: 1)
        let read = try #require(Self.reads[name])
        await #expect(throws: JellyfinBrowseService.ServiceError.self) { try await read(service(.jellyfin, server)) }
        #expect(server.requests.count == 1)
    }

    @Test(arguments: [true, false])
    func watchedStateIsSentOnce(played: Bool) async throws {
        let server = ReadServer(failures: 1)
        await #expect(throws: EmbyBrowseService.ServiceError.self) {
            try await service(.emby, server).setPlayed(itemId: "1", played: played)
        }
        #expect(server.requests == [(played ? "POST" : "DELETE") + " /Users/user/PlayedItems/1"])
    }

    @Test func leavingTheScreenSendsNoSecondRequest() async throws {
        let server = ReadServer(failures: 0, holds: true)
        let service = service(.emby, server)
        let task = Task { try await service.metadata(itemId: "1") }
        try #require(await eventually { server.requests.count == 1 })
        task.cancel()
        server.answerHeld(status: 500)
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(server.requests.count == 1)
    }

    /// Home asks again for each failed rail itself, so its service must not.
    @Test(arguments: [1, Int.max])
    func aHomeRailIsAskedAtMostTwice(failures: Int) async throws {
        let server = ReadServer(failures: 0, failuresPerRail: failures)
        let model = model(.emby, server)
        let provider = try #require(MediaBrowserHomeProvider(appModel: model,
                                                             catalogRepository: LibraryCatalogRepository()))
        let content = try await provider.loadHome()

        let rails = server.requests.filter { !$0.hasSuffix("/Views") }
        let counts = Dictionary(grouping: rails) { $0 }.mapValues(\.count)
        #expect(counts.count >= 2)
        #expect(counts.values.allSatisfy { $0 == 2 }, "\(counts)")
        #expect(content.isDegraded == (failures > 1))
    }

    // MARK: - Fixtures

    private static let url = URL(string: "https://192.0.2.10")!
    private static let identity = PlatformClientIdentity.make(clientIdentifier: "emby-read-repeat")

    private func model(_ backend: MediaBackendKind, _ server: ReadServer) -> AppModel {
        let model = AppModel(identity: Self.identity, activeBackend: backend, mediaBrowserSession: server.session)
        model.applyMediaBrowserSession(backend: backend, server: Self.url, token: "token",
                                       userID: "user", serverID: "server")
        return model
    }

    private func service(_ backend: MediaBackendKind, _ server: ReadServer) -> MediaBrowserBrowseService {
        MediaBrowserBrowseService(backend: backend, appModel: model(backend, server))
    }
}

/// Fails the first requests with HTTP 500, then answers every read with one item.
private final class ReadServer: @unchecked Sendable {
    static let item = #"{"Id":"1","Name":"Fixture","Type":"Movie"}"#
    static let page = #"{"Items":[\#(item)],"TotalRecordCount":1,"# + String(item.dropFirst())
    static let list = "[\(item)]"
    private static let views = #"{"Items":[{"Id":"movies","Name":"Movies","CollectionType":"movies"}]}"#

    let session: URLSession
    private let stub: TestURLProtocolStub
    private let state = TestLockedBox(State())

    private struct State {
        var requests: [String] = []
        var held: [TestHeldURLRequest] = []
    }

    init(failures: Int, failuresPerRail: Int = 0, body: String = page, holds: Bool = false) {
        let state = state
        stub = TestURLProtocolStub(onStart: { held in
            let request = held.request
            let isViews = request.url?.path.hasSuffix("/Views") == true
            let name = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            let fails = state.withValue { value -> Bool in
                value.requests.append(name)
                if holds { value.held.append(held) }
                let sameRequest = value.requests.filter { $0 == name }.count
                return value.requests.count <= failures || (!isViews && sameRequest <= failuresPerRail)
            }
            guard !holds else { return }
            let isLatest = request.url?.path.hasSuffix("/Latest") == true
            Self.finish(held, status: fails ? 500 : 200,
                        body: fails ? "interrupted" : isViews ? Self.views : isLatest ? Self.list : body)
        })
        session = URLSession(configuration: stub.configuration)
    }

    deinit {
        session.invalidateAndCancel()
        stub.invalidate()
    }

    var requests: [String] { state.value.requests }

    func answerHeld(status: Int) {
        let held = state.withValue { value -> [TestHeldURLRequest] in
            defer { value.held = [] }
            return value.held
        }
        for request in held where !request.isFinished { Self.finish(request, status: status, body: "interrupted") }
    }

    private static func finish(_ held: TestHeldURLRequest, status: Int, body: String) {
        held.finish(response: HTTPURLResponse(url: held.request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                              headerFields: ["Content-Type": "application/json"])!,
                    data: Data(body.utf8))
    }
}
