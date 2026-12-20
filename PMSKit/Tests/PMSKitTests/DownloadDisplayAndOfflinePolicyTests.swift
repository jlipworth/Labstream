import Foundation
import Testing
@testable import PMSKit

// MARK: - DownloadDisplayClassifierTests

// GH #135 Stage 1b/1c: characterization of the two pure display/estimation leaves extracted from
// DownloadManager — the live-transcoder classifier (#123 "/s" suppression) and the transcode
// size estimate (storage preflight for Content-Length-less live transcodes).

@Suite("Download display classifier")
struct DownloadDisplayClassifierTests {

    private func record(lane: DownloadLane, ratingKey: String, progress: Double,
                        embyConvertJobID: Int? = nil,
                        resumeMode: DownloadResumeMode? = nil) -> DownloadRecord {
        DownloadRecord(ratingKey: ratingKey, title: "t",
                       localURL: URL(fileURLWithPath: "/tmp/x.mp4"),
                       progress: progress, status: .downloading,
                       metadata: OfflineMetadata(ratingKey: ratingKey, title: "t", type: "movie",
                                                 downloadLane: lane,
                                                 resumeMode: resumeMode,
                                                 embyConvertJobID: embyConvertJobID))
    }

    @Test func originalIsAlwaysWireSpeed() {
        for prefix in ["plex:1", "emby:1", "jellyfin:1"] {
            #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
                record(lane: .original, ratingKey: prefix, progress: 0)))
            #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
                record(lane: .original, ratingKey: prefix, progress: 0.5)))
        }
    }

    @Test func plexOptimizeIsGatedOnlyBeforeRenderedPartExists() {
        // Plex optimize: transcoder-gated while still in server prep, then network-bound as soon
        // as the rendered Part hands off to static Range transfer — even before the first durable
        // segment makes persisted progress nonzero.
        #expect(DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "plex:1", progress: 0,
                   resumeMode: .serverPrepThenStatic)))
        #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "plex:1", progress: 0,
                   resumeMode: .staticByteRange)))
        #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "plex:1", progress: 0.2,
                   resumeMode: .staticByteRange)))
    }

    @Test func jellyfinOptimizeIsLiveForWholeTransfer() {
        // Jellyfin optimize — and legacy Emby rows without a Convert job — resolve
        // liveForwardOnly: a live encoder stream end to end.
        for prefix in ["emby:1", "jellyfin:1"] {
            #expect(DownloadDisplayClassifier.isLiveTranscoderSourced(
                record(lane: .optimize, ratingKey: prefix, progress: 0)))
            #expect(DownloadDisplayClassifier.isLiveTranscoderSourced(
                record(lane: .optimize, ratingKey: prefix, progress: 0.9)))
        }
    }

    @Test func embyConvertIsGatedOnlyBeforeRenderedFileExists() {
        // Emby persistent Convert (serverPrepThenStatic) renders first, then downloads the
        // finished File source statically — same display rule as Plex optimize, not a live
        // stream for the whole transfer.
        #expect(DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "emby:1", progress: 0, embyConvertJobID: 7,
                   resumeMode: .serverPrepThenStatic)))
        #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "emby:1", progress: 0, embyConvertJobID: 7,
                   resumeMode: .staticByteRange)))
        #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .optimize, ratingKey: "emby:1", progress: 0.4, embyConvertJobID: 7,
                   resumeMode: .staticByteRange)))
    }

    @Test func compatibleRemuxGatedUntilServerReportsSize() {
        #expect(DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .compatibleRemux, ratingKey: "emby:1", progress: 0)))
        #expect(!DownloadDisplayClassifier.isLiveTranscoderSourced(
            record(lane: .compatibleRemux, ratingKey: "emby:1", progress: 0.3)))
    }
}

@Suite("Transcode size estimator")
struct TranscodeSizeEstimatorTests {

    @Test func nilForUnknownOrZeroDuration() {
        #expect(TranscodeSizeEstimator.bytes(durationMs: nil, videoBitrateBps: 8_000_000) == nil)
        #expect(TranscodeSizeEstimator.bytes(durationMs: 0, videoBitrateBps: 8_000_000) == nil)
    }

