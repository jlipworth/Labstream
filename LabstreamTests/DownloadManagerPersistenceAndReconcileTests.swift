#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

// MARK: - P6ContractTests

/// Green seam/contract coverage is deliberately separate from behavioral red pins.
@Suite(.downloadTestFiles)
struct P6ContractTests {
    @Test func pathLeaseLifetimeAndExactRelease() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let paths: Set<String> = ["body.part", "publication.mp4"]
        guard case .acquired(let first) = store.tryAcquirePathLease(for: key, relativePaths: paths, purpose: .append) else {
            Issue.record("first lease rejected"); return
        }
        #expect(await store.acquirePathLease(for: key, relativePaths: paths, purpose: .reconcile,
                                             deadline: .after(0)) == .timedOut)
        #expect(store.tryAcquirePathLease(for: key, relativePaths: paths, purpose: .artifact) == .busy)
        store.releasePathLease(first)
        guard case .acquired(let second) = store.tryAcquirePathLease(for: key, relativePaths: paths, purpose: .artifact) else {
            Issue.record("successor lease rejected"); return
        }
        store.releasePathLease(first) // stale completion must not release successor ownership
        #expect(store.tryAcquirePathLease(for: key, relativePaths: paths, purpose: .append) == .busy)
        #expect(store.tryAcquirePathLease(for: key, relativePaths: ["../unsafe"], purpose: .artifact) == .invalidPath)
        store.releasePathLease(second)
    }

}

// MARK: - P6ManagerPersistenceTests

@Suite("P6 lead manager pins", .downloadTestFiles, .serialized)
struct P6ManagerPersistenceTests {
    @Test("P6-pin-01 manager heartbeat survives a held index commit", arguments: [false, true], [false, true])
    func commitHeartbeat(fails: Bool, replace: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .paused)
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            if fails { throw CocoaError(.fileWriteUnknown) }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let pair = await MainActor.run {
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-fixture"))
            return (DownloadTestFiles.manager(appModel: model, store: store, session: session,
                                    registerForBackgroundEvents: false), session)
        }
        defer { hold.release.signal(); pair.1.invalidateInjectedSessionForTesting() }
        try #require(await pair.0.awaitStartupRecoveryForTesting())
        hold.arm()
        let action = Task { @MainActor in
            await pair.0.applyLifecycleEvent(.pause(.user), for: key, context: "p6_pin")
        }
        try #require(await p6Signal(hold.entered))
        var replacementSubmission: DownloadStore.SeedSubmission?
        if replace {
            let acknowledged = DispatchSemaphore(value: 0)
            let prior = store.currentPersistenceTicket()
            store.persistenceDidSubmitForP6Testing = { ticket in
                if ticket.revision > prior.revision { acknowledged.signal() }
            }
            let replacement = fixture.record("b", mode: .liveForwardOnly, filename: "replacement.mp4")
            replacementSubmission = store.submitAttemptOwnedRecord(replacement, attemptID: replacement.attemptID!, replacing: key.attemptID)
            try #require(await p6Signal(acknowledged))
            #expect(!store.ownsAttempt(key))
        }
        let heartbeat = P6HeldProgress()
        Task { @MainActor in heartbeat.acknowledge(hold) }
        let acknowledged = await heartbeat.wait()
        #expect(acknowledged)

