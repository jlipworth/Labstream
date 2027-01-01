#if !os(tvOS)
import AVFoundation
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

// MARK: - P7OfflineSubtitleTests

@Suite(.downloadTestFiles, .serialized)
@MainActor
struct P7OfflineSubtitleTests {
    private let preferences = TestUserDefaults()
    private func asset() async throws -> (AVURLAsset, AVMediaSelectionGroup) {
        // Generated one-second black frame + tx3g, without server/media metadata.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/P7/embedded-tx3g.mp4")
        let asset = AVURLAsset(url: file)
        let embedded = try #require(try await asset.loadMediaSelectionGroup(for: .legible))
        try #require(!embedded.options.isEmpty)
        return (asset, embedded)
    }

    private func awaitReadyToPlay(_ item: AVPlayerItem) async throws {
        if item.status == .readyToPlay { return }
        let ready = P6Acknowledgement<AVPlayerItem.Status>()
        let observation = item.observe(\.status, options: [.initial, .new]) { observed, _ in
            if observed.status != .unknown {
                ready.signal(observed.status)
            }
        }
        defer { observation.invalidate() }
        let status = await ready.wait(seconds: 30)
        try #require(status == .readyToPlay, "AVPlayerItem did not reach readyToPlay (status=\(String(describing: status)))")
    }

    private func controller(asset: AVURLAsset,
                            loader: @escaping OfflineSubtitleCueLoader) async throws -> PlaybackController {
        let identity = PlatformClientIdentity.make(clientIdentifier: "p7-subtitles")
        let controller = PlaybackController(item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie"),
            sessionSource: .offline(.init(fileURL: asset.url, textSubtitles: [
                .init(id: 1, displayName: "Fixture sidecar", relativePath: "fixture.srt")])),
            identity: identity, client: PlexClient(identity: identity), offlineSubtitleCueLoader: loader,
            trackPreferenceDefaults: preferences.defaults)
        let item = AVPlayerItem(asset: asset)
        controller.player.replaceCurrentItem(with: item)
        try await awaitReadyToPlay(item)
        return controller
    }

    @Test func embeddedAndSidecarAppearInOneMenu() async throws {
        let (asset, _) = try await asset()
        let loads = Mutex(0)
        let controller = try await controller(asset: asset, loader: { _ in
            loads.withLock { $0 += 1 }
            return []
        })
        defer { controller.stop() }
        let menu = try #require(try await controller.loadSubtitleTracks())
        #expect(menu.tracks.filter { $0.displayName == "Off" }.count == 1)
        #expect(menu.tracks.contains { $0.id == .offlineSidecar(1) })
        #expect(loads.withLock { $0 } == 0)
        #expect(menu.tracks.contains { $0.id == .avFoundation(0) })
    }

    @Test func sidecarAndOffRevokeEmbeddedSelection() async throws {
        let (asset, group) = try await asset()
        let controller = try await controller(asset: asset, loader: { _ in
            [.init(startMs: 0, endMs: 1_000, text: "Fixture")]
        })
        defer { controller.stop() }
        let embedded = PlaybackSubtitleTrack(displayName: "Embedded",
            mechanism: .avFoundation(index: 0, option: group.options[0]))
        try await controller.selectSubtitle(embedded)
        try #require(await eventually(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) == group.options[0]
        })
        let menu = try #require(try await controller.loadSubtitleTracks())
        let sidecar = try #require(menu.tracks.first { $0.id == .offlineSidecar(1) })
        let off = try #require(menu.tracks.first { $0.displayName == "Off" })
        try await controller.selectSubtitle(sidecar)
        #expect(await eventually(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) == nil
        })
        try await controller.selectSubtitle(off)
        #expect(await eventually(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) == nil
        })
        #expect(controller.offlineSubtitleOverlay.text == nil)
    }

    @Test(arguments: [false, true])
    func embeddedSelectionInvalidatesPendingSidecarParse(fromDetail: Bool) async throws {
        let entered = P6Acknowledgement<Bool>()
        let release = P6Acknowledgement<Bool>()
        let (asset, group) = try await asset()
        let f = try await P7PlaybackFixture(status: .complete)
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.offlineTextSubtitles = [.init(id: 1, displayName: "Fixture sidecar", relativePath: "fixture.srt")]
        }
        let controller = try await (fromDetail ? f.detailController() : f.libraryController())
        controller.trackPreferenceDefaults = preferences.defaults
        let item = AVPlayerItem(asset: asset)
        controller.player.replaceCurrentItem(with: item)
        try await awaitReadyToPlay(item)
        controller.setOfflineSubtitleCueLoaderForP7Testing { _ in
            entered.signal(true)
            _ = await release.wait()
            return [.init(startMs: 0, endMs: 1_000, text: "Fixture")]
        }
        defer { controller.stop(); release.signal(true) }
        let menu = try #require(try await controller.loadSubtitleTracks())
        let sidecar = try #require(menu.tracks.first { $0.id == .offlineSidecar(1) })
        let selection = Task { try await controller.selectSubtitle(sidecar) }
        try #require(await entered.wait(seconds: 30) == true, "the sidecar was never parsed")
        try await controller.selectSubtitle(.init(displayName: "Embedded",
            mechanism: .avFoundation(index: 0, option: group.options[0])))
        release.signal(true)
        try await selection.value
        let after = try #require(try await controller.loadSubtitleTracks())
        #expect(after.selectedID == .avFoundation(0))
        #expect(controller.offlineSubtitleOverlay.text == nil)
        controller.stop()
        await f.finish()
    }

}

