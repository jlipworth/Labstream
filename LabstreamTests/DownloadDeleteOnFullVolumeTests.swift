#if !os(tvOS)
import Darwin
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

/// Delete on a completely full volume (#393, `specs/downloads/cleanup` B30).
@Suite("Delete on a full volume", .downloadTestFiles)
struct DownloadDeleteOnFullVolumeTests {
    enum Kind: CaseIterable, Sendable {
        /// A finished download: unlinking its body makes room.
        case finished
        /// A server job and no file: nothing frees space, so every write needs the reserve.
        case serverJobWithoutFile
    }

    // MARK: Simulated volume

    @Test(arguments: Kind.allCases)
    func deleteFinishesWhenTheVolumeFillsAgainAfterEveryStep(kind: Kind) async throws {
        try await DownloadTestFiles.withTemporaryDirectory("full-delete", downloadsSubdirectory: true) { directory in
            let disk = SimulatedDisk()
            let row = try await seed(kind, in: directory, reserve: disk.reserve())
            disk.setFull()
            #expect(await delete(row, in: launch(directory, on: disk)))
            #expect(disk.releases <= 4)
            if kind == .serverJobWithoutFile { #expect(disk.releases == 4) }
            try expectGone(row, in: directory)
        }
    }

    /// Stops the process after every durable step in turn, checks what the disk says, then
    /// relaunches on the volume as it was left.
    @Test(arguments: Kind.allCases)
    func aRelaunchAfterAnyStepFinishesTheDelete(kind: Kind) async throws {
        var finished = false
        for limit in 0..<12 where !finished {
            try await DownloadTestFiles.withTemporaryDirectory("full-crash", downloadsSubdirectory: true) { directory in
                let disk = SimulatedDisk()
                let row = try await seed(kind, in: directory, reserve: disk.reserve())
                disk.setFull()
                finished = await delete(row, in: launch(directory, on: disk, stepsBeforeDeath: limit))
                try expectNoFalseClaim(row, in: directory, "after \(limit) steps")
                #expect(await finishAfterRelaunch(row, in: launch(directory, on: disk)),
                        "after \(limit) steps")
                #expect(disk.releases <= 4, "after \(limit) steps")
                try expectGone(row, in: directory)
            }
        }
        #expect(finished, "the last run must reach the end without a crash")
    }

    @Test func aDeletionTheDiskAlreadyHoldsNeedsNoNewWrite() async throws {
        try await DownloadTestFiles.withTemporaryDirectory("full-retry", downloadsSubdirectory: true) { directory in
            let disk = SimulatedDisk()
            let row = try await seed(.finished, in: directory, reserve: disk.reserve(units: 1))
            disk.setFull()
            disk.failNextUnlink()
            let app = launch(directory, on: disk, units: 1)
            #expect(await !delete(row, in: app))
            #expect(disk.releases == 1)
            #expect(FileManager.default.fileExists(atPath: row.body.path))
            // The reserve is used up. The saved intent still lets the second Delete unlink.
            disk.keepRoomAfterUnlink()
            #expect(await delete(row, in: app))
            try expectGone(row, in: directory)
        }
    }

    @Test func deleteOvertakesAResumeWriteThatRanOutOfSpace() async throws {
        try await DownloadTestFiles.withTemporaryDirectory("full-resume", downloadsSubdirectory: true) { directory in
            let disk = SimulatedDisk()
            let row = try await seed(.finished, in: directory, status: .paused, reserve: disk.reserve())
            disk.setFull()
            let app = launch(directory, on: disk)
            _ = app.store.submitResumeData(for: row.key, Data([1, 2]))
            await app.store.drainArtifactWorkerForP6Testing()
            #expect(disk.releases == 0, "only Delete may use the reserve")
            #expect(await delete(row, in: app))
            #expect(disk.releases <= 4)
            try expectGone(row, in: directory)
        }
    }

    @Test func anAppRemovalLeavesTheReserveAndTheFileAlone() async throws {
        try await DownloadTestFiles.withTemporaryDirectory("full-replace", downloadsSubdirectory: true) { directory in
            let disk = SimulatedDisk()
            let row = try await seed(.finished, in: directory, reserve: disk.reserve())
            disk.setFull()
            let app = launch(directory, on: disk)
            guard case .persistenceFailed = await app.store.resolveRowDeletion(
                app.store.submitRemoveForRetry(for: row.key)) else {
                Issue.record("Retry's removal must fail on a full volume"); return
            }
            #expect(disk.releases == 0)
            #expect(FileManager.default.fileExists(atPath: row.body.path))
            // The user's Delete joins the removal that is already queued.
            #expect(await delete(row, in: app))
            try expectGone(row, in: directory)
        }
    }

