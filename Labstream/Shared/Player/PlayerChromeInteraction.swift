import AVFoundation
import PMSKit
import SwiftUI
import Synchronization

/// Narrow SwiftUI observation leaf for `PlaybackScrubStore.state`.
///
/// Only this view's body reads `scrubStore.state`, so 2Hz playhead updates stay confined to the
/// visible timeline and time labels instead of re-evaluating the player root or outer chrome.
struct PlayerScrubObservedView<Content: View>: View {
    let scrubStore: PlaybackScrubStore
    @ViewBuilder let content: (PlaybackScrubState) -> Content

    var body: some View {
        content(scrubStore.state)
    }
}

/// Shared scrubber-clock tick used by both the windowed custom player and the Cinema scene.
///
/// Resolves the live duration from the player item (falling back to the catalog duration) and
/// pushes the controller's resume position into the scrub store unless the user is mid-drag.
@MainActor
func tickCustomScrubberClock(_ scrubStore: PlaybackScrubStore,
                             from controller: PlaybackController,
                             fallbackDurationMs: Int) {
    let duration = controller.player.currentItem?.duration
    let durationMs: Int
    if let duration, duration.seconds.isFinite, duration.seconds > 0 {
        durationMs = Int((duration.seconds * 1000).rounded())
    } else {
        durationMs = fallbackDurationMs
    }
    // Self-clear the seek hold once the live clock has actually landed at/after the target (the
    // per-item readyToPlay fires once and may precede that, so the 500ms tick backstops it).
    controller.releaseSeekHoldIfLanded()
    // Zombie watch: a starved rebuild can report `.playing` with a parked clock, a state no
    // KVO transition ever surfaces — this tick poll is the ONLY signal that escalates it to
    // the Reconnecting/Retry overlay and the only one that clears the overlay on recovery.
    controller.detectZombiePlaybackIfStuck()
    // While a user seek is in flight (in-buffer native seek, or an out-of-buffer
    // rebuild/reopen), pass `holdCommittedTarget: true` so the committed target stays pinned:
    // during a Jellyfin/Emby/Plex stream rebuild `currentResumeMs` can briefly alternate
    // between a near-target reading and a stale fallback, which made the time label bounce
    // (GH #110). The hold is released by the controller's seek lifecycle (seek completion /
    // post-rebuild readyToPlay / failure / stop / max-hold ceiling).
    scrubStore.syncFromClock(durationMs: durationMs,
                             livePositionMs: controller.currentResumeMs,
                             holdCommittedTarget: controller.isSeeking)
}

/// Pure geometry key for Cinema attachment placement, shared so macOS tests can verify
/// idempotent placement without importing RealityKit.
struct CinemaScreenPlacementInput: Equatable, Sendable {
    let aspectRatio: Float
    let screenWidthMeters: Float
    let screenDistanceMeters: Float
    let verticalOffsetMeters: Float
    let pitchRadians: Float
}

/// Tracks whether the Cinema screen attachment entity has already been positioned and calibrated
/// for its current `(entityID, geometry)`, eliminating redundant 2Hz RealityKit `visualBounds`
/// queries and transform writes once the attachment has laid out.
struct CinemaScreenPlacementTracker: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case noOp
        case applyPoseAndMeasure
        case measureScaleOnly
    }

    private var lastEntityID: ObjectIdentifier?
    private var lastInput: CinemaScreenPlacementInput?
    private var isScaleCalibrated = false

    mutating func nextAction(entityID: ObjectIdentifier,
                             input: CinemaScreenPlacementInput) -> Action {
        if lastEntityID == entityID, lastInput == input {
            return isScaleCalibrated ? .noOp : .measureScaleOnly
        }
        lastEntityID = entityID
        lastInput = input
        isScaleCalibrated = false
        return .applyPoseAndMeasure
    }

    mutating func recordMeasuredIntrinsicWidth(_ width: Float,
                                               screenWidthMeters: Float) -> Float? {
        guard width.isFinite, width > 0.0001 else {
            isScaleCalibrated = false
            return nil
        }
        isScaleCalibrated = true
        return screenWidthMeters / width
    }

    mutating func reset() {
        lastEntityID = nil
        lastInput = nil
        isScaleCalibrated = false
    }
}

/// Explicitly removable observer registry for session-scoped attachment state.
///
/// Unlike `withObservationTracking`, tokens registered here are removed immediately when a player
/// surface disappears or its attachment task cancels, so repeatedly opening and closing ordinary
/// playback while SharePlay is inactive accumulates zero dormant callbacks on the coordinator.
@MainActor
final class PlaybackSessionAttachmentNotifier {
    private var observers: [UUID: @MainActor () -> Void] = [:]

    var activeObserverCount: Int { observers.count }

    func addObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    func notify() {
        let snapshot = Array(observers.values)
        for handler in snapshot {
            handler()
        }
    }
}

