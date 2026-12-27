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
        let library = try MountedLibrary(backend: backend)
        defer { library.close() }

        #expect(await library.settledFirstPages(atLeast: 1).count == 1)
    }

    @Test(arguments: [MediaBackendKind.plex, .jellyfin, .emby])
    func savedSortAndFilterApplyToTheOnlyFirstPage(backend: MediaBackendKind) async throws {
        let library = try MountedLibrary(backend: backend, savedSort: .titleDescending, savedFilter: .unwatched)
        defer { library.close() }

        let pages = await library.settledFirstPages(atLeast: 1)
        #expect(pages.count == 1)
        let query = LibraryServerStub.query(of: try #require(pages.first))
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
        let library = try MountedLibrary(backend: backend)
        defer { library.close() }
        #expect(await library.settledFirstPages(atLeast: 1).count == 1)

        library.navigation.path = ["film"]
        try await Task.sleep(for: .milliseconds(800))
        library.navigation.path = []
        try await Task.sleep(for: .milliseconds(800))
        #expect(await library.settledFirstPages(atLeast: 1).count == 1)

        // Same server and user, new credential (#93).
        library.signIn(token: "second")
        #expect(await library.settledFirstPages(atLeast: 2).count == 2)
    }

    /// Emby can fail a request with HTTP 500 because a different one was dropped. One retry
    /// clears that; a server that keeps failing still reports its error.
    @Test(arguments: [1, 2])
    func embyPageIsRequestedOnceMoreAfterAServerError(failures: Int) async throws {
        _ = LibraryServerStub.register
        let host = "\(UUID().uuidString.lowercased()).\(LibraryServerStub.domain)"
        LibraryServerStub.failures.withValue { $0[host] = failures }
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "library-first-page"),
                             activeBackend: .emby)
        model.embyServerBaseURL = URL(string: "https://\(host)")
        model.embyUserID = "user"
        model.embyAccessToken = "first"
        let source = LibraryPagingSource.emby(
            view: MediaBrowserLibraryLink(id: "1", title: "Movies", collectionType: "movies"), appModel: model)
        let paging = LibraryPagingModel()

        await paging.load(source: source) { true }

        #expect(paging.loadState == (failures == 1 ? .loaded : .failed("Server error (HTTP 500).")))
        #expect(LibraryServerStub.requests.value.filter { $0.host == host }.count == 2)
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
    private let host: String
    private let preferencePrefix: String
    #if os(macOS)
    private let window: NSWindow
    #else
    private let window: UIWindow
    #endif

    init(backend: MediaBackendKind,
         savedSort: LibraryBrowseSort? = nil,
         savedFilter: LibraryBrowseFilter? = nil) throws {
        _ = LibraryServerStub.register
        self.backend = backend
        host = "\(UUID().uuidString.lowercased()).\(LibraryServerStub.domain)"
        let server = try #require(URL(string: "https://\(host)"))
        model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "library-first-page"),
                         activeBackend: backend)
        let source: LibraryGridSource
        switch backend {
        case .plex:
            model.serverBaseURL = server
            source = .plex(PlexSection(key: "1", title: "Movies", type: "movie"))
        case .jellyfin:
            model.jellyfinServerBaseURL = server
            model.jellyfinUserID = "user"
            source = .jellyfin(MediaBrowserLibraryLink(id: "1", title: "Movies", collectionType: "movies"))
        case .emby:
            model.embyServerBaseURL = server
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
        LibraryServerStub.requests.value.filter { $0.host == host && LibraryServerStub.isFirstPage($0) }
    }

    func close() {
        #if os(macOS)
        window.contentView = nil
        window.close()
        #else
        window.rootViewController = nil
        window.isHidden = true
        #endif
        UserDefaults.standard.removeObject(forKey: "\(preferencePrefix).sort")
        UserDefaults.standard.removeObject(forKey: "\(preferencePrefix).filter")
    }
}

/// Answers for its own domain on `URLSession.shared`, which the browse services use. Registered
/// once and never removed, because tests run at the same time.
private final class LibraryServerStub: URLProtocol, @unchecked Sendable {
    static let register: Void = { _ = URLProtocol.registerClass(LibraryServerStub.self) }()
    static let domain = "library-first-page.invalid"
    static let requests = TestLockedBox<[URL]>([])
    /// How many more first pages each host answers with HTTP 500.
    static let failures = TestLockedBox<[String: Int]>([:])
    private let stopped = TestLockedBox(false)

    /// Decoded values by lowercase name: Jellyfin sends `startIndex` where Emby sends `StartIndex`.
    static func query(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    static func isFirstPage(_ url: URL) -> Bool {
        let query = query(of: url)
        return query["startindex"] == "0" || query["x-plex-container-start"] == "0"
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(domain) == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.withValue { $0 = true } }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withValue { $0.append(url) }
        let firstPage = Self.isFirstPage(url)
        let fails = firstPage && Self.failures.withValue { failures in
            guard let host = url.host, let left = failures[host], left > 0 else { return false }
            failures[host] = left - 1
            return true
        }
        let body = if !firstPage {
            "{}"
        } else if url.path.hasPrefix("/library/sections/") {
            #"{"MediaContainer":{"totalSize":1,"Metadata":[{"ratingKey":"1","title":"Film","type":"movie"}]}}"#
        } else {
            #"{"Items":[{"Id":"1","Name":"Film","Type":"Movie"}],"TotalRecordCount":1}"#
        }
        // Slow enough that a duplicate load starts before the first answer could satisfy it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [self] in
            guard !stopped.value,
                  let response = HTTPURLResponse(url: url, statusCode: fails ? 500 : firstPage ? 200 : 404,
                                                 httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
