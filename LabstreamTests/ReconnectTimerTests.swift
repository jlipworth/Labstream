import AVFoundation
import Foundation
import Testing
@testable import Labstream

/// #863: a film that was reopened on a slow connection ended with an error after 20 seconds of
/// "Reconnecting…", even while data was arriving.
@Suite("Reconnect timer (#863)", .serialized)
@MainActor
struct ReconnectTimerTests {
    typealias Film = AdaptiveBitrateRecoveryTests.Film
    typealias Server = AdaptiveBitrateRecoveryTests.Server

    @Test("A stream that receives data is given more time, until the data stops", arguments: [Server.jellyfin, .emby])
    func dataKeepsTheStreamAlive(server: Server) async throws {
        let (film, media) = try await reconnecting(server)
        defer { film.controller.stop() }
        try #require(await eventually { media.looks >= 5 || film.controller.playbackError.isFailed })
        #expect(!film.controller.playbackError.isFailed, "the film ended while data was arriving")
        #expect(film.controller.reconnectInProgress)
        media.arrives = false
        #expect(await eventually { film.controller.playbackError.isFailed }, "a dead stream never failed")
    }

    @Test("A stream that receives nothing still fails (#33)", arguments: Server.allCases)
    func noDataFails(server: Server) async throws {
        let (film, _) = try await reconnecting(server, arrives: false)
        defer { film.controller.stop() }
        #expect(await eventually { film.controller.playbackError.isFailed })
    }

    @Test("Plex fails after one period, as before")
    func plexIsUnchanged() async throws {
        let (film, _) = try await reconnecting(.plex)
        defer { film.controller.stop() }
        #expect(await eventually { film.controller.playbackError.isFailed })
    }

    /// Starts "Reconnecting…" with a short timer.
    private func reconnecting(_ server: Server, arrives: Bool = true) async throws -> (Film, Media) {
        let film = try await Film(server, adaptive: false)
        let media = Media(arrives: arrives)
        film.controller.receivedMediaForTesting = { media.look() }
        film.controller.reconnectWatchdogSeconds = 0.1
        film.controller.beginReconnectStatus()
        return (film, media)
    }

    /// What the player has received so far. While data arrives, every look finds more.
    @MainActor
    final class Media {
        var arrives: Bool
        private(set) var looks = 0
        private var bytes: Int64 = 1_000

        init(arrives: Bool) { self.arrives = arrives }

        func look() -> PlaybackController.StallProgressSignature {
            looks += 1
            if arrives { bytes += 1 }
            return .init(transferredBytes: bytes, loadedEndMs: 0)
        }
    }
}
