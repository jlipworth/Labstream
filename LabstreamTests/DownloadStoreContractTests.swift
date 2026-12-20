#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

// MARK: - P6StoreIOTests

@Suite("P6 lead store I/O pins", .downloadTestFiles, .serialized)
struct P6StoreIOTests {
    @Test("P6-pin-03 Retry clone does not hold the row lock", arguments: [false, true])
    func retryCloneLookup(failedCommit: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let owner = try fixture.seed(initial, status: .failed)
        let original = try fixture.working(initial, owner)
        let hold = P6Hold()
        let store = fixture.store(filesystem: .init(before: { operation, _ in
            if operation == .copy { hold.hit() }
        }), index: .init { data, url in
            if failedCommit { throw CocoaError(.fileWriteUnknown) }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let replacement = fixture.record("b", status: .failed)
        let finished = DispatchSemaphore(value: 0)
        defer { hold.release.signal() }
        hold.arm()
        Thread.detachNewThread {
            _ = store.createAttemptOwnedRecord(replacement, attemptID: replacement.attemptID!,
                                               replacing: owner.attemptID)
            finished.signal()
        }
        try #require(await p6Signal(hold.entered))
        try await p6ExpectReadableWhileHeld(store, key: owner, hold: hold)
        try #require(await p6Signal(finished))
        #expect(store.record(for: "plex:fixture")?.attemptID == replacement.attemptID)
        #expect(FileManager.default.fileExists(atPath: original.path) == failedCommit)
        if failedCommit { #expect(try Data(contentsOf: original) == Data([1, 2, 3])) }
    }

    @Test("P6-pin-03 Delete/replacement can fence an obsolete clone before it publishes", arguments: [false, true])
    func obsoleteClone(delete: Bool) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let owner = try fixture.seed(initial, status: .failed)
        _ = try fixture.working(initial, owner)
        let hold = P6Hold()
        let store = fixture.store(filesystem: .init(before: { operation, _ in
            if operation == .copy { hold.hit() }
        }))
        let clone = fixture.record("b", status: .failed)
        let replacement = fixture.record("c", status: .failed, mode: .liveForwardOnly, filename: "replacement.mp4")
        let cloneDone = DispatchSemaphore(value: 0)
        let competitorDone = DispatchSemaphore(value: 0)
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://media.example.invalid")!, serverID: "fixture", userID: "fixture"))
        let cleanup = try #require(DurableDownloadCleanupIntent(
            id: UUID(), attemptKey: owner, backend: .emby, server: server,
            operation: .activeEncoding(playSessionID: "fixture")))
        defer { hold.release.signal() }
        hold.arm()
        Thread.detachNewThread {
            _ = store.createAttemptOwnedRecord(clone, attemptID: clone.attemptID!, replacing: owner.attemptID)
            cloneDone.signal()
        }
        try #require(await p6Signal(hold.entered))
        Thread.detachNewThread {
            if delete {
                _ = store.submitDeletionPending(for: owner, cleanupIntents: [cleanup])
            } else {
                _ = store.createAttemptOwnedRecord(replacement, attemptID: replacement.attemptID!, replacing: owner.attemptID)
            }
            competitorDone.signal()
        }
        let fencedBeforeCopyRelease = await p6Signal(competitorDone)
        #expect(fencedBeforeCopyRelease)

        hold.release.signal()
        try #require(await p6Signal(cloneDone))
        if !fencedBeforeCopyRelease { try #require(await p6Signal(competitorDone)) }
        let row = try #require(store.record(for: owner.ratingKey))
        if delete { #expect(row.attemptID == owner.attemptID && store.isDeletionPending(for: owner)) }
        else { #expect(row.attemptID == replacement.attemptID) }

    }

    enum IOCase: String, CaseIterable, Sendable { case blobRead, lifecycleStat, sidePublication, condemnRename, condemnFallback, stagingEnumeration, stagingRemoval }

    @Test("P6-pin-04 real filesystem operations do not hold the row lock", arguments: IOCase.allCases)
    func filesystemLookup(_ scenario: IOCase) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let owner = try fixture.seed(initial)
        let working = try fixture.working(initial, owner)
        #expect(await initial.resolve(initial.submitResumeData(for: owner, Data([8])), deadline: .after(30)) == .applied)
        let hold = P6Hold()
        let operation: DownloadStoreFilesystem.Operation = switch scenario {
        case .blobRead: .read
        case .lifecycleStat: .stat
        case .sidePublication, .condemnRename: .rename
        case .condemnFallback, .stagingRemoval: .remove
        case .stagingEnumeration: .enumerate
        }
        var filesystem = DownloadStoreFilesystem(before: { op, _ in if op == operation { hold.hit() } })
        if scenario == .condemnFallback { filesystem.rename = { _, _ in -1 } }
        let orphan = fixture.directory.appendingPathComponent(".attempt-stage-v1-" + String(repeating: "a", count: 64) + ".stage")
        try Data([6]).write(to: orphan)
        let store = fixture.store(filesystem: filesystem)
        let side = fixture.directory.appendingPathComponent("fixture.poster.jpg")
        let staged = try #require(store.attemptStagingURL(for: owner, stableURL: side))
        try Data([9]).write(to: staged)
        // Startup staging cleanup is reachable through a fresh Store; this seam observes its
        // actual enumeration/removal rather than using an invented scan loop.
        let finished = DispatchSemaphore(value: 0)
        defer { hold.release.signal() }
        hold.arm()
        Thread.detachNewThread {
            switch scenario {
            case .blobRead: _ = store.resumeData(for: owner)
            case .lifecycleStat: _ = store.lifecycleFacts(for: owner)
            case .sidePublication: _ = store.promoteAttemptStagingFile(for: owner, stagingURL: staged, to: side)
            case .condemnRename, .condemnFallback: _ = store.condemnWorkingBody(at: working, for: owner)
            case .stagingEnumeration, .stagingRemoval: _ = store.sweepUnreferencedAttemptStaging()
            }
            finished.signal()
        }
        try #require(await p6Signal(hold.entered))
        try await p6ExpectReadableWhileHeld(store, key: owner, hold: hold)
        try #require(await p6Signal(finished))
        #expect(store.record(for: owner) != nil)
    }
    @Test("st-02: unsafe persisted read paths never touch an outside-root sentinel")
    func unsafePersistedReadPaths() throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .complete)
        let sentinel = fixture.directory.deletingLastPathComponent().appendingPathComponent("p6-sentinel-\(UUID()).resume")
        try Data([7, 8, 9]).write(to: sentinel)
        defer { try? FileManager.default.removeItem(at: sentinel) }
        let unsafe = "../" + sentinel.lastPathComponent
        #expect(initial.updateMetadata(for: key) { $0.resumeDataRelativePath = unsafe } == .staleOrMissing)
        let index = fixture.directory.appendingPathComponent("index.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var rows = try #require(object["rows"] as? [[String: Any]])
        rows[0]["relativePath"] = unsafe
        var metadata = try #require(rows[0]["metadata"] as? [String: Any])
        metadata["resumeDataRelativePath"] = unsafe
        rows[0]["metadata"] = metadata
        object["rows"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: index)
        let store = fixture.store(filesystem: .init(before: { _, url in
            #expect(url.standardizedFileURL != sentinel.standardizedFileURL)
        }))
        #expect(store.localURL(for: key.ratingKey) == nil)
        #expect(store.resumeData(for: key) == nil)
        #expect(store.resumeData(ratingKey: key.ratingKey) == nil)
        #expect(!store.hasResumeData(for: key))
        #expect(!store.hasResumeData(ratingKey: key.ratingKey))
        #expect(try Data(contentsOf: sentinel) == Data([7, 8, 9]))
    }

    @Test("st-23: startup sweep preserves new files, replaced identities and live writers")
    func startupInventoryAndWriterProtection() throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        func path(_ digit: String) -> URL {
            fixture.directory.appendingPathComponent(".attempt-stage-v1-" + String(repeating: digit, count: 64) + ".stage")
        }
        let replaced = path("c")
        let claimed = path("d")
        try Data([1]).write(to: replaced)
        try Data([2]).write(to: claimed)
        let store = fixture.store()
        let new = path("e")
        try Data([3]).write(to: new)
        try Data([4]).write(to: replaced, options: .atomic)
        guard case .acquired(let lease) = store.tryAcquirePathLease(for: key,
            relativePaths: [claimed.lastPathComponent], purpose: .sideCacheWrite) else {
            Issue.record("writer lease rejected"); return
        }
        defer { store.releasePathLease(lease) }
        #expect(store.sweepUnreferencedAttemptStaging().removedRelativePaths.isEmpty)
        #expect(try Data(contentsOf: replaced) == Data([4]))
        #expect(try Data(contentsOf: claimed) == Data([2]))
        #expect(try Data(contentsOf: new) == Data([3]))
        store.releasePathLease(lease)
        #expect(store.sweepUnreferencedAttemptStaging().removedRelativePaths == [claimed.lastPathComponent])
    }

