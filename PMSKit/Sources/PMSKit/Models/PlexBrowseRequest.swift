import Foundation

/// Pure request builders for Plex library browsing.
///
/// These methods only describe requests; callers retain ownership of execution,
/// decoding, retries, and UI state. Keeping the wire shape in PMSKit makes the
/// browse API independently testable without changing the app's networking path.
public enum PlexBrowseRequest {
    /// `GET /library/sections` — the libraries available on the server.
    public static func sections(server: URL,
                                token: String,
                                identity: ClientIdentity) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/sections"),
                    method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/sections/<key>/firstCharacter` — initials and item counts.
    public static func firstCharacters(server: URL,
                                       token: String,
                                       identity: ClientIdentity,
                                       sectionKey: String,
                                       type: Int? = nil) -> PlexRequest {
        var queryItems: [URLQueryItem] = []
        if let type { queryItems.append(.init(name: "type", value: String(type))) }
        return PlexRequest(
            url: server.appendingPathComponent("/library/sections/\(sectionKey)/firstCharacter"),
            method: "GET",
            queryItems: queryItems,
            headers: PlexHeaders.standard(identity: identity, token: token)
        )
    }

    /// `GET /hubs` — the home-screen hubs.
    public static func hubs(server: URL,
                            token: String,
                            identity: ClientIdentity) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/hubs"),
                    method: "GET",
                    queryItems: [.init(name: "count", value: "20")],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/onDeck` — the global Continue Watching / On Deck list.
    public static func onDeck(server: URL,
                              token: String,
                              identity: ClientIdentity) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/onDeck"),
                    method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /hubs/search?query=` — global search grouped into hubs.
    public static func search(server: URL,
                              token: String,
                              identity: ClientIdentity,
                              query: String) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/hubs/search"),
                    method: "GET",
                    queryItems: [
                        .init(name: "query", value: query),
                        .init(name: "limit", value: "30"),
                    ],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/metadata/<ratingKey>/children` — one hierarchy level (show → seasons or
    /// season → episodes). Requests chapters/markers inline so resolved episodes are player-ready.
    public static func children(server: URL,
                                token: String,
                                identity: ClientIdentity,
                                ratingKey: String) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/metadata/\(ratingKey)/children"),
                    method: "GET",
                    queryItems: [
                        .init(name: "includeChapters", value: "1"),
                        .init(name: "includeMarkers", value: "1"),
                    ],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/metadata/<ratingKey>/similar` — the "More Like This" items for a movie or
    /// show.
    public static func similar(server: URL,
                               token: String,
                               identity: ClientIdentity,
                               ratingKey: String,
                               count: Int = 20) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/metadata/\(ratingKey)/similar"),
                    method: "GET",
                    queryItems: [.init(name: "count", value: String(max(count, 1)))],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/metadata/<ratingKey>/allLeaves` — every episode of a show (with view
    /// state), used to pick the show page's resume episode.
    public static func allLeaves(server: URL,
                                 token: String,
                                 identity: ClientIdentity,
                                 ratingKey: String) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/metadata/\(ratingKey)/allLeaves"),
                    method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `GET /library/metadata/<ratingKey>` — full detail/player metadata.
    public static func metadata(server: URL,
                                token: String,
                                identity: ClientIdentity,
                                ratingKey: String) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/library/metadata/\(ratingKey)"),
                    method: "GET",
                    queryItems: [
                        .init(name: "includeChapters", value: "1"),
                        .init(name: "includeMarkers", value: "1"),
                        .init(name: "includeExtras", value: "1"),
                    ],
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }
}
