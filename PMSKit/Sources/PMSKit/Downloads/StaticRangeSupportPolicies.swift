import Foundation

// MARK: - StaticRangeRefreshCleanupPolicy

/// Pure cleanup predicates run during `DownloadManager.refreshRecords()` for static-range recovery
/// overlays. The app layer still owns the actual tracker mutations and URLSession liveness checks;
/// this policy pins which row states are terminal for each in-memory recovery overlay.
public enum StaticRangeRefreshCleanupPolicy {
    public static func finalizingTerminalKeys(records: [DownloadRecord]) -> Set<String> {
        Set(records.filter(isFinalizingTerminal).map(\.ratingKey))
    }

    public static func manualQueueResumeTerminalKeys(records: [DownloadRecord],
                                                     retryHandoffKeys: Set<String>,
                                                     retryingKeys: Set<String>) -> Set<String> {
        Set(records.filter { record in
            isManualQueueResumeTerminal(record,
                                        retryHandoffKeys: retryHandoffKeys,
                                        retryingKeys: retryingKeys)
        }.map(\.ratingKey))
    }

    public static func isFinalizingTerminal(_ record: DownloadRecord) -> Bool {
        record.status == .complete || record.status == .unverified || record.status == .failed
    }

    /// Manual queue-resume markers should clear on true terminal states, but not during the retry
    /// handoff window where the visible failed row is intentionally kept until the replacement start
    /// seeds successfully.
    public static func isManualQueueResumeTerminal(_ record: DownloadRecord,
                                                   retryHandoffKeys: Set<String>,
                                                   retryingKeys: Set<String>) -> Bool {
        if record.status == .complete || record.status == .unverified { return true }
        if record.status == .failed,
           retryHandoffKeys.contains(record.ratingKey),
           retryingKeys.contains(record.ratingKey) {
            return false
        }
        return record.status == .failed
    }

    public static func shouldKeepLiveRangeProgress(key: String,
                                                   activeDownloadingKeys: Set<String>) -> Bool {
        activeDownloadingKeys.contains(key)
    }
}

// MARK: - StaticRangeTaskHealthPolicy

/// Provisional same-session experiment, not a diagnosis of OS scheduling. All state is process-local.
public struct StaticRangeTaskHealthPolicy: Sendable {
    public enum Decision: String, Sendable {
        case reissue, insufficientWindow, counterReset, provenance, alreadyUsed, rateAboveGate
        case nearFinish, discardCap
    }
    public let settleSeconds: TimeInterval
    public let windowSeconds: TimeInterval
    public let maximumRate: Double
    public let minimumRemainingSeconds: TimeInterval
    public let maximumDiscardBytes: Int
    public let resultSeconds: TimeInterval = 30

    public init(settleSeconds: TimeInterval = 10, windowSeconds: TimeInterval = 60,
                maximumRate: Double = 128 * 1_024, minimumRemainingSeconds: TimeInterval = 600,
                maximumDiscardBytes: Int = 256 * 1_024 * 1_024) {
        self.settleSeconds = settleSeconds
        self.windowSeconds = windowSeconds
        self.maximumRate = maximumRate
        self.minimumRemainingSeconds = minimumRemainingSeconds
        self.maximumDiscardBytes = maximumDiscardBytes
    }

    public func canDiscard(_ bytes: Int) -> Bool { bytes >= 0 && bytes <= maximumDiscardBytes }

    public func decide(activeSeconds: TimeInterval, sampleSeconds: TimeInterval,
                       baselineBytes: Int, currentBytes: Int, rangeLength: Int,
                       creationContext: String, recoveryUsed: Bool) -> Decision {
        guard activeSeconds >= settleSeconds + windowSeconds,
              sampleSeconds >= windowSeconds, sampleSeconds > 0 else { return .insufficientWindow }
        guard baselineBytes >= 0, currentBytes >= baselineBytes else { return .counterReset }
        guard !recoveryUsed else { return .alreadyUsed }
        let remaining = max(0, rangeLength - currentBytes)
        guard remaining > 0 else { return .nearFinish }
        let rate = Double(currentBytes - baselineBytes) / sampleSeconds
        guard rate < maximumRate else { return .rateAboveGate }
        guard rate == 0 || Double(remaining) / rate > minimumRemainingSeconds else { return .nearFinish }
        guard canDiscard(currentBytes) else { return .discardCap }
        guard creationContext == "background_wake" else { return .provenance }
        return .reissue
    }
}

