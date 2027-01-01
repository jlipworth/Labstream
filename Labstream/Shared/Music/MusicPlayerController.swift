import Foundation
import Observation
import AVFoundation
import AVFAudio
import MediaPlayer
import PMSKit

/// Queue-based music playback for the Plexamp-style music module (#17).
///
/// Design:
///   • DIRECT PART PLAY, no transcode: `AVPlayer` natively decodes the formats a Plex
///     music library realistically holds (mp3/aac/alac/flac), so each track streams its
///     original file via `MusicRequest.trackStreamURL` — no `/video/:/transcode` decision,
///     no HLS session to manage, and seeking is instant within the buffered file.
///   • ONE `AVQueuePlayer` holding the current song and, for its last seconds only, the
///     prepared next one (`MusicItemQueue`). The player starts that song by itself, and the
///     controller then catches up in `catchUpWithPlayer()`. Observers, reporter and
///     `currentIndex` still describe exactly one song at a time. When to prepare and when
///     to throw away is decided by PMSKit's `NextTrackPreparation`.
///   • ONE `TimelineReporter` PER TRACK: the reporter binds to a single `MediaItem` at
///     init (it's how the video path uses it too), so each track start creates a fresh
///     reporter and the outgoing track gets a final `.stopped` flush before the swap.
///   • Shares `AudioSessionCoordinator` with the video path, configured for music:
///     `.default` mode and `pausesOnBackground: false`, so audio keeps playing when the
///     app loses the foreground / the headset chrome changes. Interruption and
///     route-change handling (pause on AirPods disconnect, resume after a call) is
///     identical to video.
///   • System integration via `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`
///     (first use of MediaPlayer in the app): track metadata + 600×600 artwork in the
///     system Now Playing surface, and play/pause/next/previous/scrub remote commands.
///
/// Unlike `PlaybackController` (created per-presentation), one instance of this
/// controller is expected to live at the app root so music survives navigation; views
/// drive it through the public API below.
@MainActor
@Observable
final class MusicPlayerController {

    /// Queue repeat behavior. `one` replays the current track; `all` wraps the queue.
    enum RepeatMode {
        case off, all, one

        /// The menu and the transport button must agree on the next choice.
        var next: Self {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }

        /// SF Symbol for the repeat control in this mode.
        var symbolName: String { self == .one ? "repeat.1" : "repeat" }
    }

    // MARK: - Observable state

    /// Tracks in album or insertion order. Shuffle preserves this order for restoration.
    private(set) var queue: [MediaItem] = []

    /// Queue indices in playback order. Both the Up Next list and the transport
    /// follow this order, including a manual reorder while shuffle is enabled.
    private(set) var playOrder: [Int] = []

    var currentPlayPosition: Int? {
        guard let currentIndex, playOrder.indices.contains(currentIndex) else { return nil }
        return shuffleEnabled ? playOrder.firstIndex(of: currentIndex) : currentIndex
    }

    /// Index into `queue` of the playing track; `nil` when nothing has been loaded.
    private(set) var currentIndex: Int?

    /// Whether playback is running or waiting for data (mirrors the player, see `isPlaying(was:status:rate:)`).
    private(set) var isPlaying = false

    /// Set by Now Playing's "go to artist/album" taps; `RootView` consumes it by
    /// switching to the Music tab and pushing the item onto its navigation stack
    /// (the sheet itself sits outside any NavigationStack, so it can't push).
    var navigationRequest: MediaItem?

    /// Live playhead (seconds), updated by a 0.5s periodic time observer.
    private(set) var elapsedSeconds: Double = 0

    /// Whether shuffle is on. Toggling reshuffles the UPCOMING traversal only; the
    /// current track keeps playing and `queue`'s display order is untouched.
    private(set) var shuffleEnabled = false

    /// Active repeat behavior; cycled off → all → one by `cycleRepeatMode()`.
    private(set) var repeatMode: RepeatMode = .off

    /// User-facing playback failure text. Set when a track's `AVPlayerItem` fails (the
    /// controller then auto-advances past it, unless music is paused); cleared once a
    /// subsequent track reaches `.readyToPlay` — i.e. on the next genuinely successful start.
    private(set) var playbackErrorMessage: String?

    // MARK: - Internals

    /// Holds the current item and the prepared next one.
    @ObservationIgnored let items: MusicItemQueue
    private var player: AVQueuePlayer { items.player }

    /// A song with its resolved stream. A new server, token or quality limit changes the
    /// stream, so an item prepared before the change no longer matches. The play session is
    /// new on every resolve and does not count.
    struct PreparedTrack: Equatable {
        let ratingKey: String
        let stream: MusicStreamResolver.Stream

        static func == (a: Self, b: Self) -> Bool {
            a.ratingKey == b.ratingKey && a.stream.hasSameSource(as: b.stream)
        }
    }
    @ObservationIgnored private(set) var preparation = NextTrackPreparation<PreparedTrack>()
    @ObservationIgnored private var preparedItemStatus: NSKeyValueObservation?

    @ObservationIgnored private let appModel: AppModel
    @ObservationIgnored private let artworkPipeline: ArtworkPipeline
    @ObservationIgnored private let lifecycle = MusicPlaybackLifecycle()
    @ObservationIgnored private lazy var lifecycleCallbacks = PlaybackLifecycleCallbackSink<MusicPlaybackLifecycle.Generation> { [weak self] generation in
        self?.lifecycle.isCurrent(generation) == true
    }

    /// Shared process-wide authority used by both this controller and the video player.
    @ObservationIgnored let systemMediaSessionCoordinator: SystemMediaSessionCoordinator
    @ObservationIgnored private var mediaLease: SystemMediaSessionCoordinator.Lease?

    /// Audio-session config + interruption / route-change handling, shared with the
    /// video path but configured for music: `.default` mode, and NO pause-on-background
    /// (audio keeps playing when the app loses the foreground).
    @ObservationIgnored lazy var audioSession: AudioSessionCoordinator = {
        let session = AudioSessionCoordinator(player: player, mode: .default, pausesOnBackground: false)
        session.onSystemPause = { [weak self] in self?.pausedBySystem() }
        session.onSystemResume = { [weak self] in self?.resumeAfterInterruption() ?? false }
        // The player's status alone can be wrong just after a song starts (#782).
        session.isPlaying = { [weak self] in
            guard let self else { return false }
            if self.isWaitingForAddress { return self.addressRetry?.state.isPaused == false }
            return self.isPlayerPlaying(was: self.isPlaying)
        }
        return session
    }()

    /// Browse-session identity that produced the current queue. Queue `MediaItem`s carry backend
    /// ids but no explicit origin session, so every transport/queue action verifies this before it
    /// resolves a track through the current `AppModel` (#136).
    @ObservationIgnored private var queueBrowseSessionKey: String?

    /// Timeline/scrobble reporter for the CURRENT track only — recreated on every track
    /// start (it binds to one `MediaItem` at init). The outgoing reporter flushes a final
    /// `.stopped` before being replaced.
    @ObservationIgnored private var reporter: TimelineReporter?

    // Per-track observers, torn down and reinstalled on each track swap.
    @ObservationIgnored private lazy var trackObservers = PlayerObserverBag(player: player)

    // Player-level observers, rebound for each item so every closure captures its generation.
    @ObservationIgnored private lazy var playerObservers = PlayerObserverBag(player: player)

    /// True once the audio session is active and remote commands are registered. Reset by
    /// `stop()` so a later play re-prepares; item/player observers are rebound per track.
    @ObservationIgnored private var sessionPrepared = false

    /// True after the queue finished with repeat off. The player item is parked at its
    /// end, so a plain `play()` would silently do nothing — `togglePlayPause()` checks
    /// this and restarts the queue instead. Cleared by any track start.
    @ObservationIgnored private var atQueueEnd = false

    /// True while music is yielded to a video presentation: paused, remote commands
    /// disabled (so AirPods/system transport drives the video, not us), system Now
    /// Playing left to the video path. Cleared when music playback resumes.
    @ObservationIgnored private var suspendedForVideo = false

