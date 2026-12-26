import Foundation
import Testing
@testable import PMSKit

// MARK: - AlphabetBucketTests

@Suite("Alphabet bucket offsets")
struct AlphabetBucketTests {
    @Test func computesRunningOffsets() {
        let buckets = AlphabetBucket.buckets(
            from: [("A", 3), ("B", 2), ("C", 5)],
            total: 10
        )
        #expect(buckets.map(\.display) == ["A", "B", "C"])
        #expect(buckets.map(\.offset) == [0, 3, 5])
        #expect(buckets.map(\.count) == [3, 2, 5])
    }

    @Test func skipsEmptyAndBlankCharacters() {
        let buckets = AlphabetBucket.buckets(
            from: [("A", 2), ("B", 0), ("  ", 4), ("C", 1)],
            total: 7
        )
        // B has zero items and the blank entry are both dropped; offsets still run over
        // the kept characters only.
        #expect(buckets.map(\.display) == ["A", "C"])
        #expect(buckets.map(\.offset) == [0, 2])
    }

    @Test func trimsWhitespaceInDisplay() {
        let buckets = AlphabetBucket.buckets(from: [(" A ", 1)], total: 1)
        #expect(buckets.first?.display == "A")
    }

    @Test func clampsOffsetIntoRangeWhenCountsExceedTotal() {
        // Counts that sum past `total` (a server count/page disagreement) must never
        // produce an offset outside 0..<total — the offset is a scroll target.
        let buckets = AlphabetBucket.buckets(
            from: [("A", 100), ("B", 100), ("C", 100)],
            total: 5
        )
        #expect(buckets.allSatisfy { $0.offset >= 0 && $0.offset <= 4 })
        #expect(buckets.map(\.offset) == [0, 4, 4])
    }

    @Test func emptyInputProducesNoBuckets() {
        #expect(AlphabetBucket.buckets(from: [], total: 0).isEmpty)
    }

    @Test func zeroTotalClampsOffsetsToZero() {
        let buckets = AlphabetBucket.buckets(from: [("A", 1), ("B", 1)], total: 0)
        #expect(buckets.map(\.offset) == [0, 0])
    }

    @Test func titleRailStripsLeadingArticlesToMatchSortOrder() {
        // A sort-name-ordered movie list places "The Avengers" in the "A" run. The rail must
        // tokenize it as "A" (article stripped), not produce a stray out-of-order "T" bucket
        // at the front (GH #108). Input order mirrors the server's article-ignoring sort.
        // Titles in the server's article-ignoring sort order: Avatar, (The) Avengers,
        // Batman, (An) Education, (The) Matrix.
        let titles = ["Avatar", "The Avengers", "Batman", "An Education", "The Matrix"]
        let buckets = AlphabetBucket.buckets(fromTitles: titles)
        #expect(buckets.map(\.display) == ["A", "B", "E", "M"])
        #expect(buckets.first?.offset == 0)
        #expect(buckets.first(where: { $0.display == "A" })?.count == 2)  // Avatar, The Avengers
        #expect(buckets.first(where: { $0.display == "M" })?.offset == 4) // "The Matrix"
        #expect(!buckets.contains { $0.display == "T" })
    }

    @Test func titleRailBucketsNonAlphabeticUnderHash() {
        let buckets = AlphabetBucket.buckets(fromTitles: ["1917", "300", "Alien"])
        #expect(buckets.map(\.display) == ["#", "A"])
        #expect(buckets.first?.count == 2)
        #expect(buckets.first?.offset == 0)
    }

    @Test func bucketsFromTitlesIndexIntoTheDisplayedList() {
        // Offsets are list indices (not server offsets), so they line up with the grid's
        // .id(index) scroll targets.
        let titles = ["Alpha", "Apple", "Beta", "Zeta"]
        let buckets = AlphabetBucket.buckets(fromTitles: titles)
        #expect(buckets.map(\.display) == ["A", "B", "Z"])
        #expect(buckets.map(\.offset) == [0, 2, 3])
        #expect(buckets.map(\.count) == [2, 1, 1])
    }

