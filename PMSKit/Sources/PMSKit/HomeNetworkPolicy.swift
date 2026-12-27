import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Raw network-order IP address bytes: 4 for IPv4, 16 for IPv6.
public struct NetworkAddress: Equatable, Sendable {
    public var bytes: [UInt8]

    public init(_ bytes: [UInt8]) { self.bytes = bytes }

    public init?(literal: String) {
        var v4 = in_addr()
        if inet_pton(AF_INET, literal, &v4) == 1 {
            self.bytes = withUnsafeBytes(of: &v4) { Array($0) }
            return
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, literal, &v6) == 1 {
            self.bytes = withUnsafeBytes(of: &v6) { Array($0) }
            return
        }
        return nil
    }

    public var isV4: Bool { bytes.count == 4 }

    public var isLoopback: Bool {
        isV4 ? bytes[0] == 127 : bytes == Array(repeating: 0, count: 15) + [1]
    }

    /// 100.64.0.0/10 (Tailscale and other overlays) or Tailscale's fd7a:115c:a1e0::/48.
    public var isOverlay: Bool {
        isV4 ? bytes[0] == 100 && (64...127).contains(bytes[1])
            : bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    /// RFC 1918, IPv4 link-local, IPv6 unique-local and link-local.
    public var isPrivate: Bool {
        if isV4 {
            return bytes[0] == 10
                || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 169 && bytes[1] == 254)
        }
        return (bytes[0] & 0xfe) == 0xfc || (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80)
    }

    public var isLinkLocal: Bool {
        isV4 ? bytes[0] == 169 && bytes[1] == 254
            : bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
    }
}

/// One address of one of this device's network interfaces.
public struct NetworkInterface: Equatable, Sendable {
    public var name: String
    public var address: NetworkAddress
    public var netmask: NetworkAddress

    public init(name: String, address: NetworkAddress, netmask: NetworkAddress) {
        self.name = name
        self.address = address
        self.netmask = netmask
    }

    /// utun (Tailscale, WireGuard, other Network Extension VPNs), ipsec, ppp and similar.
    public var isTunnel: Bool {
        ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains(where: name.hasPrefix)
    }

    /// Wi-Fi and Ethernet (`en0`), or a bridge of them (`bridge0`). An allowlist, because some
    /// VPNs use interface names that `isTunnel` does not know.
    public var isWiFiOrEthernet: Bool {
        ["en", "bridge"].contains { prefix in
            let unit = name.dropFirst(prefix.count)
            return name.hasPrefix(prefix) && !unit.isEmpty && unit.allSatisfy(\.isNumber)
        }
    }

    public func contains(_ other: NetworkAddress) -> Bool {
        guard other.bytes.count == address.bytes.count,
              netmask.bytes.count == address.bytes.count else { return false }
        return zip(zip(address.bytes, other.bytes), netmask.bytes)
            .allSatisfy { pair, mask in pair.0 & mask == pair.1 & mask }
    }
}

/// Decides whether a Jellyfin or Emby server is on the home network, which selects the Home or
/// the Internet / Remote quality setting (#691). Plex reports this itself and never comes here.
///
/// Home means that every address the server's name resolves to is reached directly over the Wi-Fi
/// or Ethernet network this device is on, or is this device. The host name itself proves nothing:
/// a `.local` name and a public name are both judged by the addresses they resolve to.
///
/// Anything uncertain is Remote, because a wrong Home streams the original file over a slow link,
/// while a wrong Remote only keeps the limit the user chose for remote playback. So these are Remote:
/// - traffic the system sends through a VPN, even when both networks use the same private range;
/// - a private address on another subnet. A second subnet at home and a VPN on the router look
///   the same from this device;
/// - public IPv4, overlay ranges, cellular, a failed lookup, and a name with mixed answers.
public enum HomeNetworkPolicy {
    /// One resolved server address, and the local address the system would send from to reach it.
    public struct Route: Equatable, Sendable {
        public var destination: NetworkAddress
        /// `nil` when the system has no route or would not say.
        public var source: NetworkAddress?

        public init(destination: NetworkAddress, source: NetworkAddress?) {
            self.destination = destination
            self.source = source
        }
    }

    public static func isHome(routes: [Route], interfaces: [NetworkInterface]) -> Bool {
        !routes.isEmpty && routes.allSatisfy { isHome($0, interfaces: interfaces) }
    }

    private static func isHome(_ route: Route, interfaces: [NetworkInterface]) -> Bool {
        let destination = route.destination
        if destination.isLoopback { return true }
        // Home devices normally have a global IPv6 address too, and `.local` names return it. The
        // subnet check below is what keeps the same address Remote from anywhere else.
        guard !destination.isOverlay, destination.isPrivate || !destination.isV4 else { return false }
        let senders = interfaces.filter { $0.address == route.source }
        return !senders.isEmpty && senders.allSatisfy { $0.isWiFiOrEthernet && $0.contains(destination) }
    }
}