    @Test func estimateIncludesAudioContainerAllowance() {
        // 10s at 8 Mbps video + 256 kbps allowance = (10) * (8_256_000) / 8 = 10_320_000 bytes.
        #expect(TranscodeSizeEstimator.bytes(durationMs: 10_000, videoBitrateBps: 8_000_000) == 10_320_000)
        // 1s at 1 Mbps: (1) * (1_256_000)/8 = 157_000.
        #expect(TranscodeSizeEstimator.bytes(durationMs: 1_000, videoBitrateBps: 1_000_000) == 157_000)
    }
}

// MARK: - DownloadQueueToolbarPolicyTests

@Suite("Download queue toolbar policy")
struct DownloadQueueToolbarPolicyTests {

    @Test("active downloads show Pause All")
    func activeDownloadsShowPauseAll() throws {
        for active in [DownloadStatus.queued, .preparing, .downloading] {
            let action = try #require(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                                        statuses: [active]))
            #expect(action == .pauseQueue)
            #expect(action.title == "Pause All")
            #expect(action.systemImage == "pause.circle")
        }
    }

    @Test("idle incomplete downloads show Resume All")
    func idleIncompleteDownloadsShowResumeAll() throws {
        for incomplete in [DownloadStatus.paused, .failed] {
            let action = try #require(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                                        statuses: [incomplete]))
            #expect(action == .resumeQueue)
            #expect(action.title == "Resume All")
            #expect(action.systemImage == "play.circle")
        }
    }

    @Test("active work keeps Pause All reachable in a mixed queue")
    func activeWorkDominatesIdleMixedState() {
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                  statuses: [.paused, .downloading]) == .pauseQueue)
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                  statuses: [.failed, .downloading]) == .pauseQueue)
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                  statuses: [.paused, .queued]) == .pauseQueue)
    }

    @Test("queue gate cannot hide running work")
    func queuePausedStillOffersPauseForRunningWork() {
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: true,
                                                  statuses: [DownloadStatus.complete, .failed]) == .resumeQueue)
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: true,
                                                  statuses: [DownloadStatus.queued, .preparing, .downloading]) == .pauseQueue)
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: true,
                                                  statuses: []) == .resumeQueue)
    }

    @Test("finished rows with running queue hide toolbar action")
    func finishedRowsWithRunningQueueHideToolbarAction() {
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                  statuses: [DownloadStatus.complete, .unverified]) == nil)
        #expect(DownloadQueueToolbarPolicy.action(isQueuePaused: false,
                                                  statuses: []) == nil)
    }

    @Test("resume queue retry target policy is memoryless")
    func resumeQueueRetryTargetPolicyIsMemoryless() {
        #expect(DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.paused))
        #expect(DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.failed))

        #expect(!DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.queued))
        #expect(!DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.preparing))
        #expect(!DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.downloading))
        #expect(!DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.complete))
        #expect(!DownloadQueueToolbarPolicy.shouldRetryWhenResumingQueue(.unverified))
    }
}

// MARK: - DownloadResolutionLabelTests

@Suite("Download resolution labels")
struct DownloadResolutionLabelTests {
    @Test("Wide-aspect 1080p-class encodes use width, not just height")
    func wideAspect1080UsesWidthTier() {
        #expect(DownloadResolutionLabel.label(width: 1920, height: 800) == "1080p")
        #expect(DownloadResolutionLabel.label(forVideoResolution: "1920x800") == "1080p")
    }

    @Test("Wide-aspect 4K and 720p tiers also use near-rung width")
    func wideAspectTierWidths() {
        #expect(DownloadResolutionLabel.label(width: 3840, height: 1600) == "4K")
        #expect(DownloadResolutionLabel.label(width: 1280, height: 534) == "720p")
    }

    @Test("Small odd sizes still show exact dimensions")
    func smallOddSizeShowsExactDimensions() {
        #expect(DownloadResolutionLabel.label(width: 320, height: 180) == "320×180")
        #expect(DownloadResolutionLabel.label(width: nil, height: nil) == nil)
    }

    @Test func dimensionsParser() {
        #expect(DownloadResolutionLabel.dimensions(forVideoResolution: "1920x1080")?.width == 1920)
        #expect(DownloadResolutionLabel.dimensions(forVideoResolution: "1920x1080")?.height == 1080)
        // Defensive: capital-X also parses now (the old inline copy did not lowercase).
        #expect(DownloadResolutionLabel.dimensions(forVideoResolution: "1920X1080")?.height == 1080)
        #expect(DownloadResolutionLabel.dimensions(forVideoResolution: "garbage") == nil)
    }
}

// MARK: - OfflineActiveTransferPercentageTests

