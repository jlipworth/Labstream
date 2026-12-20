import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum MediaBrowserPlaybackError: Error, Sendable, Equatable {
    case noMediaSources
    case preferredMediaSourceUnavailable(String)
    case missingPlaySessionId
    case missingMediaSourceId
    case unsupportedMediaSource
    case invalidURL
}

public struct MediaBrowserPlaybackInfoResponse: Decodable, Sendable, Equatable {
    public let playSessionId: String?
    public let mediaSources: [MediaBrowserMediaSourceInfo]

    enum CodingKeys: String, CodingKey {
        case playSessionId = "PlaySessionId"
        case mediaSources = "MediaSources"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playSessionId = try c.decodeIfPresent(String.self, forKey: .playSessionId)
        mediaSources = try c.decodeIfPresent([MediaBrowserMediaSourceInfo].self, forKey: .mediaSources) ?? []
    }

    public static func decode(from data: Data) throws -> MediaBrowserPlaybackInfoResponse {
        try JSONDecoder().decode(MediaBrowserPlaybackInfoResponse.self, from: data)
    }
}

/// Unified MediaBrowser `MediaSourceInfo` payload decoded from `PlaybackInfo` responses.
/// Emby-only fields (`directStreamURL`, `addApiKeyToDirectStreamURL`, `requiresOpening`,
/// `requiresClosing`, `liveStreamID`, `mediaProtocol`) decode as `nil` on Jellyfin payloads.
public struct MediaBrowserMediaSourceInfo: Decodable, Sendable, Equatable {
    public let id: String?
    public let name: String?
    public let container: String?
    public let eTag: String?
    public let supportsDirectPlay: Bool
    public let supportsDirectStream: Bool
    public let supportsTranscoding: Bool
    public let directStreamURL: String?
    public let transcodingURL: String?
    public let transcodingSubProtocol: String?
    public let transcodingContainer: String?
    public let requiredHTTPHeaders: [String: String]?
    public let addApiKeyToDirectStreamURL: Bool?
    public let requiresOpening: Bool?
    public let requiresClosing: Bool?
    public let liveStreamID: String?
    /// `Protocol` of the source — `File` for an on-disk media file (the original AND any
    /// server-side converted copy), vs `Http`/remote for a live/remote source. #126 enumerates
    /// only `File` sources as downloadable existing versions. Absent on older servers → treated
    /// as a local file.
    public let mediaProtocol: String?
    /// Total byte size of the original source file.
    public let size: Int?
    /// Why the server chose to transcode (e.g. `ContainerNotSupported`).
    public let transcodeReasons: [String]
    public let bitrate: Int?
    public let width: Int?
    public let height: Int?
    public let videoCodec: String?
    public let audioCodec: String?
    public let mediaStreams: [MediaBrowserItemMediaStreamDto]

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case container = "Container"
        case eTag = "ETag"
        case supportsDirectPlay = "SupportsDirectPlay"
        case supportsDirectStream = "SupportsDirectStream"
        case supportsTranscoding = "SupportsTranscoding"
        case directStreamURL = "DirectStreamUrl"
        case transcodingURL = "TranscodingUrl"
        case transcodingSubProtocol = "TranscodingSubProtocol"
        case transcodingContainer = "TranscodingContainer"
        case requiredHTTPHeaders = "RequiredHttpHeaders"
        case addApiKeyToDirectStreamURL = "AddApiKeyToDirectStreamUrl"
        case requiresOpening = "RequiresOpening"
        case requiresClosing = "RequiresClosing"
        case liveStreamID = "LiveStreamId"
        case mediaProtocol = "Protocol"
        case size = "Size"
        case transcodeReasons = "TranscodeReasons"
        case bitrate = "Bitrate"
        case width = "Width"
        case height = "Height"
        case videoCodec = "VideoCodec"
        case audioCodec = "AudioCodec"
        case mediaStreams = "MediaStreams"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        container = try c.decodeIfPresent(String.self, forKey: .container)
        eTag = try c.decodeIfPresent(String.self, forKey: .eTag)
        supportsDirectPlay = try c.decodeIfPresent(Bool.self, forKey: .supportsDirectPlay) ?? false
        supportsDirectStream = try c.decodeIfPresent(Bool.self, forKey: .supportsDirectStream) ?? false
        supportsTranscoding = try c.decodeIfPresent(Bool.self, forKey: .supportsTranscoding) ?? false
        directStreamURL = try c.decodeIfPresent(String.self, forKey: .directStreamURL)
        transcodingURL = try c.decodeIfPresent(String.self, forKey: .transcodingURL)
        transcodingSubProtocol = try c.decodeIfPresent(String.self, forKey: .transcodingSubProtocol)
        transcodingContainer = try c.decodeIfPresent(String.self, forKey: .transcodingContainer)
        requiredHTTPHeaders = try c.decodeIfPresent([String: String].self, forKey: .requiredHTTPHeaders)
        addApiKeyToDirectStreamURL = try c.decodeIfPresent(Bool.self, forKey: .addApiKeyToDirectStreamURL)
        requiresOpening = try c.decodeIfPresent(Bool.self, forKey: .requiresOpening)
        requiresClosing = try c.decodeIfPresent(Bool.self, forKey: .requiresClosing)
        liveStreamID = try c.decodeIfPresent(String.self, forKey: .liveStreamID)
        mediaProtocol = try c.decodeIfPresent(String.self, forKey: .mediaProtocol)
        size = try c.decodeIfPresent(Int.self, forKey: .size)
        transcodeReasons = try c.decodeIfPresent([String].self, forKey: .transcodeReasons) ?? []
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        videoCodec = try c.decodeIfPresent(String.self, forKey: .videoCodec)
        audioCodec = try c.decodeIfPresent(String.self, forKey: .audioCodec)
        mediaStreams = try c.decodeIfPresent([MediaBrowserItemMediaStreamDto].self, forKey: .mediaStreams) ?? []
    }

    func playbackSourceMetadata(audioStreamIndex: Int? = nil) -> MediaBrowserPlaybackSourceMetadata {
        let video = mediaStreams.first { $0.type == "Video" }
        let audio = audioStreamIndex.flatMap { index in
            mediaStreams.first { $0.type == "Audio" && $0.index == index }
        } ?? mediaStreams.first { $0.type == "Audio" }
        return MediaBrowserPlaybackSourceMetadata(
            container: MediaBrowserDownloadContainer.token(container),
            width: width ?? video?.width,
            height: height ?? video?.height,
            bitrate: bitrate.map { $0 / 1_000 },
            videoCodec: videoCodec ?? video?.codec,
            audioCodec: audioStreamIndex == nil ? (audioCodec ?? audio?.codec) : (audio?.codec ?? audioCodec),
            hdr: video?.hdrMetadata,
            audioProfile: audio?.profile)
    }

    var playbackSourceMetadata: MediaBrowserPlaybackSourceMetadata {
        playbackSourceMetadata()
    }
}

