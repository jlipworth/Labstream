import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum JellyfinPlayback {
    public static func playbackInfoRequest(server: URL,
                                           token: String,
                                           identity: JellyfinClientIdentity,
                                           itemId: String,
                                           userId: String,
                                           mediaSourceId: String? = nil,
                                           startTimeTicks: Int? = nil,
                                           maxStreamingBitrate: Int,
                                           audioStreamIndex: Int? = nil,
                                           subtitleStreamIndex: Int? = nil,
                                           forcePlaybackTranscode: Bool = false,
                                           advertiseDolbyVision: Bool = false) throws -> URLRequest {
        // forcePlaybackTranscode (GH #196 DV P5 guard): close every lane that would copy
        // the video bitstream so the server must mint a tone-mapped video transcode.
        // Audio copy stays permitted — only the video samples are the hazard.
        var body: [String: Any] = [
            "UserId": userId,
            "MaxStreamingBitrate": maxStreamingBitrate,
            "EnableDirectPlay": !forcePlaybackTranscode,
            "EnableDirectStream": !forcePlaybackTranscode,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": !forcePlaybackTranscode,
            "AllowAudioStreamCopy": true,
            "AutoOpenLiveStream": false,
            "DeviceProfile": streamingDeviceProfile(maxStreamingBitrate: maxStreamingBitrate,
                                                   advertiseDolbyVision: advertiseDolbyVision,
                                                   subtitlesInManifest: subtitleStreamIndex != -1),
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let startTimeTicks { body["StartTimeTicks"] = startTimeTicks }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }
        if let subtitleStreamIndex { body["SubtitleStreamIndex"] = subtitleStreamIndex }

        return try MediaBrowserPlayback.postJSONRequest(
            dialect: .jellyfin,
            server: server,
            path: "/Items/\(itemId)/PlaybackInfo",
            token: token,
            identity: identity,
            body: body
        )
    }

    /// `POST /Items/{Id}/PlaybackInfo` for the #83 "Original quality (compatible)" offline lane.
    public static func downloadPlaybackInfoRequest(server: URL,
                                                   token: String,
                                                   identity: JellyfinClientIdentity,
                                                   itemId: String,
                                                   userId: String,
                                                   mediaSourceId: String? = nil,
                                                   maxStaticBitrate: Int,
                                                   audioStreamIndex: Int? = nil) throws -> URLRequest {
        var body: [String: Any] = [
            "UserId": userId,
            "MaxStaticBitrate": maxStaticBitrate,
            "MaxStreamingBitrate": maxStaticBitrate,
            "EnableDirectPlay": true,
            "EnableDirectStream": true,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": true,
            "AllowAudioStreamCopy": true,
            "AutoOpenLiveStream": true,
            "DeviceProfile": compatibleRemuxDownloadDeviceProfile(maxStaticBitrate: maxStaticBitrate),
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }

        return try MediaBrowserPlayback.postJSONRequest(
            dialect: .jellyfin,
            server: server,
            path: "/Items/\(itemId)/PlaybackInfo",
            token: token,
            identity: identity,
            body: body
        )
    }

    /// Distill a download/remux PlaybackInfo response into the typed verdict used by the offline
    /// compatible-remux lane.
    public static func downloadDecision(response: JellyfinPlaybackInfoResponse,
                                        preferredMediaSourceId: String? = nil,
                                        audioStreamIndex: Int? = nil) throws -> JellyfinDownloadPlaybackDecision {
        try MediaBrowserPlayback.downloadDecision(response: response,
                                                  preferredMediaSourceId: preferredMediaSourceId,
                                                  audioStreamIndex: audioStreamIndex,
                                                  preferDirectStream: true)
    }

    public static func resolveMediaBrowserStream(response: JellyfinPlaybackInfoResponse,
                                                 server: URL,
                                                 identity: JellyfinClientIdentity,
                                                 token: String,
                                                 itemId: String,
                                                 preferredMediaSourceId: String? = nil,
                                                 startTimeTicks: Int? = nil,
                                                 maxVideoBitrate: Int? = nil,
                                                 maxWidth: Int? = nil,
                                                 maxHeight: Int? = nil,
                                                 audioBitrate: Int? = nil,
                                                 audioStreamIndex: Int? = nil,
                                                 subtitleStreamIndex: Int? = nil) throws -> MediaBrowserPlaybackOpenResult {
        let selected = try MediaBrowserPlayback.validateSelection(
            response: response,
            preferredMediaSourceId: preferredMediaSourceId,
            choose: MediaBrowserPlayback.chooseSource
        )
        let playSessionId = selected.playSessionId
        let source = selected.source
        let mediaSourceId = selected.mediaSourceId

        if let transcodingURL = source.transcodingURL, !transcodingURL.isEmpty {
            let resolvedAudioStreamIndex = audioStreamIndex ??
                (audioBitrate == nil ? nil : source.mediaStreams.preferredCompatibleAudioStreamIndexForCappedTranscode())
            // Keep Jellyfin's generated HLS session URL intact. AVFoundation does not reliably
            // propagate custom HTTP headers from the master playlist request to child playlists
            // and segments.
            let rawURL = try jellyfinURL(server: server, pathOrURLString: transcodingURL)
            let url = try appendTranscodeOverrides(to: rawURL,
                                                   startTimeTicks: startTimeTicks,
                                                   maxVideoBitrate: maxVideoBitrate,
                                                   maxWidth: maxWidth,
                                                   maxHeight: maxHeight,
                                                   audioBitrate: audioBitrate,
                                                   audioStreamIndex: resolvedAudioStreamIndex,
                                                   subtitleStreamIndex: subtitleStreamIndex)
            return MediaBrowserPlaybackOpenResult(
                url: url,
                playSessionId: playSessionId,
                mediaSourceId: mediaSourceId,
                playMethod: .transcode,
                requiredHTTPHeaders: streamHeaders(for: source, token: token, identity: identity),
                sourceMetadata: source.playbackSourceMetadata(audioStreamIndex: resolvedAudioStreamIndex),
                usesServerEncoding: true,
                transcodeReasons: source.transcodeReasons)
        }

        guard source.supportsDirectPlay || source.supportsDirectStream else {
            throw JellyfinPlaybackError.unsupportedMediaSource
        }
        let container = MediaBrowserDownloadContainer.token(source.container) ?? "mp4"
        var query = [
            URLQueryItem(name: "Static", value: "true"),
            URLQueryItem(name: "mediaSourceId", value: mediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
        ]
        if let tag = source.eTag, !tag.isEmpty {
            query.append(URLQueryItem(name: "Tag", value: tag))
        }
        let built = try MediaBrowserPlayback.trustedURL(
            server: server, path: "/Videos/\(itemId)/stream.\(container)", queryItems: query)
        return MediaBrowserPlaybackOpenResult(
            url: built,
            playSessionId: playSessionId,
            mediaSourceId: mediaSourceId,
            playMethod: source.supportsDirectPlay ? .directPlay : .directStream,
            requiredHTTPHeaders: streamHeaders(for: source, token: token, identity: identity),
            sourceMetadata: source.playbackSourceMetadata(audioStreamIndex: audioStreamIndex),
            usesServerEncoding: false,
            transcodeReasons: source.transcodeReasons)
    }

    // MARK: - Progress reporting

    public static func playingRequest(server: URL,
                                      token: String,
                                      identity: JellyfinClientIdentity,
                                      userId: String,
                                      itemId: String,
                                      mediaSourceId: String,
                                      playSessionId: String,
                                      playMethod: MediaBrowserPlayMethod,
                                      positionTicks: Int = 0) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .jellyfin, server: server, token: token, identity: identity, userId: userId,
            event: .playing, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func progressRequest(server: URL,
                                       token: String,
                                       identity: JellyfinClientIdentity,
                                       userId: String,
                                       itemId: String,
                                       mediaSourceId: String,
                                       playSessionId: String,
                                       playMethod: MediaBrowserPlayMethod,
                                       positionTicks: Int,
                                       isPaused: Bool) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .jellyfin, server: server, token: token, identity: identity, userId: userId,
            event: isPaused ? .paused : .progress, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func stoppedRequest(server: URL,
                                      token: String,
                                      identity: JellyfinClientIdentity,
                                      userId: String,
                                      itemId: String,
                                      mediaSourceId: String,
                                      playSessionId: String,
                                      playMethod: MediaBrowserPlayMethod,
                                      positionTicks: Int) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .jellyfin, server: server, token: token, identity: identity, userId: userId,
            event: .stopped, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func pingRequest(server: URL,
                                   token: String,
                                   identity: JellyfinClientIdentity,
                                   playSessionId: String) throws -> URLRequest {
        try MediaBrowserPlayback.pingRequest(dialect: .jellyfin, server: server, token: token,
                                             identity: identity, playSessionId: playSessionId)
    }

    private static func streamHeaders(for source: JellyfinMediaSourceInfo,
                                      token: String,
                                      identity: JellyfinClientIdentity) -> [String: String] {
        var headers = source.requiredHTTPHeaders ?? [:]
        headers["Authorization"] = JellyfinAuth.authorizationHeader(identity: identity, token: token)
        return headers
    }

    private static func appendTranscodeOverrides(to url: URL,
                                                 startTimeTicks: Int?,
                                                 maxVideoBitrate: Int?,
                                                 maxWidth: Int?,
                                                 maxHeight: Int?,
                                                 audioBitrate: Int?,
                                                 audioStreamIndex: Int?,
                                                 subtitleStreamIndex: Int?) throws -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw JellyfinPlaybackError.invalidURL
        }
        var items = comps.queryItems ?? []
        func replace(_ name: String, value: String) {
            items.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            items.append(URLQueryItem(name: name, value: value))
        }
        replace("SegmentContainer", value: "mp4")
        replace("BreakOnNonKeyFrames", value: "false")
        // Do not mirror StartTimeTicks onto the HLS master URL (DynamicHlsController rejects it
        // on segment requests). The start offset belongs in the PlaybackInfo body above.
        _ = startTimeTicks
        items.removeAll { $0.name.caseInsensitiveCompare("StartTimeTicks") == .orderedSame }
        if let maxVideoBitrate, maxVideoBitrate > 0, maxVideoBitrate < 200_000_000 {
            replace("VideoBitrate", value: String(maxVideoBitrate))
        }
        if let maxWidth, let maxHeight, maxWidth > 0, maxHeight > 0 {
            replace("MaxWidth", value: String(maxWidth))
            replace("MaxHeight", value: String(maxHeight))
        }
        if let audioBitrate, audioBitrate > 0 {
            replace("AudioCodec", value: "aac")
            replace("AudioBitrate", value: String(audioBitrate))
            replace("TranscodingMaxAudioChannels", value: "6")
            replace("AllowAudioStreamCopy", value: "false")
        }
        if let audioStreamIndex, audioStreamIndex >= 0 {
            replace("AudioStreamIndex", value: String(audioStreamIndex))
        }
        if let subtitleStreamIndex {
            replace("SubtitleStreamIndex", value: String(subtitleStreamIndex))
        }
        comps.queryItems = items
        guard let capped = comps.url else { throw JellyfinPlaybackError.invalidURL }
        return capped
    }

    static func chooseSource(_ sources: [JellyfinMediaSourceInfo],
                             preferredMediaSourceId: String?) -> JellyfinMediaSourceInfo? {
        MediaBrowserPlayback.chooseSource(sources, preferredMediaSourceId: preferredMediaSourceId)
    }

    static func chooseDownloadSource(_ sources: [JellyfinMediaSourceInfo],
                                     preferredMediaSourceId: String?) -> JellyfinMediaSourceInfo? {
        MediaBrowserPlayback.chooseDownloadSource(sources, preferredMediaSourceId: preferredMediaSourceId)
    }

    static func streamingDeviceProfile(maxStreamingBitrate: Int,
                                       advertiseDolbyVision: Bool = false,
                                       subtitlesInManifest: Bool = true) -> [String: Any] {
        var profile: [String: Any] = [
            "Name": "Labstream",
            "MaxStreamingBitrate": maxStreamingBitrate,
            "DirectPlayProfiles": MediaBrowserDeviceProfileFacts.directPlayProfiles,
            "TranscodingProfiles": MediaBrowserDeviceProfileFacts.streamingHLSTranscodingProfiles(
                subtitlePolicy: .jellyfinManifest(enabled: subtitlesInManifest)),
        ]
        if advertiseDolbyVision {
            profile["CodecProfiles"] = MediaBrowserDeviceProfileFacts.dolbyVisionCodecProfiles
        }
        return profile
    }

    static func compatibleRemuxDownloadDeviceProfile(maxStaticBitrate: Int) -> [String: Any] {
        MediaBrowserDeviceProfileFacts.compatibleRemuxDownloadProfile(
            maxStaticBitrate: maxStaticBitrate)
    }

    static func jellyfinURL(server: URL, path: String) throws -> URL {
        try MediaBrowserPlayback.trustedURL(server: server, pathOrURLString: path)
    }

    static func jellyfinURL(server: URL, pathOrURLString: String) throws -> URL {
        try MediaBrowserPlayback.trustedURL(server: server, pathOrURLString: pathOrURLString)
    }
}