@Suite("Offline active transfer percentage")
struct OfflineActiveTransferPercentageTests {
    @Test func weightsMultipleTransfersByBytes() {
        let percent = OfflineActiveTransferPercentage.integerPercent([
            .init(status: .downloading, transferredBytes: 50, trustworthyExpectedBytes: 100),
            .init(status: .downloading, transferredBytes: 900, trustworthyExpectedBytes: 900),
        ])
        #expect(percent == 95)
    }

    @Test func ignoresEveryNonTransferLifecyclePhase() {
        let percent = OfflineActiveTransferPercentage.integerPercent([
            .init(status: .queued, transferredBytes: 90, trustworthyExpectedBytes: 100),
            .init(status: .preparing, transferredBytes: 90, trustworthyExpectedBytes: 100),
            .init(status: .paused, transferredBytes: 90, trustworthyExpectedBytes: 100),
            .init(status: .failed, transferredBytes: 90, trustworthyExpectedBytes: 100),
            .init(status: .complete, transferredBytes: 100, trustworthyExpectedBytes: 100),
            .init(status: .unverified, transferredBytes: 100, trustworthyExpectedBytes: 100),
            .init(status: .downloading, transferredBytes: 25, trustworthyExpectedBytes: 100),
        ])
        #expect(percent == 25)
    }

    @Test func requiresAtLeastOneActiveByteTransfer() {
        #expect(OfflineActiveTransferPercentage.integerPercent([
            .init(status: .queued, transferredBytes: 0, trustworthyExpectedBytes: nil),
            .init(status: .complete, transferredBytes: 10, trustworthyExpectedBytes: 10),
        ]) == nil)
    }

    @Test func rejectsPartialAggregateWhenAnyActiveTotalIsUnknown() {
        #expect(OfflineActiveTransferPercentage.integerPercent([
            .init(status: .downloading, transferredBytes: 50, trustworthyExpectedBytes: 100),
            .init(status: .downloading, transferredBytes: 25, trustworthyExpectedBytes: nil),
        ]) == nil)
    }

    @Test func rejectsInvalidTotalsAndTransferredCounts() {
        #expect(OfflineActiveTransferPercentage.integerPercent([
            .init(status: .downloading, transferredBytes: 1, trustworthyExpectedBytes: 0),
        ]) == nil)
        #expect(OfflineActiveTransferPercentage.integerPercent([
            .init(status: .downloading, transferredBytes: -1, trustworthyExpectedBytes: 100),
        ]) == nil)
    }

    @Test func clampsOverrunAtOneHundredPercent() {
        #expect(OfflineActiveTransferPercentage.integerPercent([
            .init(status: .downloading, transferredBytes: 110, trustworthyExpectedBytes: 100),
        ]) == 100)
    }
}

// MARK: - OfflineDownloadSortTests

@Suite("Offline download sort")
struct OfflineDownloadSortTests {

    @Test("episodes sort by show season episode before episode title")
    func episodesSortByShowSeasonEpisode() {
        let rows = [
            movie("Project Hail Mary"),
            episode(show: "The Crown", season: 1, episode: 2, title: "Hyde Park Corner"),
            movie("The Matrix"),
            episode(show: "The Crown", season: 1, episode: 1, title: "Wolferton Splash"),
            movie("A Serious Man"),
        ]

        let sorted = OfflineDownloadSort.sorted(rows).map(\.title)

        #expect(sorted == [
            "A Serious Man",
            "Project Hail Mary",
            "Wolferton Splash",
            "Hyde Park Corner",
            "The Matrix",
        ])
    }

    @Test("missing episode indices sort after known season episode numbers")
    func missingEpisodeIndicesSortAfterKnownNumbers() {
        let rows = [
            episode(show: "Show", season: nil, episode: nil, title: "Special"),
            episode(show: "Show", season: 2, episode: 1, title: "Premiere"),
            episode(show: "Show", season: 1, episode: 10, title: "Finale"),
        ]

        let sorted = OfflineDownloadSort.sorted(rows).map(\.title)

        #expect(sorted == ["Finale", "Premiere", "Special"])
    }

    @Test("legacy rows without metadata keep title ordering")
    func legacyRowsWithoutMetadataKeepTitleOrdering() {
        let rows = [record(title: "zeta", metadata: nil),
                    record(title: "Alpha", metadata: nil),
                    record(title: "beta", metadata: nil)]

        #expect(OfflineDownloadSort.sorted(rows).map(\.title) == ["Alpha", "beta", "zeta"])
    }

    private func movie(_ title: String) -> DownloadRecord {
        record(title: title,
               metadata: OfflineMetadata(ratingKey: "movie:\(title)", title: title, type: "movie"))
    }

    private func episode(show: String,
                         season: Int?,
                         episode: Int?,
                         title: String) -> DownloadRecord {
        record(title: title,
               metadata: OfflineMetadata(ratingKey: "episode:\(show):\(season ?? -1):\(episode ?? -1):\(title)",
                                         title: title,
                                         type: "episode",
                                         grandparentTitle: show,
                                         parentIndex: season,
                                         index: episode))
    }

    private func record(title: String, metadata: OfflineMetadata?) -> DownloadRecord {
        DownloadRecord(ratingKey: metadata?.ratingKey ?? "legacy:\(title)",
                       title: title,
                       localURL: URL(fileURLWithPath: "/tmp/\(title).mp4"),
                       metadata: metadata)
    }
}

