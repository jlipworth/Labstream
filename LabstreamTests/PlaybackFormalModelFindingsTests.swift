import AVFoundation
import CoreFoundation
import Foundation
@testable import PMSKit
import Testing
@testable import Labstream

/// Orderings the TLA+ model of the playback controller found on the current design
/// (`specs/playback/{restart,plex,jellyfin,emby}/Finding-*.cfg`,
/// `docs/plans/2026-11-25-playback-tla-model.md`).
///
/// Each test states the behaviour the design wants. A test for an open finding is wrapped in
/// `withKnownIssue`, so the suite stays green while the finding is open. When a fix lands the
/// expectations hold, no issue is recorded, and `withKnownIssue` fails the test: delete the
/// wrapper then, and turn the matching `Finding-*.cfg` into a `Faithful-*-off.cfg`.
///
/// The Plex pins drive a real `PlaybackController` against a per-test `URLProtocol` that records
/// every control-plane request and can hold a response, so the orderings the model found are
/// forced deterministically. The server is the TEST-NET placeholder, so AVPlayer's media-plane
/// connection simply never completes and no player callback interferes within a test. The
/// Jellyfin pins drive the controller through the session's reopener and stop callbacks.
/// Preconditions are `#require`d outside `withKnownIssue`, so a pin that no longer reaches its
/// ordering fails instead of passing vacuously.
///
/// The #524 tests call `installRemoteHLSProxy` directly. All three stand-ups go through it, and they
/// sit behind a live prewarm or a Dolby Vision source.
/// #525 (a Plex start handled after Close's stop) shows only on the server, so the tests here check
/// the repeated stops. `LivePlexLateStartProbeTests` and the live fixture UI test check the server.
/// #536 is about server behaviours and is not pinned here.
/// The proxy findings (#533, #534) are pinned in PMSKit's `PlaybackFormalModelFindingsTests`.
@Suite("Playback formal-model findings (controller)", .serialized)
@MainActor
struct PlaybackFormalModelFindingsTests {

    // MARK: - Restart / proxy

