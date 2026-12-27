import Foundation
import PMSKit

/// Unified app-layer browse/playback facade for both MediaBrowser backends (Jellyfin & Emby).
///
/// Dialect-specific wire differences stay explicit inside `library`, `playbackOpen`, and
/// `stopActiveEncoding`, while callers invoke one backend-parameterized service instead of
/// branching across twin `JellyfinBrowseService` / `EmbyBrowseService` implementations.
@MainActor
struct MediaBrowserBrowseService: Sendable {
    let backend: MediaBackendKind
    let appModel: AppModel
    var session: URLSession = ServerSession.shared

    nonisolated init(backend: MediaBackendKind, appModel: AppModel, session: URLSession = ServerSession.shared) {
        precondition(backend.isMediaBrowser, "MediaBrowserBrowseService only supports Jellyfin and Emby")
        self.backend = backend
        self.appModel = appModel
        self.session = session
    }

    var dialect: MediaBrowserLibraryQueryDialect {
        backend == .emby ? .emby : .jellyfin
    }

    var library: MediaBrowserLibrary {
        MediaBrowserLibrary(dialect: dialect)
    }

    var clientIdentity: MediaBrowserClientIdentity {
        backend == .emby ? appModel.identity.emby : appModel.identity.jellyfin
    }

    func userViewLinks() async throws -> [MediaBrowserLibraryLink] {
        try await anyBrowseCore().userViewLinks()
    }

    func itemCount(parentId: String?,
                   recursive: Bool,
                   nameStartsWith: String?,
                   includeItemTypes: String) async throws -> Int? {
        try await anyBrowseCore().itemCount(parentID: parentId, recursive: recursive,
                                            nameStartsWith: nameStartsWith,
                                            includeItemTypes: includeItemTypes)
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
               fields: String = MediaBrowserLibrary.fullItemFields,
               filters: [String] = [],
               browseQuery: LibraryBrowseQuery = .default) async throws -> [MediaItem] {
        try await itemsPage(parentId: parentId,
                            recursive: recursive,
                            startIndex: startIndex,
                            limit: limit,
                            searchTerm: searchTerm,
                            nameStartsWith: nameStartsWith,
                            sortBy: sortBy,
                            sortOrder: sortOrder,
                            includeItemTypes: includeItemTypes,
                            fields: fields,
                            filters: filters,
                            browseQuery: browseQuery).items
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
                   fields: String = MediaBrowserLibrary.fullItemFields,
                   albumArtistIds: String? = nil,
                   artistIds: String? = nil,
                   filters: [String] = [],
                   browseQuery: LibraryBrowseQuery = .default) async throws -> (items: [MediaItem], total: Int?) {
        let query = MediaBrowserItemsQuery(
            parentID: parentId, recursive: recursive, startIndex: startIndex, limit: limit,
            searchTerm: searchTerm, nameStartsWith: nameStartsWith, sortBy: sortBy,
            sortOrder: sortOrder, includeItemTypes: includeItemTypes, fields: fields,
            albumArtistIDs: albumArtistIds, artistIDs: artistIds, filters: filters,
            browseQuery: browseQuery
        )
        let page = try await anyBrowseCore().itemsPage(query)
        return (page.items, page.total)
    }

    func albumArtistsPage(parentId: String?,
                          startIndex: Int? = nil,
                          limit: Int? = nil,
                          nameStartsWith: String? = nil,
                          sortBy: String = "SortName",
                          sortOrder: String = "Ascending") async throws -> (items: [MediaItem], total: Int?) {
        let page = try await anyBrowseCore().albumArtistsPage(
            parentID: parentId, startIndex: startIndex, limit: limit,
            nameStartsWith: nameStartsWith, sortBy: sortBy, sortOrder: sortOrder)
        return (page.items, page.total)
    }

    func playlistItems(playlistId: String) async throws -> [MediaItem] {
        try await anyBrowseCore().playlistItems(playlistID: playlistId)
    }

