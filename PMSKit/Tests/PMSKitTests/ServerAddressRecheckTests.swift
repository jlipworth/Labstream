import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

private let lanA = PlexConnection(uri: "https://lan-a.example.test:32400", local: true, relay: false)
private let lanB = PlexConnection(uri: "https://lan-b.example.test:32400", local: true, relay: false)
private let remote = PlexConnection(uri: "https://remote.example.test:32400", local: false, relay: false)
private let relay = PlexConnection(uri: "https://relay.example.test:443", local: false, relay: true)

private func order(_ connections: [PlexConnection], current: PlexConnection) -> [String] {
    ResourceDiscovery.recheckOrder(connections, current: URL(string: current.uri)!,
                                   currentIsLocal: current.local).map(\.uri)
}

struct ServerAddressRecheckTests {
    /// Two LAN addresses are equally good, so the one in use stays first of the two.
    @Test func onlyABetterKindOfAddressComesBeforeTheCurrentOne() {
        let all = [relay, remote, lanA, lanB]
        #expect(order(all, current: lanB) == [lanB, lanA, remote, relay].map(\.uri))
        #expect(order(all, current: remote) == [lanA, lanB, remote, relay].map(\.uri))
        #expect(order(all, current: relay) == [lanA, lanB, remote, relay].map(\.uri))
    }

    @Test func aRelayOnlyServerHasOneAddressToCheck() {
        #expect(order([relay], current: relay) == [relay.uri])
    }

    @Test func aCurrentAddressTheServerNoLongerListsIsKeptWhileItAnswers() {
        #expect(order([remote, lanA], current: lanB) == [lanB, lanA, remote].map(\.uri))
    }

    /// A slow current address is not a failed one: a worse address must wait for it to fail.
    @Test func aWorseAddressNeverWinsWhileTheCurrentOneMayStillAnswer() async {
        let order = ResourceDiscovery.recheckOrder([lanA, remote, relay], current: URL(string: lanA.uri)!,
                                                   currentIsLocal: true)
        let winner = await recheck(order, current: lanA, delays: [.milliseconds(200), .zero, .zero],
                                   answers: [true, true, true])
        #expect(winner == lanA.uri)
        let moved = await recheck(order, current: lanA, delays: [.milliseconds(50), .zero, .zero],
                                  answers: [false, true, true])
        #expect(moved == remote.uri)
    }

    @Test func aDeadBetterAddressDoesNotHoldUpTheCurrentOne() async {
        let order = ResourceDiscovery.recheckOrder([lanA, remote], current: URL(string: remote.uri)!,
                                                   currentIsLocal: false)
        let winner = await recheck(order, current: remote, delays: [.seconds(30), .zero], answers: [false, true])
        #expect(winner == remote.uri)
    }

    @Test func aRequestCanBeSentToAnotherAddressOfTheSameServer() {
        let old = URL(string: "https://lan-a.example.test:32400")!
        let new = URL(string: "https://remote.example.test:443")!
        var request = PlexRequest(url: old.appendingPathComponent("library/metadata/1"), method: "GET",
                                  queryItems: [.init(name: "a", value: "b")], headers: ["X": "y"])
        request.timeout = 20
        let moved = request.movedAddress(from: old, to: new)
        #expect(moved?.url.absoluteString == "https://remote.example.test:443/library/metadata/1")
        #expect(moved?.queryItems == request.queryItems)
        #expect(moved?.headers == request.headers)
        #expect(moved?.timeout == 20)
        let lookalike = PlexRequest(url: URL(string: "https://lan-a.example.test:324001/hubs")!, method: "GET")
        #expect(lookalike.movedAddress(from: old, to: new) == nil)
    }

    private func recheck(_ order: [PlexConnection], current: PlexConnection,
                         delays: [Duration], answers: [Bool]) async -> String? {
        let early = ResourceDiscovery.recheckEarlyWinners(order, current: URL(string: current.uri)!)
        let winner = await PreferredProbe.firstSuccess(
            count: order.count,
            earlyAcceptance: .init(grace: .milliseconds(20)) { early[$0] }) { index -> String? in
                try? await Task.sleep(for: delays[index])
                return answers[index] ? order[index].uri : nil
            }
        return winner?.value
    }

    @Test func aRequestTimeoutReachesTheURLRequestOnlyWhenSet() {
        let url = URL(string: "https://plex.example.test/hubs")!
        let plain = PlexRequest(url: url, method: "GET")
        #expect(plain.urlRequest().timeoutInterval == URLRequest(url: url).timeoutInterval)
        #expect(plain.withBrowseTimeout().urlRequest().timeoutInterval == PlexRequest.browseTimeout)
        var slow = plain
        slow.timeout = 60
        #expect(slow.withBrowseTimeout().urlRequest().timeoutInterval == 60)
    }

    @Test func theBrowseTimeoutLeavesRoomForAServerThatIsSlowToStartAnswering() {
        #expect(PlexRequest.browseTimeout == 20)
    }
}
