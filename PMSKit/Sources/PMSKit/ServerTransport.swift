import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Follows a redirect on the same host, and keeps `https` once a request uses it. Any other redirect
/// ends the request with its own status.
public final class ServerRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    public static let shared = ServerRedirectPolicy()

    public static func allows(from source: URL?, to target: URL?) -> Bool {
        guard let source, let target, let host = source.host?.lowercased(),
              target.host?.lowercased() == host else { return false }
        return !(source.scheme?.lowercased() == "https" && target.scheme?.lowercased() != "https")
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let source = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
        completionHandler(Self.allows(from: source, to: request.url) ? request : nil)
    }
}

public extension URLSession {
    /// `data(for:)` for a request that carries the user's sign-in.
    func serverData(for request: URLRequest,
                    gate: ServerAddressGate = .shared) async throws -> (Data, URLResponse) {
        try await gate.check(request.url)
        return try await data(for: request, delegate: ServerRedirectPolicy.shared)
    }

    #if !canImport(FoundationNetworking)
    /// `bytes(for:)` for a request that carries the user's sign-in.
    func serverBytes(for request: URLRequest,
                     gate: ServerAddressGate = .shared) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await gate.check(request.url)
        return try await bytes(for: request, delegate: ServerRedirectPolicy.shared)
    }
    #endif
}