    @Test func bucketsFromTitlesEmptyForEmptyList() {
        #expect(AlphabetBucket.buckets(fromTitles: []).isEmpty)
    }
}

// MARK: - BrowseUIGateTests

/// Pins the top-level browse/splash/login gate (#90 finding 2) so a backend switch from an
/// already-ready UI never bounces to the splash, while a genuinely signed-out user still
/// sees the restore splash / login.
@Suite("Browse UI gate")
struct BrowseUIGateTests {

    @Test("browse when the active lane is ready")
    func browseWhenReady() {
        #expect(BrowseUIGate.state(isBrowseReady: true, isRestoring: false,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: true) == .browse)
        // Ready wins even mid-switch.
        #expect(BrowseUIGate.state(isBrowseReady: true, isRestoring: true,
                                   isSwitchingBackend: true, hasEverBeenBrowseReady: false) == .browse)
    }

    @Test("a switch from an already-ready UI stays mounted (no bounce)")
    func switchFromReadyStaysMounted() {
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: true, hasEverBeenBrowseReady: true) == .browse)
    }

    @Test("a first-ever switch with no prior browse UI shows the splash")
    func firstEverSwitchShowsSplash() {
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: true, hasEverBeenBrowseReady: false) == .restoringSplash)
    }

    @Test("launch restore shows the splash")
    func restoringShowsSplash() {
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: true,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: false,
                                   canOpenOffline: true) == .restoringSplash)
    }

    @Test("a completed local download is reachable after a transient restore failure")
    func transientRestoreFailureShowsOffline() {
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: false,
                                   canOpenOffline: true) == .offline)
    }

    @Test("browse readiness wins over a stale Offline admission")
    func browseReadyRejectsOffline() {
        // #259: a successful sign-in/restore does not rewrite a stale transient outcome; the gate
        // must still mount browse once the lane is live.
        #expect(BrowseUIGate.state(isBrowseReady: true, isRestoring: false,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: false,
                                   canOpenOffline: true) == .browse)
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: true, hasEverBeenBrowseReady: true,
                                   canOpenOffline: true) == .browse)
    }

    @Test("a genuinely signed-out user sees login")
    func signedOutShowsLogin() {
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: false) == .login)
        // Even after a previous session ended (signed out): not ready, not switching → login.
        #expect(BrowseUIGate.state(isBrowseReady: false, isRestoring: false,
                                   isSwitchingBackend: false, hasEverBeenBrowseReady: true) == .login)
    }
}

// MARK: - EpisodeNeighborsTests

private func ep(_ rk: String, _ season: Int?, _ number: Int?) -> MediaItem {
    MediaItem(ratingKey: rk, title: rk, type: "episode", parentIndex: season, index: number)
}

struct EpisodeNeighborsTests {
    @Test func middleOfSeasonHasBothNeighbors() {
        let list = [ep("e3", 1, 3), ep("e1", 1, 1), ep("e2", 1, 2)]
        let neighbors = list.episodeNeighbors(of: ep("e2", 1, 2))
        #expect(neighbors.previous?.ratingKey == "e1")
        #expect(neighbors.next?.ratingKey == "e3")
    }

    @Test func crossesSeasonBoundaries() {
        let list = [ep("s1e1", 1, 1), ep("s1e2", 1, 2), ep("s2e1", 2, 1), ep("s2e2", 2, 2)]
        #expect(list.episodeNeighbors(of: ep("s1e2", 1, 2)).next?.ratingKey == "s2e1")
        #expect(list.episodeNeighbors(of: ep("s2e1", 2, 1)).previous?.ratingKey == "s1e2")
    }

