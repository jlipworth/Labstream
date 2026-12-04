import Foundation
import AVFoundation
import PMSKit

/// Reports playback state for one playback session: Plex `/:/timeline` heartbeats,
/// Jellyfin/Emby `Sessions/Playing*` progress, play/pause/stop transitions, and
/// the watched-state scrobble where the backend has a separate marker endpoint.
///
/// Extracted from `PlaybackController` so the reporting state machine (dedup of
/// unchanged heartbeats, the one-shot scrobble, the readiness gate) lives in one
/// place. One reporter per controller, spanning Quality reloads: `scrobbleLatch` is
/// deliberately NOT reset when the stream rebuilds, because the same content
/// shouldn't re-scrobble mid-watch.
///
/// Local-file playback constructs this with no server/progress session; every send
/// then no-ops (there is no server session to report against).
@MainActor
final class TimelineReporter {

    private let item: MediaItem
    private let server: URL?
    private let token: String?
    private let identity: ClientIdentity
    private var client: PlexClient
    private let player: AVPlayer
    private let mediaBrowserProgressSession: (@MainActor () -> MediaBrowserPlaybackProgressSession?)?
    private let mediaBrowserProgressExecutor: MediaBrowserRequestExecutor
    /// The Plex universal-transcode `session` id, sent as `X-Plex-Session-Identifier` on
    /// timelines so PMS can tie paused heartbeats to the job it must keep alive.
    private let plexSessionIdentifier: String?

    /// True once the current item has reached `.readyToPlay` with a real duration.
    /// Set by the controller's status observer; reset on each item (re)load. Gates
    /// timeline/scrobble heartbeats during readyToPlay churn (P8 #11): a
    /// `duration=0` / `time≈0` heartbeat confuses PMS Continue Watching.
    var isReadyForReporting = false

    private var lastTimelineState: TimelineRequest.State?
    private var lastReportedSecond: Int = -1
    /// Watched-marker latch: latched only once a scrobble/mark-played send SUCCEEDS; a failed
    /// send is retried once, then gives up for the session (no heartbeat-driven loops).
    private var scrobbleLatch = WatchedScrobbleLatch()
    private var isSendInFlight = false
    private var sendCoalescer = TimelineSendCoalescer<PendingSend>()
    private var mediaBrowserStartAuthority = MediaBrowserPlaybackStartAuthority()

    private struct PendingSend: Sendable {
        enum Destination: Sendable {
            case plex(PlexRequest, PlexClient)
            case mediaBrowser(URLRequest,
                              MediaBrowserRequestExecutor,
                              sessionKey: String,
                              event: MediaBrowserPlaybackProgressEvent)
            /// Jellyfin/Emby `POST /Users/{id}/PlayedItems/{itemId}`.
            case mediaBrowserMarkPlayed(URLRequest, MediaBrowserRequestExecutor)
        }

        enum Kind: Sendable {
            case timeline(state: TimelineRequest.State, positionMs: Int, durationMs: Int)
            case scrobble(trigger: ScrobbleTrigger)

            var coalescerKind: TimelineSendCoalescer<PendingSend>.Kind {
                switch self {
                case .timeline(let state, _, _): .timeline(state)
                case .scrobble: .scrobble
                }
            }

            var isScrobble: Bool {
                if case .scrobble = self { return true }
                return false
            }
        }

        let destination: Destination
        let kind: Kind
    }

    init(item: MediaItem,
         server: URL?,
         token: String?,
         identity: ClientIdentity,
         client: PlexClient,
         player: AVPlayer,
         mediaBrowserProgressSession: (@MainActor () -> MediaBrowserPlaybackProgressSession?)? = nil,
         mediaBrowserProgressExecutor: MediaBrowserRequestExecutor = MediaBrowserRequestExecutor(session: .shared),
         plexSessionIdentifier: String? = nil) {
        self.item = item
        self.server = server
        self.token = token
        self.identity = identity
        self.client = client
        self.player = player
        self.mediaBrowserProgressSession = mediaBrowserProgressSession
        self.mediaBrowserProgressExecutor = mediaBrowserProgressExecutor
        self.plexSessionIdentifier = plexSessionIdentifier
    }