        hold.release.signal()
        #expect(await action.value == (!fails && !replace))
        if let replacementSubmission {
            _ = await store.resolve(replacementSubmission, deadline: .after(2))
            let current = try #require(store.record(for: key.ratingKey))
            #expect(current.attemptID != key.attemptID)
            #expect(current.status == .downloading)
            let staleIdentity = OfflineDownloadRowActionIdentity(ratingKey: key.ratingKey, attemptID: key.attemptID)
            #expect(await MainActor.run { pair.0.currentRecord(for: staleIdentity) } == nil)
        }
    }

    @Test("P6-pin-01 amendment: lifecycle submission's stat does not block MainActor")
    func lifecycleStatHeartbeat() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .paused)
        _ = try fixture.working(initial, key)
        let hold = P6Hold()
        let store = fixture.store(filesystem: .init(before: { operation, _ in
            if operation == .stat { hold.hit() }
        }))
        let pair = await MainActor.run {
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            return (DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-stat")),
                                    store: store, session: session, registerForBackgroundEvents: false), session)
        }
        defer { hold.release.signal(); pair.1.invalidateInjectedSessionForTesting() }
        try #require(await pair.0.awaitStartupRecoveryForTesting())
        hold.arm()
        let observationDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread { _ = store.lifecycleFacts(for: key); observationDone.signal() }
        try #require(await p6Signal(hold.entered))
        let actionStarted = DispatchSemaphore(value: 0)
        let action = Task { @MainActor in
            actionStarted.signal()
            return await pair.0.applyLifecycleEvent(.pause(.user), for: key, context: "p6_stat")
        }
        try #require(await p6Signal(actionStarted))
        let heartbeat = P6HeldProgress()
        Task { @MainActor in heartbeat.acknowledge(hold) }
        let acknowledged = await heartbeat.wait()
        #expect(acknowledged)

        hold.release.signal()
        #expect(await action.value)
        try #require(await p6Signal(observationDone))
    }
    @Test("P6-pin-01 admission never grants an unproven request or revives a paused one", arguments: [false, true])
    func admissionCommitFence(fails: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .paused)
        let hold = P6Hold()
        let rejectWrites = Mutex(false)
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            if rejectWrites.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let granted = P6Acknowledgement<UUID>()
        let pair = await MainActor.run {
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            let manager = DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-admission")),
                store: store, session: session, registerForBackgroundEvents: false)
            manager.setQueuePausedForTesting(false)
            manager.admissionStartDidResolveForTesting = { granted.signal($0) }
            return (manager, session)
        }
        defer { hold.release.signal(); pair.1.invalidateInjectedSessionForTesting() }
        try #require(await pair.0.awaitStartupRecoveryForTesting())
        rejectWrites.withLock { $0 = fails }
        hold.arm()
        let record = try #require(store.record(for: key))
        #expect(await MainActor.run { pair.0.requestAdmission(for: record, origin: .user) })
        try #require(await p6Signal(hold.entered))
        await MainActor.run {
            pair.0.pumpAdmission()
            #expect(pair.0.admission.supervised[key.ratingKey] == nil)
            #expect(!pair.0.admissionHasRoom(for: key.ratingKey, lane: .staticFile))
            #expect(!pair.1.isTrackingTransfer(ratingKey: key.ratingKey))
            if !fails {
                #expect(pair.0.pause(.init(ratingKey: key.ratingKey, attemptID: key.attemptID)))
            }
        }
        hold.release.signal()
        await pair.0.drainManagerOperationsForTesting()
        await MainActor.run {
            pair.0.pumpAdmission()
            #expect(pair.0.admission.supervised[key.ratingKey] == nil)
            #expect(!pair.1.isTrackingTransfer(ratingKey: key.ratingKey))
        }

        // Admission A4. A later flush can commit the dirty full snapshot after the
        // manager has finished handling the failed write. No new Resume is needed.
        guard fails else { return }
        let ticket = store.currentPersistenceTicket()
        rejectWrites.withLock { $0 = false }
        guard case .committed(let revision) = await store.flushPersistence(through: ticket, timeout: 2) else {
            Issue.record("Expected the dirty admission request to commit on retry")
            return
        }
        try #require(revision >= ticket.revision)
        try #require(store.record(for: key)?.admissionIntent == .retryRequested)
        try #require(fixture.store().record(for: key)?.admissionIntent == .retryRequested)
        // The grant must happen without a second tap, pump or foreground event.
        #expect(await granted.wait(seconds: 8) != nil)
        #expect(await pair.0.admissionPersistenceProofs[key] == nil)
    }

    @MainActor
    @Test("Resume All retries a dirty request until the writer recovers without another flush")
    func resumeAllRetriesDirtyRequest() async throws {
        let fixture = try P6Fixture()
        let key = try fixture.seed(fixture.store(), status: .paused)
        let failuresLeft = Mutex(0)
        let success = P6Hold()
        let store = fixture.store(index: .init { data, url in
            let fail = failuresLeft.withLock { remaining in
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
            if fail { throw CocoaError(.fileWriteUnknown) }
            success.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { success.release.signal(); session.invalidateInjectedSessionForTesting() }
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "resume-all")),
            store: store, session: session, registerForBackgroundEvents: false)
        manager.setQueuePausedForTesting(true)
        try #require(await manager.awaitStartupRecoveryForTesting())
        let granted = P6Acknowledgement<UUID>()
        manager.admissionStartDidResolveForTesting = { granted.signal($0) }
        // Submission and the first flush may each start a writer. Fail at least one recheck too.
        failuresLeft.withLock { $0 = 3 }
        success.arm()
        manager.resumeQueue()
        await manager.drainManagerOperationsForTesting()
        try #require(await success.acknowledgement.wait(seconds: 15) == true)
        #expect(success.isHeld)
        #expect(manager.admissionPersistenceProofs[key]?.retry != nil)
        #expect(store.record(for: key)?.admissionIntent == .retryRequested)
        #expect(fixture.store().record(for: key)?.admissionIntent == nil)
        manager.pumpAdmission()
        #expect(manager.admission.supervised[key.ratingKey] == nil)
        #expect(!manager.admissionHasRoom(for: key.ratingKey, lane: .staticFile))
        success.release.signal()
        #expect(await granted.wait(seconds: 5) != nil)
        #expect(manager.admissionPersistenceProofs[key] == nil)
    }

    enum AfterAdmissionTimeout: CaseIterable {
        case unchanged, pause, delete, newRequest, newAttempt, withdrawn
    }

    @MainActor
    @Test("Only the current request can earn a queue-pause exemption after an expired write",
          arguments: AfterAdmissionTimeout.allCases)
    func timedOutAdmissionIsFenced(action: AfterAdmissionTimeout) async throws {
        let fixture = try P6Fixture()
        let key = try fixture.seed(fixture.store(), status: .paused)
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "admission-timeout")),
            store: store, session: session, registerForBackgroundEvents: false)
        manager.setQueuePausedForTesting(true)
        try #require(await manager.awaitStartupRecoveryForTesting())
        let granted = P6Acknowledgement<UUID>()
        var grants = 0
        manager.admissionStartDidResolveForTesting = { grants += 1; granted.signal($0) }
        let identity = OfflineDownloadRowActionIdentity(ratingKey: key.ratingKey, attemptID: key.attemptID)
        hold.arm()
        manager.admissionProofDeadlineForTesting = .after(0)
        // Take the public row action down the waiting path, then let only its proof block it.
        manager.seasonPlanCommitsInFlight = 1
        try #require(manager.retry(identity))
        manager.seasonPlanCommitsInFlight = 0
        try #require(await p6Signal(hold.entered))
        await manager.drainManagerOperationsForTesting()
        let retry = try #require(manager.admissionPersistenceProofs[key]?.retry)
        manager.admissionProofDeadlineForTesting = nil
        #expect(!manager.admissionHasRoom(for: key.ratingKey, lane: .staticFile, exemptFromQueuePause: true))
        #expect(!manager.admission.isExempt(key.ratingKey))
        var replacement: DownloadStore.SeedSubmission?
        switch action {
        case .unchanged: break
        case .pause: try #require(manager.pause(identity))
        case .delete: try #require(manager.delete(identity))
        case .newRequest:
            // Same attempt, same lifecycle and same ticket, but no user exemption this time.
            let waiting = try #require(store.record(for: key))
            try #require(manager.requestAdmission(for: waiting, origin: .automatic))
        case .newAttempt:
            let newer = fixture.record("b", status: .paused, filename: "new.mp4")
            let submitted = P6Acknowledgement<Bool>()
            store.persistenceDidSubmitForP6Testing = { _ in submitted.signal(true) }
            replacement = store.submitAttemptOwnedRecord(newer, attemptID: try #require(newer.attemptID),
                                                         replacing: key.attemptID)
            try #require(await submitted.wait(seconds: 5) == true)
            try #require(!store.ownsAttempt(key))
        case .withdrawn:
            // A store-side transition changes the lifecycle history without a manager fence.
            guard case .accepted = store.submitLifecycleEvent(.admissionWithdrawn, for: key) else {
                Issue.record("Could not withdraw waiting intent")
                return
            }
        }
        manager.pumpAdmission()
        #expect(hold.isHeld)
        #expect(manager.admission.supervised[key.ratingKey] == nil)
        hold.release.signal()
        if let replacement { _ = await store.resolve(replacement, deadline: .after(5)) }
        try #require(await p6AwaitTask(retry))
        await manager.drainManagerOperationsForTesting()
        if action == .unchanged {
            #expect(await granted.wait(seconds: 5) != nil)
            #expect(grants == 1)
        } else {
            manager.pumpAdmission()
            #expect(grants == 0)
            #expect(!manager.admission.isExempt(key.ratingKey))
            #expect(manager.admission.supervised[key.ratingKey] == nil)
            #expect(!session.isTrackingTransfer(ratingKey: key.ratingKey))
            if action == .newRequest {
                #expect(manager.admission.requestStates[key.ratingKey]?.origin == .automatic)
            } else {
                #expect(manager.admission.requestStates[key.ratingKey] == nil)
            }
        }
        #expect(manager.admissionPersistenceProofs[key] == nil)
    }

    enum LaunchWrite: CaseIterable {
        case failure, lateCommit, lateFailure
    }

    /// Admission A5. The index has already loaded when the launch repair loses its proof.
    @MainActor
    @Test("Launch reconciliation waits for late writes and recovers automatically after a failure",
          arguments: LaunchWrite.allCases)
    func launchReconcileCanRecover(write: LaunchWrite) async throws {
        let expires = write != .failure
        let fixture = try P6Fixture()
        let key = try fixture.seed(fixture.store())
        let hold = P6Hold()
        let rejectWrites = Mutex(write != .lateCommit)
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            let fail = rejectWrites.withLock { reject in
                defer { if write == .lateFailure { reject = false } }
                return reject
            }
            if fail { throw CocoaError(.fileWriteUnknown) }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        defer { rejectWrites.withLock { $0 = false }; hold.release.signal() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        if expires { hold.arm() }
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "launch-reconcile")),
            store: store, session: session, registerForBackgroundEvents: false)
        manager.setQueuePausedForTesting(true)
        if expires { manager.admissionProofDeadlineForTesting = .after(0) }
        let firstWait = P6Acknowledgement<Bool>()
        var passes = 0
        var foregroundListings = 0
        manager.initialReconcileDidResolveForTesting = { result in
            passes += 1
            if expires { firstWait.signal(result == nil) }
            else if case .failed? = result { firstWait.signal(true) }
            else { firstWait.signal(false) }
        }
        manager.foregroundSnapshotDidFinishForTesting = { foregroundListings += 1 }
        try #require(await firstWait.wait(seconds: 5) == true)
        if expires { try #require(await p6Signal(hold.entered)) }
        try #require(store.record(for: key)?.status == .failed)
        try #require(manager.startupRecoveryState == .ready)
        manager.admissionProofDeadlineForTesting = nil
        for _ in 0..<3 {
            manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
            manager.retryDownloadStartupRecovery()
            manager.pumpAdmission()
        }
        #expect(passes == 1)
        #expect(foregroundListings == 0)
        #expect(!manager.admission.recoveryComplete)
        #expect(!manager.admissionHasRoom(for: key.ratingKey, lane: .staticFile, exemptFromQueuePause: true))
        #expect(!session.isTrackingTransfer(ratingKey: key.ratingKey))
        if expires { #expect(hold.isHeld) }
        let granted = P6Acknowledgement<UUID>()
        var grants = 0
        manager.admissionStartDidResolveForTesting = { grants += 1; granted.signal($0) }
        if write == .failure {
            // A new request can commit before the launch retry. Its own proof clearing
            // must not bypass the launch gate or require a second tap when the gate opens.
            rejectWrites.withLock { $0 = false }
            manager.resumeQueue()
            try #require(store.record(for: key)?.admissionIntent == .retryRequested)
            await manager.drainManagerOperationsForTesting()
            #expect(manager.admissionPersistenceProofs[key] == nil)
            if !manager.admission.recoveryComplete {
                manager.pumpAdmission()
                #expect(manager.admission.supervised[key.ratingKey] == nil)
                #expect(grants == 0)
            }
        }
        hold.release.signal()

        // An expired wait may still succeed. A failed write needs a dirty flush and
        // an up-to-date task listing, including when the failure itself arrives late.
        try #require(await manager.awaitStartupRecoveryForTesting())
        #expect(passes == (write == .lateCommit ? 1 : 2))
        #expect(manager.startupActivationSubmissionCountForTesting == 1)
        #expect(manager.admission.recoveryComplete)
        if write == .failure {
            try #require(await granted.wait(seconds: 8) != nil)
        } else {
            #expect(fixture.store().record(for: key)?.status == .failed)
            #expect(manager.admissionHasRoom(for: key.ratingKey, lane: .staticFile, exemptFromQueuePause: true))
        }

        let foreground = P6Acknowledgement<Bool>()
        manager.foregroundRecoveryDidResolveForTesting = { foreground.signal($0) }
        for _ in 0..<3 { manager.noteAppSceneRecovery(.aggregateSceneBecameActive) }
        try #require(await foreground.wait(seconds: 10) == true)
        #expect(foregroundListings == 1)
        #expect(passes == (write == .lateCommit ? 1 : 2))
        if write != .failure {
            manager.setQueuePausedForTesting(false)
            let record = try #require(store.record(for: key))
            try #require(manager.requestAdmission(for: record, origin: .user))
            #expect(await granted.wait(seconds: 8) != nil)
        }
        #expect(grants == 1)
        #expect(manager.admissionPersistenceProofs[key] == nil)
    }
}

