import CoreGraphics
import Foundation
import PMSKit
import Synchronization

/// App-local decoded scrub preview produced directly by providers that already hold or validate
/// a `DecodedImage` (cropped Jellyfin tiles, validated Emby per-position/chapter frames).
struct DecodedTrickPlayThumbnail: Sendable {
    let timeMs: Int
    let image: DecodedImage
}

/// App-local fast path avoiding JPEG re-encode (Jellyfin) and double ImageIO decode (Emby/chapters)
/// while keeping `PMSKit`'s byte-oriented `TrickPlayThumbnailProviding` seam intact.
protocol DecodedTrickPlayThumbnailProviding: TrickPlayThumbnailProviding {
    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail?
}

extension TrickPlayThumbnailProviding {
    func loadDecodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        if let decodedProvider = self as? any DecodedTrickPlayThumbnailProviding {
            return await decodedProvider.decodedThumbnail(nearMs: targetMs)
        }
        guard let thumbnail = await thumbnail(nearMs: targetMs),
              !Task.isCancelled,
              let image = await DecodedImage.decodeEagerlyOffMain(data: thumbnail.imageData) else {
            return nil
        }
        return DecodedTrickPlayThumbnail(timeMs: thumbnail.timeMs, image: image)
    }
}

extension HierarchicalTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        for provider in providers {
            guard !Task.isCancelled else { return nil }
            if let decoded = await provider.loadDecodedThumbnail(nearMs: targetMs) {
                return decoded
            }
        }
        return nil
    }
}

enum TrickPlayCacheBudget {
    /// Two ordinary 3200x1800 RGBA Jellyfin sheets fit; unusually large sheets are used once but
    /// never retained. The entry ceiling also protects servers that advertise many tiny sheets.
    static let decodedTileSheets = 64 * 1_024 * 1_024
    static let decodedTileSheetEntries = 4
    static let encodedGeneratedFrames = 8 * 1_024 * 1_024
    static let encodedGeneratedFrameEntries = 12
    static let decodedPreviewFrames = 16 * 1_024 * 1_024
    static let decodedPreviewFrameEntries = 32
}

private func decodedImageByteCost(_ image: DecodedImage) -> Int {
    let (cost, overflow) = image.cgImage.bytesPerRow.multipliedReportingOverflow(
        by: image.cgImage.height
    )
    return overflow ? Int.max : max(1, cost)
}

/// Shared one-load BIF frame source used by Plex, Emby, and local offline providers. Parsing,
/// malformed-asset fallback, nearest-frame lookup, and cancellation retry behavior live here so
/// backend wrappers cannot drift or introduce a second Roku BIF implementation.
actor BIFBackedTrickPlayThumbnailProvider: TrickPlayThumbnailProviding {
    typealias DataLoader = @Sendable () async throws -> Data
    typealias IndexLoader = @Sendable () async throws -> BIFIndex

    private let indexLoader: IndexLoader
    private var loadedIndex: BIFIndex?
    private var resolved = false
    private var loadTask: Task<BIFIndex?, Never>?

    init(dataLoader: @escaping DataLoader) {
        self.indexLoader = {
            try BIFParser.parse(try await dataLoader())
        }
    }

    init(mappedFileURL: URL) {
        self.indexLoader = {
            try BIFParser.parse(contentsOf: mappedFileURL)
        }
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        guard let index = await index(), let frame = index.frame(nearMs: targetMs) else { return nil }
        return TrickPlayThumbnail(timeMs: frame.timeMs,
                                  imageData: frame.data,
                                  contentType: "image/jpeg")
    }

    private func index() async -> BIFIndex? {
        if resolved { return loadedIndex }
        // Single-flight: the scrubber cancels and re-fires a `thumbnail(nearMs:)` per drag target,
        // and the actor is reentrant at the `await` below, so without one shared load each concurrent
        // caller would fire its own full (~6 MB) BIF fetch. The load runs in an unstructured `Task` so
        // that one caller's cancellation cannot cancel the fetch every other in-flight caller awaits.
        let task: Task<BIFIndex?, Never>
        if let loadTask {
            task = loadTask
        } else {
            let indexLoader = indexLoader
            task = Task {
                do {
                    return try await indexLoader()
                } catch {
                    // Unavailable/malformed BIFs are expected for some items/servers; cache the miss
                    // silently and never log the URL (the request carries an auth token in its query).
                    return nil
                }
            }
            loadTask = task
        }
        // The shared load always runs to completion (it is not tied to any caller's cancellation), so a
        // genuine parse/load failure caches nil here — a resolved miss, not a retry.
        let parsed = await task.value
        loadedIndex = parsed
        resolved = true
        return parsed
    }
}

