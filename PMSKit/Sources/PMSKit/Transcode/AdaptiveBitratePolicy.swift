import Foundation

/// Deterministic client-driven bitrate adaptation for issue #29.
///
/// This is the fallback path for servers that do not hand AVPlayer a true multi-rendition HLS
/// ladder. It deliberately changes one rung at a time and only in response to coarse, safe
/// signals the app can observe headlessly:
///
/// - sustained stall -> downshift one bounded rung, subject to cooldown/frequency limits
/// - sustained healthy playback with enough buffer -> optional upshift one bounded rung
/// - failed upshift -> back down at once
///
/// Four rules keep it from bouncing between two rungs (#821):
///
/// 1. A rung that was stepped down from has failed. Neither it nor a higher one is tried again unless
///    a known speed shows enough room. An unknown speed is not enough.
/// 2. Every upshift that is undone, however late, doubles the wait before the next one, so a misleading speed costs a few
///    interruptions in a whole film, not one every few minutes.
/// 3. An upshift needs room for two changes in the window: itself and its way back. The way back
///    ignores the cooldown, so it is never refused, and the window limit still holds.
/// 4. An upshift can be undone once. The next stream failure is shown.
///
/// Failed rungs are forgotten when the viewer picks a quality (`reset`) or the network changes
/// (`networkChanged`). A new film has a new policy. Retry keeps them (`resetForRetry`).
///
/// The policy never raises above the user's selected cap. `Original (Direct Stream)` (0) is not a
/// downshiftable transcode rung: callers must surface a visible failure or make an explicit user-
/// initiated quality change rather than silently abandoning video-copy intent.
/// `Maximum (Transcode)` (200 Mbps in the app) permits climbing only to the highest bounded rung.
public struct AdaptiveBitratePolicy: Sendable, Equatable {
    public struct Configuration: Sendable, Equatable {
        /// Minimum seconds between any two automatic changes. Protects PMS/Jellyfin from restart
        /// storms and prevents immediate ping-pong around one threshold.
        public var minimumSecondsBetweenChanges: TimeInterval
        /// Extra grace before an upshift is allowed after a downshift. A link that just proved it
        /// could not carry a rung must stay healthy for longer than the generic change cooldown.
        public var minimumSecondsAfterDownshiftBeforeUpshift: TimeInterval
        /// Continuous healthy playback required before considering an upshift.
        public var healthyPlaybackWindowSeconds: TimeInterval
        /// Buffered media ahead of the playhead required throughout the healthy window.
        public var minimumBufferedAheadForUpshift: Double
        /// If AVFoundation reports observed throughput, require this much headroom over the next
        /// rung before upshifting. Missing observed bitrate blocks only rungs that failed before.
        public var requiredObservedHeadroom: Double
        /// Sliding-window limit for automatic changes.
        public var maxChangesPerWindow: Int
        public var changeWindowSeconds: TimeInterval
        /// How long after an upshift a stream that fails outright, without a stall, counts as a
        /// failed upshift. Later failures have another cause and are shown.
        public var upshiftTrialSeconds: TimeInterval

        public init(minimumSecondsBetweenChanges: TimeInterval = 60,
                    minimumSecondsAfterDownshiftBeforeUpshift: TimeInterval = 180,
                    healthyPlaybackWindowSeconds: TimeInterval = 120,
                    minimumBufferedAheadForUpshift: Double = 45,
                    requiredObservedHeadroom: Double = 1.25,
                    maxChangesPerWindow: Int = 4,
                    changeWindowSeconds: TimeInterval = 600,
                    upshiftTrialSeconds: TimeInterval = 180) {
            self.minimumSecondsBetweenChanges = minimumSecondsBetweenChanges
            self.minimumSecondsAfterDownshiftBeforeUpshift = minimumSecondsAfterDownshiftBeforeUpshift
            self.healthyPlaybackWindowSeconds = healthyPlaybackWindowSeconds
            self.minimumBufferedAheadForUpshift = minimumBufferedAheadForUpshift
            self.requiredObservedHeadroom = requiredObservedHeadroom
            self.maxChangesPerWindow = maxChangesPerWindow
            self.changeWindowSeconds = changeWindowSeconds
            self.upshiftTrialSeconds = upshiftTrialSeconds
        }
    }

    public enum Direction: String, Sendable, Equatable {
        case down
        case up
    }

