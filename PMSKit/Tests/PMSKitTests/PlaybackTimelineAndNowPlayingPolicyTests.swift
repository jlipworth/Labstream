import Testing
@testable import PMSKit

// MARK: - TimelineSendCoalescerTests

@Test func timelineSendCoalescerKeepsNewestQueuedHeartbeat() {
    var queue = TimelineSendCoalescer<String>()

    queue.enqueue("playing-10", kind: .timeline(.playing))
    queue.enqueue("paused-11", kind: .timeline(.paused))
    queue.enqueue("playing-12", kind: .timeline(.playing))

    #expect(queue.count == 1)
    let next = queue.popFirst()
    #expect(next?.event == "playing-12")
    #expect(next?.kind == .timeline(.playing))
    #expect(queue.isEmpty)
}

@Test func timelineSendCoalescerTreatsScrobbleAsOrderingBarrier() {
    var queue = TimelineSendCoalescer<String>()

    queue.enqueue("playing-before", kind: .timeline(.playing))
    queue.enqueue("scrobble", kind: .scrobble)
    queue.enqueue("paused-after", kind: .timeline(.paused))
    queue.enqueue("playing-after", kind: .timeline(.playing))

    #expect(queue.popFirst()?.event == "playing-before")
    #expect(queue.popFirst()?.event == "scrobble")
    let latestAfterBarrier = queue.popFirst()
    #expect(latestAfterBarrier?.event == "playing-after")
    #expect(latestAfterBarrier?.kind == .timeline(.playing))
    #expect(queue.isEmpty)
}

@Test func timelineSendCoalescerMakesStoppedFinalButStillAllowsScrobble() {
    var queue = TimelineSendCoalescer<String>()

    queue.enqueue("playing", kind: .timeline(.playing))
    queue.enqueue("paused", kind: .timeline(.paused))
    let acceptedStopped = queue.enqueue("stopped", kind: .timeline(.stopped))
    let acceptedLatePlaying = queue.enqueue("late-playing", kind: .timeline(.playing))
    let acceptedDuplicateStopped = queue.enqueue("duplicate-stopped", kind: .timeline(.stopped))
    let acceptedScrobble = queue.enqueue("scrobble-after-stop", kind: .scrobble)
    #expect(acceptedStopped)
    #expect(!acceptedLatePlaying)
    #expect(!acceptedDuplicateStopped)
    #expect(acceptedScrobble)

    let stopped = queue.popFirst()
    #expect(stopped?.event == "stopped")
    #expect(stopped?.kind == .timeline(.stopped))
    let scrobble = queue.popFirst()
    #expect(scrobble?.event == "scrobble-after-stop")
    #expect(scrobble?.kind == .scrobble)
    #expect(queue.isEmpty)
}

@Test func timelineSendCoalescerReportsAgainForANewAttempt() {
    var queue = TimelineSendCoalescer<String>()
    let reopenedBeforeStop = queue.beginAttempt()
    #expect(!reopenedBeforeStop)
    queue.enqueue("stopped-1", kind: .timeline(.stopped))

    let reopened = queue.beginAttempt()
    let acceptedPlaying = queue.enqueue("playing-2", kind: .timeline(.playing))
    let acceptedStopped = queue.enqueue("stopped-2", kind: .timeline(.stopped))
    let acceptedLatePlaying = queue.enqueue("late-playing-2", kind: .timeline(.playing))
    let acceptedDuplicateStopped = queue.enqueue("duplicate-stopped-2", kind: .timeline(.stopped))
    #expect(reopened)
    #expect(acceptedPlaying)
    #expect(acceptedStopped)
    #expect(!acceptedLatePlaying)
    #expect(!acceptedDuplicateStopped)

    // The second stop replaces its own attempt's heartbeat, never the first attempt's stop.
    #expect(queue.popFirst()?.event == "stopped-1")
    #expect(queue.popFirst()?.event == "stopped-2")
    #expect(queue.isEmpty)
}

