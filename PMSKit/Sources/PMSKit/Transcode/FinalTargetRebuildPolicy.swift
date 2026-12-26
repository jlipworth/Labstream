import Foundation

/// Decides when a jump outside the buffer may restart a Plex conversion.
///
/// Quick restarts once exhausted a Plex server's memory (#27), so restarts never overlap and keep a
/// distance: two seconds, or ten once five fell within the last minute. No minute can hold more than
/// ten of them. A jump the viewer asked for waits for that distance and is never refused (#694).
/// Restarts nobody asked for stop with an error after five in a minute, because the stream is not
/// keeping up.
public struct FinalTargetRebuildPolicy: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public let offsetMs: Int
        /// False for jumps the player or the app made by itself.
        public let askedByViewer: Bool

        public init(offsetMs: Int, askedByViewer: Bool) {
            self.offsetMs = offsetMs
            self.askedByViewer = askedByViewer
        }
    }

    public enum Decision: Sendable, Equatable {
        case start(generation: Int, offsetMs: Int)
        case alreadyRebuilding(generation: Int)
        case deferred(remaining: TimeInterval)
        case escalate(recentCount: Int)
    }

    /// Must stay below the player's 12-second limit on holding the scrubber at a target.
    public static let longestWaitSeconds: TimeInterval = 10
    private static let shortestWaitSeconds: TimeInterval = 2
    private static let limit = 5
    private static let windowSeconds: TimeInterval = 60

    /// Start times within the window. Nothing clears them, so no other restart can lift the bound.
    private var restarts: [TimeInterval] = []
    private var unattendedRestarts: [TimeInterval] = []
    public private(set) var pendingTarget: Target?
    private var activeGeneration: Int?
    private var nextGeneration = 1

    public init() {}

    public mutating func recordFinalTarget(_ target: Target) {
        pendingTarget = target
    }

    public mutating func consumePendingTarget() -> Target? {
        defer { pendingTarget = nil }
        return pendingTarget
    }

    /// `now` is a monotonic time. Only `.start` counts against the limit.
    public mutating func beginRebuild(_ target: Target, now: TimeInterval) -> Decision {
        if let activeGeneration {
            pendingTarget = target
            return .alreadyRebuilding(generation: activeGeneration)
        }

        restarts.removeAll { now - $0 > Self.windowSeconds }
        unattendedRestarts.removeAll { now - $0 > Self.windowSeconds }
        if !target.askedByViewer, unattendedRestarts.count >= Self.limit {
            pendingTarget = nil
            return .escalate(recentCount: unattendedRestarts.count)
        }
        if let last = restarts.last {
            let wait = restarts.count >= Self.limit ? Self.longestWaitSeconds : Self.shortestWaitSeconds
            let remaining = wait - (now - last)
            if remaining > 0 {
                pendingTarget = target
                return .deferred(remaining: remaining)
            }
        }

        restarts.append(now)
        if !target.askedByViewer { unattendedRestarts.append(now) }
        let generation = nextGeneration
        nextGeneration += 1
        activeGeneration = generation
        return .start(generation: generation, offsetMs: target.offsetMs)
    }

    public mutating func finishRebuild(generation: Int) {
        if activeGeneration == generation {
            activeGeneration = nil
        }
    }

    public mutating func cancelRebuild(generation: Int) {
        if activeGeneration == generation {
            activeGeneration = nil
        }
    }

    /// Another restart replaces the current work. `restoringUnattendedAllowance` is for restarts the
    /// viewer asked for, such as Retry or a quality change.
    public mutating func reset(restoringUnattendedAllowance: Bool = false) {
        pendingTarget = nil
        activeGeneration = nil
        if restoringUnattendedAllowance { unattendedRestarts.removeAll() }
    }
}
