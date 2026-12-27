import Foundation
import Testing
@testable import PMSKit

/// The pure decisions behind the TLA+ model of server preparation
/// (`specs/downloads/server-prep/DownloadsServerPrep.tla`, notes in `specs/downloads/server-prep/README.md`).
///
/// The first tests hold today: each one ties a branch of the model to the policy that decides it,
/// so a policy change that the model does not follow fails here as well as in the drift guard.
///
/// The last tests pin the fix for finding S1 (#478). `Faithful-S1-*.cfg` turns each half off.
@Suite("Downloads formal model: server preparation")
struct DownloadsFormalModelServerPrepTests {
    private typealias R = DownloadLifecycleReducer
    private typealias Recovery = EmbyConvertRecoveryPolicy

    private static let queueTitle = "Fixture [Labstream 00000000]"

    private func attempt(_ id: String) -> DownloadAttemptKey {
        DownloadAttemptKey(ratingKey: "101", attemptID: DownloadAttemptID(rawValue: id)!)
    }

    private func plexPrepRecord(status: DownloadStatus,
                                resumeMode: DownloadResumeMode = .serverPrepThenStatic) -> DownloadRecord {
        let metadata = OfflineMetadata(ratingKey: "101", title: "Fixture", type: "movie",
                                       optimizeTargetName: "Medium",
                                       optimizeQueueTitle: Self.queueTitle,
                                       backendKind: .plex,
                                       downloadLane: .optimize,
                                       resumeMode: resumeMode)
        return DownloadRecord(ratingKey: "101", title: "Fixture",
                              localURL: URL(fileURLWithPath: "/tmp/labstream-server-prep-model.mp4"),
                              bytes: 0, progress: 0, status: status, metadata: metadata)
    }

    // MARK: - Model conformance

