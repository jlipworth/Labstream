import Foundation
import Testing
@testable import PMSKit

// MARK: - DownloadDiskSpacePolicyTests

@Suite("Download disk space policy")
struct DownloadDiskSpacePolicyTests {
    @Test("Classifies Cocoa 640 and POSIX ENOSPC as out of space")
    func classifiesOutOfSpaceCodes() {
        #expect(DownloadDiskSpacePolicy.isOutOfSpace(
            errorDomain: NSCocoaErrorDomain,
            errorCode: CocoaError.fileWriteOutOfSpace.rawValue))
        #expect(DownloadDiskSpacePolicy.isOutOfSpace(
            errorDomain: NSPOSIXErrorDomain, errorCode: Int(ENOSPC)))
    }

    @Test("Other file and URL errors are not out of space")
    func rejectsOtherErrors() {
        #expect(!DownloadDiskSpacePolicy.isOutOfSpace(
            errorDomain: NSCocoaErrorDomain, errorCode: CocoaError.fileNoSuchFile.rawValue))
        #expect(!DownloadDiskSpacePolicy.isOutOfSpace(
            errorDomain: NSPOSIXErrorDomain, errorCode: Int(ECONNRESET)))
        #expect(!DownloadDiskSpacePolicy.isOutOfSpace(
            errorDomain: NSURLErrorDomain, errorCode: NSURLErrorNetworkConnectionLost))
    }

    @Test("Walks the underlying-error chain to a wrapped ENOSPC")
    func walksUnderlyingChain() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let cocoa = NSError(domain: NSCocoaErrorDomain,
                            code: CocoaError.fileWriteOutOfSpace.rawValue,
                            userInfo: [NSUnderlyingErrorKey: posix])
        let url = NSError(domain: NSURLErrorDomain,
                          code: NSURLErrorCannotWriteToFile,
                          userInfo: [NSUnderlyingErrorKey: cocoa])

        #expect(DownloadDiskSpacePolicy.isOutOfSpace(url))
        #expect(DownloadDiskSpacePolicy.isOutOfSpace(cocoa))
        #expect(DownloadDiskSpacePolicy.isOutOfSpace(posix))
    }

    @Test("A chain with no out-of-space member is not classified")
    func cleanChainNotClassified() {
        let inner = NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        let outer = NSError(domain: NSURLErrorDomain,
                            code: NSURLErrorNetworkConnectionLost,
                            userInfo: [NSUnderlyingErrorKey: inner])

        #expect(!DownloadDiskSpacePolicy.isOutOfSpace(outer))
    }

    // B01: a resume from a durable static checkpoint needs only the remaining bytes plus the
    // headroom, matching the continuation preflight and the auto-resume park check.
    @Test("Start preflight for a checkpointed resume requires only remaining bytes plus headroom")
    func startPreflightUsesRemainingBytesForCheckpointedResume() {
        let gb: Int64 = 1_000_000_000
        let headroom: Int64 = 500_000_000
        // 60 GB item, 55 GB durable: 5 GB remaining + headroom.
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: Int(60 * gb), durableCheckpointBytes: Int(55 * gb)) == 5 * gb + headroom)
        // No checkpoint (opaque lane or fresh start): the full expected size plus headroom.
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: Int(60 * gb), durableCheckpointBytes: nil) == 60 * gb + headroom)
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: Int(60 * gb), durableCheckpointBytes: 0) == 60 * gb + headroom)
        // Unknown size keeps the bare headroom floor.
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: nil, durableCheckpointBytes: Int(5 * gb)) == headroom)
        // An oversized checkpoint is truncated to zero by the range start, so it buys nothing.
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: Int(10 * gb), durableCheckpointBytes: Int(11 * gb)) == 10 * gb + headroom)
        // A complete checkpoint needs only the headroom (the start finalizes it).
        #expect(DownloadDiskSpacePolicy.requiredFreeBytesToStart(
            expectedBytes: Int(10 * gb), durableCheckpointBytes: Int(10 * gb)) == headroom)
    }
}

