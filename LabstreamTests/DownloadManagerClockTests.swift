#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #510: the manager's stall and speed decisions follow the injected download clock. No test here
/// touches the system clock, and every backend is signed out, so nothing reaches the network.
@MainActor
@Suite("Download manager clock", .downloadTestFiles, .serialized)
struct DownloadManagerClockTests {
    /// Real time barely moves in these tests, so only this clock can produce these answers.
    private final class TestClock {
        var seconds: TimeInterval = 0
        var asleep: TimeInterval = 0

        var reading: DownloadClockReading {
            DownloadClockReading(time: DownloadElapsedTime(seconds: seconds), asleep: asleep)
        }

        func sleep(_ duration: TimeInterval) {
            seconds += duration
            asleep += duration
        }
    }

    @Test("A row's speed is measured on the download clock")
    func rowSpeed() async throws {
        let clock = TestClock()
        let store = try makeStore("speed")
        let (manager, session) = makeManager(store: store, clock: clock)
        defer { session.invalidateInjectedSessionForTesting() }
        try #require(await manager.awaitStartupRecoveryForTesting())
        let key = try seedForwardOnlyRow(in: store, bytes: 1_000)
        manager.refreshRecords()
        #expect(manager.downloadSpeed[key.ratingKey] == nil)

        clock.seconds += 1
        _ = store.submitProgress(for: key, bytes: 3_000, progress: 0)
        manager.refreshRecords()
        #expect(manager.downloadSpeed[key.ratingKey] == 2_000)
    }

    @Test("A stall is judged on the download clock, with a fresh interval after sleep")
    func stallAfterSleep() async throws {
        let clock = TestClock()
        let store = try makeStore("stall")
        let (manager, session) = makeManager(store: store, clock: clock)
        defer { session.invalidateInjectedSessionForTesting() }
        try #require(await manager.awaitStartupRecoveryForTesting())
        let key = try seedForwardOnlyRow(in: store, bytes: 1_000)
        manager.activeJobs.insert(key.ratingKey)
        manager.refreshRecords()

        // Refresh as often as the watchdog does: a longer gap counts as a suspended app.
        for _ in 0..<5 { clock.seconds += 15; manager.refreshRecords() }
        clock.sleep(3_600)
        manager.refreshRecords()
        for step in [15.0, 15, 15, 15, 15, 14] { clock.seconds += step; manager.refreshRecords() }
        // A verdict is queued by a main-actor task; this later one runs after it.
        await Task { @MainActor in }.value
        await manager.drainManagerOperationsForTesting()
        #expect(store.lifecycleState(for: key)?.lifecycle == .transferring)

        clock.seconds += 1
        manager.refreshRecords()
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(20)) {
            store.lifecycleState(for: key)?.history.lastFailure != nil
        })
    }

    // MARK: - Fixtures

    private func makeStore(_ label: String) throws -> DownloadStore {
        DownloadTestFiles.store(baseDirectory: try DownloadTestFiles.makeDirectory(
            "manager-clock-\(label)", downloadsSubdirectory: true))
    }

    private func makeManager(store: DownloadStore,
                             clock: TestClock) -> (DownloadManager, BackgroundDownloadSession) {
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        let appModel = AppModel(identity: PlatformClientIdentity.make(
            clientIdentifier: "manager-clock-\(UUID().uuidString)"), activeBackend: .jellyfin)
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
            registerForBackgroundEvents: false, downloadClock: { clock.reading })
        return (manager, session)
    }

    private func seedForwardOnlyRow(in store: DownloadStore, bytes: Int) throws -> DownloadAttemptKey {
        let key = DownloadAttemptKey(ratingKey: "jellyfin:clock", attemptID: DownloadAttemptID(uuid: UUID()))
        let record = DownloadRecord(
            ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Item",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"), status: .queued,
            metadata: OfflineMetadata(ratingKey: key.ratingKey, title: "Item", type: "movie",
                                      backendKind: .jellyfin, downloadLane: .optimize,
                                      resumeMode: .liveForwardOnly))
        #expect(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        _ = store.submitProgress(for: key, bytes: bytes, progress: 0)
        try #require(store.lifecycleState(for: key)?.lifecycle == .transferring)
        return key
    }
}
#endif