    @Test("a stale same-attempt side-cache tail cannot remove a new source's staging")
    func staleSideCacheCleanupPreservesSuccessorStaging() throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, status: .paused)
        let oldSource = try #require(store.sideAssetSourceIdentity(for: key))
        let destination = store.posterDestinationURL(ratingKey: key.ratingKey)
        let staging = try #require(store.attemptStagingURL(for: key, stableURL: destination))
        try Data([1]).write(to: staging)
        #expect(store.updateMetadata(for: key) { $0.sourcePartID = 2 } == .applied)
        try Data([2]).write(to: staging, options: .atomic)
        #expect(store.promoteSideAssetStagingFile(for: key, expectedSource: oldSource,
            stagingURL: staging, to: destination) == .staleOrMissingOwner)
        store.discardSideAssetStaging(at: staging, for: key)
        #expect(try Data(contentsOf: staging) == Data([2]))
    }

    @Test("delayed side-cache retirement protects a new rename awaiting metadata publication")
    func retirementPreservesUnpublishedCurrentSource() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .paused)
        let destination = initial.posterDestinationURL(ratingKey: key.ratingKey)
        try Data([1]).write(to: destination)
        #expect(initial.updateMetadata(for: key) { $0.recordCachedPoster(relativePath: destination.lastPathComponent) } == .applied)
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        defer { hold.release.signal() }
        hold.arm()
        let change = Task { await store.updateMetadataAsync(for: key) { $0.sourcePartID = 2 } }
        try #require(await p6Signal(hold.entered))
        let source = try #require(store.sideAssetSourceIdentity(for: key))
        let staging = try #require(store.attemptStagingURL(for: key, stableURL: destination))
        try Data([2]).write(to: staging)
        #expect(store.promoteSideAssetStagingFile(for: key, expectedSource: source,
            stagingURL: staging, to: destination) == .promoted)
        hold.release.signal()
        #expect(await change.value == .applied)
        #expect(try Data(contentsOf: destination) == Data([2]))
        #expect(store.storageAudit().referencedRelativePaths.contains(destination.lastPathComponent))
        #expect(await store.updateMetadataAsync(for: key, expectedSideAssetSource: source) {
            $0.recordCachedPoster(relativePath: destination.lastPathComponent)
        } == .applied)
        #expect(try Data(contentsOf: destination) == Data([2]))
    }

}

