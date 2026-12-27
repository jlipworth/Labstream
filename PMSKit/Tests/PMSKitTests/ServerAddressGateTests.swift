import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

struct ServerAddressGateTests {
    private static let home = URL(string: "http://192.0.2.10:8096")!

    /// Answers with the ID set for each address, and records what was asked.
    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String: String]
        private var asked: [URLRequest] = []
        var onAsk: (@Sendable () async -> Void)?
        var answersFromSecondRequest: (address: String, id: String)?

        init(_ ids: [String: String]) { self.ids = ids }

        var requests: [URLRequest] { lock.withLock { asked } }
        func set(_ id: String?, at address: String) { lock.withLock { ids[address] = id } }

        func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { asked.append(request) }
            await onAsk?()
            if let later = answersFromSecondRequest, requests.count > 1 { set(later.id, at: later.address) }
            let url = request.url!
            guard let id = lock.withLock({ ids["\(url.host!.lowercased()):\(url.port ?? 80)"] }) else { throw URLError(.timedOut) }
            let body = url.path.hasSuffix("/identity")
                ? #"{"MediaContainer":{"machineIdentifier":"\#(id)"}}"# : #"{"Id":"\#(id)"}"#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func gate(isActive: Bool = true) -> ServerAddressGate {
            ServerAddressGate(isActive: isActive) { try await self.load($0) }
        }
    }

    private func passes(_ gate: ServerAddressGate, _ url: URL) async -> Bool {
        (try? await gate.check(url)) != nil
    }

    @Test(arguments: [MediaBackendID.plex, .jellyfin, .emby])
    func theServerIsAskedOnceWithoutATokenAndAgainOnAnotherNetwork(_ backend: MediaBackendID) async {
        let network = Network(["192.0.2.10:8096": "home"])
        let gate = network.gate()
        gate.addServer("home", backend: backend, addresses: [Self.home])
        let page = Self.home.appendingPathComponent("Items/1")
        #expect(!gate.isReady(page))
        #expect(await passes(gate, page))
        #expect(await passes(gate, page))
        #expect(network.requests.count == 1)
        #expect(network.requests.first?.allHTTPHeaderFields == ["Accept": "application/json"])
        #expect(network.requests.first?.url?.query == nil)

        gate.networkMayHaveChanged()
        #expect(!gate.isReady(page))
        network.set("other", at: "192.0.2.10:8096")
        #expect(await !passes(gate, page))
        network.set(nil, at: "192.0.2.10:8096")
        #expect(await !passes(gate, page))
        network.set("home", at: "192.0.2.10:8096")
        #expect(await passes(gate, page))
    }

    @Test func requestsAtTheSameTimeShareOneQuestion() async {
        let network = Network(["192.0.2.10:8096": "home"])
        network.onAsk = { try? await Task.sleep(for: .milliseconds(50)) }
        let gate = network.gate()
        gate.addServer("home", backend: .jellyfin, addresses: [Self.home])
        let passed = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 { group.addTask { await passes(gate, Self.home) } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(passed == 20)
        #expect(network.requests.count == 1)
    }

    @Test func anAnswerFromBeforeANetworkChangeDoesNotCount() async {
        let network = Network(["192.0.2.10:8096": "home"])
        let gate = network.gate()
        gate.addServer("home", backend: .emby, addresses: [Self.home])
        network.onAsk = { [weak network] in
            guard network?.requests.count == 1 else { return }
            gate.networkMayHaveChanged()
        }
        #expect(await passes(gate, Self.home))
        #expect(network.requests.count == 2)
    }

    @Test func anUnstableNetworkEndsTheWait() async {
        let network = Network(["192.0.2.10:8096": "home"])
        let gate = network.gate()
        gate.addServer("home", backend: .emby, addresses: [Self.home])
        network.onAsk = { gate.networkMayHaveChanged() }
        #expect(await !passes(gate, Self.home))
        #expect(network.requests.count == 3)
    }

    @Test func addressesThatNeedNoCheckAreNeverAsked() async {
        let network = Network([:])
        let gate = network.gate()
        let secure = URL(string: "https://192.0.2.10:8096")!
        gate.addServer("home", backend: .jellyfin, addresses: [secure, Self.home])
        #expect(await passes(gate, secure))
        #expect(await passes(gate, URL(string: "http://192.0.2.10:9000")!))
        #expect(gate.isReady(nil))
        let other = URL(string: "http://192.0.2.10:9001")!
        gate.addServer(nil, backend: .jellyfin, addresses: [other])
        #expect(await passes(gate, other))
        #expect(network.requests.isEmpty)

        let inactive = network.gate(isActive: false)
        inactive.addServer("home", backend: .jellyfin, addresses: [Self.home])
        #expect(await passes(inactive, Self.home))
        #expect(await inactive.confirms(serverID: "home", backend: .jellyfin, at: Self.home))
        #expect(network.requests.isEmpty)
        inactive.activate()
        #expect(await !passes(inactive, Self.home))
    }

    /// Another server of the user's took over the address, for example Jellyfin on Emby's old port.
    @Test(arguments: [MediaBackendID.plex, .jellyfin, .emby], [MediaBackendID.plex, .jellyfin, .emby])
    func anyServerOfTheUserMayAnswerAtASharedAddress(_ old: MediaBackendID, _ new: MediaBackendID) async {
        let network = Network(["192.0.2.10:8096": "new"])
        let gate = network.gate()
        gate.addServer("old", backend: old, addresses: [Self.home])
        #expect(await !passes(gate, Self.home))
        gate.addServer("new", backend: new, addresses: [Self.home])
        #expect(await passes(gate, Self.home))
        network.set("other", at: "192.0.2.10:8096")
        gate.networkMayHaveChanged()
        #expect(await !passes(gate, Self.home))
    }

    /// A download can still belong to a server that is no longer selected.
    @Test func aServerStaysKnownWhenAnotherIsAdded() async {
        let network = Network(["192.0.2.10:8096": "other"])
        let gate = network.gate()
        gate.addServer("first", backend: .plex, addresses: [Self.home])
        gate.addServer("second", backend: .plex, addresses: [URL(string: "http://192.0.2.11:32400")!])
        gate.addServer("first", backend: .plex, addresses: [])
        #expect(await !passes(gate, Self.home))
    }

    /// The old connection fails because the device is joining the network where the server is.
    @Test func aFailureDuringANetworkChangeAsksOnTheNewNetwork() async {
        let network = Network([:])
        let gate = network.gate()
        gate.addServer("home", backend: .jellyfin, addresses: [Self.home])
        network.onAsk = { [weak network] in
            guard network?.requests.count == 1 else { return }
            gate.networkMayHaveChanged()
        }
        network.answersFromSecondRequest = ("192.0.2.10:8096", "home")
        #expect(await passes(gate, Self.home))
        #expect(network.requests.count == 2)
    }

    @Test func serversThatShareAnAddressAreToldApartByPath() async {
        let network = Network(["proxy.local:80": "emby"])
        let gate = network.gate()
        gate.addServer("jellyfin", backend: .jellyfin, addresses: [URL(string: "http://proxy.local/jellyfin")!])
        gate.addServer("emby", backend: .emby, addresses: [URL(string: "http://PROXY.local:80/emby/")!])
        #expect(await passes(gate, URL(string: "http://proxy.local/emby/Items")!))
        #expect(await !passes(gate, URL(string: "http://proxy.local/jellyfin/Items")!))
        #expect(network.requests.compactMap(\.url?.path)
            == ["/emby/System/Info/Public", "/jellyfin/System/Info/Public"])
    }

    @Test func aSingleQuestionIgnoresTheKnownAddresses() async {
        let network = Network(["192.0.2.10:8096": "home"])
        let gate = network.gate()
        #expect(await gate.confirms(serverID: "home", backend: .jellyfin, at: Self.home))
        #expect(await !gate.confirms(serverID: "other", backend: .jellyfin, at: Self.home))
        #expect(await gate.confirms(serverID: nil, backend: .jellyfin, at: Self.home))
    }

    @Test(arguments: [
        ("abcd-EF01", 200, "http://192.0.2.10:8096/x", true),
        ("abcdef01", 200, "http://192.0.2.10:8096/x", true),
        ("abcdef02", 200, "http://192.0.2.10:8096/x", false),
        ("abcdef01", 401, "http://192.0.2.10:8096/x", false),
        ("abcdef01", 200, "http://198.51.100.7:8096/x", false),
    ])
    func onlyTheExpectedServerOnTheAskedHostIsConfirmed(id: String, status: Int, answered: String, expected: Bool) {
        let response = HTTPURLResponse(url: URL(string: answered)!, statusCode: status, httpVersion: nil, headerFields: nil)!
        #expect(MediaBrowserIdentityCheck.confirms(serverID: "ABCDEF01", at: Self.home,
                                                   data: Data(#"{"Id":"\#(id)"}"#.utf8), response: response) == expected)
        #expect(!MediaBrowserIdentityCheck.confirms(serverID: "", at: Self.home,
                                                    data: Data(#"{"Id":""}"#.utf8), response: response))
    }

    @Test(arguments: [
        ("http://a.test:8096/x", "http://a.test:8096/y", true),
        ("http://a.test/x", "https://A.test/x", true),
        ("https://a.test/x", "https://a.test:8920/x", true),
        ("https://a.test/x", "http://a.test/x", false),
        ("https://a.test/x", "https://b.test/x", false),
        ("http://a.test/x", "http://a.test.example/x", false),
    ])
    func redirectsStayOnTheServer(from: String, to: String, allowed: Bool) {
        #expect(ServerRedirectPolicy.allows(from: URL(string: from), to: URL(string: to)) == allowed)
        #expect(!ServerRedirectPolicy.allows(from: nil, to: URL(string: to)))
    }
}

struct PlexServerTokenTests {
    @Test(arguments: [
        (#","accessToken":"server""#, "server"),
        (#","accessToken":"server","owned":true"#, "server"),
        (#","owned":true"#, "account"),
        (#","accessToken":"","owned":true"#, "account"),
        (#","owned":false"#, nil),
        ("", nil),
    ] as [(String, String?)])
    func theAccountTokenIsOnlyForOwnedServers(fields: String, expected: String?) throws {
        let device = try JSONDecoder().decode(PlexDevice.self, from: Data(#"{"clientIdentifier":"id"\#(fields)}"#.utf8))
        #expect(device.serverToken(accountToken: "account") == expected)
    }

    @Test func httpsComesFirstAmongAddressesOfOneKind() {
        func connection(_ uri: String, local: Bool = false, relay: Bool = false) -> PlexConnection {
            PlexConnection(uri: uri, local: local, relay: relay)
        }
        let ranked = ResourceDiscovery.rankedConnections([
            connection("https://relay", relay: true), connection("http://remote"), connection("https://remote"),
            connection("http://lan", local: true), connection("https://lan-1", local: true),
            connection("https://lan-2", local: true),
        ])
        #expect(ranked.map(\.uri) == ["https://lan-1", "https://lan-2", "http://lan",
                                      "https://remote", "http://remote", "https://relay"])
    }
}
