#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

@Suite(.downloadTestFiles)
struct DownloadTestFilesTests {
    private enum Exit: Error { case expected }

    @Test(arguments: ["p5", "p6", "download-store-persistence", "attempt-checkpoint",
                      "download-stage", "artifact-lifecycle", "prep-runner", "handoff-storage"])
    func removesBaseAndAuthorityOnEveryExit(prefix: String) async throws {
        let outer = DownloadTestFiles.temporaryDirectory
        let unrelated = outer.appendingPathComponent("unrelated")
        try Data([9]).write(to: unrelated)
        // Repeat within one owned parent, so even hidden leftovers are observable without
        // enumerating or deleting the host's shared temporary directory.
        for exit in 0..<3 {
            let paths = Mutex<[URL]>([])
            let owner = try DownloadTestFiles(parent: outer)
            do {
                try await DownloadTestFiles.$current.withValue(owner) {
                    let base = DownloadTestFiles.temporaryDirectory.appendingPathComponent(
                        "\(prefix)-fixture", isDirectory: true)
                    let store = DownloadTestFiles.store(baseDirectory: base)
                    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                    let authority = store.durableCleanupAuthorityDirectory
                    try FileManager.default.createDirectory(at: authority, withIntermediateDirectories: true)
                    try Data([1]).write(to: base.appendingPathComponent("stage"))
                    try Data([2]).write(to: authority.appendingPathComponent("journal"))
                    paths.withLock { $0 = [base, authority] }
                    if exit == 1 { throw Exit.expected }
                    if exit == 2 { return } // early return still belongs to the scope
                }
            } catch Exit.expected { }
            try await owner.cleanup()
            try await owner.cleanup() // idempotent, including absent bases
            #expect(!FileManager.default.fileExists(atPath: owner.root.path))
            for path in paths.withLock({ $0 }) {
                #expect(!FileManager.default.fileExists(atPath: path.path))
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outer.path) == ["unrelated"])
    }

