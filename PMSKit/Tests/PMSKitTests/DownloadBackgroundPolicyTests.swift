import Foundation
import Testing
@testable import PMSKit

// MARK: - BackgroundDownloadCompletionHandlerStoreTests

@Suite("Background download completion handler store")
struct BackgroundDownloadCompletionHandlerStoreTests {
    @Test("Same-identifier batch drains in supply order")
    func sameIdentifierBatchDrainsInSupplyOrder() {
        var store = BackgroundDownloadCompletionHandlerStore()
        var calls: [Int] = []

        let first = store.append(identifier: "session") { calls.append(1) }
        let second = store.append(identifier: "session") { calls.append(2) }
        let third = store.append(identifier: "session") { calls.append(3) }
        let batch = BackgroundDownloadCompletionReleaseBatch(
            identifier: "session",
            tokens: [first, second, third]
        )

        let handlers = store.drain(batch: batch)
        #expect(handlers.count == 3)
        for handler in handlers { handler() }

        #expect(calls == [1, 2, 3])
        #expect(!store.hasHandlers(for: "session"))
        #expect(store.totalCount == 0)
    }

    @Test("A token is transferred by exactly one drain")
    func tokenIsTransferredExactlyOnce() {
        var store = BackgroundDownloadCompletionHandlerStore()
        var callCount = 0
        let token = store.append(identifier: "session") { callCount += 1 }
        let batch = BackgroundDownloadCompletionReleaseBatch(
            identifier: "session",
            tokens: [token]
        )

        for handler in store.drain(batch: batch) { handler() }
        for handler in store.drain(batch: batch) { handler() }

        #expect(callCount == 1)
        #expect(store.count(for: "session") == 0)
    }

    @Test("Draining one identifier does not consume sibling handlers")
    func identifiersAreIsolated() {
        var store = BackgroundDownloadCompletionHandlerStore()
        var calls: [String] = []
        let tokenA = store.append(identifier: "session-a") { calls.append("a") }
        _ = store.append(identifier: "session-b") { calls.append("b") }

        let batchA = BackgroundDownloadCompletionReleaseBatch(
            identifier: "session-a",
            tokens: [tokenA]
        )
        for handler in store.drain(batch: batchA) { handler() }

        #expect(calls == ["a"])
        #expect(store.count(for: "session-a") == 0)
        #expect(store.count(for: "session-b") == 1)
        #expect(store.totalCount == 1)
    }

    @Test("Delayed old-cycle release cannot sweep a new same-identifier handler")
    func delayedReleaseDoesNotSweepNewCycle() {
        var store = BackgroundDownloadCompletionHandlerStore()
        var calls: [Int] = []
        let oldToken = store.append(identifier: "session") { calls.append(1) }
        let oldBatch = BackgroundDownloadCompletionReleaseBatch(
            identifier: "session",
            tokens: [oldToken]
        )

        // Models a new app-delegate callback arriving while the old batch awaits persistence.
        let newToken = store.append(identifier: "session") { calls.append(2) }
        for handler in store.drain(batch: oldBatch) { handler() }

        #expect(calls == [1])
        #expect(store.pendingTokens(for: "session") == [newToken])

        let newBatch = BackgroundDownloadCompletionReleaseBatch(
            identifier: "session",
            tokens: [newToken]
        )
        for handler in store.drain(batch: newBatch) { handler() }
        #expect(calls == [1, 2])
        #expect(store.totalCount == 0)
    }
}

// MARK: - BackgroundDownloadPauseCancellationPolicyTests

@Suite("Background download pause/cancellation policy")
struct BackgroundDownloadPauseCancellationPolicyTests {