    @MainActor
    @Test(arguments: [true, false])
    func managerDeleteReportsWhatHappened(hasReserve: Bool) async throws {
        let directory = try DownloadTestFiles.makeDirectory("full-manager", downloadsSubdirectory: true)
        let disk = SimulatedDisk()
        let units = hasReserve ? 4 : 0
        let row = try await seed(.finished, in: directory, reserve: disk.reserve(units: units))
        let app = launch(directory, on: disk, units: units)
        let store = app.store
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(
                clientIdentifier: "full-volume-\(UUID().uuidString)"), activeBackend: .emby),
            store: store, session: session, cleanupIntentJournal: app.journal,
            registerForBackgroundEvents: false)
        try #require(await eventually(within: 10) { manager.startupRecoveryState == .ready })
        disk.setFull()

        manager.delete(ratingKey: row.key.ratingKey)
        if hasReserve {
            #expect(await eventually(within: 10) { store.record(for: row.key) == nil })
        } else {
            // Nothing can be saved: the row stays, says so, and Delete works once there is room.
            #expect(await eventually(within: 10) { manager.lastError[row.key.ratingKey] != nil })
            #expect(manager.records.contains { $0.ratingKey == row.key.ratingKey })
            #expect(FileManager.default.fileExists(atPath: row.body.path))
            disk.makeRoom()
            manager.delete(ratingKey: row.key.ratingKey)
            #expect(await eventually(within: 10) { store.record(for: row.key) == nil })
        }
        #expect(await eventually(within: 10) { manager.lastError[row.key.ratingKey] == nil })
        #expect(await eventually(within: 10) { store.cleanupDisposition(for: row.key) == .committedAbsent })
        try expectGone(row, in: directory)
    }

    // MARK: The reserve's files

    @Test func reserveHoldsRealSpaceAndGrowsWithTheIndex() throws {
        try DownloadTestFiles.withTemporaryDirectory("reserve") { directory in
            let reserve = DownloadDeletionReserve(
                directory: directory, configuration: .init(unitCount: 4, minimumUnitBytes: 64 << 10, refillInterval: 0))
            // An interrupted refill leaves a short file.
            try Data(count: 10).write(to: directory.appendingPathComponent("download-delete-reserve-2"))
            reserve.noteIndexWrite(bytes: 100)
            reserve.waitForRefillForTesting()
            #expect(try unitAllocations(in: directory).allSatisfy { $0 >= 64 << 10 })
            #expect(reserve.availableUnits == 4)

            reserve.noteIndexWrite(bytes: 100 << 10)
            reserve.waitForRefillForTesting()
            #expect(try unitAllocations(in: directory).allSatisfy { $0 >= 256 << 10 })

            var writes = 0
            try reserve.write {
                writes += 1
                if writes < 3 { throw CocoaError(.fileWriteOutOfSpace) }
            }
            #expect(reserve.availableUnits == 2)
            #expect(throws: CocoaError.self) { try reserve.write { throw CocoaError(.fileWriteNoPermission) } }
            #expect(reserve.availableUnits == 2, "other failures do not use the reserve")
            reserve.noteIndexWrite(bytes: 100)
            reserve.waitForRefillForTesting()
            #expect(reserve.availableUnits == 4)
        }
    }

    /// #828: creating every file with 12 MB free left too little to save the index.
    @Test(arguments: [(3.0, 0), (12.25, 4), (100, 6)] as [(Double, Int)])
    func aFirstLaunchLeavesRoomForOrdinarySaves(freeMegabytes: Double, created: Int) throws {
        try DownloadTestFiles.withTemporaryDirectory("reserve-low") { directory in
            let volume = TestLockedBox(Int(freeMegabytes * Double(1 << 20)))
            @Sendable func reserved() -> [Int] {
                (0..<6).compactMap {
                    var info = stat()
                    let path = directory.appendingPathComponent("download-delete-reserve-\($0)").path
                    return lstat(path, &info) == 0 ? Int(info.st_size) : nil
                }
            }
            @Sendable func free() -> Int { volume.value - reserved().reduce(0, +) }
            let reserve = DownloadDeletionReserve(directory: directory, configuration: .init(
                refillInterval: 0, freeBytes: { UInt64(max(0, free())) }))
            reserve.refill()
            reserve.waitForRefillForTesting()
            #expect(reserved() == Array(repeating: 2 << 20, count: created), "no short file is left either")
            #expect(free() >= min(volume.value, 4 << 20))

            volume.withValue { $0 = 100 << 20 }
            reserve.noteIndexWrite(bytes: 100)
            reserve.waitForRefillForTesting()
            #expect(reserved() == Array(repeating: 2 << 20, count: 6), "the next save with room restores the rest")
        }
    }

    private func unitAllocations(in directory: URL) throws -> [Int] {
        try (0..<4).map { index in
            var info = stat()
            let path = directory.appendingPathComponent("download-delete-reserve-\(index)").path
            try #require(lstat(path, &info) == 0)
            return Int(info.st_blocks) * 512
        }
    }

    // MARK: A real full volume

    #if os(macOS)
    /// The same steps on a small APFS image with no block left, using the app's own file code.
    /// After every step something else fills the volume again.
    /// A signed test host is sandboxed and cannot mount an image.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil),
          .timeLimit(.minutes(5)))
    func deleteWorksOnARealFullVolume() async throws {
        let volume = try TestVolume()
        for kind in Kind.allCases {
            // Without the reserve this is the bug: the intent cannot be saved and nothing is freed.
            let control = try volume.makeStoreDirectory()
            let stuck = try await seed(kind, in: control, bodyBytes: 4 << 20)
            let unprotected = launch(control, on: volume, reserve: .none)
            try volume.fill()
            #expect(await !delete(stuck, in: unprotected), "\(kind)")
            try expectNoFalseClaim(stuck, in: control, "\(kind) without a reserve")
            if kind == .finished { #expect(FileManager.default.fileExists(atPath: stuck.body.path)) }
            try volume.empty()

            var finished = false
            for limit in 0..<12 where !finished {
                let directory = try volume.makeStoreDirectory()
                let row = try await seed(kind, in: directory, bodyBytes: 4 << 20)
                let app = launch(directory, on: volume, stepsBeforeDeath: limit)
                app.store.deletionReserve.waitForRefillForTesting()
                try #require(app.store.deletionReserve.availableUnits == 6)
                try volume.fill()

                finished = await delete(row, in: app)
                try expectNoFalseClaim(row, in: directory, "\(kind) after \(limit) steps")
                #expect(await finishAfterRelaunch(row, in: launch(directory, on: volume)),
                        "\(kind) after \(limit) steps")
                try expectGone(row, in: directory)
                try volume.empty()
            }
            #expect(finished, "\(kind)")
        }
    }

    /// #828: the first launch of this version on a nearly full device.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil),
          .timeLimit(.minutes(5)))
    func aFirstLaunchOnANearlyFullVolumeCanStillSave() throws {
        let volume = try TestVolume()
        let directory = try volume.makeStoreDirectory()
        try volume.fill(leaving: 12 << 20 | 1 << 18)
        let reserve = DownloadDeletionReserve(directory: directory)
        reserve.refill()
        reserve.waitForRefillForTesting()
        #expect((1..<6).contains(reserve.availableUnits))
        try DownloadIndexFileCommitter().commit(Data(repeating: 1, count: 1 << 20),
                                                to: directory.appendingPathComponent("index.json"))
    }

    private func launch(_ directory: URL, on volume: TestVolume, stepsBeforeDeath: Int = .max,
                        reserve: DownloadDeletionReserve.Configuration = .live) -> Launch {
        Launch(directory, reserve: reserve, process: TestProcess(
            stepsBeforeDeath: stepsBeforeDeath,
            commit: { data, url in try DownloadIndexFileCommitter().commit(data, to: url) },
            unlink: { try FileManager.default.removeItem(at: $0) },
            afterStep: {
                do { try volume.fill() } catch { Issue.record("the volume could not be filled again: \(error)") }
            }))
    }
    #endif

    // MARK: Fixtures

    struct SeededRow: Sendable {
        let kind: Kind
        let key: DownloadAttemptKey
        let body: URL
    }

    private func seed(_ kind: Kind, in directory: URL, status: DownloadStatus? = nil, bodyBytes: Int = 4,
                      reserve: DownloadDeletionReserve.Configuration = .none) async throws -> SeededRow {
        let key = DownloadAttemptKey(ratingKey: "emby:full", attemptID: DownloadAttemptID(uuid: UUID()))
        let store = DownloadTestFiles.store(baseDirectory: directory, deletionReserve: reserve)
        let body = store.destinationURL(ratingKey: key.ratingKey, ext: "mp4")
        if kind == .finished { try Data(repeating: 7, count: bodyBytes).write(to: body) }
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Item", localURL: body,
            bytes: kind == .finished ? bodyBytes : 0, progress: kind == .finished ? 1 : 0,
            status: status ?? (kind == .finished ? .complete : .preparing),
            metadata: OfflineMetadata(ratingKey: key.ratingKey, title: "Item", type: "movie"))
        try #require(await store.createAttemptOwnedRecordAsync(record, attemptID: key.attemptID) == .committed(key))
        // This launch had room, so it also set the reserve aside.
        store.deletionReserve.waitForRefillForTesting()
        try #require(store.deletionReserve.availableUnits == reserve.unitCount)
        return SeededRow(kind: kind, key: key, body: body)
    }

    private func launch(_ directory: URL, on disk: SimulatedDisk, units: Int = 4,
                        stepsBeforeDeath: Int = .max) -> Launch {
        Launch(directory, reserve: disk.reserve(units: units), process: TestProcess(
            stepsBeforeDeath: stepsBeforeDeath,
            commit: { data, url in try disk.write(data, to: url) },
            unlink: { try disk.unlink($0) }))
    }

    /// What `DownloadManager.delete` does with the store and the journal.
    private func delete(_ row: SeededRow, in app: Launch) async -> Bool {
        guard row.kind == .serverJobWithoutFile else {
            return await app.store.resolveRowDeletion(
                app.store.submitUserDeletion(for: row.key)) == .removed(row.key)
        }
        guard let server = DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://emby.example")!, serverID: "server-1", userID: "user-1"),
              let intent = DurableDownloadCleanupIntent(
            attemptKey: row.key, backend: .emby,
            server: server,
            operation: .embyConvert(.knownJob(jobID: 42)), provenance: .rowDeletion) else { return false }
        guard case .ready = await DownloadCleanupOrdering.prepareForDestructiveDeletionAsync(
            candidates: app.store.deletionPendingCleanupIntents(for: row.key) ?? [intent],
            key: row.key, journal: app.journal, store: app.store, deadline: .after(30))
        else { return false }
        return await app.store.resolveRowDeletion(
            app.store.submitCompletePendingDeletion(for: row.key)) == .removed(row.key)
    }

    private func finishAfterRelaunch(_ row: SeededRow, in app: Launch) async -> Bool {
        // Launch recovery finishes a saved deletion by itself.
        let recovery = app.store.currentArtifactLifecycleWatermark()
        _ = await app.store.flushLifecycleAndPersistence(
            through: app.store.currentPersistenceTicket(), artifactWatermark: recovery, timeout: 30)
        if app.store.record(for: row.key) == nil { return true }
        return await delete(row, in: app)
    }

    /// A row on disk that is not being deleted must still have its body.
    private func expectNoFalseClaim(_ row: SeededRow, in directory: URL, _ context: String) throws {
        guard row.kind == .finished, let saved = try savedRow(row, in: directory) else { return }
        let intents = saved["pendingArtifactIntents"] as? [Any] ?? []
        if saved["deletionPending"] as? Bool != true, intents.isEmpty {
            #expect(FileManager.default.fileExists(atPath: row.body.path), "\(context)")
        }
    }

    private func expectGone(_ row: SeededRow, in directory: URL) throws {
        #expect(try savedRow(row, in: directory) == nil)
        #expect(!FileManager.default.fileExists(atPath: row.body.path))
        #expect(DownloadTestFiles.store(baseDirectory: directory).record(for: row.key.ratingKey) == nil)
    }

    private func savedRow(_ row: SeededRow, in directory: URL) throws -> [String: Any]? {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        let index = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(index["rows"] as? [[String: Any]])
        return rows.first { $0["ratingKey"] as? String == row.key.ratingKey }
    }
}

