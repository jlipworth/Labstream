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

    @Test("Going to the background before the first stream has loaded keeps the film paused", arguments: Server.allCases)
    func theBackgroundPauseOutlivesTheFirstLoad(server: Server) async throws {
        let notices = NotificationCenter()
        let film = try await Film(server, adaptive: false) { controller in
            controller.audioSession.lifecycleCenter = notices
            Task { @MainActor in // Runs after start() and before the stream has loaded.
                #expect(controller.player.currentItem == nil)
                notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            }
        }
        defer { film.controller.stop() }
        #expect(await happens { film.controller.userWantsPaused })
        await expectPaused(film, "the film starts in the background")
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
        // AVPlayer sends a notice with the reason SetRateCalled for each pause, also when that changes
        // nothing. Its own late report of play() has no reason. What follows that is its correction.
        let rates = TestLockedBox<[Bool]>([]) // True for SetRateCalled.
        let token = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: nil) { note in
            let isCall = (note.userInfo ?? [:]).values.contains { "\($0)".contains("SetRateCalled") }
            rates.withValue { $0.append(isCall) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await happens { film.controller.userWantsPaused })
        try await Task.sleep(for: .milliseconds(100))
        // A late report can also come before the pause.
        let order = rates.value, pauses = order.drop { !$0 }.prefix { $0 }.count
        #expect(pauses == 1, "in order: \(order)")
        await expectPaused(film, "the film plays on")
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

    // MARK: - Briefly inactive

    enum Moment: CaseIterable, Sendable { case firstLoad, replacement }

    /// A system alert, Siri or Control Center. A second is longer than the grace on iPhone and iPad. Apple
    /// TV and Vision Pro have none, so there even the short one counts.
    @Test("A film that is starting still starts after the app was inactive",
          arguments: Server.allCases, [(Moment.firstLoad, 0), (.firstLoad, 1_000), (.replacement, 0), (.replacement, 1_000)])
    func anInactiveMomentDoesNotStopAStart(server: Server, when: (moment: Moment, milliseconds: Int)) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let old = film.controller.player.currentItem
        if when.moment == .replacement { film.controller.reload(bitrateKbps: 4_000) }
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(when.milliseconds))
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        if when.moment == .replacement { try await replaced(film, old) }
        try await Task.sleep(for: .milliseconds(600)) // A late pause would show by now.
        #expect(film.controller.player.rate > 0, "the film never starts")
        #expect(!film.controller.isPausedOnPurpose)
        film.controller.player.pause() // As after the resume seek, which then has to start the film.
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        #expect(film.controller.player.rate > 0, "the finished resume seek doesn't start the film")
    }

    /// The system reports a resign-active first, also on the way to the background.
    @Test("Inactive and then in the background keeps the film paused", arguments: Server.allCases, Moment.allCases)
    func theBackgroundStillCounts(server: Server, moment: Moment) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let old = film.controller.player.currentItem
        if moment == .replacement { film.controller.reload(bitrateKbps: 4_000) }
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        notices.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        if moment == .replacement { try await replaced(film, old) }
        #expect(await happens { film.controller.userWantsPaused })
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        await expectPaused(film, "the film starts in the background")
    }

    @Test("The viewer's own pause wins over an inactive moment", arguments: Server.allCases, Moment.allCases)
    func theViewersPauseWins(server: Server, moment: Moment) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        let old = film.controller.player.currentItem
        if moment == .replacement { film.controller.reload(bitrateKbps: 4_000) }
        film.controller.requestPause()
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        if moment == .replacement { try await replaced(film, old) }
        film.controller.resumeAfterCompletedSeek(finished: true, currentItem: true)
        await expectPaused(film, "the film starts although the viewer paused it")
        #expect(film.controller.userWantsPaused)
    }

    @Test("A film that plays is still paused by an inactive moment, and stays paused", arguments: Server.allCases)
    func aPlayingFilmIsStillPaused(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        film.controller.hasObservedPlayback = true
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(await happens { film.controller.systemPaused })
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await expectPaused(film, "the film plays on")
        #expect(!film.controller.userWantsPaused)
    }

    /// The old scene plays on until a Plex jump starts.
    @Test("An inactive moment pauses the scene before a waiting jump, and the jump then starts")
    func anInactiveMomentBeforeAJump() async throws {
        let (film, notices) = try await filmWithNotices(.plex)
        let controller = film.controller, old = controller.player.currentItem
        defer { controller.stop() }
        controller.hasObservedPlayback = true
        controller.finalTargetSettleNanos = 60_000_000_000
        controller.scheduleFinalTargetRebuild(.init(offsetMs: 600_000, askedByViewer: true), settles: true)
        try #require(controller.isJumpWaiting)
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(await happens { controller.systemPaused }, "the old scene plays on")
        await expectPaused(film, "the old scene plays on")
        #expect(!controller.userWantsPaused)
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.beginFinalTargetRebuild(.init(offsetMs: 600_000, askedByViewer: true))
        try await replaced(film, old)
        #expect(controller.player.rate > 0, "the jump never starts")
    }

    #if os(iOS)
    @Test("A film that plays goes on when the app returns within the grace", arguments: Server.allCases)
    func aPlayingFilmSurvivesAShortMoment(server: Server) async throws {
        let (film, notices) = try await filmWithNotices(server)
        defer { film.controller.stop() }
        film.controller.hasObservedPlayback = true
        notices.post(name: UIApplication.willResignActiveNotification, object: nil)
        notices.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(800)) // Twice the grace.
        #expect(film.controller.player.rate > 0)
        #expect(!film.controller.isPausedOnPurpose)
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
