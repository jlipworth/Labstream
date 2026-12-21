import Foundation
import PMSKit

/// P6.1 shared contract. Time is monotonic and a deadline never slides at an adapter boundary.
/// A timeout abandons only a waiter: the submitted write, intent, lease and physical worker live on.
struct DownloadStoreDeadline: Sendable, Equatable {
    let uptimeNanoseconds: UInt64

    static func after(_ seconds: TimeInterval) -> Self {
        let now = DispatchTime.now().uptimeNanoseconds
        let delta = UInt64(min(max(0, seconds.isFinite ? seconds : 0) * 1_000_000_000,
                               Double(UInt64.max - now) / 2))
        return Self(uptimeNanoseconds: now + delta)
    }

    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return uptimeNanoseconds > now ? Double(uptimeNanoseconds - now) / 1_000_000_000 : 0
    }
}

/// Reusable pool of overcommit serial queues.
///
/// A single `.concurrent` `DispatchQueue` is non-overcommit in libdispatch (capped to CPU core
/// count), so blocking I/O or lock waits can starve unrelated operations. Serial queues are
/// overcommit while pooling idle queues eliminates per-call queue allocation and teardown in
/// steady state (#395).
private final class OvercommitSerialQueuePool: @unchecked Sendable {
    private let label: String
    private let qos: DispatchQoS
    private let lock = NSLock()
    private var idle: [DispatchQueue] = []
    private let maxIdleCount = 16

    init(label: String, qos: DispatchQoS) {
        self.label = label
        self.qos = qos
    }

    func async(_ work: @escaping @Sendable () -> Void) {
        let queue: DispatchQueue = lock.withLock {
            idle.popLast() ?? DispatchQueue(label: label, qos: qos)
        }
        queue.async {
            work()
            self.lock.withLock {
                if self.idle.count < self.maxIdleCount {
                    self.idle.append(queue)
                }
            }
        }
    }
}

/// Reusable pool of overcommit serial `.utility` worker queues for `DownloadStoreWork`.
private enum DownloadStoreWorkQueue {
    private static let pool = OvercommitSerialQueuePool(
        label: "org.labstream.download-store-work",
        qos: .utility
    )

    static func async(_ work: @escaping @Sendable () -> Void) {
        pool.async(work)
    }
}

/// Fixed-width bounded worker pool for deferred waiter-table cleanup and off-lock waiter wakeups.
/// Keeps owner-lock contention strictly off `DownloadWaitTimerQueue` and off synchronous
/// `withTaskCancellationHandler` `onCancel` callbacks while capping active cleanup concurrency to
/// a small fixed worker count (`4`) so a burst of hundreds of cancellations never spawns hundreds
/// of threads or starves unrelated dispatch timers.
enum DownloadWaitCleanupQueue {
    private final class BoundedWorkerPool: @unchecked Sendable {
        private let lock = NSLock()
        private var idleWorkers: [DispatchQueue]
        private var pending: [(@Sendable () -> Void)?] = []
        private var pendingHead = 0

        init(label: String, qos: DispatchQoS, width: Int) {
            idleWorkers = (0..<width).map { index in
                DispatchQueue(label: "\(label).\(index)", qos: qos)
            }
        }

        func async(_ work: @escaping @Sendable () -> Void) {
            let worker: DispatchQueue? = lock.withLock {
                pending.append(work)
                return idleWorkers.popLast()
            }
            if let worker {
                worker.async { [self] in
                    drainLoop(worker: worker)
                }
            }
        }

        private func drainLoop(worker: DispatchQueue) {
            while true {
                let next: (@Sendable () -> Void)? = lock.withLock {
                    guard pendingHead < pending.count else {
                        pending.removeAll(keepingCapacity: false)
                        pendingHead = 0
                        idleWorkers.append(worker)
                        return nil
                    }
                    let item = pending[pendingHead]
                    pending[pendingHead] = nil
                    pendingHead += 1
                    if pendingHead >= 64 && pendingHead * 2 >= pending.count {
                        pending.removeFirst(pendingHead)
                        pendingHead = 0
                    }
                    return item
                }
                guard let next else { return }
                next()
            }
        }
    }