    func playlistItemsPage(playlistId: String,
                           startIndex: Int,
                           limit: Int) async throws -> (items: [MediaItem], total: Int?) {
        let page = try await anyBrowseCore().playlistItemsPage(
            playlistID: playlistId, startIndex: startIndex, limit: limit)
        return (page.items, page.total)
    }

    func searchResults(query: String,
                       views: [MediaBrowserLibraryLink],
                       limitPerLibrary: Int = 50) async throws -> SearchResults {
        try await anyBrowseCore().searchResults(
            query: query, limitPerLibrary: limitPerLibrary, views: views)
    }

    func resumeItems(parentId: String? = nil, limit: Int = 20) async throws -> [MediaItem] {
        try await resumeItemsPage(parentId: parentId, startIndex: 0, limit: limit).items
    }

    func resumeItemsPage(parentId: String? = nil,
                         startIndex: Int,
                         limit: Int) async throws -> (items: [MediaItem], total: Int?) {
        let page = try await anyBrowseCore().resumeItemsPage(
            parentID: parentId, startIndex: startIndex, limit: limit)
        return (page.items, page.total)
    }

    func nextUp(parentId: String? = nil, limit: Int = 20) async throws -> [MediaItem] {
        try await nextUpPage(parentId: parentId, startIndex: 0, limit: limit).items
    }

    func nextUpPage(parentId: String? = nil,
                    startIndex: Int,
                    limit: Int) async throws -> (items: [MediaItem], total: Int?) {
        let page = try await anyBrowseCore().nextUpPage(
            parentID: parentId, startIndex: startIndex, limit: limit)
        return (page.items, page.total)
    }

    func latestItems(parentId: String?,
                     includeItemTypes: String = "Movie,Episode,Video",
                     limit: Int = 20,
                     metadataProfile: MediaBrowserMetadataFieldProfile =
                         MediaBrowserMetadataFieldProfiles.home) async throws -> [MediaItem] {
        try await anyBrowseCore().latestItems(
            parentID: parentId, includeItemTypes: includeItemTypes,
            limit: limit, metadataProfile: metadataProfile)
    }

    /// Children of a backend BoxSet/collection. Uses the generic Items + ParentId read
    /// path, not MediaBrowser collection-management endpoints.
    func collectionItemsPage(collectionId: String,
                             startIndex: Int? = nil,
                             limit: Int? = nil) async throws -> (items: [MediaItem], total: Int?) {
        let ctx = try context()
        let req = try library.collectionItemsRequest(server: ctx.server,
                                                     token: ctx.token,
                                                     identity: clientIdentity,
                                                     userId: ctx.userID,
                                                     collectionId: collectionId,
                                                     startIndex: startIndex,
                                                     limit: limit)
        return try await decodeItemsPage(req)
    }

    /// "More Like This" for a movie or show detail (`/Items/{id}/Similar`). Degrades to an
    /// empty list so a failed or unsupported call simply leaves the rail absent.
    func similarItems(itemId: String, limit: Int = 20) async -> [MediaItem] {
        guard let ctx = try? context(),
              let req = try? library.similarItemsRequest(server: ctx.server,
                                                         token: ctx.token,
                                                         identity: clientIdentity,
                                                         userId: ctx.userID,
                                                         itemId: itemId,
                                                         limit: limit),
              let page = try? await decodeItemsPage(req) else { return [] }
        return page.items
    }

    /// Every episode of a series, in season/episode order, with view state, for the show page's
    /// resume action.
    func showEpisodes(seriesId: String) async throws -> [MediaItem] {
        try await items(parentId: seriesId, recursive: true, includeItemTypes: "Episode",
                        fields: MediaBrowserLibrary.gridItemFields)
            .sortedByEpisodeOrder()
    }