/// Plex wrapper that resolves the selected Part request and delegates BIF behavior to the shared
/// frame source. It remains independent of playback session rebuilds.
actor PlexBIFTrickPlayThumbnailProvider: TrickPlayThumbnailProviding {
    private let provider: BIFBackedTrickPlayThumbnailProvider

    init?(item: MediaItem,
          mediaIndex: Int,
          server: URL,
          token: String,
          identity: ClientIdentity,
          session: URLSession = SideAssetTransportPolicy.sharedSession,
          coordinator: SideAssetFetchCoordinator = .shared) {
        guard let part = Self.selectedPart(from: item, mediaIndex: mediaIndex),
              part.hasStandardDefinitionBIFIndex else {
            return nil
        }
        let request = TrickPlayRequest.plexBIFIndex(server: server,
                                                    token: token,
                                                    identity: identity,
                                                    partID: part.id,
                                                    quality: "sd")
        self.provider = BIFBackedTrickPlayThumbnailProvider {
            try await coordinator.fetch(
                request: request.urlRequest(),
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session)
        }
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }

    private static func selectedPart(from item: MediaItem, mediaIndex: Int) -> Part? {
        guard let media = item.media, !media.isEmpty else { return nil }
        let selectedMedia = media.indices.contains(mediaIndex) ? media[mediaIndex] : media[0]
        return selectedMedia.part.first
    }
}


/// Local BIF-backed trick-play provider for offline Plex downloads.
///
/// Loads the cached `.bif` once from disk and then serves scrub previews without any
/// server/client dependency. Missing or corrupt cache files simply produce no previews.
actor LocalBIFTrickPlayThumbnailProvider: TrickPlayThumbnailProviding {
    private let provider: BIFBackedTrickPlayThumbnailProvider

    init?(bifURL: URL?) {
        guard let bifURL else { return nil }
        self.provider = BIFBackedTrickPlayThumbnailProvider(mappedFileURL: bifURL)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }
}

/// Crop one frame's tile out of its sheet. Pure; shared by the online and offline Jellyfin
/// trickplay providers (which otherwise duplicated this byte-for-byte) so the timing/crop math lives
/// in one place. Materializes each cropped tile into its own small bitmap so caching a preview
/// tile never pins the full 3200×1800 tile sheet's `CGDataProvider` in memory.
enum JellyfinTrickPlayTileRenderer {
    typealias DetachMaterializer = @Sendable (CGImage) -> CGImage?

    static func crop(
        sheet: DecodedImage,
        frame: JellyfinTrickPlayFrame,
        materializer: DetachMaterializer = JellyfinTrickPlayTileRenderer.materializeDetachedCopy
    ) -> DecodedImage? {
        let cgImage = sheet.cgImage
        let scaleX = CGFloat(cgImage.width) / CGFloat(frame.tile.columns * frame.tile.tileWidth)
        let scaleY = CGFloat(cgImage.height) / CGFloat(frame.tile.rows * frame.tile.tileHeight)
        let rect = CGRect(x: CGFloat(frame.column * frame.tile.tileWidth) * scaleX,
                          y: CGFloat(frame.row * frame.tile.tileHeight) * scaleY,
                          width: CGFloat(frame.tile.tileWidth) * scaleX,
                          height: CGFloat(frame.tile.tileHeight) * scaleY).integral
        guard let cropped = cgImage.cropping(to: rect),
              let detached = materializer(cropped) else { return nil }
        return DecodedImage(cgImage: detached, scale: sheet.scale, orientation: sheet.orientation)
    }

