#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Manager integration pins for durable cleanup-intent journaling, runner drain/retry/retirement,
/// ownership claims, and Emby 24-hour expiry journaling before clearing recovery identity.
@MainActor
@Suite("Cleanup runner manager integration", .downloadTestFiles, .serialized)
struct CleanupRunnerManagerTests {
    @Test("Cleanup runner retains an intent on transient failure and durably retires it on confirmed cleanup")
    func runnerDrainsRetriesAndRetiresJournaledIntent() async throws {
        let directory = try makeDirectory("drain-retry-retire")
        let base = URL(string: "https://\(TestURLProtocolStub.uniqueHost("cleanup-drain"))")!
        let queueTitle = "Item [Labstream drain123]"
        let deleteAttempts = TestLockedBox(0)
        let firstDelete = P6Acknowledgement<TestHeldURLRequest>()
        let stub = TestURLProtocolStub(onStart: { held in
            let path = held.url?.path ?? ""
            let method = held.request.httpMethod ?? "GET"
            var body = "{}"
            if path == "/playlists" {
                body = #"{"MediaContainer":{"Metadata":[{"key":"/playlists/9/items","playlistType":"42"}]}}"#
            } else if path == "/playlists/9/items", method == "GET" {
                body = #"{"MediaContainer":{"Item":[{"id":42,"title":"Item [Labstream drain123]","Status":{"state":"waiting"}}]}}"#
            } else if path == "/playlists/9/items/42", method == "DELETE" {
                let attempt = deleteAttempts.withValue { $0 += 1; return $0 }
                if attempt == 1 { return firstDelete.signal(held) }
            }
            held.finish(status: 200, body: Data(body.utf8), headers: ["Content-Type": "application/json"])
        })
        let transport = URLSession(configuration: stub.configuration)
        defer { transport.invalidateAndCancel() }

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let journal = DownloadCleanupIntentJournal(directory: store.durableCleanupAuthorityDirectory)
        let key = DownloadAttemptKey(ratingKey: "plex:drain", attemptID: DownloadAttemptID(uuid: UUID()))
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: base, serverID: nil, userID: nil))
        let intent = try #require(DurableDownloadCleanupIntent(
            attemptKey: key, backend: .plex, server: server,
            operation: .plexOptimize(queueTitle: queueTitle),
            provenance: .rowDeletion, plexCreate: .confirmed))
        guard case .committed = journal.ensure(intent) else {
            Issue.record("Expected durable cleanup intent commit"); return
        }

        let identity = PlatformClientIdentity.make(clientIdentifier: "cleanup-drain-\(UUID().uuidString)")
        let model = AppModel(identity: identity, token: "fixture",
                             client: PlexClient(session: transport, identity: identity))
        model.serverBaseURL = base
        model.serverToken = "fixture"
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        let manager = DownloadTestFiles.manager(
            appModel: model, store: store, session: session,
            cleanupIntentJournal: journal, registerForBackgroundEvents: false)
        // Recovery opens the runner, then clears every scheduled retry from a separate task. Hold the
        // first attempt until that task is done, or it can clear this attempt's retry and run it
        // again (#783).
        try #require(await manager.awaitStartupRecoveryForTesting())
        let held = try #require(await firstDelete.wait(seconds: 30))
        await manager.launchSweepJournaling?.value
        held.finish(status: 503, body: Data("{}".utf8), headers: ["Content-Type": "application/json"])
        await manager.cleanupRunner?.waitUntilIdle()

        // First pass hit 503: intent remains durable on disk and retry wake is scheduled.
        #expect(deleteAttempts.value == 1)
        guard case .loaded(let afterFailure) = journal.load() else {
            Issue.record("Expected readable journal after transient failure"); return
        }
        #expect(afterFailure == [intent])
        #expect(manager.cleanupRunner?.nextWakeForTesting != nil)
        #expect(await manager.pendingCleanupBackends() == [.plex])

        // Second pass succeeds: runner retires the intent durably from disk.
        manager.cleanupRunner?.resetBackoff(reason: "transient_recovered")
        await manager.cleanupRunner?.waitUntilIdle()

        #expect(deleteAttempts.value == 2)
        let reopened = DownloadCleanupIntentJournal(directory: store.durableCleanupAuthorityDirectory)
        guard case .loaded(let afterRetirement) = reopened.load() else {
            Issue.record("Expected readable journal after retirement"); return
        }
        #expect(afterRetirement.isEmpty)
        #expect(await manager.pendingCleanupBackends().isEmpty)
    }

    @Test("Expiry journals its abandonment before clearing the recovery identity")
    func expiryJournalsFirst() async throws {
        let directory = try makeDirectory("expiry")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = try seedExpiredPreparingRow(in: store)
        let (manager, journal, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })
        signInEmby(manager.appModel)

        manager.resumePendingServerPrepDownloads(allowWhileQueuePaused: true)
        await manager.drainManagerOperationsForTesting()

        #expect(await waitUntil { store.metadata(for: key.ratingKey)?.hasEmbyConvertCrashWindowIdentity == false })
        guard case .loaded(let intents) = journal.load() else {
            Issue.record("Expected a readable journal"); return
        }
        let expired = try #require(intents.first)
        #expect(expired.provenance == .abandonment(originAttempt: key))
        guard case .embyConvert(.ambiguousCreate) = expired.operation else {
            Issue.record("Expected the ambiguous-create authority"); return
        }
        #expect(store.record(for: key)?.status == .failed)
        #expect(store.metadata(for: key.ratingKey)?.hasEmbyConvertCrashWindowIdentity == false)
    }

    @Test("When the expiry intent cannot be journaled, the row keeps its identity")
    func expiryJournalFailureKeepsIdentity() async throws {
        let directory = try makeDirectory("expiry-fail")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = try seedExpiredPreparingRow(in: store)
        let failingJournal = DownloadCleanupIntentJournal(
            directory: directory.appendingPathComponent("failing-journal", isDirectory: true),
            persistence: .init(
                read: { _ in nil },
                encode: { try JSONEncoder().encode($0) },
                commit: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }))
        let (manager, _, session) = makeManager(
            store: store, directory: directory, journal: failingJournal)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })
        signInEmby(manager.appModel)

        manager.resumePendingServerPrepDownloads(allowWhileQueuePaused: true)
        await manager.drainManagerOperationsForTesting()

        #expect(store.record(for: key)?.status == .preparing)
        #expect(store.metadata(for: key.ratingKey)?.hasEmbyConvertCrashWindowIdentity == true)
    }

    @Test("Deleting a paused Plex prep row journals its queue-item cleanup first (D2)")
    func plexPausedPrepDeleteJournals() async throws {
        let directory = try makeDirectory("plex-delete")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = DownloadAttemptKey(ratingKey: "plex:101", attemptID: DownloadAttemptID(uuid: UUID()))
        let metadata = OfflineMetadata(
            ratingKey: key.ratingKey, title: "Item", type: "movie",
            optimizeTargetName: "Medium", optimizeQueueTitle: "Item [Labstream abcd1234]",
            backendKind: .plex, backendBaseURLString: "https://plex.example.internal:32400",
            backendServerID: "machine-1", downloadLane: .optimize,
            resumeMode: .serverPrepThenStatic)
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Item",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"),
            status: .paused, metadata: metadata)
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        let (manager, journal, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        manager.delete(ratingKey: key.ratingKey)
        #expect(await waitUntil { store.record(for: key) == nil })

        guard case .loaded(let intents) = journal.load() else {
            Issue.record("Expected a readable journal"); return
        }
        let intent = try #require(intents.first)
        #expect(intent.operation == .plexOptimize(queueTitle: "Item [Labstream abcd1234]"))
        #expect(intent.provenance == .rowDeletion)
        #expect(intent.plexCreate == .unresolved)
        #expect(intent.server.serverID == "machine-1")
        // The row leaves memory before its terminal commit; that window reads as retiring.
        #expect(await waitUntil { manager.cleanupRowState(for: intent) == .committedAbsent })
    }

    @Test("A superseded encoder stop is journaled from the captured session, with no row")
    func supersededStopJournalsFromCapturedSession() async throws {
        let directory = try makeDirectory("superseded")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let (manager, journal, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        let key = DownloadAttemptKey(
            ratingKey: "jellyfin:gone", attemptID: DownloadAttemptID(uuid: UUID()))
        let captured = BackendSession(
            kind: .jellyfin, baseURL: URL(string: "https://jellyfin.example")!, token: "token",
            userID: "user-1", serverID: "server-1")

        await manager.stopSupersededMediaBrowserEncoder(
            attemptKey: key, ratingKey: key.ratingKey, playSessionID: "minted-1",
            backendKind: .jellyfin, backendSession: captured)

        guard case .loaded(let intents) = journal.load() else {
            Issue.record("Expected a readable journal"); return
        }
        let intent = try #require(intents.first)
        #expect(intent.operation == .activeEncoding(playSessionID: "minted-1"))
        #expect(intent.provenance == .abandonment(originAttempt: key))
        #expect(intent.server.userID == "user-1")
    }

    @Test("A launch-sweep intent reused by delete is eligible to run once the removal commits")
    func terminalReleaseReusedByDeleteRuns() async throws {
        let directory = try makeDirectory("reuse")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = DownloadAttemptKey(
            ratingKey: "jellyfin:done", attemptID: DownloadAttemptID(uuid: UUID()))
        let url = store.destinationURL(ratingKey: key.ratingKey, ext: "mp4")
        try Data([1]).write(to: url)
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Done", localURL: url,
            bytes: 1, progress: 1, status: .complete,
            metadata: OfflineMetadata(
                ratingKey: key.ratingKey, title: "Done", type: "movie", backendKind: .jellyfin,
                backendBaseURLString: "https://jellyfin.example", backendServerID: "server-1",
                backendUserID: "user-1", playSessionID: "session-A"))
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        let (manager, journal, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })

        // Launch sweep: no Jellyfin session, so the intent is journaled and stays.
        manager.teardownOrphanedEncodersOnLaunch()
        await manager.launchSweepJournaling?.value
        await manager.cleanupRunner?.waitUntilIdle()
        guard case .loaded(let swept) = journal.load(), let release = swept.first else {
            Issue.record("Expected the terminal-release intent"); return
        }
        #expect(release.provenance == .terminalRelease)

        manager.delete(ratingKey: key.ratingKey)
        #expect(await waitUntil { store.record(for: key) == nil })
        #expect(await waitUntil { store.cleanupDisposition(for: key) == .committedAbsent })
        guard case .loaded(let after) = journal.load() else { return }
        #expect(after.map(\.id) == [release.id], "delete reuses the existing intent")
        let reused = try #require(after.first)
        #expect(CleanupIntentEligibilityPolicy.decision(
            provenance: reused.provenance, rowState: manager.cleanupRowState(for: reused)) == .run)
    }

    @Test("Stale-sweep attempt keys are stable per title and never contain it")
    func staleSweepKeys() {
        let title = "Some Title [Labstream 1234abcd]"
        let first = DownloadManager.staleSweepAttemptKey(queueTitle: title)
        #expect(first == DownloadManager.staleSweepAttemptKey(queueTitle: title))
        #expect(first != DownloadManager.staleSweepAttemptKey(queueTitle: title + "x"))
        #expect(!first.attemptID.rawValue.contains("Title"))
    }

    @Test("An abandonment cannot cancel a resource its still-active origin row holds")
    func activeOriginKeepsItsClaim() async throws {
        let directory = try makeDirectory("active-origin")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let (manager, _, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        // Seed after startup reconcile, which would otherwise demote a task-less active row.
        try #require(await manager.awaitStartupRecoveryForTesting())
        let key = DownloadAttemptKey(
            ratingKey: "jellyfin:live", attemptID: DownloadAttemptID(uuid: UUID()))
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Live",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"),
            status: .downloading,
            metadata: OfflineMetadata(
                ratingKey: key.ratingKey, title: "Live", type: "movie", backendKind: .jellyfin,
                backendBaseURLString: "https://jellyfin.example", backendServerID: "server-1",
                backendUserID: "user-1", playSessionID: "session-A"))
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        #expect(store.record(for: key)?.status == .downloading)
        // A producer whose journal write looked failed kept the encoder, yet the entry is visible.
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://jellyfin.example")!, serverID: "server-1", userID: "user-1"))
        let intent = try #require(DurableDownloadCleanupIntent(
            attemptKey: key, backend: .jellyfin, server: server,
            operation: .activeEncoding(playSessionID: "session-A"),
            provenance: .abandonment(originAttempt: key)))

        let claimers = manager.claimingRecords(for: intent)
        #expect(claimers.map(\.ratingKey) == [key.ratingKey])
        #expect(claimers.first?.metadata?.playSessionID == "session-A")
    }

    @Test("An abandonment cannot cancel a job its failed-but-retryable origin row kept")
    func failedOriginKeepsItsJob() async throws {
        let directory = try makeDirectory("failed-origin")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = DownloadAttemptKey(
            ratingKey: "emby:kept", attemptID: DownloadAttemptID(uuid: UUID()))
        var metadata = crashWindowMetadata(ratingKey: key.ratingKey)
        metadata.clearEmbyConvertRecoveryIdentity()
        metadata.adoptEmbyConvertJobID(42)
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Convert",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"),
            status: .failed, metadata: metadata)
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        let (manager, _, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })
        signInEmby(manager.appModel)
        // The duplicate-job abandonment write looked failed, so the row kept polling, then
        // parked as failed with its job preserved for Retry. The visible entry must not run.
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://emby.example")!, serverID: "server-1", userID: "user-1"))
        let intent = try #require(DurableDownloadCleanupIntent(
            attemptKey: key, backend: .emby, server: server,
            operation: .embyConvert(.knownJob(jobID: 42)),
            provenance: .abandonment(originAttempt: key)))

        #expect(await manager.executeCleanupIntent(intent) == .waiting)
    }

    @Test("An encoder abandonment is not blocked by a paused origin's stale PlaySessionId")
    func pausedOriginDoesNotStrandEncoderStop() async throws {
        let directory = try makeDirectory("paused-origin")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let key = DownloadAttemptKey(
            ratingKey: "jellyfin:paused", attemptID: DownloadAttemptID(uuid: UUID()))
        // A crash between the abandonment commit and the reference clear left both on disk.
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Paused",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"),
            status: .paused,
            metadata: OfflineMetadata(
                ratingKey: key.ratingKey, title: "Paused", type: "movie", backendKind: .jellyfin,
                backendBaseURLString: "https://jellyfin.example", backendServerID: "server-1",
                backendUserID: "user-1", playSessionID: "session-A"))
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        let (manager, _, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        #expect(await waitUntil { manager.startupRecoveryState == .ready })
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://jellyfin.example")!, serverID: "server-1", userID: "user-1"))
        let intent = try #require(DurableDownloadCleanupIntent(
            attemptKey: key, backend: .jellyfin, server: server,
            operation: .activeEncoding(playSessionID: "session-A"),
            provenance: .abandonment(originAttempt: key)))

        #expect(manager.claimingRecords(for: intent).isEmpty)
    }

    @Test("Ownership claims are scoped to the persisted server and user")
    func claimsAreServerAndUserScoped() throws {
        let server = try #require(DurableDownloadCleanupIntent.ServerIdentity(
            baseURL: URL(string: "https://emby.example")!, serverID: "server-1", userID: "user-1"))
        func metadata(server: String?, user: String?, url: String? = nil) -> OfflineMetadata {
            OfflineMetadata(ratingKey: "emby:x", title: "X", type: "movie", backendKind: .emby,
                            backendBaseURLString: url, backendServerID: server,
                            backendUserID: user)
        }
        #expect(DownloadManager.persistedServer(of: metadata(server: "server-1", user: "user-1"),
                                                matches: server))
        #expect(!DownloadManager.persistedServer(of: metadata(server: "server-2", user: "user-1"),
                                                 matches: server))
        #expect(!DownloadManager.persistedServer(of: metadata(server: "server-1", user: "user-2"),
                                                 matches: server))
        // Rows without persisted identity conservatively claim.
        #expect(DownloadManager.persistedServer(of: metadata(server: nil, user: nil), matches: server))
    }

    @Test("Producer sessions never rebind captured work to another user on the same server")
    func cleanupSessionKeepsCapturedUser() async throws {
        let directory = try makeDirectory("session-user")

        let store = DownloadTestFiles.store(baseDirectory: directory)
        let (manager, _, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        signInEmby(manager.appModel)
        let server = URL(string: "https://emby.example")!
        let other = manager.cleanupSession(kind: .emby, server: server, token: "old", userID: "user-9")
        #expect(other.userID == "user-9")
        #expect(other.token == "old")
        let same = manager.cleanupSession(kind: .emby, server: server, token: "old", userID: "user-1")
        #expect(same.serverID == "server-1", "the live session is reused for the same user")
    }

    /// #687: cleanup owed since before the server's address changed still belongs to that server.
    @Test func plexCleanupFollowsTheServerToAnotherAddress() async throws {
        let directory = try makeDirectory("session-address")
        let store = DownloadTestFiles.store(baseDirectory: directory)
        let (manager, _, session) = makeManager(store: store, directory: directory)
        defer { session.invalidateInjectedSessionForTesting() }
        let lan = URL(string: "https://lan.example.test:32400")!
        let remote = URL(string: "https://remote.example.test:32400")!
        let server = PlexDevice(name: "One", clientIdentifier: "server-1", provides: "server",
                                connections: [.init(uri: lan.absoluteString, local: true, relay: false),
                                              .init(uri: remote.absoluteString, local: false, relay: false)])
        manager.appModel.applyPlexBrowseSession(accountToken: "account", servers: [server], selectedServer: server,
                                                serverToken: "token", baseURL: remote, isLocal: false,
                                                accountProfile: nil)
        let moved = manager.cleanupSession(kind: .plex, server: lan, token: "token", userID: nil)
        #expect(moved.serverID == "server-1")
        #expect(moved.baseURL == remote)
        let foreign = manager.cleanupSession(kind: .plex, server: URL(string: "https://other.example.test")!,
                                             token: "old", userID: nil)
        #expect(foreign.serverID == nil)
        #expect(foreign.token == "old")
    }

    // MARK: - Fixtures

    private func crashWindowMetadata(
        ratingKey: String, startedAt: Double = 123
    ) -> OfflineMetadata {
        let fingerprint = EmbyConvertRecoveryPolicy.Fingerprint(
            itemId: "item", quality: "Custom", profile: "profile", bitrate: 4_000_000,
            userId: "user-1")
        return OfflineMetadata(
            ratingKey: ratingKey, title: "Convert", type: "movie",
            backendKind: .emby, backendBaseURLString: "https://emby.example",
            backendServerID: "server-1", backendUserID: "user-1",
            downloadLane: .optimize, resumeMode: .serverPrepThenStatic,
            embyConvertJobBaselineIDs: [1, 2],
            embyConvertRecoveryFingerprint: fingerprint,
            embyConvertRecoveryStartedAtEpochSeconds: startedAt,
            embyConvertRecoveryPhase: .dispatchAmbiguous)
    }

    private func seedExpiredPreparingRow(in store: DownloadStore) throws -> DownloadAttemptKey {
        let key = DownloadAttemptKey(
            ratingKey: "emby:expired", attemptID: DownloadAttemptID(uuid: UUID()))
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Convert",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"),
            status: .preparing, metadata: crashWindowMetadata(ratingKey: key.ratingKey))
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        return key
    }

    private func signInEmby(_ appModel: AppModel) {
        appModel.embyServerBaseURL = URL(string: "https://emby.example")!
        appModel.embyAccessToken = "token"
        appModel.embyUserID = "user-1"
        appModel.embyServerID = "server-1"
    }

    private func makeManager(
        store: DownloadStore,
        directory: URL,
        journal: DownloadCleanupIntentJournal? = nil
    ) -> (DownloadManager, DownloadCleanupIntentJournal, BackgroundDownloadSession) {
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        let journal = journal ?? DownloadCleanupIntentJournal(
            directory: store.durableCleanupAuthorityDirectory)
        let manager = DownloadTestFiles.manager(
            appModel: AppModel(identity: PlatformClientIdentity.make(
                clientIdentifier: "cleanup-runner-\(UUID().uuidString)"), activeBackend: .emby),
            store: store, session: session, cleanupIntentJournal: journal,
            registerForBackgroundEvents: false)
        return (manager, journal, session)
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async -> Bool {
        await eventually(timeout: .seconds(10), interval: .milliseconds(20), predicate)
    }

    private func makeDirectory(_ label: String) throws -> URL {
        try DownloadTestFiles.makeDirectory("cleanup-runner-\(label)", downloadsSubdirectory: true)
    }
}
#endif