// MARK: - P6ManagerReworkTests

@Suite("P6 store and manager review pins", .downloadTestFiles, .serialized)
struct P6ManagerReworkTests {
    @Test("Startup normalization leaves MainActor responsive and transport dormant", arguments: [false, true])
    func initializationHeartbeat(fails: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        var record = fixture.record(status: .complete)
        record.metadata?.posterRelativePath = "fixture.poster.jpg"
        try Data([1]).write(to: record.localURL)
        try #require(initial.createAttemptOwnedRecord(record, attemptID: record.attemptID!) == .committed(
            DownloadAttemptKey(ratingKey: record.ratingKey, attemptID: record.attemptID!)))
        let index = fixture.directory.appendingPathComponent("index.json")
        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var rows = try #require(root["rows"] as? [[String: Any]])
        var metadata = try #require(rows[0]["metadata"] as? [String: Any])
        metadata.removeValue(forKey: "sideAssetBundleOwner")
        rows[0]["metadata"] = metadata
        root["rows"] = rows
        try JSONSerialization.data(withJSONObject: root).write(to: index)
        let hold = P6Hold()
        hold.arm()
        defer { hold.release.signal() }
        let construction = Task { @MainActor in
            let store = DownloadTestFiles.store(baseDirectory: fixture.directory, indexPersistence: .init { data, url in
                hold.hit()
                if fails { throw CocoaError(.fileWriteUnknown) }
                try DownloadIndexFileCommitter().commit(data, to: url)
            }, startupOnWorker: true)
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            let manager = DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-startup")),
                store: store, session: session, registerForBackgroundEvents: false)
            return (manager, session)
        }
        try #require(await hold.acknowledgement.wait(seconds: 30) == true)
        let heartbeat = P6HeldProgress()
        let inspection = Task { @MainActor in
            let (manager, session) = await construction.value
            #expect(manager.startupRecoveryState == .preparing)
            #expect(!manager.admission.recoveryComplete)
            #expect(!session.startupAdmissionIsActiveForTesting)
            #expect(manager.startupActivationSubmissionCountForTesting == 0)
            heartbeat.acknowledge(hold)
        }
        #expect(await heartbeat.wait())
        hold.release.signal()
        let (manager, session) = await construction.value
        defer { session.invalidateInjectedSessionForTesting() }
        await inspection.value
        let recovered = await manager.awaitStartupRecoveryForTesting()
        #expect(recovered == !fails)
        await MainActor.run {
            if fails {
                guard case .blocked = manager.startupRecoveryState else { Issue.record("failed normalization admitted transport"); return }
                #expect(!session.startupAdmissionIsActiveForTesting)
                #expect(!manager.admission.recoveryComplete)
            } else {
                #expect(manager.startupRecoveryState == .ready)
                #expect(manager.admission.recoveryComplete)
                #expect(manager.store.metadata(for: record.ratingKey)?.sideAssetBundleOwner != nil)
            }
        }
    }

    private func embyRecoveryRecord(_ fixture: P6Fixture, suffix: String, status: DownloadStatus,
                                    ambiguous: Bool = true) -> DownloadRecord {
        var record = fixture.record(suffix, status: status,
            mode: .serverPrepThenStatic, ratingKey: "emby:review-\(suffix)", filename: "\(suffix).mp4")
        record.metadata?.backendKind = .emby
        record.metadata?.backendBaseURLString = "https://emby.invalid"
        record.metadata?.backendServerID = "fixture-server"
        record.metadata?.backendUserID = "fixture-user"
        record.metadata?.downloadLane = .optimize
        guard ambiguous else { return record }
        record.metadata?.embyConvertJobBaselineIDs = [1]
        record.metadata?.embyConvertRecoveryFingerprint = .init(itemId: suffix, quality: "Custom",
            profile: "fixture", bitrate: 4_000_000, userId: "fixture-user")
        record.metadata?.embyConvertRecoveryStartedAtEpochSeconds = Date().timeIntervalSince1970
        record.metadata?.embyConvertRecoveryPhase = .dispatchAmbiguous
        return record
    }

    @MainActor
    private func configureEmby(_ model: AppModel) {
        model.embyServerBaseURL = URL(string: "https://emby.invalid")!
        model.embyAccessToken = "fixture-token"
        model.embyUserID = "fixture-user"
        model.embyServerID = "fixture-server"
    }

    /// Prep P1. A detached row is visible to the pump before its scanner runs.
    /// Supply that snapshot directly, without scheduling a real server poll.
    @MainActor
    @Test("A submitted Convert job with no local poller still counts toward the server cap")
    func detachedPrepRowStillCountsAgainstItsServer() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        var row = embyRecoveryRecord(f.files, suffix: "submitted", status: .preparing, ambiguous: false)
        row.metadata?.embyConvertJobID = 3
        row.lifecycle = .serverPrep
        try #require(!f.manager.hasRegisteredServerPrepPoller(ratingKey: row.ratingKey))
        let occupants = f.manager.admissionOccupants([row])
        withKnownIssue("Prep P1: the detached job is invisible while its poller is absent") {
            #expect(occupants.contains { $0.id == row.ratingKey && $0.lane == .serverPreparation })
        }
        await f.finish()
    }

    /// Prep P1. The launch scan can suspend on the first candidate's repair while
    /// later rows already have server jobs. Keep the session available throughout.
    @MainActor
    @Test("An unfinished Emby launch scan counts submitted jobs before granting new work")
    func embyLaunchCountsSubmittedJobs() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let cap = DownloadAdmissionLimits.maximumServerPreparationsPerServer
        let first = embyRecoveryRecord(fixture, suffix: "a", status: .failed)
        var records = [first]
        for index in 1...cap {
            var row = embyRecoveryRecord(fixture, suffix: "b\(index)", status: .preparing, ambiguous: false)
            row.metadata?.embyConvertJobID = index
            records.append(row)
        }
        let next = embyRecoveryRecord(fixture, suffix: "c", status: .paused, ambiguous: false)
        records.append(next)
        for record in records {
            let key = DownloadAttemptKey(ratingKey: record.ratingKey, attemptID: record.attemptID!)
            try #require(await initial.createAttemptOwnedRecordAsync(record, attemptID: key.attemptID) == .committed(key))
        }

        let pending = DownloadAttemptKey(ratingKey: next.ratingKey, attemptID: try #require(next.attemptID))
        guard case .accepted = initial.submitLifecycleEvent(.admissionRequested(.seasonPlanned), for: pending),
              case .committed = await initial.flushPersistence(timeout: 5) else {
            Issue.record("Could not persist the next planned episode")
            return
        }
        let hold = P6Hold()
        // These records need no normalization or launch repair. The first write
        // after opening the store promotes the failed candidate into recovery.
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        hold.arm()
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-emby-launch"))
        configureEmby(model)
        let manager = DownloadTestFiles.manager(appModel: model, store: store, session: session,
                                                registerForBackgroundEvents: false)
        manager.setQueuePausedForTesting(false)
        try #require(await hold.acknowledgement.wait(seconds: 5) == true)
        try #require(hold.isHeld)
        try #require(store.record(for: first.ratingKey)?.lifecycle == .serverPrep)
        try #require(store.records.filter { $0.metadata?.embyConvertJobID != nil }.count == cap)
        try #require(manager.admissionLane(for: next) == .serverPreparation)
        try #require(manager.admissionServerKey(for: next) == manager.admissionServerKey(for: records[1]))
        manager.pumpAdmission()
        withKnownIssue("#613: the initial Emby scan is still resolving its first candidate") {
            #expect(manager.admission.supervised[next.ratingKey] == nil)
        }
        // Fence every candidate before the held repair returns. No request reaches a server.
        for record in records {
            _ = manager.pause(.init(ratingKey: record.ratingKey, attemptID: record.attemptID))
        }
        hold.release.signal()
        await manager.drainManagerOperationsForTesting()
        _ = await store.flushPersistence(timeout: 5)
    }

    @Test("Pause of later Emby candidate survives an earlier candidate's held recovery commit")
    func pauseLaterRecoveryCandidate() async throws {
        let fixture = try P6Fixture()
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let (manager, session) = await MainActor.run {
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "p6-recovery"))
            let manager = DownloadTestFiles.manager(appModel: model, store: store, session: session, registerForBackgroundEvents: false)
            manager.setQueuePausedForTesting(true)
            return (manager, session)
        }
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        try #require(await manager.awaitStartupRecoveryForTesting())
        var keys: [DownloadAttemptKey] = []
        for suffix in ["a", "b"] {
            let record = embyRecoveryRecord(fixture, suffix: suffix, status: suffix == "a" ? .failed : .preparing)
            let key = DownloadAttemptKey(ratingKey: record.ratingKey, attemptID: record.attemptID!)
            try #require(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
            keys.append(key)
        }
        await configureEmby(manager.appModel)
        hold.arm()
        let recovery = Task { @MainActor in await manager.resumePendingEmbyConvertDownloadsAsync() }
        try #require(await p6Signal(hold.entered))
        let later = keys[1]
        await MainActor.run {
            #expect(manager.pause(.init(ratingKey: later.ratingKey, attemptID: later.attemptID)))
            // Free the single prep slot while A's commit is held, so capacity cannot mask a
            // stale B snapshot. A's own continuation is independently fenced by its pause.
            #expect(manager.pause(.init(ratingKey: keys[0].ratingKey, attemptID: keys[0].attemptID)))
        }
        #expect(store.lifecycleState(for: later)?.lifecycle == .paused)
        hold.release.signal()
        await recovery.value
        await manager.drainManagerOperationsForTesting()
        await MainActor.run {
            #expect(store.lifecycleState(for: later)?.lifecycle == .paused)
            #expect(!manager.activeJobs.contains(later.ratingKey))
            #expect(!manager.hasRegisteredServerPrepPoller(ratingKey: later.ratingKey))
            _ = manager.pause(.init(ratingKey: keys[0].ratingKey, attemptID: keys[0].attemptID))
        }
        await manager.drainManagerOperationsForTesting()
        _ = await store.flushPersistence(timeout: 2)
        await store.drainArtifactWorkerForP6Testing()
    }
}

