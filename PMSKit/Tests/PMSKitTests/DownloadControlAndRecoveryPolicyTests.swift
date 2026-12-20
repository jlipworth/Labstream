import Foundation
import Testing
@testable import PMSKit

// MARK: - DownloadDeletePolicyTests

@Suite("Download delete policy")
struct DownloadDeletePolicyTests {
    private let url = URL(fileURLWithPath: "/tmp/labstream-delete-policy.mp4")

    private func record(status: DownloadStatus,
                        backend: DownloadBackendKind = .emby,
                        jobID: Int? = nil) -> DownloadRecord {
        let ratingKey = DownloadRecordIdentity.recordKey(for: "item", backend: backend)
        return TestDownloadFixtures.record(
            ratingKey: ratingKey, title: "Title", localURL: url, status: status,
            metadata: TestDownloadFixtures.metadata(
                ratingKey: ratingKey, title: "Title", backendKind: backend,
                downloadLane: .optimize, resumeMode: .serverPrepThenStatic, embyConvertJobID: jobID))
    }

    @Test("The deletion note covers Emby Convert rows still in server prep")
    func embyPrepDeletionDisclosesCancel() {
        #expect(DownloadDeletePolicy.deletionCancelsServerPrep(record(status: .preparing, jobID: 42)))
        #expect(DownloadDeletePolicy.deletionCancelsServerPrep(record(status: .paused, jobID: 42)))
        #expect(!DownloadDeletePolicy.deletionCancelsServerPrep(record(status: .preparing)))
        #expect(!DownloadDeletePolicy.deletionCancelsServerPrep(record(status: .complete, jobID: 42)))
        #expect(!DownloadDeletePolicy.deletionCancelsServerPrep(nil))
    }

    // MARK: - Plex optimize delete-time cancel

    private func plexRecord(status: DownloadStatus,
                            resumeMode: DownloadResumeMode = .serverPrepThenStatic,
                            queueTitle: String? = "Title [Labstream abcd1234]") -> DownloadRecord {
        let metadata = OfflineMetadata(ratingKey: "101",
                                       title: "Title",
                                       type: "movie",
                                       optimizeTargetName: "Medium",
                                       optimizeQueueTitle: queueTitle,
                                       backendKind: .plex,
                                       downloadLane: .optimize,
                                       resumeMode: resumeMode)
        return DownloadRecord(ratingKey: "101",
                              title: "Title",
                              localURL: url,
                              bytes: 0,
                              progress: 0,
                              status: status,
                              metadata: metadata)
    }

    @Test("Deleting a Plex row still in server prep owes its optimize queue item, paused included (D2)")
    func plexPrepPhaseDeleteOwesCleanup() {
        for status in [DownloadStatus.queued, .preparing, .paused, .failed] {
            #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
                for: plexRecord(status: status)) == "Title [Labstream abcd1234]")
            #expect(DownloadDeletePolicy.deletionCancelsServerPrep(plexRecord(status: status)))
        }
    }

    @Test("Deleting a Plex row after the rendered-Part handoff or completion owes nothing")
    func plexCompletedRenderDeleteOwesNothing() {
        // Handed off: resume mode rewritten to staticByteRange at startOptimizedPartDownload.
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
            for: plexRecord(status: .downloading, resumeMode: .staticByteRange)) == nil)
        // Completed download: the type-42 item is the rendered version other rows may reuse.
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
            for: plexRecord(status: .complete, resumeMode: .staticByteRange)) == nil)
        #expect(!DownloadDeletePolicy.deletionCancelsServerPrep(
            plexRecord(status: .complete, resumeMode: .staticByteRange)))
    }

    @Test("Plex delete-time cleanup needs a persisted queue title and a Plex row")
    func plexCleanupRequiresHandleAndBackend() {
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(for: nil) == nil)
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
            for: plexRecord(status: .queued, queueTitle: nil)) == nil)
        // An Emby prep row must never route into the Plex optimize cleanup.
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
            for: record(status: .preparing, jobID: 42)) == nil)
    }

    // MARK: - Plex prep poller orphan-exit gate

    @Test("The Plex prep poller continues only while the row exists and owns its slot")
    func plexPrepPollerContinuationGate() {
        #expect(ServerPrepRefreshPolicy.plexPrepPollerShouldContinue(rowExists: true, slotActive: true))
        #expect(!ServerPrepRefreshPolicy.plexPrepPollerShouldContinue(rowExists: false, slotActive: true))
        #expect(!ServerPrepRefreshPolicy.plexPrepPollerShouldContinue(rowExists: true, slotActive: false))
        #expect(!ServerPrepRefreshPolicy.plexPrepPollerShouldContinue(rowExists: false, slotActive: false))
    }
}

