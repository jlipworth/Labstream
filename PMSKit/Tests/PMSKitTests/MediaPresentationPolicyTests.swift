import Foundation
import Testing
@testable import PMSKit

// MARK: - AVFormatLabelsTests

// GH #195 — friendly AV format names for the Stats panel: marketing audio names
// (Dolby Digital Plus, DTS-HD MA, TrueHD/Atmos…) with channel layout, and video
// codec + HDR/DV info on one line.

@Suite("AVFormatLabels audio")
struct AVFormatLabelsAudioTests {

    @Test func dolbyFamilyNames() {
        #expect(AVFormatLabels.audioDisplayName(codec: "ac3", channels: 6) == "Dolby Digital (AC-3) 5.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "eac3", channels: 6) == "Dolby Digital Plus (E-AC-3) 5.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "truehd", channels: 8) == "Dolby TrueHD 7.1")
    }

    @Test func atmosDetectedFromProfile() {
        #expect(AVFormatLabels.audioDisplayName(codec: "truehd", channels: 8,
                                                profile: "Dolby TrueHD + Dolby Atmos")
                == "Dolby TrueHD Atmos 7.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "eac3", channels: 6,
                                                profile: "Dolby Digital Plus + Dolby Atmos")
                == "Dolby Digital Plus (E-AC-3) Atmos 5.1")
    }

    @Test func dtsFamilyNames() {
        #expect(AVFormatLabels.audioDisplayName(codec: "dca", channels: 6) == "DTS 5.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "dts", channels: 6) == "DTS 5.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "dca", channels: 8, profile: "ma") == "DTS-HD MA 7.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "dts", channels: 8, profile: "DTS-HD MA") == "DTS-HD MA 7.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "dts", channels: 8, profile: "DTS:X") == "DTS:X 7.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "dca", channels: 6, profile: "hra") == "DTS-HD HRA 5.1")
    }

    @Test func commonCodecs() {
        #expect(AVFormatLabels.audioDisplayName(codec: "aac", channels: 2) == "AAC 2.0")
        #expect(AVFormatLabels.audioDisplayName(codec: "flac", channels: 2) == "FLAC 2.0")
        #expect(AVFormatLabels.audioDisplayName(codec: "opus", channels: 6) == "Opus 5.1")
        #expect(AVFormatLabels.audioDisplayName(codec: "mp3", channels: 2) == "MP3 2.0")
        #expect(AVFormatLabels.audioDisplayName(codec: "pcm_s16le", channels: 1) == "PCM Mono")
    }

    @Test func unknownCodecFallsThroughUppercased() {
        #expect(AVFormatLabels.audioDisplayName(codec: "wma2", channels: 2) == "WMA2 2.0")
        #expect(AVFormatLabels.audioDisplayName(codec: "cook", channels: nil) == "COOK")
        #expect(AVFormatLabels.audioDisplayName(codec: nil, channels: 6) == nil)
    }

    @Test func channelLayouts() {
        #expect(AVFormatLabels.channelLayoutName(1) == "Mono")
        #expect(AVFormatLabels.channelLayoutName(2) == "2.0")
        #expect(AVFormatLabels.channelLayoutName(3) == "2.1")
        #expect(AVFormatLabels.channelLayoutName(4) == "4.0")   // quad, not "3.1"
        #expect(AVFormatLabels.channelLayoutName(5) == "5.0")   // not "4.1"
        #expect(AVFormatLabels.channelLayoutName(6) == "5.1")
        #expect(AVFormatLabels.channelLayoutName(8) == "7.1")
        #expect(AVFormatLabels.channelLayoutName(7) == "6.1")
        #expect(AVFormatLabels.channelLayoutName(nil) == nil)
    }
}

@Suite("AVFormatLabels video")
struct AVFormatLabelsVideoTests {

    private var dvHDR: VideoHDRMetadata? {
        VideoHDRMetadata.classify(
            colorTransfer: "smpte2084", colorPrimaries: "bt2020", colorSpace: nil, colorRange: nil,
            bitDepth: 10,
            dolbyVision: VideoDolbyVisionInfo(profile: 8, level: 6, blCompatibilityID: 1,
                                              rpuPresent: true, elPresent: false, blPresent: true),
            hdr10PlusPresent: nil, rangeDescribesHDR: nil)
    }

    @Test func videoNameCombinesCodecAndHDR() {
        #expect(AVFormatLabels.videoDisplayName(codec: "hevc", hdr: dvHDR)
                == "HEVC · Dolby Vision P8 (HDR10 fallback)")
        #expect(AVFormatLabels.videoDisplayName(codec: "h264", hdr: nil) == "H.264")
        #expect(AVFormatLabels.videoDisplayName(codec: "av1", hdr: nil) == "AV1")
        #expect(AVFormatLabels.videoDisplayName(codec: nil, hdr: nil) == nil)
    }

    @Test func hdrOnlyWhenCodecMissing() {
        #expect(AVFormatLabels.videoDisplayName(codec: nil, hdr: dvHDR)
                == "Dolby Vision P8 (HDR10 fallback)")
    }
}

