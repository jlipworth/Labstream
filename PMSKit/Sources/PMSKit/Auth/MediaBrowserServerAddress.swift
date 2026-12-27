import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Finds the address to use for a Jellyfin or Emby server when the one the user entered redirects.
///
/// It asks the entered address for the server's public details, which needs no sign-in, and looks at
/// where the answer came from. Signing in then goes straight to that address.
public enum MediaBrowserServerAddress {
    public enum Answer: Equatable, Sendable {
        /// A server answered here. This is the entered address unless it redirects.
        case server(URL, id: String)
        /// The address redirects to another host that is not a media server, such as a login page.
        case otherSite(host: String)
        /// The address redirects from `https` to `http`, which is not followed.
        case withoutHTTPS(host: String)
        /// No usable answer. Signing in at the entered address reports what is wrong.
        case unknown
    }

    public static func find(at address: URL, load: ServerAddressGate.Load) async -> Answer {
        guard var request = try? MediaBrowserIdentityCheck.request(at: address) else { return .unknown }
        request.timeoutInterval = 5
        guard let (data, response) = try? await load(request) else { return .unknown }
        return answer(at: address, data: data, response: response)
    }

    static func answer(at address: URL, data: Data, response: URLResponse) -> Answer {
        guard let http = response as? HTTPURLResponse, let final = http.url, let host = final.host else { return .unknown }
        if (300..<400).contains(http.statusCode) {
            // Only a redirect to `http` is left unfollowed.
            let target = http.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: final) }
            return .withoutHTTPS(host: target?.host ?? host)
        }
        if address.scheme?.lowercased() == "https", final.scheme?.lowercased() != "https" { return .withoutHTTPS(host: host) }
        let isSameHost = host.lowercased() == address.host?.lowercased()
        guard (200..<300).contains(http.statusCode),
              let id = try? JSONDecoder().decode(EmbyServerInfo.self, from: data).id, !id.isEmpty,
              let base = base(of: final) else { return isSameHost ? .unknown : .otherSite(host: host) }
        return .server(isSamePlace(base, address) ? address : base, id: id)
    }

    /// The server's own address, without the question that was asked there. A server behind a proxy keeps
    /// its path.
    private static func base(of answered: URL) -> URL? {
        let question = "/System/Info/Public"
        guard var parts = URLComponents(url: answered, resolvingAgainstBaseURL: true),
              parts.percentEncodedPath.lowercased().hasSuffix(question.lowercased()) else { return nil }
        parts.percentEncodedPath = String(parts.percentEncodedPath.dropLast(question.count))
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    private static func isSamePlace(_ a: URL, _ b: URL) -> Bool {
        func path(_ url: URL) -> String { url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path }
        return MediaBrowserURL.isSameOrigin(a, server: b) && path(a) == path(b)
    }

    /// The address as a person would enter it. `https` is assumed when none is given.
    public static func displayText(_ address: URL) -> String {
        let text = address.absoluteString
        return text.lowercased().hasPrefix("https://") ? String(text.dropFirst("https://".count)) : text
    }
}

/// Follows a public question to any host, but not from `https` to `http`. Signed-in requests use
/// `ServerRedirectPolicy`.
public final class PublicRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    public static let shared = PublicRedirectPolicy()

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let leavesHTTPS = response.url?.scheme?.lowercased() == "https" && request.url?.scheme?.lowercased() != "https"
        completionHandler(leavesHTTPS ? nil : request)
    }
}
