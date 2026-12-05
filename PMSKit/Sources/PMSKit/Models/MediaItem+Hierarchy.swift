import Foundation

// MARK: - TV hierarchy helpers + episode-leaf resolution
//
// A Plex `show` and `season` are *containers*: they carry NO `Media`/`Part`, so they
// cannot be transcoded or downloaded. Handing a `show`/`season` ratingKey to the
// transcode/optimize path makes PMS return HTTP 400. The only playable/downloadable
// LEAF is an `episode` (for TV) or a `movie`. These helpers classify an item and,
// given a container's children, resolve the correct leaf ratingKey to play/download.

extension MediaItem {
    /// Plex item types we care about for navigation/playback.
    public enum Kind: Sendable, Equatable {
        case movie
        case show
        case season
        case episode
        case artist
        case album
        case track
        case playlist
        case collection
        case trailer
        case extra
        case other(String)

        init(rawValue: String) {
            switch rawValue {
            case "movie": self = .movie
            case "show": self = .show
            case "season": self = .season
            case "episode": self = .episode
            case "artist": self = .artist
            case "album": self = .album
            case "track": self = .track
            case "playlist": self = .playlist
            case "collection": self = .collection
            case "trailer": self = .trailer
            case "extra", "specialFeature": self = .extra
            default: self = .other(rawValue)
            }
        }
    }

    /// Strongly-typed item kind derived from the PMS `type` string.
    ///
    /// Plex never emits `type: "trailer"`/`"extra"`: its trailers and extras arrive as
    /// `type: "clip"` with the real classification in `subtype` ("trailer",
    /// "behindTheScenes", "deletedScene", ...). Fold that here so extras classify the
    /// same across backends; a plain clip with no subtype keeps its legacy
    /// `.other("clip")` behavior (still a playable leaf).
    public var kind: Kind {
        if type == "clip", let subtype, !subtype.isEmpty {
            return subtype.lowercased() == "trailer" ? .trailer : .extra
        }
        return Kind(rawValue: type)
    }

    /// True for music items — classifies `artist`/`album`/`track` PMS types so callers can
    /// branch on music vs. video content.
    public var isMusic: Bool {
        switch type { case "artist", "album", "track": return true; default: return false }
    }

    /// A LEAF is directly playable/downloadable: it owns (or can own) a `Media`/`Part`.
    /// Movies and episodes are leaves; shows and seasons are containers and must be
    /// drilled into before anything can be transcoded.
    public var isPlayableLeaf: Bool {
        switch kind {
        case .show, .season, .collection: return false
        // Music containers: an artist/album/playlist owns no Part; drill to tracks.
        case .artist, .album, .playlist: return false
        case .movie, .episode, .track, .trailer, .extra: return true
        case .other: return true // be permissive for clip/etc; they carry Parts.
        }
    }

    /// True when this item is a container whose children must be loaded before playback
    /// (a show → seasons, a season → episodes).
    public var isContainer: Bool { kind == .show || kind == .season || kind == .collection }

    /// True for backend-defined collection/box-set rows. Collection children must be
    /// fetched through backend-native collection child/read endpoints before playback.
    public var isCollection: Bool { kind == .collection }

    /// True for music containers (an `artist` → albums, an `album` → tracks). Music
    /// navigation routes these to dedicated music views; `isContainer`'s routing in
    /// `DetailView` is video-only and stays untouched.
    public var isMusicContainer: Bool { type == "artist" || type == "album" }

    /// True for a playlist that belongs to the MUSIC module. PMS labels playlists
    /// `playlistType` audio/video/photo; an absent label is treated as audio
    /// (the lenient default — every music surface fetches with `playlistType=audio`
    /// already, so only an unlabeled row from a generic surface ever hits this).
    public var isAudioPlaylist: Bool {
        kind == .playlist && (playlistType ?? "audio") == "audio"
    }

