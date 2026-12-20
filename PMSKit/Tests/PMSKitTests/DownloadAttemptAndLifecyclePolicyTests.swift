import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - DownloadAttemptIDTests

@Suite("Download attempt identity")
struct DownloadAttemptIDTests {
    @Test("Preserves arbitrary nonempty legacy strings")
    func preservesLegacyStrings() throws {
        let legacy = "attempt-777/legacy:value"
        let attemptID = try #require(DownloadAttemptID(rawValue: legacy))

        #expect(attemptID.rawValue == legacy)
        #expect(DownloadAttemptID(rawValue: "") == nil)
        #expect(try JSONEncoder().encode(attemptID) == JSONEncoder().encode(legacy))
        #expect(try JSONDecoder().decode(DownloadAttemptID.self, from: JSONEncoder().encode(legacy))
                == attemptID)
    }

    @Test("Rejects an empty persisted token")
    func rejectsEmptyDecode() throws {
        let encoded = try JSONEncoder().encode("")
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DownloadAttemptID.self, from: encoded)
        }
    }

    @Test("UUID factory is deterministic when supplied a UUID")
    func uuidFactory() throws {
        let uuid = try #require(UUID(uuidString: "12345678-1234-5678-9ABC-DEF012345678"))
        #expect(DownloadAttemptID(uuid: uuid).rawValue == "12345678-1234-5678-9ABC-DEF012345678")
        #expect(!DownloadAttemptID.generated().rawValue.isEmpty)
    }

    @Test("Download record round-trips top-level ownership and decodes legacy absence")
    func recordCoding() throws {
        let attemptID = try #require(DownloadAttemptID(rawValue: "legacy-arbitrary-token"))
        let record = DownloadRecord(
            ratingKey: "jellyfin:item",
            attemptID: attemptID,
            title: "Item",
            localURL: URL(fileURLWithPath: "/tmp/item.mp4"))
        let encoded = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(DownloadRecord.self, from: encoded).attemptID == attemptID)

        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "attemptID")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(DownloadRecord.self, from: legacyData).attemptID == nil)
    }
}

// MARK: - DownloadAttemptReleasePolicyTests

struct DownloadAttemptReleasePolicyTests {
    @Test func currentAttemptReleasesItsExactResourcesAndCurrentState() {
        let attemptA = key("item", "attempt-A")

        let plan = DownloadAttemptReleasePolicy.plan(
            releasing: attemptA,
            currentOwner: attemptA
        )

        #expect(plan.exactResourceOwner == attemptA)
        #expect(plan.releaseCurrentState)
    }

    @Test func staleAttemptCannotReleaseReplacementStateForSameRatingKey() {
        let attemptA = key("item", "attempt-A")
        let attemptB = key("item", "attempt-B")

        let plan = DownloadAttemptReleasePolicy.plan(
            releasing: attemptA,
            currentOwner: attemptB
        )

        #expect(plan.exactResourceOwner == attemptA)
        #expect(!plan.releaseCurrentState)
    }

    @Test func ownerlessStateIsNotImplicitlyClearedByExactRelease() {
        let attemptA = key("item", "attempt-A")

        let plan = DownloadAttemptReleasePolicy.plan(
            releasing: attemptA,
            currentOwner: nil
        )

        #expect(plan.exactResourceOwner == attemptA)
        #expect(!plan.releaseCurrentState)
    }

    private func key(_ ratingKey: String, _ attemptID: String) -> DownloadAttemptKey {
        DownloadAttemptKey(
            ratingKey: ratingKey,
            attemptID: DownloadAttemptID(rawValue: attemptID)!
        )
    }
}

// MARK: - DownloadInFlightAttemptTrackerTests