// MARK: - DownloadPausePolicyTests

@Suite("Download pause policy")
struct DownloadPausePolicyTests {
    private let url = URL(fileURLWithPath: "/tmp/labstream-pause-policy.mp4")

    private func record(status: DownloadStatus,
                        backend: DownloadBackendKind = .plex,
                        lane: DownloadLane = .original,
                        resumeMode: DownloadResumeMode = .staticByteRange,
                        embyJobID: Int? = nil) -> DownloadRecord {
        let ratingKey = DownloadRecordIdentity.recordKey(for: "item", backend: backend)
        return TestDownloadFixtures.record(
            ratingKey: ratingKey, title: "Title", localURL: url, status: status,
            metadata: TestDownloadFixtures.metadata(
                ratingKey: ratingKey, title: "Title", backendKind: backend,
                downloadLane: lane, resumeMode: resumeMode, embyConvertJobID: embyJobID))
    }

    @Test("Static range queued/downloading rows cancel live tasks or immediate park by live task")
    func staticRangePauseActions() {
        #expect(DownloadPausePolicy.rowAction(status: .downloading,
                                             isStaticRangeRecord: true,
                                             isTrackingTransfer: true)
                == .cancelTaskOnly)
        #expect(DownloadPausePolicy.rowAction(status: .queued,
                                             isStaticRangeRecord: true,
                                             isTrackingTransfer: false)
                == .parkStaticWithoutLiveTask)
    }

    @Test("Opaque or forward-only transfers pause through URLSession only")
    func nonStaticPauseAction() {
        #expect(DownloadPausePolicy.rowAction(status: .downloading,
                                             isStaticRangeRecord: false,
                                             isTrackingTransfer: true)
                == .cancelTaskOnly)
        #expect(DownloadPausePolicy.rowAction(status: .queued,
                                             isStaticRangeRecord: false,
                                             isTrackingTransfer: false)
                == .cancelTaskOnly)
    }

    @Test("Preparing rows park immediately and terminal rows ignore pause")
    func preparingAndTerminalActions() {
        #expect(DownloadPausePolicy.rowAction(status: .preparing,
                                             isStaticRangeRecord: false,
                                             isTrackingTransfer: false)
                == .parkPreparing)
        for status in [DownloadStatus.complete, .unverified, .failed, .paused] {
            #expect(DownloadPausePolicy.rowAction(status: status,
                                                 isStaticRangeRecord: true,
                                                 isTrackingTransfer: true)
                    == .ignore)
        }
    }

    @Test("Queued Plex server preparation parks synchronously without URLSession work")
    func queuedPlexServerPrepParksSynchronously() {
        #expect(DownloadPausePolicy.rowAction(status: .queued,
                                             isStaticRangeRecord: false,
                                             isTrackingTransfer: false,
                                             isServerPrepRecord: true)
                == .parkPreparing)
    }

    @Test("Queue pause includes Emby preparation and parked admission requests")
    func queuePauseIncludesAllPendingWork() {
        let embyConvert = record(status: .preparing,
                                 backend: .emby,
                                 lane: .optimize,
                                 resumeMode: .serverPrepThenStatic,
                                 embyJobID: 42)
        #expect(DownloadPausePolicy.shouldPauseDuringQueuePause(embyConvert))

        let plexPrep = record(status: .queued,
                              backend: .plex,
                              lane: .optimize,
                              resumeMode: .serverPrepThenStatic)
        #expect(DownloadPausePolicy.shouldPauseDuringQueuePause(plexPrep))
        for status in [DownloadStatus.paused, .failed] {
            var waiting = record(status: status)
            waiting.admissionIntent = .retryRequested
            #expect(DownloadPausePolicy.shouldPauseDuringQueuePause(waiting))
        }
        #expect(!DownloadPausePolicy.shouldPauseDuringQueuePause(record(status: .complete)))
    }
}