/// One run of the app: a store and its cleanup journal on a process that may die.
private struct Launch: Sendable {
    let store: DownloadStore
    let journal: DownloadCleanupIntentJournal

    init(_ directory: URL, reserve: DownloadDeletionReserve.Configuration, process: TestProcess) {
        let live = DownloadArtifactFilesystem.live
        store = DownloadTestFiles.store(
            baseDirectory: directory,
            indexPersistence: .init { data, url in try process.write(data, to: url) },
            artifactFilesystem: .init(
                writeAuthArtifact: { data, url, _ in try process.write(data, to: url) },
                removeItem: { url, _ in try process.unlink(url) },
                fileExists: live.fileExists,
                syncParentDirectory: { url in
                    try process.checkAlive()
                    try live.syncParentDirectory(url)
                }),
            deletionReserve: reserve)
        let persistence = DownloadCleanupIntentJournal.Persistence.live
        journal = DownloadCleanupIntentJournal(
            directory: store.durableCleanupAuthorityDirectory,
            persistence: .init(read: persistence.read, encode: persistence.encode,
                               commit: { data, url in try process.write(data, to: url) }))
    }
}

/// Counts completed writes and unlinks. After the last allowed one, nothing reaches the disk.
private final class TestProcess: Sendable {
    private let steps = Mutex(0)
    private let stepsBeforeDeath: Int
    private let commit: @Sendable (Data, URL) throws -> Void
    private let remove: @Sendable (URL) throws -> Void
    private let afterStep: @Sendable () -> Void

