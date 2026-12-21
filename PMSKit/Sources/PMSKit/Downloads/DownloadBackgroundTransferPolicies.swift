import Foundation

// MARK: - BackgroundDownloadTaskIdentity

/// Pure best-effort matching from a surviving background URLSession task back to a download row.
///
/// Current tasks carry their exact row and attempt in `taskDescription`. Request URLs are never
/// ownership: they are mutable and backend-specific.
public enum BackgroundDownloadTaskIdentity {
    public enum MarkerVersion: Sendable, Equatable {
        case unmarked
        case currentSegmentV3
        case currentAttemptV2

        public var isCurrent: Bool {
            self == .currentSegmentV3 || self == .currentAttemptV2
        }
    }

    public static func ratingKey(taskDescription: String?,
                                 knownKeys: Set<String>) -> String? {
        let normalizedDescription = taskDescription.map {
            DownloadAttemptMarker.ratingKey(
                fromTaskDescription: StaticRangeSegmentMarker.ratingKey(fromTaskDescription: $0))
        }
        if let normalizedDescription, knownKeys.contains(normalizedDescription) {
            return normalizedDescription
        }
        return nil
    }

    /// Typed ownership token from either current task-description format. `nil` is unowned and
    /// therefore never adoptable.
    public static func attemptIdentity(taskDescription: String?) -> DownloadAttemptID? {
        StaticRangeSegmentMarker.attemptIdentity(taskDescription)
            ?? DownloadAttemptMarker.attemptIdentity(fromTaskDescription: taskDescription)
    }

    public static func markerVersion(taskDescription: String?) -> MarkerVersion {
        switch StaticRangeSegmentMarker.version(taskDescription) {
        case .currentV3: return .currentSegmentV3
        case nil: break
        }
        switch DownloadAttemptMarker.version(fromTaskDescription: taskDescription) {
        case .currentV2: return .currentAttemptV2
        case nil: return .unmarked
        }
    }
}

// MARK: - BackgroundDownloadProgressPolicy

/// Last emitted durable-progress diagnostic for a background static-range task.
public struct BackgroundRangeProgressDiagnosticSnapshot: Sendable, Equatable {
    public let time: Date
    public let bytes: Int

    public init(time: Date, bytes: Int) {
        self.time = time
        self.bytes = bytes
    }
}

/// Pure progress-derived decisions for the background download transfer engine.
public enum BackgroundDownloadProgressPolicy {
    /// Recover the final-size estimate for a row adopted on relaunch (#169). `progress` was computed
    /// as `bytes / expected`, so invert it; nil when there is no usable signal.
    public static func derivedExpectedBytes(_ record: DownloadRecord) -> Int? {
        derivedExpectedBytes(downloadedBytes: record.bytes, progress: record.progress)
    }

    public static func derivedExpectedBytes(downloadedBytes: Int, progress: Double) -> Int? {
        guard downloadedBytes > 0, progress > 0.0001 else { return nil }
        let expected = Int((Double(downloadedBytes) / min(progress, 1.0)).rounded())
        return expected > 0 ? expected : nil
    }

    /// Decide whether to emit a durable range-progress breadcrumb. The first callback and first
    /// observation always log; otherwise the diagnostic is throttled by either time or byte movement.
    public static func shouldRecordRangeProgress(last: BackgroundRangeProgressDiagnosticSnapshot?,
                                                 now: Date,
                                                 totalBytes: Int,
                                                 byteInterval: Int,
                                                 isFirstCallback: Bool) -> Bool {
        guard !isFirstCallback else { return true }
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last.time)
        let byteDelta = totalBytes - last.bytes
        return elapsed >= 10 || byteDelta >= byteInterval
    }

    /// Decide whether to publish a UI refresh for transfer progress. Completion always publishes
    /// even if it arrives inside the normal throttle window.
    public static func shouldNotifyProgressChange(lastNotification: Date?,
                                                  now: Date,
                                                  progress: Double,
                                                  interval: TimeInterval) -> Bool {
        (lastNotification.map { now.timeIntervalSince($0) >= interval } ?? true)
            || progress >= 1.0
    }
}

// MARK: - BackgroundRangeCompletionPolicy

public enum BackgroundRangeRequestReason: String, Sendable, Equatable {
    /// The transfer engine no longer has the authenticated base request needed to create the next
    /// open-ended remainder, so the manager/backend layer must rebuild one from the durable partial.
    case requestRebuildNeeded
    /// A legacy closed-Range task was dropped on reattach; rebuild an authenticated open-ended
    /// remainder from the durable partial.
    case unownedRangeRejected
    /// The pinned HTTP validator changed. The stale partial was discarded and the manager/backend
    /// layer must rebuild an authenticated request to restart from byte 0.
    case validatorChanged
    /// The server rejected a static Range request as unauthorized/forbidden. The durable partial
    /// remains valid, but the manager/backend layer should mint a fresh per-row download request
    /// instead of blindly retrying the same forbidden URL/session.
    case serverAuthorizationRejected
}

public enum BackgroundRangeCompletionDisposition: Sendable, Equatable {
    case successAlreadyHandled
    case cancelled
    /// B09: the OS cancelled the task (Background App Refresh disabled, insufficient system
    /// resources, force quit). Park the row at its durable checkpoint as a resumable interruption.
    case parkSystemInterrupted
    case requestNeeded(BackgroundRangeRequestReason)
    case pauseResumable
}

