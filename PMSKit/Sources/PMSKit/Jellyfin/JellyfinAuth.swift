import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct JellyfinQuickConnectResult: Decodable, Sendable, Equatable {
    public let authenticated: Bool
    public let secret: String?
    public let code: String?
    public let deviceId: String?
    public let deviceName: String?
    public let appName: String?
    public let appVersion: String?
    public let dateAdded: Date?

    enum CodingKeys: String, CodingKey {
        case authenticated = "Authenticated"
        case secret = "Secret"
        case code = "Code"
        case deviceId = "DeviceId"
        case deviceName = "DeviceName"
        case appName = "AppName"
        case appVersion = "AppVersion"
        case dateAdded = "DateAdded"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authenticated = try c.decodeIfPresent(Bool.self, forKey: .authenticated) ?? false
        secret = try c.decodeIfPresent(String.self, forKey: .secret)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion)
        if let rawDate = try c.decodeIfPresent(String.self, forKey: .dateAdded) {
            dateAdded = Self.parseDate(rawDate)
        } else {
            dateAdded = nil
        }
    }

    private static func parseDate(_ rawValue: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: rawValue) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: rawValue)
    }
}

public enum JellyfinAuth {
    public static func authorizationHeader(identity: JellyfinClientIdentity,
                                           token: String? = nil) -> String {
        MediaBrowserAuth.headerValue(scheme: "MediaBrowser", parameters: [
            ("Client", identity.client),
            ("Device", identity.device),
            ("DeviceId", identity.deviceId),
            ("Version", identity.version),
            ("Token", token),
        ])
    }

    public static func authenticateByNameRequest(server: URL,
                                                 username: String,
                                                 password: String,
                                                 identity: JellyfinClientIdentity) throws -> URLRequest {
        try MediaBrowserAuth.authenticateByNameRequest(
            dialect: .jellyfin, server: server, username: username, password: password, identity: identity)
    }

    /// `POST /Sessions/Logout` for an explicit user-initiated sign-out.
    public static func logoutRequest(server: URL,
                                     token: String,
                                     identity: JellyfinClientIdentity) -> URLRequest {
        // Jellyfin's logout path only appends a relative path component and cannot throw.
        try! MediaBrowserAuth.logoutRequest(
            dialect: .jellyfin, server: server, token: token, identity: identity)
    }

    /// Current-user identity probe (`/Users/Me`).
    public static func currentUserRequest(server: URL,
                                          token: String,
                                          identity: JellyfinClientIdentity) -> URLRequest {
        try! MediaBrowserAuth.currentUserRequest(
            dialect: .jellyfin, server: server, token: token, identity: identity)
    }

    public static func quickConnectEnabledRequest(server: URL,
                                                  identity: JellyfinClientIdentity) -> URLRequest {
        quickConnectRequest(url: server.appendingPathComponent("QuickConnect/Enabled"),
                            method: "GET", identity: identity)
    }

    public static func initiateQuickConnectRequest(server: URL,
                                                   identity: JellyfinClientIdentity) -> URLRequest {
        quickConnectRequest(url: server.appendingPathComponent("QuickConnect/Initiate"),
                            method: "POST", identity: identity)
    }

    public static func quickConnectStateRequest(server: URL,
                                                secret: String,
                                                identity: JellyfinClientIdentity) throws -> URLRequest {
        let url = try quickConnectStateURL(server: server, secret: secret)
        return quickConnectRequest(url: url, method: "GET", identity: identity)
    }

    public static func authenticateWithQuickConnectRequest(server: URL,
                                                           secret: String,
                                                           identity: JellyfinClientIdentity) throws -> URLRequest {
        var req = quickConnectRequest(
            url: server.appendingPathComponent("Users/AuthenticateWithQuickConnect"),
            method: "POST", identity: identity)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Secret": secret], options: [.sortedKeys])
        return req
    }

    private static func quickConnectRequest(url: URL,
                                            method: String,
                                            identity: JellyfinClientIdentity) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(authorizationHeader(identity: identity), forHTTPHeaderField: "Authorization")
        return req
    }

    private static func quickConnectStateURL(server: URL, secret: String) throws -> URL {
        let endpoint = server.appendingPathComponent("QuickConnect/Connect")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw MediaBrowserServerURLError.invalid
        }
        components.queryItems = [URLQueryItem(name: "secret", value: secret)]
        guard let url = components.url else { throw MediaBrowserServerURLError.invalid }
        return url
    }
}