// MARK: - DownloadExpectedBytesPolicyTests

@Suite("Download expected bytes policy")
struct DownloadExpectedBytesPolicyTests {
    private let url = URL(fileURLWithPath: "/tmp/labstream-expected-bytes.mp4")

    private func record(progress: Double = 0,
                        bytes: Int = 0,
                        resumeMode: DownloadResumeMode = .staticByteRange,
                        sourcePartSize: Int? = 1_000) -> DownloadRecord {
        let ratingKey = DownloadRecordIdentity.recordKey(for: "item", backend: .jellyfin)
        let metadata = OfflineMetadata(ratingKey: ratingKey,
                                       title: "Title",
                                       type: "movie",
                                       sourcePartSize: sourcePartSize,
                                       backendKind: .jellyfin,
                                       downloadLane: .original,
                                       resumeMode: resumeMode)
        return DownloadRecord(ratingKey: ratingKey,
                              title: "Title",
                              localURL: url,
                              bytes: bytes,
                              progress: progress,
                              status: .downloading,
                              metadata: metadata)
    }

    @Test("Static range expected bytes require static resume mode and positive source size")
    func staticRangeExpectedBytes() {
        #expect(DownloadExpectedBytesPolicy.staticRangeExpectedBytes(for: record(sourcePartSize: 42)) == 42)
        #expect(DownloadExpectedBytesPolicy.staticRangeExpectedBytes(for: record(resumeMode: .liveForwardOnly,
                                                                                sourcePartSize: 42)) == nil)
        #expect(DownloadExpectedBytesPolicy.staticRangeExpectedBytes(for: record(sourcePartSize: 0)) == nil)
        #expect(DownloadExpectedBytesPolicy.staticRangeExpectedBytes(for: record(sourcePartSize: nil)) == nil)
    }

    @Test("Expected bytes precedence preserves live, content length, static, estimate order")
    func expectedBytesPrecedence() {
        let row = record(progress: 0.25, bytes: 200)
        #expect(DownloadExpectedBytesPolicy.expectedDownloadBytes(record: row,
                                                                 liveExpectedBytes: 2_000,
                                                                 liveBytes: 300,
                                                                 staticExpectedBytes: 1_500,
                                                                 estimatedTranscodeBytes: 1_200) == 2_000)
        #expect(DownloadExpectedBytesPolicy.expectedDownloadBytes(record: row,
                                                                 liveExpectedBytes: nil,
                                                                 liveBytes: 300,
                                                                 staticExpectedBytes: 1_500,
                                                                 estimatedTranscodeBytes: 1_200) == 1_200)
        #expect(DownloadExpectedBytesPolicy.expectedDownloadBytes(record: record(progress: 0, bytes: 0),
                                                                 liveExpectedBytes: nil,
                                                                 liveBytes: nil,
                                                                 staticExpectedBytes: 1_500,
                                                                 estimatedTranscodeBytes: 1_200) == 1_500)
        #expect(DownloadExpectedBytesPolicy.expectedDownloadBytes(record: record(progress: 0, bytes: 0),
                                                                 liveExpectedBytes: nil,
                                                                 liveBytes: nil,
                                                                 staticExpectedBytes: nil,
                                                                 estimatedTranscodeBytes: 1_200) == 1_200)
    }

    @Test("Zero or missing live expected bytes are ignored")
    func zeroLiveExpectedBytesIgnored() {
        let row = record(progress: 0, bytes: 0)
        #expect(DownloadExpectedBytesPolicy.expectedDownloadBytes(record: row,
                                                                 liveExpectedBytes: 0,
                                                                 liveBytes: nil,
                                                                 staticExpectedBytes: 1_500,
                                                                 estimatedTranscodeBytes: 1_200) == 1_500)
    }
}

// MARK: - DownloadStorageAdmissionPolicyTests