    public struct Decision: Sendable, Equatable {
        public let direction: Direction
        public let targetKbps: Int
        public let reason: String
    }

    /// Positive transcoded caps, low -> high. Excludes "Original (Direct Stream)" (`0`)
    /// and "Maximum (Transcode)" (`200_000`): automatic adaptation uses bounded rungs.
    /// Original is explicitly not downshifted.
    public let transcodedRungsKbps: [Int]
    public var configuration: Configuration

    public private(set) var lastChangeAt: TimeInterval?
    public private(set) var lastChangeDirection: Direction?
    public private(set) var lastDownshiftAt: TimeInterval?
    public private(set) var healthyPlaybackSince: TimeInterval?
    public private(set) var recentChangeTimes: [TimeInterval] = []
    /// Qualities this film was stepped down from on this network.
    public private(set) var failedKbps: Set<Int> = []
    public private(set) var failedUpshifts = 0
    private var lastChangeUndidUpshift = false
    private var network: NetworkPathSnapshot?

    public init(transcodedRungsKbps: [Int] = [2_000, 3_000, 4_000, 8_000, 10_000, 12_000, 20_000, 40_000],
                configuration: Configuration = Configuration()) {
        self.transcodedRungsKbps = Array(Set(transcodedRungsKbps.filter { $0 > 0 })).sorted()
        self.configuration = configuration
    }

    /// The viewer picked a quality, so nothing learned before counts.
    public mutating func reset() {
        resetForRetry()
        lastDownshiftAt = nil
        failedKbps.removeAll()
        failedUpshifts = 0
    }

    /// Retry allows step downs again at once, but the connection may be the same as before. So the
    /// failed qualities and the wait before the next step up stay.
    public mutating func resetForRetry() {
        lastChangeAt = nil
        lastChangeDirection = nil
        lastChangeUndidUpshift = false
        healthyPlaybackSince = nil
        recentChangeTimes.removeAll()
    }

    /// Another network may carry what the last one could not. The first report only says where the
    /// film started, and coming back online on the same network changes nothing. The longer wait
    /// after failed upshifts stays, so a network that keeps changing cannot cause bouncing.
    public mutating func networkChanged(_ snapshot: NetworkPathSnapshot) {
        guard snapshot.isOnline else { return }
        defer { network = snapshot }
        guard let network, network != snapshot else { return }
        failedKbps.removeAll()
        healthyPlaybackSince = nil
    }

    /// Returns nil if already at the lower bound or if cooldown/frequency protection says to keep
    /// the current stream rather than restart. The cooldown never refuses to undo an upshift.
    /// The way back doesn't start it either: the connection may have dropped below both qualities.
    public mutating func recordStall(now: TimeInterval,
                                     currentKbps: Int,
                                     userSelectedMaximumKbps: Int) -> Decision? {
        healthyPlaybackSince = nil
        guard lastChangeDirection == .up || lastChangeUndidUpshift || cooldownIsOver(now: now) else { return nil }
        return stepDown(now: now, currentKbps: currentKbps, userSelectedMaximumKbps: userSelectedMaximumKbps)
    }

    /// The stream failed without a stall. Only a recent upshift is answered with a step down.
    /// Any other failure returns nil and belongs on screen.
    public mutating func recordStreamFailure(now: TimeInterval,
                                             currentKbps: Int,
                                             userSelectedMaximumKbps: Int) -> Decision? {
        guard lastChangeDirection == .up, let lastChangeAt,
              now - lastChangeAt < configuration.upshiftTrialSeconds else { return nil }
        healthyPlaybackSince = nil
        return stepDown(now: now, currentKbps: currentKbps, userSelectedMaximumKbps: userSelectedMaximumKbps)
    }

