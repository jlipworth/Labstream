#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
import XCTest
@testable import Labstream

/// Owns only a newly-created per-test subtree. DownloadStore's durable authority is a
/// sibling of its base, so bases must be children of this root, never the root itself.
final class DownloadTestFiles: Sendable {
    @TaskLocal static var current: DownloadTestFiles?
    private static let scopes = Mutex<[String: DownloadTestFiles]>([:])
    let root: URL
    private let cleanups = Mutex<[@Sendable () async -> Void]>([])

    static var temporaryDirectory: URL {
        guard let current else {
            preconditionFailure("Download fixtures require @Suite(.downloadTestFiles)")
        }
        return current.root
    }

    /// Creates a unique child directory inside the active `DownloadTestFiles` scope.
    /// Pass `downloadsSubdirectory: true` when the caller expects a `Downloads/` leaf under a
    /// dedicated parent (e.g. so `DownloadStore`'s durable sibling authority stays isolated).
    static func makeDirectory(_ label: String = "fixture",
                              downloadsSubdirectory: Bool = false) throws -> URL {
        var directory = temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        if downloadsSubdirectory {
            directory = directory.appendingPathComponent("Downloads", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func withTemporaryDirectory<Result>(
        _ label: String = "fixture",
        downloadsSubdirectory: Bool = false,
        _ body: (URL) throws -> Result
    ) throws -> Result {
        try body(try makeDirectory(label, downloadsSubdirectory: downloadsSubdirectory))
    }

    static func withTemporaryDirectory<Result>(
        _ label: String = "fixture",
        downloadsSubdirectory: Bool = false,
        _ body: (URL) async throws -> Result
    ) async throws -> Result {
        try await body(try makeDirectory(label, downloadsSubdirectory: downloadsSubdirectory))
    }

    /// `native-test-matrix.py` names a folder for each Mac hosted run, checks that it ends up
    /// empty and removes it. The marker tells it the tests really used that folder.
    private static let defaultParent: URL = {
        guard let path = ProcessInfo.processInfo.environment["LABSTREAM_DOWNLOAD_TEST_ROOT"],
              !path.isEmpty else { return FileManager.default.temporaryDirectory }
        let parent = URL(fileURLWithPath: path, isDirectory: true)
        try? Data().write(to: parent.appendingPathComponent(".used"))
        return parent
    }()

    init(parent: URL = DownloadTestFiles.defaultParent) throws {
        root = parent.appendingPathComponent("download-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        Self.scopes.withLock { $0[root.standardizedFileURL.path] = self }
    }

    static func onCleanup(_ cleanup: @escaping @Sendable () async -> Void) {
        guard let current else { preconditionFailure("Missing download test file scope") }
        current.onCleanup(cleanup)
    }

    func onCleanup(_ cleanup: @escaping @Sendable () async -> Void) {
        cleanups.withLock { $0.append(cleanup) }
    }

    func cleanup() async throws {
        defer { Self.scopes.withLock { $0.removeValue(forKey: root.standardizedFileURL.path) } }
        let actions = cleanups.withLock { actions in
            let result = actions.reversed()
            actions.removeAll()
            return Array(result)
        }
        for action in actions { await action() }
        // A task or session callback can still write after the actions above: the index, the
        // cleanup journal, side assets, range bodies. Removing the root in place then fails when
        // a folder gains a file while it is being emptied. Foundation reports that ENOTEMPTY as
        // "Operation not permitted". Every writer uses absolute paths, so renaming the root first
        // leaves a late write nowhere to land, whichever writer it comes from (#518).
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let removed = root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + "-removed", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: removed)
        do {
            try FileManager.default.removeItem(at: removed)
        } catch {
            throw CleanupFailure(
                leftovers: FileManager.default.subpaths(atPath: removed.path) ?? [], underlying: error)
        }
    }

    struct CleanupFailure: Error, CustomStringConvertible {
        let leftovers: [String]
        let underlying: any Error
        var description: String {
            "Download test root could not be removed. Left behind: \(leftovers). \(underlying)"
        }
    }

    /// All fixture stores join their writers before the enclosing root is removed.
    /// Path lookup also covers detached startup probes, which do not inherit TaskLocal values.
    static func store(
        baseDirectory: URL,
        fileManager: FileManager = .default,
        indexPersistence: DownloadStore.IndexPersistence = .live,
        artifactFilesystem: DownloadArtifactFilesystem = .live,
        checkpointFilesystem: DownloadStaticCheckpointFilesystem = .live,
        promotionFilesystem: DownloadPromotionFilesystem = .live,
        storeFilesystem: DownloadStoreFilesystem = .live,
        availableStorageBytes: @escaping @Sendable (URL) -> Int64? = {
            DownloadVolumeFreeSpace.measure(directory: $0)?.bytes
        },
        deletionReserve: DownloadDeletionReserve.Configuration = .none,
        startupOnWorker: Bool = false,
        startupRepairWillBegin: @escaping @Sendable () -> Void = {}
    ) -> DownloadStore {
        let path = baseDirectory.standardizedFileURL.path
        guard let owner = scopes.withLock({ scopes in
            scopes.filter { path.hasPrefix($0.key + "/") }
                .max { $0.key.count < $1.key.count }?.value
        }) else { preconditionFailure("Store base must be inside an owned test root") }
        let store = DownloadStore(baseDirectory: baseDirectory, fileManager: fileManager,
            indexPersistence: indexPersistence,
            artifactFilesystem: artifactFilesystem, checkpointFilesystem: checkpointFilesystem,
            promotionFilesystem: promotionFilesystem, storeFilesystem: storeFilesystem,
            availableStorageBytes: availableStorageBytes, deletionReserve: deletionReserve,
            startupOnWorker: startupOnWorker,
            startupRepairWillBegin: startupRepairWillBegin)
        owner.onCleanup {
            if let startup = store.initialStartupSubmission {
                _ = await store.resolve(startup, deadline: .after(10))
            }
            await store.drainArtifactWorkerForP6Testing()
            _ = await store.flushPersistence(timeout: 5)
            store.deletionReserve.waitForRefillForTesting()
        }
        return store
    }

    @MainActor
    static func manager(
        appModel: AppModel,
        store: DownloadStore? = nil,
        storeConstruction: () -> DownloadStore = {
            preconditionFailure("Test managers must construct an owned store")
        },
        session: BackgroundDownloadSession? = nil,
        sessionConstruction: (DownloadStore) -> BackgroundDownloadSession = { BackgroundDownloadSession(store: $0) },
        cleanupIntentJournal: DownloadCleanupIntentJournal? = nil,
        sideAssetFetchCoordinator: SideAssetFetchCoordinator? = nil,
        backgroundCompletionRegistry: BackgroundDownloadCompletionRegistry = BackgroundDownloadCompletionRegistry(),
        registerForBackgroundEvents: Bool = true,
        preferencesDefaults: UserDefaults? = nil,
        startupIndexDeadline: @escaping @Sendable () -> DownloadStoreDeadline = { .after(30) },
        downloadClock: @escaping () -> DownloadClockReading = { .current() }
    ) -> DownloadManager {
        let ownedDefaults = preferencesDefaults == nil ? TestUserDefaults() : nil
        let resolvedDefaults = preferencesDefaults ?? ownedDefaults!.defaults
        let manager = DownloadManager(appModel: appModel, store: store,
            storeConstruction: storeConstruction, session: session, sessionConstruction: sessionConstruction,
            cleanupIntentJournal: cleanupIntentJournal, sideAssetFetchCoordinator: sideAssetFetchCoordinator,
            backgroundCompletionRegistry: backgroundCompletionRegistry,
            registerForBackgroundEvents: registerForBackgroundEvents, preferencesDefaults: resolvedDefaults,
            startupIndexDeadline: startupIndexDeadline, downloadClock: downloadClock)
        let path = manager.store.directory.standardizedFileURL.path
        guard let owner = scopes.withLock({ scopes in
            scopes.filter { path.hasPrefix($0.key + "/") }
                .max { $0.key.count < $1.key.count }?.value
        }) else { preconditionFailure("Test managers must use an owned store") }
        // Do not extend manager lifetime: startup tests explicitly prove its release.
        // Any surviving manager (or still-running detached runner/session task) is drained
        // before the strongly-owned stores are flushed and the temporary root is removed.
        let weakCleanupRunner = manager.cleanupRunner
        let weakSession = manager.session
        owner.onCleanup { [weak manager, weak weakCleanupRunner, weak weakSession] in
            defer { _ = ownedDefaults }
            if let manager {
                await stopManager(manager)
            } else {
                await weakSession?.drainInjectedSessionForTesting()
                await weakCleanupRunner?.waitUntilIdle()
                await weakSession?.drainRangeIOForTesting()
            }
        }
        return manager
    }

    @MainActor
    private static func stopManager(_ manager: DownloadManager) async {
        manager.setQueuePausedForTesting(true)
        let pump = manager.admissionPumpTask
        let wake = manager.admissionWakeTask
        let scheduledRefresh = manager.scheduledRefreshTaskForTesting
        pump?.cancel()
        wake?.cancel()
        scheduledRefresh?.cancel()
        manager.session.onChange = nil
        manager.session.onError = nil
        manager.session.onRangeRequestNeeded = nil
        manager.session.onFinalizerRequest = nil
        await manager.session.drainInjectedSessionForTesting()
        await pump?.value
        await wake?.value
        await manager.launchSweepJournaling?.value
        await manager.offlineAvailabilityCache.worker?.value
        await manager.cleanupRunner?.waitUntilIdle()
        await manager.session.drainRangeIOForTesting()
        await scheduledRefresh?.value
        await manager.drainManagerOperationsForTesting()
        // Saving the admission order creates missing parent folders, so a late request could bring
        // the root back after it is removed. Point the file where no folder can exist.
        manager.admission.attachOrderPersistence(directory: URL(fileURLWithPath: "/dev/null/closed"))
    }

    static func withScope(_ body: @Sendable () async throws -> Void) async throws {
        let files = try DownloadTestFiles()
        do {
            try await $current.withValue(files, operation: body)
        } catch {
            try await files.cleanup()
            throw error
        }
        try await files.cleanup()
    }
}

struct DownloadTestFilesTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        // Suite invocation and parameter expansion do not own fixture files.
        guard !test.isSuite, testCase != nil else { return try await function() }
        try await DownloadTestFiles.withScope(function)
    }
}

extension Trait where Self == DownloadTestFilesTrait {
    static var downloadTestFiles: Self { Self() }
}

/// XCTest runs setup and the test in separate task contexts, so its fixtures use
/// an instance owner and an awaited teardown block instead of the task-local trait.
class DownloadFileTestCase: XCTestCase {
    private(set) var downloadTestFiles: DownloadTestFiles!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let files = try DownloadTestFiles()
        downloadTestFiles = files
        addTeardownBlock { try await files.cleanup() }
    }
}
#endif
