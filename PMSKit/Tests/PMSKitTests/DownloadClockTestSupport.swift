import Foundation
@testable import PMSKit

extension DownloadForwardOnlyStallTracker {
    /// A stall check on a device that never slept, whose watchdog kept checking since the last call.
    mutating func detectRestarts(records: [DownloadRecord], now: DownloadElapsedTime,
                                 isActive: (String) -> Bool) -> [DownloadForwardOnlyStallRestart] {
        let clock = DownloadClockReading(time: now, asleep: 0)
        lastCheck = clock
        return detectRestarts(records: records, clock: clock, isActive: isActive)
    }
}
