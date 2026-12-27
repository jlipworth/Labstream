import Foundation
import Testing
@testable import PMSKit

// MARK: - DownloadChoicePolicyTests

@Suite("Download choice policy")
struct DownloadChoicePolicyTests {
    @Test("Diagnostic labels are stable")
    func diagnosticLabels() {
        #expect(DownloadChoicePolicy.diagnosticChoiceLabel(.original) == "original")
        #expect(DownloadChoicePolicy.diagnosticChoiceLabel(.existingVersion) == "existing_version")
        #expect(DownloadChoicePolicy.diagnosticChoiceLabel(.optimize(targetName: "720p 4 Mbps")) == "optimize:720p 4 Mbps")
        #expect(DownloadChoicePolicy.diagnosticChoiceLabel(.optimizeCompatible) == "optimize_compatible")
    }

    @Test("Requested profile labels preserve user-facing queue intent")
    func requestedProfileLabels() {
        #expect(DownloadChoicePolicy.requestedProfileLabel(for: .original) == "Original file")
        #expect(DownloadChoicePolicy.requestedProfileLabel(for: .existingVersion) == "Existing server version")
        #expect(DownloadChoicePolicy.requestedProfileLabel(for: .optimize(targetName: "4K 40 Mbps")) == "4K 40 Mbps")
        #expect(DownloadChoicePolicy.requestedProfileLabel(for: .optimizeCompatible) == "Original quality (compatible)")
    }

    @Test("Persisted lanes preserve transfer semantics")
    func lanes() {
        #expect(DownloadChoicePolicy.downloadLane(for: .original) == .original)
        #expect(DownloadChoicePolicy.downloadLane(for: .existingVersion) == .original)
        #expect(DownloadChoicePolicy.downloadLane(for: .optimize(targetName: "1080p")) == .optimize)
        #expect(DownloadChoicePolicy.downloadLane(for: .optimizeCompatible) == .compatibleRemux)
    }

    @Test("Only existing versions are server prepared by choice alone")
    func serverPreparedFlag() {
        #expect(!DownloadChoicePolicy.isServerPreparedVersion(for: .original))
        #expect(DownloadChoicePolicy.isServerPreparedVersion(for: .existingVersion))
        #expect(!DownloadChoicePolicy.isServerPreparedVersion(for: .optimize(targetName: "1080p")))
        #expect(!DownloadChoicePolicy.isServerPreparedVersion(for: .optimizeCompatible))
    }
}

// MARK: - DownloadCompatibleRemuxDisclosurePolicyTests

@Suite("Compatible-remux fallback disclosure")
struct DownloadCompatibleRemuxDisclosurePolicyTests {
    @Test("Only Emby displays the persistent Convert fallback disclosure")
    func backendScope() {
        #expect(DownloadCompatibleRemuxDisclosurePolicy.showsFallbackDisclosure(backend: .emby))
        #expect(!DownloadCompatibleRemuxDisclosurePolicy.showsFallbackDisclosure(backend: .jellyfin))
        #expect(!DownloadCompatibleRemuxDisclosurePolicy.showsFallbackDisclosure(backend: .plex))
    }

    @Test("Known above-1080p Emby sources require confirmation")
    func confirmationBoundary() {
        #expect(DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: .emby, sourceWidth: 3_840, sourceHeight: 2_160))
        #expect(DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: .emby, sourceWidth: 1_920, sourceHeight: 1_200))
        #expect(!DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: .emby, sourceWidth: 1_920, sourceHeight: 1_080))
        #expect(!DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: .emby, sourceWidth: nil, sourceHeight: nil))
        #expect(!DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: .jellyfin, sourceWidth: 3_840, sourceHeight: 2_160))
    }
}

// MARK: - DownloadExistingVersionDiscoveryTests

/// B68: the Emby existing-version refresh-and-poll belongs to the single-item sheet. Season
/// planning fetches once per episode, with no server refresh and no sleep.
@Suite("Download existing-version discovery")
struct DownloadExistingVersionDiscoveryTests {
    @MainActor
    private final class Probe {
        var fetches = 0
        var refreshes = 0
        var sleeps = 0
        var results: [[Int]]

        init(results: [[Int]]) { self.results = results }

