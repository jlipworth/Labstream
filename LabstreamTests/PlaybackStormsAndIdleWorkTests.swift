import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Observation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

// MARK: - Helpers

/// Runs `mutation` while observing the properties read by `observe` and returns true iff
/// Swift Observation triggered `onChange`.
@MainActor
private func didTriggerObservation(
    observing observe: () -> Void,
    during mutation: () -> Void
) -> Bool {
    let triggered = Mutex(false)
    withObservationTracking {
        observe()
    } onChange: {
        triggered.withLock { $0 = true }
    }
    mutation()
    return triggered.withLock { $0 }
}

@MainActor
private func makeOfflineTestController(
    item: MediaItem = MediaItem(ratingKey: "test-item", title: "Test Movie", type: "movie", duration: 120_000)
) -> PlaybackController {
    let identity = ClientIdentity(clientIdentifier: "test-storms",
                                  product: "Labstream",
                                  version: "1",
                                  deviceName: "Test")
    return PlaybackController(
        item: item,
        sessionSource: .offline(OfflinePlaybackSession(fileURL: URL(fileURLWithPath: "/fixture.invalid"))),
        identity: identity,
        client: PlexClient(identity: identity)
    )
}

private func makeTwoColorSheetPNG(width: Int, height: Int) throws -> Data {
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
        | CGImageAlphaInfo.premultipliedLast.rawValue
    let context = try #require(CGContext(data: nil,
                                         width: width,
                                         height: height,
                                         bitsPerComponent: 8,
                                         bytesPerRow: width * 4,
                                         space: sRGB,
                                         bitmapInfo: bitmapInfo))
    context.setFillColor(try #require(CGColor(colorSpace: sRGB, components: [1, 0, 0, 1])))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(try #require(CGColor(colorSpace: sRGB, components: [0, 0, 1, 1])))
    context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    let image = try #require(context.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}

private func centerRGB(_ image: CGImage) throws -> (UInt8, UInt8, UInt8) {
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    var bytes = [UInt8](repeating: 0, count: 4)
    try bytes.withUnsafeMutableBytes { storage in
        let context = try #require(CGContext(data: storage.baseAddress,
                                             width: 1,
                                             height: 1,
                                             bitsPerComponent: 8,
                                             bytesPerRow: 4,
                                             space: sRGB,
                                             bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                                | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    return (bytes[0], bytes[1], bytes[2])
}

// MARK: - 1. OfflineSubtitleOverlayState (#607-1)

@MainActor
struct OfflineSubtitleOverlayObservationTests {
    @Test func settingIdenticalValuesDoesNotInvalidate() {
        let state = OfflineSubtitleOverlayState()
        #expect(state.text == nil)

        // Repeated nil writes must be silent no-ops (2Hz timer when no offline sidecar active).
        for _ in 0..<5 {
            let changed = didTriggerObservation(observing: { _ = state.text }) {
                state.set(nil)
            }
            #expect(!changed)
        }

        // nil -> "a" invalidates
        #expect(didTriggerObservation(observing: { _ = state.text }) { state.set("a") })
        #expect(state.text == "a")

        // "a" -> "a" does NOT invalidate
        #expect(!didTriggerObservation(observing: { _ = state.text }) { state.set("a") })

        // "a" -> "b" invalidates
        #expect(didTriggerObservation(observing: { _ = state.text }) { state.set("b") })
        #expect(state.text == "b")

        // "b" -> nil invalidates
        #expect(didTriggerObservation(observing: { _ = state.text }) { state.set(nil) })
        #expect(state.text == nil)

        // nil -> nil does NOT invalidate
        #expect(!didTriggerObservation(observing: { _ = state.text }) { state.set(nil) })
    }

    @Test func controllerUpdateWithNoSidecarDoesNotInvalidateOverlay() {
        let controller = makeOfflineTestController()
        defer { controller.stop() }
        for second in stride(from: 0.0, through: 5.0, by: 0.5) {
            let changed = didTriggerObservation(observing: { _ = controller.offlineSubtitleOverlay.text }) {
                controller.updateOfflineSubtitleOverlay(at: second)
            }
            #expect(!changed)
        }
    }
}

// MARK: - 2 & 7. PlaybackDiagnostics Equality Guards & Visibility (#607-2, #381 player-5)

@MainActor
struct PlaybackDiagnosticsObservationTests {
    @Test func hdrEligibilityAndScreenSettersIgnoreIdenticalValues() {
        let diagnostics = PlaybackDiagnostics()

        #expect(didTriggerObservation(observing: { _ = diagnostics.runtimeEligibleForHDR }) {
            diagnostics.applyHDRDisplayEligibility(true)
        })
        #expect(!didTriggerObservation(observing: { _ = diagnostics.runtimeEligibleForHDR }) {
            diagnostics.applyHDRDisplayEligibility(true)
        })
        #expect(didTriggerObservation(observing: { _ = diagnostics.runtimeEligibleForHDR }) {
            diagnostics.applyHDRDisplayEligibility(false)
        })
        #expect(!didTriggerObservation(observing: { _ = diagnostics.runtimeEligibleForHDR }) {
            diagnostics.applyHDRDisplayEligibility(false)
        })

        // Initial nil normalized values stay silent.
        #expect(!didTriggerObservation(observing: {
            _ = diagnostics.displayPotentialEDR
            _ = diagnostics.displayCurrentEDR
        }) {
            diagnostics.applyHDRDisplayScreen(potentialEDR: .nan, currentEDR: 0.5)
        })

        // Real screen values invalidate once, then stay silent on repeat.
        #expect(didTriggerObservation(observing: {
            _ = diagnostics.displayPotentialEDR
            _ = diagnostics.displayCurrentEDR
        }) {
            diagnostics.applyHDRDisplayScreen(potentialEDR: 2.0, currentEDR: 1.5)
        })
        #expect(!didTriggerObservation(observing: {
            _ = diagnostics.displayPotentialEDR
            _ = diagnostics.displayCurrentEDR
        }) {
            diagnostics.applyHDRDisplayScreen(potentialEDR: 2.0, currentEDR: 1.5)
        })

        // Changing either screen field invalidates.
        #expect(didTriggerObservation(observing: {
            _ = diagnostics.displayPotentialEDR
            _ = diagnostics.displayCurrentEDR
        }) {
            diagnostics.applyHDRDisplayScreen(potentialEDR: 2.0, currentEDR: 1.0)
        })
    }

    @Test func dynamicSampleSettersSkipNoOpObservableMutations() {
        let diagnostics = PlaybackDiagnostics()

        func readAllDynamic() {
            _ = diagnostics.likelyToKeepUp
            _ = diagnostics.deliveredWidth
            _ = diagnostics.deliveredHeight
            _ = diagnostics.bufferedAheadSeconds
            _ = diagnostics.indicatedBitrateKbps
            _ = diagnostics.indicatedAverageBitrateKbps
            _ = diagnostics.averageVideoBitrateKbps
            _ = diagnostics.transferredBytes
            _ = diagnostics.observedBitrateKbps
            _ = diagnostics.observedBitrateState
            _ = diagnostics.droppedFrames
            _ = diagnostics.stalls
        }

        // First player sample changes fields -> invalidates.
        #expect(didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicPlayerSample(likelyToKeepUp: true,
                                                 deliveredWidth: 1920,
                                                 deliveredHeight: 1080,
                                                 bufferedAheadSeconds: 18.5)
        })
        // Identical player sample -> zero invalidations.
        #expect(!didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicPlayerSample(likelyToKeepUp: true,
                                                 deliveredWidth: 1920,
                                                 deliveredHeight: 1080,
                                                 bufferedAheadSeconds: 18.5)
        })

        // First access-log sample changes fields -> invalidates.
        #expect(didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicAccessLogSample(indicatedBitrateKbps: 12_000,
                                                    indicatedAverageBitrateKbps: 10_000,
                                                    averageVideoBitrateKbps: 9_500,
                                                    transferredBytes: 1_000_000,
                                                    observedBitrateKbps: 45_000,
                                                    progressAdvanced: true,
                                                    sampleUptime: 100,
                                                    droppedFrames: 0,
                                                    stalls: 0)
        })
        // Identical access-log sample inside grace window -> zero invalidations.
        #expect(!didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicAccessLogSample(indicatedBitrateKbps: 12_000,
                                                    indicatedAverageBitrateKbps: 10_000,
                                                    averageVideoBitrateKbps: 9_500,
                                                    transferredBytes: 1_000_000,
                                                    observedBitrateKbps: 45_000,
                                                    progressAdvanced: false,
                                                    sampleUptime: 101,
                                                    droppedFrames: 0,
                                                    stalls: 0)
        })
        // Transition to idle after grace window -> invalidates once, then stays quiet.
        #expect(didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicAccessLogSample(indicatedBitrateKbps: 12_000,
                                                    indicatedAverageBitrateKbps: 10_000,
                                                    averageVideoBitrateKbps: 9_500,
                                                    transferredBytes: 1_000_000,
                                                    observedBitrateKbps: 45_000,
                                                    progressAdvanced: false,
                                                    sampleUptime: 110,
                                                    droppedFrames: 0,
                                                    stalls: 0)
        })
        #expect(diagnostics.observedBitrateState == .idle)
        #expect(!didTriggerObservation(observing: readAllDynamic) {
            diagnostics.applyDynamicAccessLogSample(indicatedBitrateKbps: 12_000,
                                                    indicatedAverageBitrateKbps: 10_000,
                                                    averageVideoBitrateKbps: 9_500,
                                                    transferredBytes: 1_000_000,
                                                    observedBitrateKbps: 45_000,
                                                    progressAdvanced: false,
                                                    sampleUptime: 111,
                                                    droppedFrames: 0,
                                                    stalls: 0)
        })
    }

    @Test func statsPanelVisibilityTracksReferenceCountAndGatesTickSampling() {
        let controller = makeOfflineTestController()
        defer { controller.stop() }

        #expect(!controller.diagnostics.isStatsPanelVisible)
        if !AppDiagnostics.isEnabled {
            #expect(!controller.shouldSampleDiagnosticsOnTick)
        }

        controller.diagnostics.setStatsPanelVisible(true)
        #expect(controller.diagnostics.isStatsPanelVisible)
        #expect(controller.shouldSampleDiagnosticsOnTick)

        // Nested mount + unmount keeps panel visible until the last view disappears.
        controller.diagnostics.setStatsPanelVisible(true)
        controller.diagnostics.setStatsPanelVisible(false)
        #expect(controller.diagnostics.isStatsPanelVisible)

        controller.diagnostics.setStatsPanelVisible(false)
        #expect(!controller.diagnostics.isStatsPanelVisible)

        // Extra false calls clamp safely at 0.
        controller.diagnostics.setStatsPanelVisible(false)
        #expect(!controller.diagnostics.isStatsPanelVisible)
    }

    #if os(macOS)
    @Test func macPlayerLayerHostViewIgnoresIdenticalDiagnosticsReassignment() async {
        let hostView = PlayerLayerHostView()
        let diagnostics = PlaybackDiagnostics()
        diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)

        hostView.displayDiagnostics = diagnostics
        await Task.yield()

        let changed = didTriggerObservation(observing: {
            _ = diagnostics.runtimeEligibleForHDR
            _ = diagnostics.displayPotentialEDR
            _ = diagnostics.displayCurrentEDR
        }) {
            hostView.displayDiagnostics = diagnostics
        }
        await Task.yield()
        #expect(!changed)
    }
    #endif
}

