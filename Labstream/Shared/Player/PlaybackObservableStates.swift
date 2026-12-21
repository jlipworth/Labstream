import Foundation
import Observation
import PMSKit

/// Observable failure surface for a `PlaybackController`. Modeled as its own object
/// (mirroring `PlaybackDiagnostics`) so PlayerView/DetailView can react to a failure and
/// show an error + Retry without the whole controller needing to be `@Observable`.
/// Error surfaced when a failure-recovery rebuild can't reach playback within the View's
/// reconnect watchdog window (GH #33). Its message is controlled by Labstream and safe for the
/// Retry/Close overlay.
struct ReconnectTimeoutError: LocalizedError {
    var errorDescription: String? {
        "Couldn't reconnect to the server. It may be busy or briefly unreachable — try again."
    }
}


@Observable
@MainActor
final class OfflineSubtitleOverlayState {
    var text: String?
    func set(_ value: String?) {
        if text != value { text = value }
    }
}

/// Isolated `@Observable` owner for `PlaybackScrubState`.
///
/// Holding this reference on `CustomPlayerView` / `CustomCinemaScaffoldView` instead of an
/// inline `@State var scrubState` prevents 2Hz playhead ticks from invalidating the player
/// root, `PlayerLayerView`, `RealityView`, or hidden chrome. `hasDuration` and `isDragging`
/// are tracked separately from `state` so skip-button enablement and drag-preview visibility
/// do not re-evaluate on ordinary playback ticks.
@Observable
@MainActor
final class PlaybackScrubStore {
    private(set) var state: PlaybackScrubState
    private(set) var hasDuration: Bool
    private(set) var isDragging: Bool

    init(durationMs: Int = 0, livePositionMs: Int = 0) {
        let initial = PlaybackScrubState(durationMs: durationMs, livePositionMs: livePositionMs)
        self.state = initial
        self.hasDuration = initial.durationMs > 0
        self.isDragging = initial.isDragging
    }

    init(state: PlaybackScrubState) {
        self.state = state
        self.hasDuration = state.durationMs > 0
        self.isDragging = state.isDragging
    }

    var durationMs: Int { state.durationMs }
    var livePositionMs: Int { state.livePositionMs }
    var draftPositionMs: Int? { state.draftPositionMs }
    var committedTargetMs: Int? { state.committedTargetMs }
    var displayedPositionMs: Int { state.displayedPositionMs }

    func updateDuration(_ durationMs: Int) {
        apply { $0.updateDuration(durationMs) }
    }

    func updateLivePosition(_ positionMs: Int,
                            commitToleranceMs: Int = 2000,
                            holdCommittedTarget: Bool = false) {
        apply {
            $0.updateLivePosition(positionMs,
                                  commitToleranceMs: commitToleranceMs,
                                  holdCommittedTarget: holdCommittedTarget)
        }
    }

    /// Atomically sync duration and (when not dragging) live playhead in a single observable
    /// equality check so a 500ms clock tick triggers at most one update and zero updates on no-op.
    func syncFromClock(durationMs: Int,
                       livePositionMs: Int,
                       commitToleranceMs: Int = 2000,
                       holdCommittedTarget: Bool = false) {
        apply { state in
            state.updateDuration(durationMs)
            if !state.isDragging {
                state.updateLivePosition(livePositionMs,
                                         commitToleranceMs: commitToleranceMs,
                                         holdCommittedTarget: holdCommittedTarget)
            }
        }
    }

    func beginDrag(livePositionMs: Int) {
        apply { $0.beginDrag(livePositionMs: livePositionMs) }
    }

    func updateDrag(fraction: Double) {
        apply { $0.updateDrag(fraction: fraction) }
    }

    @discardableResult
    func commit() -> Int? {
        apply { $0.commit() }
    }

    @discardableResult
    func commit(toMs targetMs: Int) -> Int? {
        apply { $0.commit(toMs: targetMs) }
    }

    func cancel() {
        apply { $0.cancel() }
    }

