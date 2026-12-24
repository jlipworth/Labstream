#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@MainActor
@Suite(.downloadTestFiles, .serialized)
struct SeasonPlannerIntegrationTests {
    private let events = TestEvents()
    enum Change: CaseIterable { case deleteCurrent, deleteCurrentError, deleteLater, pauseCurrent, unchanged }

    @Test(arguments: Change.allCases)
    func persistedSeasonAdmissionHonorsDeletionDuringRealMetadataRequest(change: Change) async throws {
        let h = try await makeHarness("season-integration")
        let ids = change == .deleteLater ? ["episode-1", "episode-2"] : ["episode-1"]
        let plans = try ids.map { try plan($0) }
        let result = await h.manager.commitSeasonPlan(.init(newPlans: plans, retryAttempts: []))
        #expect(result.succeeded)
        #expect(result.added == ids.count)
        // Every admitted row refreshes concurrently (#362): both static episodes fit the
        // two-row static lane, so both metadata requests are in flight at once.
        try #require(await waitUntil { h.gate.heldIDs.count == ids.count })
        let generations = try ids.map { id in
            try #require(h.manager.admission.supervised[id]?.generation)
        }
        let first = try #require(h.gate.heldID)
        let original = try #require(h.store.record(for: first)?.attemptID)
        let deleted: String?
        switch change {
        case .deleteCurrent, .deleteCurrentError: deleted = first
        case .deleteLater: deleted = try #require(ids.first { $0 != first })
        default: deleted = nil
        }
        if let deleted {
            h.manager.delete(ratingKey: deleted)
            try #require(await waitUntil {
                h.store.record(for: deleted) == nil && !h.store.isDeletionPending(ratingKey: deleted)
            })
            // Row removal precedes the artifact worker's terminal index commit. In-memory
            // absence is not a durability barrier; await the already-submitted revision
            // before asking a fresh store to prove deletion survived reopening.
            let deletionTicket = h.store.currentPersistenceTicket()
            let flush = await h.store.flushPersistence(through: deletionTicket, timeout: 10)
            guard case .committed(let revision) = flush else {
                Issue.record("Deletion snapshot did not commit: \(flush)")
                return
            }
            #expect(revision >= deletionTicket.revision)
            // A newly opened index must agree before the suspended response is released.
            #expect(DownloadTestFiles.store(baseDirectory: h.directory).record(for: deleted) == nil)
        }
        if change == .pauseCurrent {
            let row = OfflineDownloadRowActionIdentity(ratingKey: first, attemptID: original)
            #expect(h.manager.pause(row))
            #expect(h.store.record(for: first)?.status == .paused)
        }
        h.gate.releaseMetadata(id: first, failing: change == .deleteCurrentError)
        if change == .deleteLater, let deleted {
            // The deleted row's refresh was already in flight; its late response must be revoked.
            h.gate.releaseMetadata(id: deleted, failing: false)
        }
        try #require(await h.completions.wait(for: generations))
        try #require(h.manager.admission.supervised.isEmpty)
        if change == .unchanged || change == .deleteLater {
            try #require(await waitUntil { h.gate.transferPaths.count == 1 })
            #expect(h.store.record(for: first)?.attemptID != original)
            #expect(Set(h.gate.metadataIDs) == Set(ids))
            #expect(h.gate.transferPaths == ["/library/parts/\(first)/file.mp4"])
        } else {
            #expect(h.gate.transferPaths.isEmpty)
            #expect(h.manager.activeJobs.isEmpty)
            #expect(h.gate.metadataIDs == [first])
            if change == .pauseCurrent {
                #expect(h.store.record(for: first)?.attemptID == original)
                #expect(h.store.record(for: first)?.status == .paused)
            }
        }
        if let deleted {
            #expect(h.store.record(for: deleted) == nil)
            #expect(DownloadTestFiles.store(baseDirectory: h.directory).record(for: deleted) == nil)
            #expect(!h.manager.activeJobs.contains(deleted))
        }
        #expect(h.gate.unexpectedPaths.isEmpty) // No backend negotiation or auxiliary fetch.
        for row in h.store.records { h.manager.delete(ratingKey: row.ratingKey) }
        try #require(await waitUntil { h.store.records.isEmpty })
    }

    /// #362: a long-running admitted start (an Emby Convert or Plex optimize chain does not return
    /// until the server job finishes) must not hold back other admitted rows, and in-flight starts
    /// must still count against lane caps across repeated admission passes.
    @Test func seasonAdmissionStartsRowsConcurrentlyWithinLaneCaps() async throws {
        let h = try await makeHarness("season-concurrency")
        let ids = ["episode-1", "episode-2", "episode-3"]
        let plans = try ids.map { try plan($0) }
        let result = await h.manager.commitSeasonPlan(.init(newPlans: plans, retryAttempts: []))
        #expect(result.succeeded)
        #expect(result.added == ids.count)

        // The static lane admits two rows at once; their starts run concurrently.
        try #require(await waitUntil { h.gate.heldIDs.count == 2 })
        let held = h.gate.heldIDs
        let stuck = held[0]
        let moving = held[1]
        let movingGeneration = try #require(h.manager.admission.supervised[moving]?.generation)
        let stuckGeneration = try #require(h.manager.admission.supervised[stuck]?.generation)
        // P4: supervised starts occupy the lane, so later admission passes do not admit the
        // third row while both starts are still running (B72).
        for _ in 0..<3 { h.manager.pumpAdmission() }
        #expect(Set(h.manager.admission.supervised.keys) == Set(held))
        #expect(h.gate.metadataIDs.count == 2)

        // A start that never returns (standing in for a server-prep chain) does not block the
        // other admitted row from reaching its transfer.
        h.gate.releaseMetadata(id: moving, failing: false)
        try #require(await waitUntil { h.gate.transferPaths == ["/library/parts/\(moving)/file.mp4"] })
        try #require(await h.completions.wait(for: [movingGeneration]))
        #expect(h.gate.heldIDs == [stuck])
        #expect(Set(h.manager.admission.supervised.keys) == [stuck])
        // Both static slots remain occupied (one transferring, one still starting).
        #expect(h.gate.metadataIDs.count == 2)

        h.gate.releaseMetadata(id: stuck, failing: false)
        try #require(await waitUntil { h.gate.transferPaths.count == 2 })
        try #require(await h.completions.wait(for: [stuckGeneration]))
        try #require(h.manager.admission.supervised.isEmpty)
        #expect(h.gate.unexpectedPaths.isEmpty)
        for row in h.store.records { h.manager.delete(ratingKey: row.ratingKey) }
        try #require(await waitUntil { h.store.records.isEmpty })
    }

    // MARK: - P4 admission pins

    /// Supervision is not observable, and its removal precedes async outcome persistence.
    /// Join the exact start's terminal acknowledgement instead of borrowing records changes.
    @MainActor private final class AdmissionCompletions {
        private let events = TestEvents()
        private var resolved: Set<UUID> = []

        init(_ manager: DownloadManager) {
            manager.admissionStartDidResolveForTesting = { [weak self] generation in
                guard let self else { return }
                self.resolved.insert(generation)
                self.events.signal()
            }
        }

        func wait(for generations: [UUID]) async -> Bool {
            await events.wait { Set(generations).isSubset(of: resolved) }
        }
    }

    private struct Harness {
        let directory: URL
        let host: String
        let gate: SeasonMetadataGate
        let stub: TestURLProtocolStub
        let transport: URLSession
        let store: DownloadStore
        let session: BackgroundDownloadSession
        let manager: DownloadManager
        let completions: AdmissionCompletions

        @MainActor func teardown() async {
            manager.admission.recoveryComplete = false
            manager.setQueuePausedForTesting(true)
            manager.appModel.serverToken = nil
            let pump = manager.admissionPumpTask
            pump?.cancel()
            manager.admissionWakeTask?.cancel()
            // Stop prep work without issuing a remote deletion for every fixture job.
            // Its cancellation tail can still need the transport.
            var pollers: [Task<Void, Never>] = []
            for row in store.records {
                if let id = row.attemptID,
                   let poller = manager.serverPrepPollerTaskForTesting(
                    for: .init(ratingKey: row.ratingKey, attemptID: id)) {
                    poller.cancel()
                    pollers.append(poller)
                    manager.releaseInFlight(for: .init(ratingKey: row.ratingKey, attemptID: id))
                } else {
                    manager.delete(ratingKey: row.ratingKey)
                }
            }
            while gate.heldID != nil { gate.releaseMetadata(failing: true) }
            await pump?.value
            for poller in pollers { await poller.value }
            await manager.drainManagerOperationsForTesting()
            await manager.cleanupRunner?.waitUntilIdle()
            session.invalidateInjectedSessionForTesting()
            await store.drainArtifactWorkerForP6Testing()
            _ = await store.flushPersistence(timeout: 5)
            transport.invalidateAndCancel()
            stub.invalidate()
        }
    }

    private func makeHarness(
        _ label: String, defaults: UserDefaults? = nil, beforeIndexCommit: (@Sendable () throws -> Void)? = nil,
        configureManager: ((DownloadManager) -> Void)? = nil,
        beforeStartup: ((AppModel, DownloadStore, BackgroundDownloadSession) async throws -> Void)? = nil
    ) async throws -> Harness {
        let directory = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("admission-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let host = "\(UUID().uuidString.lowercased()).season.test.invalid"
        let gate = SeasonMetadataGate(events: events)
        let stub = TestURLProtocolStub(route: .host(host), onStart: { gate.receive($0) })
        let transport = URLSession(configuration: stub.configuration)
        let identity = PlatformClientIdentity.make(clientIdentifier: "admission-\(label)")
        let model = AppModel(identity: identity, token: "fixture-token",
                             client: PlexClient(session: transport, identity: identity))
        model.serverToken = "fixture-token"
        model.serverBaseURL = URL(string: "https://\(host)")
        let events = self.events
        let store = DownloadTestFiles.store(baseDirectory: directory, indexPersistence: .init { data, url in
            try beforeIndexCommit?()
            try DownloadIndexFileCommitter().commit(data, to: url)
            events.signal()
        })
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        try await beforeStartup?(model, store, session)
        let manager = DownloadTestFiles.manager(appModel: model, store: store, session: session,
                                      registerForBackgroundEvents: false, preferencesDefaults: defaults)
        manager.setQueuePausedForTesting(false)
        configureManager?(manager)
        let harness = Harness(directory: directory, host: host, gate: gate, stub: stub, transport: transport,
                              store: store, session: session, manager: manager,
                              completions: AdmissionCompletions(manager))
        DownloadTestFiles.onCleanup { await harness.teardown() }
        try #require(await manager.awaitStartupRecoveryForTesting())
        return harness
    }

    private func plan(_ id: String, choice: DownloadIntentChoice = .existingVersion) throws
        -> SeasonEpisodeDownloadPlan {
        SeasonEpisodeDownloadPlan(
            item: try JSONDecoder().decode(MediaItem.self, from: SeasonMetadataGate.itemData(id)),
            backend: .plex, choice: choice, mediaIndex: 0, partIndex: 0,
            audioStreamIndex: nil, mediaSourceIDOverride: nil, estimatedBytes: 100, shouldStart: true)
    }

    /// A parked static Plex row bound to the fixture's exact Part.
    @discardableResult
    private func seedStaticRow(_ id: String, status: DownloadStatus = .paused, host: String,
                               in store: DownloadStore) async throws -> DownloadAttemptKey {
        let attemptID = DownloadAttemptID.generated()
        let metadata = OfflineMetadata(
            ratingKey: id, title: "Episode fixture", type: "episode", mediaIndex: 0, partIndex: 0,
            sourcePartID: 11, backendKind: .plex, backendBaseURLString: "https://\(host)",
            downloadLane: .original, resumeMode: .staticByteRange, serverPreparedVersion: true)
        let record = DownloadRecord(
            ratingKey: id, attemptID: attemptID, title: "Episode fixture",
            localURL: store.destinationURL(ratingKey: id, ext: "mp4"), status: status,
            metadata: metadata)
        let key = DownloadAttemptKey(ratingKey: id, attemptID: attemptID)
        try #require(await store.createAttemptOwnedRecordAsync(record, attemptID: attemptID) == .committed(key))
        return key
    }

    @Test func loweringConcurrencyPreservesTransfersAndWaitsForOccupancyToDrop() async throws {
        let suiteName = "LowerDownloadConcurrency-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let h = try await makeHarness("lower-concurrency", defaults: defaults)
        let result = await h.manager.commitSeasonPlan(.init(
            newPlans: try (1...3).map { try plan("episode-\($0)") }, retryAttempts: []))
        #expect(result.succeeded)
        try #require(await waitUntil { h.gate.heldIDs.count == 2 })
        let running = h.gate.heldIDs
        for id in running { h.gate.releaseMetadata(id: id, failing: false) }
        try #require(await waitUntil { h.gate.transferPaths.count == 2 })

        let before = try running.map { try #require(h.store.record(for: $0)) }
        defaults.set(1, forKey: PlaybackPreferences.Keys.simultaneousDownloads)
        h.manager.pumpAdmission()
        for record in before {
            #expect(h.session.isTrackingTransfer(ratingKey: record.ratingKey))
            let after = try #require(h.store.record(for: record.ratingKey))
            #expect(after.attemptID == record.attemptID)
            #expect(after.lifecycle == record.lifecycle)
            #expect(after.status == record.status)
        }
        #expect(h.gate.metadataIDs.count == 2)
        h.manager.delete(ratingKey: running[0])
        await h.manager.drainManagerOperationsForTesting()
        h.manager.pumpAdmission()
        #expect(h.session.isTrackingTransfer(ratingKey: running[1]))
        #expect(h.gate.metadataIDs.count == 2, "occupancy equal to the lowered cap still blocks admission")
        h.manager.delete(ratingKey: running[1])
        try #require(await waitUntil { h.gate.metadataIDs.count == 3 })
    }

    @Test func raisingConcurrencyWakesAdmissionWithoutAnotherQueueAction() async throws {
        let suiteName = "RaiseDownloadConcurrency-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(1, forKey: PlaybackPreferences.Keys.simultaneousDownloads)
        let h = try await makeHarness("raise-concurrency", defaults: defaults)
        let result = await h.manager.commitSeasonPlan(.init(
            newPlans: try (1...5).map { try plan("episode-\($0)") }, retryAttempts: []))
        #expect(result.succeeded)
        try #require(await waitUntil { h.gate.heldIDs.count == 1 })
        #expect(h.gate.metadataIDs.count == 1)

        // The same UserDefaults write as Settings' AppStorage must wake the manager itself.
        defaults.set(5, forKey: PlaybackPreferences.Keys.simultaneousDownloads)
        try #require(await waitUntil { h.gate.heldIDs.count == 4 })
        #expect(h.manager.admission.supervised.count == 4)
        #expect(h.store.records.filter { $0.lifecycle == .planned }.count == 1)
    }

    @Test(arguments: [1, 3, 5])
    func relaunchAdmissionUsesTheStoredConcurrency(total: Int) async throws {
        let suiteName = "RelaunchDownloadConcurrency-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(total, forKey: PlaybackPreferences.Keys.simultaneousDownloads)
        let h = try await makeHarness("relaunch-concurrency", defaults: defaults)
        h.manager.admission.recoveryComplete = false
        // A tie broken by rating key would pick the opposite end of the season.
        let order = (1...5).reversed().map { "episode-\($0)" }
        let result = await h.manager.commitSeasonPlan(.init(
            newPlans: try order.map { try plan($0) }, retryAttempts: []))
        #expect(result.succeeded)
        let flush = await h.store.flushPersistence(through: h.store.currentPersistenceTicket(), timeout: 10)
        guard case .committed = flush else {
            Issue.record("Waiting downloads did not persist")
            return
        }
        let reopenedDefaults = try #require(UserDefaults(suiteName: suiteName))
        let reopenedStore = DownloadTestFiles.store(baseDirectory: h.directory)
        let reopenedSession = BackgroundDownloadSession(store: reopenedStore,
                                                        protocolClasses: [TestURLProtocol.self])
        let relaunched = DownloadTestFiles.manager(appModel: h.manager.appModel, store: reopenedStore,
                                         session: reopenedSession, registerForBackgroundEvents: false,
                                         preferencesDefaults: reopenedDefaults)
        relaunched.setQueuePausedForTesting(false)
        try #require(await relaunched.awaitStartupRecoveryForTesting())
        try #require(await waitUntil { h.gate.heldIDs.count == max(1, total - 1) })
        #expect(relaunched.admission.limits.maximumTotal == total)
        #expect(Set(h.gate.heldIDs) == Set(order.prefix(max(1, total - 1))))
        #expect(reopenedStore.records.filter { $0.lifecycle == .planned }.count == 5 - max(1, total - 1))
        // Fence further starts while both test runtimes release their held work.
        relaunched.admission.recoveryComplete = false
        for row in reopenedStore.records { relaunched.delete(ratingKey: row.ratingKey) }
        await relaunched.drainManagerOperationsForTesting()
        relaunched.admissionPumpTask?.cancel()
        relaunched.admissionWakeTask?.cancel()
        reopenedSession.invalidateInjectedSessionForTesting()
    }

    // MARK: - P5 storage pins

    /// A static Plex row with a known source size and `bytes` already on disk.
    private func seedSizedRow(_ id: String, bytes: Int, host: String, in store: DownloadStore,
                              serverPreparedVersion: Bool = true, status: DownloadStatus = .paused,
                              sourceBytes: Int = 1_000) async throws -> DownloadAttemptKey {
        let attemptID = DownloadAttemptID.generated()
        let metadata = OfflineMetadata(
            ratingKey: id, title: "Episode fixture", type: "episode", duration: 2_400_000,
            mediaIndex: 0, partIndex: 0, sourcePartID: 11, sourcePartSize: sourceBytes,
            backendKind: .plex, backendBaseURLString: "https://\(host)",
            downloadLane: .original, resumeMode: .staticByteRange,
            serverPreparedVersion: serverPreparedVersion)
        let record = DownloadRecord(
            ratingKey: id, attemptID: attemptID, title: "Episode fixture",
            localURL: store.destinationURL(ratingKey: id, ext: "mp4"), bytes: bytes,
            status: status, metadata: metadata)
        let key = DownloadAttemptKey(ratingKey: id, attemptID: attemptID)
        #expect(await store.createAttemptOwnedRecordAsync(record, attemptID: attemptID) == .committed(key))
        return key
    }

    private func isStorageLimit(_ error: DownloadManager.DownloadError?) -> Bool {
        if case .storageLimitExceeded = error { return true }
        return false
    }

    /// S1. At the end of launch enumeration, inject both results of a full-disk
    /// append. Only a candidate captured before that failure can be redriven.
    @Test(arguments: [false, true])
    func interruptedRecoveryKeepsStorageFailure(backendReady: Bool) async throws {
        let id = "episode-1"
        let injected = TestLockedBox(false)
        let h = try await makeHarness("storage-park", beforeStartup: { model, store, session in
            let host = try #require(model.serverBaseURL?.host)
            let directory = DownloadTestFiles.temporaryDirectory
            let available = try #require(DownloadVolumeFreeSpace.measure(directory: directory))
            // Exercise the real space gate without filling the simulator.
            let expected = Int(available.bytes) + 10_000_000_000
            let key = try await seedSizedRow(id, bytes: 3, host: host, in: store,
                                             status: .downloading, sourceBytes: expected)
            let working = try #require(store.attemptWorkingFileURL(for: key))
            try Data([1, 2, 3]).write(to: working)
            if !backendReady { model.serverBaseURL = nil }
            try #require((model.backendSession(for: .plex) != nil) == backendReady)
            try #require(store.interruptedStaticByteRangeKeys() == [id])
            session.rangeBodyDirectoryForTesting = working.deletingLastPathComponent()
            session.rangeStashSweepDidEnumerateForTesting = { [weak session] in
                guard case .accepted = store.submitLifecycleEvent(.transferFailed(.storage), for: key) else {
                    Issue.record("could not record storage failure during enumeration")
                    return
                }
                session?.onError?(key, .storageFull)
                injected.withValue { $0 = true }
            }
        })
        h.session.rangeStashSweepDidEnumerateForTesting = nil
        try #require(injected.value)
        let attempt = try #require(h.store.record(for: id)?.attemptID)
        let key = DownloadAttemptKey(ratingKey: id, attemptID: attempt)
        let working = try #require(h.store.attemptWorkingFileURL(for: key))
        try #require(await eventually { h.manager.hasPendingStaticRangeResumes })
        let history = try #require(h.store.lifecycleState(for: key)?.history)
        let stored = history.lastFailure == .storage || history.storagePark != nil
        let message = h.manager.lastError[id]
        try #require(h.gate.metadataIDs.isEmpty)
        h.manager.appModel.serverBaseURL = URL(string: "https://\(h.host)")
        h.manager.drainPendingStaticRangeResumes()
        let retried = h.manager.admission.supervised[id]?.origin == .automatic
        if retried {
            #expect(!stored)
            #expect(message == .interruptedResumable)
            try #require(await waitUntil { h.gate.heldIDs == [id] })
            h.gate.releaseMetadata(id: id, failing: true)
        } else {
            #expect(stored)
            #expect(message == .storageFull)
        }
        withKnownIssue("#486: a missing backend overwrites storage-full before recovery retries") {
            #expect(!retried)
        } when: { !backendReady }
        #expect(try Data(contentsOf: working) == Data([1, 2, 3]))
    }

    enum PeerReply: CaseIterable { case missingFirst, missingLast, bothFit }

    /// Storage S2. Queue two plans separately behind Pause All. A later
    /// admission can charge a Part that its refresh will reject. Reverse
    /// the responses or let both Parts fit as controls.
    @Test(arguments: PeerReply.allCases)
    func capAdmitsTheOnlyUsableEpisode(_ reply: PeerReply) async throws {
        let h = try await makeHarness("cap-grant")
        let valid = "episode-1", peer = "episode-2"
        h.manager.storageLimitBytesOverrideForTesting = reply == .bothFit ? 200 : 100
        h.manager.setQueuePausedForTesting(true)
        for id in [valid, peer] {
            let seed = try plan(id)
            try #require(h.manager.estimatedBytes(for: seed.item, choice: .existingVersion, backend: .plex) == 100)
            let result = await h.manager.commitSeasonPlan(.init(newPlans: [seed], retryAttempts: []))
            try #require(result.succeeded)
        }
        let planned = h.manager.storageCapRows()
        try #require(planned.count == 2 && planned.allSatisfy { $0.contribution == 0 })
        h.manager.resumeQueue()
        try #require(await waitUntil { h.gate.heldIDs.count == 2 })
        let current = h.manager.storageCapRows()
        try #require(current.count == 2 && current.allSatisfy { $0.contribution == 100 })
        for id in reply == .missingFirst ? [peer, valid] : [valid, peer] {
            let generation = try #require(h.manager.admission.supervised[id]?.generation)
            let missing = id == peer && reply != .bothFit
            h.gate.releaseMetadata(id: id, failing: false, partID: missing ? 12 : 11)
            try #require(await h.completions.wait(for: [generation]))
            await h.manager.drainManagerOperationsForTesting()
        }
        if reply != .bothFit {
            let attempt = try #require(h.store.record(for: peer)?.attemptID)
            #expect(h.store.lifecycleState(for: .init(ratingKey: peer, attemptID: attempt))?.history.lastFailure == .sourceMissing)
        }
        let refused = isStorageLimit(h.manager.lastError[valid])
        if refused {
            #expect(h.manager.storageLimitMessage(adding: 100, replacingRatingKey: valid) == nil)
            #expect(h.store.record(for: valid)?.status == .failed)
            #expect(h.gate.transferPaths.isEmpty)
        } else {
            let expected = reply == .bothFit ? 2 : 1
            try #require(await waitUntil { h.gate.transferPaths.count == expected })
            #expect(h.gate.transferPaths.contains("/library/parts/episode-1/file.mp4"))
        }
        withKnownIssue("Storage S2 (#625): a provisional reservation can strand the only valid episode") {
            #expect(!refused)
        } when: { reply == .missingLast }
    }

    /// B24 (P5 review 4): the cap counts the larger of the durable checkpoint and `bytes`.
    @Test func capRowsCountTheDurableCheckpointWhenItIsAheadOfBytes() async throws {
        let h = try await makeHarness("cap-checkpoint")
        let key = try await seedSizedRow("episode-1", bytes: 100, host: h.host, in: h.store)
        let working = try #require(h.store.attemptWorkingFileURL(for: key))
        try FileManager.default.createDirectory(at: working.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(count: 600).write(to: working)
        let row = try #require(h.manager.storageCapRows().first { $0.id == "episode-1" })
        #expect(row.retainedBytes == 600)
    }

    /// P5 pin 6: a season commit charges its retried rows' remaining bytes.
    @Test func aSeasonCommitChargesRetriedRowsRemainingBytes() async throws {
        let h = try await makeHarness("season-retry-cap")
        let key = try await seedSizedRow("episode-1", bytes: 100, host: h.host, in: h.store)
        h.manager.refreshRecords()
        h.manager.storageLimitBytesOverrideForTesting = 500
        let expected = try #require(h.manager.storageLimitMessage(adding: 900))
        let result = await h.manager.commitSeasonPlan(.init(newPlans: [], retryAttempts: [key]))
        #expect(result.failureMessage == expected, "refused by the cap, not by anything else")
        #expect(h.gate.metadataIDs.isEmpty, "a refused season never starts the retry")
        // 100 held + 900 remaining fits exactly in 1 000.
        h.manager.storageLimitBytesOverrideForTesting = 1_000
        #expect(h.manager.seasonStorageLimitMessage(newKnownBytes: 0, retryAttempts: [key]) == nil)
    }

    /// P5 review 3: a persisted-blob Resume passes the cap first and keeps its blob on refusal.
    @Test func aBlobResumeOverTheCapIsRefusedAndKeepsItsBlob() async throws {
        let h = try await makeHarness("blob-cap")
        let key = try await seedSizedRow("episode-1", bytes: 100, host: h.host, in: h.store)
        #expect(await h.store.resolve(h.store.submitResumeData(for: key, Data("fixture-blob".utf8)), deadline: .after(30)) == .applied)
        h.manager.refreshRecords()
        h.manager.storageLimitBytesOverrideForTesting = 500
        let record = try #require(h.store.record(for: "episode-1"))
        let task = h.manager.retry(record: record, allowReplacingExistingActiveRow: false)
        await task?.value
        #expect(isStorageLimit(h.manager.lastError["episode-1"]))
        #expect(h.store.resumeData(for: key) != nil, "the blob survives the refusal")
        #expect(h.store.record(for: "episode-1")?.status == .paused)
    }

    /// B41 (P5 pin 4): the validation fallback checks the cap before creating an optimize job.
    @Test func theValidationFallbackChecksTheCapBeforeCreatingAnOptimizeJob() async throws {
        let h = try await makeHarness("fallback-cap")
        _ = try await seedSizedRow("episode-1", bytes: 100, host: h.host, in: h.store,
                                   serverPreparedVersion: false)
        h.manager.refreshRecords()
        h.manager.storageLimitBytesOverrideForTesting = 1_000
        await h.manager.fallbackOriginalValidationFailureIfPossible(ratingKey: "episode-1")
        #expect(isStorageLimit(h.manager.lastError["episode-1"]))
        #expect(!h.manager.activeJobs.contains("episode-1"), "no optimize job was started")
    }

    /// B63 + B72: Resume All queues every parked row and admits only the static cap; the rest
    /// wait with a retry request until a lane frees.
    @Test func resumeAllAdmitsParkedRowsWithinTheStaticLane() async throws {
        let h = try await makeHarness("resume-all")
        let ids = (1...5).map { "episode-\($0)" }
        for id in ids { try await seedStaticRow(id, host: h.host, in: h.store) }
        h.manager.refreshRecords()

        h.manager.resumeQueue()

        try #require(await waitUntil { h.gate.heldIDs.count == 2 })
        for _ in 0..<3 { h.manager.pumpAdmission() }
        #expect(h.gate.metadataIDs.count == 2, "only the static cap starts")
        #expect(h.manager.admission.supervised.count == 2)
        let waiting = h.store.records.filter { $0.admissionIntent == .retryRequested }
        #expect(waiting.count == 3)
        #expect(waiting.allSatisfy { $0.status == .paused })

        // A started row keeps its lane while its transfer is pending; deleting it frees the lane
        // and the next waiting row is admitted.
        let first = try #require(h.gate.heldID)
        h.gate.releaseMetadata(id: first, failing: false)
        try #require(await waitUntil { h.gate.transferPaths.count == 1 })
        #expect(h.gate.metadataIDs.count == 2)
        h.manager.delete(ratingKey: first)
        try #require(await waitUntil { h.gate.metadataIDs.count == 3 })
    }

    @Test func bulkToolbarTracksAdmissionAndPausesTheWholeMixedQueue() async throws {
        let h = try await makeHarness("bulk-mixed")
        for id in (1...5).map({ "episode-\($0)" }) {
            try await seedStaticRow(id, host: h.host, in: h.store)
        }
        h.manager.refreshRecords()
        #expect(h.manager.offlineLibrarySnapshot.queueToolbarAction == .resumeQueue)
        h.manager.resumeQueue()
        try #require(await waitUntil { h.gate.heldIDs.count == 2 })
        #expect(h.manager.offlineLibrarySnapshot.queueToolbarAction == .pauseQueue)
        #expect(h.manager.offlineLibrarySnapshot.queueToolbarAction?.systemImage == "pause.circle")
        let generations = h.manager.admission.supervised.values.map(\.generation)
        h.manager.pauseQueue()
        #expect(h.manager.isQueuePaused)
        #expect(h.manager.preferencesDefaults.bool(forKey: "downloads.queuePaused"))
        #expect(h.manager.admission.supervised.isEmpty)
        // These starts are still held at metadata, so there is no URLSession task to drain.
        #expect(h.store.records.allSatisfy { $0.status == .paused && $0.admissionIntent == nil })
        #expect(h.manager.offlineLibrarySnapshot.queueToolbarAction == .resumeQueue)
        #expect(h.manager.offlineLibrarySnapshot.queueToolbarAction?.systemImage == "play.circle")
        #expect(h.manager.offlineLibrarySnapshot.rows.allSatisfy { !$0.isRetrying })
        // Successful late metadata responses must not resurrect either paused start.
        for id in h.gate.heldIDs { h.gate.releaseMetadata(id: id, failing: false) }
        try #require(await h.completions.wait(for: generations))
        #expect(h.gate.transferPaths.isEmpty)
        for _ in 0..<3 { h.manager.pumpAdmission() }
        #expect(h.gate.metadataIDs.count == 2)
    }

    /// One supervised, admitted Plex row with a source lookup in flight and no transfer yet.
    private func holdFirstRefresh(_ h: Harness, id: String) async throws
        -> (OfflineDownloadRowActionIdentity, UUID) {
        let result = await h.manager.commitSeasonPlan(.init(newPlans: [try plan(id)], retryAttempts: []))
        try #require(result.succeeded)
        try #require(await waitUntil { h.gate.heldIDs == [id] })
        let original = try #require(h.manager.admission.supervised[id]?.generation)
        let attempt = try #require(h.store.record(for: id)?.attemptID)
        let identity = OfflineDownloadRowActionIdentity(ratingKey: id, attemptID: attempt)
        return (identity, original)
    }

    /// Observe the grant before the start can finish and release its lane.
    private func foregroundRecoveryAdmitted(_ id: String, in h: Harness) async throws -> Bool {
        let recovered = P6Acknowledgement<(success: Bool, admitted: Bool)>()
        h.manager.foregroundRecoveryDidResolveForTesting = { success in
            recovered.signal((success, h.manager.admission.supervised[id]?.origin == .automatic))
        }
        defer { h.manager.foregroundRecoveryDidResolveForTesting = nil }
        h.manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
        let result = try #require(await recovered.wait(seconds: 10))
        try #require(result.success)
        return result.admitted
    }

    /// #517. A real metadata request owns the grant before any URLSession media task exists.
    @Test func foregroundRecoveryKeepsTheOriginalStart() async throws {
        let h = try await makeHarness("supervised-foreground")
        let id = "episode-1"
        let (identity, original) = try await holdFirstRefresh(h, id: id)
        let admitted = try await foregroundRecoveryAdmitted(id, in: h)
        #expect(!admitted)
        #expect(h.manager.admission.isCurrent(id, generation: original))
        #expect(h.store.record(for: id)?.attemptID == identity.attemptID)
        #expect(h.store.record(for: id)?.lifecycle == .admitted)
        h.gate.releaseMetadata(id: id, failing: false)
        try #require(await h.completions.wait(for: [original]))
        try #require(await waitUntil { !h.gate.transferPaths.isEmpty })
        #expect(h.gate.metadataIDs == [id])
        #expect(h.gate.transferPaths == ["/library/parts/episode-1/file.mp4"])
    }

    /// #627. The manager refreshes Plex metadata and reacquires the task itself. Only
    /// the HTTP responses and the loss of in-process tracking are simulated.
    private func rejectRedeliveredHead(_ id: String, in h: Harness, cycle: Int,
                                       holdAdmission: Bool) async throws -> DownloadAttemptKey {
        try #require(await waitUntil { h.gate.heldIDs == [id] })
        let start = try #require(h.manager.admission.supervised[id])
        if cycle > 0 { #expect(start.origin == .automatic) }
        h.gate.releaseMetadata(id: id, failing: false)
        try #require(await eventually { h.manager.admission.supervised[id] == nil },
                     "The start after refresh \(cycle) did not finish")
        try #require(await waitUntil { h.gate.transferPaths.count == cycle + 1 },
                     "Missing range request after metadata refresh \(cycle)")
        let request = try #require(h.gate.lastTransfer)
        let owner = try #require(h.store.record(for: id)?.attemptID)
        let key = DownloadAttemptKey(ratingKey: id, attemptID: owner)
        try #require(request.range == "bytes=0-99")
        let task = try #require(await h.session.healthTasksForTesting().first as? URLSessionDownloadTask)
        h.session.forgetRangeTaskForTesting(task.taskIdentifier)
        let checkpoint = P6Acknowledgement<Bool>()
        h.session.checkpointDidResolveForTesting = { checkpoint.signal(true) }
        // A concurrent season commit closes admission until the pump's next drain.
        if holdAdmission {
            try #require(!h.manager.hasPendingStaticRangeResumes)
            h.manager.seasonPlanCommitsInFlight = 1
        }
        request.finish(status: 206, body: Data(count: 50), headers: [
            "Content-Range": "bytes 0-49/100", "Content-Length": "50", "ETag": "\"v1\""
        ])
        try #require(await checkpoint.wait(seconds: 5) == true)
        await h.session.drainRangeIOForTesting()
        #expect(h.store.rangeValidator(for: key) == nil)
        #expect(h.store.durableStaticRangeCheckpointSize(for: key) == 0)
        if holdAdmission {
            try #require(await eventually { h.manager.hasPendingStaticRangeResumes })
            #expect(h.manager.admission.supervised[id] == nil)
        }
        return key
    }

    @Test(arguments: [false, true])
    func rejectedHeadsStopAfterAuthenticatedRebuilds(deferred: Bool) async throws {
        let h = try await makeHarness("redelivered-heads")
        let id = "episode-1"
        _ = try await holdFirstRefresh(h, id: id)
        let limit = StaticRangeRetryBudget().maxOffsetMismatchRetries
        var owners = Set<DownloadAttemptKey>()
        for cycle in 0...limit {
            let delay = deferred && cycle < limit
            let key = try await rejectRedeliveredHead(id, in: h, cycle: cycle, holdAdmission: delay)
            #expect(owners.insert(key).inserted)
            if delay {
                h.manager.seasonPlanCommitsInFlight = 0
                h.manager.drainPendingStaticRangeResumes()
            }
            if cycle == limit {
                try #require(h.store.record(for: key)?.status == .paused)
                #expect(h.store.lifecycleState(for: key)?.history.pauseCause == .deferredResume)
            }
        }
        await h.manager.drainManagerOperationsForTesting()
        h.manager.refreshRecords()
        #expect(h.store.record(for: id)?.status == .paused)
        #expect(h.gate.metadataIDs.count == limit + 1)
        #expect(h.gate.transferPaths.count == limit + 1)
        #expect(h.gate.unexpectedPaths.isEmpty)
        #expect(!h.session.ownsInProgressStaticRangeWork(ratingKey: id))
    }

    @Test(arguments: [false, true])
    func deferredRebuildRespectsRowAction(delete: Bool) async throws {
        let h = try await makeHarness("deferred-rebuild-action")
        let id = "episode-1"
        _ = try await holdFirstRefresh(h, id: id)
        let key = try await rejectRedeliveredHead(id, in: h, cycle: 0, holdAdmission: true)
        let row = OfflineDownloadRowActionIdentity(ratingKey: id, attemptID: key.attemptID)
        let pauseCheckpoint = P6Acknowledgement<Bool>()
        if delete {
            try #require(h.manager.delete(row))
            try #require(await waitUntil { h.store.record(for: id) == nil })
        } else {
            h.session.checkpointDidResolveForTesting = { pauseCheckpoint.signal(true) }
            try #require(h.manager.pause(row))
        }
        h.manager.seasonPlanCommitsInFlight = 0
        h.manager.drainPendingStaticRangeResumes()
        try #require(!h.manager.hasPendingStaticRangeResumes)
        await h.manager.drainManagerOperationsForTesting()
        if delete {
            #expect(h.store.record(for: id) == nil)
        } else {
            // A taskless Pause still saves its own checkpoint after querying URLSession.
            try #require(await pauseCheckpoint.wait(seconds: 5) == true)
            await h.session.drainRangeIOForTesting()
            #expect(h.store.lifecycleState(for: key)?.history.pauseCause == .user)
        }
        #expect(h.gate.metadataIDs == [id])
        #expect(h.gate.transferPaths.count == 1)
        #expect(!h.manager.hasPendingStaticRangeResumes)
        #expect(!h.session.ownsInProgressStaticRangeWork(ratingKey: id))
    }

    /// #626. Pause the same admitted static row on either side of the manager's
    /// foreground snapshot. The original metadata request is still held.
    @Test(arguments: [false, true])
    func foregroundRecoveryRespectsPause(afterSnapshot: Bool) async throws {
        let h = try await makeHarness("pause-foreground")
        let id = "episode-1"
        let (identity, original) = try await holdFirstRefresh(h, id: id)
        let paused = P6Acknowledgement<Bool>()
        let previous = h.session.onChange
        h.session.onChange = {
            previous?()
            paused.signal(true)
        }
        defer {
            h.manager.foregroundSnapshotDidFinishForTesting = nil
            h.session.onChange = previous
        }
        try #require(h.store.interruptedStaticByteRangeKeys() == [id])
        func pauseNow() {
            #expect(h.manager.pause(identity))
            #expect(h.store.record(for: id)?.status == .paused)
            #expect(h.manager.admission.supervised[id] == nil)
        }
        if afterSnapshot {
            h.manager.foregroundSnapshotDidFinishForTesting = { pauseNow() }
        } else {
            pauseNow()
            try #require(await paused.wait(seconds: 10) == true)
        }
        let admitted = try await foregroundRecoveryAdmitted(id, in: h)
        #expect(!admitted)
        #expect(!h.manager.hasPendingStaticRangeResumes)
        if afterSnapshot { try #require(await paused.wait(seconds: 10) == true) }
        h.gate.releaseMetadata(id: id, failing: false)
        try #require(await h.completions.wait(for: [original]))
        let key = DownloadAttemptKey(ratingKey: id, attemptID: try #require(identity.attemptID))
        let state = try #require(h.store.lifecycleState(for: key))
        #expect(state.lifecycle == .paused)
        #expect(state.history.pauseCause == .user)
        #expect(h.gate.metadataIDs == [id])
        #expect(h.gate.transferPaths.isEmpty)
    }

    /// #626. Unlike an in-flight metadata request, this row enters the snapshot. A pause
    /// during enumeration must still win. Otherwise resume once from the durable offset.
    @Test(arguments: [0, 3], [false, true])
    func foregroundRecoveryResumesInterruptedStaticTransfer(checkpointBytes: Int, pauseDuringListing: Bool) async throws {
        let h = try await makeHarness("interrupted-foreground")
        let id = "episode-1"
        let key = try await seedSizedRow(id, bytes: checkpointBytes, host: h.host, in: h.store,
                                         status: .downloading, sourceBytes: 100)
        if checkpointBytes > 0 {
            let working = try #require(h.store.attemptWorkingFileURL(for: key))
            try Data(count: checkpointBytes).write(to: working)
        }
        try #require(h.store.interruptedStaticByteRangeKeys() == [id])
        if pauseDuringListing {
            h.manager.foregroundSnapshotDidFinishForTesting = {
                #expect(h.manager.pause(.init(ratingKey: id, attemptID: key.attemptID)))
            }
        }
        defer { h.manager.foregroundSnapshotDidFinishForTesting = nil }
        let admitted = try await foregroundRecoveryAdmitted(id, in: h)
        if pauseDuringListing {
            #expect(!admitted)
            #expect(h.store.lifecycleState(for: key)?.history.pauseCause == .user)
            #expect(h.gate.metadataIDs.isEmpty)
            #expect(h.gate.transferPaths.isEmpty)
            return
        }
        try #require(admitted)
        try #require(await waitUntil { h.gate.heldIDs == [id] })
        h.gate.releaseMetadata(id: id, failing: false)
        try #require(await waitUntil { !h.gate.transferPaths.isEmpty })
        try #require(await eventually { h.manager.admission.supervised[id] == nil })
        try #require(h.session.isTrackingTransfer(ratingKey: id))
        let duplicated = try await foregroundRecoveryAdmitted(id, in: h)
        #expect(!duplicated)
        #expect(h.session.isTrackingTransfer(ratingKey: id))
        #expect(h.gate.metadataIDs == [id])
        #expect(h.gate.transferPaths == ["/library/parts/episode-1/file.mp4"])
        let range = try #require(h.gate.firstTransferRange)
        #expect(range.hasPrefix("bytes=\(checkpointBytes)-"))
    }

    /// #612. The first repair parks an interrupted transfer before its write fails.
    /// The second listing sees a parked row, but still owes the original attempt one resume.
    @Test(arguments: [false, true])
    func failedLaunchRepairResumesTheOriginalTransferOnce(pause: Bool) async throws {
        let id = "episode-1"
        let failNext = TestLockedBox(false)
        var observedFailure = false
        let h = try await makeHarness("launch-repair", beforeIndexCommit: {
            try failNext.withValue { armed in
                guard armed else { return }
                armed = false
                throw CocoaError(.fileWriteUnknown)
            }
        }, configureManager: { manager in
            manager.initialReconcileDidResolveForTesting = { [weak manager] result in
                guard case .failed? = result, let manager else { return }
                observedFailure = true
                guard pause, let row = manager.store.record(for: id) else { return }
                // Pausing a waiting retry withdraws its intent without changing the earlier
                // system pause cause. The launch candidate predates both actions.
                manager.resumeQueue()
                #expect(manager.store.record(for: id)?.admissionIntent == .retryRequested)
                #expect(manager.pause(.init(ratingKey: id, attemptID: row.attemptID)))
            }
        }, beforeStartup: { model, store, _ in
            let host = try #require(model.serverBaseURL?.host)
            let key = try await seedSizedRow(id, bytes: 3, host: host, in: store,
                                             status: .downloading, sourceBytes: 100)
            let working = try #require(store.attemptWorkingFileURL(for: key))
            try Data([1, 2, 3]).write(to: working)
            failNext.withValue { $0 = true }
        })
        try #require(observedFailure)
        if pause {
            h.manager.pumpAdmission()
            #expect(h.store.record(for: id)?.admissionIntent == nil)
            #expect(h.manager.admission.supervised[id] == nil)
            #expect(!h.manager.hasPendingStaticRangeResumes)
            #expect(h.gate.metadataIDs.isEmpty)
            #expect(h.gate.transferPaths.isEmpty)
            return
        }
        try #require(await waitUntil { h.gate.heldIDs == [id] })
        let original = try #require(h.manager.admission.supervised[id])
        #expect(original.origin == .automatic)
        _ = try await foregroundRecoveryAdmitted(id, in: h)
        #expect(h.manager.admission.isCurrent(id, generation: original.generation))
        h.gate.releaseMetadata(id: id, failing: false)
        try #require(await waitUntil { !h.gate.transferPaths.isEmpty })
        try #require(await eventually { h.manager.admission.supervised[id] == nil })
        let duringTransfer = try await foregroundRecoveryAdmitted(id, in: h)
        #expect(!duringTransfer)
        #expect(h.session.isTrackingTransfer(ratingKey: id))
        #expect(h.gate.metadataIDs == [id])
        #expect(h.gate.transferPaths == ["/library/parts/episode-1/file.mp4"])
        #expect(h.gate.firstTransferRange?.hasPrefix("bytes=3-") == true)
    }

    enum RefreshOrder: CaseIterable { case freshMissing, freshMatch, staleFirst }

    /// A9. A paused first start still awaits metadata. Resume can restore queued
    /// status for the same attempt under a different supervision generation.
    @Test(arguments: RefreshOrder.allCases)
    func supersededSeasonRefreshCannotStartAfterResume(_ order: RefreshOrder) async throws {
        let h = try await makeHarness("resume-refresh")
        let id = "episode-1"
        let (identity, first) = try await holdFirstRefresh(h, id: id)
        let attempt = try #require(identity.attemptID)
        // The session also publishes the no-task pause after its async task listing.
        // Let that settle before Resume so only the two metadata responses race.
        let paused = P6Acknowledgement<Bool>()
        let previous = h.session.onChange
        h.session.onChange = {
            previous?()
            paused.signal(true)
        }
        try #require(h.manager.pause(identity))
        try #require(await paused.wait(seconds: 10) == true)
        h.session.onChange = previous
        try #require(h.store.record(for: id)?.status == .paused)
        try #require(h.manager.retry(identity))
        try #require(await waitUntil { h.gate.heldIDs == [id, id] && h.store.record(for: id)?.status == .queued })
        let second = try #require(h.manager.admission.supervised[id]?.generation)
        try #require(second != first && h.store.record(for: id)?.attemptID == attempt)
        try #require(h.store.record(for: id)?.metadata?.sourcePartID == 11)

        // The older metadata lists Part 11. Only the successful control still has it on retry.
        if order == .staleFirst {
            h.gate.releaseMetadata(id: id, failing: false)
            try #require(await h.completions.wait(for: [first]))
            if h.store.record(for: id)?.attemptID != attempt {
                try #require(await waitUntil { !h.gate.transferPaths.isEmpty })
            }
        }
        h.gate.releaseMetadata(id: id, failing: false, latest: true, partID: order == .freshMatch ? 11 : 12)
        try #require(await h.completions.wait(for: [second]))
        if order == .freshMatch {
            try #require(await waitUntil { !h.gate.transferPaths.isEmpty })
        }
        if order != .staleFirst {
            h.gate.releaseMetadata(id: id, failing: false)
            try #require(await h.completions.wait(for: [first]))
        }
        let current = try #require(h.store.record(for: id))
        withKnownIssue("#622: an earlier refresh can use the re-admitted row") {
            #expect((current.attemptID != attempt) == (order == .freshMatch))
        } when: { order == .staleFirst }
        if current.attemptID == attempt {
            let key = DownloadAttemptKey(ratingKey: id, attemptID: attempt)
            #expect(current.status == .failed)
            #expect(h.store.lifecycleState(for: key)?.history.lastFailure == .sourceMissing)
            #expect(h.gate.transferPaths.isEmpty)
        } else {
            #expect(h.gate.transferPaths == ["/library/parts/\(id)/file.mp4"])
        }
    }

    /// A6. Both plans are explicitly confirmed while the only slot is occupied.
    @Test func seasonRetryKeepsItsPlaceAheadOfALaterPlan() async throws {
        let suite = "SeasonOrder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: PlaybackPreferences.Keys.simultaneousDownloads)
        let h = try await makeHarness("season-order", defaults: defaults)
        let busy = await h.manager.commitSeasonPlan(.init(newPlans: [try plan("episode-0")], retryAttempts: []))
        try #require(busy.succeeded)
        try #require(await waitUntil { h.gate.heldIDs == ["episode-0"] })

        let key = try await seedStaticRow("episode-1", status: .failed, host: h.host, in: h.store)
        let retry = await h.manager.commitSeasonPlan(.init(newPlans: [], retryAttempts: [key]))
        try #require(retry.succeeded && retry.retried == 1)
        let later = await h.manager.commitSeasonPlan(.init(newPlans: [try plan("episode-2")], retryAttempts: []))
        try #require(later.succeeded)
        try #require(h.store.record(for: key)?.admissionIntent == .retryRequested)
        try #require(h.manager.admission.supervised.count == 1)
        h.manager.delete(ratingKey: "episode-0")
        try #require(await waitUntil { h.gate.metadataIDs.count >= 2 })
        withKnownIssue("#615: a failed episode in the earlier plan has automatic priority") {
            #expect(h.gate.metadataIDs[1] == "episode-1")
        }
    }

    /// Prep P2. A new item has no persisted server key when the sheet asks for room.
    /// Keep all Optimize pollers at the fixture transport, on one Plex server.
    @Test func newOptimizeTapChecksTheDestinationServer() async throws {
        let h = try await makeHarness("sheet-server")
        let manager = h.manager
        let cap = DownloadAdmissionLimits.maximumServerPreparationsPerServer
        func tap(_ id: String) async throws {
            let item = try plan(id).item
            try #require(h.store.record(for: id) == nil)
            await manager.requestDownload(item, backend: .plex, choice: .optimize(targetName: "1080p"),
                                          mediaIndex: 0, partIndex: 0, audioStreamIndex: nil)
        }
        for n in 1...cap { try await tap("episode-\(n)") }
        let occupants = manager.admissionOccupants(h.store.records)
        let server = try #require(occupants.first?.server)
        try #require(occupants.count == cap && occupants.allSatisfy {
            $0.lane == .serverPreparation && $0.server == server
        })

        try await tap("fresh")
        let row = try #require(h.store.record(for: "fresh"))
        #expect(manager.admissionServerKey(for: row) == server)
        let count = manager.admissionOccupants(h.store.records).filter { $0.server == server }.count
        withKnownIssue("#619: the sheet checks the unknown bucket before recording the server") {
            #expect(count == cap)
        }
        if count == cap {
            #expect(row.lifecycle == .planned)
            #expect(!manager.hasRegisteredServerPrepPoller(ratingKey: "fresh"))
        } else {
            #expect(count == cap + 1)
            #expect(manager.hasRegisteredServerPrepPoller(ratingKey: "fresh"))
        }
    }

    /// A7. An occupancy refresh between two admission passes must preserve the
    /// delay for the rest of a server's batch. Hold requests at the transport.
    @Test func prepSpacingSurvivesAnOccupancyRefresh() async throws {
        let h = try await makeHarness("prep-spacing")
        var now: TimeInterval = 100
        h.manager.admission.now = { now }
        h.manager.admission.recoveryComplete = false
        let limit = DownloadAdmissionLimits.serverPreparationSubmissionsPerPass
        let plans = try (1...(limit + 1)).map { try plan("episode-\($0)", choice: .optimize(targetName: "1080p")) }
        let result = await h.manager.commitSeasonPlan(.init(newPlans: plans, retryAttempts: []))
        try #require(result.succeeded)
        await h.manager.admissionPumpTask?.value
        now += 0.1 // All episode order timestamps have elapsed.
        h.manager.admission.recoveryComplete = true
        h.manager.pumpAdmission()
        try #require(h.manager.admission.supervised.count == limit)
        #expect(h.manager.admissionWakeTask != nil, "Withheld work needs a timer even without a refresh")
        try #require(h.manager.admission.supervised.values.allSatisfy { $0.lane == .serverPreparation })
        h.manager.refreshRecords()
        let earlyPass = try #require(h.manager.admissionPumpTask)
        await earlyPass.value
        withKnownIssue("#616: an occupancy refresh grants the remainder before the spacing wake") {
            #expect(h.manager.admission.supervised.count == limit)
        }
        now += DownloadAdmissionLimits.serverPreparationSubmissionSpacing
        h.manager.pumpAdmission()
        #expect(h.manager.admission.supervised.count == plans.count)
    }

    /// A8. A refresh can observe the deferral in memory before its write returns.
    /// Use the real occupancy-triggered pump with a stationary admission clock.
    @Test func deferralWriteKeepsTheNextGrantBehindBackoff() async throws {
        let hold = P6Hold()
        let h = try await makeHarness("backoff-write", beforeIndexCommit: { hold.hit() })
        defer { hold.release.signal() }
        let id = "episode-1"
        var now: TimeInterval = 100
        h.manager.admission.now = { now }
        let result = await h.manager.commitSeasonPlan(.init(newPlans: [try plan(id)], retryAttempts: []))
        try #require(result.succeeded)
        try #require(await waitUntil { h.gate.heldIDs == [id] })
        let first = try #require(h.manager.admission.supervised[id]?.generation)
        h.manager.refreshRecords()
        await h.manager.admissionPumpTask?.value
        try #require(h.store.record(for: id)?.lifecycle == .admitted)

        hold.arm()
        h.gate.releaseMetadata(id: id, failing: true)
        try #require(await hold.acknowledgement.wait(seconds: 5) == true)
        try #require(h.store.record(for: id)?.lifecycle == .planned)
        h.manager.refreshRecords()
        await h.manager.admissionPumpTask?.value
        try #require(hold.isHeld)
        let next = h.manager.admission.supervised[id]?.generation
        hold.release.signal()
        try #require(await h.completions.wait(for: [first]))
        let early = next != nil && next != first
        withKnownIssue("#621: supervision ends before a failed start records its retry delay") {
            #expect(!early)
        }
        if !early {
            let backoff = try #require(h.manager.admission.requestStates[id])
            #expect(backoff.eligibleAt > now)
            now = backoff.eligibleAt
            h.manager.pumpAdmission()
        }
        try #require(await waitUntil { h.gate.metadataIDs.count == 2 })
        #expect(h.gate.metadataIDs == [id, id])
    }

    @Test func queuePausedPreferenceIsIsolatedPerPreferencesDefaults() async throws {
        let defaultsA = TestUserDefaults()
        let defaultsB = TestUserDefaults()
        let hA = try await makeHarness("queue-paused-a", defaults: defaultsA.defaults)
        let hB = try await makeHarness("queue-paused-b", defaults: defaultsB.defaults)

        hA.manager.pauseQueue()
        #expect(hA.manager.isQueuePaused)
        #expect(defaultsA.defaults.bool(forKey: "downloads.queuePaused"))
        #expect(!hB.manager.isQueuePaused)
        #expect(!defaultsB.defaults.bool(forKey: "downloads.queuePaused"))

        // Fresh managers constructed against each domain read only their own persisted flag.
        let dirA = try DownloadTestFiles.makeDirectory("relaunch-a")
        let dirB = try DownloadTestFiles.makeDirectory("relaunch-b")
        let relaunchedA = DownloadTestFiles.manager(
            appModel: hA.manager.appModel,
            store: DownloadTestFiles.store(baseDirectory: dirA),
            registerForBackgroundEvents: false,
            preferencesDefaults: defaultsA.defaults
        )
        let relaunchedB = DownloadTestFiles.manager(
            appModel: hB.manager.appModel,
            store: DownloadTestFiles.store(baseDirectory: dirB),
            registerForBackgroundEvents: false,
            preferencesDefaults: defaultsB.defaults
        )
        #expect(relaunchedA.isQueuePaused)
        #expect(!relaunchedB.isQueuePaused)

        hA.manager.resumeQueue()
        #expect(!defaultsA.defaults.bool(forKey: "downloads.queuePaused"))
    }

    /// B67: a season row whose metadata refresh fails (an unreachable server) waits again as
    /// planned and is retried after backoff; it never becomes a failed row.
    @Test(arguments: [false, true])
    func aRefreshOutageDefersAPlannedRowInsteadOfFailingIt(behindPauseAll: Bool) async throws {
        let h = try await makeHarness("refresh-outage")
        // Cancel any startup coalesced refresh timer so a 500 ms background refresh cannot
        // pump admission during the frozen-clock deferral persistence await.
        h.manager.scheduledRefreshTaskForTesting?.cancel()
        await h.manager.scheduledRefreshTaskForTesting?.value
        h.manager.setQueuePausedForTesting(behindPauseAll)
        var now: TimeInterval = 0
        h.manager.admission.now = { now }
        let result = await h.manager.commitSeasonPlan(.init(newPlans: [try plan("episode-1")],
                                                            retryAttempts: []))
        try #require(result.succeeded)
        if behindPauseAll {
            try #require(h.manager.offlineLibrarySnapshot.queueToolbarAction == .resumeQueue)
            let attempt = try #require(h.store.record(for: "episode-1")?.attemptID)
            try #require(h.manager.retry(.init(ratingKey: "episode-1", attemptID: attempt)))
        }
        try #require(await waitUntil { h.gate.heldIDs == ["episode-1"] })
        let generation = try #require(h.manager.admission.supervised["episode-1"]?.generation)
        h.gate.releaseMetadata(id: "episode-1", failing: true)
        try #require(await h.completions.wait(for: [generation]))
        try #require(h.manager.admission.supervised.isEmpty)
        let deferred = try #require(h.store.record(for: "episode-1"))
        #expect(deferred.lifecycle == .planned)
        #expect(deferred.admissionIntent == .seasonPlanned)
        #expect(deferred.status == .queued)
        if behindPauseAll {
            // A3. The manual exemption survives the failed refresh and the next pump.
            let snapshot = h.manager.offlineLibrarySnapshot
            let row = try #require(snapshot.rows.first)
            #expect(row.isWaitingForAdmission)
            #expect(row.presentation.actions == [.pause, .delete])
            withKnownIssue("#610: the toolbar still treats the manually resumed row as held") {
                #expect(snapshot.queueToolbarAction == .pauseQueue)
            }
        }
        // Prove the backoff without racing a real timer against the deferred-row assertions.
        let backoff = try #require(h.manager.admission.requestStates["episode-1"])
        #expect(backoff.deferrals == 1)
        #expect(backoff.eligibleAt == now + 1)
        h.manager.pumpAdmission()
        #expect(h.gate.metadataIDs == ["episode-1"])
        #expect(h.manager.admission.supervised.isEmpty)
        now = backoff.eligibleAt
        h.manager.pumpAdmission()
        try #require(await waitUntil { h.gate.metadataIDs.count == 2 })
    }

    /// P4.3: a tap while the static lane is full waits as a durable planned row (the season seed
    /// shape) and starts when a lane frees.
    @Test func aTapOverCapacityWaitsThenStarts() async throws {
        let h = try await makeHarness("tap-waits")
        let result = await h.manager.commitSeasonPlan(.init(
            newPlans: [try plan("episode-1"), try plan("episode-2")], retryAttempts: []))
        #expect(result.succeeded)
        try #require(await waitUntil { h.gate.heldIDs.count == 2 })

        let item = try JSONDecoder().decode(MediaItem.self, from: SeasonMetadataGate.itemData("episode-3"))
        await h.manager.requestDownload(item, backend: .plex, choice: .existingVersion,
                                        mediaIndex: 0, partIndex: 0, audioStreamIndex: nil)
        let waiting = try #require(h.store.record(for: "episode-3"))
        #expect(waiting.lifecycle == .planned)
        #expect(waiting.admissionIntent == .seasonPlanned)
        #expect(waiting.metadata?.sourcePartID == nil || waiting.metadata?.sourcePartID == 11)
        #expect(DownloadTestFiles.store(baseDirectory: h.directory).record(for: "episode-3")?.lifecycle
            == .planned, "the waiting tap is durable")
        for _ in 0..<3 { h.manager.pumpAdmission() }
        #expect(h.manager.admission.supervised.count == 2)
        #expect(!h.gate.metadataIDs.contains("episode-3"))

        h.manager.delete(ratingKey: "episode-1")
        try #require(await waitUntil { h.gate.metadataIDs.contains("episode-3") })
    }

    /// B62: the Plex prep scanner never attaches a poller to a planned (waiting) row.
    @Test func thePrepScannerSkipsPlannedRows() async throws {
        let h = try await makeHarness("scanner")
        h.manager.admission.recoveryComplete = false // hold admission closed
        let result = await h.manager.commitSeasonPlan(.init(
            newPlans: [try plan("episode-1", choice: .optimize(targetName: "1080p"))],
            retryAttempts: []))
        #expect(result.succeeded)
        let row = try #require(h.store.record(for: "episode-1"))
        #expect(row.lifecycle == .planned)
        #expect(row.status == .queued)

        h.manager.resumePendingServerPrepDownloads()
        await h.manager.resumePendingEmbyConvertDownloadsAsync()

        #expect(!h.manager.activeJobs.contains("episode-1"))
        #expect(!h.manager.hasRegisteredServerPrepPoller(ratingKey: "episode-1"))
        #expect(h.gate.metadataIDs.isEmpty)
    }

    /// B64/B65: pausing a waiting row parks it at once and keeps its first-start intent; Resume
    /// returns it to planned and it starts through the first-start path.
    @Test func aRowPausedWhileWaitingResumesToPlanned() async throws {
        let h = try await makeHarness("pause-waiting")
        h.manager.admission.recoveryComplete = false
        let result = await h.manager.commitSeasonPlan(.init(newPlans: [try plan("episode-1")],
                                                            retryAttempts: []))
        #expect(result.succeeded)
        let planned = try #require(h.store.record(for: "episode-1"))
        let identity = try #require(planned.attemptID.map {
            OfflineDownloadRowActionIdentity(ratingKey: "episode-1", attemptID: $0)
        })
        #expect(h.manager.pause(identity))
        let paused = try #require(h.store.record(for: "episode-1"))
        #expect(paused.status == .paused)
        #expect(paused.admissionIntent == .seasonPlanned)

        h.manager.admission.recoveryComplete = true
        #expect(h.manager.retry(identity))
        #expect(h.store.record(for: "episode-1")?.lifecycle == .planned)
        try #require(await waitUntil { h.gate.metadataIDs == ["episode-1"] })
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        await events.wait(until: condition)
    }
}