struct DownloadInFlightAttemptTrackerTests {
    @Test func staleReleaseCannotClearReplacementOwner() {
        var tracker = DownloadInFlightAttemptTracker()
        let a = key("item", "A")
        let b = key("item", "B")
        tracker.acquire(a)
        tracker.acquire(b)

        let staleReleased = tracker.release(ifOwnedBy: a)
        #expect(!staleReleased)
        #expect(tracker.owner(forRatingKey: "item") == b)
        let currentReleased = tracker.release(ifOwnedBy: b)
        #expect(currentReleased)
        #expect(tracker.owner(forRatingKey: "item") == nil)
    }

    private func key(_ ratingKey: String, _ id: String) -> DownloadAttemptKey {
        DownloadAttemptKey(ratingKey: ratingKey, attemptID: DownloadAttemptID(rawValue: id)!)
    }
}

// MARK: - DownloadJobSnapshotTests

@Suite("Download job snapshot")
struct DownloadJobSnapshotTests {
    private func record(ratingKey: String = "emby:item-1",
                        status: DownloadStatus,
                        lane: DownloadLane = .compatibleRemux,
                        resumeMode: DownloadResumeMode? = .staticByteRange,
                        serverPrepared: Bool = true,
                        bytes: Int = 0,
                        progress: Double = 0) -> DownloadRecord {
        TestDownloadFixtures.record(
            ratingKey: ratingKey, bytes: bytes, progress: progress, status: status,
            metadata: TestDownloadFixtures.metadata(
                ratingKey: ratingKey, downloadLane: lane, resumeMode: resumeMode,
                serverPreparedVersion: serverPrepared))
    }

    @Test("Snapshot preserves backend lane resume and server-prepared metadata")
    func preservesMetadata() {
        let snapshot = DownloadJobSnapshot(record: record(status: .downloading, bytes: 42, progress: 0.5))
        #expect(snapshot.ratingKey == "emby:item-1")
        #expect(snapshot.status == .downloading)
        #expect(snapshot.backend == .emby)
        #expect(snapshot.lane == .compatibleRemux)
        #expect(snapshot.resumeMode == .staticByteRange)
        #expect(snapshot.isServerPreparedVersion)
        #expect(snapshot.bytes == 42)
        #expect(snapshot.progress == 0.5)
    }

    @Test("Persisted phase separates terminal and active durable statuses")
    func persistedPhase() {
        #expect(DownloadJobSnapshot(record: record(status: .queued)).persistedPhase == .queued)
        #expect(DownloadJobSnapshot(record: record(status: .preparing)).persistedPhase == .activeServerPrep)
        #expect(DownloadJobSnapshot(record: record(status: .downloading, bytes: 0)).persistedPhase == .queued)
        #expect(DownloadJobSnapshot(record: record(status: .downloading, bytes: 10)).persistedPhase == .activeTransfer)
        #expect(DownloadJobSnapshot(record: record(status: .complete)).persistedPhase == .complete(isUnverified: false))
        #expect(DownloadJobSnapshot(record: record(status: .unverified)).persistedPhase == .complete(isUnverified: true))
        #expect(DownloadJobSnapshot(record: record(status: .failed)).persistedPhase == .failed(isRetrying: false))
        #expect(DownloadJobSnapshot(record: record(status: .paused)).persistedPhase == .paused)
    }

    @Test("Phase active-work classification excludes terminal and waiting phases")
    func activeWorkClassification() {
        #expect(DownloadJobPhase.queued.isActiveWork)
        #expect(DownloadJobPhase.activeTransfer.isActiveWork)
        #expect(DownloadJobPhase.serverPrepQueued.isActiveWork)
        #expect(!DownloadJobPhase.paused.isActiveWork)
        #expect(!DownloadJobPhase.failed(isRetrying: true).isActiveWork)
        #expect(!DownloadJobPhase.complete(isUnverified: true).isActiveWork)
        #expect(!DownloadJobPhase.waitingForBackend.isActiveWork)
    }
}

// MARK: - DownloadRecordIdentityTests

@Suite("Download record identity")
struct DownloadRecordIdentityTests {

