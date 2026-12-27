import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Every way the app tests a Plex server's addresses: no token is sent, and only an answer with the
/// expected server ID can be used.
@MainActor
struct PlexIdentityRequestTests {
    enum Entry: CaseIterable { case launch, rediscover, selectServer, networkChange, settingsCheck }

    @Test(arguments: Entry.allCases)
    func theAddressTestSendsNoToken(_ entry: Entry) async throws {
        let f = Fixture(ids: ["lan.example.test": "server-1", "remote.example.test": "server-1"])
        await f.run(entry)
        let requests = f.requests.value
        #expect(!requests.isEmpty)
        for request in requests {
            #expect(request.url?.path == "/identity")
            #expect(request.url?.query == nil)
            #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
            #expect(request.httpBody == nil)
        }
        #expect(f.usesConfirmedAddress(after: entry, expected: "https://lan.example.test:32400"))
    }

    /// The LAN address answers first, but as another server or without an ID.
    @Test(arguments: Entry.allCases, ["server-2", ""])
    func anotherServersAnswerIsNeverUsed(_ entry: Entry, wrongID: String) async throws {
        let f = Fixture(ids: ["lan.example.test": wrongID, "remote.example.test": "server-1"])
        await f.run(entry)
        #expect(f.usesConfirmedAddress(after: entry, expected: "https://remote.example.test:32400"))
    }

    @Test func theSettingsCheckReportsNoAnswerWhenEveryAddressIsAnotherServer() async {
        let f = Fixture(ids: ["lan.example.test": "server-2", "remote.example.test": ""])
        #expect(await !f.manager.probePlexServer(id: "server-1"))
    }

    @Test func aServerWithoutAnIDIsNeverUsed() async {
        let f = Fixture(ids: ["lan.example.test": "", "remote.example.test": "server-1"], serverID: "")
        #expect(await !f.manager.probePlexServer(id: ""))
        await #expect(throws: (any Error).self) { try await f.manager.selectPlexServer(id: "") }
    }

    @MainActor
    final class Fixture {
        let requests = TestLockedBox<[URLRequest]>([])
        let model: AppModel
        let manager: AuthManager
        private let serverID: String
        private let stub: TestURLProtocolStub
        private var reachable: Bool?

        init(ids: [String: String], serverID: String = "server-1") {
            self.serverID = serverID
            let lan = "https://lan.example.test:32400", remote = "https://remote.example.test:32400"
            // plex.tv's list of servers. Nothing here reaches the network.
            stub = TestURLProtocolStub { request in
                let body = """
                [{"name":"One","clientIdentifier":"\(serverID)","provides":"server","accessToken":"server-token",
                  "connections":[{"uri":"\(lan)","local":true,"relay":false},
                                 {"uri":"\(remote)","local":false,"relay":false}]}]
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(body.utf8))
            }
            let identity = ClientIdentity(clientIdentifier: "device", product: "Labstream", version: "1",
                                          deviceName: "Test")
            model = AppModel(identity: identity,
                             client: PlexClient(session: URLSession(configuration: stub.configuration),
                                                identity: identity))
            let keychain = KeychainStore.inMemory()
            _ = keychain.saveToken("account-token")
            _ = keychain.saveSelectedBackend(.plex)
            let requests = requests
            manager = AuthManager(
                appModel: model, keychain: keychain,
                plexIdentityLoader: { request in
                    requests.withValue { $0.append(request) }
                    let id = ids[request.url?.host ?? ""] ?? ""
                    let body = id.isEmpty ? #"{"MediaContainer":{}}"#
                        : #"{"MediaContainer":{"machineIdentifier":"\#(id)"}}"#
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                             headerFields: nil)!)
                },
                plexProfileLoader: { _ in nil },
                authSleep: { _ in try Task.checkCancellation() })
            let server = PlexDevice(name: "One", clientIdentifier: serverID, provides: "server",
                                    accessToken: "server-token",
                                    connections: [.init(uri: lan, local: true, relay: false),
                                                  .init(uri: remote, local: false, relay: false)])
            // Start at an address that is no longer listed and answers as no server.
            model.applyPlexBrowseSession(accountToken: "account-token", servers: [server], selectedServer: server,
                                         serverToken: "server-token",
                                         baseURL: URL(string: "https://old.example.test:32400")!,
                                         isLocal: false, accountProfile: nil)
        }

        func run(_ entry: Entry) async {
            switch entry {
            case .launch: _ = await manager.restoreSession()
            case .rediscover: try? await manager.refreshServers()
            case .selectServer: try? await manager.selectPlexServer(id: serverID)
            case .settingsCheck: reachable = await manager.probePlexServer(id: serverID)
            case .networkChange:
                manager.networkChanged(.init(isOnline: true, fingerprint: "home"))
                manager.networkChanged(.init(isOnline: true, fingerprint: "away"))
                let old = model.serverBaseURL
                try? await waitForObservedState { self.model.serverBaseURL != old }
            }
        }

        /// The Settings check only reports whether the server answers. The others choose an address.
        func usesConfirmedAddress(after entry: Entry, expected: String) -> Bool {
            entry == .settingsCheck ? reachable == true : model.serverBaseURL?.absoluteString == expected
        }
    }
}
