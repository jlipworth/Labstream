import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

@Suite(.downloadTestFiles)
struct DownloadStorePersistenceTests {
    /// B15: init reads and classifies the index; load() must decode those same bytes. A second
    /// read that fails transiently previously admitted an empty store as `.current`, and the next
    /// mutation replaced the real index with a snapshot holding only the new row.
    @Test func loadDecodesTheStartupBytesSoATransientSecondReadCannotEmptyTheIndex() throws {
        try withTemporaryDirectory { directory in
            let existingID = DownloadAttemptID.generated()
            let existing = DownloadRecord(
                ratingKey: "existing", attemptID: existingID, title: "Existing",
                localURL: directory.appendingPathComponent("existing.mp4"), status: .complete,
                metadata: OfflineMetadata(ratingKey: "existing", title: "Existing", type: "movie"))
            let seed = DownloadTestFiles.store(baseDirectory: directory)
            #expect(seed.createAttemptOwnedRecord(existing, attemptID: existingID)
                == .committed(DownloadAttemptKey(ratingKey: "existing", attemptID: existingID)))

            let reads = Mutex(0)
            let flaky = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init(
                    read: { url in
                        let count = reads.withLock { value in value += 1; return value }
                        guard count == 1 else { throw CocoaError(.fileReadUnknown) }
                        return try Data(contentsOf: url)
                    },
                    atomicWrite: { data, url in try data.write(to: url, options: .atomic) }))

            #expect(reads.withLock { $0 } == 1)
            #expect(flaky.startupIndexProbe == .current)
            #expect(flaky.record(for: "existing")?.status == .complete)

