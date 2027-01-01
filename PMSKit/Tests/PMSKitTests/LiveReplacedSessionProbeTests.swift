import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// #810: a reopened stream has a new play session. If the old one is never stopped, Emby times it out
/// about a minute later and saves its older position over the one the film was closed at.
///
/// Opt-in, like the other live probes. Reports to a TEST ACCOUNT, so it needs the timeline write
/// opt-in and a film with no watch state, which it clears again. Reports go out in the order the
/// app's `TimelineReporter` uses, with the same `MediaBrowserReplacedSessions`.
struct LiveReplacedSessionProbeTests {
    /// Without the stop this only records what Emby does; `true` is what the app sends. One at a time,
    /// because both use the same film.
    @Test(.serialized, arguments: [false, true])
    func emby(stopsReplacedSession: Bool) async throws {
        let result = try await closeAfterReopen(.emby, .emby(), stopsReplacedSession: stopsReplacedSession)
        guard let result, stopsReplacedSession else { return }
        #expect(result.afterTimeout == result.atClose, "the replaced session moved the position back")
    }

    /// Jellyfin gets no such stop, so its position must hold without one.
    @Test func jellyfin() async throws {
        let result = try await closeAfterReopen(.jellyfin, .jellyfin(), stopsReplacedSession: false)
        guard let result else { return }
        #expect(result.afterTimeout == result.atClose, "the replaced session moved the position back")
    }

    private struct State: Equatable { let plays: Int, seconds: Int, watched: Bool }
    private struct Unusable: Error, CustomStringConvertible { let description: String }

    private func closeAfterReopen(_ backend: LiveMediaBrowserBrowseTimelineRunner.Backend,
                                  _ config: LiveMediaBrowserConfig?,
                                  stopsReplacedSession: Bool) async throws -> (atClose: State, afterTimeout: State)? {
        guard let cfg = config, cfg.allowsTimelineWrite else {
            print(">>> REPLACED VERDICT: SKIP — set \(backend.missingCredsHint) and the timeline write opt-in.")
            return nil
        }
        let server = Server(backend: backend, cfg: cfg)
        guard try await server.state() == State(plays: 0, seconds: 0, watched: false) else {
            throw Unusable(description: "the test film has watch state; clear it first")
        }
        do {
            let result = try await server.closeAfterReopen(stopsReplacedSession: stopsReplacedSession)
            try await server.clearWatchState()
            return result
        } catch {
            try? await server.clearWatchState()
            throw error
        }
    }

    private struct Server {
        let backend: LiveMediaBrowserBrowseTimelineRunner.Backend
        let cfg: LiveMediaBrowserConfig
        let transport = LiveProbeTransport()

        private var library: MediaBrowserLibrary { .init(dialect: backend == .emby ? .emby : .jellyfin) }
        private var identity: MediaBrowserClientIdentity { backend == .emby ? cfg.embyIdentity : cfg.jellyfinIdentity }