    static func materializeDetachedCopy(of image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        // First attempt: preserve RGB or monochrome source color space when supported.
        if let sourceSpace = image.colorSpace,
           sourceSpace.model == .rgb || sourceSpace.model == .monochrome {
            let isMonochrome = sourceSpace.model == .monochrome
            let bytesPerPixel = isMonochrome ? 1 : 4
            let bitmapInfo: UInt32 = isMonochrome
                ? CGImageAlphaInfo.none.rawValue
                : (CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            if let copy = renderDetachedBitmap(image: image,
                                               width: width,
                                               height: height,
                                               bytesPerRow: width * bytesPerPixel,
                                               colorSpace: sourceSpace,
                                               bitmapInfo: bitmapInfo) {
                return copy
            }
        }

        // Retry once with an explicit 8-bit sRGB RGBA context before giving up. Never return the
        // undetached `CGImage.cropping` sub-image, which would retain the full ~22 MiB sheet.
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let sRGBBitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return renderDetachedBitmap(image: image,
                                    width: width,
                                    height: height,
                                    bytesPerRow: width * 4,
                                    colorSpace: sRGB,
                                    bitmapInfo: sRGBBitmapInfo)
    }

    private static func renderDetachedBitmap(image: CGImage,
                                             width: Int,
                                             height: Int,
                                             bytesPerRow: Int,
                                             colorSpace: CGColorSpace,
                                             bitmapInfo: UInt32) -> CGImage? {
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else {
            return nil
        }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// Small LRU of decoded tile sheets keyed by URI, owned by each Jellyfin trickplay provider so the
/// eviction logic is defined once rather than copied per provider.
struct JellyfinTrickPlayTileCache {
    private var images: CostBoundedLRU<String, DecodedImage>

    init(byteLimit: Int = TrickPlayCacheBudget.decodedTileSheets,
         entryLimit: Int = TrickPlayCacheBudget.decodedTileSheetEntries) {
        images = CostBoundedLRU(costLimit: byteLimit, countLimit: entryLimit)
    }

    /// Promotes the accessed sheet to most-recently-used so an actively-revisited sheet (a scrub that
    /// lingers on one range) isn't the next thing evicted and re-decoded from disk/network.
    mutating func image(for uri: String) -> DecodedImage? {
        images.value(for: uri)
    }

    mutating func insert(_ image: DecodedImage, for uri: String) {
        images.insert(image, for: uri, cost: decodedImageByteCost(image))
    }
}

/// Per-URI single-flight coordinator for Jellyfin tile-sheet fetches.
///
/// Shares one load/decode task across concurrent live waiters for the same sheet URI, wakes any
/// individual cancelled waiter immediately without aborting siblings, and cancels the underlying
/// tile load as soon as its last waiter leaves so abandoned scrubs do not delay newer sheets.
private final class JellyfinTileSheetFlight: Sendable {
    let id = UUID()

    private struct Storage {
        var task: Task<Void, Never>?
        var pendingWaiters: Set<UUID> = []
        var continuations: [UUID: CheckedContinuation<DecodedImage?, Never>] = [:]
        var completed = false
        var cancelled = false
        var result: DecodedImage?
    }

    private let storage = Mutex(Storage())

    func registerWaiter(_ waiterID: UUID) -> Bool {
        storage.withLock { state in
            guard !state.completed else { return false }
            state.pendingWaiters.insert(waiterID)
            return true
        }
    }

    func bindTask(_ task: Task<Void, Never>) {
        let shouldCancel = storage.withLock { state -> Bool in
            state.task = task
            return state.completed || state.pendingWaiters.isEmpty
        }
        if shouldCancel { task.cancel() }
    }

    func attachContinuation(_ waiterID: UUID,
                            _ continuation: CheckedContinuation<DecodedImage?, Never>) {
        let immediate: (Bool, DecodedImage?)? = storage.withLock { state in
            if state.completed {
                state.pendingWaiters.remove(waiterID)
                return (true, state.result)
            }
            guard state.pendingWaiters.contains(waiterID) else {
                return (true, nil)
            }
            state.continuations[waiterID] = continuation
            return nil
        }
        if let (_, value) = immediate {
            continuation.resume(returning: value)
        }
    }

    /// Cancels a single waiter. Returns `true` if that was the last live waiter and the shared
    /// tile load was cancelled.
    func cancelWaiter(_ waiterID: UUID) -> Bool {
        let (continuation, taskToCancel, didCancelFlight):
            (CheckedContinuation<DecodedImage?, Never>?, Task<Void, Never>?, Bool) =
            storage.withLock { state in
                state.pendingWaiters.remove(waiterID)
                let waiterCont = state.continuations.removeValue(forKey: waiterID)
                guard !state.completed, state.pendingWaiters.isEmpty else {
                    return (waiterCont, nil, false)
                }
                state.completed = true
                state.cancelled = true
                state.result = nil
                return (waiterCont, state.task, true)
            }
        continuation?.resume(returning: nil)
        taskToCancel?.cancel()
        return didCancelFlight
    }

    var wasCancelled: Bool {
        storage.withLock { $0.cancelled }
    }

    var waiterCount: Int {
        storage.withLock { $0.pendingWaiters.count }
    }

    func complete(with image: DecodedImage?) {
        let toResume: [CheckedContinuation<DecodedImage?, Never>] = storage.withLock { state in
            guard !state.completed else { return [] }
            state.completed = true
            state.result = image
            state.pendingWaiters.removeAll()
            let list = Array(state.continuations.values)
            state.continuations.removeAll()
            return list
        }
        for continuation in toResume {
            continuation.resume(returning: image)
        }
    }
}

/// Shared Jellyfin tile-sheet trick-play engine used by both online and offline providers,
/// mirroring `BIFBackedTrickPlayThumbnailProvider`. Owns single-flight playlist and tile-sheet
/// loading (cancelling abandoned sheets when their last waiter leaves), bounded LRU decoded-sheet
/// caching, off-main eager ImageIO decode, and detached tile cropping (no JPEG re-encode on the
/// `DecodedTrickPlayThumbnailProviding` fast path).
actor JellyfinTileSheetTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    typealias PlaylistLoader = @Sendable () async throws -> JellyfinTrickPlayPlaylist?
    typealias TileDataLoader = @Sendable (String) async throws -> Data

    private let playlistLoader: PlaylistLoader
    private let tileDataLoader: TileDataLoader
    private let tileMaterializer: JellyfinTrickPlayTileRenderer.DetachMaterializer
    private var loadedPlaylist: JellyfinTrickPlayPlaylist?
    private var playlistTask: Task<JellyfinTrickPlayPlaylist?, Never>?
    private var tileCache = JellyfinTrickPlayTileCache()
    private var inFlightTiles: [String: JellyfinTileSheetFlight] = [:]

    init(playlistLoader: @escaping PlaylistLoader,
         tileDataLoader: @escaping TileDataLoader,
         tileMaterializer: @escaping JellyfinTrickPlayTileRenderer.DetachMaterializer = JellyfinTrickPlayTileRenderer.materializeDetachedCopy) {
        self.playlistLoader = playlistLoader
        self.tileDataLoader = tileDataLoader
        self.tileMaterializer = tileMaterializer
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        guard !Task.isCancelled else { return nil }
        guard let playlist = await playlist() else { return nil }
        guard !Task.isCancelled, let frame = playlist.frame(nearMs: targetMs) else { return nil }
        guard let sheet = await tileImage(for: frame.tile) else { return nil }
        guard !Task.isCancelled else { return nil }
        guard let cropped = JellyfinTrickPlayTileRenderer.crop(
            sheet: sheet,
            frame: frame,
            materializer: tileMaterializer
        ) else { return nil }
        return DecodedTrickPlayThumbnail(timeMs: frame.timeMs, image: cropped)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        guard let decoded = await decodedThumbnail(nearMs: targetMs),
              let data = decoded.image.jpegData(compressionQuality: 0.82) else { return nil }
        return TrickPlayThumbnail(timeMs: decoded.timeMs, imageData: data, contentType: "image/jpeg")
    }

    private func playlist() async -> JellyfinTrickPlayPlaylist? {
        if let loadedPlaylist { return loadedPlaylist }
        if playlistTask == nil {
            let loader = playlistLoader
            playlistTask = Task { try? await loader() }
        }
        let value = await playlistTask?.value
        loadedPlaylist = value ?? nil
        return value ?? nil
    }

    private func tileImage(for tile: JellyfinTrickPlayTile) async -> DecodedImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = tileCache.image(for: tile.uri) { return cached }

        let waiterID = UUID()
        let uri = tile.uri
        let flight: JellyfinTileSheetFlight
        if let existing = inFlightTiles[uri], existing.registerWaiter(waiterID) {
            flight = existing
        } else {
            let created = JellyfinTileSheetFlight()
            _ = created.registerWaiter(waiterID)
            inFlightTiles[uri] = created
            let loader = tileDataLoader
            let task = Task { [weak self] in
                let image: DecodedImage?
                do {
                    guard !Task.isCancelled else {
                        await self?.finishTileFlight(uri: uri, flight: created, image: nil)
                        return
                    }
                    let data = try await loader(uri)
                    guard !Task.isCancelled else {
                        await self?.finishTileFlight(uri: uri, flight: created, image: nil)
                        return
                    }
                    image = await DecodedImage.decodeEagerlyOffMain(data: data)
                } catch {
                    image = nil
                }
                await self?.finishTileFlight(uri: uri, flight: created, image: image)
            }
            created.bindTask(task)
            flight = created
        }

        let image = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DecodedImage?, Never>) in
                flight.attachContinuation(waiterID, continuation)
            }
        } onCancel: {
            if flight.cancelWaiter(waiterID) {
                Task { [weak self] in
                    await self?.removeTileFlightIfMatching(uri: uri, flightID: flight.id)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        return image
    }

    private func removeTileFlightIfMatching(uri: String, flightID: UUID) {
        if inFlightTiles[uri]?.id == flightID {
            inFlightTiles.removeValue(forKey: uri)
        }
    }

    func inFlightWaiterCount(for uri: String) -> Int {
        inFlightTiles[uri]?.waiterCount ?? 0
    }

    private func finishTileFlight(uri: String,
                                  flight: JellyfinTileSheetFlight,
                                  image: DecodedImage?) {
        removeTileFlightIfMatching(uri: uri, flightID: flight.id)
        guard !flight.wasCancelled else {
            flight.complete(with: nil)
            return
        }
        if let image {
            tileCache.insert(image, for: uri)
        }
        flight.complete(with: image)
    }
}

/// Jellyfin image-tile trick-play provider.
///
/// Jellyfin exposes generated trickplay as an image-only HLS playlist plus 10x10 JPEG tile sheets.
/// This provider loads the playlist once, fetches only the sheet needed for the current scrub
/// target, and returns a detached cropped `DecodedImage` without re-encoding to JPEG or touching
/// playback streams.
actor JellyfinTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    private let provider: JellyfinTileSheetTrickPlayThumbnailProvider

    init?(item: MediaItem,
          server: URL?,
          token: String?,
          identity: JellyfinClientIdentity,
          width: Int = 320,
          session: URLSession = SideAssetTransportPolicy.sharedSession) {
        guard let server, let token, !token.isEmpty else { return nil }
        let itemId = item.ratingKey
        let mediaSourceId = Self.mediaSourceId(from: item) ?? item.ratingKey
        self.provider = JellyfinTileSheetTrickPlayThumbnailProvider(
            playlistLoader: {
                let req = try JellyfinLibrary.trickPlayPlaylistRequest(server: server,
                                                                       token: token,
                                                                       identity: identity,
                                                                       itemId: itemId,
                                                                       mediaSourceId: mediaSourceId,
                                                                       width: width)
                let data = try await SideAssetFetchCoordinator.shared.fetch(
                    request: req,
                    owner: SideAssetOwner(rawValue: "player-trickplay"),
                    session: session
                )
                guard let text = String(data: data, encoding: .utf8) else { return nil }
                return try JellyfinTrickPlayPlaylistParser.parse(text)
            },
            tileDataLoader: { uri in
                let req = try JellyfinLibrary.trickPlayTileRequest(server: server,
                                                                   token: token,
                                                                   identity: identity,
                                                                   itemId: itemId,
                                                                   mediaSourceId: mediaSourceId,
                                                                   width: width,
                                                                   tileURI: uri)
                return try await SideAssetFetchCoordinator.shared.fetch(
                    request: req,
                    owner: SideAssetOwner(rawValue: "player-trickplay"),
                    session: session
                )
            }
        )
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        await provider.decodedThumbnail(nearMs: targetMs)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }

    private static func mediaSourceId(from item: MediaItem) -> String? {
        guard let key = item.media?.first?.part.first?.key,
              let url = URL(string: key),
              url.scheme == "jellyfin",
              url.host == "item" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[1] == "media" else { return nil }
        return parts[2]
    }
}