// MARK: - P6ReconcileCleanupTests

@Suite("P6 lead reconcile pins", .downloadTestFiles, .serialized)
struct P6ReconcileCleanupTests {
    @Test("P6-pin-05 interrupted forward-only cleanup retires durable resume authority")
    func clearResumeAuthority() throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly)
        // A legacy/non-resumable row may still have a blob left by an earlier transport.
        let blob = fixture.directory.appendingPathComponent("fixture.resume")
        try Data([7, 8]).write(to: blob)
        #expect(store.updateMetadata(for: key) { $0.resumeDataRelativePath = blob.lastPathComponent } == .applied)
        store.reconcile(liveRatingKeys: [], snapshotRatingKeys: [key.ratingKey])
        #expect(!FileManager.default.fileExists(atPath: blob.path))
        let reloaded = fixture.store()
        #expect(reloaded.record(for: key)?.metadata?.resumeDataRelativePath == nil)

    }

    @Test("P6-pin-05 cleanup failure conserves authority and cleanup does not lock unrelated lookups")
    func heldCleanupAndFailure() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, mode: .liveForwardOnly)
        let blob = fixture.directory.appendingPathComponent("fixture.resume")
        try Data([7]).write(to: blob)
        #expect(initial.updateMetadata(for: key) { $0.resumeDataRelativePath = blob.lastPathComponent } == .applied)
        let hold = P6Hold()
        let store = fixture.store(filesystem: .init(
            before: { operation, _ in if operation == .remove { hold.hit() } },
            remove: { _, _ in throw CocoaError(.fileWriteUnknown) }))
        let done = DispatchSemaphore(value: 0)
        defer { hold.release.signal() }
        hold.arm()
        Thread.detachNewThread { store.reconcile(liveRatingKeys: [], snapshotRatingKeys: [key.ratingKey]); done.signal() }
        try #require(await p6Signal(hold.entered))
        try await p6ExpectReadableWhileHeld(store, key: key, hold: hold)
        try #require(await p6Signal(done))
        #expect(store.record(for: key)?.metadata?.resumeDataRelativePath == blob.lastPathComponent)
        #expect(try Data(contentsOf: blob) == Data([7]))
    }

    @Test("P6-pin-05 a second row's reference prevents resume cleanup")
    func crossRowReference() throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly)
        let blob = fixture.directory.appendingPathComponent("shared.resume")
        try Data([3]).write(to: blob)
        #expect(store.updateMetadata(for: key) { $0.resumeDataRelativePath = blob.lastPathComponent } == .applied)
        var second = fixture.record("other", status: .paused, ratingKey: "plex:other")
        second.metadata?.resumeDataRelativePath = blob.lastPathComponent
        #expect(store.createAttemptOwnedRecord(second, attemptID: second.attemptID!)
                == .committed(.init(ratingKey: second.ratingKey, attemptID: second.attemptID!)))
        store.reconcile(liveRatingKeys: [], snapshotRatingKeys: [key.ratingKey])
        #expect(FileManager.default.fileExists(atPath: blob.path))

    }
}

