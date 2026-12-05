import Foundation

/// Pure refresh-time decisions for server-preparation rows.
///
/// Plex optimize and Emby convert jobs both have a period where the server is doing work but the
/// app has no URLSession transfer yet. `DownloadManager.refreshRecords()` still owns store updates,
/// diagnostics, and task launches; this policy keeps the fragile reattach/queue-pause predicates in
/// one tested place so relaunch recovery does not depend on duplicated inline filters.
public enum ServerPrepRefreshPolicy {
    public struct BackendCounts: Equatable, Sendable {
        public let plex: Int
        public let emby: Int

        public init(plex: Int = 0, emby: Int = 0) {
            self.plex = plex
            self.emby = emby
        }
    }

    public struct RefreshPlan: Equatable, Sendable {
        /// Unattached Plex/Emby server-prep rows that were found on this refresh turn.
        public let candidateKeys: [String]
        /// Rows that should be parked while the global queue is paused.
        public let parkWhileQueuePausedKeys: [String]
        /// Emby convert rows that should keep their server-side poller attached while queue-paused.
        public let pollEmbyWhileQueuePausedKeys: [String]
        /// Whether this refresh turn should schedule a resume/poller kick.
        public let shouldScheduleKick: Bool
        /// If `true`, the queue-paused kick should only resume Emby convert polling; otherwise it
        /// should run the normal server-prep scanner.
        public let kickEmbyOnly: Bool
        public let parkedCounts: BackendCounts
        public let kickCounts: BackendCounts

        public init(candidateKeys: [String] = [],
                    parkWhileQueuePausedKeys: [String] = [],
                    pollEmbyWhileQueuePausedKeys: [String] = [],
                    shouldScheduleKick: Bool = false,
                    kickEmbyOnly: Bool = false,
                    parkedCounts: BackendCounts = BackendCounts(),
                    kickCounts: BackendCounts = BackendCounts()) {
            self.candidateKeys = candidateKeys
            self.parkWhileQueuePausedKeys = parkWhileQueuePausedKeys
            self.pollEmbyWhileQueuePausedKeys = pollEmbyWhileQueuePausedKeys
            self.shouldScheduleKick = shouldScheduleKick
            self.kickEmbyOnly = kickEmbyOnly
            self.parkedCounts = parkedCounts
            self.kickCounts = kickCounts
        }
    }

    /// Continuation gate for the Plex optimize part poller. Task cancellation is the primary
    /// exit, but a delete can race the fresh-start chain before its Task handle is registered
    /// (and a concurrent reap can drop the queue row) — so every poll iteration must also verify
    /// the download it serves still exists AND still owns an in-flight slot. Either one going
    /// away means the poll loop is orphaned and must stop instead of hitting the server forever.
    public static func plexPrepPollerShouldContinue(rowExists: Bool, slotActive: Bool) -> Bool {
        rowExists && slotActive
    }

    /// Pollers one backend server may have at the base interval. This is the old worst case (the
    /// global cap of 5 jobs, each polling every 5 s, so 1 status request per second). Past it,
    /// every poller on that server slows proportionally, so raising the per-server submission
    /// bound never raises the request rate a rate-limited server (CrowdSec) sees; a longer queue
    /// only polls each row less often.
    public static let pollersAtBaseInterval = 5

    /// The sleep between one poller's status checks when `pollersOnServer` pollers (including this
    /// one) share its server.
    public static func pollInterval(base: TimeInterval, pollersOnServer: Int) -> TimeInterval {
        base * max(1, Double(pollersOnServer) / Double(pollersAtBaseInterval))
    }

    public enum ReattachDecision: Equatable, Sendable {
        case attach
        /// The row's server bucket is already at its cap; attach anyway and report it.
        case attachOverCap
    }