    @Test func firstAndLastHaveOneNeighbor() {
        let list = [ep("a", 1, 1), ep("b", 1, 2)]
        #expect(list.episodeNeighbors(of: ep("a", 1, 1)).previous == nil)
        #expect(list.episodeNeighbors(of: ep("b", 1, 2)).next == nil)
    }

    @Test func regularEpisodesNeverStepIntoSpecials() {
        let list = [ep("sp1", 0, 1), ep("sp2", 0, 2), ep("s1e1", 1, 1), ep("s1e2", 1, 2)]
        #expect(list.episodeNeighbors(of: ep("s1e1", 1, 1)).previous == nil)
        let special = list.episodeNeighbors(of: ep("sp2", 0, 2))
        #expect(special.previous?.ratingKey == "sp1")
        #expect(special.next == nil)
    }

    @Test func skipsDuplicateRowsOfTheSameEpisode() {
        let list = [ep("e1", 1, 1), ep("e2a", 1, 2), ep("e2b", 1, 2), ep("e3", 1, 3)]
        let neighbors = list.episodeNeighbors(of: ep("e2b", 1, 2))
        #expect(neighbors.previous?.ratingKey == "e1")
        #expect(neighbors.next?.ratingKey == "e3")
    }

    @Test func fallsBackToSeasonEpisodeNumbersWhenTheIDDiffers() {
        let list = [ep("x1", 1, 1), ep("x2", 1, 2), ep("x3", 1, 3)]
        let neighbors = list.episodeNeighbors(of: ep("other-id", 1, 2))
        #expect(neighbors.previous?.ratingKey == "x1")
        #expect(neighbors.next?.ratingKey == "x3")
    }

    @Test func missingEpisodeHasNoNeighbors() {
        let list = [ep("x1", 1, 1), ep("x2", 1, 2)]
        let neighbors = list.episodeNeighbors(of: ep("nope", 3, 9))
        #expect(neighbors.previous == nil)
        #expect(neighbors.next == nil)
    }

    @Test func ignoresNonEpisodeRows() {
        let season = MediaItem(ratingKey: "season", title: "Season 1", type: "season", index: 1)
        let list = [season, ep("e1", 1, 1), ep("e2", 1, 2)]
        #expect(list.episodeNeighbors(of: ep("e1", 1, 1)).previous == nil)
    }

    /// #690: a server that answers with only the neighbors would have to match all of this.
    @Test func gapsAndMissingNumbersKeepListOrder() {
        // E3 and season 2 are absent. An episode without a number sorts first in its season, and
        // one without a season sorts before season 1 but is not a special.
        let list = [ep("s3e1", 3, 1), ep("s1e4", 1, 4), ep("s1e2", 1, 2), ep("s1", 1, nil),
                    ep("none", nil, nil), ep("special", 0, 1)]
        var walked = ["none"]
        while let next = list.episodeNeighbors(of: list.first { $0.ratingKey == walked.last }!).next {
            walked.append(next.ratingKey)
        }
        #expect(walked == ["none", "s1", "s1e2", "s1e4", "s3e1"])
        #expect(list.episodeNeighbors(of: ep("none", nil, nil)).previous == nil)
        #expect(list.episodeNeighbors(of: ep("special", 0, 1)).next == nil)
    }

    @Test func repeatedEpisodesWithoutNumbersAreSeparate() {
        let list = [ep("a", 1, nil), ep("b", 1, nil), ep("c", 1, 1)]
        let neighbors = list.episodeNeighbors(of: ep("b", 1, nil))
        #expect(neighbors.previous?.ratingKey == "a")
        #expect(neighbors.next?.ratingKey == "c")
    }

    @Test func duplicatesOfANeighborPickTheNearestRow() {
        let list = [ep("e1a", 1, 1), ep("e1b", 1, 1), ep("e2", 1, 2), ep("e3a", 1, 3), ep("e3b", 1, 3)]
        let neighbors = list.episodeNeighbors(of: ep("e2", 1, 2))
        #expect(neighbors.previous?.ratingKey == "e1b")
        #expect(neighbors.next?.ratingKey == "e3a")
    }
}