    @discardableResult
    private func apply<T>(_ mutate: (inout PlaybackScrubState) -> T) -> T {
        var next = state
        let result = mutate(&next)
        guard next != state else { return result }
        state = next
        let nextHasDuration = next.durationMs > 0
        if hasDuration != nextHasDuration { hasDuration = nextHasDuration }
        if isDragging != next.isDragging { isDragging = next.isDragging }
        return result
    }
}

@Observable
@MainActor
final class VideoTranscodeConsentState {
    var generation: Int?
    var isPending: Bool { generation != nil }
}

@Observable
@MainActor
final class PlaybackError {
    /// True when playback has failed and the UI should present the error + Retry.
    private(set) var isFailed = false
    /// Privacy-safe, app-authored explanation with a stable support code.
    private(set) var message: String?

    private(set) var failure: PlaybackFailure?

    func set(_ error: Error?) {
        let classified = PlaybackFailure.classify(error)
        failure = classified
        isFailed = true
        message = classified.message
        // Retain the local plain-language decoder/TLS explanations without weakening the
        // typed backend/HTTP/consent vocabulary or exposing localized server descriptions.
        if classified.code == .unknown,
           let explanation = PlaybackFailureExplanation.message(for: error) {
            message = "\(explanation) [\(classified.code.rawValue)]"
        }
    }

    func clear() {
        isFailed = false
        message = nil
        failure = nil
    }
}

/// User-facing transport overlay state derived inside `PlaybackController` from AVPlayer status,
/// user intent, retry lifecycle, and surfaced failures. Kept as a value enum so SwiftUI surfaces
/// render one mutually-exclusive overlay instead of composing several booleans.
enum PlaybackTransportStatus: Equatable {
    case none
    case buffering
    case pausedBuffering
    case preparingLocal(isPaused: Bool, hasObservedPlayback: Bool)
    case reconnecting
    case failed(message: String?)

    var diagnosticLabel: String {
        switch self {
        case .none: return "none"
        case .buffering: return "buffering"
        case .pausedBuffering: return "paused_buffering"
        case .preparingLocal(let isPaused, let hasObservedPlayback):
            if isPaused { return "paused_local_preparation" }
            return hasObservedPlayback ? "local_media_wait" : "local_initial_preparation"
        case .reconnecting: return "reconnecting"
        case .failed: return "failed"
        }
    }

    var keepsChromeVisible: Bool {
        switch self {
        case .none, .buffering, .pausedBuffering, .preparingLocal:
            false
        case .reconnecting, .failed:
            true
        }
    }
}

extension PlaybackTransportStatus {
    /// Buffering-class states: AVPlayer is waiting for media. These share the show delay,
    /// minimum-visible hold, and staged spinner → card escalation.
    var isWaitingForMedia: Bool {
        switch self {
        case .buffering, .pausedBuffering, .preparingLocal: true
        case .none, .reconnecting, .failed: false
        }
    }

    /// States that always present the full card. A paused wait means the viewer explicitly
    /// paused and is engaged, so they get the "Resume when ready" affordance at once;
    /// reconnect and failure need their Close/Retry actions.
    var presentsCardImmediately: Bool {
        switch self {
        case .pausedBuffering, .reconnecting, .failed: true
        case .preparingLocal(let isPaused, _): isPaused
        case .none, .buffering: false
        }
    }
}

/// How much of a visible transport status is rendered. Stage 1 is a lightweight spinner over
/// the picture; stage 2 is the full card with copy and the Pause / "Resume when ready" action.
enum PlaybackTransportStatusStage: Equatable {
    case spinner
    case card
}

/// Presentation state machine for the transport status (see PLAYBACK-ARCHITECTURE.md,
/// "Buffering and stalls"). The controller feeds the raw resolved status on every change; this
/// object owns every timer so views only render `status` + `stage`:
///
/// - Buffering-class waits publish nothing until `showDelay` elapses, so short waits never flash.
///   The one exception is a remote wait before the current item has played any frame (black
///   surface, nothing to cover), which shows the spinner at once.
/// - Once shown, a wait stays visible for at least `minimumVisible` so waiting ↔ playing chatter
///   cannot flicker.
/// - A continuous wait starts as the spinner and escalates to the card after `escalation`
///   (measured from the start of the wait). Paused waits present the card directly. A wait
///   never demotes from the card back to the spinner.
/// - `.reconnecting` / `.failed` publish immediately and preempt any pending timer.
@Observable
@MainActor
final class PlaybackTransportStatusState {
    struct Timing: Equatable {
        var showDelay: Duration = .milliseconds(600)
        var minimumVisible: Duration = .milliseconds(600)
        var escalation: Duration = .milliseconds(3_500)

