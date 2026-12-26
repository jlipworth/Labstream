import Foundation
import Testing
@testable import PMSKit

/// Which quality setting a Jellyfin or Emby server gets (#691). When in doubt: Remote.
struct HomeNetworkPolicyTests {
    private typealias Policy = HomeNetworkPolicy

    private static func address(_ literal: String) -> NetworkAddress { NetworkAddress(literal: literal)! }

    private static func interface(_ name: String, _ address: String, _ netmask: String) -> NetworkInterface {
        NetworkInterface(name: name, address: Self.address(address), netmask: Self.address(netmask))
    }

    private static func route(_ destination: String, from source: String?) -> HomeNetworkPolicy.Route {
        .init(destination: address(destination), source: source.map(address))
    }

    private static let v6Mask = "ffff:ffff:ffff:ffff::"
    private let wifi = interface("en0", "192.168.1.30", "255.255.255.0")
    private let wifiLinkLocal = interface("en0", "fe80::30", v6Mask)
    private let wifiUniqueLocal = interface("en0", "fd12:3456:789a:1::30", v6Mask)
    private let wifiGlobal = interface("en0", "2001:db8:1:1::30", v6Mask)
    private let tunnel = interface("utun4", "10.8.0.2", "255.255.255.0")
    private let overlay = interface("utun5", "100.101.102.103", "255.255.255.255")
    private let cellular = interface("pdp_ip0", "10.20.30.40", "255.255.255.0")

    private var allInterfaces: [NetworkInterface] {
        [wifi, wifiLinkLocal, wifiUniqueLocal, wifiGlobal, tunnel, overlay, cellular]
    }

    private func isHome(_ routes: Policy.Route...) -> Bool {
        Policy.isHome(routes: routes, interfaces: allInterfaces)
    }

    @Test func privateAddressOnTheJoinedNetworkIsHome() {
        #expect(isHome(Self.route("192.168.1.20", from: "192.168.1.30")))
        #expect(isHome(Self.route("fe80::20", from: "fe80::30")))
        #expect(isHome(Self.route("fd12:3456:789a:1::20", from: "fd12:3456:789a:1::30")))
    }