// MARK: - OfflineLaunchAvailabilityTests

@Suite("Offline launch availability")
struct OfflineLaunchAvailabilityTests {
    private let file = URL(fileURLWithPath: "/tmp/offline-launch-test.mp4")

    @Test("requires a completed row whose local file still exists")
    func requiresCompletedPresentFile() {
        let complete = DownloadRecord(ratingKey: "plex:item", title: "Item",
                                      localURL: file, status: .complete)
        let unverified = DownloadRecord(ratingKey: "jellyfin:item", title: "Item",
                                        localURL: file, status: .unverified)
        let queued = DownloadRecord(ratingKey: "emby:item", title: "Item",
                                    localURL: file, status: .queued)

        #expect(OfflineLaunchAvailability.hasPlayableDownload(records: [complete]) { _ in true })
        #expect(OfflineLaunchAvailability.hasPlayableDownload(records: [unverified]) { _ in true })
        #expect(!OfflineLaunchAvailability.hasPlayableDownload(records: [queued]) { _ in true })
        #expect(!OfflineLaunchAvailability.hasPlayableDownload(records: [complete]) { _ in false })
        #expect(!OfflineLaunchAvailability.hasPlayableDownload(records: []) { _ in true })
    }

    @Test("admits only a transient restore failure with a playable download")
    func admitsOnlyTransientFailureWithPlayableDownload() {
        #expect(OfflineLaunchAvailability.admitsOfflineLaunch(
            restoreOutcome: .temporarilyUnavailable, hasPlayableDownload: true))

        let refused: [SessionRestoreOutcome?] = [
            nil, .restored, .missingCredential, .invalidCredential, .unconfirmedCredential
        ]
        for outcome in refused {
            #expect(!OfflineLaunchAvailability.admitsOfflineLaunch(
                restoreOutcome: outcome, hasPlayableDownload: true))
        }
        // No completed local media file: keep the sign-in/retry surface.
        #expect(!OfflineLaunchAvailability.admitsOfflineLaunch(
            restoreOutcome: .temporarilyUnavailable, hasPlayableDownload: false))
    }

    @Test("an HTTP 403 restore never opens Offline; 429/5xx/transport do")
    func forbiddenNeverAdmitsOffline() {
        #expect(SessionRestoreOutcome.preservedFailure(httpStatus: 403) == .unconfirmedCredential)
        #expect(!OfflineLaunchAvailability.admitsOfflineLaunch(
            restoreOutcome: .preservedFailure(httpStatus: 403), hasPlayableDownload: true))
        for status in [nil, 429, 500, 502, 503] as [Int?] {
            #expect(SessionRestoreOutcome.preservedFailure(httpStatus: status)
                == .temporarilyUnavailable)
            #expect(OfflineLaunchAvailability.admitsOfflineLaunch(
                restoreOutcome: .preservedFailure(httpStatus: status), hasPlayableDownload: true))
        }
    }
}

@Suite("Session restore outcome")
struct SessionRestoreOutcomeTests {
    @Test("only missing and invalid credentials are retired")
    func retainsSavedCredential() {
        #expect(SessionRestoreOutcome.restored.retainsSavedCredential)
        #expect(SessionRestoreOutcome.temporarilyUnavailable.retainsSavedCredential)
        #expect(SessionRestoreOutcome.unconfirmedCredential.retainsSavedCredential)
        #expect(!SessionRestoreOutcome.missingCredential.retainsSavedCredential)
        #expect(!SessionRestoreOutcome.invalidCredential.retainsSavedCredential)
    }

