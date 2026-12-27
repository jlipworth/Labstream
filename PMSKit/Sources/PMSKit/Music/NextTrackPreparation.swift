import Foundation

/// Decides when the music player prepares the next song and when it throws that work away.
///
/// The player owns the actual item. This type only remembers which song is prepared, so
/// the rules can be tested without AVFoundation. `Track` identifies a song together with
/// its stream address, so a changed server, token or quality limit counts as another song.
///
/// Preparing can start a conversion on the server. The song may never play, so preparation
/// starts late and ends as soon as the song is no longer about to play.
public struct NextTrackPreparation<Track: Equatable> {

    public enum Activity: Sendable {
        /// Audio is advancing.
        case playing
        /// Waiting for data. The current song needs the connection more than the next one.
        case stalled
        case paused
    }

    /// Prepare the next song once this many seconds are left.
    public static var prepareWindowSeconds: Double { 10 }
    /// Seeking back past this many remaining seconds releases it. Larger than the prepare
    /// window so a small step back does not start a second conversion.
    public static var keepWindowSeconds: Double { 15 }

    public private(set) var prepared: Track?
    private var failed: Track?

    public init() {}

    /// Whether the current song needs nothing more from the server. Reported lengths and
    /// buffer ends can differ slightly.
    public static func isLoaded(bufferedEnd: Double?, duration: Double) -> Bool {
        guard let bufferedEnd else { return false }
        return bufferedEnd >= duration - 1
    }

    /// The song to prepare now, if any. `next` is only evaluated close to the end.
    ///
    /// The current song must be fully downloaded. Music requests carry no play session, so
    /// Jellyfin stops the current conversion as soon as another one starts for this device.
    public func trackToPrepare(remaining: Double?, activity: Activity, currentIsLoaded: Bool,
                               next: () -> Track?) -> Track? {
        guard prepared == nil, activity == .playing, currentIsLoaded,
              let remaining, remaining <= Self.prepareWindowSeconds,
              let track = next(), track != failed else { return nil }
        return track
    }

    /// Whether the prepared song is no longer the one about to play.
    public func shouldDiscard(remaining: Double?, activity: Activity,
                              next: () -> Track?) -> Bool {
        guard let prepared else { return false }
        guard activity != .paused,
              let remaining, remaining <= Self.keepWindowSeconds else { return true }
        return next() != prepared
    }

    public mutating func didPrepare(_ track: Track) { prepared = track }

    public mutating func didDiscard() { prepared = nil }

    /// The prepared song could not load. Leave it to the normal start, which reports the
    /// error and skips the song, instead of retrying on every tick.
    public mutating func didFail() {
        failed = prepared
        prepared = nil
    }

    /// Another song became current.
    public mutating func reset() { self = Self() }
}

/// What happens to the system Now Playing image when the song changes.
public enum NowPlayingArtworkPolicy {
    public enum Change: Sendable {
        /// Same image. Nothing to fetch.
        case keep
        /// Same album with another image address. Show the old one until the new one arrives.
        case keepUntilReplaced
        case clearAndFetch
    }

    public static func change(hasArtwork: Bool, sameImage: Bool, sameAlbum: Bool) -> Change {
        guard hasArtwork else { return .clearAndFetch }
        if sameImage { return .keep }
        return sameAlbum ? .keepUntilReplaced : .clearAndFetch
    }
}
