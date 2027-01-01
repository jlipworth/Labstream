import AVFoundation
import Foundation
@testable import PMSKit
import Testing
@testable import Labstream

/// Waits for something that has to happen. The whole test run starts at once, and on a busy Mac that alone
/// can hold the main actor for more than the usual five seconds.
@MainActor
func happens(_ condition: () -> Bool) async -> Bool {
    await eventually(timeout: .seconds(30), condition)
}

/// #821: what the controller does when a quality that Adaptive Bitrate chose doesn't hold. The rules are
/// tested in PMSKit's `AdaptiveBitrateFailedQualityTests`. The media address answers nothing, so the
/// player only ever waits, as it does on a connection that is too slow.
@Suite("Adaptive Bitrate recovery (#821)", .serialized)
@MainActor
struct AdaptiveBitrateRecoveryTests {
    enum Server: CaseIterable, Sendable { case plex, jellyfin, emby }

    @Test("A stall right after a step up goes back down", arguments: Server.allCases)
    func aStallAfterAStepUpGoesBackDown(server: Server) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.justSteppedUp()
        try await film.stall()
        try await film.expectSteppedDown()
    }

    @Test("A stream that fails right after a step up goes back down once", arguments: Server.allCases)
    func aFailureAfterAStepUpGoesBackDownOnce(server: Server) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.justSteppedUp()
        film.controller.handlePlaybackFailure(URLError(.timedOut))
        try await film.expectSteppedDown()
        film.controller.handlePlaybackFailure(URLError(.timedOut))
        #expect(film.controller.playbackError.isFailed, "the second failure was hidden")
        #expect(film.controller.maxVideoBitrateKbps == 4_000)
    }

    /// Every other way to end a raised stream with an error.
    enum Failure: CaseIterable, Sendable { case reconnect, dolbyVision, paused }

    @Test("Other failures right after a step up go back down too", arguments: Server.allCases, Failure.allCases)
    func otherFailuresGoBackDownToo(server: Server, failure: Failure) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.justSteppedUp()
        switch failure {
        case .reconnect:
            film.controller.beginReconnectStatus()
            film.controller.surfaceReconnectTimeout()
            #expect(!film.controller.reconnectInProgress, "the old timer can end the new stream")
        case .dolbyVision:
            film.controller.handleDVGuardTimeout()
        case .paused:
            film.controller.requestPause()
            film.controller.handlePlaybackFailure(URLError(.timedOut))
        }
        try await film.expectSteppedDown()
        #expect(film.controller.userWantsPaused == (failure == .paused))
    }

    @Test("A step up the server refuses goes back down", arguments: Server.allCases)
    func aRefusedStepUpGoesBackDown(server: Server) async throws {
        let film = try await Film(server, kbps: 4_000, limit: 8_000)
        defer { film.controller.stop() }
        try film.stepUp(refusedWith: 503)
        #expect(await happens { film.controller.maxVideoBitrateKbps == 4_000 })
        #expect(await happens { film.controller.player.currentItem != nil && !film.controller.restartInFlight })
        #expect(!film.controller.playbackError.isFailed)
        if server != .plex { #expect(film.requestedKbps == [8_000, 4_000]) }
    }

    @Test("An unconfirmed Emby stop is shown and not followed by another stream")
    func anUnconfirmedEmbyStopIsShown() async throws {
        let film = try await Film(.emby, kbps: 4_000, limit: 8_000, confirmsStop: false)
        defer { film.controller.stop() }
        try film.stepUp(refusedWith: nil)
        #expect(await happens { film.controller.playbackError.failure?.code == .priorSessionStopUnconfirmed })
        #expect(film.requestedKbps.isEmpty)
    }

    @Test("Without a step up a failure is shown", arguments: Server.allCases)
    func withoutAStepUpAFailureIsShown(server: Server) async throws {
        let film = try await Film(server)
        defer { film.controller.stop() }
        film.controller.handlePlaybackFailure(URLError(.timedOut))
        #expect(film.controller.playbackError.isFailed)
        #expect(film.controller.maxVideoBitrateKbps == 8_000)
    }

    @Test("A sign-in problem or the setting turned off shows the error", arguments: [true, false])
    func someFailuresAreAlwaysShown(enabled: Bool) async throws {
        let film = try await Film(.plex, adaptive: enabled)
        defer { film.controller.stop() }
        film.justSteppedUp()
        if enabled {
            for failure in [PlaybackFailure(code: .authenticationRequired), .init(code: .serverHTTP, httpStatus: 401)] {
                #expect(!film.controller.undoFailedUpshift(failure))
            }
        } else {
            film.controller.handlePlaybackFailure(URLError(.timedOut))
            #expect(film.controller.playbackError.isFailed)
        }
        #expect(film.controller.maxVideoBitrateKbps == 8_000)
    }

    @Test("Original never becomes a conversion", arguments: Server.allCases)
    func originalNeverBecomesAConversion(server: Server) async throws {
        let film = try await Film(server, kbps: 0)
        defer { film.controller.stop() }
        film.justSteppedUp()
        #expect(!film.controller.undoFailedUpshift())
        #expect(!film.controller.attemptAdaptiveBitrateFallback(fields: [:]))
        #expect(film.controller.maxVideoBitrateKbps == 0)
        #expect(!film.controller.videoTranscodeApprovedForCurrentItem)
        #expect(film.requestedKbps.allSatisfy { $0 == 0 })
    }

    @Test("A quality the viewer picks forgets what failed, and a track change does not")
    func theViewersQualityForgets() async throws {
        let film = try await Film(.plex)
        defer { film.controller.stop() }
        film.justSteppedUp()
        try await film.stall()
        try await film.expectSteppedDown()
        film.controller.restartAtCurrentPosition(offsetMs: 0, bitrateKbps: 4_000, intent: .audioTrackChange)
        #expect(film.controller.adaptiveBitratePolicy.failedKbps == [8_000])
        film.controller.reload(bitrateKbps: 8_000)
        #expect(film.controller.adaptiveBitratePolicy.failedKbps.isEmpty)
    }

    @Test("The network is watched only while the setting is on, and not after Close")
    func theNetworkIsWatchedWhileNeeded() async throws {
        let off = try await Film(.plex, adaptive: false)
        #expect(off.controller.adaptiveNetworkWatcher == nil)
        off.controller.stop()
        let on = try await Film(.plex)
        #expect(on.controller.adaptiveNetworkWatcher != nil)
        on.controller.stop()
        #expect(on.controller.adaptiveNetworkWatcher == nil)
    }

    /// A film playing at `kbps`, with its first stream attached. `ReconnectTimerTests` uses it too.
    @MainActor
    final class Film {
        let controller: PlaybackController
        private let route: PlexFixtureRoute
        private let preferences = TestUserDefaults()
        private let reopened = TestLockedBox<[Int]>([])
        /// Jellyfin or Emby answers a request for more than 4 Mbps with this status.
        private let refusal = TestLockedBox<Int?>(nil)
        private let server: Server

        /// The qualities asked of Jellyfin or Emby after the first stream.
        var requestedKbps: [Int] { reopened.value }

        init(_ server: Server, kbps: Int = 8_000, limit: Int? = nil, adaptive: Bool = true,
             confirmsStop: Bool = true,
             beforeStart: (PlaybackController) -> Void = { _ in }) async throws {
            self.server = server
            route = PlexFixtureRoute(videoDecision: kbps == 0 ? "copy" : "transcode")
            preferences.defaults.set(adaptive, forKey: PlaybackPreferences.Keys.adaptiveBitrateEnabled)
            let source: PlaybackSessionSource
            if server == .plex {
                source = .plex(PlexPlaybackSession(server: URL(string: "https://192.0.2.10:32400")!,
                                                   token: "fixture-token"))
            } else {
                let stream = URL(string: "https://192.0.2.10/videos/fixture/master.m3u8")!
                source = .mediaBrowser(MediaBrowserPlaybackSession(
                    streamURL: stream, backend: server == .emby ? .emby : .jellyfin,
                    backendLabel: server == .emby ? "Emby" : "Jellyfin", httpHeaders: [:],
                    playSessionID: "session-0", sourceMetadata: .init(videoCodec: "hevc"),
                    playMethod: kbps == 0 ? .directPlay : .transcode, transcodeReasons: [],
                    progressSession: nil, onStop: {},
                    reopener: { [reopened, refusal] request in
                        reopened.withValue { $0.append(request.bitrateKbps) }
                        if request.bitrateKbps > 4_000, let status = refusal.value {
                            throw MediaBrowserRequestError.httpStatus(status)
                        }
                        return RemoteStreamOpenResult(url: stream, headers: [:], playSessionId: "session-1",
                                                      onStop: {}, onStopAcknowledged: { true })
                    },
                    onStopAcknowledged: { confirmsStop }))
            }
            let identity = ClientIdentity(clientIdentifier: "adaptive-fixture", product: "Labstream",
                                          version: "1", deviceName: "Test")
            // It starts from the beginning. At a resume point Emby first waits for the server.
            controller = PlaybackController(
                item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
                    Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: [
                        PMSKit.Stream(id: 1, streamType: 1, codec: "hevc", colorTrc: "bt709"),
                    ])]),
                ]),
                sessionSource: source, identity: identity,
                client: PlexClient(session: route.session, identity: identity),
                maxVideoBitrateKbps: kbps, trackPreferenceDefaults: preferences.defaults)
            if let limit { controller.userSelectedMaxVideoBitrateKbps = limit }
            beforeStart(controller)
            controller.start()
            try #require(await happens { self.controller.player.currentItem != nil && !self.controller.restartInFlight })
        }

        /// The policy stepped down to 4 Mbps long ago and went back up to 8 Mbps 20 s ago.
        func justSteppedUp() {
            let up = ProcessInfo.processInfo.systemUptime - 20
            var policy = controller.adaptiveBitratePolicy
            #expect(policy.recordStall(now: up - 1_000, currentKbps: 8_000, userSelectedMaximumKbps: 8_000) != nil)
            for now in [up - 200, up] {
                let decision = policy.recordHealthyPlayback(
                    now: now, currentKbps: 4_000, userSelectedMaximumKbps: 8_000,
                    bufferedAheadSeconds: 100, likelyToKeepUp: true, observedBitrateKbps: 50_000)
                #expect((decision?.direction == .up) == (now == up))
            }
            controller.adaptiveBitratePolicy = policy
        }

        /// The policy asks for 8 Mbps now, and the server refuses it.
        func stepUp(refusedWith status: Int?) throws {
            refusal.withValue { $0 = status }
            // Plex refuses only this one decision.
            if server == .plex, let status { route.refuseNext(.decision, with: status) }
            let now = ProcessInfo.processInfo.systemUptime
            var decision: AdaptiveBitratePolicy.Decision?
            for time in [now - 200, now] {
                decision = controller.adaptiveBitratePolicy.recordHealthyPlayback(
                    now: time, currentKbps: 4_000, userSelectedMaximumKbps: 8_000,
                    bufferedAheadSeconds: 100, likelyToKeepUp: true)
            }
            #expect(controller.applyAdaptiveBitrateDecision(try #require(decision), baseFields: [:]))
        }

        /// The watchdog fires after the longest wait it allows.
        func stall() async throws {
            controller.player.play()
            try #require(await happens {
                self.controller.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            })
            controller.stallWaitingSince = ProcessInfo.processInfo.systemUptime - 1_000
            controller.handleStallTimeout()
        }

        func expectSteppedDown() async throws {
            #expect(!controller.playbackError.isFailed, "the error was shown instead")
            #expect(controller.maxVideoBitrateKbps == 4_000)
            #expect(controller.userSelectedMaxVideoBitrateKbps == 8_000, "the viewer's setting changed")
            if server == .plex {
                #expect(await happens { self.route.count(.decision, .began) == 2 }, "no new stream was requested")
            } else {
                #expect(await happens { self.requestedKbps == [4_000] }, "asked for \(requestedKbps)")
            }
            try #require(await happens { self.controller.player.currentItem != nil && !self.controller.restartInFlight })
        }
    }
}
