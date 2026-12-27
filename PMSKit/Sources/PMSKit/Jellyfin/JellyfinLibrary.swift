import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum JellyfinLibrary {
    private static let shared = MediaBrowserLibrary.jellyfin

    public static let gridItemFields = MediaBrowserLibraryFields.gridItem
    public static let fullItemFields = MediaBrowserLibraryFields.fullItem

    public static func userViewsRequest(server: URL,
                                        token: String,
                                        identity: JellyfinClientIdentity,
                                        userId: String) throws -> URLRequest {
        try shared.userViewsRequest(server: server, token: token, identity: identity, userId: userId)
    }

    public static func itemCountRequest(server: URL,
                                        token: String,
                                        identity: JellyfinClientIdentity,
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
                                    identity: JellyfinClientIdentity,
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
                                          identity: JellyfinClientIdentity,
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
                                              identity: JellyfinClientIdentity,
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
                                            identity: JellyfinClientIdentity,
                                            userId: String,
                                            itemId: String) throws -> URLRequest {
        try shared.localTrailersRequest(server: server, token: token, identity: identity,
                                        userId: userId, itemId: itemId)
    }

    public static func similarItemsRequest(server: URL,
                                           token: String,
                                           identity: JellyfinClientIdentity,
                                           userId: String,
                                           itemId: String,
                                           limit: Int = 20) throws -> URLRequest {
        try shared.similarItemsRequest(server: server, token: token, identity: identity,
                                       userId: userId, itemId: itemId, limit: limit)
    }

    public static func specialFeaturesRequest(server: URL,
                                              token: String,
                                              identity: JellyfinClientIdentity,
                                              userId: String,
                                              itemId: String) throws -> URLRequest {
        try shared.specialFeaturesRequest(server: server, token: token, identity: identity,
                                          userId: userId, itemId: itemId)
    }

    public static func introsRequest(server: URL,
                                     token: String,
                                     identity: JellyfinClientIdentity,
                                     userId: String,
                                     itemId: String) throws -> URLRequest {
        try shared.introsRequest(server: server, token: token, identity: identity,
                                 userId: userId, itemId: itemId)
    }

    public static func albumArtistsRequest(server: URL,
                                           token: String,
                                           identity: JellyfinClientIdentity,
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
                                            identity: JellyfinClientIdentity,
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
                                          identity: JellyfinClientIdentity,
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
                                     identity: JellyfinClientIdentity,
                                     userId: String,
                                     parentId: String? = nil,
                                     startIndex: Int? = nil,
                                     limit: Int = 20) throws -> URLRequest {
        try shared.nextUpRequest(server: server, token: token, identity: identity, userId: userId,
                                 parentId: parentId, startIndex: startIndex, limit: limit)
    }

    public static func latestItemsRequest(server: URL,
                                          token: String,
                                          identity: JellyfinClientIdentity,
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
                                   identity: JellyfinClientIdentity,
                                   userId: String,
                                   itemId: String) throws -> URLRequest {
        try shared.itemRequest(server: server, token: token, identity: identity,
                               userId: userId, itemId: itemId)
    }

    public static func markPlayedRequest(server: URL,
                                         token: String,
                                         identity: JellyfinClientIdentity,
                                         userId: String,
                                         itemId: String,
                                         played: Bool) throws -> URLRequest {
        try shared.markPlayedRequest(server: server, token: token, identity: identity,
                                     userId: userId, itemId: itemId, played: played)
    }

    public static func downloadRequest(server: URL,
                                       token: String,
                                       identity: JellyfinClientIdentity,
                                       itemId: String,
                                       mediaSourceId: String?,
                                       container: String?) throws -> URLRequest {
        let cleanContainer = (MediaBrowserDownloadContainer.token(container) ?? "mp4")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let ext = cleanContainer.isEmpty ? "mp4" : cleanContainer
        var query = [
            URLQueryItem(name: "static", value: "true"),
            URLQueryItem(name: "deviceId", value: identity.deviceId),
        ]
        if let mediaSourceId, !mediaSourceId.isEmpty {
            query.append(URLQueryItem(name: "mediaSourceId", value: mediaSourceId))
        }
        let built = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/Videos/\(itemId)/stream.\(ext)", queryItems: query)
        var req = authenticatedRequest(url: built, token: token, identity: identity)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public static func textSubtitleRequest(server: URL,
                                           token: String,
                                           identity: JellyfinClientIdentity,
                                           itemId: String,
                                           mediaSourceId: String,
                                           streamIndex: Int,
                                           format: String) throws -> URLRequest {
        try shared.textSubtitleRequest(server: server, token: token, identity: identity,
                                       itemId: itemId, mediaSourceId: mediaSourceId,
                                       streamIndex: streamIndex, format: format)
    }

    public static func transcodedDownloadRequest(server: URL,
                                                 token: String,
                                                 identity: JellyfinClientIdentity,
                                                 itemId: String,
                                                 mediaSourceId: String?,
                                                 playSessionId: String? = nil,
                                                 maxVideoBitrate: Int,
                                                 maxWidth: Int?,
                                                 maxHeight: Int?,
                                                 audioStreamIndex: Int? = nil) throws -> URLRequest {
        var query = [
            URLQueryItem(name: "static", value: "false"),
            URLQueryItem(name: "container", value: "mp4"),
            URLQueryItem(name: "videoCodec", value: "h264"),
            URLQueryItem(name: "audioCodec", value: "aac"),
            URLQueryItem(name: "videoBitRate", value: String(maxVideoBitrate)),
            URLQueryItem(name: "audioBitRate", value: "192000"),
            URLQueryItem(name: "maxAudioChannels", value: "6"),
            URLQueryItem(name: "allowVideoStreamCopy", value: "false"),
            URLQueryItem(name: "allowAudioStreamCopy", value: "false"),
            URLQueryItem(name: "enableAutoStreamCopy", value: "false"),
            URLQueryItem(name: "breakOnNonKeyFrames", value: "false"),
            URLQueryItem(name: "deviceId", value: identity.deviceId),
        ]
        if let playSessionId, !playSessionId.isEmpty {
            query.append(URLQueryItem(name: "playSessionId", value: playSessionId))
        }
        if let mediaSourceId, !mediaSourceId.isEmpty {
            query.append(URLQueryItem(name: "mediaSourceId", value: mediaSourceId))
        }
        if let audioStreamIndex, audioStreamIndex >= 0 {
            query.append(URLQueryItem(name: "AudioStreamIndex", value: String(audioStreamIndex)))
        }
        if let maxWidth {
            query.append(URLQueryItem(name: "maxWidth", value: String(maxWidth)))
        }
        if let maxHeight {
            query.append(URLQueryItem(name: "maxHeight", value: String(maxHeight)))
        }
        let built = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/Videos/\(itemId)/stream.mp4", queryItems: query)
        var req = authenticatedRequest(url: built, token: token, identity: identity)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    /// #83 "Original quality (compatible)" remux download request (Jellyfin).
    public static func compatibleRemuxDownloadRequest(server: URL,
                                                      token: String,
                                                      identity: JellyfinClientIdentity,
                                                      itemId: String,
                                                      mediaSourceId: String?,
                                                      videoCodec: String,
                                                      audioCodec: String? = nil,
                                                      copyAudio: Bool,
                                                      playSessionId: String? = nil,
                                                      audioStreamIndex: Int? = nil) throws -> URLRequest {
        let videoCodecList = videoCodec == "h264" ? "h264" : "\(videoCodec),h264"
        let audioCodecList = DownloadAudioCodecList.forRemux(sourceAudioCodec: audioCodec,
                                                             copyAudio: copyAudio)
        var query = [
            URLQueryItem(name: "static", value: "false"),
            URLQueryItem(name: "container", value: "mp4"),
            URLQueryItem(name: "videoCodec", value: videoCodecList),
            URLQueryItem(name: "audioCodec", value: audioCodecList),
            URLQueryItem(name: "audioBitRate", value: "192000"),
            URLQueryItem(name: "allowVideoStreamCopy", value: "true"),
            URLQueryItem(name: "allowAudioStreamCopy", value: copyAudio ? "true" : "false"),
            URLQueryItem(name: "enableAutoStreamCopy", value: "true"),
            URLQueryItem(name: "breakOnNonKeyFrames", value: "false"),
            URLQueryItem(name: "deviceId", value: identity.deviceId),
        ]
        if let playSessionId, !playSessionId.isEmpty {
            query.append(URLQueryItem(name: "playSessionId", value: playSessionId))
        }
        if let mediaSourceId, !mediaSourceId.isEmpty {
            query.append(URLQueryItem(name: "mediaSourceId", value: mediaSourceId))
        }
        if let audioStreamIndex, audioStreamIndex >= 0 {
            query.append(URLQueryItem(name: "AudioStreamIndex", value: String(audioStreamIndex)))
        }
        let built = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/Videos/\(itemId)/stream.mp4", queryItems: query)
        var req = authenticatedRequest(url: built, token: token, identity: identity)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public static func audioStreamURL(server: URL,
                                      identity: JellyfinClientIdentity,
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
                                imageType: JellyfinImageType,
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

    public static func trickPlayPlaylistRequest(server: URL,
                                                token: String,
                                                identity: JellyfinClientIdentity,
                                                itemId: String,
                                                mediaSourceId: String,
                                                width: Int = 320) throws -> URLRequest {
        let url = try MediaBrowserPlayback.trustedURL(
            server: server,
            path: "/Videos/\(itemId)/Trickplay/\(width)/tiles.m3u8",
            queryItems: [URLQueryItem(name: "MediaSourceId", value: mediaSourceId)]
        )
        var req = authenticatedRequest(url: url, token: token, identity: identity)
        req.setValue("application/x-mpegURL,application/vnd.apple.mpegurl,*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public static func trickPlayTileRequest(server: URL,
                                            token: String,
                                            identity: JellyfinClientIdentity,
                                            itemId: String,
                                            mediaSourceId: String,
                                            width: Int = 320,
                                            tileURI: String) throws -> URLRequest {
        let basePath = "/Videos/\(itemId)/Trickplay/\(width)/"
        let rawURLString: String
        if let absolute = URL(string: tileURI), absolute.scheme != nil {
            rawURLString = absolute.absoluteString
        } else {
            rawURLString = basePath + tileURI
        }
        guard let rawURL = MediaBrowserURL.joinTrustedServerURL(server: server, pathOrURLString: rawURLString) else {
            throw MediaBrowserPlaybackError.invalidURL
        }
        guard var comps = URLComponents(url: rawURL, resolvingAgainstBaseURL: false) else {
            throw MediaBrowserPlaybackError.invalidURL
        }
        // Jellyfin playlists often include ApiKey in tile URIs. Drop it and use the normal
        // MediaBrowser auth header instead so secrets do not linger in app-visible URLs.
        var query = comps.queryItems ?? []
        query.removeAll { $0.name.caseInsensitiveCompare("ApiKey") == .orderedSame }
        if !query.contains(where: { $0.name.caseInsensitiveCompare("MediaSourceId") == .orderedSame }) {
            query.append(URLQueryItem(name: "MediaSourceId", value: mediaSourceId))
        }
        comps.queryItems = query.isEmpty ? nil : query
        guard let url = comps.url else { throw MediaBrowserPlaybackError.invalidURL }
        var req = authenticatedRequest(url: url, token: token, identity: identity)
        req.setValue("image/jpeg,*/*", forHTTPHeaderField: "Accept")
        return req
    }

    public static func activeEncodingStopRequest(server: URL,
                                                 token: String,
                                                 identity: JellyfinClientIdentity,
                                                 deviceId: String,
                                                 playSessionId: String) throws -> URLRequest {
        try shared.activeEncodingStopRequest(server: server, token: token, identity: identity,
                                             deviceId: deviceId, playSessionId: playSessionId)
    }

    public static func authenticatedRequest(url: URL, token: String, identity: JellyfinClientIdentity) -> URLRequest {
        shared.authenticatedRequest(url: url, token: token, identity: identity)
    }
}
