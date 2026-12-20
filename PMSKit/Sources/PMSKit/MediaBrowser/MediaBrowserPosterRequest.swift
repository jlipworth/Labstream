import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Parsed components of a synthetic MediaBrowser image ref of the form
/// `<scheme>://item/<id>/<Type>?tag=<tag>` (the value stored in a `MediaItem`'s
/// `thumb`/`art` for Jellyfin/Emby items). The pure parse lives here in PMSKit so it
/// can be unit-tested without the app target; `PosterImage` (online) and the offline
/// download poster cache both go through it.
public struct MediaBrowserSyntheticImageRef: Sendable, Equatable {
    public let itemId: String
    public let type: MediaBrowserImageType
    public let tag: String?

    public init(itemId: String, type: MediaBrowserImageType, tag: String?) {
        self.itemId = itemId
        self.type = type
        self.tag = tag
    }

    /// Parse a synthetic image ref. `expectedScheme` is the backend's
    /// `Flavor.syntheticScheme` (`"jellyfin"` / `"emby"`). Returns nil when the ref is
    /// empty, uses a different scheme, or is otherwise malformed.
    public static func parse(_ ref: String?, scheme expectedScheme: String) -> MediaBrowserSyntheticImageRef? {
        guard let ref, !ref.isEmpty,
              let url = URL(string: ref),
              url.scheme == expectedScheme,
              url.host == "item" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2,
              let type = MediaBrowserImageType(rawValue: parts[1]) else { return nil }
        let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "tag" }?
            .value
        return MediaBrowserSyntheticImageRef(itemId: parts[0], type: type, tag: tag)
    }
}

/// Parsed components of a synthetic MediaBrowser chapter-image ref of the form
/// `<scheme>://item/<id>/Chapter/<index>?tag=<tag>`. Jellyfin and Emby both expose chapter
/// images through authenticated `/Items/{id}/Images/Chapter/{index}` endpoints, so callers
/// should parse once here and then build a header-authenticated request via the backend helpers.
public struct MediaBrowserSyntheticChapterImageRef: Sendable, Equatable {
    public let itemId: String
    public let index: Int
    public let tag: String?

    public init(itemId: String, index: Int, tag: String?) {
        self.itemId = itemId
        self.index = index
        self.tag = tag
    }

    public static func parse(_ ref: String?, scheme expectedScheme: String) -> MediaBrowserSyntheticChapterImageRef? {
        guard let ref, !ref.isEmpty,
              let url = URL(string: ref),
              url.scheme == expectedScheme,
              url.host == "item" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 3,
              parts[1] == "Chapter",
              let index = Int(parts[2]),
              index >= 0 else { return nil }
        let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "tag" }?
            .value
        return MediaBrowserSyntheticChapterImageRef(itemId: parts[0], index: index, tag: tag)
    }
}

public extension JellyfinLibrary {
    static func posterRequest(syntheticRef ref: String?,
                              server: URL,
                              token: String,
                              identity: JellyfinClientIdentity,
                              width: Int = 400,
                              height: Int = 600) throws -> URLRequest? {
        try MediaBrowserLibrary.jellyfin.posterRequest(syntheticRef: ref, server: server,
                                                       token: token, identity: identity,
                                                       width: width, height: height)
    }

    static func chapterImageRequest(syntheticRef ref: String?,
                                    server: URL,
                                    token: String,
                                    identity: JellyfinClientIdentity,
                                    width: Int = 480,
                                    height: Int = 270) throws -> URLRequest? {
        try MediaBrowserLibrary.jellyfin.chapterImageRequest(syntheticRef: ref, server: server,
                                                             token: token, identity: identity,
                                                             width: width, height: height)
    }

    static func chapterImageRequestURL(syntheticRef ref: String?,
                                       server: URL,
                                       width: Int = 480,
                                       height: Int = 270) throws -> URL? {
        try MediaBrowserLibrary.jellyfin.chapterImageRequestURL(syntheticRef: ref, server: server,
                                                                width: width, height: height)
    }
}

public extension EmbyLibrary {
    static func posterRequest(syntheticRef ref: String?,
                              server: URL,
                              token: String,
                              identity: EmbyClientIdentity,
                              userId: String,
                              width: Int = 400,
                              height: Int = 600) throws -> URLRequest? {
        try MediaBrowserLibrary.emby.posterRequest(syntheticRef: ref, server: server,
                                                   token: token, identity: identity,
                                                   userId: userId, width: width, height: height)
    }

    static func chapterImageRequest(syntheticRef ref: String?,
                                    server: URL,
                                    token: String,
                                    identity: EmbyClientIdentity,
                                    userId: String?,
                                    width: Int = 480,
                                    height: Int = 270) throws -> URLRequest? {
        try MediaBrowserLibrary.emby.chapterImageRequest(syntheticRef: ref, server: server,
                                                         token: token, identity: identity,
                                                         userId: userId,
                                                         width: width, height: height)
    }

    static func chapterImageRequestURL(syntheticRef ref: String?,
                                       server: URL,
                                       width: Int = 480,
                                       height: Int = 270) throws -> URL? {
        try MediaBrowserLibrary.emby.chapterImageRequestURL(syntheticRef: ref, server: server,
                                                            width: width, height: height)
    }
}