    /// Artwork for the current track, cached so play/pause/seek nowPlayingInfo refreshes
    /// don't drop the image while keeping the (async-fetched) artwork best-effort.
    @ObservationIgnored private var currentArtwork: MPMediaItemArtwork?
    /// Where `currentArtwork` came from. `current` cannot tell: queue edits change it first.
    private struct ArtworkSource {
        let image: ArtworkTaskIdentity
        let album: String?
        let session: String?
    }
    @ObservationIgnored private var currentArtworkSource: ArtworkSource?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private let artworkRequestAuthority = PlaybackArtworkRequestAuthority()

    /// How often (seconds) the elapsed-time observer fires.
    @ObservationIgnored private let elapsedIntervalSeconds: Double = 0.5

    /// How often (seconds) the timeline heartbeat fires (matches the video path).
    @ObservationIgnored private let heartbeatIntervalSeconds: Double = 10

    // MARK: - Init

    /// The Plex address the current item streams from (#687). `nil` for Jellyfin and Emby.
    @ObservationIgnored private var trackServerAddress: URL?
    /// Set while a failed track waits for the server's addresses to be tested. It counts only in the
    /// generation it was made for, so a skip, stop or video start ends it.
    @ObservationIgnored private var addressRetry: (generation: MusicPlaybackLifecycle.Generation,
                                                   state: StreamAddressRetry)?
    /// The listener paused, or the system did for a call or disconnected headphones. `isPlaying` can't
    /// tell, because a failed track also stops by itself.
    @ObservationIgnored private var pausedOnPurpose = false
    /// The player's clock belongs to the current song. After a failure the player can be empty.
    private var playerShowsCurrentItem: Bool {
        items.current === player.currentItem && items.current?.status != .failed
    }
    private var currentPlexAddress: URL? { appModel.activeBackend == .plex ? appModel.serverBaseURL : nil }
    private var isWaitingForAddress: Bool { addressRetry.map { lifecycle.isCurrent($0.generation) } ?? false }

    @ObservationIgnored private let addressGate: ServerAddressGate
    /// The listen to continue when Play tries a song again after its server didn't answer. It belongs to
    /// that song, so a video in between doesn't end it.
    @ObservationIgnored private var unansweredListen: (ratingKey: String, reporter: TimelineReporter)?
    private var listenToContinue: TimelineReporter? {
        reporter ?? unansweredListen.flatMap { $0.ratingKey == current?.ratingKey ? $0.reporter : nil }
    }

    @ObservationIgnored private let resolveStream: @MainActor (MediaItem, AppModel) throws -> MusicStreamResolver.Stream

    init(appModel: AppModel,
         artworkPipeline: ArtworkPipeline,
         systemMediaSessionCoordinator: SystemMediaSessionCoordinator = .init(),
         addressGate: ServerAddressGate = .shared,
         items: MusicItemQueue = .init(),
         resolveStream: @escaping @MainActor (MediaItem, AppModel) throws -> MusicStreamResolver.Stream = MusicStreamResolver.stream,
         stopConversion: @escaping @MainActor (MusicPlaySession, AppModel) async -> Void = {
             await MusicStreamResolver.stopConversion($0, appModel: $1)
         }) {
        self.addressGate = addressGate
        self.items = items
        self.resolveStream = resolveStream
        self.appModel = appModel
        self.artworkPipeline = artworkPipeline
        self.systemMediaSessionCoordinator = systemMediaSessionCoordinator
        // Its own task, so a slow server never holds up the player or the next song.
        items.onLeave = { session in Task { await stopConversion(session, appModel) } }
    }

    struct PendingQueueIntent: Equatable {
        fileprivate let id: UUID
        fileprivate let sessionKey: String
    }
    @ObservationIgnored private var pendingQueueIntent: PendingQueueIntent?
    @ObservationIgnored private var queueAdditionIntent: PendingQueueIntent?
}

extension MusicPlayerController {
    /// The currently loaded track, derived from `queue`/`currentIndex`.
    var current: MediaItem? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    /// The track the listener will actually hear when the current one ends — the single
    /// source of truth for any "up next" surface and for the prepared song, sharing its
    /// traversal with `advance(auto:)` so a label can't drift from real playback:
    ///   • repeat-one → the current track (it replays in place; callers should present
    ///     this as "repeating", not "up next")
    ///   • end of `playOrder` + repeat-all → wraps to the first track in play order
    ///   • end of `playOrder` + repeat-off → `nil` (playback stops at the queue end)
    ///   • otherwise → the next entry in `playOrder` (so shuffle names its real traversal)
    var upNextTrack: MediaItem? {
        guard let index = indexAfterTrackEnds, queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    private var indexAfterTrackEnds: Int? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        if repeatMode == .one { return currentIndex }
        guard let pos = currentPlayPosition else { return nil }
        return QueueMutation.nextIndex(after: pos, in: playOrder, wraps: repeatMode == .all)
    }

    /// Duration (seconds) of the current track: the live `AVPlayerItem` duration once
    /// known, falling back to the Plex metadata duration (ms) until then.
    var durationSeconds: Double {
        if let secs = items.current?.duration.seconds, secs.isFinite, secs > 0 {
            return secs
        }
        if let ms = current?.duration { return Double(ms) / 1000 }
        return 0
    }

    /// Reserve queue publication before an asynchronous catalog fetch. New playback,
    /// another fetch, and stop each revoke earlier reservations.
    func beginQueueIntent() -> PendingQueueIntent {
        stopIfBrowseSessionChanged()
        queueAdditionIntent = nil
        let intent = PendingQueueIntent(id: UUID(), sessionKey: appModel.activeBrowseSessionKey)
        pendingQueueIntent = intent
        return intent
    }

    func acceptsQueueIntent(_ intent: PendingQueueIntent) -> Bool {
        pendingQueueIntent == intent && intent.sessionKey == appModel.activeBrowseSessionKey
            && !Task.isCancelled
    }

    /// Concurrent Play Next and Add to Queue requests belong to the same queue,
    /// even when the first result starts playback from idle.
    func beginQueueAddition() -> PendingQueueIntent {
        stopIfBrowseSessionChanged()
        if let queueAdditionIntent { return queueAdditionIntent }
        let intent = PendingQueueIntent(id: UUID(), sessionKey: appModel.activeBrowseSessionKey)
        queueAdditionIntent = intent
        return intent
    }

    func acceptsQueueAddition(_ intent: PendingQueueIntent) -> Bool {
        queueAdditionIntent == intent && intent.sessionKey == appModel.activeBrowseSessionKey
            && !Task.isCancelled
    }

    func playFetchedTracks(_ tracks: [MediaItem], shuffled: Bool,
                           intent: PendingQueueIntent) {
        guard acceptsQueueIntent(intent) else { return }
        if shuffled { playAlbumShuffled(tracks: tracks) }
        else { play(tracks: tracks, startingAt: 0) }
    }

    /// Search and Recently Played both receive Plex rows without playable parts.
    /// Keep the tapped song and the user's latest playback intent across the fetch.
    func playSong(_ tapped: MediaItem, in tracks: [MediaItem]) async -> String? {
        let selection = MusicTrackSelection.queue(tracks, from: tapped)
        guard appModel.activeBackend == .plex else {
            play(tracks: selection.tracks, startingAt: selection.startingAt)
            return nil
        }
        let intent = beginQueueIntent()
        do {
            let service = try PlexBrowseService(appModel: appModel)
            let keys = selection.tracks.map(\.ratingKey).joined(separator: ",")
            let metadata = try await service.metadataItems(ratingKeys: keys)
            guard acceptsQueueIntent(intent) else { return nil }
            guard let full = selection.hydrated(with: metadata) else { return "Couldn’t load that song." }
            play(tracks: full.tracks, startingAt: full.startingAt)
        } catch {
            guard acceptsQueueIntent(intent) else { return nil }
            AppDiagnostics.record(.music, "music.song_play_failed", fields: [
                "error": .error(error),
                "candidate_count": .int(selection.tracks.count),
            ])
            return friendlyMessage(error)
        }
        return nil
    }