    /// Playable related media for a detail page (#199): local trailers first, then special
    /// features. Each endpoint degrades independently.
    func relatedMedia(itemId: String) async -> [MediaItem] {
        guard let ctx = try? context() else { return [] }
        var items: [MediaItem] = []
        if let req = try? library.localTrailersRequest(server: ctx.server,
                                                       token: ctx.token,
                                                       identity: clientIdentity,
                                                       userId: ctx.userID,
                                                       itemId: itemId),
           let rows = try? await decodeItemList(req) {
            items += rows
        }
        if let req = try? library.specialFeaturesRequest(server: ctx.server,
                                                         token: ctx.token,
                                                         identity: clientIdentity,
                                                         userId: ctx.userID,
                                                         itemId: itemId),
           let rows = try? await decodeItemList(req) {
            items += rows
        }
        return items
    }

    #if DEBUG
    /// Read-only metadata for an explicitly requested private source-binding probe.
    func probeSourceBinding(itemId: String) async throws -> Data {
        let ctx = try context()
        let request = try library.itemRequest(server: ctx.server, token: ctx.token,
                                              identity: clientIdentity, userId: ctx.userID,
                                              itemId: itemId)
        return try await send(request)
    }
    #endif

    func metadata(itemId: String) async throws -> MediaItem {
        guard let item = try await anyBrowseCore().metadata(itemID: itemId) else {
            throw serviceError(.noPlayableItem)
        }
        return item
    }

    func metadata(itemId: String,
                  session explicitSession: BackendSession,
                  identity: ClientIdentity) async throws -> MediaItem {
        guard explicitSession.kind == backend,
              let userID = explicitSession.userID else { throw serviceError(.notAuthenticated) }
        let core: any MediaBrowserBrowseCoreOperations = switch backend {
        case .emby:
            MediaBrowserBrowseCore(
                context: MediaBrowserBrowseContext(server: explicitSession.baseURL,
                                                   token: explicitSession.token,
                                                   userID: userID,
                                                   identity: identity.emby),
                adapter: EmbyBrowseCoreAdapter(),
                send: browseSend()
            )
        case .jellyfin:
            MediaBrowserBrowseCore(
                context: MediaBrowserBrowseContext(server: explicitSession.baseURL,
                                                   token: explicitSession.token,
                                                   userID: userID,
                                                   identity: identity.jellyfin),
                adapter: JellyfinBrowseCoreAdapter(),
                send: browseSend()
            )
        case .plex:
            throw serviceError(.notAuthenticated)
        }
        guard let item = try await core.metadata(itemID: itemId) else {
            throw serviceError(.noPlayableItem)
        }
        return item
    }

    func playbackOpen(item: MediaItem,
                      maxVideoBitrateKbps: Int,
                      resumeOffsetMs: Int? = nil,
                      mediaSourceId: String? = nil,
                      audioStreamIndex: Int? = nil,
                      subtitleStreamIndex: Int? = nil) async throws -> MediaBrowserPlaybackOpenResult {
        let ctx = try context()
        let serverID = backend == .emby ? appModel.embyServerID : appModel.jellyfinServerID
        let explicitSession = BackendSession(kind: backend, baseURL: ctx.server,
                                             token: ctx.token, userID: ctx.userID,
                                             serverID: serverID)
        return try await playbackOpen(item: item, session: explicitSession, identity: appModel.identity,
                                      maxVideoBitrateKbps: maxVideoBitrateKbps,
                                      resumeOffsetMs: resumeOffsetMs,
                                      mediaSourceId: mediaSourceId,
                                      audioStreamIndex: audioStreamIndex,
                                      subtitleStreamIndex: subtitleStreamIndex)
    }

