import Foundation

// MARK: - DownloadStorageEstimatePolicy

/// Pure storage preflight estimates for download media and sidecar caches.
public enum DownloadStorageEstimatePolicy {
    public enum MediaSource: Equatable, Sendable {
        /// Byte-for-byte source/static-version transfer, or remux whose output is source-sized.
        case sourceFile
        /// Transcoded output estimated from duration × target bitrate.
        case transcode(videoBitrateBps: Int)
    }

    public static func estimatedMediaBytes(source: MediaSource,
                                           sourcePartBytes: Int?,
                                           durationMs: Int?) -> Int? {
        switch source {
        case .sourceFile:
            return sourcePartBytes
        case .transcode(let videoBitrateBps):
            return TranscodeSizeEstimator.bytes(durationMs: durationMs,
                                                videoBitrateBps: videoBitrateBps)
        }
    }

    /// Rough pre-download estimate of a backend's thumbnail-cache side assets. Plex BIF + Jellyfin
    /// tile sheets are duration-proportional scrub-preview data of comparable magnitude and share
    /// one model. Every backend may also cache per-chapter images, bounded by source chapter count.
    public static func estimatedSideAssetBytes(durationMs: Int?,
                                               backend: DownloadBackendKind,
                                               chapterImageCount: Int) -> Int {
        let chapterImages = estimatedChapterImageBytes(chapterImageCount: chapterImageCount)
        switch backend {
        case .jellyfin, .plex, .emby:
            return JellyfinTrickPlayOfflineCachePlanner.estimatedTileBytes(durationMs: durationMs) + chapterImages
        }
    }

    public static func estimatedChapterImageBytes(chapterImageCount: Int) -> Int {
        max(0, chapterImageCount) * 30_000
    }

    /// B81 (P5): an unknown media size stays unknown, whatever the side assets. Turning it into a
    /// known extras-only number let the item evade the unknown-size confirmation.
    public static func totalBytes(mediaBytes: Int?, sideAssetBytes: Int) -> Int? {
        guard let mediaBytes else { return nil }
        return mediaBytes + max(0, sideAssetBytes)
    }

    /// Full preflight estimate for a selected download source.
    ///
    /// This composes the media-byte estimate (source part size vs. duration×bitrate transcode
    /// estimate) with the side assets that the offline download pipeline also caches. Text-subtitle
    /// sidecars are intentionally not estimated here: they are small, backend-variable, and accounted
    /// from disk after caching through `DownloadRecord.sideAssetBytes`.
    public static func estimatedTotalBytes(for item: MediaItem,
                                           choice: DownloadIntentChoice,
                                           backend: DownloadBackendKind,
                                           mediaIndex: Int = 0,
                                           partIndex: Int = 0) -> Int? {
        let media = item.media.flatMap { media in
            media.indices.contains(mediaIndex) ? media[mediaIndex] : nil
        }
        let part = media.flatMap { media in
            media.part.indices.contains(partIndex) ? media.part[partIndex] : nil
        }
        let mediaBytes = estimatedMediaBytes(
            source: DownloadPresetPolicy.storageEstimateMediaSource(for: choice),
            sourcePartBytes: part?.size,
            durationMs: item.duration)
        let chapterImageCount = item.chapters?.filter { $0.thumb?.isEmpty == false }.count ?? 0
        let sideAssetBytes = estimatedSideAssetBytes(
            durationMs: item.duration,
            backend: backend,
            chapterImageCount: chapterImageCount)
        return totalBytes(mediaBytes: mediaBytes, sideAssetBytes: sideAssetBytes)
    }
}

// MARK: - DownloadStorageLimitPolicy

public struct DownloadStorageLimitOption: Sendable, Equatable, Identifiable {
    public let bytes: Int
    public let label: String

    public var id: Int { bytes }

    public init(bytes: Int, label: String) {
        self.bytes = bytes
        self.label = label
    }
}

/// Pure storage-cap presentation and preflight policy for offline downloads.
///
/// The app still owns the persisted preference and current on-disk usage, but this policy keeps the
/// user-facing cap labels and enqueue rejection message in PMSKit so the download coordinator and
/// settings UI do not drift.
public enum DownloadStorageLimitPolicy {
    public static let unlimited: Int = 0