// MARK: - EpisodeOrderingTests

// MARK: - Backend-agnostic episode ordering (GH #106)
//
// Emby/Jellyfin fetch season children with `SortBy=SortName` (alphabetical by title),
// scrambling episodes into arbitrary order (e.g. S4E4, E1, E2, E10). `sortedByEpisodeOrder()`
// is the client-side numeric sort applied at the render seam so every backend shows
// episodes in broadcast order. These tests pin its behavior headlessly.

private func episode(_ rk: String, parentIndex: Int? = 1, index: Int?, title: String = "Ep") -> MediaItem {
    MediaItem(ratingKey: rk, title: title, type: "episode", parentIndex: parentIndex, index: index)
}

@Test func sortsAscendingEpisodesWithMultiDigitNotLexicographic() {
    // Shuffle E1..E11; the bug surfaces if E10/E11 sort before E2 (string order).
    let input = [
        episode("e3", index: 3), episode("e11", index: 11), episode("e1", index: 1),
        episode("e10", index: 10), episode("e2", index: 2), episode("e9", index: 9),
    ]
    let order = input.sortedByEpisodeOrder().map(\.index)
    #expect(order == [1, 2, 3, 9, 10, 11])
}

@Test func sortsReportedScrambledOrder() {
    // The exact shape from the issue: a single season rendered as S4E4, E1, E2, E10.
    let input = [
        episode("a", parentIndex: 4, index: 4),
        episode("b", parentIndex: 4, index: 1),
        episode("c", parentIndex: 4, index: 2),
        episode("d", parentIndex: 4, index: 10),
    ]
    let order = input.sortedByEpisodeOrder().map(\.index)
    #expect(order == [1, 2, 4, 10])
}

@Test func sortsSpecialsAndSeasonZeroFirst() {
    // Specials (season 0) sort before season 1; episode 0 before episode 1 within a season.
    let input = [
        episode("s1e2", parentIndex: 1, index: 2),
        episode("s0e1", parentIndex: 0, index: 1),
        episode("s1e1", parentIndex: 1, index: 1),
        episode("s1e0", parentIndex: 1, index: 0),
        episode("s0e0", parentIndex: 0, index: 0),
    ]
    let order = input.sortedByEpisodeOrder().map(\.ratingKey)
    #expect(order == ["s0e0", "s0e1", "s1e0", "s1e1", "s1e2"])
}

@Test func placesMissingIndexFirstButStably() {
    // A nil index defaults to 0, so unnumbered items sort to the front; among themselves
    // (and ties) they keep their original relative order (stable).
    let input = [
        episode("e2", index: 2),
        episode("nilA", index: nil, title: "Alpha"),
        episode("e1", index: 1),
        episode("nilB", index: nil, title: "Bravo"),
    ]
    let order = input.sortedByEpisodeOrder().map(\.ratingKey)
    #expect(order == ["nilA", "nilB", "e1", "e2"])
}

@Test func missingParentIndexDefaultsToSeasonZero() {
    // parentIndex nil -> 0, so it groups with specials ahead of numbered seasons.
    let input = [
        episode("s1e1", parentIndex: 1, index: 1),
        episode("noSeason", parentIndex: nil, index: 5),
    ]
    let order = input.sortedByEpisodeOrder().map(\.ratingKey)
    #expect(order == ["noSeason", "s1e1"])
}

@Test func emptyInputReturnsEmpty() {
    #expect([MediaItem]().sortedByEpisodeOrder().isEmpty)
}

// MARK: - HomeRailsLoadTests

/// #93: the Home builder must distinguish a rail that legitimately returned no items from
/// a rail whose request *errored*, so a partial (degraded) Home is not cached as
/// authoritative. These cover the pure decision logic that drives that.
struct HomeRailsLoadTests {
    private struct ProbeError: Error {}