        func fetch() -> [Int] {
            fetches += 1
            return results.isEmpty ? [] : results.removeFirst()
        }
    }

    @Test("Fetch-once returns the first fetch without refreshing or sleeping")
    @MainActor
    func fetchOnceNeverRefreshes() async throws {
        let probe = Probe(results: [[], [7]])
        let versions = try await DownloadExistingVersionDiscovery.discover(
            mode: .fetchOnce,
            fetch: { probe.fetch() },
            refresh: { probe.refreshes += 1 },
            sleep: { _ in probe.sleeps += 1 })
        #expect(versions.isEmpty)
        #expect(probe.fetches == 1)
        #expect(probe.refreshes == 0)
        #expect(probe.sleeps == 0)
    }

    @Test("Refresh-and-poll refreshes once and polls twice when nothing is visible")
    @MainActor
    func refreshAndPollWhenEmpty() async throws {
        let probe = Probe(results: [[], [], [5]])
        let versions = try await DownloadExistingVersionDiscovery.discover(
            mode: .refreshAndPoll,
            fetch: { probe.fetch() },
            refresh: { probe.refreshes += 1 },
            sleep: { _ in probe.sleeps += 1 })
        #expect(versions == [5])
        #expect(probe.fetches == 3)
        #expect(probe.refreshes == 1)
        #expect(probe.sleeps == 1)
    }

    @Test("Refresh-and-poll skips the refresh when versions are already visible")
    @MainActor
    func refreshAndPollShortCircuits() async throws {
        let probe = Probe(results: [[3]])
        let versions = try await DownloadExistingVersionDiscovery.discover(
            mode: .refreshAndPoll,
            fetch: { probe.fetch() },
            refresh: { probe.refreshes += 1 },
            sleep: { _ in probe.sleeps += 1 })
        #expect(versions == [3])
        #expect(probe.fetches == 1)
        #expect(probe.refreshes == 0)
    }

    /// #688: the sheet searches in the background, so closing it or starting a download cancels
    /// the search. Nothing more may be asked of the server, whatever the request reports back.
    @Test("A search cancelled during the first look never refreshes the item")
    @MainActor
    func cancelledSearchDoesNotRefresh() async {
        let probe = Probe(results: [[], [5]])
        let search = Task { @MainActor in
            try await DownloadExistingVersionDiscovery.discover(
                mode: .refreshAndPoll,
                fetch: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return probe.fetch()
                },
                refresh: { probe.refreshes += 1 },
                sleep: { _ in probe.sleeps += 1 })
        }
        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(probe.fetches == 1)
        #expect(probe.refreshes == 0)
        #expect(probe.sleeps == 0)
    }

    @Test("A search cancelled during the wait does not look again")
    @MainActor
    func cancelledWaitDoesNotFetch() async {
        let probe = Probe(results: [[], [], [5]])
        let search = Task { @MainActor in
            try await DownloadExistingVersionDiscovery.discover(
                mode: .refreshAndPoll,
                fetch: { probe.fetch() },
                refresh: { probe.refreshes += 1 },
                sleep: { _ in
                    probe.sleeps += 1
                    // A wait that swallows its cancellation, as the sheet's did.
                    withUnsafeCurrentTask { $0?.cancel() }
                })
        }
        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(probe.fetches == 2)
        #expect(probe.sleeps == 1)
    }
}

// MARK: - DownloadExistingVersionOptionPolicyTests

@Suite("Download existing-version option policy")
struct DownloadExistingVersionOptionPolicyTests {
    @Test("Plex options skip source media, label alternates, and disable non-playable versions")
    func plexOptions() throws {
        let source = Media(id: 1, width: 3840, height: 2160, videoCodec: "hevc", container: "mkv",
                           part: [Part(id: 10, key: "/library/parts/source", size: 9_000, container: "mkv")])
        let playable = Media(id: 2, bitrate: 8000, width: 1920, height: 1080, videoCodec: "h264", container: "mp4",
                             part: [Part(id: 11, key: "/library/parts/optimized", size: 1_500_000, container: "mp4")])
        let blocked = Media(id: 3, bitrate: 4000, width: 1280, height: 720, videoCodec: "mpeg2video", container: "mp4",
                            part: [Part(id: 12, key: "/library/parts/blocked", size: 500_000, container: "mp4")])

        let options = DownloadExistingVersionOptionPolicy.plexOptions(media: [source, playable, blocked], sourceMediaIndex: 0)
        #expect(options.count == 2)
        #expect(options[0].label == "1080p · H264 · 8.0 Mbps")
        #expect(options[0].detail?.hasPrefix("MP4") == true)
        #expect(options[0].playableOffline)
        #expect(options[0].target == .plexMediaIndex(1))
        #expect(!options[1].playableOffline)
        #expect(options[1].target == .plexMediaIndex(2))
    }

