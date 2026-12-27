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

    /// Signs in at `entered`, whose public details are answered from `final`.
    private func signIn(_ backend: MediaBackendKind, at entered: String, answeredFrom final: String,
                        _ body: String = #"{"Id":"other"}"#) async throws -> (sent: [URL], model: AppModel, saved: URL?,
                                                                              state: AuthManager.State) {
        let sent = TestLockedBox<[URL]>([])
        let keychain = KeychainStore.inMemory()
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "sign-in-address"))
        let manager = AuthManager(appModel: model, keychain: keychain, authDataLoader: { request in
            sent.withValue { $0.append(request.url!) }
            return (Data(#"{"AccessToken":"new-token","ServerId":"other","User":{"Id":"user"}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, serverInfoLoader: { request in
            #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
            return (Data(body.utf8), HTTPURLResponse(url: URL(string: final)!, statusCode: 200, httpVersion: nil,
                                                     headerFields: nil)!)
        })
        let server = try #require(URL(string: entered))
        if backend == .jellyfin {
            await manager.loginToJellyfin(server: server, username: "u", password: "p")
        } else {
            await manager.loginToEmby(server: server, username: "u", password: "p")
        }
        return (sent.value, model, keychain.readMediaBrowserSession(for: backend)?.server, manager.state)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func signingInUsesAndSavesTheAddressBehindARedirect(_ backend: MediaBackendKind) async throws {
        let result = try await signIn(backend, at: "http://old.example.test",
                                      answeredFrom: "https://new.example.test/media/System/Info/Public")
        #expect(result.state == .authenticated)
        #expect(result.sent.map(\.absoluteString) == ["https://new.example.test/media/Users/AuthenticateByName"])
        #expect(result.saved?.absoluteString == "https://new.example.test/media")
        #expect(result.model.mediaBrowserServerBaseURL(for: backend) == result.saved)
    }

    @Test func signingInStopsWhenTheAddressLeadsToAnotherSite() async throws {
        let result = try await signIn(.jellyfin, at: "https://media.example.test",
                                      answeredFrom: "https://login.example.test/", "<html></html>")
        #expect(result.sent.isEmpty)
        #expect(result.saved == nil)
        #expect(result.state == .failed("This address leads to login.example.test, which didn’t answer as a Jellyfin "
            + "server. If your server is there, enter its full address."))
    }

    @Test func quickConnectStartsAtTheAddressBehindARedirect() async throws {
        let sent = TestLockedBox<[URL]>([])
        let manager = AuthManager(
            appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "quick-connect-address")),
            keychain: .inMemory(), authDataLoader: { request in
                sent.withValue { $0.append(request.url!) }
                return (Data("false".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                            headerFields: nil)!)
            }, serverInfoLoader: { _ in
                (Data(#"{"Id":"other"}"#.utf8),
                 HTTPURLResponse(url: URL(string: "https://new.example.test/System/Info/Public")!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!)
            })
        await manager.startJellyfinQuickConnect(server: try #require(URL(string: "http://old.example.test")))
        #expect(sent.value.map(\.host) == ["new.example.test"])
    }

    /// The saved sign-in stays where it is, and the message names the new address.
    @Test(arguments: ["http://old.example.test", "https://old.example.test"])
    func aSavedAddressThatRedirectsIsNamedAndKept(saved: String) async throws {
        for (id, expected) in [("home", "Your Jellyfin server’s address now leads to new.example.test/media. "
                                    + "Sign in again with that address."),
                               ("other", "Signed in, but the Jellyfin server could not be reached.")] {
            let answer: ServerAddressGate.Load = { _ in
                (Data(#"{"Id":"\#(id)"}"#.utf8),
                 HTTPURLResponse(url: URL(string: "https://new.example.test/media/System/Info/Public")!,
                                 statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let keychain = KeychainStore.inMemory()
            _ = keychain.saveSelectedBackend(.jellyfin)
            _ = keychain.saveMediaBrowserSession(backend: .jellyfin, serverURLString: saved,
                                                 accessToken: "test-token", userID: "user", serverID: "home")
            let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "saved-address"))
            let manager = AuthManager(appModel: model, keychain: keychain, authDataLoader: { request in
                // What a refused redirect looks like.
                (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!)
            }, addressGate: ServerAddressGate(load: answer), serverInfoLoader: answer)
            #expect(await manager.restoreSession())
            #expect(manager.state == .failed(expected))
            #expect(manager.restoreFailure == expected)
            #expect(keychain.readMediaBrowserSession(for: .jellyfin)?.server.absoluteString == saved)
            #expect(!model.isBrowseReady)
            // The next attempt has its own message.
            await manager.loginToJellyfin(server: try #require(URL(string: saved)), username: "u", password: "p")
            #expect(manager.restoreFailure == nil)
        }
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
