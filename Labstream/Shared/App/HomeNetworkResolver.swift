import Darwin
import Foundation
import PMSKit

/// Collects this device's side of `HomeNetworkPolicy`: the addresses a server's name resolves to
/// and the route the system would take to each. Hosts and addresses never leave this type.
enum HomeNetworkResolver {
    static func isOnHomeNetwork(_ server: URL) async -> Bool {
        guard let rawHost = server.host(percentEncoded: false) else { return false }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return false }
        let port = server.port ?? (server.scheme?.lowercased() == "http" ? 80 : 443)
        return await withCheckedContinuation { continuation in
            // The lookup blocks, for seconds when a name does not answer.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: HomeNetworkPolicy.isHome(
                    routes: routes(to: host, port: port),
                    interfaces: PlaybackConnectionRouteResolver.currentInterfaces()))
            }
        }
    }

    private static func routes(to host: String, port: Int) -> [HomeNetworkPolicy.Route] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var routes: [HomeNetworkPolicy.Route] = []
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let info = entry?.pointee {
            defer { entry = info.ai_next }
            guard let pointer = info.ai_addr,
                  let destination = PlaybackConnectionRouteResolver.address(of: pointer) else { continue }
            routes.append(.init(destination: destination,
                                source: sourceAddress(to: pointer, length: info.ai_addrlen)))
        }
        return routes
    }

    /// Connecting a UDP socket sends nothing. It makes the system choose a route, VPNs included,
    /// and the socket's own address then names the interface.
    private static func sourceAddress(to destination: UnsafeMutablePointer<sockaddr>,
                                      length: socklen_t) -> NetworkAddress? {
        let descriptor = socket(Int32(destination.pointee.sa_family), SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard connect(descriptor, destination, length) == 0 else { return nil }
        var storage = sockaddr_storage()
        var storageLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard getsockname(descriptor, $0, &storageLength) == 0 else { return nil }
                return PlaybackConnectionRouteResolver.address(of: $0)
            }
        }
    }
}