/// Pure terminal mapping for static byte-range URLSession task completion after any immediate
/// transient retry attempt has declined.
public enum BackgroundRangeCompletionPolicy {
    public static func disposition(hasError: Bool,
                                   errorCode: Int?,
                                   hasRequest: Bool,
                                   isSystemInitiatedCancel: Bool = false) -> BackgroundRangeCompletionDisposition {
        guard hasError else { return .successAlreadyHandled }
        if errorCode == NSURLErrorCancelled {
            return isSystemInitiatedCancel ? .parkSystemInterrupted : .cancelled
        }
        return hasRequest ? .pauseResumable : .requestNeeded(.requestRebuildNeeded)
    }
}

// MARK: - BackgroundReattachTaskGatePolicy

/// Gate in front of reattach's task classification (B02).
///
/// Pause and cancel remove a task's tracking and persist their row state synchronously, then cancel
/// the URLSession task asynchronously. A reattach enumeration (relaunch or scene-active foreground)
/// that lands in that window still sees the task. Adopting it would force the row back to
/// `.downloading`, and its rebuild branch would re-queue a paused row.
public enum BackgroundReattachTaskGatePolicy {
    public enum Disposition: Equatable, Sendable {
        /// A pause, cancel or supersede already owns this task's teardown; do not touch it.
        case leaveAlone
        /// The row is paused but nothing in this process is tearing the task down (for example an
        /// OS-resumed task after relaunch). Cancel it; never adopt or rebuild a paused row.
        case cancelForPausedRow
        /// Continue with the normal adopt / reject / rebuild classification.
        case classify
    }

    public static func disposition(isSuperseded: Bool,
                                   isCanceling: Bool,
                                   isAttemptHalted: Bool,
                                   rowStatus: DownloadStatus?,
                                   finishedCurrentSegment: Bool = false) -> Disposition {
        if isSuperseded || isCanceling || isAttemptHalted { return .leaveAlone }
        if rowStatus == .paused { return finishedCurrentSegment ? .leaveAlone : .cancelForPausedRow }
        return .classify
    }

    /// Whether reattach may write `.downloading` (adoption) or `.queued` (rebuild) for a row. The
    /// row is re-read at write time because a pause can land after classification.
    public static func mayWriteActiveStatus(currentStatus: DownloadStatus?,
                                            isAttemptHalted: Bool) -> Bool {
        guard let currentStatus, !isAttemptHalted else { return false }
        return currentStatus != .paused
    }
}

// MARK: - BackgroundDownloadPauseCancellationPolicy

/// Pure pause/cancel race decisions for background transfer callbacks.
public enum BackgroundDownloadPauseCancellationPolicy {
    /// A delayed cancel/resumeData callback may mark the row paused only while the visible row is
    /// still in an active pre-terminal state and no replacement URLSession task has taken ownership.
    public static func pauseStillApplies(status: DownloadStatus?,
                                         hasReplacementTask: Bool) -> Bool {
        guard status == .queued || status == .downloading else { return false }
        return !hasReplacementTask
    }

    /// Starting the static Range remainder can throw during user pause/delete races. A halted row or explicit
    /// cancellation is owned by the pause/delete path and should not be surfaced as a transfer error.
    public static func shouldSuppressRangeStartFailure(isHalted: Bool,
                                                       isCancellation: Bool) -> Bool {
        isHalted || isCancellation
    }
}

// MARK: - DownloadEncoderTeardownPolicy

/// Pure terminal cleanup decision for backend live encoders created by download/transcode lanes.
///
/// The app layer owns service calls and mutable play-session maps. This policy pins when a terminal
/// transition should fire a best-effort ActiveEncodings teardown and when it should only log that a
/// persisted playSession belongs to a different server lane.
public enum DownloadEncoderTeardownPolicy {
    public enum Decision: Equatable, Sendable {
        case none
        case stop(playSessionID: String)
        case skip(reason: String)
    }

    public static let serverMismatchReason = "server_mismatch"

    /// `rowRemoved` marks the delete path: the store row is already gone and the caller is holding
    /// the last snapshot of it, so the persisted `playSessionID` is about to be destroyed with no
    /// later launch sweep able to retry — that is the one context where the persisted-psid branch
    /// must itself issue the `.stop` (JF-F5: after a relaunch the transient map is empty, so
    /// deleting a non-terminal row used to drop the only encoder handle without any teardown).
    /// Rows still in the store stay `.none` here on purpose: terminal rows are the launch sweep's
    /// job (a once-per-launch retry loop), and firing from every `releaseInFlight` would re-send
    /// the DELETE on every refresh tick while a server is unreachable.
    public static func decision(backend: DownloadBackendKind,
                                transientPlaySessionID: String?,
                                metadata: OfflineMetadata?,
                                sessionAvailable: Bool,
                                sessionMatchesPersistedServer: Bool?,
                                rowRemoved: Bool = false) -> Decision {
        if let transientPlaySessionID, !transientPlaySessionID.isEmpty {
            guard sessionAvailable else { return .none }
            if let sessionMatchesPersistedServer, !sessionMatchesPersistedServer { return .none }
            return .stop(playSessionID: transientPlaySessionID)
        }

        guard let metadata,
              let persistedPlaySessionID = metadata.playSessionID,
              !persistedPlaySessionID.isEmpty,
              metadata.resolvedBackendKind(ratingKey: metadata.ratingKey) == backend,
              sessionAvailable else {
            return .none
        }
        if sessionMatchesPersistedServer == false {
            return .skip(reason: serverMismatchReason)
        }
        guard rowRemoved, sessionMatchesPersistedServer == true else { return .none }
        return .stop(playSessionID: persistedPlaySessionID)
    }
}
