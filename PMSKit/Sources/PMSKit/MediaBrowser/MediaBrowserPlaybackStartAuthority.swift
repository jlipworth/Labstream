/// Session-scoped authority for the Jellyfin/Emby `Sessions/Playing` handshake.
///
/// Building or enqueueing a request does not start the reporting session. The caller commits the
/// `.playing` event only after its request executor accepts the HTTP response, so a failed first
/// request is retried before progress heartbeats are emitted.
public struct MediaBrowserPlaybackStartAuthority: Sendable {
    private var sessionKey: String?
    public private(set) var hasAcceptedStart = false
    private var nextSessionContinuesViewing = false

    public init() {}

    public func isCurrentSession(_ candidateSessionKey: String) -> Bool {
        sessionKey == candidateSessionKey
    }

    /// The next new session replaces one that already stopped, within the same viewing (Retry).
    /// Servers add a play for every accepted start, so an accepted start carries over and the
    /// replacement session reports progress. If no start was accepted yet, one is still sent.
    public mutating func continueViewingInNextSession() {
        nextSessionContinuesViewing = true
    }

    public mutating func event(for state: TimelineRequest.State,
                               sessionKey nextSessionKey: String) -> MediaBrowserPlaybackProgressEvent {
        if sessionKey != nextSessionKey {
            sessionKey = nextSessionKey
            hasAcceptedStart = hasAcceptedStart && nextSessionContinuesViewing
            nextSessionContinuesViewing = false
        }
        return MediaBrowserPlaybackProgressPolicy.event(for: state,
                                                        hasStartedSession: hasAcceptedStart)
    }

    public mutating func recordAccepted(event: MediaBrowserPlaybackProgressEvent,
                                        sessionKey acceptedSessionKey: String) {
        guard sessionKey == acceptedSessionKey, event == .playing else { return }
        hasAcceptedStart = true
    }
}