    @Test func recordKeysAreBackendNamespaced() {
        #expect(DownloadRecordIdentity.recordKey(for: "123", backend: .plex) == "123")
        #expect(DownloadRecordIdentity.recordKey(for: "abc", backend: .jellyfin) == "jellyfin:abc")
        #expect(DownloadRecordIdentity.recordKey(for: "xyz", backend: .emby) == "emby:xyz")
    }

    @Test func mediaBrowserRecordKeyConstructionIsIdempotent() {
        #expect(DownloadRecordIdentity.recordKey(for: "jellyfin:abc", backend: .jellyfin) == "jellyfin:abc")
        #expect(DownloadRecordIdentity.recordKey(for: "emby:xyz", backend: .emby) == "emby:xyz")
    }

    @Test func prefixBackendFallbackMatchesPersistedRows() {
        #expect(DownloadRecordIdentity.backendKind(forRecordKey: "99") == .plex)
        #expect(DownloadRecordIdentity.backendKind(forRecordKey: "jellyfin:item") == .jellyfin)
        #expect(DownloadRecordIdentity.backendKind(forRecordKey: "emby:item") == .emby)
    }

    @Test func itemIDExtractionIsBackendLocalAndIdempotent() {
        #expect(DownloadRecordIdentity.itemID(fromRecordKey: "99", backend: .plex) == "99")
        #expect(DownloadRecordIdentity.itemID(fromRecordKey: "jellyfin:item", backend: .jellyfin) == "item")
        #expect(DownloadRecordIdentity.itemID(fromRecordKey: "item", backend: .jellyfin) == "item")
        #expect(DownloadRecordIdentity.itemID(fromRecordKey: "emby:item", backend: .emby) == "item")
        #expect(DownloadRecordIdentity.itemID(fromRecordKey: "item", backend: .emby) == "item")
    }
}

// MARK: - DownloadStartSlotPolicyTests

@Suite("Download start slot policy")
struct DownloadStartSlotPolicyTests {
    @Test("Active rows reject duplicate starts before consulting stale slots")
    func activeRowsRejectDuplicates() {
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .queued, hasActiveSlot: false)
                == .rejectExistingActiveRow(status: .queued))
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .preparing, hasActiveSlot: true)
                == .rejectExistingActiveRow(status: .preparing))
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .downloading, hasActiveSlot: true)
                == .rejectExistingActiveRow(status: .downloading))
    }

    @Test("Static recovery can replace a persisted active row when no live slot exists")
    func recoveryMayReplaceActiveRowWithoutLiveSlot() {
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .queued,
                                                 hasActiveSlot: false,
                                                 allowReplacingExistingActiveRow: true) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .downloading,
                                                 hasActiveSlot: false,
                                                 allowReplacingExistingActiveRow: true) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .preparing,
                                                 hasActiveSlot: false,
                                                 allowReplacingExistingActiveRow: true) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .queued,
                                                 hasActiveSlot: true,
                                                 allowReplacingExistingActiveRow: true)
                == .rejectExistingActiveRow(status: .queued))
    }

    @Test("An active slot with a visible inactive row is still a duplicate")
    func activeSlotWithVisibleRowRejects() {
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .paused, hasActiveSlot: true)
                == .rejectAlreadyActive)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .failed, hasActiveSlot: true)
                == .rejectAlreadyActive)
    }

    @Test("A stale active slot without a row is recoverable")
    func staleSlotWithoutRowRecovers() {
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: nil, hasActiveSlot: true)
                == .recoverStaleSlotAndAccept)
    }

    @Test("Inactive rows without active slots can start")
    func inactiveRowsCanStart() {
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: nil, hasActiveSlot: false) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .paused, hasActiveSlot: false) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .failed, hasActiveSlot: false) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .complete, hasActiveSlot: false) == .accept)
        #expect(DownloadStartSlotPolicy.decision(existingRecordStatus: .unverified, hasActiveSlot: false) == .accept)
    }
}

// MARK: - DownloadTerminalReleasePolicyTests