    /// An episode-style label, Plex/Emby-style:
    /// `"{grandparentTitle} · S{parentIndex}E{index} · {title}"`, gracefully dropping any
    /// missing component (and falling back to just `title` when none are present).
    ///
    /// Examples:
    ///   - episode with full context → "Breaking Bad · S1E3 · …And the Bag's in the River"
    ///   - episode missing show name  → "S1E3 · …And the Bag's in the River"
    ///   - movie / bare item          → "Blade Runner"
    public var displaySubtitleLine: String {
        guard kind == .episode else { return title }
        var parts: [String] = []
        if let show = grandparentTitle, !show.isEmpty { parts.append(show) }
        if let code = seasonEpisodeCode { parts.append(code) }
        if !title.isEmpty { parts.append(title) }
        return parts.isEmpty ? title : parts.joined(separator: " · ")
    }

    /// The canonical 2:3 movie-poster aspect (width / height) used as the fallback when a
    /// backend reports no per-item image ratio (e.g. Plex). Mirrors `DS.Poster.aspect` so
    /// the UI layer and this pure helper agree without PMSKit depending on the app's
    /// design-system. See GH #101.
    public static let defaultPosterAspect: Double = 2.0 / 3.0

    /// Poster frame aspect (width / height) to render this item at: the backend's real
    /// `primaryImageAspectRatio` when known and sane, else `fallback` (default 2:3).
    ///
    /// This is the heart of the GH #101 fix — Jellyfin YouTube (16:9) / Twitch (square) art
    /// and TV episode stills carry their true ratio here, so poster cells size to the real
    /// shape instead of cropping into a fixed 2:3 box. Plex (no ratio) keeps 2:3.
    ///
    /// Non-positive / non-finite values are ignored (treated as unknown) so a garbage
    /// payload can never collapse a cell to zero or NaN.
    public func resolvedPosterAspect(fallback: Double = MediaItem.defaultPosterAspect) -> Double {
        guard let aspect = primaryImageAspectRatio, aspect.isFinite, aspect > 0 else { return fallback }
        return aspect
    }

    /// "S{parentIndex}E{index}" when both numbers are present, else just whichever is
    /// known, else `nil`.
    public var seasonEpisodeCode: String? {
        switch (parentIndex, index) {
        case let (s?, e?): return "S\(s)E\(e)"
        case let (s?, nil): return "S\(s)"
        case let (nil, e?): return "E\(e)"
        case (nil, nil): return nil
        }
    }

    /// Identity used to collapse duplicate MOVIE tiles in a library grid (#108) — distinct
    /// backend items (one per physical file/edition, each its own `ratingKey`) that are the
    /// SAME logical film. Co-located with the other display-identity helpers
    /// (`displaySubtitleLine`, `seasonEpisodeCode`) so the de-dup keys live together (finding 10).
    ///
    /// Priority, most→least reliable (finding 4):
    ///   1. An external provider id (`Tmdb`, then `Imdb`) → `"tmdb:<id>"` / `"imdb:<id>"`.
    ///      This is the only key that survives differing edition titles ("Director's Cut")
    ///      and is robust against two different films that share a title+year. The provider
    ///      key NAME is matched case-insensitively (`tmdb`/`Tmdb`/`TMDB`).
    ///   2. Else, when a `year` is known → `"title|year"`. Two genuinely-different films
    ///      almost never share both, and editions of one film do, so this collapses correctly
    ///      for the common provider-id-less case.
    ///   3. Else (no provider id AND no year) → a UNIQUE per-item key (`"uid:<ratingKey>"`).
    ///      This deliberately makes year-less, id-less items NEVER merge — the old `"title|?"`
    ///      token mass-collapsed every untagged same-title item into one tile, which was the
    ///      bug. Better to show two tiles than to hide a real film behind a false dupe.
    public var movieVersionIdentity: String {
        if let provider = providerIds {
            // Case-insensitive on the key name; value trimmed/lowercased for a stable key.
            for name in ["tmdb", "imdb"] {
                if let match = provider.first(where: { $0.key.lowercased() == name }) {
                    let value = match.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !value.isEmpty { return "\(name):\(value)" }
                }
            }
        }
        if let year {
            let normalizedTitle = title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return "title:\(normalizedTitle)|\(year)"
        }
        // No reliable shared identity: keep this item distinct so it can never be merged away.
        return "uid:\(ratingKey)"
    }
}