/// Local Jellyfin tile-sheet provider for offline downloads.
///
/// The cached playlist is a sanitized copy of Jellyfin's trickplay m3u8 whose tile lines are
/// local JPEG filenames, never server URLs or ApiKey query strings. The provider crops the
/// requested tile from those local sheets using the same timing math as the online provider, so
/// preview times align with the downloaded media timeline.
actor LocalJellyfinTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    private let provider: JellyfinTileSheetTrickPlayThumbnailProvider

    init?(playlistURL: URL?) {
        guard let playlistURL else { return nil }
        let baseDirectory = playlistURL.deletingLastPathComponent()
        self.provider = JellyfinTileSheetTrickPlayThumbnailProvider(
            playlistLoader: {
                let text = try String(contentsOf: playlistURL, encoding: .utf8)
                return try JellyfinTrickPlayPlaylistParser.parse(text)
            },
            tileDataLoader: { uri in
                try Data(contentsOf: baseDirectory.appendingPathComponent(uri))
            }
        )
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        await provider.decodedThumbnail(nearMs: targetMs)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }
}

/// Emby generated-preview hierarchy for online playback.
///
/// Availability is read from the selected PlaybackInfo source's `ThumbnailSet`. When present, one
/// authenticated parseable BIF is preferred. An unavailable/malformed BIF falls back to bounded
/// per-position images from the same selected source, and any generated-preview failure falls back
/// silently to the existing chapter-image provider. Every request passes through the shared
/// side-asset coordinator and remains independent of playback/transcode sessions.
actor EmbyTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    typealias ImageDecoder = @Sendable (Data) async -> DecodedImage?

    private let itemId: String
    private let mediaSourceId: String
    private let server: URL
    private let token: String
    private let identity: EmbyClientIdentity
    private let userId: String?
    private let width: Int
    private let session: URLSession
    private let coordinator: SideAssetFetchCoordinator
    private let chapterFallback: (any TrickPlayThumbnailProviding)?
    private let bifProvider: BIFBackedTrickPlayThumbnailProvider
    private let imageDecoder: ImageDecoder

    private var thumbnailSet: EmbyThumbnailSetInfo?
    private var thumbnailSetResolved = false
    private var imageCache = CostBoundedLRU<Int64, Data>(
        costLimit: TrickPlayCacheBudget.encodedGeneratedFrames,
        countLimit: TrickPlayCacheBudget.encodedGeneratedFrameEntries
    )
    private var decodedImageCache = CostBoundedLRU<Int64, DecodedImage>(
        costLimit: TrickPlayCacheBudget.decodedPreviewFrames,
        countLimit: TrickPlayCacheBudget.encodedGeneratedFrameEntries
    )

    init?(item: MediaItem,
          mediaSourceId: String,
          server: URL?,
          token: String?,
          identity: EmbyClientIdentity,
          userId: String?,
          width: Int = EmbyTrickPlayRequest.canonicalWidth,
          session: URLSession = SideAssetTransportPolicy.sharedSession,
          coordinator: SideAssetFetchCoordinator = .shared,
          imageDecoder: @escaping ImageDecoder = { await DecodedImage.decodeEagerlyOffMain(data: $0) }) {
        guard let server, let token, !token.isEmpty, !mediaSourceId.isEmpty else { return nil }
        guard let bifRequest = try? EmbyTrickPlayRequest.bifIndex(
            server: server, token: token, identity: identity, userId: userId,
            itemId: item.ratingKey, mediaSourceId: mediaSourceId, width: width) else { return nil }
        self.itemId = item.ratingKey
        self.mediaSourceId = mediaSourceId
        self.server = server
        self.token = token
        self.identity = identity
        self.userId = userId
        self.width = width
        self.session = session
        self.coordinator = coordinator
        self.imageDecoder = imageDecoder
        self.bifProvider = BIFBackedTrickPlayThumbnailProvider {
            try await coordinator.fetch(
                request: bifRequest,
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session)
        }
        self.chapterFallback = EmbyChapterTrickPlayThumbnailProvider(
            item: item, server: server, token: token, identity: identity,
            userId: userId, session: session, coordinator: coordinator,
            imageDecoder: imageDecoder)
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        guard !Task.isCancelled else { return nil }
        guard let set = await resolvedThumbnailSet(), !set.thumbnails.isEmpty else {
            return await chapterFallback?.loadDecodedThumbnail(nearMs: targetMs)
        }
        if let frame = await bifProvider.loadDecodedThumbnail(nearMs: targetMs) {
            return frame
        }
        if let advertised = set.thumbnail(nearMs: targetMs),
           let image = await decodedPerPositionImage(advertised) {
            return DecodedTrickPlayThumbnail(timeMs: advertised.timeMs, image: image)
        }
        return await chapterFallback?.loadDecodedThumbnail(nearMs: targetMs)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        guard !Task.isCancelled else { return nil }
        guard let set = await resolvedThumbnailSet(), !set.thumbnails.isEmpty else {
            return await chapterFallback?.thumbnail(nearMs: targetMs)
        }
        if let frame = await bifProvider.thumbnail(nearMs: targetMs) {
            return frame
        }
        if let advertised = set.thumbnail(nearMs: targetMs),
           let data = await perPositionImage(advertised) {
            return TrickPlayThumbnail(timeMs: advertised.timeMs,
                                      imageData: data,
                                      contentType: "image/jpeg")
        }
        return await chapterFallback?.thumbnail(nearMs: targetMs)
    }

    private func resolvedThumbnailSet() async -> EmbyThumbnailSetInfo? {
        if thumbnailSetResolved { return thumbnailSet }
        do {
            let request = try EmbyTrickPlayRequest.thumbnailSet(
                server: server, token: token, identity: identity, userId: userId,
                itemId: itemId, mediaSourceId: mediaSourceId, width: width)
            let data = try await coordinator.fetch(
                request: request,
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session)
            guard !Task.isCancelled else { return nil }
            let decoded = try EmbyThumbnailSetInfo.decode(from: data)
            thumbnailSet = decoded
            thumbnailSetResolved = true
            return decoded
        } catch is CancellationError {
            return nil
        } catch {
            thumbnailSetResolved = true
            return nil
        }
    }

    private func decodedPerPositionImage(_ advertised: EmbyThumbnailInfo) async -> DecodedImage? {
        if let cached = decodedImageCache.value(for: advertised.positionTicks) {
            return cached
        }
        do {
            let request = try EmbyTrickPlayRequest.thumbnailImage(
                server: server, token: token, identity: identity, userId: userId,
                itemId: itemId, mediaSourceId: mediaSourceId,
                thumbnail: advertised, width: width)
            let data = try await coordinator.fetch(
                request: request,
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session)
            guard !Task.isCancelled, let decoded = await imageDecoder(data), !Task.isCancelled else {
                return nil
            }
            decodedImageCache.insert(decoded, for: advertised.positionTicks, cost: decodedImageByteCost(decoded))
            return decoded
        } catch {
            return nil
        }
    }

    private func perPositionImage(_ advertised: EmbyThumbnailInfo) async -> Data? {
        if let cached = imageCache.value(for: advertised.positionTicks) {
            return cached
        }
        do {
            let request = try EmbyTrickPlayRequest.thumbnailImage(
                server: server, token: token, identity: identity, userId: userId,
                itemId: itemId, mediaSourceId: mediaSourceId,
                thumbnail: advertised, width: width)
            let data = try await coordinator.fetch(
                request: request,
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session)
            guard !Task.isCancelled, let decoded = await imageDecoder(data), !Task.isCancelled else {
                return nil
            }
            decodedImageCache.insert(decoded, for: advertised.positionTicks, cost: decodedImageByteCost(decoded))
            insertImage(data, for: advertised.positionTicks)
            return data
        } catch {
            return nil
        }
    }

    private func insertImage(_ data: Data, for positionTicks: Int64) {
        imageCache.insert(data, for: positionTicks, cost: data.count)
    }
}

