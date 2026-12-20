import AVFoundation
import Foundation
import MediaAccessibility
import PMSKit
import Testing
@testable import Labstream

// MARK: - CaptionAppearanceTests

@Suite("Caption appearance")
struct CaptionAppearanceTests {
    @Test("offline presentation clamps opacity size and radius")
    func clampsValues() {
        let value = OfflineCaptionPresentationPolicy.make(
            relativeCharacterSize: 9,
            fontName: "",
            foreground: CaptionColorComponents(red: 2, green: -1, blue: 0.5, opacity: 4),
            background: CaptionColorComponents(red: 0, green: 0, blue: 0, opacity: -2),
            window: nil,
            edgeRawValue: Int(MACaptionAppearanceTextEdgeStyle.uniform.rawValue),
            windowCornerRadius: 100)

        #expect(value.relativeCharacterSize == 3)
        #expect(value.fontName == nil)
        #expect(value.foreground.red == 1)
        #expect(value.foreground.green == 0)
        #expect(value.foreground.opacity == 1)
        #expect(value.background.opacity == 0)
        #expect(value.edge == .uniform)
        #expect(value.windowCornerRadius == 40)
    }

    @Test("undefined edge and invalid numbers use legible fallbacks")
    func fallbackValues() {
        let value = OfflineCaptionPresentationPolicy.make(
            relativeCharacterSize: .nan,
            fontName: nil,
            foreground: nil,
            background: nil,
            window: nil,
            edgeRawValue: 999,
            windowCornerRadius: .infinity)

        #expect(value.relativeCharacterSize == 1)
        #expect(value.foreground == .white)
        #expect(value.background.opacity == 0.62)
        #expect(value.edge == .none)
        #expect(value.windowCornerRadius == 0)
    }

    @Test("preview availability preserves lower deployment targets")
    @MainActor
    func availabilityIsRuntimeGated() {
        let controller = CaptionAppearanceController()
        // The assertion intentionally follows the runtime rather than assuming the deployment
        // floor; constructing the controller is the regression check for pre-preview OS support.
        if #available(macOS 26.4, iOS 26.4, tvOS 26.4, visionOS 26.4, *) {
            #expect(controller.supportsNativePreview)
        } else {
            #expect(!controller.supportsNativePreview)
        }
        controller.stopPreview()
        controller.attachPlayerLayer(nil)
    }
}

// MARK: - NowPlayingPresentationStateTests

struct NowPlayingPresentationStateTests {
    @Test func plainPresentationOpensAtTop() {
        var state = NowPlayingPresentationState()

        state.present()

        #expect(state.isPresented)
        #expect(!state.scrollToQueue)
    }

    @Test func queuePresentationResetsThroughSharedDismissalPath() {
        var state = NowPlayingPresentationState()
        state.present(scrollToQueue: true)

        state.dismiss()

        #expect(!state.isPresented)
        #expect(!state.scrollToQueue)
    }
}

// MARK: - PlaybackFailureMessageTests

@MainActor
struct PlaybackFailureMessageTests {
    @Test func decoderErrorUsesPlainLanguageAndClearResets() {
        let state = PlaybackError()
        state.set(NSError(domain: "CoreMediaErrorDomain", code: -12910))
        #expect(state.isFailed)
        #expect(state.message?.contains("could not decode") == true)
        #expect(state.message?.contains("12910") == false)
        #expect(state.message?.contains("LS-PB-999") == true)
        state.clear()
        #expect(!state.isFailed)
        #expect(state.message == nil)
    }