// MARK: - HomeShelfCaptionPolicyTests

struct HomeShelfCaptionPolicyTests {
    private func movie(_ id: String, year: Int? = 2024, duration: Int? = 6_000_000,
                       offset: Int? = nil) -> MediaItem {
        MediaItem(ratingKey: id, title: "Movie \(id)", type: "movie",
                  duration: duration, viewOffset: offset, year: year)
    }

    private func episode(_ id: String, season: Int = 1, number: Int = 3) -> MediaItem {
        MediaItem(ratingKey: id, title: "Pilot", type: "episode", duration: 2_700_000, year: 2024,
                  grandparentTitle: "Show", parentIndex: season, index: number)
    }

    @Test func resumeShelvesShowTimeLeftOnEveryCard() {
        let items = [movie("a", offset: 4_620_000), movie("b"), episode("c")]
        let kind = HomeShelfCaptionPolicy.kind(for: items, shelfIdentifier: "home.continue")
        #expect(kind == .timeLeft)
        #expect(HomeShelfCaptionPolicy.caption(for: items[0], kind: kind) == "23m left")
        // An unstarted sibling still reads as time left, never as a bare runtime.
        #expect(HomeShelfCaptionPolicy.caption(for: items[1], kind: kind) == "100m left")
        #expect(HomeShelfCaptionPolicy.caption(for: items[2], kind: kind) == "45m left")
    }

    @Test func episodeOnlyShelvesUseTheEpisodeCode() {
        let items = [episode("a"), episode("b", season: 2, number: 1)]
        let kind = HomeShelfCaptionPolicy.kind(for: items, shelfIdentifier: "home.recentlyadded")
        #expect(kind == .episode)
        #expect(HomeShelfCaptionPolicy.caption(for: items[1], kind: kind) == "S2E1 · Pilot")
    }

    @Test func yearOnlyWhenEverySiblingHasOne() {
        #expect(HomeShelfCaptionPolicy.kind(for: [movie("a"), movie("b")], shelfIdentifier: nil) == .year)
        #expect(HomeShelfCaptionPolicy.kind(for: [movie("a"), movie("b", year: nil)], shelfIdentifier: nil) == .none)
        #expect(HomeShelfCaptionPolicy.kind(for: [], shelfIdentifier: "home.continue") == .none)
    }

    @Test(arguments: ["home.continue", "home.ondeck", "jellyfin-continue-watching", "emby-next-up",
                      "fixture-resume"])
    func resumeIdentifiers(identifier: String) {
        #expect(HomeShelfCaptionPolicy.isResumeShelf(identifier: identifier))
    }

    /// A resume shelf where one card has no duration falls back to a shared field instead of
    /// leaving that card's line empty among "Nm left" siblings.
    @Test func aResumeShelfWithAMissingDurationFallsBack() {
        let items = [movie("a", offset: 600_000), movie("b", duration: nil)]
        let kind = HomeShelfCaptionPolicy.kind(for: items, shelfIdentifier: "home.continue")
        #expect(kind == .year)
        #expect(items.allSatisfy { HomeShelfCaptionPolicy.caption(for: $0, kind: kind) != nil })
    }

    @Test func timeLeftIsAlwaysTwoWords() {
        for ms in [0, 1_380_000, 4_980_000, 9_000_000] {
            #expect(HomeShelfCaptionPolicy.timeLeft(milliseconds: ms).split(separator: " ").count == 2)
        }
    }

    @Test func aStartedItemInRecentlyAddedKeepsTheShelfField() {
        let items = [movie("a", offset: 600_000), movie("b")]
        #expect(HomeShelfCaptionPolicy.kind(for: items, shelfIdentifier: "home.movies.recent") == .year)
    }

    @Test(arguments: [
        (0, "1m left"),
        (29_000, "1m left"),
        (1_380_000, "23m left"),
        (3_600_000, "60m left"),
        (4_980_000, "83m left"),
    ])
    func timeLeftFormat(milliseconds: Int, expected: String) {
        #expect(HomeShelfCaptionPolicy.timeLeft(milliseconds: milliseconds) == expected)
    }
}

// MARK: - HomeShelfPresentationPolicyTests

