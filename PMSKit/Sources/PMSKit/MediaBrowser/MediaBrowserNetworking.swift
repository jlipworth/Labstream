import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Shared low-level helpers for the Emby/Jellyfin (forked-API) backends. These return
// optionals rather than throwing so each backend keeps its own error type at the call
// site (EmbyServerURLError/JellyfinServerURLError, EmbyPlaybackError/JellyfinPlaybackError),
// which existing tests assert on.

public enum MediaBrowserURL {
    /// Validate and normalize a user-entered server address. Returns nil if the input is
    /// empty or does not resolve to an http/https URL with a host.
    ///
    /// The user-entered base path (for example Emby's `/emby`) is PRESERVED verbatim:
    /// relative stream URLs returned by PlaybackInfo are joined onto `server.path`, so the
    /// normalizer must not strip it. Default ports are a caller/UX concern.
    public static func normalizedServerURL(_ input: String) -> URL? {
        MediaBrowserServerURL(input)?.url
    }

    /// Join a server-relative path (or same-origin absolute URL) onto the server base
    /// URL, PRESERVING the server's base path (for example `/emby`). Returns nil if a URL
    /// cannot be constructed or if an absolute URL is not same-origin with `server`.
    public static func join(server: URL, pathOrURLString: String) -> URL? {
        joinTrustedServerURL(server: server, pathOrURLString: pathOrURLString)
    }

    /// Join a backend-provided media URL that will be fetched with MediaBrowser credentials.
    ///
    /// Relative paths are resolved against the configured server while preserving its base path.
    /// Absolute URLs are accepted only when they match the server's effective origin: same
    /// http(s) scheme, case-insensitive host, and effective port (implicit 443/80 default ports
    /// are treated the same as explicit ones).
    public static func joinTrustedServerURL(server: URL, pathOrURLString: String) -> URL? {
        if let absolute = URL(string: pathOrURLString), absolute.scheme != nil {
            return isSameOrigin(absolute, server: server) ? absolute : nil
        }
        return joinRelative(server: server, pathOrURLString: pathOrURLString)
    }

    public static func isSameOrigin(_ url: URL, server: URL) -> Bool {
        guard let lhs = origin(for: url),
              let rhs = origin(for: server) else {
            return false
        }
        return lhs.scheme == rhs.scheme &&
            lhs.host.caseInsensitiveCompare(rhs.host) == .orderedSame &&
            lhs.port == rhs.port
    }

    private static func joinRelative(server: URL, pathOrURLString: String) -> URL? {
        guard var comps = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let basePath = comps.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativePath: String
        let query: String?
        if let qIndex = pathOrURLString.firstIndex(of: "?") {
            relativePath = String(pathOrURLString[..<qIndex])
            query = String(pathOrURLString[pathOrURLString.index(after: qIndex)...])
        } else {
            relativePath = pathOrURLString
            query = nil
        }
        let cleanRelative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        comps.percentEncodedPath = "/" + [basePath, cleanRelative].filter { !$0.isEmpty }.joined(separator: "/")
        comps.percentEncodedQuery = query
        return comps.url
    }

