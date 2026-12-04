import Testing
@testable import PMSKit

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