@Suite("Uniform Home shelf presentation")
struct HomeShelfPresentationPolicyTests {
    @Test("Movie/show shelf shape ignores mixed source aspects and their order")
    func mixedPosters() {
        for kind in ["movie", "show"] {
            let items = [16.0 / 9.0, 2.0 / 3.0, 1.0].enumerated().map { index, aspect in
                MediaItem(ratingKey: "\(index)", title: "Item", type: kind,
                          primaryImageAspectRatio: aspect)
            }
            for rows in [items, Array(items.reversed())] {
                let shape = HomeShelfPresentationPolicy.presentation(for: Hub(title: "Shelf", metadata: rows))
                #expect(shape == .poster)
                #expect(shape?.pixelHeight(forPixelWidth: 120) == 180)
                // Source aspect survives so a crop never becomes a stretch.
                for item in rows {
                    let artwork = HomeShelfPresentationPolicy.artwork(for: item, presentation: .poster)
                    #expect(HomeShelfPresentationPolicy.sourceAspect(for: item, artwork: artwork)
                            == item.primaryImageAspectRatio)
                }
            }
        }
    }

    @Test("Episode shelves use season/show posters, falling back to a cropped still")
    func episodePosters() {
        let seasonPoster = MediaItem(ratingKey: "season", title: "Episode", type: "episode",
                                     thumb: "emby://item/episode/Thumb",
                                     grandparentThumb: "emby://item/show/Primary",
                                     parentThumb: "emby://item/season/Primary")
        let showPoster = MediaItem(ratingKey: "show", title: "Episode", type: "episode",
                                   thumb: "emby://item/episode/Thumb",
                                   grandparentThumb: "emby://item/show/Primary",
                                   parentThumb: "emby://item/season/Thumb")
        let stillOnly = MediaItem(ratingKey: "still", title: "Episode", type: "episode",
                                  thumb: "emby://item/episode/Thumb")
        let plex = MediaItem(ratingKey: "plex", title: "Episode", type: "episode",
                             thumb: "/library/metadata/3/thumb", grandparentThumb: "/library/metadata/1/thumb",
                             parentThumb: "/library/metadata/2/thumb")
        let expected: [(MediaItem, String, Double)] = [
            (seasonPoster, "emby://item/season/Primary", 2.0 / 3.0),
            (showPoster, "emby://item/show/Primary", 2.0 / 3.0),
            (stillOnly, "emby://item/episode/Thumb", 16.0 / 9.0),
            (plex, "/library/metadata/2/thumb", 2.0 / 3.0),
        ]
        for (item, path, sourceAspect) in expected {
            let shape = HomeShelfPresentationPolicy.presentation(for: Hub(title: "Shelf", metadata: [item]))
            #expect(shape == .poster)
            let artwork = HomeShelfPresentationPolicy.artwork(for: item, presentation: .poster)
            #expect(artwork.path == path)
            // A still-only fallback is requested at 16:9 and cropped, never stretched.
            #expect(HomeShelfPresentationPolicy.sourceAspect(for: item, artwork: artwork) == sourceAspect)
        }
    }

    @Test("Mixed Continue Watching shape does not depend on which item sorts first")
    func mixedContinueWatching() {
        let movie = MediaItem(ratingKey: "m", title: "Movie", type: "movie", thumb: "movie-poster")
        let episode = MediaItem(ratingKey: "e", title: "Episode", type: "episode",
                                thumb: "episode-still", parentThumb: "season-poster")
        for rows in [[movie, episode], [episode, movie]] {
            for type in ["mixed", nil] as [String?] {
                let hub = Hub(title: "Continue Watching", type: type, metadata: rows)
                #expect(HomeShelfPresentationPolicy.presentation(for: hub) == .poster)
            }
        }
        #expect(HomeShelfPresentationPolicy.artwork(for: episode, presentation: .poster).path == "season-poster")
        #expect(HomeShelfPresentationPolicy.artwork(for: movie, presentation: .poster).path == "movie-poster")
    }

    @Test("Declared video shelves are posters and non-video shelves retain their own policy")
    func shelfSemantics() {
        let episode = MediaItem(ratingKey: "e", title: "Episode", type: "episode")
        #expect(HomeShelfPresentationPolicy.presentation(for: Hub(title: "Movies", type: "movie",
                                                                  metadata: [episode])) == .poster)
        #expect(HomeShelfPresentationPolicy.presentation(for: Hub(title: "On Deck", type: "episode")) == .poster)
        let album = MediaItem(ratingKey: "a", title: "Album", type: "album")
        #expect(HomeShelfPresentationPolicy.presentation(for: Hub(title: "Music", metadata: [album])) == nil)
        #expect(HomeShelfPresentationPolicy.presentation(for: Hub(title: "Music", type: "mixed",
                                                                  metadata: [album])) == nil)
    }

    @Test("Empty contextual paths fall through without changing the request aspect")
    func emptyContext() {
        let item = MediaItem(ratingKey: "e", title: "Episode", type: "episode", thumb: "episode-still",
                             grandparentThumb: "show-poster", parentThumb: "")
        let artwork = HomeShelfPresentationPolicy.artwork(for: item, presentation: .poster)
        #expect(artwork.path == "show-poster")
        #expect(HomeShelfPresentationPolicy.sourceAspect(for: item, artwork: artwork) == 2.0 / 3.0)
    }
}

// MARK: - MediaDetailCaptionsTests