/// Holds actual Plex metadata responses at URLSession's transport boundary, one per episode, so
/// concurrent admissions can be observed and released independently. Transfer requests
/// stay pending until a test supplies a local response or cancels the task.
private final class SeasonMetadataGate: @unchecked Sendable {
    private let lock = NSLock()
    private let events: TestEvents
    init(events: TestEvents) { self.events = events }
    private var held: [(id: String, request: TestHeldURLRequest)] = []
    private var metadata: [String] = []
    private var transfers: [TestHeldURLRequest] = []
    private var unexpected: [String] = []
    /// The first still-held metadata request, in arrival order.
    var heldID: String? { lock.withLock { held.first?.id } }
    var heldIDs: [String] { lock.withLock { held.map(\.id) } }
    var metadataIDs: [String] { lock.withLock { metadata } }
    var transferPaths: [String] { lock.withLock { transfers.compactMap { $0.url?.path } } }
    var firstTransferRange: String? { lock.withLock { transfers.first?.range } }
    var lastTransfer: TestHeldURLRequest? { lock.withLock { transfers.last } }
    var unexpectedPaths: [String] { lock.withLock { unexpected } }

    func receive(_ request: TestHeldURLRequest) {
        defer { events.signal() }
        let path = request.request.url!.path
        lock.withLock {
            if path.hasPrefix("/library/metadata/") {
                let id = request.request.url!.lastPathComponent
                metadata.append(id)
                held.append((id, request))
            } else if path.hasPrefix("/library/parts/") {
                transfers.append(request)
            } else {
                unexpected.append(path)
            }
        }
    }
    /// Select the oldest matching request unless a resumed refresh must win the race.
    func releaseMetadata(id: String? = nil, failing: Bool, latest: Bool = false, partID: Int = 11) {
        let request: TestHeldURLRequest? = lock.withLock {
            let index: Int?
            if let id {
                index = latest ? held.lastIndex { $0.id == id } : held.firstIndex { $0.id == id }
            } else {
                index = held.isEmpty ? nil : 0
            }
            guard let index else { return nil }
            return held.remove(at: index).request
        }
        guard let request, let url = request.url else { return }
        if failing {
            request.fail(URLError(.cannotParseResponse))
            return
        }
        let item = Self.itemData(url.lastPathComponent, partID: partID)
        let data = Data("{\"MediaContainer\":{\"Metadata\":[".utf8) + item + Data("]}}".utf8)
        request.finish(status: 200, body: data, headers: ["Content-Type": "application/json"])
    }
    static func itemData(_ id: String, partID: Int = 11) -> Data {
        let source = partID == 11 ? id : "replacement"
        return Data("""
        {"ratingKey":"\(id)","key":"/library/metadata/\(id)","title":"Episode fixture","type":"episode",
         "Media":[{"id":1,"container":"mp4","Part":[{"id":\(partID),"key":"/library/parts/\(source)/file.mp4","container":"mp4","size":100}]}]}
        """.utf8)
    }
}
#endif
