/// The user or controller action that intentionally replaces the current player item while
/// preserving the playhead. Keeping the reason typed prevents call sites from independently
/// assembling subtly different Boolean restart recipes.
enum PlaybackRestartIntent: CaseIterable, Sendable {
    case subtitleTrackChange
    case audioTrackChange
    case qualityChange
    case explicitRetry
    case adaptiveBitrate
    /// One-shot automatic reopen after PMS reaped an idle Plex transcode session (HTTP 404/410
    /// on segment delivery after a long pause). Bounded by `PlexSessionExpiryReopenPolicy`.
    case sessionExpiredReopen

    var isAskedByViewer: Bool {
        switch self {
        case .subtitleTrackChange, .audioTrackChange, .qualityChange, .explicitRetry: true
        case .adaptiveBitrate, .sessionExpiredReopen: false
        }
    }

    var plan: PlaybackRestartPlan {
        switch self {
        case .subtitleTrackChange, .audioTrackChange, .qualityChange, .adaptiveBitrate, .sessionExpiredReopen:
            PlaybackRestartPlan(
                preparationSteps: [
                    .resetFinalTarget,
                    .rearmStartupDeadlineRetry,
                    .removeObservers,
                ],
                plexControlClient: .preserve
            )
        case .explicitRetry:
            PlaybackRestartPlan(
                preparationSteps: [
                    .resetFinalTarget,
                    .resetAdaptiveBitrate,
                    .rearmStartupDeadlineRetry,
                    .removeObservers,
                ],
                plexControlClient: .refreshForRecovery
            )
        }
    }
}

/// An ordered, value-only recipe for one intentional in-place playback restart.
///
/// Backend replacement ordering is deliberately not represented here. `PlaybackController`
/// still owns the load-bearing fork: Plex refreshes its control client when requested and stops
/// the superseded transcode before replacement, Jellyfin detaches and reopens before deferring
/// prior-session cleanup, and Emby detaches and awaits acknowledged prior-session cleanup before
/// reopening.
struct PlaybackRestartPlan: Equatable, Sendable {
    enum PreparationStep: Equatable, Sendable {
        case resetFinalTarget
        case resetAdaptiveBitrate
        case rearmStartupDeadlineRetry
        case removeObservers
    }

    enum PlexControlClientPolicy: Equatable, Sendable {
        case preserve
        case refreshForRecovery
    }

    let preparationSteps: [PreparationStep]
    let plexControlClient: PlexControlClientPolicy
}
