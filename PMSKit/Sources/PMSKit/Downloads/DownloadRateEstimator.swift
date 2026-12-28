import Foundation

/// Smoothed transfer speed and ETA from cumulative bytes on the download clock.
/// Divide the byte change by the full elapsed time in the trailing window, including
/// quiet ticks. Backwards byte counts or clock readings start a fresh window.
public struct DownloadRateEstimator: Sendable, Equatable {

    /// One cumulative observation: total bytes transferred as of `time`.
    private struct Observation: Sendable, Equatable {
        var bytes: Int
        var time: DownloadElapsedTime
    }

    private var window: [Observation] = []

    /// Starts at the first sample and advances only with new bytes, even when older
    /// samples leave the averaging window.
    private var lastForwardTime: DownloadElapsedTime?

    /// A checkpoint reset can move the displayed byte count backwards. Hide the first
    /// short window after the reset to avoid a spurious burst of speed.
    private var rebaselineSuppressUntil: DownloadElapsedTime?

    /// Length of the trailing averaging window.
    public let windowDuration: TimeInterval
    /// Minimum elapsed time before showing a rate.
    public let firstEmitWindow: TimeInterval
    /// Time without new bytes before the speed readout disappears.
    public let stallTimeout: TimeInterval
    /// Minimum time to wait after starting a fresh measurement window.
    public let rebaselineSuppressWindow: TimeInterval

    public init(windowDuration: TimeInterval = 4.0,
                firstEmitWindow: TimeInterval = 0.5,
                stallTimeout: TimeInterval = 6.0,
                rebaselineSuppressWindow: TimeInterval = 0) {
        self.windowDuration = windowDuration
        self.firstEmitWindow = firstEmitWindow
        self.stallTimeout = stallTimeout
        self.rebaselineSuppressWindow = max(0, rebaselineSuppressWindow)
    }

    /// Record cumulative bytes and return the smoothed bytes per second, if available.
    @discardableResult
    public mutating func sample(bytes: Int, at now: DownloadElapsedTime) -> Double? {
        if let last = window.last {
            if bytes < last.bytes || now < last.time {
                rebaseline(bytes: bytes, at: now)
                return nil
            }
            if bytes > last.bytes { lastForwardTime = now }
        } else {
            // Start the stall clock even if this transfer never advances.
            lastForwardTime = now
        }
        window.append(Observation(bytes: bytes, time: now))
        trimWindow(asOf: now)

        // The last forward step can fall outside the averaging window.
        if let lastForwardTime, now.timeIntervalSince(lastForwardTime) >= stallTimeout { return nil }
        return currentRate()
    }

    /// Explicitly start a fresh measurement window at a cumulative byte watermark.
    ///
    /// A foreground callback can expose bytes transferred while the app was suspended. That is a
    /// valid *forward* byte count, so the automatic backwards-jump protection in `sample` cannot
    /// identify it. Owners that know the sample crosses a lifecycle boundary use this method to
    /// anchor the estimator to the first post-boundary watermark instead of measuring background
    /// work over a short foreground interval.
    ///
    /// - Parameters:
    ///   - bytes: cumulative bytes at the new measurement boundary.
    ///   - now: the caller's clock.
    ///   - suppressFor: optional override for the post-baseline grace. When omitted, uses
    ///     `rebaselineSuppressWindow`.
    public mutating func rebaseline(bytes: Int,
                                    at now: DownloadElapsedTime,
                                    suppressFor: TimeInterval? = nil) {
        window = [Observation(bytes: bytes, time: now)]
        lastForwardTime = now
        let duration = max(0, suppressFor ?? rebaselineSuppressWindow)
        rebaselineSuppressUntil = duration > 0
            ? now.addingTimeInterval(duration)
            : nil
    }

    /// When the readout goes stale: the moment `sample` starts answering `nil` because nothing has
    /// moved for `stallTimeout`. `nil` before the first sample. The owner schedules one refresh
    /// for it instead of polling a row whose callbacks stopped (#488 review).
    public var staleDeadline: DownloadElapsedTime? {
        lastForwardTime.map { $0.addingTimeInterval(stallTimeout) }
    }

    /// Estimated seconds remaining given the expected final size, using the most recent windowed
    /// rate. `nil` when there is no rate yet, no expected total, or the estimate is non-finite/≤0.
    ///
    /// - Parameter expectedTotal: the row's expected final byte count — `bytes / progress` when a
    ///   `Content-Length` exists, else the duration×bitrate estimate, else `nil`.
    public func eta(expectedTotal: Int?) -> TimeInterval? {
        guard let expectedTotal,
              let newest = window.last else { return nil }
        guard let rate = currentRate(), rate > 0 else { return nil }
        let remaining = Double(expectedTotal) - Double(newest.bytes)
        guard remaining > 0 else { return nil }
        let eta = remaining / rate
        guard eta.isFinite, eta > 0 else { return nil }
        return eta
    }

    private func currentRate() -> Double? {
        guard let oldest = window.first, let newest = window.last else { return nil }
        if let rebaselineSuppressUntil, newest.time < rebaselineSuppressUntil { return nil }
        let dt = newest.time.timeIntervalSince(oldest.time)
        let db = newest.bytes - oldest.bytes
        guard dt >= firstEmitWindow, db >= 0 else { return nil }
        let rate = Double(db) / dt
        return rate.isFinite ? rate : nil
    }

    /// Trim observations so the window spans at most `windowDuration` before the newest sample,
    /// always keeping ≥2 samples so a rate can still be computed. The oldest is dropped only when it
    /// is itself older than the cutoff AND the second-oldest still anchors the window (so we don't
    /// shrink a sparse-tick window below `windowDuration`).
    private mutating func trimWindow(asOf now: DownloadElapsedTime) {
        let cutoff = now.addingTimeInterval(-windowDuration)
        while window.count > 2, window[0].time < cutoff, window[1].time <= cutoff {
            window.removeFirst()
        }
    }
}
