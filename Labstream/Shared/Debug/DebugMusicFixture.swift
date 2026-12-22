#if DEBUG
import AVFoundation
import Foundation
import PMSKit

/// Optional MediaBrowser music library. Use the ordinary provider and queue with
/// enough local songs to scroll past Search's 20-track playback window.
@MainActor
struct DebugMusicFixture: MediaBrowserMusicBrowsing {
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return DebugUIFixtureCatalog.isBrowseEnabled
            && DebugUITestLaunchConfiguration.initialBackend?.isMediaBrowser == true
            && arguments.contains("--ui-testing-music")
    }

    static let library = MediaBrowserLibraryLink(id: "music", title: "Music", collectionType: "music")
    static let artist = MediaItem(ratingKey: "fixture-artist", title: "Studio North", type: "artist",
                                  thumb: "fixture://home-artwork/poster-1")
    static let album = MediaItem(ratingKey: "fixture-album", title: "Blue Hour", type: "album",
                                 year: 2026, thumb: "fixture://home-artwork/poster-2",
                                 parentTitle: artist.title, parentRatingKey: artist.ratingKey)
    static let tracks: [MediaItem] = (1...25).map { number in
        MediaItem(ratingKey: "fixture-track-\(number)", title: String(format: "Night Shift %02d", number),
                  type: "track", duration: 60_000, thumb: album.thumb,
                  grandparentTitle: artist.title, grandparentRatingKey: artist.ratingKey,
                  grandparentThumb: artist.thumb, parentTitle: album.title,
                  parentRatingKey: album.ratingKey, parentThumb: album.thumb, index: number)
    }

    /// Generate one silent minute for AVPlayer. Start this once on a background task
    /// at launch. A rapid first tap shares the same lazy result and cannot open a partial file.
    nonisolated static let audioFile = Result<URL, Error> {
        let url = URL.temporaryDirectory.appending(path: "labstream-fixture-audio.caf")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000),
              let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        buffer.frameLength = buffer.frameCapacity
        channel.update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<60 { try file.write(from: buffer) }
        file.close()
        return url
    }

    func musicItemsPage(parentId: String?, recursive: Bool, includeItemTypes: String, sortBy: String,
                        sortOrder: String, albumArtistIds: String?, artistIds: String?, filters: [String],
                        startIndex: Int?, limit: Int?, extraFields: [String]) async throws
        -> (items: [MediaItem], total: Int?) {
        let items: [MediaItem]
        switch includeItemTypes {
        case "Audio": items = Self.tracks
        // Keep the album on Recently Added (with a real View All route), not twice on Home.
        case "MusicAlbum" where sortBy != "Random" && !filters.contains("IsFavorite"): items = [Self.album]
        default: items = []
        }
        return (Array(items.dropFirst(startIndex ?? 0).prefix(limit ?? items.count)), items.count)
    }

    func musicAlbumArtistsPage(parentId: String?, sortBy: String, sortOrder: String,
                               startIndex: Int?, limit: Int?) async throws -> (items: [MediaItem], total: Int?) {
        ((startIndex ?? 0) == 0 && limit != 0 ? [Self.artist] : [], 1)
    }

    func musicLatestItems(parentId: String, includeItemTypes: String, limit: Int) async throws -> [MediaItem] {
        includeItemTypes == "MusicAlbum" && limit > 0 ? [Self.album] : []
    }

    func musicPlaylistItemsPage(playlistId: String, startIndex: Int, limit: Int) async throws
        -> (items: [MediaItem], total: Int?) { ([], 0) }
}
#endif
