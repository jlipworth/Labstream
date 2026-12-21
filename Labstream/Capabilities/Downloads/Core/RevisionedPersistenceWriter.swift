import Foundation
import Synchronization

/// Serializes full-state persistence snapshots without running encoding or I/O under the
/// caller's state lock. Higher revisions subsume lower ones, so queued obsolete snapshots can
/// be coalesced safely.
final class RevisionedPersistenceWriter<Snapshot: Sendable>: @unchecked Sendable {
    enum FailureStage: String, Sendable {
        case encode
        case commit
    }

    struct Failure: Error, Sendable, Equatable {
        let revision: UInt64
        let stage: FailureStage
        /// Type-only on purpose: persistence diagnostics must not retain paths or private text.
        let errorType: String
    }

    enum FlushResult: Sendable, Equatable {
        case committed(revision: UInt64)
        case failed(Failure)
        case timedOut(targetRevision: UInt64, committedRevision: UInt64)
    }

    struct State: Sendable, Equatable {
        let newestSubmittedRevision: UInt64
        let committedRevision: UInt64
        let dirtyRevision: UInt64?
    }

    private struct Submission: Sendable {
        let revision: UInt64
        let snapshot: Snapshot
    }

    private let condition = NSCondition()
    private let workerQueue: DispatchQueue
    private let diagnosticsQueue: DispatchQueue
    private let encode: @Sendable (Snapshot) throws -> Data
    private let commit: @Sendable (Data) throws -> Void
    private let failureObserver: @Sendable (Failure) -> Void

    private struct AsyncFlushWaiter {
        let targetRevision: UInt64
        let startingOutcome: UInt64
        let waiter: DownloadBoundedWaiter<FlushResult>
    }

    private var newestSubmittedRevision: UInt64 = 0
    private var committedRevision: UInt64 = 0
    /// Lock-free mirror of `committedRevision` for timer and cancellation snapshots so timeout
    /// resolution never acquires `condition` on `DownloadWaitTimerQueue` or `onCancel`.
    private let atomicCommittedRevision = Atomic<UInt64>(0)
    private var pending: Submission?
    private var dirty: Submission?
    private var workerRunning = false
    private var lastFailure: Failure?
    private var outcomeGeneration: UInt64 = 0
    private var asyncWaiters: [UInt64: AsyncFlushWaiter] = [:]
    private var nextAsyncWaiterID: UInt64 = 0

    init(
        label: String = "com.visionplay.download-index-writer",
        encode: @escaping @Sendable (Snapshot) throws -> Data,
        commit: @escaping @Sendable (Data) throws -> Void,
        failureObserver: @escaping @Sendable (Failure) -> Void = { _ in }
    ) {
        workerQueue = DispatchQueue(label: label, qos: .utility)
        diagnosticsQueue = DispatchQueue(label: "\(label).diagnostics", qos: .utility)
        self.encode = encode
        self.commit = commit
        self.failureObserver = failureObserver
    }

    /// Registration is synchronous and cheap. Encoding and commit always happen on the worker.
    func submit(revision: UInt64, snapshot: Snapshot) {
        condition.lock()
        guard revision > newestSubmittedRevision else {
            condition.unlock()
            return
        }
        newestSubmittedRevision = revision
        pending = Submission(revision: revision, snapshot: snapshot)
        startWorkerIfNeededLocked()
        condition.unlock()
    }

    func flush(through targetRevision: UInt64, timeout: TimeInterval) async -> FlushResult {
        await flush(through: targetRevision, deadline: .after(timeout))
    }

    private enum AsyncFlushStart {
        case immediate(FlushResult)
        case wait(startingOutcome: UInt64)
    }

    private func beginAsyncFlush(
        through targetRevision: UInt64,
        deadline: DownloadStoreDeadline,
        isCancelled: Bool
    ) -> AsyncFlushStart {
        condition.lock(); defer { condition.unlock() }
        let startingOutcome = outcomeGeneration
        if committedRevision < targetRevision, !workerRunning, let dirty {
            pending = dirty
            startWorkerIfNeededLocked()
        }
        if let immediate = evaluateAsyncFlushOutcomeLocked(
            through: targetRevision,
            after: startingOutcome
        ) {
            return .immediate(immediate)
        }
        if deadline.remaining == 0 || isCancelled {
            return .immediate(
                .timedOut(targetRevision: targetRevision, committedRevision: committedRevision)
            )
        }
        return .wait(startingOutcome: startingOutcome)
    }