    /// `PlexPoll`: create only on proven absence with no dispatch on record (B35 puts adoption
    /// first); a dispatched create is never sent again and fails after the grace (B37).
    @Test("Plex: one create per identity, and a missing create fails after the grace")
    func plexCreateDecision() {
        typealias P = PlexOptimizePrepPolicy
        #expect(P.action(queue: .inspectedAbsent, metadataInspected: true,
                         dispatchedAt: nil, now: 1_000) == .create)
        // `disp` set: never `.create` again, whatever the queue says.
        for queue in [P.QueueLookup.present, .inspectedAbsent, .unavailable] {
            for now in [100.0, 100 + P.createVisibilityGraceSeconds, 1_000_000] {
                #expect(P.action(queue: queue, metadataInspected: true,
                                 dispatchedAt: 100, now: now) != .create)
            }
        }
        // `grace` elapsed and the item is proven absent: `failMissingCreate`.
        #expect(P.action(queue: .inspectedAbsent, metadataInspected: true, dispatchedAt: 100,
                         now: 100 + P.createVisibilityGraceSeconds) == .failMissingCreate)
        #expect(P.action(queue: .inspectedAbsent, metadataInspected: true, dispatchedAt: 100,
                         now: 100 + P.createVisibilityGraceSeconds - 1) == .keepInspecting)
    }

    /// `DayElapses`, `MissingCreateRejectedOnPoll` (B37): the render deadline is a day, the
    /// create's visibility grace is three minutes, so a create that is proven missing fails the
    /// row long before the deadline. Before the fix the create error was swallowed and only
    /// the deadline ended the wait. The poll adopts a finished render before it looks at the
    /// deadline, so a row that waited for a transfer slot is not timed out.
    @Test("Plex: a proven missing create fails after the grace, well before the render deadline")
    func missingCreateFailsBeforeTheRenderDeadline() throws {
        typealias P = PlexOptimizePrepPolicy
        typealias D = PlexOptimizeDeadlinePolicy
        #expect(P.createVisibilityGraceSeconds < D.maximumDurationSeconds)
        let started = 1_000.0
        let dispatched = started + 5
        let atGrace = dispatched + P.createVisibilityGraceSeconds
        #expect(P.action(queue: .inspectedAbsent, metadataInspected: true,
                         dispatchedAt: dispatched, now: atGrace) == .failMissingCreate)
        #expect(!D.isExpired(startedAtEpochSeconds: started, nowEpochSeconds: atGrace))
        #expect(D.isExpired(startedAtEpochSeconds: started,
                            nowEpochSeconds: started + D.maximumDurationSeconds))

        let deadline = started + D.maximumDurationSeconds
        let lateDispatch = deadline - 1
        #expect(P.action(queue: .inspectedAbsent, metadataInspected: true,
                         dispatchedAt: lateDispatch, now: deadline) == .keepInspecting)
    }

    /// `Handoff` waits for `slotFree`: a finished render waits until a static transfer slot is
    /// free, and the wait ends only for a slot or a lost currency check. While it waits it no
    /// longer counts in the prep lane (`DownloadsFormalModelPrepLaneTests`). The model's liveness
    /// rests on the static lane draining (`Mutant-SlotNeverReturns.cfg`).
    @Test("The hand-off waits for a static slot and checks only currency while it waits")
    func handoffWaitsForAStaticSlot() throws {
        let wait = try #require(Self.appSource(
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift",
            from: "    func awaitStaticHandoffRoom(", through: "\n    }\n"))
        #expect(wait.contains("guard !Task.isCancelled, isCurrent() else { return nil }"))
        #expect(wait.contains("DownloadAdmissionPolicy.mayHandOffToStatic("))
        #expect(wait.contains("try await Task.sleep(for: Self.staticHandoffCheckInterval)"))
        #expect(!wait.contains("PlexOptimizeDeadlinePolicy"))
        let emby = try #require(Self.appSource(
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager+EmbyConvert.swift",
            from: "    func handoffEmbyConvertedSource(", through: "\n    }\n"))
        #expect(emby.contains("if waitsForTransferSlot {"))
    }

    /// `Attach` has no lane-room guard and `SessionExit` keeps the row: the scanner reattaches a
    /// queued prep row whenever its backend session is there, and a Plex poll that finds the
    /// session gone gives up its poller without failing the row. `Mutant-LaneNeverFrees.cfg`
    /// restores the room check the scanner had (`AttachNeedsLaneRoom`): with a lane that never
    /// frees the row stays queued for good, which was the 1.8.0 limbo.
    @Test("The scanner reattaches without lane room, and a lost Plex session only detaches the poller")
    func attachIsUngatedAndSessionLossKeepsTheRow() throws {
        #expect(ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: false) == .attachOverCap)
        let scanner = try #require(Self.appSource(
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager.swift",
            from: "    public func resumePendingServerPrepDownloads(",
            through: "serverPrepPollerTasks[key] = task"))
        #expect(!scanner.contains("admissionHasRoom("))
        #expect(scanner.contains("\"reason\": .label(\"plex_session_unavailable\")"))
        #expect(scanner.contains("\"reason\": .label(\"plex_session_mismatch\")"))

        for path in ["Labstream/Capabilities/Downloads/Core/DownloadManager.swift",
                     "Labstream/Capabilities/Downloads/Core/DownloadManager+PlexOptimize.swift"] {
            let exit = try #require(Self.appSource(
                in: path, from: "} catch DownloadLifecycleCancellation.plexSessionUnavailable {",
                through: "} catch let error as DownloadError {"))
            #expect(exit.contains("releaseInFlight(for:"))
            #expect(exit.contains("scheduleServerPrepResumeRetries()"))
            #expect(!exit.contains("applyServerPrepFailure") && !exit.contains("applyLifecycleEvent"),
                    "a lost session parks the row for the scanner; it does not fail it")
        }
    }

    /// `Current(r, p)`: a chain acts only while it is the attached poller. Pause and Delete run
    /// `releaseAll`; the poller a quick Resume attaches has a different ID.
    @Test("A released poller is no longer current, and its successor is a different poller")
    func pollerCurrency() {
        var tracker = ServerPrepAttemptTracker()
        let key = attempt("a1")
        let first = UUID(), second = UUID()

        let attached = tracker.beginPlexPoller(for: key, id: first)
        let refused = tracker.beginPlexPoller(for: key, id: second)
        #expect(attached == first)
        #expect(refused == nil, "Attach needs poller = NoPoller")
        tracker.releaseAll(for: key)
        #expect(!tracker.isCurrentPlexPoller(for: key, id: first))
        let successor = tracker.beginPlexPoller(for: key, id: second)
        #expect(successor == second)
        #expect(!tracker.isCurrentPlexPoller(for: key, id: first))
        let staleDetach = tracker.endPlexPoller(for: key, id: first)
        #expect(!staleDetach, "a stale chain's detach is a no-op")
        #expect(tracker.isCurrentPlexPoller(for: key, id: second))

        let embyAttached = tracker.beginEmbyConvertPoller(for: key, id: first)
        let embyRefused = tracker.beginEmbyConvertPoller(for: key, id: second)
        #expect(embyAttached == first)
        #expect(embyRefused == nil)
        // The hand-off's compare-and-remove: only the attached poller hands off, once.
        let strangerHandsOff = tracker.endEmbyConvertPoller(for: key, id: second)
        let ownerHandsOff = tracker.endEmbyConvertPoller(for: key, id: first)
        let ownerHandsOffAgain = tracker.endEmbyConvertPoller(for: key, id: first)
        #expect(!strangerHandsOff)
        #expect(ownerHandsOff)
        #expect(!ownerHandsOffAgain)
    }

    /// `Attach` for an Emby row after a relaunch, and `Respond` for a create that lands on a row
    /// the chain no longer owns (B47).
    @Test("Emby: relaunch polls, recovers, expires or fails by the identity the row kept")
    func embyRecoveryDecisions() {
        let fingerprint = Recovery.Fingerprint(itemId: "item", quality: "q", profile: "p", bitrate: nil)
        let start = 1_000.0
        // ident
        #expect(Recovery.relaunchAction(jobID: 7, baselineJobIDs: nil, fingerprint: nil) == .poll(jobID: 7))
        // disp, not ident, not expired
        #expect(Recovery.relaunchAction(
            jobID: nil, baselineJobIDs: [1], fingerprint: fingerprint,
            attemptStartedAtEpochSeconds: start, phase: .dispatchAmbiguous, nowEpochSeconds: start + 60)
            == .recover(baselineJobIDs: [1], fingerprint: fingerprint,
                        attemptStartedAtEpochSeconds: start, phase: .dispatchAmbiguous))
        // disp, expired
        #expect(Recovery.relaunchAction(
            jobID: nil, baselineJobIDs: [1], fingerprint: fingerprint,
            attemptStartedAtEpochSeconds: start, phase: .dispatchAmbiguous,
            nowEpochSeconds: start + Recovery.recoveryExpirySeconds + 1) == .expireRecovery)
        // neither: the process died before the create was dispatched
        #expect(Recovery.relaunchAction(
            jobID: nil, baselineJobIDs: [1], fingerprint: fingerprint,
            attemptStartedAtEpochSeconds: start, phase: .prepared, nowEpochSeconds: start + 60)
            == .failMissingIdentity)

        // Respond, current chain: only a definitive refusal clears `disp`.
        #expect(Recovery.createFailureDisposition(postWasDispatched: true, httpStatusCode: 400) == .clearRecovery)
        #expect(Recovery.createFailureDisposition(postWasDispatched: true, httpStatusCode: nil)
            == .preserveForRecovery)
        #expect(Recovery.createFailureDisposition(postWasDispatched: true, httpStatusCode: 503)
            == .preserveForRecovery)

        // Respond, stale chain.
        for parked in [DownloadStatus.paused, .failed] {
            #expect(Recovery.staleCreateDisposition(rowOwnedByAttempt: true, rowStatus: parked,
                                                    persistedJobID: nil, createdJobID: 7) == .adoptOntoParkedRow)
        }
        #expect(Recovery.staleCreateDisposition(rowOwnedByAttempt: true, rowStatus: .preparing,
                                                persistedJobID: nil, createdJobID: 7) == .leaveToCurrentOwner)
        #expect(Recovery.staleCreateDisposition(rowOwnedByAttempt: false, rowStatus: nil,
                                                persistedJobID: nil, createdJobID: 7) == .cancel)
    }

    /// `UserDelete` and `Claims`: every Plex prep row owes the cancel of its queue item, parked
    /// rows included (B28, D2); a handed-off row owes nothing.
    @Test("Delete owes the Plex optimize cancel for every prep status, and nothing after the hand-off")
    func deleteOwesPrepCancel() {
        for status in [DownloadStatus.queued, .preparing, .paused, .failed] {
            #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
                for: plexPrepRecord(status: status)) == Self.queueTitle)
        }
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(
            for: plexPrepRecord(status: .queued, resumeMode: .staticByteRange)) == nil)
    }

    /// The reducer events the model submits, in the lifecycles it submits them from.
    @Test("The prep events the model uses are legal where it uses them")
    func prepEventsAreLegal() {
        func life(_ from: DownloadLifecycle, _ event: DownloadLifecycleEvent) -> DownloadLifecycle? {
            R.reduce(DownloadLifecycleState(lifecycle: from), event,
                     facts: DownloadRowFacts(route: .plexPrep)).state?.lifecycle
        }
        // Emby: the seed (admitted), a reattach (serverPrep) and a recovery of a failed row.
        for from in [DownloadLifecycle.admitted, .serverPrep, .failed] {
            #expect(life(from, .prepReattached) == .serverPrep)
        }
        for from in [DownloadLifecycle.admitted, .serverPrep, .failed] {
            #expect(life(from, .prepFailed(.server)) == .failed)
        }
        #expect(life(.admitted, .pause(.user)) == .paused)
        #expect(life(.serverPrep, .pause(.user)) == .paused)
        #expect(life(.paused, .retry(.prepReattach)) == .admitted)
        #expect(life(.paused, .retry(.convertResume)) == .serverPrep)
        #expect(life(.failed, .retry(.convertResume)) == .serverPrep)
        // Plex hand-off: the prep row is `admitted` and its transfer starts.
        #expect(life(.admitted, .transferStarted) == .transferring)

        // Relaunch leaves a Plex prep row queued for the scanner and keeps a user pause.
        #expect(life(.admitted, .relaunchObserved) == .admitted)
        let paused = DownloadLifecycleState(
            lifecycle: .paused, history: DownloadAttemptHistory(pauseCause: .user))
        let relaunched = R.reduce(paused, .relaunchObserved, facts: DownloadRowFacts(route: .plexPrep))
        #expect(relaunched.state?.lifecycle == .paused)
        #expect(relaunched.state?.history.pauseCause == .user)
        // An Emby row keeps `serverPrep`, with or without a job.
        for hasJob in [true, false] {
            #expect(R.reduce(DownloadLifecycleState(lifecycle: .serverPrep), .relaunchObserved,
                             facts: DownloadRowFacts(route: .embyConvert(hasJobOrIdentity: hasJob)))
                .state?.lifecycle == .serverPrep)
        }
    }

    // MARK: - S1 (#478)

    /// `UserRetry`. A Plex optimize job is rendering. The prep row fails while the job runs on:
    /// three rejected credentials (`PlexOptimizePollHealthPolicy.failAuthDead`), or a create whose
    /// response was lost. Retry used to remove the row and its queue title with nothing recorded,
    /// and the new attempt created a second job. It now goes on polling the job, as Emby does, and
    /// replaces it only when it is proven unusable, after journaling any cancel still owed.
    @Test("S1: Retry of a failed Plex prep row does not abandon its running job without a durable cancel")
    func retryOfFailedPlexPrepKeepsOrCancelsItsJob() throws {
        typealias P = PlexPrepJobPolicy
        let failed = plexPrepRecord(status: .failed)
        #expect(DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(for: failed) == Self.queueTitle)

        // PlexReattach / PlexReplaces.
        for job in [P.Job.unfinished(itemID: 1), .unavailable] {
            #expect(P.retry(job: job, outputProvenMissing: false, createDispatchedAt: 0,
                            now: 1_000_000) == .reattach)
        }
        #expect(P.retry(job: .failed, outputProvenMissing: false, createDispatchedAt: 0,
                        now: 1_000_000) == .replace)
        #expect(P.replacementOwesCancel(job: .failed, createWasDispatched: true))
        #expect(P.replacementOwesCancel(job: .absent, createWasDispatched: true))
        #expect(R.reduce(DownloadLifecycleState(lifecycle: .failed), .retry(.prepReattach),
                         facts: DownloadRowFacts(route: .plexPrep)).state?.lifecycle == .admitted)

        // The app asks before it replaces, and journals before it removes the row.
        let branch = try #require(Self.appSource(
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager.swift",
            from: "    private func retryRecordAsync(",
            through: "context: \"retry_replace\""))
        let lookup = try #require(branch.range(of: "self.lookUpPlexPrepJob("))
        let reattach = try #require(branch.range(of: "self.resumePausedPlexServerPrep(record: record"))
        let journal = try #require(branch.range(of: "guard await self.journalReplacedPlexPrepJob("))
        let removal = try #require(branch.range(of: "self.removeAttempt(retryAttemptKey"))
        #expect(lookup.lowerBound < reattach.lowerBound)
        #expect(reattach.lowerBound < journal.lowerBound)
        #expect(journal.lowerBound < removal.lowerBound)
    }

    /// `Handoff`: a row that adopts another client's render journals the cancel of its own
    /// unfinished job before the write that turns it into a static download.
    @Test("S1: A hand-off that adopts another render journals the cancel of the row's own job first")
    func handoffJournalsItsUnusedJob() throws {
        let body = try #require(Self.appSource(
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager+PlexOptimize.swift",
            from: "    func startOptimizedPartDownload(", through: "\n    }\n"))
        let journal = try #require(body.range(of: "try await journalUnusedPlexPrepJob("))
        let commit = try #require(body.range(of: "try await replacePlexOptimizeRecord("))
        #expect(journal.lowerBound < commit.lowerBound)
    }

    private static func appSource(in relativePath: String, from: String, through: String) -> String? {
        RepositorySourceReader.range(in: relativePath, from: from, through: through)
    }
}
