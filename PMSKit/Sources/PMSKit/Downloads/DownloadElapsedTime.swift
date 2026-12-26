import Foundation

/// A moment on the clock that download stall and speed decisions use (#510).
///
/// It counts seconds since this process first read the clock, and it keeps counting while the
/// device sleeps. Setting the system clock cannot move it. A value means nothing in another process, so
/// it is deliberately not `Codable` and has no conversion to `Date`: a relaunch starts every
/// observation again. Use `Date` for anything saved, shown to people or agreed with a server.
public struct DownloadElapsedTime: Sendable, Hashable, Comparable {
    public let seconds: TimeInterval

    public init(seconds: TimeInterval) {
        self.seconds = seconds
    }

    public func timeIntervalSince(_ other: DownloadElapsedTime) -> TimeInterval {
        seconds - other.seconds
    }

    public func addingTimeInterval(_ interval: TimeInterval) -> DownloadElapsedTime {
        DownloadElapsedTime(seconds: seconds + interval)
    }

    public static func < (lhs: DownloadElapsedTime, rhs: DownloadElapsedTime) -> Bool {
        lhs.seconds < rhs.seconds
    }
}

/// One reading of the download clock: the elapsed time, and how much of it the device slept.
///
/// Rates need the time asleep. Bytes that arrive during sleep are reported just after wake, and only
/// a clock that counted the sleep shows how late they are. Stalls must not count it: nobody was
/// watching the stream, so silence across a sleep is no evidence that it stopped.
public struct DownloadClockReading: Sendable, Equatable {
    public let time: DownloadElapsedTime
    /// Total time the device has slept since this process first read the clock.
    public let asleep: TimeInterval

    public init(time: DownloadElapsedTime, asleep: TimeInterval) {
        self.time = time
        self.asleep = asleep
    }

    /// Reads the system's monotonic clocks. The difference between the one that runs during sleep
    /// and the one that does not is the time asleep.
    public static func current() -> DownloadClockReading {
        let elapsed = seconds(origin.continuous.duration(to: ContinuousClock.now))
        let awake = seconds(origin.suspending.duration(to: SuspendingClock.now))
        return DownloadClockReading(time: DownloadElapsedTime(seconds: elapsed), asleep: max(0, elapsed - awake))
    }

    private static let origin = (continuous: ContinuousClock.now, suspending: SuspendingClock.now)

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) * 1e-18
    }
}
