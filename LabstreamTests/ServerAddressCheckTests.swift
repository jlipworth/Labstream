import Foundation
import PMSKit
import Testing
@testable import Labstream

/// A saved session on an `http` address is used once the user's own server answers there.
@MainActor
struct ServerAddressCheckTests {
    private static let address = "http://192.0.2.10:8096"

    @MainActor
    private final class Fixture {
        /// The server at the address. `nil` means nothing answers.
        let serverID: TestLockedBox<String?>
        let questions = TestLockedBox<[URLRequest]>([])
        let signedInRequests = TestLockedBox<[URLRequest]>([])
        let status = TestLockedBox(200)
        let keychain = KeychainStore.inMemory()
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "address-check"))
        let gate: ServerAddressGate
        let manager: AuthManager
        let backend: MediaBackendKind

        init(_ backend: MediaBackendKind, answers id: String?, address: String = ServerAddressCheckTests.address) {
            self.backend = backend
            serverID = TestLockedBox(id)
            let serverID = serverID, questions = questions, sent = signedInRequests, status = status
            gate = ServerAddressGate { request in
                questions.withValue { $0.append(request) }
                guard let id = serverID.value else { throw URLError(.timedOut) }
                return (Data(#"{"Id":"\#(id)"}"#.utf8), Self.response(request, 200))
            }
            _ = keychain.saveSelectedBackend(backend)
            _ = keychain.saveMediaBrowserSession(backend: backend, serverURLString: address,
                                                 accessToken: "test-token", userID: "user", serverID: "home")
            manager = AuthManager(appModel: model, keychain: keychain, authDataLoader: { request in
                sent.withValue { $0.append(request) }
                let body = request.httpMethod == "POST"
                    ? #"{"AccessToken":"new-token","ServerId":"other","User":{"Id":"user"}}"# : #"{"Id":"user"}"#
                return (Data(body.utf8), Self.response(request, status.value))
            }, addressGate: gate)
        }

        var savedToken: String? { keychain.readMediaBrowserSession(for: backend)?.token }

        nonisolated private static func response(_ request: URLRequest, _ status: Int) -> URLResponse {
            HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby], ["other-server", nil])
    func theSavedSignInStaysPutUntilTheServerAnswers(_ backend: MediaBackendKind, answer: String?) async {
        let f = Fixture(backend, answers: answer)
        f.status.withValue { $0 = 401 }
        #expect(await f.manager.restoreSession())
        #expect(f.manager.sessionRestoreOutcome == .temporarilyUnavailable)
        #expect(f.signedInRequests.value.isEmpty)
        #expect(f.savedToken == "test-token")
        #expect(!f.model.isBrowseReady)
        #expect(f.questions.value.allSatisfy { $0.allHTTPHeaderFields == ["Accept": "application/json"] })

        f.status.withValue { $0 = 200 }
        f.serverID.withValue { $0 = "home" }
        #expect(await f.manager.restoreSession())
        #expect(f.model.isBrowseReady)
        #expect(f.signedInRequests.value.count == 1)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func theServerCanEndTheSignIn(_ backend: MediaBackendKind) async {
        let f = Fixture(backend, answers: "home")
        f.status.withValue { $0 = 401 }
        _ = await f.manager.restoreSession()
        #expect(f.manager.sessionRestoreOutcome == .invalidCredential)
        #expect(f.savedToken == nil)
    }

    @Test func httpsNeedsNoQuestion() async {
        let f = Fixture(.jellyfin, answers: nil, address: "https://192.0.2.10:8096")
        #expect(await f.manager.restoreSession())
        #expect(f.model.isBrowseReady)
        #expect(f.questions.value.isEmpty)
    }

    @Test(arguments: [("home", 1), ("other-server", 0)])
    func signingOutTellsTheUsersServer(id: String, requests: Int) async {
        let f = Fixture(.jellyfin, answers: "home")
        #expect(await f.manager.restoreSession())
        f.signedInRequests.withValue { $0 = [] }
        f.questions.withValue { $0 = [] }
        f.serverID.withValue { $0 = id }
        f.manager.signOut()
        #expect(f.savedToken == nil)
        for _ in 0..<200 where f.questions.value.isEmpty || f.signedInRequests.value.count < requests {
            try? await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<100 { await Task.yield() }
        #expect(f.questions.value.count == 1)
        #expect(f.signedInRequests.value.count == requests)
    }

    /// The server was set up again, so it has a new ID at the old address.
    @Test func signingInAgainWorksWhenTheServerWasReplaced() async throws {
        let f = Fixture(.jellyfin, answers: "other")
        _ = await f.manager.restoreSession()
        #expect(!f.model.isBrowseReady)
        await f.manager.loginToJellyfin(server: try #require(URL(string: Self.address)), username: "u", password: "p")
        #expect(f.manager.state == .authenticated)
        #expect(f.model.jellyfinServerID == "other")
    }

    @Test func aNetworkChangeAsksAgain() async {
        let f = Fixture(.jellyfin, answers: "home")
        #expect(await f.manager.restoreSession())
        let url = URL(string: Self.address)
        #expect(f.gate.isReady(url))
        f.manager.networkChanged(.init(isOnline: true, fingerprint: "elsewhere"))
        #expect(!f.gate.isReady(url))
    }
}
