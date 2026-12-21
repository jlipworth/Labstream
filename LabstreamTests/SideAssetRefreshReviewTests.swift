#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// PR #505 review regressions in the completed-row side-asset repair: the Plex source refresh
/// must not fetch chapter images from its raw chapter list (#504), and Pause All must keep launch
/// from restoring an inactive session that only side assets need, leaving it to Resume All (#494).
@Suite("Side-asset refresh review regressions", .downloadTestFiles, .serialized)
@MainActor
struct SideAssetRefreshReviewTests {
    nonisolated private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    @Test(arguments: [DownloadBackendKind.jellyfin, .emby])
    func mediaBrowserSubtitlesPreserveStreamIdentityAndAuth(_ backend: DownloadBackendKind) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        f.manager.setQueuePausedForTesting(false)
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.backendKind = backend
            $0.mediaSourceID = "source"
        }
        let requests = TestLockedBox<[URLRequest]>([])
        let stub = TestURLProtocolStub { request in
            requests.withValue { $0.append(request) }
            let body = Data("1\n00:00:00,000 --> 00:00:01,000\nTest\n\n".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { transport.invalidateAndCancel() }
        f.manager.optionalSideAssetSessionForTesting = transport
        let server = URL(string: "https://media.example.invalid/base")!
        let identity = MediaBrowserClientIdentity(client: "test", device: "test", deviceId: "test", version: "1")
        let part = Part(id: 1, key: "part", streams: [
            .init(id: 10, streamType: 3, codec: "pgs"),
            .init(id: 11, streamType: 3, index: 4, codec: "subrip"),
            .init(id: 12, streamType: 3, codec: "webvtt")
        ])
        func cache(source: String?, part: Part?) {
            if backend == .emby {
                f.manager.cacheEmbyTextSubtitles(for: f.key, itemId: "item", mediaSourceId: source, part: part,
                    server: server, token: "fixture", identity: identity, userId: "user")
            } else {
                f.manager.cacheJellyfinTextSubtitles(for: f.key, itemId: "item", mediaSourceId: source, part: part,
                    server: server, token: "fixture", identity: identity)
            }
        }
        let registry = f.manager.downloadWorkRegistry
        let before = registry.snapshot()
        cache(source: nil, part: part)
        cache(source: "", part: part)
        cache(source: "source", part: nil)
        #expect(registry.snapshot() == before)

        cache(source: "source", part: part)
        try #require(await p6AwaitTask(Task { await registry.waitForSideCacheForTesting(for: f.key) }))
        let paths = requests.value.compactMap { $0.url?.path }
        #expect(paths == ["/base/Videos/item/source/Subtitles/4/Stream.srt",
                          "/base/Videos/item/source/Subtitles/12/Stream.vtt"])
        for request in requests.value {
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(auth.contains("Token=\"fixture\""))
            #expect(auth.contains("UserId=\"user\"") == (backend == .emby))
            #expect(request.url?.query == nil)
        }
        let tracks = try #require(f.store.record(for: f.key)?.metadata?.offlineTextSubtitles)
        #expect(tracks.map(\.id) == [11, 12])
        #expect(tracks.map(\.displayName) == ["Subtitle 2", "Subtitle 3"])
        let destinations = [(11, "srt"), (12, "vtt")].map { id, ext in
            f.store.textSubtitleDestinationURL(ratingKey: f.key.ratingKey, streamID: id, ext: ext)
        }
        #expect(tracks.map(\.relativePath) == destinations.map(\.lastPathComponent))
        #expect(destinations.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        await f.finish()
    }

    enum SavedPart: CaseIterable {
        case reordered, legacy, removed

        var id: Int? {
            switch self {
            case .reordered: 10
            case .legacy: nil
            case .removed: 30
            }
        }
    }

    /// The refresh can rediscover two sets of side assets. Only the saved Part's
    /// endpoints may receive requests, even if Plex has reordered the media.
    @Test(arguments: SavedPart.allCases)
    func completedRepairDispatchesOnlyForTheSavedPart(_ part: SavedPart) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        f.manager.setQueuePausedForTesting(false)
        f.manager.appModel.serverBaseURL = URL(string: "https://plex.example.invalid:32400")!
        f.manager.appModel.serverToken = "fixture-token"
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.backendKind = .plex
            $0.mediaIndex = 0
            $0.partIndex = 0
            $0.sourcePartID = part.id
        }
        let row = try #require(f.store.record(for: f.key))
        let body = Data(#"""
            {"MediaContainer":{"Metadata":[{"ratingKey":"fixture","title":"Fixture","type":"movie","Media":[
              {"id":2,"Part":[{"id":20,"key":"/library/parts/20","indexes":"sd","Stream":[
                {"id":200,"streamType":3,"codec":"srt","key":"/library/streams/200"}]}]},
              {"id":1,"Part":[{"id":10,"key":"/library/parts/10","indexes":"sd","Stream":[
                {"id":100,"streamType":3,"codec":"srt","key":"/library/streams/100"}]}]}
            ]}]}}
            """#.utf8)
        let paths = TestLockedBox<[String]>([])
        let stub = TestURLProtocolStub { request in
            let url = request.url!
            paths.withValue { $0.append(url.path) }
            // The assertion is about transport admission. No cache files are needed.
            guard url.path.contains("/library/metadata/") else { throw URLError(.notConnectedToInternet) }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { transport.invalidateAndCancel() }
        f.manager.optionalSideAssetSessionForTesting = transport

        try #require(f.manager.rehydrateMissingOptionalSideAssets(
            record: row, attemptKey: f.key, kinds: [.plexBIF, .textSubtitles], reason: "test"))
        try #require(await p6AwaitTask(Task {
            let registry = f.manager.downloadWorkRegistry
            await registry.waitForWork(for: f.key, kind: .sideCache(.sourceMetadataRefresh))
            await registry.waitForSideCacheForTesting(for: f.key)
        }))
        let observed = paths.value
        #expect(observed.filter { $0.contains("/library/metadata/") }.count == 1)
        let assets = observed.filter { !$0.contains("/library/metadata/") }.sorted()
        #expect(assets == (part == .reordered ? ["/library/parts/10/indexes/sd", "/library/streams/100"] : []))
        await f.finish()
    }

    /// The saved list is [A@0 (cached), B@10s (missing)]. The saved-list worker's fetch of B
    /// fails and the worker exits; only then does the Plex refresh answer, with a rescanned list
    /// [A@0, X@5s]. Before the fix the refresh started a chapter worker from that raw list, which
    /// fetched X and published it as chapter 1, saved chapter B's index.
    @Test func plexRefreshNeverPublishesARawListChapterUnderASavedIndex() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        f.manager.setQueuePausedForTesting(false)
        let model = f.manager.appModel
        let server = URL(string: "https://plex.example.invalid:32400")!
        model.serverBaseURL = server
        model.serverToken = "fixture-token"
        let cached = f.store.chapterImageDestinationURL(ratingKey: f.key.ratingKey, index: 0)
        let slotB = f.store.chapterImageDestinationURL(ratingKey: f.key.ratingKey, index: 1)
        try Self.png.write(to: cached)
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.backendKind = .plex
            $0.chapters = [OfflineChapter(tag: "A", startTimeOffset: 0, thumb: "/a"),
                           OfflineChapter(tag: "B", startTimeOffset: 10_000, thumb: "/b")]
            $0.chapterImageRelativePaths = [0: cached.lastPathComponent]
        }
        let row = try #require(f.store.record(for: f.key))

        let metadataEntered = P6Acknowledgement<Bool>()
        let releaseMetadata = DispatchSemaphore(value: 0)
        let images = TestLockedBox<[String]>([])
        let body = Data(#"""
            {"MediaContainer":{"Metadata":[{"ratingKey":"fixture","title":"Fixture","type":"movie",
            "Chapter":[{"tag":"A","startTimeOffset":0,"thumb":"/a"},
                       {"tag":"X","startTimeOffset":5000,"thumb":"/x"}]}]}}
            """#.utf8)
        // `TestURLProtocolStub` answers inside `startLoading`, so a held metadata response would
        // also hold the chapter requests behind it. This stub answers off the loading thread.
        let stub = TestURLProtocolStub(dispatchAsync: true) { request in
            let url = request.url!
            if url.path.contains("/library/metadata/") {
                metadataEntered.signal(true)
                _ = releaseMetadata.wait(timeout: .now() + 15)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                        headerFields: ["Content-Type": "application/json"])!, body)
            }
            let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "url" }?.value ?? url.path
            images.withValue { $0.append(source) }
            if source.hasPrefix("/b") { throw URLError(.notConnectedToInternet) }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Self.png)
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { releaseMetadata.signal(); transport.invalidateAndCancel() }
        f.manager.optionalSideAssetSessionForTesting = transport

        #expect(f.manager.rehydrateMissingOptionalSideAssets(
            record: row, attemptKey: f.key, kinds: [.chapterImages, .textSubtitles], reason: "test"))
        #expect(await metadataEntered.wait(seconds: 10) == true)
        // The saved-list worker has failed B and exited before the refresh answers.
        try #require(await p6AwaitTask(Task {
            await f.manager.downloadWorkRegistry.waitForWork(
                for: f.key, kind: .sideCache(.chapterImages))
        }))
        #expect(images.value.contains { $0.hasPrefix("/b") })
        releaseMetadata.signal()
        try #require(await p6AwaitTask(Task {
            await f.manager.downloadWorkRegistry.waitForSideCacheForTesting(for: f.key)
        }))
        await f.manager.drainManagerOperationsForTesting()

        #expect(!images.value.contains { $0.hasPrefix("/x") }, "the raw refreshed list was fetched")
        #expect(!FileManager.default.fileExists(atPath: slotB.path),
                "another chapter's image was published under saved chapter B's index")
        let saved = try #require(f.store.record(for: f.key)?.metadata)
        #expect(saved.chapters?.map(\.tag) == ["A", "B"], "the saved timeline was replaced")
        #expect(saved.chapters?.map(\.startTimeOffset) == [0, 10_000])
        #expect(saved.chapterImageRelativePaths?[1] == nil)
        await f.finish()
    }

    @Test func thumbnailLearnedDuringChapterRepairIsPublishedInThisPass() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        f.manager.setQueuePausedForTesting(false)
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.backendKind = .plex
            $0.chapters = [OfflineChapter(tag: "A", startTimeOffset: 0, thumb: "/a"),
                           OfflineChapter(tag: "B", startTimeOffset: 10000)]
        }
        let metadata = try #require(f.store.record(for: f.key)?.metadata)
        let server = URL(string: "https://example.invalid")!
        let entered = P6Acknowledgement<Bool>()
        let release = DispatchSemaphore(value: 0)
        let stub = TestURLProtocolStub(dispatchAsync: true) { request in
            let url = request.url!
            let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "url" }?.value ?? url.path
            if source.hasPrefix("/a") {
                entered.signal(true)
                _ = release.wait(timeout: .now() + 15)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Self.png)
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { release.signal(); transport.invalidateAndCancel() }
        f.manager.optionalSideAssetSessionForTesting = transport
        f.manager.cacheChapterImages(for: f.key, item: metadata.makeMediaItem(), backend: .plex,
                                     server: server, token: "fixture")
        try #require(await entered.wait(seconds: 10) == true)
        let refreshed = MediaItem(ratingKey: metadata.ratingKey, title: "Fixture", type: "movie",
                                  chapters: [Chapter(startTimeOffset: 0, thumb: "/a"),
                                             Chapter(startTimeOffset: 10000, thumb: "/b")])
        let adoption = Task {
            await f.manager.adoptRefreshedChapterImages(for: f.key, metadata: metadata,
                currentItem: refreshed, backend: .plex, server: server, token: "fixture")
        }
        for _ in 0..<500 {
            if f.store.record(for: f.key)?.metadata?.chapters?.last?.thumb == "/b" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(f.store.record(for: f.key)?.metadata?.chapters?.last?.thumb == "/b")
        release.signal()
        await adoption.value
        try #require(await p6AwaitTask(Task { await f.manager.downloadWorkRegistry.waitForSideCacheForTesting(for: f.key) }))
        #expect(f.store.record(for: f.key)?.metadata?.chapterImageRelativePaths?[1] != nil)
        await f.finish()
    }

    enum DroppedEdge: CaseIterable { case busy, timeout, stale }

    @Test("S5 repair retries each lost observation", arguments: DroppedEdge.allCases)
    func droppedRepairEdge(_ edge: DroppedEdge) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        f.manager.setQueuePausedForTesting(false)
        f.manager.completedSideAssetInventories = [:]
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        if edge == .timeout {
            f.manager.sideAssetInventoryWillReadForTesting = { _ = release.wait(timeout: .now() + 10) }
            f.manager.sideAssetInventoryDeadlineForTesting = .after(0)
        }
        var observations = 0
        f.manager.sideAssetInventoryDidObserveForTesting = {
            observations += 1
            guard observations == 1 else { return }
            switch edge {
            case .busy:
                f.manager.rehydrateMissingOptionalSideAssetsForCompletedRows(reason: "foreground")
            case .timeout:
                release.signal()
                f.manager.sideAssetInventoryWillReadForTesting = nil
                f.manager.sideAssetInventoryDeadlineForTesting = nil
            case .stale:
                _ = await f.store.updateMetadataAsync(for: f.key) { $0.thumb = "/new" }
            }
        }
        f.manager.rehydrateMissingOptionalSideAssetsForCompletedRows(reason: "launch")
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        try #require(observations >= 1)
        if edge != .busy && observations == 1 {
            #expect(f.manager.completedSideAssetInventories[f.key] == nil)
        }
        await withKnownIssue("S5 (#493) dropped repair after \(edge)") {
            for _ in 0..<10 where observations == 1 { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(observations >= 2)
        }
        f.manager.sideAssetInventoryDidObserveForTesting = nil
        await f.finish()
    }

    enum DuringPromotion: CaseIterable { case noWrite, playbackPosition, newPart }

    /// S8. Hold the rename after the store took its snapshot. A playback
    /// position update leaves both the attempt and the media source intact.
    @Test(arguments: DuringPromotion.allCases)
    func promotionChecksTheSource(_ change: DuringPromotion) async throws {
        let files = try P6Fixture()
        let hold = P6Hold()
        let store = files.store(filesystem: .init(before: { operation, _ in
            if operation == .rename { hold.hit() }
        }))
        let row = files.record(status: .complete)
        try Data([1, 2, 3]).write(to: row.localURL)
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        let source = try #require(store.sideAssetSourceIdentity(for: key))
        let stable = files.directory.appendingPathComponent("fixture.poster.jpg")
        let stage = try #require(store.attemptStagingURL(for: key, stableURL: stable))
        try Self.png.write(to: stage)
        hold.arm()
        defer { hold.release.signal() }
        let publish = Task {
            await DownloadManager.promoteSideAsset(store: store, key: key, expectedSource: source,
                                                    stagingURL: stage, stableURL: stable)
        }
        try #require(await hold.acknowledgement.wait(seconds: 5) == true)
        if change != .noWrite {
            let update = store.submitMetadata(for: key) { metadata in
                if change == .newPart { metadata.sourcePartID = 42 }
                else { metadata.localPlaybackPositionMs = 12_000 }
            }
            try #require(await store.resolve(update, deadline: .after(5)) == .applied)
        }
        let sameSource = store.sideAssetSourceIdentity(for: key) == source
        try #require(sameSource == (change != .newPart) && hold.isHeld)
        hold.release.signal()
        let promoted = await publish.value
        // Rejection can leave the attempt's reusable staging path in place.
        // Only a successful rename should publish the bytes at the stable path.
        #expect(FileManager.default.fileExists(atPath: stable.path) == promoted)
        if promoted {
            #expect(!FileManager.default.fileExists(atPath: stage.path))
            #expect(try Data(contentsOf: stable) == Self.png)
        }
        withKnownIssue("#496: a position write discards a poster for the same source") {
            #expect(promoted == sameSource)
        } when: { change == .playbackPosition }
    }

    /// Under Pause All launch asks for no side-asset-only backend (and so restores no inactive
    /// session, with its network discovery). Resume All's pass hydrates the owed backend from its
    /// own inventory; an ordinary edge afterwards hydrates nothing.
    @Test func pauseAllDefersSideAssetHydrationToResumeAll() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        #expect(f.manager.appModel.activeBackend == .plex)
        // A completed Jellyfin row (the backend that is not selected) misses its poster.
        _ = await f.store.updateMetadataAsync(for: f.key) {
            $0.backendKind = .jellyfin
            $0.thumb = "jellyfin://item/fixture/Primary"
        }
        f.manager.refreshRecords()
        let hydrated = TestLockedBox<[DownloadBackendKind]>([])
        f.manager.completedSideAssetSessionHydrator = { backend in
            hydrated.withValue { $0.append(backend) }
        }
        f.manager.setQueuePausedForTesting(false)
        #expect(await f.manager.backendsOwingCompletedSideAssets() == [.jellyfin],
                "fixture: the row owes a side asset on the inactive backend")

        f.manager.setQueuePausedForTesting(true)
        #expect(await f.manager.backendsOwingCompletedSideAssets().isEmpty,
                "launch under Pause All must not hydrate a backend for side assets alone")
        f.manager.rehydrateMissingOptionalSideAssetsForCompletedRows(reason: "session_restored")
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        #expect(hydrated.value.isEmpty)

        f.manager.resumeQueue()
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        #expect(hydrated.value == [.jellyfin], "Resume All must hydrate the owed backend")
        #expect(!f.manager.completedSideAssetHydrationOwed)

        // An ordinary repair edge does not restore inactive sessions.
        f.manager.rehydrateMissingOptionalSideAssetsForCompletedRows(reason: "foreground")
        try #require(await p6AwaitTask(f.manager.completedSideAssetInventoryWorker))
        #expect(hydrated.value == [.jellyfin])
        f.manager.completedSideAssetSessionHydrator = nil
        await f.finish()
    }
}
#endif
