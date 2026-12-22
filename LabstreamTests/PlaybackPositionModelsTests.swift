import Testing
#if os(tvOS)
import SwiftUI
#endif
@testable import Labstream

struct PlaybackPositionModelsTests {
    #if os(tvOS)
    @MainActor @Test func remoteScrubAcceleratesOnlyWithinOneContinuousDirection() {
        var steps = TVScrubSteps()
        for index in 0...30 {
            let stride = steps.next(.right, continuing: index != 0, at: Double(index) / 10)
            let expected = switch index {
            case ..<5: 10_000
            case ..<12: 30_000
            case ..<30: 60_000
            default: 120_000
            }
            #expect(stride == expected)
        }
        // A tap back after a long hold is a small correction.
        #expect(steps.next(.left, continuing: true, at: 3.1) == 10_000)
        for index in 32...36 {
            _ = steps.next(.left, continuing: true, at: Double(index) / 10)
        }
        #expect(steps.next(.left, continuing: false, at: 3.7) == 10_000)
        for index in 38...42 {
            _ = steps.next(.left, continuing: true, at: Double(index) / 10)
        }
        #expect(steps.next(.left, continuing: true, at: 5.0) == 10_000)
    }
    #endif

    @Test func transientZeroDoesNotReplaceMeaningfulPendingEvidence() {
        let pending = PlaybackPositionSample(positionMs: 60_000,
                                             capturedAt: 10,
                                             cause: .load)

        #expect(PlaybackPositionResolver.isTransientNearZero(
            0,
            seekHold: PlaybackSeekHold(),
            pending: pending,
            lastTrustworthy: nil,
            savedOffsetMs: nil))
    }

    @Test func explicitSeekToZeroOverridesOlderNonzeroEvidence() {
        var hold = PlaybackSeekHold()
        hold.begin(targetMs: 0, now: 20)
        let trusted = PlaybackPositionSample(positionMs: 60_000,
                                             capturedAt: 10,
                                             cause: .periodicLive)

        #expect(!PlaybackPositionResolver.isTransientNearZero(
            0,
            seekHold: hold,
            pending: nil,
            lastTrustworthy: trusted,
            savedOffsetMs: 60_000))
        #expect(PlaybackPositionResolver.terminalPosition(
            live: nil,
            liveIsTrustworthy: false,
            seekHold: hold,
            lastTrustworthy: trusted,
            savedOffsetMs: 60_000) == 0)
    }

    @Test func seekHoldIsGenerationFencedAndRearmedFromLatestTarget() {
        var hold = PlaybackSeekHold()
        hold.begin(targetMs: 10_000, now: 1)
        let firstGeneration = hold.generation
        hold.begin(targetMs: 20_000, now: 10)

        let staleClear = hold.clear(ifGeneration: firstGeneration)
        #expect(!staleClear)
        #expect(hold.target?.positionMs == 20_000)
        #expect(!hold.exceeded(maxSeconds: 12, now: 21.9))
        #expect(hold.exceeded(maxSeconds: 12, now: 22))
        let activeGeneration = hold.generation
        let activeClear = hold.clear(ifGeneration: activeGeneration)
        #expect(activeClear)
        #expect(!hold.isActive)
    }

    @Test func nilTargetBeginHoldsWithoutSynthesizingNearZeroTarget() {
        var hold = PlaybackSeekHold()
        hold.begin(targetMs: nil, now: 5)

        // The hold is active (so it can time out / be explicitly ended) but carries no target,
        // so it grants no near-zero permit and cannot defeat transient-zero suppression.
        #expect(hold.isActive)
        #expect(hold.target == nil)

        let pending = PlaybackPositionSample(positionMs: 60_000,
                                             capturedAt: 1,
                                             cause: .load)
        #expect(PlaybackPositionResolver.isTransientNearZero(
            0,
            seekHold: hold,
            pending: pending,
            lastTrustworthy: nil,
            savedOffsetMs: nil))

        // It still times out on the max-hold ceiling and can be cleared by generation.
        #expect(!hold.exceeded(maxSeconds: 12, now: 16.9))
        #expect(hold.exceeded(maxSeconds: 12, now: 17))
        let cleared = hold.clear(ifGeneration: hold.generation)
        #expect(cleared)
        #expect(!hold.isActive)

        // A nil-target begin that follows a real target inherits that target (unchanged behavior).
        var rearmed = PlaybackSeekHold()
        rearmed.begin(targetMs: 30_000, now: 1)
        rearmed.begin(targetMs: nil, now: 2)
        #expect(rearmed.target?.positionMs == 30_000)
    }

    @Test func fallbackUsesFreshTypedEvidenceWithoutNearZeroRegression() {
        let oldPending = PlaybackPositionSample(positionMs: 55_000,
                                                capturedAt: 5,
                                                cause: .load)
        let transientNewer = PlaybackPositionSample(positionMs: 0,
                                                    capturedAt: 10,
                                                    cause: .currentItemChangedLive)
        let explicitNewer = PlaybackPositionSample(positionMs: 0,
                                                   capturedAt: 10,
                                                   cause: .userSeekTarget,
                                                   permitsNearZero: true)

        #expect(PlaybackPositionResolver.bestKnownFallback(
            pending: transientNewer,
            lastTrustworthy: oldPending)?.positionMs == 55_000)
        #expect(PlaybackPositionResolver.bestKnownFallback(
            pending: explicitNewer,
            lastTrustworthy: oldPending)?.positionMs == 0)
    }

    @Test func terminalPositionDoesNotRegressToDetachedLiveZero() {
        let live = PlaybackPositionSample(positionMs: 0,
                                          capturedAt: 20,
                                          cause: .currentResumeLive)
        let trusted = PlaybackPositionSample(positionMs: 45_000,
                                             capturedAt: 10,
                                             cause: .periodicLive)

        #expect(PlaybackPositionResolver.terminalPosition(
            live: live,
            liveIsTrustworthy: false,
            seekHold: PlaybackSeekHold(),
            lastTrustworthy: trusted,
            savedOffsetMs: 30_000) == 45_000)
    }
}