    @Test("Delayed pause callbacks apply only to active rows without replacement tasks")
    func pauseStillApplies() {
        #expect(BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: .queued,
            hasReplacementTask: false
        ))
        #expect(BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: .downloading,
            hasReplacementTask: false
        ))
        #expect(!BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: .downloading,
            hasReplacementTask: true
        ))
        #expect(!BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: .paused,
            hasReplacementTask: false
        ))
        #expect(!BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: .failed,
            hasReplacementTask: false
        ))
        #expect(!BackgroundDownloadPauseCancellationPolicy.pauseStillApplies(
            status: nil,
            hasReplacementTask: false
        ))
    }

    @Test("Range start failures are suppressed for halted rows or cancellation")
    func suppressRangeStartFailures() {
        #expect(BackgroundDownloadPauseCancellationPolicy.shouldSuppressRangeStartFailure(
            isHalted: true,
            isCancellation: false
        ))
        #expect(BackgroundDownloadPauseCancellationPolicy.shouldSuppressRangeStartFailure(
            isHalted: false,
            isCancellation: true
        ))
        #expect(BackgroundDownloadPauseCancellationPolicy.shouldSuppressRangeStartFailure(
            isHalted: true,
            isCancellation: true
        ))
        #expect(!BackgroundDownloadPauseCancellationPolicy.shouldSuppressRangeStartFailure(
            isHalted: false,
            isCancellation: false
        ))
    }
}

// MARK: - BackgroundDownloadProgressPolicyTests

@Suite("Background download progress policy")
struct BackgroundDownloadProgressPolicyTests {

    @Test("Expected bytes are recovered from persisted bytes and progress")
    func derivesExpectedBytes() {
        let record = DownloadRecord(
            ratingKey: "movie",
            title: "Movie",
            localURL: URL(fileURLWithPath: "/tmp/movie.mp4"),
            bytes: 25,
            progress: 0.25
        )

        #expect(BackgroundDownloadProgressPolicy.derivedExpectedBytes(record) == 100)
        #expect(BackgroundDownloadProgressPolicy.derivedExpectedBytes(downloadedBytes: 101, progress: 1.5) == 101)
        #expect(BackgroundDownloadProgressPolicy.derivedExpectedBytes(downloadedBytes: 0, progress: 0.5) == nil)
        #expect(BackgroundDownloadProgressPolicy.derivedExpectedBytes(downloadedBytes: 10, progress: 0.00001) == nil)
    }

    @Test("Range diagnostics record first observations and then throttle by time or bytes")
    func rangeDiagnosticThrottle() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let last = BackgroundRangeProgressDiagnosticSnapshot(time: t0, bytes: 1_000)

        #expect(BackgroundDownloadProgressPolicy.shouldRecordRangeProgress(
            last: last,
            now: t0,
            totalBytes: 1_000,
            byteInterval: 64,
            isFirstCallback: true
        ))
        #expect(BackgroundDownloadProgressPolicy.shouldRecordRangeProgress(
            last: nil,
            now: t0,
            totalBytes: 1_000,
            byteInterval: 64,
            isFirstCallback: false
        ))
        #expect(!BackgroundDownloadProgressPolicy.shouldRecordRangeProgress(
            last: last,
            now: t0.addingTimeInterval(9.9),
            totalBytes: 1_063,
            byteInterval: 64,
            isFirstCallback: false
        ))
        #expect(BackgroundDownloadProgressPolicy.shouldRecordRangeProgress(
            last: last,
            now: t0.addingTimeInterval(10),
            totalBytes: 1_000,
            byteInterval: 64,
            isFirstCallback: false
        ))
        #expect(BackgroundDownloadProgressPolicy.shouldRecordRangeProgress(
            last: last,
            now: t0,
            totalBytes: 1_064,
            byteInterval: 64,
            isFirstCallback: false
        ))
    }

    @Test("UI progress publication throttles normal progress but always emits completion")
    func progressNotificationThrottle() {
        let t0 = Date(timeIntervalSince1970: 2_000)

        #expect(BackgroundDownloadProgressPolicy.shouldNotifyProgressChange(
            lastNotification: nil,
            now: t0,
            progress: 0.1,
            interval: 0.5
        ))
        #expect(!BackgroundDownloadProgressPolicy.shouldNotifyProgressChange(
            lastNotification: t0,
            now: t0.addingTimeInterval(0.49),
            progress: 0.9,
            interval: 0.5
        ))
        #expect(BackgroundDownloadProgressPolicy.shouldNotifyProgressChange(
            lastNotification: t0,
            now: t0.addingTimeInterval(0.5),
            progress: 0.9,
            interval: 0.5
        ))
        #expect(BackgroundDownloadProgressPolicy.shouldNotifyProgressChange(
            lastNotification: t0,
            now: t0.addingTimeInterval(0.01),
            progress: 1.0,
            interval: 0.5
        ))
    }
}

