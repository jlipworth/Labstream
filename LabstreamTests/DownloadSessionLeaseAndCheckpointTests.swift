#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

// MARK: - P6ArtifactRetryTests

@Suite(.downloadTestFiles)
struct P6ArtifactRetryTests {
    @Test("P6-pin-11 600 explicit failures of one durable head use bounded bookkeeping")
    func failedHeadGrowth() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        let live = DownloadArtifactFilesystem.live
        let store = DownloadTestFiles.store(baseDirectory: fixture.directory, artifactFilesystem: .init(
            writeAuthArtifact: { _, _, _ in throw CocoaError(.fileWriteUnknown) },
            removeItem: live.removeItem, fileExists: live.fileExists))
        let submission = store.submitResumeData(for: key, Data([1]))
        guard case .accepted(let first) = submission else { Issue.record("first head rejected"); return }
        guard case .failed(.artifact) = await store.resolveArtifact(first, deadline: .after(30)) else { Issue.record("first head did not fail"); return }
        // Every retry is the real recovery dispatcher for the SAME durable intent; no successor
        // is appended and the head never succeeds. Its prepared recipe remains on disk.
        for _ in 2...600 {
            let retry = try #require(store.recoverArtifactTicketsForP6Testing().first { $0.intentID == first.intentID })
            #expect(retry.intentID == first.intentID)
            guard case .failed(.artifact) = await store.resolveArtifact(retry, deadline: .after(30)) else { Issue.record("retry did not fail"); return }
        }
        let counts = store.artifactEntryCountsForP6Testing
        #expect(counts.live <= 1)