// MARK: - P7SubtitleSourceRecoveryTests

struct P7SubtitleSourceRecoveryTests {
    @Test func convertedOutputCannotReplaceOriginalSubtitleSource() throws {
        let source = Part(id: 1, key: "/Items/fixture/media/source-s", streams: [
            Stream(id: 7, streamType: StreamType.subtitle.rawValue, codec: "srt")])
        let converted = Part(id: 2, key: "/Items/fixture/media/output-c")
        var metadata = OfflineMetadata(ratingKey: "fixture", title: "Fixture", type: "movie",
            backendKind: .emby, mediaSourceID: "output-c")
        metadata.mediaIndex = 0
        metadata.partIndex = 0
        // Current v5 coding has no subtitle-origin identity. Preserve an unknown future field
        // in the fixture without adding it to the production persisted schema in P7.1.
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata)) as? [String: Any])
        json["textSubtitleSourceMediaSourceID"] = "source-s"
        let reloaded = try JSONDecoder().decode(OfflineMetadata.self,
            from: JSONSerialization.data(withJSONObject: json))
        let reordered = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
            Media(id: 2, part: [converted]), Media(id: 1, part: [source])])
        let selected = DownloadManager.subtitleRepairPart(item: reordered, metadata: reloaded)
        do {
            #expect(selected?.key == source.key)
            #expect(selected?.streams?.contains { $0.id == 7 } == true)
        }
    }
    @Test(arguments: [false, true])
    func missingOrAmbiguousOriginalNeverSelectsSibling(ambiguous: Bool) throws {
        let metadata = OfflineMetadata(ratingKey: "fixture", title: "Fixture", type: "movie",
            backendKind: .emby, mediaSourceID: "output-c")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata)) as? [String: Any])
        json["textSubtitleSourceMediaSourceID"] = "source-s"
        let reloaded = try JSONDecoder().decode(OfflineMetadata.self,
            from: JSONSerialization.data(withJSONObject: json))
        let output = Media(id: 1, part: [Part(id: 1, key: "/Items/fixture/media/output-c")])
        let source = Media(id: 2, part: [Part(id: 2, key: "/Items/fixture/media/source-s")])
        let item = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie",
            media: ambiguous ? [output, source, source] : [output])
        let selected = DownloadManager.subtitleRepairPart(item: item, metadata: reloaded)
        do { #expect(selected == nil) }
    }
}

// MARK: - P7SideAssetOrderingTests

