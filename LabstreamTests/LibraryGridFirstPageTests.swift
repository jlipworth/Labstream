import Foundation
import PMSKit
import SwiftUI
import Testing
@testable import Labstream

/// Mounts the real library grid and counts the first-page requests that leave the app (#652).
@Suite("Library grid first page", .serialized)
@MainActor
struct LibraryGridFirstPageTests {
    @Test(arguments: [MediaBackendKind.plex, .jellyfin, .emby])
    func openingALibraryRequestsItsFirstPageOnce(backend: MediaBackendKind) async throws {
        let library = try await MountedLibrary(backend: backend)
        defer { library.close() }

        let opened = await library.settledFirstPages(atLeast: 1).count
        #expect(opened == 1)
    }

    @Test(arguments: [MediaBackendKind.plex, .jellyfin, .emby])
    func savedSortAndFilterApplyToTheOnlyFirstPage(backend: MediaBackendKind) async throws {
        let library = try await MountedLibrary(backend: backend, savedSort: .titleDescending, savedFilter: .unwatched)
        defer { library.close() }

        let pages = await library.settledFirstPages(atLeast: 1)
        #expect(pages.count == 1)
        let query = LibraryServer.query(of: try #require(pages.first))
        if backend == .plex {
            #expect(query["sort"] == "titleSort:desc")
            #expect(query["unwatched"] == "1")
        } else {
            #expect(query["sortorder"] == "Descending")
            #expect(query["filters"] == "IsUnplayed")
        }
    }

    @Test(arguments: [MediaBackendKind.plex, .jellyfin, .emby])
    func returningKeepsTheGridAndSigningInAgainReloadsItOnce(backend: MediaBackendKind) async throws {
        let library = try await MountedLibrary(backend: backend)
        defer { library.close() }
        let opened = await library.settledFirstPages(atLeast: 1).count
        #expect(opened == 1)

        library.navigation.path = ["film"]
        try await Task.sleep(for: .milliseconds(800))
        library.navigation.path = []
        try await Task.sleep(for: .milliseconds(800))
        let returned = await library.settledFirstPages(atLeast: 1).count
        #expect(returned == 1)

        // Same server and user, new credential (#93).
        library.signIn(token: "second")
        let signedInAgain = await library.settledFirstPages(atLeast: 2).count
        #expect(signedInAgain == 2)
    }

    /// Emby can fail a request with HTTP 500 because a different one was dropped. One retry
    /// clears that; a server that keeps failing still reports its error.
    @Test(arguments: [1, 2])
    func embyPageIsRequestedOnceMoreAfterAServerError(failures: Int) async throws {
        let server = try await LibraryServer(backend: .emby, failures: failures)
        defer { server.stop() }
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "library-first-page"),
                             activeBackend: .emby)
        model.embyServerBaseURL = server.baseURL
        model.embyUserID = "user"
        model.embyAccessToken = "first"
        let source = LibraryPagingSource.emby(
            view: MediaBrowserLibraryLink(id: "1", title: "Movies", collectionType: "movies"), appModel: model)
        let paging = LibraryPagingModel()

        await paging.load(source: source) { true }

        #expect(paging.loadState == (failures == 1 ? .loaded : .failed("Server error (HTTP 500).")))
        #expect(server.requests.count == 2)
    }

    @Test func jellyfinAndEmbyServerErrorsNameTheirStatus() {
        #expect(friendlyMessage(JellyfinBrowseService.ServiceError.http(503)) == "Server error (HTTP 503).")
        #expect(friendlyMessage(EmbyBrowseService.ServiceError.http(500)) == "Server error (HTTP 500).")
    }
}

@MainActor
@Observable
private final class LibraryNavigation {
    var path: [String] = []
}

private struct LibraryHost: View {
    @Bindable var navigation: LibraryNavigation
    let source: LibraryGridSource
    let model: AppModel

    var body: some View {
        NavigationStack(path: $navigation.path) {
            LibraryGridView(source: source)
                .navigationDestination(for: String.self) { Text($0) }
        }
        .environment(model)
    }
}

@MainActor
private final class MountedLibrary {
    let navigation = LibraryNavigation()
    private let backend: MediaBackendKind
    private let model: AppModel
    private let server: LibraryServer
    private let preferencePrefix: String
    #if os(macOS)
    private let window: NSWindow
    #else
    private let window: UIWindow
    #endif