// MARK: - DownloadIntegrityEdgeTests

struct DownloadIntegrityEdgeTests {
    @Test(arguments: ["application/problem+json", "application/xhtml+xml"])
    func structuredErrorBody(mime: String) {
        #expect(ForwardOnlyFinishedBodyPolicy.responseRejection(httpStatus: 200, mimeType: mime) != nil)
        #expect(DownloadCompletionValidation.errorPageReason(httpStatusCode: 200, mimeType: mime) != nil)
    }

    @Test(arguments: ["bytes 0-8/10", "bytes 1-9/10", "bytes 0-9/*", "invalid"])
    func incompleteForwardResponse(range: String) {
        #expect(ForwardOnlyFinishedBodyPolicy.responseRejection(
            httpStatus: 206, mimeType: "video/mp4", contentRange: range, bodyBytes: 9) != nil)
        #expect(ForwardOnlyFinishedBodyPolicy.responseRejection(
            httpStatus: 206, mimeType: "video/mp4", contentRange: "bytes 0-9/10", bodyBytes: 10) == nil)
    }

    @Test func resumedBytesSaturate() {
        var latch: Int?
        #expect(DownloadLiveRangeProgressPolicy.displayBytesForResumedTask(
            taskBytes: 1, baseOffset: 0, resumeDisplayBytes: .max, latchedRebase: &latch) == .max)
        #expect(DownloadLiveRangeProgressPolicy.aggregatedLiveBytes(durableBytes: .max, liveSegmentBodyBytes: [1]) == .max)
        #expect(DownloadLiveRangeProgressPolicy.rateSampleBytes(reportedBytes: .max - 1, previous: .max, bytesAwaitingAppend: 2) == .max)
    }
}

// MARK: - DownloadResumeRetrySchedulePolicyTests

@Suite("Download resume retry schedule policy")
struct DownloadResumeRetrySchedulePolicyTests {
    @Test("Cold-launch retry cadence stays bounded but long enough for backend hydration")
    func retryDelays() {
        #expect(DownloadResumeRetrySchedulePolicy.retryDelaysSeconds == [1.0, 5.0, 15.0, 30.0, 60.0])
    }

    @Test("Queue pause resumes only persistent Emby convert polling")
    func serverPrepAction() {
        #expect(DownloadResumeRetrySchedulePolicy.serverPrepAction(isQueuePaused: true)
                == .resumePendingEmbyConvertOnly)
        #expect(DownloadResumeRetrySchedulePolicy.serverPrepAction(isQueuePaused: false)
                == .resumePendingServerPrep)
    }
}

// MARK: - DownloadRetryStateTrackerTests

@Suite("Download retry state tracker")
struct DownloadRetryStateTrackerTests {

    @Test("Begin marks async guard presentation and handoff together")
    func beginMarksAllRetryState() {
        var tracker = DownloadRetryStateTracker()
        tracker.begin("row")
        #expect(tracker.isRetrying("row"))
        #expect(tracker.isPresentingRetry("row"))
        #expect(tracker.isRetryHandoff("row"))
        #expect(tracker.retryingKeys == ["row"])
        #expect(tracker.handoffKeys == ["row"])
        #expect(tracker.retryingCount == 1)
        #expect(tracker.handoffCount == 1)
    }