    private static func origin(for url: URL) -> (scheme: String, host: String, port: Int)? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host,
              !host.isEmpty,
              let port = effectivePort(for: scheme, explicitPort: comps.port) else {
            return nil
        }
        return (scheme, host, port)
    }

    private static func effectivePort(for scheme: String, explicitPort: Int?) -> Int? {
        if let explicitPort { return explicitPort }
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

public enum MediaBrowserServerURLError: Error, Sendable, Equatable {
    case invalid
}

/// A server address that has passed the shared MediaBrowser-family validation rules.
public struct MediaBrowserServerURL: Sendable, Hashable {
    public let url: URL

    public init?(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        self.url = url
    }

    public static func normalized(_ input: String) throws -> URL {
        guard let url = MediaBrowserURL.normalizedServerURL(input) else {
            throw MediaBrowserServerURLError.invalid
        }
        return url
    }
}

public enum MediaBrowserAuth {
    /// Escape a value for embedding in a quoted authorization-header parameter.
    public static func quote(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Build a MediaBrowser-family authorization header from ordered, already semantic
    /// parameters. Empty/nil values are omitted so callers keep the Jellyfin/Emby token
    /// and user-id dialect differences explicit while sharing the fragile quoting rules.
    public static func headerValue(scheme: String, parameters: [(name: String, value: String?)]) -> String {
        let encoded = parameters.compactMap { parameter -> String? in
            guard let value = parameter.value, !value.isEmpty else { return nil }
            return "\(parameter.name)=\"\(quote(value))\""
        }
        return scheme + " " + encoded.joined(separator: ", ")
    }

    /// `POST /Users/AuthenticateByName` with `{"Username","Pw"}` plus the dialect identity header
    /// and no token. Never persist or log the password.
    public static func authenticateByNameRequest(dialect: MediaBrowserLibraryQueryDialect,
                                                 server: URL,
                                                 username: String,
                                                 password: String,
                                                 identity: MediaBrowserClientIdentity) throws -> URLRequest {
        let url: URL
        let authHeader: String
        switch dialect {
        case .jellyfin:
            url = server.appendingPathComponent("Users/AuthenticateByName")
            authHeader = JellyfinAuth.authorizationHeader(identity: identity)
        case .emby:
            url = try MediaBrowserPlayback.trustedURL(server: server, path: "/Users/AuthenticateByName")
            authHeader = EmbyAuth.authorizationHeader(identity: identity)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "Username": username,
            "Pw": password,
        ], options: [.sortedKeys])
        return req
    }

    /// `POST /Sessions/Logout` for an explicit user-initiated sign-out.
    public static func logoutRequest(dialect: MediaBrowserLibraryQueryDialect,
                                     server: URL,
                                     token: String,
                                     identity: MediaBrowserClientIdentity,
                                     userId: String? = nil) throws -> URLRequest {
        let url: URL = switch dialect {
        case .jellyfin: server.appendingPathComponent("Sessions/Logout")
        case .emby: try MediaBrowserPlayback.trustedURL(server: server, path: "/Sessions/Logout")
        }
        var req = MediaBrowserLibrary(dialect: dialect).authenticatedRequest(
            url: url, token: token, identity: identity, userId: userId
        )
        req.httpMethod = "POST"
        return req
    }

    /// Authenticated current-user probe: `/Users/Me` on Jellyfin, `/Users/{encodedUserID}` on Emby.
    public static func currentUserRequest(dialect: MediaBrowserLibraryQueryDialect,
                                          server: URL,
                                          token: String,
                                          identity: MediaBrowserClientIdentity,
                                          userId: String? = nil) throws -> URLRequest {
        let url: URL
        switch dialect {
        case .jellyfin:
            url = server.appendingPathComponent("Users/Me")
        case .emby:
            let uid = userId ?? ""
            let encodedUserID = uid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uid
            url = try MediaBrowserPlayback.trustedURL(server: server, path: "/Users/\(encodedUserID)")
        }
        var req = MediaBrowserLibrary(dialect: dialect).authenticatedRequest(
            url: url, token: token, identity: identity, userId: userId
        )
        req.httpMethod = "GET"
        return req
    }
}

public enum MediaBrowserLibraryFields {
    /// Parent/series image tags drive episode/season artwork fallback (#86). People,
    /// Studios, and CriticRating drive cast/critic metadata (#76). Keep these canonical
    /// field strings shared so Jellyfin and Emby browse requests cannot drift silently.
    public static let gridItem = "Overview,PrimaryImageAspectRatio,UserData,OfficialRating,CommunityRating,ProviderIds,ParentThumbItemId,ParentThumbImageTag,ParentBackdropItemId,ParentBackdropImageTags,ParentPrimaryImageItemId,ParentPrimaryImageTag,SeriesPrimaryImageTag"
    public static let fullItem = "Overview,Genres,MediaSources,People,Studios,ProviderIds,ParentId,PrimaryImageAspectRatio,UserData,OfficialRating,CommunityRating,CriticRating,Taglines,Chapters,ExtraIds,LocalTrailerCount,SpecialFeatureCount,RemoteTrailers,ParentThumbItemId,ParentThumbImageTag,ParentBackdropItemId,ParentBackdropImageTags,ParentPrimaryImageItemId,ParentPrimaryImageTag,SeriesPrimaryImageTag"
}

/// An intent-bearing MediaBrowser metadata contract. `purpose` is deliberately kept alongside the
/// wire field string so shared routes (notably Latest Items) cannot silently substitute one
/// surface's profile merely because two profiles happen to emit identical bytes today.
public struct MediaBrowserMetadataFieldProfile: Sendable, Equatable {
    public enum Purpose: String, Sendable {
        case grid
        case search
        case home
        case playlist
        case item
        case relatedMedia
        case music
    }

    public let purpose: Purpose
    public let fields: String

    init(purpose: Purpose, fields: String) {
        self.purpose = purpose
        self.fields = fields
    }
}

/// Intent-bearing aliases for the MediaBrowser metadata contracts.
///
/// These profiles are deliberately behavior-neutral today: `grid` is byte-for-byte identical to
/// the established grid field list, while every richer route is byte-for-byte identical to the
/// established full-item list. Neutral `item` and `relatedMedia` ownership reflects the actual
/// shared callers; `music` remains distinct from Home even while their current fields match.
public enum MediaBrowserMetadataFieldProfiles {
    public static let grid = MediaBrowserMetadataFieldProfile(
        purpose: .grid, fields: MediaBrowserLibraryFields.gridItem)
    public static let search = MediaBrowserMetadataFieldProfile(
        purpose: .search, fields: MediaBrowserLibraryFields.fullItem)
    public static let home = MediaBrowserMetadataFieldProfile(
        purpose: .home, fields: MediaBrowserLibraryFields.fullItem)
    public static let playlist = MediaBrowserMetadataFieldProfile(
        purpose: .playlist, fields: MediaBrowserLibraryFields.fullItem)
    public static let item = MediaBrowserMetadataFieldProfile(
        purpose: .item, fields: MediaBrowserLibraryFields.fullItem)
    public static let relatedMedia = MediaBrowserMetadataFieldProfile(
        purpose: .relatedMedia, fields: MediaBrowserLibraryFields.fullItem)
    public static let music = MediaBrowserMetadataFieldProfile(
        purpose: .music, fields: MediaBrowserLibraryFields.fullItem)
}

public enum MediaBrowserLibraryQueryName: String, Sendable {
    case userId
    case includeExternalContent
    case parentId
    case recursive
    case startIndex
    case limit
    case searchTerm
    case nameStartsWith
    case albumArtistIds
    case artistIds
    case includeItemTypes
    case filters
    case sortBy
    case sortOrder
    case fields
    case enableUserData
    case enableImages
    case excludeActiveSessions
    case enableResumable
    case groupItems
    case deviceId = "DeviceId"
    case maxStreamingBitrate = "MaxStreamingBitrate"
    case container = "Container"
    case transcodingContainer = "TranscodingContainer"
    case transcodingProtocol = "TranscodingProtocol"
    case audioCodec = "AudioCodec"
    case tag
    case width
    case height
    case fillWidth
    case fillHeight
    case playSessionId
    case streamUserId = "UserId"
    case activeDeviceId = "deviceId"
}

public enum MediaBrowserLibraryPath: Sendable, Equatable {
    case userViews(userId: String)
    case items(userId: String)
    case albumArtists
    case playlistItems(playlistId: String)
    case resume(userId: String)
    case nextUp
    case latest(userId: String)
    case item(userId: String, itemId: String)
    case playedItem(userId: String, itemId: String)
    case textSubtitle(itemId: String, mediaSourceId: String, streamIndex: Int, extension: String)
    case audio(itemId: String)
    case image(itemId: String, imageType: String)
    case chapterImage(itemId: String, chapterIndex: Int)
    case activeEncodings
}

public enum MediaBrowserLibraryQueryDialect: Sendable, Equatable {
    case jellyfin
    case emby

    public func path(_ path: MediaBrowserLibraryPath) -> String {
        switch (self, path) {
        case (.jellyfin, .userViews):
            return "/UserViews"
        case (.jellyfin, .items):
            return "/Items"
        case (.emby, .userViews(let userId)):
            return "/Users/\(userId)/Views"
        case (.emby, .items(let userId)):
            return "/Users/\(userId)/Items"
        case (_, .albumArtists):
            return "/Artists/AlbumArtists"
        case (_, .playlistItems(let playlistId)):
            return "/Playlists/\(playlistId)/Items"
        case (.jellyfin, .resume):
            return "/UserItems/Resume"
        case (.emby, .resume(let userId)):
            return "/Users/\(userId)/Items/Resume"
        case (_, .nextUp):
            return "/Shows/NextUp"
        case (.jellyfin, .latest):
            return "/Items/Latest"
        case (.emby, .latest(let userId)):
            return "/Users/\(userId)/Items/Latest"
        case (_, .item(let userId, let itemId)):
            return "/Users/\(userId)/Items/\(itemId)"
        case (_, .playedItem(let userId, let itemId)):
            return "/Users/\(userId)/PlayedItems/\(itemId)"
        case (_, .textSubtitle(let itemId, let mediaSourceId, let streamIndex, let ext)):
            return "/Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(streamIndex)/Stream.\(ext)"
        case (_, .audio(let itemId)):
            return "/Audio/\(itemId)/universal"
        case (_, .image(let itemId, let imageType)):
            return "/Items/\(itemId)/Images/\(imageType)"
        case (_, .chapterImage(let itemId, let chapterIndex)):
            return "/Items/\(itemId)/Images/Chapter/\(chapterIndex)"
        case (_, .activeEncodings):
            return "/Videos/ActiveEncodings"
        }
    }

    /// Jellyfin's root-style view/items endpoints require the user id in the query. Emby's
    /// user-scoped endpoint paths already carry it. Specialized endpoints use `UserId` in both
    /// dialects and are expressed explicitly by their factory methods.
    public var includesUserIDInRootQuery: Bool {
        self == .jellyfin
    }

    public func queryName(_ name: MediaBrowserLibraryQueryName) -> String {
        switch name {
        case .deviceId, .maxStreamingBitrate, .container, .transcodingContainer,
             .transcodingProtocol, .audioCodec, .tag, .width, .height,
             .fillWidth, .fillHeight, .streamUserId:
            return name.rawValue
        default:
            let raw = name.rawValue
            guard self == .emby, let first = raw.first else { return raw }
            return first.uppercased() + raw.dropFirst()
        }
    }

    public func queryItem(_ name: MediaBrowserLibraryQueryName, value: String) -> URLQueryItem {
        URLQueryItem(name: queryName(name), value: value)
    }
}

public enum MediaBrowserRequestError: Error, Equatable, LocalizedError {
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let status): return "MediaBrowser server error (HTTP \(status))."
        }
    }
}

