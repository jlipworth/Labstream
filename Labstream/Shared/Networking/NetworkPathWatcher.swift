import Foundation
import Network
import PMSKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Reports the device's network at the start and after each change. The details are compared in
/// memory to notice a change, and are never logged.
@MainActor
final class NetworkPathWatcher {
    private let monitor = NWPathMonitor()
    private let returnObserver: ReturnObserver

    /// `onReturn` runs when the app comes back to the foreground, or a Mac wakes. The device may have
    /// joined another network in the meantime that looks the same from here.
    /// With `comparesOnlyInterfaceInUse`, mobile data appearing beside the same Wi-Fi is no change.
    init(comparesOnlyInterfaceInUse: Bool = false,
         onChange: @escaping @MainActor (NetworkPathSnapshot) -> Void,
         onReturn: @escaping @Sendable () -> Void) {
        returnObserver = ReturnObserver(onReturn)
        monitor.pathUpdateHandler = { path in
            let snapshot = Self.snapshot(of: path, onlyInUse: comparesOnlyInterfaceInUse)
            // The monitor runs on the main queue, so reports arrive here in order.
            MainActor.assumeIsolated { onChange(snapshot) }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    /// A VPN shows up as an extra interface. Gateways tell two Wi-Fi networks apart.
    nonisolated private static func snapshot(of path: NWPath, onlyInUse: Bool) -> NetworkPathSnapshot {
        // The system lists the interface it prefers first.
        let interfaces = path.availableInterfaces.prefix(onlyInUse ? 1 : .max).map { "\($0.name)/\($0.type)" }
        let gateways = path.gateways.map { "\($0)" }.sorted()
        return NetworkPathSnapshot(isOnline: path.status != .unsatisfied,
                                   fingerprint: (interfaces + ["|"] + gateways).joined(separator: ","))
    }
}

/// Runs its handler before the app's own work starts again, because it observes without a queue.
private final class ReturnObserver {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    @MainActor
    init(_ onReturn: @escaping @Sendable () -> Void) {
        #if os(macOS)
        center = NSWorkspace.shared.notificationCenter
        let name = NSWorkspace.didWakeNotification
        #else
        center = .default
        let name = UIApplication.willEnterForegroundNotification
        #endif
        token = center.addObserver(forName: name, object: nil, queue: nil) { _ in onReturn() }
    }

    deinit { center.removeObserver(token) }
}