// MARK: - P6StoreInventoryTests

@Suite(.downloadTestFiles)
struct P6StoreInventoryTests {
    @Test("P6-pin-12 audit accounts for hidden working/held/temp bytes and protects intent paths")
    func auditAllBytes() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        let working = try fixture.working(initial, key)
        let held = ".attempt-stage-v1-" + String(repeating: "b", count: 64) + ".stage"
        try Data([6, 7]).write(to: fixture.directory.appendingPathComponent(held))
        let segment = OfflineHeldRangeSegment(offset: 3, length: 2, relativePath: held)
        guard case .accepted(let heldSeed1) = initial.submitHeldRangeSegment(for: key, segment: segment) else {
            Issue.record("held seed failed"); return
        }
        #expect(await initial.resolveArtifact(heldSeed1.ticket, deadline: .after(30)) == .completed)
        #expect(await initial.resolve(initial.submitResumeData(for: key, Data([8])), deadline: .after(30)) == .applied)
        let resume = try #require(initial.record(for: key)?.metadata?.resumeDataRelativePath)
        let temporary = ".index.json.commit-00000000-0000-0000-0000-000000000001"
        for name in [temporary, "foreign.bin"] {
            try Data([4, 5]).write(to: fixture.directory.appendingPathComponent(name))
        }
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        defer { hold.release.signal() }
        hold.arm()
        let pending = store.submitValidatedPromotion(for: key, terminalStatus: .complete)
        guard case .accepted = pending else { Issue.record("promotion seed rejected"); return }
        try #require(await p6Signal(hold.entered))
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).sorted()
        let everyByte = try before.reduce(0) { total, name in
            total + (try Data(contentsOf: fixture.directory.appendingPathComponent(name))).count
        }
        let audit = store.storageAudit()
        #expect(audit.directoryBytes == everyByte)
        #expect(audit.referencedRelativePaths.contains(working.lastPathComponent))

        #expect(audit.referencedRelativePaths.contains(held))
        #expect(audit.referencedRelativePaths.contains(resume))
        #expect(audit.referencedBytes + audit.unreferencedBytes == audit.directoryBytes)
        #expect(!audit.orphanCandidates.contains { ["foreign.bin", temporary, "index.json", held, resume].contains($0.relativePath) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).sorted() == before)
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename(held))

        hold.release.signal()
        _ = await store.resolveValidatedPromotion(pending, deadline: .after(30))
    }
}

