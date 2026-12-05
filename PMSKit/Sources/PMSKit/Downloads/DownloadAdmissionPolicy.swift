import Foundation

/// Which concurrency lane a download occupies while it is admitted (downloads overhaul P4).
public enum DownloadAdmissionLane: String, Sendable, Equatable, Codable, CaseIterable {
    /// A byte-range or as-is file transfer (originals, rendered Plex Parts, converted Emby files).
    case staticFile
    /// A Plex optimize or Emby Convert job rendering on the server.
    case serverPreparation
    /// A live forward-only stream (Jellyfin transcode or remux, Emby remux).
    case liveForward
}

/// Who asked for a start. Explicit row actions are served before automatic ones; within a class
/// the oldest request goes first. The origin orders requests only; it never lifts a cap.
public enum DownloadAdmissionOrigin: Int, Sendable, Equatable, Comparable {
    case user = 0
    case automatic = 1

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A row that already uses a lane: observed active work, or a start the coordinator spawned whose
/// row is not observable as active yet (a reservation).
public struct DownloadAdmissionOccupant: Sendable, Equatable {
    public let id: String
    public let lane: DownloadAdmissionLane
    /// The backend server the row's work runs on (`DownloadAdmissionServerKey`). Server
    /// preparation is capped per server, so one server's jobs never block another's.
    public let server: String?

    public init(id: String, lane: DownloadAdmissionLane, server: String? = nil) {
        self.id = id
        self.lane = lane
        self.server = server
    }
}

/// A row waiting for a lane.
public struct DownloadAdmissionRequest: Sendable, Equatable {
    public let id: String
    public let lane: DownloadAdmissionLane
    public let origin: DownloadAdmissionOrigin
    public let requestedAt: TimeInterval
    /// Backoff: the request is not eligible before this time.
    public let eligibleAt: TimeInterval
    /// See `DownloadAdmissionOccupant.server`.
    public let server: String?

    public init(id: String, lane: DownloadAdmissionLane, origin: DownloadAdmissionOrigin,
                requestedAt: TimeInterval, eligibleAt: TimeInterval? = nil,
                server: String? = nil) {
        self.id = id
        self.lane = lane
        self.origin = origin
        self.requestedAt = requestedAt
        self.eligibleAt = eligibleAt ?? requestedAt
        self.server = server
    }
}

/// Concurrency limits derived from the user's simultaneous-download setting.
///
/// The setting bounds byte transfers. Server preparation (#414) is not a transfer: a submitted
/// Plex optimize or Emby Convert job renders on the server while the app is suspended, so prep
/// rows have their own bound, counted per backend server, and never use a transfer slot. A
/// finished render takes a static slot only when it hands off (`mayHandOffToStatic`).
public struct DownloadAdmissionLimits: Sendable, Equatable {
    public static let supportedTotals = 1...5
    public static let defaultTotal = 3
    /// Server jobs submitted at once to ONE backend server, whatever the transfer setting. This
    /// is a queueing bound, not a render bound: the server's own transcoder settings decide how
    /// many render concurrently, and the rest wait in the server's queue, so a batch queued
    /// before bed is all on the server while the app is suspended. Large enough for a full
    /// season; a safety bound against runaway submission, not a user-visible limit.
    public static let maximumServerPreparationsPerServer = 25
    /// New server jobs granted to one server in a single admission pass. Submission costs
    /// several requests (metadata, create, side assets); the pump re-runs after
    /// `serverPreparationSubmissionSpacing` for the rest, so a big batch reaches a server that
    /// sits behind rate limiting (CrowdSec) as a trickle, not a burst.
    public static let serverPreparationSubmissionsPerPass = 2
    public static let serverPreparationSubmissionSpacing: TimeInterval = 2

    /// Whether a lane's occupants and grants count toward `maximumTotal`.
    public static func countsTowardTotal(_ lane: DownloadAdmissionLane) -> Bool {
        lane != .serverPreparation
    }

    public let maximumTotal: Int
    public let maximumByLane: [DownloadAdmissionLane: Int]

