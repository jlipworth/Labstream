import Foundation
import Testing
@testable import PMSKit

/// The cleanup model's server-job rules against `CleanupIntentEligibilityPolicy`.
/// `DownloadStoreAttemptStagingTests` and `DownloadStorePersistenceTests` exercise
/// the app's deletion, persistence and recovery paths using real rows and files.
@Suite("Downloads formal-model cleanup")
struct DownloadsFormalModelCleanupTests {
    private typealias Policy = CleanupIntentEligibilityPolicy

    // MARK: - The model's runner guard

    /// `MayRun` in the model: nothing runs against a row that is retiring or unknown.
    @Test("Model MayRun: a retiring or unknown row never runs cleanup")
    func retiringOrUnknownRowWaits() {
        for provenance in [DurableDownloadCleanupIntent.Provenance.rowDeletion, .terminalRelease] {
            #expect(Policy.decision(provenance: provenance, rowState: .retiring) == .wait)
            #expect(Policy.decision(provenance: provenance, rowState: .unknown) == .wait)
        }
    }

    /// `MayRun`: once the row is durably gone, a deletion or a terminal release runs. Delete
    /// reuses an earlier terminal-release entry, so both must run against an absent row.
    @Test("Model MayRun: a durably absent row runs its cleanup")
    func absentRowRuns() {
        #expect(Policy.decision(provenance: .rowDeletion, rowState: .committedAbsent) == .run)
        #expect(Policy.decision(provenance: .terminalRelease, rowState: .committedAbsent) == .run)
    }

    /// `MayRun`: a deletion entry waits while its row is still there (the journal can commit
    /// before the row's reservation does), and a terminal release runs only against a terminal
    /// row that does not protect the job (B44, `cleanup/Faithful-B44-off.cfg`).
    @Test("Model MayRun: a present row runs only an unprotected terminal release")
    func presentRowRunsOnlyUnprotectedTerminalRelease() {
        for isTerminal in [true, false] {
            for protects in [true, false] {
                let row = Policy.RowState.present(isTerminal: isTerminal, protectsResource: protects)
                #expect(Policy.decision(provenance: .rowDeletion, rowState: row) == .wait)
                #expect(Policy.decision(provenance: .terminalRelease, rowState: row)
                        == (isTerminal && !protects ? .run : .wait))
            }
        }
    }

    /// The model's `Protects`: a failed Emby Convert row keeps its job for Retry, and an entry
    /// written before provenance existed is still classified as a terminal release for it, so
    /// the runner's check is what keeps the job alive.
    @Test("Model Protects: a failed Convert row keeps its job, and a legacy entry still targets it")
    func failedConvertRowProtectsItsJob() {
        #expect(DownloadRetryPreparationPolicy.shouldKeepEmbyConvertAuthorityForRetry(
            status: .failed, resumeMode: .serverPrepThenStatic, isEmbyRecord: true,
            hasEmbyConvertJobID: true, hasEmbyConvertRecoveryIdentity: false))
        #expect(Policy.legacyProvenance(
            for: .present(isTerminal: true, protectsResource: true)) == .terminalRelease)
    }
}