    init(backend: MediaBackendKind,
         savedSort: LibraryBrowseSort? = nil,
         savedFilter: LibraryBrowseFilter? = nil) async throws {
        self.backend = backend
        server = try await LibraryServer(backend: backend)
        let identity = PlatformClientIdentity.make(clientIdentifier: "library-first-page")
        model = AppModel(identity: identity, activeBackend: backend,
                         client: server.plexSession.map { PlexClient(session: $0, identity: identity) })
        let source: LibraryGridSource
        switch backend {
        case .plex:
            model.serverBaseURL = server.baseURL
            source = .plex(PlexSection(key: "1", title: "Movies", type: "movie"))
        case .jellyfin:
            model.jellyfinServerBaseURL = server.baseURL
            model.jellyfinServerID = server.id
            model.jellyfinUserID = "user"
            source = .jellyfin(MediaBrowserLibraryLink(id: "1", title: "Movies", collectionType: "movies"))
        case .emby:
            model.embyServerBaseURL = server.baseURL
            model.embyServerID = server.id
            model.embyUserID = "user"
            source = .emby(MediaBrowserLibraryLink(id: "1", title: "Movies", collectionType: "movies"))
        }
        let serverUser = try #require(model.stableServerUserKey(for: backend))
        preferencePrefix = "libraryBrowse.\(serverUser):\(source.capabilityIdentity)"
        if let savedSort { UserDefaults.standard.set(savedSort.rawValue, forKey: "\(preferencePrefix).sort") }
        if let savedFilter { UserDefaults.standard.set(savedFilter.rawValue, forKey: "\(preferencePrefix).filter") }

        let root = LibraryHost(navigation: navigation, source: source, model: model)
        #if os(macOS)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        signIn(token: "first")
        window.contentView = NSHostingView(rootView: root)
        window.orderFront(nil)
        #else
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        signIn(token: "first")
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        #endif
    }

    func signIn(token: String) {
        switch backend {
        case .plex: model.serverToken = token
        case .jellyfin: model.jellyfinAccessToken = token
        case .emby: model.embyAccessToken = token
        }
    }

    /// The first-page requests so far, once `count` have arrived and a duplicate has had time to.
    func settledFirstPages(atLeast count: Int) async -> [URL] {
        _ = await eventually(timeout: .seconds(10)) { firstPages.count >= count }
        try? await Task.sleep(for: .milliseconds(700))
        return firstPages
    }

    private var firstPages: [URL] {
        server.requests.filter(LibraryServer.isFirstPage)
    }

    func close() {
        #if os(macOS)
        window.contentView = nil
        window.close()
        #else
        window.rootViewController = nil
        window.isHidden = true
        #endif
        server.stop()
        UserDefaults.standard.removeObject(forKey: "\(preferencePrefix).sort")
        UserDefaults.standard.removeObject(forKey: "\(preferencePrefix).filter")
    }
}

/// A media server with one film. It records the requests it gets.
///
/// A stub sees each request when the app starts it. A real server only sees one that was sent, so it
/// can miss a duplicate load that is cancelled at once (#652). Plex lets a test supply the session, so
/// it gets the stub. Jellyfin and Emby browse through `ServerSession.shared`, which a stub cannot
/// join, so they get a real server.
private final class LibraryServer: Sendable {
    let id: String
    let baseURL: URL
    /// Plex only: the session to browse with.
    let plexSession: URLSession?
    private let http: TestHTTPServer?
    private let stub: TestURLProtocolStub?
    private let stubbed: TestLockedBox<[URL]>

    /// Slow enough that a duplicate load starts before the first answer could satisfy it.
    private static let delay = 0.2

    /// `failures` is how many first pages get HTTP 500 before one succeeds.
    init(backend: MediaBackendKind, failures: Int = 0) async throws {
        let id = UUID().uuidString.lowercased()
        let stubbed = TestLockedBox<[URL]>([])
        self.id = id
        self.stubbed = stubbed
        let failuresLeft = TestLockedBox(failures)
        let answer: @Sendable (URL) -> (status: Int, body: String) = { url in
            guard Self.isFirstPage(url) else { return (404, "{}") }
            let fails = failuresLeft.withValue { left in
                guard left > 0 else { return false }
                left -= 1
                return true
            }
            return (fails ? 500 : 200, backend == .plex
                ? #"{"MediaContainer":{"totalSize":1,"Metadata":[{"ratingKey":"1","title":"Film","type":"movie"}]}}"#
                : #"{"Items":[{"Id":"1","Name":"Film","Type":"Movie"}],"TotalRecordCount":1}"#)
        }
        if backend == .plex {
            guard let url = URL(string: "https://\(id).library-first-page.invalid") else { throw URLError(.badURL) }
            baseURL = url
            let stub = TestURLProtocolStub(onStart: { held in
                guard let url = held.url else { return }
                stubbed.withValue { $0.append(url) }
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) {
                    let (status, body) = answer(url)
                    held.finish(status: status, body: Data(body.utf8))
                }
            })
            self.stub = stub
            plexSession = URLSession(configuration: stub.configuration)
            http = nil
        } else {
            let http = try await TestHTTPServer { request in
                try? await Task.sleep(for: .seconds(Self.delay))
                guard let url = URL(string: request.target) else {
                    Issue.record("Unreadable request: \(request.target)")
                    return .init()
                }
                let (status, body) = answer(url)
                var response = TestHTTPServer.Response(body)
                response.status = status
                return response
            }
            self.http = http
            stub = nil
            plexSession = nil
            baseURL = http.baseURL
        }
    }

    /// Every request so far, in order.
    var requests: [URL] {
        http?.requests.compactMap { URL(string: $0.target) } ?? stubbed.value
    }

    func stop() {
        http?.stop()
        // The view can still start a request, and on an invalidated session that raises an exception.
        stub?.invalidate()
    }

    /// Decoded values by lowercase name: Jellyfin sends `startIndex` where Emby sends `StartIndex`.
    static func query(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    static func isFirstPage(_ url: URL) -> Bool {
        let query = query(of: url)
        return query["startindex"] == "0" || query["x-plex-container-start"] == "0"
    }
}
