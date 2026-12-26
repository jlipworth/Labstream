import Foundation
import PMSKit
import Testing
@testable import Labstream

#if DEBUG || PERFORMANCE_AUDIT
@Suite("Fixture server session")
struct DebugFixtureServerSessionTests {
    private func arguments(backend: String = "jellyfin", url: String = "http://127.0.0.1:18096",
                           user: String? = "user") -> [String] {
        ["Labstream", "--fixture-server-backend", backend, "--fixture-server-url", url,
         "--fixture-server-token", "token", "--fixture-server-id", "server"]
            + (user.map { ["--fixture-server-user", $0] } ?? [])
    }

    @Test("Ordinary launches have no fixture session")
    func absentByDefault() {
        #expect(DebugFixtureServerSession(arguments: ["Labstream"]) == nil)
        #expect(DebugFixtureServerSession.current == nil)
    }

    @Test("Only loopback HTTP servers are accepted", arguments: [
        "http://192.0.2.10:8096", "https://plex.example.internal", "http://127.0.0.1.example.com", "file:///tmp",
    ])
    func rejectsOtherHosts(url: String) {
        #expect(DebugFixtureServerSession(arguments: arguments(url: url)) == nil)
    }

    @Test("Jellyfin and Emby need a user", arguments: ["jellyfin", "emby"])
    func requiresUser(backend: String) {
        #expect(DebugFixtureServerSession(arguments: arguments(backend: backend, user: nil)) == nil)
    }

    @Test("Media browser credentials reach the ordinary restore path", arguments: [MediaBackendKind.jellyfin, .emby])
    func seedsMediaBrowserKeychain(backend: MediaBackendKind) throws {
        let session = try #require(DebugFixtureServerSession(arguments: arguments(backend: backend.rawValue)))
        let keychain = session.makeKeychain()
        #expect(keychain.selectedBackend == backend)
        let saved = try #require(keychain.readMediaBrowserSession(for: backend))
        #expect(saved.server.absoluteString == "http://127.0.0.1:18096")
        #expect(saved.token == "token")
        #expect(saved.userID == "user")
        #expect(saved.serverID == "server")
    }

    @Test("Posters are kept between launches unless a launch asks for none")
    func posters() async throws {
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("FixtureSession-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: caches) }
        let request = PosterCacheRequest(backend: .jellyfin, serverID: "server", userID: "user",
                                         imagePath: "jellyfin://item/1/Primary?tag=1",
                                         pixelWidth: 1, pixelHeight: 1, sessionRevision: 1)
        let session = try #require(DebugFixtureServerSession(arguments: arguments()))
        let first = session.makePosterCache(in: caches)
        first.save(Data([1]), for: request)
        await first.waitForPendingWork()
        #expect(session.makePosterCache(in: caches).data(for: request) == Data([1]))
        let fresh = try #require(DebugFixtureServerSession(arguments: arguments() + ["--fixture-server-fresh-posters"]))
        #expect(fresh.makePosterCache(in: caches).data(for: request) == nil)
    }

    @MainActor
    @Test("Plex restores against the fixture server without plex.tv")
    func restoresPlex() async throws {
        let session = try #require(DebugFixtureServerSession(
            arguments: arguments(backend: "plex", url: "http://127.0.0.1:18098", user: nil)))
        let keychain = session.makeKeychain()
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "test"),
                             activeBackend: keychain.selectedBackend)
        let auth = AuthManager(appModel: model, keychain: keychain,
                               plexSessionDiscoverer: { _ in session.plexDiscovery })
        #expect(await auth.restoreSession())
        #expect(model.isBrowseReady)
        #expect(model.serverBaseURL == session.server)
        #expect(model.selectedServer?.clientIdentifier == "server")
    }
}
#endif
