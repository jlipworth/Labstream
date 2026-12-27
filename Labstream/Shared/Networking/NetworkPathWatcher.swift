import Foundation
import Network
import PMSKit

/// Reports the device's network at the start and after each change. The details are compared in
/// memory to notice a change, and are never logged.
@MainActor
final class NetworkPathWatcher {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @MainActor (NetworkPathSnapshot) -> Void) {
        monitor.pathUpdateHandler = { path in
            let snapshot = Self.snapshot(of: path)
            // The monitor runs on the main queue, so reports arrive here in order.
            MainActor.assumeIsolated { onChange(snapshot) }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    /// A VPN shows up as an extra interface. Gateways tell two Wi-Fi networks apart.
    nonisolated private static func snapshot(of path: NWPath) -> NetworkPathSnapshot {
        let interfaces = path.availableInterfaces.map { "\($0.name)/\($0.type)" }
        let gateways = path.gateways.map { "\($0)" }.sorted()
        return NetworkPathSnapshot(isOnline: path.status != .unsatisfied,
                                   fingerprint: (interfaces + ["|"] + gateways).joined(separator: ","))
    }
}