    @Test func cleanLoadIsNotDegraded() async {
        var tracker = HomeRailsLoadTracker()
        let a = await tracker.attempt { [1, 2, 3] }
        let b = await tracker.attempt { [4] }
        #expect(a == [1, 2, 3])
        #expect(b == [4])
        #expect(tracker.isDegraded == false)
    }

    @Test func emptyButSuccessfulRailIsNotDegraded() async {
        var tracker = HomeRailsLoadTracker()
        let empty: [Int] = await tracker.attempt { [] } ?? []
        #expect(empty.isEmpty)
        #expect(tracker.isDegraded == false)
    }

    @Test func aThrownRailMarksDegradedAndYieldsNil() async {
        var tracker = HomeRailsLoadTracker()
        let result: [Int]? = await tracker.attempt { throw ProbeError() }
        #expect(result == nil)
        #expect(tracker.isDegraded == true)
    }

    @Test func degradedStaysDegradedAfterLaterSuccess() async {
        var tracker = HomeRailsLoadTracker()
        _ = await tracker.attempt { throw ProbeError() } as [Int]?
        let later = await tracker.attempt { [9] }
        #expect(later == [9])
        // One failure poisons the whole load — a later success does NOT clear it, so the
        // partial result is treated as not-authoritative.
        #expect(tracker.isDegraded == true)
    }

    @Test func recordSuccessResultPassesValueThrough() {
        var tracker = HomeRailsLoadTracker()
        let value = tracker.record(Result<[Int], Error>.success([7, 8]))
        #expect(value == [7, 8])
        #expect(tracker.isDegraded == false)
    }

    @Test func mixedSuccessAndFailureIsDegraded() async {
        var tracker = HomeRailsLoadTracker()
        let ok = tracker.record(Result<[Int], Error>.success([1]))           // continue watching
        let nextUp = tracker.record(Result<[Int], Error>.failure(ProbeError())) // next up errored
        let latest = await tracker.attempt { [2, 3] }                        // a library rail ok
        #expect(ok == [1])
        #expect(nextUp == nil)
        #expect(latest == [2, 3])
        #expect(tracker.isDegraded == true)
    }
}

// MARK: - IncrementalPagingStateTests

struct IncrementalPagingStateTests {
    @Test func initialRequestStartsAtZeroAndRejectsDuplicates() {
        var state = IncrementalPagingState(identity: "a", pageSize: 2)
        #expect(state.nextOffset == 0)
        #expect(state.beginRequest(offset: 0) != nil)
        #expect(state.beginRequest(offset: 0) == nil)
    }

    @Test func fullUnknownPageContinuesAndShortOrEmptyPageEnds() {
        var state = IncrementalPagingState(identity: "a", pageSize: 2)
        let first = state.beginRequest(offset: 0)!
        let acceptedFirst = state.acceptPage(["1", "2"], reportedTotal: nil, token: first)
        #expect(acceptedFirst)
        #expect(!state.isTerminal)
        #expect(state.nextOffset == 2)
        let second = state.beginRequest(offset: 2)!
        let acceptedSecond = state.acceptPage(["3"], reportedTotal: nil, token: second)
        #expect(acceptedSecond)
        #expect(state.isTerminal)
        #expect(state.loadedIDs == ["1", "2", "3"])
        #expect(state.beginRequest(offset: 3) == nil)

        state.refresh(identity: "a")
        let empty = state.beginRequest(offset: 0)!
        let acceptedEmpty = state.acceptPage([], reportedTotal: nil, token: empty)
        #expect(acceptedEmpty)
        #expect(state.isTerminal)
    }

    @Test func coveredReportedTotalEndsPaging() {
        var state = IncrementalPagingState(identity: "a", pageSize: 2)
        let token = state.beginRequest(offset: 0)!
        let accepted = state.acceptPage(["1", "2"], reportedTotal: 2, token: token)
        #expect(accepted)
        #expect(state.isTerminal)
    }

