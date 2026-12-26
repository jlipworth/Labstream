import Foundation
import Darwin
import PMSKit

/// Classifies the stream route from the resolved server address, not the host name.
///
/// A custom DNS name (a home domain, a reverse proxy, a name published for a VPN address) says
/// nothing about which side of the router it points at, so the host-only answer for it is
/// Unknown. This resolver looks the name up once and compares the address with this device's own
/// interfaces:
///
/// - on the subnet of a physical interface (Wi-Fi, Ethernet), or loopback → **Local**;
/// - on a tunnel interface's subnet, in the CGNAT range 100.64.0.0/10 that Tailscale and other
///   overlays use, or in Tailscale's IPv6 range → **VPN**;
/// - any other private address → **VPN** while a tunnel interface carries an address (e.g. a
///   Tailscale subnet router reaching the home LAN from outside), otherwise **Local** (another
///   subnet of the same network);
/// - a public address → **Remote**.
///
/// When the lookup fails the host-only classification stands. The host name and address never
/// leave this type: the panel and its Copy text show only the route title.
enum PlaybackConnectionRouteResolver {
    typealias Address = NetworkAddress
    typealias Interface = NetworkInterface

    /// Resolves `rawHost` (`host`, `host:port`, or `[v6]:port`) off the main actor.
    static func resolve(host rawHost: String) async -> PlaybackConnectionRoute {
        let fallback = PlaybackConnectionRoute.classify(host: rawHost)
        guard fallback != .downloaded else { return fallback }
        let host = PlaybackConnectionRoute.bareHost(rawHost)
        guard !host.isEmpty, host != "—" else { return fallback }
        let route = await Task.detached(priority: .utility) { () -> PlaybackConnectionRoute? in
            guard let address = Address(literal: host) ?? lookUp(host) else { return nil }
            return classify(address, interfaces: currentInterfaces())
        }.value
        return route ?? fallback
    }

    /// Pure decision over an address and the device's interfaces (see the type comment).
    static func classify(_ address: Address, interfaces: [Interface]) -> PlaybackConnectionRoute {
        if address.isLoopback { return .local }
        if interfaces.contains(where: { !$0.isTunnel && $0.contains(address) }) { return .local }
        if address.isOverlay || interfaces.contains(where: { $0.isTunnel && $0.contains(address) }) {
            return .vpn
        }
        guard address.isPrivate else { return .remote }
        let tunnelActive = interfaces.contains { $0.isTunnel && !$0.address.isLinkLocal }
        return tunnelActive ? .vpn : .local
    }

    /// First address the system resolver returns, which is the one a connection tries first.
    private static func lookUp(_ host: String) -> Address? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let info = entry?.pointee {
            if let address = info.ai_addr.flatMap(address(of:)) { return address }
            entry = info.ai_next
        }
        return nil
    }

    static func currentInterfaces() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var interfaces: [Interface] = []
        var entry: UnsafeMutablePointer<ifaddrs>? = first
        while let item = entry?.pointee {
            defer { entry = item.ifa_next }
            guard (item.ifa_flags & UInt32(IFF_UP)) != 0,
                  let address = item.ifa_addr.flatMap(address(of:)),
                  let netmask = item.ifa_netmask.map({ mask(of: $0, like: address) }) else { continue }
            interfaces.append(Interface(name: String(cString: item.ifa_name),
                                        address: address, netmask: netmask))
        }
        return interfaces
    }

    /// Kernel netmask sockaddrs may be truncated (`sa_len` shorter than the struct) and leave
    /// `sa_family` unset, so read only `sa_len` bytes at the address family's offset and treat
    /// the rest as zero.
    private static func mask(of pointer: UnsafeMutablePointer<sockaddr>, like address: Address) -> Address {
        let offset = address.isV4 ? MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)!
            : MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr)!
        let length = Int(pointer.pointee.sa_len)
        let raw = UnsafeRawPointer(pointer)
        let bytes = (0..<address.bytes.count).map { index -> UInt8 in
            offset + index < length ? raw.load(fromByteOffset: offset + index, as: UInt8.self) : 0
        }
        return Address(bytes)
    }

    static func address(of sockaddrPointer: UnsafeMutablePointer<sockaddr>) -> Address? {
        switch Int32(sockaddrPointer.pointee.sa_family) {
        case AF_INET:
            return sockaddrPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var raw = $0.pointee.sin_addr
                return Address(withUnsafeBytes(of: &raw) { Array($0) })
            }
        case AF_INET6:
            return sockaddrPointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                var raw = $0.pointee.sin6_addr
                var address = Address(withUnsafeBytes(of: &raw) { Array($0) })
                // The kernel may store the interface number inside a link-local address.
                if address.isLinkLocal { address.bytes.replaceSubrange(2..<4, with: [0, 0]) }
                return address
            }
        default:
            return nil
        }
    }
}
