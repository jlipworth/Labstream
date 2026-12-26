import Foundation

// MARK: - DownloadChoice

/// What the user chose in the download sheet, resolved from any backend-specific direct-play probe.
public enum DownloadIntentChoice: Sendable, Equatable {
    /// Direct-download the original file when the backend can provide an offline-playable local file.
    case original
    /// Server-side optimize/transcode to a named preset.
    case optimize(targetName: String)
    /// Original-quality compatible remux (MediaBrowser backends): copy video into an offline-playable
    /// MP4, transcoding only audio/container as needed. Forward-only unless the backend later reports
    /// a concrete size.
    case optimizeCompatible
    /// Download an existing server-generated version exactly as-is. This is a static byte-for-byte
    /// transfer of the chosen Media/Part, but is display-labelled as server-prepared.
    case existingVersion
}

/// Fully-resolved download start intent.
///
/// `choice` says which lane to use; `audioStreamIndex` pins the single audio stream for
/// server-prepared/remux/transcode lanes. Byte-for-byte original/existing-version lanes can ignore
/// the audio index because they naturally preserve every track in the source file.
public struct DownloadIntentRequest: Sendable, Equatable {
    public let choice: DownloadIntentChoice
    public let audioStreamIndex: Int?

    public init(choice: DownloadIntentChoice, audioStreamIndex: Int? = nil) {
        self.choice = choice
        self.audioStreamIndex = audioStreamIndex
    }
}

/// Pure persistence/diagnostic mapping for a user download choice.
public enum DownloadChoicePolicy {
    public static func diagnosticChoiceLabel(_ choice: DownloadIntentChoice) -> String {
        switch choice {
        case .original:
            return "original"
        case .existingVersion:
            return "existing_version"
        case .optimize(let targetName):
            return "optimize:\(targetName)"
        case .optimizeCompatible:
            return "optimize_compatible"
        }
    }

    /// User-facing profile/quality label to persist with the row. This is the selected intent
    /// at queue time (what the user asked the backend to make/save), not an assertion about the
    /// final encoded file's exact dimensions or bitrate.
    public static func requestedProfileLabel(for choice: DownloadIntentChoice) -> String {
        switch choice {
        case .original:
            return "Original file"
        case .existingVersion:
            return "Existing server version"
        case .optimize(let targetName):
            return targetName
        case .optimizeCompatible:
            return "Original quality (compatible)"
        }
    }

    /// Persisted lane discriminator for a choice. Existing server versions are byte-for-byte static
    /// transfers and deliberately share `.original` transfer semantics; the server-prepared display
    /// flag distinguishes them from true originals.
    public static func downloadLane(for choice: DownloadIntentChoice) -> DownloadLane {
        switch choice {
        case .original, .existingVersion:
            return .original
        case .optimize:
            return .optimize
        case .optimizeCompatible:
            return .compatibleRemux
        }
    }

    /// Display-only discriminator persisted alongside the lane: true when the chosen download is a
    /// server-prepared/transcoded version rather than the user's true source.
    public static func isServerPreparedVersion(for choice: DownloadIntentChoice) -> Bool {
        if case .existingVersion = choice { return true }
        return false
    }
}

// MARK: - DownloadMediaSelectionPolicy

/// Pure selection helper for the media/part tuple a download request targets.
///
/// The app receives a `MediaItem` plus UI-chosen `mediaIndex`/`partIndex` in the download sheet,
/// backend retry paths, and debug probes. This policy keeps the nil-tolerant index selection and
/// MediaBrowser `MediaSourceId` extraction in one tested place, instead of hand-rolling it in every
/// backend adapter.
public enum DownloadMediaSelectionPolicy {
    public struct Selection: Sendable {
        public let mediaIndex: Int
        public let partIndex: Int
        public let media: Media?
        public let part: Part?
        public let mediaSourceID: String?

        public init(mediaIndex: Int, partIndex: Int, media: Media?, part: Part?, mediaSourceID: String?) {
            self.mediaIndex = mediaIndex
            self.partIndex = partIndex
            self.media = media
            self.part = part
            self.mediaSourceID = mediaSourceID
        }
    }

    public static func selection(item: MediaItem, mediaIndex: Int, partIndex: Int) -> Selection {
        let media = item.media.flatMap { mediaItems in
            mediaItems.indices.contains(mediaIndex) ? mediaItems[mediaIndex] : nil
        }
        let part = media.flatMap { selectedMedia in
            selectedMedia.part.indices.contains(partIndex) ? selectedMedia.part[partIndex] : nil
        }
        return Selection(mediaIndex: mediaIndex,
                         partIndex: partIndex,
                         media: media,
                         part: part,
                         mediaSourceID: mediaSourceID(media: media, part: part))
    }