    /// Swap future timeline/scrobble sends to a fresh control-plane client after player
    /// recovery (#33). Existing in-flight sends may still finish/fail on the old client, but
    /// new heartbeats won't reuse a connection pool suspected to be poisoned.
    func useClient(_ client: PlexClient) {
        self.client = client
    }

    /// Send a timeline heartbeat. Skips when nothing meaningful changed (same state
    /// within the same second bucket) unless `force` is set.
    func report(state: TimelineRequest.State,
                force: Bool,
                positionMs positionOverrideMs: Int? = nil) {
        let remoteProgressSession = mediaBrowserProgressSession?()
        // Local-file playback has no server session to report to.
        guard server != nil && token != nil || remoteProgressSession != nil else { return }

        // Don't post heartbeats until the item is genuinely ready with a real duration
        // (P8 #11). The final `.stopped` is exempt so we always flush a true offset when
        // the user leaves (even if we never reached the readiness gate).
        if !isReadyForReporting && state != .stopped { return }

        let durationMs = item.duration
            ?? Int((player.currentItem?.duration.seconds ?? 0).isFinite ? (player.currentItem?.duration.seconds ?? 0) * 1000 : 0)
        // Guard against duration=0 heartbeats slipping through (e.g. a .stopped before
        // the gate opened with no known item duration).
        guard durationMs > 0 || state == .stopped else { return }

        let currentMs = max(0, positionOverrideMs
            ?? Int(player.currentTime().seconds.isFinite ? player.currentTime().seconds * 1000 : 0))
        let currentSecond = currentMs / 1000
        let mediaBrowserSessionChanged = remoteProgressSession.map {
            !mediaBrowserStartAuthority.isCurrentSession($0.sessionKey)
        } ?? false

        if !force,
           !mediaBrowserSessionChanged,
           state == lastTimelineState,
           currentSecond == lastReportedSecond {
            return
        }
        lastTimelineState = state
        lastReportedSecond = currentSecond

        let metadataKey = item.key ?? "/library/metadata/\(item.ratingKey)"

        if let server, let token {
            let req = TimelineRequest.timeline(server: server,
                                               token: token,
                                               identity: identity,
                                               ratingKey: item.ratingKey,
                                               key: metadataKey,
                                               state: state,
                                               timeMs: currentMs,
                                               durationMs: durationMs,
                                               sessionIdentifier: plexSessionIdentifier)
            enqueue(PendingSend(destination: .plex(req, client),
                                kind: .timeline(state: state,
                                                positionMs: currentMs,
                                                durationMs: durationMs)))
        }

        if let remoteProgressSession,
           let pending = mediaBrowserProgressRequest(session: remoteProgressSession,
                                                     state: state,
                                                     positionMs: currentMs) {
            enqueue(PendingSend(destination: .mediaBrowser(pending.request,
                                                           mediaBrowserProgressExecutor,
                                                           sessionKey: remoteProgressSession.sessionKey,
                                                           event: pending.event),
                                kind: .timeline(state: state,
                                                positionMs: currentMs,
                                                durationMs: durationMs)))
        }
    }

    /// Why a watched-marker send was requested; recorded in diagnostics.
    enum ScrobbleTrigger: String, Sendable {
        case nearEnd = "near_end"
        case playedToEnd = "played_to_end"
        case advance
        case exit
    }

