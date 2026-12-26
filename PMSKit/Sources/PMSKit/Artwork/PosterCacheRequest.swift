#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// Names one poster in the disk cache, without its address.
///
/// It takes no token and no request URL. The server ID, user ID and image path only ever reach the
/// disk as part of a SHA-256 digest. Digests are computed when first needed, off the main thread.
public struct PosterCacheRequest: Hashable, Sendable, CustomStringConvertible,
                                  CustomDebugStringConvertible, CustomReflectable {
    public let backend: MediaBackendID
    let sessionRevision: Int
    private let serverID: String?
    private let userID: String?
    private let imagePath: String
    private let pixelWidth: Int
    private let pixelHeight: Int

    /// - Parameter sessionRevision: Counts sign-ins and sign-outs in this process. It decides whether
    ///   a late download may still be saved, and is not part of the name.
    public init(backend: MediaBackendID, serverID: String?, userID: String?, imagePath: String,
                pixelWidth: Int, pixelHeight: Int, sessionRevision: Int) {
        self.backend = backend
        self.serverID = serverID
        self.userID = userID
        self.imagePath = imagePath
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.sessionRevision = sessionRevision
    }

    /// The file's name, or nil when this image must stay in memory only.
    var entryName: String? {
        guard let serverID, !serverID.isEmpty, pixelWidth > 0, pixelHeight > 0, isVersioned else { return nil }
        // Plex reports the account only some time after launch, so it can't be part of the name.
        // `ownerName` keeps Plex accounts apart instead.
        var user = ""
        if backend != .plex {
            guard let userID, !userID.isEmpty else { return nil }
            user = MediaBrowserUserIdentity.normalized(userID)
        }
        return PosterCacheDigest.name(["poster", backend.rawValue, serverID, user, imagePath,
                                       String(pixelWidth), String(pixelHeight)])
    }

    /// Marks whose posters a service's folder holds: one Plex account on any of its servers, or one
    /// Jellyfin or Emby user on one server. Nil while the Plex account is unknown.
    var ownerName: String? {
        guard let userID, !userID.isEmpty else { return nil }
        return backend == .plex
            ? PosterCacheDigest.name(["owner", backend.rawValue, userID])
            : PosterCacheDigest.name(["owner", backend.rawValue, serverID ?? "",
                                      MediaBrowserUserIdentity.normalized(userID)])
    }

    /// True when the server changes this path along with the picture, so a new poster gets a new
    /// name. Jellyfin and Emby put a content tag in it. Plex ends it with the time of the last change.
    private var isVersioned: Bool {
        switch backend {
        case .jellyfin: Self.hasTag(imagePath, scheme: JellyfinFlavor.syntheticScheme)
        case .emby: Self.hasTag(imagePath, scheme: EmbyFlavor.syntheticScheme)
        case .plex: Self.isVersionedPlexPath(imagePath)
        }
    }

    private static func hasTag(_ path: String, scheme: String) -> Bool {
        MediaBrowserSyntheticImageRef.parse(path, scheme: scheme)?.tag?.isEmpty == false
    }

    private static let plexImageKinds: Set<Substring> = [
        "thumb", "art", "banner", "composite", "clearLogo", "squareArt",
    ]

    /// Accepts `/…/<kind>/<digits>` only. A chapter's path also ends in a number, but that is its
    /// position. Plex adds a width and height to a collection's path. Whole addresses and any other
    /// query are refused, because they could hold a token.
    private static func isVersionedPlexPath(_ path: String) -> Bool {
        let halves = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), let path = halves.first,
              !path.contains(where: { "#:%".contains($0) }) else { return false }
        if halves.count == 2 {
            for item in halves[1].split(separator: "&", omittingEmptySubsequences: false) {
                let field = item.split(separator: "=", omittingEmptySubsequences: false)
                guard field.count == 2, field[0] == "width" || field[0] == "height",
                      isNumber(field[1]) else { return false }
            }
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, isNumber(parts[parts.count - 1]) else { return false }
        return plexImageKinds.contains(parts[parts.count - 2])
    }

    private static func isNumber(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }

    public var description: String { "PosterCacheRequest(backend: \(backend.rawValue), source: <redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["source": "<redacted>"], displayStyle: .struct) }
}

enum PosterCacheDigest {
    static func bytes(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        Data(SHA256.hash(data: data))
        #else
        Data(PortableSHA256.digest(data))
        #endif
    }

    /// Each field is preceded by its length, so two fields can't run into each other.
    static func name(_ fields: [String]) -> String {
        var material = Data("labstream-poster-cache-v1".utf8)
        for field in fields {
            withUnsafeBytes(of: UInt64(field.utf8.count).bigEndian) { material.append(contentsOf: $0) }
            material.append(contentsOf: field.utf8)
        }
        return bytes(material).map { String(format: "%02x", $0) }.joined()
    }
}