            let newID = DownloadAttemptID.generated()
            let added = DownloadRecord(
                ratingKey: "added", attemptID: newID, title: "Added",
                localURL: directory.appendingPathComponent("added.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "added", title: "Added", type: "movie"))
            #expect(flaky.createAttemptOwnedRecord(added, attemptID: newID)
                == .committed(DownloadAttemptKey(ratingKey: "added", attemptID: newID)))
            let reopened = DownloadTestFiles.store(baseDirectory: directory)
            #expect(reopened.record(for: "existing") != nil)
            #expect(reopened.record(for: "added") != nil)
        }
    }

    @Test func seasonPlanNewRowsAndExactRetriesCommitInOneSnapshot() throws {
        try withTemporaryDirectory { directory in
            let retryID = DownloadAttemptID.generated()
            let retryKey = DownloadAttemptKey(ratingKey: "episode-retry", attemptID: retryID)
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let failed = DownloadRecord(
                ratingKey: retryKey.ratingKey, attemptID: retryID, title: "Retry",
                localURL: directory.appendingPathComponent("retry.mp4"), status: .failed,
                metadata: OfflineMetadata(ratingKey: retryKey.ratingKey, title: "Retry", type: "episode"))
            #expect(store.createAttemptOwnedRecord(failed, attemptID: retryID) == .committed(retryKey))
            let inserted = ["episode-new-1", "episode-new-2"].map { key in
                DownloadRecord(
                    ratingKey: key, attemptID: .generated(), title: key,
                    localURL: directory.appendingPathComponent("\(key).mp4"), status: .queued,
                    metadata: OfflineMetadata(ratingKey: key, title: key, type: "episode",
                                              seasonPlannerPendingAdmission: true))
            }

            #expect(store.applySeasonPlanAtomically(
                newRecords: inserted, retryAttempts: [retryKey]) == .applied(inserted: 2, retried: 1))
            let restored = DownloadTestFiles.store(baseDirectory: directory)
            for record in inserted {
                let row = try #require(restored.record(for: record.ratingKey))
                #expect(row.status == .queued)
                #expect(row.lifecycle == .planned)
                #expect(row.admissionIntent == .seasonPlanned)
                #expect(row.metadata?.seasonPlannerPendingAdmission == nil)
            }
            #expect(restored.record(for: retryKey.ratingKey)?.lifecycle == .failed)
            #expect(restored.record(for: retryKey.ratingKey)?.admissionIntent == .retryRequested)
        }
    }

    @Test func seasonPlanStaleRetryRejectsEveryMutation() throws {
        try withTemporaryDirectory { directory in
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let inserted = DownloadRecord(
                ratingKey: "episode-new", attemptID: .generated(), title: "New",
                localURL: directory.appendingPathComponent("new.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "episode-new", title: "New", type: "episode",
                                          seasonPlannerPendingAdmission: true))
            let stale = DownloadAttemptKey(ratingKey: "episode-retry", attemptID: .generated())

            #expect(store.applySeasonPlanAtomically(
                newRecords: [inserted], retryAttempts: [stale]) == .staleInput)
            #expect(store.records.isEmpty)
        }
    }

    @Test func seasonPlanPostReplaceFailurePublishesTheExactDurableCandidate() throws {
        try withTemporaryDirectory { directory in
            let writes = PostReplaceFailureHarness()
            let store = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) })
            let inserted = DownloadRecord(
                ratingKey: "episode-ambiguous", attemptID: .generated(), title: "Ambiguous",
                localURL: directory.appendingPathComponent("ambiguous.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "episode-ambiguous", title: "Ambiguous",
                                          type: "episode", seasonPlannerPendingAdmission: true))

            #expect(store.applySeasonPlanAtomically(
                newRecords: [inserted], retryAttempts: []) == .applied(inserted: 1, retried: 0))
            #expect(store.record(for: inserted.ratingKey) != nil)
            #expect(DownloadTestFiles.store(baseDirectory: directory).record(for: inserted.ratingKey) != nil)
        }
    }

    /// The failure compensation runs off-lock: the withdrawn plan must remove inserted rows and
    /// restore the retry row's prior admission flag, in memory and in durable authority.
    @Test func seasonPlanPersistenceFailureRestoresRetryRowAndRemovesInsertedRow() throws {
        try withTemporaryDirectory { directory in
            let retryID = DownloadAttemptID.generated()
            let retryKey = DownloadAttemptKey(ratingKey: "episode-retry", attemptID: retryID)
            let seed = DownloadTestFiles.store(baseDirectory: directory)
            let failed = DownloadRecord(
                ratingKey: retryKey.ratingKey, attemptID: retryID, title: "Retry",
                localURL: directory.appendingPathComponent("retry.mp4"), status: .failed,
                metadata: OfflineMetadata(ratingKey: retryKey.ratingKey, title: "Retry", type: "episode"))
            #expect(seed.createAttemptOwnedRecord(failed, attemptID: retryID) == .committed(retryKey))

            let store = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
            let inserted = DownloadRecord(
                ratingKey: "episode-new", attemptID: .generated(), title: "New",
                localURL: directory.appendingPathComponent("new.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "episode-new", title: "New", type: "episode",
                                          seasonPlannerPendingAdmission: true))

            #expect(store.applySeasonPlanAtomically(
                newRecords: [inserted], retryAttempts: [retryKey]) == .persistenceFailed)
            #expect(store.record(for: inserted.ratingKey) == nil)
            let retryRow = try #require(store.record(for: retryKey.ratingKey))
            #expect(retryRow.status == .failed)
            #expect(retryRow.metadata?.seasonPlannerPendingAdmission == nil)
            #expect(retryRow.admissionIntent == nil, "rollback withdraws the plan's retry request")

            let restored = DownloadTestFiles.store(baseDirectory: directory)
            #expect(restored.record(for: inserted.ratingKey) == nil)
            #expect(restored.record(for: retryKey.ratingKey)?.metadata?.seasonPlannerPendingAdmission == nil)
        }
    }

    /// The store lock must be free while the season plan awaits durability: readers see the plan
    /// atomically the moment it is submitted, and reads complete while the index write is stuck.
    @Test func seasonPlanDurabilityWaitDoesNotHoldTheStoreLock() async throws {
        try await withTemporaryDirectory { directory in
            let writes = FirstBlockingAtomicWriteHarness()
            let store = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) })
            let inserted = DownloadRecord(
                ratingKey: "episode-blocked", attemptID: .generated(), title: "Blocked",
                localURL: directory.appendingPathComponent("blocked.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "episode-blocked", title: "Blocked",
                                          type: "episode", seasonPlannerPendingAdmission: true))
            let applyReturned = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                _ = store.applySeasonPlanAtomically(newRecords: [inserted], retryAttempts: [])
                applyReturned.signal()
            }
            #expect(await waitForSignal(writes.started, timeout: 5))

            let readCompleted = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                #expect(store.record(for: inserted.ratingKey)?.status == .queued)
                readCompleted.signal()
            }
            #expect(await waitForSignal(readCompleted, timeout: 5))
            // The apply is still parked on the blocked write, not returned early.
            #expect(await waitForSignal(applyReturned, timeout: 0) == false)

            writes.release.signal()
            #expect(await waitForSignal(applyReturned, timeout: 5))
            #expect(DownloadTestFiles.store(baseDirectory: directory)
                .record(for: inserted.ratingKey)?.status == .queued)
        }
    }

    @Test func mutationDoesNotReturnBeforeAtomicWriteAttemptFinishes() async throws {
        let directory = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("download-store-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)


        let writeStarted = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let mutationReturned = DispatchSemaphore(value: 0)
        let store = DownloadTestFiles.store(
            baseDirectory: directory,
            indexPersistence: .init { data, url in
                writeStarted.signal()
                releaseWrite.wait()
                try data.write(to: url, options: .atomic)
            }
        )
        let record = makeRecord(
            ratingKey: "plex:blocked",
            title: "Blocked Write",
            directory: directory,
            bytes: 10
        )

        DispatchQueue.global(qos: .utility).async {
            store.upsert(record)
            mutationReturned.signal()
        }

        #expect(await waitForSignal(writeStarted, timeout: 30))
        #expect(!(await waitForSignal(mutationReturned, timeout: 0.02)))
        releaseWrite.signal()
        #expect(await waitForSignal(mutationReturned, timeout: 30))
    }

    @Test func freshStoreRestoresWriterBackedIndexAtCurrentSchema() throws {
        try withTemporaryDirectory { directory in
            let record = makeRecord(
                ratingKey: "plex:item-1",
                title: "First Item",
                directory: directory,
                bytes: 1_024
            )

            let store = DownloadTestFiles.store(baseDirectory: directory)
            store.upsert(record)

            let indexData = try Data(contentsOf: directory.appendingPathComponent("index.json"))
            let index = try #require(
                JSONSerialization.jsonObject(with: indexData) as? [String: Any]
            )
            #expect(index["schemaVersion"] as? Int == DownloadIndexCoding.currentSchemaVersion)

            let restored = DownloadTestFiles.store(baseDirectory: directory)
            let restoredRecord = try #require(
                restored.records.first { $0.ratingKey == record.ratingKey }
            )
            #expect(restored.records.count == 1)
            #expect(restoredRecord.title == record.title)
            #expect(restoredRecord.localURL == record.localURL)
            #expect(restoredRecord.bytes == record.bytes)
            #expect(restoredRecord.status == record.status)
            #expect(restoredRecord.metadata == record.metadata)
        }
    }

    /// DownloadsCleanup C1 and B30 start from the same failed deletion intent.
    /// A user retry submits a new snapshot. A lifecycle flush re-registers the
    /// worker against the pending in-memory intent. Neither has a durable proof.
    @Test(arguments: [false, true])
    func fullVolumeDeleteKeepsTheDiskIndexAndBodyConsistent(explicitRecovery: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let key = DownloadAttemptKey(ratingKey: "plex:full-delete", attemptID: .init(uuid: UUID()))
            var record = makeRecord(ratingKey: key.ratingKey, title: "Delete", directory: directory, bytes: 4)
            record.status = .complete
            record.progress = 1
            try Data([1, 2, 3, 4]).write(to: record.localURL)
            let full = TestLockedBox(false)
            let store = DownloadTestFiles.store(baseDirectory: directory, indexPersistence: .init { data, url in
                if full.value { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
            try #require(await store.createAttemptOwnedRecordAsync(record, attemptID: key.attemptID) == .committed(key))
            try #require(store.record(for: key)?.status == .complete)
            let index = directory.appendingPathComponent("index.json")
            let original = try Data(contentsOf: index)
            full.withValue { $0 = true }
            guard case .persistenceFailed = await store.resolveRowDeletion(store.submitRemove(for: key)) else {
                Issue.record("the first deletion must reach the injected write failure")
                return
            }
            try #require(FileManager.default.fileExists(atPath: record.localURL.path))
            try #require(try Data(contentsOf: index) == original)
            if explicitRecovery {
                let boundary = store.currentArtifactLifecycleWatermark()
                let result = await store.flushLifecycleAndPersistence(
                    through: store.currentPersistenceTicket(), artifactWatermark: boundary, timeout: 30)
                guard case .failed = result else {
                    Issue.record("recovery must still report the blocked index write, got \(result)")
                    return
                }
                try #require(try Data(contentsOf: index) == original)
                withKnownIssue("C1 (#479) recovery unlinks a body still referenced by the on-disk index") {
                    #expect(FileManager.default.fileExists(atPath: record.localURL.path))
                }
            } else {
                let result = await store.resolveRowDeletion(store.submitRemove(for: key))
                withKnownIssue("B30 (#393) a second Delete cannot reclaim space on a full volume") {
                    #expect(result == .removed(key) && !FileManager.default.fileExists(atPath: record.localURL.path))
                }
            }
            // The same operation completes as soon as the index can commit.
            full.withValue { $0 = false }
            #expect(await store.resolveRowDeletion(store.submitRemove(for: key)) == .removed(key))
            #expect(store.record(for: key) == nil)
            #expect(!FileManager.default.fileExists(atPath: record.localURL.path))
        }
    }

    @Test func rowDeletionPreparedFailurePreservesRowAndFileThenExactRetryRemovesBoth() throws {
        try withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:row-delete-prepared", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Delete", directory: directory,
                                    bytes: 4, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Delete", type: "movie"))
            try Data([1, 2, 3, 4]).write(to: record.localURL)
            let writes = SelectedAtomicWriteFailureHarness(failingAttempts: [2])
            let store = DownloadTestFiles.store(baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) })
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            guard case .persistenceFailed = store.remove(for: key) else {
                Issue.record("expected prepared deletion persistence failure"); return
            }
            #expect(store.record(for: key) != nil)
            #expect(FileManager.default.fileExists(atPath: record.localURL.path))
            #expect(store.remove(for: key) == .applied)
            #expect(store.record(for: key) == nil)
            #expect(!FileManager.default.fileExists(atPath: record.localURL.path))
        }
    }

    @Test(arguments: [false, true])
    func joinedRowDeletionWaitersReceiveSameOutcome(deleteFails: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(
                ratingKey: "plex:row-delete-joined-\(deleteFails ? "failure" : "success")",
                attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Joined", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Joined", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let blocker = BlockingFailOnceArtifactDelete(
                path: record.localURL.path, shouldFail: deleteFails)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in try blocker.remove(url, fm: fm) },
                fileExists: live.fileExists))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let first = store.submitRemove(for: key)
            #expect(await waitForSignal(blocker.started, timeout: 30))
            let second = store.submitRemove(for: key)
            guard case .accepted(let firstTicket) = first,
                  case .accepted(let secondTicket) = second else {
                blocker.release.signal(); Issue.record("expected joined deletion tickets"); return
            }
            #expect(firstTicket == secondTicket)
            blocker.release.signal()
            async let a = store.resolveRowDeletion(first)
            async let b = store.resolveRowDeletion(second)
            let outcomes = await [a, b]
            if deleteFails {
                #expect(outcomes == [
                    .cleanupFailed(key, cleanupFailureCount: 1),
                    .cleanupFailed(key, cleanupFailureCount: 1),
                ])
                #expect(store.record(for: key) != nil)
            } else {
                #expect(outcomes == [.removed(key), .removed(key)])
            }
        }
    }

    @Test func rowDeletionRetryEpochDoesNotOverwriteUnresolvedFailure() async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:row-delete-retry-epoch", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Retry epoch",
                                    directory: directory, bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Retry epoch", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let blocker = BlockingFailOnceArtifactDelete(path: record.localURL.path)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in try blocker.remove(url, fm: fm) },
                fileExists: live.fileExists))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let failedAttempt = store.submitRemove(for: key)
            #expect(await waitForSignal(blocker.started, timeout: 30))
            let failedBoundary = store.currentArtifactLifecycleWatermark()
            blocker.release.signal()
            guard case .failed(.artifact) = store.resolveArtifactSynchronouslyForTests(
                through: failedBoundary) else {
                Issue.record("expected first lifecycle attempt to fail"); return
            }

            let retryAttempt = store.submitRemove(for: key)
            guard case .accepted(let failedTicket) = failedAttempt,
                  case .accepted(let retryTicket) = retryAttempt else {
                Issue.record("expected both lifecycle attempts"); return
            }
            #expect(failedTicket.intentID == retryTicket.intentID)
            #expect(failedTicket.preparedRevision != retryTicket.preparedRevision)

            // Resolve in reverse epoch order: success B must not overwrite unresolved failure A.
            #expect(await store.resolveRowDeletion(retryAttempt) == .removed(key))
            #expect(await store.resolveRowDeletion(failedAttempt)
                == .cleanupFailed(key, cleanupFailureCount: 1))
        }
    }

    /// A shared stable path is excluded from deletion. Once selected, the
    /// reservation must also block a different key from adopting it mid-unlink.
    @Test(arguments: [false, true])
    func deletionRespectsOtherRowsAtTheSamePath(alreadyShared: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("shared.mp4")
            try Data([1, 2]).write(to: file)
            let blocker = BlockingArtifactDelete(path: file.path)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in
                    if alreadyShared { try live.removeItem(url, fm) }
                    else { try blocker.remove(url, fm: fm) }
                }, fileExists: live.fileExists))
            let a = DownloadAttemptKey(ratingKey: "plex:first", attemptID: .init(uuid: UUID()))
            let b = DownloadAttemptKey(ratingKey: "plex:second", attemptID: .init(uuid: UUID()))
            func row(_ key: DownloadAttemptKey) -> DownloadRecord {
                DownloadRecord(ratingKey: key.ratingKey, title: "Shared", localURL: file,
                               bytes: 2, progress: 1, status: .complete)
            }
            try #require(await store.createAttemptOwnedRecordAsync(row(a), attemptID: a.attemptID) == .committed(a))
            if alreadyShared {
                try #require(await store.createAttemptOwnedRecordAsync(row(b), attemptID: b.attemptID) == .committed(b))
            }
            let deletion = store.submitRemove(for: a)
            if !alreadyShared {
                defer { blocker.release.signal() }
                try #require(await waitForSignal(blocker.started, timeout: 30))
                #expect(await store.createAttemptOwnedRecordAsync(row(b), attemptID: b.attemptID)
                    == .rejectedOwnership(expectedPreviousOwner: nil, actualOwner: nil,
                                          reason: .artifactLifecyclePending))
            }
            #expect(await store.resolveRowDeletion(deletion) == .removed(a))
            #expect((store.record(for: b) != nil) == alreadyShared)
            #expect(FileManager.default.fileExists(atPath: file.path) == alreadyShared)
        }
    }

    @Test func pendingRowDeletionRejectsEveryArtifactSuccessorAndPathAdoption() async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:row-delete-terminal-barrier", attemptID: id)
            let metadata = OfflineMetadata(ratingKey: key.ratingKey, title: "Barrier", type: "movie",
                                           resumeMode: .staticByteRange)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Barrier", directory: directory,
                                    bytes: 1, metadata: metadata)
            try Data([1]).write(to: record.localURL)
            let blocker = BlockingArtifactDelete(path: record.localURL.path)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in try blocker.remove(url, fm: fm) },
                fileExists: live.fileExists))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let deletion = store.submitRemove(for: key)
            #expect(await waitForSignal(blocker.started, timeout: 30))
            let terminalWatermark = store.currentArtifactLifecycleWatermark()

            #expect(store.attemptWorkingFileLayout(for: key) == nil)
            #expect(store.attemptWorkingFileURL(for: key) == nil)
            #expect(store.submitResumeData(for: key, Data([2])) == .staleOrMissing)
            #expect(store.submitClearResumeData(for: key) == .staleOrMissing)
            let held = OfflineHeldRangeSegment(offset: 0, length: 1, relativePath: "late-held.body")
            #expect(store.submitHeldRangeSegment(for: key, segment: held) == .staleOrMissing)
            #expect(store.submitHeldRangeSegmentsRemoval(for: key, offsets: nil) == .staleOrMissing)
            #expect(store.takeHeldRangeSegments(for: key) == .staleOrMissing)
            #expect(store.submitStaticRangeCheckpointReset(for: key) == .staleOrMissing)
            #expect(store.submitMetadata(for: key) { $0.posterRelativePath = "late-poster.jpg" }
                == .staleOrMissing)
            let stable = directory.appendingPathComponent("late-side.jpg")
            let staging = try #require(store.attemptStagingURL(for: key, stableURL: stable))
            try Data([3]).write(to: staging)
            #expect(store.promoteAttemptStagingFile(for: key, stagingURL: staging, to: stable)
                == .staleOrMissingOwner)
            try? FileManager.default.removeItem(at: staging) // production promotion owns this defer

            #expect(store.currentArtifactLifecycleWatermark() == terminalWatermark)
            #expect(store.metadata(for: key.ratingKey)?.posterRelativePath == nil)
            #expect(!FileManager.default.fileExists(atPath: stable.path))
            blocker.release.signal()
            #expect(await store.resolveRowDeletion(deletion) == .removed(key))
        }
    }

    @Test(arguments: [false, true])
    func rowDeletionQueuedBehindResumePredecessorAdvancesAfterSuccessOrFailure(
        predecessorFails: Bool
    ) async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-behind-resume-\(predecessorFails)",
                                         attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Queued delete",
                                    directory: directory, bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Queued delete", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let blocker = BlockingArtifactWrite(shouldFail: predecessorFails)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: { data, url, fm in try blocker.write(data, url: url, fm: fm) },
                removeItem: live.removeItem, fileExists: live.fileExists,
                syncParentDirectory: live.syncParentDirectory))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let predecessor = store.submitResumeData(for: key, Data([4, 5]))
            #expect(await waitForSignal(blocker.started, timeout: 30))
            let deletion = store.submitRemove(for: key)
            guard case .accepted = deletion else {
                blocker.release.signal(); Issue.record("terminal deletion must queue"); return
            }
            let joinedDeletion = store.submitRemove(for: key)
            guard case .accepted(let firstDeletionTicket) = deletion,
                  case .accepted(let joinedDeletionTicket) = joinedDeletion else {
                blocker.release.signal(); Issue.record("repeat delete must join terminal tail"); return
            }
            #expect(firstDeletionTicket == joinedDeletionTicket)
            #expect(!store.ownsAttempt(key))
            #expect(store.submitResumeData(for: key, Data([6])) == .staleOrMissing)
            blocker.release.signal()
            async let firstOutcome = store.resolveRowDeletion(deletion)
            async let joinedOutcome = store.resolveRowDeletion(joinedDeletion)
            #expect(await [firstOutcome, joinedOutcome] == [.removed(key), .removed(key)])
            if predecessorFails {
                guard case .accepted(let ticket) = predecessor else { return }
                guard case .failed(.artifact) = await store.resolveArtifact(ticket, deadline: .after(30)) else {
                    Issue.record("expected predecessor artifact failure"); return
                }
            }
            #expect(store.record(for: key) == nil)
            // D3: the retired failed head (and the deleted row) are permanently abandoned —
            // their coordinator entries must not poison every later lifecycle boundary.
            #expect(store.resolveArtifactSynchronouslyForTests(
                through: store.currentArtifactLifecycleWatermark()) == .completed)
        }
    }

    @Test func failedNoChangeResumeClearBarrierDoesNotPoisonLaterBoundaries() throws {
        try withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:clear-noop-barrier", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Clear", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Clear", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let writes = SelectedAtomicWriteFailureHarness(failingAttempts: [2])
            let store = DownloadTestFiles.store(baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) })
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            // No resume blob exists, so the clear takes the no-change branch: a one-shot
            // persistence barrier under a random intentID that is never re-registered.
            guard case .persistenceFailed = store.clearResumeData(for: key) else {
                Issue.record("expected one-shot barrier persistence failure"); return
            }
            // D3: the abandoned one-shot failure must not poison every later boundary.
            #expect(store.resolveArtifactSynchronouslyForTests(
                through: store.currentArtifactLifecycleWatermark()) == .completed)
        }
    }

    @Test func rowDeletionDirectorySyncFailureRetainsIntentForRelaunch() throws {
        try withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-dir-sync", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Sync", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Sync", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact, removeItem: live.removeItem,
                fileExists: live.fileExists,
                syncParentDirectory: { _ in throw CocoaError(.fileWriteOutOfSpace) }))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            guard case .cleanupFailed = store.resolveRowDeletionSynchronously(
                store.submitRemove(for: key)) else {
                Issue.record("directory sync must fail deletion lifecycle"); return
            }
            #expect(store.record(for: key) != nil)
            #expect(!FileManager.default.fileExists(atPath: record.localURL.path))
            let relaunched = DownloadTestFiles.store(baseDirectory: directory)
            #expect(relaunched.resolveArtifactSynchronouslyForTests(
                through: relaunched.currentArtifactLifecycleWatermark()) == .completed)
            #expect(relaunched.record(for: key) == nil)
        }
    }

    @Test func rowDeletionTransitionFailureIsObservableAndRetryRestartsPredecessor() async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-transition-retry", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Transition",
                                    directory: directory, bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Transition", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let writes = SelectedAtomicWriteFailureHarness(failingAttempts: [4])
            let artifactWrite = BlockingFailOnceArtifactWrite()
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) },
                artifactFilesystem: .init(
                    writeAuthArtifact: { data, url, fm in
                        try artifactWrite.write(data, url: url, fm: fm)
                    }, removeItem: live.removeItem, fileExists: live.fileExists,
                    syncParentDirectory: live.syncParentDirectory))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            _ = store.submitResumeData(for: key, Data([8]))
            DownloadTestFiles.onCleanup { artifactWrite.release.signal() }
            try #require(await waitForSignal(artifactWrite.started, timeout: 10))
            let deletion = store.submitRemove(for: key)
            // Commit the deletion intent first, so the fourth write is always the head transition
            // and never a snapshot that coalesced with it.
            guard case .committed = await store.flushPersistence(timeout: 30) else {
                artifactWrite.release.signal()
                Issue.record("deletion intent must commit before the head fails"); return
            }
            artifactWrite.release.signal()
            let first = await store.resolveRowDeletion(deletion)
            guard case .persistenceFailed = first else {
                Issue.record("terminal waiter must observe failed head transition, got \(first)"); return
            }
            let retried = await store.resolveRowDeletion(store.submitRemove(for: key))
            #expect(retried == .removed(key))
            #expect(store.record(for: key) == nil)
        }
    }

    /// #734: a deletion submitted while the worker is still settling a failed head must run. The
    /// hook submits at the exact point where the head used to look active but was about to be
    /// released without rescheduling anything, so the deletion waited until its deadline.
    /// `transitionFails` is the Retry after a failed deletion; otherwise it is the first Delete.
    @Test(arguments: [true, false])
    func deletionSubmittedWhileFailedHeadSettlesStillRuns(transitionFails: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-settling-head-\(transitionFails)",
                                         attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Settling",
                                    directory: directory, bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Settling", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let writes = SelectedAtomicWriteFailureHarness(failingAttempts: transitionFails ? [4] : [])
            let artifactWrite = BlockingFailOnceArtifactWrite()
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) },
                artifactFilesystem: .init(
                    writeAuthArtifact: { data, url, fm in
                        try artifactWrite.write(data, url: url, fm: fm)
                    }, removeItem: live.removeItem, fileExists: live.fileExists,
                    syncParentDirectory: live.syncParentDirectory))
            let submitted = P6Acknowledgement<DownloadStore.RowDeletionSubmission>()
            store.failedArtifactHeadDidStayForTesting = { [weak store] failedKey in
                guard let store, failedKey == key else { return }
                store.failedArtifactHeadDidStayForTesting = nil
                submitted.signal(store.submitRemove(for: key))
            }
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            _ = store.submitResumeData(for: key, Data([8]))
            DownloadTestFiles.onCleanup { artifactWrite.release.signal() }
            try #require(await waitForSignal(artifactWrite.started, timeout: 10))
            let failing = transitionFails ? store.submitRemove(for: key) : nil
            let intents = await store.flushPersistence(timeout: 10)
            artifactWrite.release.signal()
            guard case .committed = intents else {
                Issue.record("intents must commit before the head fails, got \(intents)"); return
            }
            if let failing {
                let first = await store.resolveRowDeletion(failing)
                guard case .persistenceFailed = first else {
                    Issue.record("expected the failed transition, got \(first)"); return
                }
            }
            let settling = try #require(await submitted.wait(seconds: 10))
            guard case .accepted = settling else {
                Issue.record("deletion must be accepted, got \(settling)"); return
            }
            let result = await store.resolveRowDeletion(settling, deadline: .after(10))
            #expect(result == .removed(key))
            #expect(store.record(for: key) == nil)
            #expect(store.artifactEntryCountsForP6Testing.live == 0)
        }
    }

    @Test(arguments: [false, true])
    func rowDeletionQueuedBehindHeldPredecessorAdvances(predecessorFails: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-behind-held-\(predecessorFails)",
                                         attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Held", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Held", type: "movie"))
            try Data([1]).write(to: record.localURL)
            let heldURL = directory.appendingPathComponent("queued-held.body")
            try Data([2]).write(to: heldURL)
            let blocker = BlockingFailOnceArtifactDelete(path: heldURL.path,
                                                         shouldFail: predecessorFails)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in try blocker.remove(url, fm: fm) },
                fileExists: live.fileExists, syncParentDirectory: live.syncParentDirectory))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let segment = OfflineHeldRangeSegment(offset: 0, length: 1,
                                                  relativePath: heldURL.lastPathComponent)
            guard case .accepted(let heldSeed1) = store.submitHeldRangeSegment(for: key, segment: segment) else { return }
            #expect(await store.resolveArtifact(heldSeed1.ticket, deadline: .after(30)) == .completed)
            _ = store.submitHeldRangeSegmentsRemoval(for: key, offsets: nil)
            #expect(await waitForSignal(blocker.started, timeout: 30))
            let deletion = store.submitRemove(for: key)
            blocker.release.signal()
            #expect(await store.resolveRowDeletion(deletion) == .removed(key))
        }
    }

    @Test func heldBodyDirectorySyncFailureRetainsIntentForRelaunch() async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:held-dir-sync", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Held sync", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Held sync", type: "movie"))
            let heldURL = directory.appendingPathComponent("held-dir-sync.body")
            try Data([1]).write(to: heldURL)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact, removeItem: live.removeItem,
                fileExists: live.fileExists,
                syncParentDirectory: { _ in throw CocoaError(.fileWriteOutOfSpace) }))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            let segment = OfflineHeldRangeSegment(offset: 0, length: 1,
                                                  relativePath: heldURL.lastPathComponent)
            guard case .accepted(let heldSeed2) = store.submitHeldRangeSegment(for: key, segment: segment) else { return }
            #expect(await store.resolveArtifact(heldSeed2.ticket, deadline: .after(30)) == .completed)
            _ = store.submitHeldRangeSegmentsRemoval(for: key, offsets: nil)
            guard case .failed(.artifact) = store.resolveArtifactSynchronouslyForTests(
                through: store.currentArtifactLifecycleWatermark()) else {
                Issue.record("held deletion must fail closed on directory sync"); return
            }
            #expect(store.deferredHeldRangeBodyDeletionRelativePaths(for: key) == [heldURL.lastPathComponent])
            let relaunched = DownloadTestFiles.store(baseDirectory: directory)
            #expect(relaunched.resolveArtifactSynchronouslyForTests(
                through: relaunched.currentArtifactLifecycleWatermark()) == .completed)
            #expect(relaunched.deferredHeldRangeBodyDeletionRelativePaths(for: key) == [])
        }
    }

    @Test(arguments: [false, true])
    func rowDeletionQueuedBehindStaticPredecessorAdvances(predecessorFails: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:delete-behind-static-\(predecessorFails)",
                                         attemptID: id)
            var record = makeRecord(ratingKey: key.ratingKey, title: "Static", directory: directory,
                                    bytes: 1, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Static", type: "movie",
                                        resumeMode: .staticByteRange))
            record.status = .complete; record.progress = 1
            try Data([1]).write(to: record.localURL)
            let copy = BlockingCheckpointCopy(shouldFail: predecessorFails)
            let liveCheckpoint = DownloadStaticCheckpointFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, checkpointFilesystem: .init(
                exists: liveCheckpoint.exists, size: liveCheckpoint.size,
                durableCopy: { source, destination, temporary in
                    try copy.copy(source, destination, temporary)
                }))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            _ = store.submitStaticRangeCheckpointReset(for: key)
            #expect(await waitForSignal(copy.started, timeout: 30))
            let deletion = store.submitRemove(for: key)
            copy.release.signal()
            #expect(await store.resolveRowDeletion(deletion) == .removed(key))
        }
    }

    @Test func rowDeletionFailureRetainsDurableIntentAndRelaunchRetries() throws {
        try withTemporaryDirectory { directory in
            let id = DownloadAttemptID(uuid: UUID())
            let key = DownloadAttemptKey(ratingKey: "plex:row-delete-retry", attemptID: id)
            let record = makeRecord(ratingKey: key.ratingKey, title: "Delete", directory: directory,
                                    bytes: 2, metadata: OfflineMetadata(
                                        ratingKey: key.ratingKey, title: "Delete", type: "movie"))
            try Data([5, 6]).write(to: record.localURL)
            let deletes = FailOneLegacyResetDelete(name: record.localURL.lastPathComponent)
            let live = DownloadArtifactFilesystem.live
            let store = DownloadTestFiles.store(baseDirectory: directory, artifactFilesystem: .init(
                writeAuthArtifact: live.writeAuthArtifact,
                removeItem: { url, fm in try deletes.remove(url, fm: fm) },
                fileExists: live.fileExists))
            #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
            guard case .persistenceFailed = store.remove(for: key) else {
                Issue.record("expected artifact failure mapping"); return
            }
            #expect(store.record(for: key) != nil)
            #expect(FileManager.default.fileExists(atPath: record.localURL.path))
            let relaunched = DownloadTestFiles.store(baseDirectory: directory)
            #expect(relaunched.resolveArtifactSynchronouslyForTests(
                through: relaunched.currentArtifactLifecycleWatermark()) == .completed)
            #expect(relaunched.record(for: key) == nil)
            #expect(!FileManager.default.fileExists(atPath: record.localURL.path))
        }
    }

    @Test func newAttemptRecordWritesMatchingTopLevelAndNestedShadow() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:new-v3"
            let id = DownloadAttemptID(uuid: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!)
            let record = makeRecord(
                ratingKey: ratingKey,
                title: "New v3",
                directory: directory,
                bytes: 0,
                metadata: OfflineMetadata(ratingKey: ratingKey, title: "New v3", type: "movie")
            )
            #expect(DownloadTestFiles.store(baseDirectory: directory)
                .createAttemptOwnedRecord(record, attemptID: id)
                == .committed(DownloadAttemptKey(ratingKey: ratingKey, attemptID: id)))
            let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rows = try #require(object["rows"] as? [[String: Any]])
            let row = try #require(rows.first)
            let metadata = try #require(row["metadata"] as? [String: Any])
            #expect(row["attemptID"] as? String == id.rawValue)
            #expect(metadata["downloadAttemptID"] as? String == id.rawValue)
        }
    }

    @Test func attemptOwnedRecordReplacementIsExactCompareAndSwap() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:cas"
            let first = DownloadAttemptID(rawValue: "attempt-A")!
            let second = DownloadAttemptID(rawValue: "attempt-B")!
            let stale = DownloadAttemptID(rawValue: "attempt-stale")!
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let record = makeRecord(
                ratingKey: ratingKey, title: "CAS", directory: directory, bytes: 0,
                metadata: OfflineMetadata(ratingKey: ratingKey, title: "CAS", type: "movie"))

            #expect(store.createAttemptOwnedRecord(record, attemptID: first)
                == .committed(DownloadAttemptKey(ratingKey: ratingKey, attemptID: first)))
            // Same-ID replay is the persistence-retry path and remains idempotent.
            #expect(store.createAttemptOwnedRecord(record, attemptID: first)
                == .committed(DownloadAttemptKey(ratingKey: ratingKey, attemptID: first)))
            #expect(store.createAttemptOwnedRecord(record, attemptID: second, replacing: first)
                == .committed(DownloadAttemptKey(ratingKey: ratingKey, attemptID: second)))

            #expect(store.createAttemptOwnedRecord(record, attemptID: stale, replacing: first)
                == .rejectedOwnership(
                    expectedPreviousOwner: DownloadAttemptKey(ratingKey: ratingKey, attemptID: first),
                    actualOwner: DownloadAttemptKey(ratingKey: ratingKey, attemptID: second),
                    reason: .ownerMismatch))
            #expect(store.record(for: ratingKey)?.attemptID == second)
        }
    }

    @Test func replacementAttemptRetiresEveryPredecessorSideAsset() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:side-source-replacement"
            let attemptA = DownloadAttemptID(rawValue: "attempt-A")!
            let attemptB = DownloadAttemptID(rawValue: "attempt-B")!
            let paths = [
                "poster.jpg", "plex.bif", "emby.bif", "trickplay.m3u8", "tile.jpg",
                "chapter.jpg", "subtitle.srt",
            ]
            for path in paths {
                try Data([0x1]).write(to: directory.appendingPathComponent(path))
            }
            let subtitles = [OfflineTextSubtitleTrack(
                id: 1, displayName: "English", codec: "srt", relativePath: "subtitle.srt")]
            let metadataA = OfflineMetadata(
                ratingKey: ratingKey, title: "Source A", type: "movie", sourcePartID: 10,
                posterRelativePath: "poster.jpg", plexBIFRelativePath: "plex.bif",
                embyBIFRelativePath: "emby.bif",
                jellyfinTrickPlayPlaylistRelativePath: "trickplay.m3u8",
                jellyfinTrickPlayTileRelativePaths: ["tile.jpg"],
                chapterImageRelativePaths: [0: "chapter.jpg"],
                offlineTextSubtitles: subtitles, backendKind: .plex)
            let destination = directory.appendingPathComponent("movie.mp4")
            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptA, title: "Source A",
                               localURL: destination, status: .queued, metadata: metadataA),
                attemptID: attemptA) == .committed(
                    DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptA)))
            #expect(store.metadata(for: ratingKey)?.sideAssetBundleOwner?.attemptID
                == attemptA.rawValue)

            let metadataB = OfflineMetadata(
                ratingKey: ratingKey, title: "Source B", type: "movie", sourcePartID: 20,
                backendKind: .plex)
            #expect(store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptB, title: "Source B",
                               localURL: destination, status: .queued, metadata: metadataB),
                attemptID: attemptB, replacing: attemptA) == .committed(
                    DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptB)))

            let replacement = try #require(store.metadata(for: ratingKey))
            #expect(!replacement.hasCachedSideAssets)
            #expect(replacement.sideAssetBundleOwner == nil)
            #expect(paths.allSatisfy {
                !FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent($0).path)
            })
        }
    }

    @Test func selectedSourceChangeWithinAttemptClearsAndRetiresBundle() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "jellyfin:source-change"
            let attempt = DownloadAttemptID(rawValue: "attempt-current")!
            let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)
            let poster = directory.appendingPathComponent("source-change.poster.jpg")
            try Data([0x1]).write(to: poster)
            let metadata = OfflineMetadata(
                ratingKey: ratingKey, title: "Source A", type: "movie",
                posterRelativePath: poster.lastPathComponent, backendKind: .jellyfin,
                mediaSourceID: "source-a")
            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attempt, title: "Source A",
                               localURL: directory.appendingPathComponent("source-change.mp4"),
                               status: .queued, metadata: metadata),
                attemptID: attempt) == .committed(key))

            #expect(store.updateMetadata(for: key) { $0.mediaSourceID = "source-b" } == .applied)

            let changed = try #require(store.metadata(for: ratingKey))
            #expect(changed.mediaSourceID == "source-b")
            #expect(!changed.hasCachedSideAssets)
            #expect(changed.sideAssetBundleOwner == nil)
            #expect(!FileManager.default.fileExists(atPath: poster.path))
        }
    }

    @Test func delayedOldSourceSideAssetCannotPublishAfterSameAttemptRenegotiation() async throws {
        let directory = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("side-source-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let ratingKey = "jellyfin:source-race"
        let attempt = DownloadAttemptID(rawValue: "attempt-current")!
        let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)
        let store = DownloadTestFiles.store(baseDirectory: directory)
        let metadata = OfflineMetadata(
            ratingKey: ratingKey, title: "Source A", type: "movie",
            backendKind: .jellyfin, mediaSourceID: "source-a")
        #expect(store.createAttemptOwnedRecord(
            DownloadRecord(ratingKey: ratingKey, attemptID: attempt, title: "Source A",
                           localURL: directory.appendingPathComponent("source-race.mp4"),
                           status: .queued, metadata: metadata),
            attemptID: attempt) == .committed(key))
        let capturedSource = try #require(store.sideAssetSourceIdentity(for: key))
        let destination = store.posterDestinationURL(ratingKey: ratingKey)
        let staging = try #require(store.attemptStagingURL(for: key, stableURL: destination))
        let releaseOldFetch = DispatchSemaphore(value: 0)
        let oldFetchFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .utility).async {
            releaseOldFetch.wait()
            try? Data([0xA]).write(to: staging)
            _ = store.promoteSideAssetStagingFile(
                for: key, expectedSource: capturedSource,
                stagingURL: staging, to: destination)
            _ = store.updateMetadata(for: key, expectedSideAssetSource: capturedSource) {
                $0.posterRelativePath = destination.lastPathComponent
            }
            oldFetchFinished.signal()
        }

        #expect(store.updateMetadata(for: key) { $0.mediaSourceID = "source-b" } == .applied)
        releaseOldFetch.signal()
        #expect(await waitForSignal(oldFetchFinished, timeout: 30))

        #expect(store.metadata(for: ratingKey)?.mediaSourceID == "source-b")
        #expect(store.metadata(for: ratingKey)?.posterRelativePath == nil)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func delayedPlexOptimizeSideAssetCannotPublishAfterPreparedSourceChange() async throws {
        let directory = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("side-plex-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let ratingKey = "plex:optimize-source-race"
        let attempt = DownloadAttemptID(rawValue: "attempt-current")!
        let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)
        let store = DownloadTestFiles.store(baseDirectory: directory)
        let metadata = OfflineMetadata(
            ratingKey: ratingKey, title: "Original", type: "movie", sourcePartID: 10,
            backendKind: .plex, downloadLane: .optimize)
        #expect(store.createAttemptOwnedRecord(
            DownloadRecord(ratingKey: ratingKey, attemptID: attempt, title: "Original",
                           localURL: directory.appendingPathComponent("optimize-race.mp4"),
                           status: .queued, metadata: metadata),
            attemptID: attempt) == .committed(key))
        let capturedSource = try #require(store.sideAssetSourceIdentity(for: key))
        let destination = store.plexBIFDestinationURL(ratingKey: ratingKey)
        let staging = try #require(store.attemptStagingURL(for: key, stableURL: destination))
        let releaseOldFetch = DispatchSemaphore(value: 0)
        let oldFetchFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .utility).async {
            releaseOldFetch.wait()
            try? Data([0xB]).write(to: staging)
            _ = store.promoteSideAssetStagingFile(
                for: key, expectedSource: capturedSource,
                stagingURL: staging, to: destination)
            _ = store.updateMetadata(for: key, expectedSideAssetSource: capturedSource) {
                $0.plexBIFRelativePath = destination.lastPathComponent
            }
            oldFetchFinished.signal()
        }

        #expect(store.updateMetadata(for: key) {
            $0.sourcePartID = 20
            $0.serverPreparedVersion = true
        } == .applied)
        releaseOldFetch.signal()
        #expect(await waitForSignal(oldFetchFinished, timeout: 30))

        #expect(store.metadata(for: ratingKey)?.sourcePartID == 20)
        #expect(store.metadata(for: ratingKey)?.serverPreparedVersion == true)
        #expect(store.metadata(for: ratingKey)?.plexBIFRelativePath == nil)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func samePathSideAssetPromotionInvalidatesExactHydrationGeneration() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:hydration-generation"
            let attempt = DownloadAttemptID(rawValue: "attempt-current")!
            let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let metadata = OfflineMetadata(
                ratingKey: ratingKey, title: "Hydration", type: "movie", backendKind: .plex)
            #expect(store.createAttemptOwnedRecord(
                DownloadRecord(
                    ratingKey: ratingKey, attemptID: attempt, title: "Hydration",
                    localURL: directory.appendingPathComponent("hydration.mp4"),
                    status: .complete, metadata: metadata),
                attemptID: attempt) == .committed(key))
            let source = try #require(store.sideAssetSourceIdentity(for: key))
            let destination = store.plexBIFDestinationURL(ratingKey: ratingKey)

            func promote(_ bytes: Data) throws {
                let staging = try #require(store.attemptStagingURL(
                    for: key, stableURL: destination))
                try bytes.write(to: staging)
                #expect(store.promoteSideAssetStagingFile(
                    for: key, expectedSource: source,
                    stagingURL: staging, to: destination) == .promoted)
            }

            try promote(Data(repeating: 0xA, count: 8))
            #expect(store.updateMetadata(for: key, expectedSideAssetSource: source) {
                $0.plexBIFRelativePath = destination.lastPathComponent
            } == .applied)
            #expect(store.records.first?.sideAssetBytes == 8) // populate hydration cache

            try promote(Data(repeating: 0xB, count: 31)) // identical stable path
            #expect(store.records.first?.sideAssetBytes == 31)
        }
    }

    @Test func attemptOwnedRecordRejectsMissingExpectedAndUnownedExistingRows() throws {
        try withTemporaryDirectory { directory in
            let expected = DownloadAttemptID(rawValue: "attempt-expected")!
            let replacement = DownloadAttemptID(rawValue: "attempt-new")!
            let missingStore = DownloadTestFiles.store(baseDirectory: directory)
            let missingRecord = makeRecord(
                ratingKey: "plex:missing", title: "Missing", directory: directory, bytes: 0)
            #expect(missingStore.createAttemptOwnedRecord(
                missingRecord, attemptID: replacement, replacing: expected)
                == .rejectedOwnership(
                    expectedPreviousOwner: DownloadAttemptKey(
                        ratingKey: "plex:missing", attemptID: expected),
                    actualOwner: nil,
                    reason: .missingExpectedOwner))

            let unowned = makeRecord(
                ratingKey: "plex:unowned", title: "Unowned", directory: directory, bytes: 0)
            missingStore.upsert(unowned)
            #expect(missingStore.createAttemptOwnedRecord(unowned, attemptID: replacement)
                == .rejectedOwnership(
                    expectedPreviousOwner: nil,
                    actualOwner: nil,
                    reason: .ownerMismatch))
        }
    }

    @Test func failedAttemptCreateCanRetryOnlyWithSameOwner() throws {
        try withTemporaryDirectory { directory in
            let writes = AtomicWriteHarness(failFirstWrite: true)
            let store = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { data, url in try writes.write(data, to: url) })
            let ratingKey = "plex:retry-create"
            let attempt = DownloadAttemptID(rawValue: "attempt-retry")!
            let record = makeRecord(
                ratingKey: ratingKey, title: "Retry", directory: directory, bytes: 0)

            guard case .failed(let failedKey, _) = store.createAttemptOwnedRecord(
                record, attemptID: attempt) else {
                Issue.record("Expected injected first commit failure")
                return
            }
            #expect(failedKey == DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt))
            #expect(store.createAttemptOwnedRecord(record, attemptID: attempt)
                == .committed(DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)))
        }
    }

    @Test func staleAttemptCannotMutateOrRemoveReplacementAttempt() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:attempt-isolation"
            let attemptA = DownloadAttemptID(rawValue: "attempt-A")!
            let attemptB = DownloadAttemptID(rawValue: "attempt-B")!
            let keyA = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptA)
            let keyB = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptB)
            let metadata = OfflineMetadata(
                ratingKey: ratingKey, title: "Isolation", type: "movie", summary: "original")
            let record = makeRecord(
                ratingKey: ratingKey,
                title: "Isolation",
                directory: directory,
                bytes: 0,
                metadata: metadata)
            let store = DownloadTestFiles.store(baseDirectory: directory)

            #expect(store.createAttemptOwnedRecord(record, attemptID: attemptA) == .committed(keyA))
            #expect(store.createAttemptOwnedRecord(
                record, attemptID: attemptB, replacing: attemptA) == .committed(keyB))
            try Data(repeating: 0xB, count: 32).write(to: record.localURL)

            #expect(!store.ownsAttempt(keyA))
            #expect(store.ownsAttempt(keyB))
            #expect(store.record(for: keyA) == nil)
            #expect(store.record(for: keyB)?.attemptID == attemptB)

            #expect(store.setStatus(for: keyA, .complete) == .staleOrMissing)
            #expect(store.updateProgress(for: keyA, bytes: 9_999, progress: 1) == .staleOrMissing)
            #expect(store.updateMetadata(for: keyA) { $0.summary = "stale mutation" }
                == .staleOrMissing)
            #expect(store.remove(for: keyA) == .staleOrMissing)
            #expect(FileManager.default.fileExists(atPath: record.localURL.path))

            #expect(store.setStatus(for: keyB, .queued) == .applied)
            #expect(store.updateProgress(for: keyB, bytes: 16, progress: 0.5) == .applied)
            #expect(store.updateMetadata(for: keyB) { $0.summary = "current mutation" } == .applied)
            let current = try #require(store.record(for: keyB))
            #expect(current.status == .downloading)
            #expect(current.bytes == 16)
            #expect(current.progress == 0.5)
            #expect(current.metadata?.summary == "current mutation")
            #expect(current.metadata?.downloadAttemptID == attemptB.rawValue)

            #expect(store.remove(for: keyB) == .applied)
            #expect(store.record(for: ratingKey) == nil)
            #expect(!FileManager.default.fileExists(atPath: record.localURL.path))
        }
    }

    @Test func playSessionCompareClearRequiresExactAttemptAndExpectedValue() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "emby:compare-clear"
            let attemptA = DownloadAttemptID(rawValue: "attempt-A")!
            let attemptB = DownloadAttemptID(rawValue: "attempt-B")!
            let keyA = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptA)
            let keyB = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptB)
            var metadata = OfflineMetadata(
                ratingKey: ratingKey, title: "Compare clear", type: "movie")
            metadata.playSessionID = "session-A"
            let record = makeRecord(
                ratingKey: ratingKey,
                title: "Compare clear",
                directory: directory,
                bytes: 0,
                metadata: metadata)
            let store = DownloadTestFiles.store(baseDirectory: directory)

            #expect(store.createAttemptOwnedRecord(record, attemptID: attemptA) == .committed(keyA))
            #expect(store.clearPlaySessionID(
                for: keyA, expectedPlaySessionID: "other"
            ) == .expectedValueMismatch)
            #expect(store.metadata(for: ratingKey)?.playSessionID == "session-A")

            var replacement = record
            replacement.attemptID = attemptB
            replacement.metadata?.downloadAttemptID = attemptB.rawValue
            replacement.metadata?.playSessionID = "session-B"
            #expect(store.createAttemptOwnedRecord(
                replacement, attemptID: attemptB, replacing: attemptA
            ) == .committed(keyB))
            #expect(store.clearPlaySessionID(
                for: keyA, expectedPlaySessionID: "session-A"
            ) == .staleOrMissing)
            #expect(store.clearPlaySessionID(
                for: keyB, expectedPlaySessionID: "session-A"
            ) == .expectedValueMismatch)
            #expect(store.metadata(for: ratingKey)?.playSessionID == "session-B")
            #expect(store.clearPlaySessionID(
                for: keyB, expectedPlaySessionID: "session-B"
            ) == .cleared)
            #expect(store.clearPlaySessionID(
                for: keyB, expectedPlaySessionID: "session-B"
            ) == .alreadyAbsent)
        }
    }

    @Test func conditionalRemovalSerializesStablePathAgainstReplacementSeed() async throws {
        let directory = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("attempt-remove-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let ratingKey = "plex:remove-race"
        let attemptA = DownloadAttemptID(rawValue: "attempt-A")!
        let attemptB = DownloadAttemptID(rawValue: "attempt-B")!
        let keyA = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptA)
        let fileURL = directory.appendingPathComponent("remove-race.mp4")
        let fileManager = BlockingRemovalFileManager(blockedPath: fileURL.path)
        let store = DownloadTestFiles.store(baseDirectory: directory, fileManager: fileManager)
        let record = DownloadRecord(
            ratingKey: ratingKey,
            title: "Remove race",
            localURL: fileURL,
            status: .downloading,
            metadata: OfflineMetadata(ratingKey: ratingKey, title: "Remove race", type: "movie"))
        #expect(store.createAttemptOwnedRecord(record, attemptID: attemptA) == .committed(keyA))
        try Data(repeating: 0xA, count: 32).write(to: fileURL)

        let removeReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = store.remove(for: keyA)
            removeReturned.signal()
        }
        #expect(await waitForSignal(fileManager.removalStarted, timeout: 30))

        let replacementReturned = DispatchSemaphore(value: 0)
        let replacementResult = Mutex<DownloadStore.AttemptRecordCreateResult?>(nil)
        DispatchQueue.global(qos: .utility).async {
            let result = store.createAttemptOwnedRecord(
                record, attemptID: attemptB, replacing: attemptA)
            replacementResult.withLock { $0 = result }
            replacementReturned.signal()
        }
        // Off-lock deletion keeps the Store responsive, but its reservation must reject B rather
        // than allowing B to publish the same stable path under A's cleanup tail.
        #expect(await waitForSignal(replacementReturned, timeout: 30))
        #expect(replacementResult.withLock { $0 } == .rejectedOwnership(
            expectedPreviousOwner: keyA,
            actualOwner: keyA,
            reason: .artifactLifecyclePending))
        fileManager.allowRemoval.signal()
        #expect(await waitForSignal(removeReturned, timeout: 30))
        #expect(store.record(for: ratingKey) == nil)

        // After A is fully removed, a fresh B seed/write is safe from A's cleanup tail.
        let keyB = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptB)
        #expect(store.createAttemptOwnedRecord(record, attemptID: attemptB) == .committed(keyB))
        try Data(repeating: 0xB, count: 32).write(to: fileURL)
        #expect(store.ownsAttempt(keyB))
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func failedAtomicWriteIsRecoveredByLaterFullStateMutation() throws {
        try withTemporaryDirectory { directory in
            let writes = AtomicWriteHarness(failFirstWrite: true)
            let store = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { data, url in
                    try writes.write(data, to: url)
                }
            )

            store.upsert(makeRecord(
                ratingKey: "plex:item-1",
                title: "First Item",
                directory: directory,
                bytes: 100
            ))

            #expect(writes.attemptCount == 1)
            #expect(!FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("index.json").path
            ))

            store.upsert(makeRecord(
                ratingKey: "plex:item-2",
                title: "Second Item",
                directory: directory,
                bytes: 200
            ))

            #expect(writes.attemptCount == 2)
            let restored = DownloadTestFiles.store(baseDirectory: directory)
            #expect(Set(restored.records.map(\.ratingKey)) == ["plex:item-1", "plex:item-2"])
            #expect(Dictionary(uniqueKeysWithValues: restored.records.map { ($0.ratingKey, $0.bytes) }) == [
                "plex:item-1": 100,
                "plex:item-2": 200,
            ])
        }
    }

    @Test func zeroByteStaticPauseRemainsRestartableAcrossStoreReconcile() throws {
        try withTemporaryDirectory { directory in
            let staticKey = "plex:static-zero"
            let liveKey = "jellyfin:live-zero"
            let store = DownloadTestFiles.store(baseDirectory: directory)
            store.upsert(makeRecord(
                ratingKey: staticKey,
                title: "Static Zero",
                directory: directory,
                bytes: 0,
                metadata: OfflineMetadata(
                    ratingKey: staticKey,
                    title: "Static Zero",
                    type: "movie",
                    resumeMode: .staticByteRange
                )
            ))
            store.upsert(makeRecord(
                ratingKey: liveKey,
                title: "Live Zero",
                directory: directory,
                bytes: 0,
                metadata: OfflineMetadata(
                    ratingKey: liveKey,
                    title: "Live Zero",
                    type: "movie",
                    resumeMode: .liveForwardOnly
                )
            ))

            let restored = DownloadTestFiles.store(baseDirectory: directory)
            restored.reconcile(
                liveRatingKeys: [],
                snapshotRatingKeys: [staticKey, liveKey]
            )

            #expect(restored.status(for: staticKey) == .paused)
            // #475 (TLA+ Admission-A1): a paused forward-only row with no task, body or
            // checkpoint has nothing a failure would discard, so reconcile keeps it paused.
            #expect(restored.status(for: liveKey) == .paused)
            let afterRelaunch = DownloadTestFiles.store(baseDirectory: directory)
            #expect(afterRelaunch.status(for: staticKey) == .paused)
            #expect(afterRelaunch.status(for: liveKey) == .paused)
        }
    }

    @Test func ownerlessSubtitleFileIsNotAdoptedOnLoad() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:item-1"
            let initial = DownloadTestFiles.store(baseDirectory: directory)
            initial.upsert(makeRecord(
                ratingKey: ratingKey,
                title: "Subtitle Item",
                directory: directory,
                bytes: 300,
                metadata: OfflineMetadata(
                    ratingKey: ratingKey,
                    title: "Subtitle Item",
                    type: "movie"
                )
            ))

            let subtitleURL = initial.textSubtitleDestinationURL(
                ratingKey: ratingKey,
                streamID: 7,
                ext: "srt"
            )
            try Data("1\n00:00:00,000 --> 00:00:01,000\nHello\n".utf8).write(to: subtitleURL)

            let writes = AtomicWriteHarness()
            let repaired = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init { data, url in
                    try writes.write(data, to: url)
                }
            )

            #expect(writes.attemptCount == 0)
            #expect(repaired.records.first?.metadata?.offlineTextSubtitles == nil)

            let restored = DownloadTestFiles.store(baseDirectory: directory)
            #expect(restored.records.first?.metadata?.offlineTextSubtitles == nil)
        }
    }

    /// Seed one complete owned row with a cached poster, then mutate its persisted row JSON
    /// (mimicking an index written by an older build) before the store under test loads it.
    private func seedOwnedPosterRow(
        directory: URL,
        mutatingPersistedRow mutate: (inout [String: Any]) -> Void
    ) throws -> (ratingKey: String, attempt: DownloadAttemptID, poster: URL) {
        let ratingKey = "plex:ownerless-assets"
        let attempt = DownloadAttemptID(rawValue: "attempt-current")!
        let poster = directory.appendingPathComponent("ownerless.poster.jpg")
        try Data([0x1]).write(to: poster)
        let seed = DownloadTestFiles.store(baseDirectory: directory)
        #expect(seed.createAttemptOwnedRecord(DownloadRecord(
            ratingKey: ratingKey, attemptID: attempt, title: "Ownerless",
            localURL: directory.appendingPathComponent("ownerless.mp4"), status: .complete,
            metadata: OfflineMetadata(
                ratingKey: ratingKey, title: "Ownerless", type: "movie",
                posterRelativePath: poster.lastPathComponent, backendKind: .plex)),
            attemptID: attempt) == .committed(
                DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)))
        let indexURL = directory.appendingPathComponent("index.json")
        let data = try Data(contentsOf: indexURL)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rows = try #require(object["rows"] as? [[String: Any]])
        var row = rows[0]
        mutate(&row)
        rows[0] = row
        object["rows"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: indexURL, options: .atomic)
        return (ratingKey, attempt, poster)
    }

    /// The pre-`sideAssetBundleOwner` schema (still version 4) persisted cached side assets with
    /// no owner. A row whose sole top-level attempt exists must adopt that owner on first load —
    /// not delete the user's posters/trickplay/chapters/subtitles.
    @Test func legacyOwnerlessSideAssetBundleWithAttemptIsAdoptedOnLoad() throws {
        try withTemporaryDirectory { directory in
            let (ratingKey, attempt, poster) = try seedOwnedPosterRow(directory: directory) { row in
                guard var metadata = row["metadata"] as? [String: Any] else { return }
                metadata.removeValue(forKey: "sideAssetBundleOwner")
                row["metadata"] = metadata
            }

            let restored = DownloadTestFiles.store(baseDirectory: directory)

            let metadata = try #require(restored.metadata(for: ratingKey))
            #expect(metadata.posterRelativePath == poster.lastPathComponent)
            #expect(metadata.sideAssetBundleOwner == OfflineSideAssetBundleOwner(
                attemptID: attempt.rawValue, source: metadata.sideAssetSourceIdentity))
            #expect(FileManager.default.fileExists(atPath: poster.path))

            // Verify adoption was durably written to index.json on first load before relaunch.
            let indexData = try Data(contentsOf: directory.appendingPathComponent("index.json"))
            let indexObject = try #require(JSONSerialization.jsonObject(with: indexData) as? [String: Any])
            let rawRows = try #require(indexObject["rows"] as? [[String: Any]])
            let rawRow = try #require(rawRows.first { ($0["ratingKey"] as? String) == ratingKey })
            let rawMetadata = try #require(rawRow["metadata"] as? [String: Any])
            let rawOwner = try #require(rawMetadata["sideAssetBundleOwner"] as? [String: Any])
            #expect(rawOwner["attemptID"] as? String == attempt.rawValue)

            let relaunched = DownloadTestFiles.store(baseDirectory: directory)
            let durable = try #require(relaunched.metadata(for: ratingKey))
            #expect(durable.posterRelativePath == poster.lastPathComponent)
            #expect(durable.sideAssetBundleOwner == OfflineSideAssetBundleOwner(
                attemptID: attempt.rawValue, source: durable.sideAssetSourceIdentity))
        }
    }

    /// Persisted-row corruptions that must make an owned side-asset bundle fail closed on load.
    enum FailClosedOwnerCorruption: CaseIterable, Sendable {
        /// The bundle owner names an attempt other than the row's attempt.
        case mismatchedOwner
        /// Neither the row nor the bundle carries an owning attempt.
        case ownerlessWithoutAttempt

        func mutate(_ row: inout [String: Any]) {
            switch self {
            case .mismatchedOwner:
                guard var metadata = row["metadata"] as? [String: Any],
                      var owner = metadata["sideAssetBundleOwner"] as? [String: Any] else { return }
                owner["attemptID"] = "attempt-mismatched"
                metadata["sideAssetBundleOwner"] = owner
                row["metadata"] = metadata
            case .ownerlessWithoutAttempt:
                row.removeValue(forKey: "attemptID")
                guard var metadata = row["metadata"] as? [String: Any] else { return }
                metadata.removeValue(forKey: "sideAssetBundleOwner")
                metadata.removeValue(forKey: "downloadAttemptID")
                row["metadata"] = metadata
            }
        }
    }

    @Test(arguments: FailClosedOwnerCorruption.allCases)
    func corruptSideAssetBundleOwnerFailsClosedOnLoad(
        _ corruption: FailClosedOwnerCorruption
    ) throws {
        try withTemporaryDirectory { directory in
            let (ratingKey, _, poster) = try seedOwnedPosterRow(directory: directory) { row in
                corruption.mutate(&row)
            }

            let restored = DownloadTestFiles.store(baseDirectory: directory)

            let metadata = try #require(restored.metadata(for: ratingKey))
            #expect(!metadata.hasCachedSideAssets)
            #expect(metadata.sideAssetBundleOwner == nil)
            #expect(!FileManager.default.fileExists(atPath: poster.path))
            let relaunched = DownloadTestFiles.store(baseDirectory: directory)
            #expect(relaunched.metadata(for: ratingKey)?.posterRelativePath == nil)
        }
    }

    @Test func stalePlaybackAttemptCannotPromoteOrMoveReplacementPosition() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:playback-owner"
            let attemptA = DownloadAttemptID(rawValue: "attempt-a")!
            let attemptB = DownloadAttemptID(rawValue: "attempt-b")!
            let keyA = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptA)
            let keyB = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptB)
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let metadata = OfflineMetadata(ratingKey: ratingKey, title: "Playback", type: "movie")
            let destination = directory.appendingPathComponent("playback.mp4")
            guard case .committed = store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptA, title: "Playback",
                               localURL: destination, status: .unverified, metadata: metadata),
                attemptID: attemptA) else {
                Issue.record("attempt A seed failed")
                return
            }
            guard case .committed = store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptB, title: "Playback",
                               localURL: destination, status: .complete, metadata: metadata),
                attemptID: attemptB, replacing: attemptA) else {
                Issue.record("attempt B replacement failed")
                return
            }

            #expect(store.markCompleteIfUnverified(for: keyA) == .staleOrMissing)
            #expect(store.setLocalPlaybackPosition(
                for: keyA, positionMs: 12_000, durationMs: 60_000) == .staleOrMissing)
            #expect(store.record(for: keyB)?.status == .complete)
            #expect(store.record(for: keyB)?.metadata?.localPlaybackPositionMs == nil)
        }
    }

    @Test func exactPlaybackPromotionIsConditionalAndDurable() throws {
        try withTemporaryDirectory { directory in
            let ratingKey = "plex:conditional-promotion"
            let attempt = DownloadAttemptID(rawValue: "attempt")!
            let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attempt)
            let metadata = OfflineMetadata(ratingKey: ratingKey, title: "Conditional", type: "movie")
            let store = DownloadTestFiles.store(baseDirectory: directory)
            guard case .committed = store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attempt, title: "Conditional",
                               localURL: directory.appendingPathComponent("conditional.mp4"),
                               status: .queued, metadata: metadata),
                attemptID: attempt) else {
                Issue.record("attempt seed failed")
                return
            }

            #expect(store.markCompleteIfUnverified(for: key) == .notUnverified)
            #expect(store.setStatus(for: key, .unverified) == .applied)
            #expect(store.markCompleteIfUnverified(for: key) == .promoted)
            #expect(store.markCompleteIfUnverified(for: key) == .notUnverified)
            #expect(store.setLocalPlaybackPosition(
                for: key, positionMs: 15_000, durationMs: 60_000) == .applied)

            let restored = DownloadTestFiles.store(baseDirectory: directory)
            #expect(restored.record(for: key)?.status == .complete)
            #expect(restored.record(for: key)?.metadata?.localPlaybackPositionMs == 15_000)
        }
    }

    private func makeRecord(
        ratingKey: String,
        title: String,
        directory: URL,
        bytes: Int,
        metadata: OfflineMetadata? = nil
    ) -> DownloadRecord {
        DownloadRecord(
            ratingKey: ratingKey,
            title: title,
            localURL: directory.appendingPathComponent("\(ratingKey.replacingOccurrences(of: ":", with: "_")).mp4"),
            bytes: bytes,
            progress: 0.5,
            status: .paused,
            metadata: metadata
        )
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        try DownloadTestFiles.withTemporaryDirectory("download-store-persistence", body)
    }

    private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
        try await DownloadTestFiles.withTemporaryDirectory("download-store-persistence", body)
    }

    private func waitForSignal(_ semaphore: DispatchSemaphore, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + timeout) == .success)
            }
        }
    }
}