    @Test(arguments: [
        ("en7", "10.1.2.30", "255.255.0.0", "10.1.9.9"),
        ("en0", "172.16.5.30", "255.255.255.0", "172.16.5.9"),
        ("en0", "172.31.5.30", "255.255.255.0", "172.31.5.9"),
        ("en0", "169.254.8.30", "255.255.0.0", "169.254.77.9"),
        ("bridge100", "192.168.2.1", "255.255.255.0", "192.168.2.9"),
    ])
    func everyPrivateRangeCountsOnWiFiAndEthernet(name: String, own: String, mask: String, server: String) {
        #expect(Policy.isHome(routes: [Self.route(server, from: own)],
                              interfaces: [Self.interface(name, own, mask)]))
    }

    /// A `.local` name often answers with global IPv6 too. On the same subnet that traffic never
    /// leaves the network. The same address from anywhere else is Remote.
    @Test func globalIPv6IsHomeOnlyOnTheJoinedSubnet() {
        #expect(isHome(Self.route("192.168.1.20", from: "192.168.1.30"),
                       Self.route("fe80::20", from: "fe80::30"),
                       Self.route("2001:db8:1:1::20", from: "2001:db8:1:1::30")))
        #expect(!isHome(Self.route("2001:db8:2:2::20", from: "2001:db8:1:1::30")))
    }

    @Test func publicIPv4IsNeverHome() {
        #expect(!isHome(Self.route("198.51.100.7", from: "192.168.1.30")))
        // Even on a network that hands out public addresses.
        #expect(!Policy.isHome(routes: [Self.route("198.51.100.7", from: "198.51.100.30")],
                               interfaces: [Self.interface("en0", "198.51.100.30", "255.255.255.0")]))
        #expect(!Policy.isHome(routes: [Self.route("172.32.0.7", from: "172.32.0.30")],
                               interfaces: [Self.interface("en0", "172.32.0.30", "255.255.255.0")]))
    }

    /// The connection may use any of the addresses, so one that is not home decides.
    @Test func mixedAnswersAreRemote() {
        #expect(!isHome(Self.route("192.168.1.20", from: "192.168.1.30"),
                        Self.route("198.51.100.7", from: "192.168.1.30")))
        #expect(!isHome(Self.route("192.168.1.20", from: "192.168.1.30"),
                        Self.route("100.88.1.2", from: "100.101.102.103")))
    }

    @Test func trafficThroughATunnelIsRemote() {
        // The VPN's own subnet, and a home subnet that the VPN routes.
        #expect(!isHome(Self.route("10.8.0.1", from: "10.8.0.2")))
        #expect(!isHome(Self.route("192.168.50.20", from: "10.8.0.2")))
        // The network this device is on uses the same range as the home network behind the VPN.
        #expect(!isHome(Self.route("192.168.1.20", from: "10.8.0.2")))
        // Overlay addresses, IPv4 and IPv6.
        #expect(!isHome(Self.route("100.88.1.2", from: "100.101.102.103")))
        #expect(!isHome(Self.route("fd7a:115c:a1e0::12", from: "fd7a:115c:a1e0::1")))
    }

    /// A VPN that is on but does not carry this traffic changes nothing.
    @Test func idleTunnelKeepsHome() {
        #expect(Policy.isHome(routes: [Self.route("192.168.1.20", from: "192.168.1.30")],
                              interfaces: [tunnel, overlay, wifi]))
    }

    /// Another subnet of the house and a VPN on the router look the same from here.
    @Test func routedPrivateSubnetIsRemote() {
        #expect(!isHome(Self.route("192.168.50.20", from: "192.168.1.30")))
        #expect(!isHome(Self.route("10.0.0.20", from: "192.168.1.30")))
    }

    @Test func carrierAndUnknownInterfacesAreRemote() {
        #expect(!isHome(Self.route("10.20.30.41", from: "10.20.30.40")))
        // Shared carrier space is not a home range, even on Wi-Fi.
        #expect(!Policy.isHome(routes: [Self.route("100.64.0.9", from: "100.64.0.30")],
                               interfaces: [Self.interface("en0", "100.64.0.30", "255.255.255.0")]))
        // Some VPNs show up as other kinds of interface.
        for name in ["feth0", "tap0", "ppp0", "ipsec0", "awdl0", "entunnel0", "en", "bridge"] {
            #expect(!Policy.isHome(routes: [Self.route("10.9.0.1", from: "10.9.0.2")],
                                   interfaces: [Self.interface(name, "10.9.0.2", "255.255.255.0")]), "\(name)")
        }
    }

    /// Two interfaces with one address cannot be told apart.
    @Test func sharedSourceAddressIsRemote() {
        #expect(!Policy.isHome(routes: [Self.route("fe80::20", from: "fe80::30")],
                               interfaces: [wifiLinkLocal, Self.interface("utun0", "fe80::30", Self.v6Mask)]))
    }

    @Test func missingFactsAreRemote() {
        #expect(!Policy.isHome(routes: [], interfaces: allInterfaces))
        #expect(!isHome(Self.route("192.168.1.20", from: nil)))
        #expect(!isHome(Self.route("192.168.1.20", from: "192.168.77.1")))
        #expect(!Policy.isHome(routes: [Self.route("192.168.1.20", from: "192.168.1.30")], interfaces: []))
    }

    @Test func aServerOnThisDeviceIsHome() {
        #expect(Policy.isHome(routes: [Self.route("127.0.0.1", from: nil), Self.route("::1", from: nil)],
                              interfaces: []))
        #expect(!Policy.isHome(routes: [Self.route("127.0.0.1", from: nil), Self.route("198.51.100.7", from: nil)],
                               interfaces: []))
    }

    @Test func literalsParse() {
        #expect(NetworkAddress(literal: "192.0.2.10")?.bytes == [192, 0, 2, 10])
        #expect(NetworkAddress(literal: "fe80::1")?.isLinkLocal == true)
        #expect(NetworkAddress(literal: "media.example.com") == nil)
        #expect(NetworkAddress(literal: "") == nil)
        #expect(NetworkAddress(literal: "192.168.1") == nil)
    }
}
