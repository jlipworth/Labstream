import Foundation
import PMSKit

/// Thin Jellyfin-typed compatibility facade over `MediaBrowserBrowseService`.
@MainActor
struct JellyfinBrowseService: MediaBrowserBrowseFacade {
    let appModel: AppModel
    var session: URLSession

    nonisolated init(appModel: AppModel, session: URLSession? = nil) {
        self.appModel = appModel
        self.session = session ?? appModel.mediaBrowserSession
    }

    private var service: MediaBrowserBrowseService {
        MediaBrowserBrowseService(backend: .jellyfin, appModel: appModel, session: session)
    }

    enum ServiceError: Error, LocalizedError {
        case notAuthenticated
        case noPlayableItem
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .notAuthenticated: return "No active Jellyfin session."
            case .noPlayableItem: return "Jellyfin did not return a playable item."
            case .http(let status): return "Jellyfin server error (HTTP \(status))."
            }
        }
    }

    var jellyfinIdentity: JellyfinClientIdentity { appModel.identity.jellyfin }

    func userViews() async throws -> [JellyfinBaseItemDto] {
        try await browseCore().userViews()
    }

    func items(parentId: String?,
               recursive: Bool = false,
               startIndex: Int? = nil,
               limit: Int? = nil,
               searchTerm: String? = nil,
               nameStartsWith: String? = nil,
               sortBy: String = "SortName",
               sortOrder: String = "Ascending",
               includeItemTypes: String = "Movie,Series,Season,Episode,Video",
               fields: String = JellyfinLibrary.fullItemFields,
               filters: [String] = [],
               browseQuery: LibraryBrowseQuery = .default) async throws -> [MediaItem] {
        try await service.items(parentId: parentId, recursive: recursive, startIndex: startIndex,
                                limit: limit, searchTerm: searchTerm,
                                nameStartsWith: nameStartsWith, sortBy: sortBy,
                                sortOrder: sortOrder, includeItemTypes: includeItemTypes,
                                fields: fields, filters: filters, browseQuery: browseQuery)
    }

    func itemsPage(parentId: String?,
                   recursive: Bool = false,
                   startIndex: Int? = nil,
                   limit: Int? = nil,
                   searchTerm: String? = nil,
                   nameStartsWith: String? = nil,
                   sortBy: String = "SortName",
                   sortOrder: String = "Ascending",
                   includeItemTypes: String = "Movie,Series,Season,Episode,Video",
                   fields: String = JellyfinLibrary.fullItemFields,
                   albumArtistIds: String? = nil,
                   artistIds: String? = nil,
                   filters: [String] = [],
                   browseQuery: LibraryBrowseQuery = .default) async throws -> (items: [MediaItem], total: Int?) {
        try await service.itemsPage(parentId: parentId, recursive: recursive,
                                    startIndex: startIndex, limit: limit, searchTerm: searchTerm,
                                    nameStartsWith: nameStartsWith, sortBy: sortBy,
                                    sortOrder: sortOrder, includeItemTypes: includeItemTypes,
                                    fields: fields, albumArtistIds: albumArtistIds,
                                    artistIds: artistIds, filters: filters,
                                    browseQuery: browseQuery)
    }

    func collectionItemsPage(collectionId: String,
                             startIndex: Int? = nil,
                             limit: Int? = nil) async throws -> (items: [MediaItem], total: Int?) {
        try await service.collectionItemsPage(collectionId: collectionId,
                                              startIndex: startIndex, limit: limit)
    }

    func similarItems(itemId: String, limit: Int = 20) async -> [MediaItem] {
        await service.similarItems(itemId: itemId, limit: limit)
    }

    func showEpisodes(seriesId: String) async throws -> [MediaItem] {
        try await service.showEpisodes(seriesId: seriesId)
    }

    func relatedMedia(itemId: String) async -> [MediaItem] {
        await service.relatedMedia(itemId: itemId)
    }

    #if DEBUG
    func probeSourceBinding(itemId: String) async throws -> Data {
        try await service.probeSourceBinding(itemId: itemId)
    }
    #endif

    func metadata(itemId: String) async throws -> MediaItem {
        try await service.metadata(itemId: itemId)
    }

    func metadata(itemId: String,
                  session: BackendSession,
                  identity: ClientIdentity) async throws -> MediaItem {
        try await service.metadata(itemId: itemId, session: session, identity: identity)
    }

    func playbackOpen(item: MediaItem,
                      maxVideoBitrateKbps: Int,
                      resumeOffsetMs: Int? = nil,
                      mediaSourceId: String? = nil,
                      audioStreamIndex: Int? = nil,
                      subtitleStreamIndex: Int? = nil) async throws -> MediaBrowserPlaybackOpenResult {
        try await service.playbackOpen(item: item, maxVideoBitrateKbps: maxVideoBitrateKbps,
                                       resumeOffsetMs: resumeOffsetMs, mediaSourceId: mediaSourceId,
                                       audioStreamIndex: audioStreamIndex,
                                       subtitleStreamIndex: subtitleStreamIndex)
    }

    func playbackOpen(item: MediaItem,
                      session playbackSession: BackendSession,
                      identity: ClientIdentity,
                      maxVideoBitrateKbps: Int,
                      videoTranscodeApproved: Bool = false,
                      resumeOffsetMs: Int? = nil,
                      mediaSourceId: String? = nil,
                      audioStreamIndex: Int? = nil,
                      subtitleStreamIndex: Int? = nil) async throws -> MediaBrowserPlaybackOpenResult {
        try await service.playbackOpen(item: item, session: playbackSession, identity: identity,
                                       maxVideoBitrateKbps: maxVideoBitrateKbps,
                                       videoTranscodeApproved: videoTranscodeApproved,
                                       resumeOffsetMs: resumeOffsetMs, mediaSourceId: mediaSourceId,
                                       audioStreamIndex: audioStreamIndex,
                                       subtitleStreamIndex: subtitleStreamIndex)
    }

    func setPlayed(itemId: String, played: Bool) async throws {
        try await service.setPlayed(itemId: itemId, played: played)
    }

    func downloadRequest(itemId: String,
                         mediaSourceId: String?,
                         container: String?) throws -> URLRequest {
        let ctx = try service.context()
        return try JellyfinLibrary.downloadRequest(server: ctx.server,
                                                   token: ctx.token,
                                                   identity: jellyfinIdentity,
                                                   itemId: itemId,
                                                   mediaSourceId: mediaSourceId,
                                                   container: container)
    }

    func transcodedDownloadRequest(itemId: String,
                                   mediaSourceId: String?,
                                   maxVideoBitrate: Int,
                                   maxWidth: Int?,
                                   maxHeight: Int?) throws -> URLRequest {
        let ctx = try service.context()
        return try JellyfinLibrary.transcodedDownloadRequest(server: ctx.server,
                                                             token: ctx.token,
                                                             identity: jellyfinIdentity,
                                                             itemId: itemId,
                                                             mediaSourceId: mediaSourceId,
                                                             maxVideoBitrate: maxVideoBitrate,
                                                             maxWidth: maxWidth,
                                                             maxHeight: maxHeight)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String) async -> Bool {
        await service.stopActiveEncoding(playSessionId: playSessionId)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String, session: BackendSession) async -> Bool {
        await service.stopActiveEncoding(playSessionId: playSessionId, session: session)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String,
                            session: BackendSession,
                            identity: ClientIdentity) async -> Bool {
        await service.stopActiveEncoding(playSessionId: playSessionId,
                                         session: session, identity: identity)
    }

    func browseCore() throws -> MediaBrowserBrowseCore<JellyfinBrowseCoreAdapter> {
        try service.browseCore(as: JellyfinFlavor.self)
    }
}