// MARK: - 3. Multi-Range bufferedAheadSeconds (#607-3)

struct BufferedAheadSecondsTests {
    private func range(_ start: Double, duration: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                    duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    @Test func singleRangeReturnsRemainingDuration() {
        let ahead = PlaybackDiagnostics.bufferedAheadSeconds(
            at: 10.0,
            loadedTimeRanges: [range(0, duration: 30)]
        )
        #expect(abs(ahead - 20.0) < 0.001)
    }

    @Test func discontinuousRangesAfterForwardSeekUseRangeContainingNow() {
        let ranges = [range(0, duration: 10), range(120, duration: 30)]
        let ahead = PlaybackDiagnostics.bufferedAheadSeconds(at: 125.0, loadedTimeRanges: ranges)
        #expect(abs(ahead - 25.0) < 0.001)
    }

    @Test func discontinuousRangesAfterBackwardSeekUseEarlierRangeContainingNow() {
        let ranges = [range(0, duration: 20), range(120, duration: 30)]
        let ahead = PlaybackDiagnostics.bufferedAheadSeconds(at: 5.0, loadedTimeRanges: ranges)
        #expect(abs(ahead - 15.0) < 0.001)
    }

    @Test func nowOutsideAllRangesReturnsZero() {
        let ranges = [range(0, duration: 10), range(120, duration: 30)]
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: 50.0, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: 200.0, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: 5.0, loadedTimeRanges: []) == 0.0)
    }

    @Test func invalidNaNInfiniteAndNegativeNowReturnZero() {
        let ranges = [range(0, duration: 30)]
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: .nan, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: .infinity, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: -.infinity, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: -0.5, loadedTimeRanges: ranges) == 0.0)
        #expect(PlaybackDiagnostics.bufferedAheadSeconds(at: -10.0, loadedTimeRanges: ranges) == 0.0)
    }

    @Test func overlappingRangesAndSmallSegmentSlackReturnBestAhead() {
        let overlapping = [range(0, duration: 20), range(15, duration: 30)]
        #expect(abs(PlaybackDiagnostics.bufferedAheadSeconds(at: 18.0, loadedTimeRanges: overlapping) - 27.0) < 0.001)

        // Segment-boundary slack within 1s before range start still counts.
        let slackRange = [range(120, duration: 30)]
        #expect(abs(PlaybackDiagnostics.bufferedAheadSeconds(at: 119.5, loadedTimeRanges: slackRange) - 30.5) < 0.001)
    }
}