/// Typed negotiated verdict for an offline download, distilled from a download `PlaybackInfo`
/// response for either Jellyfin or Emby.
public struct MediaBrowserDownloadPlaybackDecision: Sendable, Equatable {
    public let playSessionId: String
    public let mediaSourceId: String
    public let supportsDirectPlay: Bool
    /// #83: negotiated remux signal — true iff the server can DirectStream (container remux
    /// with stream-copy where possible) under the download/remux device profile.
    public let supportsDirectStream: Bool
    public let transcodingURL: String?
    public let size: Int?
    public let container: String?
    public let bitrate: Int?
    public let width: Int?
    public let height: Int?
    public let videoCodec: String?
    public let audioCodec: String?
    public let transcodeReasons: [String]

    public init(playSessionId: String,
                mediaSourceId: String,
                supportsDirectPlay: Bool,
                supportsDirectStream: Bool,
                transcodingURL: String?,
                size: Int?,
                container: String?,
                bitrate: Int?,
                width: Int? = nil,
                height: Int? = nil,
                videoCodec: String?,
                audioCodec: String?,
                transcodeReasons: [String]) {
        self.playSessionId = playSessionId
        self.mediaSourceId = mediaSourceId
        self.supportsDirectPlay = supportsDirectPlay
        self.supportsDirectStream = supportsDirectStream
        self.transcodingURL = transcodingURL
        self.size = size
        self.container = container
        self.bitrate = bitrate
        self.width = width
        self.height = height
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.transcodeReasons = transcodeReasons
    }
}

