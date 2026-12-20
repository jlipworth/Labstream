import Foundation
import MediaPlayer
import PMSKit

/// `MPMediaItemArtwork`'s image request handler is invoked on MediaPlayer's own serial queue
/// (e.g. while serializing Now Playing info), so it must NOT be actor-isolated — a closure formed
/// inside a `@MainActor` type inherits MainActor isolation and the runtime's
/// dispatch_assert_queue check SIGTRAPs (seen live: crash on first song). Every Now Playing
/// surface (music, mobile video, Mac video, visionOS video) must build artwork through this
/// single nonisolated factory so the constraint cannot be lost in a copy.
enum NowPlayingArtwork {
    nonisolated static func make(_ image: DecodedImage) -> MPMediaItemArtwork {
        let platformImage = image.platformImage
        return MPMediaItemArtwork(boundsSize: platformImage.size) { _ in platformImage }
    }
}

#if !os(tvOS)
/// Shared `MPNowPlayingInfo` dictionary builder used by both `VideoNowPlayingCoordinator`
/// (visionOS scoped `MPNowPlayingSession`) and `VideoNowPlayingCore` (iOS/macOS process-wide
/// lease). tvOS compiles neither surface.
enum VideoNowPlayingInfoBuilder {
    static func build(snapshot: VideoNowPlayingSnapshot,
                      artworkImage: DecodedImage? = nil,
                      mediaTypeKey: String,
                      mediaTypeValue: Any,
                      includeReleaseDate: Bool = false) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snapshot.title,
            mediaTypeKey: mediaTypeValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(snapshot.elapsedMilliseconds) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.playbackRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: snapshot.defaultPlaybackRate,
        ]
        if let durationMilliseconds = snapshot.durationMilliseconds {
            info[MPMediaItemPropertyPlaybackDuration] = Double(durationMilliseconds) / 1000.0
        }
        if let context = snapshot.context {
            info[MPMediaItemPropertyAlbumTitle] = context
        }
        if includeReleaseDate, let year = snapshot.releaseYear {
            info[MPMediaItemPropertyReleaseDate] = DateComponents(
                calendar: Calendar(identifier: .gregorian),
                year: year,
                month: 1,
                day: 1
            ).date
        }
        if let artworkImage {
            info[MPMediaItemPropertyArtwork] = NowPlayingArtwork.make(artworkImage)
        }
        return info
    }

    static func applyDynamicTiming(to info: inout [String: Any],
                                   snapshot: VideoNowPlayingSnapshot) {
        if let durationMilliseconds = snapshot.durationMilliseconds {
            info[MPMediaItemPropertyPlaybackDuration] = Double(durationMilliseconds) / 1000.0
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(snapshot.elapsedMilliseconds) / 1000.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = snapshot.playbackRate
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = snapshot.defaultPlaybackRate
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
    }
}
#endif
