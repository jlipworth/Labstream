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

    init(parent: URL = FileManager.default.temporaryDirectory) throws {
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
        // One attempt on purpose. The actions above close every store's index, so a failure here
        // means some other writer is still running. Stop that writer instead of retrying (#518).
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            throw CleanupFailure(
                leftovers: FileManager.default.subpaths(atPath: root.path) ?? [], underlying: error)
        }
    }

    struct CleanupFailure: Error, CustomStringConvertible {
        let leftovers: [String]
        let underlying: any Error
        var description: String {
            "Download test root was still in use after cleanup. Left behind: \(leftovers). \(underlying)"
        }
    }

    /// Session callbacks and manager tasks can submit an index write after a test ends, and no
    /// list of drains covers them all. Closing the gate joins the writes already running and
    /// refuses later ones, so none can land while the root is being removed (#518).
    private final class IndexWriteGate: Sendable {
        struct Closed: Error {}
        private let closed = Mutex(false)
        private let running = DispatchGroup()

        func write(_ body: () throws -> Void) throws {
            try closed.withLock { closed in
                if closed { throw Closed() }
                running.enter()
            }
            defer { running.leave() }
            try body()
        }

        func close() async {
            closed.withLock { $0 = true }
            let running = running
            await withCheckedContinuation { continuation in
                // Bounded so a test that never releases its own held write cannot hang the suite.
                Thread.detachNewThread {
                    _ = running.wait(timeout: .now() + 10)
                    continuation.resume()
                }
            }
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
        startupOnWorker: Bool = false,
        startupRepairWillBegin: @escaping @Sendable () -> Void = {}
    ) -> DownloadStore {
        let path = baseDirectory.standardizedFileURL.path
        guard let owner = scopes.withLock({ scopes in
            scopes.filter { path.hasPrefix($0.key + "/") }
                .max { $0.key.count < $1.key.count }?.value
        }) else { preconditionFailure("Store base must be inside an owned test root") }
        let gate = IndexWriteGate()
        let store = DownloadStore(baseDirectory: baseDirectory, fileManager: fileManager,
            indexPersistence: .init(read: indexPersistence.read, didDecode: indexPersistence.didDecode,
                atomicWrite: { data, url in
                    try gate.write { try indexPersistence.atomicWrite(data, url) }
                }),
            artifactFilesystem: artifactFilesystem, checkpointFilesystem: checkpointFilesystem,
            promotionFilesystem: promotionFilesystem, storeFilesystem: storeFilesystem,
            availableStorageBytes: availableStorageBytes, startupOnWorker: startupOnWorker,
            startupRepairWillBegin: startupRepairWillBegin)
        owner.onCleanup {
            if let startup = store.initialStartupSubmission {
                _ = await store.resolve(startup, deadline: .after(10))
            }
            await store.drainArtifactWorkerForP6Testing()
            _ = await store.flushPersistence(timeout: 5)
            await gate.close()
            // Artifact work that passed its index write before the gate closed finishes here.
            await store.drainArtifactWorkerForP6Testing()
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
        startupIndexDeadline: @escaping @Sendable () -> DownloadStoreDeadline = { .after(30) }
    ) -> DownloadManager {
        let ownedDefaults = preferencesDefaults == nil ? TestUserDefaults() : nil
        let resolvedDefaults = preferencesDefaults ?? ownedDefaults!.defaults
        let manager = DownloadManager(appModel: appModel, store: store,
            storeConstruction: storeConstruction, session: session, sessionConstruction: sessionConstruction,
            cleanupIntentJournal: cleanupIntentJournal, sideAssetFetchCoordinator: sideAssetFetchCoordinator,
            backgroundCompletionRegistry: backgroundCompletionRegistry,
            registerForBackgroundEvents: registerForBackgroundEvents, preferencesDefaults: resolvedDefaults,
            startupIndexDeadline: startupIndexDeadline)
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
