import PMSKit
import Testing
@testable import Labstream

@MainActor
struct MusicPlaybackLifecycleTests {
    @Test func repeatCommandsCycleThroughAllTracksOneTrackAndOff() {
        let start = MusicPlayerController.RepeatMode.off
        #expect(start.next == .all)
        #expect(start.next.next == .one)
        #expect(start.next.next.next == .off)
    }

    @Test(arguments: [0, 19, 20, 24])
    func searchSelectionAlwaysPlaysTheTappedSong(index: Int) {
        let tracks = (1...25).map { MediaItem(ratingKey: "\($0)", title: "Song \($0)", type: "track") }
        let queue = MusicTrackSelection.queue(tracks, from: tracks[index])
        #expect(queue.tracks.count == (index < 20 ? 20 : 1))
        #expect(queue.tracks[queue.startingAt].ratingKey == tracks[index].ratingKey)
    }

    @Test func plexBatchKeepsDisplayOrderAndRequiresTheSelectedTrack() throws {
        let tracks = ["a", "b", "c", "d"].map {
            MediaItem(ratingKey: $0, title: $0, type: "track",
                      media: [Media(id: 1, part: [Part(id: 1, key: "/parts/" + $0)])])
        }
        let selected = MusicTrackSelection.queue(tracks, from: tracks[2])
        let wrongKind = MediaItem(ratingKey: "c", title: "Album", type: "album")
        let noFile = MediaItem(ratingKey: "c", title: "Unavailable", type: "track")
        let unrelated = MediaItem(ratingKey: "x", title: "Other", type: "track", media: tracks[0].media)
        #expect(selected.hydrated(with: [tracks[1], wrongKind, noFile, unrelated]) == nil)
        let batch = [tracks[3], noFile, tracks[2], tracks[1], tracks[1], unrelated]
        let full = try #require(selected.hydrated(with: batch))
        #expect(full.tracks.map(\.ratingKey) == ["b", "c", "d"])
        #expect(full.startingAt == 1)
    }