struct MediaDetailCaptionsTests {
    private func episode(_ season: Int?, _ number: Int?, duration: Int? = 2_280_000,
                         offset: Int? = nil, viewCount: Int? = nil,
                         lastViewedAt: Int? = nil) -> MediaItem {
        MediaItem(ratingKey: "e-\(season ?? -1)-\(number ?? -1)", title: "Episode", type: "episode",
                  duration: duration, viewOffset: offset, viewCount: viewCount,
                  parentIndex: season, index: number, lastViewedAt: lastViewedAt)
    }

    @Test func runtimeReadsHoursAndMinutes() {
        #expect(MediaDetailCaptions.runtime(milliseconds: 7_140_000) == "1h 59m")
        #expect(MediaDetailCaptions.runtime(milliseconds: 2_280_000) == "38m")
        #expect(MediaDetailCaptions.runtime(milliseconds: 7_200_000) == "2h")
        #expect(MediaDetailCaptions.runtime(milliseconds: 10_000) == "1m")
        #expect(MediaDetailCaptions.runtime(milliseconds: 0) == nil)
        #expect(MediaDetailCaptions.runtime(milliseconds: nil) == nil)
    }

    @Test func movieContextIsYearRuntimeRating() {
        let movie = MediaItem(ratingKey: "m", title: "M", type: "movie", duration: 7_140_000,
                              year: 2026, contentRating: "PG-13")
        #expect(MediaDetailCaptions.movieContext(movie) == ["2026", "1h 59m", "PG-13"])
        let bare = MediaItem(ratingKey: "b", title: "B", type: "movie", contentRating: "  ")
        #expect(MediaDetailCaptions.movieContext(bare).isEmpty)
    }

    @Test func timeLeftOnlyForStartedUnfinishedItems() {
        #expect(MediaDetailCaptions.timeLeft(for: episode(1, 3, offset: 900_000)) == "23m left")
        #expect(MediaDetailCaptions.timeLeft(for: episode(1, 3)) == nil)
        #expect(MediaDetailCaptions.timeLeft(for: episode(1, 3, offset: 2_280_000)) == nil)
        #expect(MediaDetailCaptions.timeLeft(for: episode(1, 3, duration: nil, offset: 10)) == nil)
    }