@Suite("Download storage admission policy (P5)")
struct DownloadStorageAdmissionPolicyTests {
    private typealias P = DownloadStorageAdmissionPolicy
    private let gib = 1 << 30
    private var headroom: Int64 { P.headroomBytes }

    /// B01: a 10 GiB file with a 9 GiB checkpoint and the 1 GiB tail already held needs only the
    /// append peak plus headroom; held bytes are never charged twice.
    @Test func heldOnlyCompletionNeedsTheAppendPeakAndHeadroom() {
        let required = P.requiredAdditionalFreeBytes(
            expectedBytes: 10 * gib, durableCheckpointBytes: 9 * gib,
            heldBodyBytes: gib, largestPendingAppendBytes: gib)
        #expect(required == Int64(gib) + headroom)
    }

    @Test func futureSegmentsAndSideAssetsAreCharged() {
        let required = P.requiredAdditionalFreeBytes(
            expectedBytes: 10 * gib, durableCheckpointBytes: 4 * gib,
            heldBodyBytes: gib, largestPendingAppendBytes: gib, futureSideAssetBytes: 50_000_000)
        #expect(required == Int64(5 * gib) + Int64(gib) + 50_000_000 + headroom)
    }

    @Test func unknownSizeChargesOnlyPeakSideAssetsAndHeadroom() {
        #expect(P.requiredAdditionalFreeBytes(expectedBytes: nil, durableCheckpointBytes: nil)
            == headroom)
        #expect(P.requiredAdditionalFreeBytes(expectedBytes: nil, durableCheckpointBytes: 5,
                                              largestPendingAppendBytes: 7, futureSideAssetBytes: 3)
            == 10 + headroom)
    }

    @Test func anOversizedCheckpointShieldsNothing() {
        #expect(P.requiredAdditionalFreeBytes(expectedBytes: 100, durableCheckpointBytes: 200)
            == 100 + headroom)
    }

    /// B24: a retried partial is counted once; an admitted row reserves its known remaining
    /// bytes; a failed row counts only what it holds.
    @Test func capUsageCountsEachRowOnceAndReservesActiveRemaining() {
        let rows = [
            P.CapRow(id: "active", retainedBytes: 300, sideAssetBytes: 10,
                     estimatedTotalBytes: 1_000, reservesRemaining: true),
            P.CapRow(id: "failed", retainedBytes: 200, sideAssetBytes: 5,
                     estimatedTotalBytes: 1_000, reservesRemaining: false),
            P.CapRow(id: "unknown", retainedBytes: 50, sideAssetBytes: 0,
                     estimatedTotalBytes: nil, reservesRemaining: true),
        ]
        #expect(P.capUsage(rows) == (1_000 + 10) + (200 + 5) + 50)
        // Retrying the failed row replaces its 200 bytes with its 1 000 estimate (keeps assets).
        #expect(P.capProjection(rows: rows, addingBytes: 1_000, replacingRowID: "failed")
            == (1_000 + 10) + 50 + 1_000 + 5)
        // A new download adds its estimate on top.
        #expect(P.capProjection(rows: rows, addingBytes: 400, replacingRowID: nil)
            == P.capUsage(rows) + 400)
    }

    @Test func capRejectionUsesTheSelfExcludingProjection() {
        let rows = [P.CapRow(id: "retry", retainedBytes: 900, sideAssetBytes: 0,
                             estimatedTotalBytes: 1_000, reservesRemaining: false)]
        // Old double count: 900 + 1 000 > 1 500. Replacing its own row: 1 000 ≤ 1 500.
        #expect(P.capRejection(rows: rows, addingBytes: 1_000, replacingRowID: "retry",
                               limitBytes: 1_500) == nil)
        #expect(P.capRejection(rows: rows, addingBytes: 1_000, replacingRowID: nil,
                               limitBytes: 1_500) != nil)
        #expect(P.capRejection(rows: rows, addingBytes: nil, replacingRowID: nil,
                               limitBytes: 1) == nil, "unknown sizes are surfaced, not refused")
        #expect(P.capRejection(rows: rows, addingBytes: 5_000, replacingRowID: nil,
                               limitBytes: 0) == nil, "unlimited")
    }
}