/// Shared sparse chapter-frame provider backing both online and offline Emby chapter fallbacks,
/// mirroring `BIFBackedTrickPlayThumbnailProvider`.
actor SparseChapterTrickPlayThumbnailProvider<Payload: Sendable>: DecodedTrickPlayThumbnailProviding {
    typealias ImageDecoder = @Sendable (Data) async -> DecodedImage?

    struct Frame: Sendable {
        let timeMs: Int
        let cacheKey: Int
        let payload: Payload
    }

    private let frames: [Frame]
    private let frameTimesMs: [Int]
    private let dataLoader: @Sendable (Payload) async throws -> Data?
    private let imageDecoder: ImageDecoder
    private var imageCache = CostBoundedLRU<Int, Data>(
        costLimit: TrickPlayCacheBudget.encodedGeneratedFrames,
        countLimit: TrickPlayCacheBudget.encodedGeneratedFrameEntries
    )
    private var decodedImageCache = CostBoundedLRU<Int, DecodedImage>(
        costLimit: TrickPlayCacheBudget.decodedPreviewFrames,
        countLimit: TrickPlayCacheBudget.encodedGeneratedFrameEntries
    )

    init?(frames: [Frame],
          dataLoader: @escaping @Sendable (Payload) async throws -> Data?,
          imageDecoder: @escaping ImageDecoder = { await DecodedImage.decodeEagerlyOffMain(data: $0) }) {
        let sorted = frames.sorted { $0.timeMs < $1.timeMs }
        guard !sorted.isEmpty else { return nil }
        self.frames = sorted
        self.frameTimesMs = sorted.map(\.timeMs)
        self.dataLoader = dataLoader
        self.imageDecoder = imageDecoder
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        guard let index = SparseTrickPlayFrameSelectionPolicy.frameIndex(
            nearMs: targetMs,
            sortedFrameTimesMs: frameTimesMs
        ) else { return nil }
        let frame = frames[index]
        if let decoded = decodedImageCache.value(for: frame.cacheKey) {
            return DecodedTrickPlayThumbnail(timeMs: frame.timeMs, image: decoded)
        }
        do {
            guard let data = try await dataLoader(frame.payload),
                  !Task.isCancelled,
                  let decoded = await imageDecoder(data),
                  !Task.isCancelled else { return nil }
            decodedImageCache.insert(decoded, for: frame.cacheKey, cost: decodedImageByteCost(decoded))
            return DecodedTrickPlayThumbnail(timeMs: frame.timeMs, image: decoded)
        } catch {
            return nil
        }
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        guard let index = SparseTrickPlayFrameSelectionPolicy.frameIndex(
            nearMs: targetMs,
            sortedFrameTimesMs: frameTimesMs
        ) else { return nil }
        let frame = frames[index]
        if let data = imageCache.value(for: frame.cacheKey) {
            return TrickPlayThumbnail(timeMs: frame.timeMs, imageData: data, contentType: "image/jpeg")
        }
        do {
            guard let data = try await dataLoader(frame.payload),
                  !Task.isCancelled,
                  let decoded = await imageDecoder(data),
                  !Task.isCancelled else { return nil }
            decodedImageCache.insert(decoded, for: frame.cacheKey, cost: decodedImageByteCost(decoded))
            imageCache.insert(data, for: frame.cacheKey, cost: data.count)
            return TrickPlayThumbnail(timeMs: frame.timeMs, imageData: data, contentType: "image/jpeg")
        } catch {
            return nil
        }
    }
}

