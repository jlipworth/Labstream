import Foundation

/// Bounded decoded-image reuse for one playback session's chapter thumbnails.
///
/// The cache deliberately stores only the opaque digest of the complete authenticated request.
/// It therefore distinguishes Plex query tokens and Jellyfin/Emby authorization headers without
/// retaining readable credentials. Ownership lives with `PlaybackController` (one controller per
/// presented item, rebuilt on Up Next advance): lazy cards and the whole Chapters panel may be
/// destroyed and recreated while the item plays and still render warm, and every decoded pixel is
/// released when the controller stops. Memory pressure can release them sooner. It is memory-only
/// by design; side-asset transport is ephemeral so credential-bearing requests never persist.
@MainActor
final class ChapterThumbnailImageCache {
    struct Limits: Sendable, Equatable {
        let maximumCount: Int
        let maximumPixelBytes: Int

        /// Covers a long chapter list for one item: a 480x270 BGRA thumbnail is ~0.5 MiB, so the
        /// byte cap holds ~80 of them, and the count cap bounds smaller server renditions.
        static let sessionDefault = Limits(
            maximumCount: 80,
            maximumPixelBytes: 40 * 1_024 * 1_024
        )
    }

    let limits: Limits
    private var images: CostBoundedLRU<SideAssetRequestKey, DecodedImage>
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(limits: Limits = .sessionDefault, observesMemoryPressure: Bool = true) {
        precondition(limits.maximumCount > 0)
        precondition(limits.maximumPixelBytes > 0)
        self.limits = limits
        images = CostBoundedLRU(
            costLimit: limits.maximumPixelBytes,
            countLimit: limits.maximumCount
        )

        if observesMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.removeAll()
                }
            }
            source.resume()
            memoryPressureSource = source
        }
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    static func key(for request: URLRequest) -> SideAssetRequestKey {
        SideAssetRequestKey.authenticatedRequest(
            SideAssetTransportPolicy.nonpersistentRequest(request)
        )
    }

    /// Immediate lookup used while SwiftUI constructs a recreated card. The internal LRU touch
    /// publishes no observation state, so the very first frame can render warm.
    func peek(_ key: SideAssetRequestKey) -> DecodedImage? {
        images.value(for: key)
    }

    func image(for key: SideAssetRequestKey) -> DecodedImage? {
        images.value(for: key)
    }

    func insert(_ image: DecodedImage, for key: SideAssetRequestKey) {
        images.insert(image, for: key, cost: Self.estimatedPixelBytes(image))
    }

    func removeAll() {
        images.removeAll()
    }

    #if DEBUG
    var countForTesting: Int { images.count }
    var totalPixelBytesForTesting: Int { images.totalCost }
    #endif

    private static func estimatedPixelBytes(_ image: DecodedImage) -> Int {
        let bytesPerRow = max(image.cgImage.bytesPerRow, image.pixelWidth * 4)
        return max(1, bytesPerRow * image.pixelHeight)
    }
}

/// Testable loading seam shared by every lazy card recreation. The cache hit occurs before any
/// file read or coordinated transport, so warm back-scroll neither transfers nor decodes again.
@MainActor
enum ChapterThumbnailLoader {
    typealias DataLoader = @Sendable (URLRequest) async throws -> Data

    static func image(
        for request: URLRequest,
        cache: ChapterThumbnailImageCache,
        dataLoader: DataLoader = defaultDataLoader
    ) async throws -> DecodedImage? {
        try Task.checkCancellation()
        let key = ChapterThumbnailImageCache.key(for: request)
        if let cached = cache.image(for: key) {
            try Task.checkCancellation()
            return cached
        }

        let data = try await dataLoader(request)
        try Task.checkCancellation()
        guard let decoded = await DecodedImage.decodeEagerlyOffMain(data: data) else {
            return nil
        }
        try Task.checkCancellation()
        cache.insert(decoded, for: key)
        return decoded
    }

    /// Owner for the Chapters panel's on-demand (visible card) loads.
    nonisolated static let panelOwner = SideAssetOwner(rawValue: "player-chapter-thumbnails")

    private nonisolated static func defaultDataLoader(_ request: URLRequest) async throws -> Data {
        try await coordinatedData(for: request, owner: panelOwner)
    }

    /// Local files are read directly; every network request goes through the process-wide paced
    /// coordinator, which coalesces identical authenticated requests across owners.
    nonisolated static func coordinatedData(
        for request: URLRequest,
        owner: SideAssetOwner,
        coordinator: SideAssetFetchCoordinator = .shared
    ) async throws -> Data {
        if let url = request.url, url.isFileURL {
            return try Data(contentsOf: url)
        }
        return try await coordinator.fetch(request: request, owner: owner)
    }
}