    /// Restart-ProxyAfterCleanup (#524, fixed). A restart used to await the old proxy's stop
    /// between its generation check and its write to the slot. Close or a failure in that gap
    /// cleared the slot, and the restart then put a proxy in it that nothing would stop
    /// (`restart/Faithful-ProxyAfterCleanup-off.cfg`, `ProxyOwnership`).
    @Test("#524: Close or a failure during a restart leaves no proxy behind",
          arguments: ProxyCleanup.allCases, ProxyWait.allCases)
    func cleanupDuringARestartLeavesNoProxy(cleanup: ProxyCleanup, wait: ProxyWait) async throws {
        let controller = makeProxyController()
        defer { controller.stop() }
        let old = MediaSessionProxy(), new = MediaSessionProxy()
        await restart(controller, installing: old).task.value
        try #require(controller.remoteHLSProxy === old)

        let hold = await ProxyHold(wait == .oldProxyStops ? old : new)
        defer { hold.release() }
        let restarted = restart(controller, installing: new)
        switch wait {
        case .oldProxyStops:
            #expect(await eventually { controller.remoteHLSProxy === new }, "the restart waited for the old proxy's stop")
        case .newProxyStandsUp:
            // Cancelling a stand-up that has not begun makes it fail. Left uncancelled, it finishes
            // and has to find out from the generation that it is stale.
            controller.playbackTask = nil
        }
        switch cleanup {
        case .close: controller.stop()
        case .failure: controller.surfaceFailure(URLError(.timedOut))
        }
        #expect(controller.remoteHLSProxy == nil)

        hold.release()
        #expect(await hold.lastedUntilRelease)
        await restarted.task.value
        await controller.waitForPendingStopRequests()
        if wait == .newProxyStandsUp { #expect(try restarted.result?.get() == .some(nil), "the stand-up did not finish as stale") }
        #expect(controller.remoteHLSProxy == nil, "the restart installed its proxy after cleanup")
        #expect(await !old.status().isOpen)
        #expect(await !new.status().isOpen, "the restart's proxy is still running with no owner")
    }

    /// Restart-ProxyEvictsPlayingItem (#524, fixed). Two restarts could wait for the same old proxy.
    /// Whichever resumed last kept the slot, so a superseded restart could displace the proxy of
    /// the item that was playing (`restart/Faithful-ProxyEvictsPlayingItem-off.cfg`,
    /// `NeverEvicted`).
    @Test("#524: after two quick restarts only the newer one's proxy runs, in every order",
          arguments: ProxyRestartOrder.allCases)
    func twoQuickRestartsKeepOnlyTheNewerProxy(order: ProxyRestartOrder) async throws {
        let controller = makeProxyController()
        defer { controller.stop() }
        let old = MediaSessionProxy(), older = MediaSessionProxy(), newer = MediaSessionProxy()
        await restart(controller, installing: old).task.value
        try #require(controller.remoteHLSProxy === old)

        let oldStop = await ProxyHold(old)
        defer { oldStop.release() }
        let olderStandUp = order == .olderStandsUpLast ? await ProxyHold(older) : nil
        defer { olderStandUp?.release() }
        // Waiting actor calls run by priority, so this picks who resumes last if both wait for
        // the old proxy's stop.
        let first = restart(controller, installing: older, priority: order == .olderResumesLast ? .low : .high)
        if order != .olderStandsUpLast {
            #expect(await eventually { controller.remoteHLSProxy === older }, "the restart waited for the old proxy's stop")
        }
        // Left uncancelled when it stands up last, so that it has to notice the newer generation.
        let second = restart(controller, installing: newer, priority: order == .olderResumesLast ? .high : .low,
                             cancellingPrevious: order != .olderStandsUpLast)
        #expect(await eventually { controller.remoteHLSProxy === newer }, "the restart waited for the old proxy's stop")

        olderStandUp?.release()
        oldStop.release()
        #expect(await oldStop.lastedUntilRelease)
        await second.task.value
        await first.task.value
        if order == .olderStandsUpLast { #expect(try first.result?.get() == .some(nil), "the stand-up did not finish as stale") }
        await controller.waitForPendingStopRequests()
        #expect(controller.remoteHLSProxy === newer, "a superseded restart took the slot")
        #expect(await newer.status().isOpen, "the playing item's proxy was stopped")
        #expect(await !older.status().isOpen, "the superseded restart's proxy is still running")
        #expect(await !old.status().isOpen)
        // One stop for each proxy taken out of the slot. A restart that never reached the slot
        // stops its own proxy without queueing anything.
        #expect(controller.pendingStopTasks.count == (order == .olderStandsUpLast ? 1 : 2))

        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(controller.remoteHLSProxy == nil)
        #expect(await !newer.status().isOpen, "Close did not stop the playing item's proxy")
    }

    enum ProxyCleanup: CaseIterable { case close, failure }
    enum ProxyWait: CaseIterable { case oldProxyStops, newProxyStandsUp }
    enum ProxyRestartOrder: CaseIterable { case olderResumesFirst, olderResumesLast, olderStandsUpLast }

    @MainActor
    private final class ProxyRestart {
        var task: Task<Void, Never>!
        /// What `installRemoteHLSProxy` returned: nil for an attempt that was no longer current.
        var result: Result<URL?, any Error>?
    }

    /// A new attempt that only stands up `proxy`, fenced the way `beginStreaming` and
    /// `reopenRemoteStream` fence theirs.
    private func restart(_ controller: PlaybackController, installing proxy: MediaSessionProxy,
                         priority: TaskPriority? = nil, cancellingPrevious: Bool = true) -> ProxyRestart {
        if cancellingPrevious { controller.playbackTask?.cancel() }
        controller.playbackGeneration += 1
        let generation = controller.playbackGeneration
        let upstream = URL(string: "http://192.0.2.10/start.m3u8")!   // never fetched
        let attempt = ProxyRestart()
        attempt.task = Task(priority: priority) {
            do {
                attempt.result = .success(try await controller.installRemoteHLSProxy(
                    proxy, forStream: upstream, generation: generation))
            } catch {
                attempt.result = .failure(error)
            }
        }
        controller.playbackTask = attempt.task
        return attempt
    }

    private func makeProxyController() -> PlaybackController {
        makeMediaBrowserController(
            session: jellyfinSession(streamURL: URL(string: "http://192.0.2.10/start.m3u8")!,
                                     log: EventLog(), acknowledged: { true }),
            maxVideoBitrateKbps: 4000)
    }

    // MARK: - Plex

    /// Restart-RetryWedgedByAttach (#526, fixed). A retry task waits on the failure's pending stop;
    /// a restart in flight reaches `load()` and bumps the generation before the task's
    /// continuation runs. The task used to return at its generation check without clearing
    /// `failureRetryTask`, so Retry did nothing from then on; it now clears its own slot on every
    /// uncancelled exit (`restart/Faithful-RetryWedgedByAttach-off.cfg`, `RetryRuns`).
    /// Since #530 a quality change from the overlay joins the same stops before restarting, so no
    /// public API forces the bump deterministically any more (what remains is a scheduling race).
    /// The DEBUG seam `advancePlaybackGenerationForTesting()` stands in for that `load()`.
    @Test("#526: Retry still runs after a restart superseded an earlier retry")
    func retryStillRunsAfterARestartSupersededAnEarlierRetry() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.hold([.stop])
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { route.count(.stop, .began) == 1 }, "failure sent no stop")
        controller.retry()                     // waits on the failure's (held) stop
        let decisionsBeforeRelease = route.count(.decision, .began)
        controller.advancePlaybackGenerationForTesting()   // a restart's load() overtakes the join
        route.hold([])
        route.releaseHeld()                    // the retry task resumes into a newer generation
        try #require(await eventually {
            route.count(.stop, .answered) + route.count(.stop, .cancelled) == route.count(.stop, .began)
        }, "held stops never resolved")
        // The superseded retry task bails without restarting.
        try #require(controller.playbackError.isFailed, "the superseded retry restarted anyway")
        try #require(route.count(.decision, .began) == decisionsBeforeRelease,
                     "the superseded retry restarted anyway")
        // Retry inside the poll: once the superseded task has unwound, one of these calls starts a
        // retry. Without the fix every call is a no-op because failureRetryTask stays set.
        let retried = await eventually(within: 3) {
            controller.retry()
            return !controller.playbackError.isFailed
        }
        #expect(retried, "Retry after a superseded retry did not start a retry")
    }

    /// RestartAfterFailureSkipsFinalStop (#527, fixed). `surfaceFailure` sends the transcode stop
    /// and sets `sentTranscodeStop`. A quality change from the error overlay starts a new
    /// transcode under the same session; `beginStreaming` clears the latch, so Close sends a stop
    /// for it (`restart/Faithful-RestartAfterFailureSkipsFinalStop-off.cfg` is the old behaviour).
    @Test("#527: Close stops a transcode started by a quality change after a failure")
    func closeStopsATranscodeStartedByAQualityChangeAfterFailure() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { route.count(.stop, .began) == 1 }, "failure sent no stop")
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { route.count(.decision, .began) == 2 }, "quality restart never started")
        #expect(route.count(.stop, .began) == 1, "quality recovery duplicated the confirmed failure stop")
        let replacementStarted = try #require(route.lastIndex(.decision, .began))
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.events.value[replacementStarted...].contains { $0.kind == .stop && $0.phase == .began },
                "Close sent no transcode stop for the transcode the quality change started")
    }

    /// LateStartOutlivesStop (#525, fixed). Plex handles a `start.m3u8` even after the client
    /// cancelled it, so a stop that arrives first ends nothing. Close repeats its stop while a start
    /// is unanswered (`plex/Faithful-LateStartOutlivesStop-off.cfg`). The app sends the start for
    /// Original quality and for a capped HDR film (#680). AVPlayer sends it for other capped films.
    @Test("#525: Close repeats its stop while a start is unanswered",
          arguments: [(0, "bt709"), (4000, "bt709"), (4000, "smpte2084")])
    func closeRepeatsItsStopWhileAStartIsUnanswered(maxVideoBitrateKbps: Int, transfer: String) async throws {
        let appSendsStart = maxVideoBitrateKbps == 0 || transfer != "bt709"
        let route = PlexFixtureRoute(videoDecision: maxVideoBitrateKbps == 0 ? "copy" : "transcode")
        route.hold([.start])
        let controller = makePlexController(route: route, maxVideoBitrateKbps: maxVideoBitrateKbps,
                                            stopResendDelays: [0.05, 0.1], transfer: transfer)
        controller.start()
        try #require(await eventually {
            appSendsStart ? route.count(.start, .began) == 1 : controller.player.currentItem != nil
        }, "no start was sent")
        #expect(!appSendsStart || controller.player.currentItem == nil, "the app's own start was not held")
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == 3)
        let sessions = route.events.value.filter { [.decision, .start, .stop].contains($0.kind) }.map(\.session)
        #expect(Set(sessions).count == 1, "a stop named another session")
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == 3, "a second teardown sent more stops")
    }

    /// After consent there is no master from the copy lane, so the prewarm sends the start. It uses
    /// the shared session, whose request to the TEST-NET server stays open.
    @Test("#525: Close during an approved conversion's prewarm repeats its stop")
    func closeDuringAnApprovedConversionsPrewarmRepeatsItsStop() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 0, stopResendDelays: [0.05, 0.1])
        controller.start()
        try #require(await eventually { controller.videoTranscodeConsent.isPending }, "no consent choice")
        let generation = try #require(controller.videoTranscodeConsent.generation)
        controller.approveVideoTranscoding(generation: generation)
        try #require(await eventually { !controller.plexLateStart.unansweredSessions(at: 0).isEmpty },
                     "the prewarm's start was not tracked")
        try #require(controller.player.currentItem == nil, "the prewarm had already ended")
        let stops = route.count(.stop, .began)
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == stops + 3)
    }

    @Test("#525: Close sends one stop when no start is unanswered", arguments: [false, true])
    func closeSendsOneStopWhenNoStartIsUnanswered(playing: Bool) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        if !playing { route.hold([.decision]) }
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000, stopResendDelays: [0.05, 0.1])
        controller.start()
        try #require(await eventually {
            playing ? controller.player.currentItem != nil : route.count(.decision, .began) == 1
        })
        if playing { controller.plexLateStart.startAnswered() } // As the item's readiness does.
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == 1)
    }

    /// #827: for a capped HDR film the app requests the start first, then AVPlayer requests it again.
    /// AVPlayer's answer says nothing about a first request that got none.
    @Test("#827: a ready player does not cover the app's own unanswered start", arguments: [
        (nil, 3), (200, 1), (500, 1), (401, 1),
    ] as [(Int?, Int)])
    func aReadyPlayerDoesNotCoverAnUnansweredStart(status: Int?, stops: Int) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        if let status { route.statuses.withValue { $0[.start] = status } } else { route.fail([.start]) }
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000,
                                            stopResendDelays: [0.05, 0.1], transfer: "smpte2084")
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        try #require(route.count(.start, .began) == 1)
        controller.plexLateStart.startAnswered() // As the item's readiness does.
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.sessions(.stop) == Array(repeating: controller.sessionID, count: stops))
    }

    enum PlexSelection: CaseIterable { case subtitle, audio }

    /// #826: a restart that waits for its selection request is replaced, and the request then fails.
    /// The old restart used to go on and give the player a new session id.
    @Test("#826: a replaced restart's failed selection leaves the playing session alone",
          arguments: PlexSelection.allCases)
    func aReplacedRestartsFailedSelectionKeepsTheSession(selection: PlexSelection) async throws {
        let preferences = TestUserDefaults()
        preferences.defaults.set(SubtitleAutoSelectMode.manual.rawValue,
                                 forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode)
        if selection == .audio { preferences.defaults.set("de", forKey: PlaybackPreferences.Keys.preferredAudioLanguage) }
        let kind: PlexFixtureRoute.Kind = selection == .audio ? .audioSelection : .subtitleSelection
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000, preferences: preferences.defaults)
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        func attached() -> Bool { controller.player.currentItem != nil && !controller.restartInFlight }

        route.statuses.withValue { $0[kind] = 500 } // Not accepted, so each restart sends it again.
        controller.start()
        try #require(await eventually { attached() })
        route.hold([kind])
        controller.reload(bitrateKbps: 3000)
        try #require(await eventually { route.count(kind, .began) == 2 })
        let replaced = try #require(controller.playbackTask)
        // Left uncancelled, so that its request can fail late and it has to notice the newer generation.
        controller.playbackTask = nil

        route.hold([])
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { route.count(.decision, .began) == 2 && attached() })
        let playing = try #require(route.sessions(.decision).last)
        try #require(controller.sessionID == playing)

        route.releaseHeld()
        await replaced.value
        #expect(controller.sessionID == playing, "the replaced restart renewed the session")
        #expect(route.count(.decision, .began) == 2)
        await controller.sendPausedKeepaliveTick()
        #expect(route.sessions(.ping) == [playing])
        let stops = route.count(.stop, .began)
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.sessions(.stop).dropFirst(stops).contains(playing), "Close did not stop the playing session")
    }

    /// #529: a restart replaces a start that is still unanswered. Each has its own session, and Plex
    /// may still handle either start after Close.
    /// For a capped HDR film the app sends the start (#680), so the restart arrives during it.
    @Test("#525: Close repeats the stops of replaced sessions too", arguments: ["bt709", "smpte2084"])
    func closeRepeatsTheStopsOfReplacedSessions(transfer: String) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        route.hold([.start])
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000,
                                            stopResendDelays: [0.05, 0.1], transfer: transfer)
        func startSent(_ count: Int) -> Bool {
            guard route.count(.decision, .began) == count else { return false }
            return transfer == "bt709" ? controller.player.currentItem != nil && !controller.restartInFlight
                : route.count(.start, .began) == count
        }
        controller.start()
        try #require(await eventually { startSent(1) })
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { startSent(2) })
        #expect(transfer == "bt709" || route.sessions(.start) == route.sessions(.decision))
        let sessions = route.sessions(.decision)
        try #require(route.sessions(.stop) == [sessions[0]])
        try #require(await eventually { controller.unconfirmedPlexStops.isEmpty })
        controller.stop()
        await controller.waitForPendingStopRequests()
        let stops = route.sessions(.stop)
        #expect(stops.filter { $0 == sessions[0] }.count == 4, "the restart's stop, Close's and two repeats")
        #expect(stops.filter { $0 == sessions[1] }.count == 3, "Close's stop and two repeats")
    }

    /// Retry gets its own session (#529), so the repeats cannot end it and it does not wait for them.
    @Test("#525: a failure repeats its stop while a start is unanswered, and Retry goes ahead")
    func failureRepeatsItsStopAndRetryGoesAhead() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000, stopResendDelays: [0.5, 1])
        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        let failed = try #require(route.sessions(.decision).first)
        controller.surfaceReconnectTimeout()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) < 3, "the repeats held Retry's join")
        controller.retry()
        try #require(await eventually { route.count(.decision, .began) == 2 })
        #expect(await eventually(within: 3) { route.count(.stop, .answered) == 3 })
        #expect(route.sessions(.stop) == [failed, failed, failed], "a repeated stop named Retry's session")
        #expect(route.sessions(.decision).last != failed)
        controller.plexLateStart.startAnswered()
        controller.stop()
        await controller.waitForPendingStopRequests()
    }

    /// #527 guard: the latch still sends one stop per transcode. A failure stops the transcode and
    /// Close with no restart in between sends no second stop for it.
    @Test("#527: Close after a failure with no restart sends no second stop")
    func closeAfterAFailureWithNoRestartSendsNoSecondStop() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { route.count(.stop, .began) == 1 }, "failure sent no stop")
        await controller.waitForPendingStopRequests() // The failure's stop is answered.
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == 1, "Close re-sent the stop the failure already sent")
    }

    /// Restart-SeekDroppedByAttach (#528, fixed). A scrub while no item is loaded arms the 500 ms
    /// final-target rebuild and holds the scrubber. The start's `load()` bumps the generation
    /// before the timer fires, so `load()` starts the timer again for the new item
    /// (`restart/Faithful-SeekDroppedByAttach-off.cfg` is the old behavior).
    @Test("#528: a seek made before the item loads is not dropped")
    func aSeekMadeBeforeTheItemLoadsIsNotDropped() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.finalTargetSettleNanos = 50_000_000
        defer { controller.stop() }
        controller.start()
        controller.performUserSeek(toMs: 600_000)   // before the first item exists
        try #require(controller.isSeeking)
        try #require(await eventually { route.count(.decision, .answered) == 1 })
        func rebuiltToTarget() -> Bool {
            route.events.value.contains { $0.kind == .decision && $0.phase == .began && $0.offset == "600" }
        }
        // Well past the 50 ms settle timer.
        let survived = await eventually { rebuiltToTarget() }
        #expect(survived, "the seek was neither carried into a rebuild nor released (isSeeking=\(controller.isSeeking))")
    }

    /// #683: Plex hears of a single jump at once. A second one right after it waits.
    @Test("#683: a single jump restarts Plex without the settle wait")
    func aSingleJumpRestartsPlexAtOnce() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.finalTargetSettleNanos = 60_000_000_000
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        controller.lastRestartUptime = nil
        controller.performUserSeek(toMs: 600_000)
        #expect(await eventually {
            route.events.value.contains { $0.kind == .decision && $0.phase == .began && $0.offset == "600" }
        })
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        controller.performUserSeek(toMs: 120_000)
        #expect(await !eventually(within: 0.1) { route.count(.decision, .began) > 2 })
    }

    /// #694: the sixth jump within a minute ended playback. It waits now, for up to ten seconds, and
    /// nothing the old scene does meanwhile may drop it (`restart/Faithful-JumpFailsAtLimit-off`).
    @Test("#694: a jump past the restart limit waits, then goes to the latest target")
    func aJumpPastTheRestartLimitWaitsForTheLatestTarget() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        var ended = false
        controller.onPlaybackEnded = { ended = true }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        useUpRestarts(of: controller, askedByViewer: true, lastSecondsAgo: 5)
        controller.lastRestartUptime = nil

        controller.performUserSeek(toMs: 600_000)
        try #require(await eventually { controller.isJumpWaiting && controller.finalTargetSettleTask != nil })
        controller.performUserSeek(toMs: 60_000)
        controller.handleSeekJump()
        controller.releaseSeekHoldIfLanded()
        controller.handleTimeControlTransport(status: .playing)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: controller.player.currentItem)
        controller.handlePlaybackFailure(URLError(.timedOut))
        controller.handleStallTimeout()
        controller.upNext.setNextItem(MediaItem(ratingKey: "next", title: "Next", type: "episode"))
        controller.upNext.show(countdown: 1)
        controller.updateUpNext(at: 1)
        #expect(!controller.playbackError.isFailed && !controller.upNext.isShown)
        #expect(await !eventually(within: 0.3) { route.count(.decision, .began) > 1 || ended })
        #expect(controller.isJumpWaiting && controller.seekHoldTargetMs == 60_000)
        #expect(controller.currentResumeMs == 60_000)           // The timeline, not the old scene's clock.
        #expect(controller.resolvedTransportStatus() == .buffering)

        #expect(await eventually(within: 15) { route.count(.decision, .began) == 2 })
        #expect(route.events.value.last { $0.kind == .decision && $0.phase == .began }?.offset == "60")
        #expect(!controller.isJumpWaiting && !controller.playbackError.isFailed)
        #expect(FinalTargetRebuildPolicy.longestWaitSeconds < controller.maxSeekHoldSeconds)
    }

    @Test("#694: restarts nobody asked for still end in an error that names the cause")
    func unattendedRestartsStopWithTheirOwnError() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        useUpRestarts(of: controller, askedByViewer: false, lastSecondsAgo: 15)
        controller.beginFinalTargetRebuild(.init(offsetMs: 600_000, askedByViewer: false))
        #expect(controller.playbackError.failure?.code == .restartLimitReached)
        #expect(controller.playbackError.message?.contains("keeps falling behind the server") == true)

        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        controller.retry()
        try #require(await eventually { controller.player.currentItem != nil && !controller.playbackError.isFailed })
        controller.beginFinalTargetRebuild(.init(offsetMs: 600_000, askedByViewer: false))
        #expect(!controller.playbackError.isFailed)
    }

    private func useUpRestarts(of controller: PlaybackController, askedByViewer: Bool, lastSecondsAgo: Double) {
        let last = ProcessInfo.processInfo.systemUptime - lastSecondsAgo
        for age in [40.0, 30, 20, 10, 0] {
            let decision = controller.finalTargetRebuildPolicy.beginRebuild(
                .init(offsetMs: 1, askedByViewer: askedByViewer), now: last - age)
            guard case .start(let generation, _) = decision else {
                Issue.record("Setup restart was refused: \(decision)")
                return
            }
            controller.finalTargetRebuildPolicy.finishRebuild(generation: generation)
        }
    }

    /// Plex-LateStopKillsReplacement (#529, fixed). The restart waits two seconds for the stop of
    /// the old transcode and then starts the replacement. Both used to carry one session id, so a
    /// stop that arrived later ended the replacement
    /// (`plex/Faithful-LateStopKillsReplacement-off.cfg`). The replacement has its own id now, and
    /// nothing cancels the stop. Close also stops the old session again if it was never confirmed.
    /// Inject an eligible decision so the adaptive case needs no player stall or clocks.
    @Test("#529: a replacement started before its stop is answered has its own session",
          arguments: [PlaybackRestartIntent.qualityChange, .adaptiveBitrate])
    func aReplacementStartedBeforeItsStopIsAnsweredHasItsOwnSession(intent: PlaybackRestartIntent) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.stopPreviousTranscodeTimeout = .milliseconds(100)
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        try #require(!controller.isSeeking)
        let old = try #require(route.sessions(.decision).first)
        route.hold([.stop])
        if intent == .adaptiveBitrate {
            let downshift = controller.adaptiveBitratePolicy.recordStall(
                now: ProcessInfo.processInfo.systemUptime,
                currentKbps: 4000, userSelectedMaximumKbps: 4000)
            let decision = try #require(downshift)
            try #require(controller.applyAdaptiveBitrateDecision(decision, baseFields: [:]))
        } else {
            controller.reload(bitrateKbps: 2000)
        }
        #expect(!controller.isSeeking, "a Plex bitrate change started an unrelated seek hold")
        try #require(await eventually { route.count(.decision, .began) == 2 }, "the unanswered stop held the restart")
        let replacement = try #require(route.sessions(.decision).last)
        #expect(route.sessions(.stop) == [old])
        #expect(replacement != old)
        #expect(controller.sessionID == replacement, "pings and Close name the replacement")
        #expect(route.playbackIDs == [controller.playbackSessionID], "both starts belong to one viewing")
        #expect(route.count(.stop, .cancelled) == 0, "the old stop was cancelled")

        controller.stop()
        #expect(await eventually { route.count(.stop, .began) == 3 })
        #expect(Set(route.sessions(.stop).dropFirst()) == [old, replacement], "Close left a session unstopped")
    }

    /// #529: the second restart arrives while the first still waits for its stop.
    @Test("#529: two quick restarts start one replacement under a new session")
    func twoQuickRestartsStartOneReplacementUnderANewSession() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.stopPreviousTranscodeTimeout = .seconds(2)
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        let old = try #require(route.sessions(.decision).first)
        route.hold([.stop])
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { route.count(.stop, .began) == 1 })
        controller.reload(bitrateKbps: 3000)
        try #require(await eventually { route.count(.decision, .began) == 2 })
        #expect(route.sessions(.stop) == [old], "the second restart waits for the same stop")
        #expect(route.count(.stop, .cancelled) == 0, "the second restart cancelled the first one's stop")
        #expect(route.sessions(.decision).last != old)
        #expect(await !eventually(within: 0.4) { route.count(.decision, .began) > 2 })
    }

    @Test("#529: an answered stop is not repeated, and the restart does not wait")
    func anAnsweredStopIsNotRepeated() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.stopPreviousTranscodeTimeout = .seconds(60)
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { route.count(.decision, .began) == 2 }, "the restart waited for the full bound")
        try #require(await eventually { controller.unconfirmedPlexStops.isEmpty })
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.sessions(.stop) == route.sessions(.decision))
    }

    /// The startup-deadline retry sends no stop, because it joins the job that is already running.
    @Test("#529: the startup-deadline retry keeps its session")
    func theStartupDeadlineRetryKeepsItsSession() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil && !controller.restartInFlight })
        try #require(controller.attemptStartupDeadlineRetry(codes: [-12889], trigger: "test"))
        try #require(await eventually { route.count(.decision, .began) == 2 })
        #expect(Set(route.sessions(.decision)).count == 1)
        #expect(route.count(.stop, .began) == 0)
    }

    /// FinalStopKillsReplacement (#530, fixed). `retry()` joins the pending stops before minting
    /// a replacement; a quality change from the error overlay goes through
    /// `restartAtCurrentPosition`, which used to skip that join, so the replacement started while
    /// the failure's stop (same session id) was still in flight and could end it
    /// (`plex/Faithful-FinalStopKillsReplacement-off.cfg`, `LiveStopNeverKillsSuccessor`).
    @Test("#530: a restart from the error overlay joins the failure's stop first")
    func restartFromTheErrorOverlayJoinsTheFailuresStopFirst() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.hold([.stop])
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .began) == 1 }, "failure sent no stop")
        route.hold([])   // only the failure's stop stays in flight
        controller.reload(bitrateKbps: 2000)
        let replacementSent = await eventually(within: 0.2) { route.count(.decision, .began) >= 2 }
        // The failure's stop is still held (nothing releases it in this window).
        #expect(!replacementSent, "the replacement started while the failure's stop was still in flight")
        // Once that stop is answered the restart goes ahead.
        route.releaseHeld()
        #expect(await eventually { route.count(.decision, .began) >= 2 },
                "the restart never went ahead after the failure's stop was answered")
    }

    /// Jellyfin-RestartFromFailureOverlap (#530, fixed). The failure stops the failed session
    /// (`onStopAndWait`, a pendingStopTasks entry); a quality change from the error overlay used
    /// to negotiate the replacement while that stop was still in flight, so two encoders ran
    /// outside the replace-then-clean-up window
    /// (`jellyfin/Faithful-RestartFromFailureOverlap-off.cfg`, `OneEncoder`).
    @Test("#530: a Jellyfin restart from the error overlay joins the failure's stop first")
    func jellyfinRestartFromTheErrorOverlayJoinsTheFailuresStopFirst() async throws {
        let log = EventLog()
        let gate = TestGate()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "hevc"),
            playMethod: .transcode, transcodeReasons: [], progressSession: nil,
            onStop: { log.append("legacy-stop-0") },
            reopener: { request in
                log.append("negotiate-\(request.bitrateKbps)")
                return RemoteStreamOpenResult(url: streamURL, headers: [:], playSessionId: "session-1",
                                              onStop: { log.append("legacy-stop-1") },
                                              onStopAndWait: { log.append("stop-1") })
            },
            onStopAndWait: {
                log.append("stop-0-begin")
                await gate.wait()
                log.append("stop-0-end")
            })
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { Task { await gate.open() }; controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { log.items.contains("stop-0-begin") }, "the failure never stopped its session")
        controller.reload(bitrateKbps: 2000)
        let negotiatedEarly = await eventually(within: 0.2) { log.items.contains("negotiate-2000") }
        #expect(!negotiatedEarly, "the replacement was negotiated while the failure's stop was in flight: \(log.items)")
        await gate.open()
        #expect(await eventually { log.items.contains("negotiate-2000") },
                "the restart never went ahead after the failure's stop was answered: \(log.items)")
        let stopEnd = try #require(log.items.firstIndex(of: "stop-0-end"), "the failure's stop never ended: \(log.items)")
        let negotiate = try #require(log.items.firstIndex(of: "negotiate-2000"))
        #expect(stopEnd < negotiate, "negotiated before the failure's stop ended: \(log.items)")
    }

    /// Plex-RetryAfterTimedOutStop (#539, conditional on PMS applying a stop after the client
    /// stopped waiting). `retry()` joins `pendingStopTasks`, and the failure's detached stop
    /// used to end its entry when its URLSession request timed out, so Retry restarted under the
    /// same session id while that stop could still land and end the replacement
    /// (`plex/Faithful-RetryAfterTimedOutStop-off.cfg`, `LiveStopNeverKillsSuccessor`). The
    /// failure's stop is tracked up to `failedAttemptStopTimeout`; unanswered, each Retry tap
    /// re-sends it once (bounded by `failedAttemptRestopTimeout`) and restarts only once PMS
    /// answers; otherwise it fails with `priorSessionStopUnconfirmed`.
    /// Retry's restart moves control requests to the recovery client, which the route does not
    /// see, so a restart is observed as Retry clearing the failure.
    @Test("#539: Retry does not restart a Plex transcode whose failure stop timed out")
    func retryDoesNotRestartAPlexTranscodeWhoseFailureStopTimedOut() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.failedAttemptStopTimeout = 0.15
        controller.failedAttemptRestopTimeout = 0.15
        defer { route.hold([]); route.releaseHeld(); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.hold([.stop])                    // PMS answers no stop
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { route.count(.stop, .began) == 1 }, "failure sent no stop")
        controller.retry()                     // joins the failure's stop, then re-sends it once
        try #require(await eventually(within: 3) {
            controller.playbackError.failure?.code == .priorSessionStopUnconfirmed
        }, "Retry did not surface the unconfirmed stop (\(String(describing: controller.playbackError.failure?.code)))")
        #expect(controller.playbackError.isFailed, "Retry restarted while the failure's stop was unconfirmed")
        #expect(route.count(.stop, .began) == 2, "the tap did not re-send the stop exactly once")
        // The next tap tries again: one more re-send, and still no restart.
        controller.retry()
        #expect(await eventually(within: 2) { route.count(.stop, .began) == 3 }, "the second tap did not re-send the stop")
        // The tracked stop and both re-sends each time out, ending their requests in stopLoading.
        try #require(await eventually { route.count(.stop, .cancelled) == 3 },
                     "the second re-send did not time out (\(route.count(.stop, .cancelled)) cancelled)")
        #expect(controller.playbackError.isFailed && controller.playbackError.failure?.code == .priorSessionStopUnconfirmed)
        #expect(route.count(.stop, .began) == 3)
    }

    /// #539: a failure stop that never connected (a Wi-Fi blip: `serverUnreachable` at once)
    /// does not leave Retry dead. The tap re-sends the stop, PMS answers it, and Retry restarts.
    @Test("#539: Retry re-sends a Plex failure stop that never connected and restarts once it is answered")
    func retryResendsAPlexFailureStopThatNeverConnected() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { route.fail([]); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.fail([.stop])
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .failed) == 1 }, "failure stop did not fail")
        route.fail([])                         // the network is back
        controller.retry()
        #expect(await eventually { !controller.playbackError.isFailed }, "Retry did not restart after the re-sent stop was answered")
        #expect(route.count(.stop, .answered) == 1, "the tap did not re-send the stop")
    }

    /// #539 with #530: a quality change from the error overlay takes the same join as Retry. With
    /// the failure's stop unconfirmed (it never connected) it re-sends the stop once and, still
    /// unconfirmed, starts nothing and shows LS-PB-008. Once the network is back the next change
    /// re-sends, PMS answers, and the restart goes ahead.
    @Test("#539: an overlay quality change re-sends an unconfirmed failure stop and restarts only once it is answered")
    func overlayQualityChangeResendsAnUnconfirmedFailureStop() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { route.fail([]); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.fail([.stop])                    // the network drops
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .failed) == 1 }, "failure stop did not fail")
        controller.reload(bitrateKbps: 2000)   // from the overlay
        try #require(await eventually { route.count(.stop, .failed) == 2 }, "the change did not re-send the stop")
        try #require(await eventually { controller.playbackError.failure?.code == .priorSessionStopUnconfirmed },
                     "the change did not surface the unconfirmed stop")
        #expect(route.count(.decision, .began) == 1, "the change restarted while the failure's stop was unconfirmed")
        route.fail([])                         // the network is back
        controller.reload(bitrateKbps: 3000)
        #expect(await eventually { route.count(.decision, .began) == 2 },
                "the next change did not restart once the re-sent stop was answered")
        #expect(route.count(.stop, .answered) >= 1)
    }

    /// The same, recovered by Retry instead of a second change.
    @Test("#539: Retry re-sends and restarts after an overlay change was refused")
    func retryResendsAfterAnOverlayChangeWasRefused() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { route.fail([]); controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        route.fail([.stop])
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .failed) == 1 }, "failure stop did not fail")
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { controller.playbackError.failure?.code == .priorSessionStopUnconfirmed })
        route.fail([])
        let stopsBefore = route.count(.stop, .began)
        controller.retry()
        #expect(await eventually { !controller.playbackError.isFailed },
                "Retry did not restart (\(String(describing: controller.playbackError.failure?.code)))")
        #expect(route.count(.stop, .began) == stopsBefore + 1, "the tap did not re-send the failure's stop")
    }

    /// The other side of #539: a failure stop PMS answers within the bound lets Retry restart
    /// without re-sending it.
    @Test("#539: Retry restarts a Plex transcode once the failure stop is answered")
    func retryRestartsAPlexTranscodeOnceTheFailureStopIsAnswered() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .answered) == 1 }, "failure stop never answered")
        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        controller.retry()
        try #require(await eventually { route.count(.decision, .began) == 2 })
        #expect(route.count(.stop, .began) == 1, "Retry re-sent a stop that was already answered")
    }

    // MARK: - Jellyfin

    /// Jellyfin-RetryAfterTimedOutStop (#539). The failed session's exact-session stop is not
    /// acknowledged (`onStopAcknowledged` returns false); `retry()` used to join the Void stop
    /// and negotiate a replacement beside the failed session's still-running encoder
    /// (`jellyfin/Faithful-RetryAfterTimedOutStop-off.cfg`, `OneEncoder`). Now each tap
    /// re-sends the stop once and negotiates only if it is acknowledged; otherwise it fails
    /// with `priorSessionStopUnconfirmed`, as Emby's reopen does, and the next tap tries again.
    @Test("#539: Retry does not negotiate a Jellyfin replacement while the failed session's stop is unconfirmed")
    func retryDoesNotNegotiateAJellyfinReplacementWhileTheFailedStopIsUnconfirmed() async throws {
        let log = EventLog()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = jellyfinSession(streamURL: streamURL, log: log) {
            log.append("stop-0")
            return log.items.contains("server-back")
        }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.surfaceReconnectTimeout()
        try #require(controller.playbackError.isFailed)
        try #require(await eventually { log.count("stop-0") == 1 }, "failure did not stop the session")
        controller.retry()
        try #require(await eventually {
            controller.playbackError.failure?.code == .priorSessionStopUnconfirmed
        }, "Retry did not surface the unconfirmed stop (\(String(describing: controller.playbackError.failure?.code)))")
        #expect(log.count("stop-0") == 2, "the tap did not re-send the stop once: \(log.items)")
        #expect(!log.items.contains { $0.hasPrefix("negotiate-") }, "Retry negotiated while the stop was unconfirmed: \(log.items)")
        // The next tap re-sends again; acknowledged this time, so Retry negotiates.
        log.append("server-back")
        controller.retry()
        #expect(await eventually { log.items.contains { $0.hasPrefix("negotiate-") } }, "the next tap did not negotiate: \(log.items)")
        #expect(log.count("stop-0") == 3)
    }

    /// #539: a stop DELETE that fails at once (transport error) is re-sent by the tap, and an
    /// acknowledged re-send lets Retry negotiate in the same tap.
    @Test("#539: Retry re-sends a Jellyfin stop that failed at once and negotiates once it is acknowledged")
    func retryResendsAJellyfinStopThatFailedAtOnce() async throws {
        let log = EventLog()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = jellyfinSession(streamURL: streamURL, log: log) {
            log.append("stop-0")
            return log.count("stop-0") > 1      // only the re-send is acknowledged
        }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.surfaceReconnectTimeout()
        try #require(await eventually { log.count("stop-0") == 1 }, "failure did not stop the session")
        controller.retry()
        #expect(await eventually { log.items.contains { $0.hasPrefix("negotiate-") } }, "Retry did not negotiate: \(log.items)")
        #expect(log.count("stop-0") == 2)
    }

    /// #539: Close while a Retry tap waits on its re-sent stop wins; the acknowledgement that
    /// arrives afterwards does not negotiate a replacement.
    @Test("#539: Close during Retry's re-sent stop wins")
    func closeDuringRetrysResentStopWins() async throws {
        let log = EventLog()
        let gate = TestGate()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = jellyfinSession(streamURL: streamURL, log: log) {
            log.append("stop-0")
            guard log.count("stop-0") > 1 else { return false }
            await gate.wait()                   // the re-send is slow, then acknowledged
            return true
        }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.surfaceReconnectTimeout()
        try #require(await eventually { log.count("stop-0") == 1 })
        controller.retry()
        try #require(await eventually { log.count("stop-0") == 2 }, "the tap did not re-send the stop")
        controller.stop()
        await gate.open()
        await controller.waitForPendingStopRequests()
        let negotiated = await eventually(within: 0.15) { log.items.contains { $0.hasPrefix("negotiate-") } }
        #expect(!negotiated, "Retry negotiated after Close: \(log.items)")
    }

    /// The other side of #539: an acknowledged failure stop lets Retry negotiate as before.
    @Test("#539: Retry negotiates a Jellyfin replacement once the failed session's stop is acknowledged")
    func retryNegotiatesAJellyfinReplacementOnceTheFailedStopIsAcknowledged() async throws {
        let log = EventLog()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = jellyfinSession(streamURL: streamURL, log: log) {
            log.append("stop-0")
            return true
        }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.surfaceReconnectTimeout()
        try #require(await eventually { log.count("stop-0") == 1 }, "failure did not stop the session")
        controller.retry()
        #expect(await eventually { log.items.contains { $0.hasPrefix("negotiate-") } }, "Retry did not negotiate: \(log.items)")
        #expect(log.count("stop-0") == 1, "Retry re-sent an acknowledged stop")
    }

    /// A Jellyfin session wired as DetailPlaybackLauncher wires it: both stop callbacks send the
    /// same DELETE, and `acknowledged` decides what `onStopAcknowledged` reports.
    @Test(arguments: [0.12, 0.18], [false, true])
    func replacementGetsFullReconnectDeadline(joinSeconds: Double, retry: Bool) async throws {
        let log = EventLog()
        let cleanup = TestGate()
        let negotiation = TestGate()
        let url = URL(string: "https://192.0.2.10/videos/fixture/master.m3u8")!
        let session = jellyfinSession(streamURL: url, log: log, reopen: { _ in
            log.append("negotiating")
            await negotiation.wait()
            throw PlaybackFailure(code: .authenticationRequired)
        }) { await cleanup.wait(); return true }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { Task { await cleanup.open(); await negotiation.open() }; controller.stop() }
        controller.reconnectWatchdogSeconds = 0.15
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        controller.surfaceReconnectTimeout()
        if retry { controller.retry() } else { controller.reload(bitrateKbps: 2000) }
        try await Task.sleep(for: .seconds(joinSeconds))
        // The deadline starts after the cleanup, so it can't end sooner than this. A busy host only
        // makes it later. A deadline that ran during the cleanup would end at most 0.03 s from here.
        let cleanedUp = ContinuousClock.now
        await cleanup.open()
        try #require(await eventually { log.items.contains("negotiating") })
        try #require(await eventually { controller.playbackError.isFailed })
        #expect(ContinuousClock.now - cleanedUp >= .seconds(controller.reconnectWatchdogSeconds))
    }

    @Test func overlayNegotiationSurfacesItsOwnError() async throws {
        let url = URL(string: "https://192.0.2.10/videos/fixture/master.m3u8")!
        let session = jellyfinSession(streamURL: url, log: EventLog(), reopen: { _ in
            throw PlaybackFailure(code: .authenticationRequired)
        }) { true }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        controller.surfaceReconnectTimeout()
        controller.reload(bitrateKbps: 2000)
        #expect(await eventually { controller.playbackError.failure?.code == .authenticationRequired })
    }

    @Test func rejectedEmbyPlaybackInfoBlocksNextNegotiation() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        route.stopStatus.withValue { $0 = 503 }
        let server = URL(string: "https://192.0.2.10")!
        let url = server.appendingPathComponent("fixture.mp4")
        let identity = PlatformClientIdentity.make(clientIdentifier: "stop-fixture")
        let service = MediaBrowserBrowseService(backend: .emby, appModel: AppModel(identity: identity),
                                                session: route.session)
        let backend = BackendSession(kind: .emby, baseURL: server, token: "fixture", userID: "fixture")
        let item = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie")
        let session = MediaBrowserPlaybackSession(
            streamURL: url, backend: .emby, backendLabel: "Emby", httpHeaders: [:],
            playSessionID: "original", sourceMetadata: .init(videoCodec: "hevc"),
            playMethod: .transcode, transcodeReasons: [], progressSession: nil,
            onStop: {}, reopener: { _ in
                _ = try await service.playbackOpen(item: item, session: backend, identity: identity,
                                                   maxVideoBitrateKbps: 2000, mediaSourceId: "wanted")
                throw PlaybackFailure(code: .unknown)
            }, onStopAcknowledged: { true })
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { controller.playbackError.isFailed })
        try #require(route.count(.stop, .answered) >= 1)
        #expect(controller.playbackError.failure?.code == .priorSessionStopUnconfirmed)
        let stops = route.count(.stop, .began)
        controller.retry()
        #expect(await eventually { route.count(.stop, .began) > stops })
        #expect(route.count(.playbackInfo, .began) == 1)
    }

    @Test func qualityChangeInheritsResentStopConfirmation() async throws {
        let log = EventLog()
        let gate = TestGate()
        let url = URL(string: "https://192.0.2.10/videos/fixture/master.m3u8")!
        let session = jellyfinSession(streamURL: url, log: log) {
            log.append("stop")
            guard log.count("stop") == 2 else { return false }
            await gate.wait()
            return true
        }
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { Task { await gate.open() }; controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        controller.surfaceReconnectTimeout()
        controller.retry()
        try #require(await eventually { log.count("stop") == 2 })
        controller.reload(bitrateKbps: 2000)
        await gate.open()
        #expect(await eventually { log.items.contains("negotiate-2000") })
        #expect(log.count("stop") == 2)
    }

    /// #529: the network drops during a restart, so neither the new id's start nor its stop reaches
    /// PMS. Retry then stops an id PMS never saw. The 404 must not refuse Retry for good.
    @Test("#529: Retry works after a restart that never reached the server")
    func retryWorksAfterARestartThatNeverReachedTheServer() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        route.fail([.stop, .decision])
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { controller.playbackError.isFailed })
        try #require(await eventually { Set(route.sessions(.stop)).count == 2 && route.count(.stop, .failed) == 3 },
                     "the failure stops the replacement and the old session")
        route.fail([])
        route.stopStatus.withValue { $0 = 404 }
        let decisions = route.count(.decision, .began)
        controller.retry()
        #expect(await eventually { route.count(.decision, .began) == decisions + 1 },
                "Retry was refused (\(String(describing: controller.playbackError.failure?.code)))")
    }

    /// #529: the old stop is lost and the replacement's decision fails. Retry has to see both sessions
    /// stopped, and Close after a failure stops again what the failure's stops missed.
    @Test("#529: Retry and Close stop again every session whose stop was lost", arguments: [true, false])
    func lostStopsAreSentAgain(retries: Bool) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil })
        route.fail([.stop, .decision])
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { controller.playbackError.isFailed && route.count(.stop, .failed) == 3 })
        let sessions = Set(route.sessions(.decision))
        try #require(sessions.count == 2)
        await controller.waitForPendingStopRequests()
        #expect(controller.unconfirmedPlexStops == sessions)
        route.fail([])
        if retries {
            controller.retry()
            try #require(await eventually { Set(route.sessions(.decision)).count == 3 })
        } else {
            controller.stop()
            await controller.waitForPendingStopRequests()
        }
        #expect(Set(route.sessions(.stop).dropFirst(3)) == sessions)
        #expect(route.count(.stop, .began) == 5)
        #expect(controller.unconfirmedPlexStops.isEmpty && controller.plexStopsInFlight.isEmpty)
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(route.count(.stop, .began) == (retries ? 6 : 5), "a second teardown sent more stops")
    }

    /// #804: the first decision fails, so no transcode exists and Plex answers every stop with 404.
    @Test("#804: Retry works after a failure that came before any transcode")
    func retryWorksAfterAFailureBeforeAnyTranscode() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        route.stopStatus.withValue { $0 = 404 }
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        controller.makeRecoveryClient = { PlexClient(session: route.session, identity: $0) }
        defer { controller.stop() }
        route.fail([.decision])
        controller.start()
        try #require(await eventually { controller.playbackError.isFailed })
        route.fail([])
        controller.retry()
        #expect(await eventually { route.count(.decision, .began) == 2 },
                "Retry was refused (\(String(describing: controller.playbackError.failure?.code)))")
        #expect(!controller.playbackError.isFailed)
    }

    @Test(arguments: [401, 403, 503])
    func plexRejectsUnconfirmedStop(status: Int) async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        route.stopStatus.withValue { $0 = status }
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        controller.surfaceReconnectTimeout()
        controller.retry()
        #expect(await eventually { controller.playbackError.failure?.code == .priorSessionStopUnconfirmed })
    }

    @Test func plexLostResponseRetainsOriginalStopDeadline() async throws {
        let route = PlexFixtureRoute(videoDecision: "transcode")
        route.fail([.stop])
        route.transportFailure.withValue { $0 = .networkConnectionLost }
        let controller = makePlexController(route: route, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.failedAttemptStopTimeout = 0.2
        controller.start()
        try #require(await eventually { route.count(.decision, .began) == 1 })
        controller.surfaceReconnectTimeout()
        try #require(await eventually { route.count(.stop, .failed) == 1 })
        route.fail([])
        controller.reload(bitrateKbps: 2000)
        try await Task.sleep(for: .seconds(0.06))
        #expect(route.count(.stop, .began) == 1)
        #expect(await eventually { route.count(.decision, .began) == 2 })
    }

    private func jellyfinSession(streamURL: URL, log: EventLog,
                                 reopen: RemoteStreamReopener? = nil,
                                 acknowledged: @escaping @MainActor () async -> Bool) -> MediaBrowserPlaybackSession {
        MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "hevc"),
            playMethod: .transcode, transcodeReasons: [], progressSession: nil,
            onStop: { log.append("legacy-stop-0") },
            reopener: reopen ?? { request in
                log.append("negotiate-\(request.bitrateKbps)")
                return RemoteStreamOpenResult(url: streamURL, headers: [:], playSessionId: "session-1",
                                              onStop: {}, onStopAcknowledged: { true })
            },
            onStopAndWait: { _ = await acknowledged() },
            onStopAcknowledged: { await acknowledged() })
    }

    /// Jellyfin-ConsentClobbersDidStop (#531, fixed). The consent request awaits the old session's
    /// stop; a quality change reopens and attaches a new session on the same shared session
    /// object. The consent continuation used to set `didStop = true` on that object after its
    /// await, so Close skipped the new session's stop. The stop is now recorded as it is handed
    /// over (`jellyfin/Faithful-ConsentClobbersDidStop-off.cfg` and its `-PlayerFailure` route,
    /// `NoOrphans`), so the reopen does not send it again either (`StopsNotRepeated`).
    @Test("#531: Close stops the session attached while consent awaited the old stop",
          arguments: ConsentRoute.allCases)
    func closeStopsTheSessionAttachedWhileConsentAwaitedTheOldStop(route: ConsentRoute) async throws {
        let log = EventLog()
        let gate = TestGate()
        let session = try consentSession(route: route, log: log, gate: gate)
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 0)
        try await beginConsentStop(controller, route: route, log: log)
        controller.reload(bitrateKbps: 4000)
        try #require(await eventually { session.playSessionID == "session-1" && !session.didStop },
                     "the reopened session never attached")
        await gate.open()
        try #require(await eventually { log.items.contains("stop-0-end") })
        // The consent continuation resumes on the main actor after the stop. Give it time to run.
        #expect(await !eventually(within: 0.5) { session.didStop },
                "the old consent request marked the attached session stopped")
        #expect(!log.items.contains("stop-1"), "the playing session was stopped: \(log.items)")
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(log.stops == ["stop-0-begin", "stop-0-end", "stop-1"])
    }

    /// #531: Close while the consent request awaits the stop cancels the request. The stop it
    /// handed over still reaches the server, uncancelled, once, and Close's cleanup joins it.
    @Test("#531: Close during the consent stop joins it and sends no second one",
          arguments: ConsentRoute.allCases)
    func closeDuringTheConsentStopJoinsIt(route: ConsentRoute) async throws {
        let log = EventLog()
        let gate = TestGate()
        let session = try consentSession(route: route, log: log, gate: gate)
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 0)
        try await beginConsentStop(controller, route: route, log: log)
        controller.stop()
        var joined = false
        let join = Task { @MainActor in
            await controller.waitForPendingStopRequests()
            joined = true
        }
        #expect(await !eventually(within: 0.2) { joined }, "Close did not join the consent request's stop")
        await gate.open()
        await join.value
        #expect(log.stops == ["stop-0-begin", "stop-0-end"])
        #expect(!controller.videoTranscodeConsent.isPending)
    }

    /// #531: a reopen that needs consent too replaces the waiting request. It sends no second
    /// stop, and still shows its choice only once the old session's stop has finished.
    @Test("#531: a replacing consent request waits for the stop already sent")
    func aReplacingConsentRequestWaitsForTheStopAlreadySent() async throws {
        let log = EventLog()
        let gate = TestGate()
        let session = try consentSession(route: .start, log: log, gate: gate)
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 0)
        try await beginConsentStop(controller, route: .start, log: log)
        controller.reopenRemoteStream(offsetMs: 300_000, bitrateKbps: 0)
        try #require(await eventually { log.items.contains("negotiate-0") })
        #expect(await !eventually(within: 0.3) { controller.videoTranscodeConsent.isPending },
                "the choice showed before the old session's stop finished")
        await gate.open()
        #expect(await eventually { controller.videoTranscodeConsent.isPending })
        #expect(await eventually { log.stops == ["stop-0-begin", "stop-0-end", "stop-1"] })
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(log.stops == ["stop-0-begin", "stop-0-end", "stop-1"])
    }

    /// #531 with #539: a failure after the consent request sent the stop tracks that stop's answer.
    /// If it was not confirmed, Retry re-sends it before it negotiates a replacement.
    @Test("#531: Retry re-sends a consent request's unconfirmed stop", arguments: [false, true])
    func retryResendsAnUnconfirmedConsentStop(declined: Bool) async throws {
        let log = EventLog()
        let gate = TestGate()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = jellyfinSession(streamURL: streamURL, log: log, reopen: { _ in
            log.append("negotiate")
            throw PlaybackFailure(code: .authenticationRequired)
        }) {
            log.append("stop-0")
            guard log.count("stop-0") == 1 else { return true }
            await gate.wait()
            return false
        }
        session.sourceMetadata = .init(videoCodec: "unsupported")
        session.transcodeReasons = ["VideoCodecNotSupported"]
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 0)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { log.count("stop-0") == 1 }, "consent never stopped the old session")
        if declined {
            await gate.open()
            try #require(await eventually { controller.videoTranscodeConsent.isPending })
            controller.declineVideoTranscoding(generation: try #require(controller.videoTranscodeConsent.generation))
        } else {
            // The change's own negotiation fails while the consent request's stop is unanswered.
            controller.reload(bitrateKbps: 4000)
        }
        try #require(await eventually { controller.playbackError.isFailed })
        await gate.open()
        await controller.waitForPendingStopRequests()
        let before = log.items
        try #require(log.count("stop-0") == 1)
        controller.retry()
        #expect(await eventually { log.items.count >= before.count + 2 })
        #expect(Array(log.items.dropFirst(before.count).prefix(2)) == ["stop-0", "negotiate"])
    }

    /// The two routes to a consent request: the first start's stream needs encoding, or the
    /// attached stream fails to play (`handlePlaybackFailure`).
    enum ConsentRoute: CaseIterable { case start, playbackFailure }

    /// A Jellyfin session whose stop waits on `gate`. It records "stop-0-cancelled" if the
    /// task sending it was cancelled, which would abort the real request.
    private func consentSession(route: ConsentRoute, log: EventLog,
                                gate: TestGate) throws -> MediaBrowserPlaybackSession {
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        return MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "unsupported"),
            playMethod: route == .start ? .transcode : .directPlay,
            transcodeReasons: route == .start ? ["VideoCodecNotSupported"] : [],
            progressSession: nil, onStop: { log.append("stop-0-legacy") },
            reopener: { request in
                log.append("negotiate-\(request.bitrateKbps)")
                return RemoteStreamOpenResult(url: streamURL, headers: [:], playSessionId: "session-1",
                                              playMethod: .transcode,
                                              transcodeReasons: ["VideoCodecNotSupported"],
                                              onStop: { log.append("stop-1-legacy") },
                                              onStopAndWait: { log.append("stop-1") })
            },
            onStopAndWait: {
                log.append("stop-0-begin")
                await gate.wait()
                log.append(Task.isCancelled ? "stop-0-cancelled" : "stop-0-end")
            })
    }

    /// Start `controller` and hold its consent request at the old session's stop.
    private func beginConsentStop(_ controller: PlaybackController, route: ConsentRoute,
                                  log: EventLog) async throws {
        controller.start()
        if route == .playbackFailure {
            try #require(await eventually { controller.player.currentItem != nil }, "the first stream never attached")
            controller.handlePlaybackFailure(URLError(.cannotDecodeContentData))
        }
        try #require(await eventually { log.items.contains("stop-0-begin") },
                     "consent never stopped the old session")
    }

    /// Jellyfin-ThirdEncoder (#532). Jellyfin replaces first. The prior session's stop used to wait
    /// 2 s, so two reopens within 2 s left three encoders live. It now goes out with the attach
    /// (#683). The model still finds three while a stop has not been answered yet
    /// (`jellyfin/Finding-ThirdEncoder-Attached.cfg`, `OneEncoderWhilePlaying`).
    @Test("#532: two quick reopens leave at most one extra encoder")
    func twoQuickReopensLeaveAtMostOneExtraEncoder() async throws {
        let log = EventLog()
        var live: Set<String> = ["session-0"]
        var mostLive = 1
        var opened = 0
        // True for each session whose first stop came before the next stream was attached. This holds
        // however slow the test is. A limit on its total time failed on a busy Mac (#545).
        var stoppedBeforeAttach: [Bool] = []
        weak var playing: PlaybackController?
        let stopped: @MainActor (String) -> Void = { id in
            guard live.remove(id) != nil else { return }
            stoppedBeforeAttach.append(playing?.player.currentItem == nil)
        }
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "hevc"),
            playMethod: .transcode, transcodeReasons: [], progressSession: nil,
            onStop: { stopped("session-0") },
            reopener: { request in
                opened += 1
                let id = "session-\(opened)"
                live.insert(id)
                mostLive = max(mostLive, live.count)
                log.append("negotiate-\(request.bitrateKbps)")
                return RemoteStreamOpenResult(url: streamURL, headers: [:], playSessionId: id,
                                              onStop: { stopped(id) })
            })
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        playing = controller
        defer { controller.stop() }
        controller.start()
        try #require(await eventually(within: 30) { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.reload(bitrateKbps: 3000)
        try #require(await eventually(within: 30) { session.playSessionID == "session-1" },
                     "first replacement never attached")
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually(within: 30) { session.playSessionID == "session-2" },
                     "second replacement never attached")
        #expect(mostLive == 2, "live encoders after two quick reopens: \(live.sorted())")
        #expect(stoppedBeforeAttach == [true, true], "an old session's stop waited for the new stream")
    }

    /// #683: Jellyfin converted the old position beside the new one for two seconds, which more than
    /// doubled the wait for the first picture. The second stop catches a conversion that a late
    /// request for the old stream started again.
    @Test("#683: a Jellyfin restart stops the old conversion at once, and again later", arguments: [false, true])
    func aJellyfinRestartStopsTheOldConversionAtOnce(serverReusesTheID: Bool) async throws {
        let log = EventLog()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "hevc"),
            playMethod: .transcode, transcodeReasons: [], progressSession: nil,
            onStop: { log.append("stop-0") },
            reopener: { _ in
                log.append("negotiated")
                return RemoteStreamOpenResult(url: streamURL, headers: [:],
                                              playSessionId: serverReusesTheID ? "session-0" : "session-1",
                                              onStop: { log.append("stop-1") })
            })
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 4000)
        defer { controller.stop() }
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the initial stream never attached")
        controller.reload(bitrateKbps: 3000)
        try #require(await eventually { controller.player.currentItem != nil && log.items.contains("negotiated") })
        #expect(log.items == (serverReusesTheID ? ["negotiated"] : ["negotiated", "stop-0"]))
        try await Task.sleep(for: .seconds(2.5))
        #expect(log.items == (serverReusesTheID ? ["negotiated"] : ["negotiated", "stop-0", "stop-0"]))
    }

    /// Consent overlay left undismissable by a reopen (#535). `reload` and `beginStreaming`
    /// clear `videoTranscodeConsent.generation`, `reopenRemoteStream` does not. A reopen while
    /// the "Allow video transcoding?" choice shows bumps the generation and leaves the overlay
    /// up with both buttons inert. Driven here by a scrub, which reaches `reopenRemoteStream`
    /// through the final-target rebuild just as a track change does.
    @Test("#535: a reopen while the consent choice shows leaves it dismissable")
    func aReopenWhileTheConsentChoiceShowsLeavesItDismissable() async throws {
        let log = EventLog()
        let gate = TestGate()
        let streamURL = try #require(URL(string: "https://192.0.2.10/videos/fixture/master.m3u8"))
        let session = MediaBrowserPlaybackSession(
            streamURL: streamURL, backend: .jellyfin, backendLabel: "Jellyfin", httpHeaders: [:],
            playSessionID: "session-0", sourceMetadata: .init(videoCodec: "unsupported"),
            playMethod: .transcode, transcodeReasons: ["VideoCodecNotSupported"],
            progressSession: nil, onStop: {},
            reopener: { request in
                log.append("negotiate-\(request.bitrateKbps)")
                await gate.wait()
                throw CancellationError()
            },
            onStopAndWait: { log.append("stop-0") })
        let controller = makeMediaBrowserController(session: session, maxVideoBitrateKbps: 0)
        controller.finalTargetSettleNanos = 50_000_000
        controller.start()
        try #require(await eventually { controller.videoTranscodeConsent.isPending })
        controller.performUserSeek(toMs: 600_000)
        try #require(await eventually(within: 3) { log.items.contains { $0.hasPrefix("negotiate-") } },
                     "the scrub never reopened the stream")
        if let generation = controller.videoTranscodeConsent.generation {
            controller.approveVideoTranscoding(generation: generation)
        }
        let dismissable = !controller.videoTranscodeConsent.isPending
        controller.stop()
        await gate.open()
        withKnownIssue("TLA+ finding (#535): a reopen while the consent choice shows leaves a choice neither button can dismiss") {
            #expect(dismissable, "the consent overlay stayed up and its button was inert after the reopen")
        }
    }

    // MARK: - Fixtures

    /// Items never become ready here, so every Close would repeat its stop (#525). Only the tests
    /// for that pass delays.
    private func makePlexController(route: PlexFixtureRoute, maxVideoBitrateKbps: Int,
                                    stopResendDelays: [TimeInterval] = [],
                                    transfer: String = "bt709",
                                    preferences: UserDefaults = .standard) -> PlaybackController {
        let identity = ClientIdentity(clientIdentifier: "formal-model-fixture", product: "Labstream",
                                      version: "1", deviceName: "Test")
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", viewOffset: 120_000, media: [
                Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: [
                    PMSKit.Stream(id: 1, streamType: 1, codec: "hevc", colorTrc: transfer),
                    PMSKit.Stream(id: 2, streamType: 2, codec: "aac", languageCode: "deu", selected: false),
                ])]),
            ]),
            sessionSource: .plex(PlexPlaybackSession(server: URL(string: "https://192.0.2.10:32400")!,
                                                     token: "fixture-token")),
            identity: identity, client: PlexClient(session: route.session, identity: identity),
            maxVideoBitrateKbps: maxVideoBitrateKbps, trackPreferenceDefaults: preferences)
        controller.plexLateStart.resendDelays = stopResendDelays
        return controller
    }

    private func makeMediaBrowserController(session: MediaBrowserPlaybackSession,
                                            maxVideoBitrateKbps: Int) -> PlaybackController {
        let identity = ClientIdentity(clientIdentifier: "formal-model-fixture", product: "Labstream",
                                      version: "1", deviceName: "Test")
        return PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", viewOffset: 120_000),
            sessionSource: .mediaBrowser(session), identity: identity,
            client: PlexClient(identity: identity), maxVideoBitrateKbps: maxVideoBitrateKbps)
    }
}