// MARK: - StaticRangeTaskSelectionPolicy

/// IO-free view of a static byte-range URLSession task's authority.
public struct StaticRangeTaskSnapshot: Sendable, Equatable {
    public let taskIdentifier: Int
    public let downloadID: String
    public let baseOffset: Int
    public let bodyBytesWritten: Int

    public init(taskIdentifier: Int, downloadID: String, baseOffset: Int, bodyBytesWritten: Int) {
        self.taskIdentifier = taskIdentifier
        self.downloadID = downloadID
        self.baseOffset = baseOffset
        self.bodyBytesWritten = bodyBytesWritten
    }
}

public struct StaticRangeDuplicateTaskDecision: Sendable, Equatable {
    public let existingTaskIdentifier: Int
    public let existingBaseOffset: Int
    public let shouldReplaceExisting: Bool

    public init(existingTaskIdentifier: Int, existingBaseOffset: Int, shouldReplaceExisting: Bool) {
        self.existingTaskIdentifier = existingTaskIdentifier
        self.existingBaseOffset = existingBaseOffset
        self.shouldReplaceExisting = shouldReplaceExisting
    }
}

/// Pure ownership rules for static byte-range remainder tasks.
///
/// A row can have only one authoritative open-ended remainder. The task at the furthest durable
/// offset wins; when offsets tie, the task with the most in-flight body bytes wins. Older tasks must
/// be suppressed so their progress or finished temp file cannot overwrite a newer remainder.
public enum StaticRangeTaskSelectionPolicy {
    public static func duplicateDecision(candidate: StaticRangeTaskSnapshot,
                                         existingTasks: [StaticRangeTaskSnapshot])
        -> StaticRangeDuplicateTaskDecision? {
        guard let existing = authoritativeTask(
            forDownloadID: candidate.downloadID,
            in: existingTasks
        ) else { return nil }
        return StaticRangeDuplicateTaskDecision(
            existingTaskIdentifier: existing.taskIdentifier,
            existingBaseOffset: existing.baseOffset,
            shouldReplaceExisting: isNewer(candidate, than: existing))
    }

    public static func newerTaskIdentifier(than current: StaticRangeTaskSnapshot,
                                           in existingTasks: [StaticRangeTaskSnapshot]) -> Int? {
        authoritativeTask(forDownloadID: current.downloadID, in: existingTasks.filter {
            $0.taskIdentifier != current.taskIdentifier && isNewer($0, than: current)
        })?.taskIdentifier
    }

    public static func authoritativeTask(forDownloadID downloadID: String,
                                         in tasks: [StaticRangeTaskSnapshot]) -> StaticRangeTaskSnapshot? {
        tasks
            .filter { $0.downloadID == downloadID }
            .max { lhs, rhs in
                if lhs.baseOffset != rhs.baseOffset {
                    return lhs.baseOffset < rhs.baseOffset
                }
                return lhs.bodyBytesWritten < rhs.bodyBytesWritten
            }
    }

    public static func isNewer(_ lhs: StaticRangeTaskSnapshot,
                               than rhs: StaticRangeTaskSnapshot) -> Bool {
        lhs.baseOffset > rhs.baseOffset
            || (lhs.baseOffset == rhs.baseOffset
                && lhs.bodyBytesWritten > rhs.bodyBytesWritten)
    }
}

// MARK: - StaticRangeRetryBudget

public struct StaticRangeRetryAttempt: Sendable, Equatable {
    public let attempt: Int
    public let isExhausted: Bool

