import Foundation
import Testing
@testable import PMSKit

/// Compare the model's small integer bounds with shipping cap, space and
/// lifecycle policies. S1 needs a running session and manager and lives in
/// `SeasonPlannerIntegrationTests.interruptedRecoveryKeepsStorageFailure`.
@Suite("Downloads formal model: storage")
struct DownloadsFormalModelStorageTests {
    private typealias P = DownloadStorageAdmissionPolicy
    private typealias R = DownloadLifecycleReducer

    /// `RequiredAdditional` in the spec. An unknown size is 0 there and nil here.
    private static func modelRequiredAdditional(expected: Int, checkpoint: Int, held: Int,
                                                peak: Int, sideFuture: Int, headroom: Int) -> Int {
        guard expected > 0 else { return peak + sideFuture + headroom }
        let onDisk = (checkpoint > expected ? 0 : checkpoint) + held
        return max(0, expected - onDisk) + peak + sideFuture + headroom
    }

    @Test("RequiredAdditional equals requiredAdditionalFreeBytes on the model's bounds")
    func requiredAdditionalMatchesThePolicy() {
        for expected in 0...3 { for checkpoint in 0...4 { for held in 0...1 {
            for peak in 0...2 { for side in 0...1 { for headroom in 0...1 {
                let swift = P.requiredAdditionalFreeBytes(
                    expectedBytes: expected == 0 ? nil : expected,
                    durableCheckpointBytes: checkpoint, heldBodyBytes: held,
                    largestPendingAppendBytes: peak, futureSideAssetBytes: side,
                    headroomBytes: Int64(headroom))
                let model = Self.modelRequiredAdditional(
                    expected: expected, checkpoint: checkpoint, held: held, peak: peak,
                    sideFuture: side, headroom: headroom)
                #expect(swift == Int64(model),
                        "expected \(expected) checkpoint \(checkpoint) held \(held) peak \(peak)")
            } } }
        } } }
    }

    /// One row as the model sees it.
    private struct ModelRow {
        var retained: Int
        var side: Int
        var estimate: Int   // 0 is unknown
        var active: Bool

        /// `ContributionWith(r, TRUE)` in the spec.
        var contribution: Int {
            retained + side + (active && estimate > 0 ? max(0, estimate - retained) : 0)
        }

        func capRow(_ id: String) -> DownloadStorageAdmissionPolicy.CapRow {
            .init(id: id, retainedBytes: retained, sideAssetBytes: side,
                  estimatedTotalBytes: active && estimate > 0 ? estimate : nil,
                  reservesRemaining: active)
        }
    }

    @Test("Contribution, Projection and CapRejects equal the cap policy on the model's bounds")
    func capOperatorsMatchThePolicy() {
        var shapes: [ModelRow] = []
        for retained in 0...2 { for side in 0...1 { for estimate in [0, 2] { for active in [false, true] {
            shapes.append(ModelRow(retained: retained, side: side, estimate: estimate, active: active))
        } } } }
        for own in shapes { for other in shapes {
            #expect(own.capRow("own").contribution == own.contribution)
            let rows = [own.capRow("own"), other.capRow("other")]
            #expect(P.capUsage(rows) == own.contribution + other.contribution)
            // Projection(r): a retry of "own" by its estimate replaces its own row (B24).
            let adding: Int? = own.estimate > 0 ? own.estimate : nil
            let projected = P.capProjection(rows: rows, addingBytes: adding, replacingRowID: "own")
            let model = own.estimate == 0
                ? own.contribution + other.contribution
                : other.contribution + own.estimate + own.side
            #expect(projected == model)
            for limit in 0...4 {
                let refused = P.capRejection(rows: rows, addingBytes: adding,
                                             replacingRowID: "own", limitBytes: limit) != nil
                #expect(refused == (limit > 0 && own.estimate > 0 && model > limit))
            }
        } }
    }

    /// B26 and B31 as the model uses them: an ENOSPC completion is storage-full on the
    /// forward-only lane, and the failure the app submits for it is durable and is not a
    /// relaunch candidate.
    @Test("A storage-full failure is classified and durable")
    func storageFullIsClassifiedAndDurable() {
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCannotWriteToFile, hasResumeData: true,
            supportsPersistedResumeData: false, isOutOfSpace: true) == .failStorageFull)
        for lifecycle in [DownloadLifecycle.admitted, .transferring, .paused] {
            let failed = R.reduce(DownloadLifecycleState(lifecycle: lifecycle),
                                  .transferFailed(.storage),
                                  facts: DownloadRowFacts(route: .staticRange)).state
            #expect(failed?.lifecycle == .failed)
            #expect(failed?.history.lastFailure == .storage)
        }
        let parked = DownloadLifecycleState(
            lifecycle: .failed, history: DownloadAttemptHistory(lastFailure: .storage))
        let relaunch = R.reduce(parked, .relaunchObserved,
                                facts: DownloadRowFacts(route: .staticRange, checkpoint: .durablePartial(bytes: 1)))
        #expect(relaunch.state == parked)
        #expect(relaunch.effects.isEmpty)
    }
}
