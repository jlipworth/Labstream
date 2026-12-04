import Foundation
import Testing
@testable import PMSKit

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
}
