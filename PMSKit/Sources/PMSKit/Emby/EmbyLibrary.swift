import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum EmbyLibrary {
    private static let shared = MediaBrowserLibrary.emby

    public static let gridItemFields = MediaBrowserLibraryFields.gridItem
    public static let fullItemFields = MediaBrowserLibraryFields.fullItem

    /// `GET /Users/{UserId}/Views` — the user's libraries/views.
    public static func userViewsRequest(server: URL,
                                        token: String,
                                        identity: EmbyClientIdentity,
                                        userId: String) throws -> URLRequest {
        try shared.userViewsRequest(server: server, token: token, identity: identity, userId: userId)
    }

    public static func itemCountRequest(server: URL,
                                        token: String,
                                        identity: EmbyClientIdentity,
                                        userId: String,
                                        parentId: String?,
                                        recursive: Bool,
                                        nameStartsWith: String?,
                                        includeItemTypes: String) throws -> URLRequest {
        try shared.itemCountRequest(server: server, token: token, identity: identity,
                                    userId: userId, parentId: parentId, recursive: recursive,
                                    nameStartsWith: nameStartsWith,
                                    includeItemTypes: includeItemTypes)
    }

    public static func itemsRequest(server: URL,
                                    token: String,
                                    identity: EmbyClientIdentity,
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
                                    fields: String = fullItemFields,
                                    albumArtistIds: String? = nil,
                                    artistIds: String? = nil,
                                    filters: [String] = [],
                                    browseQuery: LibraryBrowseQuery = .default) throws -> URLRequest {
        try shared.itemsRequest(server: server, token: token, identity: identity, userId: userId,
                                parentId: parentId, recursive: recursive, startIndex: startIndex,
                                limit: limit, searchTerm: searchTerm,
                                nameStartsWith: nameStartsWith, sortBy: sortBy,
                                sortOrder: sortOrder, includeItemTypes: includeItemTypes,
                                fields: fields, albumArtistIds: albumArtistIds,
                                artistIds: artistIds, filters: filters, browseQuery: browseQuery)
    }

    public static func collectionsRequest(server: URL,
                                          token: String,
                                          identity: EmbyClientIdentity,
                                          userId: String,
                                          parentId: String? = nil,
                                          startIndex: Int? = nil,
                                          limit: Int? = nil,
                                          fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        try shared.collectionsRequest(server: server, token: token, identity: identity,
                                      userId: userId, parentId: parentId, startIndex: startIndex,
                                      limit: limit, fields: fields)
    }

    public static func collectionItemsRequest(server: URL,
                                              token: String,
                                              identity: EmbyClientIdentity,
                                              userId: String,
                                              collectionId: String,
                                              startIndex: Int? = nil,
                                              limit: Int? = nil,
                                              fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        try shared.collectionItemsRequest(server: server, token: token, identity: identity,
                                          userId: userId, collectionId: collectionId,
                                          startIndex: startIndex, limit: limit, fields: fields)
    }

    public static func localTrailersRequest(server: URL,
                                            token: String,
                                            identity: EmbyClientIdentity,
                                            userId: String,
                                            itemId: String) throws -> URLRequest {
        try shared.localTrailersRequest(server: server, token: token, identity: identity,
                                        userId: userId, itemId: itemId)
    }

    public static func similarItemsRequest(server: URL,
                                           token: String,
                                           identity: EmbyClientIdentity,
                                           userId: String,
                                           itemId: String,
                                           limit: Int = 20) throws -> URLRequest {
        try shared.similarItemsRequest(server: server, token: token, identity: identity,
                                       userId: userId, itemId: itemId, limit: limit)
    }

    public static func specialFeaturesRequest(server: URL,
                                              token: String,
                                              identity: EmbyClientIdentity,
                                              userId: String,
                                              itemId: String) throws -> URLRequest {
        try shared.specialFeaturesRequest(server: server, token: token, identity: identity,
                                          userId: userId, itemId: itemId)
    }

    public static func introsRequest(server: URL,
                                     token: String,
                                     identity: EmbyClientIdentity,
                                     userId: String,
                                     itemId: String) throws -> URLRequest {
        try shared.introsRequest(server: server, token: token, identity: identity,
                                 userId: userId, itemId: itemId)
    }

    public static func albumArtistsRequest(server: URL,
                                           token: String,
                                           identity: EmbyClientIdentity,
                                           userId: String,
                                           parentId: String?,
                                           startIndex: Int? = nil,
                                           limit: Int? = nil,
                                           nameStartsWith: String? = nil,
                                           sortBy: String = "SortName",
                                           sortOrder: String = "Ascending",
                                           fields: String = MediaBrowserMetadataFieldProfiles.grid.fields) throws -> URLRequest {
        try shared.albumArtistsRequest(server: server, token: token, identity: identity,
                                       userId: userId, parentId: parentId, startIndex: startIndex,
                                       limit: limit, nameStartsWith: nameStartsWith,
                                       sortBy: sortBy, sortOrder: sortOrder, fields: fields)
    }

    public static func playlistItemsRequest(server: URL,
                                            token: String,
                                            identity: EmbyClientIdentity,
                                            userId: String,
                                            playlistId: String,
                                            startIndex: Int? = nil,
                                            limit: Int? = nil,
                                            fields: String = MediaBrowserMetadataFieldProfiles.playlist.fields) throws -> URLRequest {
        try shared.playlistItemsRequest(server: server, token: token, identity: identity,
                                        userId: userId, playlistId: playlistId,
                                        startIndex: startIndex, limit: limit, fields: fields)
    }

    public static func resumeItemsRequest(server: URL,
                                          token: String,
                                          identity: EmbyClientIdentity,
                                          userId: String,
                                          parentId: String? = nil,
                                          startIndex: Int? = nil,
                                          limit: Int = 20) throws -> URLRequest {
        try shared.resumeItemsRequest(server: server, token: token, identity: identity,
                                      userId: userId, parentId: parentId, startIndex: startIndex,
                                      limit: limit)
    }

    public static func nextUpRequest(server: URL,
                                     token: String,
                                     identity: EmbyClientIdentity,
                                     userId: String,
                                     parentId: String? = nil,
                                     startIndex: Int? = nil,
                                     limit: Int = 20) throws -> URLRequest {
        try shared.nextUpRequest(server: server, token: token, identity: identity, userId: userId,
                                 parentId: parentId, startIndex: startIndex, limit: limit)
    }

    public static func latestItemsRequest(server: URL,
                                          token: String,
                                          identity: EmbyClientIdentity,
                                          userId: String,
                                          parentId: String? = nil,
                                          includeItemTypes: String = "Movie,Episode,Video",
                                          limit: Int = 20,
                                          metadataProfile: MediaBrowserMetadataFieldProfile =
                                              MediaBrowserMetadataFieldProfiles.home) throws -> URLRequest {
        try shared.latestItemsRequest(server: server, token: token, identity: identity,
                                      userId: userId, parentId: parentId,
                                      includeItemTypes: includeItemTypes, limit: limit,
                                      metadataProfile: metadataProfile)
    }

    public static func itemRequest(server: URL,
                                   token: String,
                                   identity: EmbyClientIdentity,
                                   userId: String,
                                   itemId: String) throws -> URLRequest {
        try shared.itemRequest(server: server, token: token, identity: identity,
                               userId: userId, itemId: itemId)
    }

    public static func markPlayedRequest(server: URL,
                                         token: String,
                                         identity: EmbyClientIdentity,
                                         userId: String,
                                         itemId: String,
                                         played: Bool) throws -> URLRequest {
        try shared.markPlayedRequest(server: server, token: token, identity: identity,
                                     userId: userId, itemId: itemId, played: played)
    }

    /// `GET /Videos/{itemId}/stream.{container}?static=true&MediaSourceId=..&DeviceId=..`
    ///
    /// The static ORIGINAL download — byte-for-byte source file, no server encoding. Validated
    /// live: HTTP 206, range-RESUMABLE, with a real Content-Length. Only offer this when the
    /// negotiated download PlaybackInfo says `SupportsDirectPlay == true` AND the container is
    /// locally playable (mp4/m4v/mov). Auth rides in the header.
    public static func downloadOriginalRequest(server: URL,
                                               token: String,
                                               identity: EmbyClientIdentity,
                                               userId: String,
                                               itemId: String,
                                               mediaSourceId: String?,
                                               container: String?) throws -> URLRequest {
        let cleanContainer = MediaBrowserDownloadContainer.token(container) ?? "mp4"
        let ext = cleanContainer
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let safeExt = ext.isEmpty ? "mp4" : ext
        var query = [
            URLQueryItem(name: "static", value: "true"),
            URLQueryItem(name: "DeviceId", value: identity.deviceId),
        ]
        if let mediaSourceId, !mediaSourceId.isEmpty {
            query.append(URLQueryItem(name: "MediaSourceId", value: mediaSourceId))
        }
        let url = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/Videos/\(itemId)/stream.\(safeExt)", queryItems: query)
        var req = authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public static func textSubtitleRequest(server: URL,
                                           token: String,
                                           identity: EmbyClientIdentity,
                                           userId: String,
                                           itemId: String,
                                           mediaSourceId: String,
                                           streamIndex: Int,
                                           format: String) throws -> URLRequest {
        try shared.textSubtitleRequest(server: server, token: token, identity: identity,
                                       userId: userId, itemId: itemId, mediaSourceId: mediaSourceId,
                                       streamIndex: streamIndex, format: format)
    }

    /// Single-file transcoded-download request as an explicit static `stream.mp4` URL with
    /// forced h264/aac, carrying the `PlaySessionId` minted by download PlaybackInfo.
    public static func transcodedDownloadRequest(server: URL,
                                                 token: String,
                                                 identity: EmbyClientIdentity,
                                                 userId: String,
                                                 itemId: String,
                                                 mediaSourceId: String,
                                                 playSessionId: String,
                                                 videoBitrate: Int,
                                                 audioBitrate: Int,
                                                 audioStreamIndex: Int? = nil) throws -> URLRequest {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "Static", value: "false"),
            URLQueryItem(name: "Container", value: "mp4"),
            URLQueryItem(name: "VideoCodec", value: "h264"),
            URLQueryItem(name: "AudioCodec", value: "aac"),
            URLQueryItem(name: "VideoBitrate", value: String(videoBitrate)),
            URLQueryItem(name: "AudioBitrate", value: String(audioBitrate)),
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: identity.deviceId),
            URLQueryItem(name: "api_key", value: token),
        ]
        if let audioStreamIndex, audioStreamIndex >= 0 {
            query.append(URLQueryItem(name: "AudioStreamIndex", value: String(audioStreamIndex)))
        }
        let url = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/videos/\(itemId)/stream.mp4", queryItems: query)
        var req = URLRequest(url: url)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue(EmbyAuth.authorizationHeader(identity: identity, userId: userId, token: token),
                     forHTTPHeaderField: "Authorization")
        return req
    }

    /// #83 "Original quality (compatible)" remux download request (Emby).
    public static func compatibleRemuxDownloadRequest(server: URL,
                                                      token: String,
                                                      identity: EmbyClientIdentity,
                                                      userId: String,
                                                      itemId: String,
                                                      mediaSourceId: String,
                                                      playSessionId: String,
                                                      videoCodec: String,
                                                      audioCodec: String? = nil,
                                                      copyAudio: Bool,
                                                      audioBitrate: Int,
                                                      audioStreamIndex: Int? = nil) throws -> URLRequest {
        let videoCodecList = videoCodec == "h264" ? "h264" : "\(videoCodec),h264"
        let audioCodecList = DownloadAudioCodecList.forRemux(sourceAudioCodec: audioCodec,
                                                             copyAudio: copyAudio)
        var query: [URLQueryItem] = [
            URLQueryItem(name: "Static", value: "false"),
            URLQueryItem(name: "Container", value: "mp4"),
            URLQueryItem(name: "VideoCodec", value: videoCodecList),
            URLQueryItem(name: "AudioCodec", value: audioCodecList),
            URLQueryItem(name: "AudioBitrate", value: String(audioBitrate)),
            URLQueryItem(name: "AllowVideoStreamCopy", value: "true"),
            URLQueryItem(name: "AllowAudioStreamCopy", value: copyAudio ? "true" : "false"),
            URLQueryItem(name: "EnableAutoStreamCopy", value: "true"),
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: identity.deviceId),
            URLQueryItem(name: "api_key", value: token),
        ]
        if let audioStreamIndex, audioStreamIndex >= 0 {
            query.append(URLQueryItem(name: "AudioStreamIndex", value: String(audioStreamIndex)))
        }
        let url = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/videos/\(itemId)/stream.mp4", queryItems: query)
        var req = URLRequest(url: url)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue(EmbyAuth.authorizationHeader(identity: identity, userId: userId, token: token),
                     forHTTPHeaderField: "Authorization")
        return req
    }

    public static func audioStreamURL(server: URL,
                                      identity: EmbyClientIdentity,
                                      userId: String,
                                      itemId: String,
                                      playSessionId: String,
                                      maxStreamingBitrate: Int = 140_000_000) throws -> URL {
        try shared.audioStreamURL(server: server, identity: identity, userId: userId,
                                  itemId: itemId, playSessionId: playSessionId,
                                  maxStreamingBitrate: maxStreamingBitrate)
    }

    public static func imageURL(server: URL,
                                itemId: String,
                                imageType: EmbyImageType,
                                tag: String?,
                                width: Int? = nil,
                                height: Int? = nil) throws -> URL {
        try shared.imageURL(server: server, itemId: itemId, imageType: imageType,
                            tag: tag, width: width, height: height)
    }

    public static func chapterImageURL(server: URL,
                                       itemId: String,
                                       chapterIndex: Int,
                                       tag: String?,
                                       width: Int? = nil,
                                       height: Int? = nil) throws -> URL {
        try shared.chapterImageURL(server: server, itemId: itemId, chapterIndex: chapterIndex,
                                   tag: tag, width: width, height: height)
    }

    public static func activeEncodingStopRequest(server: URL,
                                                 token: String,
                                                 identity: EmbyClientIdentity,
                                                 userId: String,
                                                 deviceId: String,
                                                 playSessionId: String) throws -> URLRequest {
        try shared.activeEncodingStopRequest(server: server, token: token, identity: identity,
                                             userId: userId, deviceId: deviceId,
                                             playSessionId: playSessionId)
    }

    public static func authenticatedRequest(url: URL,
                                            token: String,
                                            identity: EmbyClientIdentity,
                                            userId: String? = nil) -> URLRequest {
        shared.authenticatedRequest(url: url, token: token, identity: identity, userId: userId)
    }
}
