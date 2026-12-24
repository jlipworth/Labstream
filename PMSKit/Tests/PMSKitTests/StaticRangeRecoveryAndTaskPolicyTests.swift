import Foundation
import Testing
@testable import PMSKit

// MARK: - StaticRangeRecoveryTrackerTests

@Suite("Static range recovery tracker")
struct StaticRangeRecoveryTrackerTests {

    @Test("Pending resume keys are gated by manual queue-resume state while queue is paused")
    func pendingResumeKeysRespectQueuePause() {
        var tracker = StaticRangeRecoveryTracker()
        tracker.addPendingResume("a")
        tracker.addPendingResume("b")

        #expect(tracker.resumablePendingKeys(isQueuePaused: false) == ["a", "b"])
        #expect(tracker.resumablePendingKeys(isQueuePaused: true).isEmpty)

        tracker.markManualQueueResume("b")
        #expect(tracker.resumablePendingKeys(isQueuePaused: true) == ["b"])

        tracker.removePendingResume("b")
        #expect(tracker.resumablePendingKeys(isQueuePaused: false) == ["a"])
        #expect(tracker.resumablePendingKeys(isQueuePaused: true).isEmpty)
    }

    @Test("Finalizing and manual queue-resume terminal cleanup is explicit")
    func terminalCleanup() {
        var tracker = StaticRangeRecoveryTracker()
        tracker.markFinalizing("a")
        tracker.markFinalizing("b")
        tracker.markManualQueueResume("b")
        tracker.markManualQueueResume("c")

        tracker.subtractFinalizing(["a", "z"])
        tracker.subtractManualQueueResumes(["c", "z"])

        #expect(!tracker.isFinalizing("a"))
        #expect(tracker.isFinalizing("b"))
        #expect(tracker.wasManuallyResumedWhileQueuePaused("b"))
        #expect(!tracker.wasManuallyResumedWhileQueuePaused("c"))
    }

    @Test("Restart counter preservation is one-shot")
    func restartCounterPreservationIsOneShot() {
        var tracker = StaticRangeRecoveryTracker()
        tracker.preserveRestartCountersForNextStart("row")

        let first = tracker.consumeRestartCounterPreservation("row")
        let second = tracker.consumeRestartCounterPreservation("row")
        let other = tracker.consumeRestartCounterPreservation("other")

        #expect(first)
        #expect(!second)
        #expect(!other)
    }

    @Test("Delete-time removeAll clears every recovery set for the key and only that key")
    func removeAllClearsEveryRecoverySet() {
        var tracker = StaticRangeRecoveryTracker()
        for key in ["doomed", "survivor"] {
            tracker.addPendingResume(key)
            tracker.markManualQueueResume(key)
            tracker.markFinalizing(key)
            tracker.preserveRestartCountersForNextStart(key)
        }

        tracker.removeAll(forKey: "doomed")

        let doomedPreserved = tracker.consumeRestartCounterPreservation("doomed")
        let survivorPreserved = tracker.consumeRestartCounterPreservation("survivor")

        #expect(!tracker.hasPendingResume("doomed"))
        #expect(!tracker.wasManuallyResumedWhileQueuePaused("doomed"))
        #expect(!tracker.isFinalizing("doomed"))
        #expect(!doomedPreserved)

        #expect(tracker.hasPendingResume("survivor"))
        #expect(tracker.wasManuallyResumedWhileQueuePaused("survivor"))
        #expect(tracker.isFinalizing("survivor"))
        #expect(survivorPreserved)
    }
}

// MARK: - StaticRangeRefreshCleanupPolicyTests

@Suite("Static range refresh cleanup policy")
struct StaticRangeRefreshCleanupPolicyTests {
    private let url = URL(fileURLWithPath: "/tmp/labstream-static-range-refresh-cleanup.mp4")

    private func record(_ key: String, status: DownloadStatus) -> DownloadRecord {
        let metadata = OfflineMetadata(ratingKey: key,
                                       title: "Title",
                                       type: "movie",
                                       backendKind: .plex,
                                       downloadLane: .original,
                                       resumeMode: .staticByteRange)
        return DownloadRecord(ratingKey: key,
                              title: "Title",
                              localURL: url,
                              bytes: 0,
                              progress: 0,
                              status: status,
                              metadata: metadata)
    }

