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
/// A viewing can hold several attempts. Each ends with one final `.stopped`, and nothing more is
/// sent until a new attempt begins: a stream loaded after that stop (`beginAttempt`), or playback
/// that moves on after the end (`continueAfterEndIfPlaying`).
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
    private let watchState: WatchStateRevision

    /// True once the current item has reached `.readyToPlay` with a real duration.
    /// Set by the controller's status observer; reset on each item (re)load. Gates
    /// timeline/scrobble heartbeats during readyToPlay churn (P8 #11): a
    /// `duration=0` / `time≈0` heartbeat confuses PMS Continue Watching.
    var isReadyForReporting = false

    private var lastTimelineState: TimelineRequest.State?
    private var lastReportedSessionKey: String?
    private var lastReportedSecond: Int = -1
    /// Watched-marker latch: latched only once a scrobble/mark-played send SUCCEEDS; a failed
    /// send is retried once, then gives up for the session (no heartbeat-driven loops).
    private var scrobbleLatch: WatchedScrobbleLatch {
        get { listen.latch }
        set { listen.latch = newValue }
    }
    /// Shared by the reporters of one listen, so a mark still being sent counts for both.
    private final class Listen { var latch = WatchedScrobbleLatch() }
    private var listen = Listen()
    private var isSendInFlight = false
    private var sendCoalescer = TimelineSendCoalescer<PendingSend>()
    /// Lives as long as the reporter, so a reopened stream does not count as another play.
    private var mediaBrowserStartAuthority = MediaBrowserPlaybackStartAuthority()
    /// Emby sessions a reopened stream left behind, stopped before the new session reports (#810).
    private var replacedSessions = MediaBrowserReplacedSessions<MediaBrowserPlaybackProgressSession>()
    /// How long a report waits for those stops. It then goes out anyway, and the stop is tried again
    /// before the next report. The stream itself never waits. Internal so tests can shorten it.
    var replacedSessionStopLimit: TimeInterval = 3
    /// Where the attempt played to its end; nil unless that end was its final stop.
    private var endedAtMs: Int?
    /// Playback this close to the end is still the end, not a viewer who scrubbed back.
    private static let endToleranceMs = 1_000

    private struct PendingSend: Sendable {
        enum Destination: Sendable {
            case plex(PlexRequest, PlexClient)
            case mediaBrowser(MediaBrowserPlaybackProgressSession)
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
         mediaBrowserProgressExecutor: MediaBrowserRequestExecutor = MediaBrowserRequestExecutor(session: ServerSession.shared),
         plexSessionIdentifier: String? = nil,
         watchState: WatchStateRevision = .shared) {
        self.watchState = watchState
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

    /// A stream is being loaded. After a final stop this is a new attempt (Retry, or a seek or
    /// quality change after the end); a reload in mid-attempt changes nothing.
    func beginAttempt() {
        resumeReporting()
    }

    /// The item played to its end: send this attempt's final stop.
    func reportEnd(positionMs: Int? = nil) {
        report(state: .stopped, force: true, positionMs: positionMs)
        endedAtMs = positionMs ?? currentPositionMs
    }

    /// The viewer scrubbed back after the end and is playing on, which is a new attempt. Late
    /// callbacks from the end itself are ignored, because the player is paused or still there.
    func continueAfterEndIfPlaying(status: AVPlayer.TimeControlStatus, positionMs: Int) {
        guard let endedAtMs, status == .playing,
              positionMs < endedAtMs - Self.endToleranceMs else { return }
        resumeReporting()
        report(state: .playing, force: true, positionMs: positionMs)
    }

    private func resumeReporting() {
        endedAtMs = nil
        guard sendCoalescer.beginAttempt() else { return }
        lastTimelineState = nil
        lastReportedSessionKey = nil
        lastReportedSecond = -1
    }

    private var currentPositionMs: Int {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, Int(seconds * 1000)) : 0
    }

    /// Send a timeline heartbeat. Skips when nothing meaningful changed (same state
    /// within the same second bucket) unless `force` is set. Pass the position and duration
    /// when the player has already moved on to another item.
    func report(state: TimelineRequest.State,
                force: Bool,
                positionMs positionOverrideMs: Int? = nil,
                durationMs durationOverrideMs: Int? = nil) {
        let remoteProgressSession = mediaBrowserProgressSession?()
        // Local-file playback has no server session to report to.
        guard server != nil && token != nil || remoteProgressSession != nil else { return }

        // Don't post heartbeats until the item is genuinely ready with a real duration
        // (P8 #11). The final `.stopped` is exempt so we always flush a true offset when
        // the user leaves (even if we never reached the readiness gate).
        if !isReadyForReporting && state != .stopped { return }

        let durationMs = item.duration ?? durationOverrideMs
            ?? Int((player.currentItem?.duration.seconds ?? 0).isFinite ? (player.currentItem?.duration.seconds ?? 0) * 1000 : 0)
        // Guard against duration=0 heartbeats slipping through (e.g. a .stopped before
        // the gate opened with no known item duration).
        guard durationMs > 0 || state == .stopped else { return }

        let currentMs = max(0, positionOverrideMs ?? currentPositionMs)
        let currentSecond = currentMs / 1000
        let mediaBrowserSessionChanged = remoteProgressSession.map {
            $0.sessionKey != lastReportedSessionKey
        } ?? false

        if !force,
           !mediaBrowserSessionChanged,
           state == lastTimelineState,
           currentSecond == lastReportedSecond {
            return
        }
        lastReportedSessionKey = remoteProgressSession?.sessionKey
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

        if let remoteProgressSession {
            // Snapshot the stream now, but wait for the previous response before
            // deciding whether this heartbeat needs to start the session.
            enqueue(PendingSend(destination: .mediaBrowser(remoteProgressSession),
                                kind: .timeline(state: state,
                                                positionMs: currentMs,
                                                durationMs: durationMs)))
        }
    }

    /// Take over from the reporter of the same item after it was loaded again. What that one marked or
    /// is still marking is not repeated. If it gave up, this one tries again at its own address.
    func continueListen(from previous: TimelineReporter) {
        guard previous.item.ratingKey == item.ratingKey else { return }
        guard !previous.scrobbleLatch.isExhausted else { return }
        listen = previous.listen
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
            if movesWatchState { watchState.beginChange() }
            sendNext()
        }
    }

    /// Every report moves the resume point or the watched mark. Music has neither on a show page.
    private var movesWatchState: Bool { !item.isMusic }

    private func sendNext() {
        guard let next = sendCoalescer.popFirst() else {
            isSendInFlight = false
            if movesWatchState { watchState.endChange() }
            return
        }
        isSendInFlight = true
        let send = next.event
        Task {
            defer { sendNext() }
            do {
                switch send.destination {
                case .plex(let request, let client):
                    try await client.send(request)
                case .mediaBrowser(let session):
                    guard case .timeline(let state, let positionMs, _) = send.kind else { return }
                    if session.backend == .emby {
                        await stopReplacedSessions(before: session, isFinalStop: state == .stopped)
                        replacedSessions.recordReport(session, playSessionID: session.playSessionID,
                                                      positionMs: positionMs)
                    }
                    guard let pending = mediaBrowserProgressRequest(session: session,
                                                                    state: state,
                                                                    positionMs: positionMs) else { return }
                    try await mediaBrowserProgressExecutor.send(pending.request)
                    mediaBrowserStartAuthority.recordAccepted(event: pending.event)
                    if pending.event == .stopped {
                        replacedSessions.recordStopped(playSessionID: session.playSessionID)
                    }
                case .mediaBrowserMarkPlayed(let request, let executor):
                    _ = try await executor.send(request)
                }
                if send.kind.isScrobble {
                    recordScrobbleSucceeded(send.kind)
                }
            } catch {
                recordSendFailure(send.kind, error: error)
                if case .scrobble = send.kind { retryScrobbleIfAllowed(send) }
            }
        }
    }

    /// Emby saves a session's last position when it times out, so end the ones this stream replaced.
    private func stopReplacedSessions(before session: MediaBrowserPlaybackProgressSession,
                                      isFinalStop: Bool) async {
        let due = replacedSessions.takeDue(before: session.playSessionID, isFinalStop: isFinalStop)
        guard !due.isEmpty else { return }
        let confirmed = await PlaybackController.firstResult(within: replacedSessionStopLimit) {
            // Together, so one that gets no answer can't keep the others from being sent.
            await withTaskGroup(of: Bool.self) { group in
                for entry in due {
                    group.addTask { await self.stopReplacedSession(entry) }
                }
                var allConfirmed = true
                for await confirmed in group where !confirmed { allConfirmed = false }
                return allConfirmed
            }
        }
        AppDiagnostics.record(.timeline, "mediabrowser_progress.replaced_session_stop", fields: [
            "sessions": .int(due.count),
            "confirmed": .bool(confirmed),
        ])
    }

    private func stopReplacedSession(
        _ entry: MediaBrowserReplacedSessions<MediaBrowserPlaybackProgressSession>.Entry
    ) async -> Bool {
        do {
            try await mediaBrowserProgressExecutor.send(
                entry.session.request(for: .stopped, positionMs: entry.positionMs, isPaused: false))
            replacedSessions.recordStopped(playSessionID: entry.playSessionID)
            return true
        } catch {
            return false
        }
    }

    private func mediaBrowserProgressRequest(session: MediaBrowserPlaybackProgressSession,
                                             state: TimelineRequest.State,
                                             positionMs: Int) -> (request: URLRequest,
                                                                  event: MediaBrowserPlaybackProgressEvent)? {
        let event = mediaBrowserStartAuthority.event(for: state)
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
        // The failed send is still in flight here; its completion sends this next.
        sendCoalescer.retryScrobbleFirst(send)
    }
}