// MARK: - P6StoreLoadSafetyTests

@Suite(.downloadTestFiles)
struct P6StoreLoadSafetyTests {
    @Test("P6-pin-10 loader source guard plus duplicate conservation", arguments: [false, true])
    func checkedIngestion(differentAttempt: Bool) throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Labstream/Capabilities/Downloads/Core/DownloadStore.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let load = try #require(text.range(of: "private func load("))
        let usesTrappingInitializer = text[load.lowerBound...].contains("Dictionary(uniqueKeysWithValues:")
        #expect(!usesTrappingInitializer)

        let fixture = try P6Fixture()
        let seed = fixture.store()
        let key = try fixture.seed(seed, status: .paused)
        let working = try fixture.working(seed, key)
        let index = fixture.directory.appendingPathComponent("index.json")
        let original = try Data(contentsOf: index)
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let rows = try #require(object["rows"] as? [[String: Any]])
        var duplicate = try #require(rows.first)
        if differentAttempt { duplicate["attemptID"] = "attempt-other" }
        object["schemaVersion"] = DownloadIndexCoding.currentSchemaVersion
        object["rows"] = rows + [duplicate]
        let corrupt = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try corrupt.write(to: index)
        let blocked = fixture.store()
        #expect(blocked.startupIndexAdmission() != .current)
        #expect(blocked.record(for: key) == nil)
        #expect(blocked.reprobeBlockedIndex() != .current)
        #expect(try Data(contentsOf: index) == corrupt)
        #expect(try Data(contentsOf: working) == Data([1, 2, 3]))
        try original.write(to: index)
        #expect(blocked.reprobeBlockedIndex() == .current)
        #expect(blocked.record(for: key) != nil)
    }
    @Test("a newer recovery epoch rejects an older held probe observation")
    func supersededRecoveryObservation() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial, status: .paused)
        let index = fixture.directory.appendingPathComponent("index.json")
        let valid = try Data(contentsOf: index)
        try Data("invalid".utf8).write(to: index)
        let hold = P6Hold()
        let store = DownloadTestFiles.store(baseDirectory: fixture.directory, indexPersistence: .init(read: { url in
            let data = try Data(contentsOf: url)
            hold.hit()
            return data
        }, atomicWrite: { data, url in try DownloadIndexFileCommitter().commit(data, to: url) }))
        defer { hold.release.signal() }
        hold.arm()
        let old = store.submitReprobeBlockedIndex()
        try #require(await p6Signal(hold.entered))
        try valid.write(to: index)
        let latest = store.submitReprobeBlockedIndex()
        #expect(await store.resolve(latest, deadline: .after(0.01)) == .timedOut(epoch: latest.epoch))
        hold.release.signal()
        _ = await store.resolve(old, deadline: .after(5))
        #expect(await store.resolve(latest, deadline: .after(5)) == .observed(.current))
        #expect(store.startupIndexAdmission() == .current)
        #expect(store.record(for: key) != nil)
        #expect(try Data(contentsOf: index) == valid)
    }

}

// MARK: - P6StoreResolutionTests

