import Foundation

// MARK: - PlexOptimizeDeadlinePolicy

/// Persisted wall-clock deadline for a Plex server-side optimize attempt.
///
/// Healthy metadata polls can succeed forever without ever producing a new Part (stalled/paused
/// queue item, lost queue ownership, or an inert completed item). The start instant lives in
/// `OfflineMetadata`, so relaunching cannot reset this deadline and resume an immortal poll loop.
public enum PlexOptimizeDeadlinePolicy {
    public static let maximumDurationSeconds: TimeInterval = 24 * 60 * 60

    public static func isExpired(startedAtEpochSeconds: TimeInterval,
                                 nowEpochSeconds: TimeInterval) -> Bool {
        guard startedAtEpochSeconds.isFinite, nowEpochSeconds.isFinite else { return true }
        // A future timestamp can result from a corrected clock. Do not instantly fail it; measure
        // from zero elapsed until wall time catches up.
        let elapsed = max(0, nowEpochSeconds - startedAtEpochSeconds)
        return elapsed >= maximumDurationSeconds
    }
}

// MARK: - PlexOptimizeCompletionPolicy

/// Terminal-state interpretation for Plex's type-42 background-processing queue.
///
/// Plex can report an optimize item complete before the new `Media`/`Part` is visible from the
/// library metadata endpoint. That indexing gap is normal, but a completed queue item must not be
/// treated exactly like an indefinitely-running transcode. Give metadata a bounded grace period,
/// then surface a retryable failure if the rendered part still cannot be identified.
public enum PlexOptimizeCompletionPolicy {
    public static let metadataIndexingGraceSeconds: TimeInterval = 120

    public enum Outcome: Equatable, Sendable {
        case active
        case succeeded
        case failed
    }

    public enum MissingPartAction: Equatable, Sendable {
        case keepPolling
        case failMissingOutput
    }

    /// The single type-42 vocabulary for "this job finished" (lowercased). The poll's completion
    /// check and the queue cleanup/cancel guards (`BackgroundProcessingItems`) must agree, or a
    /// state one side treats as finished is polled forever by the other.
    public static let completedStates: Set<String> = ["complete", "completed", "successful", "success", "done"]

    public static func isCompleted(state: String?) -> Bool {
        guard let normalized = state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return completedStates.contains(normalized)
    }

    /// Plex ends a failed job in one of two ways (checked against 1.43.6): `failed` when it cannot
    /// use the request, or `complete` with a failed count when the conversion itself failed.
    static let failedStates: Set<String> = ["failed", "error"]

    public static func outcome(state: String?, successfulCount: Int?, failedCount: Int?) -> Outcome {
        if let state, failedStates.contains(state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            return .failed
        }
        guard isCompleted(state: state) else { return .active }
        if (failedCount ?? 0) > 0 && (successfulCount ?? 0) == 0 { return .failed }
        return .succeeded
    }

    /// `metadataIndexed` is whether THIS poll iteration successfully fetched the item's library
    /// metadata and still found no rendered part. The deadline may only fire on such an
    /// iteration: wall time spent while the metadata endpoint is failing proves nothing about the
    /// part being missing, and failing there would contradict the poll-health policy's tolerance
    /// of long degraded windows.
    public static func missingPartAction(outcome: Outcome,
                                         firstSuccessObservedAt: TimeInterval?,
                                         now: TimeInterval,
                                         metadataInspected: Bool) -> MissingPartAction {
        guard outcome == .succeeded, let firstSuccessObservedAt, metadataInspected else {
            return .keepPolling
        }
        let elapsed = max(0, now - firstSuccessObservedAt)
        return elapsed >= metadataIndexingGraceSeconds ? .failMissingOutput : .keepPolling
    }
}