    /// Extract a MediaBrowser MediaSource id from synthesized part keys such as
    /// `.../media/{mediaSourceId}`. Prefer the selected part, then fall back to other parts on the
    /// chosen media. This is only a hint; Emby/Jellyfin PlaybackInfo decisions remain authoritative.
    public static func mediaSourceID(media: Media?, part: Part?) -> String? {
        let keys = [part?.key] + (media?.part.map(\.key) ?? [])
        for key in keys.compactMap({ $0 }) {
            guard let marker = key.range(of: "/media/") else { continue }
            let source = String(key[marker.upperBound...])
            if !source.isEmpty { return source }
        }
        return nil
    }

    /// An exact source must identify one Part, even when server arrays are reordered. Synthetic
    /// Media.id and saved positional indexes are never proof of MediaSource identity.
    public static func selection(item: MediaItem, mediaSourceID: String) -> Selection? {
        let matches = (item.media ?? []).enumerated().flatMap { mediaIndex, media in
            media.part.enumerated().compactMap { partIndex, part -> Selection? in
                guard Self.mediaSourceID(media: nil, part: part) == mediaSourceID else { return nil }
                return Selection(mediaIndex: mediaIndex, partIndex: partIndex, media: media,
                                 part: part, mediaSourceID: mediaSourceID)
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    public static func containerExtension(selection: Selection, fallback: String = "mp4") -> String {
        let raw = selection.part?.container ?? selection.media?.container ?? fallback
        return MediaBrowserDownloadContainer.token(raw) ?? fallback
    }

    /// Container extension for a STATIC original download that may be resuming an existing row.
    ///
    /// Retry/rebuild paths reconstruct the `MediaItem` from persisted metadata WITHOUT media/part
    /// arrays, so `containerExtension(selection:)` collapses to the "mp4" fallback there — switching
    /// the destination of an in-progress `<key>.mkv` to `<key>.mp4`, zeroing the byte checkpoint and
    /// orphaning the partial. The on-disk name of the existing row is the source of truth for the
    /// container the transfer actually started with; prefer its extension whenever present.
    public static func containerExtension(selection: Selection,
                                          existingRelativePath: String?,
                                          fallback: String = "mp4") -> String {
        if let existingRelativePath {
            let ext = (existingRelativePath as NSString).pathExtension
            if !ext.isEmpty { return ext }
        }
        return containerExtension(selection: selection, fallback: fallback)
    }
}

// MARK: - DownloadOptimizeSourcePolicy

/// Pure source-part selection for server-prepared Plex optimize rows.
///
/// Optimizer polling needs a stable baseline of source part ids to distinguish a newly-rendered
/// Plex Version from the original media and from older server-generated versions. Newer rows persist
/// the selected source part directly; older rows may carry broader baselines. Keep that compatibility
/// policy in PMSKit so retry/relaunch and enqueue paths share one tested interpretation.
public enum DownloadOptimizeSourcePolicy {
    public static func resumeBaselinePartIDs(metadata: OfflineMetadata, item: MediaItem) -> Set<Int> {
        if let sourcePartID = metadata.sourcePartID { return [sourcePartID] }
        if let mediaIndex = metadata.mediaIndex,
           let partIndex = metadata.partIndex,
           let id = partID(item: item, mediaIndex: mediaIndex, partIndex: partIndex) {
            return [id]
        }
        if let baseline = metadata.optimizeBaselinePartIDs, !baseline.isEmpty {
            return Set(baseline)
        }
        return Set(nonOptimizedPartIDs(item: item))
    }

    public static func sourcePartIDs(item: MediaItem,
                                     fallbackItem: MediaItem,
                                     mediaIndex: Int,
                                     partIndex: Int) -> [Int] {
        let media = selectedMedia(item: item, mediaIndex: mediaIndex)
            ?? selectedMedia(item: fallbackItem, mediaIndex: mediaIndex)
        if let selected = media.flatMap({ part(in: $0, partIndex: partIndex) })?.id {
            return [selected]
        }
        if let ids = media?.part.map(\.id), !ids.isEmpty { return ids }
        let fallback = MediaItem(ratingKey: fallbackItem.ratingKey,
                                 title: fallbackItem.title,
                                 type: fallbackItem.type,
                                 media: item.media ?? fallbackItem.media)
        return nonOptimizedPartIDs(item: fallback)
    }

    /// True when `file` is exactly `directory` or is nested below it.
    ///
    /// Plex library locations are directory roots. Optimizer setup uses this containment check to
    /// identify locations that already hold the original media so it can prefer a different writable
    /// optimized-version location when one exists. Keep the path-boundary semantics here so
    /// `/Movies2/file.mkv` is not treated as a child of `/Movies`.
    public static func filePath(_ file: String, isUnder directory: String) -> Bool {
        let normalizedDirectory = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        return file == normalizedDirectory || file.hasPrefix(normalizedDirectory + "/")
    }

    public static func sourceLocationIDs(sourceFiles: [String],
                                         libraryLocations: [(id: Int, path: String)]) -> Set<Int> {
        Set(libraryLocations.compactMap { location in
            sourceFiles.contains { filePath($0, isUnder: location.path) } ? location.id : nil
        })
    }

    public static func alternateOptimizerLocationID(sourceFiles: [String],
                                                    libraryLocations: [(id: Int, path: String)]) -> Int? {
        let sourceLocationIDs = sourceLocationIDs(sourceFiles: sourceFiles,
                                                  libraryLocations: libraryLocations)
        return libraryLocations.first { !sourceLocationIDs.contains($0.id) }?.id
    }

    private static func selectedMedia(item: MediaItem, mediaIndex: Int) -> Media? {
        guard let media = item.media, media.indices.contains(mediaIndex) else { return nil }
        return media[mediaIndex]
    }

    private static func part(in media: Media, partIndex: Int) -> Part? {
        media.part.indices.contains(partIndex) ? media.part[partIndex] : nil
    }

    private static func partID(item: MediaItem, mediaIndex: Int, partIndex: Int) -> Int? {
        selectedMedia(item: item, mediaIndex: mediaIndex).flatMap { part(in: $0, partIndex: partIndex) }?.id
    }

    private static func nonOptimizedPartIDs(item: MediaItem) -> [Int] {
        (item.media ?? []).flatMap { media in
            media.part.filter { !OptimizedVersionMatch.isServerOptimizedPart($0) }.map(\.id)
        }
    }
}

// MARK: - DownloadExistingVersionDiscovery

/// How the download planner discovers server-prepared (existing) versions of an item.
public enum DownloadExistingVersionDiscoveryMode: Sendable, Equatable {
    /// Single-item sheet (#126/#133): fetch; if nothing is visible, ask the server to refresh the
    /// item, then poll twice with one short wait between polls.
    case refreshAndPoll
    /// Season planner (B68): fetch exactly once. Running the refresh plus wait for every episode
    /// made a 22-episode season take minutes and fired one server refresh per episode.
    case fetchOnce
}

/// Pure sequencing of existing-version discovery. The caller supplies the backend requests.
/// A cancelled search throws before its next request, so nothing more reaches the server (#688).
public enum DownloadExistingVersionDiscovery {
    public static let pollDelay: Duration = .seconds(5)

    public static func discover<Version>(
        mode: DownloadExistingVersionDiscoveryMode,
        isolation: isolated (any Actor)? = #isolation,
        fetch: () async throws -> [Version],
        refresh: () async throws -> Void,
        sleep: (Duration) async throws -> Void
    ) async throws -> [Version] {
        let initial = try await fetch()
        guard initial.isEmpty, mode == .refreshAndPoll else { return initial }
        try Task.checkCancellation()
        try await refresh()
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let versions = try await fetch()
            if !versions.isEmpty { return versions }
            if attempt == 0 { try await sleep(pollDelay) }
        }
        return []
    }
}

// MARK: - DownloadCompatibleRemuxDisclosurePolicy

/// User-facing disclosure policy for a compatible-remux choice whose authoritative download-time
/// negotiation can fall back to a bitrate-capped server conversion.
///
/// Emby currently maps that fallback to its default 1080p Convert preset. The picker always
/// discloses the fallback, and sources known to exceed the 1080p bounding box require an explicit
/// confirmation before download starts. Jellyfin does not use Emby's persistent Convert fallback.
public enum DownloadCompatibleRemuxDisclosurePolicy {
    public static let fallbackCaption =
        "If Emby can't copy the video, it will create a compatible copy capped at 1080p."

    public static let confirmationTitle = "Allow a 1080p fallback?"

    public static let confirmationMessage =
        "This source is above 1080p. Emby may create a 1080p compatible copy if it can't remux the original video. Choose a 4K bitrate preset instead to require a 4K converted copy."

    public static func showsFallbackDisclosure(backend: DownloadBackendKind) -> Bool {
        backend == .emby
    }

    public static func requiresConfirmation(backend: DownloadBackendKind,
                                            sourceWidth: Int?,
                                            sourceHeight: Int?) -> Bool {
        guard backend == .emby else { return false }
        return (sourceWidth.map { $0 > 1_920 } ?? false)
            || (sourceHeight.map { $0 > 1_080 } ?? false)
    }
}

// MARK: - TranscodeSizeEstimator

/// Pure storage-preflight size estimate for a live-transcoded download whose stream has no
/// Content-Length (GH #135 Stage 1b, extracted from `DownloadManager`).
///
/// A Jellyfin/Emby live transcode does not advertise a total size, so the download UI's
/// expected-bytes (for the progress fraction and the storage preflight) is estimated from the
/// target video bitrate × duration plus a modest audio/container allowance. The app resolves the
/// target profile (target name → bitrate) and feeds the bitrate in.
public enum TranscodeSizeEstimator {

    /// Audio/container allowance (bps) added to the selected video bitrate so the preflight is
    /// conservative without a server-reported size.
    public static let audioContainerAllowanceBps = 256_000

    /// Estimated total bytes for a `durationMs`-long transcode at `videoBitrateBps`. Returns nil
    /// when the duration is unknown/non-positive (the caller then has no estimate to show).
    public static func bytes(durationMs: Int?, videoBitrateBps: Int) -> Int? {
        guard let durationMs, durationMs > 0 else { return nil }
        let totalBitrate = videoBitrateBps + audioContainerAllowanceBps
        return Int((Double(durationMs) / 1000.0) * Double(totalBitrate) / 8.0)
    }
}

// MARK: - DownloadExpectedBytesPolicy

/// Pure expected-total byte selection used for ETA and static-range progress display.
public enum DownloadExpectedBytesPolicy {
    public static func staticRangeExpectedBytes(for record: DownloadRecord) -> Int? {
        guard record.metadata?.resolvedResumeMode(ratingKey: record.ratingKey) == .staticByteRange,
              let sourcePartSize = record.metadata?.sourcePartSize,
              sourcePartSize > 0 else { return nil }
        return sourcePartSize
    }

    public static func expectedDownloadBytes(record: DownloadRecord,
                                             liveExpectedBytes: Int?,
                                             liveBytes: Int?,
                                             staticExpectedBytes: Int?,
                                             estimatedTranscodeBytes: Int?) -> Int? {
        if let liveExpectedBytes, liveExpectedBytes > 0 {
            return liveExpectedBytes
        }
        let bytes = liveBytes ?? record.bytes
        if record.progress > 0, bytes > 0 {
            return Int(Double(bytes) / record.progress)
        }
        if let staticExpectedBytes {
            return staticExpectedBytes
        }
        return estimatedTranscodeBytes
    }
}

// MARK: - PlexOriginalFallbackPolicy

/// Pure guards for retrying a validated byte-for-byte Plex original as a compatible
/// server-prepared copy after the local AVFoundation validation probe rejects the downloaded file.
/// Applies to true originals only, never to existing-version / server-prepared downloads.
public enum PlexOriginalFallbackPolicy {
    public static func shouldFallback(record: DownloadRecord?,
                                      ratingKey: String,
                                      isTranscodeSourced: Bool,
                                      hasServerPrepQueueTitle: Bool,
                                      hasPlexSession: Bool) -> Bool {
        guard let record,
              let metadata = record.metadata,
              metadata.resolvedBackendKind(ratingKey: ratingKey) == .plex,
              !isTranscodeSourced,
              !hasServerPrepQueueTitle,
              metadata.optimizeTargetName?.isEmpty != false,
              // True originals only: an explicitly chosen existing Plex Version (and any other
              // server-prepared static artifact) is exactly what the user asked for and must
              // never be replaced by a fresh optimize (#112).
              !metadata.isServerPreparedVersion,
              hasPlexSession else {
            return false
        }
        return true
    }

    public static func fallbackTarget(storedPreference: String?, defaultPreference: String) -> String {
        let stored = storedPreference?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored,
           !stored.isEmpty,
           DownloadPresetPolicy.isExplicitDownloadPresetName(stored) {
            return stored
        }
        return defaultPreference
    }
}