    @Test func laterFailureRetainsItemsAndCanRetry() {
        var state = IncrementalPagingState(identity: "a", pageSize: 2)
        let first = state.beginRequest(offset: 0)!
        _ = state.acceptPage(["1", "2"], reportedTotal: nil, token: first)
        let failed = state.beginRequest(offset: 2)!
        let acceptedFailure = state.acceptFailure(token: failed)
        #expect(acceptedFailure)
        #expect(state.loadedIDs == ["1", "2"])
        #expect(state.failedOffset == 2)
        let retry = state.beginRequest(offset: 2)
        #expect(retry != nil)
        #expect(state.failedOffset == nil)
    }

    @Test func refreshRejectsOldGenerationAndIdentityResults() {
        var state = IncrementalPagingState(identity: "a", pageSize: 2)
        let old = state.beginRequest(offset: 0)!
        state.refresh(identity: "b")
        #expect(state.generation == 1)
        let acceptedOld = state.acceptPage(["old"], reportedTotal: nil, token: old)
        #expect(!acceptedOld)
        #expect(state.loadedIDs.isEmpty)
    }

    @Test func duplicateIDsAreNotAppendedTwice() {
        var state = IncrementalPagingState(identity: "a", pageSize: 3)
        let token = state.beginRequest(offset: 0)!
        _ = state.acceptPage(["1", "1", "2"], reportedTotal: nil, token: token)
        #expect(state.loadedIDs == ["1", "2"])
        #expect(state.nextOffset == 3)
    }

    @Test func overlappingPagesDeduplicateUntilRefreshAndRetainServerOffsets() throws {
        var state = IncrementalPagingState(identity: "rail", pageSize: 3)
        for (offset, ids) in [(0, ["a", "b", "a"]), (3, ["b", "c", "d"]), (6, ["d", "a", "c"])] {
            let pending = state.beginRequest(offset: offset)
            let request = try #require(pending)
            let accepted = state.acceptPage(ids, reportedTotal: 9, token: request)
            #expect(accepted)
            #expect(state.nextOffset == offset + ids.count)
        }
        #expect(state.loadedIDs == ["a", "b", "c", "d"])
        #expect(state.isTerminal)
        #expect(state.beginRequest(offset: 9) == nil)
        state.refresh(identity: "rail")
        let freshRequest = state.beginRequest(offset: 0)
        let fresh = try #require(freshRequest)
        let accepted = state.acceptPage(["b", "a"], reportedTotal: 2, token: fresh)
        #expect(accepted)
        #expect(state.loadedIDs == ["b", "a"])
    }

    @Test func restoringAPreviousPageSizeDoesNotReadmitAnOldRequest() throws {
        var state = IncrementalPagingState(identity: "rail", pageSize: 1)
        let oldRequest = state.beginRequest(offset: 0)
        let old = try #require(oldRequest)
        state.refresh(identity: "rail", pageSize: 2)
        #expect(state.pageSize == 2)
        state.refresh(identity: "rail", pageSize: 1)
        let freshRequest = state.beginRequest(offset: 0)
        let fresh = try #require(freshRequest)
        let acceptedOld = state.acceptPage(["old"], reportedTotal: 1, token: old)
        #expect(!acceptedOld)
        let acceptedFresh = state.acceptPage(["fresh"], reportedTotal: 1, token: fresh)
        #expect(acceptedFresh)
        #expect(state.loadedIDs == ["fresh"])
    }
}

// MARK: - MusicFilterTests

// MARK: - Music detection (issue #15)
//
// Music libraries (Plex `artist` sections) and music items (artist/album/track) route to
// the dedicated music experience instead of the video browse/player paths. These tests pin
// the single source of truth for that detection: `Section.isMusic` / `MediaItem.isMusic`
// (plus `MediaItem.isMusicContainer` for artist → album → track navigation).

// MARK: - Section.isMusic

@Test func artistSectionIsMusic() {
    #expect(Section(key: "3", title: "Music", type: "artist").isMusic == true)
}