/// Keeps a proxy's actor busy until `release()`, so a call to it, such as `stop`, stays pending.
private final class ProxyHold: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let hold: Task<Bool, Never>

    init(_ proxy: MediaSessionProxy) async {
        let gate = gate
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        hold = Task.detached { await proxy.occupy(until: gate) { start.finish() } }
        let limit = Task {
            do { try await Task.sleep(for: testWaitLimit) } catch { return }
            Issue.record("the proxy was never held")
            start.finish()
        }
        for await _ in started {}
        limit.cancel()
    }

    /// Safe to call more than once.
    func release() { gate.signal() }

    /// False if the time limit ended the hold, so the test did not run in the order it asked for.
    var lastedUntilRelease: Bool { get async { await hold.value } }
}

private extension MediaSessionProxy {
    /// Blocks its thread on purpose: an `await` would let other calls in. The limit only keeps a
    /// broken test from hanging.
    func occupy(until gate: DispatchSemaphore, held: @Sendable () -> Void) -> Bool {
        held()
        return gate.wait(timeout: .now() + 30) == .success
    }
}

@MainActor
private final class EventLog {
    private(set) var items: [String] = []
    func append(_ item: String) { items.append(item) }
    func count(_ item: String) -> Int { items.filter { $0 == item }.count }
    var stops: [String] { items.filter { $0.hasPrefix("stop-") } }
}