    @Test("Emby options use MediaSource targets and preserve disabled-not-hidden gate")
    func embyOptions() throws {
        let playable = EmbyPlayback.EmbyExistingVersion(
            mediaSourceId: "converted-mp4", name: "Converted", container: "mp4", videoCodec: "h264",
            audioCodec: "aac", size: 1_288_179_275, width: 640, height: 368, bitrate: 2_146_124,
            supportsDirectPlay: true)
        let blocked = EmbyPlayback.EmbyExistingVersion(
            mediaSourceId: "converted-unknown", name: "Still blocked", container: "mp4", videoCodec: nil,
            audioCodec: "aac", size: nil, width: nil, height: nil, bitrate: nil,
            supportsDirectPlay: true)

        let options = DownloadExistingVersionOptionPolicy.embyOptions(
            versions: [playable, blocked], durationMilliseconds: 4_800_000)
        #expect(options.count == 2)
        #expect(options[0].bitrateKbps == 2_147)
        #expect(options[0].label == "640×368 · H264 · 2.1 Mbps avg")
        #expect(options[0].detail?.hasPrefix("MP4") == true)
        #expect(options[0].playableOffline)
        #expect(options[0].target == .embyMediaSource(id: "converted-mp4", sizeBytes: 1_288_179_275))
        #expect(options[1].label == "Still blocked")
        #expect(!options[1].playableOffline)
    }

    @Test("Emby matching derives whole-file average instead of raw MediaSource bitrate")
    func embyDerivedAverageBitrate() {
        #expect(DownloadExistingVersionOptionPolicy.averageWholeFileBitrateKbps(
            sizeBytes: 1_000_000_000, durationMilliseconds: 1_000_000) == 8_000)

        let version = EmbyPlayback.EmbyExistingVersion(
            mediaSourceId: "converted", name: "Converted", container: "mp4", videoCodec: "h264",
            audioCodec: "aac", size: 1_000_000_000, width: 1920, height: 1080,
            bitrate: 99_000_000, supportsDirectPlay: true)
        let option = DownloadExistingVersionOptionPolicy.embyOptions(
            versions: [version], durationMilliseconds: 1_000_000)[0]
        #expect(option.bitrateKbps == 8_000)
        #expect(option.label == "1080p · H264 · 8.0 Mbps avg")
        #expect(!option.label.contains("99.0"))
    }

    @Test(arguments: [
        (Optional<Int>.none, Optional(1_000)),
        (Optional(1_000_000), Optional<Int>.none),
        (Optional(1_000_000), Optional(0)),
        (Optional(0), Optional(1_000)),
    ])
    func embyUnavailableFactsDoNotUseRawBitrate(size: Int?, duration: Int?) {
        let version = EmbyPlayback.EmbyExistingVersion(
            mediaSourceId: "converted", name: "Converted", container: "mp4", videoCodec: "h264",
            audioCodec: "aac", size: size, width: 1280, height: 720,
            bitrate: 88_000_000, supportsDirectPlay: true)
        let option = DownloadExistingVersionOptionPolicy.embyOptions(
            versions: [version], durationMilliseconds: duration)[0]
        #expect(option.bitrateKbps == nil)
        #expect(option.label == "720p · H264")
        #expect(!option.label.contains("Mbps"))
    }
}

// MARK: - DownloadOptimizeSourcePolicyTests