    /// Mark the item watched, at most once per session (`scrobbleLatch`). Plex sends
    /// `/:/scrobble`; Jellyfin/Emby send `PlayedItems` because their server-side stopped
    /// threshold does not know about credits markers. Callers that also send a final
    /// `.stopped` report send it FIRST: a Jellyfin/Emby stopped report after mark-played would
    /// overwrite the cleared resume position.
    func scrobble(trigger: ScrobbleTrigger) {
        guard scrobbleLatch.canBegin else { return }
        let destination: PendingSend.Destination
        if let server, let token {
            let req = TimelineRequest.scrobble(server: server,
                                               token: token,
                                               identity: identity,
                                               ratingKey: item.ratingKey)
            destination = .plex(req, client)
        } else if let session = mediaBrowserProgressSession?() {
            do {
                destination = .mediaBrowserMarkPlayed(try session.markPlayedRequest(),
                                                      mediaBrowserProgressExecutor)
            } catch {
                AppDiagnostics.record(.timeline, "timeline.scrobble_build_failed", fields: [
                    "backend": .label(session.backend.rawValue),
                    "trigger": .label(trigger.rawValue),
                    "error": .error(error),
                ])
                return
            }
        } else {
            return // Local-file playback: nothing to mark on a server.
        }
        guard scrobbleLatch.begin() else { return }
        AppDiagnostics.record(.timeline, "timeline.scrobble_requested", fields: [
            "trigger": .label(trigger.rawValue),
            "attempt": .int(scrobbleLatch.attempts),
        ])
        enqueue(PendingSend(destination: destination, kind: .scrobble(trigger: trigger)))
    }

    /// Fire the scrobble once the playhead crosses ~90% of the duration (P9 #11):
    /// capped-HLS viewers often stop short of EOF, so didPlayToEnd never fires and
    /// the item stays "unwatched". Plex only: Jellyfin/Emby decide on the stopped report,
    /// and the exit path (`scrobbleOnExitIfWatched`) covers credits there. didPlayToEnd
    /// remains the backstop for the final stretch.
    func scrobbleIfNearEnd() {
        guard server != nil, scrobbleLatch.canBegin, isReadyForReporting else { return }
        let durSecs = player.currentItem?.duration.seconds ?? 0
        guard durSecs.isFinite, durSecs > 0 else { return }
        let curSecs = player.currentTime().seconds
        guard curSecs.isFinite else { return }
        if WatchedThreshold.shouldMarkWatched(positionMs: Int(curSecs * 1000),
                                              durationMs: Int(durSecs * 1000),
                                              creditsStartMs: nil) {
            scrobble(trigger: .nearEnd)
        }
    }

    /// User-exit path (close/Back/Menu, item switch): mark the item watched when the final
    /// position is past 90% or inside end credits, so On Deck / Next Up advance even though
    /// playback never reached EOF or the next heartbeat. Call AFTER the final `.stopped`
    /// report. Requires that playback actually became ready, so backing out of a loading
    /// item whose saved resume point is in the credits does not mark it watched.
    func scrobbleOnExitIfWatched(positionMs: Int, creditsStartCandidatesMs: [Int]) {
        guard scrobbleLatch.canBegin, isReadyForReporting else { return }
        let durationMs = currentDurationMs()
        let creditsStartMs = WatchedThreshold.endCreditsStartMs(candidatesMs: creditsStartCandidatesMs,
                                                                durationMs: durationMs)
        guard WatchedThreshold.shouldMarkWatched(positionMs: positionMs,
                                                 durationMs: durationMs,
                                                 creditsStartMs: creditsStartMs) else { return }
        AppDiagnostics.record(.timeline, "timeline.exit_watched_threshold", fields: [
            "position": .millisecondsBucket(positionMs),
            "duration": .millisecondsBucket(durationMs),
            "credits_marker": .bool(creditsStartMs != nil),
        ])
        scrobble(trigger: .exit)
    }

    private func currentDurationMs() -> Int {
        if let duration = item.duration { return duration }
        let seconds = player.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? Int(seconds * 1000) : 0
    }

    private func enqueue(_ send: PendingSend) {
        guard sendCoalescer.enqueue(send, kind: send.kind.coalescerKind) else { return }
        if !isSendInFlight {
            sendNext()
        }
    }