/// Records every Plex control-plane request a controller sends and can hold the responses of
/// chosen kinds until released, so a test can put a start or stop "on the wire".
final class PlexFixtureRoute: @unchecked Sendable {
    enum Kind: Hashable, Sendable { case decision, start, stop, ping, subtitleSelection, audioSelection, playbackInfo, other }
    enum Phase: Sendable { case began, answered, cancelled, failed }
    struct Event: Sendable {
        let kind: Kind
        let phase: Phase
        let session: String?
        let playback: String?
        let offset: String?
    }

    let events = TestLockedBox<[Event]>([])
    private(set) var session: URLSession!
    private var stub: TestURLProtocolStub?
    let stopStatus = TestLockedBox(200)
    /// HTTP statuses of the other kinds, 200 unless set.
    let statuses = TestLockedBox<[Kind: Int]>([:])
    let transportFailure = TestLockedBox(URLError.Code.notConnectedToInternet)
    private let refusals = TestLockedBox<[Kind: Int]>([:])
    private let videoDecision: String
    private let holding = TestLockedBox<Set<Kind>>([])
    private let failing = TestLockedBox<Set<Kind>>([])
    private let held = TestLockedBox<[@Sendable () -> Void]>([])

    init(videoDecision: String) {
        self.videoDecision = videoDecision
        let stub = TestURLProtocolStub(
            onStart: { [weak self] heldRequest in
                self?.start(heldRequest)
            },
            onStop: { [weak self] heldRequest in
                self?.record(heldRequest.request, .cancelled)
            }
        )
        self.stub = stub
        self.session = URLSession(configuration: stub.configuration)
    }

