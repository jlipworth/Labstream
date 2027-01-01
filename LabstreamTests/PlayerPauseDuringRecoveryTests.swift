import AVFoundation
import Foundation
import Testing
@testable import Labstream
#if !os(macOS)
import UIKit
#endif

/// A pause has to hold while the app reconnects or replaces a stream.
@Suite("Pausing while a stream recovers", .serialized)
@MainActor
struct PlayerPauseDuringRecoveryTests {
    typealias Film = AdaptiveBitrateRecoveryTests.Film
    typealias Server = AdaptiveBitrateRecoveryTests.Server

    // MARK: - Reconnecting

    @Test("A paused film doesn't end in an error, and Play starts the timer again", arguments: Server.allCases)
    func aPauseStopsTheReconnectTimer(server: Server) async throws {
        let film = try await reconnecting(server, every: 0.1)
        defer { film.controller.stop() }
        film.controller.requestPause()
        try await Task.sleep(for: .milliseconds(500)) // Five periods of the timer.
        #expect(!film.controller.playbackError.isFailed, "the paused film ended in an error")
        #expect(film.controller.reconnectWatchdogTask == nil)
        film.controller.requestPlay()
        #expect(await happens { film.controller.playbackError.isFailed }, "the timer never started again")
    }

    /// "Reconnecting…" offers only Close.
    @Test("A paused film shows its controls instead of \"Reconnecting…\"", arguments: Server.allCases)
    func aPausedFilmShowsPlay(server: Server) async throws {
        let film = try await reconnecting(server)
        defer { film.controller.stop() }
        #expect(film.controller.resolvedTransportStatus() == .reconnecting)
        film.controller.requestPause()
        #expect(film.controller.resolvedTransportStatus() != .reconnecting)
        #expect(film.controller.transport.showsPausedControl)
        film.controller.requestPlay()
        #expect(film.controller.resolvedTransportStatus() == .reconnecting)
    }