    @Test("runtime readiness is authoritative")
    func reconcilesWithRuntimeReadiness() {
        let all: [SessionRestoreOutcome] = [
            .restored, .missingCredential, .invalidCredential, .unconfirmedCredential,
            .temporarilyUnavailable
        ]
        for outcome in all {
            #expect(outcome.reconciled(hasUsableSession: true) == .restored)
        }
        #expect(SessionRestoreOutcome.restored.reconciled(hasUsableSession: false)
            == .temporarilyUnavailable)
        #expect(SessionRestoreOutcome.invalidCredential.reconciled(hasUsableSession: false)
            == .invalidCredential)
        #expect(SessionRestoreOutcome.missingCredential.reconciled(hasUsableSession: false)
            == .missingCredential)
        #expect(SessionRestoreOutcome.unconfirmedCredential.reconciled(hasUsableSession: false)
            == .unconfirmedCredential)
        #expect(SessionRestoreOutcome.temporarilyUnavailable.reconciled(hasUsableSession: false)
            == .temporarilyUnavailable)
    }
}

// MARK: - OfflineSidebarStatusPolicyTests

@Suite("Offline sidebar status")
struct OfflineSidebarStatusPolicyTests {
    @Test("single transfer may use its percent")
    func single() throws {
        let value = try #require(OfflineSidebarStatusPolicy.presentation([
            OfflineActiveTransferPercentage.Sample(status: .downloading,
                                                    transferredBytes: 25,
                                                    trustworthyExpectedBytes: 100),
        ]))
        #expect(value.visibleText == "25%")
        #expect(value.activeCount == 1)
    }

    @Test("multiple transfers label byte-weighted aggregate explicitly")
    func multiple() throws {
        let value = try #require(OfflineSidebarStatusPolicy.presentation([
            OfflineActiveTransferPercentage.Sample(status: .downloading,
                                                    transferredBytes: 50,
                                                    trustworthyExpectedBytes: 100),
            OfflineActiveTransferPercentage.Sample(status: .downloading,
                                                    transferredBytes: 900,
                                                    trustworthyExpectedBytes: 900),
        ]))
        #expect(value.visibleText == "2 active · 95%")
        #expect(value.accessibilityValue.contains("aggregate progress"))
    }

    @Test("unknown total keeps count and suppresses partial percent")
    func unknownTotal() throws {
        let value = try #require(OfflineSidebarStatusPolicy.presentation([
            OfflineActiveTransferPercentage.Sample(status: .downloading,
                                                    transferredBytes: 50,
                                                    trustworthyExpectedBytes: 100),
            OfflineActiveTransferPercentage.Sample(status: .downloading,
                                                    transferredBytes: 10,
                                                    trustworthyExpectedBytes: nil),
        ]))
        #expect(value.visibleText == "2 active")
        #expect(value.aggregatePercent == nil)
        #expect(value.accessibilityValue.contains("total size unknown"))
    }
}

// MARK: - P7DownloadContainerTests

struct P7DownloadContainerTests {
    @Test(arguments: ["mp4,m4v", " MP4 , M4V "])
    func firstContainerTokenIsUsedEverywhere(container: String) throws {
        let part = Part(id: 1, key: "/Items/fixture/media/source", container: container)
        let item = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie",
            media: [Media(id: 1, container: container, part: [part])])
        let selection = DownloadMediaSelectionPolicy.selection(item: item, mediaIndex: 0, partIndex: 0)
        let request = try JellyfinLibrary.downloadRequest(server: URL(string: "https://media.invalid")!,
            token: "", identity: JellyfinClientIdentity(client: "Fixture", device: "Fixture", deviceId: "fixture", version: "1"),
            itemId: "fixture", mediaSourceId: "source", container: container)
        do {
            #expect(OfflineDownloadDecision.isLocallyPlayableOriginal(part: part))
            #expect(request.url?.lastPathComponent == "stream.mp4")
            #expect(DownloadMediaSelectionPolicy.containerExtension(selection: selection) == "mp4")
        }
        #expect(DownloadMediaSelectionPolicy.containerExtension(selection: selection,
            existingRelativePath: "fixture.mov") == "mov")
    }

    @Test func unknownContainerAndFirstUnplayableTokenRetainPolicy() {
        #expect(!OfflineDownloadDecision.isLocallyPlayableOriginal(part: nil))
        #expect(!OfflineDownloadDecision.isLocallyPlayableOriginal(
            part: Part(id: 1, key: "/fixture", container: "mkv,mp4")))
    }
}

