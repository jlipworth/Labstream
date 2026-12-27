import Foundation
import Testing
@testable import PMSKit

/// #478: what happens to the Plex job a prep row already named.
@Suite("Plex prep job at Retry and hand-off")
struct PlexPrepJobPolicyTests {
    private typealias P = PlexPrepJobPolicy

    private func retry(_ job: P.Job, missing: Bool = false, dispatchedAt: Double? = 1_000,
                       now: Double = 100_000) -> P.Retry {
        P.retry(job: job, outputProvenMissing: missing, createDispatchedAt: dispatchedAt, now: now)
    }

    private func part(_ folder: String) throws -> Part {
        let json = #"{"id":2,"key":"/library/parts/2/file.mp4","file":"/media/Plex Versions/\#(folder)/a.mp4"}"#
        return try JSONDecoder().decode(Part.self, from: Data(json.utf8))
    }

    @Test func queueStatesAreClassified() {
        func job(_ state: String?, ok: Int? = nil, failed: Int? = nil) -> P.Job {
            .init(itemID: 7, state: state, successfulCount: ok, failedCount: failed)
        }
        #expect(job("processing") == .unfinished(itemID: 7))
        #expect(job("pending") == .unfinished(itemID: 7))
        #expect(job(nil) == .unfinished(itemID: 7), "an unknown state is never treated as over")
        #expect(job("Failed") == .failed)
        #expect(job("error") == .failed)
        #expect(job("complete", ok: 0, failed: 1) == .failed)
        #expect(job("complete", ok: 1, failed: 0) == .finished(itemID: 7))
    }

    @Test func retryPicksUpAJobThatCanStillFinish() {
        #expect(retry(.unfinished(itemID: 7)) == .reattach)
        #expect(retry(.unavailable) == .reattach)
    }

    @Test func retryReplacesAFailedOrLostJob() {
        #expect(retry(.failed) == .replace)
        #expect(retry(.absent) == .replace)
        #expect(retry(.absent, dispatchedAt: nil) == .replace)
    }

    /// The create's answer was lost: the job may show up for three minutes after it was sent.
    @Test func retryWaitsForACreateThatMayStillAppear() {
        let grace = PlexOptimizePrepPolicy.createVisibilityGraceSeconds
        #expect(retry(.absent, dispatchedAt: 1_000, now: 1_000 + grace - 1) == .reattach)
        #expect(retry(.absent, dispatchedAt: 1_000, now: 1_000 + grace) == .replace)
    }

    @Test func retryUsesAFinishedJobUnlessItsPartIsMissing() {
        #expect(retry(.finished(itemID: 7)) == .reattach, "the part may not be listed yet")
        #expect(retry(.finished(itemID: 7), missing: true) == .replace)
    }

    @Test func replacementOwesACancelOnlyForWhatMayRemain() {
        func owes(_ job: P.Job, dispatched: Bool = true) -> Bool {
            P.replacementOwesCancel(job: job, createWasDispatched: dispatched)
        }
        #expect(owes(.failed))
        #expect(owes(.absent))
        #expect(!owes(.absent, dispatched: false))
        #expect(!owes(.finished(itemID: 7)))
    }

    @Test func handoffCancelsOnlyItsOwnUnusedJob() throws {
        let own = try part("Custom 7"), other = try part("Custom 6"), unnumbered = try part("Optimized for TV")
        func handoff(_ job: P.Job, _ part: Part, dispatched: Bool = true) -> P.Handoff {
            P.handoff(job: job, createWasDispatched: dispatched, adopted: part)
        }
        #expect(handoff(.unfinished(itemID: 7), other) == .cancel)
        #expect(handoff(.unfinished(itemID: 7), own) == .nothingOwed)
        #expect(handoff(.unfinished(itemID: 7), unnumbered) == .cancelAfterRowIsGone)
        #expect(handoff(.unfinished(itemID: nil), other) == .cancelAfterRowIsGone)
        #expect(handoff(.unavailable, other) == .cancelAfterRowIsGone)
        #expect(handoff(.finished(itemID: 7), other) == .nothingOwed)
        #expect(handoff(.failed, other) == .nothingOwed)
        #expect(handoff(.absent, other) == .cancel, "the create may still land")
        #expect(handoff(.absent, other, dispatched: false) == .nothingOwed)
        #expect(handoff(.unavailable, other, dispatched: false) == .nothingOwed)
        #expect(handoff(.unfinished(itemID: 7), other, dispatched: false) == .cancel, "seen in the queue")
    }

    @Test func renderFolderNamesItsJob() throws {
        #expect(OptimizedVersionMatch.renderJobID(of: try part("Custom 17")) == 17)
        #expect(OptimizedVersionMatch.renderJobID(of: try part("Optimized for TV")) == nil)
        #expect(OptimizedVersionMatch.isOwnJobPart(try part("Custom 17"), jobID: 17))
        #expect(!OptimizedVersionMatch.isOwnJobPart(try part("Custom 17"), jobID: 7))
    }
}