        #expect(counts.retired <= 512)
        let index = try Data(contentsOf: fixture.directory.appendingPathComponent("index.json"))
        #expect(String(decoding: index, as: UTF8.self).contains(first.intentID.uuidString))
    }

    @Test("P6-pin-02 amendment: registered exact waiter survives the 512 retirement cap")
    func registeredWaiterRetention() async throws {
        let hold = P6Hold()
        let coordinator = DownloadArtifactLifecycleCoordinator(resolutionWillRead: { _ in hold.hit() })
        let key = DownloadAttemptKey(ratingKey: "plex:fixture", attemptID: .generated())
        let first = coordinator.register(key: key, generation: 1, intentID: UUID(), preparedRevision: .init(revision: 1))
        coordinator.failArtifact(first, errorType: "Original")
        hold.arm()
        defer { hold.release.signal() }
        // Synchronous coordinator waits belong on a dedicated thread, never the cooperative
        // executor whose scheduling this test is trying to observe.
        let resultAcknowledgement = P6Acknowledgement<DownloadArtifactLifecycleCoordinator.FlushResult>()
        Thread.detachNewThread { resultAcknowledgement.signal(coordinator.waitSynchronously(for: first)) }
        try #require(await hold.acknowledgement.wait(seconds: 30) == true)
        coordinator.abandonIntent(first.intentID)
        for round in 2...601 {
            let ticket = coordinator.register(key: key, generation: 1, intentID: UUID(), preparedRevision: .init(revision: UInt64(round)))
            coordinator.failArtifact(ticket, errorType: "Other")
            coordinator.abandonIntent(ticket.intentID)
        }
        #expect(coordinator.retiredFailureCountForTesting == 512)
        hold.release.signal()
        let result = await resultAcknowledgement.wait(seconds: 30)
        #expect(result == .failed(.artifact(errorType: "Original")))

    }

    @Test("P6-pin-11 an unrelated successful index commit does not retry a failed artifact head")
    func unrelatedCommitDoesNotRetry() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        let attempts = Mutex(0)
        let filesystem = DownloadArtifactFilesystem(
            writeAuthArtifact: { _, _, _ in attempts.withLock { $0 += 1 }; throw CocoaError(.fileWriteUnknown) },
            removeItem: DownloadArtifactFilesystem.live.removeItem,
            fileExists: DownloadArtifactFilesystem.live.fileExists)
        let store = DownloadTestFiles.store(baseDirectory: fixture.directory, artifactFilesystem: filesystem)
        let submission = store.submitResumeData(for: key, Data([1]))
        guard case .artifactWriteFailed = await store.resolve(submission, deadline: .after(30)) else { Issue.record("head did not fail"); return }
        let before = attempts.withLock { $0 }
        let other = fixture.record("other", status: .paused, ratingKey: "plex:other")
        _ = store.createAttemptOwnedRecord(other, attemptID: other.attemptID!)
        // Queue acknowledgement observes already-scheduled work without explicitly requesting
        // recovery (capturing currentArtifactLifecycleWatermark would itself be a retry trigger).
        await store.drainArtifactWorkerForP6Testing()
        let after = attempts.withLock { $0 }
        #expect(after == before)

    }
    @Test("unrelated successful artifact completion preserves a failed head's suppression")
    func unrelatedArtifactDoesNotRetryFailedHead() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        let other = fixture.record("other", status: .paused, ratingKey: "plex:other", filename: "other.mp4")
        try #require(initial.createAttemptOwnedRecord(other, attemptID: other.attemptID!) == .committed(
            .init(ratingKey: other.ratingKey, attemptID: other.attemptID!)))
        let attempts = Mutex(0)
        let live = DownloadArtifactFilesystem.live
        let store = DownloadTestFiles.store(baseDirectory: fixture.directory, artifactFilesystem: .init(
            writeAuthArtifact: { data, url, manager in
                if data == Data([1]) {
                    attempts.withLock { $0 += 1 }
                    throw CocoaError(.fileWriteUnknown)
                }
                try live.writeAuthArtifact(data, url, manager)
            }, removeItem: live.removeItem, fileExists: live.fileExists))
        guard case .artifactWriteFailed = await store.resolve(store.submitResumeData(for: key, Data([1])), deadline: .after(2)) else {
            Issue.record("head did not fail"); return
        }
        let before = attempts.withLock { $0 }
        let otherKey = DownloadAttemptKey(ratingKey: other.ratingKey, attemptID: other.attemptID!)
        #expect(await store.resolve(store.submitResumeData(for: otherKey, Data([2])), deadline: .after(2)) == .applied)
        await store.drainArtifactWorkerForP6Testing()
        #expect(attempts.withLock { $0 } == before)
        // Explicit recovery still retries the failed head.
        let retry = try #require(store.recoverArtifactTicketsForP6Testing().first { $0.key == key })
        _ = await store.resolveArtifact(retry, deadline: .after(2))
        #expect(attempts.withLock { $0 } == before + 1)
    }

    @Test("a retry beyond a captured watermark still gates its unresolved durable intent")
    func retryPreservesBoundaryAuthority() async {
        let coordinator = DownloadArtifactLifecycleCoordinator()
        let key = DownloadAttemptKey(ratingKey: "plex:fixture", attemptID: .generated())
        let intent = UUID()
        let first = coordinator.register(key: key, generation: 1, intentID: intent, preparedRevision: .init(revision: 1))
        coordinator.failArtifact(first, errorType: "Original")
        let watermark = coordinator.currentWatermark
        let retry = coordinator.register(key: key, generation: 1, intentID: intent, preparedRevision: .init(revision: 2))
        #expect(await coordinator.flush(through: watermark, timeout: 0.01) == .timedOut(sequence: watermark.sequence))
        coordinator.complete(retry)
        #expect(await coordinator.flush(through: watermark, timeout: 0.01) == .completed)
        #expect(coordinator.waitSynchronously(for: first) == .failed(.artifact(errorType: "Original")))
    }

}

// MARK: - P6OpaqueResumeTests