    @Test("Finalizing cleanup treats all terminal file outcomes as terminal")
    func finalizingTerminalKeys() {
        let records = [record("complete", status: .complete),
                       record("unverified", status: .unverified),
                       record("failed", status: .failed),
                       record("downloading", status: .downloading)]
        #expect(StaticRangeRefreshCleanupPolicy.finalizingTerminalKeys(records: records)
                == ["complete", "unverified", "failed"])
    }

    @Test("Manual queue-resume markers survive retry handoff failed rows")
    func manualQueueResumeTerminalKeysRespectRetryHandoff() {
        let records = [record("failed-handoff", status: .failed),
                       record("failed-final", status: .failed),
                       record("complete", status: .complete),
                       record("paused", status: .paused)]
        let keys = StaticRangeRefreshCleanupPolicy.manualQueueResumeTerminalKeys(
            records: records,
            retryHandoffKeys: ["failed-handoff"],
            retryingKeys: ["failed-handoff"]
        )
        #expect(keys == ["failed-final", "complete"])
    }

    @Test("Live range overlays stay only for active downloading keys")
    func liveRangeProgressKeepPredicate() {
        #expect(StaticRangeRefreshCleanupPolicy.shouldKeepLiveRangeProgress(key: "active",
                                                                           activeDownloadingKeys: ["active"]))
        #expect(!StaticRangeRefreshCleanupPolicy.shouldKeepLiveRangeProgress(key: "stale",
                                                                            activeDownloadingKeys: ["active"]))
    }
}

// MARK: - StaticRangeRetryBudgetTests

@Suite("Static range retry budget")
struct StaticRangeRetryBudgetTests {

    private func key(_ downloadID: String, attemptID: String = "attempt-a") -> StaticRangeRetryKey {
        StaticRangeRetryKey(downloadID: downloadID, attemptID: attemptID)
    }

    @Test("Offset mismatch retries exhaust after the configured budget")
    func offsetMismatchBudget() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 3, maxOffsetMismatchRetries: 2)

        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0) == StaticRangeRetryAttempt(attempt: 1, isExhausted: false))
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0) == StaticRangeRetryAttempt(attempt: 2, isExhausted: false))
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0) == StaticRangeRetryAttempt(attempt: 3, isExhausted: true))
        // Exhausted attempts do not keep increasing persisted state forever; the next retry remains
        // the first over-budget attempt until the caller resets.
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0) == StaticRangeRetryAttempt(attempt: 3, isExhausted: true))
    }

    @Test("Validator changes count restarts until reset")
    func validatorChangeBudget() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1, maxOffsetMismatchRetries: 3)

        #expect(budget.recordValidatorChange(key: key("row")) == StaticRangeRetryAttempt(attempt: 1, isExhausted: false))
        #expect(budget.recordValidatorChange(key: key("row")) == StaticRangeRetryAttempt(attempt: 2, isExhausted: true))

        budget.reset(key: key("row"))
        #expect(budget.recordValidatorChange(key: key("row")) == StaticRangeRetryAttempt(attempt: 1, isExhausted: false))
    }

    @Test("Budgets are isolated per download")
    func budgetsArePerDownload() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1, maxOffsetMismatchRetries: 1)

        #expect(!budget.recordOffsetMismatch(key: key("a"), segmentOffset: 0).isExhausted)
        #expect(!budget.recordOffsetMismatch(key: key("b"), segmentOffset: 0).isExhausted)
        #expect(budget.recordOffsetMismatch(key: key("a"), segmentOffset: 0).isExhausted)
        #expect(!budget.recordValidatorChange(key: key("a")).isExhausted)
        #expect(!budget.recordValidatorChange(key: key("b")).isExhausted)
    }

    @Test("Only an automatic request rebuild inherits charges, and only new bytes clear offset retries")
    func requestRebuildPreservesBudgets() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1, maxOffsetMismatchRetries: 1)
        let first = key("row")
        let second = key("row", attemptID: "second")
        let third = key("row", attemptID: "third")
        _ = budget.recordValidatorChange(key: first)
        _ = budget.recordOffsetMismatch(key: first, segmentOffset: 0)
        budget.transferForRequestRebuild(from: first, to: key("another-row"))
        budget.transferForRequestRebuild(from: first, to: first)
        budget.transferForRequestRebuild(from: first, to: second)
        budget.transferForRequestRebuild(from: second, to: third)

        #expect(budget.recordOffsetMismatch(key: third, segmentOffset: 0).isExhausted)
        budget.resetOffsetMismatch(key: third)
        #expect(!budget.recordOffsetMismatch(key: third, segmentOffset: 0).isExhausted)
        #expect(budget.recordValidatorChange(key: third).isExhausted)
        #expect(!budget.recordValidatorChange(key: first).isExhausted)
        budget.reset(key: third)
        #expect(!budget.recordValidatorChange(key: third).isExhausted)
    }

    @Test("Resetting one budget does not erase the other row")
    func resetIsScoped() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1, maxOffsetMismatchRetries: 1)
        _ = budget.recordOffsetMismatch(key: key("a"), segmentOffset: 0)
        _ = budget.recordOffsetMismatch(key: key("b"), segmentOffset: 0)

        budget.reset(key: key("a"))

        #expect(!budget.recordOffsetMismatch(key: key("a"), segmentOffset: 0).isExhausted)
        #expect(budget.recordOffsetMismatch(key: key("b"), segmentOffset: 0).isExhausted)
    }

    @Test("Parallel segment offsets do not consume each other's mismatch budget")
    func offsetMismatchBudgetIsPerSegment() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1,
                                            maxOffsetMismatchRetries: 1)

        #expect(!budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0).isExhausted)
        #expect(!budget.recordOffsetMismatch(key: key("row"), segmentOffset: 512).isExhausted)
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0).isExhausted)
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 512).isExhausted)

        budget.resetOffsetMismatch(key: key("row"), segmentOffset: 0)
        #expect(!budget.recordOffsetMismatch(key: key("row"), segmentOffset: 0).isExhausted)
        #expect(budget.recordOffsetMismatch(key: key("row"), segmentOffset: 512).isExhausted)
    }
    @Test("Replacement attempts for one download have isolated budgets")
    func budgetsArePerAttempt() {
        var budget = StaticRangeRetryBudget(maxValidatorChangeRestarts: 1,
                                            maxOffsetMismatchRetries: 1)
        let attemptA = key("row", attemptID: "attempt-a")
        let attemptB = key("row", attemptID: "attempt-b")

        #expect(!budget.recordValidatorChange(key: attemptA).isExhausted)
        #expect(budget.recordValidatorChange(key: attemptA).isExhausted)
        #expect(!budget.recordValidatorChange(key: attemptB).isExhausted)

        #expect(!budget.recordOffsetMismatch(key: attemptA, segmentOffset: 512).isExhausted)
        #expect(budget.recordOffsetMismatch(key: attemptA, segmentOffset: 512).isExhausted)
        #expect(!budget.recordOffsetMismatch(key: attemptB, segmentOffset: 512).isExhausted)

        budget.reset(key: attemptA)
        #expect(!budget.recordValidatorChange(key: attemptA).isExhausted)
        #expect(budget.recordValidatorChange(key: attemptB).isExhausted)
    }

}

