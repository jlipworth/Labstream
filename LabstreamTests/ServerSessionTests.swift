import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #609: server requests carry the account's token, so nothing about them may reach the disk.
/// These use a real server because a `URLProtocol` stub replaces the caching being tested.
@Suite(.serialized)
@MainActor
struct ServerSessionTests {
    private nonisolated static let token = "609-secret"
    private nonisolated static let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nindex.m3u8?X-Plex-Token=\(token)\n"
    private nonisolated static let child = "#EXTM3U\n#EXT-X-MAP:URI=\"header?X-Plex-Token=\(token)\"\n#EXTINF:10,\n0.m4s?X-Plex-Token=\(token)\n"

    /// Answers with the caching headers a real Plex server sends (`no-cache`, which still allows a
    /// client to store the response), and a cookie.
    private func makeServer() async throws -> TestHTTPServer {
        try await TestHTTPServer { request in
            let body = switch request.name {
            case "start.m3u8": Self.master
            case "index.m3u8": Self.child
            default: "{}"
            }
            return .init(body, headers: ["Cache-Control": "no-cache", "Set-Cookie": "visit=1; Path=/; Max-Age=9999"])
        }
    }

    private func request(_ url: URL) -> URLRequest { URLRequest(url: url) }

    /// Cookies ignore the port, so one left behind would reach the next test's server too.
    private func removeSharedCookies(for server: TestHTTPServer) {
        HTTPCookieStorage.shared.cookies(for: server.baseURL)?.forEach(HTTPCookieStorage.shared.deleteCookie)
    }

    /// The first half shows that `URLSession.shared` really does store these responses, so the
    /// second half can fail.
    @Test func playbackWarmupLeavesNothingInTheSharedCacheOrCookies() async throws {
        let server = try await makeServer()
        removeSharedCookies(for: server)
        defer { removeSharedCookies(for: server); server.stop() }
        let result = await HLSSessionPrewarmer.prewarm(startURL: server.url("/start.m3u8?X-Plex-Token=\(Self.token)"),
                                                       headers: [:], budgetSeconds: 5)
        #expect(result.outcome == .ready)
        let warmed = server.requests.map { server.url($0.target) }
        #expect(warmed.map(\.lastPathComponent) == ["start.m3u8", "index.m3u8", "header", "0.m4s"])
        #expect(HTTPCookieStorage.shared.cookies(for: server.baseURL)?.isEmpty != false)
        #expect(server.requests.last?.headers["cookie"] == "visit=1", "kept in memory, as a proxy may need it")

        // Storing happens in the background. Once this later request is stored, the earlier ones
        // would have been too.
        let control = request(server.url("/control.m3u8?X-Plex-Token=\(Self.token)"))
        var stored = false
        for _ in 0..<50 where !stored {
            _ = try await URLSession.shared.data(for: control)
            try await Task.sleep(for: .milliseconds(100))
            stored = URLCache.shared.cachedResponse(for: control) != nil
        }
        #expect(stored, "URLSession.shared no longer stores these responses, so this test proves nothing")
        for url in warmed { #expect(URLCache.shared.cachedResponse(for: request(url)) == nil, "\(url.lastPathComponent)") }

        URLCache.shared.removeCachedResponse(for: control)
    }

    /// A new connection to a distant server costs two or three round trips before playback can start.
    @Test func warmupReusesTheConnectionOfThePlaybackDecision() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        let identity = ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1", deviceName: "Test")
        try await PlexClient(identity: identity).send(PlexRequest(url: server.url("/decision"), method: "GET"))
        for _ in 0..<2 {
            let result = await HLSSessionPrewarmer.prewarm(startURL: server.url("/start.m3u8"), headers: [:], budgetSeconds: 5)
            #expect(result.outcome == .ready)
        }
        // Reading only the first byte of a segment cancels its request, which may close that connection.
        #expect(server.requests.count == 9)
        #expect(server.connectionCount <= 3)
        #expect(server.requests.prefix(4).map(\.name) == ["decision", "start.m3u8", "index.m3u8", "header"])
        #expect(Set(server.requests.prefix(4).map(\.connection)).count == 1)
    }

