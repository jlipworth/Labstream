import Foundation

/// Decides which Plex sessions Close or a failure must stop again, and when (#525).
///
/// Only `start.m3u8` creates a transcode session. Plex handles it even if the client has cancelled
/// the request, and a stop that arrives first gets a 404 and has no effect. The app cannot see when
/// a cancelled request is handled, so waiting for its task proves nothing. Instead, the stop is
/// repeated for a while for every session whose start is unanswered. A late playlist or segment
/// request creates nothing, so it does not count.
public struct PlexLateStartPolicy: Sendable {
    /// Seconds after the first stop. A judgment call: early enough to free the server soon, and long
    /// enough to outlast a slow one. A start handled after the last of these is not stopped.
    public static let defaultResendDelays: [TimeInterval] = [1, 5, 15, 30]

    /// Empty turns the repeats off.
    public var resendDelays: [TimeInterval]
    private var unanswered: String?
    private var replaced: [String: TimeInterval] = [:]

    public init(resendDelays: [TimeInterval] = Self.defaultResendDelays) {
        self.resendDelays = resendDelays
    }

    /// The app or AVPlayer is about to request `start.m3u8` for `session`.
    public mutating func startSent(session: String) { unanswered = session }

    /// The current start was answered, so the next stop reaches its session.
    public mutating func startAnswered() { unanswered = nil }

    /// A restart replaces the current start. If that one is unanswered, it can still arrive.
    public mutating func startReplaced(at uptime: TimeInterval) {
        if let unanswered { replaced[unanswered] = uptime }
        unanswered = nil
    }

    /// The sessions whose start may still arrive after a stop sent at `uptime`.
    public func unansweredSessions(at uptime: TimeInterval) -> Set<String> {
        guard let window = resendDelays.max() else { return [] }
        return Set(replaced.filter { uptime - $0.value < window }.keys).union(unanswered.map { [$0] } ?? [])
    }

    /// `unansweredSessions`, once: the caller repeats their stops and nothing else has to.
    public mutating func takeUnansweredSessions(at uptime: TimeInterval) -> Set<String> {
        defer { (unanswered, replaced) = (nil, [:]) }
        return unansweredSessions(at: uptime)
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