@Test func timelineSendCoalescerRetriesAScrobbleBeforeTheNextAttemptsStop() {
    var queue = TimelineSendCoalescer<String>()
    queue.enqueue("stopped-1", kind: .timeline(.stopped))
    queue.enqueue("scrobble", kind: .scrobble)
    _ = queue.popFirst()
    _ = queue.popFirst()

    queue.beginAttempt()
    queue.enqueue("stopped-2", kind: .timeline(.stopped))
    queue.retryScrobbleFirst("scrobble-retry")
    #expect(queue.popFirst()?.event == "scrobble-retry")
    #expect(queue.popFirst()?.event == "stopped-2")
    #expect(queue.isEmpty)
}

// MARK: - TrickPlayPreviewGeometryTests

struct TrickPlayPreviewGeometryTests {
    @Test func pointerPositionMapsToClampedTimelineTarget() {
        #expect(TrickPlayPreviewGeometry.targetMs(pointerX: -10, trackWidth: 200, durationMs: 120_000) == 0)
        #expect(TrickPlayPreviewGeometry.targetMs(pointerX: 50, trackWidth: 200, durationMs: 120_000) == 30_000)
        #expect(TrickPlayPreviewGeometry.targetMs(pointerX: 250, trackWidth: 200, durationMs: 120_000) == 120_000)
    }

    @Test func invalidTimelineGeometryHasNoTarget() {
        #expect(TrickPlayPreviewGeometry.targetMs(pointerX: 20, trackWidth: 0, durationMs: 120_000) == nil)
        #expect(TrickPlayPreviewGeometry.targetMs(pointerX: 20, trackWidth: 100, durationMs: 0) == nil)
    }

    @Test func cardCenterClampsAtBothEdges() {
        #expect(TrickPlayPreviewGeometry.cardCenterX(pointerX: 0, trackWidth: 500, cardWidth: 210) == 105)
        #expect(TrickPlayPreviewGeometry.cardCenterX(pointerX: 250, trackWidth: 500, cardWidth: 210) == 250)
        #expect(TrickPlayPreviewGeometry.cardCenterX(pointerX: 500, trackWidth: 500, cardWidth: 210) == 395)
    }

    @Test func cardWiderThanTrackFallsBackToTrackCenter() {
        #expect(TrickPlayPreviewGeometry.cardCenterX(pointerX: 0, trackWidth: 100, cardWidth: 210) == 50)
        #expect(TrickPlayPreviewGeometry.cardCenterX(pointerX: 100, trackWidth: 100, cardWidth: 210) == 50)
    }
}

// MARK: - TrickPlayPreviewResolutionPolicyTests

struct TrickPlayPreviewResolutionPolicyTests {
    @Test("Seek label uses target rather than a sparse thumbnail capture time")
    func targetTimeWinsOverCaptureTime() {
        #expect(TrickPlayPreviewResolutionPolicy.displayedTimeMs(
            targetMs: 9 * 60_000,
            thumbnailCaptureTimeMs: 0,
            fallbackMs: 15_000
        ) == 9 * 60_000)
    }

    @Test("Current request with no decodable thumbnail clears stale imagery")
    func currentNilResultClearsImage() {
        #expect(TrickPlayPreviewResolutionPolicy.completion(
            requestGeneration: 4,
            currentGeneration: 4,
            requestTargetMs: 540_000,
            activeTargetMs: 540_000,
            decodedThumbnailTimeMs: nil
        ) == .clearImage)
    }

    @Test("Superseded generation cannot mutate the current preview")
    func staleGenerationIsIgnored() {
        #expect(TrickPlayPreviewResolutionPolicy.completion(
            requestGeneration: 3,
            currentGeneration: 4,
            requestTargetMs: 500_000,
            activeTargetMs: 540_000,
            decodedThumbnailTimeMs: 0
        ) == .ignoredStale)
    }

    @Test("Sparse Emby chapter boundary changes at the exact chapter start")
    func sparseChapterBoundary() {
        let sparseChapterTimes = [0, 600_000, 800_000]

        #expect(SparseTrickPlayFrameSelectionPolicy.frameIndex(
            nearMs: 599_999,
            sortedFrameTimesMs: sparseChapterTimes
        ) == 0)
        #expect(SparseTrickPlayFrameSelectionPolicy.frameIndex(
            nearMs: 600_000,
            sortedFrameTimesMs: sparseChapterTimes
        ) == 1)
        #expect(SparseTrickPlayFrameSelectionPolicy.frameIndex(
            nearMs: 800_000,
            sortedFrameTimesMs: sparseChapterTimes
        ) == 2)
    }
}