    init(stepsBeforeDeath: Int, commit: @escaping @Sendable (Data, URL) throws -> Void,
         unlink: @escaping @Sendable (URL) throws -> Void, afterStep: @escaping @Sendable () -> Void = {}) {
        self.stepsBeforeDeath = stepsBeforeDeath
        self.commit = commit
        remove = unlink
        self.afterStep = afterStep
    }

    func write(_ data: Data, to url: URL) throws { try step { try commit(data, url) } }

    func unlink(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        try step { try remove(url) }
    }

    func checkAlive() throws {
        guard steps.withLock({ $0 < stepsBeforeDeath }) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Writes and unlinks come from different queues. One at a time keeps the count exact.
    private func step(_ body: () throws -> Void) throws {
        try steps.withLock { steps in
            guard steps < stepsBeforeDeath else { throw CocoaError(.fileWriteUnknown) }
            try body()
            steps += 1
            afterStep()
        }
    }
}

/// A volume that something else fills again at once: a released reserve file covers one write,
/// and an unlink leaves no room unless the test says so.
private final class SimulatedDisk: Sendable {
    private struct State {
        var full = false
        var room = 0
        var releases = 0
        var keepsRoom = false
        var failsUnlink = false
    }
    private let state = Mutex(State())

    var releases: Int { state.withLock { $0.releases } }
    func setFull() { state.withLock { $0.full = true } }
    func makeRoom() { state.withLock { $0.full = false } }
    func keepRoomAfterUnlink() { state.withLock { $0.keepsRoom = true } }
    func failNextUnlink() { state.withLock { $0.failsUnlink = true } }

