import Foundation
import Testing
@testable import PMSKit

/// The TLA+ model of the server-preparation lane
/// (`specs/downloads/prep-lane/DownloadsPrepLane.tla`, notes in `specs/downloads/prep-lane/README.md`).
///
/// These tests cover pure policy. DownloadAdmissionCoordinatorTests and SeasonPlannerIntegrationTests
/// check persisted order across relaunch and the pump's wake. ServerPrepHandoffTests runs the
/// actual waiter, reservation and priority checks. P6ManagerReworkTests exercises the
/// asynchronous launch scanner with a held commit and a full set of submitted jobs.
@Suite("Downloads formal-model prep lane")
struct DownloadsFormalModelPrepLaneTests {
    private typealias Policy = DownloadAdmissionPolicy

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

    /// ServerPrepRunnerIntegrationTests exercises both scanners with no room.
    @Test("ReattachNeedsRoom is off even when the prep lane is full")
    func scannerNeverWaitsForLaneRoom() {
        #expect(ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: true) == .attach)
        #expect(ServerPrepRefreshPolicy.reattachDecision(laneHasRoom: false) == .attachOverCap)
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

    /// DownloadsPrepLane takes one grant at a time. Repeated Swift batches must select
    /// the same prefix. DownloadsSeasonQueue checks the timing between those batches.
    @Test("Repeated prep passes preserve grant order and signal withheld work")
    func spacedPassesGrantTheQueueInOrder() {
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
    }
}
