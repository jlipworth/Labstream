import Foundation
import AVFoundation
#if !os(macOS)
import AVFAudio
import PMSKit
import UIKit
#endif

/// Interruption resume intent is session authority, not player-item authority. It must
/// survive observer rebinds performed while swapping an item, but full teardown clears it.
@MainActor
final class AudioInterruptionResumeAuthority {
    private var wasPlaying = false

    func interruptionBegan(wasPlaying: Bool) {
        self.wasPlaying = wasPlaying
    }

    func interruptionEnded(shouldResume: Bool) -> Bool {
        guard wasPlaying else { return false }
        wasPlaying = false
        return shouldResume
    }

    func reset() {
        wasPlaying = false
    }
}

#if os(macOS)
/// Native macOS has no AVAudioSession. Keep the shared playback controllers calling the
/// same lifecycle hooks while deferring real Mac media-session behavior to the playback
/// feature slice.
@MainActor
final class AudioSessionCoordinator {
    // Never called on the Mac.
    /// Whether the owner's film hasn't played yet.
    var isStarting: (@MainActor () -> Bool)?
    /// The app left the foreground and playback may not go on there.
    var onForegroundLost: (@MainActor (_ inBackground: Bool) -> Void)?
    /// The system, not the listener, paused playback: headphones were disconnected or a call began.
    var onSystemPause: (@MainActor () -> Void)?
    /// A call or other interruption ended and playback may go on. Return true if the owner did that
    /// itself, because its player holds nothing that should simply play.
    var onSystemResume: (@MainActor () -> Bool)?
    /// Whether the owner plays, or has stopped its player for a moment but means to play on. Decides
    /// whether playback resumes after a call. Without it, the player's own status does.
    var isPlaying: (@MainActor () -> Bool)?

    init(player: AVPlayer,
         mode: PlatformAudioSessionMode = .moviePlayback,
         pausesOnBackground: Bool = true,
         shouldContinueOnBackground: @escaping @MainActor () -> Bool = { false }) {}

    func activate() {}
    func deactivate() {}
    func cancelInterruptionResume() {}
    func installObservers(isCurrent: @escaping @MainActor () -> Bool = { true },
                          isOpen: (@MainActor () -> Bool)? = nil) {}
    func reinstallObservers(isCurrent: @escaping @MainActor () -> Bool = { true },
                            isOpen: (@MainActor () -> Bool)? = nil) {}
    func removeObservers() {}
}
#else

/// Owns the shared `AVAudioSession` and the interruption / route-change /
/// app-lifecycle handling for one playback session (#17, P5).
///
/// Extracted from `PlaybackController`: activation + observer registration happen
/// once per controller lifetime (both are idempotent, so a Quality reload — which
/// re-enters the controller's `load` — never double-registers), and teardown
/// releases the session, notifying other audio apps so they can resume.
///
/// Shared by video (`PlaybackController`, the defaults: `.moviePlayback` mode,
/// pause on background unless PiP/AirPlay is active) and music (`MusicPlayerController`:
/// `.default` mode, `pausesOnBackground: false` so audio keeps playing when the app
/// loses the foreground). The interruption and route-change handling is identical for both.
@MainActor
final class AudioSessionCoordinator {

    /// The system, not the listener, paused playback: headphones were disconnected or a call began.
    var onSystemPause: (@MainActor () -> Void)?
    /// A call or other interruption ended and playback may go on. Return true if the owner did that
    /// itself, because its player holds nothing that should simply play.
    var onSystemResume: (@MainActor () -> Bool)?
    /// Whether the owner plays, or has stopped its player for a moment but means to play on. Decides
    /// whether playback resumes after a call. Without it, the player's own status does.
    var isPlaying: (@MainActor () -> Bool)?

    /// Playback may not go on, because the app went to the background, or stayed inactive while a film was
    /// playing. The player is already paused. Only the background also decides about an item that the
    /// owner is about to give it.
    var onForegroundLost: (@MainActor (_ inBackground: Bool) -> Void)?