/// Coarse Emby chapter-image fallback used only after generated previews are unavailable.
///
/// The item's chapter markers carry a synthetic `emby://item/{id}/Chapter/{index}?tag=` ref and a
/// `startTimeOffset`; this provider maps the target to that sparse frame and caches bounded frames.
///
/// It remains playback-passive and never touches the media session.
actor EmbyChapterTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    private let provider: SparseChapterTrickPlayThumbnailProvider<String>

    init?(item: MediaItem,
          server: URL?,
          token: String?,
          identity: EmbyClientIdentity,
          userId: String?,
          session: URLSession = SideAssetTransportPolicy.sharedSession,
          coordinator: SideAssetFetchCoordinator = .shared,
          imageDecoder: @escaping SparseChapterTrickPlayThumbnailProvider<String>.ImageDecoder = {
              await DecodedImage.decodeEagerlyOffMain(data: $0)
          }) {
        guard let server, let token, !token.isEmpty else { return nil }
        let frames = (item.chapters ?? []).compactMap { chapter -> SparseChapterTrickPlayThumbnailProvider<String>.Frame? in
            guard let thumb = chapter.thumb,
                  let parsed = MediaBrowserSyntheticChapterImageRef.parse(thumb, scheme: EmbyFlavor.syntheticScheme) else { return nil }
            return .init(timeMs: max(0, chapter.startTimeOffset ?? 0),
                         cacheKey: parsed.index,
                         payload: thumb)
        }
        guard let provider = SparseChapterTrickPlayThumbnailProvider(frames: frames, dataLoader: { syntheticRef in
            guard let req = try EmbyLibrary.chapterImageRequest(syntheticRef: syntheticRef,
                                                                server: server,
                                                                token: token,
                                                                identity: identity,
                                                                userId: userId,
                                                                width: 480,
                                                                height: 270) else { return nil }
            return try await coordinator.fetch(
                request: req,
                owner: SideAssetOwner(rawValue: "player-trickplay"),
                session: session
            )
        }, imageDecoder: imageDecoder) else { return nil }
        self.provider = provider
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        await provider.decodedThumbnail(nearMs: targetMs)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }
}