    @Test func startupBoundsInventoryAndFiltersSiblingReclamation() async throws {
        let parent = DownloadTestFiles.temporaryDirectory
        let base = parent.appendingPathComponent("store", isDirectory: true)
        let retired = parent.appendingPathComponent(".store-retired-fixture")
        let unrelated = parent.appendingPathComponent(".another-store-retired-fixture")
        for url in [retired, unrelated] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let files = StartupEnumerationRecorder()
        let store = DownloadTestFiles.store(baseDirectory: base, fileManager: files)
        await store.drainArtifactWorkerForP6Testing()
        _ = store.unreferencedAttemptStagingURLs()
        let allowed = Set([base.standardizedFileURL.path,
                           store.durableCleanupAuthorityDirectory.standardizedFileURL.path])
        #expect(await files.retiredRemoved.wait(seconds: 10) == true)
        let enumerated = files.directories.withLock { $0 }
        // Every admissible startup schedules crash-recovery reclamation of retired
        // roots. That one parent listing is intentional and now test-owned too.
        #expect(enumerated.contains(parent.standardizedFileURL.path))
        #expect(enumerated.allSatisfy { path in
            path == parent.standardizedFileURL.path
                || allowed.contains { path == $0 || path.hasPrefix($0 + "/") }
        })
        #expect(!FileManager.default.fileExists(atPath: retired.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func pendingIndexCommitFinishesBeforeRootRemovalOnThrow() async throws {
        let hold = P6Hold()
        let committed = Mutex(false)
        let paths = Mutex<[URL]>([])
        do {
            try await DownloadTestFiles.withScope {
                let fixture = try P6Fixture()
                let store = fixture.store(index: .init { data, url in
                    hold.hit()
                    try DownloadIndexFileCommitter().commit(data, to: url)
                    committed.withLock { $0 = true }
                })
                let key = try fixture.seed(store)
                paths.withLock { $0 = [fixture.directory, store.durableCleanupAuthorityDirectory] }
                committed.withLock { $0 = false }
                hold.arm()
                // The body deliberately exits without resolving this accepted index write.
                store.submitMetadata(for: key) { $0.localPlaybackPositionMs = 123 }
                DownloadTestFiles.onCleanup { hold.release.signal() }
                try #require(await hold.acknowledgement.wait(seconds: 5) == true)
                throw Exit.expected
            }
        } catch Exit.expected { }
        #expect(committed.withLock { $0 })
        for path in paths.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: path.path))
        }
    }

    /// #518: no list of drains covers every writer, so removal must not depend on one. This
    /// writer never stops. It stands in for any late index, journal, side-asset or range write.
    @Test func writerThatNeverStopsCannotBlockRemoval() async throws {
        let owner = try DownloadTestFiles(parent: DownloadTestFiles.temporaryDirectory)
        let folder = owner.root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stop = Mutex(false)
        defer { stop.withLock { $0 = true } }
        let started = P6Acknowledgement<Bool>()
        let stopped = P6Acknowledgement<Bool>()
        Thread.detachNewThread {
            var count = 0
            while !stop.withLock({ $0 }) {
                count += 1
                try? Data([1]).write(to: folder.appendingPathComponent("late-\(count)"))
                if count == 100 { started.signal(true) }
            }
            stopped.signal(true)
        }
        try #require(await started.wait(seconds: 10) == true)
        do { try await owner.cleanup() } catch { Issue.record(error) }
        // Still writing here, so this also proves that no late write brings the root back.
        #expect(!FileManager.default.fileExists(atPath: owner.root.path))
        stop.withLock { $0 = true }
        try #require(await stopped.wait(seconds: 10) == true)
        #expect(try FileManager.default.contentsOfDirectory(
            atPath: DownloadTestFiles.temporaryDirectory.path).isEmpty)
    }

    /// #518: a deleted row, and a cancelled server-preparation task, write the cleanup journal
    /// without anything waiting for it. This shows that cleanup does not wait either, and that
    /// neither that write nor a late admission request brings the removed root back. The test
    /// above covers removal while a write is landing.
    @MainActor
    @Test func lateJournalAndAdmissionWritesDoNotBringRootBack() async throws {
        let entered = P6Acknowledgement<Bool>()
        let committed = P6Acknowledgement<Bool>()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let live = DownloadCleanupIntentJournal.Persistence.live
        let persistence = DownloadCleanupIntentJournal.Persistence(
            read: live.read, encode: live.encode, commit: { data, url in
                entered.signal(true)
                _ = release.wait(timeout: .now() + 60)
                do { try live.commit(data, url); committed.signal(true) }
                catch { committed.signal(false); throw error }
            }, syncDirectory: live.syncDirectory)
        let files = try DownloadTestFiles(parent: DownloadTestFiles.temporaryDirectory)
        let manager = try await DownloadTestFiles.$current.withValue(files) {
            let store = try P6Fixture().store()
            let manager = DownloadTestFiles.manager(
                appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "late-journal")),
                store: store, session: BackgroundDownloadSession(store: store, protocolClasses: []),
                cleanupIntentJournal: DownloadCleanupIntentJournal(
                    directory: store.durableCleanupAuthorityDirectory, persistence: persistence),
                registerForBackgroundEvents: false)
            try #require(await manager.awaitStartupRecoveryForTesting())
            await manager.cleanupRunner?.waitUntilIdle()
            let id = DownloadAttemptID.generated()
            let key = DownloadAttemptKey(ratingKey: "optimize", attemptID: id)
            let record = DownloadRecord(
                ratingKey: key.ratingKey, attemptID: id, title: "Fixture",
                localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"), status: .paused,
                metadata: OfflineMetadata(
                    ratingKey: key.ratingKey, title: "Fixture", type: "movie",
                    optimizeTargetName: "1080p", optimizeQueueTitle: "Fixture [Labstream test]",
                    backendKind: .plex, backendBaseURLString: "https://plex.example.internal",
                    downloadLane: .optimize, resumeMode: .serverPrepThenStatic))
            try #require(await store.createAttemptOwnedRecordAsync(record, attemptID: id) == .committed(key))
            manager.delete(ratingKey: key.ratingKey)
            try #require(await entered.wait(seconds: 10) == true)
            return manager
        }
        try await files.cleanup()
        // Cleanup finished although the journal write is still held: no drain waits for it.
        #expect(await committed.wait(seconds: 0) == nil)
        #expect(!FileManager.default.fileExists(atPath: files.root.path))
        release.signal()
        #expect(await committed.wait(seconds: 10) == false)
        #expect(!FileManager.default.fileExists(atPath: files.root.path))
        // Saving the admission order creates missing folders, unlike the other late writes here.
        manager.admission.noteRequest("late", origin: .user)
        #expect(!FileManager.default.fileExists(atPath: files.root.path))
    }

    /// #518: a session pause lists its tasks, resolves a checkpoint, then writes the paused row
    /// from that callback. Cleanup must finish the callback before it drains the store, or the
    /// write lands while the root is being removed. This holds the checkpoint half; the task list
    /// has already returned by then.
    @MainActor
    @Test func pendingPauseCallbackWritesBeforeStoreDrain() async throws {
        let hold = P6Hold()
        let statusAfterSessionDrain = Mutex<DownloadStatus?>(nil)
        try await DownloadTestFiles.withScope {
            try await P6Fixture().pauseWithHeldCheckpoint(
                hold: hold, statusAfterSessionDrain: { status in
                    statusAfterSessionDrain.withLock { $0 = status }
                })
        }
        #expect(statusAfterSessionDrain.withLock { $0 } == .paused)
    }

    @Test(arguments: [0, 1, 2])
    func scopeAwaitsCleanupAndDoesNotDependOnFixtureDeinit(exit: Int) async throws {
        let retained = Mutex<P6Fixture?>(nil)
        let paths = Mutex<[URL]>([])
        let finished = Mutex(false)
        do {
            try await DownloadTestFiles.withScope {
                let fixture = try P6Fixture()
                retained.withLock { $0 = fixture }
                let store = fixture.store()
                let authority = store.durableCleanupAuthorityDirectory
                try FileManager.default.createDirectory(at: authority, withIntermediateDirectories: true)
                paths.withLock { $0 = [fixture.directory, authority] }
                DownloadTestFiles.onCleanup {
                    await Task.yield()
                    #expect(FileManager.default.fileExists(atPath: fixture.directory.path))
                    finished.withLock { $0 = true }
                }
                if exit == 1 { throw Exit.expected }
                if exit == 2 { return }
            }
        } catch Exit.expected { }
        #expect(finished.withLock { $0 })
        #expect(retained.withLock { $0 != nil })
        for path in paths.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: path.path))
        }
    }
}

