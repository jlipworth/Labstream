import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `/System/Info/Public` shape — unauthenticated, used for pre-login validation.
public struct EmbyServerInfo: Decodable, Sendable, Equatable {
    public let serverName: String?
    public let version: String?
    public let id: String?

    enum CodingKeys: String, CodingKey {
        case serverName = "ServerName"
        case version = "Version"
        case id = "Id"
    }
}

public enum EmbyAuth {
    /// Build the canonical Emby identity header value (`Emby UserId="..", Client="..", ...`).
    public static func authorizationHeader(identity: EmbyClientIdentity,
                                           userId: String? = nil,
                                           token: String? = nil) -> String {
        MediaBrowserAuth.headerValue(scheme: "Emby", parameters: [
            ("UserId", userId),
            ("Client", identity.client),
            ("Device", identity.device),
            ("DeviceId", identity.deviceId),
            ("Version", identity.version),
            ("Token", token),
        ])
    }

    /// Apply BOTH the identity `Authorization` header AND, when a token is present, the
    /// `X-Emby-Token` header. REDACT the token in any log/diagnostic string.
    static func applyAuth(to request: inout URLRequest,
                          identity: EmbyClientIdentity,
                          userId: String? = nil,
                          token: String? = nil) {
        request.setValue(authorizationHeader(identity: identity, userId: userId, token: token),
                         forHTTPHeaderField: "Authorization")
        if let token, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }
    }

    /// `GET /System/Info/Public` — UNAUTHENTICATED. Used for pre-login validation.
    public static func serverInfoRequest(server: URL) throws -> URLRequest {
        let url = try MediaBrowserPlayback.trustedURL(server: server, path: "/System/Info/Public")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    /// `POST /Users/AuthenticateByName` with `{"Username","Pw"}` plus the identity header
    /// and no token. Never persist or log the password.
    public static func authenticateByNameRequest(server: URL,
                                                 username: String,
                                                 password: String,
                                                 identity: EmbyClientIdentity) throws -> URLRequest {
        try MediaBrowserAuth.authenticateByNameRequest(
            dialect: .emby, server: server, username: username, password: password, identity: identity)
    }

    /// `POST /Sessions/Logout`. Clear the local session even if this fails.
    public static func logoutRequest(server: URL,
                                     token: String,
                                     identity: EmbyClientIdentity,
                                     userId: String) throws -> URLRequest {
        try MediaBrowserAuth.logoutRequest(
            dialect: .emby, server: server, token: token, identity: identity, userId: userId)
    }

    /// Authenticated user identity probe (`/Users/{id}`).
    public static func currentUserRequest(server: URL,
                                          token: String,
                                          identity: EmbyClientIdentity,
                                          userId: String) throws -> URLRequest {
        try MediaBrowserAuth.currentUserRequest(
            dialect: .emby, server: server, token: token, identity: identity, userId: userId)
    }
}
