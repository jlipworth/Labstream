#if !os(tvOS)
import Foundation
import os
import PMSKit
import Testing
@testable import Labstream

/// Manager startup admission contract for the v5-only baseline:
/// - v5 libraries reach `.ready` with all rows intact and keep writing v5;
/// - pre-v5 indexes (including v4) trigger destructive reset to a fresh empty v5 envelope;
/// - future schemas (v6+) and corrupt JSON fail closed as `.blocked` without resetting disk state.
@MainActor
@Suite("Manager schema v5 admission", .downloadTestFiles, .serialized)
struct ManagerSchemaUpgradeTests {
    @Test("A v5 library reaches .ready with all rows intact and stays v5 on disk")
    func v5LibraryLoadsReadyAndPreservesRows() async throws {
        let directory = try makeDirectory("v5-ready")

        let seedStore = DownloadTestFiles.store(baseDirectory: directory)
        let complete = try seed("plex:complete", status: .complete, mode: .staticByteRange,
                                in: seedStore)
        let pausedStatic = try seed("plex:paused-static", status: .paused, mode: .staticByteRange,
                                    in: seedStore)
        let pausedLive = try seed("jellyfin:paused-live", status: .paused, mode: .liveForwardOnly,
                                  in: seedStore)
        let failed = try seed("plex:failed", status: .failed, mode: .staticByteRange,
                              in: seedStore)
        guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
            Issue.record("Expected the v5 seed to commit"); return
        }
        #expect(try schemaVersion(directory) == 5)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        #expect(store.startupIndexProbe == .current)
        #expect(store.startupIndexAdmission() == .current)
        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        for key in [complete, pausedStatic, pausedLive, failed] {
            #expect(store.record(for: key) != nil)
        }
        #expect(try schemaVersion(directory) == 5)
    }

    @Test("A v4 library fails admission as requiresDestructiveReset(4) and manager resets to empty v5")
    func v4LibraryResetsDestructivelyToEmptyV5() async throws {
        let directory = try makeDirectory("v4-reset")

        let seedStore = DownloadTestFiles.store(baseDirectory: directory)
        _ = try seed("plex:legacy-v4", status: .complete, mode: .staticByteRange, in: seedStore)
        guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
            Issue.record("Expected the seed to commit"); return
        }
        try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }

        let store = DownloadTestFiles.store(baseDirectory: directory)
        #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
        #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: 4))

        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        #expect(store.startupIndexProbe == .current)
        #expect(store.startupIndexAdmission() == .current)
        #expect(store.records.isEmpty)
        #expect(manager.records.isEmpty)
        #expect(try schemaVersion(directory) == 5)
        #expect(try rowCount(directory) == 0)
    }

    @Test("Pre-v4 schemas (v1 bare array, v1 envelope, v3, missing schemaVersion) reset destructively to empty v5 in manager",
          arguments: [
            ("v1-bare-array", "[]", 1 as Int?),
            ("v1-envelope", #"{"rows":[],"schemaVersion":1}"#, 1 as Int?),
            ("v3-envelope", #"{"rows":[],"schemaVersion":3}"#, 3 as Int?),
            ("missing-version", #"{"rows":[]}"#, nil as Int?),
          ])
    func legacySchemasResetDestructivelyInManager(
        label: String, payload: String, expectedVersion: Int?
    ) async throws {
        let directory = try makeDirectory(label)
        let indexURL = directory.appendingPathComponent("index.json")
        try Data(payload.utf8).write(to: indexURL, options: .atomic)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        #expect(store.startupIndexProbe == .unsupported(schemaVersion: expectedVersion))
        #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: expectedVersion))

        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        #expect(store.startupIndexProbe == .current)
        #expect(store.startupIndexAdmission() == .current)
        #expect(store.records.isEmpty)
        #expect(manager.records.isEmpty)
        #expect(try schemaVersion(directory) == 5)
        #expect(try rowCount(directory) == 0)
    }

    @Test("Interrupted v4 index with embedded deletionPendingCleanupIntents preserves intent into journal before resetting to empty v5")
    func v4ResetPreservesEmbeddedCleanupIntentInManager() async throws {
        let directory = try makeDirectory("v4-embedded-intent-ok")
        let seedStore = DownloadTestFiles.store(baseDirectory: directory)
        let key = try seed("emby:v4-pending-delete", status: .downloading,
                           mode: .liveForwardOnly, in: seedStore)
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://emby.example.internal")!,
            serverID: "emby-server-1",
            userID: "emby-user-1"))
        let intent = try #require(DurableDownloadCleanupIntent(
            id: UUID(), attemptKey: key, backend: .emby, server: server,
            operation: .activeEncoding(playSessionID: "v4-interrupted-play-session"),
            provenance: .rowDeletion))
        #expect(seedStore.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied)
        guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
            Issue.record("Expected v4 seed commit"); return
        }
        try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }

        let journalURL = seedStore.durableCleanupAuthorityDirectory
            .appendingPathComponent("download-cleanup-intents.json")
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let journal = DownloadCleanupIntentJournal(directory: store.durableCleanupAuthorityDirectory)
        let (manager, session) = makeManager(store: store, cleanupIntentJournal: journal)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        #expect(store.startupIndexProbe == .current)
        #expect(store.records.isEmpty)
        #expect(try schemaVersion(directory) == 5)
        #expect(try rowCount(directory) == 0)
        guard case .loaded(let savedIntents) = journal.load() else {
            Issue.record("Expected durable journal to load preserved intent")
            return
        }
        #expect(savedIntents == [intent])
        #expect(savedIntents.first?.id == intent.id)
        #expect(savedIntents.first?.attemptKey == intent.attemptKey)
        #expect(savedIntents.first?.operation == intent.operation)
    }

    @Test("Interrupted v4 reset fails closed without wiping index.json when journal preservation fails")
    func v4ResetFailsClosedWhenJournalPreservationFailsInManager() async throws {
        let directory = try makeDirectory("v4-embedded-intent-fail")
        let seedStore = DownloadTestFiles.store(baseDirectory: directory)
        let key = try seed("emby:v4-pending-fail", status: .downloading,
                           mode: .liveForwardOnly, in: seedStore)
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://emby.example.internal")!,
            serverID: "emby-server-1",
            userID: "emby-user-1"))
        let intent = try #require(DurableDownloadCleanupIntent(
            id: UUID(), attemptKey: key, backend: .emby, server: server,
            operation: .activeEncoding(playSessionID: "v4-failing-journal-session")))
        #expect(seedStore.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied)
        guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
            Issue.record("Expected v4 seed commit"); return
        }
        try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }
        let indexURL = directory.appendingPathComponent("index.json")
        let originalBytes = try Data(contentsOf: indexURL)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let failingJournal = DownloadCleanupIntentJournal(
            directory: store.durableCleanupAuthorityDirectory,
            persistence: .init(
                read: DownloadCleanupIntentJournal.Persistence.live.read,
                encode: DownloadCleanupIntentJournal.Persistence.live.encode,
                commit: { _, _ in throw CocoaError(.fileWriteUnknown) }
            )
        )
        let (manager, session) = makeManager(store: store, cleanupIntentJournal: failingJournal)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil {
            if case .blocked = manager.startupRecoveryState { return true }
            return false
        })

        #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
        #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: 4))
        #expect(try Data(contentsOf: indexURL) == originalBytes)
    }

    @Test("Interrupted v4 reset fails closed without wiping index.json when embedded intents cannot be decoded")
    func v4ResetFailsClosedWhenEmbeddedIntentsCorruptInManager() async throws {
        let directory = try makeDirectory("v4-embedded-intent-corrupt")
        let indexURL = directory.appendingPathComponent("index.json")
        let originalBytes = Data(
            #"{"rows":[{"deletionPending":true,"deletionPendingCleanupIntents":[{"id":"not-a-uuid"}]}],"schemaVersion":4}"#.utf8
        )
        try originalBytes.write(to: indexURL, options: .atomic)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil {
            if case .blocked = manager.startupRecoveryState { return true }
            return false
        })

        #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
        #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: 4))
        #expect(try Data(contentsOf: indexURL) == originalBytes)
    }

    @Test("Queueing downloads against blocked v6, corrupt, or unreset v4 indexes performs zero writes and preserves index.json byte-for-byte",
          arguments: [
            ("v6-future", #"{"rows":[],"schemaVersion":6}"#),
            ("corrupt-json", "{not valid json"),
            ("v4-blocked", #"{"rows":[{"deletionPending":true,"deletionPendingCleanupIntents":[{"id":"bad"}]}],"schemaVersion":4}"#),
          ])
    func queueingDownloadsAgainstBlockedIndexPreservesIndexByteForByte(
        label: String, payload: String
    ) async throws {
        let directory = try makeDirectory("queue-blocked-\(label)")
        let indexURL = directory.appendingPathComponent("index.json")
        let originalBytes = Data(payload.utf8)
        try originalBytes.write(to: indexURL, options: .atomic)

        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let store = DownloadTestFiles.store(
            baseDirectory: directory,
            indexPersistence: .init(atomicWrite: { data, url in
                writeCount.withLock { $0 += 1 }
                try DownloadIndexFileCommitter().commit(data, to: url)
            })
        )
        let (manager, session) = makeManager(store: store, authenticatePlex: true)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil {
            if case .blocked = manager.startupRecoveryState { return true }
            return false
        })

        let item = MediaItem(
            ratingKey: "blocked-queue-item",
            title: "Blocked Queue Item",
            type: "movie",
            media: [Media(id: 1, container: "mp4", part: [
                Part(id: 10, key: "/library/parts/10/file.mp4", size: 1_000, container: "mp4")
            ])]
        )
        await manager.requestDownload(
            item, backend: .plex, choice: .original,
            mediaIndex: 0, partIndex: 0, audioStreamIndex: nil)
        let plan = SeasonEpisodeDownloadPlan(
            item: item, backend: .plex, choice: .original,
            mediaIndex: 0, partIndex: 0, audioStreamIndex: nil,
            mediaSourceIDOverride: nil, estimatedBytes: 1_000, shouldStart: true)
        let seasonResult = await manager.commitSeasonPlan(
            SeasonPlanDraft(newPlans: [plan], retryAttempts: []))
        #expect(!seasonResult.succeeded)
        _ = await store.flushPersistence(timeout: 5)

        #expect(writeCount.withLock { $0 } == 0)
        #expect(store.records.isEmpty)
        #expect(manager.records.isEmpty)
        #expect(try Data(contentsOf: indexURL) == originalBytes)
    }

    @Test("A future v6 schema fails closed in the manager as blocked without modifying disk")
    func futureSchemaBlocksManagerWithoutReset() async throws {
        let directory = try makeDirectory("v6-blocked")
        let indexURL = directory.appendingPathComponent("index.json")
        let bytes = Data(#"{"rows":[],"schemaVersion":6}"#.utf8)
        try bytes.write(to: indexURL, options: .atomic)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        #expect(store.startupIndexProbe == .unreadable)
        #expect(store.startupIndexAdmission() == .unreadableIndex)

        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil {
            if case .blocked = manager.startupRecoveryState { return true }
            return false
        })
        #expect(manager.startupRecoveryState != .ready)
        #expect(store.startupIndexAdmission() == .unreadableIndex)
        #expect(try Data(contentsOf: indexURL) == bytes)
    }

    @Test("Corrupt JSON fails closed in the manager as blocked without modifying disk")
    func corruptJSONBlocksManagerWithoutReset() async throws {
        let directory = try makeDirectory("corrupt-blocked")
        let indexURL = directory.appendingPathComponent("index.json")
        let bytes = Data("{not valid json".utf8)
        try bytes.write(to: indexURL, options: .atomic)

        let store = DownloadTestFiles.store(baseDirectory: directory)
        #expect(store.startupIndexProbe == .unreadable)
        #expect(store.startupIndexAdmission() == .unreadableIndex)

        let (manager, session) = makeManager(store: store)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil {
            if case .blocked = manager.startupRecoveryState { return true }
            return false
        })
        #expect(manager.startupRecoveryState != .ready)
        #expect(store.startupIndexAdmission() == .unreadableIndex)
        #expect(try Data(contentsOf: indexURL) == bytes)
    }

    // MARK: - Fixtures

    private func seed(_ ratingKey: String, status: DownloadStatus, mode: DownloadResumeMode,
                      in store: DownloadStore) throws -> DownloadAttemptKey {
        let id = DownloadAttemptID(uuid: UUID())
        let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: id)
        let url = store.destinationURL(ratingKey: ratingKey, ext: "mp4")
        let terminal = status == .complete || status == .unverified
        if terminal { try Data([1]).write(to: url) }
        var metadata = OfflineMetadata(ratingKey: ratingKey, title: "Item", type: "movie")
        metadata.resumeMode = mode
        let record = DownloadRecord(
            ratingKey: ratingKey, attemptID: id, title: "Item", localURL: url,
            bytes: terminal ? 1 : 0, progress: terminal ? 1 : 0, status: status,
            metadata: metadata)
        #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
        return key
    }

    private func schemaVersion(_ directory: URL) throws -> Int? {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["schemaVersion"]
            as? Int
    }

    private func rowCount(_ directory: URL) throws -> Int? {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        return ((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["rows"]
            as? [Any])?.count
    }

    private func rewriteEnvelope(_ directory: URL, _ edit: (inout [String: Any]) -> Void) throws {
        let url = directory.appendingPathComponent("index.json")
        var object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&object)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private func makeManager(
        store: DownloadStore,
        cleanupIntentJournal: DownloadCleanupIntentJournal? = nil,
        authenticatePlex: Bool = false
    ) -> (DownloadManager, BackgroundDownloadSession) {
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        let appModel = AppModel(identity: PlatformClientIdentity.make(
            clientIdentifier: "schema-v5-\(UUID().uuidString)"), activeBackend: authenticatePlex ? .plex : .jellyfin)
        if authenticatePlex {
            appModel.serverBaseURL = URL(string: "https://plex.example.internal")
            appModel.serverToken = "test-plex-token"
        } else {
            appModel.serverBaseURL = nil
            appModel.serverToken = nil
        }
        appModel.jellyfinServerBaseURL = nil
        appModel.jellyfinAccessToken = nil
        appModel.jellyfinUserID = nil
        appModel.embyServerBaseURL = nil
        appModel.embyAccessToken = nil
        appModel.embyUserID = nil
        let manager = DownloadTestFiles.manager(
            appModel: appModel, store: store, session: session,
            cleanupIntentJournal: cleanupIntentJournal ?? DownloadCleanupIntentJournal(
                directory: store.durableCleanupAuthorityDirectory),
            registerForBackgroundEvents: false)
        return (manager, session)
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async -> Bool {
        await eventually(timeout: .seconds(10), interval: .milliseconds(20), predicate)
    }

    private func makeDirectory(_ label: String) throws -> URL {
        try DownloadTestFiles.makeDirectory("schema-v5-\(label)", downloadsSubdirectory: true)
    }
}
#endif