// MARK: - P7OfflineLifecycleTests

struct P7OfflineLifecycleTests {
    @Test(arguments: [DownloadUnverifiedReason.probeMiss("fixture"), .backgroundProbeDeferred, .migratedUnknown])
    func actualPlayingVerifiesEligibleReasons(reason: DownloadUnverifiedReason) {
        let initial = DownloadLifecycleState(lifecycle: .unverified,
            history: .init(unverifiedReason: reason))
        let result = DownloadLifecycleReducer.reduce(initial, .localPlaybackProgressed,
            facts: .init(route: .forwardOnly, body: .published))
        #expect(result.state?.lifecycle == .complete)
        #expect(result.state?.history.unverifiedReason == nil)
    }

    @Test func actualPlayingCannotEraseRepeatedTruncation() throws {
        let initial = DownloadLifecycleState(lifecycle: .unverified,
            history: .init(unverifiedReason: .truncatedRepeated))
        let transition = DownloadLifecycleReducer.reduce(initial, .localPlaybackProgressed,
            facts: .init(route: .forwardOnly, body: .published))
        let after = transition.state ?? initial
        // Simulate persisted history decoding as well as the immediate reducer result.
        let reloaded = try JSONDecoder().decode(DownloadAttemptHistory.self,
            from: JSONEncoder().encode(after.history))
        #expect(after.lifecycle == .unverified)
        #expect(reloaded.unverifiedReason == .truncatedRepeated)
    }
}

// MARK: - P7SubtitleSourceCodingTests

struct P7SubtitleSourceCodingTests {
    @Test func independentSubtitleOriginSurvivesMetadataRoundTrip() throws {
        let original = OfflineMetadata(ratingKey: "fixture", title: "Fixture", type: "movie",
            backendKind: .emby, mediaSourceID: "output-c")
        let encoded = try JSONEncoder().encode(original)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["textSubtitleSourceMediaSourceID"] = "source-s"
        let reloaded = try JSONDecoder().decode(OfflineMetadata.self,
            from: JSONSerialization.data(withJSONObject: object))
        let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reloaded)) as? [String: Any])
        #expect(reloaded.mediaSourceID == "output-c")
        do {
            #expect(saved["textSubtitleSourceMediaSourceID"] as? String == "source-s")
        }
        // Existing v5 rows without the future optional field still decode and keep output identity.
        #expect(try JSONDecoder().decode(OfflineMetadata.self, from: encoded).mediaSourceID == "output-c")
    }
    @Test func optionalFieldIsV5CompatibleAndSurvivesHandoffMerge() throws {
        var old = OfflineMetadata(ratingKey: "fixture", title: "Fixture", type: "movie",
            backendKind: .emby, mediaSourceID: "source-s")
        let oldBytes = try JSONEncoder().encode(old)
        #expect(try JSONDecoder().decode(OfflineMetadata.self, from: oldBytes)
            .textSubtitleSourceMediaSourceID == nil)
        var object = try #require(JSONSerialization.jsonObject(with: oldBytes) as? [String: Any])
        object["futureV5Field"] = ["ignored": true]
        #expect(try JSONDecoder().decode(OfflineMetadata.self,
            from: JSONSerialization.data(withJSONObject: object)).mediaSourceID == "source-s")
        old.textSubtitleSourceMediaSourceID = "source-s"
        var handoff = OfflineMetadata(ratingKey: "fixture", title: "Fixture", type: "movie",
            backendKind: .emby, mediaSourceID: "output-c")
        handoff.preserveCachedSideAssets(from: old)
        let reloaded = try JSONDecoder().decode(OfflineMetadata.self, from: JSONEncoder().encode(handoff))
        #expect(reloaded.mediaSourceID == "output-c")
        #expect(reloaded.textSubtitleSourceMediaSourceID == "source-s")
        // Old readers consume their known v5 scalars and ignore the additive field.
        struct OldReader: Decodable { let mediaSourceID: String? }
        #expect(try JSONDecoder().decode(OldReader.self, from: JSONEncoder().encode(handoff))
            .mediaSourceID == "output-c")
    }

}