    @Test func pendingCatalogQueueRejectsSessionChangeNewIntentAndStop() {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "queue-intent"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline())
        let old = player.beginQueueIntent()
        #expect(player.acceptsQueueIntent(old))
        let newer = player.beginQueueIntent()
        #expect(!player.acceptsQueueIntent(old))
        #expect(player.acceptsQueueIntent(newer))
        model.activeBackend = model.activeBackend == .plex ? .jellyfin : .plex
        #expect(!player.acceptsQueueIntent(newer))
        let track = MediaItem(ratingKey: "old-track", title: "Fixture", type: "track")
        player.playFetchedTracks([track], shuffled: true, intent: newer)
        #expect(player.queue.isEmpty)
        let superseded = player.beginQueueIntent()
        let current = MediaItem(ratingKey: "new-track", title: "Current", type: "track")
        player.play(tracks: [current], startingAt: 0)
        player.playFetchedTracks([track], shuffled: false, intent: superseded)
        #expect(player.queue.map(\.ratingKey) == ["new-track"])
        let stopped = player.beginQueueIntent()
        player.stop()
        player.playFetchedTracks([track], shuffled: false, intent: stopped)
        #expect(player.queue.isEmpty)
    }

    @Test func presentingVideoCancelsTheFirstPendingMusicRequest() {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "video-handoff"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline())
        let pending = player.beginQueueIntent()
        player.pauseForVideo()
        #expect(!player.acceptsQueueIntent(pending))
        let track = MediaItem(ratingKey: "delayed", title: "Delayed", type: "track")
        player.playFetchedTracks([track], shuffled: false, intent: pending)
        #expect(player.queue.isEmpty)
        let newRequest = player.beginQueueIntent()
        #expect(player.acceptsQueueIntent(newRequest))
    }

    @Test func pendingQueueAdditionsExpireOnStopVideoAndReplacement() {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "queue-additions"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline(),
                                           resolveStream: { _, _ in throw MusicStreamResolver.ResolveError.notConnected })
        defer { player.stop() }
        let stopped = player.beginQueueAddition()
        player.stop()
        #expect(!player.acceptsQueueAddition(stopped))

        let beforeVideo = player.beginQueueAddition()
        player.pauseForVideo()
        #expect(!player.acceptsQueueAddition(beforeVideo))

        let beforeFetch = player.beginQueueAddition()
        _ = player.beginQueueIntent()
        #expect(!player.acceptsQueueAddition(beforeFetch))

        let beforePlay = player.beginQueueAddition()
        player.play(tracks: [MediaItem(ratingKey: "new", title: "Current", type: "track")], startingAt: 0)
        #expect(!player.acceptsQueueAddition(beforePlay))
        let fresh = player.beginQueueAddition()
        #expect(player.acceptsQueueAddition(fresh))
        #expect(!player.acceptsQueueAddition(stopped))
    }

    @Test func switchingAwayAndBackWhileIdleCannotRevivePendingMusic() {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "queue-switch"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline())
        let original = model.activeBackend
        let playback = player.beginQueueIntent()
        let addition = player.beginQueueAddition()
        #expect(player.acceptsQueueIntent(playback))
        #expect(player.acceptsQueueAddition(addition))

        model.activeBackend = original == .plex ? .jellyfin : .plex
        #expect(!player.acceptsQueueAddition(addition))
        player.stopIfBrowseSessionChanged()
        model.activeBackend = original
        player.stopIfBrowseSessionChanged()
        #expect(!player.acceptsQueueIntent(playback))
        #expect(!player.acceptsQueueAddition(addition))
        #expect(player.queue.isEmpty)
    }

    @Test(arguments: [false, true])
    func concurrentAdditionsSurviveTheFirstQueueStart(playNextFirst: Bool) throws {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "queue-start"))
        // Park the first item at queue end without preparing an audio session.
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline(),
                                           resolveStream: { _, _ in throw MusicStreamResolver.ResolveError.noPlayableFile })
        defer { player.stop() }
        let first = player.beginQueueAddition()
        let second = player.beginQueueAddition()
        let a = MediaItem(ratingKey: "a", title: "A", type: "track")
        let b = MediaItem(ratingKey: "b", title: "B", type: "track")
        try #require(player.acceptsQueueAddition(first))
        if playNextFirst { player.playNext([a]) } else { player.addToQueue([a]) }
        try #require(player.acceptsQueueAddition(second))
        if playNextFirst { player.addToQueue([b]) } else { player.playNext([b]) }
        #expect(player.current?.ratingKey == "a")
        #expect(player.queue.map(\.ratingKey) == ["a", "b"])
    }

    /// Exercise queue edits without preparing a system audio session. An unplayable
    /// final track parks the queue with that track selected.
    private func parkedQueue() -> MusicPlayerController {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "queue-edits"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline(),
                                           resolveStream: { _, _ in throw MusicStreamResolver.ResolveError.noPlayableFile })
        player.play(tracks: [
            MediaItem(ratingKey: "a", title: "First", type: "track", duration: 30_000),
            MediaItem(ratingKey: "b", title: "Second", type: "track", duration: 60_000),
        ], startingAt: 1)
        return player
    }

    @Test func selectingUpNextRejectsDelayedShuffleButKeepsPendingAdditions() {
        let player = parkedQueue()
        defer { player.stop() }
        player.addToQueue([MediaItem(ratingKey: "c", title: "Third", type: "track")])
        let shuffle = player.beginQueueIntent()
        let addition = player.beginQueueAddition()

        player.jump(to: player.queue.count)
        #expect(player.acceptsQueueIntent(shuffle))
        player.jump(to: 2)
        #expect(!player.acceptsQueueIntent(shuffle))
        #expect(player.acceptsQueueAddition(addition))

        let delayed = MediaItem(ratingKey: "other", title: "Other", type: "track")
        player.playFetchedTracks([delayed], shuffled: true, intent: shuffle)
        #expect(player.queue.map(\.ratingKey) == ["a", "b", "c"])
        #expect(player.current?.ratingKey == "c")
        #expect(!player.shuffleEnabled)
    }

    @Test func manualTrackChangesSupersedePendingPlaybackButRestartAndIdleDoNot() {
        let player = parkedQueue()
        defer { player.stop() }
        let beforePrevious = player.beginQueueIntent()
        player.seek(to: 10)
        player.previous() // Restarts the current song.
        #expect(player.acceptsQueueIntent(beforePrevious))
        player.previous() // Selects the prior song.
        #expect(!player.acceptsQueueIntent(beforePrevious))

        let beforeNext = player.beginQueueIntent()
        player.next()
        #expect(!player.acceptsQueueIntent(beforeNext))

        player.stop()
        let idle = player.beginQueueIntent()
        player.next()
        player.previous()
        #expect(player.acceptsQueueIntent(idle))
    }

    @Test func clearRejectsPendingAdditionsAndPreservesThePlayingSong() {
        let player = parkedQueue()
        defer { player.stop() }
        let pending = player.beginQueueAddition()
        player.clearUpcoming()
        #expect(!player.acceptsQueueAddition(pending))
        #expect(player.queue.map(\.ratingKey) == ["b"])
        #expect(player.currentIndex == 0)
        #expect(player.playOrder == [0])
        let fresh = player.beginQueueAddition()
        #expect(player.acceptsQueueAddition(fresh))
        #expect(!player.acceptsQueueAddition(pending))
    }

    @Test(arguments: [false, true])
    func upNextFollowsPlaybackAndKeepsTheCurrentRowPinned(shuffle: Bool) throws {
        let player = parkedQueue()
        defer { player.stop() }
        if shuffle {
            player.toggleShuffle()
            #expect(player.playOrder == [1, 0])
            #expect(player.upNextTrack?.ratingKey == "a")
        }
        player.addToQueue([
            MediaItem(ratingKey: "c", title: "Third", type: "track"),
            MediaItem(ratingKey: "d", title: "Fourth", type: "track"),
        ])
        let current = try #require(player.currentPlayPosition)
        #expect(current == (shuffle ? 0 : 1))
        #expect(!player.canMoveUpcoming(at: current, by: 1))
        #expect(!player.canMoveUpcoming(at: current + 1, by: -1))
        let order = player.playOrder
        player.moveUpcoming(at: current + 1, by: -1)
        #expect(player.current?.ratingKey == "b")
        #expect(player.playOrder == order)
        #expect(player.canMoveUpcoming(at: current + 2, by: -1))
        player.moveUpcoming(at: current + 2, by: -1)
        #expect(player.upNextTrack?.ratingKey == (shuffle ? "c" : "d"))
        #expect(player.current?.ratingKey == "b")
        if shuffle {
            #expect(player.queue.map(\.ratingKey) == ["a", "b", "c", "d"])
            player.toggleShuffle()
            #expect(player.upNextTrack?.ratingKey == "c")
        }
    }

    @Test func releasingAScrubAfterChangingSongsCannotSeekTheNewTrack() {
        let player = parkedQueue()
        defer { player.stop() }
        let old = player.scrubGeneration
        player.play(tracks: [MediaItem(ratingKey: "new", title: "New", type: "track",
                                      duration: 15_000)], startingAt: 0)
        player.seek(to: 11, ifCurrent: old)
        #expect(player.elapsedSeconds == 0)
        player.seek(to: 23, ifCurrent: player.scrubGeneration)
        #expect(player.elapsedSeconds == 15)
    }

    @Test func suspendedArtistResultCannotReplaceNewerAlbumQueue() async {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "held-queue"))
        let player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline())
        var held: CheckedContinuation<[MediaItem], Never>?
        let request = Task { @MainActor in
            let intent = player.beginQueueIntent()
            let tracks = await withCheckedContinuation { held = $0 }
            player.playFetchedTracks(tracks, shuffled: true, intent: intent)
        }
        await yieldUntil("the tracks are requested") { held != nil }
        player.play(tracks: [MediaItem(ratingKey: "new", title: "Current", type: "track")], startingAt: 0)
        held?.resume(returning: [MediaItem(ratingKey: "old", title: "Old", type: "track")])
        await request.value
        #expect(player.queue.map(\.ratingKey) == ["new"])
        player.stop()
    }

    @Test func artworkAuthoritySurvivesObserverGenerationChangeButNotReplacement() {
        let lifecycle = MusicPlaybackLifecycle()
        let artwork = PlaybackArtworkRequestAuthority()
        let request = artwork.begin()

        _ = lifecycle.advance() // pauseForVideo invalidates observer callbacks only
        #expect(artwork.accepts(request))

        _ = artwork.begin() // selecting/fetching another track invalidates old art
        #expect(!artwork.accepts(request))
    }

    @Test func itemReplacementRejectsQueuedOldItemCallbacks() {
        let lifecycle = MusicPlaybackLifecycle()
        let oldItem = lifecycle.advance()
        var mutations: [String] = []
        let queuedOldStatus = { lifecycle.perform(ifCurrent: oldItem) { mutations.append("status") } }
        let queuedOldEnd = { lifecycle.perform(ifCurrent: oldItem) { mutations.append("end") } }

        let newItem = lifecycle.advance()
        queuedOldStatus()
        queuedOldEnd()
        lifecycle.perform(ifCurrent: newItem) { mutations.append("new") }

        #expect(mutations == ["new"])
    }
}