// MARK: - P6ReviewRegressionTests

@Suite("P6 review regression pins", .downloadTestFiles, .serialized)
struct P6ReviewRegressionTests {
    @Test("cleanup journal failure and a held write leave MainActor responsive", arguments: [false, true])
    func cleanupRecoveryHeartbeat(relaunch: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        var row = fixture.record(status: .failed, mode: .serverPrepThenStatic, ratingKey: "emby:fixture")
        row.metadata?.backendKind = .emby
        row.metadata?.backendBaseURLString = "https://example.invalid"
        row.metadata?.backendServerID = "fixture-server"
        row.metadata?.backendUserID = "fixture-user"
        row.metadata?.playSessionID = "fixture-session"
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: row.attemptID!)
        try #require(initial.createAttemptOwnedRecord(row, attemptID: key.attemptID) == .committed(key))
        let intent = try #require(DurableDownloadCleanupIntent(
            attemptKey: key, backend: .emby,
            server: .init(baseURL: URL(string: "https://example.invalid")!, serverID: "fixture-server", userID: "fixture-user")!,
            operation: .activeEncoding(playSessionID: "fixture-session")))
        if relaunch { try #require(initial.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied) }
        let hold = P6Hold()
        let journalEntered = P6Acknowledgement<Bool>()
        let journal = DownloadCleanupIntentJournal(directory: fixture.directory, persistence: .init(
            read: DownloadCleanupIntentJournal.Persistence.live.read,
            encode: { try JSONEncoder().encode($0) },
            commit: { _, _ in
                journalEntered.signal(true)
                // After a relaunch the pending mark is already on disk and is not written again
                // (#393), so the journal is the write to hold.
                if relaunch { hold.hit() }
                throw CocoaError(.fileWriteUnknown)
            }))
        let store = fixture.store(index: .init { data, url in
            if !relaunch { hold.hit() }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let pair = await MainActor.run {
            let session = BackgroundDownloadSession(store: store, protocolClasses: [])
            return (DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "cleanup-pin")),
                store: store, session: session, cleanupIntentJournal: journal, registerForBackgroundEvents: false), session)
        }
        DownloadTestFiles.onCleanup { await pair.0.drainManagerOperationsForTesting() }
        defer { hold.release.signal(); pair.1.invalidateInjectedSessionForTesting() }
        if relaunch {
            // Initial recovery can beat test arming; explicitly repeat the same production sweep.
            try #require(await pair.0.awaitStartupRecoveryForTesting())
        }
        hold.arm()
        Task { @MainActor in
            if relaunch { pair.0.teardownOrphanedEncodersOnLaunch() }
            else { pair.0.delete(ratingKey: key.ratingKey) }
        }
        try #require(await journalEntered.wait(seconds: 30) == true)
        try #require(await hold.acknowledgement.wait(seconds: 30) == true)
        let heartbeat = P6HeldProgress()
        Task { @MainActor in heartbeat.acknowledge(hold) }
        #expect(await heartbeat.wait())
        #expect(store.isDeletionPending(for: key))
        hold.release.signal()
    }

    @Test("startup completing after wake expiry cannot authorize probes or refill")
    func lateStartupRespectsExpiredWake() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .unverified)
        try Data([1, 2, 3]).write(to: initial.record(for: key)!.localURL)
        let hold = P6Hold()
        hold.arm()
        let store = DownloadTestFiles.store(baseDirectory: fixture.directory, startupOnWorker: true,
            startupRepairWillBegin: { hold.hit() })
        defer { hold.release.signal() }
        try #require(await hold.acknowledgement.wait(seconds: 30) == true)
        let clock = P6WakeClock()
        let fired = Mutex(0)
        let handlerDelivered = DispatchSemaphore(value: 0)
        let refills = Mutex(0)
        let activationDecision = P6Acknowledgement<Bool>()
        let pair = await MainActor.run {
            let registry = BackgroundDownloadCompletionRegistry(clockHooks: clock.hooks)
            registry.store(identifier: BackgroundDownloadSession.identifier) { fired.withLock { $0 += 1 }; handlerDelivered.signal() }
            let session = BackgroundDownloadSession(store: store, protocolClasses: [], wakeClockHooks: clock.hooks,
                releaseBackgroundCompletion: { registry.fireCompletions(in: $0) })
            let manager = DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "late-startup")),
                store: store, session: session, backgroundCompletionRegistry: registry)
            manager.startupActivationDecisionForTesting = { activationDecision.signal(true) }
            return (manager, session)
        }
        defer { pair.1.invalidateInjectedSessionForTesting() }
        try clock.requireWakeTimers()
        clock.advance(to: 26)
        try #require(await p6Signal(handlerDelivered))
        #expect(fired.withLock { $0 } == 1)
        hold.release.signal()
        let submission = try #require(store.initialStartupSubmission)
        guard case .observed(.current) = await store.resolve(submission, deadline: .after(2)) else {
            Issue.record("startup repair did not complete"); return
        }
        // Join the manager's initial repair waiter and deferred activation turn by observing
        // startup submission; expiry must keep transport dormant even after repair is durable.
        try #require(await activationDecision.wait(seconds: 30) == true)
        await MainActor.run {
            #expect(!pair.1.startupAdmissionIsActiveForTesting)
            #expect(pair.0.startupActivationSubmissionCountForTesting == 0)
        }
        #expect(pair.1.revalidateCompletedDownload(ratingKey: key.ratingKey, validationLabel: "late_startup") == .deferredForBackgroundWake)
        let refillRow = fixture.record("refill", ratingKey: "plex:refill", filename: "refill.mp4")
        let refillKey = DownloadAttemptKey(ratingKey: refillRow.ratingKey, attemptID: refillRow.attemptID!)
        try #require(store.createAttemptOwnedRecord(refillRow, attemptID: refillKey.attemptID) == .committed(refillKey))
        try #require(store.attemptWorkingFileURL(for: refillKey) != nil)
        pair.1.onRangeRequestNeeded = { _, _, _ in refills.withLock { $0 += 1 } }
        pair.1.continueRangeAfterBodyForTesting(refillKey, partialSize: 3)
        #expect(refills.withLock { $0 } == 0)
        await MainActor.run { pair.0.noteAppSceneRecovery(.aggregateSceneBecameActive) }
        try #require(await pair.0.awaitStartupRecoveryForTesting())
        pair.1.continueRangeAfterBodyForTesting(refillKey, partialSize: 3)
        #expect(refills.withLock { $0 } == 1)
    }
}

// MARK: - RuntimeLifecycleCoordinatorTests

@Suite("Runtime lifecycle coordinator")
@MainActor
struct RuntimeLifecycleCoordinatorTests {
    @Test
    func duplicateAggregateEventsProduceOneTypedRecoveryEdge() {
        var reasons: [DownloadRecoveryReason] = []
        var flushCount = 0
        let coordinator = RuntimeLifecycleCoordinator(
            requestDownloadRecovery: { reasons.append($0) },
            flushBestEffortState: { flushCount += 1 }
        )

        coordinator.aggregateSceneActivityChanged(isActive: true)
        coordinator.aggregateSceneActivityChanged(isActive: true)
        coordinator.aggregateSceneActivityChanged(isActive: false)
        coordinator.aggregateSceneActivityChanged(isActive: false)

        #expect(reasons == [.aggregateSceneBecameActive, .aggregateSceneBecameInactive])
        #expect(flushCount == 1)
    }

    @Test
    func typedReasonsPreserveManagerScenePhaseLabels() {
        #expect(DownloadRecoveryReason.aggregateSceneBecameActive.scenePhaseLabel == "active")
        #expect(DownloadRecoveryReason.aggregateSceneBecameInactive.scenePhaseLabel == "inactive")
    }
}
#endif
