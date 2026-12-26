import Foundation
import Testing
@testable import Labstream

#if DEBUG || PERFORMANCE_AUDIT
@Suite("Performance instrumentation")
struct PerformanceInstrumentationTests {
    @Test("Browse measurement phases have stable closed names")
    func browsePhaseNames() {
        #expect(PerformanceInstrumentation.Phase.runtimeComposition.rawValue
                == "runtime.composition")
        #expect(PerformanceInstrumentation.Phase.runtimeDownloadManager.rawValue
                == "runtime.download_manager")
        #expect(PerformanceInstrumentation.Phase.runtimeDownloadStore.rawValue
                == "runtime.download_store")
        #expect(PerformanceInstrumentation.Phase.runtimeDownloadTransportConstruct.rawValue
                == "runtime.download_transport_construct")
        #expect(PerformanceInstrumentation.Phase.runtimeDownloadTransportSubmission.rawValue
                == "runtime.download_transport_submission")
        #expect(PerformanceInstrumentation.Phase.homeFirstContent.rawValue == "home.first_content")
        #expect(PerformanceInstrumentation.Phase.searchLoad.rawValue == "search.load")
        #expect(PerformanceInstrumentation.Phase.libraryGridFirstContent.rawValue
                == "library_grid.first_content")
        #expect(PerformanceInstrumentation.Phase.libraryGridComplete.rawValue
                == "library_grid.complete")
        #expect(ArtworkDeliveryProvenance.allCases.map(\.rawValue) == [
            "network_decode", "disk_cache", "compressed_cache_decode", "decoded_cache", "inflight_join", "local_file",
        ])
    }

    @Test("A seek is finished only when playback moves on near the target")
    func seekLanding() {
        var seek = PlaybackLandingDetector(seekFromMs: 60_000, toMs: 90_000)
        let readings: [(clockMs: Int?, isPlaying: Bool)] = [
            (61_000, true), // Still at the old position.
            (90_000, false), // Jumped, not playing yet.
            (90_000, true),
            (90_020, true), // Too little to call it moving.
            (nil, true), // A gap starts the check again.
            (90_100, true),
            (90_150, true),
        ]
        let finished = readings.map { seek.observe(clockMs: $0.clockMs, isPlaying: $0.isPlaying) }
        #expect(finished == [false, false, false, false, false, false, true])
    }

    @Test("A short seek does not count playback at the old position")
    func shortSeekLanding() {
        var seek = PlaybackLandingDetector(seekFromMs: 60_000, toMs: 50_000)
        let finished = [60_000, 60_100, 60_200].map { seek.observe(clockMs: $0, isPlaying: true) }
        #expect(finished == [false, false, false])
    }

    struct ClaimOnceGateCase: Sendable, CustomTestStringConvertible {
        let name: String
        let makeClaim: @Sendable () -> @Sendable () -> Bool

        var testDescription: String { name }
    }

    @Test("Claim-once gates can be claimed exactly once across concurrent callers", arguments: [
        // A span end gate can be claimed exactly once across concurrent callers.
        ClaimOnceGateCase(name: "span-end") {
            let gate = PerformanceSpanEndGate()
            return { gate.claim() }
        },
        // Cold first-poster measurement target can be claimed exactly once.
        ClaimOnceGateCase(name: "artwork-target") {
            let gate = ArtworkMeasurementTargetGate()
            return { gate.claim() }
        },
    ])
    func claimOnceGateIsConcurrentExactlyOnce(_ gateCase: ClaimOnceGateCase) {
        let claim = gateCase.makeClaim()
        let successfulClaims = TestLockedBox(0)

        DispatchQueue.concurrentPerform(iterations: 128) { _ in
            guard claim() else { return }
            successfulClaims.withValue { $0 += 1 }
        }

        #expect(successfulClaims.value == 1)
        #expect(!claim())
    }

    @Test("Span result and fields are evaluated only by the winning end")
    func spanEndPayloadsAreLazy() {
        let evaluations = TestLockedBox(0)
        let span = PerformanceInstrumentation.begin(.homeFirstContent, backend: "Plex")

        for _ in 0..<2 {
            span.end(result: {
                evaluations.withValue { $0 += 1 }
                return "success"
            }(), fields: {
                evaluations.withValue { $0 += 1 }
                return ["rail_count": 1, "item_count": 1] as [String: Any]
            }())
        }

        #expect(evaluations.value == 2)
    }

    @Test("Browse measurement policy treats empty publication and cancellation semantically")
    func browseMeasurementPolicy() {
        let counts = BrowsePerformanceMeasurementPolicy.aggregateCounts([2, 0, 3])
        #expect(counts.containerCount == 3)
        #expect(counts.itemCount == 5)
        #expect(BrowsePerformanceMeasurementPolicy.aggregateCounts([]).itemCount == 0)
        #expect(BrowsePerformanceMeasurementPolicy.firstContentResult(itemCount: 1) == "success")
        #expect(BrowsePerformanceMeasurementPolicy.firstContentResult(itemCount: 0) == "partial")
        #expect(BrowsePerformanceMeasurementPolicy.caughtErrorResult(
            isCurrentIdentity: true, taskIsCancelled: false, errorIsCancellation: true) == "cancelled")
        #expect(BrowsePerformanceMeasurementPolicy.caughtErrorResult(
            isCurrentIdentity: true, taskIsCancelled: true, errorIsCancellation: false) == "cancelled")
        #expect(BrowsePerformanceMeasurementPolicy.caughtErrorResult(
            isCurrentIdentity: true, taskIsCancelled: false, errorIsCancellation: false) == "failure")
        #expect(BrowsePerformanceMeasurementPolicy.caughtErrorResult(
            isCurrentIdentity: false, taskIsCancelled: false, errorIsCancellation: false) == "superseded")
    }

    @Test("Session restore evidence distinguishes usable, retained-unavailable, and absent lanes")
    func sessionRestoreOutcomes() {
        let usable = SessionRestorePerformanceOutcome.resolve(
            reportedRestored: true, hasUsableSession: true)
        #expect(usable == .usable)
        #expect(usable.result == "success")
        #expect(usable.restoredField == 1)

        let retained = SessionRestorePerformanceOutcome.resolve(
            reportedRestored: true, hasUsableSession: false)
        #expect(retained == .credentialRetainedButUnavailable)
        #expect(retained.result == "partial")
        #expect(retained.restoredField == 0)

        let unavailable = SessionRestorePerformanceOutcome.resolve(
            reportedRestored: false, hasUsableSession: false)
        #expect(unavailable == .unavailable)
        #expect(unavailable.result == "failure")
        #expect(unavailable.restoredField == 0)

        // Runtime readiness is authoritative even if a helper reports a conservative false.
        #expect(SessionRestorePerformanceOutcome.resolve(
            reportedRestored: false, hasUsableSession: true) == .usable)
    }
}
#endif