@Suite("P6 lead exact resolution pins", .downloadTestFiles, .serialized)
struct P6StoreResolutionTests {
    enum Kind: String, CaseIterable, Sendable { case mutation, resume, artifact, promotion, checkpoint, deletion, seed, compareClear }

    @Test("P6-pin-02 supplied deadlines bound exact waiters without cancelling commits", arguments: Kind.allCases)
    func deadline(_ kind: Kind) async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        _ = try fixture.working(initial, key)
        let hold = P6Hold()
        let store = fixture.store(index: .init { data, url in
            hold.hit()
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        defer { hold.release.signal() }
        let completed = DispatchSemaphore(value: 0)
        let timedOut = Mutex(false)
        let deadline = DownloadStoreDeadline.after(0.05)
        hold.arm()
        let resolve: @Sendable () async -> Bool
        switch kind {
        case .mutation:
            let submission = store.submitProgress(for: key, bytes: 2, progress: 0.2)
            resolve = { if case .persistenceFailed(.timedOut) = await store.resolve(submission, deadline: deadline) { return true }; return false }
        case .resume:
            let submission = store.submitResumeData(for: key, Data([4]), displayBytes: 4)
            resolve = { if case .persistenceFailed(.timedOut) = await store.resolve(submission, deadline: deadline) { return true }; return false }
        case .artifact:
            let submission = store.submitResumeData(for: key, Data([4]), displayBytes: 4)
            guard case .accepted(let ticket) = submission else { Issue.record("resume rejected"); return }
            resolve = { if case .timedOut = await store.resolveArtifact(ticket, deadline: deadline) { return true }; return false }
        case .promotion:
            let submission = store.submitValidatedPromotion(for: key, terminalStatus: .complete)
            resolve = { if case .persistenceFailed(_, .timedOut) = await store.resolveValidatedPromotion(submission, deadline: deadline) { return true }; return false }
        case .checkpoint:
            let submission = store.submitStaticRangeCheckpointReset(for: key)
            resolve = { if case .persistenceFailed(_, .timedOut) = await store.resolveStaticCheckpoint(submission, deadline: deadline) { return true }; return false }
        case .deletion:
            let submission = store.submitRemove(for: key)
            resolve = { if case .persistenceFailed(_, .timedOut) = await store.resolveRowDeletion(submission, deadline: deadline) { return true }; return false }
        case .seed:
            let record = fixture.record("b")
            let submission = store.submitAttemptOwnedRecord(record, attemptID: record.attemptID!, replacing: key.attemptID)
            resolve = { if case .failed(_, .timedOut) = await store.resolve(submission, deadline: deadline) { return true }; return false }
        case .compareClear:
            let submission = store.submitClearPlaySessionID(for: key, expectedPlaySessionID: "expected")
            resolve = { if case .persistenceFailed(.timedOut) = await store.resolve(submission, deadline: deadline) { return true }; return false }
        }
        let task = Task {
            let value = await resolve()
            timedOut.withLock { $0 = value }
            completed.signal()
        }
        try #require(await p6Signal(hold.entered))
        let returnedBeforeRelease = await p6Signal(completed, seconds: 0.3)
        #expect(returnedBeforeRelease && timedOut.withLock { $0 })

        hold.release.signal()
        await task.value
        // Late physical work still reaches its original boundary; timeout is not cancellation.
        let proof = await store.flushLifecycleAndPersistence(
            through: store.currentPersistenceTicket(), artifactWatermark: store.currentArtifactLifecycleWatermark(), timeout: 5)
        guard case .committed = proof else { Issue.record("late original work failed to commit"); return }
        if kind == .checkpoint { #expect(store.staticCheckpointOutcomeCountForTests() == 0) }
    }

    @Test("P6-pin-02 amendment: retry B cannot overwrite delayed promotion A's typed failure")
    func promotionEpoch() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        _ = try fixture.working(initial, key)
        let fail = Mutex(true)
        let live = DownloadPromotionFilesystem.live
        let store = fixture.store(promotion: .init(
            exists: live.exists, size: live.size, fullSyncSource: live.fullSyncSource,
            renameReplacing: { source, destination in
                if fail.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
                try live.renameReplacing(source, destination)
            }, syncParentDirectory: live.syncParentDirectory))
        let a = store.submitValidatedPromotion(for: key, terminalStatus: .complete)
        guard case .accepted(let ticketA) = a else { Issue.record("A rejected"); return }
        guard case .failed(.artifact) = await store.resolveArtifact(ticketA, deadline: .after(30)) else { Issue.record("A did not fail"); return }
        fail.withLock { $0 = false }
        let b = store.submitValidatedPromotion(for: key, terminalStatus: .complete)
        guard case .accepted(let ticketB) = b else { Issue.record("B rejected"); return }
        #expect(ticketA.sequence != ticketB.sequence)
        #expect(ticketA.intentID == ticketB.intentID)
        #expect(await store.resolveArtifact(ticketB, deadline: .after(30)) == .completed)
        let resultA = await store.resolveValidatedPromotion(a, deadline: .after(30))
        if case .renameFailed = resultA {} else { Issue.record("A inherited B's outcome: \(resultA)") }
        #expect(await store.resolveValidatedPromotion(b, deadline: .after(30)) == .promoted(key, bytes: 3, status: .complete))

    }

    @Test("P6-pin-02 amendment: checkpoint retry B cannot overwrite delayed A")
    func checkpointEpoch() async throws {
        let fixture = try P6Fixture()
        let initial = fixture.store()
        let key = try fixture.seed(initial)
        _ = try fixture.working(initial, key)
        let fail = Mutex(true)
        let store = fixture.store(index: .init { data, url in
            if fail.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
            try DownloadIndexFileCommitter().commit(data, to: url)
        })
        let a = store.submitStaticRangeCheckpointReset(for: key)
        guard case .accepted(let ticketA) = a else { Issue.record("A rejected"); return }
        guard case .failed(.persistence) = await store.resolveArtifact(ticketA, deadline: .after(30)) else { Issue.record("A did not fail"); return }
        fail.withLock { $0 = false }
        let ticketB = try #require(store.recoverArtifactTicketsForP6Testing().first { $0.intentID == ticketA.intentID })
        let b = DownloadStore.AttemptStaticCheckpointSubmission.accepted(ticket: ticketB)
        #expect(ticketA.intentID == ticketB.intentID)
        #expect(ticketA.sequence != ticketB.sequence)
        #expect(await store.resolveArtifact(ticketB, deadline: .after(30)) == .completed)
        let resultA = await store.resolveStaticCheckpoint(a, deadline: .after(30))
        if case .persistenceFailed = resultA {} else { Issue.record("A inherited B's outcome: \(resultA)") }
        #expect(await store.resolveStaticCheckpoint(b, deadline: .after(30)) == .unchanged(bytes: 3))

    }
}

// MARK: - StagingNamePlaybackProbeTests

/// Field report (1.8.0 build 1667): every foreground finalize probed the body under its attempt
/// staging name (`.attempt-stage-v1-<hash>.stage`, #425). AVFoundation picks a local file's format
/// from its extension, so the first probe always failed with -11828 and the row only reached
/// complete through the follow-up revalidation of the stable path. The probe now forces the
/// stable container's MIME type. This drives the REAL AVFoundation probe, not an injected one.
@Suite(.serialized)
struct StagingNamePlaybackProbeTests {
    private func stagedCopy() throws -> (URL, URL) {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/P7/embedded-tx3g.mp4")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".attempt-stage-v1-\(UUID().uuidString).stage")
        try FileManager.default.copyItem(at: fixture, to: staged)
        return (directory, staged)
    }

    @Test func stagedMP4PlaysWhenTheContainerIsKnown() async throws {
        let (directory, staged) = try stagedCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = await BackgroundDownloadSession.validateLocalPlaybackUsingAVFoundation(
            staged, containerExtension: "mp4", timeoutSecondsOverride: 15)
        #expect(result.played, "reason=\(result.reason) detail=\(result.detail ?? "-")")
    }

    /// Characterizes the bug the fix removes: without the container the staged name cannot open.
    @Test func stagedMP4WithoutContainerFailsToOpen() async throws {
        let (directory, staged) = try stagedCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = await BackgroundDownloadSession.validateLocalPlaybackUsingAVFoundation(
            staged, containerExtension: nil, timeoutSecondsOverride: 5)
        #expect(!result.played)
    }
}
#endif
