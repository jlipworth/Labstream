#if DEBUG || PERFORMANCE_AUDIT
import Foundation
import PMSKit

/// Launches the app against one of the local Docker servers from `scripts/fixture-servers.py`,
/// without sign-in. Unlike `--ui-testing-fixture`, nothing is stubbed: requests, decoding,
/// artwork, playback and downloads all run against the real server.
///
/// Also compiled into PerformanceAudit, the optimized nonshipping build, so benchmarks can use it.
/// Release builds never contain it, and only loopback servers are accepted.
struct DebugFixtureServerSession: Sendable {
    let backend: MediaBackendKind
    let server: URL
    let token: String
    /// The Plex machine identifier, or the Jellyfin/Emby server ID.
    let serverID: String
    /// Jellyfin and Emby only.
    let userID: String?
    /// Start without saved posters, so each measured launch downloads them.
    let startsWithoutPosters: Bool

    static let current = Self(arguments: ProcessInfo.processInfo.arguments)

    init?(arguments: [String]) {
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let backend = value("--fixture-server-backend").flatMap(MediaBackendKind.init(rawValue:)),
              let server = value("--fixture-server-url").flatMap({ URL(string: $0) }),
              server.scheme == "http", ["127.0.0.1", "localhost"].contains(server.host()),
              let token = value("--fixture-server-token"),
              let serverID = value("--fixture-server-id") else { return nil }
        let userID = value("--fixture-server-user")
        guard backend == .plex || userID != nil else { return nil }
        self.backend = backend
        self.server = server
        self.token = token
        self.serverID = serverID
        self.userID = userID
        startsWithoutPosters = arguments.contains("--fixture-server-fresh-posters")
    }

    /// Kept apart from the posters of a real session in the same app.
    func makePosterCache(in caches: URL) -> PosterDiskCache {
        let removals = startsWithoutPosters ? MediaBackendKind.allCases.map(\.rawValue) : []
        return PosterDiskCache(directory: caches.appendingPathComponent("FixturePosters", isDirectory: true),
                               unfinishedRemovals: .init(load: { removals }, save: { _ in }))
    }

    /// Credentials for this launch only. The real Keychain is never read or written, and the
    /// ordinary restore path picks the session up from here.
    func makeKeychain() -> KeychainStore {
        let store = KeychainStore.inMemory()
        _ = store.saveSelectedBackend(backend)
        if let userID {
            store.saveMediaBrowserSession(backend: backend, serverURLString: server.absoluteString,
                                          accessToken: token, userID: userID, serverID: serverID)
        } else {
            _ = store.saveToken(token)
        }
        return store
    }

    /// Stands in for plex.tv server discovery, which an unclaimed server never appears in.
    var plexDiscovery: PlexSessionDiscovery {
        let device = PlexDevice(name: "Labstream Fixtures", clientIdentifier: serverID, provides: "server",
                                accessToken: token,
                                connections: [PlexConnection(uri: server.absoluteString, local: true, relay: false)])
        return PlexSessionDiscovery(servers: [device], selectedServer: device, serverToken: token,
                                    baseURL: server, isLocal: true, accountProfile: nil)
    }
}
#endif