    func flush(through targetRevision: UInt64, deadline: DownloadStoreDeadline) async -> FlushResult {
        let startingOutcome: UInt64
        switch beginAsyncFlush(
            through: targetRevision,
            deadline: deadline,
            isCancelled: Task.isCancelled
        ) {
        case .immediate(let result):
            return result
        case .wait(let outcome):
            startingOutcome = outcome
        }

        let waiter = DownloadBoundedWaiter<FlushResult>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !waiter.isAlreadyResolved else {
                    waiter.install(continuation)
                    return
                }
                condition.lock()
                if let immediate = evaluateAsyncFlushOutcomeLocked(
                    through: targetRevision,
                    after: startingOutcome
                ) {
                    condition.unlock()
                    waiter.resolve(immediate, runCleanup: false)
                    waiter.install(continuation)
                    return
                }
                if deadline.remaining == 0 {
                    let committed = committedRevision
                    condition.unlock()
                    waiter.resolve(
                        .timedOut(targetRevision: targetRevision, committedRevision: committed),
                        runCleanup: false
                    )
                    waiter.install(continuation)
                    return
                }
                nextAsyncWaiterID &+= 1
                let id = nextAsyncWaiterID
                asyncWaiters[id] = AsyncFlushWaiter(
                    targetRevision: targetRevision,
                    startingOutcome: startingOutcome,
                    waiter: waiter
                )
                condition.unlock()
                waiter.setCleanup { [weak self] in
                    self?.removeAsyncWaiter(id)
                }
                waiter.armTimer(deadline: deadline) { [self] in
                    .timedOut(
                        targetRevision: targetRevision,
                        committedRevision: self.atomicCommittedRevision.load(ordering: .acquiring)
                    )
                }
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.resolve(
                .timedOut(
                    targetRevision: targetRevision,
                    committedRevision: self.atomicCommittedRevision.load(ordering: .acquiring)
                )
            )
        }
    }

    private func evaluateAsyncFlushOutcomeLocked(
        through targetRevision: UInt64,
        after startingOutcome: UInt64
    ) -> FlushResult? {
        if committedRevision >= targetRevision { return .committed(revision: committedRevision) }
        if outcomeGeneration > startingOutcome, let failure = lastFailure,
           failure.revision >= targetRevision, !workerRunning { return .failed(failure) }
        return nil
    }

    private func removeAsyncWaiter(_ id: UInt64) {
        condition.lock()
        asyncWaiters.removeValue(forKey: id)
        condition.unlock()
    }

    private func popReadyAsyncWaitersLocked() -> [(DownloadBoundedWaiter<FlushResult>, FlushResult)] {
        guard !asyncWaiters.isEmpty else { return [] }
        var ready: [(DownloadBoundedWaiter<FlushResult>, FlushResult)] = []
        var completedIDs: [UInt64] = []
        for (id, entry) in asyncWaiters {
            if let outcome = evaluateAsyncFlushOutcomeLocked(
                through: entry.targetRevision,
                after: entry.startingOutcome
            ) {
                ready.append((entry.waiter, outcome))
                completedIDs.append(id)
            }
        }
        for id in completedIDs {
            asyncWaiters.removeValue(forKey: id)
        }
        return ready
    }

    /// Worker-only compatibility for artifact execution and the P6.1 transitional adapters.
    /// P6.2/P6.4 remove mapped MainActor/delegate/range-queue callers; never add new ones.
    /// This intentionally has no timeout: the old path returned only after its encode/write
    /// attempt finished. New lifecycle boundaries should use the bounded async API instead.
    func waitSynchronouslyForOutcome(through targetRevision: UInt64) -> FlushResult {
        condition.lock()
        while committedRevision < targetRevision {
            if let failure = lastFailure,
               failure.revision >= targetRevision,
               !workerRunning {
                condition.unlock()
                return .failed(failure)
            }
            condition.wait()
        }
        let revision = committedRevision
        condition.unlock()
        return .committed(revision: revision)
    }

    var state: State {
        condition.lock(); defer { condition.unlock() }
        return State(
            newestSubmittedRevision: newestSubmittedRevision,
            committedRevision: committedRevision,
            dirtyRevision: dirty?.revision
        )
    }

    private func blockingFlush(through targetRevision: UInt64, timeout: TimeInterval) -> FlushResult {
        condition.lock()
        if committedRevision >= targetRevision {
            let revision = committedRevision
            condition.unlock()
            return .committed(revision: revision)
        }

        let startingOutcome = outcomeGeneration
        if !workerRunning, let dirty {
            pending = dirty
            startWorkerIfNeededLocked()
        }
        let boundedTimeout = timeout.isFinite ? max(0, timeout) : 0
        let start = DispatchTime.now().uptimeNanoseconds
        let timeoutNanoseconds = UInt64(min(
            boundedTimeout * 1_000_000_000,
            Double(UInt64.max - start)
        ))
        let deadline = start + timeoutNanoseconds

        while committedRevision < targetRevision {
            if outcomeGeneration > startingOutcome,
               let failure = lastFailure,
               failure.revision >= targetRevision,
               !workerRunning {
                condition.unlock()
                return .failed(failure)
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                let committed = committedRevision
                condition.unlock()
                return .timedOut(
                    targetRevision: targetRevision,
                    committedRevision: committed
                )
            }
            let remaining = Double(deadline - now) / 1_000_000_000
            _ = condition.wait(until: Date().addingTimeInterval(min(remaining, 0.05)))
        }

        let revision = committedRevision
        condition.unlock()
        return .committed(revision: revision)
    }

    private func startWorkerIfNeededLocked() {
        guard !workerRunning else { return }
        workerRunning = true
        workerQueue.async { [self] in runWorker() }
    }

    private func runWorker() {
        while true {
            condition.lock()
            guard let submission = pending else {
                workerRunning = false
                let ready = popReadyAsyncWaitersLocked()
                condition.broadcast()
                condition.unlock()
                for (waiter, outcome) in ready { waiter.resolve(outcome, runCleanup: false) }
                return
            }
            pending = nil
            condition.unlock()

            do {
                let data: Data
                do { data = try encode(submission.snapshot) }
                catch { throw StagedFailure(stage: .encode, underlying: error) }

                // If a newer full snapshot arrived while this one encoded, the older bytes must
                // never replace the index. A revision accepted after the opaque atomic commit has
                // begun may still follow it, but the serial worker guarantees the newer revision
                // is the final replacement.
                condition.lock()
                let wasSuperseded = submission.revision < newestSubmittedRevision
                condition.unlock()
                if wasSuperseded { continue }

                do { try commit(data) }
                catch { throw StagedFailure(stage: .commit, underlying: error) }

                condition.lock()
                committedRevision = max(committedRevision, submission.revision)
                atomicCommittedRevision.store(committedRevision, ordering: .releasing)
                // A worker always takes the newest accepted pending snapshot. Any retained dirty
                // snapshot is therefore this revision or an older full-state snapshot.
                dirty = nil
                lastFailure = nil
                outcomeGeneration &+= 1
                let ready = popReadyAsyncWaitersLocked()
                condition.broadcast()
                condition.unlock()
                for (waiter, outcome) in ready { waiter.resolve(outcome, runCleanup: false) }
            } catch let staged as StagedFailure {
                let failure = Failure(
                    revision: submission.revision,
                    stage: staged.stage,
                    errorType: String(reflecting: type(of: staged.underlying))
                )
                condition.lock()
                if pending == nil || pending!.revision <= submission.revision {
                    dirty = submission
                }
                lastFailure = failure
                outcomeGeneration &+= 1
                let shouldStop = pending == nil
                if shouldStop { workerRunning = false }
                let ready = popReadyAsyncWaitersLocked()
                condition.broadcast()
                condition.unlock()
                for (waiter, outcome) in ready { waiter.resolve(outcome, runCleanup: false) }
                diagnosticsQueue.async { [failureObserver] in failureObserver(failure) }
                if shouldStop { return }
            } catch {
                assertionFailure("Unexpected persistence writer error: \(type(of: error))")
            }
        }
    }

    private struct StagedFailure: Error {
        let stage: FailureStage
        let underlying: any Error
    }
}
