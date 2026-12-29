import Foundation

/// Decides when Close must send a Plex stop again (#525).
///
/// Only `start.m3u8` creates a transcode session. Plex handles it even if the client has cancelled
/// the request, and a stop that arrives first gets a 404 and has no effect. The app cannot see when
/// a cancelled request is handled, so waiting for its task proves nothing. Instead, a Close that
/// leaves a start unanswered repeats the stop for a while. A late playlist or segment request
/// creates nothing, so it does not count.
public struct PlexLateStartPolicy: Sendable {
    /// Seconds after Close. A judgment call: early enough to free the server soon, and long enough
    /// to outlast a slow one. A start handled after the last of these is not stopped.
    public static let defaultResendDelays: [TimeInterval] = [1, 5, 15, 30]

    public var resendDelays: [TimeInterval]
    private var isUnanswered = false
    private var abandonedAt: TimeInterval?

    public init(resendDelays: [TimeInterval] = Self.defaultResendDelays) {
        self.resendDelays = resendDelays
    }

    /// The app or AVPlayer is about to request `start.m3u8`.
    public mutating func startSent() { isUnanswered = true }

    /// The current start was answered, so the next stop reaches its session.
    public mutating func startAnswered() { isUnanswered = false }

    /// A restart replaces the current start. If that one is unanswered, it can still arrive.
    public mutating func startReplaced(at uptime: TimeInterval) {
        if isUnanswered { abandonedAt = uptime }
        isUnanswered = false
    }

    /// Playback failed. Nothing is re-sent until Close, however long the error stays on screen,
    /// because a re-sent stop could end the session that Retry starts under the same id.
    public mutating func failed(at uptime: TimeInterval) {
        if !resends(closingAt: uptime).isEmpty { isUnanswered = true }
    }

    /// When to repeat the stop after a Close at `uptime`. Empty when every start was answered.
    public func resends(closingAt uptime: TimeInterval) -> [TimeInterval] {
        if isUnanswered { return resendDelays }
        guard let abandonedAt, let window = resendDelays.max(), uptime - abandonedAt < window else { return [] }
        return resendDelays
    }

    /// Calls `stop` after each delay, counted from now, one call at a time.
    public static func resend(after delays: [TimeInterval], stop: @Sendable () async -> Void) async {
        let began = ContinuousClock.now
        for delay in delays {
            try? await Task.sleep(until: began + .seconds(delay), clock: .continuous)
            guard !Task.isCancelled else { return }
            await stop()
        }
    }
}