    /// Whether the owner's film hasn't played yet. A resign-active doesn't pause it then: an alert, Siri
    /// or Control Center would leave a film that never starts.
    var isStarting: (@MainActor () -> Bool)?

    /// Where the app's own lifecycle notices arrive. Tests use their own, so they pause no other player.
    var lifecycleCenter = NotificationCenter.default

    private let player: AVPlayer

    /// `AVAudioSession` mode applied in `activate()`. `.moviePlayback` for video
    /// (the default, matching the original extraction), `.default` for music.
    private let mode: PlatformAudioSessionMode

    /// Whether losing the foreground should pause playback. True for video (it can't
    /// decode/render in the background); false for music, which should keep playing.
    private let pausesOnBackground: Bool

    /// Video normally pauses on app-background/resign-active, but iOS is allowed to keep
    /// rendering/streaming when playback is explicitly externalized through PiP or AirPlay.
    private let shouldContinueOnBackground: @MainActor () -> Bool

    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?
    private var didEnterBackgroundObserver: NSObjectProtocol?
    private var didBecomeActiveObserver: NSObjectProtocol?
    /// Deferred resign-active pause (iOS). Cancelled by `didBecomeActive`, superseded by
    /// `didEnterBackground`, and dropped with the observers.
    private var pendingResignActivePause: Task<Void, Never>?

    /// How long a resign-active must last before ordinary video pauses. A transient inactive
    /// phase is not background: an iPhone Duo fold, a Control Center or Notification Center
    /// pull, or the start of an automatic Picture in Picture transition all resign active
    /// briefly, and pausing immediately would stall playback that should continue (and race
    /// PiP becoming active). `didEnterBackground` still pauses at once. tvOS and visionOS keep
    /// their immediate resign-active pause.
    #if os(iOS)
    static let resignActivePauseDelay: Duration? = .milliseconds(400)
    #else
    static let resignActivePauseDelay: Duration? = nil
    #endif

    /// True when an audio interruption paused playback while the user had it playing.
    /// Gates auto-resume after `.ended/.shouldResume`: background pauses deliberately
    /// never set this flag, so returning foreground or a coincident interruption-ended
    /// event cannot restart video behind the user's back.
    private let interruptionResumeAuthority = AudioInterruptionResumeAuthority()

    init(player: AVPlayer,
         mode: PlatformAudioSessionMode = .moviePlayback,
         pausesOnBackground: Bool = true,
         shouldContinueOnBackground: @escaping @MainActor () -> Bool = { false }) {
        self.player = player
        self.mode = mode
        self.pausesOnBackground = pausesOnBackground
        self.shouldContinueOnBackground = shouldContinueOnBackground
    }

