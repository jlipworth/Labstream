#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

@Suite("Downloads fsync storm, autoreleasepool, continuations, and diagnostics", .downloadTestFiles, .serialized)
struct DownloadsPerfAndContinuationsTests {

    // MARK: - #605 (1): Static-range didWriteData F_FULLFSYNC storm + submitMetadata .noChange

    @Test("Repeated static-range didWriteData callbacks with identical expectedBytes do not storm index writes")
    func staticRangeDidWriteDataDoesNotStormIndexCommits() async throws {
        let fixture = try P6Fixture()
        let commitCount = Mutex(0)
        let store = fixture.store(index: .init { data, url in
            commitCount.withLock { $0 += 1 }
            try data.write(to: url, options: .atomic)
        })
        let key = try fixture.seed(store, mode: .staticByteRange)
        let host = TestURLProtocolStub.uniqueHost("fsync-storm-605")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }

        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer {
            session.cancel(ratingKey: key.ratingKey)
            session.invalidateInjectedSessionForTesting()
        }
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }

        let initialExpected = 1_000_000
        let serverTotal = 2_000_000
        try session.start(ratingKey: key.ratingKey,
                          from: URL(string: "https://\(host)/movie.mp4")!,
                          expectedBytes: initialExpected,
                          byteRangeCheckpoint: true)
        let heldRequest = try #require(await requests.waitForCount(1).first)
        let task = try #require(await session.healthTasksForTesting().first as? URLSessionDownloadTask)

        // Deliver a 206 response whose Content-Range reveals the server's authoritative total.
        heldRequest.respond(status: 206, body: Data(repeating: 0xAB, count: 1_024), headers: [
            "Content-Range": "bytes 0-1023/\(serverTotal)",
            "Content-Length": "1024",
            "Content-Type": "video/mp4",
            "ETag": "\"v1\"",
        ])
        #expect(await waitUntil { task.response != nil })
        _ = await store.flushPersistence(timeout: 2)

        let baselineCommits = commitCount.withLock { $0 }

        // Fire 50 rapid didWriteData callbacks with the same authoritative expected total.
        // Callback #1 may commit the newly discovered Content-Range size (and/or status promotion),
        // while callbacks #2..#50 must latch expectedBytes and never trigger redundant index commits.
        for index in 1...50 {
            let written = Int64(index * 1_024)
            session.urlSession(URLSession.shared,
                               downloadTask: task,
                               didWriteData: 1_024,
                               totalBytesWritten: written,
                               totalBytesExpectedToWrite: Int64(serverTotal))
        }
        _ = await store.flushPersistence(timeout: 2)
        #expect(store.sourcePartSize(for: key) == serverTotal)

        let afterFirstBurst = commitCount.withLock { $0 }
        // At most 1 commit for the size update (plus at most 1 if status promoted on first progress),
        // never 50 commits.
        #expect(afterFirstBurst - baselineCommits <= 2)

        // Fire 50 MORE rapid callbacks well within `progressPersistInterval` (1 s): ZERO commits.
        for index in 51...100 {
            let written = Int64(index * 1_024)
            session.urlSession(URLSession.shared,
                               downloadTask: task,
                               didWriteData: 1_024,
                               totalBytesWritten: written,
                               totalBytesExpectedToWrite: Int64(serverTotal))
        }
        _ = await store.flushPersistence(timeout: 2)
        let afterSecondBurst = commitCount.withLock { $0 }
        #expect(afterSecondBurst == afterFirstBurst)
    }

    @Test("submitMetadata .noChange skips writes when clean, awaits in-flight commit, and retries when dirty")
    func submitMetadataNoChangePreservesDurabilityBarriersWithoutRedundantWrites() async throws {
        // Subcase A: clean store -> .noChange carries nil ticket and writes 0 times.
        do {
            let fixture = try P6Fixture()
            let writes = Mutex(0)
            let store = fixture.store(index: .init { data, url in
                writes.withLock { $0 += 1 }
                try data.write(to: url, options: .atomic)
            })
            let key = try fixture.seed(store)
            #expect(await store.resolve(store.submitSourcePartSize(for: key, 4_096), deadline: .after(2)) == .applied)
            _ = await store.flushPersistence(timeout: 2)
            let before = writes.withLock { $0 }

            for _ in 0..<20 {
                let submission = store.submitSourcePartSize(for: key, 4_096)
                #expect(submission == .accepted(change: .noChange, ticket: nil))
                #expect(await store.resolve(submission, deadline: .after(2)) == .noChange)
            }
            #expect(writes.withLock { $0 } == before)
        }

        // Subcase B: in-flight commit -> .noChange awaits the existing revision without a 2nd write.
        do {
            let fixture = try P6Fixture()
            let gateStarted = DispatchSemaphore(value: 0)
            let releaseGate = DispatchSemaphore(value: 0)
            let blockNext = Mutex(false)
            let writes = Mutex(0)
            let store = fixture.store(index: .init { data, url in
                writes.withLock { $0 += 1 }
                let shouldBlock = blockNext.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldBlock {
                    gateStarted.signal()
                    _ = releaseGate.wait(timeout: .now() + 5)
                }
                try data.write(to: url, options: .atomic)
            })
            let key = try fixture.seed(store)
            _ = await store.flushPersistence(timeout: 2)
            let before = writes.withLock { $0 }

            blockNext.withLock { $0 = true }
            let realChange = store.submitMetadata(for: key) { $0.summary = "in-flight" }
            guard case .accepted(.applied, let inFlightTicket?) = realChange else {
                Issue.record("expected real metadata change ticket")
                return
            }
            #expect(await p6Signal(gateStarted, seconds: 2))

            let noOp = store.submitMetadata(for: key) { $0.summary = "in-flight" }
            #expect(noOp == .accepted(change: .noChange, ticket: inFlightTicket))

            releaseGate.signal()
            #expect(await store.resolve(realChange, deadline: .after(2)) == .applied)
            #expect(await store.resolve(noOp, deadline: .after(2)) == .noChange)
            #expect(writes.withLock { $0 } == before + 1)
        }

        // Subcase C: dirty failed snapshot -> .noChange retries and commits durably.
        do {
            let fixture = try P6Fixture()
            let failNext = Mutex(false)
            let store = fixture.store(index: .init { data, url in
                let shouldFail = failNext.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
            let key = try fixture.seed(store)
            _ = await store.flushPersistence(timeout: 2)

            failNext.withLock { $0 = true }
            let failedMutation = store.submitMetadata(for: key) { $0.summary = "dirty-retry" }
            guard case .persistenceFailed = await store.resolve(failedMutation, deadline: .after(2)) else {
                Issue.record("expected initial persistence failure")
                return
            }

            let retryBarrier = store.submitMetadata(for: key) { $0.summary = "dirty-retry" }
            guard case .accepted(.noChange, .some) = retryBarrier else {
                Issue.record("expected dirty retry ticket, got \(retryBarrier)")
                return
            }
            #expect(await store.resolve(retryBarrier, deadline: .after(2)) == .noChange)

            let reopened = DownloadTestFiles.store(baseDirectory: fixture.directory)
            #expect(reopened.record(for: key)?.metadata?.summary == "dirty-retry")
        }
    }

    // MARK: - #605 (2): Multi-chunk appendFile with per-chunk autoreleasepool

    @Test("appendFile copies multi-chunk (> 4 MiB) payload accurately across autoreleasepool iterations")
    func appendFileMultiChunkCopiesExactBytes() throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let working = try fixture.working(store, key)
        let prefix = Data(repeating: 0x11, count: 1_024)
        try prefix.write(to: working)

        let chunkSize = 4 * 1_024 * 1_024
        let tailSize = 1_024 * 1_024
        var payload = Data(capacity: 2 * chunkSize + tailSize)
        payload.append(Data(repeating: 0x22, count: chunkSize))
        payload.append(Data(repeating: 0x33, count: chunkSize))
        payload.append(Data(repeating: 0x44, count: tailSize))

        let source = fixture.directory.appendingPathComponent("multi-chunk.part")
        try payload.write(to: source)

        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }

        let appended = try session.appendFileForP6Testing(at: source, onto: working)
        #expect(appended == payload.count)

        let combined = try Data(contentsOf: working)
        #expect(combined.count == prefix.count + payload.count)
        #expect(combined[0..<prefix.count] == prefix)
        #expect(combined[prefix.count] == 0x22)
        #expect(combined[prefix.count + chunkSize - 1] == 0x22)
        #expect(combined[prefix.count + chunkSize] == 0x33)
        #expect(combined[prefix.count + 2 * chunkSize - 1] == 0x33)
        #expect(combined[prefix.count + 2 * chunkSize] == 0x44)
        #expect(combined[combined.count - 1] == 0x44)
    }

    // MARK: - #395: Continuation wakeups (no 10 ms polling floor, deadline, concurrent waiters, cancel)

    @Test("DownloadStoreWork.observe wakes immediately without 10 ms polling floor, expires, fans out, and cancels")
    func downloadStoreWorkObserveContinuationLifecycle() async {
        // Fast wakeup: 15 sequential blocked-then-signaled observations must avoid any 10 ms floor
        // (15 × 10 ms = 150 ms minimum under polling).
        let fastStart = DispatchTime.now().uptimeNanoseconds
        for round in 0..<15 {
            let gate = DispatchSemaphore(value: 0)
            let work = DownloadStoreWork<Int> {
                _ = gate.wait(timeout: .now() + 2)
                return round
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .microseconds(300)) {
                gate.signal()
            }
            let value = await work.observe(deadline: .after(5))
            #expect(value == round)
        }
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000_000
        #expect(fastElapsedMs < 120, "expected continuation wakeup without 10 ms polling floor, took \(fastElapsedMs) ms")

        // Deadline expiry abandons only the waiter; worker still finishes for completion().
        let expiryGate = DispatchSemaphore(value: 0)
        let expiryWork = DownloadStoreWork<Int> {
            _ = expiryGate.wait(timeout: .now() + 2)
            return 42
        }
        #expect(await expiryWork.observe(deadline: .after(0.02)) == nil)
        expiryGate.signal()
        #expect(await expiryWork.completion() == 42)

        // Concurrent waiters all wake with the same result.
        let fanoutGate = DispatchSemaphore(value: 0)
        let fanoutWork = DownloadStoreWork<String> {
            _ = fanoutGate.wait(timeout: .now() + 2)
            return "shared-value"
        }
        let fanoutResults = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for _ in 0..<5 {
                group.addTask { await fanoutWork.observe(deadline: .after(5)) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(2)) {
                fanoutGate.signal()
            }
            var values: [String?] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(fanoutResults == Array(repeating: "shared-value", count: 5))

        // Task cancellation unblocks promptly despite a long 30 s deadline.
        let cancelGate = DispatchSemaphore(value: 0)
        defer { cancelGate.signal() }
        let cancelWork = DownloadStoreWork<Int> {
            _ = cancelGate.wait(timeout: .now() + 5)
            return 99
        }
        let cancelStart = DispatchTime.now().uptimeNanoseconds
        let cancelledTask = Task { await cancelWork.observe(deadline: .after(30)) }
        try? await Task.sleep(for: .milliseconds(5))
        cancelledTask.cancel()
        let cancelledValue = await cancelledTask.value
        let cancelElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000
        #expect(cancelledValue == nil)
        #expect(cancelElapsedMs < 500, "cancelled observe should wake immediately, took \(cancelElapsedMs) ms")
    }

    @Test("RevisionedPersistenceWriter.flush wakes immediately, supports concurrent waiters, expires, and cancels")
    func revisionedPersistenceWriterContinuationLifecycle() async {
        // Fast wakeup across 15 sequential blocked-then-released commits.
        let gateBox = Mutex<DispatchSemaphore?>(nil)
        let fastWriter = RevisionedPersistenceWriter<Int>(
            encode: { Data(String($0).utf8) },
            commit: { _ in
                if let gate = gateBox.withLock({ $0 }) {
                    _ = gate.wait(timeout: .now() + 2)
                }
            }
        )
        let fastStart = DispatchTime.now().uptimeNanoseconds
        for rev in UInt64(1)...15 {
            let gate = DispatchSemaphore(value: 0)
            gateBox.withLock { $0 = gate }
            fastWriter.submit(revision: rev, snapshot: Int(rev))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .microseconds(300)) {
                gate.signal()
            }
            #expect(await fastWriter.flush(through: rev, timeout: 5) == .committed(revision: rev))
        }
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000_000
        #expect(fastElapsedMs < 120, "expected continuation wakeup without 10 ms polling floor, took \(fastElapsedMs) ms")

        // Concurrent waiters + deadline expiry + task cancellation on a blocked commit.
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockedWriter = RevisionedPersistenceWriter<Int>(
            encode: { Data(String($0).utf8) },
            commit: { _ in
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        )
        blockedWriter.submit(revision: 1, snapshot: 1)
        #expect(await p6Signal(started, seconds: 2))

        // Deadline expiry.
        #expect(await blockedWriter.flush(through: 1, timeout: 0.02)
                == .timedOut(targetRevision: 1, committedRevision: 0))

        // Task cancellation with 30 s deadline exits promptly.
        let cancelStart = DispatchTime.now().uptimeNanoseconds
        let cancelledTask = Task { await blockedWriter.flush(through: 1, timeout: 30) }
        try? await Task.sleep(for: .milliseconds(5))
        cancelledTask.cancel()
        let cancelledOutcome = await cancelledTask.value
        let cancelElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000
        #expect(cancelledOutcome == .timedOut(targetRevision: 1, committedRevision: 0))
        #expect(cancelElapsedMs < 500, "cancelled flush should wake immediately, took \(cancelElapsedMs) ms")

        // Concurrent waiters all wake when commit finishes.
        let concurrent = await withTaskGroup(
            of: RevisionedPersistenceWriter<Int>.FlushResult.self,
            returning: [RevisionedPersistenceWriter<Int>.FlushResult].self
        ) { group in
            for _ in 0..<4 {
                group.addTask { await blockedWriter.flush(through: 1, timeout: 5) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(2)) {
                release.signal()
            }
            var outcomes: [RevisionedPersistenceWriter<Int>.FlushResult] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        #expect(concurrent == Array(repeating: .committed(revision: 1), count: 4))
    }

    @Test("DownloadArtifactLifecycleCoordinator resolve and flush wake immediately, fan out, expire, and cancel")
    func artifactLifecycleCoordinatorContinuationLifecycle() async {
        let coordinator = DownloadArtifactLifecycleCoordinator()
        let key = DownloadAttemptKey(ratingKey: "plex:coord-395", attemptID: .generated())

        // Fast wakeup for both resolve(for:) and flush(through:) across 15 sequential cycles.
        let fastStart = DispatchTime.now().uptimeNanoseconds
        for step in UInt64(1)...15 {
            let ticket = coordinator.register(
                key: key, generation: step, intentID: UUID(),
                preparedRevision: .init(revision: step)
            )
            let watermark = coordinator.currentWatermark
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .microseconds(300)) {
                coordinator.complete(ticket)
            }
            if step.isMultiple(of: 2) {
                #expect(await coordinator.flush(through: watermark, timeout: 5) == .completed)
            } else {
                #expect(await coordinator.resolve(for: ticket, deadline: .after(5)) == .completed)
            }
        }
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000_000
        #expect(fastElapsedMs < 120, "expected continuation wakeup without 10 ms polling floor, took \(fastElapsedMs) ms")

        // Deadline expiry, cancellation, and concurrent resolve + flush fanout on one pending ticket.
        let ticket = coordinator.register(
            key: key, generation: 100, intentID: UUID(),
            preparedRevision: .init(revision: 100)
        )
        let watermark = coordinator.currentWatermark

        #expect(await coordinator.resolve(for: ticket, deadline: .after(0.02)) == .timedOut(sequence: ticket.sequence))
        #expect(await coordinator.flush(through: watermark, timeout: 0.02) == .timedOut(sequence: watermark.sequence))

        let cancelStart = DispatchTime.now().uptimeNanoseconds
        let cancelledResolve = Task { await coordinator.resolve(for: ticket, deadline: .after(30)) }
        let cancelledFlush = Task { await coordinator.flush(through: watermark, timeout: 30) }
        try? await Task.sleep(for: .milliseconds(5))
        cancelledResolve.cancel()
        cancelledFlush.cancel()
        #expect(await cancelledResolve.value == .timedOut(sequence: ticket.sequence))
        #expect(await cancelledFlush.value == .timedOut(sequence: watermark.sequence))
        let cancelElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000
        #expect(cancelElapsedMs < 500)

        let outcomes = await withTaskGroup(
            of: DownloadArtifactLifecycleCoordinator.FlushResult.self,
            returning: [DownloadArtifactLifecycleCoordinator.FlushResult].self
        ) { group in
            for _ in 0..<3 {
                group.addTask { await coordinator.resolve(for: ticket, deadline: .after(5)) }
                group.addTask { await coordinator.flush(through: watermark, timeout: 5) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(2)) {
                coordinator.complete(ticket)
            }
            var collected: [DownloadArtifactLifecycleCoordinator.FlushResult] = []
            for await outcome in group { collected.append(outcome) }
            return collected
        }
        #expect(outcomes == Array(repeating: .completed, count: 6))
    }

    @Test("DownloadStore.acquirePathLease wakes immediately on release, handles cancel without leaking, and wakes on stale row")
    func downloadStoreAcquirePathLeaseContinuationLifecycle() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let working = try fixture.working(store, key)
        let paths: Set<String> = [working.lastPathComponent]

        // Fast wakeup across 15 sequential lease handoffs.
        let fastStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<15 {
            guard case .acquired(let holder) = store.tryAcquirePathLease(
                for: key, relativePaths: paths, purpose: .append
            ) else {
                Issue.record("expected initial path lease")
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .microseconds(300)) {
                store.releasePathLease(holder)
            }
            let acquired = await store.acquirePathLease(
                for: key, relativePaths: paths, purpose: .append, deadline: .after(5)
            )
            guard case .acquired(let next) = acquired else {
                Issue.record("expected handoff lease, got \(acquired)")
                return
            }
            store.releasePathLease(next)
        }
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000_000
        #expect(fastElapsedMs < 120, "expected path-lease continuation wakeup without 10 ms floor, took \(fastElapsedMs) ms")

        // Task cancellation wakes immediately and never leaks a reservation.
        guard case .acquired(let held) = store.tryAcquirePathLease(
            for: key, relativePaths: paths, purpose: .append
        ) else {
            Issue.record("expected held lease")
            return
        }
        let cancelStart = DispatchTime.now().uptimeNanoseconds
        let cancelledTask = Task {
            await store.acquirePathLease(
                for: key, relativePaths: paths, purpose: .append, deadline: .after(30)
            )
        }
        try? await Task.sleep(for: .milliseconds(5))
        cancelledTask.cancel()
        #expect(await cancelledTask.value == .timedOut)
        let cancelElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000
        #expect(cancelElapsedMs < 500)
        store.releasePathLease(held)

        // Confirm the path is clean and immediately acquirable after cancelled waiter.
        guard case .acquired(let postCancel) = store.tryAcquirePathLease(
            for: key, relativePaths: paths, purpose: .append
        ) else {
            Issue.record("reservation leaked after cancelled acquirePathLease")
            return
        }

        // Concurrent waiters receive the lease sequentially as each holder releases.
        let acquiredByWaiters = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    guard case .acquired(let lease) = await store.acquirePathLease(
                        for: key, relativePaths: paths, purpose: .append, deadline: .after(5)
                    ) else {
                        return false
                    }
                    store.releasePathLease(lease)
                    return true
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(2)) {
                store.releasePathLease(postCancel)
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        #expect(acquiredByWaiters == 2)

        // Row ownership change wakes a waiting append lease immediately with .staleOrMissing.
        guard case .acquired(let staleHold) = store.tryAcquirePathLease(
            for: key, relativePaths: paths, purpose: .reconcile
        ) else {
            Issue.record("expected reconcile lease")
            return
        }
        defer { store.releasePathLease(staleHold) }
        let staleStart = DispatchTime.now().uptimeNanoseconds
        let staleTask = Task {
            await store.acquirePathLease(
                for: key, relativePaths: paths, purpose: .append, deadline: .after(30)
            )
        }
        try? await Task.sleep(for: .milliseconds(5))
        _ = store.submitRemove(for: key)
        #expect(await staleTask.value == .staleOrMissing)
        let staleElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - staleStart) / 1_000_000
        #expect(staleElapsedMs < 500)
    }

    // MARK: - #606 (Downloads Subset): Diagnostics OFF guards + NSLog identifier redaction

    @Test("BackgroundDownloadSession skips range-progress and opaque-milestone bookkeeping when diagnostics are OFF")
    func backgroundDownloadSessionSkipsDiagnosticsBookkeepingWhenDisabled() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let rangeKey = try fixture.seed(store, mode: .staticByteRange, ratingKey: "plex:diag-range")
        let opaqueRecord = fixture.record("opaque", status: .downloading, mode: .liveForwardOnly,
                                          ratingKey: "plex:diag-opaque", filename: "opaque.mp4")
        #expect(store.createAttemptOwnedRecord(opaqueRecord, attemptID: opaqueRecord.attemptID!)
                == .committed(.init(ratingKey: opaqueRecord.ratingKey, attemptID: opaqueRecord.attemptID!)))

        let host = TestURLProtocolStub.uniqueHost("diag-gate-606")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }

        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer {
            session.cancel(ratingKey: rangeKey.ratingKey)
            session.cancel(ratingKey: opaqueRecord.ratingKey)
            session.invalidateInjectedSessionForTesting()
        }
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }

        // Disable diagnostics for this session instance only (parallel-safe; no global mutation).
        session.diagnosticsEnabledOverrideForTesting = false

        try session.start(ratingKey: rangeKey.ratingKey,
                          from: URL(string: "https://\(host)/range.mp4")!,
                          expectedBytes: 1_000_000,
                          byteRangeCheckpoint: true)
        try session.start(ratingKey: opaqueRecord.ratingKey,
                          with: URLRequest(url: URL(string: "https://\(host)/opaque.mp4")!),
                          byteRangeCheckpoint: false)
        _ = await requests.waitForCount(2)
        let tasks = await session.healthTasksForTesting().compactMap { $0 as? URLSessionDownloadTask }
        let rangeTask = try #require(tasks.first { $0.originalRequest?.url?.lastPathComponent == "range.mp4" })
        let opaqueTask = try #require(tasks.first { $0.originalRequest?.url?.lastPathComponent == "opaque.mp4" })

        session.urlSession(URLSession.shared, downloadTask: rangeTask, didWriteData: 100_000,
                           totalBytesWritten: 100_000, totalBytesExpectedToWrite: 1_000_000)
        session.urlSession(URLSession.shared, downloadTask: opaqueTask, didWriteData: 500_000,
                           totalBytesWritten: 500_000, totalBytesExpectedToWrite: 1_000_000)
        session.urlSession(URLSession.shared, downloadTask: opaqueTask, didWriteData: 500_000,
                           totalBytesWritten: 1_000_000, totalBytesExpectedToWrite: 1_000_000)

        let countsWhileDisabled = session.debugDiagnosticBookkeepingCounts
        #expect(countsWhileDisabled.rangeSnapshots == 0)
        #expect(countsWhileDisabled.opaqueMilestones == 0)

        // Enabling diagnostics resumes bookkeeping cleanly.
        session.diagnosticsEnabledOverrideForTesting = true
        session.urlSession(URLSession.shared, downloadTask: rangeTask, didWriteData: 100_000,
                           totalBytesWritten: 200_000, totalBytesExpectedToWrite: 1_000_000)
        session.urlSession(URLSession.shared, downloadTask: opaqueTask, didWriteData: 500_000,
                           totalBytesWritten: 1_000_000, totalBytesExpectedToWrite: 1_000_000)

        let countsWhileEnabled = session.debugDiagnosticBookkeepingCounts
        #expect(countsWhileEnabled.rangeSnapshots == 1)
        #expect(countsWhileEnabled.opaqueMilestones == 4) // 25, 50, 75, 100
    }

    @Test("DownloadStore legacy side-asset adoption identifier redaction hides raw ratingKey")
    func downloadStoreLegacyAdoptionRedactsRawRatingKey() {
        let rawKey = "plex:private-library-item-987654"
        let redacted = DiagnosticFieldValue.identifier(rawKey).description
        #expect(redacted.hasPrefix("id="))
        #expect(!redacted.contains("987654"))
        #expect(!redacted.contains("private-library-item"))
        #expect(!redacted.contains("plex:"))
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}
#endif