    public init(attempt: Int, isExhausted: Bool) {
        self.attempt = attempt
        self.isExhausted = isExhausted
    }
}

/// Ownership key for one static-range retry lifecycle. Kept independent of app-layer download
/// types so PMSKit callers can supply whichever durable attempt token they persist.
public struct StaticRangeRetryKey: Hashable, Sendable {
    public let downloadID: String
    public let attemptID: String

    public init(downloadID: String, attemptID: String) {
        self.downloadID = downloadID
        self.attemptID = attemptID
    }
}

/// IO-free retry counters for the static byte-range transfer engine.
///
/// A durable append can clear offset mismatches. It cannot prove that a restarted resource
/// is stable, since it may be the very same prefix. Keep validator charges until the transfer
/// ends or a user starts a new retry.
public struct StaticRangeRetryBudget: Sendable, Equatable {
    public let maxValidatorChangeRestarts: Int
    public let maxOffsetMismatchRetries: Int

    private var validatorChangeRestarts: [StaticRangeRetryKey: Int] = [:]
    /// Offset mismatches are segment-local. Parallel look-ahead segments can be internally resumed
    /// independently by CFNetwork; allowing sibling offsets to consume one row-wide budget made a
    /// valid durable checkpoint terminally fail even though no single segment exhausted its retry
    /// allowance.
    private var offsetMismatchRetries: [StaticRangeRetryKey: [Int: Int]] = [:]

    public init(maxValidatorChangeRestarts: Int = 3, maxOffsetMismatchRetries: Int = 3) {
        self.maxValidatorChangeRestarts = max(0, maxValidatorChangeRestarts)
        self.maxOffsetMismatchRetries = max(0, maxOffsetMismatchRetries)
    }

    public mutating func reset(key: StaticRangeRetryKey) {
        validatorChangeRestarts[key] = nil
        offsetMismatchRetries[key] = nil
    }

    /// An authenticated rebuild may mint a successor attempt without starting a new
    /// user retry. Only the owner that committed that handoff can move these charges.
    public mutating func transferForRequestRebuild(from old: StaticRangeRetryKey, to new: StaticRangeRetryKey) {
        guard old != new, old.downloadID == new.downloadID else { return }
        validatorChangeRestarts[new] = validatorChangeRestarts.removeValue(forKey: old)
        offsetMismatchRetries[new] = offsetMismatchRetries.removeValue(forKey: old)
    }

    public mutating func resetOffsetMismatch(key: StaticRangeRetryKey) {
        offsetMismatchRetries[key] = nil
    }

    public mutating func resetOffsetMismatch(key: StaticRangeRetryKey, segmentOffset: Int) {
        offsetMismatchRetries[key]?[segmentOffset] = nil
        if offsetMismatchRetries[key]?.isEmpty == true {
            offsetMismatchRetries[key] = nil
        }
    }

    public mutating func recordValidatorChange(key: StaticRangeRetryKey) -> StaticRangeRetryAttempt {
        let attempt = (validatorChangeRestarts[key] ?? 0) + 1
        validatorChangeRestarts[key] = attempt
        return StaticRangeRetryAttempt(
            attempt: attempt,
            isExhausted: attempt > maxValidatorChangeRestarts
        )
    }

    public mutating func recordOffsetMismatch(key: StaticRangeRetryKey,
                                              segmentOffset: Int) -> StaticRangeRetryAttempt {
        let attempt = (offsetMismatchRetries[key]?[segmentOffset] ?? 0) + 1
        if attempt <= maxOffsetMismatchRetries {
            offsetMismatchRetries[key, default: [:]][segmentOffset] = attempt
        }
        return StaticRangeRetryAttempt(
            attempt: attempt,
            isExhausted: attempt > maxOffsetMismatchRetries
        )
    }
}

// MARK: - StaticRangeRecoveryTracker

