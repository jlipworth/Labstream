import Foundation
import Testing
@testable import PMSKit

/// The TLA+ model of the server-preparation lane
/// (`specs/downloads/prep-lane/DownloadsPrepLane.tla`, notes in `specs/downloads/prep-lane/README.md`).
///
/// These tests cover the policy and persisted order. ServerPrepHandoffTests runs the
/// actual waiter, reservation and priority checks. P6ManagerReworkTests exercises the
/// asynchronous launch scanner with a held commit and a full set of submitted jobs.
@Suite("Downloads formal-model prep lane")
struct DownloadsFormalModelPrepLaneTests {
    private typealias Policy = DownloadAdmissionPolicy

    private static let managerPath = "Labstream/Capabilities/Downloads/Core/DownloadManager.swift"
    private static let admissionPath = "Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift"
    private static let coordinatorPath = "Labstream/Capabilities/Downloads/Core/DownloadAdmissionCoordinator.swift"

    private static func prep(_ id: String, server: String, at time: TimeInterval = 0,
                             origin: DownloadAdmissionOrigin = .user) -> DownloadAdmissionRequest {
        .init(id: id, lane: .serverPreparation, origin: origin, requestedAt: time, server: server)
    }

    private static func grantedIDs(limits: DownloadAdmissionLimits,
                                   occupants: [DownloadAdmissionOccupant] = [],
                                   requests: [DownloadAdmissionRequest]) -> [String] {
        Policy.grants(limits: limits, occupants: occupants, requests: requests, now: 10,
                      queuePaused: false).map(\.id)
    }