    func reserve(units: Int = 4) -> DownloadDeletionReserve.Configuration {
        .init(unitCount: units, minimumUnitBytes: 4 << 10, refillInterval: 0,
              hasRoom: { [self] in state.withLock { !$0.full } },
              didRelease: { [self] in state.withLock { $0.releases += 1; $0.room = 1 } })
    }

    func write(_ data: Data, to url: URL) throws {
        try state.withLock { state in
            if state.full {
                guard state.room > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
                state.room -= 1
            }
        }
        try data.write(to: url, options: .atomic)
    }

    func unlink(_ url: URL) throws {
        try state.withLock { state in
            if state.failsUnlink {
                state.failsUnlink = false
                throw CocoaError(.fileWriteUnknown)
            }
            if state.keepsRoom { state.full = false }
        }
        try FileManager.default.removeItem(at: url)
    }
}

#if os(macOS)
/// A small APFS disk image inside the test's own folder. Never fills the Mac's disk.
private final class TestVolume: Sendable {
    private let mount: URL
    private let filler: URL

    init() throws {
        let folder = DownloadTestFiles.temporaryDirectory
        let mount = folder.appendingPathComponent("volume", isDirectory: true)
        self.mount = mount
        filler = mount.appendingPathComponent("filler")
        let imageName = "full-volume-\(UUID().uuidString)"
        // Registered before any store on the volume, so it runs after they have finished.
        DownloadTestFiles.onCleanup {
            for _ in 0..<5 {
                if (try? Self.detachImages(named: imageName, in: folder)) == true { return }
                try? await Task.sleep(for: .seconds(1))
            }
            Issue.record("the test disk image \(imageName) is still attached")
        }
        // Creating an image can hang inside macOS while it reuses the disk number of one that was
        // just removed. Stop it, detach what it left and start again.
        for attempt in 1...3 {
            let image = folder.appendingPathComponent("\(imageName)-\(attempt).dmg")
            do {
                try Self.hdiutil("create", "-quiet", "-size", "64m", "-fs", "APFS", "-type", "UDIF",
                                 "-volname", "LabstreamFullVolumeTest", image.path)
                try Self.hdiutil("attach", "-quiet", "-nobrowse", "-owners", "on",
                                 "-mountpoint", mount.path, image.path)
                return
            } catch {
                _ = try? Self.detachImages(named: imageName, in: folder)
                if attempt == 3 { throw error }
            }
        }
    }