@Suite("P7 ordered side work", .downloadTestFiles, .serialized)
@MainActor
struct P7SideAssetOrderingTests {
    @Test(arguments: [false, true], [false, true])
    func lateParkCannotOvertakeResumeOrCancel(fetchEntry: Bool, cancel: Bool) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let owner = DownloadManager.sideAssetOwner(for: f.key)
        let entered = P6Acknowledgement<Bool>()
        let release = P6Acknowledgement<Bool>()
        let oldDelivered = P6Acknowledgement<Bool>()
        let newDelivered = P6Acknowledgement<Bool>()
        f.manager.optionalSideAssetControlWillDeliver = { command, candidate, isFetch in
            if candidate == owner, command == .park(true), isFetch == fetchEntry {
                entered.signal(true)
                _ = await release.wait()
            }
        }
        f.manager.optionalSideAssetControlDidDeliver = { command, candidate, _ in
            if candidate == owner {
                if command == .park(true) { oldDelivered.signal(true) }
                else { newDelivered.signal(true) }
            }
        }
        var fetch: Task<Data, any Error>?
        if fetchEntry {
            f.manager.setQueuePausedForTesting(true)
            let source = try #require(f.store.sideAssetSourceIdentity(for: f.key))
            fetch = Task { try await f.manager.fetchOptionalSideAsset(
                URLRequest(url: URL(string: "https://media.invalid/fixture")!),
                // Not the poster: its fetch has its own owner that a pause never parks.
                for: f.key, source: source, kind: .chapterImages) }
        } else {
            f.manager.setOptionalSideAssetHydrationParked(true, for: f.key)
        }
        #expect(await entered.wait(seconds: 30) == true)
        if cancel { f.manager.cancelOptionalSideAssetHydration(for: f.key) }
        else {
            f.manager.setQueuePausedForTesting(false)
            f.manager.setOptionalSideAssetHydrationParked(false, for: f.key)
        }
        #expect(await newDelivered.wait(seconds: 30) == true)
        // Another exact owner does not wait on the held owner's command.
        let other = SideAssetOwner(rawValue: "unrelated")
        await f.manager.sideAssetFetchCoordinator.setParked(false, for: other)
        let otherData = try await f.manager.sideAssetFetchCoordinator.fetch(
            origin: .init(rawValue: "fixture-origin"), owner: other,
            requestKey: .init(rawValue: "fixture-request")) { Data([1]) }
        #expect(otherData == Data([1]))
        release.signal(true)
        #expect(await oldDelivered.wait(seconds: 30) == true)
        let parked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(owner)
        do { #expect(!parked) }
        fetch?.cancel()
        await f.manager.sideAssetFetchCoordinator.cancel(owner: owner)
        if let fetch { _ = await fetch.result }
        f.manager.optionalSideAssetControlWillDeliver = nil
        f.manager.optionalSideAssetControlDidDeliver = nil
        await f.finish()
    }
    @Test func posterFetchIsNotParkedByAPausedQueue() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let attemptOwner = DownloadManager.sideAssetOwner(for: f.key)
        let posterOwner = DownloadManager.posterSideAssetOwner(for: f.key)
        let parkedAttempt = P6Acknowledgement<Bool>()
        f.manager.optionalSideAssetControlDidDeliver = { command, candidate, _ in
            if candidate == attemptOwner, command == .park(true) { parkedAttempt.signal(true) }
        }
        f.manager.setQueuePausedForTesting(true)
        let source = try #require(f.store.sideAssetSourceIdentity(for: f.key))
        let poster = Task { try await f.manager.fetchOptionalSideAsset(
            URLRequest(url: URL(string: "https://media.invalid/poster")!),
            for: f.key, source: source, kind: .poster) }
        // The poster request reaches the transport (and fails on the invalid host) while paused.
        _ = await poster.result
        var posterParked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(posterOwner)
        #expect(!posterParked)
        // Any other payload of the same attempt is still parked by the pause.
        let chapters = Task { try await f.manager.fetchOptionalSideAsset(
            URLRequest(url: URL(string: "https://media.invalid/chapter")!),
            for: f.key, source: source, kind: .chapterImages) }
        #expect(await parkedAttempt.wait(seconds: 30) == true)
        let attemptParked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(attemptOwner)
        #expect(attemptParked)
        posterParked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(posterOwner)
        #expect(!posterParked)
        chapters.cancel()
        await f.manager.sideAssetFetchCoordinator.cancel(owner: attemptOwner)
        _ = await chapters.result
        f.manager.setQueuePausedForTesting(false)
        f.manager.optionalSideAssetControlDidDeliver = nil
        await f.finish()
    }

    /// #482 (TLA+ S1): a cancel that keeps the row and attempt closes the poster's owner too. A
    /// later poster fetch must reopen it rather than throw `CancellationError` uncharged for the
    /// rest of the launch.
    @Test func posterFetchReopensAnOwnerAKeptAttemptCancelClosed() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let posterOwner = DownloadManager.posterSideAssetOwner(for: f.key)
        let cancelled = P6Acknowledgement<Bool>()
        let registered = P6Acknowledgement<Bool>()
        f.manager.optionalSideAssetControlDidDeliver = { command, candidate, isFetch in
            guard candidate == posterOwner else { return }
            if command == .cancel { cancelled.signal(true) }
            if command == .park(false), isFetch { registered.signal(true) }
        }
        f.manager.cancelOptionalSideAssetHydration(for: f.key)
        #expect(await cancelled.wait(seconds: 10) == true)
        let source = try #require(f.store.sideAssetSourceIdentity(for: f.key))
        let poster = Task { try await f.manager.fetchOptionalSideAsset(
            URLRequest(url: URL(string: "https://media.invalid/poster")!),
            for: f.key, source: source, kind: .poster) }
        #expect(await registered.wait(seconds: 10) == true)
        // The request reaches the transport (and fails on the invalid host); it is not refused
        // at the coordinator's entry by the cancelled owner.
        if case .failure(let error) = await poster.result {
            #expect(!(error is CancellationError))
        }
        f.manager.optionalSideAssetControlDidDeliver = nil
        await f.finish()
    }

    /// #483 (TLA+ S2): behind Pause All a completed row's fetch entry parks the attempt's owner.
    /// Resume All must unpark it: the row's tasks stay registered, so the repair pass starts
    /// nothing that would.
    @Test func resumeAllUnparksACompletedRowParkedBehindPauseAll() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let owner = DownloadManager.sideAssetOwner(for: f.key)
        let parked = P6Acknowledgement<Bool>()
        let unparked = P6Acknowledgement<Bool>()
        f.manager.optionalSideAssetControlDidDeliver = { command, candidate, isFetch in
            guard candidate == owner else { return }
            if command == .park(true), isFetch { parked.signal(true) }
            // Only Resume All's own command, not a fetch entry of a new repair task.
            if command == .park(false), !isFetch { unparked.signal(true) }
        }
        f.manager.setQueuePausedForTesting(true)
        let source = try #require(f.store.sideAssetSourceIdentity(for: f.key))
        let chapters = Task { try await f.manager.fetchOptionalSideAsset(
            URLRequest(url: URL(string: "https://media.invalid/chapter")!),
            for: f.key, source: source, kind: .chapterImages) }
        #expect(await parked.wait(seconds: 10) == true)
        let parkedBehindPause = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(owner)
        #expect(parkedBehindPause)
        f.manager.resumeQueue()
        #expect(await unparked.wait(seconds: 10) == true)
        let stillParked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(owner)
        #expect(!stillParked)
        chapters.cancel()
        await f.manager.sideAssetFetchCoordinator.cancel(owner: owner)
        _ = await chapters.result
        f.manager.optionalSideAssetControlDidDeliver = nil
        await f.finish()
    }

    /// F3 (#474): a transfer that finishes as a user pause lands still finalizes and completes.
    /// The pause parked the attempt's owner and a finished row has no Resume, so the publishing
    /// finalizer's admission unparks it. Behind Pause All it stays parked for Resume All.
    @Test func finishedBodyUnparksTheOwnerItsPauseParked() async throws {
        let f = try await P7PlaybackFixture(status: .paused)
        let owner = DownloadManager.sideAssetOwner(for: f.key)
        let parked = P6Acknowledgement<Bool>()
        let unparked = P6Acknowledgement<Bool>()
        f.manager.optionalSideAssetControlDidDeliver = { command, candidate, isFetch in
            guard candidate == owner, !isFetch else { return }
            if command == .park(true) { parked.signal(true) }
            if command == .park(false) { unparked.signal(true) }
        }
        f.manager.setOptionalSideAssetHydrationParked(true, for: f.key)
        #expect(await parked.wait(seconds: 10) == true)
        // Pause All holds it: nothing is sent.
        f.manager.setQueuePausedForTesting(true)
        f.manager.unparkOptionalSideAssetsForFinishedBody(f.key)
        f.manager.setQueuePausedForTesting(false)
        let heldBehindPauseAll = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(owner)
        #expect(heldBehindPauseAll)
        // Drive the session's actual broker callback. A finalizer already
        // owns the slot, so the unpark must happen before deduplication.
        _ = try f.files.working(f.store, f.key)
        let release = P6Acknowledgement<Bool>()
        let running = Task { _ = await release.wait(seconds: 10) }
        let registry = f.manager.downloadWorkRegistry
        let token = registry.register(running, for: f.key, kind: .finalizer)
        defer {
            release.signal(true)
            registry.complete(key: f.key, token: token)
        }
        let session = f.session
        let id = f.key.ratingKey
        try #require(await Task.detached {
            session.finalizeCompletedStaticRangeFile(ratingKey: id, validationLabel: "fixture")
        }.value)
        #expect(await unparked.wait(seconds: 10) == true)
        let stillParked = await f.manager.sideAssetFetchCoordinator.isParkedForP7Testing(owner)
        #expect(!stillParked)
        f.manager.optionalSideAssetControlDidDeliver = nil
        await f.finish()
    }

    @Test func cancellationFencesOldRegistrationButAllowsLaterRepairPass() async throws {
        let coordinator = SideAssetFetchCoordinator()
        let owner = SideAssetOwner(rawValue: "fixture-owner")
        await coordinator.applyDownloadControl(.cancel, owner: owner, version: 2)
        await coordinator.applyDownloadControl(.park(true), owner: owner, version: 1, registration: true)
        await coordinator.applyDownloadControl(.park(false), owner: owner, version: 3)
        await #expect(throws: CancellationError.self) {
            try await coordinator.fetch(origin: .init(rawValue: "fixture-origin"), owner: owner,
                requestKey: .init(rawValue: "cancelled")) { Data([1]) }
        }
        // Completion releases optional work too; a later foreground repair is a new admission.
        await coordinator.applyDownloadControl(.park(false), owner: owner, version: 4, registration: true)
        #expect(try await coordinator.fetch(origin: .init(rawValue: "fixture-origin"), owner: owner,
            requestKey: .init(rawValue: "repair")) { Data([2]) } == Data([2]))
    }

}
#endif