        static let standard = Timing()
    }

    /// Schedules `action` after `delay` on the main actor and returns its cancellation.
    typealias Scheduler = @MainActor (Duration, @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    static let taskScheduler: Scheduler = { delay, action in
        let task = Task { @MainActor in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }

    /// The presented status (`.none` while hidden or while a wait is still inside its show delay).
    private(set) var status: PlaybackTransportStatus = .none
    /// The presented stage; meaningful only while `status != .none`.
    private(set) var stage: PlaybackTransportStatusStage = .spinner

    /// The latest status requested by the controller, before presentation timing.
    @ObservationIgnored private(set) var requestedStatus: PlaybackTransportStatus = .none
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let scheduler: Scheduler
    @ObservationIgnored private var cancelShowTimer: (@MainActor () -> Void)?
    @ObservationIgnored private var cancelMinimumVisibleTimer: (@MainActor () -> Void)?
    @ObservationIgnored private var cancelEscalationTimer: (@MainActor () -> Void)?
    @ObservationIgnored private var isWaitActive = false
    @ObservationIgnored private var hasEscalated = false
    @ObservationIgnored private var isMinimumVisibleSatisfied = true
    #if DEBUG
    @ObservationIgnored private var heldStatusForTesting: PlaybackTransportStatus?
    #endif

    init(timing: Timing = .standard, scheduler: @escaping Scheduler = PlaybackTransportStatusState.taskScheduler) {
        self.timing = timing
        self.scheduler = scheduler
    }

    var activeStatus: PlaybackTransportStatus? {
        status == .none ? nil : status
    }

    var keepsChromeVisible: Bool {
        status.keepsChromeVisible
    }

    /// Feed the controller's resolved status. `hasObservedPlayback` is whether the current item
    /// has rendered playback yet; it only matters for remote waits (local preparation carries
    /// its own flag and always honors the show delay so an instant local open never flashes).
    func set(_ value: PlaybackTransportStatus, hasObservedPlayback: Bool = true) {
        #if DEBUG
        if heldStatusForTesting != nil { return }
        #endif
        apply(value, hasObservedPlayback: hasObservedPlayback)
    }

    #if DEBUG
    /// Debug fixtures: pin the requested status (ignoring controller updates) while still
    /// running it through the real presentation timing, so reviews see both stages.
    func holdForTesting(_ value: PlaybackTransportStatus) {
        heldStatusForTesting = nil
        apply(value, hasObservedPlayback: true)
        heldStatusForTesting = value
    }
    #endif

    private func apply(_ value: PlaybackTransportStatus, hasObservedPlayback: Bool) {
        requestedStatus = value
        switch value {
        case .none:
            cancel(&cancelShowTimer)
            if status == .none {
                endWait()
            } else if isMinimumVisibleSatisfied || !status.isWaitingForMedia {
                hide()
            }
            // Otherwise the minimum-visible timer hides it, unless waiting resumes first.
        case .reconnecting, .failed:
            cancel(&cancelShowTimer)
            cancel(&cancelMinimumVisibleTimer)
            endWait()
            isMinimumVisibleSatisfied = true
            publish(value, stage: .card)
        case .buffering, .pausedBuffering, .preparingLocal:
            if !isWaitActive { beginWait() }
            if status != .none {
                publish(value, stage: waitingStage(for: value))
            } else if cancelShowTimer == nil {
                if showsWithoutDelay(value, hasObservedPlayback: hasObservedPlayback) {
                    show()
                } else {
                    cancelShowTimer = scheduler(timing.showDelay) { [weak self] in
                        self?.showDelayElapsed()
                    }
                }
            }
            // A pending show publishes whatever `requestedStatus` is when it fires.
        }
    }

    private func showsWithoutDelay(_ value: PlaybackTransportStatus, hasObservedPlayback: Bool) -> Bool {
        switch value {
        case .buffering, .pausedBuffering: !hasObservedPlayback
        default: false
        }
    }

    /// A wait never demotes from the card back to the spinner: once a paused wait (or the
    /// escalation timer) has shown the card, the rest of that continuous wait keeps it.
    private func waitingStage(for value: PlaybackTransportStatus) -> PlaybackTransportStatusStage {
        if value.presentsCardImmediately { hasEscalated = true }
        return hasEscalated ? .card : .spinner
    }

    private func beginWait() {
        isWaitActive = true
        hasEscalated = false
        cancel(&cancelEscalationTimer)
        cancelEscalationTimer = scheduler(timing.escalation) { [weak self] in
            self?.escalationElapsed()
        }
    }

    private func endWait() {
        cancel(&cancelShowTimer)
        cancel(&cancelEscalationTimer)
        isWaitActive = false
        hasEscalated = false
    }

    private func showDelayElapsed() {
        cancelShowTimer = nil
        guard requestedStatus.isWaitingForMedia, status == .none else { return }
        show()
    }

    private func show() {
        cancel(&cancelShowTimer)
        publish(requestedStatus, stage: waitingStage(for: requestedStatus))
        isMinimumVisibleSatisfied = false
        cancel(&cancelMinimumVisibleTimer)
        cancelMinimumVisibleTimer = scheduler(timing.minimumVisible) { [weak self] in
            self?.minimumVisibleElapsed()
        }
    }

    private func minimumVisibleElapsed() {
        cancelMinimumVisibleTimer = nil
        isMinimumVisibleSatisfied = true
        if requestedStatus == .none, status != .none { hide() }
    }

    private func escalationElapsed() {
        cancelEscalationTimer = nil
        guard isWaitActive else { return }
        hasEscalated = true
        if status.isWaitingForMedia, requestedStatus.isWaitingForMedia, stage != .card {
            stage = .card
        }
    }

    private func hide() {
        cancel(&cancelMinimumVisibleTimer)
        endWait()
        isMinimumVisibleSatisfied = true
        if status != .none { status = .none }
        if stage != .spinner { stage = .spinner }
    }

    private func publish(_ value: PlaybackTransportStatus, stage newStage: PlaybackTransportStatusStage) {
        if status != value { status = value }
        if stage != newStage { stage = newStage }
    }

    private func cancel(_ timer: inout (@MainActor () -> Void)?) {
        timer?()
        timer = nil
    }
}

/// Observable state for the playback-speed selection (R5). Modeled as its own object
/// (mirroring `PlaybackError`/`SkipMarkerState`) so the Speed menu renders the
/// active-rate checkmark and reacts to a programmatic reapply (e.g. after a Quality reload)
/// without making the whole controller observable.
@Observable
@MainActor
final class PlaybackSpeedState {
    /// The active playback rate (1.0 == normal). Seeded from the persisted choice.
    var speed: Float = 1.0
}

/// Observable mirror of the player's paused state. Modeled as its own object (mirroring
/// `PlaybackError`) so `PlayerControlSurface` can gate the "✕ Close" contextual action on
/// pause without making the whole controller observable. `.waitingToPlayAtSpecifiedRate`
/// (stall/prime) deliberately counts as NOT paused — a starved stream shouldn't surface
/// Close; the failure path does that explicitly once the watchdog fires.
@Observable
@MainActor
final class TransportState {
    /// True exactly while `timeControlStatus == .paused`.
    private(set) var isPaused = false
    /// True after the user taps Pause while AVPlayer is still loading/priming and before KVO
    /// catches up to `.paused`. The chrome should present Play immediately in this state.
    private(set) var pauseRequested = false

    var showsPausedControl: Bool {
        isPaused || pauseRequested
    }

    /// Set the paused flag. Idempotent so duplicate KVO callbacks don't churn the observable.
    func set(paused: Bool) {
        if isPaused != paused { isPaused = paused }
        if paused, pauseRequested {
            pauseRequested = false
        }
    }

    func setPauseRequested(_ value: Bool) {
        if pauseRequested != value { pauseRequested = value }
    }
}

/// Observable state for the Skip Intro / Skip Credits affordance (#14). Modeled as its own
/// object (mirroring `PlaybackError`) so PlayerView's overlay can react to a marker becoming
/// active/inactive without making the whole controller observable. `active` is `nil` when the
/// playhead is outside every intro/credits range; otherwise it carries the marker kind (which
/// labels the button) and the seek target (the marker's end, in seconds).
@Observable
@MainActor
final class SkipMarkerState {
    /// Which skippable marker kind is active. Drives the button label/icon.
    enum Kind: Equatable {
        case intro
        case credits

        /// Button label, e.g. "Skip Intro".
        var label: String {
            switch self {
            case .intro: return "Skip Intro"
            case .credits: return "Skip Credits"
            }
        }

        /// SF Symbol for the button.
        var systemImage: String {
            switch self {
            case .intro: return "forward.end.alt"
            case .credits: return "forward.frame"
            }
        }
    }

    /// The currently-active skippable marker, or `nil` when none.
    struct Active: Equatable {
        let kind: Kind
        /// Where Skip seeks the playhead to (the marker's end), in seconds.
        let seekTargetSeconds: Double
    }

    /// The active marker, if the playhead is inside an intro/credits range. `nil` otherwise.
    private(set) var active: Active?

    /// Show (or update) the Skip affordance for `kind`, seeking to `seekTargetSeconds` on tap.
    /// Idempotent: a no-op when the same active state is already set, so a 0.5s observer tick
    /// doesn't churn the observable.
    func set(kind: Kind, seekTargetSeconds: Double) {
        let next = Active(kind: kind, seekTargetSeconds: seekTargetSeconds)
        if active != next { active = next }
    }

    /// Hide the Skip affordance.
    func clear() {
        if active != nil { active = nil }
    }
}

/// Observable state for the "Up Next" card (#15). Modeled as its own object (mirroring
/// `SkipMarkerState`) so PlayerView's overlay can react to the card showing/hiding and the
/// countdown ticking without making the whole controller observable.
///
/// Lifecycle for one item: the controller resolves `nextItem` in the background; once the
/// playhead reaches the near-end window it calls `show(countdown:)`; the countdown is ticked
/// down via `setCountdown`; reaching zero (or play-to-end) advances. `cancel()` suppresses
/// the card for the rest of the current item. `isAdvancing` guards a double-advance.
@Observable
@MainActor
final class UpNextState {
    /// The resolved next item (an episode), or `nil` when none exists / not yet resolved.
    private(set) var nextItem: MediaItem?
    /// Whether the card is currently on screen.
    private(set) var isShown = false
    /// Seconds remaining before autoplay, shown on the card.
    private(set) var countdown = 0
    /// True once the user dismissed the card; suppresses autoplay for this item.
    private(set) var isCancelled = false
    /// True once an advance is in flight, so we don't fire it twice (countdown + play-to-end).
    private(set) var isAdvancing = false

    /// Record the resolved next item (called from the background resolver).
    func setNextItem(_ item: MediaItem) {
        nextItem = item
    }

    /// Show the card and start the countdown.
    func show(countdown seconds: Int) {
        guard !isShown else { return }
        isShown = true
        countdown = seconds
    }

    /// Update the live countdown value.
    func setCountdown(_ value: Int) {
        if countdown != value { countdown = value }
    }

    /// Hide the card without cancelling (e.g. the user seeked back out of the window).
    func hide() {
        if isShown { isShown = false }
    }

    /// User dismissed the card: hide it and suppress autoplay for the rest of this item.
    func cancel() {
        isShown = false
        isCancelled = true
    }

    /// Mark that an advance is underway (idempotency guard).
    func beginAdvancing() {
        isAdvancing = true
    }
}