@Suite("P6 opaque manual resume", .downloadTestFiles, .serialized)
struct P6OpaqueResumeTests {
    @Test("Opaque Resume reaches network admission; a Pause during task creation wins", arguments: [false, true])
    func pauseThenResume(pauseDuringCreation: Bool) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let host = TestURLProtocolStub.uniqueHost("p6-opaque")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer { session.invalidateInjectedSessionForTesting() }
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }
        let request = URLRequest(url: URL(string: "https://\(host)/opaque")!)
        try session.start(ratingKey: key.ratingKey, with: request, byteRangeCheckpoint: false)
        try #require(await requests.waitForCount(1).count == 1)
        let paused = P6Acknowledgement<Void>()
        session.onChange = { if store.record(for: key)?.status == .paused { paused.signal(()) } }
        #expect(session.isTrackingTransfer(ratingKey: key.ratingKey))
        session.pause(ratingKey: key.ratingKey)
        // Admission can see the opaque lane as free before cancellation finishes.
        #expect(!session.isTrackingTransfer(ratingKey: key.ratingKey))
        try #require(await paused.wait(seconds: 10) != nil)
        // CFNetwork blob decoding is outside this pin. The factory returns a REAL suspended
        // download task, which must pass the production persistence/halt/generation admission.
        session.opaqueResumeTaskForTesting = { [weak session] transport, _ in
            if pauseDuringCreation { session?.pause(ratingKey: key.ratingKey) }
            return transport.downloadTask(with: request)
        }
        #expect(session.resume(ratingKey: key.ratingKey, resumeData: Data([1])) == !pauseDuringCreation)
        if !pauseDuringCreation { #expect(await requests.waitForCount(2).count == 2) }
    }
}

// MARK: - P6PathLeaseTests

/// Delegate lane: this file moves with session append; lead consumes the frozen lease API.
@Suite("P6 delegate path exclusion pins", .downloadTestFiles, .serialized)
struct P6PathLeaseTests {
    /// Synchronous cleanup bridge; the test runs off MainActor and never leaves a held worker.
    private func drainWorkers(_ workers: DispatchGroup) -> Bool {
        workers.wait(timeout: .now() + 2) == .success
    }