// MARK: - DownloadStorageEstimatePolicyTests

@Suite("Download storage estimate policy")
struct DownloadStorageEstimatePolicyTests {
    @Test("Media estimates preserve source-sized and bitrate-sized choices")
    func mediaEstimates() {
        #expect(DownloadStorageEstimatePolicy.estimatedMediaBytes(source: .sourceFile,
                                                                 sourcePartBytes: 123,
                                                                 durationMs: 10_000) == 123)
        #expect(DownloadStorageEstimatePolicy.estimatedMediaBytes(source: .sourceFile,
                                                                 sourcePartBytes: nil,
                                                                 durationMs: 10_000) == nil)
        #expect(DownloadStorageEstimatePolicy.estimatedMediaBytes(source: .transcode(videoBitrateBps: 8_000_000),
                                                                 sourcePartBytes: 123,
                                                                 durationMs: 10_000)
            == TranscodeSizeEstimator.bytes(durationMs: 10_000, videoBitrateBps: 8_000_000))
    }

    @Test("Side asset estimates include chapter images and duration-based trickplay for all backends")
    func sideAssetEstimates() {
        let chapterOnly = 2 * 30_000
        #expect(DownloadStorageEstimatePolicy.estimatedSideAssetBytes(durationMs: nil,
                                                                     backend: .emby,
                                                                     chapterImageCount: 2) == chapterOnly)
        #expect(DownloadStorageEstimatePolicy.estimatedSideAssetBytes(durationMs: nil,
                                                                     backend: .plex,
                                                                     chapterImageCount: 2) == chapterOnly)
        #expect(DownloadStorageEstimatePolicy.estimatedSideAssetBytes(durationMs: nil,
                                                                     backend: .jellyfin,
                                                                     chapterImageCount: 2) == chapterOnly)
        #expect(DownloadStorageEstimatePolicy.estimatedSideAssetBytes(durationMs: 60_000,
                                                                     backend: .plex,
                                                                     chapterImageCount: 0) > 0)
        #expect(DownloadStorageEstimatePolicy.estimatedSideAssetBytes(durationMs: 60_000,
                                                                     backend: .emby,
                                                                     chapterImageCount: 0) > 0)
    }

    /// B81 (P5): the old contract turned an unknown media size into a known extras-only estimate.
    @Test("Total estimate adds side assets; an unknown media size stays unknown")
    func totalBytes() {
        #expect(DownloadStorageEstimatePolicy.totalBytes(mediaBytes: 100, sideAssetBytes: 0) == 100)
        #expect(DownloadStorageEstimatePolicy.totalBytes(mediaBytes: 100, sideAssetBytes: 25) == 125)
        #expect(DownloadStorageEstimatePolicy.totalBytes(mediaBytes: nil, sideAssetBytes: 25) == nil)
        #expect(DownloadStorageEstimatePolicy.totalBytes(mediaBytes: nil, sideAssetBytes: 0) == nil)
    }

    @Test("Item estimate composes selected media choice and backend side assets")
    func itemEstimateComposesMediaAndSideAssets() throws {
        let item = MediaItem(ratingKey: "m1",
                             title: "Movie",
                             type: "movie",
                             duration: 60_000,
                             media: [
                                Media(id: 1,
                                      part: [Part(id: 10, key: "/p/10", size: 1_000_000)])
                             ],
                             chapters: [
                                Chapter(tag: "A", startTimeOffset: 0, endTimeOffset: 10_000, thumb: "/chapter/1"),
                                Chapter(tag: "B", startTimeOffset: 10_000, endTimeOffset: 20_000, thumb: nil),
                                Chapter(tag: "C", startTimeOffset: 20_000, endTimeOffset: 30_000, thumb: "/chapter/3"),
                             ])

        let embyOriginal = try #require(DownloadStorageEstimatePolicy.estimatedTotalBytes(
            for: item,
            choice: .original,
            backend: .emby))
        #expect(embyOriginal == 1_360_000)

        let plexOriginal = try #require(DownloadStorageEstimatePolicy.estimatedTotalBytes(
            for: item,
            choice: .original,
            backend: .plex))
        #expect(plexOriginal == embyOriginal)

        let transcode = try #require(DownloadStorageEstimatePolicy.estimatedTotalBytes(
            for: item,
            choice: .optimize(targetName: "720p 4 Mbps"),
            backend: .emby))
        #expect(transcode == TranscodeSizeEstimator.bytes(durationMs: 60_000,
                                                         videoBitrateBps: 4_000_000)! + 360_000)
    }
}

