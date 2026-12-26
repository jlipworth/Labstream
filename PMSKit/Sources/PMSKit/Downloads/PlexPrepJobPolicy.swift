import Foundation

/// What Retry and the static hand-off do with the Plex optimize job a prep row already named (#478).
///
/// A Plex prep row names its server job by a unique queue title. Before the row drops that title,
/// the job must either be picked up again or have a durable cancel. Only the row's own title is
/// ever cancelled, and evidence that does not settle the question keeps the job.
public enum PlexPrepJobPolicy {
    /// The row's own queue item, as one lookup by exact title saw it.
    public enum Job: Equatable, Sendable {
        /// The queue could not be read.
        case unavailable
        /// The queue was read and holds no item with this title.
        case absent
        /// Waiting, rendering, or in a state this app does not know.
        case unfinished(itemID: Int?)
        /// The server gave up on it.
        case failed
        case finished(itemID: Int?)

        public init(itemID: Int?, state: String?, successfulCount: Int?, failedCount: Int?) {
            switch PlexOptimizeCompletionPolicy.outcome(
                state: state, successfulCount: successfulCount, failedCount: failedCount) {
            case .succeeded: self = .finished(itemID: itemID)
            case .failed: self = .failed
            case .active:
                let normalized = state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                self = normalized == "error" || normalized == "failed" ? .failed : .unfinished(itemID: itemID)
            }
        }

        /// The queue showed the item, so its create landed.
        public var wasSeen: Bool {
            switch self {
            case .unavailable, .absent: return false
            case .unfinished, .failed, .finished: return true
            }
        }
    }

    public enum Retry: Equatable, Sendable {
        /// Keep the attempt and its queue title and go on polling the same job.
        case reattach
        /// The job can no longer produce this download. Record its cancel, then start over.
        case replace
    }

    /// `outputProvenMissing`: a poll of this attempt already waited for the finished job's part and
    /// did not find it, and it is still not listed. Being merely not visible yet proves nothing.
    public static func retry(job: Job, outputProvenMissing: Bool,
                             createDispatchedAt: TimeInterval?, now: TimeInterval) -> Retry {
        switch job {
        case .unfinished:
            return .reattach
        case .unavailable:
            // Nothing is known about the job. The poll waits for the server and decides then.
            return .reattach
        case .failed:
            return .replace
        case .absent:
            // Deleted, lost, or never created. A create sent moments ago may still show up.
            guard let createDispatchedAt else { return .replace }
            return max(0, now - createDispatchedAt) < PlexOptimizePrepPolicy.createVisibilityGraceSeconds
                ? .reattach : .replace
        case .finished:
            // The poll gives Plex time to list the part. Only its verdict ends the wait.
            return outputProvenMissing ? .replace : .reattach
        }
    }

    /// Whether a replaced attempt still has something on the server, or may get it later.
    /// An absent job may only be hidden from the account that is signed in now, so it is owed even
    /// after its create was confirmed.
    public static func replacementOwesCancel(job: Job, createWasDispatched: Bool) -> Bool {
        switch job {
        case .unfinished, .failed, .unavailable: return true
        case .finished: return false // A finished render stays on the server (D2).
        case .absent: return createWasDispatched
        }
    }

    public enum Handoff: Equatable, Sendable {
        /// The row has no unfinished job of its own.
        case nothingOwed
        /// The adopted render is not from the row's job, which is unfinished or may still appear.
        case cancel
        /// The job may be unfinished but the adopted render could be its own. Record the cancel and
        /// keep the row's claim, so nothing is cancelled while the row exists.
        case cancelAfterRowIsGone
    }

    /// A job seen in the queue counts even when an older build recorded no dispatch for it.
    public static func handoff(job: Job, createWasDispatched: Bool, adopted part: Part) -> Handoff {
        switch job {
        case .finished, .failed:
            return .nothingOwed
        case .absent:
            // It may still appear, or be hidden from this account. The cleanup keeps finished renders.
            return createWasDispatched ? .cancel : .nothingOwed
        case .unavailable:
            return createWasDispatched ? .cancelAfterRowIsGone : .nothingOwed
        case .unfinished(let itemID):
            guard let itemID, let renderedBy = OptimizedVersionMatch.renderJobID(of: part) else {
                return .cancelAfterRowIsGone
            }
            return renderedBy == itemID ? .nothingOwed : .cancel
        }
    }
}
