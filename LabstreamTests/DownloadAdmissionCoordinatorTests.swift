#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@MainActor
@Suite("Download admission coordinator (P4)")
struct DownloadAdmissionCoordinatorTests {
    /// A stale continuation can never settle its successor's supervised start.
    @Test func aStaleGenerationCannotEndItsSuccessor() {
        let coordinator = DownloadAdmissionCoordinator()
        let old = coordinator.beginSupervision("row", lane: .staticFile, origin: .user)
        let new = coordinator.beginSupervision("row", lane: .staticFile, origin: .user)
        #expect(!coordinator.endSupervision("row", generation: old))
        #expect(!coordinator.switchLane("row", generation: old, to: .serverPreparation))
        #expect(coordinator.isCurrent("row", generation: new))
        #expect(coordinator.endSupervision("row", generation: new))
        #expect(coordinator.supervised.isEmpty)
    }

    @Test func pauseOrDeleteInvalidatesTheStartAndItsRequest() {
        let coordinator = DownloadAdmissionCoordinator()
        let generation = coordinator.beginSupervision("row", lane: .liveForward, origin: .automatic)
        coordinator.noteRequest("row", origin: .automatic)
        coordinator.invalidate("row")
        #expect(!coordinator.endSupervision("row", generation: generation))
        #expect(coordinator.requestStates["row"] == nil)
    }

    @Test func deferralBacksOffAndAUserRequestJumpsTheQueue() {
        let coordinator = DownloadAdmissionCoordinator()
        var clock: TimeInterval = 100
        coordinator.now = { clock }
        coordinator.noteRequest("row", origin: .automatic)
        coordinator.recordDeferral("row")
        #expect(coordinator.request(for: "row", lane: .staticFile).eligibleAt == 101)
        clock = 101
        coordinator.recordDeferral("row")
        #expect(coordinator.request(for: "row", lane: .staticFile).eligibleAt == 106)
        coordinator.noteRequest("row", origin: .user)
        let request = coordinator.request(for: "row", lane: .staticFile)
        #expect(request.origin == .user)
        #expect(request.eligibleAt == 101)
        #expect(request.requestedAt == 100, "a repeated request keeps its place")
    }

    /// Round-2 fix 5: a refresh proving the item gone is definitive; transport failures defer.
    @Test func onlyAMissingItemIsADefinitiveRefreshFailure() {
        #expect(DownloadManager.isDefinitiveMissingItem(PlexError.http(404)))
        #expect(DownloadManager.isDefinitiveMissingItem(MediaBrowserRequestError.httpStatus(410)))
        #expect(DownloadManager.isDefinitiveMissingItem(PlexBrowseService.ServiceError.noMetadataItem))
        #expect(!DownloadManager.isDefinitiveMissingItem(PlexBrowseService.ServiceError.unreadableItem))
        #expect(!DownloadManager.isDefinitiveMissingItem(PlexError.http(503)))
        #expect(!DownloadManager.isDefinitiveMissingItem(PlexError.serverUnreachable))
        #expect(!DownloadManager.isDefinitiveMissingItem(URLError(.timedOut)))
    }

    /// Field report: after a relaunch, yesterday's queued rows lost their place (they became
    /// automatic, requestedAt 0) and today's taps went first. Order now survives a relaunch.
    @Test func requestOrderSurvivesARelaunch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("admission-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var clock: TimeInterval = 1_000
        let before = DownloadAdmissionCoordinator()
        before.now = { clock }
        before.attachOrderPersistence(directory: directory)
        before.noteRequestsInOrder(["ep1", "ep2", "ep3", "ep4"], origin: .user)
        clock = 2_000
        before.noteRequest("auto", origin: .automatic)
        before.clearRequest("ep2")
        before.invalidate("ep4")

        let after = DownloadAdmissionCoordinator()
        after.now = { clock + 10 }
        after.attachOrderPersistence(directory: directory)
        let ep1 = after.request(for: "ep1", lane: .serverPreparation)
        let ep3 = after.request(for: "ep3", lane: .serverPreparation)
        #expect(ep1.origin == .user && ep3.origin == .user)
        #expect(ep1.requestedAt < ep3.requestedAt)
        #expect(ep1.eligibleAt <= clock, "hydrated requests are eligible at once")
        #expect(after.requestStates["ep2"] == nil)
        #expect(after.requestStates["ep4"] == nil)
        let missing = after.request(for: "ep4", lane: .serverPreparation)
        #expect(missing.origin == .automatic && missing.requestedAt == 0)
        #expect(after.request(for: "auto", lane: .staticFile).origin == .automatic)
        // A tap made after the relaunch queues behind yesterday's user requests.
        after.noteRequest("today", origin: .user)
        let today = after.request(for: "today", lane: .serverPreparation)
        let ordered = [today, ep3, ep1].sorted {
            ($0.origin, $0.requestedAt, $0.id) < ($1.origin, $1.requestedAt, $1.id)
        }
        #expect(ordered.map(\.id) == ["ep1", "ep3", "today"])
        // Rows that no longer exist are forgotten, on disk too.
        after.pruneRequests(keeping: ["ep3"])
        let third = DownloadAdmissionCoordinator()
        third.now = { clock + 20 }
        third.attachOrderPersistence(directory: directory)
        #expect(Set(third.requestStates.keys) == ["ep3"])
    }

    @Test func staleSavedOrderIsDropped() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("admission-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = DownloadAdmissionCoordinator()
        before.now = { 0 }
        before.attachOrderPersistence(directory: directory)
        before.noteRequest("old", origin: .user)
        let after = DownloadAdmissionCoordinator()
        after.now = { DownloadAdmissionCoordinator.persistedOrderMaxAge + 1 }
        after.attachOrderPersistence(directory: directory)
        #expect(after.requestStates["old"] == nil)
    }

    @Test func exemptionsAreRowScopedAndRevokedTogether() {
        let coordinator = DownloadAdmissionCoordinator()
        coordinator.exempt("a")
        coordinator.exempt("b")
        coordinator.revokeExemption("a")
        #expect(!coordinator.isExempt("a"))
        #expect(coordinator.isExempt("b"))
        coordinator.revokeAllExemptions()
        #expect(coordinator.pauseExemptions.isEmpty)
    }
}
#endif