    @Test func showAndSeasonContext() {
        #expect(MediaDetailCaptions.showContext(seasonCount: 3, contentRating: "TV-14", year: 2024)
                == ["3 seasons", "TV-14"])
        #expect(MediaDetailCaptions.showContext(seasonCount: 1, contentRating: nil, year: nil) == ["1 season"])
        #expect(MediaDetailCaptions.showContext(seasonCount: nil, contentRating: nil, year: 2024) == ["2024"])
        #expect(MediaDetailCaptions.episodeCount(8) == "8 episodes")
        #expect(MediaDetailCaptions.episodeCount(1) == "1 episode")
        #expect(MediaDetailCaptions.episodeCount(0) == nil)
    }

    @Test func episodeRowNamesOnlyTheEpisodeNumber() {
        #expect(MediaDetailCaptions.episodeRow(episode(1, 1)) == "E1 · 38m")
        #expect(MediaDetailCaptions.episodeRow(episode(1, 3, offset: 900_000)) == "E3 · 23m left")
        #expect(MediaDetailCaptions.episodeRow(episode(1, 4, duration: nil)) == "E4")
        #expect(MediaDetailCaptions.episodeRow(episode(1, nil)) == "38m")
    }

    @Test func resumeLabelAndTimeLeftForAStartedEpisode() throws {
        let episodes = [episode(1, 1, viewCount: 1), episode(1, 2, viewCount: 1),
                        episode(1, 3, offset: 900_000), episode(1, 4)]
        let plan = try #require(ShowResumePlan.plan(episodes: episodes))
        #expect(plan.action == .resume)
        #expect(plan.label == "Resume S1, E3")
        #expect(plan.timeLeft == "23m left")
    }

    @Test func mostRecentlyViewedStartedEpisodeWins() throws {
        let episodes = [episode(2, 1, offset: 600_000, lastViewedAt: 100),
                        episode(1, 5, offset: 600_000, lastViewedAt: 200)]
        let plan = try #require(ShowResumePlan.plan(episodes: episodes))
        #expect(plan.label == "Resume S1, E5")
    }

    @Test func nextUnwatchedAfterTheLastWatchedIsPlayed() throws {
        let episodes = [episode(2, 1), episode(1, 2, viewCount: 1), episode(1, 1, viewCount: 1),
                        episode(1, 3)]
        let plan = try #require(ShowResumePlan.plan(episodes: episodes))
        #expect(plan.action == .play)
        #expect(plan.label == "Play S1, E3")
        #expect(plan.timeLeft == nil)
    }

    @Test func freshOrFinishedShowPlaysTheFirstRegularEpisode() throws {
        let fresh = [episode(0, 1), episode(1, 1), episode(1, 2)]
        #expect(try #require(ShowResumePlan.plan(episodes: fresh)).label == "Play S1, E1")
        let finished = [episode(1, 1, viewCount: 1), episode(1, 2, viewCount: 1)]
        #expect(try #require(ShowResumePlan.plan(episodes: finished)).label == "Play S1, E1")
        #expect(ShowResumePlan.plan(episodes: []) == nil)
    }

    @Test func startedSpecialIsStillResumed() throws {
        let episodes = [episode(0, 2, offset: 600_000), episode(1, 1, viewCount: 1)]
        #expect(try #require(ShowResumePlan.plan(episodes: episodes)).label == "Resume S0, E2")
    }

    /// #690: SwiftUI doesn't redraw for an equal value, so a new position must make a new plan.
    @Test func plansDifferWhenOnlyThePositionMoved() {
        let before = ShowResumePlan.plan(episodes: [episode(1, 3, offset: 240_000)])
        #expect(before == ShowResumePlan.plan(episodes: [episode(1, 3, offset: 240_000)]))
        #expect(before != ShowResumePlan.plan(episodes: [episode(1, 3, offset: 394_000)]))
        #expect(before != ShowResumePlan.plan(episodes: [episode(1, 3)]))
    }

    /// #690: the choices a server's own "next episode" would have to match.
    @Test func resumeChoiceAtTheEdges() throws {
        func label(_ episodes: [MediaItem]) throws -> String {
            try #require(ShowResumePlan.plan(episodes: episodes)).label
        }
        // The last watched episode counts, not the first gap.
        #expect(try label([episode(1, 1), episode(1, 2, viewCount: 1), episode(1, 3)]) == "Play S1, E3")
        // Season boundary, with the last episode of season 1 watched.
        #expect(try label([episode(1, 9, viewCount: 1), episode(2, 1)]) == "Play S2, E1")
        // Only the last episode watched starts over at the first.
        #expect(try label([episode(1, 1), episode(1, 2), episode(1, 3, viewCount: 1)]) == "Play S1, E1")
        // Unwatched and watched specials never affect regular episodes.
        #expect(try label([episode(0, 1), episode(1, 1, viewCount: 1), episode(1, 2, viewCount: 1)]) == "Play S1, E1")
        #expect(try label([episode(0, 1, viewCount: 1), episode(1, 1), episode(1, 2)]) == "Play S1, E1")
        #expect(try label([episode(0, 1, viewCount: 1), episode(0, 2)]) == "Play S0, E2")
        // A watched episode that kept its position is not in progress.
        #expect(try label([episode(1, 1, offset: 600_000, viewCount: 1), episode(1, 2)]) == "Play S1, E2")
        // Without a view date, the latest started episode wins.
        #expect(try label([episode(1, 1, offset: 600_000), episode(1, 4, offset: 600_000)]) == "Resume S1, E4")
        // Missing numbers.
        #expect(try label([episode(1, nil, viewCount: 1), episode(1, 1), episode(1, 2)]) == "Play S1, E1")
        // The first of two files for the same episode.
        #expect(ShowResumePlan.plan(episodes: [
            MediaItem(ratingKey: "a", title: "", type: "episode", parentIndex: 1, index: 1),
            MediaItem(ratingKey: "b", title: "", type: "episode", parentIndex: 1, index: 1),
        ])?.episode.ratingKey == "a")
    }
}

// MARK: - MediaVersionLabelTests

@Suite("Media version labels")
struct MediaVersionLabelTests {
    @Test("Version label includes shared width-aware resolution, codec, and bitrate")
    func versionLabelUsesSharedResolutionBucketing() {
        let media = Media(id: 1,
                          bitrate: 9_000,
                          width: 1_280,
                          height: 536,
                          videoCodec: "h264",
                          audioCodec: "aac",
                          container: "mp4",
                          part: [])

        #expect(MediaVersionLabel.resolutionLabel(for: media) == "720p")
        #expect(MediaVersionLabel.versionLabel(for: media) == "720p · H264 · 9.0 Mbps")
    }

    @Test("Spec badges include audio and container while omitting empty values")
    func specBadgesIncludeDetailedTokens() {
        let media = Media(id: 2,
                          bitrate: 24_000,
                          width: 3_840,
                          height: 1_600,
                          videoCodec: "hevc",
                          audioCodec: "eac3",
                          container: "mkv",
                          part: [])

        #expect(MediaVersionLabel.specBadges(for: media) == ["4K", "HEVC", "EAC3", "24.0 Mbps", "MKV"])
    }