@Suite("Download optimize source policy")
struct DownloadOptimizeSourcePolicyTests {
    @Test("Resume baseline prefers persisted source part, then selected media part, then legacy baseline")
    func resumeBaselinePrecedence() {
        let item = item(parts: [part(10, file: "/Movies/original.mkv"),
                                part(11, file: "/Movies/Plex Versions/old.mp4")])
        #expect(DownloadOptimizeSourcePolicy.resumeBaselinePartIDs(
            metadata: metadata(sourcePartID: 42, mediaIndex: 0, partIndex: 0, baseline: [10, 11]),
            item: item) == [42])
        #expect(DownloadOptimizeSourcePolicy.resumeBaselinePartIDs(
            metadata: metadata(mediaIndex: 0, partIndex: 0, baseline: [99]),
            item: item) == [10])
        #expect(DownloadOptimizeSourcePolicy.resumeBaselinePartIDs(
            metadata: metadata(baseline: [99, 100]),
            item: item) == [99, 100])
    }

    @Test("Resume baseline falls back to non-optimized current parts for very old rows")
    func resumeBaselineFallbackSkipsPlexVersions() {
        let item = item(parts: [part(10, file: "/Movies/original.mkv"),
                                part(11, file: "/Movies/Plex Versions/old.mp4"),
                                part(12, file: nil)])
        #expect(DownloadOptimizeSourcePolicy.resumeBaselinePartIDs(metadata: metadata(), item: item) == [10, 12])
    }

    @Test("Source part ids prefer the selected source and fall back across item snapshots")
    func sourcePartIDs() {
        let current = item(parts: [part(10, file: "/Movies/original.mkv")])
        let fallback = item(parts: [part(20, file: "/Movies/fallback.mkv"),
                                    part(21, file: "/Movies/fallback2.mkv")])
        #expect(DownloadOptimizeSourcePolicy.sourcePartIDs(item: current,
                                                           fallbackItem: fallback,
                                                           mediaIndex: 0,
                                                           partIndex: 0) == [10])
        #expect(DownloadOptimizeSourcePolicy.sourcePartIDs(item: itemNoMedia(),
                                                           fallbackItem: fallback,
                                                           mediaIndex: 0,
                                                           partIndex: 1) == [21])
        #expect(DownloadOptimizeSourcePolicy.sourcePartIDs(item: item(parts: []),
                                                           fallbackItem: fallback,
                                                           mediaIndex: 99,
                                                           partIndex: 0) == [])
    }

    @Test("Optimizer location matching respects path boundaries and prefers non-source roots")
    func optimizerLocationSelection() {
        let locations = [
            (id: 1, path: "/Media/Movies"),
            (id: 2, path: "/Media/Movies 4K/"),
            (id: 3, path: "/Media/Plex Versions"),
        ]
        let sourceFiles = [
            "/Media/Movies/Feature.mkv",
            "/Media/Movies 4K/Feature.mkv",
            "/Media/Movies2/NotInLocation.mkv",
        ]

        #expect(DownloadOptimizeSourcePolicy.filePath("/Media/Movies/Feature.mkv",
                                                      isUnder: "/Media/Movies"))
        #expect(DownloadOptimizeSourcePolicy.filePath("/Media/Movies",
                                                      isUnder: "/Media/Movies/"))
        #expect(!DownloadOptimizeSourcePolicy.filePath("/Media/Movies2/Feature.mkv",
                                                       isUnder: "/Media/Movies"))
        #expect(DownloadOptimizeSourcePolicy.sourceLocationIDs(sourceFiles: sourceFiles,
                                                              libraryLocations: locations) == [1, 2])
        #expect(DownloadOptimizeSourcePolicy.alternateOptimizerLocationID(sourceFiles: sourceFiles,
                                                                         libraryLocations: locations) == 3)
    }

    private func metadata(sourcePartID: Int? = nil,
                          mediaIndex: Int? = nil,
                          partIndex: Int? = nil,
                          baseline: [Int]? = nil) -> OfflineMetadata {
        OfflineMetadata(ratingKey: "rk",
                        title: "Title",
                        type: "movie",
                        mediaIndex: mediaIndex,
                        partIndex: partIndex,
                        sourcePartID: sourcePartID,
                        optimizeBaselinePartIDs: baseline)
    }

    private func item(parts: [Part]) -> MediaItem {
        MediaItem(ratingKey: "rk", title: "Title", type: "movie", media: [Media(id: 1, part: parts)])
    }

    private func itemNoMedia() -> MediaItem {
        MediaItem(ratingKey: "rk", title: "Title", type: "movie")
    }

    private func part(_ id: Int, file: String?) -> Part {
        Part(id: id, key: "/library/parts/\(id)/file", file: file)
    }
}