    @Test("P6 amendment 3: held append excludes Retry/reconcile through the actual syscall", arguments: [false, true])
    func appendExclusion(reconcile: Bool) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        // Reconcile must still condemn the working file for this to contend for its lease. A
        // forward-only body at the working path is finished and is finalized, paused or not
        // (F3, #474), so the reconcile half uses an Emby Convert row with no job, which
        // reconcile fails and whose working file it deletes.
        let key = try fixture.seed(store, mode: reconcile ? .serverPrepThenStatic : .staticByteRange,
                                   ratingKey: reconcile ? "emby:fixture" : "plex:fixture")
        let working = try fixture.working(store, key)
        let body = fixture.directory.appendingPathComponent("append.part")
        try Data([4]).write(to: body)
        let hold = P6Hold()
        let session = BackgroundDownloadSession(store: store, protocolClasses: [],
            appendWillPerformIO: { _, _ in hold.hit() })
        let workers = DispatchGroup()
        defer {
            hold.release.signal()
            #expect(drainWorkers(workers))
            session.invalidateInjectedSessionForTesting()
        }
        let appendFinished = DispatchSemaphore(value: 0)
        hold.arm()
        workers.enter()
        Thread.detachNewThread {
            defer { workers.leave() }
            _ = try? session.appendFileForP6Testing(at: body, onto: working)
            appendFinished.signal()
        }
        try #require(await p6Signal(hold.entered))
        // Deadline expiry is a waiter outcome, never permission to release the active append.
        let attempted = await store.acquirePathLease(for: key, relativePaths: [working.lastPathComponent],
                                                     purpose: .reconcile, deadline: .after(0))
        #expect(attempted == .timedOut)
        if case .acquired(let unintended) = attempted { store.releasePathLease(unintended) }
        if reconcile {
            guard case .accepted(_, let ticket) = store.submitLifecycleEvent(.pause(.user), for: key) else {
                Issue.record("pause fence rejected"); return
            }
            #expect(await store.resolve(DownloadStore.AttemptMutationSubmission.accepted(change: .applied, ticket: ticket),
                                        deadline: .after(2)) == .applied)
        }
        let competitorFinished = DispatchSemaphore(value: 0)
        let competitorAdmitted = DispatchSemaphore(value: 0)
        store.pathLeaseAdmissionForP6Testing = { admittedKey, purpose in
            if admittedKey == key && purpose == (reconcile ? .reconcile : .checkpointHandoff) {
                competitorAdmitted.signal()
            }
        }
        let successor = fixture.record("b", status: .failed)
        workers.enter()
        Thread.detachNewThread {
            defer { workers.leave() }
            if reconcile {
                store.reconcile(liveRatingKeys: [], snapshotRatingKeys: [key.ratingKey])
            } else {
                _ = store.createAttemptOwnedRecord(successor, attemptID: successor.attemptID!, replacing: key.attemptID)
            }
            competitorFinished.signal()
        }
        // Observe the actual lease-admission boundary before releasing the physical writer.
        // A scheduler delay can no longer turn this overlap assertion into a sequential test.
        try #require(await p6Signal(competitorAdmitted))
        #expect(FileManager.default.fileExists(atPath: working.path))
        if !reconcile { #expect(store.record(for: key.ratingKey)?.attemptID == key.attemptID) }
        hold.release.signal()
        try #require(await p6Signal(appendFinished))
        try #require(await p6Signal(competitorFinished))
        if !reconcile, store.record(for: key.ratingKey)?.attemptID == successor.attemptID {
            let successorKey = DownloadAttemptKey(ratingKey: successor.ratingKey, attemptID: successor.attemptID!)
            let copied = try #require(store.attemptWorkingFileURL(for: successorKey))
            let bytes = try Data(contentsOf: copied)
            #expect(bytes == Data([1, 2, 3, 4]))
        }
    }
    // Lead-owned half: exercise the store with an actual lease, independent of whether the
    // delegate's session append integration has landed in this checkout yet.
    @Test("P6 lead: physical path lease excludes Retry and reconcile", arguments: [false, true])
    func storePathLeaseExclusion(reconcile: Bool) throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        // Reconcile must still condemn the working file for this to contend for its lease. A
        // forward-only body at the working path is finished and is finalized, paused or not
        // (F3, #474), so the reconcile half uses an Emby Convert row with no job, which
        // reconcile fails and whose working file it deletes.
        let key = try fixture.seed(store, mode: reconcile ? .serverPrepThenStatic : .staticByteRange,
                                   ratingKey: reconcile ? "emby:fixture" : "plex:fixture")
        let working = try fixture.working(store, key)
        guard case .acquired(let lease) = store.tryAcquirePathLease(for: key,
            relativePaths: [working.lastPathComponent], purpose: .append) else {
            Issue.record("writer lease rejected"); return
        }
        defer { store.releasePathLease(lease) }
        if reconcile {
            _ = store.submitLifecycleEvent(.pause(.user), for: key)
            store.reconcile(liveRatingKeys: [], snapshotRatingKeys: [key.ratingKey])
            #expect(try Data(contentsOf: working) == Data([1, 2, 3]))
        } else {
            let successor = fixture.record("b", status: .failed)
            let result = store.createAttemptOwnedRecord(successor, attemptID: successor.attemptID!, replacing: key.attemptID)
            guard case .rejectedOwnership = result else { Issue.record("Retry bypassed live writer"); return }
            #expect(store.record(for: key) != nil)
            try Data([1, 2, 3, 4]).write(to: working)
            store.releasePathLease(lease)
            let next = DownloadAttemptKey(ratingKey: successor.ratingKey, attemptID: successor.attemptID!)
            #expect(store.createAttemptOwnedRecord(successor, attemptID: next.attemptID, replacing: key.attemptID) == .committed(next))
            let copied = try #require(store.attemptWorkingFileURL(for: next))
            #expect(try Data(contentsOf: copied) == Data([1, 2, 3, 4]))
        }
    }

}

// MARK: - P6SessionCheckpointTests