    @Test("Spec badges insert the HDR short label after the video codec (#195)")
    func specBadgesIncludeHDRBadge() {
        let dvStream = Stream(id: 10, streamType: 1, codec: "hevc",
                              bitDepth: 10, colorPrimaries: "bt2020", colorTrc: "smpte2084",
                              doviPresent: true, doviProfile: 8, doviBLCompatID: 1)
        let media = Media(id: 4,
                          bitrate: 62_800,
                          width: 3_840,
                          height: 1_600,
                          videoCodec: "hevc",
                          audioCodec: "truehd",
                          container: "mkv",
                          part: [Part(id: 1, key: "/library/parts/1", streams: [dvStream])])

        #expect(MediaVersionLabel.specBadges(for: media)
                == ["4K", "HEVC", "DV P8", "TRUEHD", "62.8 Mbps", "MKV"])
    }

    @Test("Spec badges omit the HDR badge for SDR and factless streams (#195)")
    func specBadgesOmitSDRBadge() {
        let sdrStream = Stream(id: 11, streamType: 1, codec: "h264", bitDepth: 8, colorTrc: "bt709")
        let media = Media(id: 5,
                          bitrate: 9_000,
                          width: 1_920,
                          height: 1_080,
                          videoCodec: "h264",
                          audioCodec: "aac",
                          container: "mp4",
                          part: [Part(id: 1, key: "/library/parts/1", streams: [sdrStream])])

        #expect(MediaVersionLabel.specBadges(for: media)
                == ["1080p", "H264", "AAC", "9.0 Mbps", "MP4"])
    }

    @Test("Empty media falls back to generic version label")
    func emptyMediaFallsBackToGenericVersion() {
        let media = Media(id: 3, part: [])

        #expect(MediaVersionLabel.resolutionLabel(for: media) == nil)
        #expect(MediaVersionLabel.versionLabel(for: media) == "Version")
        #expect(MediaVersionLabel.specBadges(for: media).isEmpty)
    }
}

// MARK: - PosterAspectTests

// Covers GH #101: poster artwork shape. Jellyfin/Emby report a per-item
// `PrimaryImageAspectRatio` (width / height) — 16:9 YouTube art, square Twitch channel
// art, 16:9 episode stills — which must flow onto `MediaItem.primaryImageAspectRatio` so
// poster cells size to the real shape instead of force-cropping into a fixed 2:3 box.
// Items WITHOUT the field (notably Plex, which never sends it) decode to nil and fall back
// to the canonical 2:3 poster.

@Suite("Poster aspect ratio (#101)")
struct PosterAspectTests {
    // MARK: - Decode → MediaItem.primaryImageAspectRatio (Jellyfin)