    deinit {
        stub?.invalidate()
    }

    private func start(_ heldRequest: TestHeldURLRequest) {
        let request = heldRequest.request
        if failsNow(request) {
            record(request, .began)
            record(request, .failed)
            heldRequest.fail(URLError(transportFailure.value))
            return
        }
        receive(request) { [weak self] in
            guard let self, !heldRequest.isFinished else { return }
            self.record(request, .answered)
            let (response, data) = self.response(for: request)
            heldRequest.finish(response: response, data: data)
        }
    }

    /// Only the next request of this kind gets this status.
    func refuseNext(_ kind: Kind, with status: Int) { refusals.withValue { $0[kind] = status } }
    func hold(_ kinds: Set<Kind>) { holding.withValue { $0 = kinds } }
    /// Requests of these kinds fail at once with a transport error, as with no network.
    func fail(_ kinds: Set<Kind>) { failing.withValue { $0 = kinds } }
    func failsNow(_ request: URLRequest) -> Bool { failing.value.contains(Self.kind(of: request)) }

    func releaseHeld() {
        let pending = held.withValue { list -> [@Sendable () -> Void] in
            defer { list.removeAll() }
            return list
        }
        pending.forEach { $0() }
    }

    func count(_ kind: Kind, _ phase: Phase) -> Int {
        events.value.filter { $0.kind == kind && $0.phase == phase }.count
    }