@Test func videoAndPhotoSectionsAreNotMusic() {
    #expect(Section(key: "1", title: "Movies", type: "movie").isMusic == false)
    #expect(Section(key: "2", title: "TV Shows", type: "show").isMusic == false)
    #expect(Section(key: "4", title: "Photos", type: "photo").isMusic == false)
}

// MARK: - MediaItem.isMusic

@Test func musicItemTypesAreMusic() {
    #expect(MediaItem(ratingKey: "1", title: "Radiohead", type: "artist").isMusic == true)
    #expect(MediaItem(ratingKey: "2", title: "OK Computer", type: "album").isMusic == true)
    #expect(MediaItem(ratingKey: "3", title: "Karma Police", type: "track").isMusic == true)
}

@Test func videoItemTypesAreNotMusic() {
    #expect(MediaItem(ratingKey: "10", title: "Arrival", type: "movie").isMusic == false)
    #expect(MediaItem(ratingKey: "11", title: "Breaking Bad", type: "show").isMusic == false)
    #expect(MediaItem(ratingKey: "12", title: "Season 1", type: "season").isMusic == false)
    #expect(MediaItem(ratingKey: "13", title: "Pilot", type: "episode").isMusic == false)
    #expect(MediaItem(ratingKey: "14", title: "Trailer", type: "clip").isMusic == false)
}

@Test func musicContainersAreArtistsAndAlbumsOnly() {
    // Music navigation drills artist → albums → tracks via dedicated music views;
    // a track is the playable leaf, and video types never route there.
    #expect(MediaItem(ratingKey: "1", title: "Radiohead", type: "artist").isMusicContainer == true)
    #expect(MediaItem(ratingKey: "2", title: "OK Computer", type: "album").isMusicContainer == true)
    #expect(MediaItem(ratingKey: "3", title: "Karma Police", type: "track").isMusicContainer == false)
    #expect(MediaItem(ratingKey: "10", title: "Arrival", type: "movie").isMusicContainer == false)
}

// MARK: - PagingPageWindowTests

@Suite("Paging page window")
struct PagingPageWindowTests {
    @Test func mapsIndicesToPagesAndStarts() {
        let window = PagingPageWindow(pageSize: 200)
        #expect(window.page(containing: 0) == 0)
        #expect(window.page(containing: 199) == 0)
        #expect(window.page(containing: 200) == 1)
        #expect(window.startOffset(forPage: 0) == 0)
        #expect(window.startOffset(forPage: 2) == 400)
    }

    @Test func rejectsNegativeIndicesAndPages() {
        let window = PagingPageWindow(pageSize: 200)
        #expect(window.page(containing: -1) == nil)
        #expect(window.startOffset(forPage: -1) == nil)
    }

    @Test func normalizesReportedTotalAgainstReturnedCount() {
        #expect(PagingPageWindow.normalizedTotal(reported: nil, returnedCount: 3) == 3)
        #expect(PagingPageWindow.normalizedTotal(reported: 10, returnedCount: 3) == 10)
        #expect(PagingPageWindow.normalizedTotal(reported: 1, returnedCount: 3) == 3)
    }

    @Test func createsSparseSlotsAndClampsInsertionToBounds() {
        let slots = PagingPageWindow.slots(total: 5, inserting: ["A", "B", "C"], at: 3)
        #expect(slots.map { $0 ?? "_" } == ["_", "_", "_", "A", "B"])
    }

    @Test func insertIgnoresNegativeStarts() {
        var slots = [String?](repeating: nil, count: 2)
        PagingPageWindow.insert(["A"], into: &slots, at: -1)
        #expect(slots.allSatisfy { $0 == nil })
    }
}

// MARK: - SearchTitleRankingTests

private func titled(_ title: String, key: String? = nil) -> MediaItem {
    MediaItem(ratingKey: key ?? title, title: title, type: "movie")
}