    /// Configure and activate the shared `AVAudioSession` for playback.
    ///
    /// Category `.playback` with the stored `mode` — `.moviePlayback` for video (routes
    /// audio to the cinema/system output, plays through the silent switch, and is what
    /// AVKit expects for the docked/expanded screen), `.default` for music. Activate once
    /// before the first item loads; subsequent (re)loads (e.g. a Quality reload) reuse
    /// the already-active session.
    ///
    /// Conservative by design: audio already worked without explicit config, so `.playback`
    /// must not regress that — it's the documented category for exactly this use and does not
    /// mute. Failures are logged (never fatal) so a session-config hiccup can't black-hole
    /// playback.
    func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: mode)
            try session.setActive(true)
        } catch {
            NSLog("AudioSessionCoordinator: AVAudioSession configuration failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
        }
    }

    /// Deactivate the shared audio session on teardown, notifying other audio apps so they
    /// can resume. Best-effort: a failure here is logged, never fatal. Notifying on
    /// deactivation is the recommended behavior so we don't leave the session pinned for a
    /// subsequent player or another app.
    func deactivate() {
        do {
            try AVAudioSession.sharedInstance()
                .setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            NSLog("AudioSessionCoordinator: AVAudioSession deactivation failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
        }
    }

    /// Register the audio-session (interruption / route-change) observers — and, when
    /// `pausesOnBackground` is set, the app-lifecycle (background) observers — exactly once
    /// for this coordinator's lifetime. Idempotent: a second call is a no-op, so we never
    /// double-register. All closures hop to the `@MainActor` before touching player state,
    /// satisfying Swift 6 strict concurrency.
    ///
    /// `isCurrent` is the authority of one player item. Going to the background concerns the whole
    /// session instead, also while an item is being replaced, so it asks `isOpen` when that is given.
    /// A resign-active doesn't: a system alert must not decide about the next item.
    func installObservers(isCurrent: @escaping @MainActor () -> Bool = { true },
                          isOpen: (@MainActor () -> Bool)? = nil) {
        guard interruptionObserver == nil else { return }
        let isOpen = isOpen ?? isCurrent
        let center = NotificationCenter.default

        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // Extract the Sendable scalars (raw UInts) from the non-Sendable userInfo BEFORE
            // hopping actors, so nothing risks a data race crossing into the @MainActor task.
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor in
                guard isCurrent() else { return }
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard isCurrent() else { return }
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }

        // Background-aware playback (P5): video can't decode/render in the background and a
        // live transcode session would keep churning unless the system is rendering via PiP
        // or AirPlay. Pause on background, and on a resign-active that outlasts
        // `resignActivePauseDelay`, for ordinary video. We do NOT auto-resume on return —
        // that's the user's choice. Music sessions opt out (`pausesOnBackground: false`):
        // audio-only playback keeps going in the background.
        if pausesOnBackground {
            resignActiveObserver = lifecycleCenter.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard isCurrent() else { return }
                    self?.handleResignActive(isCurrent: isCurrent)
                }
            }

            didBecomeActiveObserver = lifecycleCenter.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.cancelPendingResignActivePause(outcome: "became_active")
                }
            }

            didEnterBackgroundObserver = lifecycleCenter.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard isOpen() else { return }
                    self?.cancelPendingResignActivePause(outcome: nil)
                    self?.pauseForBackground(reason: "background")
                }
            }
        }
    }

    /// Rebind queued-callback authority for a replacement player item without forgetting
    /// that this session paused for an interruption. An interruption can outlive an item
    /// reload; only full session teardown should discard its eventual resume decision.
    func reinstallObservers(isCurrent: @escaping @MainActor () -> Bool = { true },
                            isOpen: (@MainActor () -> Bool)? = nil) {
        removeObservers(resetInterruptionState: false)
        installObservers(isCurrent: isCurrent, isOpen: isOpen)
    }

    /// Tear down the session/lifecycle observers. Called from the controller's `stop()`
    /// (and is safe to call more than once).
    func removeObservers() {
        removeObservers(resetInterruptionState: true)
    }

    private func removeObservers(resetInterruptionState: Bool) {
        if resetInterruptionState {
            interruptionResumeAuthority.reset()
        }
        let center = NotificationCenter.default
        if let interruptionObserver {
            center.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeChangeObserver {
            center.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
        if let resignActiveObserver {
            lifecycleCenter.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        if let didEnterBackgroundObserver {
            lifecycleCenter.removeObserver(didEnterBackgroundObserver)
            self.didEnterBackgroundObserver = nil
        }
        if let didBecomeActiveObserver {
            lifecycleCenter.removeObserver(didBecomeActiveObserver)
            self.didBecomeActiveObserver = nil
        }
        pendingResignActivePause?.cancel()
        pendingResignActivePause = nil
    }

    private func handleResignActive(isCurrent: @escaping @MainActor () -> Bool) {
        guard isStarting?() != true else {
            recordLifecyclePause(reason: "resign", outcome: "ignored_starting",
                                 wasPlaying: player.timeControlStatus != .paused)
            return
        }
        guard let delay = Self.resignActivePauseDelay else {
            pauseForBackground(reason: "resign")
            return
        }
        pendingResignActivePause?.cancel()
        pendingResignActivePause = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, isCurrent() else { return }
            self.pendingResignActivePause = nil
            guard self.isStarting?() != true else { return }
            self.pauseForBackground(reason: "resign")
        }
    }

    private func cancelPendingResignActivePause(outcome: String?) {
        guard let pending = pendingResignActivePause else { return }
        pending.cancel()
        pendingResignActivePause = nil
        if let outcome {
            AppDiagnostics.record(.playback, "player.lifecycle_pause", fields: [
                "reason": .label("resign"),
                "outcome": .label("cancelled_\(outcome)"),
            ])
        }
    }

    /// The listener paused. The end of a call that is still going on must not undo that.
    func cancelInterruptionResume() {
        interruptionResumeAuthority.reset()
    }

    /// Handle an `AVAudioSession.interruptionNotification`.
    ///
    /// `.began`: remember whether we were actively playing (so we don't later resume a
    /// user-paused stream) and pause. `.ended`: if the system says `.shouldResume` AND we
    /// were the ones who paused (the user hadn't manually paused before the interruption),
    /// resume — otherwise leave it paused and respect the user's intent.
    func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

        switch type {
        case .began:
            // Only flag for resume if playback was actually running; a paused player should
            // stay paused.
            let wasPlaying = isPlaying?() ?? (player.timeControlStatus != .paused)
            interruptionResumeAuthority.interruptionBegan(wasPlaying: wasPlaying)
            if wasPlaying {
                player.pause()
            }
            // The system can have stopped the player already, so this doesn't depend on `wasPlaying`.
            onSystemPause?()
        case .ended:
            let options: AVAudioSession.InterruptionOptions =
                optionsRaw.map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            if interruptionResumeAuthority.interruptionEnded(
                shouldResume: options.contains(.shouldResume)
            ) {
                // Re-activate the session (the interruption may have deactivated it) and
                // resume only because WE paused while the user had it playing.
                activate()
                if onSystemResume?() != true { player.play() }
            }
        @unknown default:
            break
        }
    }

    /// Handle an `AVAudioSession.routeChangeNotification`. On `.oldDeviceUnavailable`
    /// (headphones / AirPods unplugged or disconnected) pause, so audio doesn't suddenly
    /// blast out of the speakers — the standard system behavior. Other reasons are ignored.
    func handleRouteChange(reasonRaw: UInt?) {
        guard let reasonRaw,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
        if reason == .oldDeviceUnavailable {
            player.pause()
            onSystemPause?()
        }
    }

    /// Pause video when the app is backgrounded / loses the foreground (P5), unless the system
    /// is actively rendering it in PiP or over AirPlay. We deliberately do NOT auto-resume on
    /// foreground: resume is the user's choice on return. Do not set the interruption-resume
    /// flag here, or a later interruption-ended notification with `.shouldResume` can restart
    /// playback.
    private func pauseForBackground(reason: String) {
        let wasPlaying = player.timeControlStatus != .paused
        #if os(iOS)
        if player.isExternalPlaybackActive || isAirPlayRouteActive {
            recordLifecyclePause(reason: reason, outcome: "continued_external", wasPlaying: wasPlaying)
            return
        }
        #endif
        guard !shouldContinueOnBackground() else {
            recordLifecyclePause(reason: reason, outcome: "continued_system", wasPlaying: wasPlaying)
            return
        }
        if wasPlaying {
            player.pause()
        }
        onForegroundLost?(reason == "background")
        recordLifecyclePause(reason: reason, outcome: wasPlaying ? "paused" : "already_paused",
                             wasPlaying: wasPlaying)
    }

    private func recordLifecyclePause(reason: String, outcome: String, wasPlaying: Bool) {
        AppDiagnostics.record(.playback, "player.lifecycle_pause", fields: [
            "reason": .label(reason),
            "outcome": .label(outcome),
            "was_playing": .bool(wasPlaying),
        ])
    }

    #if os(iOS)
    private var isAirPlayRouteActive: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { output in
            output.portType == .airPlay
        }
    }
    #endif
}
#endif
