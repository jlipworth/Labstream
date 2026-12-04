import Foundation

extension Notification.Name {
    /// Posted on the main actor when a video playback session stops (player dismissed, item
    /// finished, or an Up Next swap). Home refreshes Continue Watching / On Deck in place.
    static let labstreamVideoPlaybackDidStop = Notification.Name("org.labstream.videoPlaybackDidStop")
}

/// Timing for Home's in-place refresh triggers.
enum HomeInPlaceRefreshPolicy {
    /// The stopped timeline/progress report is asynchronous; wait before re-reading the hubs so
    /// the server has recorded the final position.
    static let afterPlaybackDelay: Duration = .seconds(2)
    /// Returning from the background: let the network path settle first.
    static let afterForegroundDelay: Duration = .milliseconds(750)
}