    private static let pool = BoundedWorkerPool(
        label: "org.labstream.download-wait-cleanup",
        qos: .userInitiated,
        width: 4
    )

    static func async(_ work: @escaping @Sendable () -> Void) {
        pool.async(work)
    }
}

/// Dedicated serial overcommit timer queue for bounded continuation deadlines.
/// Runs only microsecond non-blocking leaf-lock waiter resolutions (never acquiring any owner
/// lock), isolated from worker I/O and cleanup pools so deadlines never stall behind contended
/// store/writer locks or trigger priority inversions.
enum DownloadWaitTimerQueue {
    static let shared = DispatchQueue(
        label: "org.labstream.download-wait-timer",
        qos: .userInitiated
    )
}

/// Race-free single-resume continuation box with one monotonic deadline timer and cancellation.
///
/// Lock discipline: `lock` is always a leaf lock — never acquire an owner's lock while holding
/// `DownloadBoundedWaiter.lock`, never run owner-lock cleanup synchronously on timer/cancel
/// threads, and never resume a continuation while holding any lock.
final class DownloadBoundedWaiter<Value: Sendable>: @unchecked Sendable {
    private enum PendingValue {
        case none
        case value(Value)
    }

    private enum InstallAction {
        case parked
        case resume(Value)
    }

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var pendingValue: PendingValue = .none
    private var isResolved = false
    private var shouldRunCleanup = false
    private var timer: DispatchSourceTimer?
    private var cleanup: (@Sendable () -> Void)?

    var isAlreadyResolved: Bool {
        lock.withLock { isResolved }
    }

    func setCleanup(_ cleanup: @escaping @Sendable () -> Void) {
        let runAsync = lock.withLock { () -> Bool in
            if isResolved { return shouldRunCleanup }
            self.cleanup = cleanup
            return false
        }
        if runAsync {
            DownloadWaitCleanupQueue.async(cleanup)
        }
    }

    func armTimer(deadline: DownloadStoreDeadline, timeoutValue: @escaping @Sendable () -> Value) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else {
            if !isAlreadyResolved {
                resolve(timeoutValue())
            }
            return
        }
        guard !isAlreadyResolved else { return }
        let timer = DispatchSource.makeTimerSource(queue: DownloadWaitTimerQueue.shared)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline.uptimeNanoseconds),
                       leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isAlreadyResolved else { return }
            self.resolve(timeoutValue())
        }
        let shouldActivate = lock.withLock { () -> Bool in
            guard !isResolved else { return false }
            self.timer = timer
            return true
        }
        if shouldActivate {
            timer.resume()
        } else {
            timer.setEventHandler(handler: nil)
            timer.cancel()
            // Balance the initial suspended state before deallocation so libdispatch never traps.
            timer.resume()
        }
    }

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        let action: InstallAction = lock.withLock {
            if case .value(let value) = pendingValue {
                pendingValue = .none
                return .resume(value)
            }
            self.continuation = continuation
            return .parked
        }
        if case .resume(let value) = action {
            continuation.resume(returning: value)
        }
    }

    @discardableResult
    func resolve(_ value: Value, runCleanup: Bool = true) -> Bool {
        let (won, continuation, timer, cleanup): (
            Bool,
            CheckedContinuation<Value, Never>?,
            DispatchSourceTimer?,
            (@Sendable () -> Void)?
        ) = lock.withLock {
            guard !isResolved else { return (false, nil, nil, nil) }
            isResolved = true
            shouldRunCleanup = runCleanup
            let cont = self.continuation
            self.continuation = nil
            if cont == nil {
                self.pendingValue = .value(value)
            }
            let activeTimer = self.timer
            self.timer = nil
            let registeredCleanup = self.cleanup
            self.cleanup = nil
            return (true, cont, activeTimer, runCleanup ? registeredCleanup : nil)
        }
        guard won else { return false }
        timer?.cancel()
        continuation?.resume(returning: value)
        if let cleanup {
            DownloadWaitCleanupQueue.async(cleanup)
        }
        return true
    }
}