@Test func searchTitleNormalizationHandlesCaseDiacriticsWidthAndPunctuation() {
    #expect(SearchTitleRanking.normalized("  CAFÉ—Moon: Ａ  ") == "cafe moon a")
    let items = [titled("Café—Moon: Return"), titled("CAFE Moon"), titled("Moon Café")]
    #expect(SearchTitleRanking.ranked(items, query: " café moon ").map(\.title)
            == ["CAFE Moon", "Café—Moon: Return", "Moon Café"])
}

@Test func searchTitleRanksExactThenPrefixThenMultiwordThenTypoAndMetadata() {
    let items = ["Unrelated metadata hit", "Paper Moin", "The Moon of Paper", "Paper Moon Rising", "Paper Moon"].map { titled($0) }
    #expect(SearchTitleRanking.ranked(items, query: "paper moon").map(\.title)
            == ["Paper Moon", "Paper Moon Rising", "The Moon of Paper", "Paper Moin", "Unrelated metadata hit"])
    #expect(SearchTitleRanking.ranked([titled("Paper Mountain"), titled("Moon Paper")], query: "pap moo")
        .map(\.title) == ["Moon Paper", "Paper Mountain"])
}

@Test func searchTitleToleratesOneEditButDoesNotFuzzShortWords() {
    for query in ["horizno", "horizn", "horizonn", "horixon"] {
        #expect(SearchTitleRanking.ranked([titled("Other"), titled("Horizon")], query: query).first?.title == "Horizon")
    }
    // Short and two-edit misses retain server relevance, including non-title hits.
    for query in ["sun", "hxxizon"] {
        #expect(SearchTitleRanking.ranked([titled("Other"), titled("Son Horizon")], query: query).first?.title == "Other")
    }
}

@Test func searchTitleOrderingIsStableAndDoesNotDropServerHits() {
    let a = titled("Moon", key: "a"), b = titled("MOON", key: "b")
    #expect(SearchTitleRanking.ranked([b, a], query: "moon").map(\.ratingKey) == ["a", "b"])
    #expect(SearchTitleRanking.ranked([a, b], query: "moon").map(\.ratingKey) == ["a", "b"])
    #expect(SearchTitleRanking.ranked([b, a], query: "   ").map(\.ratingKey) == ["b", "a"])
}

@Test func rankedProjectionKeepsBackendLibraryAndTypeBoundaries() throws {
    for backend in [MediaBackendID.plex, .jellyfin, .emby] {
        let first = try #require(SearchResultGroup.mediaBrowserLibrary(backendID: backend,
            libraryID: "first", title: "First", items: [titled("Moon Return"), titled("Moon")]))
        let second = try #require(SearchResultGroup.mediaBrowserLibrary(backendID: backend,
            libraryID: "second", title: "Second", items: [titled("Moon", key: "other-library"),
                MediaItem(ratingKey: "song", title: "Moon", type: "track")]))
        let groups = SearchResults(groups: [first, second]).presentationGroups(query: "moon")
        #expect(groups.map(\.libraryID) == ["first", "second"])
        #expect(groups[0].sections[0].items.map(\.title) == ["Moon", "Moon Return"])
        #expect(groups[1].sections.map(\.kind) == [.standard, .songs])
        #expect(groups[1].sections[0].items[0].ratingKey == "other-library")
    }
}

@Test func multiwordPrefixesConsumeDistinctWordsMostSpecificFirst() {
    let items = [titled("Other"), titled("Stars Starship")]
    #expect(SearchTitleRanking.ranked(items, query: "star stars").first?.title == "Stars Starship")
    #expect(SearchTitleRanking.ranked(items, query: "starship starship").first?.title == "Other")
}

@Test func fuzzyWordsDoNotStealAnotherTokensOnlyMatch() {
    let items = [titled("Other"), titled("Cast Fast")]
    #expect(SearchTitleRanking.ranked(items, query: "east cant").first?.title == "Cast Fast")
}