    @Test("Clearing handoff preserves the async retry guard")
    func clearHandoffPreservesRetrying() {
        var tracker = DownloadRetryStateTracker()
        tracker.begin("row")
        tracker.clearHandoff("row")
        #expect(tracker.isRetrying("row"))
        #expect(!tracker.isPresentingRetry("row"))
        #expect(!tracker.isRetryHandoff("row"))
    }

    @Test("Replacement seeded clears retry presentation and guard")
    func replacementSeededClearsAll() {
        var tracker = DownloadRetryStateTracker()
        tracker.begin("row")
        tracker.markReplacementSeeded("row")
        #expect(!tracker.isRetrying("row"))
        #expect(!tracker.isPresentingRetry("row"))
        #expect(!tracker.isRetryHandoff("row"))
    }

    @Test("Removing retrying only leaves presentation handoff for refresh cleanup")
    func removeRetryingOnly() {
        var tracker = DownloadRetryStateTracker()
        tracker.begin("row")
        tracker.removeRetrying("row")
        #expect(!tracker.isRetrying("row"))
        #expect(tracker.isPresentingRetry("row"))
        #expect(tracker.isRetryHandoff("row"))
    }

    @Test("Remove all clears every marker")
    func removeAll() {
        var tracker = DownloadRetryStateTracker()
        tracker.begin("row")
        tracker.removeAll("row")
        #expect(!tracker.isRetrying("row"))
        #expect(!tracker.isPresentingRetry("row"))
        #expect(!tracker.isRetryHandoff("row"))
    }

    @Test("Retry attempts are token-scoped: a re-begin supersedes the older chain")
    func retryAttemptTokenScoping() {
        var tracker = DownloadRetryStateTracker()
        let first = tracker.begin("row")
        #expect(tracker.isCurrentRetryAttempt("row", id: first))

        // Pause→resume: pause removes the retrying marker, resume begins a NEW attempt. The old
        // chain's token must stay stale even though the key is retrying again.
        tracker.removeRetrying("row")
        #expect(!tracker.isCurrentRetryAttempt("row", id: first))
        let second = tracker.begin("row")
        #expect(tracker.isRetrying("row"))
        #expect(!tracker.isCurrentRetryAttempt("row", id: first))
        #expect(tracker.isCurrentRetryAttempt("row", id: second))
    }
}

// MARK: - DownloadStallRecoveryPolicyTests

@Suite("Download stall recovery policy")
struct DownloadStallRecoveryPolicyTests {
    private func record(ratingKey: String,
                        lane: DownloadLane,
                        resumeMode: DownloadResumeMode? = nil,
                        status: DownloadStatus = .downloading,
                        progress: Double = 0,
                        bytes: Int = 10_000) -> DownloadRecord {
        DownloadRecord(ratingKey: ratingKey,
                       title: "Fixture",
                       localURL: URL(fileURLWithPath: "/tmp/fixture.mp4"),
                       bytes: bytes,
                       progress: progress,
                       status: status,
                       metadata: OfflineMetadata(ratingKey: ratingKey,
                                                 title: "Fixture",
                                                 type: "movie",
                                                 downloadLane: lane,
                                                 resumeMode: resumeMode))
    }

    @Test("MediaBrowser live transcodes are forward-only restart candidates")
    func mediaBrowserLiveTranscodesAreCandidates() {
        #expect(DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "jellyfin:1", lane: .optimize)))
        #expect(DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "emby:1", lane: .compatibleRemux)))
    }