// MARK: - FinalTargetRebuildPolicyTests

private typealias RebuildTarget = FinalTargetRebuildPolicy.Target

private func viewerJump(_ offsetMs: Int) -> RebuildTarget { RebuildTarget(offsetMs: offsetMs, askedByViewer: true) }
private func unattendedJump(_ offsetMs: Int) -> RebuildTarget { RebuildTarget(offsetMs: offsetMs, askedByViewer: false) }

/// Five restarts, six seconds apart: the limit within one minute.
private func policyAtTheLimit(_ target: (Int) -> RebuildTarget) -> FinalTargetRebuildPolicy {
    var policy = FinalTargetRebuildPolicy()
    for i in 1...5 {
        #expect(policy.beginRebuild(target(i), now: TimeInterval(i * 6)) == .start(generation: i, offsetMs: i))
        policy.finishRebuild(generation: i)
    }
    return policy
}

@Test func finalTargetRebuildPolicyCoalescesRapidInputsToLatestTarget() {
    var policy = FinalTargetRebuildPolicy()

    policy.recordFinalTarget(viewerJump(100_000))
    policy.recordFinalTarget(viewerJump(250_000))
    policy.recordFinalTarget(viewerJump(900_000))

    #expect(policy.pendingTarget == viewerJump(900_000))
    #expect(policy.consumePendingTarget() == viewerJump(900_000))
    #expect(policy.consumePendingTarget() == nil)
    #expect(policy.pendingTarget == nil)
}

@Test func finalTargetRebuildPolicyRejectsConcurrentRebuilds() {
    var policy = FinalTargetRebuildPolicy()

    #expect(policy.beginRebuild(viewerJump(100_000), now: 0) == .start(generation: 1, offsetMs: 100_000))
    #expect(policy.beginRebuild(viewerJump(200_000), now: 1) == .alreadyRebuilding(generation: 1))

    policy.finishRebuild(generation: 1)
    #expect(policy.beginRebuild(viewerJump(200_000), now: 10) == .start(generation: 2, offsetMs: 200_000))
}

/// #694: the sixth jump within a minute ended playback.
@Test func finalTargetRebuildPolicyDelaysTheSixthJumpAndGoesToTheLatestTarget() {
    var policy = policyAtTheLimit(viewerJump)                       // The last one began at 30.

    #expect(policy.beginRebuild(viewerJump(600_000), now: 33) == .deferred(remaining: 7))
    #expect(policy.beginRebuild(viewerJump(700_000), now: 36) == .deferred(remaining: 4))
    #expect(policy.consumePendingTarget() == viewerJump(700_000))
    #expect(policy.beginRebuild(viewerJump(700_000), now: 40) == .start(generation: 6, offsetMs: 700_000))
    policy.finishRebuild(generation: 6)

    // A quiet minute brings the short wait back.
    #expect(policy.beginRebuild(viewerJump(100_000), now: 101) == .start(generation: 7, offsetMs: 100_000))
    policy.finishRebuild(generation: 7)
    #expect(policy.beginRebuild(viewerJump(200_000), now: 102) == .deferred(remaining: 1))
}

/// #27: 21 conversions in 60 seconds exhausted a server. Jump ten times a second for ten minutes, with
/// quality changes in between, and count what the server gets.
@Test func finalTargetRebuildPolicyBoundsRestartsUnderRapidJumping() {
    var policy = FinalTargetRebuildPolicy()
    var starts: [TimeInterval] = []
    for tick in 0..<6_000 {
        let now = TimeInterval(tick) / 10
        if tick % 70 == 0 { policy.reset(restoringUnattendedAllowance: true) }
        switch policy.beginRebuild(viewerJump(tick), now: now) {
        case .start(let generation, let offsetMs):
            #expect(offsetMs == tick)
            starts.append(now)
            policy.finishRebuild(generation: generation)
        case .deferred(let remaining):
            #expect(remaining <= FinalTargetRebuildPolicy.longestWaitSeconds)
        case .alreadyRebuilding, .escalate:
            Issue.record("A viewer's jump at \(now) was refused")
        }
    }
    let busiestMinute = starts.map { start in starts.count { $0 >= start && $0 < start + 60 } }.max()
    #expect(busiestMinute == 10)
    #expect(zip(starts, starts.dropFirst()).allSatisfy { $1 - $0 >= 2 })
    #expect(starts.count <= 65)                                     // Six a minute once the first five are used.
}