    /// Healthy samples must be continuous for the configured window before an upshift is allowed.
    /// Any non-healthy sample resets the window. Upshifts are one rung at a time and never above
    /// the user's selected cap.
    public mutating func recordHealthyPlayback(now: TimeInterval,
                                               currentKbps: Int,
                                               userSelectedMaximumKbps: Int,
                                               bufferedAheadSeconds: Double,
                                               likelyToKeepUp: Bool,
                                               observedBitrateKbps: Double = 0) -> Decision? {
        guard likelyToKeepUp,
              bufferedAheadSeconds >= configuration.minimumBufferedAheadForUpshift else {
            healthyPlaybackSince = nil
            return nil
        }

        let stableSince = healthyPlaybackSince ?? now
        healthyPlaybackSince = stableSince

        guard now - stableSince >= configuration.healthyPlaybackWindowSeconds else { return nil }
        // Two changes: this one and its way back.
        guard cooldownIsOver(now: now), hasRoom(forChanges: 2, now: now) else { return nil }
        if let lastDownshiftAt, now - lastDownshiftAt < secondsAfterDownshiftBeforeUpshift { return nil }
        guard let target = upshiftBitrateKbps(afterHealthyPlaybackAt: currentKbps,
                                              userSelectedMaximumKbps: userSelectedMaximumKbps),
              target != currentKbps else { return nil }
        if observedBitrateKbps > 0 {
            guard observedBitrateKbps >= Double(target) * configuration.requiredObservedHeadroom else { return nil }
        } else if failedKbps.contains(where: { $0 <= target }) {
            return nil
        }

        markChange(now: now, direction: .up)
        healthyPlaybackSince = nil
        return Decision(direction: .up, targetKbps: target, reason: "sustained_healthy_playback")
    }

    /// Next lower bounded rung for a sustained stall.
    public func fallbackBitrateKbps(afterStallAt currentKbps: Int,
                                    userSelectedMaximumKbps: Int = Int.max) -> Int? {
        guard currentKbps > 0 else { return nil }
        return boundedRungs(userSelectedMaximumKbps: userSelectedMaximumKbps).last { $0 < currentKbps }
    }

    /// Next higher bounded rung after sustained healthy playback.
    public func upshiftBitrateKbps(afterHealthyPlaybackAt currentKbps: Int,
                                   userSelectedMaximumKbps: Int) -> Int? {
        guard currentKbps > 0 else { return nil }
        return boundedRungs(userSelectedMaximumKbps: userSelectedMaximumKbps).first { $0 > currentKbps }
    }

    public func boundedRungs(userSelectedMaximumKbps: Int) -> [Int] {
        guard let highest = transcodedRungsKbps.last else { return [] }
        let upperBound: Int
        if userSelectedMaximumKbps <= 0 || userSelectedMaximumKbps >= highest {
            upperBound = highest
        } else {
            upperBound = userSelectedMaximumKbps
        }
        return transcodedRungsKbps.filter { $0 <= upperBound }
    }

    /// Doubles with every failed upshift: 3, 6, 12 minutes and so on.
    public var secondsAfterDownshiftBeforeUpshift: TimeInterval {
        configuration.minimumSecondsAfterDownshiftBeforeUpshift * Double(1 << min(failedUpshifts, 10))
    }

    private mutating func stepDown(now: TimeInterval, currentKbps: Int, userSelectedMaximumKbps: Int) -> Decision? {
        guard hasRoom(forChanges: 1, now: now),
              let target = fallbackBitrateKbps(afterStallAt: currentKbps,
                                               userSelectedMaximumKbps: userSelectedMaximumKbps) else { return nil }
        let undoesUpshift = lastChangeDirection == .up
        if undoesUpshift { failedUpshifts += 1 }
        failedKbps.insert(currentKbps)
        markChange(now: now, direction: .down)
        lastChangeUndidUpshift = undoesUpshift
        return Decision(direction: .down, targetKbps: target,
                        reason: undoesUpshift ? "failed_upshift" : "sustained_stall")
    }

    private func cooldownIsOver(now: TimeInterval) -> Bool {
        guard let lastChangeAt else { return true }
        return now - lastChangeAt >= configuration.minimumSecondsBetweenChanges
    }

    private mutating func hasRoom(forChanges count: Int, now: TimeInterval) -> Bool {
        pruneRecentChanges(now: now)
        return recentChangeTimes.count + count <= configuration.maxChangesPerWindow
    }

    private mutating func markChange(now: TimeInterval, direction: Direction) {
        pruneRecentChanges(now: now)
        recentChangeTimes.append(now)
        lastChangeAt = now
        lastChangeDirection = direction
        if direction == .down {
            lastDownshiftAt = now
        }
    }

    private mutating func pruneRecentChanges(now: TimeInterval) {
        recentChangeTimes.removeAll { now - $0 > configuration.changeWindowSeconds }
    }
}
