import Foundation
import AVFoundation
import AVFAudio
import os
import PMSKit

/// Persistent (`.notice`-level, disk-backed) log for the playback session lifecycle.
/// Used sparingly for events worth diagnosing after the fact — e.g. the transcode-stop
/// before an in-place restart (#27), which guards against the server-OOM job pile-up.
let playbackLog = Logger(subsystem: "org.labstream.Labstream", category: "Playback")

/// Owns the `AVPlayer` for one playback session and drives Plex playback state.
///
/// Two entry points, ONE playback path:
///   • streaming: `start()` runs the transcode decision (`decisionURL()`), then
///     loads `startM3U8URL()` into the player and seeks to `viewOffset`.
///   • local file: `startLocalFile(_:)` loads a downloaded asset directly.
///
/// While playing it fires `TimelineRequest.timeline(...)` roughly every 10s and on
/// every play/pause/stop transition, and sends `TimelineRequest.scrobble(...)` when
/// the item plays to completion.
///
/// This controller deliberately holds a strong ref to `PlexClient` only (not
/// `AppModel`) so it can be created and torn down per-presentation without cycles.
@MainActor
final class PlaybackController {

    /// The `AVPlayer` the custom player (its `AVPlayerLayer`) is bound to.
    let player = AVPlayer()

    /// Live diagnostics for the "Stats for Nerds" overlay. Always present; the panel
    /// is hidden until the user toggles it on.
    let diagnostics = PlaybackDiagnostics()

    /// Observable surface for playback failures so the UI (PlayerView/DetailView) can
    /// show an error + Retry. Modeled as its own `@Observable` object (mirroring
    /// `diagnostics`) rather than making the whole controller observable, keeping the
    /// reactive surface minimal. Populated when an `AVPlayerItem` reports `.failed`
    /// or fails to play to end (P3 #8); cleared on a (re)start.
    let playbackError = PlaybackError()
    var videoTranscodeConsent: VideoTranscodeConsentState { diagnostics.videoTranscodeConsent }
    var videoTranscodeApprovedForCurrentItem = false
    var videoTranscodeConsentResumeMs: Int?
    var preferEmbyVideoCopyHLS = false
    var mediaBrowserVideoCopyEnforced = false
    /// #421: one automatic reopen per Emby copy reopen target, never a loop.
    var embyCopyReopenRetryUsed = false
    var usesEmbyHEVCSDRNativeTimeline = false
    let embyReopenStopBarrier = EmbyReopenStopBarrier()
    var embyReopenTransactionTail: Task<Void, Never>?

    #if DEBUG
    var debugVisibleAttachmentCount = 0
    var debugVisibleWindowIsVisible: (() -> Bool)?
    var debugCleanupRequested = false

    #endif

    /// Observable surface for the currently-active Skip Intro / Skip Credits affordance
    /// (#14). Modeled as its own `@Observable` object (mirroring `playbackError`) so the
    /// PlayerView overlay can react to a marker becoming active/inactive without making the
    /// whole controller observable. Populated by the marker time observer while the playhead
    /// is inside an intro/credits range; cleared otherwise.
    let skipMarker = SkipMarkerState()

    /// Observable surface for the "Up Next" card (#15). Modeled as its own `@Observable`
    /// object (mirroring `skipMarker`) so the PlayerView overlay can react to the card
    /// showing/hiding and its countdown ticking without making the whole controller
    /// observable. Holds the resolved next `MediaItem` (an episode, when one exists), whether
    /// the card is currently shown, and a live countdown. Only ever populated for `episode`
    /// items whose next episode resolves; movies / last episodes simply never show it.
    let upNext = UpNextState()

    /// Invoked when the user (or the countdown / play-to-end) requests advancing to the
    /// resolved next item. The PlayerView wires this to its `onRequestPlay`, which the
    /// DetailView turns into a presented-item swap (rebuilding this view/controller for the
    /// next episode). Nil for sessions with no advance handler (e.g. offline playback).
    var onAdvanceToNext: ((MediaItem) -> Void)? {
        didSet { presentationCallbackOwner = nil }
    }

    /// Invoked when playback reaches EOF and there is no resolved Up Next item to advance to.
    /// Player presentations wire this to their close/dismiss action so completed movies and
    /// offline files return to the app instead of sitting on a paused final frame.
    var onPlaybackEnded: (() -> Void)? {
        didSet { presentationCallbackOwner = nil }
    }

    var presentationCallbackOwner: UUID?

    /// A presenter may clear only the callbacks it installed. Direct assignments by another
    /// presenter revoke this lease, as does terminal stop.
    func bindPresentationCallbacks(owner: UUID,
                                   advance: @escaping (MediaItem) -> Void,
                                   ended: @escaping () -> Void) {
        onAdvanceToNext = advance
        onPlaybackEnded = ended
        presentationCallbackOwner = owner
    }

    func ownsPresentationCallbacks(_ owner: UUID) -> Bool {
        presentationCallbackOwner == owner
    }

    func clearPresentationCallbacks(owner: UUID) {
        guard ownsPresentationCallbacks(owner) else { return }
        onAdvanceToNext = nil
        onPlaybackEnded = nil
    }

    /// Fired whenever the item reaches `.playing`. PlayerView uses it to dismiss the
    /// "Reconnecting…" overlay shown during a failure-recovery rebuild (GH #33): the overlay
    /// covers the window where this controller is nil / the fresh item hasn't started, and
    /// genuine playback is the signal that the rebuild succeeded. Idempotent — safe to fire on
    /// every play transition (including post-rebuffer resumes).
    var onPlaybackActive: (() -> Void)?

    // Inputs.
    let item: MediaItem
    var client: PlexClient
    let identity: ClientIdentity
    let sessionSource: PlaybackSessionSource

    var plexSession: PlexPlaybackSession? {
        guard case .plex(let session) = sessionSource else { return nil }
        return session
    }

    var mediaBrowserSession: MediaBrowserPlaybackSession? {
        guard case .mediaBrowser(let session) = sessionSource else { return nil }
        return session
    }

    var offlineSession: OfflinePlaybackSession? {
        guard case .offline(let session) = sessionSource else { return nil }
        return session
    }

    // Source-specific facts are derived from the typed carrier. Optional access here means
    // "not this source kind", never an independently configurable lane component.
    var server: URL? { plexSession?.server }
    var token: String? { plexSession?.token }
    /// App-lifetime artwork facade and exact authority/source descriptor configured by the player
    /// view before `start()`. Offline descriptors never consult current browse credentials.
    var externalArtworkPipeline: ArtworkPipeline?
    var externalArtworkDescriptor: ArtworkRequestDescriptor?
    /// Persists local-file playback progress for offline downloads. nil for online streams.
    var localPlaybackProgress: ((Int, Int?) -> Void)? { offlineSession?.onPlaybackProgress }
    /// Cached per-chapter image file URLs (chapter index → file), for offline playback only (#88).
    /// Empty for online playback, where `chapterThumbnailRequest` derives a live server request instead.
    var offlineChapterImageURLs: [Int: URL] { offlineSession?.chapterImageURLs ?? [:] }
    var offlineTextSubtitles: [OfflineTextSubtitleTrack] { offlineSession?.textSubtitles ?? [] }
    var offlineSubtitleBaseURL: URL? { offlineSession?.subtitleBaseURL }
    var offlineSubtitleCuesByTrackID: [Int: [OfflineTextSubtitleCue]] = [:]
    var selectedOfflineSubtitleTrackID: Int?
    var offlineSubtitleSelectionAuthority = OfflineSubtitleSelectionAuthority()
    var offlineSubtitleCueLoader: OfflineSubtitleCueLoader
    /// Most recent structured Plex decision. Replaced on every stream rebuild so subtitle rows
    /// and Stats for Nerds describe the same active lane (#248).
    var lastPlexDecision: DecisionResponse?
    var metadataAudioSelectionAuthority = MetadataAudioSelectionAuthority()
    var metadataAudioSelectionStopped = false
    var metadataAudioSelectionTail: Task<Void, Never>?
    let plexAudioStreamSelector: PlexAudioStreamSelector?
    var activeMetadataAudioSelectionIntentID: Int? {
        metadataAudioSelectionAuthority.intendedStreamID
    }

    /// Already-resolved remote media URL, when a non-Plex backend (Jellyfin/Emby) has
    /// performed its own playback negotiation and only needs the custom player to open the
    /// resulting stream. This keeps the player surface agnostic: Plex owns its transcode resolver,
    /// while other backends can hand us a concrete stream URL and a re-open hook for quality/seek.
    var remoteStreamURL: URL? { mediaBrowserSession?.initialStreamURL }
    /// Optional HTTP headers required by `remoteStreamURL`. Backend playback tokens must stay in
    /// headers rather than URL query parameters so client logs/history never capture URL tokens.
    var remoteHTTPHeaders: [String: String] {
        get { mediaBrowserSession?.httpHeaders ?? [:] }
        set { mediaBrowserSession?.httpHeaders = newValue }
    }
    var remoteSourceMetadata: MediaBrowserPlaybackSourceMetadata? {
        get { mediaBrowserSession?.sourceMetadata }
        set { mediaBrowserSession?.sourceMetadata = newValue }
    }
    var remotePlayMethod: MediaBrowserPlayMethod? {
        get { mediaBrowserSession?.playMethod }
        set { mediaBrowserSession?.playMethod = newValue }
    }
    var remoteTranscodeReasons: [String] {
        get { mediaBrowserSession?.transcodeReasons ?? [] }
        set { mediaBrowserSession?.transcodeReasons = newValue }
    }
    var remotePlaySessionId: String? {
        get { mediaBrowserSession?.playSessionID }
        set { mediaBrowserSession?.playSessionID = newValue }
    }
    var mediaBrowserProgressSession: MediaBrowserPlaybackProgressSession? {
        get { mediaBrowserSession?.progressSession }
        set { mediaBrowserSession?.progressSession = newValue }
    }
    var onStopRemoteSession: (() -> Void)? {
        get { mediaBrowserSession?.onStop }
        set { mediaBrowserSession?.onStop = newValue }
    }
    var didStopRemoteSession: Bool {
        get { mediaBrowserSession?.didStop ?? true }
        set { mediaBrowserSession?.didStop = newValue }
    }

    /// The server's machine identifier (== the Plex resource `clientIdentifier`), used to
    /// build a play queue for "Up Next" resolution (#15). `nil` when unavailable (offline
    /// playback, or a caller that didn't thread it), in which case Up Next never resolves.
    var machineIdentifier: String? { plexSession?.machineIdentifier }

    /// Which `Media` entry (version) of the item to transcode. Plex items can ship
    /// multiple files at different resolutions/codecs; the DetailView's version picker
    /// threads the chosen index here so playback uses that specific version. Defaults to
    /// `0` (the first/primary version), which matches the prior hard-coded behavior.
    let mediaIndex: Int

    /// Hard bitrate cap requested of PMS (kbps). 8 Mbps default per spec.
    ///
    /// Mutable: the in-player quality menu rebuilds the stream at a new cap via
    /// `reload(bitrateKbps:)`. `0` is the sentinel for "Original (Direct Stream)" (no cap).
    private(set) var maxVideoBitrateKbps: Int

    /// The user's explicit quality ceiling for this session. Automatic adaptation may move the
    /// active `maxVideoBitrateKbps` down/up inside this ceiling, but never writes preferences or
    /// climbs above what the viewer selected. Manual Quality picks update this and reset the
    /// automatic state machine.
    var userSelectedMaxVideoBitrateKbps: Int

    let qualityDefaultsKey: String
    var qualityPreferenceDefaultsKey: String { qualityDefaultsKey }

    /// This viewing's id on Plex. Timelines and every start carry it, so a restart does not add a
    /// second Now Playing entry.
    let playbackSessionID = PlaybackController.newPlexSessionID()
    /// The current Plex transcode's id, for decisions, pings and stops. A restart gets a new one
    /// (`renewPlexSession`), so a late stop for the old transcode cannot end it (#529).
    @ObservationIgnored lazy var sessionID = playbackSessionID
    /// Sessions whose stop Plex has not answered with success or 404. Every later stop, from a
    /// restart, a failure, Retry or Close, names them again.
    @ObservationIgnored var unconfirmedPlexStops: Set<String> = []

    // MARK: - Playback speed (R5)

    /// `@AppStorage`-style key for the persisted playback rate (UserDefaults-backed so the
    /// controller — which can't be a SwiftUI view — and the Speed info tab share one source
    /// of truth, mirroring the subtitle-preference pattern). Default 1.0×.
    static let playbackSpeedKey = "playbackSpeed"

    /// Observable surface for the playback-speed checkmark in the Speed info tab. Modeled as
    /// its own `@Observable` object (mirroring `skipMarker`/`playbackError`) so the tab reflects
    /// the active rate even after a programmatic reapply, without making the whole controller
    /// observable. Seeded from the persisted choice in `init`.
    let speedState = PlaybackSpeedState()

    /// Single authoritative transport-status overlay model for all custom player surfaces.
    /// Windowed and Cinema chrome read this instead of each maintaining local
    /// buffering/reconnecting state.
    let transportStatus = PlaybackTransportStatusState()

    /// Observable mirror of the player's paused state, driven from the same
    /// `timeControlStatus` KVO as the timeline reporting. `PlayerControlSurface` uses it to
    /// offer the "✕ Close" contextual action only while PAUSED (or failed) — visionOS has no
    /// transport-bar-visibility callback (`API_UNAVAILABLE(visionos)`), so this is the only
    /// signal that keeps the pill off the video during normal playback.
    let transport = TransportState()

    /// Observable text overlay for locally cached offline sidecar subtitles (#80).
    let offlineSubtitleOverlay = OfflineSubtitleOverlayState()
    /// Playback-lifetime owner for system caption profiles, native layer preview, and the
    /// Media Accessibility presentation used by offline text sidecars (#260).
    let captionAppearance = CaptionAppearanceController()

