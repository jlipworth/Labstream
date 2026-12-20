#if !os(tvOS)
import Foundation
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

    private func makeManager(store: DownloadStore) -> (DownloadManager, BackgroundDownloadSession) {
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        let appModel = AppModel(identity: PlatformClientIdentity.make(
            clientIdentifier: "schema-v5-\(UUID().uuidString)"), activeBackend: .jellyfin)
        appModel.serverBaseURL = nil
        appModel.serverToken = nil
        appModel.jellyfinServerBaseURL = nil
        appModel.jellyfinAccessToken = nil
        appModel.jellyfinUserID = nil
        appModel.embyServerBaseURL = nil
        appModel.embyAccessToken = nil
        appModel.embyUserID = nil
        let manager = DownloadTestFiles.manager(
            appModel: appModel, store: store, session: session,
            cleanupIntentJournal: DownloadCleanupIntentJournal(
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