/// An exact, process-local submission epoch for worker observations/seed/compare-clear adapters.
/// Acceptance is NOT a durability or ownership proof. Never serialize this value into the index.
/// P6.2/P6.3 replace the compatibility worker with cheap lock-linearized submissions.
final class DownloadStoreWork<Result: Sendable>: @unchecked Sendable {
    let epoch = UUID()
    private let lock = NSLock()
    private var result: Result?
    private var completionWaiters: [CheckedContinuation<Result, Never>] = []
    private var observeWaiters: [UInt64: DownloadBoundedWaiter<Result?>] = [:]
    private var nextWaiterID: UInt64 = 0

    let timeoutResult: Result?
    init(timeoutResult: Result? = nil, _ operation: @escaping @Sendable () -> Result) {
        self.timeoutResult = timeoutResult
        DownloadStoreWorkQueue.async { [self] in
            let value = operation()
            lock.lock()
            result = value
            let waiters = completionWaiters
            completionWaiters.removeAll()
            let bounded = Array(observeWaiters.values)
            observeWaiters.removeAll()
            lock.unlock()
            for waiter in waiters { waiter.resume(returning: value) }
            for waiter in bounded { waiter.resolve(value, runCleanup: false) }
        }
    }

    /// Expiry releases only this waiter. The worker retains its epoch until physical completion.
    private func observedResult() -> Result? {
        lock.lock(); defer { lock.unlock() }
        return result
    }

    private func removeObserveWaiter(_ id: UInt64) {
        lock.lock()
        observeWaiters.removeValue(forKey: id)
        lock.unlock()
    }

    /// Observe physical completion after a bounded waiter expires, without polling or cancelling
    /// the worker. Callers must still fence the result against their current generation.
    func completion() async -> Result {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                completionWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func observe(deadline: DownloadStoreDeadline) async -> Result? {
        if let result = observedResult() { return result }
        guard deadline.remaining > 0, !Task.isCancelled else { return nil }
        let waiter = DownloadBoundedWaiter<Result?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !waiter.isAlreadyResolved else {
                    waiter.install(continuation)
                    return
                }
                lock.lock()
                if let result {
                    lock.unlock()
                    waiter.resolve(result, runCleanup: false)
                    waiter.install(continuation)
                    return
                }
                guard deadline.remaining > 0 else {
                    lock.unlock()
                    waiter.resolve(nil, runCleanup: false)
                    waiter.install(continuation)
                    return
                }
                nextWaiterID &+= 1
                let id = nextWaiterID
                observeWaiters[id] = waiter
                lock.unlock()
                waiter.setCleanup { [weak self] in
                    self?.removeObserveWaiter(id)
                }
                waiter.armTimer(deadline: deadline) { nil }
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.resolve(nil)
        }
    }

    func resolve(deadline: DownloadStoreDeadline, timedOut: @escaping @Sendable () -> Result) async -> Result {
        await observe(deadline: deadline) ?? timedOut()
    }

}

extension DownloadStore {
    typealias SeedSubmission = DownloadStoreWork<AttemptRecordCreateResult>
    typealias CompareClearSubmission = DownloadStoreWork<AttemptCompareClearResult>
    typealias RecoverySubmission = DownloadStoreWork<StartupIndexAdmission>
    enum RecoveryResolution: Sendable, Equatable {
        case observed(StartupIndexAdmission)
        case timedOut(epoch: UUID)
    }
    typealias ReconcileSubmission = DownloadStoreWork<PersistenceFlushResult>