// MARK: - 4. PlaybackScrubStore & CinemaScreenPlacementTracker (#381 player-8/9)

@MainActor
struct PlaybackScrubStoreAndCinemaPlacementTests {
    @Test func scrubStoreSuppressesNoOpMutationsAndIsolatesCoarseFlags() {
        let store = PlaybackScrubStore(durationMs: 0, livePositionMs: 0)

        // Identical clock sync triggers zero invalidations.
        #expect(!didTriggerObservation(observing: {
            _ = store.state
            _ = store.hasDuration
            _ = store.isDragging
        }) {
            store.syncFromClock(durationMs: 0, livePositionMs: 0, holdCommittedTarget: false)
        })

        // Duration 0 -> 60_000 updates state and hasDuration, not isDragging.
        let stateChanged = Mutex(false)
        let hasDurationChanged = Mutex(false)
        let isDraggingChanged = Mutex(false)
        withObservationTracking { _ = store.state } onChange: { stateChanged.withLock { $0 = true } }
        withObservationTracking { _ = store.hasDuration } onChange: { hasDurationChanged.withLock { $0 = true } }
        withObservationTracking { _ = store.isDragging } onChange: { isDraggingChanged.withLock { $0 = true } }
        store.syncFromClock(durationMs: 60_000, livePositionMs: 0, holdCommittedTarget: false)
        #expect(stateChanged.withLock { $0 })
        #expect(hasDurationChanged.withLock { $0 })
        #expect(!isDraggingChanged.withLock { $0 })
        #expect(store.hasDuration)

        // Ordinary 2Hz playhead tick updates `state` ONLY; `hasDuration` and `isDragging` stay quiet.
        let playheadChangedState = didTriggerObservation(observing: { _ = store.state }) {
            store.syncFromClock(durationMs: 60_000, livePositionMs: 5_000, holdCommittedTarget: false)
        }
        #expect(playheadChangedState)
        let playheadChangedFlags = didTriggerObservation(observing: {
            _ = store.hasDuration
            _ = store.isDragging
        }) {
            store.syncFromClock(durationMs: 65_000, livePositionMs: 5_500, holdCommittedTarget: false)
        }
        #expect(!playheadChangedFlags)

        // Re-syncing the exact same clock state is a complete no-op.
        #expect(!didTriggerObservation(observing: { _ = store.state }) {
            store.syncFromClock(durationMs: 65_000, livePositionMs: 5_500, holdCommittedTarget: false)
        })
    }

    @Test func scrubStoreMatchesPlaybackScrubStateDragAndSeekHoldSemantics() {
        let store = PlaybackScrubStore(durationMs: 100_000, livePositionMs: 10_000)

        let dragStarted = didTriggerObservation(observing: { _ = store.isDragging }) {
            store.beginDrag(livePositionMs: 10_000)
        }
        #expect(dragStarted)
        #expect(store.isDragging)

        store.updateDrag(fraction: 0.5)
        #expect(store.displayedPositionMs == 50_000)

        // Clock ticks during drag do not clobber the draft position.
        store.syncFromClock(durationMs: 100_000, livePositionMs: 11_000, holdCommittedTarget: false)
        #expect(store.displayedPositionMs == 50_000)

        let committed = store.commit()
        #expect(committed == 50_000)
        #expect(!store.isDragging)
        #expect(store.displayedPositionMs == 50_000)

        // Hold pins committed target even if live clock briefly reports near target.
        store.syncFromClock(durationMs: 100_000, livePositionMs: 49_500, holdCommittedTarget: true)
        #expect(store.displayedPositionMs == 50_000)
        #expect(store.committedTargetMs == 50_000)

        // Once hold releases and live clock is within tolerance, committedTarget clears.
        store.syncFromClock(durationMs: 100_000, livePositionMs: 50_500, holdCommittedTarget: false)
        #expect(store.committedTargetMs == nil)
        #expect(store.displayedPositionMs == 50_500)
    }

    @Test func cinemaPlacementTrackerSkipsRedundantWritesOnceCalibrated() {
        final class FakeEntity {}
        let entityA = FakeEntity()
        let entityB = FakeEntity()
        let idA = ObjectIdentifier(entityA)
        let idB = ObjectIdentifier(entityB)
        let baseInput = CinemaScreenPlacementInput(
            aspectRatio: 16.0 / 9.0,
            screenWidthMeters: 8.44,
            screenDistanceMeters: 7.75,
            verticalOffsetMeters: 0.55,
            pitchRadians: 0
        )

        var tracker = CinemaScreenPlacementTracker()

        // First call applies pose and attempts scale measurement.
        #expect(tracker.nextAction(entityID: idA, input: baseInput) == .applyPoseAndMeasure)
        // Not laid out yet (width == 0): stays uncalibrated.
        #expect(tracker.recordMeasuredIntrinsicWidth(0, screenWidthMeters: baseInput.screenWidthMeters) == nil)

        // Next tick retries scale only without rewriting position/orientation.
        #expect(tracker.nextAction(entityID: idA, input: baseInput) == .measureScaleOnly)
        let scale = tracker.recordMeasuredIntrinsicWidth(1.4, screenWidthMeters: baseInput.screenWidthMeters)
        #expect(scale != nil)
        #expect(abs((scale ?? 0) - (8.44 / 1.4)) < 0.001)

        // All subsequent ticks with unchanged entity + geometry are pure no-ops.
        for _ in 0..<10 {
            #expect(tracker.nextAction(entityID: idA, input: baseInput) == .noOp)
        }

        // Geometry adjustment triggers one re-placement and re-calibration, then goes quiet again.
        let tiltedInput = CinemaScreenPlacementInput(
            aspectRatio: 16.0 / 9.0,
            screenWidthMeters: 8.44,
            screenDistanceMeters: 7.75,
            verticalOffsetMeters: 2.05,
            pitchRadians: 0.21
        )
        #expect(tracker.nextAction(entityID: idA, input: tiltedInput) == .applyPoseAndMeasure)
        #expect(tracker.recordMeasuredIntrinsicWidth(1.4, screenWidthMeters: tiltedInput.screenWidthMeters) != nil)
        #expect(tracker.nextAction(entityID: idA, input: tiltedInput) == .noOp)

        // New entity identity triggers fresh placement.
        #expect(tracker.nextAction(entityID: idB, input: tiltedInput) == .applyPoseAndMeasure)

        // Reset invalidates cache.
        tracker.reset()
        #expect(tracker.nextAction(entityID: idA, input: baseInput) == .applyPoseAndMeasure)
    }
}

