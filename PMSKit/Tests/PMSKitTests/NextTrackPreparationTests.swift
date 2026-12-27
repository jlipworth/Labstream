import Testing
@testable import PMSKit

private typealias Prep = NextTrackPreparation<String>

/// A song near its end with `next` already prepared.
private func prepared(_ next: String = "B") -> Prep {
    var p = Prep()
    p.didPrepare(next)
    return p
}

// MARK: - Which song follows

@Test func traversalFollowsPlayOrderAndWrapsOnlyWhenAsked() {
    let order = [2, 0, 1]
    #expect(QueueMutation.nextIndex(after: 0, in: order, wraps: false) == 0)
    #expect(QueueMutation.nextIndex(after: 1, in: order, wraps: false) == 1)
    #expect(QueueMutation.nextIndex(after: 2, in: order, wraps: false) == nil)
    #expect(QueueMutation.nextIndex(after: 2, in: order, wraps: true) == 2)
    #expect(QueueMutation.nextIndex(after: 0, in: [0], wraps: true) == 0)
    #expect(QueueMutation.nextIndex(after: 0, in: [], wraps: true) == nil)
}

// MARK: - When to prepare

@Test func preparesOnlyInsideTheWindowBeforeTheEnd() {
    let p = Prep()
    #expect(p.trackToPrepare(remaining: 10.1, activity: .playing, currentIsLoaded: true) { "B" } == nil)
    #expect(p.trackToPrepare(remaining: 10, activity: .playing, currentIsLoaded: true) { "B" } == "B")
    #expect(p.trackToPrepare(remaining: 0, activity: .playing, currentIsLoaded: true) { "B" } == "B")
}

@Test func doesNotAskForTheNextSongOutsideTheWindow() {
    let p = Prep()
    var asked = 0
    _ = p.trackToPrepare(remaining: 60, activity: .playing, currentIsLoaded: true) { asked += 1; return "B" }
    #expect(asked == 0)
}

@Test func unknownLengthOrNoNextSongPreparesNothing() {
    let p = Prep()
    #expect(p.trackToPrepare(remaining: nil, activity: .playing, currentIsLoaded: true) { "B" } == nil)
    #expect(p.trackToPrepare(remaining: .nan, activity: .playing, currentIsLoaded: true) { "B" } == nil)
    #expect(p.trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { nil } == nil)
}

@Test(arguments: [Prep.Activity.stalled, .paused])
func aSongThatIsNotAdvancingDoesNotStartTheNextOne(activity: NextTrackPreparation<String>.Activity) {
    #expect(Prep().trackToPrepare(remaining: 5, activity: activity, currentIsLoaded: true) { "B" } == nil)
}

@Test func anAlreadyPreparedSongIsNotPreparedTwice() {
    #expect(prepared().trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { "B" } == nil)
}

/// Jellyfin stops the current song's conversion when the next one starts, and a slow
/// connection has nothing to spare.
@Test func waitsUntilTheCurrentSongIsFullyDownloaded() {
    #expect(Prep().trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: false) { "B" } == nil)
}

@Test func loadedMeansTheBufferReachesTheEnd() {
    #expect(Prep.isLoaded(bufferedEnd: 200, duration: 200))
    #expect(Prep.isLoaded(bufferedEnd: 199.5, duration: 200))
    #expect(!Prep.isLoaded(bufferedEnd: 198, duration: 200))
    #expect(!Prep.isLoaded(bufferedEnd: nil, duration: 200))
}

// MARK: - When to throw away

@Test func keepsThePreparedSongThroughAStallAtTheEnd() {
    #expect(!prepared().shouldDiscard(remaining: 5, activity: .playing) { "B" })
    #expect(!prepared().shouldDiscard(remaining: 5, activity: .stalled) { "B" })
}

@Test func discardsWhenTheQueueNamesAnotherSongOrNone() {
    #expect(prepared().shouldDiscard(remaining: 5, activity: .playing) { "C" })
    #expect(prepared().shouldDiscard(remaining: 5, activity: .playing) { nil })
}

@Test func pausingReleasesTheServer() {
    #expect(prepared().shouldDiscard(remaining: 5, activity: .paused) { "B" })
}

@Test func seekingBackReleasesTheServerButASmallStepDoesNot() {
    #expect(!prepared().shouldDiscard(remaining: 15, activity: .playing) { "B" })
    #expect(prepared().shouldDiscard(remaining: 15.1, activity: .playing) { "B" })
    #expect(prepared().shouldDiscard(remaining: nil, activity: .playing) { "B" })
}

@Test func nothingPreparedMeansNothingToDiscard() {
    #expect(!Prep().shouldDiscard(remaining: 5, activity: .paused) { nil })
}

// MARK: - Failure and reset

@Test func aFailedSongIsNotRetriedUntilTheCurrentSongChanges() {
    var p = prepared()
    p.didFail()
    #expect(p.prepared == nil)
    #expect(p.trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { "B" } == nil)
    // A different next song is still worth preparing.
    #expect(p.trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { "C" } == "C")
    p.reset()
    #expect(p.trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { "B" } == "B")
}

@Test func discardingAllowsTheSameSongToBePreparedAgain() {
    var p = prepared()
    p.didDiscard()
    #expect(p.trackToPrepare(remaining: 5, activity: .playing, currentIsLoaded: true) { "B" } == "B")
}

// MARK: - Artwork

@Test func artworkStaysWhenTheImageOrAlbumIsTheSame() {
    typealias Policy = NowPlayingArtworkPolicy
    #expect(Policy.change(hasArtwork: true, sameImage: true, sameAlbum: true) == .keep)
    // A compilation can share one cover across albums.
    #expect(Policy.change(hasArtwork: true, sameImage: true, sameAlbum: false) == .keep)
    #expect(Policy.change(hasArtwork: true, sameImage: false, sameAlbum: true) == .keepUntilReplaced)
    #expect(Policy.change(hasArtwork: true, sameImage: false, sameAlbum: false) == .clearAndFetch)
    #expect(Policy.change(hasArtwork: false, sameImage: true, sameAlbum: true) == .clearAndFetch)
}