    @Test("A pause keeps the quality of a step up", arguments: Server.allCases)
    func aPauseKeepsAStepUp(server: Server) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.justSteppedUp()
        reconnect(film)
        film.controller.requestPause()
        #expect(film.controller.reconnectWatchdogTask == nil)
        #expect(film.controller.maxVideoBitrateKbps == 8_000)
    }

    @Test("A quality change while paused doesn't start the timer", arguments: Server.allCases)
    func aReopenWhilePausedDoesNotStartTheTimer(server: Server) async throws {
        let film = try await reconnecting(server)
        defer { film.controller.stop() }
        film.controller.requestPause()
        film.controller.reload(bitrateKbps: 4_000)
        #expect(film.controller.reconnectWatchdogTask == nil)
    }

    /// "Reconnecting…" without data.
    private func reconnecting(_ server: Server, every seconds: TimeInterval = 60) async throws -> Film {
        let film = try await Film(server, adaptive: false)
        reconnect(film, every: seconds)
        return film
    }

    private func reconnect(_ film: Film, every seconds: TimeInterval = 60) {
        film.controller.receivedMediaForTesting = { .init(transferredBytes: 1_000, loadedEndMs: 1_000) }
        film.controller.reconnectWatchdogSeconds = seconds
        film.controller.beginReconnectStatus()
    }

    #if !os(macOS)
    @Test("Unplugged headphones stop the timer too", arguments: Server.allCases)
    func unpluggedHeadphonesStopTheReconnectTimer(server: Server) async throws {
        let film = try await reconnecting(server)
        defer { film.controller.stop() }
        unplugHeadphones(film)
        #expect(film.controller.reconnectWatchdogTask == nil)
        #expect(film.controller.resolvedTransportStatus() != .reconnecting)
        film.controller.requestPlay()
        #expect(film.controller.reconnectWatchdogTask != nil)
    }

    /// Without headphones the film would go on through the speakers.
    @Test("Nothing starts a film again after unplugged headphones", arguments: Server.allCases)
    func nothingUndoesUnpluggedHeadphones(server: Server) async throws {
        let film = try await Film(server, adaptive: false)
        defer { film.controller.stop() }
        film.controller.setSeeking(true, targetMs: 600_000)
        unplugHeadphones(film)
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        #expect(film.controller.player.rate == 0, "the finished resume seek started the film")
        film.controller.maxSeekHoldSeconds = 0
        film.controller.releaseSeekHoldIfLanded()
        #expect(!film.controller.reconnectInProgress, "the end of the seek hold started a reconnect")
    }

    private func unplugHeadphones(_ film: Film) {
        film.controller.audioSession.handleRouteChange(
            reasonRaw: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
    }

    // MARK: - Background

    @Test("Going to the background during a replacement keeps the film paused", arguments: Server.allCases)
    func theBackgroundPauseOutlivesAReplacement(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let old = film.controller.player.currentItem
        film.controller.reload(bitrateKbps: 4_000)
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await replaced(film, old)
        await expectPaused(film, "the new stream plays in the background")

        // Coming back changes nothing. Play does.
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        try await Task.sleep(for: .milliseconds(100))
        await expectPaused(film, "the film resumed on its own")
        film.controller.requestPlay()
        #expect(film.controller.player.rate > 0)
    }

    @Test("Going to the background before the new stream plays keeps it paused", arguments: Server.allCases)
    func theBackgroundPauseOutlivesTheResumeSeek(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        try #require(!film.controller.hasObservedPlayback)
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await happens { film.controller.userWantsPaused })
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        await expectPaused(film, "the finished resume seek started the film")
    }

    /// After two pauses in a row AVPlayer's rate can stay at 1, so the app's own pause must not add one.
    @Test("Going to the background pauses the player once", arguments: Server.allCases)
    func theBackgroundPausesOnce(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let player = film.controller.player
        try #require(await happens { player.timeControlStatus == .waitingToPlayAtSpecifiedRate })
        // AVPlayer sends one of these for each call that sets the rate, also when that changes nothing.
        let calls = TestLockedBox(0)
        let token = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: nil) { note in
            if (note.userInfo ?? [:]).values.contains(where: { "\($0)".contains("SetRateCalled") }) {
                calls.withValue { $0 += 1 }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await happens { film.controller.userWantsPaused })
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls.value == 1)
    }

    @Test("Picture in Picture goes on through a replacement", arguments: Server.allCases)
    func pictureInPictureGoesOn(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        film.controller.shouldContinueOnBackground = { true }
        let old = film.controller.player.currentItem
        film.controller.reload(bitrateKbps: 4_000)
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await replaced(film, old)
        #expect(film.controller.player.rate > 0)
    }

    #if os(iOS)
    @Test("A short look at Control Center during a replacement doesn't pause, a longer one does",
          arguments: Server.allCases, [true, false])
    func theResignActiveGraceStays(server: Server, returns: Bool) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let old = film.controller.player.currentItem
        film.controller.reload(bitrateKbps: 4_000)
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        if returns { notices.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
        try await replaced(film, old)
        if returns {
            try await Task.sleep(for: .milliseconds(800)) // Twice the grace.
            #expect(film.controller.player.rate > 0)
        } else {
            #expect(await happens { film.controller.userWantsPaused })
            await expectPaused(film, "the film plays on")
        }
    }
    #endif

    private func filmWithNotices(_ server: Server) async throws -> (Film, NotificationCenter) {
        let notices = NotificationCenter()
        let film = try await Film(server, adaptive: false) { $0.audioSession.lifecycleCenter = notices }
        return (film, notices)
    }

    /// A stream that failed to load stands still too, and that proves nothing.
    /// AVPlayer's rate can also be 1 for some milliseconds after a pause, until it corrects that.
    private func expectPaused(_ film: Film, _ comment: Comment,
                              sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await eventually { film.controller.player.rate == 0 }, comment, sourceLocation: sourceLocation)
        #expect(!film.controller.playbackError.isFailed, "the stream failed", sourceLocation: sourceLocation)
    }

    private func replaced(_ film: Film, _ old: AVPlayerItem?) async throws {
        try #require(await happens {
            film.controller.player.currentItem != nil && film.controller.player.currentItem !== old
                && !film.controller.restartInFlight
        })
        try await Task.sleep(for: .milliseconds(50)) // Let a notice that is still queued arrive.
    }
    #endif
}