/// Local Emby chapter-image trick-play provider for offline downloads (#89).
///
/// Cached chapter images remain the offline fallback when a cached Emby BIF is absent or invalid.
/// This mirrors the online coarse provider but loads images from disk with no network dependency.
actor LocalEmbyChapterTrickPlayThumbnailProvider: DecodedTrickPlayThumbnailProviding {
    private let provider: SparseChapterTrickPlayThumbnailProvider<URL>

    init?(chapters: [OfflineChapter],
          imageURLsByChapterIndex: [Int: URL],
          imageDecoder: @escaping SparseChapterTrickPlayThumbnailProvider<URL>.ImageDecoder = {
              await DecodedImage.decodeEagerlyOffMain(data: $0)
          }) {
        guard !imageURLsByChapterIndex.isEmpty else { return nil }
        let frames = chapters.enumerated().compactMap { index, chapter -> SparseChapterTrickPlayThumbnailProvider<URL>.Frame? in
            guard let url = imageURLsByChapterIndex[index] else { return nil }
            return .init(timeMs: max(0, chapter.startTimeOffset ?? 0),
                         cacheKey: index,
                         payload: url)
        }
        guard let provider = SparseChapterTrickPlayThumbnailProvider(frames: frames, dataLoader: { url in
            try Data(contentsOf: url)
        }, imageDecoder: imageDecoder) else { return nil }
        self.provider = provider
    }

    func decodedThumbnail(nearMs targetMs: Int) async -> DecodedTrickPlayThumbnail? {
        await provider.decodedThumbnail(nearMs: targetMs)
    }

    func thumbnail(nearMs targetMs: Int) async -> TrickPlayThumbnail? {
        await provider.thumbnail(nearMs: targetMs)
    }
}

