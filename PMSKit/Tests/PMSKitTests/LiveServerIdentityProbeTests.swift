import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

/// Checks against the local Docker servers that the address check works without a token, and that the
/// server ID saved at sign-in is the one the check sees. Runs with `scripts/live-probe.sh --fixtures`.
/// Prints no address, ID or token.
struct LiveServerIdentityProbeTests {
    @Test(arguments: [(MediaBackendID.jellyfin, "JELLYFIN_SERVER_URL"), (.emby, "EMBY_LIVE_SERVER")])
    func liveSignInAndAddressCheckReportTheSameServer(_ backend: MediaBackendID, variable: String) async throws {
        // Only the Docker servers have this account.
        guard let address = ProcessInfo.processInfo.environment[variable],
              let server = URL(string: address), server.host == "127.0.0.1" || server.host == "localhost" else {
            print(">>> SERVER-ID \(backend.rawValue) VERDICT: SKIP — needs the local fixture servers.")
            return
        }
        let dialect: MediaBrowserLibraryQueryDialect = backend == .emby ? .emby : .jellyfin
        let identity = MediaBrowserClientIdentity(client: "Labstream", device: "Probe",
                                                  deviceId: "labstream-server-id-probe", version: "1")
        let signIn = try MediaBrowserAuth.authenticateByNameRequest(
            dialect: dialect, server: server, username: "fixture", password: "fixture-password", identity: identity)
        let (data, _) = try await URLSession.shared.data(for: signIn)
        let session = try JSONDecoder().decode(MediaBrowserAuthenticationResult.self, from: data)
        let token = try #require(session.accessToken), id = try #require(session.serverId)

        let gate = ServerAddressGate()
        gate.addServer(id, backend: backend, addresses: [server])
        #expect(!gate.isReady(server))
        let user = try MediaBrowserAuth.currentUserRequest(dialect: dialect, server: server, token: token,
                                                           identity: identity, userId: session.user?.id)
        let (_, answer) = try await URLSession.shared.serverData(for: user, gate: gate)
        #expect((answer as? HTTPURLResponse)?.statusCode == 200)
        #expect(gate.isReady(server))

        let otherGate = ServerAddressGate()
        otherGate.addServer(id + "0", backend: backend, addresses: [server])
        await #expect(throws: URLError.self) { try await URLSession.shared.serverData(for: user, gate: otherGate) }

        let signOut = try MediaBrowserAuth.logoutRequest(dialect: dialect, server: server, token: token,
                                                         identity: identity, userId: session.user?.id)
        _ = try await URLSession.shared.data(for: signOut)
        print(">>> SERVER-ID \(backend.rawValue) VERDICT: PASS")
    }
}