    /// Every typed boundary keeps its original monotonic deadline. Expiry returns a typed timeout
    /// without cancelling the submitted operation, its durable intent or its physical path lease.
    func resolve(_ submission: AttemptMutationSubmission,
                 deadline: DownloadStoreDeadline) async -> AttemptMutationResult {
        switch submission {
        case .staleOrMissing: return .staleOrMissing
        case .accepted(let change, let ticket):
            if let ticket {
                let proof = await flushPersistence(through: ticket, deadline: deadline)
                guard case .committed = proof else { return .persistenceFailed(proof) }
            }
            return change == .applied ? .applied : .noChange
        }
    }

    func resolve(_ submission: AttemptResumeDataSubmission,
                 deadline: DownloadStoreDeadline) async -> AttemptResumeDataWriteResult {
        switch submission {
        case .staleOrMissing: return .staleOrMissing
        case .artifactWriteFailed(let errorType): return .artifactWriteFailed(errorType: errorType)
        case .accepted(let ticket):
            switch await resolveArtifact(ticket, deadline: deadline) {
            case .completed: return .applied
            case .failed(.persistence(let failure)): return .persistenceFailed(failure)
            case .failed(.artifact(let errorType)): return .artifactWriteFailed(errorType: errorType)
            case .timedOut: return .persistenceFailed(timeoutFailure(ticket.preparedRevision))
            }
        }
    }

    func resolve(_ submission: AttemptArtifactMutationSubmission,
                 deadline: DownloadStoreDeadline) async -> AttemptMutationResult {
        switch submission {
        case .staleOrMissing: return .staleOrMissing
        case .accepted(let change, let ticket):
            switch await resolveArtifact(ticket, deadline: deadline) {
            case .completed: return change == .applied ? .applied : .noChange
            case .failed(.persistence(let failure)): return .persistenceFailed(failure)
            case .failed(.artifact(let errorType)):
                return .persistenceFailed(.failed(revision: ticket.preparedRevision.revision,
                                                 stage: "artifact", errorType: errorType))
            case .timedOut:
                return .persistenceFailed(.timedOut(targetRevision: ticket.preparedRevision.revision,
                                                    committedRevision: 0))
            }
        }
    }

    func resolveArtifact(_ ticket: DownloadArtifactLifecycleCoordinator.Ticket,
                         deadline: DownloadStoreDeadline) async -> DownloadArtifactLifecycleCoordinator.FlushResult {
        await resolveArtifactDeadline(ticket, deadline: deadline)
    }

    func resolveValidatedPromotion(_ submission: AttemptValidatedPromotionSubmission,
                                  deadline: DownloadStoreDeadline) async -> AttemptValidatedPromotionResult {
        await resolveValidatedPromotionDeadline(submission, deadline: deadline)
    }

    func resolveStaticCheckpoint(_ submission: AttemptStaticCheckpointSubmission,
                                 deadline: DownloadStoreDeadline) async -> AttemptStaticRangeCheckpointResetResult {
        await resolveStaticCheckpointDeadline(submission, deadline: deadline)
    }

    func resolveRowDeletion(_ submission: RowDeletionSubmission,
                            deadline: DownloadStoreDeadline) async -> RowDeletionResult {
        await resolveRowDeletionDeadline(submission, deadline: deadline)
    }

    /// Captures the exact proposed successor and expected predecessor; no dependent network work
    /// is authorized until resolve returns committed and the caller rechecks current authority.
    func submitAttemptOwnedRecord(_ record: DownloadRecord, attemptID: DownloadAttemptID,
                                  replacing expectedPreviousOwner: DownloadAttemptID? = nil) -> SeedSubmission {
        let generation = mutationGeneration(for: record.ratingKey)
        return DownloadStoreWork(timeoutResult: .failed(
            DownloadAttemptKey(ratingKey: record.ratingKey, attemptID: attemptID),
            timeoutFailure(currentPersistenceTicket()))) { self.createAttemptOwnedRecordOnWorker(
                record, attemptID: attemptID, replacing: expectedPreviousOwner, expectedGeneration: generation) }
    }

    func resolve(_ submission: SeedSubmission,
                 deadline: DownloadStoreDeadline) async -> AttemptRecordCreateResult {
        await submission.resolve(deadline: deadline, timedOut: {
            submission.timeoutResult!
        })
    }