@Suite("P6 session checkpoint responsiveness", .downloadTestFiles, .serialized)
struct P6SessionCheckpointTests {
    @Test("The working path is released before a checkpoint wakes the next range start")
    func checkpointReleasesPathBeforeCompletion() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let working = try fixture.working(store, key)
        // Completion removes the ticket from the live table and wakes its waiters.
        // Inspect the exact release boundary so the test does not depend on scheduling.
        let liveAtRelease = P6Acknowledgement<Int>()
        store.setPathLeaseReleaseHandler { [weak store] lease in
            guard lease.key == key, lease.purpose == .artifact else { return }
            liveAtRelease.signal(store?.artifactEntryCountsForP6Testing.live ?? -1)
        }
        let submission = store.submitStaticRangeCheckpointReset(for: key, expectedBytes: 10)
        try #require(await store.resolveStaticCheckpoint(submission, deadline: .after(10)) == .applied(bytes: 3))
        #expect(await liveAtRelease.wait(seconds: 5) == 1)
        guard case .acquired(let lease) = store.tryAcquirePathLease(
            for: key, relativePaths: [working.lastPathComponent], purpose: .append) else {
            Issue.record("A completed checkpoint still owns the working path"); return
        }
        store.releasePathLease(lease)
    }

    @Test("A held checkpoint leaves delivery free, expires its waiter, and rejects a later halt",
          arguments: ["normal", "deadline", "halt"])
    func delegateHeartbeat(action: String) async throws {
        let fixture = try P6Fixture()
        let hold = P6Hold()
        let live = DownloadStaticCheckpointFilesystem.live
        let store = fixture.store(checkpoint: .init(exists: live.exists,
            size: { url in hold.hit(); return live.size(url) }, durableCopy: live.durableCopy))
        let key = try fixture.seed(store)
        _ = try fixture.working(store, key)
        let host = TestURLProtocolStub.uniqueHost("p6-checkpoint")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self],
            wakeBudget: .init(wholeWake: 25, operation: action == "deadline" ? 0.25 : 20, persistenceReserve: 5))
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        let settled = DispatchSemaphore(value: 0)
        let errors = Mutex(0)
        session.onError = { _, _ in errors.withLock { $0 += 1 } }
        session.checkpointDidResolveForTesting = { settled.signal() }
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: 100, byteRangeCheckpoint: true)
        try #require(await requests.waitForCount(1).count == 1)
        hold.arm()
        let heartbeat = P6HeldProgress()
        let inspect = DispatchSemaphore(value: 0)
        defer { inspect.signal() }
        await session.deliverSystemCancellationForP6Testing {
            // The delegate can return before the worker enters its stat. Inspect only after
            // entry, so this pin proves overlap rather than which queue happens to run first.
            _ = inspect.wait(timeout: .now() + 10)
            heartbeat.acknowledge(hold)
        }
        try #require(await p6Signal(hold.entered))
        inspect.signal()
        #expect(await heartbeat.wait())
        if action == "halt" { session.haltForPendingDeletion(attemptKey: key) }
        if action == "deadline" {
            #expect(await p6Signal(settled)) // physical worker is still held
            #expect(store.ownsAttempt(key))
            #expect(errors.withLock { $0 } == 0)
        }
        hold.release.signal()
        if action != "deadline" { try #require(await p6Signal(settled)) }
        await store.drainArtifactWorkerForP6Testing()
        #expect(errors.withLock { $0 } == (action == "normal" ? 1 : 0))
        _ = await store.flushLifecycleAndPersistence(through: store.currentPersistenceTicket(),
            artifactWatermark: store.currentArtifactLifecycleWatermark(), timeout: 2)
    }

    @Test("Incomplete published-body revalidation leaves a MainActor heartbeat free")
    func mainActorHeartbeat() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        var row = fixture.record(status: .unverified)
        row.metadata?.sourcePartSize = 100
        try #require(initial.createAttemptOwnedRecord(row, attemptID: row.attemptID!) ==
            .committed(.init(ratingKey: row.ratingKey, attemptID: row.attemptID!)))
        try Data([1, 2, 3]).write(to: row.localURL)
        let hold = P6Hold()
        let live = DownloadStaticCheckpointFilesystem.live
        let store = fixture.store(checkpoint: .init(exists: live.exists,
            size: { url in hold.hit(); return live.size(url) }, durableCopy: live.durableCopy))
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        let settled = DispatchSemaphore(value: 0)
        session.checkpointDidResolveForTesting = { settled.signal() }
        let heartbeat = P6HeldProgress()
        hold.arm()
        Task { @MainActor in
            _ = session.revalidateCompletedDownload(ratingKey: row.ratingKey, validationLabel: "p6-checkpoint")
        }
        try #require(await p6Signal(hold.entered))
        Task { @MainActor in heartbeat.acknowledge(hold) }
        #expect(await heartbeat.wait())
        hold.release.signal()
        try #require(await p6Signal(settled))
        _ = await store.flushLifecycleAndPersistence(through: store.currentPersistenceTicket(),
            artifactWatermark: store.currentArtifactLifecycleWatermark(), timeout: 2)
    }
}