        func closeAfterReopen(stopsReplacedSession: Bool) async throws -> (atClose: State, afterTimeout: State) {
            let runner = LiveMediaBrowserBrowseTimelineRunner(backend: backend)
            let old = try await runner.negotiatePlayback(cfg, startTimeTicks: 0)
            var replaced = MediaBrowserReplacedSessions<MediaBrowserPlaybackOpenResult>()
            func report(_ event: MediaBrowserPlaybackProgressRequestEvent,
                        _ playback: MediaBrowserPlaybackOpenResult, seconds: Int) async throws {
                if stopsReplacedSession {
                    for entry in replaced.takeDue(before: playback.playSessionId, isFinalStop: event == .stopped) {
                        try await send(.stopped, entry.session, seconds: entry.positionMs / 1_000)
                        replaced.recordStopped(playSessionID: entry.playSessionID)
                    }
                    replaced.recordReport(playback, playSessionID: playback.playSessionId, positionMs: seconds * 1_000)
                }
                try await send(event, playback, seconds: seconds)
            }
            try await report(.playing, old, seconds: 100)
            try await report(.progress, old, seconds: 105)

            let new = try await runner.negotiatePlayback(cfg, startTimeTicks: 300 * 10_000_000)
            #expect(new.playSessionId != old.playSessionId)
            try await report(.progress, new, seconds: 300)
            let shown = try await shownSeconds()
            #expect(shown == [300], "the server shows the film playing from the new session")
            try await report(.stopped, new, seconds: 310)
            let atClose = try await state()
            #expect(atClose == State(plays: 1, seconds: 310, watched: false))
            try await Task.sleep(for: .seconds(70))
            let afterTimeout = try await state()
            print(">>> REPLACED \(backend.displayName) stop=\(stopsReplacedSession): shown playing at \(shown), "
                  + "closed at \(atClose.seconds)s, 70 s later \(afterTimeout.seconds)s, plays \(afterTimeout.plays)")
            #expect(afterTimeout.plays == 1)
            return (atClose, afterTimeout)
        }

        func state() async throws -> State {
            struct Item: Decodable {
                struct Values: Decodable { let PlayCount: Int?; let PlaybackPositionTicks: Int?; let Played: Bool? }
                let UserData: Values
            }
            let data = try await get("Users/\(cfg.userId)/Items/\(cfg.itemId)")
            let values = try JSONDecoder().decode(Item.self, from: data).UserData
            return State(plays: values.PlayCount ?? 0, seconds: (values.PlaybackPositionTicks ?? 0) / 10_000_000,
                         watched: values.Played ?? false)
        }

        /// Where the server shows this probe's device playing the film.
        private func shownSeconds() async throws -> [Int] {
            struct Session: Decodable {
                struct Item: Decodable { let Id: String }
                struct Play: Decodable { let PositionTicks: Int? }
                let DeviceId: String?
                let NowPlayingItem: Item?
                let PlayState: Play?
            }
            return try await JSONDecoder().decode([Session].self, from: get("Sessions"))
                .filter { $0.DeviceId == cfg.deviceId && $0.NowPlayingItem?.Id == cfg.itemId }
                .map { ($0.PlayState?.PositionTicks ?? 0) / 10_000_000 }
        }

        func clearWatchState() async throws {
            try await checked(library.markPlayedRequest(server: cfg.server, token: cfg.token, identity: identity,
                                                        userId: cfg.userId, itemId: cfg.itemId, played: false))
        }

        private func send(_ event: MediaBrowserPlaybackProgressRequestEvent,
                          _ playback: MediaBrowserPlaybackOpenResult, seconds: Int) async throws {
            let url = try #require(MediaBrowserURL.join(server: cfg.server, pathOrURLString: event.endpoint.rawValue))
            try await checked(MediaBrowserPlaybackProgressRequestPlan(
                url: url, authDialect: backend == .emby ? .emby(cfg.embyIdentity) : .jellyfin(cfg.jellyfinIdentity),
                event: event,
                payload: .init(userId: cfg.userId, itemId: cfg.itemId, mediaSourceId: playback.mediaSourceId,
                               playSessionId: playback.playSessionId, playMethod: playback.playMethod,
                               positionTicks: seconds * 10_000_000)).request(token: cfg.token))
        }

        private func get(_ path: String) async throws -> Data {
            let url = try #require(MediaBrowserURL.join(server: cfg.server, pathOrURLString: path))
            return try await checked(library.authenticatedRequest(url: url, token: cfg.token, identity: identity,
                                                                  userId: cfg.userId))
        }

        @discardableResult
        private func checked(_ request: URLRequest) async throws -> Data {
            let (data, status) = try await transport.send(request)
            guard (200..<300).contains(status) else { throw MediaBrowserRequestError.httpStatus(status) }
            return data
        }
    }
}