    func makeStoreDirectory() throws -> URL {
        let directory = mount.appendingPathComponent("\(UUID().uuidString)/Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Write until not even a small file fits. APFS frees space late, so check a few times.
    func fill() throws {
        var refusals = 0
        for _ in 0..<100 {
            let descriptor = Darwin.open(filler.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
            if descriptor >= 0 {
                for size in [1 << 20, 1 << 16, 1 << 12, 1 << 9, 1] {
                    let bytes = [UInt8](repeating: 0x5A, count: size)
                    while Darwin.write(descriptor, bytes, size) > 0 {}
                    _ = fcntl(descriptor, F_FULLFSYNC)
                }
                _ = Darwin.close(descriptor)
            }
            let probe = mount.appendingPathComponent("probe")
            do {
                try DownloadIndexFileCommitter().commit(Data(count: 100), to: probe)
                try FileManager.default.removeItem(at: probe)
                refusals = 0
            } catch let failure as DownloadIndexFileCommitter.CommitFailure where failure.errnoCode == ENOSPC {
                refusals += 1
                if refusals == 3 { return }
            }
        }
        throw CocoaError(.fileWriteUnknown)
    }

    func fill(leaving bytes: Int) throws {
        var info = statfs()
        try #require(Darwin.statfs(mount.path, &info) == 0)
        let free = Int(info.f_bavail) * Int(info.f_bsize)
        try #require(free > bytes)
        try Data(repeating: 0x5A, count: free - bytes).write(to: filler)
        let descriptor = Darwin.open(filler.path, O_WRONLY)
        try #require(descriptor >= 0 && fcntl(descriptor, F_FULLFSYNC) == 0)
        _ = Darwin.close(descriptor)
    }

    /// A store can still write here, for example to refill its reserve. Renaming its folder first
    /// leaves a late write nowhere to land (#518). A full volume refuses a rename, so the filler
    /// goes first.
    func empty() throws {
        try FileManager.default.removeItem(at: filler)
        for item in try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)
        where UUID(uuidString: item.lastPathComponent) != nil {
            let removed = mount.appendingPathComponent("removed-\(item.lastPathComponent)", isDirectory: true)
            // APFS frees the filler's space a little late.
            var attempts = 0
            while Darwin.rename(item.path, removed.path) != 0 {
                let code = errno
                attempts += 1
                guard code == ENOSPC, attempts < 100 else { throw POSIXError(.init(rawValue: code) ?? .EIO) }
                usleep(50_000)
            }
            try FileManager.default.removeItem(at: removed)
        }
    }

    /// Detach every image whose file name starts with `name`, mounted or not. True once none is left.
    private static func detachImages(named name: String, in folder: URL) throws -> Bool {
        func attached() throws -> [String] {
            let list = folder.appendingPathComponent("\(name)-info.plist")
            try hdiutil("info", "-plist", output: list)
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: list), format: nil)
            let images = (info as? [String: Any])?["images"] as? [[String: Any]] ?? []
            return images.compactMap { image in
                guard let path = image["image-path"] as? String,
                      URL(fileURLWithPath: path).lastPathComponent.hasPrefix(name) else { return nil }
                // The whole disk has the shortest name.
                return (image["system-entities"] as? [[String: Any]] ?? [])
                    .compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count }
            }
        }
        for device in try attached() { try? hdiutil("detach", "-quiet", "-force", device) }
        return try attached().isEmpty
    }

    private static func hdiutil(_ arguments: String..., output: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        if let output {
            try Data().write(to: output)
            process.standardOutput = try FileHandle(forWritingTo: output)
        }
        try process.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while process.isRunning {
            if ContinuousClock.now >= deadline {
                kill(process.processIdentifier, SIGKILL)
                throw POSIXError(.ETIMEDOUT)
            }
            usleep(20_000)
        }
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }
}
#endif
#endif
