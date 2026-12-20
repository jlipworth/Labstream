#if !os(tvOS)
import Foundation
import os
import PMSKit
import Testing
@testable import Labstream

/// Schema v5 admission and row-deletion invariants: only v5 (and missing) indexes are admissible,
/// pre-v5 schemas fail closed until destructive reset installs a fresh v5 envelope, future or
/// corrupt indexes fail closed as unreadable without reset, and deleting rows admit no work.
@Suite("Download schema v5 contract", .downloadTestFiles, .serialized)
struct DownloadSchemaUpgradeTests {
    @Test("A v5 index loads as current, preserves rows, and keeps persisting v5 across reloads")
    func v5IndexLoadsAndPersistsV5AcrossMutationsAndReloads() async throws {
        try await withAsyncDirectory { directory in
            let first = DownloadTestFiles.store(baseDirectory: directory)
            let complete = try seed("plex:complete", status: .complete, in: first)
            let paused = try seed("plex:paused", status: .paused, mode: .staticByteRange, in: first)
            guard case .committed = await first.flushPersistence(timeout: 5) else {
                Issue.record("Expected initial v5 commit"); return
            }
            #expect(first.startupIndexProbe == .missing)
            #expect(first.startupIndexAdmission() == .current)
            #expect(try schemaVersion(directory) == 5)

            let second = DownloadTestFiles.store(baseDirectory: directory)
            #expect(second.startupIndexProbe == .current)
            #expect(second.startupIndexAdmission() == .current)
            #expect(second.record(for: complete)?.status == .complete)
            #expect(second.record(for: paused)?.status == .paused)

            let queued = try seed("plex:queued", status: .queued, in: second)
            guard case .committed = await second.flushPersistence(timeout: 5) else {
                Issue.record("Expected mutation commit"); return
            }
            #expect(try schemaVersion(directory) == 5)

            let reloaded = DownloadTestFiles.store(baseDirectory: directory)
            #expect(reloaded.startupIndexProbe == .current)
            #expect(reloaded.startupIndexAdmission() == .current)
            #expect(reloaded.record(for: complete)?.status == .complete)
            #expect(reloaded.record(for: paused)?.status == .paused)
            #expect(reloaded.record(for: queued)?.status == .queued)
        }
    }