// Source-compatible backend spellings.
public typealias EmbyPlaybackError = MediaBrowserPlaybackError
public typealias JellyfinPlaybackError = MediaBrowserPlaybackError
public typealias EmbyPlaybackInfoResponse = MediaBrowserPlaybackInfoResponse
public typealias JellyfinPlaybackInfoResponse = MediaBrowserPlaybackInfoResponse
public typealias EmbyMediaSourceInfo = MediaBrowserMediaSourceInfo
public typealias JellyfinMediaSourceInfo = MediaBrowserMediaSourceInfo
public typealias JellyfinDownloadPlaybackDecision = MediaBrowserDownloadPlaybackDecision

public enum MediaBrowserPlayback {
    public static func trustedURL(server: URL, pathOrURLString: String) throws -> URL {
        guard let url = MediaBrowserURL.joinTrustedServerURL(server: server,
                                                             pathOrURLString: pathOrURLString) else {
            throw MediaBrowserPlaybackError.invalidURL
        }
        return url
    }

    public static func trustedURL(server: URL,
                                  path: String,
                                  queryItems: [URLQueryItem] = []) throws -> URL {
        let base = try trustedURL(server: server, pathOrURLString: path)
        guard !queryItems.isEmpty else { return base }
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw MediaBrowserPlaybackError.invalidURL
        }
        comps.queryItems = queryItems
        guard let url = comps.url else { throw MediaBrowserPlaybackError.invalidURL }
        return url
    }

    static func validateSelection(
        response: MediaBrowserPlaybackInfoResponse,
        preferredMediaSourceId: String?,
        choose: ([MediaBrowserMediaSourceInfo], String?) -> MediaBrowserMediaSourceInfo?
    ) throws -> (playSessionId: String, source: MediaBrowserMediaSourceInfo, mediaSourceId: String) {
        guard let playSessionId = response.playSessionId, !playSessionId.isEmpty else {
            throw MediaBrowserPlaybackError.missingPlaySessionId
        }
        if let preferredMediaSourceId,
           !preferredMediaSourceId.isEmpty,
           !response.mediaSources.contains(where: { $0.id == preferredMediaSourceId }) {
            throw MediaBrowserPlaybackError.preferredMediaSourceUnavailable(preferredMediaSourceId)
        }
        guard let source = choose(response.mediaSources, preferredMediaSourceId) else {
            throw MediaBrowserPlaybackError.noMediaSources
        }
        guard let mediaSourceId = source.id, !mediaSourceId.isEmpty else {
            throw MediaBrowserPlaybackError.missingMediaSourceId
        }
        return (playSessionId, source, mediaSourceId)
    }

    static func chooseSource(_ sources: [MediaBrowserMediaSourceInfo],
                             preferredMediaSourceId: String?) -> MediaBrowserMediaSourceInfo? {
        if let preferredMediaSourceId,
           let source = sources.first(where: { $0.id == preferredMediaSourceId }) {
            return source
        }
        return sources.first(where: { $0.transcodingURL != nil }) ??
            sources.first(where: { $0.supportsDirectPlay }) ??
            sources.first(where: { $0.supportsDirectStream }) ??
            sources.first
    }

    static func chooseDownloadSource(_ sources: [MediaBrowserMediaSourceInfo],
                                     preferredMediaSourceId: String?) -> MediaBrowserMediaSourceInfo? {
        if let preferredMediaSourceId,
           let source = sources.first(where: { $0.id == preferredMediaSourceId }) {
            return source
        }
        return sources.first(where: { $0.supportsDirectStream }) ??
            sources.first(where: { $0.supportsDirectPlay }) ??
            sources.first(where: { $0.transcodingURL != nil }) ??
            sources.first
    }

    static func downloadDecision(
        response: MediaBrowserPlaybackInfoResponse,
        preferredMediaSourceId: String? = nil,
        audioStreamIndex: Int? = nil,
        preferDirectStream: Bool
    ) throws -> MediaBrowserDownloadPlaybackDecision {
        let selected = try validateSelection(
            response: response,
            preferredMediaSourceId: preferredMediaSourceId,
            choose: preferDirectStream ? chooseDownloadSource : chooseSource
        )
        let source = selected.source
        let videoStream = source.mediaStreams.first { $0.type == "Video" }
        let selectedAudio = audioStreamIndex.flatMap { index in
            source.mediaStreams.first { $0.type == "Audio" && $0.index == index }
        }
        let audioStream = selectedAudio ?? source.mediaStreams.first { $0.type == "Audio" }
        return MediaBrowserDownloadPlaybackDecision(
            playSessionId: selected.playSessionId,
            mediaSourceId: selected.mediaSourceId,
            supportsDirectPlay: source.supportsDirectPlay,
            supportsDirectStream: source.supportsDirectStream,
            transcodingURL: source.transcodingURL.flatMap { $0.isEmpty ? nil : $0 },
            size: source.size,
            container: MediaBrowserDownloadContainer.token(source.container),
            bitrate: source.bitrate,
            width: source.width ?? videoStream?.width,
            height: source.height ?? videoStream?.height,
            videoCodec: source.videoCodec ?? videoStream?.codec,
            audioCodec: selectedAudio.map { $0.codec ?? source.audioCodec }
                ?? (source.audioCodec ?? audioStream?.codec),
            transcodeReasons: source.transcodeReasons)
    }

    // MARK: - Shared progress & ping request builders

    public static func progressRequest(dialect: MediaBrowserLibraryQueryDialect,
                                       server: URL,
                                       token: String,
                                       identity: MediaBrowserClientIdentity,
                                       userId: String,
                                       event: MediaBrowserPlaybackProgressRequestEvent,
                                       itemId: String,
                                       mediaSourceId: String,
                                       playSessionId: String,
                                       playMethod: MediaBrowserPlayMethod,
                                       positionTicks: Int) throws -> URLRequest {
        let url = try trustedURL(server: server, path: event.endpoint.rawValue)
        let authDialect: MediaBrowserPlaybackProgressAuthDialect = switch dialect {
        case .jellyfin: .jellyfin(identity)
        case .emby: .emby(identity)
        }
        return try MediaBrowserPlaybackProgressRequestPlan(
            url: url,
            authDialect: authDialect,
            event: event,
            payload: MediaBrowserPlaybackProgressPayload(
                userId: userId,
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                playMethod: playMethod,
                positionTicks: positionTicks
            )
        ).request(token: token)
    }

    public static func pingRequest(dialect: MediaBrowserLibraryQueryDialect,
                                   server: URL,
                                   token: String,
                                   identity: MediaBrowserClientIdentity,
                                   userId: String? = nil,
                                   playSessionId: String) throws -> URLRequest {
        let url = try trustedURL(
            server: server,
            path: "/Sessions/Playing/Ping",
            queryItems: [URLQueryItem(name: "PlaySessionId", value: playSessionId)]
        )
        var req = MediaBrowserLibrary(dialect: dialect).authenticatedRequest(
            url: url, token: token, identity: identity, userId: userId
        )
        req.httpMethod = "POST"
        return req
    }

    static func postJSONRequest(dialect: MediaBrowserLibraryQueryDialect,
                                server: URL,
                                path: String,
                                queryItems: [URLQueryItem] = [],
                                token: String,
                                identity: MediaBrowserClientIdentity,
                                userId: String? = nil,
                                body: [String: Any]) throws -> URLRequest {
        let url = try trustedURL(server: server, path: path, queryItems: queryItems)
        var req = MediaBrowserLibrary(dialect: dialect).authenticatedRequest(
            url: url, token: token, identity: identity, userId: userId
        )
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }
}
