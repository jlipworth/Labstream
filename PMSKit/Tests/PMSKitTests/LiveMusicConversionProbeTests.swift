import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Opt-in probe of converted music on real Jellyfin and Emby servers (#713). It starts two songs
/// at a low bitrate with the app's own requests, stops the first and reads on in the second.
///
/// Reading on also passes when a server restarts a stopped conversion on demand, so this cannot
/// prove that the second one kept running. Only the server's own files or log show that.
@Suite(.serialized)
struct LiveMusicConversionProbeTests {
    private let transport = LiveProbeTransport()

    @Test func embyConvertsTwoSongsUnderTheirOwnSessions() async throws {
        guard let cfg = LiveMediaBrowserConfig.emby() else { return skip("EMBY") }
        let identity = cfg.embyIdentity
        try await probe("EMBY", cfg: cfg,
            items: EmbyLibrary.itemsRequest(server: cfg.server, token: cfg.token, identity: identity,
                                            userId: cfg.userId, recursive: true, includeItemTypes: "Audio"),
            decode: { try JSONDecoder().decode(EmbyItemsResponse.self, from: $0).items.compactMap { $0.toMediaItem() } },
            audio: { try EmbyLibrary.audioStreamURL(server: cfg.server, identity: identity, userId: cfg.userId,
                                                    itemId: $0, playSessionId: $1, maxStreamingBitrate: 320_000) },
            authorize: { EmbyLibrary.authenticatedRequest(url: $0, token: cfg.token, identity: identity,
                                                          userId: cfg.userId) },
            stop: { try EmbyLibrary.activeEncodingStopRequest(server: cfg.server, token: cfg.token, identity: identity,
                                                              userId: cfg.userId, deviceId: identity.deviceId,
                                                              playSessionId: $0) })
    }

    @Test func jellyfinConvertsTwoSongsUnderTheirOwnSessions() async throws {
        guard let cfg = LiveMediaBrowserConfig.jellyfin() else { return skip("JELLYFIN") }
        let identity = cfg.jellyfinIdentity
        try await probe("JELLYFIN", cfg: cfg,
            items: JellyfinLibrary.itemsRequest(server: cfg.server, token: cfg.token, identity: identity,
                                                userId: cfg.userId, recursive: true, includeItemTypes: "Audio"),
            decode: { try JSONDecoder().decode(JellyfinItemsResponse.self, from: $0).items.compactMap { $0.toMediaItem() } },
            audio: { try JellyfinLibrary.audioStreamURL(server: cfg.server, identity: identity, userId: cfg.userId,
                                                        itemId: $0, playSessionId: $1, maxStreamingBitrate: 320_000) },
            authorize: { JellyfinLibrary.authenticatedRequest(url: $0, token: cfg.token, identity: identity) },
            stop: { try JellyfinLibrary.activeEncodingStopRequest(server: cfg.server, token: cfg.token, identity: identity,
                                                                  deviceId: identity.deviceId, playSessionId: $0) })
    }

    private func skip(_ name: String) {
        print(">>> MUSIC \(name) VERDICT: SKIP. No server configured.")
    }

    private func probe(_ name: String, cfg: LiveMediaBrowserConfig, items: URLRequest,
                       decode: (Data) throws -> [MediaItem],
                       audio: (_ item: String, _ session: String) throws -> URL,
                       authorize: (URL) -> URLRequest,
                       stop: (_ session: String) throws -> URLRequest) async throws {
        let songs = try decode(await get(items)).filter { $0.media?.first?.container?.lowercased() == "flac" }
        try #require(songs.count >= 2, "needs two FLAC songs")
        let sessions = [UUID().uuidString, UUID().uuidString]
        do {
            var playlists: [[URL]] = []
            for (song, session) in zip(songs, sessions) {
                let segments = try await self.segments(audio(song.ratingKey, session), authorize: authorize)
                #expect(try await !get(authorize(#require(segments.first))).isEmpty)
                playlists.append(segments)
            }
            #expect(try await transport.send(stop(sessions[0])).status / 100 == 2)
            #expect(try await !get(authorize(#require(playlists[1].last))).isEmpty)
        } catch {
            for session in sessions { _ = try? await transport.send(stop(session)) }
            throw error
        }
        #expect(try await transport.send(stop(sessions[1])).status / 100 == 2)
        print(">>> MUSIC \(name) VERDICT: PASS. Two songs converted, each stopped by its own session.")
    }

    /// Follows the playlist down to its segment addresses.
    private func segments(_ address: URL, authorize: (URL) -> URLRequest) async throws -> [URL] {
        var url = address
        for _ in 0..<3 {
            let text = String(decoding: try await get(authorize(url)), as: UTF8.self)
            try #require(text.hasPrefix("#EXTM3U"), "the server did not convert this song")
            let base = url
            let lines = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
                .compactMap { URL(string: String($0), relativeTo: base)?.absoluteURL }
            if text.contains("#EXTINF") { return lines }
            url = try #require(lines.first)
        }
        Issue.record("no segments")
        return []
    }

    private func get(_ request: URLRequest) async throws -> Data {
        let (data, status) = try await transport.send(request)
        try #require(status == 200)
        return data
    }
}