    public static let options: [DownloadStorageLimitOption] = [
        .init(bytes: unlimited, label: "Unlimited"),
        .init(bytes: 10 * 1_000_000_000, label: "10 GB"),
        .init(bytes: 25 * 1_000_000_000, label: "25 GB"),
        .init(bytes: 50 * 1_000_000_000, label: "50 GB"),
        .init(bytes: 100 * 1_000_000_000, label: "100 GB"),
        .init(bytes: 250 * 1_000_000_000, label: "250 GB"),
    ]

    public static func byteString(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    public static func label(bytes: Int) -> String {
        if let option = options.first(where: { $0.bytes == bytes }) { return option.label }
        if bytes <= 0 { return "Unlimited" }
        return byteString(bytes)
    }

    public static func rejectionMessage(adding expectedBytes: Int?,
                                        currentBytes: Int,
                                        limitBytes: Int) -> String? {
        guard let expectedBytes, expectedBytes > 0 else { return nil }
        guard limitBytes > 0 else { return nil }
        let projected = currentBytes + expectedBytes
        guard projected > limitBytes else { return nil }
        return "This download needs about \(byteString(expectedBytes)), but \(byteString(currentBytes)) is already used and the limit is \(label(bytes: limitBytes)). Increase the limit or remove downloads first."
    }
}

// MARK: - OfflineDownloadSort

/// Shared ordering for the Offline downloads list.
///
/// Episodes are persisted with their episode title as `DownloadRecord.title`, but the library should
/// sort them by their series context when offline metadata is available: show title, season number,
/// episode number, then episode title. Legacy rows without metadata keep the historical title sort.
public enum OfflineDownloadSort {
    public static func sorted(_ records: [DownloadRecord]) -> [DownloadRecord] {
        // Build each locale-folded key once. The offline list refreshes at live-download cadence,
        // and constructing SortKey inside the comparator repeated expensive String folding during
        // every comparison, which showed up as main-thread CPU while multiple Range downloads ran.
        records.enumerated()
            .map { keyedRecord in
                KeyedRecord(record: keyedRecord.element,
                            key: SortKey(record: keyedRecord.element,
                                         originalOffset: keyedRecord.offset))
            }
            .sorted { $0.key < $1.key }
            .map(\.record)
    }

    private struct KeyedRecord {
        let record: DownloadRecord
        let key: SortKey
    }

    private struct SortKey: Comparable {
        let primaryTitle: String
        let typeRank: Int
        let season: Int
        let episode: Int
        let leafTitle: String
        let originalOffset: Int
        let ratingKey: String

        init(record: DownloadRecord, originalOffset: Int) {
            let metadata = record.metadata
            let isEpisode = metadata?.type.lowercased() == "episode"
            primaryTitle = Self.normalized(isEpisode ? (metadata?.grandparentTitle ?? record.title)
                                                     : record.title)
            typeRank = isEpisode ? 0 : 1
            season = isEpisode ? (metadata?.parentIndex ?? Int.max) : Int.max
            episode = isEpisode ? (metadata?.index ?? Int.max) : Int.max
            leafTitle = Self.normalized(record.title)
            self.originalOffset = originalOffset
            ratingKey = record.ratingKey
        }

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if lhs.primaryTitle != rhs.primaryTitle { return lhs.primaryTitle < rhs.primaryTitle }
            if lhs.typeRank != rhs.typeRank { return lhs.typeRank < rhs.typeRank }
            if lhs.season != rhs.season { return lhs.season < rhs.season }
            if lhs.episode != rhs.episode { return lhs.episode < rhs.episode }
            if lhs.leafTitle != rhs.leafTitle { return lhs.leafTitle < rhs.leafTitle }
            if lhs.ratingKey != rhs.ratingKey { return lhs.ratingKey < rhs.ratingKey }
            return lhs.originalOffset < rhs.originalOffset
        }

        private static func normalized(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
    }
}

// MARK: - DownloadResolutionLabel

/// Shared display bucketing for downloaded/existing media versions.
///
/// The label is intentionally a consumer-facing tier (4K/1080p/720p/480p), not
/// an exact pixel dump, because the download UI compares rendered versions against
/// preset tiers. Scope/wide-aspect encodes preserve width while reducing height
/// (for example 1920x800 for a 2.40:1 1080p-class movie), so bucket by either
/// height OR near-rung width.
public enum DownloadResolutionLabel {
    public static func label(width: Int?, height: Int?) -> String? {
        switch (width, height) {
        case let (w?, _) where w >= 3_800: return "4K"
        case let (_, h?) where h >= 2_160: return "4K"
        case let (w?, _) where w >= 1_900: return "1080p"
        case let (_, h?) where h >= 1_080: return "1080p"
        case let (w?, _) where w >= 1_260: return "720p"
        case let (_, h?) where h >= 720:   return "720p"
        case let (_, h?) where h >= 480:   return "480p"
        case let (w?, h?):                 return "\(w)×\(h)"
        default:                           return nil
        }
    }