@Suite("Download terminal release policy")
struct DownloadTerminalReleasePolicyTests {
    private let url = URL(fileURLWithPath: "/tmp/labstream-terminal-release.mp4")

    private func record(_ status: DownloadStatus, key: String = "item") -> DownloadRecord {
        let ratingKey = DownloadRecordIdentity.recordKey(for: key, backend: .jellyfin)
        return DownloadRecord(ratingKey: ratingKey,
                              title: "Title",
                              localURL: url,
                              bytes: 0,
                              progress: 0,
                              status: status)
    }

    @Test("Terminal and paused rows release in-flight protection")
    func terminalRowsRelease() {
        for status in [DownloadStatus.complete, .unverified, .failed, .paused] {
            #expect(DownloadTerminalReleasePolicy.shouldReleaseInFlight(record: record(status),
                                                                       retryHandoffKeys: [],
                                                                       retryingKeys: []))
        }
        for status in [DownloadStatus.queued, .preparing, .downloading] {
            #expect(!DownloadTerminalReleasePolicy.shouldReleaseInFlight(record: record(status),
                                                                        retryHandoffKeys: [],
                                                                        retryingKeys: []))
        }
    }

    @Test("Internal retry failed sentinel does not release")
    func retryHandoffFailedSentinelDoesNotRelease() {
        let failed = record(.failed, key: "failed")
        #expect(!DownloadTerminalReleasePolicy.shouldReleaseInFlight(record: failed,
                                                                    retryHandoffKeys: [failed.ratingKey],
                                                                    retryingKeys: [failed.ratingKey]))
        #expect(DownloadTerminalReleasePolicy.shouldReleaseInFlight(record: failed,
                                                                   retryHandoffKeys: [failed.ratingKey],
                                                                   retryingKeys: []))
        #expect(DownloadTerminalReleasePolicy.shouldReleaseInFlight(record: failed,
                                                                   retryHandoffKeys: [],
                                                                   retryingKeys: [failed.ratingKey]))
    }

    @Test("Terminal release keys filters a collection")
    func terminalReleaseKeys() {
        let complete = record(.complete, key: "complete")
        let paused = record(.paused, key: "paused")
        let active = record(.downloading, key: "active")
        let sentinel = record(.failed, key: "sentinel")
        let keys = DownloadTerminalReleasePolicy.terminalReleaseKeys(records: [complete, paused, active, sentinel],
                                                                     retryHandoffKeys: [sentinel.ratingKey],
                                                                     retryingKeys: [sentinel.ratingKey])
        #expect(keys == [complete.ratingKey, paused.ratingKey])
    }
}

// MARK: - DownloadKeepaliveTransferGateTests

/// B60 / IC-4: a keepalive must stop for a row whose exact attempt has no live transfer.
@Suite("Download keepalive transfer gate")
struct DownloadKeepaliveTransferGateTests {
    @Test("A tracked transfer always sends and resets the untracked streak")
    func trackedTransferSends() {
        var gate = DownloadKeepaliveTransferGate()
        #expect(gate.evaluate(isTrackingTransfer: true) == .send)
        #expect(gate.evaluate(isTrackingTransfer: false) == .skip)
        #expect(gate.evaluate(isTrackingTransfer: true) == .send)
        #expect(gate.consecutiveUntrackedTicks == 0)
    }

    @Test("One untracked tick is tolerated without sending; a second consecutive one stops")
    func untrackedRowStops() {
        var gate = DownloadKeepaliveTransferGate()
        // The first tick can race session.start or a stall-restart handoff: skip, do not send.
        #expect(gate.evaluate(isTrackingTransfer: false) == .skip)
        #expect(gate.evaluate(isTrackingTransfer: false) == .stop)
    }

    @Test("A row that never gains a transfer sends nothing before stopping")
    func neverTrackedSendsNothing() {
        var gate = DownloadKeepaliveTransferGate()
        var sent = 0
        for _ in 0..<10 {
            let action = gate.evaluate(isTrackingTransfer: false)
            if action == .send { sent += 1 }
            if action == .stop { break }
        }
        #expect(sent == 0)
    }

