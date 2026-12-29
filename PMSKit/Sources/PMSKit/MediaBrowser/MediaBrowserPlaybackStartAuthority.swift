/// Decides when the Jellyfin/Emby `Sessions/Playing` start is sent within one viewing.
///
/// Servers add a play for every accepted start, so a viewing sends one. A quality change, a
/// server-side seek or Retry opens a new play session, which reports progress instead.
///
/// Building or enqueueing a request does not start the viewing. The caller commits the
/// `.playing` event only after its request executor accepts the HTTP response, so a failed
/// start is sent again, by whichever session reports next.
public struct MediaBrowserPlaybackStartAuthority: Sendable {
    public private(set) var hasAcceptedStart = false

    public init() {}

    public func event(for state: TimelineRequest.State) -> MediaBrowserPlaybackProgressEvent {
        MediaBrowserPlaybackProgressPolicy.event(for: state, hasStartedSession: hasAcceptedStart)
    }

    public mutating func recordAccepted(event: MediaBrowserPlaybackProgressEvent) {
        if event == .playing { hasAcceptedStart = true }
    }
}
