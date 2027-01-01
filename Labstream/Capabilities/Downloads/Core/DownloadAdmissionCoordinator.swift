import Combine
import Foundation
import PMSKit

/// The in-memory half of the one admission window (downloads overhaul P4.2).
///
/// Lane occupancy is not owned here: the manager observes it from persisted lifecycle plus live
/// work, so pause, failure, finalizing and delete free a lane without any release call. This type
/// holds only what persistence cannot: a supervised start per row (spawned but not yet proven,
/// fenced by a generation so a stale continuation can never settle its successor), request
/// ordering and backoff, and the row-scoped pause exemptions. Waiting requests themselves are
/// durable rows (`planned`, or paused/failed with a `retryRequested` intent). Request ORDER
/// (origin and request time) is also saved to a small side file when the manager attaches one,
/// so a relaunch keeps first-come-first-served instead of pushing yesterday's queue behind
/// today's taps. Order only sorts requests; it never lifts a cap, so a lost or stale file is
/// harmless (rows then fall back to automatic, oldest-first).
@MainActor
final class DownloadAdmissionCoordinator {
    struct Supervision: Equatable {
        let generation: UUID
        var lane: DownloadAdmissionLane
        let origin: DownloadAdmissionOrigin
    }

    struct RequestState: Equatable {
        var origin: DownloadAdmissionOrigin
        var requestedAt: TimeInterval
        var eligibleAt: TimeInterval
        var deferrals: Int
    }