// MARK: - 5. Observation-Driven Attachment Driver (#381 player-7)

@Observable
@MainActor
private final class MockAttachmentCoordinator {
    var hasActiveSession = false
    var playbackSessionGeneration: UInt64 = 0
    var attachmentReadinessRevision: UInt64 = 0
}

@MainActor
struct PlaybackSessionAttachmentDriverTests {
    @Test func zeroIdleWakeupsWhenInactiveAndImmediateWakeupOnStateAndItemChanges() async throws {
        let coordinator = MockAttachmentCoordinator()
        let player = AVPlayer()
        let item1 = AVPlayerItem(url: URL(fileURLWithPath: "/fixture-1.invalid"))
        let item2 = AVPlayerItem(url: URL(fileURLWithPath: "/fixture-2.invalid"))
        player.replaceCurrentItem(with: item1)

        var iterations = 0
        var attachedItems: [ObjectIdentifier] = []
        let events = TestEvents()

        let driverTask = Task { @MainActor in
            await PlaybackSessionAttachmentDriver.run(
                player: player,
                readState: {
                    .init(hasActiveSession: coordinator.hasActiveSession,
                          sessionGeneration: coordinator.playbackSessionGeneration,
                          readinessRevision: coordinator.attachmentReadinessRevision)
                },
                attach: { item in
                    attachedItems.append(ObjectIdentifier(item))
                    events.signal()
                    return true
                },
                isOwner: { true },
                retryInterval: .milliseconds(20),
                maxBoundedRetries: 3,
                onIteration: {
                    iterations += 1
                    events.signal()
                }
            )
        }
        defer { driverTask.cancel() }

        // Wait for the initial pass, then confirm zero idle wakeups over 150ms.
        try #require(await events.wait { iterations == 1 })
        try await Task.sleep(for: .milliseconds(150))
        #expect(iterations == 1, "Inactive SharePlay must produce zero idle wakeups")
        #expect(attachedItems.isEmpty)

        // Activating SharePlay immediately wakes and attaches item1.
        coordinator.hasActiveSession = true
        coordinator.playbackSessionGeneration = 1
        try #require(await events.wait { attachedItems.count == 1 })
        #expect(attachedItems == [ObjectIdentifier(item1)])
        let countAfterAttach = iterations
        try await Task.sleep(for: .milliseconds(100))
        #expect(iterations == countAfterAttach, "Stably attached session must not poll")

        // Replacing AVPlayer.currentItem immediately wakes via KVO and attaches item2.
        player.replaceCurrentItem(with: item2)
        try #require(await events.wait { attachedItems.count == 2 })
        #expect(attachedItems.last == ObjectIdentifier(item2))

        // Advancing session generation immediately wakes and re-attaches item2.
        coordinator.playbackSessionGeneration = 2
        try #require(await events.wait { attachedItems.count == 3 })
        #expect(attachedItems.last == ObjectIdentifier(item2))

        driverTask.cancel()
        await driverTask.value
    }