    @Test func jellyfinAndEmbyAskForPlaybackOnTheSameSession() {
        let model = AppModel(identity: ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1",
                                                      deviceName: "Test"), activeBackend: .jellyfin)
        #expect(MediaBrowserBrowseService(backend: .emby, appModel: model).session === ServerSession.shared)
        #expect(JellyfinBrowseService(appModel: model).session === ServerSession.shared)
        #expect(EmbyBrowseService(appModel: model).session === ServerSession.shared)
    }

    /// A cookie from the server shows which session sent the request: `URLSession.shared` keeps it.
    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func suggestionsAndMusicStopsStayOutOfTheSharedSession(_ backend: MediaBackendKind) async throws {
        let server = try await makeServer()
        removeSharedCookies(for: server)
        defer { removeSharedCookies(for: server); server.stop() }
        let model = AppModel(identity: ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1",
                                                      deviceName: "Test"), activeBackend: backend)
        model.applyMediaBrowserSession(backend: backend, server: server.baseURL, token: Self.token,
                                       userID: "user", serverID: "server")
        _ = try? await SystemSuggestionRepository(isEnabled: { true }).suggestions(appModel: model)
        let suggestionRequests = server.requests.count
        #expect(suggestionRequests > 0)
        let context = try DetailPlaybackLauncher.context(backend: backend, appModel: model)
        await MusicStreamResolver.stopConversion(MusicPlaySession(id: "play", context: context), appModel: model)
        #expect(server.requests.count > suggestionRequests)
        #expect(HTTPCookieStorage.shared.cookies(for: server.baseURL)?.isEmpty != false)
    }

    /// Only what is stored may differ from `URLSession.shared`.
    @Test func onlyStorageDiffersFromTheSharedSession() async throws {
        let ours = ServerSession.shared.configuration, shared = URLSession.shared.configuration
        #expect(ours.urlCache == nil)
        #expect(ours.httpCookieStorage !== HTTPCookieStorage.shared)
        #expect(ours.urlCredentialStorage !== URLCredentialStorage.shared)
        #expect(ours.httpShouldSetCookies == shared.httpShouldSetCookies)
        #expect(ours.httpCookieAcceptPolicy == shared.httpCookieAcceptPolicy)
        #expect(ServerSession.shared.delegate == nil)
        #expect(ours.requestCachePolicy == shared.requestCachePolicy)
        #expect(ours.timeoutIntervalForRequest == shared.timeoutIntervalForRequest)
        #expect(ours.timeoutIntervalForResource == shared.timeoutIntervalForResource)
        #expect(ours.waitsForConnectivity == shared.waitsForConnectivity)
        #expect(ours.httpMaximumConnectionsPerHost == shared.httpMaximumConnectionsPerHost)

        let server = try await makeServer()
        defer { removeSharedCookies(for: server); server.stop() }
        _ = try await ServerSession.shared.data(for: request(server.url("/a")))
        _ = try await URLSession.shared.data(for: request(server.url("/a")))
        #expect(server.requests.count == 2)
        let headers = server.requests.map { $0.headers.filter { $0.key != "cookie" } }
        #expect(headers.first == headers.last)
        URLCache.shared.removeCachedResponse(for: request(server.url("/a")))
    }

    @Test func whatEarlierVersionsSavedIsClearedOnce() throws {
        let preferences = TestUserDefaults()
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        let saved = request(try #require(URL(string: "https://plex.example.internal/start.m3u8?X-Plex-Token=\(Self.token)")))
        func save() throws {
            let response = try #require(HTTPURLResponse(url: saved.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("x".utf8)), for: saved)
        }
        try save()
        #expect(cache.cachedResponse(for: saved) != nil)
        ServerSession.clearSavedRequestsOnce(cache: cache, defaults: preferences.defaults)
        #expect(cache.cachedResponse(for: saved) == nil)
        try save()
        ServerSession.clearSavedRequestsOnce(cache: cache, defaults: preferences.defaults)
        #expect(cache.cachedResponse(for: saved) != nil)
    }
}