    @Test("A remux with a server-reported size is still watched for stalls (B61)")
    func remuxWithKnownSizeIsACandidate() {
        #expect(DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "jellyfin:2", lane: .compatibleRemux, progress: 0.5)))
        #expect(DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "emby:2", lane: .compatibleRemux,
                   resumeMode: .liveForwardOnly, progress: 0.8)))
    }

    @Test("static and Plex rows are not forward-only restart candidates")
    func staticAndPlexRowsAreNotCandidates() {
        #expect(!DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "jellyfin:1", lane: .original, resumeMode: .staticByteRange, progress: 0.3)))
        #expect(!DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "emby:1", lane: .original, resumeMode: .staticByteRange, progress: 0.3)))
        #expect(!DownloadStallRecoveryPolicy.isForwardOnlyMediaBrowserStream(
            record(ratingKey: "plex:1", lane: .optimize)))
    }

    @Test("restart waits for timeout, active work, and attempt budget")
    func restartRequiresTimeoutAndBudget() {
        let now = Date(timeIntervalSince1970: 1_000)
        let stalled = record(ratingKey: "jellyfin:1", lane: .optimize)

        #expect(!DownloadStallRecoveryPolicy.shouldRestartForwardOnlyStream(
            record: stalled,
            active: true,
            lastForwardProgressAt: now.addingTimeInterval(-30),
            now: now,
            restartAttempts: 0))
        #expect(!DownloadStallRecoveryPolicy.shouldRestartForwardOnlyStream(
            record: stalled,
            active: false,
            lastForwardProgressAt: now.addingTimeInterval(-120),
            now: now,
            restartAttempts: 0))
        #expect(!DownloadStallRecoveryPolicy.shouldRestartForwardOnlyStream(
            record: stalled,
            active: true,
            lastForwardProgressAt: now.addingTimeInterval(-120),
            now: now,
            restartAttempts: DownloadStallRecoveryPolicy.defaultMaxAutomaticRestarts))
        #expect(DownloadStallRecoveryPolicy.shouldRestartForwardOnlyStream(
            record: stalled,
            active: true,
            lastForwardProgressAt: now.addingTimeInterval(-120),
            now: now,
            restartAttempts: 1))
    }
}

// MARK: - DownloadStaticRetryTargetPolicyTests

@Suite("Download static retry target policy")
struct DownloadStaticRetryTargetPolicyTests {
    private func part(_ id: Int) -> Part {
        Part(id: id, key: "/library/parts/\(id)")
    }

    private func item() -> MediaItem {
        MediaItem(ratingKey: "item",
                  title: "Title",
                  type: "movie",
                  media: [
                    Media(id: 1, part: [part(10), part(11)]),
                    Media(id: 2, part: [part(20), part(21)]),
                  ])
    }

    private func metadata(sourcePartID: Int? = nil,
                          mediaIndex: Int? = nil,
                          serverPrepared: Bool? = nil) -> OfflineMetadata {
        OfflineMetadata(ratingKey: "item",
                        title: "Title",
                        type: "movie",
                        mediaIndex: mediaIndex,
                        sourcePartID: sourcePartID,
                        serverPreparedVersion: serverPrepared)
    }

    @Test("Source part id on primary media retries as original")
    func sourcePartOnPrimaryMediaIsOriginal() {
        let target = DownloadStaticRetryTargetPolicy.target(metadata: metadata(sourcePartID: 11),
                                                            item: item(),
                                                            fallbackMediaIndex: 9,
                                                            fallbackPartIndex: 8)
        #expect(target == DownloadStaticRetryTarget(intent: .original, mediaIndex: 0, partIndex: 1))
    }

    @Test("Source part id on non-primary media retries as existing version")
    func sourcePartOnSecondaryMediaIsExistingVersion() {
        let target = DownloadStaticRetryTargetPolicy.target(metadata: metadata(sourcePartID: 20),
                                                            item: item(),
                                                            fallbackMediaIndex: 9,
                                                            fallbackPartIndex: 8)
        #expect(target == DownloadStaticRetryTarget(intent: .existingVersion, mediaIndex: 1, partIndex: 0))
    }