    @Test func jellyfinDecodesSixteenNineAspect() throws {
        let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: Data(#"""
        {
          "Id": "yt-1", "Name": "A YouTube video", "Type": "Movie",
          "PrimaryImageAspectRatio": 1.7777777777777777,
          "ImageTags": { "Primary": "poster" }
        }
        """#.utf8))
        let item = try #require(dto.toMediaItem())
        let aspect = try #require(item.primaryImageAspectRatio)
        #expect(abs(aspect - 16.0 / 9.0) < 0.0001)
        // 16:9 is preserved by the resolver (not collapsed to the 2:3 fallback).
        #expect(abs(item.resolvedPosterAspect() - 16.0 / 9.0) < 0.0001)
    }

    @Test func jellyfinDecodesSquareAspect() throws {
        let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: Data(#"""
        {
          "Id": "twitch-1", "Name": "A Twitch channel", "Type": "Video",
          "PrimaryImageAspectRatio": 1.0,
          "ImageTags": { "Primary": "poster" }
        }
        """#.utf8))
        let item = try #require(dto.toMediaItem())
        #expect(item.primaryImageAspectRatio == 1.0)
        #expect(item.resolvedPosterAspect() == 1.0)
    }

    // MARK: - Missing field → nil → 2:3 fallback

    @Test func itemWithoutAspectDecodesToNilAndFallsBackToTwoThirds() throws {
        let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: Data(#"""
        {
          "Id": "movie-1", "Name": "A Movie", "Type": "Movie",
          "ImageTags": { "Primary": "poster" }
        }
        """#.utf8))
        let item = try #require(dto.toMediaItem())
        #expect(item.primaryImageAspectRatio == nil)
        // Falls back to the canonical 2:3 poster shape.
        #expect(item.resolvedPosterAspect() == 2.0 / 3.0)
        #expect(item.resolvedPosterAspect() == MediaItem.defaultPosterAspect)
    }

    // MARK: - Resolver hardening

    @Test func resolverIgnoresNonPositiveOrNonFiniteAspect() {
        for bad: Double in [0, -1.5, .nan, .infinity] {
            let item = MediaItem(ratingKey: "x", title: "X", type: "movie",
                                 primaryImageAspectRatio: bad)
            #expect(item.resolvedPosterAspect() == 2.0 / 3.0)
        }
    }

    @Test func resolverHonorsExplicitFallback() {
        let item = MediaItem(ratingKey: "x", title: "X", type: "movie")
        #expect(item.resolvedPosterAspect(fallback: 16.0 / 9.0) == 16.0 / 9.0)
    }
}

// MARK: - RailCardMetricsTests

struct RailCardMetricsTests {
    /// Approximate vertical-bar reserve (bar capsule plus its gaps) used by the design worked
    /// examples. Code reads the real inset; the viewport is the same whichever edge carries it.
    private static let barReserve = 90.0

    // (screen width, bar present, compact, expected whole cards)
    @Test(arguments: [
        (466.0, true, true, 3),    // folded portrait: ~376 pt viewport, clamp floor wins
        (678.0, true, true, 4),    // folded landscape: ~588 pt viewport
        (669.0, false, false, 3),  // unfolded upright: horizontal bars, full width
        (951.0, true, false, 4),   // unfolded sideways: ~861 pt viewport
    ])
    func duoPosesShowWholeCardsPlusACue(screen: Double, bar: Bool, compact: Bool, expected: Int) {
        let viewport = screen - (bar ? Self.barReserve : 0)
        let margin = compact ? 12.0 : 32.0
        let gutter = compact ? 12.0 : 24.0
        let family = RailCardMetrics.Family.poster(compact: compact)
        let metrics = RailCardMetrics.metrics(viewportWidth: viewport, margin: margin,
                                              gutter: gutter, family: family)
        #expect(metrics.wholeCards == expected)
        #expect(metrics.cardWidth >= family.minimum)
        #expect(metrics.cardWidth <= family.maximum)
        // Whole cards end before the viewport edge and leave a visible cue.
        let used = margin + Double(metrics.wholeCards) * (metrics.cardWidth + gutter)
        #expect(used <= viewport + 0.001)
        #expect(metrics.cueWidth > 0)
    }

    @Test func foldedPortraitUsesTheCompactMinimum() {
        let metrics = RailCardMetrics.metrics(viewportWidth: 376, margin: 12, gutter: 12,
                                              family: .compactPoster)
        #expect(metrics.wholeCards == 3)
        #expect(metrics.cardWidth == 104)
        #expect(abs(metrics.cueWidth - 16) < 0.001)
    }

    @Test func sideOfTheBarDoesNotChangeTheMetrics() {
        // Leading and trailing bars remove the same inset from the viewport.
        let leading = RailCardMetrics.metrics(viewportWidth: 951 - 96, margin: 32, gutter: 24,
                                              family: .regularPoster)
        let trailing = RailCardMetrics.metrics(viewportWidth: 951 - 96, margin: 32, gutter: 24,
                                               family: .regularPoster)
        #expect(leading == trailing)
    }

    @Test func wideIPadStaysNearTheAuthoredWidth() {
        let metrics = RailCardMetrics.metrics(viewportWidth: 1180, margin: 32, gutter: 24,
                                              family: .regularPoster)
        #expect(abs(metrics.cardWidth - 184) < 20)
    }

    /// Landscape (16:9) extras cards follow the same whole-cards-plus-cue rule.
    @Test(arguments: [
        (376.0, 12.0, 12.0, RailCardMetrics.Family.compactLandscape),  // folded portrait
        (588.0, 12.0, 12.0, RailCardMetrics.Family.compactLandscape),  // folded landscape
        (669.0, 32.0, 24.0, RailCardMetrics.Family.regularLandscape),  // unfolded upright
        (850.0, 32.0, 24.0, RailCardMetrics.Family.regularLandscape),  // unfolded sideways
    ])
    func landscapeCardsShowWholeCardsPlusACue(width: Double, margin: Double, gutter: Double,
                                              family: RailCardMetrics.Family) {
        let metrics = RailCardMetrics.metrics(viewportWidth: width, margin: margin, gutter: gutter,
                                              family: family)
        #expect(metrics.cardWidth >= family.minimum)
        #expect(metrics.cardWidth <= family.maximum)
        #expect(metrics.wholeCards >= 1)
        #expect(margin + Double(metrics.wholeCards) * (metrics.cardWidth + gutter) <= width + 0.001)
        #expect(metrics.cueWidth > 0)
    }

    @Test(arguments: [0.0, -10.0, Double.nan, Double.infinity])
    func degenerateWidthsStayFinite(width: Double) {
        let metrics = RailCardMetrics.metrics(viewportWidth: width, margin: 12, gutter: 12,
                                              family: .compactPoster)
        #expect(metrics.cardWidth.isFinite)
        #expect(metrics.wholeCards >= 1)
        #expect(metrics.cueWidth >= 0)
    }
}

// MARK: - SettingsCategoryPolicyTests

struct SettingsCategoryPolicyTests {
    @Test func everyFormSectionBelongsToExactlyOneCategoryAndEveryCategoryHasASection() {
        for category in SettingsCategory.allCases {
            #expect(!SettingsCategoryPolicy.sections(of: category).isEmpty, "\(category)")
        }
        let covered = SettingsCategory.allCases.flatMap(SettingsCategoryPolicy.sections(of:))
        #expect(Set(covered) == Set(SettingsFormSection.allCases))
        #expect(covered.count == SettingsFormSection.allCases.count)
    }

    @Test func accountAndServerGroupsBackendServerAndAccount() {
        #expect(SettingsCategoryPolicy.sections(of: .accountServer) == [.backend, .server, .account])
        #expect(SettingsCategoryPolicy.anchorSection(for: .accountServer) == .backend)
        #expect(SettingsCategoryPolicy.anchorSection(for: .audioSubtitles) == .audioSubtitles)
    }

    @Test func sidebarDropsDownloadsWhereThePlatformHasNone() {
        #expect(SettingsCategoryPolicy.sidebar(includesDownloads: true).contains(.downloads))
        #expect(!SettingsCategoryPolicy.sidebar(includesDownloads: false).contains(.downloads))
        #expect(SettingsCategoryPolicy.sidebar(includesDownloads: true).first == .accountServer)
    }

    @Test func formPositionPicksTheSectionWhoseHeaderIsLastAboveTheLine() {
        // Scrolled into Playback: its header is above the line, Audio & Subtitles' is below.
        let tops: [SettingsFormSection: Double] = [.backend: -900, .server: -700, .libraries: -300,
                                                   .playback: -120, .audioSubtitles: 420]
        #expect(SettingsCategoryPolicy.category(headerTops: tops, topLine: 200) == .playback)
        // Scrolled to the bottom: Account (grouped under Account & Server).
        let bottom: [SettingsFormSection: Double] = [.about: -200, .account: 80]
        #expect(SettingsCategoryPolicy.category(headerTops: bottom, topLine: 200) == .accountServer)
        // At rest (nothing above the line yet) and unmeasured.
        #expect(SettingsCategoryPolicy.category(headerTops: [.backend: 240], topLine: 200) == .accountServer)
        #expect(SettingsCategoryPolicy.category(headerTops: [:], topLine: 200) == .accountServer)
        #expect(SettingsCategoryPolicy.category(headerTops: [.server: .nan], topLine: 200) == .accountServer)
    }

    @Test(arguments: [
        // Unfolded upright (669), sideways content region (~865), iPad full screen (1194).
        (669.0, nil as Double?, 280.0), (865.0, nil, 294.0), (1194.0, nil, 360.0),
        // Book: the first page exactly.
        (865.0, 465.0, 465.0),
        // Unmeasured.
        (0.0, nil, 320.0), (Double.nan, nil, 320.0),
    ])
    func sidebarWidth(container: Double, book: Double?, expected: Double) {
        #expect(SettingsCategoryPolicy.sidebarWidth(containerWidth: container, bookFirstHalfWidth: book) == expected)
    }
}

// MARK: - SettingsOptionPolicyTests

/// #345: Settings shows an option only where it can do something.
struct SettingsOptionPolicyTests {
    @Test(arguments: [true, false])
    func plexShowsEveryOption(includesDownloads: Bool) {
        for option in SettingsOption.allCases {
            #expect(SettingsOptionPolicy.isShown(option, backend: .plex, includesDownloads: includesDownloads))
        }
        #expect(SettingsOptionPolicy.skipNote(backend: .plex, includesDownloads: includesDownloads) == nil)
    }

    @Test(arguments: [MediaBackendID.jellyfin, .emby], [true, false])
    func upNextAndBurnSubtitlesAreHiddenWithoutPlex(backend: MediaBackendID, includesDownloads: Bool) {
        #expect(!SettingsOptionPolicy.isShown(.upNext, backend: backend, includesDownloads: includesDownloads))
        #expect(!SettingsOptionPolicy.isShown(.burnSubtitles, backend: backend, includesDownloads: includesDownloads))
    }

    /// A Plex download keeps its markers and plays whichever server is active, so the skip options
    /// still work there. Apple TV has no downloads.
    @Test(arguments: [MediaBackendID.jellyfin, .emby])
    func skipOptionsStayForPlexDownloadsAndSaySo(backend: MediaBackendID) throws {
        #expect(SettingsOptionPolicy.isShown(.skipIntroAndCredits, backend: backend, includesDownloads: true))
        let note = try #require(SettingsOptionPolicy.skipNote(backend: backend, includesDownloads: true))
        #expect(note.contains("only"))
        #expect(note.contains("Plex downloads"))

        #expect(!SettingsOptionPolicy.isShown(.skipIntroAndCredits, backend: backend, includesDownloads: false))
        #expect(SettingsOptionPolicy.skipNote(backend: backend, includesDownloads: false) == nil)
    }

    @Test func networkSwitchMentionsCellularOnlyWhereTheDeviceCanHaveIt() {
        #expect(SettingsOptionPolicy.costlyNetworkTitle(hasCellular: true) == "Use cellular data for downloads")
        #expect(SettingsOptionPolicy.costlyNetworkNote(hasCellular: true).contains("Cellular"))
        for text in [SettingsOptionPolicy.costlyNetworkTitle(hasCellular: false),
                     SettingsOptionPolicy.costlyNetworkNote(hasCellular: false)] {
            #expect(!text.localizedCaseInsensitiveContains("cellular"))
            #expect(text.contains("hotspots"))
            #expect(text.contains("Low Data Mode"))
        }
    }
}