/// Event-driven attachment maintenance loop for session-scoped AVPlayer coordination
/// (e.g. visionOS SharePlay `AVPlayerPlaybackCoordinator`).
///
/// Replaces unconditional 4Hz `@MainActor` polling with an explicitly removable coordinator
/// observer token plus KVO on `AVPlayer.currentItem`. Sleeps with zero wakeups while no session
/// is active or once the current `(sessionGeneration, itemID)` is attached, unregisters cleanly
/// on cancellation with zero dormant closures left behind, and uses only a bounded fallback retry
/// while a session is active and attachment has not yet landed.
@MainActor
enum PlaybackSessionAttachmentDriver {
    struct State: Equatable, Sendable {
        let hasActiveSession: Bool
        let sessionGeneration: UInt64
        let readinessRevision: UInt64

        init(hasActiveSession: Bool,
             sessionGeneration: UInt64,
             readinessRevision: UInt64 = 0) {
            self.hasActiveSession = hasActiveSession
            self.sessionGeneration = sessionGeneration
            self.readinessRevision = readinessRevision
        }
    }

    private struct PendingAttemptKey: Equatable {
        let state: State
        let itemID: ObjectIdentifier?
    }

    private final class SignalGate: Sendable {
        private struct Storage {
            var signaled = false
            var finished = false
            var continuation: CheckedContinuation<Bool, Never>?
        }

        private let storage = Mutex(Storage())

        func signal() {
            let toResume: CheckedContinuation<Bool, Never>? = storage.withLock { state in
                guard !state.finished else { return nil }
                if let continuation = state.continuation {
                    state.continuation = nil
                    return continuation
                }
                state.signaled = true
                return nil
            }
            toResume?.resume(returning: true)
        }

        func finish() {
            let toResume: CheckedContinuation<Bool, Never>? = storage.withLock { state in
                guard !state.finished else { return nil }
                state.finished = true
                let continuation = state.continuation
                state.continuation = nil
                return continuation
            }
            toResume?.resume(returning: false)
        }

        func waitNext() async -> Bool {
            await withCheckedContinuation { continuation in
                let immediate: Bool? = storage.withLock { state in
                    if state.finished { return false }
                    if state.signaled {
                        state.signaled = false
                        return true
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        }
    }

    static func run(
        player: AVPlayer,
        notifier: PlaybackSessionAttachmentNotifier,
        readState: @escaping @MainActor () -> State,
        attach: @escaping @MainActor (AVPlayerItem) -> Bool,
        isOwner: @escaping @MainActor () -> Bool,
        retryInterval: Duration = .milliseconds(250),
        maxBoundedRetries: Int = 20,
        onIteration: (@MainActor () -> Void)? = nil
    ) async {
        let gate = SignalGate()
        let observerToken = notifier.addObserver {
            gate.signal()
        }
        let itemObserver = player.observe(\.currentItem, options: [.new]) { _, _ in
            gate.signal()
        }
        defer {
            notifier.removeObserver(observerToken)
            itemObserver.invalidate()
            gate.finish()
        }

        var attachedRevision: SharePlayPlaybackAttachmentRevision<ObjectIdentifier>?
        var lastPendingKey: PendingAttemptKey?
        var boundedRetriesRemaining = 0

        await withTaskCancellationHandler {
            while !Task.isCancelled {
                guard isOwner() else { return }
                onIteration?()

                let state = readState()
                let currentItem = player.currentItem
                let itemID = currentItem.map(ObjectIdentifier.init)
                var needsBoundedRetry = false

                if !state.hasActiveSession {
                    attachedRevision = nil
                    lastPendingKey = nil
                    boundedRetriesRemaining = 0
                } else if let currentItem, let itemID {
                    let revision = SharePlayPlaybackAttachmentRevision(
                        sessionGeneration: state.sessionGeneration,
                        itemID: itemID
                    )
                    if revision != attachedRevision {
                        if attach(currentItem) {
                            attachedRevision = revision
                            lastPendingKey = nil
                            boundedRetriesRemaining = 0
                        } else {
                            let key = PendingAttemptKey(state: state, itemID: itemID)
                            if lastPendingKey != key {
                                lastPendingKey = key
                                boundedRetriesRemaining = maxBoundedRetries
                            }
                            if boundedRetriesRemaining > 0 {
                                boundedRetriesRemaining -= 1
                                needsBoundedRetry = true
                            }
                        }
                    } else {
                        lastPendingKey = nil
                        boundedRetriesRemaining = 0
                    }
                } else {
                    let key = PendingAttemptKey(state: state, itemID: nil)
                    if lastPendingKey != key {
                        lastPendingKey = key
                        boundedRetriesRemaining = maxBoundedRetries
                    }
                    if boundedRetriesRemaining > 0 {
                        boundedRetriesRemaining -= 1
                        needsBoundedRetry = true
                    }
                }

                guard !Task.isCancelled else { return }
                var retryTask: Task<Void, Never>?
                if needsBoundedRetry {
                    retryTask = Task {
                        try? await Task.sleep(for: retryInterval)
                        guard !Task.isCancelled else { return }
                        gate.signal()
                    }
                }
                defer { retryTask?.cancel() }
                guard await gate.waitNext() else { return }
            }
        } onCancel: {
            gate.finish()
        }
    }
}