private final class BlockingRemovalFileManager: FileManager, @unchecked Sendable {
    let removalStarted = DispatchSemaphore(value: 0)
    let allowRemoval = DispatchSemaphore(value: 0)
    private let blockedPath: String

    init(blockedPath: String) {
        self.blockedPath = blockedPath
        super.init()
    }

    override func removeItem(at URL: URL) throws {
        if URL.path == blockedPath {
            removalStarted.signal()
            allowRemoval.wait()
        }
        try super.removeItem(at: URL)
    }
}

private struct InjectedAtomicWriteFailure: Error {}

private final class PostReplaceFailureHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true

    func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        let fail = lock.withLock {
            defer { shouldFail = false }
            return shouldFail
        }
        if fail { throw InjectedAtomicWriteFailure() }
    }
}

private final class AtomicWriteHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFailNextWrite: Bool
    private var attempts = 0

    init(failFirstWrite: Bool = false) {
        shouldFailNextWrite = failFirstWrite
    }

    var attemptCount: Int {
        lock.withLock { attempts }
    }

    func write(_ data: Data, to url: URL) throws {
        let shouldFail = lock.withLock {
            attempts += 1
            defer { shouldFailNextWrite = false }
            return shouldFailNextWrite
        }
        if shouldFail { throw InjectedAtomicWriteFailure() }
        try data.write(to: url, options: .atomic)
    }
}