    /// The session ids of the requests of this kind, in the order they were sent.
    func sessions(_ kind: Kind) -> [String] {
        events.value.filter { $0.kind == kind && $0.phase == .began }.compactMap(\.session)
    }

    /// The viewing ids of all decisions.
    var playbackIDs: Set<String> { Set(events.value.filter { $0.kind == .decision }.compactMap(\.playback)) }

    func firstIndex(_ kind: Kind, _ phase: Phase) -> Int? {
        events.value.firstIndex { $0.kind == kind && $0.phase == phase }
    }

    func lastIndex(_ kind: Kind, _ phase: Phase) -> Int? {
        events.value.lastIndex { $0.kind == kind && $0.phase == phase }
    }

    static func kind(of request: URLRequest) -> Kind {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/PlaybackInfo") { return .playbackInfo }
        if path.hasSuffix("/ActiveEncodings") { return .stop }
        if path.hasSuffix("/decision") { return .decision }
        if path.hasSuffix("start.m3u8") { return .start }
        if path.hasSuffix("/transcode/universal/stop") { return .stop }
        if path.hasSuffix("/transcode/universal/ping") { return .ping }
        if path.contains("/library/parts/") {
            return request.url?.query?.contains("audioStreamID=") == true ? .audioSelection : .subtitleSelection
        }
        return .other
    }

