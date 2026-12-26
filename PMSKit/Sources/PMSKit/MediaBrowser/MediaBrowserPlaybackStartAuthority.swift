/// Session-scoped authority for the Jellyfin/Emby `Sessions/Playing` handshake.
///
/// Building or enqueueing a request does not start the reporting session. The caller commits the
/// `.playing` event only after its request executor accepts the HTTP response, so a failed first
/// request is retried before progress heartbeats are emitted.
public struct MediaBrowserPlaybackStartAuthority: Sendable {
    private var sessionKey: String?
    public private(set) var hasAcceptedStart = false
    /// Survives session changes, unlike `hasAcceptedStart`.
    private var viewingHasAcceptedStart = false
    private var isLaterAttempt = false

    public init() {}

    public func isCurrentSession(_ candidateSessionKey: String) -> Bool {
        sessionKey == candidateSessionKey
    }

    /// An attempt has stopped and another begins within the same viewing (Retry). Servers add a
    /// play for every accepted start, so from here on a new session reports progress if any
    /// earlier session's start was accepted. If none was, a start is still sent.
    public mutating func beginLaterAttempt() {
        isLaterAttempt = true
    }

    public mutating func event(for state: TimelineRequest.State,
                               sessionKey nextSessionKey: String) -> MediaBrowserPlaybackProgressEvent {
        // A stop never starts a session, so a replacement that fails before playing changes nothing.
        guard state != .stopped else { return .stopped }
        if sessionKey != nextSessionKey {
            sessionKey = nextSessionKey
            hasAcceptedStart = isLaterAttempt && viewingHasAcceptedStart
        }
        return MediaBrowserPlaybackProgressPolicy.event(for: state,
                                                        hasStartedSession: hasAcceptedStart)
    }

    public mutating func recordAccepted(event: MediaBrowserPlaybackProgressEvent,
                                        sessionKey acceptedSessionKey: String) {
        guard event == .playing else { return }
        viewingHasAcceptedStart = true
        guard sessionKey == acceptedSessionKey else { return }
        hasAcceptedStart = true
    }
}