extension Array where Element == MediaItem {
    /// Episodes sorted into natural broadcast order by `(parentIndex ?? 0, index ?? 0)`.
    ///
    /// Backend-agnostic: Plex returns season children in index order by default, but
    /// Emby/Jellyfin fetch with `SortBy=SortName` (alphabetical by title), which scrambles
    /// episodes into arbitrary order (e.g. S4E4, E1, E2, E10). Applying this numeric sort
    /// at the render seam guarantees correct order on every backend and hardens Plex
    /// against any future change in server defaults (GH #106).
    ///
    /// Because the sort key is the numeric `index` (not the string title), multi-digit
    /// episodes order correctly (E10 after E9, not lexicographically), and specials sort
    /// naturally — season 0 / episode 0 come first via the `?? 0` default. The sort is
    /// stable, so items sharing a key keep their original relative order.
    public func sortedByEpisodeOrder() -> [MediaItem] {
        enumerated().sorted { lhs, rhs in
            let l = (lhs.element.parentIndex ?? 0, lhs.element.index ?? 0, lhs.offset)
            let r = (rhs.element.parentIndex ?? 0, rhs.element.index ?? 0, rhs.offset)
            return l < r
        }.map(\.element)
    }

    /// Collapse duplicate movie tiles to one representative per `movieVersionIdentity` group
    /// (#108), preserving the order of first appearance. The surviving representative carries
    /// the full ordered group (including itself) on `versions` when the group has more than
    /// one member, so the detail screen can present a version chooser; single-member groups
    /// keep `versions == nil` and behave exactly as before.
    ///
    /// O(n): a single pass keying on a stable identity. This is the batch reference algorithm
    /// that `MovieVersionCollapser`'s incremental ingest must match (used as the test oracle).
    public func collapsingMovieVersions() -> [MediaItem] {
        var indexByKey: [String: Int] = [:]
        var groups: [[MediaItem]] = []
        for item in self {
            let key = item.movieVersionIdentity
            if let groupIndex = indexByKey[key] {
                groups[groupIndex].append(item)
            } else {
                indexByKey[key] = groups.count
                groups.append([item])
            }
        }
        return groups.map { group in
            guard group.count > 1 else { return group[0] }
            // Representative = first seen; attach the full ordered group as selectable versions.
            return group[0].with(versions: group)
        }
    }
}

/// The episodes immediately before and after one episode of a show, used by the episode detail's
/// Previous/Next actions.
public struct EpisodeNeighbors: Sendable {
    public let previous: MediaItem?
    public let next: MediaItem?

    public init(previous: MediaItem?, next: MediaItem?) {
        self.previous = previous
        self.next = next
    }

    public static let none = EpisodeNeighbors(previous: nil, next: nil)
}

extension Array where Element == MediaItem {
    /// Resolve the previous and next episode of `episode` within a show's episode list (any
    /// order; typically every episode of the show, so the neighbors cross season boundaries).
    ///
    /// - The list is put into broadcast order with `sortedByEpisodeOrder()`.
    /// - The episode is found by `ratingKey`, falling back to its season/episode numbers when the
    ///   list carries a different backend item for the same episode.
    /// - Neighbors skip rows sharing the current episode's season/episode numbers (duplicate files
    ///   or versions of the same episode) so Previous/Next always moves to a different episode.
    /// - Specials (season 0) are a separate run: a regular episode never steps into the specials,
    ///   and a special only steps to other specials.
    public func episodeNeighbors(of episode: MediaItem) -> EpisodeNeighbors {
        let isSpecial = episode.parentIndex == 0
        let ordered = sortedByEpisodeOrder().filter { candidate in
            guard candidate.kind == .episode else { return false }
            return (candidate.parentIndex == 0) == isSpecial
        }
        func sameNumbers(_ candidate: MediaItem) -> Bool {
            guard let season = episode.parentIndex, let number = episode.index else { return false }
            return candidate.parentIndex == season && candidate.index == number
        }
        guard let position = ordered.firstIndex(where: { $0.ratingKey == episode.ratingKey })
                ?? ordered.firstIndex(where: sameNumbers) else {
            return .none
        }
        func isSameEpisode(_ candidate: MediaItem) -> Bool {
            candidate.ratingKey == episode.ratingKey || sameNumbers(candidate)
        }
        let previous = ordered[..<position].last { !isSameEpisode($0) }
        let next = ordered[ordered.index(after: position)...].first { !isSameEpisode($0) }
        return EpisodeNeighbors(previous: previous, next: next)
    }
}