    func record(_ request: URLRequest, _ phase: Phase) {
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems
        events.withValue {
            $0.append(Event(kind: Self.kind(of: request), phase: phase,
                            session: query?.first { $0.name == "session" }?.value,
                            playback: query?.first { $0.name == "X-Plex-Session-Identifier" }?.value,
                            offset: query?.first { $0.name == "offset" }?.value))
        }
    }

    func response(for request: URLRequest) -> (HTTPURLResponse, Data) {
        let body: String = switch Self.kind(of: request) {
        case .decision:
            #"{"MediaContainer":{"generalDecisionCode":1001,"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"decision":"\#(videoDecision)"}]}]}]}]}}"#
        case .playbackInfo: #"{"PlaySessionId":"rejected","MediaSources":[{"Id":"other","TranscodingUrl":"/stream.m3u8"}]}"#
        case .start: "#EXTM3U\n"
        case .stop, .ping, .subtitleSelection, .audioSelection, .other: "{}"
        }
        let kind = Self.kind(of: request)
        let refusal = refusals.withValue { $0.removeValue(forKey: kind) }
        let status = refusal ?? (kind == .stop ? stopStatus.value : statuses.value[kind] ?? 200)
        return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                headerFields: nil)!, Data(body.utf8))
    }

    /// Answer now, or park `deliver` until `releaseHeld()`.
    func receive(_ request: URLRequest, deliver: @escaping @Sendable () -> Void) {
        record(request, .began)
        if holding.value.contains(Self.kind(of: request)) {
            held.withValue { $0.append(deliver) }
        } else {
            deliver()
        }
    }
}
