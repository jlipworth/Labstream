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
        try #require(await happens { media.looks >= 5 || film.controller.playbackError.isFailed })
        #expect(!film.controller.playbackError.isFailed, "the film ended while data was arriving")
        #expect(film.controller.reconnectInProgress)
        media.arrives = false
        #expect(await happens { film.controller.playbackError.isFailed }, "a dead stream never failed")
    }

    @Test("Arriving data helps only until the limit", arguments: [Server.jellyfin, .emby], [80.0, 91])
    func theLimitHolds(server: Server, seconds: Double) async throws {
        let (film, _) = try await reconnecting(server, every: 60)
        defer { film.controller.stop() }
        film.controller.reconnectStartedAt = ProcessInfo.processInfo.systemUptime - seconds
        film.controller.handleReconnectTimeout()
        #expect(film.controller.playbackError.isFailed == (seconds > 90))
    }

    /// For example when the viewer lowers the quality while the film reconnects.
    @Test("Another reopen starts the timer afresh", arguments: [Server.jellyfin, .emby])
    func anotherReopenStartsAfresh(server: Server) async throws {
        let (film, _) = try await reconnecting(server, every: 60)
        defer { film.controller.stop() }
        let old = try #require(film.controller.reconnectWatchdogTask)
        film.controller.reconnectStartedAt = ProcessInfo.processInfo.systemUptime - 80
        film.controller.reload(bitrateKbps: 4_000)
        #expect(old.isCancelled, "the old timer can end the new stream")
        let started = try #require(film.controller.reconnectStartedAt)
        #expect(ProcessInfo.processInfo.systemUptime - started < 60, "the old wait counts against the new stream")
        #expect(film.controller.reconnectInProgress)
    }

    /// The old stream had received more than the new one has so far.
    @Test("A new stream's data counts from zero", arguments: [Server.jellyfin, .emby])
    func aNewStreamCountsFromZero(server: Server) async throws {
        let film = try await Film(server, adaptive: false)
        defer { film.controller.stop() }
        film.controller.receivedMediaForTesting = { .init(transferredBytes: 5_000, loadedEndMs: 50_000) }
        film.controller.reconnectWatchdogSeconds = 60
        film.controller.beginReconnectStatus()
        let old = film.controller.player.currentItem
        film.controller.reload(bitrateKbps: 4_000)
        try #require(await happens {
            film.controller.player.currentItem != nil && film.controller.player.currentItem !== old
        })
        film.controller.receivedMediaForTesting = { .init(transferredBytes: 100, loadedEndMs: 1_000) }
        film.controller.handleReconnectTimeout()
        #expect(!film.controller.playbackError.isFailed, "the new stream's data was compared with the old one's")
        #expect(film.controller.reconnectInProgress)
        film.controller.handleReconnectTimeout()
        #expect(film.controller.playbackError.isFailed, "nothing more arrived since then")
    }

    @Test("A failed step up goes back down without waiting for the limit", arguments: [Server.jellyfin, .emby])
    func aFailedStepUpDoesNotWait(server: Server) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.justSteppedUp()
        let media = Media(arrives: true)
        film.controller.receivedMediaForTesting = { media.look() }
        film.controller.beginReconnectStatus()
        film.controller.handleReconnectTimeout()
        try await film.expectSteppedDown()
    }

    @Test("A stream that receives nothing still fails (#33)", arguments: Server.allCases)
    func noDataFails(server: Server) async throws {
        let (film, _) = try await reconnecting(server, arrives: false, every: 60)
        defer { film.controller.stop() }
        film.controller.handleReconnectTimeout()
        #expect(film.controller.playbackError.isFailed)
    }

    @Test("Plex fails after one period, as before")
    func plexIsUnchanged() async throws {
        let (film, _) = try await reconnecting(.plex, every: 60)
        defer { film.controller.stop() }
        film.controller.handleReconnectTimeout()
        #expect(film.controller.playbackError.isFailed)
    }

    /// Starts "Reconnecting…", by default with a short timer.
    private func reconnecting(_ server: Server, arrives: Bool = true,
                              every seconds: TimeInterval = 0.1) async throws -> (Film, Media) {
        let film = try await Film(server, adaptive: false)
        let media = Media(arrives: arrives)
        film.controller.receivedMediaForTesting = { media.look() }
        film.controller.reconnectWatchdogSeconds = seconds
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