// MARK: - BackgroundDownloadTaskIdentityTests

@Suite("Background download task identity")
struct BackgroundDownloadTaskIdentityTests {

    @Test("Current task description resolves a known row key")
    func taskDescriptionResolves() {
        let resolved = BackgroundDownloadTaskIdentity.ratingKey(
            taskDescription: "plex:movie",
            knownKeys: ["plex:movie", "jellyfin:jellyfin-movie"]
        )

        #expect(resolved == "plex:movie")
    }

    @Test("Missing task description never infers ownership")
    func missingDescriptionDoesNotInferKey() {
        let withoutDescription = BackgroundDownloadTaskIdentity.ratingKey(
            taskDescription: nil,
            knownKeys: ["movie-123"]
        )
        let withDescription = BackgroundDownloadTaskIdentity.ratingKey(
            taskDescription: "movie-123",
            knownKeys: ["movie-123"]
        )

        #expect(withoutDescription == nil)
        #expect(withDescription == "movie-123")
    }

    @Test("Current segment and attempt-stamped descriptions resolve their row")
    func attemptStampedDescriptionsResolve() {
        let segment = BackgroundDownloadTaskIdentity.ratingKey(
            taskDescription: StaticRangeSegmentMarker.taskDescription(
                ratingKey: "movie-123", offset: 536870912, attemptID: DownloadAttemptID(rawValue: "attempt-A")!),
            knownKeys: ["movie-123"]
        )
        let opaque = BackgroundDownloadTaskIdentity.ratingKey(
            taskDescription: DownloadAttemptMarker.taskDescription(
                ratingKey: "jellyfin:abcd", attemptID: DownloadAttemptID(rawValue: "attempt-B")!),
            knownKeys: ["jellyfin:abcd"]
        )

        #expect(segment == "movie-123")
        #expect(opaque == "jellyfin:abcd")
    }

    @Test("Marker version distinguishes current segment/attempt markers from legacy and unmarked tasks")
    func markerVersionClassification() {
        let attemptID = DownloadAttemptID(rawValue: "attempt-A")!
        let currentAttempt = DownloadAttemptMarker.taskDescription(
            ratingKey: "plex:item", attemptID: attemptID)
        let currentSegment = StaticRangeSegmentMarker.taskDescription(
            ratingKey: "plex:item", offset: 0, attemptID: attemptID)
        let legacy = "plex:item\u{1F}lbs-attempt:v1:\(attemptID.rawValue)"

        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: currentAttempt) == .currentAttemptV2)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: currentAttempt).isCurrent)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: currentSegment) == .currentSegmentV3)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: currentSegment).isCurrent)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: legacy) == .unmarked)
        #expect(!BackgroundDownloadTaskIdentity.markerVersion(taskDescription: legacy).isCurrent)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: nil) == .unmarked)
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(taskDescription: currentAttempt) == attemptID)
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(taskDescription: currentSegment) == attemptID)
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(taskDescription: legacy) == nil)
    }
}

// MARK: - BackgroundOpaqueCompletionPolicyTests

@Suite("Background opaque completion policy")
struct BackgroundOpaqueCompletionPolicyTests {