    private(set) var supervised: [String: Supervision] = [:]
    private(set) var requestStates: [String: RequestState] = [:]
    private(set) var pauseExemptions: Set<String> = []
    /// Startup recovery has reattached tasks and pollers; nothing is granted before (P4.2).
    var recoveryComplete = false
    /// Injectable clock for backoff (tests drive it).
    var now: () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }

    private let defaults: UserDefaults
    private var orderFileURL: URL?
    static let orderFileName = "admission-order-v1.json"
    /// Saved order older than this is dropped on load (a row that waited that long has a fresh
    /// request by now or is gone).
    static let persistedOrderMaxAge: TimeInterval = 30 * 24 * 60 * 60

    private struct PersistedOrder: Codable, Equatable {
        var origin: Int
        var requestedAt: TimeInterval
    }
    private var preferenceObservation: AnyCancellable?
    private var lastObservedLimits: DownloadAdmissionLimits
    var onLimitsChange: (() -> Void)?

    /// Read at every gate, including recovery, so no pass can use a stale preference.
    var limits: DownloadAdmissionLimits {
        DownloadAdmissionLimits(
            maximumTotal: PlaybackPreferences.simultaneousDownloads(defaults: defaults),
            serverPreparationsPerServer: serverPreparationsPerServerOverride
                ?? DownloadAdmissionLimits.maximumServerPreparationsPerServer)
    }
    /// Tests only: shrink the per-server prep bucket to exercise a full lane.
    var serverPreparationsPerServerOverride: Int?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lastObservedLimits = DownloadAdmissionLimits(
            maximumTotal: PlaybackPreferences.simultaneousDownloads(defaults: defaults))
        // Observe only this key: unrelated preferences must not fan out admission work.
        preferenceObservation = defaults.publisher(for: \.simultaneousDownloads, options: [.new])
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let current = self.limits
                    guard current != self.lastObservedLimits else { return }
                    self.lastObservedLimits = current
                    // Only wake admission. Running work, generations and requests are untouched.
                    self.onLimitsChange?()
                }
            }
    }

    /// Record (or refresh the origin of) a waiting request. An explicit user request upgrades an
    /// automatic one and becomes eligible immediately; a repeated request keeps its place.
    func noteRequest(_ id: String, origin: DownloadAdmissionOrigin) {
        let time = now()
        if var existing = requestStates[id] {
            if origin < existing.origin {
                existing.origin = origin
                existing.eligibleAt = time
                existing.deferrals = 0
            }
            requestStates[id] = existing
        } else {
            requestStates[id] = RequestState(origin: origin, requestedAt: time,
                                             eligibleAt: time, deferrals: 0)
        }
        persistOrder()
    }

    /// Note several new requests in the order given (a season plan, oldest episode first), each a
    /// distinct instant so the order survives the policy's sort.
    func noteRequestsInOrder(_ ids: [String], origin: DownloadAdmissionOrigin) {
        let base = now()
        for (offset, id) in ids.enumerated() where requestStates[id] == nil {
            let time = base + Double(offset) * 0.001
            requestStates[id] = RequestState(origin: origin, requestedAt: time,
                                             eligibleAt: time, deferrals: 0)
        }
        persistOrder()
    }

    // MARK: - Order persistence

    /// Load saved order from `directory` and save there from now on. Called once at manager init,
    /// before any request is noted; in-memory state already present wins over the file.
    func attachOrderPersistence(directory: URL) {
        let url = directory.appendingPathComponent(Self.orderFileName)
        orderFileURL = url
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([String: PersistedOrder].self, from: data) else {
            return
        }
        let cutoff = now() - Self.persistedOrderMaxAge
        for (id, order) in saved where requestStates[id] == nil && order.requestedAt >= cutoff {
            guard let origin = DownloadAdmissionOrigin(rawValue: order.origin) else { continue }
            requestStates[id] = RequestState(origin: origin, requestedAt: order.requestedAt,
                                             eligibleAt: 0, deferrals: 0)
        }
    }

    /// Forget order for rows that no longer exist (deleted, or reaped after completion).
    func pruneRequests(keeping ids: Set<String>) {
        let stale = requestStates.keys.filter { !ids.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale { requestStates[id] = nil }
        persistOrder()
    }

    private func persistOrder() {
        guard let orderFileURL else { return }
        let snapshot = requestStates.mapValues {
            PersistedOrder(origin: $0.origin.rawValue, requestedAt: $0.requestedAt)
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: orderFileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: orderFileURL, options: .atomic)
    }

    /// The policy view of a waiting row. Rows found after a relaunch have no in-memory state and
    /// are automatic, oldest first.
    func request(for id: String, lane: DownloadAdmissionLane,
                 server: String? = nil) -> DownloadAdmissionRequest {
        let state = requestStates[id]
        return DownloadAdmissionRequest(id: id, lane: lane,
                                        origin: state?.origin ?? .automatic,
                                        requestedAt: state?.requestedAt ?? 0,
                                        eligibleAt: state?.eligibleAt ?? 0,
                                        server: server)
    }

    func beginSupervision(_ id: String, lane: DownloadAdmissionLane,
                          origin: DownloadAdmissionOrigin) -> UUID {
        let generation = UUID()
        supervised[id] = Supervision(generation: generation, lane: lane, origin: origin)
        return generation
    }

    /// Ends a supervised start. False when the generation was superseded or invalidated (pause,
    /// delete, a newer start): the caller must not touch the row.
    @discardableResult
    func endSupervision(_ id: String, generation: UUID) -> Bool {
        guard supervised[id]?.generation == generation else { return false }
        supervised[id] = nil
        return true
    }

    func isCurrent(_ id: String, generation: UUID) -> Bool {
        supervised[id]?.generation == generation
    }

    /// P4.5: move a supervised start into another lane before it creates server or encoder work.
    @discardableResult
    func switchLane(_ id: String, generation: UUID, to lane: DownloadAdmissionLane) -> Bool {
        guard supervised[id]?.generation == generation else { return false }
        supervised[id]?.lane = lane
        return true
    }

    /// Pause and delete invalidate a row's supervised start and forget its request.
    func invalidate(_ id: String) {
        supervised[id] = nil
        if requestStates.removeValue(forKey: id) != nil { persistOrder() }
    }

    func clearRequest(_ id: String) {
        if requestStates.removeValue(forKey: id) != nil { persistOrder() }
    }

    /// A deferred start (backend unavailable) waits with capped backoff before it is eligible.
    func recordDeferral(_ id: String) {
        let time = now()
        var state = requestStates[id]
            ?? RequestState(origin: .automatic, requestedAt: time, eligibleAt: time, deferrals: 0)
        let isNew = requestStates[id] == nil
        state.eligibleAt = time + DownloadAdmissionPolicy.deferralDelay(afterAttempt: state.deferrals)
        state.deferrals += 1
        requestStates[id] = state
        if isNew { persistOrder() }
    }

    /// What the row waited for is back: it is eligible now, with a full set of retries.
    func endDeferrals(_ id: String) {
        requestStates[id]?.eligibleAt = now()
        requestStates[id]?.deferrals = 0
    }

    func exempt(_ id: String) { pauseExemptions.insert(id) }
    func revokeExemption(_ id: String) { pauseExemptions.remove(id) }
    func revokeAllExemptions() { pauseExemptions.removeAll() }
    func isExempt(_ id: String) -> Bool { pauseExemptions.contains(id) }
}

private extension UserDefaults {
    /// UserDefaults publishes KVO changes using the stored key, including AppStorage writes.
    @objc dynamic var simultaneousDownloads: Int {
        PlaybackPreferences.simultaneousDownloads(defaults: self)
    }
}
