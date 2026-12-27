import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

/// Checks against a real Plex server that the app's address test works without a token (#687).
/// Opt-in: `scripts/live-probe.sh --fixtures plex-identity`. Prints no address, ID or token.
///
/// A server without an account accepts local requests that have no token, so a plain answer proves
/// little. A request marked as forwarded from an outside address is refused everywhere that needs
/// sign-in, which shows that `/identity` does not.
struct LivePlexIdentityProbeTests {
    private let transport = LiveProbeTransport()

    @Test func liveIdentityNeedsNoToken() async throws {
        guard let config = LiveProbeConfig() else {
            print(">>> IDENTITY VERDICT: SKIP — PLEX_LIVE_SERVER / PLEX_LIVE_TOKEN are required.")
            return
        }
        // Learn the server's ID the signed-in way, then ask as the app does.
        let root = PlexRequest(url: config.server.appendingPathComponent("/"), method: "GET",
                               headers: PlexHeaders.standard(identity: config.identity, token: config.token))
        let id = try #require(PlexIdentityCheck.machineIdentifier(in: try await transport.send(root.urlRequest()).data))
        let request = PlexIdentityCheck.request(at: config.server)
        #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
        #expect(try await confirms(id, request))
        #expect(try await !confirms(id + "0", request))

        var outside = request
        outside.setValue("203.0.113.9", forHTTPHeaderField: "X-Forwarded-For")
        var library = URLRequest(url: config.server.appendingPathComponent("library/sections"))
        library.setValue("203.0.113.9", forHTTPHeaderField: "X-Forwarded-For")
        let refused = try await transport.send(library).status
        let identity = try await transport.send(outside).status
        print(">>> IDENTITY no token, from outside: library HTTP \(refused), identity HTTP \(identity)")
        #expect(refused == 401)
        #expect(try await confirms(id, outside))
        print(">>> IDENTITY VERDICT: done")
    }

    private func confirms(_ id: String, _ request: URLRequest) async throws -> Bool {
        let address = try #require(request.url)
        let (data, response) = try await URLSession.shared.data(for: request)
        return PlexIdentityCheck.confirms(serverID: id, at: address, data: data, response: response)
    }
}