    @Test("Opaque completion maps to the expected disposition", arguments: [
        // Cancellation is not a failed transfer.
        (NSURLErrorCancelled, true, true, .cancelled),
        // Resume data pauses persisted-resume-safe static lanes.
        (NSURLErrorNetworkConnectionLost, true, true, .pauseWithResumeData),
        // Forward-only streams fail even if URLSession provides resume data.
        (NSURLErrorNetworkConnectionLost, true, false, .failNonResumableStream),
        // Non-cancelled errors without resume data fail normally.
        (NSURLErrorCannotConnectToHost, false, true, .fail),
    ] as [(Int, Bool, Bool, BackgroundOpaqueCompletionDisposition)])
    func disposition(errorCode: Int,
                     hasResumeData: Bool,
                     supportsPersistedResumeData: Bool,
                     expected: BackgroundOpaqueCompletionDisposition) {
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: errorCode,
            hasResumeData: hasResumeData,
            supportsPersistedResumeData: supportsPersistedResumeData
        ) == expected)
    }

    // B09: an OS-initiated -999 on the forward-only lane fails retryable with a real reason
    // instead of leaving the row `.downloading` with no task.
    @Test("A system-initiated cancel is a retryable interruption, never a silent cancel")
    func systemInitiatedCancelIsRetryableInterruption() {
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCancelled, hasResumeData: false,
            supportsPersistedResumeData: false,
            isSystemInitiatedCancel: true) == .failSystemInterrupted)
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCancelled, hasResumeData: true,
            supportsPersistedResumeData: false,
            isSystemInitiatedCancel: true) == .failSystemInterrupted)
        // A resume-safe lane keeps the blob as a resumable pause.
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCancelled, hasResumeData: true,
            supportsPersistedResumeData: true,
            isSystemInitiatedCancel: true) == .pauseWithResumeData)
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCancelled, hasResumeData: false,
            supportsPersistedResumeData: false,
            isSystemInitiatedCancel: false) == .cancelled)
    }

    @Test("Only a -999 carrying the background cancellation reason is system-initiated")
    func classifiesSystemInitiatedCancel() {
        let system = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [
            NSURLErrorBackgroundTaskCancelledReasonKey:
                NSURLErrorCancelledReasonBackgroundUpdatesDisabled,
        ])
        let app = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let other = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: [
            NSURLErrorBackgroundTaskCancelledReasonKey:
                NSURLErrorCancelledReasonInsufficientSystemResources,
        ])
        #expect(BackgroundSystemCancellationPolicy.isSystemInitiatedCancel(system))
        #expect(!BackgroundSystemCancellationPolicy.isSystemInitiatedCancel(app))
        #expect(!BackgroundSystemCancellationPolicy.isSystemInitiatedCancel(other))
    }

    // B26: a full disk on the forward-only lane is storage-full, never a "will resume" pause, a
    // "can't resume" stream failure, or a generic "system code 640" failure.
    @Test("Out-of-space completions classify as storage-full before any other disposition")
    func outOfSpaceIsStorageFull() {
        for (hasResumeData, supports) in [(false, false), (true, false), (true, true)] {
            #expect(BackgroundOpaqueCompletionPolicy.disposition(
                errorCode: NSURLErrorCannotWriteToFile, hasResumeData: hasResumeData,
                supportsPersistedResumeData: supports, isOutOfSpace: true) == .failStorageFull)
        }
        #expect(BackgroundOpaqueCompletionPolicy.disposition(
            errorCode: NSURLErrorCannotWriteToFile, hasResumeData: false,
            supportsPersistedResumeData: false, isOutOfSpace: false) == .fail)
    }
}

// MARK: - BackgroundRangeCompletionPolicyTests

