import Foundation
import PMSKit

/// Music browsing for Jellyfin and Emby. Keep music field selection explicit even
/// where the server currently returns the same fields as a video request.
@MainActor
struct MediaBrowserMusicProvider: MusicProvider {
    let appModel: AppModel

    private var browser: MediaBrowserBrowseService {
        let backend: MediaBackendKind = appModel.activeBackend == .emby ? .emby : .jellyfin
        return MediaBrowserBrowseService(backend: backend, appModel: appModel)
    }

    func artists(libraryID: String, sort: MusicBrowseSort, start: Int, size: Int) async throws -> MusicPage {
        // Album artists come from the dedicated `/Artists/AlbumArtists` endpoint, not a
        // `MusicArtist` items browse — the latter only surfaces folder-derived stubs (#111).
        let result = try await browser.albumArtistsPage(
            parentId: libraryID, startIndex: start, limit: size,
            sortBy: sort.mediaBrowserSortBy, sortOrder: sort.mediaBrowserSortOrder
        )
        return MusicPage(items: result.items, total: result.total ?? result.items.count)
    }

    func albums(libraryID: String, sort: MusicBrowseSort, start: Int, size: Int) async throws -> MusicPage {
        let result = try await browser.itemsPage(
            parentId: libraryID, recursive: true, startIndex: start, limit: size,
            sortBy: sort.mediaBrowserSortBy, sortOrder: sort.mediaBrowserSortOrder,
            includeItemTypes: "MusicAlbum", fields: MediaBrowserMetadataFieldProfiles.music.fields
        )
        return MusicPage(items: result.items, total: result.total ?? result.items.count)
    }

    func albumTracks(album: MediaItem) async throws -> [MediaItem] {
        try await browser.itemsPage(
            parentId: album.ratingKey, sortBy: "ParentIndexNumber,IndexNumber,SortName",
            includeItemTypes: "Audio", fields: MediaBrowserMetadataFieldProfiles.music.fields
        ).items
    }

    func artistDetail(artist: MediaItem, libraryID: String?) async throws -> ArtistDetailContent {
        // Album artists are tags, so their albums are found by credit, not by parent folder.
        let result = try await browser.itemsPage(
            parentId: nil, recursive: true, sortBy: "ProductionYear,SortName", sortOrder: "Descending",
            includeItemTypes: "MusicAlbum", fields: MediaBrowserMetadataFieldProfiles.music.fields,
            albumArtistIds: artist.ratingKey
        )
        return ArtistDetailContent(albums: result.items)
    }

    func discographyTracks(artist: MediaItem) async throws -> [MediaItem] {
        // ArtistIds also includes guest appearances.
        try await browser.itemsPage(
            parentId: nil, recursive: true, sortBy: "AlbumArtist,Album,ParentIndexNumber,IndexNumber,SortName",
            includeItemTypes: "Audio", fields: MediaBrowserMetadataFieldProfiles.music.fields,
            artistIds: artist.ratingKey
        ).items
    }

    // MARK: - Playlists & Home (#111, MediaBrowser-only)

    /// Audio playlists for the Playlists pivot. MediaBrowser keeps playlists in their own
    /// `playlists` collection view (separate from the `music` view), so this lists that
    /// view's `Playlist` children. Empty when the server exposes no playlists view.
    func musicPlaylists(catalogRepository: LibraryCatalogRepository,
                        forceRefresh: Bool) async throws -> [MediaItem] {
        let client = try MediaBrowserCatalogClient(appModel: appModel)
        let request = try catalogRepository.request(appModel: appModel)
        let snapshot = try await catalogRepository.catalog(for: request,
                                                           forceRefresh: forceRefresh)
        guard client.matches(snapshot), client.isCurrent(in: appModel) else {
            throw LibraryCatalogRepositoryError.authorityExpired
        }
        guard let viewID = MusicCatalogPolicy.firstPlaylistViewID(from: snapshot.descriptors)
        else { return [] }
        let playlists = try await client.musicPlaylists(in: viewID)
        guard client.isCurrent(in: appModel), !Task.isCancelled else {
            throw CancellationError()
        }
        return playlists
    }

