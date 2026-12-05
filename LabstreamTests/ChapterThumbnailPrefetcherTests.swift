import Foundation
import PMSKit
import XCTest
@testable import Labstream

@MainActor
final class ChapterThumbnailPrefetcherTests: XCTestCase {
    // MARK: - Order

    func testOrderStartsAtCurrentChapterAndAlternatesOutward() {
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 10, currentIndex: 4, limit: 80),
                       [4, 5, 3, 6, 2, 7, 1, 8, 0, 9])
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 5, currentIndex: nil, limit: 80),
                       [0, 1, 2, 3, 4])
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 5, currentIndex: 4, limit: 80),
                       [4, 3, 2, 1, 0])
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 1, currentIndex: 0, limit: 80), [0])
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 0, currentIndex: nil, limit: 80), [])
    }

    func testOrderIsBoundedByCacheCapacitySoNearestChaptersAreNeverEvicted() {
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 10, currentIndex: 4, limit: 3),
                       [4, 5, 3])
        XCTAssertEqual(ChapterThumbnailPrefetcher.order(chapterCount: 200, currentIndex: 100, limit: 80).count,
                       80)
        XCTAssertEqual(Set(ChapterThumbnailPrefetcher.order(chapterCount: 64, currentIndex: 20, limit: 80)),
                       Set(0..<64))
    }

    // MARK: - Prefetch run

    func testPrefetchWarmsSessionCacheInOutwardOrderAfterDelay() async throws {
        let cache = makeCache()
        let recorder = RequestRecorder()
        let delays = DelayRecorder()
        let prefetcher = ChapterThumbnailPrefetcher(
            cache: cache,
            owner: ChapterThumbnailPrefetcher.makeOwner(),
            dataLoader: { request in
                await recorder.record(request)
                return Self.onePixelPNG
            },
            sleep: { await delays.record($0) },
            cancelOwner: { _ in })

        prefetcher.schedule(after: .seconds(5), plan: { Self.plan(count: 5, current: 2) },
                            shouldContinue: { true })
        XCTAssertEqual(prefetcher.phase, .scheduled)
        try await waitForPhase { prefetcher.phase == .finished }

        let recordedDelays = await delays.values
        XCTAssertEqual(recordedDelays, [.seconds(5)])
        let paths = await recorder.paths
        XCTAssertEqual(paths, ["/2", "/3", "/1", "/4", "/0"])
        XCTAssertEqual(cache.countForTesting, 5)
        XCTAssertTrue(ChapterThumbnailPrefetcher.makeOwner().isBackground)

        // Idempotent once finished: re-arming on the next `.playing` does no new work.
        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 5, current: 2) },
                            shouldContinue: { true })
        XCTAssertEqual(prefetcher.phase, .finished)
    }

    /// The bug: every panel open re-fetched every thumbnail through the 1/s pacer. A panel opened
    /// after the session prefetch (or a second time) must render every card from the session cache.
    func testPanelReopenAfterPrefetchRendersWarmWithoutAnyTransfer() async throws {
        let cache = makeCache()
        let prefetcher = ChapterThumbnailPrefetcher(
            cache: cache, dataLoader: { _ in Self.onePixelPNG },
            sleep: { _ in }, cancelOwner: { _ in })
        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 4, current: 0) },
                            shouldContinue: { true })
        try await waitForPhase { prefetcher.phase == .finished }

        let transfers = TestCounter()
        for _ in 0..<2 { // first open, then close + reopen
            for index in 0..<4 {
                let image = try await ChapterThumbnailLoader.image(
                    for: Self.request(index), cache: cache,
                    dataLoader: { _ in
                        await transfers.increment()
                        return Self.onePixelPNG
                    })
                XCTAssertNotNil(image)
            }
        }
        let transferCount = await transfers.value
        XCTAssertEqual(transferCount, 0)
    }

    func testCancelEndsInFlightPrefetchAndReleasesItsCoordinatorOwner() async throws {
        let cache = makeCache()
        let gate = TestGate()
        let recorder = RequestRecorder()
        let cancelled = TestLockedBox<[SideAssetOwner]>([])
        let owner = ChapterThumbnailPrefetcher.makeOwner()
        let prefetcher = ChapterThumbnailPrefetcher(
            cache: cache, owner: owner,
            dataLoader: { request in
                await recorder.record(request)
                await gate.wait()
                try Task.checkCancellation()
                return Self.onePixelPNG
            },
            sleep: { _ in },
            cancelOwner: { cancelledOwner in cancelled.withValue { $0.append(cancelledOwner) } })

        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 6, current: 3) },
                                shouldContinue: { true })
        try await waitForAsync { await recorder.paths.count == 1 }
        XCTAssertEqual(prefetcher.phase, .running)

        prefetcher.cancel()
        XCTAssertEqual(prefetcher.phase, .idle)
        await gate.open()
        try await waitForAsync { cancelled.value == [owner] }
        // Give a stale loop every chance to continue; it must not issue another request.
        for _ in 0..<50 { await Task.yield() }
        let paths = await recorder.paths
        XCTAssertEqual(paths, ["/3"])
        XCTAssertEqual(cache.countForTesting, 0)
        XCTAssertEqual(prefetcher.phase, .idle)
    }

    func testPrefetchYieldsWhileStalledAndCanBeRearmed() async throws {
        let cache = makeCache()
        let recorder = RequestRecorder()
        let allowed = TestLockedBox(false)
        let prefetcher = ChapterThumbnailPrefetcher(
            cache: cache,
            dataLoader: { request in
                await recorder.record(request)
                return Self.onePixelPNG
            },
            sleep: { _ in }, cancelOwner: { _ in })

        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 3, current: 0) },
                            shouldContinue: { allowed.value })
        try await waitForPhase { prefetcher.phase == .idle }
        let pathsWhileStalled = await recorder.paths
        XCTAssertEqual(pathsWhileStalled, [])

        allowed.withValue { $0 = true }
        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 3, current: 0) },
                            shouldContinue: { allowed.value })
        try await waitForPhase { prefetcher.phase == .finished }
        let paths = await recorder.paths
        XCTAssertEqual(paths, ["/0", "/1", "/2"])
    }

    func testConsecutiveFailuresStopSpeculativeTraffic() async throws {
        let cache = makeCache()
        let recorder = RequestRecorder()
        let prefetcher = ChapterThumbnailPrefetcher(
            cache: cache,
            dataLoader: { request in
                await recorder.record(request)
                throw SideAssetFetchError.httpStatus(429)
            },
            sleep: { _ in }, cancelOwner: { _ in })
        prefetcher.schedule(after: .zero, plan: { Self.plan(count: 10, current: 0) },
                            shouldContinue: { true })
        try await waitForPhase { prefetcher.phase == .finished }
        let paths = await recorder.paths
        XCTAssertEqual(paths.count, ChapterThumbnailPrefetcher.maximumConsecutiveFailures)
    }

    // MARK: - Controller ownership

    func testControllerOwnsCacheAcrossPanelReopenAndStopReleasesIt() async throws {
        let controller = makeOfflineController(chapterCount: 3)
        let cache = controller.chapterThumbnailCache
        let transfers = TestCounter()
        let loader: ChapterThumbnailLoader.DataLoader = { _ in
            await transfers.increment()
            return Self.onePixelPNG
        }
        // Panel open #1 and #2 both read the controller's cache (the view no longer owns one).
        for _ in 0..<2 {
            _ = try await ChapterThumbnailLoader.image(
                for: Self.request(0), cache: controller.chapterThumbnailCache, dataLoader: loader)
        }
        XCTAssertTrue(controller.chapterThumbnailCache === cache)
        let transferCount = await transfers.value
        XCTAssertEqual(transferCount, 1)
        XCTAssertEqual(cache.countForTesting, 1)

        // Offline sessions never prefetch (their thumbnails are local files).
        controller.observeTimeControlStatus(.playing)
        XCTAssertEqual(controller.chapterThumbnailPrefetcher.phase, .idle)

        // A prefetch that is still pending when playback stops is cancelled with the session.
        controller.chapterThumbnailPrefetcher.schedule(
            after: .seconds(3_600), plan: { nil }, shouldContinue: { true })
        XCTAssertEqual(controller.chapterThumbnailPrefetcher.phase, .scheduled)
        controller.stop()
        XCTAssertEqual(controller.chapterThumbnailPrefetcher.phase, .idle)
        XCTAssertEqual(cache.countForTesting, 0)

        // A stopped session never re-arms.
        controller.armChapterThumbnailPrefetchIfReady()
        XCTAssertEqual(controller.chapterThumbnailPrefetcher.phase, .idle)
    }

    func testSessionCacheLimitsCoverAFullChapterList() {
        let limits = ChapterThumbnailImageCache.Limits.sessionDefault
        let thumbnailBytes = 480 * 270 * 4
        XCTAssertGreaterThanOrEqual(limits.maximumCount, 64)
        XCTAssertGreaterThanOrEqual(limits.maximumPixelBytes / thumbnailBytes, 64)
        XCTAssertLessThanOrEqual(limits.maximumPixelBytes, 64 * 1_024 * 1_024)
    }

    // MARK: - Fixtures

    private func makeCache() -> ChapterThumbnailImageCache {
        ChapterThumbnailImageCache(limits: .init(maximumCount: 80, maximumPixelBytes: 1_024 * 1_024),
                                   observesMemoryPressure: false)
    }

    private nonisolated static func request(_ index: Int) -> URLRequest {
        URLRequest(url: URL(string: "https://plex.example.internal/\(index)?X-Plex-Token=fixture")!)
    }

    private static func plan(count: Int, current: Int?) -> ChapterThumbnailPrefetcher.Plan {
        .init(chapterCount: count, currentIndex: current, request: { request($0) })
    }

    private func makeOfflineController(chapterCount: Int) -> PlaybackController {
        let identity = ClientIdentity(clientIdentifier: "chapter-prefetch-fixture", product: "Labstream",
                                      version: "1", deviceName: "Fixture")
        let chapters = (0..<chapterCount).map {
            Chapter(startTimeOffset: $0 * 60_000, thumb: "/chapter/\($0)")
        }
        return PlaybackController(
            item: MediaItem(ratingKey: "chapter-prefetch-fixture", title: "Fixture", type: "movie",
                            chapters: chapters),
            sessionSource: .offline(OfflinePlaybackSession(fileURL: URL(fileURLWithPath: "/fixture.invalid"))),
            identity: identity, client: PlexClient(identity: identity))
    }

    /// The prefetcher is not observable; poll on the main actor (the bound only limits a broken test).
    private func waitForPhase(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "prefetch phase did not transition")
    }

    private func waitForAsync(_ predicate: @escaping () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await predicate() { return }
            await Task.yield()
        }
        XCTFail("condition was not reached")
    }

    private nonisolated static let onePixelPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!
}

private actor RequestRecorder {
    private(set) var paths: [String] = []
    func record(_ request: URLRequest) { paths.append(request.url?.path ?? "") }
}

private actor DelayRecorder {
    private(set) var values: [Duration] = []
    func record(_ delay: Duration) { values.append(delay) }
}