/// Mutable, IO-free bookkeeping for the static byte-range recovery coordinator.
///
/// The app layer still owns URLSession and `DownloadStore` side effects; this tracker keeps the
/// cross-turn recovery sets together so relaunch resume, queue pause, finalization guards, and
/// retry-counter preservation do not remain as unrelated `DownloadManager` properties.
public struct StaticRangeRecoveryTracker: Equatable, Sendable {
    public private(set) var pendingResumeKeys: Set<String>
    public private(set) var preserveRestartCounterKeys: Set<String>
    public private(set) var finalizingKeys: Set<String>
    public private(set) var manualQueueResumeKeys: Set<String>

    public init(pendingResumeKeys: Set<String> = [],
                preserveRestartCounterKeys: Set<String> = [],
                finalizingKeys: Set<String> = [],
                manualQueueResumeKeys: Set<String> = []) {
        self.pendingResumeKeys = pendingResumeKeys
        self.preserveRestartCounterKeys = preserveRestartCounterKeys
        self.finalizingKeys = finalizingKeys
        self.manualQueueResumeKeys = manualQueueResumeKeys
    }

    public var pendingResumeCount: Int { pendingResumeKeys.count }
    public var finalizingCount: Int { finalizingKeys.count }

    public mutating func addPendingResume(_ key: String) {
        pendingResumeKeys.insert(key)
    }

    public mutating func removePendingResume(_ key: String) {
        pendingResumeKeys.remove(key)
    }

    public func hasPendingResume(_ key: String) -> Bool {
        pendingResumeKeys.contains(key)
    }

    public func resumablePendingKeys(isQueuePaused: Bool) -> Set<String> {
        isQueuePaused ? pendingResumeKeys.intersection(manualQueueResumeKeys) : pendingResumeKeys
    }

    public mutating func markFinalizing(_ key: String) {
        finalizingKeys.insert(key)
    }

    public mutating func unmarkFinalizing(_ key: String) {
        finalizingKeys.remove(key)
    }

    public func isFinalizing(_ key: String) -> Bool {
        finalizingKeys.contains(key)
    }

    public mutating func subtractFinalizing(_ keys: Set<String>) {
        finalizingKeys.subtract(keys)
    }

    public mutating func markManualQueueResume(_ key: String) {
        manualQueueResumeKeys.insert(key)
    }

    public mutating func removeManualQueueResume(_ key: String) {
        manualQueueResumeKeys.remove(key)
    }

    public mutating func removeAllManualQueueResumes() {
        manualQueueResumeKeys.removeAll()
    }

    public func wasManuallyResumedWhileQueuePaused(_ key: String) -> Bool {
        manualQueueResumeKeys.contains(key)
    }

    public mutating func subtractManualQueueResumes(_ keys: Set<String>) {
        manualQueueResumeKeys.subtract(keys)
    }

    public mutating func preserveRestartCountersForNextStart(_ key: String) {
        preserveRestartCounterKeys.insert(key)
    }

    @discardableResult
    public mutating func consumeRestartCounterPreservation(_ key: String) -> Bool {
        preserveRestartCounterKeys.remove(key) != nil
    }

    /// Delete-time cleanup: a removed row must leave NO recovery state behind. A surviving
    /// `finalizingKeys` entry makes a re-download that relaunches with a byte-complete checkpoint
    /// return `.alreadyFinalizing` and park forever, and a surviving preservation key hands the
    /// prior attempt's restart budgets to the fresh download.
    public mutating func removeAll(forKey key: String) {
        pendingResumeKeys.remove(key)
        preserveRestartCounterKeys.remove(key)
        finalizingKeys.remove(key)
        manualQueueResumeKeys.remove(key)
    }
}

// MARK: - StaticRangeRemainderRequestPolicy

/// How a finished static Range response body should be folded into the durable partial.
public enum StaticRangeBodyWrite: Equatable, Sendable {
    /// HTTP 206: the body is `[offset, …)`; append it onto the existing durable partial.
    case append
    /// HTTP 200: the server ignored `Range` and sent the entire resource; the temp IS the
    /// whole file, so the durable partial must be replaced (truncated) rather than appended.
    case replaceWhole
    /// HTTP 416: the requested offset is at/after EOF, so the durable partial already holds the
    /// whole file. Nothing to write — finalize/validate what is on disk.
    case alreadyComplete
    /// Any other status is a hard server error for this response body.
    case failServer(status: Int)
}

