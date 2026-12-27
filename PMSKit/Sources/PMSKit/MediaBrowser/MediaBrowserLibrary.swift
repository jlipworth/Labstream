import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Dialect-parameterized MediaBrowser (Jellyfin / Emby) library request builder.
///
/// Both backends share this single implementation while preserving every wire-level dialect
/// divergence through `dialect` (`MediaBrowserLibraryQueryDialect`):
/// - Auth headers: Jellyfin sends `Authorization: MediaBrowser ...`; Emby sends
///   `Authorization: Emby UserId=..., ...` plus `X-Emby-Token`.
/// - Paths & query casing: owned by `MediaBrowserLibraryQueryDialect` and
///   `MediaBrowserLibraryRequestFactory`.
/// - Synthetic image URI schemes (`jellyfin://` vs `emby://`).
public struct MediaBrowserLibrary: Sendable {
    public let dialect: MediaBrowserLibraryQueryDialect
    private let requestFactory: MediaBrowserLibraryRequestFactory

    public static let jellyfin = MediaBrowserLibrary(dialect: .jellyfin)
    public static let emby = MediaBrowserLibrary(dialect: .emby)

    public static let gridItemFields = MediaBrowserLibraryFields.gridItem
    public static let fullItemFields = MediaBrowserLibraryFields.fullItem

    public init(dialect: MediaBrowserLibraryQueryDialect) {
        self.dialect = dialect
        self.requestFactory = MediaBrowserLibraryRequestFactory(dialect: dialect)
    }

    public func userViewsRequest(server: URL,
                                 token: String,
                                 identity: MediaBrowserClientIdentity,
                                 userId: String) throws -> URLRequest {
        try request(server: server,
                    shape: requestFactory.userViews(userId: userId),
                    token: token,
                    identity: identity,
                    userId: userId)
    }

