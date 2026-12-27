import Foundation

/// The session for requests to a media server that carry the account's token in the address or a
/// header. `URLSession.shared` saves such requests in the app's web cache on disk (#609).
///
/// Playback asks the server for a decision and then for playlists and segments. Both go through this
/// session, so the second request reuses the connection the first one opened.
enum ServerSession {
    static let shared = URLSession(configuration: configuration())

    /// An ephemeral session keeps cookies and credentials in memory, so a proxy in front of the server
    /// that relies on a cookie still works. Responses are not kept at all, because segments are large.
    private static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return configuration
    }

    /// Earlier versions sent these requests through `URLSession.shared`. This removes what it saved.
    static func clearSavedRequestsOnce(cache: URLCache = .shared, defaults: UserDefaults = .standard) {
        // Counts up when another request moves here, so that builds that cleared before do it again.
        let key = "server.sharedCacheCleared.2"
        guard !defaults.bool(forKey: key) else { return }
        cache.removeAllCachedResponses()
        defaults.set(true, forKey: key)
    }
}
