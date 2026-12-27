import Foundation

public struct PlexRequest: Sendable, Equatable {
    public let url: URL
    public let method: String
    public var queryItems: [URLQueryItem] = []
    public var headers: [String: String] = [:]
    public var body: Data? = nil
    /// Seconds to wait without receiving any data. `nil` keeps the session's own limit.
    public var timeout: TimeInterval? = nil
    public init(url: URL, method: String, queryItems: [URLQueryItem] = [],
                headers: [String: String] = [:], body: Data? = nil) {
        self.url = url; self.method = method; self.queryItems = queryItems
        self.headers = headers; self.body = body
    }

    /// The limit for reading libraries and details. A sleeping disk or a large library can keep a
    /// server silent for close to 10 seconds, so this is twice that and matches the player's own limit
    /// for a silent server. It restarts whenever data arrives, so a slow connection is not cut off.
    public static let browseTimeout: TimeInterval = 20

    /// For download planning and for lists the server has to assemble first, such as a whole
    /// discography. These keep the system's usual 60 seconds.
    public static let slowBrowseTimeout: TimeInterval = 60

    /// This request with the browse limit, unless it already has its own.
    public func withBrowseTimeout(_ limit: TimeInterval = browseTimeout) -> PlexRequest {
        var request = self
        request.timeout = timeout ?? limit
        return request
    }

    /// The same request at another address of the same server, or `nil` if it isn't under `old`.
    public func movedAddress(from old: URL, to new: URL) -> PlexRequest? {
        func base(_ url: URL) -> String {
            let text = url.absoluteString
            return text.hasSuffix("/") ? String(text.dropLast()) : text
        }
        let prefix = base(old) + "/"
        let text = url.absoluteString
        guard text.hasPrefix(prefix), let moved = URL(string: base(new) + "/" + text.dropFirst(prefix.count)) else {
            return nil
        }
        var request = PlexRequest(url: moved, method: method, queryItems: queryItems, headers: headers, body: body)
        request.timeout = timeout
        return request
    }
}
