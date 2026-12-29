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

    /// How long a replaced start may still arrive.
    public static let replacedStartWindow: TimeInterval = 30

    /// Empty turns the repeats off.
    public var resendDelays: [TimeInterval]
    private var unanswered: Set<String> = []
    private var replaced: [String: TimeInterval] = [:]

    public init(resendDelays: [TimeInterval] = Self.defaultResendDelays) {
        self.resendDelays = resendDelays
    }

    /// The app or AVPlayer is about to request `start.m3u8` for `session`.
    public mutating func startSent(session: String) { unanswered.insert(session) }

    /// The current start was answered, so the next stop reaches its session.
    public mutating func startAnswered() { unanswered = [] }

    /// A restart, or a later request for the same session, replaces the current start. If that one is
    /// unanswered, it can still arrive, even once the later one is answered.
    public mutating func startReplaced(at uptime: TimeInterval) {
        for session in unanswered { replaced[session] = uptime }
        unanswered = []
    }

    /// Playback failed. Its stops are repeated now, and the sessions are kept for Close, however long
    /// the error stays on screen, because the network may be down until then.
    public mutating func failed(at uptime: TimeInterval) {
        unanswered = unansweredSessions(at: uptime)
        replaced = replaced.filter { !unanswered.contains($0.key) }
    }

    /// The sessions whose start may still arrive after a stop sent at `uptime`.
    public func unansweredSessions(at uptime: TimeInterval) -> Set<String> {
        guard !resendDelays.isEmpty else { return [] }
        return unanswered.union(replaced.filter { uptime - $0.value < Self.replacedStartWindow }.keys)
    }

    /// Every session whose start was never answered, however old. Close stops each of them once,
    /// because its start may have arrived long ago, after the only stop.
    public var neverAnswered: Set<String> {
        resendDelays.isEmpty ? [] : unanswered.union(replaced.keys)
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