    public static func label(forVideoResolution raw: String) -> String? {
        guard let d = dimensions(forVideoResolution: raw) else { return nil }
        return label(width: d.width, height: d.height)
    }

    /// Parse a `"WIDTHxHEIGHT"` video-resolution string (case-insensitive) into pixel dimensions.
    /// Shared so the optimized-version matcher and the label logic use one parser (GH #135 Stage 1a
    /// — was an inline copy in `DownloadManager` that did not lowercase).
    public static func dimensions(forVideoResolution raw: String) -> (width: Int, height: Int)? {
        let parts = raw.lowercased().split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return (width: parts[0], height: parts[1])
    }

    public static func label(forHeight height: Int?) -> String? {
        guard let h = height else { return nil }
        switch h {
        case let h where h >= 2160: return "4K"
        case let h where h >= 1080: return "1080p"
        case let h where h >= 720:  return "720p"
        case let h where h >= 480:  return "480p"
        default:                    return "\(h)p"
        }
    }
}

// MARK: - DownloadDisplayClassifier

/// Pure display classification for an in-flight download row (GH #135 Stage 1c, extracted verbatim
/// from `DownloadManager`).
///
/// Whether a row's byte cadence reflects a live server-side transcoder (so the speed/ETA estimator
/// must treat it as encode-gated, not wire-bound) is a function of the row's lane + backend +
/// whether the server has reported a size yet. Keeping it here makes the rule testable and lets the
/// app, retry logic, and probes share one definition.
public enum DownloadDisplayClassifier {

    /// True when the transfer's byte rate is paced by a live encoder rather than the network, so the
    /// rate estimator should not present it as genuine wire speed.
    ///
    /// - `.original` (incl. existing-version): static, range-resumable → genuine wire speed → false.
    /// - `.optimize`: a `serverPrepThenStatic` row (Plex optimize, Emby persistent Convert) downloads
    ///   a rendered static file (network-bound once it exists), so it's transcoder-gated only before
    ///   that file appears (`progress <= 0`). Jellyfin optimize — and legacy Emby rows without a
    ///   Convert job — resolve `liveForwardOnly`: a live encoder stream for the whole transfer → true.
    /// - `.compatibleRemux`: a live remux stream with no Content-Length is transcoder-gated → true,
    ///   but once the server reports a size (`progress > 0`) it's effectively static → false.
    public static func isLiveTranscoderSourced(_ record: DownloadRecord) -> Bool {
        let lane = record.metadata?.resolvedDownloadLane() ?? .original
        switch lane {
        case .original:
            return false
        case .optimize:
            let resumeMode = record.metadata?.resolvedResumeMode(ratingKey: record.ratingKey)
            switch resumeMode {
            case .liveForwardOnly:
                return true
            case .staticByteRange:
                // The server has already rendered a concrete file and the row has handed off to
                // ordinary Range transfer. Persisted progress can legitimately remain zero until
                // the first large segment is committed, but that does not make the transfer
                // encoder-paced.
                return false
            case .serverPrepThenStatic, nil:
                return record.progress <= 0
            }
        case .compatibleRemux:
            return record.progress <= 0
        }
    }
}

// MARK: - OfflineActiveTransferPercentage

/// Pure eligibility and byte-weighted calculation for the Mac Offline source-list percentage.
/// Only actual byte-transfer rows participate; estimates and partial known-total aggregates fail
/// closed so the sidebar never advertises misleading progress.
public enum OfflineActiveTransferPercentage {
    public struct Sample: Sendable, Equatable {
        public let status: DownloadStatus
        public let transferredBytes: Int
        public let trustworthyExpectedBytes: Int?

        public init(status: DownloadStatus,
                    transferredBytes: Int,
                    trustworthyExpectedBytes: Int?) {
            self.status = status
            self.transferredBytes = transferredBytes
            self.trustworthyExpectedBytes = trustworthyExpectedBytes
        }
    }