// MARK: - StaticRangeTaskSelectionPolicyTests

@Suite("Static range task selection policy")
struct StaticRangeTaskSelectionPolicyTests {
    @Test("Duplicate decision keeps the furthest durable offset task")
    func furthestOffsetWins() {
        let candidate = StaticRangeTaskSnapshot(
            taskIdentifier: 3,
            downloadID: "plex:movie",
            baseOffset: 128,
            bodyBytesWritten: 0
        )
        let existing = [
            StaticRangeTaskSnapshot(taskIdentifier: 1, downloadID: "plex:movie", baseOffset: 64, bodyBytesWritten: 20),
            StaticRangeTaskSnapshot(taskIdentifier: 2, downloadID: "other", baseOffset: 1_000, bodyBytesWritten: 0),
        ]

        #expect(StaticRangeTaskSelectionPolicy.duplicateDecision(
            candidate: candidate,
            existingTasks: existing
        ) == StaticRangeDuplicateTaskDecision(
            existingTaskIdentifier: 1,
            existingBaseOffset: 64,
            shouldReplaceExisting: true
        ))
    }

    @Test("Duplicate decision keeps the task with more body bytes when offsets tie")
    func bodyBytesBreakTies() {
        let candidate = StaticRangeTaskSnapshot(
            taskIdentifier: 4,
            downloadID: "jellyfin:item",
            baseOffset: 64,
            bodyBytesWritten: 10
        )
        let existing = [
            StaticRangeTaskSnapshot(taskIdentifier: 5, downloadID: "jellyfin:item", baseOffset: 64, bodyBytesWritten: 40),
        ]

        #expect(StaticRangeTaskSelectionPolicy.duplicateDecision(
            candidate: candidate,
            existingTasks: existing
        ) == StaticRangeDuplicateTaskDecision(
            existingTaskIdentifier: 5,
            existingBaseOffset: 64,
            shouldReplaceExisting: false
        ))
    }

    @Test("Newer task lookup ignores other rows and the current task")
    func newerTaskLookup() {
        let current = StaticRangeTaskSnapshot(
            taskIdentifier: 10,
            downloadID: "emby:item",
            baseOffset: 100,
            bodyBytesWritten: 50
        )
        let newer = StaticRangeTaskSnapshot(
            taskIdentifier: 11,
            downloadID: "emby:item",
            baseOffset: 200,
            bodyBytesWritten: 0
        )
        let other = StaticRangeTaskSnapshot(
            taskIdentifier: 12,
            downloadID: "other",
            baseOffset: 10_000,
            bodyBytesWritten: 0
        )

        #expect(StaticRangeTaskSelectionPolicy.newerTaskIdentifier(
            than: current,
            in: [current, newer, other]
        ) == 11)
    }

    @Test("Equal progress is not newer")
    func equalProgressIsNotNewer() {
        let current = StaticRangeTaskSnapshot(
            taskIdentifier: 20,
            downloadID: "row",
            baseOffset: 100,
            bodyBytesWritten: 10
        )
        let equal = StaticRangeTaskSnapshot(
            taskIdentifier: 21,
            downloadID: "row",
            baseOffset: 100,
            bodyBytesWritten: 10
        )
        #expect(!StaticRangeTaskSelectionPolicy.isNewer(equal, than: current))
    }
}