public struct MediaBrowserRequestExecutor: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let transport: Transport

    public init(transport: @escaping Transport) {
        self.transport = transport
    }

    public init(session: URLSession) {
        self.init { request in
            try await session.serverData(for: request)
        }
    }

    @discardableResult
    public func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw MediaBrowserRequestError.httpStatus(http.statusCode)
        }
        return data
    }

    /// Send `request`, and once more if the server answers HTTP 500.
    ///
    /// When a client drops a request, Emby can answer a different one that is running with HTTP 500
    /// and the body `interrupted` or `not an error` (#666, #709). Asking again clears it. Other
    /// statuses, transport errors and cancellation are final, and so is a 500 for a request that
    /// isn't `isRead`: Emby can answer 500 and still have made the change. `mayRepeat` is asked
    /// after the 500; if it says no, the caller gets that 500.
    public func sendRepeatingServerError(
        _ request: URLRequest,
        mayRepeat: @MainActor @Sendable () -> Bool = { true }
    ) async throws -> Data {
        do {
            return try await send(request)
        } catch let error as MediaBrowserRequestError where error == .httpStatus(500) {
            try Task.checkCancellation()
            guard Self.isRead(request), await mayRepeat() else { throw error }
            return try await send(request)
        }
    }

    /// Whether asking twice leaves the server as asking once would: any GET or HEAD, and the
    /// `PlaybackInfo` question, which is a POST. Every other POST, PUT or DELETE counts as a change,
    /// so a new kind of request is sent once unless it is added here.
    public static func isRead(_ request: URLRequest) -> Bool {
        switch request.httpMethod?.uppercased() {
        case nil, "GET", "HEAD": true
        case "POST": request.url?.lastPathComponent == "PlaybackInfo"
        default: false
        }
    }

    public func send<T: Decodable>(_ request: URLRequest,
                                   as type: T.Type,
                                   decoder: JSONDecoder = JSONDecoder()) async throws -> T {
        let data = try await send(request)
        return try Self.decode(data, as: type, decoder: decoder)
    }

    public static func decode<T: Decodable>(_ data: Data,
                                            as type: T.Type,
                                            decoder: JSONDecoder = JSONDecoder()) throws -> T {
        try decoder.decode(type, from: data)
    }
}