    /// `serverPreparationsPerServer` exists for tests that need a full (or zero-room) prep bucket.
    public init(maximumTotal: Int,
                serverPreparationsPerServer: Int = Self.maximumServerPreparationsPerServer) {
        let total = min(max(maximumTotal, Self.supportedTotals.lowerBound),
                        Self.supportedTotals.upperBound)
        self.maximumTotal = total
        self.maximumByLane = [
            .staticFile: max(1, total - 1),
            .serverPreparation: max(0, serverPreparationsPerServer),
            .liveForward: 1,
        ]
    }
}

/// The one admission window every download start goes through (P4.1). Pure: the manager-owned
/// coordinator supplies current limits, observed occupancy and reservations and starts the grants.
public enum DownloadAdmissionPolicy {
    /// Backoff after a deferred start (backend unavailable): 1, 5, 15, 30, then 60 s.
    public static let deferralBackoffSeconds: [TimeInterval] = [1, 5, 15, 30, 60]

    public static func deferralDelay(afterAttempt step: Int) -> TimeInterval {
        let index = min(max(step, 0), deferralBackoffSeconds.count - 1)
        return deferralBackoffSeconds[index]
    }

    /// The lane a row that has not started yet will use.
    public static func lane(backend: DownloadBackendKind,
                            downloadLane: DownloadLane) -> DownloadAdmissionLane {
        switch downloadLane {
        case .original: return .staticFile
        case .compatibleRemux: return .liveForward
        case .optimize:
            return backend == .jellyfin ? .liveForward : .serverPreparation
        }
    }

    /// The requests to start now, in order. Occupants over a cap (work the OS or a poller still
    /// owned at relaunch, or a server-prep row that handed off into a full static lane) are counted
    /// as they are: nothing new enters that lane until it is back under its cap.
    public static func grants(
        limits: DownloadAdmissionLimits,
        occupants: [DownloadAdmissionOccupant],
        requests: [DownloadAdmissionRequest],
        now: TimeInterval,
        queuePaused: Bool,
        pauseExemptIDs: Set<String> = []
    ) -> [DownloadAdmissionRequest] {
        var seen = Set<String>()
        let distinct = occupants.filter { seen.insert($0.id).inserted }
        var counts = Dictionary(grouping: distinct, by: { LaneSlot($0.lane, server: $0.server) })
            .mapValues(\.count)
        var total = distinct.filter { DownloadAdmissionLimits.countsTowardTotal($0.lane) }.count
        var prepGrantsByServer: [String?: Int] = [:]
        let ordered = requests
            .filter { !seen.contains($0.id) && $0.eligibleAt <= now }
            .filter { !queuePaused || pauseExemptIDs.contains($0.id) }
            .sorted {
                ($0.origin, $0.requestedAt, $0.id) < ($1.origin, $1.requestedAt, $1.id)
            }
        var result: [DownloadAdmissionRequest] = []
        var granted = Set<String>()
        for request in ordered {
            let countsTowardTotal = DownloadAdmissionLimits.countsTowardTotal(request.lane)
            if countsTowardTotal, total >= limits.maximumTotal { continue }
            guard granted.insert(request.id).inserted else { continue }
            let slot = LaneSlot(request.lane, server: request.server)
            let limit = limits.maximumByLane[request.lane] ?? 1
            guard counts[slot, default: 0] < limit else { continue }
            if request.lane == .serverPreparation {
                guard prepGrantsByServer[request.server, default: 0]
                        < DownloadAdmissionLimits.serverPreparationSubmissionsPerPass else { continue }
                prepGrantsByServer[request.server, default: 0] += 1
            }
            result.append(request)
            counts[slot, default: 0] += 1
            if countsTowardTotal { total += 1 }
        }
        return result
    }