    private func sendNext() {
        guard let next = sendCoalescer.popFirst() else {
            isSendInFlight = false
            return
        }
        isSendInFlight = true
        let send = next.event
        Task {
            var acceptedMediaBrowserStart: (sessionKey: String, event: MediaBrowserPlaybackProgressEvent)?
            do {
                switch send.destination {
                case .plex(let request, let client):
                    try await client.send(request)
                case .mediaBrowser(let request, let executor, let sessionKey, let event):
                    try await executor.send(request)
                    acceptedMediaBrowserStart = (sessionKey, event)
                case .mediaBrowserMarkPlayed(let request, let executor):
                    _ = try await executor.send(request)
                }
                if send.kind.isScrobble {
                    await MainActor.run { self.recordScrobbleSucceeded(send.kind) }
                }
            } catch {
                await MainActor.run {
                    self.recordSendFailure(send.kind, error: error)
                    if case .scrobble = send.kind { self.retryScrobbleIfAllowed(send) }
                }
            }
            await MainActor.run {
                if let acceptedMediaBrowserStart {
                    self.mediaBrowserStartAuthority.recordAccepted(
                        event: acceptedMediaBrowserStart.event,
                        sessionKey: acceptedMediaBrowserStart.sessionKey)
                }
                self.sendNext()
            }
        }
    }

    private func mediaBrowserProgressRequest(session: MediaBrowserPlaybackProgressSession,
                                             state: TimelineRequest.State,
                                             positionMs: Int) -> (request: URLRequest,
                                                                  event: MediaBrowserPlaybackProgressEvent)? {
        let sessionKey = session.sessionKey
        let event = mediaBrowserStartAuthority.event(for: state, sessionKey: sessionKey)
        do {
            let request = try session.request(for: event,
                                              positionMs: positionMs,
                                              isPaused: state == .paused)
            return (request, event)
        } catch {
            AppDiagnostics.record(.timeline, "mediabrowser_progress.build_failed", fields: [
                "backend": .label(session.backend.rawValue),
                "event": .label(String(describing: event)),
                "position": .millisecondsBucket(positionMs),
                "error": .error(error),
            ])
            NSLog("TimelineReporter: MediaBrowser progress request build failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
            return nil
        }
    }

    private func recordSendFailure(_ kind: PendingSend.Kind, error: Error) {
        switch kind {
        case .timeline(let state, let positionMs, let durationMs):
            AppDiagnostics.record(.timeline, "timeline.send_failed", fields: [
                "state": .label(state.rawValue),
                "position": .millisecondsBucket(positionMs),
                "duration": .millisecondsBucket(durationMs),
                "error": .error(error),
            ])
            NSLog("TimelineReporter: timeline send failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
        case .scrobble(let trigger):
            AppDiagnostics.record(.timeline, "timeline.scrobble_failed", fields: [
                "trigger": .label(trigger.rawValue),
                "attempt": .int(scrobbleLatch.attempts),
                "error": .error(error),
            ])
            NSLog("TimelineReporter: scrobble send failed (%@)",
                  DiagnosticRedactor.safeErrorSummary(error))
        }
    }

    private func recordScrobbleSucceeded(_ kind: PendingSend.Kind) {
        scrobbleLatch.succeeded()
        guard case .scrobble(let trigger) = kind else { return }
        AppDiagnostics.record(.timeline, "timeline.scrobble_succeeded", fields: [
            "trigger": .label(trigger.rawValue),
            "attempt": .int(scrobbleLatch.attempts),
        ])
    }

    /// One bounded retry of a failed watched-marker send (re-sends the same request; a
    /// second failure exhausts the latch so nothing can loop).
    private func retryScrobbleIfAllowed(_ send: PendingSend) {
        guard scrobbleLatch.failed(), scrobbleLatch.begin() else {
            if scrobbleLatch.isExhausted {
                AppDiagnostics.record(.timeline, "timeline.scrobble_gave_up", fields: [
                    "attempts": .int(scrobbleLatch.attempts),
                ])
            }
            return
        }
        enqueue(send)
    }
}