private extension P6Fixture {
    /// Leaves the pause callback waiting on a held index write. Cleanup actions run newest first:
    /// release the write shortly after cleanup starts, drain the manager, probe, drain the store.
    @MainActor
    func pauseWithHeldCheckpoint(
        hold: P6Hold, statusAfterSessionDrain: @escaping @Sendable (DownloadStatus?) -> Void
    ) async throws {
        let store = self.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        DownloadTestFiles.onCleanup { statusAfterSessionDrain(store.records.first?.status) }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "pause-cleanup")),
            store: store, session: session, registerForBackgroundEvents: false)
        DownloadTestFiles.onCleanup {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { hold.release.signal() }
        }
        try #require(await manager.awaitStartupRecoveryForTesting())
        // Seed after startup recovery, which pauses a row that has no live task.
        let key = try seed(store)
        hold.arm()
        session.pause(ratingKey: key.ratingKey)
        try #require(await hold.acknowledgement.wait(seconds: 10) == true)
        try #require(store.record(for: key)?.status == .downloading)
    }
}

private final class StartupEnumerationRecorder: FileManager, @unchecked Sendable {
    let directories = Mutex<Set<String>>([])
    let retiredRemoved = P6Acknowledgement<Bool>()
    override func removeItem(at url: URL) throws {
        try super.removeItem(at: url)
        if url.lastPathComponent == ".store-retired-fixture" { retiredRemoved.signal(true) }
    }
    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        directories.withLock { $0.insert(URL(fileURLWithPath: path).standardizedFileURL.path) }
        return try super.contentsOfDirectory(atPath: path)
    }
    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                      options mask: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
        directories.withLock { $0.insert(url.standardizedFileURL.path) }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}
#endif