    /// Whether an admitted row may move into `lane` before it creates server or encoder work
    /// (P4.5: a Plex original falling back to optimize, an Emby negotiation rerouted to Convert).
    /// The row's own occupancy is not counted against it.
    public static func mayEnter(_ lane: DownloadAdmissionLane, id: String,
                                server: String? = nil,
                                occupants: [DownloadAdmissionOccupant],
                                limits: DownloadAdmissionLimits) -> Bool {
        var seen: Set<String> = [id]
        let others = occupants.filter { seen.insert($0.id).inserted }
        if DownloadAdmissionLimits.countsTowardTotal(lane),
           others.filter({ DownloadAdmissionLimits.countsTowardTotal($0.lane) }).count
            >= limits.maximumTotal { return false }
        let slot = LaneSlot(lane, server: server)
        let inLane = others.filter { LaneSlot($0.lane, server: $0.server) == slot }.count
        return inLane < (limits.maximumByLane[lane] ?? 1)
    }

    /// #414: whether a server-prep row whose render finished may start its byte transfer now. It
    /// needs a static slot and a transfer slot like any static start; its own prep occupancy is
    /// not counted against it. Until then it waits; the manager no longer counts a waiting render
    /// as a server-prep occupant, so the next queued job can reach the server meanwhile.
    public static func mayHandOffToStatic(id: String, occupants: [DownloadAdmissionOccupant],
                                          limits: DownloadAdmissionLimits) -> Bool {
        mayEnter(.staticFile, id: id, occupants: occupants, limits: limits)
    }

    /// The capacity bucket a row counts against: server preparation per backend server, the
    /// transfer lanes app-wide (byte transfers share the device's bandwidth and storage).
    struct LaneSlot: Hashable {
        let lane: DownloadAdmissionLane
        let server: String?
        init(_ lane: DownloadAdmissionLane, server: String?) {
            self.lane = lane
            self.server = lane == .serverPreparation ? server : nil
        }
    }

    /// Whether a pass withheld an otherwise grantable server-prep request only because of the
    /// per-pass submission spacing, so the pump must run again after the spacing interval.
    public static func serverPrepSubmissionsWithheld(
        limits: DownloadAdmissionLimits,
        occupants: [DownloadAdmissionOccupant],
        requests: [DownloadAdmissionRequest],
        grants: [DownloadAdmissionRequest],
        now: TimeInterval,
        queuePaused: Bool,
        pauseExemptIDs: Set<String> = []
    ) -> Bool {
        let granted = Set(grants.map(\.id))
        let occupiedIDs = Set(occupants.map(\.id))
        let remaining = requests.filter {
            $0.lane == .serverPreparation && !granted.contains($0.id) && !occupiedIDs.contains($0.id)
                && $0.eligibleAt <= now && (!queuePaused || pauseExemptIDs.contains($0.id))
        }
        guard !remaining.isEmpty else { return false }
        let after = occupants + grants.map { .init(id: $0.id, lane: $0.lane, server: $0.server) }
        return remaining.contains { request in
            mayEnter(.serverPreparation, id: request.id, server: request.server,
                     occupants: after, limits: limits)
        }
    }

    /// The earliest time a currently ineligible request becomes eligible, for the pump's timer.
    public static func nextEligibleTime(requests: [DownloadAdmissionRequest],
                                        now: TimeInterval) -> TimeInterval? {
        requests.map(\.eligibleAt).filter { $0 > now }.min()
    }
}

/// The per-server bucket a row's server preparation counts against: the backend plus its stable
/// server identity (Plex machineIdentifier, Jellyfin/Emby serverId), else its normalized base URL.
/// A row with no recorded server shares one bucket per backend, which is never worse than the old
/// global bound.
public enum DownloadAdmissionServerKey {
    public static func key(for metadata: OfflineMetadata?, ratingKey: String) -> String {
        let backend = metadata?.resolvedBackendKind(ratingKey: ratingKey)
            ?? DownloadBackendKind(ratingKeyPrefix: ratingKey)
        if let id = metadata?.backendServerID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return "\(backend.rawValue)|id:\(id)"
        }
        if let base = metadata?.backendBaseURLString, let url = URL(string: base),
           let host = url.host?.lowercased() {
            let port = url.port.map { ":\($0)" } ?? ""
            return "\(backend.rawValue)|url:\(host)\(port)"
        }
        return "\(backend.rawValue)|unknown"
    }
}