    /// `CapPerServer = TRUE`, `Bucket(r)`: the prep cap counts each backend server apart, and the
    /// transfer lanes stay app-wide. `Mutant-GlobalCap.cfg` is the one lane the app had.
    @Test("CapPerServer: one server's jobs never take another server's prep room")
    func prepCapCountsEachServerApart() {
        let limits = DownloadAdmissionLimits(maximumTotal: 2, serverPreparationsPerServer: 1)
        let full = [DownloadAdmissionOccupant(id: "b1", lane: .serverPreparation, server: "B")]
        #expect(Self.grantedIDs(limits: limits, occupants: full,
                                requests: [Self.prep("b2", server: "B"), Self.prep("a1", server: "A")])
                == ["a1"])
        #expect(Policy.mayEnter(.serverPreparation, id: "a1", server: "A", occupants: full, limits: limits))
        #expect(!Policy.mayEnter(.serverPreparation, id: "b2", server: "B", occupants: full, limits: limits))

        // Prep rows never use the total; transfers share one static lane whatever their server.
        let transfer = [DownloadAdmissionOccupant(id: "s1", lane: .staticFile, server: "A")]
        let other = DownloadAdmissionRequest(id: "s2", lane: .staticFile, origin: .user,
                                             requestedAt: 0, server: "B")
        #expect(Self.grantedIDs(limits: limits, occupants: transfer, requests: [other]).isEmpty)
        #expect(!Policy.mayHandOffToStatic(id: "b1", occupants: full + transfer, limits: limits))
    }

    /// `ReattachNeedsRoom = FALSE`, `ScannerAttach`, `SubmittedRowCanAttach`: the scanner's decision
    /// never refuses, and neither scanner asks for lane room before it reattaches.
    /// `Faithful-Q1-off.cfg` and `Mutant-ReattachNeedsRoom.cfg` restore the gate.
    @Test("ReattachNeedsRoom is off: the scanner reattaches a prep row whether or not its lane has room")
    func scannerNeverWaitsForLaneRoom() throws {
        #expect(ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: true) == .attach)
        #expect(ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: false) == .attachOverCap)

        let plex = try #require(Self.appSource(
            in: Self.managerPath,
            from: "    public func resumePendingServerPrepDownloads(",
            through: "serverPrepPollerTasks[key] = task"))
        #expect(plex.contains("noteServerPrepReattach(record.ratingKey, backend: \"Plex\")"))
        #expect(!plex.contains("admissionHasRoom("))

        let emby = try #require(Self.appSource(
            in: Self.managerPath,
            from: "guard let record = currentEmbyRecoveryCandidate(snapshot, fence: fence) else { continue }",
            through: "guard session.matchesPersistedServer(metadata) else {"))
        #expect(emby.contains("noteServerPrepReattach(record.ratingKey, backend: \"Emby\")"))
        #expect(!emby.contains("admissionHasRoom("))

        // The room check that is left only chooses a diagnostic.
        let note = try #require(Self.appSource(
            in: Self.managerPath, from: "    private func noteServerPrepReattach(", through: "\n    }\n"))
        #expect(note.contains("guard admission.recoveryComplete, admission.supervised[ratingKey] == nil else { return }"))
        #expect(note.contains("ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: hasRoom) == .attachOverCap"))
        #expect(note.contains("\"downloads.server_prep_reattach_over_cap\""))
    }

    /// `PumpGrant`'s order and `GrantsInPersistedOrder`: within a bucket the oldest request goes
    /// first, a row with no known order (automatic, time zero) goes after every user request, and
    /// two servers do not order each other.
    @Test("Order: user requests precede automatic requests, then oldest goes first")
    func grantsFollowRequestOrder() {
        let limits = DownloadAdmissionLimits(maximumTotal: 2, serverPreparationsPerServer: 1)
        #expect(Self.grantedIDs(limits: limits, requests: [
            Self.prep("a2", server: "A", at: 2), Self.prep("a1", server: "A", at: 1),
        ]) == ["a1"])
        #expect(Self.grantedIDs(limits: limits, requests: [
            Self.prep("a0", server: "A", at: 0, origin: .automatic), Self.prep("a9", server: "A", at: 9),
        ]) == ["a9"])
        #expect(Self.grantedIDs(limits: limits, requests: [
            Self.prep("new", server: "A", at: 2, origin: .automatic),
            Self.prep("lost", server: "A", at: 0, origin: .automatic),
        ]) == ["lost"])
        #expect(Set(Self.grantedIDs(limits: limits, requests: [
            Self.prep("a2", server: "A", at: 2), Self.prep("b1", server: "B", at: 1),
        ])) == ["a2", "b1"])
    }

    /// `PersistOrder = TRUE`, `saved`, `Relaunch`: the order is written whenever it changes and
    /// loaded at manager init, before any request is noted. `Mutant-OrderInMemory.cfg` drops it.
    @Test("PersistOrder: request order is saved on change and loaded at launch")
    func requestOrderSurvivesRelaunch() throws {
        let coordinator = try #require(Self.appSource(
            in: Self.coordinatorPath, from: "    func noteRequest(", through: "private func persistOrder() {"))
        // noteRequest, noteRequestsInOrder and pruneRequests each end in a save.
        #expect(coordinator.components(separatedBy: "persistOrder()").count >= 4)
        #expect(coordinator.contains("for (id, order) in saved where requestStates[id] == nil"))
        let forget = try #require(Self.appSource(
            in: Self.coordinatorPath, from: "    func invalidate(_ id: String) {", through: "    func recordDeferral("))
        #expect(forget.components(separatedBy: "persistOrder()").count == 3,
                "Pause, Delete and a finished start forget the saved request too")

        let manager = try #require(Self.appSource(
            in: Self.managerPath, from: "self.cleanupIntentJournal = injectedCleanupIntentJournal",
            through: "self.admission.onLimitsChange"))
        #expect(manager.contains(
            "self.admission.attachOrderPersistence(directory: store.durableCleanupAuthorityDirectory)"))

        // Rows whose order was lost fall back to automatic, time zero, after all user requests.
        let request = try #require(Self.appSource(
            in: Self.coordinatorPath, from: "    func request(for id: String", through: "\n    }\n"))
        #expect(request.contains("origin: state?.origin ?? .automatic"))
        #expect(request.contains("requestedAt: state?.requestedAt ?? 0"))
    }

    /// The model's pump pass is one grant. The code grants a few rows per server per pass and
    /// runs again after the spacing; repeated passes submit the same rows in the same order, and
    /// a pass that withheld a row for the spacing alone says so (the pump arms a wake from it).
    @Test("Model abstraction: per-pass spacing delays a grant and never drops or reorders it")
    func spacedPassesGrantTheQueueInOrder() throws {
        let limits = DownloadAdmissionLimits(maximumTotal: 3, serverPreparationsPerServer: 4)
        var waiting = (1...6).map { Self.prep("a\($0)", server: "A", at: Double($0)) }
            + [Self.prep("b1", server: "B", at: 0.5)]
        var occupants: [DownloadAdmissionOccupant] = []
        var submitted: [String] = []
        var passes = 0
        while true {
            let grants = Policy.grants(limits: limits, occupants: occupants, requests: waiting,
                                       now: 10, queuePaused: false)
            let perServer = Dictionary(grouping: grants, by: \.server).mapValues(\.count)
            #expect(perServer.values.allSatisfy {
                $0 <= DownloadAdmissionLimits.serverPreparationSubmissionsPerPass })
            let withheld = Policy.serverPrepSubmissionsWithheld(
                limits: limits, occupants: occupants, requests: waiting, grants: grants, now: 10,
                queuePaused: false)
            occupants += grants.map { .init(id: $0.id, lane: $0.lane, server: $0.server) }
            submitted += grants.map(\.id)
            waiting.removeAll { request in grants.contains { $0.id == request.id } }
            passes += 1
            // A further pass grants something exactly when this one reported a withheld row.
            let next = Policy.grants(limits: limits, occupants: occupants, requests: waiting,
                                     now: 10, queuePaused: false)
            #expect(withheld == !next.isEmpty)
            if next.isEmpty { break }
        }
        #expect(passes == 2)
        #expect(submitted.filter { $0.hasPrefix("a") } == ["a1", "a2", "a3", "a4"])
        #expect(submitted.contains("b1"))
        #expect(waiting.map(\.id) == ["a5", "a6"], "the cap, not the spacing, holds the rest")

        let pump = try #require(Self.appSource(
            in: Self.admissionPath, from: "    func pumpAdmission() {", through: "scheduleAdmissionWake(at: next)"))
        #expect(pump.contains("DownloadAdmissionPolicy.serverPrepSubmissionsWithheld("))
        #expect(pump.contains("prepSpacingWake]"))
    }

    private static func appSource(in relativePath: String, from: String, through: String) -> String? {
        RepositorySourceReader.range(in: relativePath, from: from, through: through)
    }
}