// MARK: - VideoNowPlayingCommandPolicyTests

@Suite("Video Now Playing command policy")
struct VideoNowPlayingCommandPolicyTests {
    @Test func rejectsMissingNonFiniteAndNegativePositions() {
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: nil,
                                                        durationMilliseconds: 10_000) == nil)
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: -.infinity,
                                                        durationMilliseconds: 10_000) == nil)
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: .infinity,
                                                        durationMilliseconds: 10_000) == nil)
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: -12,
                                                        durationMilliseconds: 10_000) == nil)
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: .nan,
                                                        durationMilliseconds: 10_000) == nil)
    }

    @Test func convertsSecondsToMillisecondsAndClampsToDuration() {
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 0,
                                                        durationMilliseconds: 60_000) == .seek(toMilliseconds: 0))
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 12.345,
                                                        durationMilliseconds: 60_000) == .seek(toMilliseconds: 12_345))
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 90,
                                                        durationMilliseconds: 60_000) == .seek(toMilliseconds: 60_000))
    }

    @Test func allowsOpenEndedDurations() {
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 90,
                                                        durationMilliseconds: nil) == .seek(toMilliseconds: 90_000))
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 90,
                                                        durationMilliseconds: 0) == .seek(toMilliseconds: 90_000))
    }

    @Test func hugeFinitePositionsDoNotTrapTheIntConversion() {
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: 1e16,
                                                        durationMilliseconds: 60_000) == .seek(toMilliseconds: 60_000))
        #expect(VideoNowPlayingCommandPolicy.seekIntent(positionTime: .greatestFiniteMagnitude,
                                                        durationMilliseconds: nil) == .seek(toMilliseconds: Int.max))
    }

    @Test func missingSkipUsesFallbackInTheRequestedDirection() {
        #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: nil,
                                                        fallbackSeconds: 30,
                                                        direction: .forward) == .skip(bySeconds: 30))
        #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: nil,
                                                        fallbackSeconds: 10,
                                                        direction: .backward) == .skip(bySeconds: -10))
    }

    @Test func validatesAndRoundsSuppliedSkipIntervals() {
        #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: 15.6,
                                                        fallbackSeconds: 30,
                                                        direction: .forward) == .skip(bySeconds: 16))
        #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: 0.25,
                                                        fallbackSeconds: 30,
                                                        direction: .backward) == .skip(bySeconds: -1))
    }

    @Test func rejectsMalformedSkipInsteadOfUsingFallback() {
        for malformed in [Double.nan, .infinity, -.infinity, -1, 0,
                          Double(Int.max / 1000) + 1] {
            #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: malformed,
                                                            fallbackSeconds: 30,
                                                            direction: .forward) == nil)
        }
        #expect(VideoNowPlayingCommandPolicy.skipIntent(interval: nil,
                                                        fallbackSeconds: .nan,
                                                        direction: .forward) == nil)
    }
}

// MARK: - VideoNowPlayingCommandProfileTests