    @Test("Server-prepared primary media source part remains existing version")
    func serverPreparedPrimaryMediaIsExistingVersion() {
        let target = DownloadStaticRetryTargetPolicy.target(metadata: metadata(sourcePartID: 10,
                                                                               serverPrepared: true),
                                                            item: item(),
                                                            fallbackMediaIndex: 9,
                                                            fallbackPartIndex: 8)
        #expect(target == DownloadStaticRetryTarget(intent: .existingVersion, mediaIndex: 0, partIndex: 0))
    }

    @Test("Missing persisted source part fails closed; legacy rows still use persisted indices")
    func missingSourcePartFallback() {
        #expect(DownloadStaticRetryTargetPolicy.target(metadata: metadata(sourcePartID: 999),
                                                       item: item(),
                                                       fallbackMediaIndex: 3,
                                                       fallbackPartIndex: 4)
            == DownloadStaticRetryTarget(intent: .unavailable, mediaIndex: 3, partIndex: 4))
        #expect(DownloadStaticRetryTargetPolicy.target(metadata: metadata(sourcePartID: 999,
                                                                          serverPrepared: true),
                                                       item: item(),
                                                       fallbackMediaIndex: 3,
                                                       fallbackPartIndex: 4)
            == DownloadStaticRetryTarget(intent: .unavailable, mediaIndex: 3, partIndex: 4))
        #expect(DownloadStaticRetryTargetPolicy.target(metadata: metadata(mediaIndex: 2),
                                                       item: item(),
                                                       fallbackMediaIndex: 3,
                                                       fallbackPartIndex: 4)
            == DownloadStaticRetryTarget(intent: .existingVersion, mediaIndex: 3, partIndex: 4))
    }
}

// MARK: - PostLogoutDownloadFailurePolicyTests

@Suite("Post-logout download failure policy")
struct PostLogoutDownloadFailurePolicyTests {

    @Test func authStatusWithoutLiveSessionDefers() {
        #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: 401, hasLiveSession: false) == .deferAwaitingSession)
        #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: 403, hasLiveSession: false) == .deferAwaitingSession)
    }

    @Test func authStatusWhileStillSignedInStillFails() {
        // A genuine 401/403 while the session is live is a real error the user must see.
        #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: 401, hasLiveSession: true) == .fail)
        #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: 403, hasLiveSession: true) == .fail)
    }

    @Test func nonAuthStatusAlwaysFailsEvenWithoutSession() {
        // Only 401/403 are logout casualties; other failures are not remapped even if the session
        // happens to be absent at error time.
        for status in [200, 404, 416, 500, 502, 503] {
            #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: status, hasLiveSession: false) == .fail)
            #expect(PostLogoutDownloadFailurePolicy.disposition(httpStatus: status, hasLiveSession: true) == .fail)
        }
    }

    @Test func deferrableAuthStatusSet() {
        #expect(PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(401))
        #expect(PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(403))
        #expect(!PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(400))
        #expect(!PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(404))
        #expect(!PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(500))
        #expect(!PostLogoutDownloadFailurePolicy.isDeferrableAuthStatus(200))
    }
}

@Suite("Terminal auth message mapping")
struct DownloadTerminalAuthMessagePolicyTests {
    @Test("Exact 401/403 terminal messages map to auth-dead")
    func authDeadMessages() {
        #expect(DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Server returned HTTP 401."))
        #expect(DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Server returned HTTP 403."))
    }

    @Test("Other terminal messages are never remapped")
    func nonAuthMessages() {
        #expect(!DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Server returned HTTP 404."))
        #expect(!DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Server returned HTTP 500."))
        #expect(!DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Server returned HTTP 401"))
        #expect(!DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage("Transfer timed out."))
        #expect(!DownloadTerminalAuthMessagePolicy.isAuthDeadTransferMessage(""))
    }
}
