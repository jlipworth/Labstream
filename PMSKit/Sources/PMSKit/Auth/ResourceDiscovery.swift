import Foundation

/// Server discovery via plex.tv resources, plus connection ranking.
///
/// The resources endpoint returns every server/device the account can reach,
/// each with one or more candidate connections (local LAN, remote public, relay).
/// `rankedConnections` orders them so we prefer a direct local connection, then any
/// direct (non-relay) connection, before falling back to a relay.
public enum ResourceDiscovery {
    static let base = URL(string: "https://clients.plex.tv/api/v2/resources")!

    /// Request descriptor for `GET https://clients.plex.tv/api/v2/resources`.
    /// `includeHttps=1` asks plex.tv to include the HTTPS connection URIs
    /// (the `*.plex.direct` hostnames with valid certs).
    public static func resourcesRequest(token: String, identity: ClientIdentity) -> PlexRequest {
        PlexRequest(url: base, method: "GET",
                    queryItems: [
                        .init(name: "includeHttps", value: "1"),
                        .init(name: "includeRelay", value: "1"),
                    ],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// Rank candidate connections by *preference priority*: local first, then
    /// non-relay, then relay. Within one kind, `https` comes before `http`. Otherwise the
    /// server's own order stays.
    ///
    /// NOTE: priority is not reachability. A server advertises every interface it
    /// has as a "local" connection — including container/VPN/virtual interfaces
    /// (e.g. a Docker `10.42.x.x` bridge) that no real client can reach. Callers
    /// MUST probe these in order and use the first that actually responds.
    /// See `AuthManager.firstReachable`.
    public static func rankedConnections(_ connections: [PlexConnection]) -> [PlexConnection] {
        connections
            .enumerated()
            .sorted { lhs, rhs in
                let a = lhs.element, b = rhs.element
                if a.local != b.local { return a.local && !b.local }
                if a.relay != b.relay { return !a.relay && b.relay }
                if a.isSecure != b.isSecure { return a.isSecure }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// The order for testing a server again while `current` is in use. Only a better kind of address
    /// (LAN, then remote, then relay) comes before it, so equally good ones never take turns.
    public static func recheckOrder(_ connections: [PlexConnection],
                                    current: URL,
                                    currentIsLocal: Bool) -> [PlexConnection] {
        func kind(_ connection: PlexConnection) -> Int {
            connection.local ? 0 : connection.relay ? 2 : 1
        }
        let ranked = rankedConnections(connections)
        guard let inUse = ranked.first(where: { URL(string: $0.uri) == current }) else {
            // The server no longer lists this address. Keep it while it answers.
            return [PlexConnection(uri: current.absoluteString, local: currentIsLocal, relay: false)] + ranked
        }
        let others = ranked.filter { $0 != inUse }
        return others.filter { kind($0) < kind(inUse) } + [inUse] + others.filter { kind($0) >= kind(inUse) }
    }

    /// Which addresses in `recheckOrder` may win before every one ahead of them has failed: the current
    /// one and better direct ones. The rest wait, because a slow current address has not failed.
    public static func recheckEarlyWinners(_ order: [PlexConnection], current: URL) -> [Bool] {
        let inUse = order.firstIndex { URL(string: $0.uri) == current } ?? order.startIndex
        return order.indices.map { $0 <= inUse && !order[$0].relay }
    }
}

/// Top-level response from `GET /api/v2/resources` (a JSON array of devices).
public struct ResourcesResponse: Decodable, Sendable {
    public let devices: [PlexDevice]
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.devices = try container.decode([PlexDevice].self)
    }
    public init(devices: [PlexDevice]) {
        self.devices = devices
    }
}

/// A server/device the account can reach.
public struct PlexDevice: Decodable, Sendable, Identifiable {
    public let name: String
    public let clientIdentifier: String
    public let provides: String?
    public let accessToken: String?
    /// Whether the signed-in account owns this server. `nil` when plex.tv does not say.
    public let owned: Bool?
    /// PMS version string (e.g. "1.40.2.8395-abcdef123"), as advertised in the
    /// resources payload. Display-only (#26 Settings); absent for non-server devices.
    public let productVersion: String?
    public let connections: [PlexConnection]

    public var id: String { clientIdentifier }

    /// The token for requests to this server. plex.tv issues one for each server. On a server the
    /// account owns, the account token works too.
    public func serverToken(accountToken: String) -> String? {
        if let accessToken, !accessToken.isEmpty { return accessToken }
        return owned == true ? accountToken : nil
    }

    enum CodingKeys: String, CodingKey {
        case name
        case clientIdentifier
        case provides
        case accessToken
        case owned
        case productVersion
        case connections = "connections"
    }

    public init(name: String, clientIdentifier: String, provides: String? = nil,
                accessToken: String? = nil, owned: Bool? = nil, productVersion: String? = nil,
                connections: [PlexConnection]) {
        self.name = name
        self.clientIdentifier = clientIdentifier
        self.provides = provides
        self.accessToken = accessToken
        self.owned = owned
        self.productVersion = productVersion
        self.connections = connections
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.clientIdentifier = try c.decodeIfPresent(String.self, forKey: .clientIdentifier) ?? ""
        self.provides = try c.decodeIfPresent(String.self, forKey: .provides)
        self.accessToken = try c.decodeIfPresent(String.self, forKey: .accessToken)
        self.owned = try c.decodeIfPresent(Bool.self, forKey: .owned)
        self.productVersion = try c.decodeIfPresent(String.self, forKey: .productVersion)
        self.connections = try c.decodeIfPresent([PlexConnection].self, forKey: .connections) ?? []
    }
}

/// One candidate connection to a device.
public struct PlexConnection: Decodable, Sendable, Equatable {
    public let uri: String
    public let local: Bool
    public let relay: Bool

    var isSecure: Bool { uri.lowercased().hasPrefix("https:") }

    enum CodingKeys: String, CodingKey {
        case uri
        case local
        case relay
    }

    public init(uri: String, local: Bool, relay: Bool) {
        self.uri = uri
        self.local = local
        self.relay = relay
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? ""
        self.local = try c.decodeIfPresent(Bool.self, forKey: .local) ?? false
        self.relay = try c.decodeIfPresent(Bool.self, forKey: .relay) ?? false
    }
}
