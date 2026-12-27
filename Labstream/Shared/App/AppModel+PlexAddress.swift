import Foundation
import PMSKit

/// A Plex server has several addresses, and the one in use can change while the app runs (#687).
extension AppModel {
    /// Use another address of the selected server. The account, server and tokens stay as they are.
    func movePlexServerAddress(to baseURL: URL, isLocal: Bool) {
        serverBaseURL = baseURL
        selectedServerConnectionIsLocal = isLocal
    }

    /// Whether `url` is the address in use, or for Plex any known address of the selected server.
    func isServerAddress(_ url: URL, for backend: MediaBackendKind) -> Bool {
        serverAddresses(for: backend).contains { BackendURLIdentity.sameBaseURL($0, url) }
    }

    /// The same question for the host and port stored in a system search result or a shortcut.
    func isServerNamespace(_ namespace: String, for backend: MediaBackendKind) -> Bool {
        serverAddresses(for: backend).contains { BackendScopedMediaID.serverNamespace($0) == namespace }
    }

    private func serverAddresses(for backend: MediaBackendKind) -> [URL] {
        guard let current = backendSession(for: backend)?.baseURL else { return [] }
        guard backend == .plex else { return [current] }
        return [current] + (selectedServer?.connections ?? []).compactMap { URL(string: $0.uri) }
    }

    /// Send a browse request with the browse time limit. If the server can't be reached and turns out
    /// to have moved to another of its addresses, the request is sent there once.
    ///
    /// Playback, downloads and server jobs use `client` directly and keep their own limits.
    func sendPlexBrowse(_ request: PlexRequest, session: BackendSession) async throws -> Data {
        var request = request.withBrowseTimeout()
        var session = session
        // Work that started before a move goes straight to the new address.
        if let moved = movedPlexRequest(request, from: session) { (request, session) = moved }
        do {
            return try await client.send(request)
        } catch PlexError.serverUnreachable {
            try Task.checkCancellation()
            if serverBaseURL == session.baseURL { await onPlexConnectionFailed?() }
            try Task.checkCancellation()
            guard let moved = movedPlexRequest(request, from: session) else { throw PlexError.serverUnreachable }
            return try await client.send(moved.request)
        }
    }

    /// `request` at the address in use now, if `session` is the same server and token at an earlier one.
    private func movedPlexRequest(_ request: PlexRequest,
                                  from session: BackendSession) -> (request: PlexRequest, session: BackendSession)? {
        guard let live = backendSession(for: .plex),
              live.serverID != nil, live.serverID == session.serverID, live.token == session.token,
              live.baseURL != session.baseURL else { return nil }
        return request.movedAddress(from: session.baseURL, to: live.baseURL).map { ($0, live) }
    }

    func sendPlexBrowse<Value: Decodable & Sendable>(_ request: PlexRequest, as type: Value.Type) async throws -> Value {
        guard let session = backendSession(for: .plex) else { throw PlexError.serverUnreachable }
        let data = try await sendPlexBrowse(request, session: session)
        return try await Self.decodePlex(type, from: data)
    }

    /// Large pages take a while to decode, so this stays off the main actor.
    @concurrent
    nonisolated private static func decodePlex<Value: Decodable & Sendable>(_ type: Value.Type,
                                                                            from data: Data) async throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw PlexError.decoding(error)
        }
    }
}