    func playbackOpen(item: MediaItem,
                      session playbackSession: BackendSession,
                      identity: ClientIdentity,
                      maxVideoBitrateKbps: Int,
                      videoTranscodeApproved: Bool = false,
                      preferVideoCopyHLS: Bool = false,
                      resumeOffsetMs: Int? = nil,
                      mediaSourceId: String? = nil,
                      audioStreamIndex: Int? = nil,
                      subtitleStreamIndex: Int? = nil,
                      mayRepeatRequest: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async throws -> MediaBrowserPlaybackOpenResult {
        guard playbackSession.kind == backend,
              let userID = playbackSession.userID else { throw serviceError(.notAuthenticated) }
        let ctx = (server: playbackSession.baseURL, token: playbackSession.token, userID: userID)
        let qualityPolicy = MediaBrowserPlaybackQualityPolicy(maxVideoBitrateKbps: maxVideoBitrateKbps)
        let startTicks = MediaBrowserPlaybackQualityPolicy.startTicks(resumeOffsetMs: resumeOffsetMs ?? item.viewOffset)
        let dvVerdict = DolbyVisionGuard.verdict(
            for: item,
            serverToneMapsUntaggedDV: backend == .jellyfin
        )
        let forceTranscode: Bool
        switch dvVerdict {
        case .blockPlayback(let reason):
            NSLog("EmbyBrowseService: blocking playback (%@)", reason)
            throw NSError(domain: "Labstream.Playback",
                          code: -196,
                          userInfo: [NSLocalizedDescriptionKey: DolbyVisionGuard.failureMessage])
        case .forceToneMapTranscode(let reason):
            forceTranscode = true
            NSLog("%@BrowseService: forcing tone-map transcode (%@)",
                  backend.displayName, reason)
        case .allowCopyLanes:
            forceTranscode = videoTranscodeApproved || maxVideoBitrateKbps == StreamingQuality.maxTranscodedKbps
        }

        let advertiseDV = DolbyVisionGuard.shouldAdvertiseDolbyVision(for: item)
        switch backend {
        case .emby:
            let requestIdentity = identity.emby
            let req = try EmbyPlayback.playbackInfoRequest(server: ctx.server,
                                                           token: ctx.token,
                                                           identity: requestIdentity,
                                                           userId: ctx.userID,
                                                           itemId: item.ratingKey,
                                                           mediaSourceId: mediaSourceId,
                                                           startTimeTicks: startTicks,
                                                           maxStreamingBitrate: qualityPolicy.maxStreamingBitrateBps,
                                                           audioStreamIndex: audioStreamIndex,
                                                           subtitleStreamIndex: subtitleStreamIndex,
                                                           forcePlaybackTranscode: forceTranscode,
                                                           preferVideoCopyHLS: preferVideoCopyHLS,
                                                           advertiseDolbyVision: advertiseDV)
            // A failed answer carries no play session and starts no encoder, so only the answer
            // decoded here owns one. Jellyfin does not fail this way and is asked once (#666).
            let data: Data
            do {
                data = try await MediaBrowserRequestExecutor(session: session).sendRepeatingServerError(req) {
                    guard mayRepeatRequest() else { return false }
                    AppDiagnostics.record(.playback, "playback.playback_info_repeated", fields: [
                        "backend": .label(backend.rawValue),
                        "http_status": .int(500),
                    ])
                    return true
                }
            } catch MediaBrowserRequestError.httpStatus(let status) {
                throw serviceError(.http(status))
            }
            let info = try MediaBrowserRequestExecutor.decode(data, as: EmbyPlaybackInfoResponse.self)
            do {
                return try EmbyPlayback.resolveMediaBrowserStream(
                    response: info,
                    server: ctx.server,
                    identity: requestIdentity,
                    token: ctx.token,
                    userId: ctx.userID,
                    itemId: item.ratingKey,
                    preferredMediaSourceId: mediaSourceId,
                    audioBitrate: qualityPolicy.audioBitrateBps,
                    audioStreamIndex: audioStreamIndex)
            } catch {
                // Preserve Emby's direct-source contract: only send active-encoding stop when
                // PlaybackInfo actually advertised an encoder-backed source.
                if info.mediaSources.contains(where: { $0.transcodingURL?.isEmpty == false }),
                   let playSessionID = info.playSessionId, !playSessionID.isEmpty {
                    let stop: @MainActor @Sendable () async -> Bool = {
                        await stopActiveEncoding(playSessionId: playSessionID,
                                                 session: playbackSession,
                                                 identity: identity)
                    }
                    let stopTask = Task { await stop() }
                    guard await stopTask.value else {
                        throw EmbyBrowseService.UnconfirmedRejectedSession(retryStop: stop)
                    }
                }
                throw error
            }
        case .jellyfin:
            let requestIdentity = identity.jellyfin
            let req = try JellyfinPlayback.playbackInfoRequest(server: ctx.server,
                                                               token: ctx.token,
                                                               identity: requestIdentity,
                                                               itemId: item.ratingKey,
                                                               userId: ctx.userID,
                                                               mediaSourceId: mediaSourceId,
                                                               startTimeTicks: startTicks,
                                                               maxStreamingBitrate: qualityPolicy.maxStreamingBitrateBps,
                                                               audioStreamIndex: audioStreamIndex,
                                                               subtitleStreamIndex: subtitleStreamIndex,
                                                               forcePlaybackTranscode: forceTranscode,
                                                               advertiseDolbyVision: advertiseDV)
            let info = try await send(req, as: JellyfinPlaybackInfoResponse.self)
            do {
                return try JellyfinPlayback.resolveMediaBrowserStream(
                    response: info,
                    server: ctx.server,
                    identity: requestIdentity,
                    token: ctx.token,
                    itemId: item.ratingKey,
                    preferredMediaSourceId: mediaSourceId,
                    startTimeTicks: startTicks,
                    maxVideoBitrate: qualityPolicy.maxStreamingBitrateBps,
                    maxWidth: qualityPolicy.maxWidth,
                    maxHeight: qualityPolicy.maxHeight,
                    audioBitrate: qualityPolicy.audioBitrateBps,
                    audioStreamIndex: audioStreamIndex,
                    subtitleStreamIndex: subtitleStreamIndex)
            } catch {
                if let playSessionID = info.playSessionId, !playSessionID.isEmpty {
                    _ = await stopActiveEncoding(playSessionId: playSessionID,
                                                 session: playbackSession,
                                                 identity: identity)
                }
                throw error
            }
        case .plex:
            throw serviceError(.notAuthenticated)
        }
    }

    func setPlayed(itemId: String, played: Bool) async throws {
        try await anyBrowseCore().setPlayed(itemID: itemId, played: played)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String) async -> Bool {
        guard let ctx = try? context() else { return false }
        let explicitSession = BackendSession(kind: backend, baseURL: ctx.server,
                                             token: ctx.token, userID: ctx.userID)
        return await stopActiveEncoding(playSessionId: playSessionId, session: explicitSession)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String, session explicitSession: BackendSession) async -> Bool {
        await stopActiveEncoding(playSessionId: playSessionId,
                                 session: explicitSession,
                                 identity: appModel.identity)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String,
                            session explicitSession: BackendSession,
                            identity: ClientIdentity) async -> Bool {
        if backend == .emby, explicitSession.userID == nil { return false }
        let targetLibrary = library
        let requestIdentity = backend == .emby ? identity.emby : identity.jellyfin
        return await MediaBrowserActiveEncodingStopExecutor.stop(
            playSessionId: playSessionId,
            makeRequest: {
                try targetLibrary.activeEncodingStopRequest(server: explicitSession.baseURL,
                                                            token: explicitSession.token,
                                                            identity: requestIdentity,
                                                            userId: explicitSession.userID,
                                                            deviceId: identity.clientIdentifier,
                                                            playSessionId: playSessionId)
            },
            send: { req in _ = try await send(req) },
            httpStatus: Self.httpStatus(fromActiveEncodingStopError:))
    }

    func browseCore<Flavor: MediaBrowserFlavor>(
        as _: Flavor.Type
    ) throws -> MediaBrowserBrowseCore<MediaBrowserDialectBrowseCoreAdapter<Flavor>> {
        let values = try context()
        return MediaBrowserBrowseCore(
            context: MediaBrowserBrowseContext(server: values.server,
                                               token: values.token,
                                               userID: values.userID,
                                               identity: clientIdentity),
            adapter: MediaBrowserDialectBrowseCoreAdapter<Flavor>(),
            send: browseSend()
        )
    }

    func anyBrowseCore() throws -> any MediaBrowserBrowseCoreOperations {
        switch backend {
        case .emby: return try browseCore(as: EmbyFlavor.self)
        case .jellyfin: return try browseCore(as: JellyfinFlavor.self)
        case .plex: throw serviceError(.notAuthenticated)
        }
    }

    private func decodeItemsPage(_ request: URLRequest) async throws -> (items: [MediaItem], total: Int?) {
        switch backend {
        case .emby:
            let response = try await send(request, as: EmbyItemsResponse.self)
            return (response.items.compactMap { $0.toMediaItem() }, response.totalRecordCount)
        case .jellyfin:
            let response = try await send(request, as: JellyfinItemsResponse.self)
            return (response.items.compactMap { $0.toMediaItem() }, response.totalRecordCount)
        case .plex:
            throw serviceError(.notAuthenticated)
        }
    }

    private func decodeItemList(_ request: URLRequest) async throws -> [MediaItem] {
        switch backend {
        case .emby:
            return try await send(request, as: [EmbyBaseItemDto].self).compactMap { $0.toMediaItem() }
        case .jellyfin:
            return try await send(request, as: [JellyfinBaseItemDto].self).compactMap { $0.toMediaItem() }
        case .plex:
            throw serviceError(.notAuthenticated)
        }
    }

    private func browseSend() -> @Sendable (URLRequest) async throws -> Data {
        let executor = MediaBrowserRequestExecutor(session: session)
        let isEmby = backend == .emby
        return { request in
            do {
                return try await executor.send(request)
            } catch MediaBrowserRequestError.httpStatus(let status) {
                throw isEmby
                    ? (EmbyBrowseService.ServiceError.http(status) as Error)
                    : (JellyfinBrowseService.ServiceError.http(status) as Error)
            }
        }
    }

    func context() throws -> (server: URL, token: String, userID: String) {
        switch backend {
        case .emby:
            guard let server = appModel.embyServerBaseURL,
                  let token = appModel.embyAccessToken,
                  let userID = appModel.embyUserID else {
                throw serviceError(.notAuthenticated)
            }
            return (server, token, userID)
        case .jellyfin:
            guard let server = appModel.jellyfinServerBaseURL,
                  let token = appModel.jellyfinAccessToken,
                  let userID = appModel.jellyfinUserID else {
                throw serviceError(.notAuthenticated)
            }
            return (server, token, userID)
        case .plex:
            throw serviceError(.notAuthenticated)
        }
    }

    private func send<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let data = try await send(request)
        return try MediaBrowserRequestExecutor.decode(data, as: type)
    }