@Suite("Background range completion policy")
struct BackgroundRangeCompletionPolicyTests {
    @Test("Range completion maps to the expected disposition", arguments: [
        // Successful range completions are handled by didFinishDownloading.
        (false, nil, true, .successAlreadyHandled),
        // Cancelled range tasks do not fail or pause the row.
        (true, NSURLErrorCancelled, true, .cancelled),
        // Adopted failed remainders need backend request rebuild.
        (true, NSURLErrorNetworkConnectionLost, false, .requestNeeded(.requestRebuildNeeded)),
        // In-memory failed remainders become resumable pauses.
        (true, NSURLErrorNetworkConnectionLost, true, .pauseResumable),
    ] as [(Bool, Int?, Bool, BackgroundRangeCompletionDisposition)])
    func disposition(hasError: Bool,
                     errorCode: Int?,
                     hasRequest: Bool,
                     expected: BackgroundRangeCompletionDisposition) {
        #expect(BackgroundRangeCompletionPolicy.disposition(
            hasError: hasError,
            errorCode: errorCode,
            hasRequest: hasRequest
        ) == expected)
    }

    // B09: an OS-initiated -999 (Background App Refresh off, insufficient resources, force quit)
    // is an interruption, not a user cancel: park the row at its durable checkpoint.
    @Test("A system-initiated cancel parks at the checkpoint instead of returning silently")
    func systemInitiatedCancelParks() {
        #expect(BackgroundRangeCompletionPolicy.disposition(
            hasError: true, errorCode: NSURLErrorCancelled, hasRequest: true,
            isSystemInitiatedCancel: true) == .parkSystemInterrupted)
        #expect(BackgroundRangeCompletionPolicy.disposition(
            hasError: true, errorCode: NSURLErrorCancelled, hasRequest: false,
            isSystemInitiatedCancel: true) == .parkSystemInterrupted)
        // App-initiated cancels (pause, cancel, supersede) stay silent.
        #expect(BackgroundRangeCompletionPolicy.disposition(
            hasError: true, errorCode: NSURLErrorCancelled, hasRequest: true,
            isSystemInitiatedCancel: false) == .cancelled)
    }
}

// MARK: - BackgroundReattachTaskGatePolicyTests

// B02: reattach (including the scene-active foreground reattach) must not re-adopt a task whose
// pause or cancel is still in flight, and must not resurrect a paused row.
@Suite("Background reattach task gate")
struct BackgroundReattachTaskGatePolicyTests {
    @Test("A superseded, halted, or canceling task is left alone")
    func inFlightPauseOrCancelIsLeftAlone() {
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: true, isCanceling: false, isAttemptHalted: false,
            rowStatus: .downloading) == .leaveAlone)
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: false, isCanceling: true, isAttemptHalted: false,
            rowStatus: .downloading) == .leaveAlone)
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: false, isCanceling: false, isAttemptHalted: true,
            rowStatus: .paused) == .leaveAlone)
    }

    @Test("A live task for a paused row is cancelled, never adopted or rebuilt")
    func pausedRowTaskIsCancelled() {
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: false, isCanceling: false, isAttemptHalted: false,
            rowStatus: .paused) == .cancelForPausedRow)
    }

    @Test func finishedSegmentOnPausedRowAwaitsCallback() {
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: false, isCanceling: false, isAttemptHalted: false,
            rowStatus: .paused, finishedCurrentSegment: true) == .leaveAlone)
    }

    @Test("Active rows and unknown rows keep the existing classification")
    func activeRowsClassify() {
        for status in [DownloadStatus.queued, .downloading] {
            #expect(BackgroundReattachTaskGatePolicy.disposition(
                isSuperseded: false, isCanceling: false, isAttemptHalted: false,
                rowStatus: status) == .classify)
        }
        #expect(BackgroundReattachTaskGatePolicy.disposition(
            isSuperseded: false, isCanceling: false, isAttemptHalted: false,
            rowStatus: nil) == .classify)
    }

    @Test("Adoption and rebuild may write active status only for an unhalted, unpaused row")
    func activeStatusWriteGate() {
        #expect(BackgroundReattachTaskGatePolicy.mayWriteActiveStatus(
            currentStatus: .queued, isAttemptHalted: false))
        #expect(!BackgroundReattachTaskGatePolicy.mayWriteActiveStatus(
            currentStatus: .paused, isAttemptHalted: false))
        #expect(!BackgroundReattachTaskGatePolicy.mayWriteActiveStatus(
            currentStatus: .downloading, isAttemptHalted: true))
        #expect(!BackgroundReattachTaskGatePolicy.mayWriteActiveStatus(
            currentStatus: nil, isAttemptHalted: false))
    }
}