private final class FirstBlockingAtomicWriteHarness: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var attempts = 0

    func write(_ data: Data, to url: URL) throws {
        let attempt = lock.withLock { attempts += 1; return attempts }
        if attempt == 1 {
            started.signal()
            release.wait()
        }
        try data.write(to: url, options: .atomic)
    }
}

private final class SelectedAtomicWriteFailureHarness: @unchecked Sendable {
    private let lock = NSLock()
    private let failingAttempts: Set<Int>
    private var attempts = 0

    init(failingAttempts: Set<Int>) { self.failingAttempts = failingAttempts }

    func write(_ data: Data, to url: URL) throws {
        let attempt = lock.withLock { attempts += 1; return attempts }
        if failingAttempts.contains(attempt) { throw InjectedAtomicWriteFailure() }
        try data.write(to: url, options: .atomic)
    }
}

private final class FailOneLegacyResetDelete: @unchecked Sendable {
    private let lock = NSLock()
    private let name: String
    private var failed = false
    init(name: String) { self.name = name }
    func remove(_ url: URL, fm: FileManager) throws {
        let shouldFail = lock.withLock {
            guard url.lastPathComponent == name, !failed else { return false }
            failed = true; return true
        }
        if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
        try fm.removeItem(at: url)
    }
}

private final class BlockingArtifactDelete: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let path: String
    init(path: String) { self.path = path }
    func remove(_ url: URL, fm: FileManager) throws {
        if url.path == path { started.signal(); release.wait() }
        try fm.removeItem(at: url)
    }
}

