import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum EmbyPlayback {
    public typealias EmbyDownloadPlaybackDecision = MediaBrowserDownloadPlaybackDecision

    /// `POST /Items/{Id}/PlaybackInfo?UserId={UserId}`.
    ///
    /// DIVERGENCE FROM JELLYFIN: `UserId` rides in BOTH the query AND the body; the body
    /// carries the full constraint set plus `AutoOpenLiveStream:false` and `IsPlayback:false`.
    public static func playbackInfoRequest(server: URL,
                                           token: String,
                                           identity: EmbyClientIdentity,
                                           userId: String,
                                           itemId: String,
                                           mediaSourceId: String? = nil,
                                           startTimeTicks: Int? = nil,
                                           maxStreamingBitrate: Int,
                                           audioStreamIndex: Int? = nil,
                                           subtitleStreamIndex: Int? = nil,
                                           forcePlaybackTranscode: Bool = false,
                                           preferVideoCopyHLS: Bool = false,
                                           advertiseDolbyVision: Bool = false) throws -> URLRequest {
        // forcePlaybackTranscode (GH #196 DV P5 guard): close every lane that would copy
        // the video bitstream so the server must mint a tone-mapped video transcode.
        // Audio copy stays permitted — only the video samples are the hazard.
        var body: [String: Any] = [
            "UserId": userId,
            "MaxStreamingBitrate": maxStreamingBitrate,
            "EnableDirectPlay": !forcePlaybackTranscode && !preferVideoCopyHLS,
            "EnableDirectStream": !forcePlaybackTranscode && !preferVideoCopyHLS,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": !forcePlaybackTranscode,
            "AllowAudioStreamCopy": true,
            "AutoOpenLiveStream": false,
            "IsPlayback": false,
            "DeviceProfile": streamingDeviceProfile(maxStreamingBitrate: maxStreamingBitrate,
                                                   advertiseDolbyVision: advertiseDolbyVision),
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let startTimeTicks { body["StartTimeTicks"] = startTimeTicks }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }
        if let subtitleStreamIndex { body["SubtitleStreamIndex"] = subtitleStreamIndex }

        return try MediaBrowserPlayback.postJSONRequest(
            dialect: .emby,
            server: server,
            path: "/Items/\(itemId)/PlaybackInfo",
            queryItems: [URLQueryItem(name: "UserId", value: userId)],
            token: token,
            identity: identity,
            userId: userId,
            body: body
        )
    }

    /// `POST /Items/{Id}/PlaybackInfo` for an OFFLINE DOWNLOAD.
    ///
    /// Posts the download device profile (Static-context mp4 transcode, not HLS) so Emby mints
    /// a `PlaySessionId` usable by single-file static/transcoded downloads.
    public static func downloadPlaybackInfoRequest(server: URL,
                                                   token: String,
                                                   identity: EmbyClientIdentity,
                                                   userId: String,
                                                   itemId: String,
                                                   mediaSourceId: String? = nil,
                                                   maxStaticBitrate: Int,
                                                   audioStreamIndex: Int? = nil) throws -> URLRequest {
        var body: [String: Any] = [
            "UserId": userId,
            "MaxStreamingBitrate": maxStaticBitrate,
            "EnableDirectPlay": true,
            "EnableDirectStream": true,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": true,
            "AllowAudioStreamCopy": true,
            "AutoOpenLiveStream": false,
            "DeviceProfile": downloadDeviceProfile(maxStaticBitrate: maxStaticBitrate),
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }
        return try MediaBrowserPlayback.postJSONRequest(
            dialect: .emby,
            server: server,
            path: "/Items/\(itemId)/PlaybackInfo",
            queryItems: [URLQueryItem(name: "UserId", value: userId)],
            token: token,
            identity: identity,
            userId: userId,
            body: body
        )
    }

    /// `POST /Items/{Id}/PlaybackInfo` for the #83 "Original quality (compatible)" offline lane.
    public static func compatibleRemuxDownloadPlaybackInfoRequest(server: URL,
                                                                  token: String,
                                                                  identity: EmbyClientIdentity,
                                                                  userId: String,
                                                                  itemId: String,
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
            "AutoOpenLiveStream": false,
            "DeviceProfile": compatibleRemuxDownloadDeviceProfile(maxStaticBitrate: maxStaticBitrate),
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }
        return try MediaBrowserPlayback.postJSONRequest(
            dialect: .emby,
            server: server,
            path: "/Items/\(itemId)/PlaybackInfo",
            queryItems: [URLQueryItem(name: "UserId", value: userId)],
            token: token,
            identity: identity,
            userId: userId,
            body: body
        )
    }

    /// Distill a download PlaybackInfo response into the typed verdict.
    public static func downloadDecision(response: EmbyPlaybackInfoResponse,
                                        preferredMediaSourceId: String? = nil,
                                        audioStreamIndex: Int? = nil) throws -> EmbyDownloadPlaybackDecision {
        try MediaBrowserPlayback.downloadDecision(response: response,
                                                  preferredMediaSourceId: preferredMediaSourceId,
                                                  audioStreamIndex: audioStreamIndex,
                                                  preferDirectStream: false)
    }

    /// #126: an alternate, already-on-disk Emby MediaSource offered as a byte-for-byte download —
    /// the parity of Plex's "existing server version" lane (#112).
    public struct EmbyExistingVersion: Sendable, Equatable, Identifiable {
        public let mediaSourceId: String
        public let name: String?
        public let container: String?
        public let videoCodec: String?
        public let audioCodec: String?
        public let size: Int?
        public let width: Int?
        public let height: Int?
        public let bitrate: Int?
        public let supportsDirectPlay: Bool
        public var id: String { mediaSourceId }

        public init(mediaSourceId: String, name: String?, container: String?, videoCodec: String?,
                    audioCodec: String?, size: Int?, width: Int?, height: Int?, bitrate: Int?,
                    supportsDirectPlay: Bool) {
            self.mediaSourceId = mediaSourceId
            self.name = name
            self.container = container
            self.videoCodec = videoCodec
            self.audioCodec = audioCodec
            self.size = size
            self.width = width
            self.height = height
            self.bitrate = bitrate
            self.supportsDirectPlay = supportsDirectPlay
        }
    }

    /// #126: enumerate downloadable EXISTING versions of an item from a PlaybackInfo response.
    public static func existingDownloadableVersions(
        response: EmbyPlaybackInfoResponse,
        primaryMediaSourceId: String?) -> [EmbyExistingVersion] {
        response.mediaSources.compactMap { source in
            guard let id = source.id, !id.isEmpty, id != primaryMediaSourceId else { return nil }
            if let proto = source.mediaProtocol, proto.caseInsensitiveCompare("File") != .orderedSame {
                return nil
            }
            let video = source.mediaStreams.first { $0.type == "Video" }
            let audio = source.mediaStreams.first { $0.type == "Audio" }
            return EmbyExistingVersion(
                mediaSourceId: id,
                name: source.name,
                container: MediaBrowserDownloadContainer.token(source.container),
                videoCodec: source.videoCodec ?? video?.codec,
                audioCodec: source.audioCodec ?? audio?.codec,
                size: source.size,
                width: source.width ?? video?.width,
                height: source.height ?? video?.height,
                bitrate: source.bitrate,
                supportsDirectPlay: source.supportsDirectPlay)
        }
    }

    /// Resolve a playable URL from a PlaybackInfo response.
    ///
    /// Preference order: negotiated direct play, then server-generated `TranscodingUrl`,
    /// then `DirectStreamUrl`, then a synthesized static stream URL.
    ///
    /// DIVERGENCE FROM JELLYFIN: the server-generated stream URLs carry the token in the
    /// query (`api_key=`), so AVPlayer's HLS child playlists/segments inherit auth — no
    /// per-child `Authorization` header is injected. Stream URLs are RELATIVE
    /// (`/videos/{id}/master.m3u8`, lowercase) and prepended onto the server base URL,
    /// preserving any base path. REDACT `api_key` in logs.
    public static func resolveMediaBrowserStream(response: EmbyPlaybackInfoResponse,
                                                 server: URL,
                                                 identity: EmbyClientIdentity,
                                                 token: String,
                                                 userId: String,
                                                 itemId: String,
                                                 preferredMediaSourceId: String? = nil,
                                                 audioBitrate: Int? = nil,
                                                 audioStreamIndex: Int? = nil) throws -> MediaBrowserPlaybackOpenResult {
        _ = userId
        let selected = try MediaBrowserPlayback.validateSelection(
            response: response,
            preferredMediaSourceId: preferredMediaSourceId,
            choose: MediaBrowserPlayback.chooseSource
        )
        let playSessionId = selected.playSessionId
        let source = selected.source
        let mediaSourceId = selected.mediaSourceId

        // Prefer the server-generated transcode URL (HLS). Token rides in api_key query.
        if !source.supportsDirectPlay, let transcodingURL = source.transcodingURL, !transcodingURL.isEmpty {
            let resolvedAudioStreamIndex = audioStreamIndex ??
                (audioBitrate == nil ? nil : source.mediaStreams.preferredCompatibleAudioStreamIndexForCappedTranscode())
            let url = try applyingAudioStreamIndex(resolvedAudioStreamIndex,
                                                   to: embyURL(server: server, pathOrURLString: transcodingURL))
            return MediaBrowserPlaybackOpenResult(
                url: url,
                playSessionId: playSessionId,
                mediaSourceId: mediaSourceId,
                playMethod: .transcode,
                // HLS children inherit api_key from the query — do NOT inject Authorization.
                requiredHTTPHeaders: source.requiredHTTPHeaders ?? [:],
                sourceMetadata: source.playbackSourceMetadata(audioStreamIndex: resolvedAudioStreamIndex),
                usesServerEncoding: true,
                transcodeReasons: source.transcodeReasons)
        }

        // Next prefer the server-generated direct-stream URL.
        if !source.supportsDirectPlay, let directStreamURL = source.directStreamURL, !directStreamURL.isEmpty {
            var url = try embyURL(server: server, pathOrURLString: directStreamURL)
            if source.addApiKeyToDirectStreamURL == true {
                url = try ensureApiKey(on: url, token: token)
            }
            let headers: [String: String]
            if source.addApiKeyToDirectStreamURL == true {
                headers = source.requiredHTTPHeaders ?? [:]
            } else {
                var h = source.requiredHTTPHeaders ?? [:]
                h["X-Emby-Token"] = token
                headers = h
            }
            return MediaBrowserPlaybackOpenResult(
                url: url,
                playSessionId: playSessionId,
                mediaSourceId: mediaSourceId,
                playMethod: .directStream,
                requiredHTTPHeaders: headers,
                sourceMetadata: source.playbackSourceMetadata(audioStreamIndex: audioStreamIndex),
                usesServerEncoding: false,
                transcodeReasons: source.transcodeReasons)
        }

        // Last resort: synthesize a direct-play stream URL.
        guard source.supportsDirectPlay || source.supportsDirectStream else {
            throw EmbyPlaybackError.unsupportedMediaSource
        }
        let container = MediaBrowserDownloadContainer.token(source.container) ?? "mp4"
        var query = [
            URLQueryItem(name: "Static", value: "true"),
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: identity.deviceId),
            URLQueryItem(name: "api_key", value: token),
        ]
        if let tag = source.eTag, !tag.isEmpty {
            query.append(URLQueryItem(name: "Tag", value: tag))
        }
        let built = try embyURL(server: server, path: "/videos/\(itemId)/stream.\(container)", queryItems: query)
        return MediaBrowserPlaybackOpenResult(
            url: built,
            playSessionId: playSessionId,
            mediaSourceId: mediaSourceId,
            playMethod: source.supportsDirectPlay ? .directPlay : .directStream,
            requiredHTTPHeaders: source.requiredHTTPHeaders ?? [:],
            sourceMetadata: source.playbackSourceMetadata(audioStreamIndex: audioStreamIndex),
            usesServerEncoding: false,
            transcodeReasons: source.transcodeReasons)
    }

    static func chooseSource(_ sources: [EmbyMediaSourceInfo],
                             preferredMediaSourceId: String?) -> EmbyMediaSourceInfo? {
        MediaBrowserPlayback.chooseSource(sources, preferredMediaSourceId: preferredMediaSourceId)
    }

    /// Replace/append `AudioStreamIndex` on a server-minted transcode URL. No-op when nil.
    private static func applyingAudioStreamIndex(_ audioStreamIndex: Int?, to url: URL) throws -> URL {
        guard let audioStreamIndex, audioStreamIndex >= 0 else { return url }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw EmbyPlaybackError.invalidURL
        }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name.caseInsensitiveCompare("AudioStreamIndex") == .orderedSame }
        items.append(URLQueryItem(name: "AudioStreamIndex", value: String(audioStreamIndex)))
        comps.queryItems = items
        guard let updated = comps.url else { throw EmbyPlaybackError.invalidURL }
        return updated
    }

    private static func ensureApiKey(on url: URL, token: String) throws -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw EmbyPlaybackError.invalidURL
        }
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name.caseInsensitiveCompare("api_key") == .orderedSame }) {
            items.append(URLQueryItem(name: "api_key", value: token))
        }
        comps.queryItems = items
        guard let built = comps.url else { throw EmbyPlaybackError.invalidURL }
        return built
    }

    // MARK: - Progress reporting

    public static func playingRequest(server: URL,
                                      token: String,
                                      identity: EmbyClientIdentity,
                                      userId: String,
                                      itemId: String,
                                      mediaSourceId: String,
                                      playSessionId: String,
                                      playMethod: MediaBrowserPlayMethod,
                                      positionTicks: Int = 0) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .emby, server: server, token: token, identity: identity, userId: userId,
            event: .playing, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func progressRequest(server: URL,
                                       token: String,
                                       identity: EmbyClientIdentity,
                                       userId: String,
                                       itemId: String,
                                       mediaSourceId: String,
                                       playSessionId: String,
                                       playMethod: MediaBrowserPlayMethod,
                                       positionTicks: Int,
                                       isPaused: Bool) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .emby, server: server, token: token, identity: identity, userId: userId,
            event: isPaused ? .paused : .progress, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func stoppedRequest(server: URL,
                                      token: String,
                                      identity: EmbyClientIdentity,
                                      userId: String,
                                      itemId: String,
                                      mediaSourceId: String,
                                      playSessionId: String,
                                      playMethod: MediaBrowserPlayMethod,
                                      positionTicks: Int) throws -> URLRequest {
        try MediaBrowserPlayback.progressRequest(
            dialect: .emby, server: server, token: token, identity: identity, userId: userId,
            event: .stopped, itemId: itemId, mediaSourceId: mediaSourceId,
            playSessionId: playSessionId, playMethod: playMethod, positionTicks: positionTicks)
    }

    public static func pingRequest(server: URL,
                                   token: String,
                                   identity: EmbyClientIdentity,
                                   userId: String,
                                   playSessionId: String) throws -> URLRequest {
        try MediaBrowserPlayback.pingRequest(dialect: .emby, server: server, token: token,
                                             identity: identity, userId: userId,
                                             playSessionId: playSessionId)
    }

    static func streamingDeviceProfile(maxStreamingBitrate: Int,
                                       advertiseDolbyVision: Bool = false) -> [String: Any] {
        let subtitlePolicy: MediaBrowserStreamingSubtitlePolicy = .embyEncodeSelected
        var profile: [String: Any] = [
            "Name": "Labstream",
            "MaxStreamingBitrate": maxStreamingBitrate,
            "DirectPlayProfiles": MediaBrowserDeviceProfileFacts.directPlayProfiles,
            "TranscodingProfiles": MediaBrowserDeviceProfileFacts.streamingHLSTranscodingProfiles(
                subtitlePolicy: subtitlePolicy),
        ]
        if let subtitleProfiles = MediaBrowserDeviceProfileFacts.subtitleProfiles(
            policy: subtitlePolicy) {
            profile["SubtitleProfiles"] = subtitleProfiles
        }
        if advertiseDolbyVision {
            profile["CodecProfiles"] = MediaBrowserDeviceProfileFacts.dolbyVisionCodecProfiles
        }
        return profile
    }

    /// DOWNLOAD-ONLY device profile (Static-context http mp4, restricting DirectPlay to h264 +
    /// aac/ac3 so MKV/HEVC/DTS sources negotiate to a real single-file h264/aac re-encode).
    static func downloadDeviceProfile(maxStaticBitrate: Int) -> [String: Any] {
        [
            "Name": "Labstream-Download",
            "MaxStaticBitrate": maxStaticBitrate,
            "MaxStreamingBitrate": maxStaticBitrate,
            "DirectPlayProfiles": [
                ["Type": "Video", "Container": "mp4,m4v,mov", "VideoCodec": "h264", "AudioCodec": "aac,ac3"],
            ],
            "TranscodingProfiles": [
                [
                    "Type": "Video",
                    "Container": "mp4",
                    "Protocol": "http",
                    "VideoCodec": "h264",
                    "AudioCodec": "aac",
                    "Context": "Static",
                    "BreakOnNonKeyFrames": false,
                ],
            ],
        ]
    }

    static func compatibleRemuxDownloadDeviceProfile(maxStaticBitrate: Int) -> [String: Any] {
        MediaBrowserDeviceProfileFacts.compatibleRemuxDownloadProfile(
            maxStaticBitrate: maxStaticBitrate)
    }

    // MARK: - URL joining (base-path preserving)

    static func embyURL(server: URL, path: String) throws -> URL {
        try MediaBrowserPlayback.trustedURL(server: server, pathOrURLString: path)
    }

    static func embyURL(server: URL, path: String, queryItems: [URLQueryItem]) throws -> URL {
        try MediaBrowserPlayback.trustedURL(server: server, path: path, queryItems: queryItems)
    }

    static func embyURL(server: URL, pathOrURLString: String) throws -> URL {
        try MediaBrowserPlayback.trustedURL(server: server, pathOrURLString: pathOrURLString)
    }
}