/// What to do after a 206 response body has been appended to the durable partial.
public enum StaticRangeRemainderNext: Equatable, Sendable {
    /// The durable partial now holds the whole file — finalize/validate it.
    case complete
    /// More remains; start a fresh open-ended remainder at this durable-partial offset.
    case continueFrom(offset: Int)
    /// The response reported success but added no bytes while bytes still remain — refuse to spin.
    case stalled
}

/// String-level shape of a task's `Range` request header.
public enum StaticRangeRequestShape: String, Equatable, Sendable {
    case missing
    case openEnded = "open_ended"
    case closed
    case invalid
}

/// Pure, IO-free decisions for the static Range download lane (#227/#231).
///
/// Labstream now uses one open-ended `Range: bytes=<durableOffset>-` background
/// `URLSessionDownloadTask` for the remaining bytes in every scene phase. URLSession resume data is
/// the first recovery path for non-durable in-flight temp bytes; if it is unavailable or stale, the
/// durable partial file size is the fallback checkpoint and a new open-ended remainder is created.
public struct StaticRangeRemainderRequestPolicy: Equatable, Sendable {
    public init() {}

    /// Build the open-ended `Range` header for the next static-byte-range transfer.
    public func rangeHeaderValue(offset: Int) -> String {
        "bytes=\(max(0, offset))-"
    }

    /// Build a closed `Range` header for a bounded segment: `[offset, offset + length - 1]`.
    public func rangeHeaderValue(offset: Int, length: Int) -> String {
        let safeOffset = max(0, offset)
        let upper = safeOffset + max(0, length) - 1
        return "bytes=\(safeOffset)-\(upper)"
    }

    /// Expected body bytes for this open-ended remainder, when the total object size is known.
    /// Nil means "not knowable from the plan" and callers must not use it to accept a gapped append.
    public func expectedBodyBytes(offset: Int, expectedBytes: Int?) -> Int? {
        guard let expectedBytes else { return nil }
        return max(0, expectedBytes - max(0, offset))
    }

    /// Expected body bytes when the transfer is a CLOSED segment (`segmentLength != nil`): the
    /// segment's own length, clamped to the remainder for the tail segment. A blob-resumed or
    /// reattached segment judged against the whole-file remainder instead of its own length can
    /// never satisfy completeness checks (`stashBytes == expectedBodyBytes`), so its finished
    /// body would be discarded. `segmentLength == nil` keeps open-ended remainder semantics.
    public func expectedBodyBytes(offset: Int, expectedBytes: Int?, segmentLength: Int?) -> Int? {
        guard let segmentLength else {
            return expectedBodyBytes(offset: offset, expectedBytes: expectedBytes)
        }
        guard let remainder = expectedBodyBytes(offset: offset, expectedBytes: expectedBytes) else {
            return max(0, segmentLength)
        }
        return min(max(0, segmentLength), remainder)
    }

    /// How to incorporate a finished response given its HTTP status.
    public func writeDecision(httpStatus: Int) -> StaticRangeBodyWrite {
        switch httpStatus {
        case 206: return .append
        case 200: return .replaceWhole
        case 416: return .alreadyComplete
        default: return .failServer(status: httpStatus)
        }
    }

    /// After a 206 response body has been appended, decide whether the download is finished.
    /// Only meaningful for the `.append` path; 200/416 resolve via `writeDecision` directly.
    public func nextStep(partialSize: Int,
                         expectedBytes: Int?,
                         bodyBytes: Int) -> StaticRangeRemainderNext {
        if let expectedBytes {
            if partialSize >= expectedBytes { return .complete }
            if bodyBytes <= 0 { return .stalled }
            return .continueFrom(offset: partialSize)
        }
        // Unknown-size open-ended remainder: a successful response is the final body.
        return .complete
    }
}