    @Test func boundedRetryStopsAfterLimitAndStillWakesOnReadinessChange() async throws {
        let coordinator = MockAttachmentCoordinator()
        coordinator.hasActiveSession = true
        coordinator.playbackSessionGeneration = 1

        let player = AVPlayer()
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/fixture-retry.invalid"))
        player.replaceCurrentItem(with: item)

        var attachAttempts = 0
        var allowAttach = false
        let events = TestEvents()

        let driverTask = Task { @MainActor in
            await PlaybackSessionAttachmentDriver.run(
                player: player,
                readState: {
                    .init(hasActiveSession: coordinator.hasActiveSession,
                          sessionGeneration: coordinator.playbackSessionGeneration,
                          readinessRevision: coordinator.attachmentReadinessRevision)
                },
                attach: { _ in
                    attachAttempts += 1
                    events.signal()
                    return allowAttach
                },
                isOwner: { true },
                retryInterval: .milliseconds(15),
                maxBoundedRetries: 2
            )
        }
        defer { driverTask.cancel() }

        // 1 initial attempt + 2 bounded retries = 3 attempts total, then sleeps.
        try #require(await events.wait { attachAttempts == 3 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(attachAttempts == 3, "Bounded retry must stop polling once budget is exhausted")

        // Readiness change wakes immediately and completes attachment.
        allowAttach = true
        coordinator.attachmentReadinessRevision &+= 1
        try #require(await events.wait { attachAttempts == 4 })

        driverTask.cancel()
        await driverTask.value
    }
}