// MARK: - DownloadStorageLimitPolicyTests

@Suite("Download storage limit policy")
struct DownloadStorageLimitPolicyTests {
    @Test("Labels preserve configured caps and unlimited fallback")
    func labels() {
        #expect(DownloadStorageLimitPolicy.unlimited == 0)
        #expect(DownloadStorageLimitPolicy.label(bytes: 0) == "Unlimited")
        #expect(DownloadStorageLimitPolicy.label(bytes: 10 * 1_000_000_000) == "10 GB")
        #expect(DownloadStorageLimitPolicy.label(bytes: -1) == "Unlimited")
        #expect(DownloadStorageLimitPolicy.label(bytes: 12_345).contains("KB"))
    }

    @Test("Rejection message only appears when projected usage exceeds a positive cap")
    func rejectionGate() {
        #expect(DownloadStorageLimitPolicy.rejectionMessage(adding: nil,
                                                            currentBytes: 9_000_000_000,
                                                            limitBytes: 10_000_000_000) == nil)
        #expect(DownloadStorageLimitPolicy.rejectionMessage(adding: 2_000_000_000,
                                                            currentBytes: 9_000_000_000,
                                                            limitBytes: 0) == nil)
        #expect(DownloadStorageLimitPolicy.rejectionMessage(adding: 1_000_000_000,
                                                            currentBytes: 9_000_000_000,
                                                            limitBytes: 10_000_000_000) == nil)
        let message = DownloadStorageLimitPolicy.rejectionMessage(adding: 2_000_000_000,
                                                                  currentBytes: 9_000_000_000,
                                                                  limitBytes: 10_000_000_000)
        #expect(message?.contains("This download needs about") == true)
        #expect(message?.contains("10 GB") == true)
        #expect(message?.contains("Increase the limit") == true)
    }
}

// MARK: - DownloadStorageSnapshotTests

struct DownloadStorageSnapshotTests {
    @Test func provenanceKeepsDisplayAndCapMeaningsSeparate() {
        let snapshot = DownloadStorageSnapshot(
            durableMediaBytes: 100, durableSideAssetBytes: 20,
            heldOrResumeArtifactBytes: .known(30), liveOSTemporaryBytes: .unknown,
            expectedReservationBytes: .known(500))

        #expect(snapshot.displayBytes == nil)
        #expect(snapshot.capEnforcementBytes == 120)
        #expect(snapshot.hasUnknownPhysicalBytes)
        #expect(snapshot.components.last?.provenance == .expectedReservation)
        #expect(snapshot.components.last?.measurement == .known(500))
    }

    @Test func nonApplicableComponentsDoNotMakeKnownPhysicalTotalUnknown() {
        let snapshot = DownloadStorageSnapshot(
            durableMediaBytes: 100, durableSideAssetBytes: 20,
            heldOrResumeArtifactBytes: .notApplicable,
            liveOSTemporaryBytes: .notApplicable,
            expectedReservationBytes: .notApplicable)
        #expect(snapshot.displayBytes == 120)
        #expect(!snapshot.hasUnknownPhysicalBytes)
    }
}