@Test func finalTargetRebuildPolicyStopsUnattendedRestartsAtTheLimit() {
    var policy = policyAtTheLimit(unattendedJump)

    #expect(policy.beginRebuild(unattendedJump(600_000), now: 41) == .escalate(recentCount: 5))
    #expect(policy.pendingTarget == nil)
    // The viewer can still jump, and that does not excuse the stream.
    #expect(policy.beginRebuild(viewerJump(600_000), now: 42) == .start(generation: 6, offsetMs: 600_000))
    policy.finishRebuild(generation: 6)
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 53) == .escalate(recentCount: 5))
}

@Test func finalTargetRebuildPolicyDoesNotCountViewerJumpsAsUnattended() {
    var policy = policyAtTheLimit(viewerJump)
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 35) == .deferred(remaining: 5))
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 40) == .start(generation: 6, offsetMs: 600_000))
}

/// #538: a stall or bitrate restart used to hand back the whole limit.
@Test func finalTargetRebuildPolicyResetKeepsTheRestartHistory() {
    var policy = policyAtTheLimit(unattendedJump)
    policy.recordFinalTarget(viewerJump(1))
    policy.reset()
    #expect(policy.pendingTarget == nil)
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 41) == .escalate(recentCount: 5))

    policy.reset(restoringUnattendedAllowance: true)                // Retry
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 35) == .deferred(remaining: 5))
    #expect(policy.beginRebuild(unattendedJump(600_000), now: 41) == .start(generation: 6, offsetMs: 600_000))
}

@Test func finalTargetRebuildPolicyIgnoresStaleFinishes() {
    var policy = FinalTargetRebuildPolicy()

    #expect(policy.beginRebuild(viewerJump(100_000), now: 0) == .start(generation: 1, offsetMs: 100_000))
    policy.cancelRebuild(generation: 1)
    policy.finishRebuild(generation: 1)

    #expect(policy.beginRebuild(viewerJump(200_000), now: 10) == .start(generation: 2, offsetMs: 200_000))
}

// MARK: - SeasonDownloadPlanningPolicyTests

@Suite("Season download planning")
struct SeasonDownloadPlanningPolicyTests {
    @Test func triStateSelectionNeverTreatsUnknownAsUnwatched() {
        let states: [SeasonEpisodeWatchedState] = [.unwatched, .watched, .unavailable, .unwatched]
        let unwatched = SeasonDownloadSelectionPolicy.select(states: states, scope: .unwatched)
        #expect(unwatched.selectedIndices == [0, 3])
        #expect(unwatched.unavailableCount == 1)
        #expect(SeasonDownloadSelectionPolicy.select(states: states, scope: .all).selectedIndices == [0, 1, 2, 3])
        #expect(SeasonEpisodeWatchedState(viewCount: nil) == .unavailable)
    }

    @Test func watchedStateIsBackendAwareForMissingViewCount() {
        // Plex omits viewCount for never-watched items, so nil means unwatched.
        #expect(SeasonEpisodeWatchedState(viewCount: nil, backend: .plex) == .unwatched)
        #expect(SeasonEpisodeWatchedState(viewCount: 0, backend: .plex) == .unwatched)
        #expect(SeasonEpisodeWatchedState(viewCount: 3, backend: .plex) == .watched)

        // Jellyfin/Emby expose a genuinely three-valued Played, so nil stays unavailable.
        for backend in [MediaBackendID.jellyfin, .emby] {
            #expect(SeasonEpisodeWatchedState(viewCount: nil, backend: backend) == .unavailable)
            #expect(SeasonEpisodeWatchedState(viewCount: 0, backend: backend) == .unwatched)
            #expect(SeasonEpisodeWatchedState(viewCount: 2, backend: backend) == .watched)
        }
    }