    @Test("Pre-v5 schemas fail closed as requiresDestructiveReset and reset installs an empty v5 envelope",
          arguments: [1, 2, 3, 4])
    func preV5SchemasRequireDestructiveResetAndInstallV5(legacyVersion: Int) async throws {
        try await withAsyncDirectory { directory in
            let seeded = DownloadTestFiles.store(baseDirectory: directory)
            let existing = try seed("plex:legacy", status: .complete, in: seeded)
            guard case .committed = await seeded.flushPersistence(timeout: 5) else {
                Issue.record("Expected seed commit"); return
            }
            let indexURL = directory.appendingPathComponent("index.json")
            if legacyVersion == 1 {
                try Data("[]".utf8).write(to: indexURL, options: .atomic)
            } else {
                try rewriteEnvelope(directory) { $0["schemaVersion"] = legacyVersion }
            }
            let legacyBytes = try Data(contentsOf: indexURL)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unsupported(schemaVersion: legacyVersion))
            #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: legacyVersion))
            #expect(store.records.isEmpty)
            #expect(store.record(for: existing) == nil)
            // No in-place mutation before explicit destructive reset.
            #expect(try Data(contentsOf: indexURL) == legacyBytes)

            guard case .reset = store.replaceUnsupportedRootWithCurrentEmptyStore() else {
                Issue.record("Expected destructive reset to succeed for schema v\(legacyVersion)")
                return
            }
            #expect(store.startupIndexProbe == .current)
            #expect(store.startupIndexAdmission() == .current)
            #expect(store.records.isEmpty)
            #expect(try schemaVersion(directory) == 5)
            #expect(try rowCount(directory) == 0)

            let reloaded = DownloadTestFiles.store(baseDirectory: directory)
            #expect(reloaded.startupIndexProbe == .current)
            #expect(reloaded.startupIndexAdmission() == .current)
            #expect(reloaded.records.isEmpty)
        }
    }

    @Test("A v1 object envelope fails closed as requiresDestructiveReset(1) and resets to empty v5")
    func v1ObjectEnvelopeRequiresDestructiveResetAndInstallsV5() throws {
        try withDirectory { directory in
            let indexURL = directory.appendingPathComponent("index.json")
            let raw = Data(#"{"rows":[],"schemaVersion":1}"#.utf8)
            try raw.write(to: indexURL, options: .atomic)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unsupported(schemaVersion: 1))
            #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: 1))
            #expect(store.records.isEmpty)
            #expect(try Data(contentsOf: indexURL) == raw)

            guard case .reset = store.replaceUnsupportedRootWithCurrentEmptyStore() else {
                Issue.record("Expected destructive reset to succeed for v1 envelope")
                return
            }
            #expect(store.startupIndexProbe == .current)
            #expect(store.startupIndexAdmission() == .current)
            #expect(try schemaVersion(directory) == 5)
            #expect(try rowCount(directory) == 0)
        }
    }

    @Test("An envelope missing schemaVersion fails closed as requiresDestructiveReset(nil)")
    func missingSchemaVersionRequiresDestructiveReset() throws {
        try withDirectory { directory in
            let indexURL = directory.appendingPathComponent("index.json")
            let raw = Data(#"{"rows":[]}"#.utf8)
            try raw.write(to: indexURL, options: .atomic)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unsupported(schemaVersion: nil))
            #expect(store.startupIndexAdmission() == .requiresDestructiveReset(schemaVersion: nil))
            #expect(try Data(contentsOf: indexURL) == raw)

            guard case .reset = store.replaceUnsupportedRootWithCurrentEmptyStore() else {
                Issue.record("Expected destructive reset to succeed for missing schemaVersion")
                return
            }
            #expect(try schemaVersion(directory) == 5)
            #expect(try rowCount(directory) == 0)
        }
    }

    @Test("Future schemas fail closed as unreadableIndex and never trigger destructive reset",
          arguments: [6, 99])
    func futureSchemaFailsClosedAsUnreadable(futureVersion: Int) throws {
        try withDirectory { directory in
            let indexURL = directory.appendingPathComponent("index.json")
            let bytes = try JSONSerialization.data(
                withJSONObject: ["schemaVersion": futureVersion, "rows": []],
                options: [.sortedKeys])
            try bytes.write(to: indexURL, options: .atomic)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unreadable)
            #expect(store.startupIndexAdmission() == .unreadableIndex)
            #expect(store.records.isEmpty)
            #expect(store.replaceUnsupportedRootWithCurrentEmptyStore() == .notRequired)
            #expect(try Data(contentsOf: indexURL) == bytes)
        }
    }

    @Test("Corrupt JSON and malformed v5 envelopes fail closed as unreadableIndex without reset",
          arguments: [
            "not-json",
            #"{"schemaVersion":5,"rows":"not-an-array"}"#,
            #"{"schemaVersion":"5","rows":[]}"#,
          ])
    func corruptIndexFailsClosedAsUnreadable(payload: String) throws {
        try withDirectory { directory in
            let indexURL = directory.appendingPathComponent("index.json")
            let bytes = Data(payload.utf8)
            try bytes.write(to: indexURL, options: .atomic)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unreadable)
            #expect(store.startupIndexAdmission() == .unreadableIndex)
            #expect(store.records.isEmpty)
            #expect(store.replaceUnsupportedRootWithCurrentEmptyStore() == .notRequired)
            #expect(try Data(contentsOf: indexURL) == bytes)
        }
    }

    @Test("Blocked indexes (v6 future, corrupt, and unreset v4) reject store writes with zero disk mutations",
          arguments: [
            #"{"rows":[],"schemaVersion":6}"#,
            "{not-valid-json",
            #"{"rows":[],"schemaVersion":4}"#,
          ])
    func blockedIndexesRejectStoreWritesWithoutMutatingDisk(payload: String) async throws {
        try await withAsyncDirectory { directory in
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

            let attemptID = DownloadAttemptID(uuid: UUID())
            let record = DownloadRecord(
                ratingKey: "plex:blocked-write",
                attemptID: attemptID,
                title: "Blocked",
                localURL: store.destinationURL(ratingKey: "plex:blocked-write", ext: "mp4"),
                status: .queued,
                metadata: OfflineMetadata(
                    ratingKey: "plex:blocked-write",
                    title: "Blocked",
                    type: "movie",
                    seasonPlannerPendingAdmission: true)
            )
            #expect(!store.startChainAdmits(
                ratingKey: record.ratingKey, attemptID: attemptID, expectedPreviousOwner: nil))
            #expect(store.applySeasonPlanAtomically(
                newRecords: [record], retryAttempts: []) == .staleInput)
            if case .committed = store.createAttemptOwnedRecord(record, attemptID: attemptID) {
                Issue.record("Expected blocked store to reject createAttemptOwnedRecord")
            }
            store.upsert(record)
            _ = await store.flushPersistence(timeout: 5)

            #expect(writeCount.withLock { $0 } == 0)
            #expect(store.records.isEmpty)
            #expect(try Data(contentsOf: indexURL) == originalBytes)
        }
    }

    @Test("Destructive v4 reset preserves embedded deletionPendingCleanupIntents before installing empty v5")
    func v4ResetPreservesEmbeddedDeletionPendingCleanupIntents() async throws {
        try await withAsyncDirectory { directory in
            let seedStore = DownloadTestFiles.store(baseDirectory: directory)
            let key = try seed("emby:v4-cleanup", status: .downloading, in: seedStore)
            let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
                baseURL: URL(string: "https://emby.example.internal")!,
                serverID: "server-v4",
                userID: "user-v4"))
            let intent = try #require(DurableDownloadCleanupIntent(
                id: UUID(), attemptKey: key, backend: .emby, server: server,
                operation: .activeEncoding(playSessionID: "v4-play-session")))
            #expect(seedStore.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied)
            guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
                Issue.record("Expected seed commit"); return
            }
            try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }

            let journalURL = seedStore.durableCleanupAuthorityDirectory
                .appendingPathComponent("download-cleanup-intents.json")
            #expect(!FileManager.default.fileExists(atPath: journalURL.path))

            let store = DownloadTestFiles.store(baseDirectory: directory)
            #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
            guard case .reset = store.replaceUnsupportedRootWithCurrentEmptyStore() else {
                Issue.record("Expected v4 destructive reset to preserve embedded intents and succeed")
                return
            }
            #expect(try schemaVersion(directory) == 5)
            #expect(try rowCount(directory) == 0)

            let journal = DownloadCleanupIntentJournal(directory: store.durableCleanupAuthorityDirectory)
            #expect(journal.load() == .loaded([intent]))
        }
    }

    @Test("Destructive v4 reset fails closed without wiping index.json when embedded intent preservation or decode fails")
    func v4ResetFailsClosedWhenEmbeddedIntentPreservationOrDecodeFails() async throws {
        try await withAsyncDirectory { directory in
            let seedStore = DownloadTestFiles.store(baseDirectory: directory)
            let key = try seed("emby:v4-fail", status: .downloading, in: seedStore)
            let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
                baseURL: URL(string: "https://emby.example.internal")!,
                serverID: "server-v4",
                userID: "user-v4"))
            let intent = try #require(DurableDownloadCleanupIntent(
                id: UUID(), attemptKey: key, backend: .emby, server: server,
                operation: .activeEncoding(playSessionID: "v4-play-session-fail")))
            #expect(seedStore.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied)
            guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
                Issue.record("Expected seed commit"); return
            }
            try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }
            let indexURL = directory.appendingPathComponent("index.json")
            let originalBytes = try Data(contentsOf: indexURL)

            let store = DownloadTestFiles.store(baseDirectory: directory)
            let result = store.replaceUnsupportedRootWithCurrentEmptyStore(
                preserveCleanupIntents: { _ in false }
            )
            guard case .failed(let stage, _) = result else {
                Issue.record("Expected v4 reset to fail closed when preservation returns false")
                return
            }
            #expect(stage == "preserve_v4_cleanup_intents")
            #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
            #expect(try Data(contentsOf: indexURL) == originalBytes)
        }

        for badPayload in [
            #"{"rows":[{"deletionPending":true,"deletionPendingCleanupIntents":[{"id":"not-a-uuid"}]}],"schemaVersion":4}"#,
            #"{"rows":[{"deletionPending":true}],"schemaVersion":4}"#,
        ] {
            try await withAsyncDirectory { directory in
                let indexURL = directory.appendingPathComponent("index.json")
                let originalBytes = Data(badPayload.utf8)
                try originalBytes.write(to: indexURL, options: .atomic)

                let store = DownloadTestFiles.store(baseDirectory: directory)
                #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
                let result = store.replaceUnsupportedRootWithCurrentEmptyStore()
                guard case .failed(let stage, _) = result else {
                    Issue.record("Expected v4 reset to fail closed on undecodable embedded intents")
                    return
                }
                #expect(stage == "decode_v4_cleanup_intents")
                #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
                #expect(try Data(contentsOf: indexURL) == originalBytes)
            }
        }
    }

    @Test("Destructive v4 reset rejects embedded cleanup intents whose attempt ownership does not match the row")
    func v4ResetRejectsMismatchedEmbeddedIntentOwnership() async throws {
        try await withAsyncDirectory { directory in
            let rowAttemptA = DownloadAttemptKey(
                ratingKey: "emby:row-a", attemptID: DownloadAttemptID(uuid: UUID()))
            let unrelatedAttemptB = DownloadAttemptKey(
                ratingKey: "emby:row-b", attemptID: DownloadAttemptID(uuid: UUID()))
            let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
                baseURL: URL(string: "https://emby.example.internal")!,
                serverID: "server-v4",
                userID: "user-v4"))
            let foreignIntent = try #require(DurableDownloadCleanupIntent(
                id: UUID(), attemptKey: unrelatedAttemptB, backend: .emby, server: server,
                operation: .activeEncoding(playSessionID: "foreign-session"),
                provenance: .rowDeletion))
            let intentObject = try #require(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(foreignIntent)) as? [String: Any])

            let cases: [[String: Any]] = [
                // Row A carrying valid intent belonging to unrelated Attempt B
                [
                    "ratingKey": rowAttemptA.ratingKey,
                    "attemptID": rowAttemptA.attemptID.rawValue,
                    "deletionPending": true,
                    "deletionPendingCleanupIntents": [intentObject],
                ],
                // Row missing attemptID entirely while carrying an embedded intent
                [
                    "ratingKey": unrelatedAttemptB.ratingKey,
                    "deletionPending": true,
                    "deletionPendingCleanupIntents": [intentObject],
                ],
            ]

            for (idx, row) in cases.enumerated() {
                let caseDir = directory.appendingPathComponent("case-\(idx)", isDirectory: true)
                try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
                let indexURL = caseDir.appendingPathComponent("index.json")
                let originalBytes = try JSONSerialization.data(
                    withJSONObject: ["schemaVersion": 4, "rows": [row]],
                    options: [.sortedKeys])
                try originalBytes.write(to: indexURL, options: .atomic)

                let store = DownloadTestFiles.store(baseDirectory: caseDir)
                let journalURL = store.durableCleanupAuthorityDirectory
                    .appendingPathComponent("download-cleanup-intents.json")
                #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
                let result = store.replaceUnsupportedRootWithCurrentEmptyStore()
                guard case .failed(let stage, _) = result else {
                    Issue.record("Expected v4 reset to reject mismatched embedded intent ownership")
                    return
                }
                #expect(stage == "decode_v4_cleanup_intents")
                #expect(store.startupIndexProbe == .unsupported(schemaVersion: 4))
                #expect(!FileManager.default.fileExists(atPath: journalURL.path))
                #expect(try Data(contentsOf: indexURL) == originalBytes)
            }
        }
    }

    @Test("Unreadable pending quarantine index fails closed during reset and preserves quarantine for retry")
    func unreadablePendingQuarantineFailsClosedAndPreservesForRetry() async throws {
        try await withAsyncDirectory { directory in
            let seedStore = DownloadTestFiles.store(baseDirectory: directory)
            let key = try seed("emby:v4-quarantined", status: .downloading, in: seedStore)
            let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
                baseURL: URL(string: "https://emby.example.internal")!,
                serverID: "server-v4",
                userID: "user-v4"))
            let intent = try #require(DurableDownloadCleanupIntent(
                id: UUID(), attemptKey: key, backend: .emby, server: server,
                operation: .activeEncoding(playSessionID: "quarantined-session"),
                provenance: .rowDeletion))
            #expect(seedStore.markDeletionPending(for: key, cleanupIntents: [intent]) == .applied)
            guard case .committed = await seedStore.flushPersistence(timeout: 5) else {
                Issue.record("Expected seed commit"); return
            }
            try rewriteEnvelope(directory) { $0["schemaVersion"] = 4 }

            // Simulate an interrupted prior reset: live root was already moved to pending quarantine.
            let parent = directory.deletingLastPathComponent()
            let quarantine = parent.appendingPathComponent(
                ".\(directory.lastPathComponent)-unsupported-reset-pending", isDirectory: true)
            try FileManager.default.moveItem(at: directory, to: quarantine)
            let quarantinedIndexURL = quarantine.appendingPathComponent("index.json")
            let originalQuarantinedBytes = try Data(contentsOf: quarantinedIndexURL)

            // Inject a read failure on the quarantined index: reset must fail closed and preserve quarantine.
            let failingStore = DownloadTestFiles.store(
                baseDirectory: directory,
                indexPersistence: .init(
                    read: { url in
                        if url.standardizedFileURL == quarantinedIndexURL.standardizedFileURL {
                            throw CocoaError(.fileReadUnknown)
                        }
                        return try Data(contentsOf: url)
                    },
                    atomicWrite: { data, url in
                        try DownloadIndexFileCommitter().commit(data, to: url)
                    }
                )
            )
            #expect(failingStore.startupIndexProbe == .unsupported(schemaVersion: nil))
            let failedResult = failingStore.replaceUnsupportedRootWithCurrentEmptyStore()
            guard case .failed(let stage, _) = failedResult else {
                Issue.record("Expected unreadable pending quarantine to fail closed")
                return
            }
            #expect(stage == "probe_quarantined_v4_index")
            #expect(FileManager.default.fileExists(atPath: quarantinedIndexURL.path))
            #expect(try Data(contentsOf: quarantinedIndexURL) == originalQuarantinedBytes)

            // Retry with healthy reads: embedded v4 intent is preserved durably and empty v5 installs.
            let retryStore = DownloadTestFiles.store(baseDirectory: directory)
            #expect(retryStore.startupIndexProbe == .unsupported(schemaVersion: nil))
            guard case .reset = retryStore.replaceUnsupportedRootWithCurrentEmptyStore() else {
                Issue.record("Expected retry reset to succeed once pending quarantine is readable")
                return
            }
            #expect(try schemaVersion(directory) == 5)
            #expect(try rowCount(directory) == 0)
            let journal = DownloadCleanupIntentJournal(directory: retryStore.durableCleanupAuthorityDirectory)
            #expect(journal.load() == .loaded([intent]))
        }
    }

    @Test("A row-deletion barrier or a capsule admits no work; a healthy owner does")
    func deletingRowsAdmitNoWork() throws {
        try withDirectory { directory in
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let healthy = try seed("plex:ok", status: .downloading, in: store)
            #expect(store.attemptAdmitsWork(healthy))

            let capsule = try seed("plex:capsule", status: .downloading, in: store)
            let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
                baseURL: URL(string: "https://emby.example")!,
                serverID: "server-1", userID: "user-1"))
            let cleanup = try #require(DurableDownloadCleanupIntent(
                id: UUID(), attemptKey: capsule, backend: .emby, server: server,
                operation: .activeEncoding(playSessionID: "session-1")))
            #expect(store.markDeletionPending(for: capsule, cleanupIntents: [cleanup]) == .applied)
            #expect(store.ownsAttempt(capsule), "a capsule keeps row and file authority")
            #expect(!store.attemptAdmitsWork(capsule))

            let barriered = try seed("plex:barrier", status: .downloading, in: store)
            guard case .accepted = store.submitRemove(for: barriered) else {
                Issue.record("Expected the removal to be accepted"); return
            }
            #expect(!store.attemptAdmitsWork(barriered))
        }
    }

    @Test("Start-chain admission accepts fresh starts and A-to-B replacement, never a deleting row")
    func startChainAdmissionIsPhaseAware() throws {
        try withDirectory { directory in
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let minted = DownloadAttemptID(uuid: UUID())
            // Fresh start: the key is empty before the seed.
            #expect(store.startChainAdmits(ratingKey: "plex:fresh", attemptID: minted,
                                           expectedPreviousOwner: nil))

            // Replacement: before the seed the expected previous owner holds the key...
            let previous = try seed("plex:replace", status: .failed, in: store)
            let next = DownloadAttemptID(uuid: UUID())
            #expect(store.startChainAdmits(ratingKey: "plex:replace", attemptID: next,
                                           expectedPreviousOwner: previous.attemptID))
            // ...but an unexpected owner is refused.
            #expect(!store.startChainAdmits(ratingKey: "plex:replace", attemptID: next,
                                            expectedPreviousOwner: DownloadAttemptID(uuid: UUID())))
            // After the seed the exact attempt must admit work.
            let seeded = DownloadAttemptKey(ratingKey: "plex:replace", attemptID: next)
            #expect(store.createAttemptOwnedRecord(
                DownloadRecord(ratingKey: "plex:replace", attemptID: next, title: "Item",
                               localURL: URL(fileURLWithPath: "/dev/null"), status: .queued,
                               metadata: OfflineMetadata(ratingKey: "plex:replace",
                                                         title: "Item", type: "movie")),
                attemptID: next, replacing: previous.attemptID) == .committed(seeded))
            #expect(store.startChainAdmits(ratingKey: "plex:replace", attemptID: next,
                                           expectedPreviousOwner: previous.attemptID))

            // A previous owner that is being deleted never seeds a replacement.
            let deleting = try seed("plex:deleting", status: .failed, in: store)
            guard case .accepted = store.submitRemove(for: deleting) else {
                Issue.record("Expected the removal to be accepted"); return
            }
            #expect(!store.startChainAdmits(ratingKey: "plex:deleting",
                                            attemptID: DownloadAttemptID(uuid: UUID()),
                                            expectedPreviousOwner: deleting.attemptID))
        }
    }

    @Test("Deletion matches an OS task by the full key, never by attempt ID alone")
    func deletionMatchesTasksByFullKey() {
        let shared = DownloadAttemptID(rawValue: "legacy-shared-id")!
        let mine = DownloadAttemptKey(ratingKey: "plex:mine", attemptID: shared)
        let other = DownloadAttemptKey(ratingKey: "plex:other", attemptID: shared)
        let task = URLSession.shared.downloadTask(with: URL(string: "https://example.invalid/a")!)
        defer { task.cancel() }
        task.taskDescription = DownloadAttemptMarker.taskDescription(
            ratingKey: mine.ratingKey, attemptID: mine.attemptID)
        #expect(BackgroundDownloadSession.taskCarries(mine, task))
        #expect(!BackgroundDownloadSession.taskCarries(other, task))
        let segment = URLSession.shared.downloadTask(with: URL(string: "https://example.invalid/b")!)
        defer { segment.cancel() }
        segment.taskDescription = StaticRangeSegmentMarker.taskDescription(
            ratingKey: mine.ratingKey, offset: 0, attemptID: mine.attemptID)
        #expect(BackgroundDownloadSession.taskCarries(mine, segment))
        #expect(!BackgroundDownloadSession.taskCarries(other, segment))
    }

    @Test("A season plan never re-plans a row that is being deleted")
    func seasonPlanRefusesDeletingRetryRow() throws {
        try withDirectory { directory in
            let store = DownloadTestFiles.store(baseDirectory: directory)
            let retry = try seed("plex:season-retry", status: .failed, in: store)
            guard case .accepted = store.submitRemove(for: retry) else {
                Issue.record("Expected the removal to be accepted"); return
            }
            let inserted = DownloadRecord(
                ratingKey: "plex:season-new", attemptID: .generated(), title: "New",
                localURL: directory.appendingPathComponent("new.mp4"), status: .queued,
                metadata: OfflineMetadata(ratingKey: "plex:season-new", title: "New",
                                          type: "episode", seasonPlannerPendingAdmission: true))
            #expect(store.applySeasonPlanAtomically(
                newRecords: [inserted], retryAttempts: [retry]) == .staleInput)
            #expect(store.record(for: "plex:season-new") == nil, "the transaction stays atomic")
        }
    }

    // MARK: - Fixtures

    private func seed(_ ratingKey: String, status: DownloadStatus,
                      in store: DownloadStore) throws -> DownloadAttemptKey {
        try seed(ratingKey, status: status, mode: .staticByteRange, in: store)
    }

    private func seed(_ ratingKey: String, status: DownloadStatus, mode: DownloadResumeMode,
                      in store: DownloadStore) throws -> DownloadAttemptKey {
        let id = DownloadAttemptID(uuid: UUID())
        let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: id)
        let url = store.destinationURL(ratingKey: ratingKey, ext: "mp4")
        let terminal = status == .complete || status == .unverified
        if terminal { try Data([1]).write(to: url) }
        let record = DownloadRecord(
            ratingKey: ratingKey, attemptID: id, title: "Item", localURL: url,
            bytes: terminal ? 1 : 0, progress: terminal ? 1 : 0, status: status,
            metadata: {
                var metadata = OfflineMetadata(ratingKey: ratingKey, title: "Item", type: "movie")
                metadata.resumeMode = mode
                return metadata
            }())
        #expect(store.createAttemptOwnedRecord(record, attemptID: id) == .committed(key))
        return key
    }

    private func schemaVersion(_ directory: URL) throws -> Int? {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["schemaVersion"] as? Int
    }

    private func rowCount(_ directory: URL) throws -> Int? {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["rows"] as? [Any])?.count
    }

    private func rewriteEnvelope(_ directory: URL, _ edit: (inout [String: Any]) -> Void) throws {
        let url = directory.appendingPathComponent("index.json")
        var object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&object)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private func withAsyncDirectory(_ body: (URL) async throws -> Void) async throws {
        let parent = DownloadTestFiles.temporaryDirectory
            .appendingPathComponent("schema-v5-\(UUID().uuidString)", isDirectory: true)
        let directory = parent.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try await body(directory)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        try DownloadTestFiles.withTemporaryDirectory("schema-v5", downloadsSubdirectory: true, body)
    }
}
#endif