    /// The artist UI and integration tests share this provider-to-queue boundary.
    /// Capture authority before suspension, including when the provider ignores cancellation.
    func playDiscography(artist: MediaItem, shuffled: Bool,
                         provider: any MusicProvider) async -> String? {
        let intent = beginQueueIntent()
        do {
            let tracks = try await provider.discographyTracks(artist: artist)
            guard acceptsQueueIntent(intent) else { return nil }
            guard !tracks.isEmpty else { return "No tracks to play." }
            playFetchedTracks(tracks, shuffled: shuffled, intent: intent)
        } catch {
            guard acceptsQueueIntent(intent) else { return nil }
            return friendlyMessage(error)
        }
        return nil
    }

    // MARK: - Public API

    /// Replace the queue with `tracks` (display order) and start playing the track at
    /// `index`. Respects the current shuffle flag: when shuffle is on, the chosen track
    /// plays first and the rest follow in a fresh random order.
    func play(tracks: [MediaItem], startingAt index: Int) {
        guard tracks.indices.contains(index) else { return }
        queueAdditionIntent = nil
        startQueue(tracks: tracks, startingAt: index)
    }

    private func startQueue(tracks: [MediaItem], startingAt index: Int) {
        pendingQueueIntent = nil
        // The prepared track belongs to the old queue, and so does catching up.
        if queueBrowseSessionKey == appModel.activeBrowseSessionKey { catchUpWithPlayer() }
        if items.hasMovedOn { reportTrackPlayedThrough() }
        discardPreparedTrack()
        lifecycle.advance()
        queueBrowseSessionKey = appModel.activeBrowseSessionKey
        queue = tracks
        rebuildPlayOrder(currentFirst: index)
        startTrack(at: index)
    }

    /// Enable shuffle, then play `tracks` starting from a random one — the "shuffle
    /// album" affordance.
    func playAlbumShuffled(tracks: [MediaItem]) {
        guard !tracks.isEmpty else { return }
        shuffleEnabled = true
        play(tracks: tracks, startingAt: Int.random(in: tracks.indices))
    }