private final class BlockingFailOnceArtifactDelete: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let path: String
    private let injectFailure: Bool
    private var failed = false
    init(path: String, shouldFail: Bool = true) {
        self.path = path; self.injectFailure = shouldFail
    }
    func remove(_ url: URL, fm: FileManager) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard url.path == path, !failed else { return false }
            failed = true; return true
        }
        if shouldFail {
            started.signal(); release.wait()
            if injectFailure { throw CocoaError(.fileWriteOutOfSpace) }
        }
        try fm.removeItem(at: url)
    }
}

private final class BlockingCheckpointCopy: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let shouldFail: Bool
    init(shouldFail: Bool) { self.shouldFail = shouldFail }
    func copy(_ source: URL, _ destination: URL, _ temporary: URL) throws {
        started.signal(); release.wait()
        if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
        try DownloadStaticCheckpointFilesystem.live.durableCopy(source, destination, temporary)
    }
}

private final class BlockingArtifactWrite: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let shouldFail: Bool
    init(shouldFail: Bool) { self.shouldFail = shouldFail }
    func write(_ data: Data, url: URL, fm: FileManager) throws {
        started.signal(); release.wait()
        if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
        try DownloadArtifactFilesystem.live.writeAuthArtifact(data, url, fm)
    }
}

private final class BlockingFailOnceArtifactWrite: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var failed = false
    func write(_ data: Data, url: URL, fm: FileManager) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !failed else { return false }
            failed = true; return true
        }
        if shouldFail {
            started.signal(); release.wait()
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try DownloadArtifactFilesystem.live.writeAuthArtifact(data, url, fm)
    }
}