    /// Count-only items request (`Limit=0`, no fields, images or user data): the response
    /// carries `TotalRecordCount` and no rows.
    public func itemCountRequest(server: URL,
                                 token: String,
                                 identity: MediaBrowserClientIdentity,
                                 userId: String,
                                 parentId: String?,
                                 recursive: Bool,
                                 nameStartsWith: String?,
                                 includeItemTypes: String) throws -> URLRequest {
        let shape = requestFactory.itemCount(userId: userId,
                                             parentId: parentId,
                                             recursive: recursive,
                                             nameStartsWith: nameStartsWith,
                                             includeItemTypes: includeItemTypes)
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func itemsRequest(server: URL,
                             token: String,
                             identity: MediaBrowserClientIdentity,
                             userId: String,
                             parentId: String? = nil,
                             recursive: Bool = false,
                             startIndex: Int? = nil,
                             limit: Int? = nil,
                             searchTerm: String? = nil,
                             nameStartsWith: String? = nil,
                             sortBy: String? = "SortName",
                             sortOrder: String? = "Ascending",
                             includeItemTypes: String = "Movie,Series,Season,Episode,Video",
                             fields: String = MediaBrowserLibraryFields.fullItem,
                             albumArtistIds: String? = nil,
                             artistIds: String? = nil,
                             filters: [String] = [],
                             browseQuery: LibraryBrowseQuery = .default) throws -> URLRequest {
        let combinedFilters = filters + browseQuery.mediaBrowserFilters
        let effectiveSortBy = browseQuery == .default ? sortBy : browseQuery.mediaBrowserSortBy
        let effectiveSortOrder = browseQuery == .default ? sortOrder : browseQuery.mediaBrowserSortOrder
        let shape = requestFactory.items(
            userId: userId,
            parentId: parentId,
            recursive: recursive,
            startIndex: startIndex,
            limit: limit,
            searchTerm: searchTerm,
            nameStartsWith: nameStartsWith,
            sortBy: effectiveSortBy,
            sortOrder: effectiveSortOrder,
            includeItemTypes: includeItemTypes,
            fields: fields,
            albumArtistIds: albumArtistIds,
            artistIds: artistIds,
            filters: combinedFilters
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func collectionsRequest(server: URL,
                                   token: String,
                                   identity: MediaBrowserClientIdentity,
                                   userId: String,
                                   parentId: String? = nil,
                                   startIndex: Int? = nil,
                                   limit: Int? = nil,
                                   fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        try itemsRequest(server: server,
                         token: token,
                         identity: identity,
                         userId: userId,
                         parentId: parentId,
                         recursive: true,
                         startIndex: startIndex,
                         limit: limit,
                         sortBy: "SortName",
                         sortOrder: "Ascending",
                         includeItemTypes: "BoxSet",
                         fields: fields)
    }

    public func collectionItemsRequest(server: URL,
                                       token: String,
                                       identity: MediaBrowserClientIdentity,
                                       userId: String,
                                       collectionId: String,
                                       startIndex: Int? = nil,
                                       limit: Int? = nil,
                                       fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        try itemsRequest(server: server,
                         token: token,
                         identity: identity,
                         userId: userId,
                         parentId: collectionId,
                         recursive: false,
                         startIndex: startIndex,
                         limit: limit,
                         sortBy: nil,
                         sortOrder: nil,
                         includeItemTypes: "Movie,Series,Season,Episode,Video,Trailer,BoxSet",
                         fields: fields)
    }

    public func localTrailersRequest(server: URL,
                                     token: String,
                                     identity: MediaBrowserClientIdentity,
                                     userId: String,
                                     itemId: String) throws -> URLRequest {
        try relatedItemsRequest(server: server,
                                token: token,
                                identity: identity,
                                userId: userId,
                                itemId: itemId,
                                relationPath: "LocalTrailers")
    }

    public func similarItemsRequest(server: URL,
                                    token: String,
                                    identity: MediaBrowserClientIdentity,
                                    userId: String,
                                    itemId: String,
                                    limit: Int = 20) throws -> URLRequest {
        let url = try MediaBrowserPlayback.trustedURL(
            server: server,
            path: "/Items/\(itemId)/Similar",
            queryItems: [
                dialect.queryItem(.userId, value: userId),
                dialect.queryItem(.limit, value: String(max(limit, 1))),
                dialect.queryItem(.fields, value: Self.gridItemFields),
                dialect.queryItem(.enableUserData, value: "true"),
                dialect.queryItem(.enableImages, value: "true"),
            ]
        )
        return get(url: url, token: token, identity: identity, userId: userId)
    }

    public func specialFeaturesRequest(server: URL,
                                       token: String,
                                       identity: MediaBrowserClientIdentity,
                                       userId: String,
                                       itemId: String) throws -> URLRequest {
        try relatedItemsRequest(server: server,
                                token: token,
                                identity: identity,
                                userId: userId,
                                itemId: itemId,
                                relationPath: "SpecialFeatures")
    }

    public func introsRequest(server: URL,
                              token: String,
                              identity: MediaBrowserClientIdentity,
                              userId: String,
                              itemId: String) throws -> URLRequest {
        try relatedItemsRequest(server: server,
                                token: token,
                                identity: identity,
                                userId: userId,
                                itemId: itemId,
                                relationPath: "Intros")
    }

    public func albumArtistsRequest(server: URL,
                                    token: String,
                                    identity: MediaBrowserClientIdentity,
                                    userId: String,
                                    parentId: String?,
                                    startIndex: Int? = nil,
                                    limit: Int? = nil,
                                    nameStartsWith: String? = nil,
                                    sortBy: String = "SortName",
                                    sortOrder: String = "Ascending",
                                    fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        let shape = requestFactory.albumArtists(
            userId: userId,
            parentId: parentId,
            startIndex: startIndex,
            limit: limit,
            nameStartsWith: nameStartsWith,
            sortBy: sortBy,
            sortOrder: sortOrder,
            fields: fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func playlistItemsRequest(server: URL,
                                     token: String,
                                     identity: MediaBrowserClientIdentity,
                                     userId: String,
                                     playlistId: String,
                                     startIndex: Int? = nil,
                                     limit: Int? = nil,
                                     fields: String = MediaBrowserMetadataFieldProfiles.playlist.fields) throws -> URLRequest {
        let shape = requestFactory.playlistItems(
            userId: userId,
            playlistId: playlistId,
            startIndex: startIndex,
            limit: limit,
            fields: fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func resumeItemsRequest(server: URL,
                                   token: String,
                                   identity: MediaBrowserClientIdentity,
                                   userId: String,
                                   parentId: String? = nil,
                                   startIndex: Int? = nil,
                                   limit: Int = 20) throws -> URLRequest {
        let shape = requestFactory.resumeItems(
            userId: userId,
            parentId: parentId,
            startIndex: startIndex,
            limit: limit,
            fields: MediaBrowserMetadataFieldProfiles.home.fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func nextUpRequest(server: URL,
                              token: String,
                              identity: MediaBrowserClientIdentity,
                              userId: String,
                              parentId: String? = nil,
                              startIndex: Int? = nil,
                              limit: Int = 20) throws -> URLRequest {
        let shape = requestFactory.nextUp(
            userId: userId,
            parentId: parentId,
            startIndex: startIndex,
            limit: limit,
            fields: MediaBrowserMetadataFieldProfiles.home.fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func latestItemsRequest(server: URL,
                                   token: String,
                                   identity: MediaBrowserClientIdentity,
                                   userId: String,
                                   parentId: String? = nil,
                                   includeItemTypes: String = "Movie,Episode,Video",
                                   limit: Int = 20,
                                   metadataProfile: MediaBrowserMetadataFieldProfile =
                                       MediaBrowserMetadataFieldProfiles.home) throws -> URLRequest {
        let shape = requestFactory.latestItems(
            userId: userId,
            parentId: parentId,
            includeItemTypes: includeItemTypes,
            limit: limit,
            fields: metadataProfile.fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func itemRequest(server: URL,
                            token: String,
                            identity: MediaBrowserClientIdentity,
                            userId: String,
                            itemId: String) throws -> URLRequest {
        let shape = requestFactory.item(
            userId: userId,
            itemId: itemId,
            fields: MediaBrowserMetadataFieldProfiles.item.fields
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func markPlayedRequest(server: URL,
                                  token: String,
                                  identity: MediaBrowserClientIdentity,
                                  userId: String,
                                  itemId: String,
                                  played: Bool) throws -> URLRequest {
        let shape = requestFactory.markPlayed(userId: userId, itemId: itemId, played: played)
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func textSubtitleRequest(server: URL,
                                    token: String,
                                    identity: MediaBrowserClientIdentity,
                                    userId: String? = nil,
                                    itemId: String,
                                    mediaSourceId: String,
                                    streamIndex: Int,
                                    format: String) throws -> URLRequest {
        let shape = requestFactory.textSubtitle(
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            streamIndex: streamIndex,
            format: format
        )
        let url = try MediaBrowserPlayback.trustedURL(server: server,
                                                      path: shape.path,
                                                      queryItems: shape.queryItems)
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.setValue(shape.accept, forHTTPHeaderField: "Accept")
        return req
    }

    public func audioStreamURL(server: URL,
                               identity: MediaBrowserClientIdentity,
                               userId: String,
                               itemId: String,
                               playSessionId: String,
                               maxStreamingBitrate: Int = 140_000_000) throws -> URL {
        let shape = requestFactory.audioStream(
            userId: userId,
            deviceId: identity.deviceId,
            itemId: itemId,
            maxStreamingBitrate: maxStreamingBitrate,
            containers: MediaBrowserAudioStreamFacts.directPlayContainers,
            playSessionId: playSessionId
        )
        return try MediaBrowserPlayback.trustedURL(server: server,
                                                   path: shape.path,
                                                   queryItems: shape.queryItems)
    }

    public func imageURL(server: URL,
                         itemId: String,
                         imageType: MediaBrowserImageType,
                         tag: String?,
                         width: Int? = nil,
                         height: Int? = nil) throws -> URL {
        let shape = requestFactory.image(
            itemId: itemId,
            imageType: imageType.rawValue,
            tag: tag,
            width: width,
            height: height
        )
        return try MediaBrowserPlayback.trustedURL(server: server,
                                                   path: shape.path,
                                                   queryItems: shape.queryItems)
    }

    public func chapterImageURL(server: URL,
                                itemId: String,
                                chapterIndex: Int,
                                tag: String?,
                                width: Int? = nil,
                                height: Int? = nil) throws -> URL {
        let shape = requestFactory.chapterImage(
            itemId: itemId,
            chapterIndex: chapterIndex,
            tag: tag,
            width: width,
            height: height
        )
        return try MediaBrowserPlayback.trustedURL(server: server,
                                                   path: shape.path,
                                                   queryItems: shape.queryItems)
    }

    public func activeEncodingStopRequest(server: URL,
                                          token: String,
                                          identity: MediaBrowserClientIdentity,
                                          userId: String? = nil,
                                          deviceId: String,
                                          playSessionId: String) throws -> URLRequest {
        let shape = requestFactory.activeEncodingStop(
            deviceId: deviceId,
            playSessionId: playSessionId
        )
        return try request(server: server, shape: shape, token: token, identity: identity, userId: userId)
    }

    public func authenticatedRequest(url: URL,
                                     token: String,
                                     identity: MediaBrowserClientIdentity,
                                     userId: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        switch dialect {
        case .jellyfin:
            req.setValue(JellyfinAuth.authorizationHeader(identity: identity, token: token),
                         forHTTPHeaderField: "Authorization")
        case .emby:
            EmbyAuth.applyAuth(to: &req, identity: identity, userId: userId, token: token)
        }
        return req
    }

    public func posterRequest(syntheticRef ref: String?,
                              server: URL,
                              token: String,
                              identity: MediaBrowserClientIdentity,
                              userId: String? = nil,
                              width: Int = 400,
                              height: Int = 600) throws -> URLRequest? {
        guard let parsed = MediaBrowserSyntheticImageRef.parse(ref, scheme: dialect.syntheticScheme) else {
            return nil
        }
        let url = try imageURL(server: server,
                               itemId: parsed.itemId,
                               imageType: parsed.type,
                               tag: parsed.tag,
                               width: width,
                               height: height)
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.setValue("image/jpeg,*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public func chapterImageRequest(syntheticRef ref: String?,
                                    server: URL,
                                    token: String,
                                    identity: MediaBrowserClientIdentity,
                                    userId: String? = nil,
                                    width: Int = 480,
                                    height: Int = 270) throws -> URLRequest? {
        guard let parsed = MediaBrowserSyntheticChapterImageRef.parse(ref, scheme: dialect.syntheticScheme) else {
            return nil
        }
        let url = try chapterImageURL(server: server,
                                      itemId: parsed.itemId,
                                      chapterIndex: parsed.index,
                                      tag: parsed.tag,
                                      width: width,
                                      height: height)
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.setValue("image/jpeg,*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public func chapterImageRequestURL(syntheticRef ref: String?,
                                       server: URL,
                                       width: Int = 480,
                                       height: Int = 270) throws -> URL? {
        guard let parsed = MediaBrowserSyntheticChapterImageRef.parse(ref, scheme: dialect.syntheticScheme) else {
            return nil
        }
        return try chapterImageURL(server: server,
                                   itemId: parsed.itemId,
                                   chapterIndex: parsed.index,
                                   tag: parsed.tag,
                                   width: width,
                                   height: height)
    }

    private func relatedItemsRequest(server: URL,
                                     token: String,
                                     identity: MediaBrowserClientIdentity,
                                     userId: String,
                                     itemId: String,
                                     relationPath: String) throws -> URLRequest {
        var query: [URLQueryItem] = []
        let path: String
        if dialect.includesUserIDInRootQuery {
            path = "/Items/\(itemId)/\(relationPath)"
            query.append(dialect.queryItem(.userId, value: userId))
        } else {
            path = "/Users/\(userId)/Items/\(itemId)/\(relationPath)"
        }
        query.append(contentsOf: [
            dialect.queryItem(.fields, value: MediaBrowserMetadataFieldProfiles.relatedMedia.fields),
            dialect.queryItem(.enableUserData, value: "true"),
            dialect.queryItem(.enableImages, value: "true"),
        ])
        let url = try MediaBrowserPlayback.trustedURL(server: server, path: path, queryItems: query)
        return get(url: url, token: token, identity: identity, userId: userId)
    }

    private func request(server: URL,
                         shape: MediaBrowserLibraryRequestShape,
                         token: String,
                         identity: MediaBrowserClientIdentity,
                         userId: String? = nil) throws -> URLRequest {
        let url = try MediaBrowserPlayback.trustedURL(server: server,
                                                      path: shape.path,
                                                      queryItems: shape.queryItems)
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.httpMethod = shape.httpMethod
        if let accept = shape.accept {
            req.setValue(accept, forHTTPHeaderField: "Accept")
        }
        return req
    }

    private func get(url: URL,
                     token: String,
                     identity: MediaBrowserClientIdentity,
                     userId: String? = nil) -> URLRequest {
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.httpMethod = "GET"
        return req
    }
}

public extension MediaBrowserLibraryQueryDialect {
    var syntheticScheme: String {
        switch self {
        case .jellyfin: JellyfinFlavor.syntheticScheme
        case .emby: EmbyFlavor.syntheticScheme
        }
    }
}