// MARK: - 6. TrickPlay Zero Re-Encode, Detached Crop, Single-Flight & Single-Decode (#381 player-11)

struct TrickPlayZeroReencodeAndSingleFlightTests {
    @Test func jellyfinTileCropProducesDetachedSmallBackingBitmap() throws {
        let sheetData = try makeTwoColorSheetPNG(width: 640, height: 180)
        let sheet = try #require(DecodedImage(data: sheetData))
        let tile = JellyfinTrickPlayTile(uri: "sheet0.jpg",
                                         startMs: 0,
                                         durationMs: 20_000,
                                         tileDurationMs: 10_000,
                                         tileWidth: 320,
                                         tileHeight: 180,
                                         columns: 2,
                                         rows: 1)
        let frame = try #require(JellyfinTrickPlayPlaylist(tiles: [tile]).frame(nearMs: 12_000))

        let cropped = try #require(JellyfinTrickPlayTileRenderer.crop(sheet: sheet, frame: frame))

        #expect(cropped.pixelWidth == 320)
        #expect(cropped.pixelHeight == 180)
        // Detached copy must have its own tightly sized row stride rather than retaining the full
        // 640px-wide sheet backing buffer's bytesPerRow.
        #expect(cropped.cgImage.bytesPerRow < sheet.cgImage.bytesPerRow)
        let (r, g, b) = try centerRGB(cropped.cgImage)
        #expect(Int(b) > max(Int(r), Int(g)) * 3)
    }