    @Test func unknownErrorDoesNotLeakDescription() {
        let state = PlaybackError()
        state.set(NSError(domain: "Unrecognized", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "private-server/token"]))
        #expect(state.message?.contains("Report a problem") == true)
        #expect(state.message?.contains("private-server") == false)
    }

    @Test func deadlineExplanationDoesNotExposeCodesOrPromiseRetrySuccess() {
        let message = HLSStartupDeadlinePolicy.failureMessage(errorLogCodes: [-12889, -16830])
        #expect(!message.contains("12889"))
        #expect(!message.contains("usually ready"))
        #expect(message.contains("may"))
    }

    @Test func consentUsesTypedSafeExplanation() {
        let state = PlaybackError()
        state.set(NSError(domain: "Labstream.Playback", code: -290,
                          userInfo: [NSLocalizedDescriptionKey: "Video transcoding was not authorized."]))
        #expect(state.failure?.code == .consentRequired)
        #expect(state.message?.contains("requires your permission") == true)
        #expect(state.message?.contains("LS-PB-005") == true)
    }

    @Test func typedHTTPFailureWinsOverUnderlyingDecoderExplanation() {
        let state = PlaybackError()
        state.set(NSError(domain: "HTTPErrorDomain", code: 503, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -12910)]))
        #expect(state.failure?.code == .serverHTTP)
        #expect(state.message?.contains("LS-PB-002") == true)
        #expect(state.message?.contains("could not decode") == false)
    }

    @Test func unrecognizedAuthoredDomainDoesNotBypassClosedVocabulary() {
        let state = PlaybackError()
        state.set(NSError(domain: "Labstream.Playback", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "private-server/token"]))
        #expect(state.failure?.code == .unknown)
        #expect(state.message?.contains("private-server") == false)
        #expect(state.message?.contains("LS-PB-999") == true)
    }

}

// MARK: - PlaybackRelativeSeekPolicyTests

struct PlaybackRelativeSeekPolicyTests {
    @Test func rapidOppositeJumpsComposeAgainstOutstandingTarget() {
        let forward = PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: 571_000,
            explicitBaseMs: nil, fallbackMs: 0, deltaSeconds: 30, durationMs: nil)
        #expect(forward == 601_000)
        let backward = PlaybackRelativeSeekPolicy.target(heldMs: forward, liveMs: 571_000,
            explicitBaseMs: 571_000, fallbackMs: 0, deltaSeconds: -30, durationMs: nil)
        #expect(backward == 571_000)
    }

    @Test func clearedHoldUsesAdvancingLiveClockThenExplicitBaseThenFallback() {
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: 610_000,
            explicitBaseMs: 571_000, fallbackMs: 1, deltaSeconds: 10, durationMs: nil) == 620_000)
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: nil,
            explicitBaseMs: 571_000, fallbackMs: 1, deltaSeconds: 10, durationMs: nil) == 581_000)
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: nil,
            explicitBaseMs: nil, fallbackMs: 571_000, deltaSeconds: 10, durationMs: nil) == 581_000)
    }

    @Test func zeroHoldIsAuthoritativeAndFallbackIsLazy() {
        var fallbackCalls = 0
        func fallback() -> Int { fallbackCalls += 1; return 600_000 }
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: 0, liveMs: 571_000,
            explicitBaseMs: nil, fallbackMs: fallback(), deltaSeconds: 10, durationMs: nil) == 10_000)
        #expect(fallbackCalls == 0)
    }

    @Test func clampsAndOverflowRetainSafeBounds() {
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: 1000,
            explicitBaseMs: nil, fallbackMs: 0, deltaSeconds: -30, durationMs: 6000) == 0)
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: 1000,
            explicitBaseMs: nil, fallbackMs: 0, deltaSeconds: 30, durationMs: 6000) == 6000)
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: Int.max,
            explicitBaseMs: nil, fallbackMs: 0, deltaSeconds: Int.max, durationMs: nil) == Int.max)
        #expect(PlaybackRelativeSeekPolicy.target(heldMs: nil, liveMs: 1000,
            explicitBaseMs: nil, fallbackMs: 0, deltaSeconds: Int.min, durationMs: nil) == 0)
    }
}

// MARK: - PlaybackRestartIntentTests

struct PlaybackRestartIntentTests {
    @Test func ordinaryRestartsShareTheExactExistingPreparationRecipe() {
        let intents: [PlaybackRestartIntent] = [
            .subtitleTrackChange,
            .audioTrackChange,
            .qualityChange,
            .adaptiveBitrate,
            // The session-expiry reopen is an ordinary in-place restart: it keeps the control
            // client and the Plex stop-before-start order of a quality change.
            .sessionExpiredReopen,
        ]
        // Ordinary intents plus explicitRetry; a new case must get its own exact plan test.
        #expect(PlaybackRestartIntent.allCases.count == 6)

        for intent in intents {
            let plan = intent.plan
            #expect(plan.preparationSteps == [
                .resetFinalTarget,
                .rearmStartupDeadlineRetry,
                .removeObservers,
            ])
            #expect(plan.plexControlClient == .preserve)
        }
    }

    @Test func explicitRetryRetainsItsAdditionalRecoveryPreparation() {
        let plan = PlaybackRestartIntent.explicitRetry.plan

        #expect(plan.preparationSteps == [
            .resetFinalTarget,
            .resetAdaptiveBitrate,
            .rearmStartupDeadlineRetry,
            .removeObservers,
        ])
        #expect(plan.plexControlClient == .refreshForRecovery)
    }
}

