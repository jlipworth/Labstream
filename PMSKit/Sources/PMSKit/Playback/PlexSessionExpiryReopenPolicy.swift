import Foundation

/// One-shot recovery when PMS has reaped a Plex universal-transcode session mid-playback.
///
/// PMS ends a transcode job that sees no segment or ping traffic for its idle window. After a
/// long pause every segment request for the old session then 404s, and AVFoundation reports it
/// as a delivery failure (CoreMedia -12938 → HTTP 404). The paused keepalive should prevent
/// that; this policy is the safety net when it did not (backgrounding, a lost ping, a server
/// restart). It allows exactly one silent in-place reopen at the current playhead and re-arms
/// only after sustained real playback, so a session that keeps dying surfaces Retry instead of
/// becoming a hidden restart loop.
///
/// Pure value state: `PlaybackController` owns the player, the restart and the diagnostics.
public struct PlexSessionExpiryReopenPolicy: Sendable, Equatable {

    public enum Decision: Sendable, Equatable {
        /// Reopen once at the current playhead. The allowance is now consumed.
        case reopen
        /// Surface the failure normally.
        case surface(SurfaceReason)
    }

    public enum SurfaceReason: String, Sendable, Equatable {
        /// Not a Plex universal-transcode stream (MediaBrowser and local files have their own paths).
        case notPlexStreaming = "not_plex_streaming"
        /// Not a "session gone" status (only HTTP 404/410 qualify).
        case notSessionGoneStatus = "not_session_gone_status"
        /// The playback never played; a 404 at first open is a real failure, not an expiry.
        case neverPlayed = "never_played"
        /// The single allowance was already used and has not been re-armed.
        case alreadyAttempted = "already_attempted"
    }

    /// Heartbeat ticks observed while genuinely playing that re-arm the allowance after a
    /// reopen. The heartbeat is ~10 s, so three ticks is ~30 s of real playback. A transient
    /// `.playing` (a replacement item plays briefly before its resume seek or before it dies)
    /// must never re-arm: that turned the startup-deadline one-shot into a loop live (#196).
    public static let healthyTicksToRearm = 3

    public private(set) var isArmed = true
    public private(set) var healthyTicksSinceAttempt = 0

    public init() {}

    /// HTTP statuses that mean the server no longer has the session.
    public static func isSessionGoneStatus(_ status: Int?) -> Bool {
        status == 404 || status == 410
    }

    /// Decide for one server-HTTP delivery failure, consuming the allowance on `.reopen`.
    public mutating func evaluate(isPlexStreaming: Bool,
                                  httpStatus: Int?,
                                  hasObservedPlayback: Bool) -> Decision {
        guard isPlexStreaming else { return .surface(.notPlexStreaming) }
        guard Self.isSessionGoneStatus(httpStatus) else { return .surface(.notSessionGoneStatus) }
        guard hasObservedPlayback else { return .surface(.neverPlayed) }
        guard isArmed else { return .surface(.alreadyAttempted) }
        isArmed = false
        healthyTicksSinceAttempt = 0
        return .reopen
    }

    /// Record one heartbeat tick taken while the player was genuinely playing.
    public mutating func noteHealthyPlaybackTick() {
        guard !isArmed else { return }
        healthyTicksSinceAttempt += 1
        if healthyTicksSinceAttempt >= Self.healthyTicksToRearm {
            isArmed = true
            healthyTicksSinceAttempt = 0
        }
    }
}