    @Test("The ensure gate starts a keepalive only for a tracked transfer")
    func ensureGate() {
        #expect(DownloadKeepaliveTransferGate.shouldStart(isTrackingTransfer: true))
        #expect(!DownloadKeepaliveTransferGate.shouldStart(isTrackingTransfer: false))
    }
}

// MARK: - LaunchDownloadRecoveryGateTests

/// B77: the launch-only download recovery pass (inactive-backend hydration plus the orphaned
/// encoder sweep) must run again once a reconnect makes browse ready after an offline launch,
/// and must not run twice on a normal launch.
@Suite("Launch download recovery gate")
struct LaunchDownloadRecoveryGateTests {
    @Test("Normal launch: browse ready before the pass runs it exactly once")
    func normalLaunchRunsOnce() {
        var gate = LaunchDownloadRecoveryGate()
        // restoreSession flips browse ready before the launch pass starts.
        let r1 = gate.browseBecameReady()
        #expect(!r1)
        gate.beginLaunchPass(browseReady: true)
        let r2 = gate.finishLaunchPass(browseReady: true)
        #expect(!r2)
        // Later ready edges (sign-out then sign-in) do not repeat the launch pass.
        let r3 = gate.browseBecameReady()
        #expect(!r3)
    }

    @Test("Offline launch: the first reconnect reruns the pass once")
    func offlineLaunchReconnectRerunsOnce() {
        var gate = LaunchDownloadRecoveryGate()
        gate.beginLaunchPass(browseReady: false)
        let r4 = gate.finishLaunchPass(browseReady: false)
        #expect(!r4)
        let r5 = gate.browseBecameReady()
        #expect(r5)
        let r6 = gate.browseBecameReady()
        #expect(!r6)
    }

    @Test("Reconnect during an offline pass reruns when the pass finishes")
    func reconnectDuringOfflinePassRerunsAtFinish() {
        var gate = LaunchDownloadRecoveryGate()
        gate.beginLaunchPass(browseReady: false)
        // The pass is still awaiting hydration, so the edge must not start a concurrent rerun.
        let r7 = gate.browseBecameReady()
        #expect(!r7)
        let r8 = gate.finishLaunchPass(browseReady: true)
        #expect(r8)
        let r9 = gate.browseBecameReady()
        #expect(!r9)
    }

    @Test("A pass that started browse-ready never reruns")
    func readyPassNeverReruns() {
        var gate = LaunchDownloadRecoveryGate()
        gate.beginLaunchPass(browseReady: true)
        let r10 = gate.browseBecameReady()
        #expect(!r10)
        let r11 = gate.finishLaunchPass(browseReady: false)
        #expect(!r11)
        let r12 = gate.browseBecameReady()
        #expect(!r12)
    }
}

// MARK: - DownloadNetworkAccessPolicyTests

// D5: the Downloads "Use cellular data" setting governs every costly network class — cellular,
// constrained (Low Data Mode) and expensive (for example a personal hotspot).
@Suite("Download network access policy")
struct DownloadNetworkAccessPolicyTests {
    @Test("The setting governs cellular, constrained and expensive networks", arguments: [false, true])
    func settingGovernsAllCostlyNetworks(allowsCostlyNetworks: Bool) throws {
        let base = URLRequest(url: try #require(URL(string: "https://example.invalid/media.mp4")))
        let request = DownloadNetworkAccessPolicy.applying(
            allowsCostlyNetworks: allowsCostlyNetworks, to: base)
        #expect(request.allowsCellularAccess == allowsCostlyNetworks)
        #if canImport(Darwin)
        #expect(request.allowsConstrainedNetworkAccess == allowsCostlyNetworks)
        #expect(request.allowsExpensiveNetworkAccess == allowsCostlyNetworks)
        #endif
        #expect(request.url == base.url)
    }
}