    /// Whether the recovery scanner may reattach a poller to an unattached server-prep row.
    ///
    /// Every row the scanner sees was already admitted: a Plex prep row stays `admitted` for its
    /// whole render, an Emby Convert row is `serverPrep` with a persisted job. Reattaching resumes
    /// that granted start; it is not a new start. The scanner therefore never waits for lane room:
    /// such a row is neither an occupant (no live work yet) nor a waiting request, so nothing else
    /// would ever revive it, and gating it on room that other rows hold left it in limbo for good
    /// (field report, 1.8.0 build 1667). A full bucket only grandfathers it, like relaunch
    /// adoption, and is reported so over-cap reattaches stay visible.
    public static func reattachDecision(laneHasRoom: Bool) -> ReattachDecision {
        laneHasRoom ? .attach : .attachOverCap
    }

    public static func isUnattachedServerPrepRow(_ record: DownloadRecord,
                                                 hasPlexPoller: Bool,
                                                 isActiveJob: Bool) -> Bool {
        if DownloadRetryPolicy.isPlexServerPrepResumeCandidate(record) {
            return !hasPlexPoller
        }
        return shouldPollEmbyServerPrepWhileQueuePaused(record) && !isActiveJob
    }

    /// Queue pause stops new transfers, but an already-created Emby server-side convert job should
    /// keep polling until it hands off/finishes. Otherwise a global pause can strand persistent Emby
    /// Sync work in `.preparing` even though no bytes are being downloaded locally.
    public static func shouldPollEmbyServerPrepWhileQueuePaused(_ record: DownloadRecord) -> Bool {
        let backend = record.metadata?.resolvedBackendKind(ratingKey: record.ratingKey)
            ?? DownloadBackendKind(ratingKeyPrefix: record.ratingKey)
        return record.status == .preparing
            && backend == .emby
            && record.metadata?.resolvedResumeMode(ratingKey: record.ratingKey) == .serverPrepThenStatic
            && record.metadata?.resolvedDownloadLane() == .optimize
            && record.metadata?.embyConvertJobID != nil
    }

    public static func refreshPlan(records: [DownloadRecord],
                                   isQueuePaused: Bool,
                                   refreshKickScheduled: Bool,
                                   refreshKickRecent: Bool,
                                   hasPlexPoller: (String) -> Bool,
                                   isActiveJob: (String) -> Bool) -> RefreshPlan {
        let candidates = records.filter { record in
            isUnattachedServerPrepRow(record,
                                      hasPlexPoller: hasPlexPoller(record.ratingKey),
                                      isActiveJob: isActiveJob(record.ratingKey))
        }
        guard !candidates.isEmpty else { return RefreshPlan() }

        let canKick = !refreshKickScheduled && !refreshKickRecent
        if isQueuePaused {
            let pollEmby = candidates.filter(shouldPollEmbyServerPrepWhileQueuePaused)
            let park = candidates.filter { !shouldPollEmbyServerPrepWhileQueuePaused($0) }
            return RefreshPlan(candidateKeys: candidates.map(\.ratingKey),
                               parkWhileQueuePausedKeys: park.map(\.ratingKey),
                               pollEmbyWhileQueuePausedKeys: pollEmby.map(\.ratingKey),
                               shouldScheduleKick: canKick && !pollEmby.isEmpty,
                               kickEmbyOnly: true,
                               parkedCounts: backendCounts(for: park),
                               kickCounts: backendCounts(for: pollEmby))
        }

        return RefreshPlan(candidateKeys: candidates.map(\.ratingKey),
                           shouldScheduleKick: canKick,
                           kickEmbyOnly: false,
                           kickCounts: backendCounts(for: candidates))
    }

    private static func backendCounts(for records: [DownloadRecord]) -> BackendCounts {
        var plex = 0
        var emby = 0
        for record in records {
            switch record.metadata?.resolvedBackendKind(ratingKey: record.ratingKey)
                ?? DownloadBackendKind(ratingKeyPrefix: record.ratingKey) {
            case .plex:
                plex += 1
            case .emby:
                emby += 1
            case .jellyfin:
                break
            }
        }
        return BackendCounts(plex: plex, emby: emby)
    }
}
