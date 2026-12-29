#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@Suite("Published download row I/O", .downloadTestFiles, .serialized)
@MainActor
struct DownloadRowIOPerformanceTests {
    @Test func repeatedPresentationAndProgressReadsDoNotStat() async throws {
        let filesystem = DownloadPerformanceFileManager()
        let f = try await P7PlaybackFixture(status: .paused, fileManager: filesystem)
        #expect(await f.store.resolve(f.store.submitResumeData(for: f.key, Data([1]), displayBytes: 600), deadline: .after(30)) == .applied)
        _ = await f.store.updateMetadataAsync(for: f.key) { $0.sourcePartSize = 1_000 }
        f.manager.refreshRecords()
        for task in f.manager.resumePresenceWorkers.values { await task.value }
        let record = try #require(f.store.record(for: f.key))
        let expected = DownloadProgressDisplay.fraction(for: record, displayBytes: 600,
            staticExpectedBytes: 1_000, estimatedTotalBytes: nil)
        let row = try #require(f.manager.offlineLibrarySnapshot.rows.first)
        #expect(row.displayFraction == expected)
        #expect(row.phase == .paused)
        let before = filesystem.stats.value
        for _ in 0..<30 {
            #expect(f.manager.rowPhase(for: row) == row.phase)
            #expect(f.manager.displayFraction(for: record) == expected)
            #expect(OfflineLibraryView.rowPresentation(row) == DownloadOptionsSheet.existingPresentation(record, library: f.manager.offlineLibrarySnapshot))
        }
        #expect(filesystem.stats.value == before)
        let mainBefore = filesystem.mainStats.value
        f.manager.refreshRecords()
        #expect(filesystem.mainStats.value == mainBefore)
        await f.finish()
    }

    /// Holds the check that a resume file exists. Any refresh starts one, including a background
    /// refresh the test did not ask for. Writing the file uses another seam, so it is never held.
    private func holdingPresenceChecks(_ hold: P6Hold, except ignored: TestLockedBox<String?> = .init(nil))
        -> DownloadStoreFilesystem {
        DownloadStoreFilesystem(before: { operation, url in
            let name = url.lastPathComponent
            if operation == .stat, name.contains(".resume-"), name != ignored.value { hold.hit() }
        })
    }

    @Test func blobReplaceAndDeleteInvalidateExactGeneration() async throws {
        let hold = P6Hold(limit: 30)
        let firstFile = TestLockedBox<String?>(nil)
        let f = try await P7PlaybackFixture(status: .paused,
                                            filesystem: holdingPresenceChecks(hold, except: firstFile))
        #expect(await f.store.resolve(f.store.submitResumeData(for: f.key, Data([1]), displayBytes: 600), deadline: .after(30)) == .applied)
        f.manager.refreshRecords()
        for task in f.manager.resumePresenceWorkers.values { await task.value }
        let first = try #require(f.store.resumePresenceIdentity(for: f.key))
        #expect(f.manager.cachedResumePresence(for: f.key))
        // With the check for the second file held, only the first file's result could be served (#514).
        firstFile.withValue { $0 = first.relativePath }
        hold.arm()
        defer { hold.release.signal() }
        #expect(await f.store.resolve(f.store.submitResumeData(for: f.key, Data([2]), displayBytes: 700), deadline: .after(30)) == .applied)
        #expect(f.store.resumePresenceIdentity(for: f.key) != first)
        #expect(!f.manager.cachedResumePresence(for: f.key))
        hold.release.signal()
        f.manager.refreshRecords()
        for task in f.manager.resumePresenceWorkers.values { await task.value }
        #expect(f.manager.cachedResumePresence(for: f.key))
        _ = await f.store.clearResumeDataAsync(for: f.key)
        #expect(!f.manager.cachedResumePresence(for: f.key))
        await f.finish()
    }

    @Test func heldResumeObservationCannotPublishForReplacement() async throws {
        let hold = P6Hold(limit: 30)
        let f = try await P7PlaybackFixture(status: .paused, filesystem: holdingPresenceChecks(hold))
        // Armed before the write, so a background refresh can't check the file first.
        hold.arm()
        defer { hold.release.signal() }
        #expect(await f.store.resolve(f.store.submitResumeData(for: f.key, Data([1]), displayBytes: 600), deadline: .after(30)) == .applied)
        f.manager.refreshRecords()
        try #require(await hold.acknowledgement.wait(seconds: 30) == true)
        let workers = Array(f.manager.resumePresenceWorkers.values)
        let replacement = f.files.record("b", status: .paused, filename: "replacement.mp4")
        _ = await f.store.createAttemptOwnedRecordAsync(replacement, attemptID: replacement.attemptID!, replacing: f.key.attemptID)
        f.manager.refreshRecords()
        hold.release.signal()
        for worker in workers { await worker.value }
        #expect(!f.manager.cachedResumePresence(for: f.key))
        #expect(f.manager.offlineLibrarySnapshot.rows.first?.attemptID == replacement.attemptID)
        await f.finish()
    }

    @Test(arguments: DownloadLifecycle.allCases)
    func phaseAndFractionPreservePolicy(lifecycle: DownloadLifecycle) async throws {
        let f = try await P7PlaybackFixture(status: .paused)
        var record = f.record
        record.lifecycle = lifecycle
        record.status = lifecycle.derivedStatus
        record.bytes = 250
        record.progress = lifecycle == .finalizing ? 1 : 0.25
        let fraction = f.manager.displayFraction(for: record)
        let expectedPhase = DownloadRowStatusCaptionPolicy.phase(.init(record: record,
            displayFraction: fraction, isActive: record.status == .downloading,
            isBackendConfigured: false, isTranscodeLimited: false,
            serverPrepState: nil, serverPrepProgress: nil, serverPrepETA: nil,
            downloadETA: nil, downloadSpeedBytesPerSecond: nil,
            isRetrying: false, failureCaption: nil))
        let snapshot = f.manager.makeOfflineLibrarySnapshot(from: [record])
        let row = try #require(snapshot.rows.first)
        #expect(row.phase == expectedPhase)
        #expect(row.displayFraction == fraction)
        #expect(row.presentation.phase == expectedPhase)
        await f.finish()
    }
}

final class DownloadPerformanceFileManager: FileManager, @unchecked Sendable {
    let stats = TestLockedBox(0)
    let mainStats = TestLockedBox(0)
    let attributeHold = P6Hold()
    override func fileExists(atPath path: String) -> Bool {
        stats.withValue { $0 += 1 }
        if Thread.isMainThread { mainStats.withValue { $0 += 1 } }
        return super.fileExists(atPath: path)
    }
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        stats.withValue { $0 += 1 }
        if Thread.isMainThread { mainStats.withValue { $0 += 1 } }
        attributeHold.hit()
        return try super.attributesOfItem(atPath: path)
    }
}
#endif