    @Test func plexAllNilSeasonSelectsEveryEpisodeAsUnwatched() {
        let states = [Int?](repeating: nil, count: 8).map {
            SeasonEpisodeWatchedState(viewCount: $0, backend: .plex)
        }
        let unwatched = SeasonDownloadSelectionPolicy.select(states: states, scope: .unwatched)
        #expect(unwatched.selectedIndices == Array(0..<8))
        #expect(unwatched.unwatchedCount == 8)
        #expect(unwatched.unavailableCount == 0)
        #expect(!unwatched.selectedIndices.isEmpty)
    }

    @Test func existingRowsAreIdempotentAndPausedRowsStayPaused() {
        #expect(SeasonDownloadDedupPolicy.action(status: nil) == .add)
        #expect(SeasonDownloadDedupPolicy.action(status: .complete) == .alreadyAvailable)
        #expect(SeasonDownloadDedupPolicy.action(status: .unverified) == .alreadyAvailable)
        #expect(SeasonDownloadDedupPolicy.action(status: .queued) == .alreadyPlanned)
        #expect(SeasonDownloadDedupPolicy.action(status: .paused) == .preservePaused)
        #expect(SeasonDownloadDedupPolicy.action(status: .failed) == .retryFailed)
        #expect(SeasonDownloadDedupPolicy.action(status: .failed, deletionPending: true) == .skipDeletionPending)
    }

    @Test func nearestVersionUsesOverallProportionalDistanceAndTieSize() {
        let requested = SeasonDownloadQualityPoint(width: 1920, height: 1080, bitrateKbps: 8_000)
        let candidates = [
            (SeasonDownloadQualityPoint(width: 1280, height: 720, bitrateKbps: 7_500), Optional(900), true),
            (SeasonDownloadQualityPoint(width: 1920, height: 1080, bitrateKbps: 12_000), Optional(800), true),
            (SeasonDownloadQualityPoint(width: 1920, height: 1080, bitrateKbps: 8_000), Optional(1_200), false),
        ]
        #expect(SeasonDownloadExistingVersionMatchPolicy.nearestIndex(requested: requested, candidates: candidates) == 1)

        let ties = [
            (SeasonDownloadQualityPoint(width: nil, height: 1080, bitrateKbps: nil), Optional(2_000), true),
            (SeasonDownloadQualityPoint(width: nil, height: 1080, bitrateKbps: nil), Optional(1_000), true),
        ]
        #expect(SeasonDownloadExistingVersionMatchPolicy.nearestIndex(requested: requested, candidates: ties) == 1)
    }

    @Test func unknownVersionFactsAreNotAutoSelected() {
        let requested = SeasonDownloadQualityPoint(width: nil, height: 720, bitrateKbps: nil)
        let candidates = [(SeasonDownloadQualityPoint(width: nil, height: nil, bitrateKbps: nil), Optional<Int>.none, true)]
        #expect(SeasonDownloadExistingVersionMatchPolicy.nearestIndex(requested: requested, candidates: candidates) == nil)
    }

    @Test func aggregateStorageKeepsUnknownCount() {
        let summary = SeasonDownloadStoragePolicy.summarize([1_000, nil, 2_000, 0])
        #expect(summary.knownBytes == 3_000)
        #expect(summary.unknownCount == 2)
    }

    /// B69: a transient probe failure is not an "unsupported" verdict. (Lane admission moved
    /// to `DownloadAdmissionPolicy` in P4; see `DownloadAdmissionPolicyTests`.)
    @Test func aFailedProbeIsPlannedNotFailedAsUnsupported() {
        let P = SeasonDownloadOriginalQualityPolicy.self
        #expect(P.resolve(hasOriginal: true, plexOriginalPreset: "orig", hasCompatibleRemux: true,
                          probeFailed: true) == .original)
        #expect(P.resolve(hasOriginal: false, plexOriginalPreset: "orig", hasCompatibleRemux: true,
                          probeFailed: false) == .optimize(targetName: "orig"))
        #expect(P.resolve(hasOriginal: false, plexOriginalPreset: nil, hasCompatibleRemux: true,
                          probeFailed: true) == .compatibleRemux)
        #expect(P.resolve(hasOriginal: false, plexOriginalPreset: nil, hasCompatibleRemux: false,
                          probeFailed: true) == .unresolved)
        #expect(P.resolve(hasOriginal: false, plexOriginalPreset: nil, hasCompatibleRemux: false,
                          probeFailed: false) == .unsupported)
    }
}