@Suite("Video Now Playing command profile")
struct VideoNowPlayingCommandProfileTests {
    @Test func processWidePreservesAdvertisedIntervalsAndSelectedFallback() {
        let mobile = VideoNowPlayingCommandProfile.processWide(fallbackSeconds: 10)
        let mac = VideoNowPlayingCommandProfile.processWide(fallbackSeconds: 30)

        #expect(mobile.backwardFallbackSeconds == 10)
        #expect(mobile.forwardFallbackSeconds == 10)
        #expect(mac.backwardFallbackSeconds == 30)
        #expect(mac.forwardFallbackSeconds == 30)
        #expect(mobile.advertisedBackwardIntervals == [10, 30])
        #expect(mobile.advertisedForwardIntervals == [10, 30])
        #expect(mac.advertisedBackwardIntervals == [10, 30])
        #expect(mac.advertisedForwardIntervals == [10, 30])
    }

    @Test func playbackScopedPreservesDirectionSpecificIntervals() {
        let profile = VideoNowPlayingCommandProfile.playbackScoped

        #expect(profile.backwardFallbackSeconds == 10)
        #expect(profile.forwardFallbackSeconds == 30)
        #expect(profile.advertisedBackwardIntervals == [10])
        #expect(profile.advertisedForwardIntervals == [30])
    }
}

// MARK: - VideoNowPlayingSnapshotTests

@Suite("Video Now Playing snapshot")
struct VideoNowPlayingSnapshotTests {
    @Test func movieUsesCanonicalDynamicValuesAndYearContext() {
        let item = MediaItem(ratingKey: "movie", title: "Film", type: "movie",
                             duration: 120_000, year: 2024)

        let snapshot = VideoNowPlayingSnapshot(
            mediaItem: item,
            durationMilliseconds: 125_000,
            elapsedMilliseconds: 12_345,
            playbackRate: 1,
            defaultPlaybackRate: 1.25)

        #expect(snapshot.title == "Film")
        #expect(snapshot.context == "2024")
        #expect(snapshot.releaseYear == 2024)
        #expect(snapshot.durationMilliseconds == 125_000)
        #expect(snapshot.elapsedMilliseconds == 12_345)
        #expect(snapshot.playbackRate == 1)
        #expect(snapshot.defaultPlaybackRate == 1.25)
    }

    @Test func episodeContextUsesShowAndCode() {
        let item = MediaItem(ratingKey: "episode", title: "Pilot", type: "episode",
                             grandparentTitle: "Example Show", parentTitle: "Season One",
                             parentIndex: 1, index: 3)

        let snapshot = makeSnapshot(item)

        #expect(snapshot.context == "Example Show · S1E3")
        #expect(snapshot.releaseYear == nil)
    }

    @Test func episodeContextFallsBackToSeasonAndDropsEmptyComponents() {
        let item = MediaItem(ratingKey: "episode", title: "Pilot", type: "episode",
                             grandparentTitle: "", parentTitle: "Season One")

        #expect(makeSnapshot(item).context == "Season One")
    }

    @Test func invalidDurationFallsBackToItemAndElapsedClampsAtZero() {
        let item = MediaItem(ratingKey: "movie", title: "Film", type: "movie",
                             duration: 90_000)

        let zeroDuration = VideoNowPlayingSnapshot(
            mediaItem: item,
            durationMilliseconds: 0,
            elapsedMilliseconds: -500,
            playbackRate: 0,
            defaultPlaybackRate: 1)
        let noDuration = makeSnapshot(MediaItem(ratingKey: "bare", title: "Bare", type: "movie"))

        #expect(zeroDuration.durationMilliseconds == 90_000)
        #expect(zeroDuration.elapsedMilliseconds == 0)
        #expect(noDuration.durationMilliseconds == nil)
        #expect(noDuration.context == nil)
    }

    private func makeSnapshot(_ item: MediaItem) -> VideoNowPlayingSnapshot {
        VideoNowPlayingSnapshot(mediaItem: item,
                                durationMilliseconds: nil,
                                elapsedMilliseconds: 0,
                                playbackRate: 0,
                                defaultPlaybackRate: 1)
    }
}

