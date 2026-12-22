import PMSKit

/// Search and Recently Played queue the first rail's worth of songs. A selection
/// beyond that window plays on its own, so the selected song is always present.
struct MusicTrackSelection {
    static let limit = 20

    let tracks: [MediaItem]
    let startingAt: Int

    private init(tracks: [MediaItem], startingAt: Int) {
        self.tracks = tracks
        self.startingAt = startingAt
    }

    static func queue(_ tracks: [MediaItem], from tapped: MediaItem) -> Self {
        let candidates = tracks.prefix(limit)
        guard let index = candidates.firstIndex(where: { $0.ratingKey == tapped.ratingKey }) else {
            return Self(tracks: [tapped], startingAt: 0)
        }
        return Self(tracks: Array(candidates), startingAt: index)
    }

    /// A Plex metadata batch can be incomplete or arrive in a different order.
    /// Never substitute another song when the requested track is unavailable.
    func hydrated(with metadata: [MediaItem]) -> Self? {
        let playable = metadata.lazy.filter { MusicStreamResolver.plexPartKey(for: $0) != nil }
        let byKey = Dictionary(playable.map { ($0.ratingKey, $0) }, uniquingKeysWith: { first, _ in first })
        let full = tracks.compactMap { byKey[$0.ratingKey] }
        let selectedKey = tracks[startingAt].ratingKey
        guard let index = full.firstIndex(where: { $0.ratingKey == selectedKey }) else { return nil }
        return Self(tracks: full, startingAt: index)
    }
}