    public static func integerPercent(_ samples: some Sequence<Sample>) -> Int? {
        let active = samples.filter { $0.status == .downloading }
        guard !active.isEmpty else { return nil }

        var transferred: Int64 = 0
        var expected: Int64 = 0
        for sample in active {
            guard sample.transferredBytes >= 0,
                  let rowExpected = sample.trustworthyExpectedBytes,
                  rowExpected > 0 else { return nil }
            let (nextTransferred, transferredOverflow) = transferred.addingReportingOverflow(Int64(sample.transferredBytes))
            let (nextExpected, expectedOverflow) = expected.addingReportingOverflow(Int64(rowExpected))
            guard !transferredOverflow, !expectedOverflow else { return nil }
            transferred = nextTransferred
            expected = nextExpected
        }

        guard expected > 0 else { return nil }
        let fraction = min(1, max(0, Double(transferred) / Double(expected)))
        return Int(fraction * 100)
    }
}

// MARK: - OfflineLaunchAvailability

/// Pure admission rule for the restricted cold-launch Offline surface.
public enum OfflineLaunchAvailability {
    public static func hasPlayableDownload(
        records: [DownloadRecord],
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Bool {
        records.contains { $0.isComplete && fileExists($0.localURL) }
    }

    /// The Offline launch surface is offered only when the selected saved session was preserved
    /// through a transient reachability failure and at least one completed local media file
    /// exists. Missing credentials (including an explicit sign-out), a confirmed invalid
    /// credential, or an unconfirmed credential keep sign-in. Products without downloads (tvOS)
    /// never call this; `ContentView` compiles the Offline path out there.
    public static func admitsOfflineLaunch(restoreOutcome: SessionRestoreOutcome?,
                                           hasPlayableDownload: Bool) -> Bool {
        restoreOutcome == .temporarilyUnavailable && hasPlayableDownload
    }
}

// MARK: - BrowseUIGate

/// Pure decision for which top-level UI the main window should show (#90 finding 2).
///
/// The "switching to Plex bounces to Home" fix previously lived as hand-managed field
/// preservation inside `refreshServers` — an emergent property of *not nulling* the Plex
/// fields during the async discovery window. That made the real invariant — *a backend
/// switch must not drop the browse UI until the new lane is live* — a Plex-only carve-out
/// that a future async-restoring backend could silently reintroduce.
///
/// Centralizing the rule here makes it explicit and unit-testable: an ALREADY-READY browse
/// UI stays mounted through `isSwitchingBackend` regardless of which backend is switching or
/// whether its restore is sync/async, so no per-backend restore path can bounce the UI. A
/// genuinely-signed-out user (no prior ready lane) still sees the restore splash / login.
public enum BrowseUIGate {

    public enum State: Sendable, Equatable {
        /// Mount `RootView` (browse UI).
        case browse
        /// Show the neutral restore/connecting splash.
        case restoringSplash
        /// Mount the deliberately restricted local-download surface.
        case offline
        /// Show the sign-in screen.
        case login
    }

    /// Resolve the top-level UI state.
    ///
    /// - Parameters:
    ///   - isBrowseReady: the active backend's lane is fully live.
    ///   - isRestoring: launch-time session restore is still running.
    ///   - isSwitchingBackend: a backend switch is mid-flight (re-resolving the target lane).
    ///   - hasEverBeenBrowseReady: the browse UI has been mounted at least once this app run.
    ///     Distinguishes a switch FROM an already-ready UI (keep it mounted) from a first-ever
    ///     switch with no prior browse UI (still show the splash so we don't strand a blank RootView).
    public static func state(isBrowseReady: Bool,
                             isRestoring: Bool,
                             isSwitchingBackend: Bool,
                             hasEverBeenBrowseReady: Bool,
                             canOpenOffline: Bool = false) -> State {
        if isBrowseReady { return .browse }
        // Keep an already-ready browse UI mounted through a switch instead of bouncing to the
        // splash — the new lane will flip `isBrowseReady` true again when it reports live.
        if isSwitchingBackend && hasEverBeenBrowseReady { return .browse }
        if isRestoring || isSwitchingBackend { return .restoringSplash }
        if canOpenOffline { return .offline }
        return .login
    }
}