    /// The user's chosen playback rate, persisted across launches and reapplied to each new
    /// item once it reaches `.readyToPlay` (so a Quality reload — which swaps the
    /// `AVPlayerItem` and resets the rate to 1.0 — doesn't clobber the choice). Read from
    /// UserDefaults, defaulting to 1.0 when unset.
    var playbackSpeed: Float {
        get {
            let v = UserDefaults.standard.object(forKey: Self.playbackSpeedKey) as? Double
            return Float(v ?? 1.0)
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: Self.playbackSpeedKey) }
    }

    // State.
    lazy var observers = PlayerObserverBag(player: player)
    lazy var diagnosticsObservers = PlayerObserverBag()
    var lastDiagnosticSnapshotUptime: TimeInterval = 0
    var lastDiagnosticTimeControlStatus: AVPlayer.TimeControlStatus?
    var currentPlayerItemGeneration = 0
    var nextPlayerItemGeneration = 0
    var ignoredRecoverableFailedToEndCount = 0
    let videoNowPlayingMetadataObservers = VideoNowPlayingMetadataObserverRegistry()
    #if os(visionOS)
    /// visionOS has no platform coordinator around the player layer, so its system Now
    /// Playing session is owned directly by the playback controller (#197).
    var videoNowPlayingCoordinator: VideoNowPlayingCoordinator?
    #endif
    /// Watchdog for a stalled stream (#8 hardening). HLS network loss frequently manifests as a
    /// PERMANENT stall — the player sits in `.waitingToPlayAtSpecifiedRate` with an empty buffer
    /// and never flips `AVPlayerItem.status` to `.failed` (AVKit paints its own placeholder glyph
    /// from the error log, but neither the status observer nor `failedToPlayToEnd` fires). This
    /// timer is the catch-all: armed while the player is starved, it surfaces the error+Retry
    /// overlay if the stall outlasts `stallTimeoutSeconds`, turning a dead-end into a recoverable
    /// state. Cancelled the moment playback genuinely resumes (`.playing`).
    lazy var stallWatchdogObservers = PlayerObserverBag()
    /// GH #196: non-nil when the DV P5 guard forced this session onto a tone-map transcode.
    /// Drives the first-frame watchdog and the Stats decision suffix.
    var dvGuardReason: String?
    lazy var dvGuardWatchdogObservers = PlayerObserverBag()
    var dvGuardProgressBaseline: StallProgressSignature?
    var reconnectWatchdogTask: Task<Void, Never>?
    let reconnectWatchdogAuthority = PlaybackReconnectWatchdogAuthority()
    var reconnectInProgress = false
    @ObservationIgnored var reconnectStartedAt: TimeInterval?
    @ObservationIgnored var reconnectFollowsPlexSeek = false
    /// The seek hold of the running Plex seek rebuild. A quality or track change ends the connection.
    @ObservationIgnored var plexSeekHoldGeneration: Int?
    /// What the item had received when the reconnect timer was last set.
    @ObservationIgnored var reconnectBaseline: ReconnectBaseline?
    struct ReconnectBaseline {
        /// Weak, so that the timer doesn't keep a replaced stream alive.
        weak var item: AVPlayerItem?
        let received: StallProgressSignature
    }
    var hasObservedPlayback = false
    var currentTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    var hasObservedTimeControlStatus = false
    /// True while the controller is actively producing a fresh AVPlayerItem — from entering a
    /// begin/reopen path (detach → negotiate → prewarm → proxy standup → load) until the new
    /// item's first `timeControlStatus` KVO or `.readyToPlay`. During that window the cached
    /// KVO fields above are STALE (they hold the previous item's last value and are only reset
    /// in `load()`), so `resolvedTransportStatus()` would otherwise fall through to `.none`
    /// over a black, item-less video surface — the recurring "black screen, no indicator"
    /// class (GH #110 follow-up; every begin/reopen lane, not just seek rebuilds).
    var itemPreparationInProgress = false
    var itemPreparationWatchdogTask: Task<Void, Never>?
    var itemPreparationProgressBaseline: StallProgressSignature?
    var lastLoggedTransportStatus: PlaybackTransportStatus = .none
    /// Observer for `AVPlayerItem.timeJumpedNotification` — the only in-process signal of a user
    /// seek on visionOS (#25): AVKit's user-navigation delegate callbacks
    /// (`willResumePlaybackAfterUserNavigatedFromTime:toTime:`) are `API_UNAVAILABLE(visionos)`,
    /// checked in the XROS 26.5 AVPlayerViewController.h.
    var started = false
    var preferShortRemoteHLSBufferForNextLoad = false
    var activeForwardBufferTargetSeconds: Double = 0
    /// How far the film has played on the short buffer since a seek reopen, and the clock last tick.
    var shortBufferProgress: (playedMs: Int, clockMs: Int?) = (0, nil)
    var playbackStartupSpan: PerformanceSpan?
    var playbackItemLoadSpan: PerformanceSpan?
    /// Times the latest seek or quality change in Debug and PerformanceAudit builds.
    var interactionTimingTask: Task<Void, Never>?
    /// The request that makes Jellyfin convert from the resume point. See `startConversionAtResumePoint`.
    var targetConversionTask: Task<Void, Never>?
    /// The last subtitle choice Plex accepted from this player. Saves a round trip on each restart.
    /// Forgotten after a failure or a consent prompt, so Retry sends it again in case another client
    /// changed the account's choice.
    struct PlexSubtitleChoice: Equatable { let partID: Int, streamID: Int }
    var acceptedPlexSubtitle: PlexSubtitleChoice?
    var playbackTask: Task<Void, Never>?
    var upNextTask: Task<Void, Never>?
    var playbackGeneration = 0
    var offlineObservedItemGeneration: Int?
    var offlinePlaybackClosed = false
    lazy var lifecycleCallbacks = PlaybackLifecycleCallbackSink<Int> { [weak self] generation in
        self?.isCurrentPlaybackLifecycle(generation) == true
    }
    var remoteHLSProxy: MediaSessionProxy?
    var remoteHLSProxyGeneration: Int?
    /// User transport intent, independent of AVPlayer's transient loading state.
    ///
    /// During initial HLS priming AVPlayer sits in `.waitingToPlayAtSpecifiedRate`, so a quick
    /// tap on Pause can otherwise be lost or undone by the later `.readyToPlay` rate reapply.
    /// Keep the user intent here and honor it once the item becomes ready (#40).
    var userWantsPaused = false
    /// Headphones, a call or the background paused the player. Play, a call that ends and a new stream clear it.
    @ObservationIgnored var systemPaused = false
    /// The film stands still because someone or something paused it, not because data is missing.
    var isPausedOnPurpose: Bool { userWantsPaused || systemPaused }

    /// A failed video-copy session can offer an explicitly authorized encode fallback.
    /// The one-shot suppression consumes the failed-copy retry before another media start;
    /// it also suppresses sibling failure callbacks while the old item is detached.
    var directPlayFallbackArmed = false
    var suppressDirectPlayProbe = false

    /// GH #196 startup-deadline auto-retry (one-shot). When AVFoundation abandons the sole
    /// copy-lane variant because the first segments missed its hard startup deadlines
    /// (-12889/-16830 → -12880), a single warm rebuild — same session, transcoder NOT
    /// stopped, segments from the failed attempt already on disk — almost always succeeds.
    /// Reset once real playback is observed, so a genuinely dead stream still surfaces
    /// Retry to the user after one silent attempt.
    var startupDeadlineRetryAttempted = false

    /// Paused keepalive (Plex pause → 404 fix). AVPlayer's periodic heartbeat does not fire
    /// while paused, and paused HLS stops fetching segments, so without this nothing tells the
    /// server the session is still wanted: PMS reaps the idle universal-transcode job and the
    /// first segment request after Play 404s. While paused this repeats a forced `.paused`
    /// timeline (which also carries the Jellyfin/Emby paused progress report) and, for Plex,
    /// a `/video/:/transcode/universal/ping` for this session.
    var pausedKeepaliveTask: Task<Void, Never>?
    var pausedKeepaliveTicks = 0
    var pausedKeepalivePingFailures = 0
    let pausedKeepaliveIntervalSeconds: Double = 10

    /// One-shot silent reopen when PMS reaped the transcode session anyway (HTTP 404/410 on
    /// delivery after playback had started). Re-armed only by sustained real playback; a second
    /// expiry before that surfaces the normal Retry card. See `PlexSessionExpiryReopenPolicy`.
    var sessionExpiryReopenPolicy = PlexSessionExpiryReopenPolicy()

    /// Client-driven ABR state machine (#29). True ABR is a server HLS ladder; when Plex/Jellyfin
    /// hands us one concrete stream instead, this policy approximates adaptive playback by
    /// reopening at bounded rungs after sustained stall/down and sustained healthy playback/up.
    /// The pure anti-oscillation rules live in PMSKit tests; this controller owns the player and
    /// backend reopen side effects.
    var adaptiveBitratePolicy = AdaptiveBitratePolicy(
        transcodedRungsKbps: StreamingQuality.ladder.map(\.kbps).filter {
            $0 > 0 && $0 < StreamingQuality.maxTranscodedKbps
        })

    /// Server-safe final-target rebuild policy (#33 reset). A drag can emit many
    /// `timeJumpedNotification`s, but PMS must only see one intentional rebuild at the final
    /// settled target. The pure policy is unit-tested in PMSKit; the controller owns the timer and
    /// the actual player-item replacement.
    var finalTargetRebuildPolicy = FinalTargetRebuildPolicy()
    var finalTargetSettleTask: Task<Void, Never>?
    /// The generation `finalTargetSettleTask` belongs to, so `load()` can tell a waiting jump from
    /// one a restart already replaced.
    @ObservationIgnored var finalTargetSettleGeneration: Int?
    var activeFinalTargetRebuildGeneration: Int?
    static let finalTargetSettleNanos: UInt64 = 500_000_000
    /// The same two seconds as `FinalTargetRebuildPolicy`'s cooldown, which covers only Plex.
    static let restartCooldownSeconds: TimeInterval = 2
    /// Internal instance override so tests can shorten the settle window while preserving the 500 ms default.
    @ObservationIgnored var finalTargetSettleNanos: UInt64 = PlaybackController.finalTargetSettleNanos
    static let diagnosticSnapshotIntervalSeconds: TimeInterval = 15
    /// See `watchNetworkForAdaptiveBitrate`.
    @ObservationIgnored var adaptiveNetworkWatcher: NetworkPathWatcher?
    static let defaultAdaptiveUpshiftBufferSeconds: Double = 45
    static let remoteTranscodeAdaptiveUpshiftBufferSeconds: Double = 10
    var adaptiveBitrateEnabled: Bool {
        PlaybackPreferences.adaptiveBitrateEnabled(defaults: trackPreferenceDefaults)
    }
    /// Offset we most recently primed via `start.m3u8?offset=...`; suppress nearby programmatic
    /// resume seeks so a rebuild does not immediately schedule another rebuild.
    var lastPrimedOffsetMs = 0
    static let finalTargetEchoEpsilonMs = 2000

    // MARK: - Extracted collaborators

    /// iOS-only escape hatch for system-video surfaces. Regular video still pauses when
    /// Labstream backgrounds/resigns active, but PiP/AirPlay sessions are allowed to continue.
    var shouldContinueOnBackground: @MainActor () -> Bool = { false }

    /// The skip buttons of Picture in Picture seek the player directly, so the app sees only a time jump.
    var isPictureInPictureActive: @MainActor () -> Bool = { false }

    /// Audio-session config + interruption / route-change / background handling (#17, P5).
    /// Activated and observer-registered once per controller lifetime (both idempotent
    /// across a Quality reload); torn down in `stop()`.
    lazy var audioSession: AudioSessionCoordinator = {
        let session = AudioSessionCoordinator(
            player: player,
            shouldContinueOnBackground: { [weak self] in
                self?.shouldContinueOnBackground() ?? false
            }
        )
        session.onSystemPause = { [weak self] in self?.pausedBySystem() }
        session.isStarting = { [weak self] in self?.isStartingStream ?? false }
        session.onForegroundLost = { [weak self] inBackground in
            self?.pausedBySystem()
            if inBackground { self?.keepBackgroundPause() }
        }
        session.onSystemResume = { [weak self] in
            guard let self else { return false }
            // The viewer paused during the call. Returning true leaves the film alone.
            guard !self.userWantsPaused else { return true }
            self.systemPaused = false
            self.resumeReconnectTimer()
            return false
        }
        return session
    }()

    /// Timeline heartbeats + scrobble reporting to PMS. Spans Quality reloads (its
    /// one-shot scrobble guard deliberately survives a stream rebuild); its readiness
    /// gate is reset per item in `load(_:)`.
    lazy var timeline = TimelineReporter(item: item,
                                                 server: server,
                                                 token: token,
                                                 identity: identity,
                                                 client: client,
                                                 player: player,
                                                 mediaBrowserProgressSession: { [weak self] in
                                                     self?.mediaBrowserProgressSession
                                                 },
                                                 plexSessionIdentifier: sessionSource.kind == .plex ? playbackSessionID : nil)

    /// One-shot guard for the resume seek. Replaces the old "self-nil the observation
    /// inside its own callback" pattern (P4 #8): nilling the observation there meant a
    /// later `unknown → ready → failed` transition was never seen. We now keep the
    /// status observation alive for the item's lifetime and gate the resume seek on this
    /// flag instead, so `.failed` is still observed after `.readyToPlay`.
    var didSeek = false

    /// One-shot guard so the saved-subtitle-language auto-select runs once per item. Reset
    /// in `load(_:)` alongside the other per-item flags so a Quality reload (which swaps the
    /// `AVPlayerItem`) re-applies the preference to the new legible group.
    var didApplySavedSubtitle = false

    /// True once the runtime HDR probe (#195) saw real video format descriptions for the
    /// current item. HLS items expose no format descriptions until segments load, so an
    /// inconclusive readyToPlay-time probe is retried from the diagnostics tick.
    var hdrProbeConclusive = false
    /// Single-flight guard preventing overlapping `PlaybackHDRProbe.probe` tasks on the 1Hz tick.
    var hdrProbeInFlight = false
    var hdrProbeGeneration = 0
    var hdrProbeInconclusiveAttempts = 0
    var hdrProbeNextAllowedUptime: TimeInterval = 0
    var hdrProbeRunner: @MainActor (AVPlayerItem, Bool) async -> PlaybackHDRProbeResult = PlaybackHDRProbe.probe
    var hdrProbeClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// One-shot guard so the saved-audio-language auto-select runs once per item (#3). Reset in
    /// `load(_:)` alongside `didApplySavedSubtitle` so a Quality reload re-applies the preference
    /// to the new audible group.
    var didApplyAudioPreference = false

    /// `@AppStorage` keys for the persisted subtitle preference. Mirrors the UserDefaults-backed
    /// quality-cap pattern (`PlaybackPreferences`) so the controller — which can't be a SwiftUI
    /// view — and the settings UI share one source of truth.
    enum SubtitlePrefKey {
        /// BCP-47 / ISO language code of the user's last chosen subtitle track (e.g. "en").
        static let language = PlaybackPreferences.Keys.preferredSubtitleLanguage
        static let role = PlaybackPreferences.Keys.preferredSubtitleRole
        /// `true` once the user has explicitly chosen "Off"; suppresses auto-select.
        static let off = PlaybackPreferences.Keys.subtitlesOff
    }

    /// `@AppStorage`-style key for the persisted audio-language preference (#3). Mirrors
    /// `SubtitlePrefKey`, but there is no "Off" — a video always plays some soundtrack.
    enum AudioPrefKey {
        /// BCP-47 / ISO language code of the user's last chosen audio track (e.g. "en").
        static let language = PlaybackPreferences.Keys.preferredAudioLanguage
        static let role = PlaybackPreferences.Keys.preferredAudioRole
    }

    /// Every UserDefaults key this controller persists across sessions, for the Settings
    /// "Reset playback preferences" row (#26). Deliberately EXCLUDES `maxVideoBitrateKbps`,
    /// which has its own Streaming-quality picker. Keep in sync with the key enums above.
    static let persistedPreferenceKeys: [String] = [
        playbackSpeedKey,
        SubtitlePrefKey.language,
        SubtitlePrefKey.role,
        SubtitlePrefKey.off,
        AudioPrefKey.language,
        AudioPrefKey.role,
        PlaybackPreferences.Keys.subtitleAutoSelectMode,
        PlaybackPreferences.Keys.subtitleBurnMode,
        PlaybackPreferences.Keys.mobileVideoDisplayMode,
    ]

    /// Resume target (ms) for the current item, retained so the status observer can do a
    /// client-side seek fallback if PMS's `#EXT-X-START` priming didn't land (P2 #9).
    var pendingResumeSample: PlaybackPositionSample?
    var pendingResumeMs: Int? { pendingResumeSample?.positionMs }

    /// Last playhead that came from a trustworthy live clock or explicit user/restart target.
    /// Quality/audio/retry restarts use this as a guard against AVPlayer's transient 0 while an
    /// item is detached or a replacement HLS item has not landed yet.
    var lastTrustworthyPlaybackSample: PlaybackPositionSample?
    var lastTrustworthyPlaybackMs: Int? { lastTrustworthyPlaybackSample?.positionMs }

    /// AVPlayer often reports exactly/near 0 while a new item is being attached even though the
    /// server has been primed at a later offset. Treat 0..1.5s as a suspicious "near start"
    /// snapshot only when we have better evidence of prior progress.
    static let transientZeroPlayheadThresholdMs = PlaybackPositionResolver.transientZeroThresholdMs

    /// One-shot guard for a diagnostic that catches the user-visible desync where the HLS item
    /// restarts near zero but the chrome keeps showing a stale resume/seek target.
    var didLogResumeClockDesync = false

    /// True from the moment a user seek is dispatched (`performUserSeek` / scheduled final-target
    /// rebuild / remote reopen) until playback actually lands at the requested target. While set,
    /// the scrubber clock holds the committed target (GH #110): `tickCustomScrubberClock` skips
    /// `updateLivePosition` so the displayed time can't bounce between the target and a stale
    /// `currentResumeMs` reading during a Jellyfin/Emby/Plex stream rebuild. Replaces the old
    /// position-tolerance auto-clear, which fired too early (before the reopen completed) and had
    /// no lifecycle guard. MUST be cleared on every completion/failure/cancel path so the label
    /// can never freeze forever — see `setSeeking(_:)` call sites.
    var seekHold = PlaybackSeekHold()
    var isSeeking: Bool { seekHold.isActive }
    var seekHoldTargetMs: Int? { seekHold.target?.positionMs }
    var seekGeneration: Int { seekHold.generation }

    /// Absolute upper bound on how long the scrubber may stay pinned to the seek target. Generous
    /// enough to cover a slow Jellyfin/Emby reopen + prime, short enough that a label can never
    /// look stuck.
    @ObservationIgnored var maxSeekHoldSeconds: TimeInterval = 12 // Tests shorten it.

    /// Centralized setter so every set/clear is greppable and consistently logged. Low-volume:
    /// fires once per seek begin/end, not per tick.
    func setSeeking(_ seeking: Bool, targetMs: Int? = nil) {
        let wasSeeking = isSeeking
        if seeking {
            seekHold.begin(targetMs: targetMs,
                           now: ProcessInfo.processInfo.systemUptime)
            // FINDING 6: the max-hold ceiling must be measured from the LATEST (re)dispatched seek,
            // not the first. Re-seed the start timestamp on EVERY `setSeeking(true, …)` so a
            // continuous drag / rapid sequence of out-of-buffer reseeks keeps pushing the ceiling
            // forward — it then only fires after `maxSeekHoldSeconds` of genuine no-progress on the
            // most recent seek, instead of force-releasing mid-drag and resuming the label bounce
            // GH #110 fixed. The ceiling still fires if a SINGLE seek truly never lands (the clock
            // never crosses `target - slack` and no newer seek re-arms the timestamp).
        } else {
            seekHold.clear()
        }
        guard wasSeeking != seeking else { return }
        NSLog("PlaybackController: isSeeking=%@ targetMs=%@",
              seeking ? "true" : "false",
              seekHoldTargetMs.map { String($0) } ?? "nil")
        // The transport overlay covers the rebuild window of an in-flight seek (see
        // `resolvedTransportStatus`), so it must be re-derived on every hold begin/end.
        updateTransportStatus()
    }

    /// Release the hold only if it still belongs to the seek that scheduled this completion
    /// (guards against a stale native-seek completion clearing a newer seek's hold).
    func clearSeekHold(ifGeneration generation: Int) {
        let wasSeeking = isSeeking
        guard seekHold.clear(ifGeneration: generation) else { return }
        if wasSeeking { updateTransportStatus() }
    }

    /// Tick-loop backstop (called from `tickCustomScrubberClock`): the per-item `.readyToPlay` only
    /// fires once and may land before the remote transcode's clock reaches the target, so the
    /// 500ms scrubber tick also polls for "live clock has reached the held target" to release the
    /// hold. Same landed-check as the readyToPlay path; cheap no-op when not seeking.
    func releaseSeekHoldIfLanded() {
        clearSeekHoldIfLanded()
    }

    /// Called from the per-item `.readyToPlay` observer for a rebuild/reopen-backed seek: once the
    /// live clock is at or past the held target (within a small slack), the rebuild has landed and
    /// the hold is released so the scrubber resumes following the live position.
    func clearSeekHoldIfLanded() {
        guard isSeeking, let target = seekHoldTargetMs else { return }
        // Safety ceiling: never let the hold freeze the label even if the live clock never reaches
        // the target (GH #110).
        if seekHold.exceeded(maxSeconds: maxSeekHoldSeconds,
                             now: ProcessInfo.processInfo.systemUptime) {
            NSLog("PlaybackController: seek hold released by max-hold ceiling (target=%@)",
                  String(target))
            setSeeking(false)
            // The ceiling firing means the seek never landed. When the player still isn't
            // rendering — a starved transcoder can leave the rebuilt item reloading a
            // segment-less playlist forever, with no KVO transition, no item error, and no
            // stall watchdog (seen live: frozen chrome pinned at the target with zero
            // status) — escalate to the visible reconnect path: spinner now, and the
            // existing 20s reconnect watchdog converts a dead rebuild into the Retry/Close
            // overlay. A genuine recovery cancels it at the `.playing` transition.
            if player.timeControlStatus != .playing, !isPausedOnPurpose, !playbackError.isFailed {
                recordPlaybackDiagnostic("playback.seek_hold_ceiling_escalated", fields: [
                    "target": .millisecondsBucket(target),
                ])
                beginReconnectStatus(afterPlexSeek: plexSeekHoldGeneration == seekHold.generation)
            }
            return
        }
        // The old scene still plays, and its clock is past the target of every jump back.
        guard !isJumpWaiting else { return }
        let secs = player.currentTime().seconds
        guard secs.isFinite, secs > 0 else { return }
        let liveMs = Int(secs * 1000)
        // Slack covers segment-boundary snapping on HLS reopens (the transcoder may start the
        // stream a beat before the exact target). Landing at/after target — or within slack
        // below it — means the rebuild reached the user's position.
        if liveMs >= target - 1500 {
            setSeeking(false)
        }
    }

    /// One-time resume target (ms) applied on the FIRST `start()` instead of the item's saved
    /// `viewOffset`. Recovery doesn't use it: Retry restarts this controller's stream in place
    /// through `PlaybackRestartIntent`.
    var initialResumeMsOverride: Int? { plexSession?.initialResumeMsOverride }

    /// Best-effort current playhead (ms), used to restart the stream after a failure without
    /// losing the user's position. Once playback has actually started, trust AVPlayer's live
    /// clock even when it is exactly zero — a failed/restarted HLS item can play from true 0:00
    /// while `pendingResumeMs` still contains the old resume/seek target, and the chrome must not
    /// stay pinned to that stale value.
    var currentResumeMs: Int {
        // The old scene still plays while a jump waits, but the viewer has already left it.
        if isJumpWaiting, let seekHoldTargetMs { return seekHoldTargetMs }
        if let live = livePlaybackClockMs {
            rememberTrustworthyPlaybackPosition(live,
                                                cause: .currentResumeLive,
                                                allowsNearZero: false)
            noteResumeClockDesyncIfNeeded(liveMs: live)
            return live
        }
        // During an in-flight user seek the live clock is briefly invalid (item detached for a
        // reopen, or pre-prime); fall back to the seek target rather than the stale offset so the
        // scrubber/resume position never regresses to the OLD position (GH #110).
        if isSeeking, let seekHoldTargetMs { return seekHoldTargetMs }
        return pendingResumeMs ?? item.viewOffset ?? 0
    }

    /// AVPlayer's current clock when it is trustworthy for user-facing chrome. Before the first
    /// playback signal, a zero clock can just mean "the item has not primed yet", so the chrome may
    /// temporarily show the pending resume target. After `.playing` / observed playback, zero is a
    /// real clock value and must win over stale resume state.
    var livePlaybackClockMs: Int? {
        guard let ms = rawPlayerClockMs else { return nil }
        let secs = Double(ms) / 1000.0
        if secs > 0 || hasObservedPlayback || currentTimeControlStatus == .playing {
            return ms
        }
        return nil
    }

    var rawPlayerClockMs: Int? {
        let secs = player.currentTime().seconds
        guard secs.isFinite else { return nil }
        return max(0, Int((secs * 1000).rounded()))
    }

    func setPendingResumeMs(_ ms: Int?,
                                    cause: PlaybackPositionCause,
                                    allowsNearZero: Bool = false) {
        let preservesExplicitNearZero = ms != nil
            && pendingResumeMs == ms
            && pendingResumeSample?.permitsNearZero == true
        pendingResumeSample = ms.map {
            PlaybackPositionSample(positionMs: $0,
                                   capturedAt: ProcessInfo.processInfo.systemUptime,
                                   cause: cause,
                                   permitsNearZero: allowsNearZero || preservesExplicitNearZero)
        }
    }

    func stampPlaybackTarget(_ ms: Int,
                             cause: PlaybackPositionCause,
                             allowsNearZero: Bool = true) {
        setPendingResumeMs(ms, cause: cause, allowsNearZero: allowsNearZero)
        rememberTrustworthyPlaybackPosition(ms, cause: cause, allowsNearZero: allowsNearZero)
    }

    func rememberTrustworthyPlaybackPosition(_ ms: Int,
                                                     cause: PlaybackPositionCause,
                                                     allowsNearZero: Bool = false) {
        let clamped = max(0, ms)
        if clamped <= Self.transientZeroPlayheadThresholdMs,
           !allowsNearZero,
           isTransientZeroComparedToKnownPlayhead(clamped) {
            return
        }
        lastTrustworthyPlaybackSample = PlaybackPositionSample(
            positionMs: clamped,
            capturedAt: ProcessInfo.processInfo.systemUptime,
            cause: cause,
            permitsNearZero: allowsNearZero)
    }

    func isTransientZeroComparedToKnownPlayhead(_ ms: Int) -> Bool {
        PlaybackPositionResolver.isTransientNearZero(
            ms,
            seekHold: seekHold,
            pending: pendingResumeSample,
            lastTrustworthy: lastTrustworthyPlaybackSample,
            savedOffsetMs: item.viewOffset)
    }

    func shouldUseLivePlayheadForRestart(_ ms: Int) -> Bool {
        ms > Self.transientZeroPlayheadThresholdMs
            || !isTransientZeroComparedToKnownPlayhead(ms)
    }

    func positionSnapshotDiagnosticFields(
        _ snapshot: PlaybackPositionSnapshot
    ) -> [String: DiagnosticFieldValue] {
        [
            "playhead_snapshot_source": .label(snapshot.selected.cause.diagnosticLabel),
            "raw_live_position": .millisecondsBucket(snapshot.rawLive?.positionMs),
            "pending_resume": .millisecondsBucket(snapshot.pending?.positionMs),
            "pending_resume_source": .label(snapshot.pending?.cause.diagnosticLabel),
            "last_trustworthy_position": .millisecondsBucket(snapshot.lastTrustworthy?.positionMs),
            "last_trustworthy_source": .label(snapshot.lastTrustworthy?.cause.diagnosticLabel),
            "transient_zero_suppressed": .bool(snapshot.suppressedTransientZero),
            "has_current_item": .bool(snapshot.hasCurrentItem),
            "item_preparation_in_progress": .bool(snapshot.itemPreparationInProgress),
            "time_control_status": .label(snapshot.timeControlStatusLabel),
        ]
    }

    /// Build one canonical restart snapshot from typed evidence captured on the same actor turn.
    func playheadSnapshotForRestart(
        cause: PlaybackTransitionCause
    ) -> PlaybackPositionSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let rawLive = rawPlayerClockMs.map {
            PlaybackPositionSample(positionMs: $0,
                                   capturedAt: now,
                                   cause: .restartRawLive(cause))
        }
        let suppressedTransientZero = rawLive.map {
            $0.positionMs <= Self.transientZeroPlayheadThresholdMs
                && isTransientZeroComparedToKnownPlayhead($0.positionMs)
        } ?? false

        func snapshot(_ selected: PlaybackPositionSample) -> PlaybackPositionSnapshot {
            PlaybackPositionSnapshot(selected: selected,
                                     rawLive: rawLive,
                                     pending: pendingResumeSample,
                                     lastTrustworthy: lastTrustworthyPlaybackSample,
                                     suppressedTransientZero: suppressedTransientZero,
                                     hasCurrentItem: player.currentItem != nil,
                                     itemPreparationInProgress: itemPreparationInProgress,
                                     timeControlStatusLabel: Self.timeControlStatusLabel(player.timeControlStatus))
        }

        if let target = seekHold.target {
            let selected = PlaybackPositionSample(positionMs: target.positionMs,
                                                  capturedAt: now,
                                                  cause: .restartSeekHold(cause),
                                                  permitsNearZero: true)
            rememberTrustworthyPlaybackPosition(selected.positionMs,
                                                cause: selected.cause,
                                                allowsNearZero: true)
            return snapshot(selected)
        }

        if let rawLive, shouldUseLivePlayheadForRestart(rawLive.positionMs) {
            rememberTrustworthyPlaybackPosition(rawLive.positionMs,
                                                cause: rawLive.cause,
                                                allowsNearZero: false)
            return snapshot(rawLive)
        }

        if let fallback = PlaybackPositionResolver.bestKnownFallback(
            pending: pendingResumeSample,
            lastTrustworthy: lastTrustworthyPlaybackSample) {
            return snapshot(fallback)
        }

        let selected = PlaybackPositionSample(
            positionMs: item.viewOffset ?? 0,
            capturedAt: now,
            cause: item.viewOffset == nil ? .zeroDefault : .itemViewOffset)
        return snapshot(selected)
    }

    func noteResumeClockDesyncIfNeeded(liveMs: Int) {
        guard !didLogResumeClockDesync,
              !isSeeking,
              (hasObservedPlayback || currentTimeControlStatus == .playing),
              let pending = pendingResumeMs,
              pending > 10_000,
              liveMs + 10_000 < pending else { return }
        didLogResumeClockDesync = true
        if isTransientZeroComparedToKnownPlayhead(liveMs) {
            recordPlaybackDiagnostic("playback.resume_clock_desync_suppressed", fields: [
                "live_position": .millisecondsBucket(liveMs),
                "pending_resume": .millisecondsBucket(pending),
                "last_trustworthy_position": .millisecondsBucket(lastTrustworthyPlaybackMs),
                "item_generation": .int(currentPlayerItemGeneration),
                "time_control_status": .label(Self.timeControlStatusLabel(player.timeControlStatus)),
            ])
            NSLog("PlaybackController: suppressing transient zero live clock (%dms) behind pending resume (%dms)",
                  liveMs, pending)
            return
        }
        recordPlaybackDiagnostic("playback.resume_clock_desync", fields: [
            "live_position": .millisecondsBucket(liveMs),
            "pending_resume": .millisecondsBucket(pending),
            "item_generation": .int(currentPlayerItemGeneration),
            "time_control_status": .label(Self.timeControlStatusLabel(player.timeControlStatus)),
        ])
        NSLog("PlaybackController: AVPlayer live clock (%dms) is behind pending resume (%dms); trusting live clock",
              liveMs, pending)
        stampPlaybackTarget(liveMs, cause: .resumeClockDesyncLive, allowsNearZero: false)
    }

    // MARK: - Zombie-playback detector (starved rebuild reporting `.playing`)

    /// Live-clock baseline for the zombie-playback check: last observed position (ms) and when
    /// it was recorded. A starved post-seek transcode can leave AVPlayer reporting `.playing`
    /// while it reloads a segment-less playlist forever (kFigAssetError_TrackNotFound ~1/s,
    /// seen live on iPad): the fake `.playing` transition cancels the stall watchdog, clears
    /// the buffering overlay, AND releases the seek hold (the item clock parks at the target),
    /// so every `.waiting`-keyed safety net goes dark. The 500ms scrubber tick polls this
    /// instead: `.playing` with a clock that hasn't advanced for `zombiePlaybackTimeoutSeconds`
    /// is not playback — escalate to the visible reconnect path (spinner now, Retry via the
    /// 20s reconnect watchdog). Genuine recovery cancels it at the next real `.playing`
    /// transition, and any clock advance re-seeds the baseline.
    var zombieClockBaselineMs: Int?
    var zombieClockBaselineAt: TimeInterval?
    let zombiePlaybackTimeoutSeconds: TimeInterval = 8
    /// Minimum cumulative clock advance (ms) that counts as real progress. Cumulative, so slow
    /// playback rates still clear it across ticks; jitter on a parked clock stays below it.
    let zombieClockAdvanceThresholdMs = 350

    /// Called from the 500ms scrubber tick alongside `releaseSeekHoldIfLanded`.
    func detectZombiePlaybackIfStuck() {
        guard player.timeControlStatus == .playing,
              !userWantsPaused, !transport.pauseRequested,
              !isSeeking,
              !playbackError.isFailed,
              player.rate > 0 else {
            zombieClockBaselineMs = nil
            zombieClockBaselineAt = nil
            return
        }
        let secs = player.currentTime().seconds
        guard secs.isFinite else { return }
        let nowMs = Int(secs * 1000)
        let now = ProcessInfo.processInfo.systemUptime
        guard let baseMs = zombieClockBaselineMs, let baseAt = zombieClockBaselineAt else {
            zombieClockBaselineMs = nowMs
            zombieClockBaselineAt = now
            return
        }
        if abs(nowMs - baseMs) > zombieClockAdvanceThresholdMs {
            zombieClockBaselineMs = nowMs
            zombieClockBaselineAt = now
            // The clock moving again after a zombie escalation IS the recovery: the player
            // never left `.playing`, so no KVO transition will fire to clear the overlay —
            // this tick is the only signal.
            if reconnectInProgress { finishReconnectStatus() }
            return
        }
        guard !reconnectInProgress, now - baseAt >= zombiePlaybackTimeoutSeconds else { return }
        recordPlaybackDiagnostic("playback.zombie_playback_detected", fields: [
            "position": .millisecondsBucket(nowMs),
            "stuck_seconds": .int(Int(now - baseAt)),
        ])
        NSLog("PlaybackController: .playing with frozen clock for %.0fs — escalating to reconnect",
              now - baseAt)
        beginReconnectStatus()
    }

    /// Whether this session is streaming (vs local file). Drives which menus the
    /// player surface offers (quality reload only makes sense for streaming).
    var isStreaming: Bool { sessionSource.kind == .plex }

    /// Whether this session can reopen its media stream at a new quality.
    /// Plex uses its universal-transcode start path; backend-resolved playback (Jellyfin/Emby)
    /// can provide a reopener closure without pretending to be a Plex timeline session.
    var supportsQualityReload: Bool { sessionSource.supportsStreamReopen }

    /// Whether the Audio tab should use backend/container metadata instead of AVFoundation's
    /// currently-loaded audible group. Plex and MediaBrowser backends expose alternate tracks in media
    /// metadata and require a stream reopen/rebuild to switch tracks; local downloads still use
    /// AVFoundation because the whole playable file is already on disk.
    var supportsMetadataAudioSelection: Bool { sessionSource.kind != .offline }

    var usesEmbyNativeHLSTimeline: Bool {
        usesEmbyHEVCSDRNativeTimeline || (mediaBrowserSession?.backend == .emby && mediaBrowserVideoCopyEnforced &&
            EmbyVideoCopyPolicy.usesTransportStreamRecovery(videoCodec: remoteSourceMetadata?.videoCodec,
                                                          prefersStaticRecovery: preferEmbyVideoCopyHLS))
    }

    var seekStreamKind: RemoteSeekModePolicy.StreamKind {
        if usesEmbyNativeHLSTimeline { return .mediaBrowserDirectOrStatic }
        return RemoteSeekModePolicy.streamKind(isLocalFile: sessionSource.kind == .offline,
                                        isPlexStreaming: isStreaming,
                                        isPlexVideoCopyLane: maxVideoBitrateKbps <= 0,
                                        hasRemoteStream: sessionSource.kind == .mediaBrowser,
                                        mediaBrowserPlayMethod: remotePlayMethod)
    }

    var supportsSeekReprime: Bool {
        RemoteSeekModePolicy.supportsOutOfBufferReopen(streamKind: seekStreamKind)
    }

    /// Chapter markers for the current item, if Plex provided any. Empty when none —
    /// the player hides the Chapters menu in that case.
    ///
    /// Seeded from the launching item, but that copy often comes from a listing payload
    /// that omits chapters — `DetailView` backfills them with an async metadata refresh,
    /// and tapping Play can beat that round-trip (seen live as a missing Chapters tab).
    /// `loadChaptersIfNeeded()` makes the player independent of the caller's copy.
    ///
    /// NOTE: visionOS's AVKit does NOT expose `AVNavigationMarkersGroup` /
    /// `AVPlayerItem.navigationMarkerGroups` (tvOS/iOS only), so native scrubber chapter
    /// ticks are unavailable here; we surface chapters via the custom Chapters tab and
    /// seek the playhead directly.
    private(set) var chapters: [Chapter]

    /// Decoded chapter thumbnails for this item's playback session. Owned here rather than by the
    /// Chapters panel so closing and reopening the panel renders warm instead of re-fetching every
    /// card through the 1 request/s side-asset pacer. Released in `stop()`; Up Next builds a new
    /// controller, so a new item never sees the previous item's images.
    let chapterThumbnailCache: ChapterThumbnailImageCache
    /// Background warm-up of `chapterThumbnailCache`, armed after playback reaches `.playing`.
    let chapterThumbnailPrefetcher: ChapterThumbnailPrefetcher
    /// Startup grace before chapter prefetch, so it never competes with stream startup.
    static let chapterThumbnailPrefetchDelay: Duration = .seconds(5)

    /// Full-metadata copy backfilled by `loadChaptersIfNeeded()`. The launching item is
    /// often a listing copy that omits chapters AND `Media>Part>Stream` (the Audio tab's
    /// data source — live: "No audio track metadata" on a multi-track movie). Everything
    /// that mines part/stream metadata should prefer this over `item`.
    var refreshedItem: MediaItem?

    /// Fetch full metadata (`includeChapters`/`includeMarkers`) when the launching item
    /// carried no chapters or no audio-stream metadata — see `chapters`/`refreshedItem`.
    /// Returns `true` when chapters or audio streams were newly populated so the control
    /// surface can re-install the info tabs. Also re-derives the Skip Intro/Credits
    /// ranges, which ride the same race.
    func loadChaptersIfNeeded() async -> Bool {
        let needChapters = chapters.isEmpty
        let needStreams = streamingPart?.audioStreams.isEmpty ?? true
        guard isStreaming, needChapters || needStreams, let server, let token else { return false }
        let browseSession = BackendSession(kind: .plex, baseURL: server, token: token)
        guard let service = try? PlexBrowseService(
            session: browseSession,
            identity: identity,
            client: client
        ), let full = try? await service.metadata(ratingKey: item.ratingKey) else { return false }
        refreshedItem = full
        if let markers = full.markers, !markers.isEmpty {
            skipRanges = Self.deriveSkipRanges(from: markers)
        }
        var updated = false
        if needChapters, let fetched = full.chapters, !fetched.isEmpty {
            chapters = fetched
            updated = true
            armChapterThumbnailPrefetchIfReady()
        }
        if needStreams, streamingPart?.audioStreams.isEmpty == false {
            updated = true
        }
        return updated
    }

    /// Skippable intro/credits ranges derived from the item's Plex markers (#14), in
    /// SECONDS. Seeded from `item.markers` (markers don't change across a Quality reload
    /// of the same item), and re-derived by `loadChaptersIfNeeded()` when the launching
    /// item was a markerless listing copy. Commercial and `.other` markers are
    /// intentionally excluded — only intro/credits get a Skip button. `endSeconds` is the
    /// seek target when the user taps Skip.
    struct SkipRange {
        let kind: SkipMarkerState.Kind
        let startSeconds: Double
        let endSeconds: Double
    }
    lazy var skipRanges: [SkipRange] = Self.deriveSkipRanges(from: item.markers)

    /// Build the SECONDS-based skip ranges from raw Plex markers. Keeps only intro/credits
    /// with a valid `[start, end)` window; commercial/other are dropped (they don't get a
    /// Skip button per the feature spec).
    static func deriveSkipRanges(from markers: [Marker]?) -> [SkipRange] {
        guard let markers else { return [] }
        return markers.compactMap { marker -> SkipRange? in
            let kind: SkipMarkerState.Kind
            switch marker.kind {
            case .intro: kind = .intro
            case .credits: kind = .credits
            case .commercial, .other: return nil
            }
            guard let startMs = marker.startTimeOffset,
                  let endMs = marker.endTimeOffset,
                  endMs > startMs else { return nil }
            return SkipRange(kind: kind,
                             startSeconds: Double(startMs) / 1000,
                             endSeconds: Double(endMs) / 1000)
        }
    }

    /// Tail (seconds) subtracted from a marker's end before we clear the button, so it
    /// doesn't flicker off exactly at the boundary while the playhead drifts across it.
    let skipMarkerTailSeconds: Double = 1.0

    /// How often (seconds) the periodic time observer fires.
    let timelineIntervalSeconds: Double = 10

    /// Track selections read and persist within the controller's preference domain.
    @ObservationIgnored var trackPreferenceDefaults: UserDefaults

    /// After a successful metadata-driven audio switch, the locally-known active stream id.
    /// For Plex this is `Stream.id` (sent to the part-selection endpoint); for Jellyfin-backed
    /// items our adapter maps it to `MediaStream.Index` (sent back through PlaybackInfo as
    /// `AudioStreamIndex`). The item snapshot's `selected` flags are stale after a switch, so
    /// the loader prefers this override when rebuilding the checkmarked list.
    var audioStreamIDOverride: Int?

    /// Reserved for the same backend-reopen path as audio once subtitle metadata selection is
    /// promoted beyond AVFoundation's currently-loaded legible group. Keeping the request shape
    /// shared now prevents another one-off Jellyfin closure later.
    var subtitleSelectionOverride: BackendSubtitleSelection?

    /// Fresh control-plane client for a retry/rebuild after the stream wedged (#33).
    var makeRecoveryClient: (ClientIdentity) -> PlexClient = { PlexClient.recovery(identity: $0) }

    var reconnectWatchdogSeconds: TimeInterval = 20

    /// How long (seconds) a continuous stall may last before we treat it as a failure. Generous
    /// enough not to trip a slow-but-working initial prime, short enough to replace AVKit's dead
    /// placeholder glyph with a recoverable Retry promptly.
    let stallTimeoutSeconds: TimeInterval = 15
    let directPlayMaximumStallTimeoutSeconds: TimeInterval = 90
    let remoteTranscodeStallTimeoutSeconds: TimeInterval = 45

    struct StallProgressSignature: Equatable {
        let transferredBytes: Int64
        let loadedEndMs: Int
    }

    var stallProgressBaseline: StallProgressSignature?
    var stallWaitingSince: TimeInterval?
    /// Tests replace what the player has received, because no media arrives there.
    @ObservationIgnored var receivedMediaForTesting: (() -> StallProgressSignature)?

    func applyAdaptiveMaxVideoBitrateKbps(_ kbps: Int) {
        maxVideoBitrateKbps = kbps
    }

    // MARK: - Init

    /// Construct one controller from exactly one typed playback authority.
    init(item: MediaItem,
         sessionSource: PlaybackSessionSource,
         identity: ClientIdentity,
         client: PlexClient,
         maxVideoBitrateKbps: Int = 8000,
         qualityDefaultsKey: String = PlaybackPreferences.Keys.legacyQualityKbps,
         mediaIndex: Int = 0,
         initialAudioStreamIndex: Int? = nil,
         initialSubtitleStreamIndex: Int? = nil,
         offlineSubtitleCueLoader: @escaping OfflineSubtitleCueLoader = OfflineSubtitleCueLoading.live,
         plexAudioStreamSelector: PlexAudioStreamSelector? = nil,
         trackPreferenceDefaults: UserDefaults = .standard) {
        self.trackPreferenceDefaults = trackPreferenceDefaults
        self.item = item
        self.sessionSource = sessionSource
        self.identity = identity
        self.client = client
        self.offlineSubtitleCueLoader = offlineSubtitleCueLoader
        self.plexAudioStreamSelector = plexAudioStreamSelector
        self.maxVideoBitrateKbps = maxVideoBitrateKbps
        self.userSelectedMaxVideoBitrateKbps = maxVideoBitrateKbps
        self.qualityDefaultsKey = qualityDefaultsKey
        // Offline playback already owns one concrete local file rather than a selectable Media.
        self.mediaIndex = sessionSource.kind == .offline ? 0 : mediaIndex
        self.chapters = item.chapters ?? []
        let chapterThumbnailCache = ChapterThumbnailImageCache()
        self.chapterThumbnailCache = chapterThumbnailCache
        self.chapterThumbnailPrefetcher = ChapterThumbnailPrefetcher(cache: chapterThumbnailCache)
        self.speedState.speed = self.playbackSpeed
        self.audioStreamIDOverride = initialAudioStreamIndex
        switch sessionSource.kind {
        case .mediaBrowser:
            self.subtitleSelectionOverride = BackendSubtitleSelection.mediaBrowserWireValue(
                initialSubtitleStreamIndex)
        case .plex:
            self.subtitleSelectionOverride = BackendSubtitleSelection.plexWireValue(
                initialSubtitleStreamIndex)
        case .offline:
            self.subtitleSelectionOverride = nil
        }
        // GH #196: MediaBrowser services enforce the same verdict on PlaybackInfo; retain it in
        // the controller so the first-frame watchdog and Stats decision describe that lane.
        if sessionSource.kind == .mediaBrowser,
           case .forceToneMapTranscode(let reason) = DolbyVisionGuard.verdict(for: item) {
            self.dvGuardReason = reason
        }
    }

    // MARK: - Lifecycle

    /// Begin playback. Safe to call once; subsequent calls are ignored.
    func start() {
        guard !started else { return }
        #if DEBUG
        debugCleanupRequested = false
        #endif
        playbackGeneration += 1
        started = true
        let pathMode = sessionSource.pathMode
        playbackStartupSpan = PerformanceInstrumentation.begin(.playbackStartup,
                                                                backend: performanceBackendLabel,
                                                                fields: [
                                                                    "path_mode": pathMode,
                                                                    "resume": initialResumeMsOverride ?? item.viewOffset ?? 0,
                                                                    "quality_kbps": maxVideoBitrateKbps,
                                                                ])
        if AppDiagnostics.isEnabled {
            var fields: [String: DiagnosticFieldValue] = [
                "path_mode": .label(pathMode),
                "initial_resume": .millisecondsBucket(initialResumeMsOverride ?? item.viewOffset),
            ]
            fields.merge(sourceDiagnosticFields()) { _, new in new }
            recordPlaybackDiagnostic("playback.session_start", fields: fields)
        }
        refreshVideoNowPlayingMetadata(
            elapsedMillisecondsOverride: initialResumeMsOverride ?? item.viewOffset,
            playbackRateOverride: 0)
        // `load` installs them again for each item. Until then only the background counts.
        audioSession.installObservers(isCurrent: { false }, isOpen: { [weak self] in
            self?.offlinePlaybackClosed == false
        })
        switch sessionSource {
        case .offline(let session):
            loadLocalFile(session.fileURL)
        case .mediaBrowser(let session):
            beginRemoteStream(session.initialStreamURL,
                              headers: session.httpHeaders,
                              resumeOffsetMs: item.viewOffset,
                              playMethod: session.playMethod)
        case .plex(let session):
            // Use the resume override on first start when present; otherwise startStreaming
            // falls back to the item's saved offset.
            // First start of this controller: no previous job to stop or replace.
            beginStreaming(resumeOffsetMsOverride: session.initialResumeMsOverride,
                           stoppingPreviousTranscode: false,
                           keepingSession: true)
        }
    }

    /// Tear down observers and report a final `stopped` timeline. Call from the
    /// view's `dismantle`.
    func stop() {
        // Presentation closures can retain their view/session graph. Release them even when
        // the stopped controller is intentionally kept alive for diagnostics or final reporting.
        onAdvanceToNext = nil
        onPlaybackEnded = nil
        onPlaybackActive = nil
        offlinePlaybackClosed = true
        adaptiveNetworkWatcher = nil
        cancelPausedKeepalive(reason: "stop")
        chapterThumbnailPrefetcher.cancel()
        chapterThumbnailCache.removeAll()
        failureRetryTask?.cancel()
        failureRetryTask = nil
        // Revoke both queued and in-flight audio mutations before any await can
        // publish preferences or reopen playback after teardown.
        metadataAudioSelectionStopped = true
        metadataAudioSelectionAuthority.invalidate()
        #if DEBUG
        debugCleanupRequested = true
        #endif
        videoTranscodeConsent.generation = nil
        preferEmbyVideoCopyHLS = false
        usesEmbyHEVCSDRNativeTimeline = false
        videoTranscodeApprovedForCurrentItem = false
        captionAppearance.stopPreview()
        // Invalidate callbacks before doing any final reporting. Observer removal cannot retract
        // a KVO/notification/time callback that has already queued its MainActor continuation.
        playbackGeneration += 1
        let terminalLiveClock = rawPlayerClockMs.map {
            PlaybackPositionSample(positionMs: $0,
                                   capturedAt: ProcessInfo.processInfo.systemUptime,
                                   cause: .currentResumeLive)
        }
        let terminalProgressMs = PlaybackPositionResolver.terminalPosition(
            live: terminalLiveClock,
            liveIsTrustworthy: terminalLiveClock.map {
                shouldUseLivePlayheadForRestart($0.positionMs)
            } ?? false,
            seekHold: seekHold,
            lastTrustworthy: lastTrustworthyPlaybackSample,
            savedOffsetMs: item.viewOffset)
        maybeRecordDiagnosticSnapshot(force: true)
        recordPlaybackDiagnostic("playback.session_stop", fields: [
            "resume": .millisecondsBucket(terminalProgressMs),
            "sent_transcode_stop": .bool(sentTranscodeStop),
        ])
        playbackItemLoadSpan?.end(result: "cancelled", fields: ["path_mode": performancePathMode])
        playbackItemLoadSpan = nil
        playbackStartupSpan?.end(result: "cancelled", fields: ["path_mode": performancePathMode])
        playbackStartupSpan = nil
        interactionTimingTask?.cancel()
        interactionTimingTask = nil
        cancelTargetConversion()
        playbackTask?.cancel()
        playbackTask = nil
        setSeeking(false)
        endReconnectStatus()
        endItemPreparation()
        upNextTask?.cancel()
        upNextTask = nil
        stopRemoteHLSProxyIfNeeded()
        timeline.report(state: .stopped, force: true, positionMs: terminalProgressMs)
        // Exiting during end credits / past 90% before the next heartbeat still marks the item
        // watched (after the stopped report so Jellyfin/Emby keep the played state).
        timeline.scrobbleOnExitIfWatched(
            positionMs: terminalProgressMs,
            creditsStartCandidatesMs: skipRanges.filter { $0.kind == .credits }
                .map { Int($0.startSeconds * 1000) })
        // Home re-reads Continue Watching / On Deck after a debounce (HomeInPlaceRefreshPolicy).
        NotificationCenter.default.post(name: .labstreamVideoPlaybackDidStop, object: nil)
        if let close = offlineSession?.onPlaybackClose {
            close(terminalProgressMs, item.duration)
        } else {
            localPlaybackProgress?(terminalProgressMs, item.duration)
        }
        player.pause()
        removeObservers()
        // Pausing does not cancel AVFoundation's HLS fetches. Release the stopped item
        // after capturing/reporting its final position and invalidating callbacks, so it
        // cannot keep requesting segments from the server session we are about to stop.
        player.replaceCurrentItem(with: nil)
        sendTranscodeStop()
        stopRemoteSessionIfNeeded()
        cancelPendingFinalTargetRebuild()
        if let activeFinalTargetRebuildGeneration {
            finalTargetRebuildPolicy.cancelRebuild(generation: activeFinalTargetRebuildGeneration)
            self.activeFinalTargetRebuildGeneration = nil
        }
        finalTargetRebuildPolicy.reset()
        stopVideoNowPlayingSession()
        refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: terminalProgressMs,
                                       playbackRateOverride: 0)
        // Tear down the session/lifecycle observers (kept separate from the per-item
        // observers above) and release the audio session, notifying other apps so they can
        // resume (#17).
        audioSession.removeObservers()
        audioSession.deactivate()
    }

    func recordLocalPlaybackPosition(_ positionMs: Int? = nil) {
        guard !offlinePlaybackClosed, let localPlaybackProgress else { return }
        localPlaybackProgress(positionMs ?? currentResumeMs, item.duration)
    }

    var pendingStopTasks: [Task<Void, Never>] = []
    var failureRetryTask: Task<Void, Never>?
    /// How long a failed attempt's exact-session stop is tracked before it counts as
    /// unconfirmed (#539). Plex sends it on its own client with this bound, past the 5 s
    /// timeout of the recovery client Retry switches to. A judgment call: long enough for a
    /// slow server to answer, short enough that Retry is not held for the default 60 s.
    /// Internal so tests can shorten it.
    var failedAttemptStopTimeout: TimeInterval = 30
    /// Bound on `stopPreviousTranscode` before an in-place restart proceeds; internal so tests can shorten it.
    @ObservationIgnored var stopPreviousTranscodeTimeout: Duration = .seconds(2)
    /// The bound on the one re-sent stop a Retry tap makes when the failure's stop is still
    /// unconfirmed (#539). Also a judgment call: the user is waiting on the tap.
    var failedAttemptRestopTimeout: TimeInterval = 10
    /// The current failure's exact-session stop timed out, failed, or never connected (#539).
    /// Such a request may still reach the server and end the session or, under a reused id, a
    /// replacement started after it. Retry does not mint a replacement while it is set: it
    /// re-sends the stop once and proceeds only on confirmation, as Emby's barrier re-runs a
    /// retained failed stop. Reset by each failure and cleared on confirmation.
    var failedAttemptStopUnconfirmed = false
    /// The current failure's MediaBrowser exact-session stop, kept after `didStop` so Retry can
    /// re-send it (as `EmbyReopenStopBarrier` keeps `operation`). Plex re-sends by session id.
    var failedAttemptSessionStop: (@MainActor () async -> Bool)?

    /// The generation of a restart (`beginStreaming` / `reopenRemoteStream`) whose task body is
    /// still running (#539). `playbackTask` is not cleared when its task ends, so it cannot say
    /// whether a restart is under way. The task clears this on exit while its generation is
    /// current; a newer generation makes a stale value harmless.
    var restartInFlightGeneration: Int?
    /// When the server was last asked to restart the stream. A jump soon after it waits for the
    /// settle window even when it is a single one, so restarts cannot stack (#27, #683).
    @ObservationIgnored var lastRestartUptime: TimeInterval?
    var restartInFlight: Bool { restartInFlightGeneration == playbackGeneration }

    func endRestartInFlight(generation: Int) {
        if restartInFlightGeneration == generation { restartInFlightGeneration = nil }
    }

    /// Bumped by every `surfaceFailure`: the failure a tracked stop outcome belongs to (#539).
    /// Keyed on the failure, not `playbackGeneration`, so a generation bump between the failure
    /// and its stop's timeout cannot discard the outcome.
    var failureEpoch = 0

    /// Retry or a change from the error overlay found the failure's stop still unconfirmed
    /// after its one re-send (#539): keep the failure as LS-PB-008, start nothing.
    func surfaceUnconfirmedFailedAttemptStop(restartInFlight: Bool) {
        recordPlaybackDiagnostic("playback.retry_refused", fields: [
            "failure_code": .label(PlaybackFailure.Code.priorSessionStopUnconfirmed.rawValue),
            "restart_in_flight": .bool(restartInFlight),
        ])
        playbackError.set(PlaybackFailure(code: .priorSessionStopUnconfirmed))
        // A restart that is genuinely running owns the reconnect status.
        if !restartInFlight { endReconnectStatus() }
        updateTransportStatus()
    }

    enum FailedAttemptStopJoin: Equatable {
        /// The failure's stop is confirmed (now or by the re-sent stop): a replacement may start.
        case confirmed
        /// Still unconfirmed after one bounded re-send: surface LS-PB-008.
        case unconfirmed
        /// Unconfirmed, and a restart from the error overlay is running under this session, so
        /// no stop is re-sent (it could end the job that restart starts).
        case restartInFlight
        /// Cancelled or another generation took over while waiting: do nothing.
        case superseded
    }

    /// Join the failure's cleanup before minting a replacement (#539). Joins `pendingStopTasks`;
    /// if the failure's exact-session stop is unconfirmed, re-sends it once, bounded by
    /// `failedAttemptRestopTimeout`, and re-checks the generation and cancellation after every
    /// await. For Retry and for the restart-from-failure path.
    func joinFailedAttemptStop(generation: Int) async -> FailedAttemptStopJoin {
        await waitForPendingStopRequests()
        guard !Task.isCancelled, playbackGeneration == generation else { return .superseded }
        guard failedAttemptStopUnconfirmed else { return .confirmed }
        // A restart started from the error overlay is already under way under this session:
        // a stop sent now could end the job it is starting. Report, do not re-send.
        guard !restartInFlight else { return .restartInFlight }
        recordPlaybackDiagnostic("playback.failed_stop_resent")
        let confirmed = await resendFailedAttemptStop()
        guard !Task.isCancelled, playbackGeneration == generation else { return .superseded }
        recordPlaybackDiagnostic("playback.failed_stop_resent_result", fields: [
            "confirmed": .bool(confirmed),
        ])
        guard confirmed else { return .unconfirmed }
        return .confirmed
    }

    /// One bounded re-send of the failure's exact-session stop, as a `pendingStopTasks` entry
    /// so Close joins it too. It bypasses `sentTranscodeStop`, which only guards the final stop.
    func resendFailedAttemptStop() async -> Bool {
        let timeout = failedAttemptRestopTimeout
        let operation: @MainActor () async -> Bool
        if let stop = failedAttemptSessionStop {
            operation = { await Self.firstResult(within: timeout, stop) }
        } else if let plexStop = plexFailedAttemptStop(timeout: timeout) {
            operation = plexStop
        } else {
            return false
        }
        let epoch = failureEpoch
        let completion = Task { @MainActor in
            let confirmed = await operation()
            if confirmed, self.failureEpoch == epoch { self.failedAttemptStopUnconfirmed = false }
            return confirmed
        }
        pendingStopTasks.append(Task { _ = await completion.value })
        return await completion.value
    }

    /// `op`'s answer, or false once `seconds` pass. The bound holds only if `op` honours
    /// cancellation: `group` waits for both children, so a stop callback that ignored it would
    /// hold the tap until its own request timeout. `stopActiveEncodingNow`'s URLSession request
    /// is cancelled with its task.
    static func firstResult(within seconds: TimeInterval,
                                    _ op: @escaping @MainActor () async -> Bool) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Join teardown already started by stop(); used before a probe publishes its terminal report.
    /// Completion means requests finished, not that the server has no workers.
    func waitForPendingStopRequests() async {
        let tasks = pendingStopTasks
        for task in tasks { await task.value }
    }

    /// Transfers an acknowledged-only callback together with its legacy aliases, once.
    func beginEmbySessionStop(_ session: MediaBrowserPlaybackSession) -> Task<Bool, Never>? {
        guard session.backend == .emby else { return nil }
        if !session.didStop, let stop = session.onStopAcknowledged {
            var owned: (() async -> Bool)? = stop
            session.onStop = nil
            session.onStopAndWait = nil
            session.onStopAcknowledged = nil
            session.didStop = true
            return embyReopenStopBarrier.begin(stop: &owned)
        }
        return embyReopenStopBarrier.currentTicket
    }

    /// `tracksFailedAttempt`: a failure's stop whose acknowledgement Retry needs (#539). It
    /// uses the acknowledged callback, so a timed-out or failed DELETE is not taken as joined.
    func stopRemoteSessionIfNeeded(tracksFailedAttempt: Bool = false) {
        guard let session = mediaBrowserSession else { return }
        if session.backend == .emby {
            _ = beginEmbySessionStop(session)
            if let barrier = embyReopenStopBarrier.beginFinalStop() {
                pendingStopTasks.append(Task { _ = await barrier.value })
            }
        }
        switch RemoteStreamLifecyclePolicy.finalSessionStopDecision(hasRemoteStream: true,
                                                                    didAlreadyStop: session.didStop) {
        case .stop:
            session.didStop = true
            session.consentStop = nil
            if tracksFailedAttempt, let stop = session.onStopAcknowledged {
                let sessionStop: @MainActor () async -> Bool = { await stop() }
                failedAttemptSessionStop = sessionStop
                trackFailedAttemptStop(sessionStop)
            } else if let stop = session.onStopAndWait {
                pendingStopTasks.append(Task { await stop() })
            } else if let stop = session.onStopAcknowledged {
                pendingStopTasks.append(Task { _ = await stop() })
            } else {
                session.onStop?()
            }
        case .skip:
            // A consent request already sent this session's stop. Its answer is this failure's, so
            // Retry re-sends it if it was not confirmed (#539).
            guard tracksFailedAttempt, let sent = session.consentStop,
                  let stop = session.onStopAcknowledged else { return }
            session.consentStop = nil
            failedAttemptSessionStop = { await stop() }
            trackFailedAttemptStop { await sent.value }
        }
    }

    /// Whether the final `/video/:/transcode/universal/stop` was already fired for the current
    /// transcode, so repeated teardowns (dismantle + explicit stop paths) send it exactly once.
    /// Cleared by `beginStreaming` when a new transcode is started (#527).
    var sentTranscodeStop = false
    /// Restart stops on their way, so a quick second restart waits for one instead of sending it again.
    @ObservationIgnored var plexStopsInFlight: [String: Task<Void, Never>] = [:]
    /// Close has sent its stops, so another teardown sends none.
    @ObservationIgnored var sentFinalPlexStops = false
    /// Which sessions' `start.m3u8` may still reach Plex after their stop (#525).
    @ObservationIgnored var plexLateStart = PlexLateStartPolicy()

    /// Best-effort: tell PMS to kill this session's transcode job. HLS gives the
    /// server no end-of-playback signal, so skipping this orphans a live FFmpeg
    /// process per close/rebuild until the inactivity reaper runs — observed live as
    /// a pile-up of open transcoder sessions on the server. Detached fire-and-forget:
    /// teardown must not block on (or fail with) the network.
    /// `tracksFailedAttempt`: a failure's stop, which Retry must see answered (#539). It goes
    /// out on its own client bounded by `failedAttemptStopTimeout` rather than the control
    /// client's own timeout. A successful stop confirms cleanup. Rejection or transport failure
    /// marks it unconfirmed.
    /// Plex may handle an unanswered start later, so the stops of such sessions are repeated (#525).
    /// That is safe after a failure too: Retry starts a session of its own (#529). Close after a
    /// failure stops again whatever that failure's stops may have missed.
    func sendTranscodeStop(tracksFailedAttempt: Bool = false) {
        guard isStreaming, !sentFinalPlexStops, let server, let token else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if tracksFailedAttempt { plexLateStart.failed(at: now) }
        let late = plexLateStart.unansweredSessions(at: now)
        var sessions = sentTranscodeStop ? unconfirmedPlexStops : unconfirmedPlexStops.union([sessionID])
        if !tracksFailedAttempt { sessions.formUnion(plexLateStart.neverAnswered) }
        guard !sessions.isEmpty || !late.isEmpty else { return }
        sentTranscodeStop = true
        let repeats = late.isEmpty ? nil : repeatPlexStops(of: late, server: server, token: token)
        if tracksFailedAttempt, let stop = plexFailedAttemptStop(timeout: failedAttemptStopTimeout) {
            trackFailedAttemptStop(stop) // Retry waits for this, but not for the repeats.
            return
        }
        sentFinalPlexStops = true
        // No time limit but the client's own: nothing waits for these, and nothing sends them again.
        pendingStopTasks += sessions.map { sendPlexStop(of: $0, server: server, token: token, within: nil) }
        if let repeats { pendingStopTasks.append(repeats) }
    }

    /// The Plex stops for a failed attempt, on a copy of the control client bounded by `timeout`: the
    /// current session and every one still in `unconfirmedPlexStops`. True once all are confirmed.
    /// Not behind `sentTranscodeStop`: Retry's re-send uses it after the failure set the latch.
    func plexFailedAttemptStop(timeout: TimeInterval) -> (@MainActor () async -> Bool)? {
        guard isStreaming, let server, let token else { return nil }
        unconfirmedPlexStops.insert(sessionID)
        let requests = unconfirmedPlexStops.map {
            ($0, TranscodeRequest.stop(server: server, token: token, identity: identity, sessionID: $0))
        }
        let client = self.client
        return { [weak self] in
            let tracked = client.withTimeoutBound(timeout)
            defer { tracked.finishAndInvalidate() }
            return await withTaskGroup(of: (String, Bool).self) { group in
                for (session, request) in requests {
                    group.addTask { (session, await Self.confirmPlexStop(request, on: tracked, within: timeout)) }
                }
                var allConfirmed = true
                for await (session, confirmed) in group {
                    if confirmed { self?.unconfirmedPlexStops.remove(session) } else { allConfirmed = false }
                }
                return allConfirmed
            }
        }
    }

    /// Success confirms a stop. So does a 404: Plex runs nothing under the id at that moment, for
    /// example because the failed start never arrived (#804). `plexLateStart` covers one that still may.
    nonisolated static func confirmPlexStop(_ request: PlexRequest, on client: PlexClient,
                                            within timeout: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        do {
            try await client.send(request, preservingTransportError: true)
            return true
        } catch PlexError.http(404) {
            return true
        } catch is PlexError {
            return false
        } catch let error as URLError where [.cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                                              .notConnectedToInternet].contains(error.code) {
            return false
        } catch {
            // A lost response can hide an accepted stop. Keep its full observation
            // window before allowing a re-send.
            try? await Task.sleep(until: deadline, clock: .continuous)
            return false
        }
    }

    /// Run the failure's exact-session stop as a `pendingStopTasks` entry and record an
    /// unconfirmed outcome before the entry ends, so Retry's join reads it (#539). A late
    /// outcome from an earlier failure (`failureEpoch`) is ignored.
    func trackFailedAttemptStop(_ stop: @escaping @MainActor () async -> Bool) {
        let epoch = failureEpoch
        pendingStopTasks.append(Task { @MainActor [weak self] in
            let confirmed = await stop()
            guard !confirmed, let self, self.failureEpoch == epoch else { return }
            self.failedAttemptStopUnconfirmed = true
        })
    }

    // MARK: - Playback speed (R5)

    /// Apply a new playback rate chosen in the Speed info tab. Persists the choice (so it
    /// survives relaunch and is reapplied to a later item) and applies it to the live player:
    /// `defaultRate` makes a subsequent play() resume at the chosen speed (rather than 1.0×),
    /// and we also set the live `rate` if currently playing so the change is immediate. Setting
    /// `rate` on a paused player would start playback, so we only touch `rate` when already
    /// playing — the stored `defaultRate` carries the speed forward when the user next plays.
    func setPlaybackSpeed(_ speed: Float) {
        playbackSpeed = speed
        speedState.speed = speed
        applyPlaybackSpeed()
        refreshVideoNowPlayingMetadata()
    }

    /// Push the persisted/chosen speed onto the live `AVPlayer`. Always sets `defaultRate`
    /// (so a future play() resumes at the chosen speed); only sets the live `rate` when the
    /// player is currently playing, so we never inadvertently start a paused player. Called on
    /// each item's `.readyToPlay` so a Quality reload (which swaps the item and resets the rate
    /// to 1.0) re-applies the user's choice once the new item is ready.
    func applyPlaybackSpeed() {
        let speed = playbackSpeed
        player.defaultRate = speed
        if player.timeControlStatus != .paused, !userWantsPaused {
            player.rate = speed
        }
    }

    /// A completed client resume seek may leave AVPlayer paused even though the user
    /// still wants playback. Updating speed alone intentionally preserves a paused
    /// player, so explicitly resume only after the completion's authority checks.
    func resumeAfterCompletedSeek(finished: Bool, currentItem: Bool) {
        guard finished, currentItem, !isPausedOnPurpose else { return }
        player.play()
        applyPlaybackSpeed()
        refreshVideoNowPlayingMetadata()
    }

    // MARK: - User transport intent (#40)

    /// Toggle play/pause through the controller instead of talking directly to `AVPlayer`.
    ///
    /// This preserves a pause request made while the item is still loading/priming and makes the
    /// chrome switch to Play immediately, even before AVPlayer reports `.paused`.
    func togglePlayback() {
        if transport.showsPausedControl {
            requestPlay()
        } else {
            requestPause()
        }
    }

    /// Never pauses a stopped player again. A late report of the last `play()` can set AVPlayer's rate
    /// back to 1 just after a pause. It corrects that itself after one pause, but not after two.
    func pausePlayer() {
        if player.rate != 0 { player.pause() }
    }

    func pausedBySystem() {
        systemPaused = true
        suspendReconnectTimer()
        updateTransportStatus()
    }

    func requestPause() {
        userWantsPaused = true
        suspendReconnectTimer()
        pausePlayer()
        transport.setPauseRequested(true)
        updateTransportStatus()
        timeline.report(state: .paused, force: true)
        updatePausedKeepalive()
        recordPlaybackDiagnostic("playback.pause_requested", fields: [
            "status": .label(Self.timeControlStatusLabel(player.timeControlStatus)),
            "item_ready": .bool(player.currentItem?.status == .readyToPlay),
        ])
        refreshVideoNowPlayingMetadata(playbackRateOverride: 0)
    }

    /// The app went to the background. A stream that is being replaced, or hasn't played yet, calls
    /// Play by itself once it is ready, and only the viewer's own pause stops that. So the pause
    /// becomes one. Like every background pause it lasts until the viewer presses Play.
    func keepBackgroundPause() {
        guard !userWantsPaused, !playbackError.isFailed || failureRetryTask != nil,
              isStartingStream || isJumpWaiting else { return }
        requestPause()
    }

    /// The film hasn't played yet, or its stream is being replaced. Either way Play follows by itself.
    /// A jump that still waits doesn't count, because the old scene plays on until it starts.
    var isStartingStream: Bool {
        restartInFlight || failureRetryTask != nil || !hasObservedPlayback
    }

    func requestPlay() {
        userWantsPaused = false
        systemPaused = false
        cancelPausedKeepalive(reason: "play")
        transport.setPauseRequested(false)
        recordPlaybackDiagnostic("playback.play_requested", fields: [
            "status": .label(Self.timeControlStatusLabel(player.timeControlStatus)),
            "item_ready": .bool(player.currentItem?.status == .readyToPlay),
        ])
        player.play()
        resumeReconnectTimer()
        applyPlaybackSpeed()
        updateTransportStatus()
        refreshVideoNowPlayingMetadata()
    }

    // MARK: - Quality / bitrate reload

    /// Rebuild the transcode stream at a new bitrate cap and resume seamlessly.
    ///
    /// The PMS universal transcoder cannot change its cap mid-session, so we tear the
    /// HLS stream down and start a fresh `start.m3u8` at `bitrateKbps`. To make it feel
    /// continuous we snapshot the current playhead, load the new item, then seek back to
    /// that position before playing. `0` requests "Original (Direct Stream)" (no cap — we pass
    /// a very high ceiling so PMS still produces a compatible HLS rendition).
    ///
    /// Only valid for reopenable sessions; a no-op for local files/static streams.
    func reload(bitrateKbps: Int) {
        guard supportsQualityReload else { return }
        let previousActiveKbps = maxVideoBitrateKbps
        let hadConsent = videoTranscodeApprovedForCurrentItem || videoTranscodeConsent.isPending || preferEmbyVideoCopyHLS
        preferEmbyVideoCopyHLS = false
        videoTranscodeApprovedForCurrentItem = false
        videoTranscodeConsent.generation = nil
        userSelectedMaxVideoBitrateKbps = bitrateKbps
        adaptiveBitratePolicy.reset()
        guard bitrateKbps != previousActiveKbps || hadConsent else { return }
        let snapshot = playheadSnapshotForRestart(cause: .qualityReload)
        if AppDiagnostics.isEnabled {
            var fields = positionSnapshotDiagnosticFields(snapshot)
            fields["from_quality"] = .label(StreamingQuality.label(kbps: previousActiveKbps))
            fields["to_quality"] = .label(StreamingQuality.label(kbps: bitrateKbps))
            fields["resume"] = .millisecondsBucket(snapshot.positionMs)
            fields["automatic_adaptation_reset"] = .bool(true)
            recordPlaybackDiagnostic("playback.quality_change", fields: fields)
        }
        NSLog("PlaybackController: quality reload snapshot source=%@ resumeMs=%d raw=%@ pending=%@ last=%@ suppressedZero=%@",
              snapshot.selected.cause.diagnosticLabel,
              snapshot.positionMs,
              snapshot.rawLive.map { String($0.positionMs) } ?? "nil",
              snapshot.pending.map { String($0.positionMs) } ?? "nil",
              snapshot.lastTrustworthy.map { String($0.positionMs) } ?? "nil",
              snapshot.suppressedTransientZero ? "true" : "false")
        timeQualityChange(atMs: snapshot.positionMs)
        maxVideoBitrateKbps = bitrateKbps
        // A reload is explicit user intent: reset the final-target rebuild budget.
        // (the scrobble latch is intentionally NOT reset — the same content shouldn't re-scrobble.)
        restartAtCurrentPosition(offsetMs: snapshot.positionMs,
                                 bitrateKbps: bitrateKbps,
                                 intent: .qualityChange)
    }

    /// Stop any copy/audio-conversion job before presenting the choice. Approval is
    /// scoped to this controller and generation, never persisted as a global preference.
    func requestVideoTranscodeConsent(resumeMs: Int?, generation: Int) async {
        guard !Task.isCancelled, generation == playbackGeneration else { return }
        diagnostics.clearDelivery()
        directPlayFallbackArmed = false
        acceptedPlexSubtitle = nil
        removeObservers()
        endReconnectStatus()
        endItemPreparation()
        setSeeking(false)
        cancelTargetConversion()
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let server, let token {
            await stopPreviousTranscode(server: server, token: token)
        }
        if let session = mediaBrowserSession {
            if session.backend == .emby, let barrier = beginEmbySessionStop(session) {
                let acknowledged = await barrier.value
                guard !Task.isCancelled, generation == playbackGeneration else { return }
                guard acknowledged else {
                    surfaceFailure(PlaybackFailure(code: .priorSessionStopUnconfirmed))
                    return
                }
            } else {
                if !session.didStop {
                    // Record the stop now, not after the await: a reopen meanwhile attaches its
                    // session to this same object (#531). The stop gets its own task because
                    // cancelling this request would abort it, and nothing sends it again.
                    session.didStop = true
                    let andWait = session.onStopAndWait
                    let acknowledged = session.onStopAcknowledged
                    let onStop = session.onStop
                    let stop = Task {
                        if let acknowledged { return await acknowledged() }
                        if let andWait { await andWait() } else { onStop?() }
                        return true
                    }
                    session.consentStop = stop
                    pendingStopTasks.append(Task { _ = await stop.value })
                }
                // A request that replaced this one waits for the same stop before its choice.
                _ = await session.consentStop?.value
            }
        }
        guard !Task.isCancelled, generation == playbackGeneration else { return }
        videoTranscodeConsentResumeMs = resumeMs
        videoTranscodeConsent.generation = generation
    }

    func approveVideoTranscoding(generation: Int) {
        guard videoTranscodeConsent.generation == generation,
              generation == playbackGeneration else { return }
        let resumeMs = videoTranscodeConsentResumeMs
        videoTranscodeApprovedForCurrentItem = true
        videoTranscodeConsent.generation = nil
        if sessionSource.kind == .mediaBrowser {
            reopenRemoteStream(offsetMs: resumeMs ?? 0, bitrateKbps: maxVideoBitrateKbps)
        } else {
            beginStreaming(resumeOffsetMsOverride: resumeMs)
        }
    }

    func declineVideoTranscoding(generation: Int) {
        guard videoTranscodeConsent.generation == generation,
              generation == playbackGeneration else { return }
        videoTranscodeConsent.generation = nil
        surfaceFailure(NSError(domain: "Labstream.Playback", code: -290,
            userInfo: [NSLocalizedDescriptionKey:
                "Original video could not be played. Video transcoding was not authorized."]))
    }

    // MARK: - Shared load + observers

    func load(_ playerItem: AVPlayerItem, resumeOffsetMs: Int?) {
        // Derive this from the actual replacement asset for every backend, including Plex's
        // HDR compatibility proxy. Never retain localhost throughput across item changes.
        diagnostics.prepareTransport(url: (playerItem.asset as? AVURLAsset)?.url)
        // A replacement item is a new callback authority even when it belongs to the same
        // control-plane start/reopen operation.
        let supersededGeneration = playbackGeneration
        playbackGeneration += 1
        let observedPlaybackGeneration = playbackGeneration
        // Reset per-item state for the new player item: a fresh load is a fresh resume
        // (didSeek), a fresh readiness gate, and a clean error surface (P2/P3/P8).
        didSeek = false
        timeline.isReadyForReporting = false
        timeline.beginAttempt()
        didApplySavedSubtitle = false
        didApplyAudioPreference = false
        hdrProbeConclusive = false
        hdrProbeInFlight = false
        hdrProbeGeneration += 1
        hdrProbeInconclusiveAttempts = 0
        hdrProbeNextAllowedUptime = 0
        diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)
        setPendingResumeMs(resumeOffsetMs, cause: .load)
        didLogResumeClockDesync = false
        // Echo baseline: the resume seek's own `timeJumpedNotification` lands at this offset;
        // suppress nearby jumps so a rebuild does not immediately schedule another rebuild.
        lastPrimedOffsetMs = resumeOffsetMs ?? 0
        hasObservedPlayback = false
        currentTimeControlStatus = .paused
        hasObservedTimeControlStatus = false
        // Fresh item, fresh zombie-clock baseline: a reload that resumes at the same parked
        // position must not inherit the previous item's "clock hasn't moved" countdown.
        zombieClockBaselineMs = nil
        zombieClockBaselineAt = nil
        playbackError.clear()
        offlineSubtitleOverlay.set(nil)
        updateTransportStatus()
        // GH #196: when the DV P5 guard forced this session onto a tone-map transcode,
        // label the decision and start the first-frame deadline.
        diagnostics.dvGuardReason = dvGuardReason
        cancelDVGuardWatchdog()
        if dvGuardReason != nil {
            armDVGuardWatchdog()
        }
        // Clear any active Skip affordance for the (re)loaded item. The skip RANGES are
        // unchanged across a Quality reload (same `item`), so we only reset the live UI
        // state here; the new fine-grained observer will re-derive the active marker.
        skipMarker.clear()
        // Configure + activate the shared audio session before the item starts (#17), and
        // register the interruption / route-change / background observers once. Both are
        // idempotent across a Quality reload (which re-enters here): the session is already
        // active and `installObservers()` no-ops on its second call.
        audioSession.activate()
        // Reinstall for every item so the observer closures capture this item's authority.
        // Removal alone cannot retract a notification whose MainActor continuation is queued.
        audioSession.reinstallObservers(isCurrent: { [weak self] in
            self?.isCurrentPlaybackLifecycle(observedPlaybackGeneration) == true
        }, isOpen: { [weak self] in
            self?.offlinePlaybackClosed == false
        })
        // Forward-buffer tuning (#21 / #43 / #175). Normal remote-HLS VOD playback should keep
        // an airplane-safe cushion. The short buffer is reserved for actual out-of-buffer seek
        // reopens, where Jellyfin may only mint segments around realtime and a deep target can
        // wedge first-frame resume.
        let preferShortRemoteHLSBuffer = preferShortRemoteHLSBufferForNextLoad
        preferShortRemoteHLSBufferForNextLoad = false
        // Plex lanes (Direct Play / Direct Stream included) are start.m3u8 transcode-session
        // playlists — EVENT-style, so AVPlayer treats them as live-ish and refuses to load
        // while paused unless the live-streaming-while-paused flag is on. Classify by the
        // item's actual URL so those sessions get the same treatment as JF/Emby transcodes;
        // progressive/static lanes (JF/Emby direct, offline files) stay plain VOD. (#195)
        let itemStreamURL = (playerItem.asset as? AVURLAsset)?.url
        let bufferingConfig = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: isRemoteTranscode
                || PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: itemStreamURL),
            preferShortRemoteHLSBuffer: preferShortRemoteHLSBuffer,
            isEmbyVideoCopyHLS: mediaBrowserSession?.backend == .emby && mediaBrowserVideoCopyEnforced,
            isJellyfinHLS: mediaBrowserSession?.backend == .jellyfin)
        configureAdaptiveBitratePolicy(usesShortRemoteBuffer: bufferingConfig.usesShortRemoteHLSBuffer)
        watchNetworkForAdaptiveBitrate()
        activeForwardBufferTargetSeconds = bufferingConfig.preferredForwardBufferSeconds
        shortBufferProgress = (0, nil)
        playerItem.preferredForwardBufferDuration = bufferingConfig.preferredForwardBufferSeconds
        playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused =
            bufferingConfig.canUseNetworkResourcesForLiveStreamingWhilePaused
        player.automaticallyWaitsToMinimizeStalling = bufferingConfig.automaticallyWaitsToMinimizeStalling
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--vp-probe-system-buffering") {
            playerItem.preferredForwardBufferDuration = 0
            player.automaticallyWaitsToMinimizeStalling = false
            playbackLog.notice("remote.system_buffering_comparison active=true")
        }
        #endif
        activateVideoNowPlayingSessionIfNeeded()
        // Populate Now Playing / cinema-chrome metadata (title + summary now, artwork async).
        // Done for both streaming and local-file paths so the player shows the real title.
        attachExternalMetadata(to: playerItem,
                               observedPlaybackGeneration: observedPlaybackGeneration)
        nextPlayerItemGeneration += 1
        currentPlayerItemGeneration = nextPlayerItemGeneration
        ignoredRecoverableFailedToEndCount = 0
        let itemGeneration = currentPlayerItemGeneration
        captionAppearance.stopPreview()
        if startsItemAtResumeOffset, let resumeOffsetMs, resumeOffsetMs > 0 {
            // Jellyfin and Plex convert or copy from whichever segment is asked for first. Without
            // a start position AVPlayer asks for segment 0, and the seek on readiness then makes
            // the server throw that work away and start again at the target. The seek on
            // readiness stays as the fallback. No completion handler: AVFoundation rejects one
            // on an item that is not ready yet.
            playerItem.seek(to: CMTime(value: CMTimeValue(resumeOffsetMs), timescale: 1000),
                            toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        }
        player.replaceCurrentItem(with: playerItem)
        refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: resumeOffsetMs)
        // Resolve Up Next under the replacement item's lifecycle. A response released after
        // stop/reload must not repopulate the card for a dead item.
        upNextTask?.cancel()
        upNextTask = Task { [weak self] in
            await self?.resolveNextItem(observedPlaybackGeneration: observedPlaybackGeneration)
        }
        playbackItemLoadSpan?.end(result: "superseded", fields: ["path_mode": performancePathMode])
        playbackItemLoadSpan = PerformanceInstrumentation.begin(.playbackItemLoad,
                                                                backend: performanceBackendLabel,
                                                                fields: [
                                                                    "path_mode": performancePathMode,
                                                                    "resume": resumeOffsetMs ?? 0,
                                                                    "quality_kbps": maxVideoBitrateKbps,
                                                                ])
        recordPlaybackDiagnostic("playback.item_loaded", fields: [
            "resume": .millisecondsBucket(resumeOffsetMs),
            "preferred_forward_buffer_seconds": .int(Int(bufferingConfig.preferredForwardBufferSeconds)),
            "automatically_waits_to_minimize_stalling": .bool(player.automaticallyWaitsToMinimizeStalling),
            "short_remote_hls_buffer": .bool(bufferingConfig.usesShortRemoteHLSBuffer),
            "item_generation": .int(itemGeneration),
        ])
        installObservers(for: playerItem,
                         resumeOffsetMs: resumeOffsetMs,
                         itemGeneration: itemGeneration,
                         observedPlaybackGeneration: observedPlaybackGeneration)
        startDiagnosticsSampling(playerItem: playerItem,
                                 itemGeneration: itemGeneration,
                                 observedPlaybackGeneration: observedPlaybackGeneration)
        if userWantsPaused {
            pausePlayer()
            transport.set(paused: true)
        } else {
            player.play()
        }
        // GH #33 first-start net: while still inside the preparation window (streaming lanes;
        // local files never enter it) arm the post-attach watchdog so a cold hang that never
        // fires a KVO or an error converts to Retry instead of an eternal spinner. Cancelled
        // by the same signals that end preparation.
        if itemPreparationInProgress {
            armItemPreparationWatchdog()
        }
        updateTransportStatus()
        // A jump made while this item was on its way is newer than the item. The bump above ended
        // its settle timer, so start it again, or the jump is lost (#528).
        if finalTargetSettleTask != nil, finalTargetSettleGeneration == supersededGeneration,
           let target = finalTargetRebuildPolicy.consumePendingTarget() {
            scheduleFinalTargetRebuild(target)
        }
    }

    /// These HLS playlists span the full timeline, so AVPlayer can start loading at the resume point.
    var startsItemAtResumeOffset: Bool {
        (isRemoteTranscode && mediaBrowserSession?.backend == .jellyfin) || startsPlexCopyAtResumeOffset
    }

    /// Plex at Original opens at the resume point (#678). The startup-deadline retry opens at 0 and
    /// seeks once the item is ready, in case the start position is what AVPlayer gave up on (#196).
    var startsPlexCopyAtResumeOffset: Bool {
        isStreaming && maxVideoBitrateKbps <= 0 && !videoTranscodeApprovedForCurrentItem
            && !startupDeadlineRetryAttempted
    }

    var isAdaptiveBitrateSamplingNeeded: Bool {
        adaptiveBitrateEnabled
            && supportsQualityReload
            && !playbackError.isFailed
            && !userWantsPaused
            && player.timeControlStatus == .playing
            && adaptiveBitratePolicy.upshiftBitrateKbps(
                afterHealthyPlaybackAt: maxVideoBitrateKbps,
                userSelectedMaximumKbps: userSelectedMaxVideoBitrateKbps
            ) != nil
    }

    var isDiagnosticSnapshotDue: Bool {
        guard AppDiagnostics.isEnabled else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        return now - lastDiagnosticSnapshotUptime >= Self.diagnosticSnapshotIntervalSeconds
    }

    var shouldSampleDiagnosticsOnTick: Bool {
        diagnostics.isStatsPanelVisible
            || isAdaptiveBitrateSamplingNeeded
            || isDiagnosticSnapshotDue
    }

    /// Poll the player's access/error logs ~1s when the Stats overlay is visible, ABR needs
    /// upshift samples, or a periodic diagnostic snapshot is due. A repeating `Timer` is used
    /// (rather than the timeline observer) so the numbers tick even while paused and at a finer
    /// cadence than the 10s heartbeat.
    func startDiagnosticsSampling(playerItem: AVPlayerItem,
                                          itemGeneration: Int,
                                          observedPlaybackGeneration: Int) {
        diagnosticsObservers.reset()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                let sampled = self.shouldSampleDiagnosticsOnTick
                if sampled {
                    self.diagnostics.sample(player: self.player, includeAccessLog: true)
                }
                self.runHDRProbeIfNeeded()
                self.restoreForwardBufferOnceReopenPlays(clockMs: self.rawPlayerClockMs,
                                                         isPlaying: self.player.timeControlStatus == .playing)
                self.maintainForwardBufferTarget()
                self.maybeAdaptBitrateAfterHealthyPlayback()
                self.maybeRecordDiagnosticSnapshot(alreadySampled: sampled)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        diagnosticsObservers.storeTimer(timer)
    }

    /// Run the runtime HDR probe (#195) for the current item and publish the result to
    /// Stats. Fired on `.readyToPlay` and retried from the 1s diagnostics tick with single-flight
    /// protection and gentle backoff until the probe sees real format descriptions — HLS items
    /// expose none until segments load. Live display eligibility changes are observed via
    /// `AVPlayer.eligibleForHDRPlaybackDidChangeNotification`, so once initialized we do not
    /// rewrite display eligibility on every 1Hz tick.
    func runHDRProbeIfNeeded(force: Bool = false) {
        if diagnostics.runtimeEligibleForHDR == nil {
            diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)
        }
        guard !hdrProbeConclusive, !hdrProbeInFlight, let item = player.currentItem else { return }
        let now = hdrProbeClock()
        guard force || now >= hdrProbeNextAllowedUptime else { return }
        hdrProbeInFlight = true
        let eligible = diagnostics.runtimeEligibleForHDR ?? AVPlayer.eligibleForHDRPlayback
        let observedPlaybackGeneration = playbackGeneration
        let probeGeneration = hdrProbeGeneration
        let runner = hdrProbeRunner
        Task { @MainActor [weak self] in
            let result = await runner(item, eligible)
            guard let self else { return }
            if self.hdrProbeGeneration == probeGeneration {
                self.hdrProbeInFlight = false
            }
            guard self.hdrProbeGeneration == probeGeneration,
                  self.player.currentItem === item,
                  self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
            self.diagnostics.applyRuntimeHDRProbe(result)
            // Eligibility may have changed while the asynchronous asset probe suspended.
            self.diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)
            if result.sawVideoFormatDescriptions {
                self.hdrProbeConclusive = true
                self.hdrProbeInconclusiveAttempts = 0
                self.hdrProbeNextAllowedUptime = 0
            } else {
                self.hdrProbeInconclusiveAttempts += 1
                let backoffSeconds = Self.hdrProbeBackoffSeconds(
                    inconclusiveAttempts: self.hdrProbeInconclusiveAttempts
                )
                self.hdrProbeNextAllowedUptime = self.hdrProbeClock() + backoffSeconds
            }
        }
    }

    static func hdrProbeBackoffSeconds(inconclusiveAttempts: Int) -> TimeInterval {
        guard inconclusiveAttempts > 0 else { return 0 }
        let exponent = min(inconclusiveAttempts - 1, 5)
        return min(30.0, Double(1 << exponent))
    }

    /// The short buffer of a seek reopen only has to get the player past its first frames. Kept any
    /// longer, a connection drop of about 12 seconds freezes the film (#682). `timeControlStatus`
    /// can say playing over a frozen frame, so this waits for the clock to really move.
    func restoreForwardBufferOnceReopenPlays(clockMs: Int?, isPlaying: Bool) {
        guard isRemoteTranscode,
              activeForwardBufferTargetSeconds == PlaybackBufferingPolicy.remoteHLSSeekReopenForwardBufferSeconds
        else { return }
        let previous = shortBufferProgress.clockMs
        shortBufferProgress.clockMs = isPlaying ? clockMs : nil
        guard isPlaying, let clockMs, let previous else { return }
        let advance = clockMs - previous
        // No movement is a frozen picture, and a large step is another seek. Start again after both.
        guard advance > 0, advance < 5_000 else {
            shortBufferProgress.playedMs = 0
            return
        }
        shortBufferProgress.playedMs += advance
        guard shortBufferProgress.playedMs >= 3_000 else { return }
        activeForwardBufferTargetSeconds = PlaybackBufferingPolicy.steadyStateForwardBufferSeconds
        configureAdaptiveBitratePolicy(usesShortRemoteBuffer: false)
        recordPlaybackDiagnostic("playback.reopen_buffer_restored", fields: [:])
    }

    func maintainForwardBufferTarget() {
        guard isRemoteTranscode,
              activeForwardBufferTargetSeconds > PlaybackBufferingPolicy.remoteHLSSeekReopenForwardBufferSeconds,
              let currentItem = player.currentItem else { return }

        if currentItem.preferredForwardBufferDuration != activeForwardBufferTargetSeconds {
            currentItem.preferredForwardBufferDuration = activeForwardBufferTargetSeconds
        }
        if !currentItem.canUseNetworkResourcesForLiveStreamingWhilePaused {
            currentItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        }
        if !player.automaticallyWaitsToMinimizeStalling {
            player.automaticallyWaitsToMinimizeStalling = true
        }
    }

    func installObservers(for playerItem: AVPlayerItem,
                                  resumeOffsetMs: Int?,
                                  itemGeneration: Int,
                                  observedPlaybackGeneration: Int) {
        // Defensive current-item monitor for reload/reopen edges. The per-item observers below
        // are tied to the AVPlayerItem we intentionally loaded; if AVFoundation drops to nil or a
        // different item without going through our `load(_:)` path, the chrome can otherwise keep
        // reporting the stale pending resume/seek target. Log it for postmortems and force the
        // user-facing clock/status back to the live player state.
        observers.store(player.observe(\.currentItem, options: [.new]) { [weak self] avPlayer, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
                let current = avPlayer.currentItem
                let matchesExpectedItem = current === playerItem
                let liveMs = self.livePlaybackClockMs
                let suppressLiveResumeUpdate = liveMs.map {
                    self.isTransientZeroComparedToKnownPlayhead($0)
                } ?? false
                self.recordPlaybackDiagnostic("playback.current_item_changed", fields: [
                    "has_item": .bool(current != nil),
                    "matches_expected_item": .bool(matchesExpectedItem),
                    "item_generation": .int(itemGeneration),
                    "current_item_generation": .int(self.currentPlayerItemGeneration),
                    "observed_playback_generation": .int(observedPlaybackGeneration),
                    "playback_generation": .int(self.playbackGeneration),
                    "live_position": .millisecondsBucket(liveMs),
                    "live_resume_update_suppressed": .bool(suppressLiveResumeUpdate),
                    "pending_resume": .millisecondsBucket(self.pendingResumeMs),
                ])

                guard self.currentPlayerItemGeneration == itemGeneration,
                      self.isCurrentPlaybackLifecycle(observedPlaybackGeneration),
                      !matchesExpectedItem else { return }

                if let liveMs, !suppressLiveResumeUpdate {
                    self.noteResumeClockDesyncIfNeeded(liveMs: liveMs)
                    self.stampPlaybackTarget(liveMs, cause: .currentItemChangedLive, allowsNearZero: false)
                }
                if current == nil {
                    self.timeline.isReadyForReporting = false
                    self.setSeeking(false)
                    if !self.userWantsPaused, !self.playbackError.isFailed {
                        self.beginReconnectStatus()
                    }
                }
                self.updateTransportStatus()
            }
        })

        // Observe item status for its WHOLE lifetime (P4 #8): handle both the resume
        // seek on `.readyToPlay` AND a later `.failed`. The old code self-nilled this
        // observation inside the readyToPlay branch, so a subsequent ready→failed
        // transition (e.g. transcode dies mid-stream) was never seen.
        observers.store(playerItem.observe(\.status, options: [.new]) { [weak self] pItem, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isCurrentObservedItem(pItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else {
                    self.recordIgnoredPlayerItemEvent("item_status",
                                                      playerItem: pItem,
                                                      itemGeneration: itemGeneration,
                                                      observedPlaybackGeneration: observedPlaybackGeneration)
                    return
                }
                switch pItem.status {
                case .readyToPlay:
                    self.plexLateStart.startAnswered()
                    // Ready item = preparation over, even when a user pause means no
                    // timeControlStatus transition will ever arrive for this item.
                    self.endItemPreparation()
                    self.recordPlaybackDiagnostic("playback.item_status", fields: [
                        "status": .label("readyToPlay"),
                        "duration": .secondsBucket(pItem.duration.seconds),
                    ])
                    self.playbackItemLoadSpan?.end(fields: [
                        "path_mode": self.performancePathMode,
                        "duration_seconds": pItem.duration.seconds.isFinite ? Int(pItem.duration.seconds) : 0,
                    ])
                    self.playbackItemLoadSpan = nil
                    // Gate timeline/scrobble heartbeats until we actually have content +
                    // a real duration (P8 #11) so we don't post duration=0/time≈0.
                    let durSecs = pItem.duration.seconds
                    if durSecs.isFinite && durSecs > 0 {
                        self.timeline.isReadyForReporting = true
                    }
                    // Reapply the user's saved subtitle-language preference to this item's
                    // legible group (once per item; gated inside). Runs on each fresh item —
                    // including after a Quality reload swaps the AVPlayerItem.
                    await self.applySavedSubtitlePreferenceIfNeeded(
                        playerItem: pItem,
                        itemGeneration: itemGeneration,
                        observedPlaybackGeneration: observedPlaybackGeneration)
                    guard self.isCurrentObservedItem(pItem,
                                                     itemGeneration: itemGeneration,
                                                     observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                    // Likewise reapply the saved audio-language preference to this item's
                    // audible group (#3; once per item, gated inside).
                    await self.applySavedAudioPreferenceIfNeeded(
                        playerItem: pItem,
                        itemGeneration: itemGeneration,
                        observedPlaybackGeneration: observedPlaybackGeneration)
                    guard self.isCurrentObservedItem(pItem,
                                                     itemGeneration: itemGeneration,
                                                     observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                    // Reapply the persisted playback speed (R5). A fresh item / Quality reload
                    // resets the player's rate to 1.0, so re-push the user's choice now that the
                    // item is ready — without this a reload would silently drop back to 1.0×.
                    if self.userWantsPaused {
                        self.pausePlayer()
                        self.transport.set(paused: true)
                        self.transport.setPauseRequested(false)
                        self.updateTransportStatus()
                        self.recordPlaybackDiagnostic("playback.pause_intent_honored", fields: [
                            "status": .label("readyToPlay"),
                        ])
                    } else {
                        self.applyPlaybackSpeed()
                    }
                    self.refreshVideoNowPlayingMetadata(
                        elapsedMillisecondsOverride: resumeOffsetMs,
                        playbackRateOverride: self.userWantsPaused ? 0 : nil)
                    // Resume seek, exactly once (didSeek). Offset priming is the fast
                    // path; this is the CLIENT-SIDE FALLBACK (P2 #9): if PMS didn't honor
                    // `#EXT-X-START` and we're sitting at ~0 while a resume was requested,
                    // seek there ourselves.
                    if !self.didSeek, let resumeOffsetMs, resumeOffsetMs > 0 {
                        let current = self.player.currentTime().seconds
                        let nearZero = !current.isFinite || current < 1.0
                        // This explicit full-timeline recovery must seek even if asynchronous
                        // track setup allowed the zero-origin clock to advance past one second.
                        if self.usesEmbyNativeHLSTimeline || (nearZero && (!self.isRemoteTranscode || self.mediaBrowserSession?.backend == .jellyfin)) {
                            let target = CMTime(value: CMTimeValue(resumeOffsetMs), timescale: 1000)
                            let tolerance: CMTime = .zero
                            self.player.seek(to: target,
                                             toleranceBefore: tolerance,
                                             toleranceAfter: tolerance,
                                             completionHandler: { [weak self = self,
                                                                   weak pItem = pItem,
                                                                   itemGeneration,
                                                                   observedPlaybackGeneration] finished in
                                                 Task { @MainActor [weak self = self,
                                                                    weak pItem = pItem,
                                                                    itemGeneration,
                                                                    observedPlaybackGeneration] in
                                                     guard let self, let pItem else { return }
                                                     let isCurrent = self.isCurrentObservedItem(
                                                         pItem, itemGeneration: itemGeneration,
                                                         observedPlaybackGeneration: observedPlaybackGeneration)
                                                     self.recordPlaybackDiagnostic("playback.resume_seek_completed", fields: [
                                                         "finished": .bool(finished),
                                                         "current_item": .bool(isCurrent),
                                                         "user_wants_paused": .bool(self.userWantsPaused),
                                                         "time_control_status": .label(Self.timeControlStatusLabel(self.player.timeControlStatus)),
                                                     ])
                                                     self.resumeAfterCompletedSeek(finished: finished,
                                                                                   currentItem: isCurrent)
                                                 }
                                             })
                        }
                        self.didSeek = true
                    }
                    // A rebuild/reopen-backed user seek holds the scrubber on its target until the
                    // fresh item is ready at/after that target; release the hold now (GH #110).
                    self.clearSeekHoldIfLanded()
                    self.runHDRProbeIfNeeded(force: true)
                    self.maybeRecordDiagnosticSnapshot(force: true)
                case .failed:
                    self.recordPlaybackDiagnostic("playback.item_status", fields: [
                        "status": .label("failed"),
                        "error": .error(pItem.error),
                    ])
                    self.playbackItemLoadSpan?.end(result: "failure", fields: ["path_mode": self.performancePathMode])
                    self.playbackItemLoadSpan = nil
                    self.playbackStartupSpan?.end(result: "failure", fields: ["path_mode": self.performancePathMode])
                    self.playbackStartupSpan = nil
                    self.handlePlaybackFailure(pItem.error,
                                               source: .itemStatusFailed,
                                               playerItem: pItem,
                                               itemGeneration: itemGeneration,
                                               observedPlaybackGeneration: observedPlaybackGeneration)
                default:
                    break
                }
            }
        })

        // Display eligibility is live state, independent of the conclusive stream probe.
        // Owned by the item's observer bag, including paused playback and item teardown.
        observers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayer.eligibleForHDRPlaybackDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.isCurrentObservedItem(playerItem, itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                self.diagnostics.applyHDRDisplayEligibility(AVPlayer.eligibleForHDRPlayback)
            }
        })

        // A start.m3u8 that begins playing but then dies (transcode tears down, segment
        // 404s) fires this rather than flipping item.status (P3 #8). Treat it the same.
        observers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self else { return }
                self.handleFailedToPlayToEnd(error,
                                             playerItem: playerItem,
                                             itemGeneration: itemGeneration,
                                             observedPlaybackGeneration: observedPlaybackGeneration)
            }
        })

        // GH #196: AVFoundation's startup-deadline abandonments never flip `item.status` —
        // the item sits at `.unknown` forever while the error LOG records the real story
        // (-12889/-16830 per media file, then terminal -12880 once the only variant is
        // removed). Watch the error log directly: every event is persisted for diagnosis,
        // and the terminal -12880 triggers the one-shot warm retry / accurate failure
        // surface instead of waiting out the stall watchdog with a misleading message.
        observers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                guard let event = playerItem.errorLog()?.events.last else { return }
                self.recordPlaybackDiagnostic("playback.error_log_event", fields: [
                    "error_log_status_code": .int(event.errorStatusCode),
                    "error_log_domain": .label(event.errorDomain),
                    "error_log_comment": .text(event.errorComment),
                ])
                NSLog("PlaybackController: item error log %d (%@)",
                      event.errorStatusCode,
                      DiagnosticRedactor.errorDomainFamily(event.errorDomain))
                guard !self.isJumpWaiting else { return }       // The jump replaces this stream.
                let now = Date()
                let recentSignals = (playerItem.errorLog()?.events ?? []).filter {
                    guard let date = $0.date else { return false }
                    return (0...30).contains(now.timeIntervalSince(date))
                }.map { PlaybackFailure.Signal(domain: $0.errorDomain, code: $0.errorStatusCode, date: $0.date) }
                if let failure = PlaybackFailure.deliveryFailure(signals: recentSignals) {
                    self.recordPlaybackDiagnostic("playback.delivery_error_budget_exhausted", fields: [
                        "failure_code": .label(failure.code.rawValue),
                        "recent_error_count": .int(recentSignals.count),
                    ])
                    if self.attemptSessionExpiredReopen(failure, trigger: "error_log") { return }
                    if self.undoFailedUpshift(failure) { return }
                    self.surfaceFailure(failure)
                    return
                }
                // Several entries can be appended before ONE notification posts (seen live:
                // -12880 then -15628 in the same batch), so scan the log rather than trusting
                // `events.last` to be the terminal code.
                let sawVariantsRemoved = (playerItem.errorLog()?.events ?? [])
                    .contains { $0.errorStatusCode == HLSStartupDeadlinePolicy.variantsRemovedCode }
                guard sawVariantsRemoved,
                      self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else {
                    return
                }
                self.handleStartupVariantAbandonment(playerItem)
            }
        })

        // Final-target rebuild recovery (#33 reset): `timeJumpedNotification` is the only
        // in-process signal of a user seek on visionOS. In-buffer jumps stay native;
        // out-of-buffer jumps are debounced and rebuilt once at the settled target.
        observers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else {
                    self.recordIgnoredPlayerItemEvent("time_jumped",
                                                      playerItem: playerItem,
                                                      itemGeneration: itemGeneration,
                                                      observedPlaybackGeneration: observedPlaybackGeneration)
                    return
                }
                self.handleSeekJump()
            }
        })

        // Periodic heartbeat ~ every 10s.
        let interval = CMTime(seconds: timelineIntervalSeconds, preferredTimescale: 1)
        observers.storeTimeObserver(player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.lifecycleCallbacks.accepts(.videoHeartbeat, generation: observedPlaybackGeneration),
                      self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                let state: TimelineRequest.State = self.player.timeControlStatus == .paused ? .paused : .playing
                self.timeline.report(state: state, force: false)
                if self.player.timeControlStatus == .playing {
                    // Sustained real playback re-arms the session-expiry one-shot.
                    self.sessionExpiryReopenPolicy.noteHealthyPlaybackTick()
                }
                self.recordLocalPlaybackPosition()
                // Progress-based scrobble (P9 #11): capped-HLS viewers often stop short of
                // EOF, so didPlayToEnd never fires and the item stays "unwatched." Mark it
                // watched once we cross ~90%; didPlayToEnd remains the backstop.
                self.timeline.scrobbleIfNearEnd()
            }
        })

        // Marker detection (#14): a finer ~0.5s observer that toggles the Skip
        // Intro/Skip Credits button as the playhead enters/leaves an intro/credits range.
        // Separate from the 10s heartbeat above, which is too coarse for a live button.
        let markerInterval = CMTime(seconds: 0.5, preferredTimescale: 600)
        observers.storeTimeObserver(player.addPeriodicTimeObserver(forInterval: markerInterval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                guard self.lifecycleCallbacks.accepts(.videoMarker, generation: observedPlaybackGeneration),
                      self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                if time.seconds.isFinite {
                    self.rememberTrustworthyPlaybackPosition(Int((max(0, time.seconds) * 1000).rounded()),
                                                             cause: .periodicLive,
                                                             allowsNearZero: false)
                }
                // Read the player now: this callback may have been queued before the end.
                self.timeline.continueAfterEndIfPlaying(status: self.player.timeControlStatus,
                                                        positionMs: self.rawPlayerClockMs ?? 0)
                self.updateSkipMarker(at: time.seconds)
                // Drive the Up Next card (#15) off the same fine-grained observer.
                self.updateUpNext(at: time.seconds)
                self.updateOfflineSubtitleOverlay(at: time.seconds)
            }
        })

        // Single observer for `\.timeControlStatus` driving BOTH the transport/diagnostics
        // update and the rebuffer/stall spinner (#21). These were previously two separate
        // `observe()` calls on the same keypath; each hopped to the main actor via its own
        // Task, and FIFO Task ordering meant the transport handler effectively ran before the
        // spinner handler. We preserve that order explicitly here: `handleTimeControlTransport`
        // MUST run before `handleTimeControlBuffering` (the latter clears a surfaced error and
        // signals "playback active", which is conceptually downstream of the transport state).
        observers.store(player.observe(\.timeControlStatus, options: [.new]) { [weak self] avPlayer, _ in
            guard let self else { return }
            let status = avPlayer.timeControlStatus
            Task { @MainActor in
                guard self.lifecycleCallbacks.accepts(.videoPlaying, generation: observedPlaybackGeneration),
                      self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else { return }
                self.observeTimeControlStatus(status)
            }
        })

        // Scrobble on completion.
        observers.storeNotification(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.isCurrentObservedItem(playerItem,
                                                 itemGeneration: itemGeneration,
                                                 observedPlaybackGeneration: observedPlaybackGeneration) else {
                    self.recordIgnoredPlayerItemEvent("did_play_to_end",
                                                      playerItem: playerItem,
                                                      itemGeneration: itemGeneration,
                                                      observedPlaybackGeneration: observedPlaybackGeneration)
                    return
                }
                // The old scene ran out before a waiting jump could replace it. The film goes on there.
                guard !self.isJumpWaiting else { return }
                // FINDING 7: a seek landing at/near EOF can play straight to the end without the
                // live clock crossing `target - slack` (and possibly without a distinct `.playing`
                // transition the hold observer catches). Reaching end-of-time is a definitive
                // "seek settled" signal, so release any in-flight hold here too rather than leaving
                // it for the 12s ceiling. No-op when not seeking.
                if self.isSeeking { self.setSeeking(false) }
                self.maybeRecordDiagnosticSnapshot(force: true)
                self.recordPlaybackDiagnostic("playback.ended", fields: [
                    "resume": .millisecondsBucket(self.currentResumeMs),
                ])
                self.timeline.reportEnd()
                self.recordLocalPlaybackPosition()
                self.timeline.scrobble(trigger: .playedToEnd)
                // Play-to-end with a resolved, un-cancelled next item: autoplay it (#15).
                // `advanceToNextItem` re-flushes timeline/scrobble idempotently.
                if self.upNext.nextItem != nil, !self.upNext.isCancelled, self.autoPlayUpNextEnabled {
                    self.advanceToNextItem()
                } else {
                    self.player.pause()
                    self.refreshVideoNowPlayingMetadata(playbackRateOverride: 0)
                    self.stopVideoNowPlayingSession()
                    self.onPlaybackEnded?()
                }
            }
        })
    }

    /// Current-item status delivery after the observer's generation fences. Callable by
    /// deterministic local-player pins without depending on AVFoundation's scheduling.
    func observeTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        if status == .playing, !offlinePlaybackClosed,
           offlineObservedItemGeneration != currentPlayerItemGeneration {
            offlineObservedItemGeneration = currentPlayerItemGeneration
            offlineSession?.onPlaybackObserved?()
        }
        handleTimeControlTransport(status: status)
        handleTimeControlBuffering(status: status)
        if status == .playing { armChapterThumbnailPrefetchIfReady() }
    }

    // MARK: - Chapter thumbnail prefetch

    /// Schedules the session's chapter-thumbnail warm-up once real playback is underway. Online
    /// only: offline chapter images are local files the panel decodes immediately. Idempotent; a
    /// prefetch that yielded to a stall/seek re-arms on the next `.playing`.
    func armChapterThumbnailPrefetchIfReady() {
        guard sessionSource.kind != .offline,
              !offlinePlaybackClosed,
              !playbackError.isFailed,
              !chapters.isEmpty,
              currentTimeControlStatus == .playing else { return }
        chapterThumbnailPrefetcher.schedule(
            after: Self.chapterThumbnailPrefetchDelay,
            plan: { [weak self] in
                guard let self, !self.chapters.isEmpty else { return nil }
                return ChapterThumbnailPrefetcher.Plan(
                    chapterCount: self.chapters.count,
                    currentIndex: self.chapters.indexOfChapter(at: self.currentResumeMs),
                    request: { [weak self] index in
                        guard let self, self.chapters.indices.contains(index) else { return nil }
                        return self.chapterThumbnailRequest(for: self.chapters[index].thumb,
                                                            chapterIndex: index)
                    })
            },
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return self.shouldContinueChapterThumbnailPrefetch
            })
    }

    /// Prefetch is speculative: it stops for teardown and failure, and yields while the stream is
    /// stalled or seeking so it never adds requests while playback is waiting on the server.
    var shouldContinueChapterThumbnailPrefetch: Bool {
        !offlinePlaybackClosed
            && !playbackError.isFailed
            && !isSeeking
            && currentTimeControlStatus != .waitingToPlayAtSpecifiedRate
    }

    /// Transport/diagnostics half of the merged `\.timeControlStatus` observation. Runs
    /// BEFORE `handleTimeControlBuffering` (see the observer comment).
    @MainActor
    func handleTimeControlTransport(status: AVPlayer.TimeControlStatus) {
        currentTimeControlStatus = status
        hasObservedTimeControlStatus = true
        // First live signal from the fresh item: the preparation window is over and the
        // normal timeControlStatus-driven machinery owns the overlay from here.
        endItemPreparation()
        // FINDING 7: a seek near end-of-file can settle at a live clock that never crosses
        // `target - slack` (the file ends first), so the tick-loop "landed" check
        // (`clearSeekHoldIfLanded`) would never release the hold and the label (and
        // `currentResumeMs`, which returns `seekHoldTargetMs` while held) would stay frozen until
        // the 12s ceiling. The player reaching `.playing` after a seek means playback genuinely
        // resumed wherever it landed, so release the hold immediately. Independent of the clock
        // threshold; the ceiling remains only as a last-ditch backstop. Cheap no-op when not
        // seeking (clearSeekHold's own guard handles that).
        if status == .playing, isSeeking, !isJumpWaiting {
            NSLog("PlaybackController: seek hold released by timeControlStatus=.playing (target=%@)",
                  seekHoldTargetMs.map { String($0) } ?? "nil")
            setSeeking(false)
        }
        let paused = status == .paused || self.userWantsPaused
        self.timeline.report(state: paused ? .paused : .playing, force: true)
        if paused || status == .playing { self.recordLocalPlaybackPosition() }
        self.transport.set(paused: paused)
        if paused || status == .playing {
            self.transport.setPauseRequested(false)
        }
        refreshVideoNowPlayingMetadata(playbackRateOverride: paused ? 0 : nil)
        if self.lastDiagnosticTimeControlStatus != status {
            self.lastDiagnosticTimeControlStatus = status
            self.recordPlaybackDiagnostic("playback.time_control_status", fields: [
                "status": .label(Self.timeControlStatusLabel(status)),
            ])
        }
        updatePausedKeepalive()
        updateTransportStatus()
    }

    // MARK: - Skip markers (#14)

    /// Update the live Skip affordance for the given playhead time (seconds). Shows the
    /// button while the playhead sits inside an intro/credits range — minus a small tail
    /// before the end so it doesn't flicker off right at the boundary — and clears it
    /// otherwise. The first matching range wins (intro and credits never overlap in
    /// practice). No-op when the item carries no intro/credits markers, so the button
    /// simply never appears.
    func updateSkipMarker(at seconds: Double) {
        guard seconds.isFinite, !skipRanges.isEmpty else {
            if skipMarker.active != nil { skipMarker.clear() }
            return
        }
        let match = skipRanges.first { range in
            seconds >= range.startSeconds
                && seconds < max(range.startSeconds, range.endSeconds - skipMarkerTailSeconds)
        }
        if let match {
            let mode = skipMode(for: match.kind)
            switch mode {
            case .disabled:
                skipMarker.clear()
            case .manual:
                skipMarker.set(kind: match.kind, seekTargetSeconds: match.endSeconds)
            case .automatic:
                // The old scene can reach an intro while a jump waits.
                guard !isJumpWaiting else { return }
                performUserSeek(toMs: Int(match.endSeconds * 1000), askedByViewer: false)
                skipMarker.clear()
            }
        } else if skipMarker.active != nil {
            skipMarker.clear()
        }
    }

    /// Seek the player to the active marker's end and dismiss the Skip button. Uses
    /// zero tolerance so we land precisely past the intro/credits boundary. No-op when no
    /// marker is currently active.
    func skipCurrentMarker() {
        guard let active = skipMarker.active else { return }
        performUserSeek(toMs: Int(active.seekTargetSeconds * 1000))
        skipMarker.clear()
    }

    // MARK: - Up Next (#15)

    /// Seconds-before-end at which the Up Next card appears when the item carries no
    /// credits marker. (When a credits marker IS present, its start is used instead.)
    let upNextTailSeconds: Double = 30

    /// Countdown (seconds) shown on the Up Next card before it autoplays the next item.
    var upNextCountdownStart: Int {
        PlaybackPreferences.upNextCountdownSeconds()
    }

    var autoPlayUpNextEnabled: Bool {
        PlaybackPreferences.autoPlayUpNext()
    }

    func skipMode(for kind: SkipMarkerState.Kind) -> PlaybackPreferences.SkipMode {
        PlaybackPreferences.skipMode(intro: kind == .intro)
    }

    /// The most recent integer second at which the countdown was ticked, so the 0.5s marker
    /// observer only decrements once per wall-clock second (it fires twice per second).
    var upNextLastCountdownSecond: Int = -1

    /// Resolve the next item to play after the current one (#15). ONLY for episodes — for
    /// movies (and anything without a "next") there is no Up Next, which is correct and
    /// graceful. Uses the Plex play-queue API (`POST /playQueues` with `continuous=1`),
    /// which returns an ORDERED queue with the current item selected; the entry right after
    /// the selected offset is the next episode (PMS resolves season/show boundaries for us,
    /// so we don't need grandparent/index fields that `MediaItem` doesn't expose). The
    /// resolved item is a Sendable Codable model, so it crosses back to the main actor
    /// cleanly. Best-effort: any failure leaves `upNext.nextItem` nil and the card hidden.
    func resolveNextItem(observedPlaybackGeneration: Int) async {
        guard item.type == "episode" else { return }
        guard let server, let token, let machineIdentifier else { return }

        let req = PlayQueue.createRequest(server: server,
                                          token: token,
                                          identity: identity,
                                          machineIdentifier: machineIdentifier,
                                          ratingKey: item.ratingKey,
                                          type: "video",
                                          continuous: true)
        guard let resp = try? await client.send(req, as: PlayQueueResponse.self) else { return }
        guard isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }

        let queue = resp.mediaContainer.metadata
        guard !queue.isEmpty else { return }

        // Find the current item in the queue. Prefer the server-reported selected offset;
        // fall back to locating our ratingKey directly (PMS doesn't always echo an offset).
        let currentIndex: Int? = {
            if let offset = resp.mediaContainer.playQueueSelectedItemOffset,
               queue.indices.contains(offset),
               queue[offset].ratingKey == item.ratingKey {
                return offset
            }
            return queue.firstIndex { $0.ratingKey == item.ratingKey }
        }()

        guard let idx = currentIndex, queue.indices.contains(idx + 1) else {
            // No next item (e.g. last episode of the series). Leave the card hidden.
            return
        }
        let next = queue[idx + 1]
        // Only auto-advance within the same kind (episode → episode); skip any trailing
        // non-episode queue entry just in case.
        guard next.type == "episode" else { return }
        guard isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
        upNext.setNextItem(next)
    }

    /// Drive the Up Next card from the playhead (called by the 0.5s marker observer). Shows
    /// the card once the playhead enters the "near end" window — the credits marker start if
    /// present, else the last `upNextTailSeconds` — and ticks the countdown once per second
    /// while shown. At zero (or on play-to-end) it advances, unless the user cancelled.
    func updateUpNext(at seconds: Double) {
        // The old scene can reach the credits after the viewer jumped away from them.
        guard !isJumpWaiting else {
            if upNext.isShown {
                upNext.hide()
                upNextLastCountdownSecond = -1
            }
            return
        }
        // Nothing to show if there's no resolved next item or the user dismissed it.
        guard upNext.nextItem != nil, !upNext.isCancelled, autoPlayUpNextEnabled else { return }
        guard seconds.isFinite else { return }

        let durSecs = player.currentItem?.duration.seconds ?? 0
        guard durSecs.isFinite, durSecs > 0 else { return }

        // Trigger point: prefer the credits marker start; otherwise the last N seconds.
        let creditsStart = skipRanges.first { $0.kind == .credits }?.startSeconds
        let triggerAt = creditsStart ?? max(0, durSecs - upNextTailSeconds)

        guard seconds >= triggerAt else {
            // Before the window: ensure the card is hidden (e.g. user seeked backwards).
            if upNext.isShown {
                upNext.hide()
                upNextLastCountdownSecond = -1
            }
            return
        }

        // Inside the window: show the card and start/continue the countdown.
        if !upNext.isShown {
            let countdown = max(0, upNextCountdownStart)
            if countdown == 0 {
                advanceToNextItem()
                return
            }
            upNext.show(countdown: countdown)
            upNextLastCountdownSecond = Int(seconds)
            return
        }

        // Tick the countdown at most once per wall-clock second.
        let nowSecond = Int(seconds)
        if nowSecond != upNextLastCountdownSecond {
            upNextLastCountdownSecond = nowSecond
            let remaining = upNext.countdown - 1
            if remaining <= 0 {
                advanceToNextItem()
            } else {
                upNext.setCountdown(remaining)
            }
        }
    }

    /// User tapped "Play Now" on the Up Next card: advance immediately.
    func playNextNow() {
        advanceToNextItem()
    }

    /// User dismissed the Up Next card: suppress autoplay for THIS item (the card won't
    /// reappear until the next item rebuilds the controller).
    func cancelUpNext() {
        upNext.cancel()
        upNextLastCountdownSecond = -1
    }

    /// Advance to the resolved next item. Flushes a final timeline + scrobble for the
    /// finishing episode (so Continue Watching / watched state is correct) before handing
    /// the next item to the presenter, which swaps the presented item and rebuilds this
    /// view/controller. Idempotent via `upNext.isAdvancing`.
    func advanceToNextItem() {
        guard let next = upNext.nextItem, !upNext.isAdvancing else { return }
        upNext.beginAdvancing()
        // Make sure the finished episode's progress is reported before we tear down.
        timeline.report(state: .stopped, force: true)
        timeline.scrobble(trigger: .advance)
        player.pause()
        refreshVideoNowPlayingMetadata(playbackRateOverride: 0)
        onAdvanceToNext?(next)
    }

    // MARK: - Opt-in diagnostic event helpers

    nonisolated static func recordRemotePrewarmObservation(_ observation: HLSSessionPrewarmer.Observation) {
        guard AppDiagnostics.isEnabled else { return }
        var fields: [String: DiagnosticFieldValue] = [
            "phase": .label(observation.phase.rawValue),
            "elapsed_ms": .int(observation.elapsedMS),
            "success": .bool(observation.success),
            "start_time_ticks_present": .bool(observation.startTimeTicksPresent),
        ]
        if let status = observation.httpStatus { fields["http_status"] = .int(status) }
        if let code = observation.urlErrorCode { fields["url_error_code"] = .int(code) }
        if let kind = observation.playlistKind { fields["playlist_kind"] = .label(kind.rawValue) }
        if let count = observation.ordinaryURIsWithStartTimeTicks { fields["ordinary_ticks_uris"] = .int(count) }
        if let count = observation.quotedURIsWithStartTimeTicks { fields["quoted_ticks_uris"] = .int(count) }
        if let timeline = observation.timeline {
            fields["segment_count"] = .int(timeline.segmentCount)
            fields["end_list"] = .bool(timeline.endList)
            if let value = timeline.mediaSequence { fields["media_sequence"] = .int(value) }
            if let value = timeline.totalDurationMS { fields["playlist_duration_ms"] = .int(value) }
            if let value = timeline.startOffsetMS { fields["playlist_start_ms"] = .int(value) }
            if let value = timeline.firstSegmentExtension { fields["first_segment_format"] = .label(value.rawValue) }
            if let value = timeline.firstSegmentOrdinal { fields["first_segment_ordinal"] = .int(value) }
        }
        AppDiagnostics.record(.playback, "playback.remote_prewarm_phase", fields: fields)
    }

    func recordPlaybackDiagnostic(_ name: String,
                                  fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) {
        guard AppDiagnostics.isEnabled else { return }
        AppDiagnostics.record(.playback, name, fields: diagnosticFields(fields()))
    }

    func recordTranscodeDiagnostic(_ name: String,
                                   fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) {
        guard AppDiagnostics.isEnabled else { return }
        AppDiagnostics.record(.transcode, name, fields: diagnosticFields(fields()))
    }

    var performanceBackendLabel: String {
        switch sessionSource {
        case .offline: return "Local"
        case .mediaBrowser(let session): return session.backendLabel
        case .plex: return "Plex"
        }
    }

    var performancePathMode: String {
        sessionSource.pathMode
    }

    static func httpStatus(from error: Error) -> Int? {
        if case PlexError.http(let status) = error { return status }
        return nil
    }

    static func safeErrorSummary(_ error: Error?) -> String {
        DiagnosticRedactor.safeErrorSummary(error)
    }

    func maybeRecordDiagnosticSnapshot(force: Bool = false, alreadySampled: Bool = false) {
        guard AppDiagnostics.isEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastDiagnosticSnapshotUptime >= Self.diagnosticSnapshotIntervalSeconds else {
            return
        }
        if !alreadySampled {
            diagnostics.sample(player: player, includeAccessLog: true)
        }
        lastDiagnosticSnapshotUptime = now
        recordPlaybackDiagnostic("playback.snapshot", fields: runtimeSnapshotFields())
    }

}