    @Test func jellyfinTileProviderCoalescesConcurrentLoadsAndReturnsDecodedImageWithoutJPEGReencode() async throws {
        let sheetData = try makeTwoColorSheetPNG(width: 64, height: 32)
        let playlist = JellyfinTrickPlayPlaylist(tiles: [
            JellyfinTrickPlayTile(uri: "sheet-0.jpg",
                                  startMs: 0,
                                  durationMs: 20_000,
                                  tileDurationMs: 10_000,
                                  tileWidth: 32,
                                  tileHeight: 32,
                                  columns: 2,
                                  rows: 1)
        ])
        let loadCount = TestCounter()
        let gate = TestGate()
        let provider = JellyfinTileSheetTrickPlayThumbnailProvider(
            playlistLoader: { playlist },
            tileDataLoader: { _ in
                await loadCount.increment()
                await gate.wait()
                return sheetData
            }
        )

        let callers = (0..<8).map { index in
            Task {
                await provider.decodedThumbnail(nearMs: index.isMultiple(of: 2) ? 0 : 12_000)
            }
        }

        while await loadCount.value == 0 { await Task.yield() }
        for _ in 0..<30 { await Task.yield() }
        await gate.open()

        var results: [DecodedTrickPlayThumbnail] = []
        for caller in callers {
            if let value = await caller.value {
                results.append(value)
            }
        }

        #expect(await loadCount.value == 1, "Concurrent scrubs on one tile sheet must share one load")
        #expect(results.count == 8)
        for (index, item) in results.enumerated() {
            #expect(item.image.pixelWidth == 32)
            #expect(item.image.pixelHeight == 32)
            let (r, g, b) = try centerRGB(item.image.cgImage)
            if index.isMultiple(of: 2) {
                #expect(r == 255 && g == 0 && b == 0, "Zero JPEG re-encode preserves exact lossless pixels")
            } else {
                #expect(r == 0 && g == 0 && b == 255, "Zero JPEG re-encode preserves exact lossless pixels")
            }
        }
    }

    @Test func sparseChapterAndHierarchicalDecodedPathsDecodeEachImageExactlyOnce() async throws {
        let pngData = try makeTwoColorSheetPNG(width: 16, height: 16)
        let decodeCount = Mutex(0)
        let countingDecoder: @Sendable (Data) async -> DecodedImage? = { data in
            decodeCount.withLock { $0 += 1 }
            return await DecodedImage.decodeEagerlyOffMain(data: data)
        }
        let rawChapterProvider = SparseChapterTrickPlayThumbnailProvider<String>(
            frames: [.init(timeMs: 5_000, cacheKey: 0, payload: "ch0")],
            dataLoader: { _ in pngData },
            imageDecoder: countingDecoder
        )
        let chapterProvider = try #require(rawChapterProvider)
        let hierarchy = HierarchicalTrickPlayThumbnailProvider([chapterProvider])

        // First call decodes once and returns the DecodedImage directly (no double decode).
        let first = try #require(await hierarchy.loadDecodedThumbnail(nearMs: 6_000))
        #expect(first.timeMs == 5_000)
        #expect(first.image.pixelWidth == 16)
        #expect(decodeCount.withLock { $0 } == 1)

        // Second call serves the cached DecodedImage with zero extra decodes.
        let second = try #require(await hierarchy.loadDecodedThumbnail(nearMs: 6_000))
        #expect(second.timeMs == 5_000)
        #expect(decodeCount.withLock { $0 } == 1)
    }

    @Test func sparseChapterDecodedPathRejectsMalformedDataWithoutCaching() async throws {
        let loadCount = Mutex(0)
        let rawChapterProvider = SparseChapterTrickPlayThumbnailProvider<String>(
            frames: [.init(timeMs: 0, cacheKey: 0, payload: "bad")],
            dataLoader: { _ in
                loadCount.withLock { $0 += 1 }
                return Data("not-an-image".utf8)
            }
        )
        let chapterProvider = try #require(rawChapterProvider)

        #expect(await chapterProvider.decodedThumbnail(nearMs: 0) == nil)
        #expect(await chapterProvider.decodedThumbnail(nearMs: 0) == nil)
        #expect(loadCount.withLock { $0 } == 2)
    }
}

// MARK: - 7. PlaybackController HDR Probe Single-Flight & Backoff (#381 player-5)