    /// A playlist's tracks in PLAYLIST ORDER (`/Playlists/{id}/Items`) — not re-sorted.
    func playlistTracksPage(playlist: MediaItem, start: Int, size: Int) async throws -> PlaylistPage {
        let page = try await browser.playlistItemsPage(
            playlistId: playlist.ratingKey, startIndex: start, limit: size
        )
        return PlaylistPage(items: page.items, reportedTotal: page.total)
    }

    /// Load the four rails concurrently. A missing or failed rail leaves the others visible.
    func musicHomeRails(libraryID: String) async throws -> [MusicHomeRail] {
        var tracker = HomeRailsLoadTracker()
        let profile = MediaBrowserMetadataFieldProfiles.music

        async let discoverResult = HomeRailsLoadTracker.resultOf {
            try await browser.itemsPage(
                parentId: libraryID, recursive: true, limit: 20, sortBy: "Random",
                includeItemTypes: "MusicAlbum", fields: profile.fields
            ).items
        }
        async let recentlyAddedResult = HomeRailsLoadTracker.resultOf {
            try await browser.latestItems(
                parentId: libraryID, includeItemTypes: "MusicAlbum", limit: 20, metadataProfile: profile
            )
        }
        async let recentlyPlayedResult = HomeRailsLoadTracker.resultOf {
            try await browser.itemsPage(
                parentId: libraryID, recursive: true, limit: 20, sortBy: "DatePlayed", sortOrder: "Descending",
                includeItemTypes: "Audio", fields: profile.fields, filters: ["IsPlayed"]
            ).items
        }
        async let favoritesResult = HomeRailsLoadTracker.resultOf {
            try await browser.itemsPage(
                parentId: libraryID, recursive: true, limit: 20,
                includeItemTypes: "MusicAlbum", fields: profile.fields, filters: ["IsFavorite"]
            ).items
        }

        // Fold results back in the fixed display order.
        let discover = tracker.record(await discoverResult) ?? []
        let recentlyAdded = tracker.record(await recentlyAddedResult) ?? []
        let recentlyPlayed = tracker.record(await recentlyPlayedResult) ?? []
        let favorites = tracker.record(await favoritesResult) ?? []

        var rails: [MusicHomeRail] = []
        if !discover.isEmpty {
            rails.append(MusicHomeRail(id: "discover", title: "Discover",
                                       items: discover, style: .albums, destination: nil))
        }
        if !recentlyAdded.isEmpty {
            rails.append(MusicHomeRail(id: "recently-added", title: "Recently Added",
                                       items: recentlyAdded, style: .albums,
                                       destination: RailViewAllDestination(
                                        title: "Recently Added", backend: appModel.activeBackend,
                                        sessionIdentity: appModel.activeBrowseSessionKey,
                                        query: .albums(libraryID: libraryID))))
        }
        if !recentlyPlayed.isEmpty {
            rails.append(MusicHomeRail(id: "recently-played", title: "Recently Played",
                                       items: recentlyPlayed, style: .tracks, destination: nil))
        }
        if !favorites.isEmpty {
            rails.append(MusicHomeRail(id: "favorite-albums", title: "Favorite Albums",
                                       items: favorites, style: .albums, destination: nil))
        }
        return rails
    }
}

private extension MusicBrowseSort {
    var mediaBrowserSortBy: String {
        switch self {
        case .name:          return "SortName"
        case .recentlyAdded: return "DateCreated,SortName"
        case .year:          return "ProductionYear,SortName"
        }
    }

    var mediaBrowserSortOrder: String {
        switch self {
        case .name:          return "Ascending"
        case .recentlyAdded: return "Descending"
        case .year:          return "Descending"
        }
    }
}
