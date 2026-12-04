/// Pure "has the viewer effectively finished this item?" decision used when playback ends
/// short of EOF — the user exits during end credits, or stops after the ~90% mark before the
/// next 10 s heartbeat had a chance to scrobble.
///
/// An item counts as watched when the playhead is at or past `progressFraction` (90%) of the
/// duration, OR at or past the start of a plausible end-credits marker. A credits marker only
/// counts when it starts at or after `minimumCreditsFraction` (50%) of the duration and before
/// the end, so mislabeled opening-credits markers can't mark an item watched early.
public enum WatchedThreshold {
    /// Fraction of the duration at which an item is considered watched without a marker.
    public static let progressFraction: Double = 0.90
    /// Earliest fraction of the duration at which a credits marker is trusted as end credits.
    public static let minimumCreditsFraction: Double = 0.50

    public static func shouldMarkWatched(positionMs: Int,
                                         durationMs: Int,
                                         creditsStartMs: Int?) -> Bool {
        guard durationMs > 0, positionMs > 0 else { return false }
        let duration = Double(durationMs)
        if Double(positionMs) >= duration * progressFraction {
            return true
        }
        if let creditsStartMs, isPlausibleEndCreditsStart(creditsStartMs, durationMs: durationMs) {
            return positionMs >= creditsStartMs
        }
        return false
    }

    /// Picks the earliest credits-marker start that qualifies as end credits (>= 50% of the
    /// duration, < duration). Items may carry several credits markers (opening credits, a
    /// mid-credits scene); the first late one is where the viewer has effectively finished.
    public static func endCreditsStartMs(candidatesMs: [Int], durationMs: Int) -> Int? {
        candidatesMs
            .filter { isPlausibleEndCreditsStart($0, durationMs: durationMs) }
            .min()
    }

    static func isPlausibleEndCreditsStart(_ startMs: Int, durationMs: Int) -> Bool {
        guard durationMs > 0 else { return false }
        return Double(startMs) >= Double(durationMs) * minimumCreditsFraction && startMs < durationMs
    }
}

/// One-shot watched-marker latch with a bounded retry. The marker is latched only once a send
/// succeeds; a failed send is retried at most `maxAttempts - 1` times, after which the latch
/// gives up for the session so repeated triggers (heartbeats, exit) can never loop.
public struct WatchedScrobbleLatch: Sendable, Equatable {
    public static let defaultMaxAttempts = 2

    public private(set) var didSucceed = false
    public private(set) var isInFlight = false
    public private(set) var attempts = 0
    public let maxAttempts: Int

    public init(maxAttempts: Int = WatchedScrobbleLatch.defaultMaxAttempts) {
        self.maxAttempts = max(1, maxAttempts)
    }

    /// True when a new send may start: not yet succeeded, nothing in flight, attempts remain.
    public var canBegin: Bool {
        !didSucceed && !isInFlight && attempts < maxAttempts
    }

    /// True when the latch has given up after exhausting its attempts without success.
    public var isExhausted: Bool {
        !didSucceed && !isInFlight && attempts >= maxAttempts
    }

    /// Claims a send attempt. Returns `false` when the caller must not send.
    public mutating func begin() -> Bool {
        guard canBegin else { return false }
        attempts += 1
        isInFlight = true
        return true
    }

    public mutating func succeeded() {
        isInFlight = false
        didSucceed = true
    }

    /// Records a failed attempt. Returns `true` when the caller should retry now
    /// (the retry still goes through `begin()`).
    public mutating func failed() -> Bool {
        isInFlight = false
        return canBegin
    }
}