    /// Toggle between playing and paused. No-op when nothing is loaded. After the queue
    /// has finished (repeat off), play restarts the queue from the top — the parked
    /// at-end item can't resume with a plain `play()`.
    func togglePlayPause() {
        guard ensureCurrentQueueSession() else { return }
        if isPlaying { audioSession.cancelInterruptionResume() }
        if isWaitingForAddress {
            setWaitPaused(isPlaying)
            return
        }
        if atQueueEnd {
            if let firstIdx = playOrder.first { startTrack(at: firstIdx) }
            return
        }
        // A failed item can't play again, and a track whose server didn't answer has none. Load it anew.
        if !isPlaying, items.current == nil || items.current?.status == .failed, let currentIndex {
            startTrack(at: currentIndex, resumingAt: elapsedSeconds, continuing: listenToContinue)
            return
        }
        guard player.currentItem != nil else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            pausedOnPurpose = true
        } else {
            if suspendedForVideo { reclaimFromVideo() }
            pausedOnPurpose = false
            player.play()
            isPlaying = true
        }
        discardPreparedTrackIfStale()
        updateNowPlayingPlaybackState()
    }

    private func setWaitPaused(_ paused: Bool) {
        isPlaying = !paused
        pausedOnPurpose = paused
        addressRetry?.state.setPaused(paused)
        updateNowPlayingPlaybackState()
    }

    /// Disconnected headphones or a call. A failed song that is waiting must not start by itself.
    private func pausedBySystem() {
        pausedOnPurpose = true
        if isWaitingForAddress { setWaitPaused(true) }
    }

    /// The call ended. Returns false when the player can simply play on.
    private func resumeAfterInterruption() -> Bool {
        pausedOnPurpose = false
        if isWaitingForAddress {
            setWaitPaused(false)
            return true
        }
        guard items.current == nil || items.current?.status == .failed, let currentIndex else { return false }
        startTrack(at: currentIndex, resumingAt: elapsedSeconds, continuing: listenToContinue)
        return true
    }

    /// Yield to a video presentation: pause music AND detach from the system transport
    /// (otherwise an AirPods tap during the movie would resume music underneath it).
    /// Call before launching any fullscreen video player.
    func pauseForVideo() {
        // A first song or album may still be loading even when there is no current
        // item. Its completion must not claim the audio session back from video.
        pendingQueueIntent = nil
        queueAdditionIntent = nil
        // Pause first, so the player cannot move on to the prepared track after the checks.
        if isPlaying { player.pause() }
        guard ensureCurrentQueueSession() else { return }
        // The player can be empty while a song waits for its server, or after its server didn't answer.
        guard sessionPrepared, current != nil else { return }
        lifecycle.advance()
        removeTrackObservers()
        removePlayerObservers()
        audioSession.removeObservers()
        // Catching up can start another song when the last one failed.
        player.pause()
        isPlaying = false
        suspendedForVideo = true
        discardPreparedTrack()
        updateNowPlayingPlaybackState()
    }

    /// Undo `pauseForVideo()`: reactivate the music audio session (idempotent),
    /// re-enable our remote commands, and rebuild the system Now Playing card the
    /// video path may have cleared.
    private func reclaimFromVideo(rebindObservers: Bool = true) {
        suspendedForVideo = false
        audioSession.activate()
        if rebindObservers {
            let generation = lifecycle.advance()
            audioSession.installObservers(isCurrent: { [weak self] in
                self?.lifecycleCallbacks.accepts(.musicAudioSession, generation: generation) == true
            })
            installPlayerObservers(generation: generation)
            if let playerItem = items.current {
                installTrackObservers(for: playerItem, generation: generation)
            }
        }
        if mediaLease?.isCurrent != true {
            mediaLease?.release()
            mediaLease = systemMediaSessionCoordinator.acquire(owner: .music,
                                                                commands: remoteCommandConfiguration())
        }
        if let track = current { updateNowPlayingInfo(for: track) }
    }

    /// Advance to the next track in the traversal order. A manual next at the end of the
    /// queue wraps to the start regardless of repeat mode (the user asked explicitly);
    /// only the AUTO advance at play-to-end honors `.off` by stopping.
    func next() {
        guard ensureCurrentQueueSession(), currentIndex != nil else { return }
        pendingQueueIntent = nil
        advance(auto: false)
    }

    /// Restart the current track if more than 3 seconds in; otherwise go to the previous
    /// track in the traversal order (or restart when already at the first).
    func previous() {
        guard ensureCurrentQueueSession() else { return }
        guard currentIndex != nil else { return }
        if elapsedSeconds > 3 {
            seek(to: 0)
            return
        }
        guard let pos = currentPlayPosition, pos > 0 else {
            seek(to: 0)
            return
        }
        pendingQueueIntent = nil
        startTrack(at: playOrder[pos - 1])
    }

    var scrubGeneration: MusicPlaybackLifecycle.Generation { lifecycle.current }

    /// Seek the current track to `seconds`. Zero tolerance so the scrubber lands exactly
    /// where the user dropped it; `elapsedSeconds` updates eagerly so the UI doesn't snap
    /// back while the seek completes.
    func seek(to seconds: Double, ifCurrent generation: MusicPlaybackLifecycle.Generation? = nil) {
        guard seconds.isFinite, ensureCurrentQueueSession(), current != nil else { return }
        // After the session check, which can move on to the next song.
        if let generation, !lifecycle.isCurrent(generation) { return }
        let duration = durationSeconds
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        if isWaitingForAddress {
            // The player may already hold the next song.
            addressRetry?.state.seek(to: clamped)
        } else {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
        elapsedSeconds = clamped
        discardPreparedTrackIfStale()
        updateNowPlayingPlaybackState()
    }

    /// Toggle shuffle. The current track keeps playing; only the UPCOMING traversal is
    /// reshuffled (current first), and turning shuffle off restores queue order.
    func toggleShuffle() {
        guard ensureCurrentQueueSession() else { return }
        shuffleEnabled.toggle()
        rebuildPlayOrder(currentFirst: currentIndex ?? 0)
        discardPreparedTrackIfStale()
    }

    /// Cycle off → all → one → off.
    func cycleRepeatMode() {
        guard ensureCurrentQueueSession() else { return }
        repeatMode = repeatMode.next
        discardPreparedTrackIfStale()
    }

    /// Play a specific queue row (tapped in the NowPlaying queue list). With shuffle on,
    /// the upcoming order is re-randomized from the chosen track.
    func jump(to index: Int) {
        guard ensureCurrentQueueSession() else { return }
        guard queue.indices.contains(index) else { return }
        // Choosing a row supersedes an earlier catalog play request. Pending
        // additions still belong to this queue.
        pendingQueueIntent = nil
        rebuildPlayOrder(currentFirst: index)
        startTrack(at: index)
    }

    // MARK: - Queue mutation (#17 Phase 4)

    // The index bookkeeping lives in PMSKit's pure `QueueMutation` helpers
    // (unit-tested there); this section only snapshots state in, applies the
    // result, and performs whatever playback side effect the math dictates.

    /// "Play Next": insert `tracks` immediately after the current track in both
    /// display and traversal order. With nothing loaded this just starts playing
    /// them (matching the system-music expectation).
    func playNext(_ tracks: [MediaItem]) {
        guard !tracks.isEmpty else { return }
        guard ensureCurrentQueueSession(), current != nil else {
            startQueue(tracks: tracks, startingAt: 0)
            return
        }
        apply(QueueMutation.playNext(tracks, in: mutationState))
        discardPreparedTrackIfStale()
    }

    /// "Add to Queue": append `tracks` to the END of the queue and of the
    /// traversal — even under shuffle, deliberately (dead-simple semantics,
    /// MUSIC-DESIGN §4.3). Starts playback when nothing is loaded.
    func addToQueue(_ tracks: [MediaItem]) {
        guard !tracks.isEmpty else { return }
        guard ensureCurrentQueueSession(), current != nil else {
            startQueue(tracks: tracks, startingAt: 0)
            return
        }
        apply(QueueMutation.addToQueue(tracks, in: mutationState))
        discardPreparedTrackIfStale()
    }

    /// Remove the queue row at `queueIndex` (display order). Removing the
    /// playing track advances to its traversal successor (no wrap — mirrors the
    /// failure-advance rule); removing it with nothing upcoming stops playback
    /// but keeps the remaining queue visible.
    func remove(at queueIndex: Int) {
        guard ensureCurrentQueueSession() else { return }
        let (state, effect) = QueueMutation.remove(at: queueIndex, from: mutationState)
        switch effect {
        case .none:
            apply(state)
            discardPreparedTrackIfStale()
        case .playTrack(let nextIndex):
            apply(state)
            startTrack(at: nextIndex)
        case .stopPlayback:
            if state.queue.isEmpty {
                stop()
            } else {
                haltPlaybackKeepingQueue()
                apply(state)
            }
        }
    }

    /// A move cannot put a song into played history or displace the playing row.
    /// Recheck when the menu action fires in case playback advanced while it was open.
    func canMoveUpcoming(at position: Int, by step: Int) -> Bool {
        let current = currentPlayPosition ?? -1
        return (step == -1 || step == 1) && playOrder.indices.contains(position)
            && position > current && position + step > current
            && playOrder.indices.contains(position + step)
    }

    func moveUpcoming(at position: Int, by step: Int) {
        guard ensureCurrentQueueSession(), canMoveUpcoming(at: position, by: step) else { return }
        if shuffleEnabled {
            playOrder.swapAt(position, position + step)
        } else {
            queue.swapAt(position, position + step)
        }
        discardPreparedTrackIfStale()
    }

    /// "Clear queue": drop everything except the current track.
    func clearUpcoming() {
        guard ensureCurrentQueueSession() else { return }
        queueAdditionIntent = nil
        guard !queue.isEmpty else { return }
        apply(QueueMutation.clearUpcoming(in: mutationState))
        discardPreparedTrackIfStale()
    }

    /// Snapshot of the bookkeeping for the pure mutation helpers.
    private var mutationState: QueueMutation.State<MediaItem> {
        .init(queue: queue, playOrder: playOrder, currentIndex: currentIndex)
    }

    /// Write a mutated snapshot back into the observable state.
    private func apply(_ state: QueueMutation.State<MediaItem>) {
        queue = state.queue
        playOrder = state.playOrder
        currentIndex = state.currentIndex
    }

    /// Silence playback WITHOUT the full `stop()` teardown: used when the
    /// playing track is removed and nothing follows it — the rest of the queue
    /// stays visible so the user can tap another row (which goes through
    /// `jump(to:)`/`startTrack` and re-stands everything up).
    private func haltPlaybackKeepingQueue() {
        lifecycle.advance()
        flushReporter()
        removeTrackObservers()
        removePlayerObservers()
        audioSession.removeObservers()
        player.pause()
        unloadItems()
        isPlaying = false
        elapsedSeconds = 0
        currentArtwork = nil
        atQueueEnd = false
        mediaLease?.clearNowPlaying()
    }

    /// Clear playback when the active browse session no longer matches the session that produced
    /// the queue. Called both from RootView/ContentView on session changes and defensively before
    /// transport actions, so a stale queue can never later resolve ids against a different server.
    func stopIfBrowseSessionChanged() {
        let session = appModel.activeBrowseSessionKey
        // A first fetch can outlive a switch away and back before a queue exists.
        if pendingQueueIntent?.sessionKey != session { pendingQueueIntent = nil }
        if queueAdditionIntent?.sessionKey != session { queueAdditionIntent = nil }
        guard let queueBrowseSessionKey, queueBrowseSessionKey != session else { return }
        NSLog("MusicPlayerController: clearing music queue for browse session change")
        stop()
    }

    /// The first step of every transport and queue action: refuse a queue from another
    /// session, then act on the track that is really playing.
    private func ensureCurrentQueueSession() -> Bool {
        guard isQueueSessionCurrent() else { return false }
        catchUpWithPlayer()
        return true
    }

    private func isQueueSessionCurrent() -> Bool {
        guard let queueBrowseSessionKey else { return true }
        guard queueBrowseSessionKey == appModel.activeBrowseSessionKey else {
            NSLog("MusicPlayerController: refusing stale music queue action after browse session change")
            stop()
            return false
        }
        return true
    }

    /// Tear down playback entirely: final `.stopped` report, all observers and remote-
    /// command targets removed, the player emptied, the audio session released (notifying
    /// other audio apps), and the queue cleared.
    func stop() {
        pendingQueueIntent = nil
        queueAdditionIntent = nil
        lifecycle.advance()
        // No catching up here: a new reporter could belong to a server just switched to.
        flushReporter()
        removeTrackObservers()
        player.pause()
        unloadItems()
        // Session-level teardown only when first play actually prepared it; stopping a
        // never-started controller shouldn't deactivate an audio session it never owned.
        if sessionPrepared {
            removePlayerObservers()
            audioSession.removeObservers()
            audioSession.deactivate()
        }
        artworkTask?.cancel()
        artworkTask = nil
        artworkRequestAuthority.invalidate()
        mediaLease?.clearNowPlaying()
        mediaLease?.release()
        mediaLease = nil
        currentArtwork = nil
        queueBrowseSessionKey = nil
        queue = []
        playOrder = []
        currentIndex = nil
        isPlaying = false
        elapsedSeconds = 0
        playbackErrorMessage = nil
        sessionPrepared = false
        atQueueEnd = false
        suspendedForVideo = false
    }

    // MARK: - Traversal

    /// Rebuild `playOrder` for the current queue. Unshuffled → identity. Shuffled →
    /// `first` (the playing/starting track) leads, the rest follow in random order.
    private func rebuildPlayOrder(currentFirst first: Int) {
        guard !queue.isEmpty else {
            playOrder = []
            return
        }
        if shuffleEnabled {
            let lead = queue.indices.contains(first) ? first : 0
            playOrder = [lead] + queue.indices.filter { $0 != lead }.shuffled()
        } else {
            playOrder = Array(queue.indices)
        }
    }

    /// Move to the next track in `playOrder`. `auto` distinguishes a play-to-end advance
    /// (honors `repeatMode == .off` by stopping at the queue end) from a user-initiated
    /// `next()` (always wraps). `wrapOnEnd` is forced off for failure-driven advances so
    /// a queue where every track fails can't loop forever.
    private func advance(auto: Bool, wrapOnEnd: Bool = true) {
        guard isQueueSessionCurrent() else { return }
        guard let pos = currentPlayPosition else { return }
        if let index = QueueMutation.nextIndex(after: pos, in: playOrder,
                                               wraps: wrapOnEnd && (!auto || repeatMode == .all)) {
            startTrack(at: index)
        } else {
            finishQueue()
        }
    }

    /// End of queue with repeat off: stop playing but keep the queue (and the last track
    /// as `current`) visible so the user can replay or pick another row.
    private func finishQueue() {
        lifecycle.advance()
        flushReporter()
        removeTrackObservers()
        removePlayerObservers()
        audioSession.removeObservers()
        player.pause()
        discardPreparedTrack()
        items.endCurrentConversion()
        isPlaying = false
        atQueueEnd = true
        updateNowPlayingPlaybackState()
    }

    // MARK: - Track loading

    /// Load and play `queue[index]`: flush the outgoing track's reporter, build the
    /// direct-play stream URL, swap the player item, and stand up the per-track reporter
    /// + observers. First call also activates the audio session, installs the player-
    /// level observers, and registers the remote commands.
    ///
    /// `continuing` is the reporter of the same track when it is loaded again, so that one listen is
    /// not counted twice.
    private func startTrack(at index: Int, resumingAt position: Double = 0, paused: Bool = false,
                            continuing previousReporter: TimelineReporter? = nil) {
        guard isQueueSessionCurrent() else { return }
        guard queue.indices.contains(index) else { return }
        let track = queue[index]

        // Resolve the backend-specific stream BEFORE tearing anything down: a bad target
        // track must not silence the one that's already playing.
        let stream: MusicStreamResolver.Stream
        do {
            stream = try resolveStream(track, appModel)
        } catch MusicStreamResolver.ResolveError.notConnected {
            // No server: surface it but DON'T advance — no track would play.
            playbackErrorMessage = "Not connected to a server."
            return
        } catch {
            // No playable file on this track: surface it and skip forward (mirrors
            // handleTrackFailure) instead of stranding the queue on a dead row.
            currentIndex = index
            trackServerAddress = currentPlexAddress
            let message = "\u{201C}\(track.title)\u{201D} has no playable file."
            guard !paused else {
                if let previousReporter { unansweredListen = (track.ratingKey, previousReporter) }
                stayOnFailedTrack(message)
                return
            }
            playbackErrorMessage = message + " Skipping."
            advance(auto: true, wrapOnEnd: false)
            return
        }

        if suspendedForVideo { reclaimFromVideo(rebindObservers: false) }

        guard addressGate.isReady(stream.url) else {
            waitForServer(track, at: index, stream: stream, position: position, paused: paused,
                          continuing: previousReporter)
            return
        }

        // The prepared item may be this very song (Next near the end, or a play-to-end the
        // player has not acted on yet). It is buffered already, so use it.
        let isPrepared = preparation.prepared == PreparedTrack(ratingKey: track.ratingKey, stream: stream)
        pausedOnPurpose = paused
        begin(track, at: index, item: isPrepared ? items.usableNext : nil, stream: stream, resume: !paused,
              position: position, continuing: previousReporter)
    }

    /// Make `track` current, but load nothing until its server's address is checked, because the player
    /// loads a stream by itself. This waits the way a failed track waits for another address, so a pause,
    /// scrub or queue edit counts, and a skip, stop or video start ends it.
    private func waitForServer(_ track: MediaItem, at index: Int, stream: MusicStreamResolver.Stream,
                               position: Double, paused: Bool, continuing previousReporter: TimelineReporter?) {
        trackServerAddress = stream.plexServer ?? currentPlexAddress
        let generation = lifecycle.advance()
        flushReporter()
        reporter = nil
        removeTrackObservers()
        removePlayerObservers()
        audioSession.reinstallObservers(isCurrent: { [weak self] in
            self?.lifecycleCallbacks.accepts(.musicAudioSession, generation: generation) == true
        })
        player.pause()
        unloadItems()
        atQueueEnd = false
        currentIndex = index
        elapsedSeconds = position > 1 ? position : 0
        prepareSessionIfNeeded()
        addressRetry = (generation, StreamAddressRetry(seconds: position, isPaused: paused))
        isPlaying = !paused
        pausedOnPurpose = paused
        updateArtwork(for: track)
        updateNowPlayingInfo(for: track)

        let address = currentPlexAddress
        Task { [weak self, addressGate] in
            var isReady = (try? await addressGate.check(stream.url)) != nil
            if !isReady, address != nil {
                // A Plex server may have moved to another of its addresses.
                await self?.appModel.onPlexConnectionFailed?()
                isReady = self?.currentPlexAddress != address
            }
            self?.finishServerWait(generation, isReady: isReady, continuing: previousReporter)
        }
    }

    private func finishServerWait(_ generation: MusicPlaybackLifecycle.Generation, isReady: Bool,
                                  continuing previousReporter: TimelineReporter?) {
        guard let wait = addressRetry, wait.generation == generation else { return }
        addressRetry = nil
        // The queue can have changed during the wait, so use the track's index as it is now.
        guard lifecycle.isCurrent(generation), isQueueSessionCurrent(), let currentIndex else { return }
        if isReady {
            startTrack(at: currentIndex, resumingAt: wait.state.seconds, paused: wait.state.isPaused,
                       continuing: previousReporter)
        } else {
            // The other tracks are on the same server, so stay here. Play tries again.
            if let previousReporter, let current { unansweredListen = (current.ratingKey, previousReporter) }
            playbackErrorMessage = "Couldn't reach the server."
            isPlaying = false
            updateNowPlayingPlaybackState()
        }
    }

    /// Make `track` current. `item` is the prepared item when there is one, possibly already
    /// playing. `resume` is false when the player moved on by itself, because it keeps its own
    /// state then and a pause that arrived in between is not undone, and when a paused track is
    /// loaded again.
    private func begin(_ track: MediaItem, at index: Int, item: AVPlayerItem?,
                       stream: MusicStreamResolver.Stream, resume: Bool,
                       position: Double = 0, continuing previousReporter: TimelineReporter? = nil) {
        trackServerAddress = stream.plexServer ?? currentPlexAddress
        // Item replacement is a new callback authority. Advance before teardown so work
        // already queued by the outgoing item cannot mutate the incoming one.
        let generation = lifecycle.advance()

        // Final flush for the outgoing track before its reporter is replaced.
        flushReporter()
        removeTrackObservers()
        removePlayerObservers()
        audioSession.reinstallObservers(isCurrent: { [weak self] in
            self?.lifecycleCallbacks.accepts(.musicAudioSession, generation: generation) == true
        })

        atQueueEnd = false
        currentIndex = index
        elapsedSeconds = position > 1 ? position : 0

        let playerItem = item ?? makeItem(stream)
        if position > 1 {
            // No completion handler: AVFoundation rejects one on an item that is not ready yet.
            playerItem.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        }

        reporter = makeReporter(for: track)
        if let previousReporter { reporter?.continueListen(from: previousReporter) }
        unansweredListen = nil

        prepareSessionIfNeeded()
        installTrackObservers(for: playerItem, generation: generation)
        preparedItemStatus = nil
        preparation.reset()
        if item == nil { items.load(playerItem, session: stream.playSession) } else { items.promoteNext() }
        // Install player-level observation only after replacement; otherwise the outgoing
        // player's final paused transition can be mistaken for state of the incoming reporter.
        installPlayerObservers(generation: generation)
        if resume { player.play() }
        isPlaying = resume || isPlayerPlaying(was: true)

        AppDiagnostics.record(.music, "music.track_started", fields: [
            "prepared": .bool(item != nil),
            "automatic": .bool(!resume),
        ])
        updateArtwork(for: track)
        updateNowPlayingInfo(for: track)
        // A prepared item is usually ready before its observer exists.
        if item != nil, playerItem.status != .unknown {
            handleItemStatus(playerItem)
            // Its start is not a play/pause change either, so nothing else would report it
            // before the next heartbeat.
            if playerItem.status == .readyToPlay {
                reporter?.report(state: isPlaying ? .playing : .paused, force: true)
            }
        }
    }

    private func makeItem(_ stream: MusicStreamResolver.Stream) -> AVPlayerItem {
        // Auth rides in the asset header for MediaBrowser (token not in URL); Plex bakes
        // its token into the URL and needs no header (see MusicStreamResolver).
        let assetOptions: [String: Any]? = stream.headers.isEmpty
            ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": stream.headers]
        return AVPlayerItem(asset: AVURLAsset(url: stream.url, options: assetOptions))
    }

    // MARK: - Preparing the next track

    /// Seconds left in the current track, or `nil` while its length is unknown.
    private var remainingSeconds: Double? {
        let duration = durationSeconds
        return duration > 0 ? max(0, duration - elapsedSeconds) : nil
    }

    private var isCurrentTrackLoaded: Bool {
        let end = items.current?.loadedTimeRanges.lazy.map { $0.timeRangeValue.end.seconds }.max()
        return NextTrackPreparation<PreparedTrack>.isLoaded(bufferedEnd: end, duration: durationSeconds)
    }

    private var preparationActivity: NextTrackPreparation<PreparedTrack>.Activity {
        guard isPlaying, !suspendedForVideo, !atQueueEnd else { return .paused }
        return player.timeControlStatus == .playing ? .playing : .stalled
    }

    /// What would start at the end of this track. Repeat one replays the current item, so it
    /// needs no second one.
    private func trackWorthPreparing() -> PreparedTrack? {
        guard repeatMode != .one, let track = upNextTrack,
              queueBrowseSessionKey == appModel.activeBrowseSessionKey,
              let stream = try? resolveStream(track, appModel) else { return nil }
        return PreparedTrack(ratingKey: track.ratingKey, stream: stream)
    }

    /// Called on each tick. Queue changes only discard, so a burst of them near the end
    /// starts at most one new load per tick.
    private func updatePreparation() {
        guard !isWaitingForAddress else { return }
        discardPreparedTrackIfStale()
        guard let track = preparation.trackToPrepare(remaining: remainingSeconds,
                                                     activity: preparationActivity,
                                                     currentIsLoaded: isCurrentTrackLoaded,
                                                     next: trackWorthPreparing) else { return }
        guard addressGate.isReady(track.stream.url) else {
            // A later tick prepares it. Until then all ticks share one question.
            Task { [addressGate] in try? await addressGate.check(track.stream.url) }
            return
        }
        let item = makeItem(track.stream)
        items.prepare(item, session: track.stream.playSession)
        guard items.next === item else { return }
        preparation.didPrepare(track)
        preparedItemStatus = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard item.status == .failed, self.items.next === item,
                      !self.items.hasMovedOn else { return }
                // The normal start loads it again, reports the error and skips it.
                self.preparation.didFail()
                self.preparedItemStatus = nil
                self.items.discardNext()
            }
        }
    }

    private func discardPreparedTrackIfStale() {
        if preparation.shouldDiscard(remaining: remainingSeconds, activity: preparationActivity,
                                     next: trackWorthPreparing) {
            discardPreparedTrack()
        }
    }

    private func discardPreparedTrack() {
        preparedItemStatus = nil
        preparation.didDiscard()
        items.discardNext()
    }

    private func unloadItems() {
        preparedItemStatus = nil
        preparation.reset()
        items.clear()
    }

    /// The player starts the prepared track by itself. Bring the queue position, reports and
    /// observers in line with it. Every transport and queue action does this first, so none
    /// of them acts on a track that has already ended.
    @discardableResult
    private func catchUpWithPlayer() -> Bool {
        // A failed song waits for its server's addresses, so the listener is still on it.
        guard !isWaitingForAddress, items.hasMovedOn, let prepared = preparation.prepared else { return false }
        if items.current?.status == .failed {
            // It broke off instead of ending. Failures advance by their own rule.
            handleTrackFailure(items.current?.error)
            return true
        }
        reportTrackPlayedThrough()
        guard let index = indexAfterTrackEnds, queue[index].ratingKey == prepared.ratingKey,
              prepared.stream.plexServer == nil || prepared.stream.plexServer == appModel.serverBaseURL else {
            // Queue edits discard a stale item at once, so this needs the player to move on
            // during the edit itself, or just after the server moved to another address.
            discardPreparedTrack()
            if let index = indexAfterTrackEnds { startTrack(at: index) } else { finishQueue() }
            return true
        }
        begin(queue[index], at: index, item: items.next, stream: prepared.stream, resume: false)
        return true
    }

    /// Final `.stopped` for the current track.
    private func flushReporter() {
        if items.hasMovedOn { reportTrackPlayedThrough() }
        if playerShowsCurrentItem {
            reporter?.report(state: .stopped, force: true)
        } else {
            reporter?.report(state: .stopped, force: true, positionMs: Int(elapsedSeconds * 1000),
                             durationMs: Int(durationSeconds * 1000))
        }
        reporter = nil
    }

    /// Final reports for a track the player has already left. Its position has to be given:
    /// the player's own clock now belongs to the next track.
    private func reportTrackPlayedThrough() {
        let failed = items.current?.status == .failed
        let durationMs = Int(durationSeconds * 1000)
        if !failed { reporter?.scrobble(trigger: .playedToEnd) }
        reporter?.report(state: .stopped, force: true,
                         positionMs: failed ? Int(elapsedSeconds * 1000) : durationMs,
                         durationMs: durationMs)
        reporter = nil
    }

    /// Timeline/scrobble reporting uses the Plex PMS `/:/timeline` + scrobble endpoints,
    /// so it is created only for Plex. MediaBrowser (Jellyfin/Emby) music progress
    /// reporting is a later refinement; until then those tracks simply don't scrobble.
    private func makeReporter(for track: MediaItem) -> TimelineReporter? {
        guard appModel.activeBackend == .plex,
              let server = appModel.serverBaseURL, let token = appModel.serverToken else { return nil }
        return TimelineReporter(item: track,
                                server: server,
                                token: token,
                                identity: appModel.identity,
                                client: appModel.client,
                                player: player)
    }

    /// One-time (per controller life) session prep: activate the music-mode audio session and
    /// hook up system remote commands. Generation-bound observers are installed per track.
    private func prepareSessionIfNeeded() {
        guard !sessionPrepared else { return }
        sessionPrepared = true
        audioSession.activate()
        mediaLease = systemMediaSessionCoordinator.acquire(owner: .music,
                                                            commands: remoteCommandConfiguration())
    }

    // MARK: - Observers

    /// Per-track observers: item status (readiness gate / failure) and play-to-end.
    private func installTrackObservers(for playerItem: AVPlayerItem,
                                       generation: MusicPlaybackLifecycle.Generation) {
        // Item status, observed for the item's whole lifetime (mirrors PlaybackController
        // P4 #8): `.readyToPlay` opens the timeline readiness gate and clears any stale
        // error; `.failed` surfaces a message and auto-advances past the bad track.
        trackObservers.store(playerItem.observe(\.status, options: [.new]) { [weak self] pItem, _ in
            guard let self else { return }
            Task { @MainActor in
                // Ignore stale callbacks from an item we've already swapped out.
                guard self.lifecycle.isCurrent(generation),
                      pItem === self.items.current else { return }
                self.handleItemStatus(pItem)
            }
        })

        // Natural end of track: scrobble, then advance per the repeat mode.
        trackObservers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self, weak playerItem] _ in
            Task { @MainActor in
                guard let self,
                      self.lifecycle.isCurrent(generation),
                      let endedItem = playerItem,
                      endedItem === self.items.current else { return }
                self.handleTrackEnded()
            }
        })
    }

    private func handleItemStatus(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay:
            // Gate timeline/scrobble heartbeats until a real duration exists
            // (P8 #11), and clear the error surface — this is a successful start.
            let durSecs = item.duration.seconds
            if durSecs.isFinite && durSecs > 0 {
                reporter?.isReadyForReporting = true
            }
            playbackErrorMessage = nil
            // The live duration is now known; refresh the system Now Playing.
            if let track = current { updateNowPlayingInfo(for: track) }
        case .failed:
            handleTrackFailure(item.error)
        default:
            break
        }
    }

    /// Generation-bound player observers: the 0.5s elapsed-time tick, the 10s timeline
    /// heartbeat + near-end scrobble, and the play/pause state mirror.
    private func installPlayerObservers(generation: MusicPlaybackLifecycle.Generation) {
        let elapsedInterval = CMTime(seconds: elapsedIntervalSeconds, preferredTimescale: 600)
        playerObservers.storeTimeObserver(player.addPeriodicTimeObserver(forInterval: elapsedInterval,
                                                                         queue: .main) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor in
                guard let self, self.lifecycleCallbacks.accepts(.musicTick, generation: generation),
                      seconds.isFinite, !self.catchUpWithPlayer(),
                      !self.isWaitingForAddress, self.playerShowsCurrentItem else { return }
                self.elapsedSeconds = seconds
                self.updatePreparation()
            }
        })

        let heartbeatInterval = CMTime(seconds: heartbeatIntervalSeconds, preferredTimescale: 1)
        playerObservers.storeTimeObserver(player.addPeriodicTimeObserver(forInterval: heartbeatInterval,
                                                                         queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.lifecycleCallbacks.accepts(.musicTick, generation: generation) else { return }
                guard self.ensureCurrentQueueSession(), !self.isWaitingForAddress,
                      self.playerShowsCurrentItem else { return }
                let state: TimelineRequest.State =
                    self.isPlayerPlaying(was: true) ? .playing : .paused
                self.reporter?.report(state: state, force: false)
                // Progress-based scrobble (P9 #11): mark played once past ~90%, with
                // didPlayToEnd as the backstop.
                self.reporter?.scrobbleIfNearEnd()
            }
        })

        // The player started the prepared track by itself.
        playerObservers.store(player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.lifecycle.isCurrent(generation) else { return }
                self.catchUpWithPlayer()
            }
        })

        // Both can change alone, so a pause may show up in only one of them.
        playerObservers.store(player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.mirrorPlayerState(generation: generation) }
        })
        playerObservers.store(player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.mirrorPlayerState(generation: generation) }
        })
    }

    /// Whether music plays, given what `isPlaying` says now. Just after `play()` on a new item,
    /// `timeControlStatus` can say paused for some milliseconds while `rate` stays 1 and the song
    /// starts anyway (#782). At the end of an item, and maybe on a pause, `rate` drops first. So
    /// only both together end playing, and only `rate` starts it.
    nonisolated static func isPlaying(was wasPlaying: Bool, status: AVPlayer.TimeControlStatus, rate: Float) -> Bool {
        rate != 0 || (wasPlaying && status != .paused)
    }

    private func isPlayerPlaying(was wasPlaying: Bool) -> Bool {
        Self.isPlaying(was: wasPlaying, status: player.timeControlStatus, rate: player.rate)
    }

    /// Mirror play/pause into observable state, report the flip to PMS, and keep the system Now
    /// Playing rate in sync (covers remote-initiated changes too). This reads the player as it is
    /// now: the pause that triggered it may be over, for example when a song repeats.
    private func mirrorPlayerState(generation: MusicPlaybackLifecycle.Generation) {
        guard lifecycleCallbacks.accepts(.musicStatus, generation: generation),
              !catchUpWithPlayer(), !isWaitingForAddress else { return }
        let playing = isPlayerPlaying(was: isPlaying)
        guard playing != isPlaying else { return }
        isPlaying = playing
        reporter?.report(state: playing ? .playing : .paused, force: true)
        discardPreparedTrackIfStale()
        updateNowPlayingPlaybackState()
    }

    private func removeTrackObservers() {
        trackObservers.reset()
    }

    private func removePlayerObservers() {
        playerObservers.reset()
    }

    // MARK: - End / failure handling

    /// Play-to-end: `.one` replays the same track with a new reporter. Plex seeks to zero in
    /// the same item, Jellyfin and Emby load it again under a new play session. Otherwise
    /// scrobble and auto-advance (`.all` wraps at the queue end, `.off` stops there with the
    /// queue kept visible).
    private func handleTrackEnded() {
        guard isQueueSessionCurrent(), !catchUpWithPlayer(), !isWaitingForAddress else { return }
        if repeatMode == .one, let currentIndex,
           player.currentItem !== items.current || items.currentSession != nil {
            // Repeat one was chosen just as the player left this item, or the song streams
            // under a play session. A replay is a new start and needs a new one.
            reportTrackPlayedThrough()
            startTrack(at: currentIndex)
            return
        }
        if repeatMode == .one {
            reporter?.scrobble(trigger: .playedToEnd)
            // Fresh reporter for the replay: scrobbling is one-shot per reporter, so
            // reusing it would count only the first loop as played.
            if let track = current {
                reporter = makeReporter(for: track)
                reporter?.isReadyForReporting = true
            }
            seek(to: 0)
            player.play()
            isPlaying = true
            pausedOnPurpose = false
            return
        }
        reportTrackPlayedThrough()
        advance(auto: true)
    }

    /// A track's `AVPlayerItem` failed: surface a friendly message, then skip past the
    /// bad track. The advance deliberately does NOT wrap at the queue end, so a queue
    /// where every track fails terminates instead of looping; the message stays up until
    /// a later track reaches `.readyToPlay`.
    ///
    /// While music is paused on purpose, the failed track stays current and nothing starts. Play, or
    /// the end of a call, tries it again and skips it if it still fails.
    ///
    /// When a Plex track fails because the server can't be reached, its addresses are tested first. If
    /// the server moved, the same track continues from the new address. A skip, stop or video start
    /// meanwhile wins, and a pause, scrub or queue edit is respected.
    func handleTrackFailure(_ error: Error?) {
        guard !isWaitingForAddress, isQueueSessionCurrent() else { return }
        guard let address = trackServerAddress, appModel.activeBackend == .plex, currentIndex != nil,
              Self.isConnectionFailure(error) else {
            giveUpOnTrack(error, paused: pausedOnPurpose)
            return
        }
        // The player goes on to a prepared next song when the current one fails. Hold that song. It may
        // play only if this one is skipped, and then only from an address that is still in use.
        player.pause()
        let generation = lifecycle.current
        addressRetry = (generation, StreamAddressRetry(seconds: elapsedSeconds, isPaused: pausedOnPurpose))
        isPlaying = !pausedOnPurpose
        Task { [weak self] in
            if self?.appModel.serverBaseURL == address { await self?.appModel.onPlexConnectionFailed?() }
            self?.finishAddressRetry(generation, failedAddress: address, error: error)
        }
    }

    private func finishAddressRetry(_ generation: MusicPlaybackLifecycle.Generation,
                                    failedAddress: URL, error: Error?) {
        guard let retry = addressRetry, retry.generation == generation else { return }
        addressRetry = nil
        guard lifecycle.isCurrent(generation), isQueueSessionCurrent() else { return }
        let moved = appModel.serverBaseURL.map { $0 != failedAddress } ?? false
        switch retry.state.outcome(serverMoved: moved) {
        case .resume(let seconds, let paused):
            // The queue can have changed during the wait, so use the track's index as it is now. A next
            // song prepared at the old address goes too.
            guard let currentIndex else { return }
            // The player's own clock may belong to the next song by now.
            let failedReporter = reporter
            failedReporter?.report(state: .stopped, force: true, positionMs: Int(seconds * 1000),
                                   durationMs: Int(durationSeconds * 1000))
            reporter = nil
            discardPreparedTrack()
            startTrack(at: currentIndex, resumingAt: seconds, paused: paused, continuing: failedReporter)
        case .skip:
            giveUpOnTrack(error, paused: false)
        case .stayPaused:
            giveUpOnTrack(error, paused: true)
        }
    }

    /// AVFoundation wraps the network error, so look through the underlying ones too.
    static func isConnectionFailure(_ error: Error?) -> Bool {
        let codes: Set<Int> = [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                               NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed,
                               NSURLErrorNotConnectedToInternet, NSURLErrorSecureConnectionFailed]
        var next = error as NSError?
        for _ in 0..<5 {
            guard let current = next else { return false }
            if current.domain == NSURLErrorDomain, codes.contains(current.code) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func giveUpOnTrack(_ error: Error?, paused: Bool) {
        guard isQueueSessionCurrent() else { return }
        let title = current?.title ?? "track"
        AppDiagnostics.record(.music, "music.item_failed", fields: [
            "error": .error(error),
            "has_current_track": .bool(current != nil),
        ])
        if let error {
            NSLog("MusicPlayerController: item failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
        }
        let message = "Couldn't play \u{201C}\(title)\u{201D}."
        guard !paused else {
            stayOnFailedTrack(message)
            return
        }
        playbackErrorMessage = message + " Skipping to the next track."
        advance(auto: true, wrapOnEnd: false)
    }

    /// Music is paused, so nothing may start by itself (#789). The failed track keeps its place and its
    /// listen, and `togglePlayPause()` or `resumeAfterInterruption()` loads it again.
    private func stayOnFailedTrack(_ message: String) {
        discardPreparedTrack()
        isPlaying = false
        playbackErrorMessage = message
        updateNowPlayingPlaybackState()
    }

    // MARK: - System Now Playing (MPNowPlayingInfoCenter)

    /// Push the current track's metadata into the system Now Playing surface: title,
    /// artist (`grandparentTitle`), album (`parentTitle`), duration, playhead, rate, and
    /// any already-fetched artwork. Called on every track change and on play/pause/seek.
    private func updateNowPlayingInfo(for track: MediaItem) {
        guard let mediaLease else { return }
        publishNowPlayingInfo(for: track, through: mediaLease)
    }

    /// Lightweight refresh of the time-varying Now Playing fields (playhead + rate)
    /// without rebuilding the whole dictionary.
    private func updateNowPlayingPlaybackState() {
        guard let track = current else { return }
        updateNowPlayingInfo(for: track)
    }

    /// Keep the image within an album, otherwise clear it and fetch the new one.
    private func updateArtwork(for track: MediaItem) {
        artworkTask?.cancel()
        let artworkToken = artworkRequestAuthority.begin()
        let descriptor = MediaArtwork.descriptor(path: track.musicArtPath,
                                                 appModel: appModel,
                                                 pixelWidth: 600,
                                                 pixelHeight: 600)
        let source = currentArtworkSource
        switch NowPlayingArtworkPolicy.change(
            hasArtwork: currentArtwork != nil,
            sameImage: descriptor != nil && source?.image == descriptor?.taskIdentity,
            sameAlbum: track.parentRatingKey != nil && source?.album == track.parentRatingKey
                && source?.session == queueBrowseSessionKey) {
        case .keep: return
        case .keepUntilReplaced: break
        case .clearAndFetch: currentArtwork = nil
        }
        if let descriptor { fetchArtwork(descriptor, for: track, token: artworkToken) }
    }

    /// Best-effort 600×600 artwork fetch for the system Now Playing card, resolved by the
    /// shared `MediaArtwork` helper (Plex `/photo` transcode, or the authenticated
    /// Jellyfin/Emby image endpoint). Guards that the track is still current before
    /// assigning, so a quick skip can't attach stale art.
    private func fetchArtwork(_ descriptor: ArtworkRequestDescriptor, for track: MediaItem,
                              token artworkToken: PlaybackArtworkRequestAuthority.Token) {
        let ratingKey = track.ratingKey
        artworkTask = Task { [weak self, artworkPipeline = self.artworkPipeline] in
            do {
                let response = try await artworkPipeline.fetch(descriptor, priority: .visible)
                try Task.checkCancellation()
                guard let self, self.current?.ratingKey == ratingKey,
                      self.artworkRequestAuthority.accepts(artworkToken),
                      MediaArtwork.descriptor(path: self.current?.musicArtPath,
                                              appModel: self.appModel,
                                              pixelWidth: 600,
                                              pixelHeight: 600)?.taskIdentity
                        == descriptor.taskIdentity else { return }
                self.currentArtwork = Self.makeArtwork(response.image)
                self.currentArtworkSource = ArtworkSource(image: descriptor.taskIdentity,
                                                          album: track.parentRatingKey,
                                                          session: self.queueBrowseSessionKey)
                // Cache while video owns the shared media session. Reclaiming music
                // republishes this image through the newly-acquired music lease.
                if self.mediaLease?.isCurrent == true, let track = self.current {
                    self.updateNowPlayingInfo(for: track)
                }
            } catch {
                // System artwork is best-effort and must never black-hole playback. Cancellation,
                // negative-cache hits, transport failures, and invalid images all keep text-only
                // Now Playing metadata.
            }
        }
    }

    // Artwork must be built in a nonisolated context (SIGTRAP otherwise); the shared
    // `NowPlayingArtwork` factory carries the full rationale.
    private nonisolated static func makeArtwork(_ image: DecodedImage) -> MPMediaItemArtwork {
        NowPlayingArtwork.make(image)
    }

    // MARK: - Remote commands (MPRemoteCommandCenter)

    private func remoteCommandConfiguration()
        -> SystemMediaSessionCoordinator.CommandConfiguration {
        .init(handlers: [
            .play: { [weak self] _ in
                guard let self, self.current != nil, !self.suspendedForVideo else {
                    return .noActionableItem
                }
                if !self.isPlaying { self.togglePlayPause() }
                return .success
            },
            .pause: { [weak self] _ in
                guard let self, self.current != nil, !self.suspendedForVideo else {
                    return .noActionableItem
                }
                if self.isPlaying { self.togglePlayPause() }
                return .success
            },
            .togglePlayPause: { [weak self] _ in
                guard let self, self.current != nil, !self.suspendedForVideo else {
                    return .noActionableItem
                }
                self.togglePlayPause()
                return .success
            },
            .nextTrack: { [weak self] _ in
                guard let self, self.current != nil, !self.suspendedForVideo else {
                    return .noActionableItem
                }
                self.next()
                return .success
            },
            .previousTrack: { [weak self] _ in
                guard let self, self.current != nil, !self.suspendedForVideo else {
                    return .noActionableItem
                }
                self.previous()
                return .success
            },
            .changePlaybackPosition: { [weak self] event in
                guard let self, self.current != nil, !self.suspendedForVideo,
                      let positionTime = event.positionTime else { return .noActionableItem }
                self.seek(to: positionTime)
                return .success
            },
        ], didBecomeCurrent: { [weak self] lease in
            guard let self, let track = self.current else { return }
            self.publishNowPlayingInfo(for: track, through: lease)
        })
    }

    private func publishNowPlayingInfo(for track: MediaItem,
                                       through lease: SystemMediaSessionCoordinator.Lease) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyMediaType: MPMediaType.music.rawValue,
            MPMediaItemPropertyPlaybackDuration: durationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let artist = track.grandparentTitle { info[MPMediaItemPropertyArtist] = artist }
        if let album = track.parentTitle { info[MPMediaItemPropertyAlbumTitle] = album }
        if let currentArtwork { info[MPMediaItemPropertyArtwork] = currentArtwork }
        lease.publish(nowPlayingInfo: info, playbackState: isPlaying ? .playing : .paused)
    }
}