// MARK: - WatchedThresholdTests

private let duration = 2_400_000 // 40 min

@Test func watchedThresholdRequiresNinetyPercentWithoutMarker() {
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 2_159_999, durationMs: duration, creditsStartMs: nil))
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: 2_160_000, durationMs: duration, creditsStartMs: nil))
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: duration, durationMs: duration, creditsStartMs: nil))
}

@Test func watchedThresholdHonorsLateCreditsMarker() {
    let credits = 2_100_000 // 87.5%
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 2_099_999, durationMs: duration, creditsStartMs: credits))
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: 2_100_000, durationMs: duration, creditsStartMs: credits))
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: 2_130_000, durationMs: duration, creditsStartMs: credits))
}

@Test func watchedThresholdIgnoresEarlyOrInvalidCreditsMarker() {
    // Opening credits at 5% must not mark the item watched.
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 600_000, durationMs: duration, creditsStartMs: 120_000))
    // Just under 50% is not trusted.
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 1_300_000, durationMs: duration, creditsStartMs: 1_199_999))
    // Exactly 50% is trusted.
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: 1_300_000, durationMs: duration, creditsStartMs: 1_200_000))
    // A marker at/after the duration is ignored, but 90% still applies.
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 2_000_000, durationMs: duration, creditsStartMs: duration))
    #expect(WatchedThreshold.shouldMarkWatched(positionMs: 2_200_000, durationMs: duration, creditsStartMs: duration + 1))
}

@Test func watchedThresholdRejectsUnknownDurationOrZeroPosition() {
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 2_200_000, durationMs: 0, creditsStartMs: 2_000_000))
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: 0, durationMs: duration, creditsStartMs: 0))
    #expect(!WatchedThreshold.shouldMarkWatched(positionMs: -1, durationMs: duration, creditsStartMs: nil))
}

@Test func endCreditsStartPicksEarliestPlausibleMarker() {
    #expect(WatchedThreshold.endCreditsStartMs(candidatesMs: [], durationMs: duration) == nil)
    #expect(WatchedThreshold.endCreditsStartMs(candidatesMs: [60_000], durationMs: duration) == nil)
    #expect(WatchedThreshold.endCreditsStartMs(candidatesMs: [60_000, 2_250_000, 2_100_000],
                                               durationMs: duration) == 2_100_000)
    #expect(WatchedThreshold.endCreditsStartMs(candidatesMs: [2_100_000], durationMs: 0) == nil)
}

@Test func watchedScrobbleLatchSucceedsOnce() {
    var latch = WatchedScrobbleLatch()
    let r1 = latch.begin()
    #expect(r1)
    let r2 = latch.begin()
    #expect(!r2, "in-flight send blocks a duplicate")
    latch.succeeded()
    #expect(latch.didSucceed)
    let r3 = latch.begin()
    #expect(!r3, "never re-scrobble after success")
    #expect(!latch.isExhausted)
}

@Test func watchedScrobbleLatchRetriesOnceThenGivesUp() {
    var latch = WatchedScrobbleLatch()
    let r4 = latch.begin()
    #expect(r4)
    let r5 = latch.failed()
    #expect(r5, "first failure allows one retry")
    let r6 = latch.begin()
    #expect(r6)
    let r7 = latch.failed()
    #expect(!r7, "second failure exhausts the latch")
    #expect(latch.isExhausted)
    let r8 = latch.begin()
    #expect(!r8, "later triggers cannot loop")
    #expect(latch.attempts == 2)
}

@Test func watchedScrobbleLatchRetrySucceeds() {
    var latch = WatchedScrobbleLatch()
    let r9 = latch.begin()
    #expect(r9)
    let r10 = latch.failed()
    #expect(r10)
    let r11 = latch.begin()
    #expect(r11)
    latch.succeeded()
    #expect(latch.didSucceed)
    #expect(!latch.isExhausted)
}