@MainActor
final class TrickPlayPreviewImageCache {
    private var images: CostBoundedLRU<Int, DecodedImage>

    init(byteLimit: Int = TrickPlayCacheBudget.decodedPreviewFrames,
         entryLimit: Int = TrickPlayCacheBudget.decodedPreviewFrameEntries) {
        images = CostBoundedLRU(costLimit: byteLimit,
                                         countLimit: entryLimit)
    }

    /// Compatibility spelling for existing player construction; byte-cost eviction remains active.
    convenience init(limit: Int) {
        self.init(byteLimit: TrickPlayCacheBudget.decodedPreviewFrames,
                  entryLimit: max(1, limit))
    }

    func image(for timeMs: Int) -> DecodedImage? {
        images.value(for: timeMs)
    }

    func nearestImage(to targetMs: Int, toleranceMs: Int) -> (timeMs: Int, image: DecodedImage)? {
        let keys = images.keys
        guard !keys.isEmpty else { return nil }
        let nearest = keys.min { lhs, rhs in
            abs(lhs - targetMs) < abs(rhs - targetMs)
        }
        guard let nearest, abs(nearest - targetMs) <= toleranceMs,
              let image = images.value(for: nearest) else {
            return nil
        }
        return (nearest, image)
    }

    /// Commit only the active request. The frame's capture time can differ from the seek target.
    func resolve(_ thumbnail: DecodedTrickPlayThumbnail?,
                 requestGeneration: Int,
                 currentGeneration: Int,
                 requestTargetMs: Int,
                 activeTargetMs: Int?) -> TrickPlayPreviewResolutionPolicy.Completion {
        let completion = TrickPlayPreviewResolutionPolicy.completion(
            requestGeneration: requestGeneration,
            currentGeneration: currentGeneration,
            requestTargetMs: requestTargetMs,
            activeTargetMs: activeTargetMs,
            decodedThumbnailTimeMs: thumbnail?.timeMs
        )
        if case .showImage(let captureTimeMs) = completion, let thumbnail {
            images.insert(thumbnail.image, for: captureTimeMs, cost: decodedImageByteCost(thumbnail.image))
        }
        return completion
    }

    func clear() {
        images.removeAll()
    }
}