// MARK: - P6SessionPathLeaseTests

@Suite("P6 session append leases", .downloadTestFiles, .serialized)
struct P6SessionPathLeaseTests {
    @Test("Append owns source and destination until handles close, including after waiter expiry")
    func physicalAppendLease() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let destination = try fixture.working(store, key)
        let source = fixture.directory.appendingPathComponent("session-body.part")
        try Data([4]).write(to: source)
        let hold = P6Hold()
        let session = BackgroundDownloadSession(store: store, protocolClasses: [],
            appendWillPerformIO: { _, _ in hold.hit() })
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        hold.arm()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = try? session.appendFileForP6Testing(at: source, onto: destination)
            done.signal()
        }
        try #require(await p6Signal(hold.entered))
        for path in [source.lastPathComponent, destination.lastPathComponent] {
            #expect(await store.acquirePathLease(for: key, relativePaths: [path],
                purpose: .reconcile, deadline: .after(0)) == .timedOut)
            #expect(store.tryAcquirePathLease(for: key, relativePaths: [path], purpose: .checkpointHandoff) == .busy)
        }
        hold.release.signal()
        try #require(await p6Signal(done))
        #expect(try Data(contentsOf: destination) == Data([1, 2, 3, 4]))
        guard case .acquired(let successor) = store.tryAcquirePathLease(for: key,
            relativePaths: [destination.lastPathComponent], purpose: .reconcile) else {
            Issue.record("Physical append did not release its lease"); return
        }
        store.releasePathLease(successor)
    }
    @Test("Whole replacement and resource restart defer while a real Retry copy owns the path", arguments: [false, true])
    func retryExcludesWorkingMutation(replaceWhole: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        let working = try fixture.working(initial, key)
        #expect(await initial.resolveStaticCheckpoint(initial.submitStaticRangeCheckpointReset(for: key, expectedBytes: 10), deadline: .after(30)) == .applied(bytes: 3))
        let hold = P6Hold()
        let live = DownloadStaticCheckpointFilesystem.live
        let store = fixture.store(checkpoint: .init(exists: live.exists, size: live.size,
            durableCopy: { source, destination, temporary in
                hold.hit()
                try live.durableCopy(source, destination, temporary)
            }))
        let session = BackgroundDownloadSession(store: store, protocolClasses: [],
            playbackValidator: { _, _ in .init(played: true, reason: "fixture", durationMs: nil, detail: nil) })
        defer { hold.release.signal(); session.invalidateInjectedSessionForTesting() }
        let retryDone = DispatchSemaphore(value: 0)
        let successor = fixture.record("retry")
        hold.arm()
        Thread.detachNewThread {
            _ = store.createAttemptOwnedRecord(successor, attemptID: successor.attemptID!, replacing: key.attemptID)
            retryDone.signal()
        }
        try #require(await p6Signal(hold.entered))
        let stash = fixture.directory.appendingPathComponent("replacement.part")
        try Data([7, 7, 7, 7]).write(to: stash)
        let submitted = DispatchSemaphore(value: 0)
        session.mutateWorkingPathForP6Testing(key, stash: replaceWhole ? stash : nil) { submitted.signal() }
        try #require(await p6Signal(submitted))
        #expect((try? Data(contentsOf: working)) == Data([1, 2, 3]))
        if replaceWhole {
            #expect((try? Data(contentsOf: stash)) == Data([7, 7, 7, 7]))
            #expect(session.claimedRangeBodiesForTesting().contains(stash.standardizedFileURL))
        }
        hold.release.signal()
        try #require(await p6Signal(retryDone))
        let nextKey = DownloadAttemptKey(ratingKey: key.ratingKey, attemptID: successor.attemptID!)
        let nextWorking = try #require(store.attemptWorkingFileURL(for: nextKey))
        #expect(try Data(contentsOf: nextWorking) == Data([1, 2, 3]))
    }

}
#endif