// MARK: - BackgroundTempFileCleanupPolicyTests

@Suite("Background temp file cleanup policy")
struct BackgroundTempFileCleanupPolicyTests {
    @Test("Network temp directories include tmp and nsurlsessiond app cache")
    func networkTempDirectories() {
        let tmp = URL(fileURLWithPath: "/container/tmp", isDirectory: true)
        let appSupport = URL(fileURLWithPath: "/container/Library/Application Support", isDirectory: true)

        let directories = BackgroundTempFileCleanupPolicy.networkTempDirectories(
            tempDirectory: tmp,
            appSupportDirectory: appSupport,
            bundleID: "com.example.App"
        )

        #expect(directories == [
            tmp,
            URL(fileURLWithPath: "/container/Library/Caches/com.apple.nsurlsessiond/Downloads/com.example.App", isDirectory: true),
        ])
    }

    @Test("Network temp directories tolerate missing app support")
    func networkTempDirectoriesWithoutAppSupport() {
        let tmp = URL(fileURLWithPath: "/container/tmp", isDirectory: true)

        #expect(BackgroundTempFileCleanupPolicy.networkTempDirectories(
            tempDirectory: tmp,
            appSupportDirectory: nil,
            bundleID: "com.example.App"
        ) == [tmp])
    }

    @Test("CFNetwork candidates require the expected name shape and regular-file bit")
    func cfNetworkCandidateShape() {
        #expect(BackgroundTempFileCleanupPolicy.isCFNetworkDownloadTempFile(
            fileName: "CFNetworkDownload_abc.tmp",
            isRegularFile: true
        ))
        #expect(!BackgroundTempFileCleanupPolicy.isCFNetworkDownloadTempFile(
            fileName: "CFNetworkDownload_abc.tmp",
            isRegularFile: false
        ))
        #expect(!BackgroundTempFileCleanupPolicy.isCFNetworkDownloadTempFile(
            fileName: "Other_CFNetworkDownload_abc.tmp",
            isRegularFile: true
        ))
        #expect(!BackgroundTempFileCleanupPolicy.isCFNetworkDownloadTempFile(
            fileName: "CFNetworkDownload_abc.partial",
            isRegularFile: true
        ))
    }

    @Test("Range body stashes classify active v5 prefixes and ignore retired legacy prefixes")
    func rangeBodyStashOwnership() {
        #expect(BackgroundTempFileCleanupPolicy.rangeBodyStashTaskIdentifier(
            fileName: "vp-range-body-42"
        ) == 42)
        #expect(BackgroundTempFileCleanupPolicy.rangeBodyStashTaskIdentifier(
            fileName: "vp-range-body-42-o536870912"
        ) == 42)
        #expect(BackgroundTempFileCleanupPolicy.rangeBodyStashTaskIdentifier(
            fileName: "vp-range-chunk-42"
        ) == nil)
        #expect(BackgroundTempFileCleanupPolicy.rangeBodyStashTaskIdentifier(
            fileName: "vp-range-chunk-42-o536870912"
        ) == nil)
        #expect(BackgroundTempFileCleanupPolicy.rangeBodyStashTaskIdentifier(
            fileName: "vp-range-body-not-a-number"
        ) == nil)
        #expect(!BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "vp-range-body-42",
            liveTaskIdentifiers: [42]
        ))
        #expect(BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "vp-range-body-42",
            liveTaskIdentifiers: [7]
        ))
        #expect(!BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "vp-range-body-42-o536870912",
            liveTaskIdentifiers: [42]
        ))
        #expect(BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "vp-range-body-42-o536870912",
            liveTaskIdentifiers: [7]
        ))
        #expect(!BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "vp-range-chunk-42-o536870912",
            liveTaskIdentifiers: []
        ))
        #expect(!BackgroundTempFileCleanupPolicy.shouldDeleteRangeBodyStash(
            fileName: "unrelated",
            liveTaskIdentifiers: []
        ))
    }
}