    @discardableResult
    private func send(_ request: URLRequest) async throws -> Data {
        do {
            return try await MediaBrowserRequestExecutor(session: session).send(request)
        } catch MediaBrowserRequestError.httpStatus(let status) {
            throw serviceError(.http(status))
        }
    }

    private enum ServiceErrorKind {
        case notAuthenticated
        case noPlayableItem
        case http(Int)
    }

    private func serviceError(_ kind: ServiceErrorKind) -> Error {
        switch (backend, kind) {
        case (.emby, .notAuthenticated): return EmbyBrowseService.ServiceError.notAuthenticated
        case (.emby, .noPlayableItem): return EmbyBrowseService.ServiceError.noPlayableItem
        case (.emby, .http(let status)): return EmbyBrowseService.ServiceError.http(status)
        case (_, .notAuthenticated): return JellyfinBrowseService.ServiceError.notAuthenticated
        case (_, .noPlayableItem): return JellyfinBrowseService.ServiceError.noPlayableItem
        case (_, .http(let status)): return JellyfinBrowseService.ServiceError.http(status)
        }
    }

    nonisolated private static func httpStatus(fromActiveEncodingStopError error: Error) -> Int? {
        if case JellyfinBrowseService.ServiceError.http(let status) = error { return status }
        if case EmbyBrowseService.ServiceError.http(let status) = error { return status }
        return nil
    }
}