    /// Compare-clear keeps the exact expected server handle across every suspension.
    func submitClearPlaySessionID(for key: DownloadAttemptKey,
                                  expectedPlaySessionID: String) -> CompareClearSubmission {
        DownloadStoreWork { self.clearPlaySessionIDOnWorker(for: key, expectedPlaySessionID: expectedPlaySessionID) }
    }

    func resolve(_ submission: CompareClearSubmission,
                 deadline: DownloadStoreDeadline) async -> AttemptCompareClearResult {
        await submission.resolve(deadline: deadline, timedOut: {
            .persistenceFailed(self.timeoutFailure(self.currentPersistenceTicket()))
        })
    }

    func submitReprobeBlockedIndex() -> RecoverySubmission {
        let epoch = beginStartupReprobe()
        return DownloadStoreWork { self.reprobeBlockedIndexOnWorker(epoch: epoch) }
    }

    func resolve(_ submission: RecoverySubmission,
                 deadline: DownloadStoreDeadline) async -> RecoveryResolution {
        if let result = await submission.observe(deadline: deadline) { return .observed(result) }
        return .timedOut(epoch: submission.epoch)
    }

    func submitReconcile(liveRatingKeys: Set<String>, snapshotRatingKeys: Set<String>,
                         observedRows: [String: DownloadReconcileRowObservation]? = nil,
                         sessionOwnsWork: (@Sendable (String) -> Bool)? = nil) -> ReconcileSubmission {
        DownloadStoreWork {
            self.reconcileOnWorker(liveRatingKeys: liveRatingKeys, snapshotRatingKeys: snapshotRatingKeys,
                                   observedRows: observedRows, sessionOwnsWork: sessionOwnsWork)
            return self.flushPersistenceSynchronouslyForP6Adapter()
        }
    }

    func resolve(_ submission: ReconcileSubmission,
                 deadline: DownloadStoreDeadline) async -> PersistenceFlushResult {
        await submission.resolve(deadline: deadline, timedOut: {
            self.timeoutFailure(self.currentPersistenceTicket())
        })
    }

    func createAttemptOwnedRecordAsync(_ record: DownloadRecord, attemptID: DownloadAttemptID,
                                       replacing expectedPreviousOwner: DownloadAttemptID? = nil) async -> AttemptRecordCreateResult {
        await resolve(submitAttemptOwnedRecord(record, attemptID: attemptID, replacing: expectedPreviousOwner), deadline: .after(30))
    }

    func clearPlaySessionIDAsync(for key: DownloadAttemptKey, expectedPlaySessionID: String) async -> AttemptCompareClearResult {
        await resolve(submitClearPlaySessionID(for: key, expectedPlaySessionID: expectedPlaySessionID), deadline: .after(30))
    }

    func clearResumeDataAsync(for key: DownloadAttemptKey, clearDisplayBytes: Bool = true) async -> AttemptMutationResult {
        await resolve(submitClearResumeData(for: key, clearDisplayBytes: clearDisplayBytes), deadline: .after(30))
    }

    func setPlaySessionIDAsync(for key: DownloadAttemptKey, _ playSessionID: String) async -> AttemptMutationResult {
        guard !playSessionID.isEmpty else { return .noChange }
        return await updateMetadataAsync(for: key) { $0.playSessionID = playSessionID }
    }

}

/// Completion adapter shared by every typed resolve family above (resume/artifact/promotion/
/// checkpoint/deletion/seed/compare-clear/recovery). It returns on the caller's serialization
/// queue without blocking that queue or introducing a structured-task race with a stuck syscall.
/// The operation closure captures its exact submission and ORIGINAL deadline.
enum DownloadStoreCallback {
    static func resolve<Result: Sendable>(returningOn queue: DispatchQueue,
        operation: @escaping @Sendable () async -> Result,
        completion: @escaping @Sendable (Result) -> Void) {
        Task {
            let result = await operation()
            queue.async { completion(result) }
        }
    }
}