// MARK: - PlaybackSessionSourceTests

@MainActor
struct PlaybackSessionSourceTests {
    @Test func sourceKindsExposeOnlyTheirShippedCapabilities() throws {
        let server = try #require(URL(string: "https://media.example.test"))
        let file = URL(fileURLWithPath: "/tmp/offline-video.mkv")
        let stream = try #require(URL(string: "https://media.example.test/master.m3u8"))
        let mediaBrowser = MediaBrowserPlaybackSession(
            streamURL: stream,
            backendLabel: "Jellyfin",
            httpHeaders: [:],
            playSessionID: "play-1",
            sourceMetadata: .empty,
            playMethod: .transcode,
            transcodeReasons: [],
            progressSession: nil,
            onStop: {},
            reopener: { _ in RemoteStreamOpenResult(url: stream, headers: [:]) })

        let plex = PlaybackSessionSource.plex(PlexPlaybackSession(server: server, token: "token"))
        let remote = PlaybackSessionSource.mediaBrowser(mediaBrowser)
        let offline = PlaybackSessionSource.offline(OfflinePlaybackSession(fileURL: file))

        #expect(plex.kind == .plex)
        #expect(plex.pathMode == "plex_stream")
        #expect(plex.supportsStreamReopen)
        #expect(remote.kind == .mediaBrowser)
        #expect(remote.pathMode == "remote_stream")
        #expect(remote.supportsStreamReopen)
        #expect(offline.kind == .offline)
        #expect(offline.pathMode == "local_file")
        #expect(!offline.supportsStreamReopen)
    }

    @Test func controllerCapabilitiesComeFromTypedSourceRatherThanNilCombinations() throws {
        let server = try #require(URL(string: "https://media.example.test"))
        let identity = ClientIdentity(clientIdentifier: "device-1",
                                      product: "Labstream",
                                      version: "1",
                                      deviceName: "Test Device")
        let client = PlexClient(identity: identity)
        let item = MediaItem(ratingKey: "item-1", title: "Test", type: "movie")

        let plex = PlaybackController(
            item: item,
            sessionSource: .plex(PlexPlaybackSession(server: server, token: "token")),
            identity: identity,
            client: client)
        let offline = PlaybackController(
            item: item,
            sessionSource: .offline(OfflinePlaybackSession(
                fileURL: URL(fileURLWithPath: "/tmp/offline-video.mkv"))),
            identity: identity,
            client: client)

        #expect(plex.isStreaming)
        #expect(plex.supportsQualityReload)
        #expect(plex.supportsMetadataAudioSelection)
        #expect(!offline.isStreaming)
        #expect(!offline.supportsQualityReload)
        #expect(!offline.supportsMetadataAudioSelection)
        #expect(!offline.supportsMetadataSubtitleSelection)
    }
}

// MARK: - PlaybackStopIntegrationTests

@MainActor
struct PlaybackStopIntegrationTests {
    @Test func stopDetachesItemEvenWhileControllerRemainsAlive() {
        let identity = ClientIdentity(clientIdentifier: "stop-fixture", product: "Labstream",
                                      version: "1", deviceName: "Fixture")
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "stop-fixture", title: "Fixture", type: "movie"),
            sessionSource: .offline(OfflinePlaybackSession(fileURL: URL(fileURLWithPath: "/fixture.invalid"))),
            identity: identity, client: PlexClient(identity: identity))
        // An empty composition exercises real AVPlayer ownership without network or files.
        let item = AVPlayerItem(asset: AVMutableComposition())
        controller.player.replaceCurrentItem(with: item)
        #expect(controller.player.currentItem === item)

        controller.stop()
        #expect(controller.player.currentItem == nil)
        #expect(controller.player.rate == 0)
        controller.stop()
        #expect(controller.player.currentItem == nil)
    }
}

// MARK: - PlaybackTransportDiagnosticsTests