@MainActor
struct PlaybackControllerHDRProbeGuardTests {
    @Test func hdrProbeSingleFlightPreventsOverlappingConcurrentProbes() async throws {
        let controller = makeOfflineTestController()
        defer { controller.stop() }
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/fixture-hdr.invalid"))
        controller.player.replaceCurrentItem(with: item)

        let started = TestLockedBox(0)
        let gate = TestGate()
        let events = TestEvents()
        controller.hdrProbeRunner = { _, eligible in
            started.withValue { $0 += 1 }
            events.signal()
            await gate.wait()
            return PlaybackHDRProbeResult(
                containsHDRVideo: true,
                transferFunction: "PQ",
                eligibleForHDRPlayback: eligible,
                sawVideoFormatDescriptions: true,
                videoCodecFourCC: "hvc1"
            )
        }

        // Fire multiple ticks while the first probe is still suspended.
        controller.runHDRProbeIfNeeded()
        controller.runHDRProbeIfNeeded()
        controller.runHDRProbeIfNeeded(force: true)

        try #require(await events.wait { started.value == 1 })
        #expect(controller.hdrProbeInFlight)
        #expect(started.value == 1)

        await gate.open()
        try #require(await eventually(timeout: .seconds(10), interval: .milliseconds(5)) {
            controller.hdrProbeConclusive && !controller.hdrProbeInFlight
        })
        #expect(controller.diagnostics.runtimeContainsHDR == true)
        #expect(controller.diagnostics.runtimeTransferFunction == "PQ")

        // Once conclusive, repeated ticks launch zero probes and do not churn display eligibility.
        let eligibilityMutated = didTriggerObservation(observing: {
            _ = controller.diagnostics.runtimeEligibleForHDR
        }) {
            controller.runHDRProbeIfNeeded()
            controller.runHDRProbeIfNeeded()
        }
        #expect(!eligibilityMutated)
        #expect(started.value == 1)
    }

    @Test func inconclusiveHDRProbeAppliesGentleBackoffAndRespectsForce() async throws {
        let controller = makeOfflineTestController()
        defer { controller.stop() }
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/fixture-hdr-backoff.invalid"))
        controller.player.replaceCurrentItem(with: item)

        var now: TimeInterval = 100
        var probeCount = 0
        controller.hdrProbeClock = { now }
        controller.hdrProbeRunner = { _, eligible in
            probeCount += 1
            return PlaybackHDRProbeResult(
                containsHDRVideo: false,
                transferFunction: nil,
                eligibleForHDRPlayback: eligible,
                sawVideoFormatDescriptions: false,
                videoCodecFourCC: nil
            )
        }

        // Attempt 1 at t=100 -> inconclusive, backoff = 1s (next allowed at t=101).
        controller.runHDRProbeIfNeeded()
        try #require(await eventually(timeout: .seconds(10), interval: .milliseconds(5)) {
            probeCount == 1 && !controller.hdrProbeInFlight
        })
        #expect(controller.hdrProbeInconclusiveAttempts == 1)
        #expect(controller.hdrProbeNextAllowedUptime == 101)

        // Tick at t=100.5 is suppressed by backoff.
        now = 100.5
        controller.runHDRProbeIfNeeded()
        #expect(!controller.hdrProbeInFlight)
        #expect(probeCount == 1)

        // Tick at t=101 runs Attempt 2 -> backoff = 2s (next allowed at t=103).
        now = 101.0
        controller.runHDRProbeIfNeeded()
        try #require(await eventually(timeout: .seconds(10), interval: .milliseconds(5)) {
            probeCount == 2 && !controller.hdrProbeInFlight
        })
        #expect(controller.hdrProbeInconclusiveAttempts == 2)
        #expect(controller.hdrProbeNextAllowedUptime == 103)

        // Tick at t=102 is suppressed, but force: true (e.g. readyToPlay) runs immediately.
        now = 102.0
        controller.runHDRProbeIfNeeded()
        #expect(probeCount == 2)

        controller.runHDRProbeIfNeeded(force: true)
        try #require(await eventually(timeout: .seconds(10), interval: .milliseconds(5)) {
            probeCount == 3 && !controller.hdrProbeInFlight
        })
        #expect(controller.hdrProbeInconclusiveAttempts == 3)
        #expect(controller.hdrProbeNextAllowedUptime == 106)

        // Verify backoff cap at 30s.
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 1) == 1)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 2) == 2)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 3) == 4)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 4) == 8)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 5) == 16)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 6) == 30)
        #expect(PlaybackController.hdrProbeBackoffSeconds(inconclusiveAttempts: 20) == 30)
    }
}