@MainActor
struct PlaybackTransportDiagnosticsTests {
    @Test(arguments: ["http://127.0.0.1:8000/a", "http://localhost:8000/a", "http://[::1]:8000/a"])
    func proxySamplesAreUnavailableBeforeAnAccessLogExists(address: String) throws {
        let diagnostics = PlaybackDiagnostics()
        diagnostics.observedBitrateKbps = 4_000_000
        diagnostics.observedBitrateState = .active
        diagnostics.prepareTransport(url: try #require(URL(string: address)))
        #expect(diagnostics.usesLocalMediaProxy)
        #expect(diagnostics.observedBitrateState == .localProxy)
        #expect(diagnostics.observedBitrateLabel == "Unavailable (local proxy)")
        #expect(diagnostics.observedBitrateKbps == 0)
        #expect(diagnostics.currentObservedBitrateForAdaptationKbps == 0)
    }

    @Test func directReplacementDoesNotInheritProxyOrOldThroughput() throws {
        let diagnostics = PlaybackDiagnostics()
        diagnostics.prepareTransport(url: URL(string: "http://127.0.0.1:8000/a"))
        diagnostics.prepareTransport(url: URL(string: "https://media.invalid/a"))
        #expect(!diagnostics.usesLocalMediaProxy)
        #expect(diagnostics.observedBitrateState == .unavailable)
        #expect(diagnostics.currentObservedBitrateForAdaptationKbps == 0)
        diagnostics.prepareTransport(url: nil)
        #expect(!diagnostics.usesLocalMediaProxy)
    }
}

// MARK: - VideoNowPlayingMetadataObserverTests

@MainActor
@Suite("Video Now Playing event observer")
struct VideoNowPlayingMetadataObserverTests {
    @Test func publishesExactDynamicOverrides() {
        let registry = VideoNowPlayingMetadataObserverRegistry()
        var received: [VideoNowPlayingMetadataUpdate] = []
        registry.observe { received.append($0) }

        registry.publish(.init(elapsedMillisecondsOverride: 12_345,
                               playbackRateOverride: 1.25))

        #expect(received == [.init(elapsedMillisecondsOverride: 12_345,
                                  playbackRateOverride: 1.25)])
    }

    @Test func staleRemovalCannotUnregisterReplacementObserver() {
        let registry = VideoNowPlayingMetadataObserverRegistry()
        var received: [String] = []
        let stale = registry.observe { _ in received.append("stale") }
        let current = registry.observe { _ in received.append("current") }

        registry.remove(stale)
        registry.publish(.init(elapsedMillisecondsOverride: nil, playbackRateOverride: 0))
        registry.remove(current)
        registry.publish(.init(elapsedMillisecondsOverride: nil, playbackRateOverride: 1))

        #expect(received == ["current"])
    }
}

// MARK: - VideoPlaybackLifecycleTests

@MainActor
struct VideoPlaybackLifecycleTests {
    @Test func rearmingOrEndingReconnectRejectsOldDeadline() {
        let authority = PlaybackReconnectWatchdogAuthority()
        let first = authority.arm()
        let second = authority.arm()
        #expect(!authority.accepts(first))
        #expect(authority.accepts(second))
        authority.end()
        #expect(!authority.accepts(second))
    }

    @Test func interruptionResumeAuthoritySurvivesItemObserverRebind() {
        let authority = AudioInterruptionResumeAuthority()
        authority.interruptionBegan(wasPlaying: true)

        // PlaybackController.load() rebinds observers here; session authority is untouched.
        #expect(authority.interruptionEnded(shouldResume: true))
        #expect(!authority.interruptionEnded(shouldResume: true))
    }

    @Test func interruptionResumeAuthorityRespectsPauseAndTeardown() {
        let authority = AudioInterruptionResumeAuthority()
        authority.interruptionBegan(wasPlaying: false)
        #expect(!authority.interruptionEnded(shouldResume: true))

        authority.interruptionBegan(wasPlaying: true)
        authority.reset()
        #expect(!authority.interruptionEnded(shouldResume: true))
    }

    @Test func onlyCurrentNonCancelledCallbackIsAccepted() {
        #expect(VideoPlaybackLifecyclePolicy.accepts(capturedGeneration: 4,
                                                     currentGeneration: 4))
        #expect(!VideoPlaybackLifecyclePolicy.accepts(capturedGeneration: 4,
                                                      currentGeneration: 4,
                                                      isCancelled: true))
    }

}
