import AVFoundation
import Foundation
import PMSKit

extension PlaybackController {
    // MARK: - Failure / retry

    /// User-initiated retry after a surfaced playback failure (P3 #8). Re-runs the
    /// streaming start path from the last known playhead so a transient bad start.m3u8
    /// (or a recovered network blip) gets one fresh, user-requested session rather than a
    /// permanent black screen or hidden restart loop. Remote backend sessions use their re-open
    /// hook so Jellyfin gets the same visible Retry affordance as Plex. No-op for local-file
    /// sessions/static remote streams (nothing to re-fetch).
    func retry() {
        guard supportsQualityReload, playbackError.isFailed, failureRetryTask == nil else { return }
        let snapshot = playheadSnapshotForRestart(cause: .retry)
        let resumeMs = snapshot.positionMs
        if AppDiagnostics.isEnabled {
            var fields = positionSnapshotDiagnosticFields(snapshot)
            fields["resume"] = .millisecondsBucket(resumeMs)
            fields["uses_remote_reopener"] = .bool(sessionSource.kind == .mediaBrowser)
            recordPlaybackDiagnostic("playback.retry", fields: fields)
        }
        let generation = playbackGeneration
        failureRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Do not mint a replacement while the failed attempt's exact-session stop
            // is still in flight (particularly when the backend reuses its session ID).
            // A stop that timed out or never connected is not joined (#539): this tap
            // re-sends it once and proceeds only on confirmation.
            let join = await self.joinFailedAttemptStop(generation: generation)
            // Identity guard: `stop()` and `restartAtCurrentPosition` cancel this task before
            // they release the slot, so a cancelled task no longer owns it (a newer retry may).
            guard !Task.isCancelled else { return }
            // An uncancelled task still owns the slot. Release it on every exit, including a
            // restart that superseded the captured generation while the join ran (#526);
            // otherwise `retry()`'s `failureRetryTask == nil` guard refuses every later tap.
            self.failureRetryTask = nil
            guard join != .superseded else { return }
            guard join == .confirmed else {
                self.surfaceUnconfirmedFailedAttemptStop(restartInFlight: join == .restartInFlight)
                return
            }
            self.restartAtCurrentPosition(offsetMs: resumeMs,
                                          bitrateKbps: self.maxVideoBitrateKbps,
                                          intent: .explicitRetry)
        }
    }

    /// App-owned scrubber commit hook for the experimental custom player path (#38).
    ///
    /// Native AVKit scrubber callbacks are unavailable on visionOS, so `PlayerView` has to infer
    /// user intent from `AVPlayerItem.timeJumpedNotification`. The fallback player owns the
    /// scrubber directly and can pass the user's intended target here. A pure seek policy chooses
    /// native `AVPlayer.seek` for buffered/local/static-range targets and reserves server reopen for
    /// out-of-buffer HLS streams whose segment window cannot satisfy a deep target.
    ///
    /// `mayRepeat` is for controls people press several times in a row. Those wait for the last
    /// press before the server restarts. A chapter, a skip marker or a released scrubber is final.
    /// `askedByViewer` is false when the app skips an intro by itself.
    func performUserSeek(toMs targetMs: Int, mayRepeat: Bool = false, askedByViewer: Bool = true) {
        // A newer user seek wins over captured initial resume while ready-to-play
        // track preparation is suspended. Do not seek back when those awaits finish.
        if usesEmbyNativeHLSTimeline { didSeek = true }
        // Fresh user intent re-arms the GH #196 one-shot startup-deadline retry. It must
        // NOT re-arm on transient `.playing` (a retried item plays briefly at 0 before its
        // resume seek, which turned the one-shot into a hidden retry loop live: three
        // silent rebuilds off a single seek on a contended server before the probe gave up).
        startupDeadlineRetryAttempted = false
        let clamped = max(0, targetMs)
        timeUserSeek(toMs: clamped)
        stampPlaybackTarget(clamped, cause: .userSeekTarget)
        let target = CMTime(value: CMTimeValue(clamped), timescale: 1000)
        let seconds = Double(clamped) / 1000
        let targetIsWithinLoadedRange = isWithinLoadedRanges(seconds: seconds)
        let streamKind = seekStreamKind
        let seekMode = RemoteSeekModePolicy.seekMode(streamKind: streamKind,
                                                     targetIsWithinLoadedRange: targetIsWithinLoadedRange)

        guard seekMode == .reopenStreamAtTarget, !playbackError.isFailed else {
            cancelPendingFinalTargetRebuild()
            recordPlaybackDiagnostic("playback.user_seek", fields: [
                "seek_mode": .label(targetIsWithinLoadedRange ? "native_buffered" : "native_direct"),
                "seek_stream_kind": .label(String(describing: streamKind)),
                "target": .millisecondsBucket(clamped),
            ])
            // Native seek (no reprime support, or already failed). Hold the scrubber on the target
            // until AVPlayer reports completion (GH #110).
            setSeeking(true, targetMs: clamped)
            refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: clamped)
            let gen = seekGeneration
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero,
                        completionHandler: { [weak self] _ in
                            Task { @MainActor [weak self] in self?.clearSeekHold(ifGeneration: gen) }
                        })
            return
        }

        recordPlaybackDiagnostic("playback.user_seek", fields: [
            "seek_mode": .label("server_rebuild"),
            "seek_stream_kind": .label(String(describing: streamKind)),
            "target": .millisecondsBucket(clamped),
        ])
        // Out-of-buffer: hold the scrubber across the debounced rebuild/reopen. The hold is
        // released by the post-rebuild `.readyToPlay` (clearSeekHoldIfLanded) or any failure.
        setSeeking(true, targetMs: clamped)
        refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: clamped)
        scheduleFinalTargetRebuild(.init(offsetMs: clamped, askedByViewer: askedByViewer),
                                   settles: mayRepeat || !canRestartWithoutSettling)
    }

    /// App-owned relative seek hook for fixed transport jumps (±10/±30). It deliberately
    /// funnels into `performUserSeek(toMs:)` so button jumps get the same in-buffer native seek
    /// vs. out-of-buffer final-target rebuild behavior as the custom scrubber.
    @discardableResult
    func performRelativeUserSeek(bySeconds deltaSeconds: Int,
                                 from baseMs: Int? = nil,
                                 durationMs: Int? = nil) -> Int {
        let live = livePlaybackClockMs.flatMap { shouldUseLivePlayheadForRestart($0) ? $0 : nil }
        if let live {
            noteResumeClockDesyncIfNeeded(liveMs: live)
        }
        let target = PlaybackRelativeSeekPolicy.target(
            heldMs: seekHold.target?.positionMs,
            liveMs: live,
            explicitBaseMs: baseMs,
            fallbackMs: playheadSnapshotForRestart(cause: .relativeSeek).positionMs,
            deltaSeconds: deltaSeconds,
            durationMs: durationMs.flatMap { $0 > 0 ? $0 : nil } ?? knownDurationMs)
        performUserSeek(toMs: target, mayRepeat: true)
        return target
    }

    var knownDurationMs: Int? {
        let seconds = player.currentItem?.duration.seconds
        if let seconds, seconds.isFinite, seconds > 0 {
            return Int((seconds * 1000).rounded())
        }
        if let duration = item.duration, duration > 0 {
            return duration
        }
        return nil
    }


    func switchToRecoveryControlClient() {
        let freshClient = makeRecoveryClient(identity)
        client = freshClient
        timeline.useClient(freshClient)
        recordPlaybackDiagnostic("playback.recovery_client_swapped")
        NSLog("PlaybackController: switched Retry control-plane requests to a fresh recovery URLSession")
    }


    // MARK: - Paused session keepalive

    /// True while the current server-backed item is paused (by the user or by the system) and
    /// still owns a live session worth keeping.
    var shouldRunPausedKeepalive: Bool {
        sessionSource.kind != .offline
            && !offlinePlaybackClosed
            && !playbackError.isFailed
            && player.currentItem != nil
            && (userWantsPaused || player.timeControlStatus == .paused)
    }

    func updatePausedKeepalive() {
        guard shouldRunPausedKeepalive else {
            cancelPausedKeepalive(reason: "resumed")
            return
        }
        guard pausedKeepaliveTask == nil else { return }
        pausedKeepaliveTicks = 0
        pausedKeepalivePingFailures = 0
        recordPlaybackDiagnostic("playback.paused_keepalive_started", fields: [
            "interval_seconds": .int(Int(pausedKeepaliveIntervalSeconds)),
            "plex_ping": .bool(isStreaming),
        ])
        let interval = pausedKeepaliveIntervalSeconds
        pausedKeepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                guard self.shouldRunPausedKeepalive else {
                    self.cancelPausedKeepalive(reason: "condition_cleared")
                    return
                }
                await self.sendPausedKeepaliveTick()
            }
        }
    }

    func cancelPausedKeepalive(reason: String) {
        guard let task = pausedKeepaliveTask else { return }
        task.cancel()
        pausedKeepaliveTask = nil
        recordPlaybackDiagnostic("playback.paused_keepalive_stopped", fields: [
            "reason": .label(reason),
            "ticks": .int(pausedKeepaliveTicks),
            "ping_failures": .int(pausedKeepalivePingFailures),
        ])
    }

    func sendPausedKeepaliveTick() async {
        pausedKeepaliveTicks += 1
        // Forced so the reporter's same-state/same-second dedup cannot swallow it. For
        // Jellyfin/Emby the same call sends their existing paused progress report.
        timeline.report(state: .paused, force: true)
        guard isStreaming, let server, let token else { return }
        let req = TranscodeRequest.ping(server: server, token: token,
                                        identity: identity, sessionID: sessionID)
        let client = self.client
        do {
            try await client.send(req)
        } catch {
            pausedKeepalivePingFailures += 1
            recordPlaybackDiagnostic("playback.paused_keepalive_ping_failed", fields: [
                "tick": .int(pausedKeepaliveTicks),
                "error": .error(error),
            ])
            NSLog("PlaybackController: paused transcode ping failed (%@)",
                  Self.safeErrorSummary(error))
        }
    }

    // MARK: - Plex session-expiry one-shot reopen

    /// PMS reaped this playback's universal-transcode job (typically after a long pause the
    /// keepalive could not cover) and segment delivery now returns 404/410. Reopen once in
    /// place at the current playhead through the same restart path a quality change uses (the
    /// dead job is stopped before the replacement starts under a new session id), keeping
    /// pause intent. Returns true when the reopen was launched; otherwise the caller surfaces.
    func attemptSessionExpiredReopen(_ failure: PlaybackFailure, trigger: String) -> Bool {
        guard failure.code == .serverHTTP,
              !playbackError.isFailed,
              !videoTranscodeConsent.isPending else { return false }
        let decision = sessionExpiryReopenPolicy.evaluate(isPlexStreaming: isStreaming,
                                                          httpStatus: failure.httpStatus,
                                                          hasObservedPlayback: hasObservedPlayback)
        guard decision == .reopen else {
            if isStreaming,
               PlexSessionExpiryReopenPolicy.isSessionGoneStatus(failure.httpStatus),
               case .surface(let reason) = decision {
                recordPlaybackDiagnostic("playback.session_expired_reopen_skipped", fields: [
                    "trigger": .label(trigger),
                    "reason": .label(reason.rawValue),
                    "http_status": .int(failure.httpStatus ?? 0),
                ])
            }
            return false
        }
        let snapshot = playheadSnapshotForRestart(cause: .retry)
        if AppDiagnostics.isEnabled {
            var fields = positionSnapshotDiagnosticFields(snapshot)
            fields["trigger"] = .label(trigger)
            fields["http_status"] = .int(failure.httpStatus ?? 0)
            fields["resume"] = .millisecondsBucket(snapshot.positionMs)
            fields["user_wants_paused"] = .bool(userWantsPaused)
            recordPlaybackDiagnostic("playback.session_expired_reopen", fields: fields)
        }
        NSLog("PlaybackController: transcode session gone (HTTP %d via %@); reopening once in place",
              failure.httpStatus ?? 0, trigger)
        restartAtCurrentPosition(offsetMs: snapshot.positionMs,
                                 bitrateKbps: maxVideoBitrateKbps,
                                 intent: .sessionExpiredReopen)
        return true
    }

    /// Rebuffer/stall-spinner half (#21) of the merged `\.timeControlStatus` observation.
    /// `timeControlStatus` is the precise signal: the player is `.waitingToPlayAtSpecifiedRate`
    /// exactly while it's stalled waiting on data (or the initial prime), `.playing` once it has
    /// enough, and `.paused` when the USER pauses — so reading this status alone correctly avoids
    /// showing the spinner on a manual pause. Runs AFTER `handleTimeControlTransport`.
    @MainActor
    func handleTimeControlBuffering(status: AVPlayer.TimeControlStatus) {
        let isStalled = (status == .waitingToPlayAtSpecifiedRate && !self.userWantsPaused)
        updateTransportStatus()
        // Stall watchdog (#8 hardening): a network-loss stall often never flips
        // item.status to .failed, so arm a timeout while the player is starved and
        // cancel it the instant playback genuinely resumes. We deliberately do NOT
        // cancel on a transient framework `.paused` without user intent. An explicit
        // user pause does reset the starvation window.
        if isStalled {
            self.armStallWatchdog()
        } else if status == .playing {
            if player.timeControlStatus == .playing { self.systemPaused = false }
            self.hasObservedPlayback = true
            if let liveMs = self.rawPlayerClockMs {
                self.rememberTrustworthyPlaybackPosition(liveMs,
                                                         cause: .timeControlPlaying,
                                                         allowsNearZero: false)
            }
            self.playbackStartupSpan?.end(fields: ["path_mode": self.performancePathMode])
            self.playbackStartupSpan = nil
            self.cancelStallWatchdog()
            self.cancelDVGuardWatchdog()
            // Real playback = the failure is over. Clear any surfaced error so its
            // Retry/Close affordance can't linger over playing video: a stall we
            // surfaced (handleStallTimeout pauses + sets the error) sometimes recovers
            // and resumes anyway — in the expanded cinema scene the pause doesn't always
            // hold — and without this the AVKit Retry/Close pills stay stuck on screen,
            // reading as dead because the state behind them no longer matches (seen live).
            self.playbackError.clear()
            self.finishReconnectStatus()
            self.updateTransportStatus()
            self.onPlaybackActive?()
        } else if self.userWantsPaused {
            // User pause is not elapsed starvation time for the bounded deferral window.
            self.cancelStallWatchdog()
        }
    }

    func removeObservers() {
        // Cancel the stall watchdog so a stale timer can't fire across a reload / Retry /
        // teardown and surface an error against a freshly-loaded item.
        cancelStallWatchdog()
        cancelDVGuardWatchdog()
        // Drop any armed final-target rebuild so a debounced timer can't fire against a freshly-loaded item.
        cancelPendingFinalTargetRebuild()
        // Clear any lingering spinner state across a reload/teardown so it can't get stuck on.
        updateTransportStatus()
        diagnosticsObservers.reset()
        observers.reset()
    }


    // MARK: - Transport status overlay

    /// `afterPlexSeek`: the film reconnects because a Plex seek restarted the stream.
    func beginReconnectStatus(afterPlexSeek: Bool = false) {
        reconnectInProgress = true
        reconnectFollowsPlexSeek = afterPlexSeek
        reconnectStartedAt = ProcessInfo.processInfo.systemUptime
        updateTransportStatus()
        armReconnectWatchdog()
    }

    func finishReconnectStatus() {
        guard reconnectInProgress || reconnectWatchdogTask != nil else { return }
        endReconnectStatus()
    }

    func endReconnectStatus() {
        reconnectInProgress = false
        reconnectFollowsPlexSeek = false
        suspendReconnectTimer()
        updateTransportStatus()
    }

    /// Paused time is not waiting time. A paused film stops loading once its buffer is full, which
    /// looks like a dead stream. Called for every pause, also by headphones, a call or the system.
    func suspendReconnectTimer() {
        reconnectWatchdogAuthority.end()
        reconnectWatchdogTask?.cancel()
        reconnectWatchdogTask = nil
        reconnectBaseline = nil
    }

    /// Play gives a film that still isn't back the full time again.
    func resumeReconnectTimer() {
        guard reconnectInProgress, reconnectWatchdogTask == nil, !playbackError.isFailed else { return }
        beginReconnectStatus(afterPlexSeek: reconnectFollowsPlexSeek)
    }

    func armReconnectWatchdog() {
        guard !isPausedOnPurpose else {
            suspendReconnectTimer()
            return
        }
        reconnectWatchdogTask?.cancel()
        // Recovery deliberately replaces the player item after this deadline is armed,
        // so its authority must span playbackGeneration changes.
        let token = reconnectWatchdogAuthority.arm()
        reconnectBaseline = .init(item: player.currentItem, received: currentStallProgressSignature())
        let seconds = reconnectWatchdogSeconds
        reconnectWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self,
                  self.reconnectWatchdogAuthority.accepts(token),
                  self.reconnectInProgress else { return }
            self.handleReconnectTimeout()
        }
    }

    /// A stream on a slow connection can need longer than one period to start, so it gets another one
    /// while data arrives: every reopen on Jellyfin and Emby (#863), and a seek on Plex. The limit is the stall timer's, counted from the
    /// start of the reconnect. The stall timer normally acts first and can lower the quality.
    /// A failed step up doesn't wait: the lower quality worked. Other Plex reconnects keep their single
    /// period, and so does a frozen picture while the player says it is playing, which isn't a slow start.
    func handleReconnectTimeout() {
        guard !isJumpWaiting else { // The jump replaces this stream, and that starts the timer afresh.
            armReconnectWatchdog()
            return
        }
        if undoFailedUpshift() {
            recordPlaybackDiagnostic("playback.reconnect_watchdog_fired", fields: reconnectDataFields())
            return
        }
        // The item can be replaced while the timer runs, and a new one counts its data from zero.
        let sameItem = reconnectBaseline?.item === player.currentItem
        let baseline = sameItem ? reconnectBaseline?.received : .init(transferredBytes: 0, loadedEndMs: 0)
        guard sessionSource.kind == .mediaBrowser || reconnectFollowsPlexSeek, player.currentItem != nil,
              player.timeControlStatus != .playing, let startedAt = reconnectStartedAt,
              PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: startedAt,
                                                         now: ProcessInfo.processInfo.systemUptime,
                                                         interval: activeStallTimeoutSeconds),
              stallMadeTransportProgress(since: baseline) else {
            surfaceReconnectTimeout()
            return
        }
        recordPlaybackDiagnostic("playback.reconnect_watchdog_deferred", fields: reconnectDataFields())
        armReconnectWatchdog()
    }

    /// What had arrived when the timer was set, and what has arrived now.
    private func reconnectDataFields() -> [String: DiagnosticFieldValue] {
        let before = reconnectBaseline?.received, now = currentStallProgressSignature()
        return [
            "baseline_bytes": .int(Int(clamping: before?.transferredBytes ?? 0)),
            "baseline_loaded_end_ms": .int(before?.loadedEndMs ?? 0),
            "current_bytes": .int(Int(clamping: now.transferredBytes)),
            "current_loaded_end_ms": .int(now.loadedEndMs),
        ]
    }

    // MARK: - Item preparation window (black-screen indicator coverage)

    /// Enter the preparation window: called at the top of every begin/reopen lane so the
    /// buffering overlay covers detach → negotiate → prewarm → proxy standup → load instead
    /// of the stale-KVO `.none` fallthrough. Local-file loads skip this (synchronous attach).
    func beginItemPreparation() {
        itemPreparationInProgress = true
        updateTransportStatus()
    }

    /// Leave the preparation window. Safe to call repeatedly; cheap no-op when not preparing.
    /// Called on the fresh item's first `timeControlStatus` KVO, on `.readyToPlay` (a
    /// user-paused load never produces a KVO transition), on `surfaceFailure`, and on `stop()`.
    func endItemPreparation() {
        guard itemPreparationInProgress || itemPreparationWatchdogTask != nil else { return }
        itemPreparationInProgress = false
        itemPreparationWatchdogTask?.cancel()
        itemPreparationWatchdogTask = nil
        itemPreparationProgressBaseline = nil
        updateTransportStatus()
    }

    /// GH #33 first-start coverage: a poisoned cold `start.m3u8` can hang after attach with no
    /// AVPlayer error and no `timeControlStatus` transition, so neither the stall watchdog nor
    /// `handlePlaybackFailure` ever fires. The recovery paths (retry, seek-hold ceiling, zombie
    /// escalation) are protected by the 20s reconnect watchdog; this is the same net for the
    /// preparation window, armed in `load()` once the item is attached. Progress-deferred like
    /// the stall watchdog so a slow-but-working prime is never false-failed.
    func armItemPreparationWatchdog() {
        itemPreparationWatchdogTask?.cancel()
        itemPreparationProgressBaseline = currentStallProgressSignature()
        let observedPlaybackGeneration = playbackGeneration
        itemPreparationWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
            self.handleItemPreparationTimeout()
        }
    }

    func handleItemPreparationTimeout() {
        let baseline = itemPreparationProgressBaseline
        itemPreparationWatchdogTask = nil
        itemPreparationProgressBaseline = nil
        guard itemPreparationInProgress, !playbackError.isFailed else { return }
        // A user pause during preparation legitimately never transitions the status; hold the
        // net open rather than failing a session the user asked to wait.
        if userWantsPaused || stallMadeTransportProgress(since: baseline) {
            recordPlaybackDiagnostic("playback.item_preparation_watchdog_deferred", fields: [
                "user_wants_paused": .bool(userWantsPaused),
            ])
            armItemPreparationWatchdog()
            return
        }
        recordPlaybackDiagnostic("playback.item_preparation_watchdog_fired", fields: [
            "resume": .millisecondsBucket(currentResumeMs),
        ])
        if undoFailedUpshift() { return }
        NSLog("PlaybackController: item preparation watchdog timed out, surfacing failure (#33 first start)")
        surfaceFailure(ReconnectTimeoutError())
    }

    func updateTransportStatus() {
        let nextStatus = resolvedTransportStatus()
        transportStatus.set(nextStatus, hasObservedPlayback: hasObservedPlayback)
        guard nextStatus != lastLoggedTransportStatus else { return }
        lastLoggedTransportStatus = nextStatus
        recordPlaybackDiagnostic("playback.transport_status", fields: [
            "status": .label(nextStatus.diagnosticLabel),
            "time_control_status": .label(Self.timeControlStatusLabel(currentTimeControlStatus)),
            "has_observed_time_control_status": .bool(hasObservedTimeControlStatus),
            "user_wants_paused": .bool(userWantsPaused),
            "has_observed_playback": .bool(hasObservedPlayback),
            "reconnecting": .bool(reconnectInProgress),
            "item_preparing": .bool(itemPreparationInProgress),
            "failed": .bool(playbackError.isFailed),
        ])
    }

    func resolvedTransportStatus() -> PlaybackTransportStatus {
        let isPaused = userWantsPaused || transport.pauseRequested || transport.isPaused
        // Preparation window: a begin/reopen lane is producing a fresh item, so the cached
        // KVO fields below hold the PREVIOUS item's last value (usually `.playing`) until
        // `load()` resets them — both the waiting-status guard and the isSeeking branch are
        // defeated by that staleness, and the viewer would get dead chrome over a black,
        // detached surface for the whole negotiate/prewarm/proxy window. A rebuild-backed user
        // seek has the same gap after replacing its item and before the first KVO callback.
        let isAwaitingFreshItemObservation = isSeeking && !hasObservedTimeControlStatus
        let isWaitingForMedia = itemPreparationInProgress
            || (hasObservedTimeControlStatus
                && currentTimeControlStatus == .waitingToPlayAtSpecifiedRate)
            || isAwaitingFreshItemObservation
            || isJumpWaiting

        return PlaybackTransportPresentationPolicy.status(.init(
            source: sessionSource.kind == .offline ? .localFile : .remote,
            isFailed: playbackError.isFailed,
            failureMessage: playbackError.message,
            // The card for a reconnect offers only Close, and a paused film needs its Play button.
            isReconnecting: reconnectInProgress && !isPausedOnPurpose,
            isWaitingForMedia: isWaitingForMedia,
            isPaused: isPaused,
            hasObservedPlayback: hasObservedPlayback
        ))
    }


    // MARK: - Failure handling

    func isCurrentObservedItem(_ observedItem: AVPlayerItem,
                                       itemGeneration: Int,
                                       observedPlaybackGeneration: Int) -> Bool {
        player.currentItem === observedItem &&
            currentPlayerItemGeneration == itemGeneration &&
            isCurrentPlaybackLifecycle(observedPlaybackGeneration)
    }

    func isCurrentPlaybackLifecycle(_ observedPlaybackGeneration: Int) -> Bool {
        VideoPlaybackLifecyclePolicy.accepts(
            capturedGeneration: observedPlaybackGeneration,
            currentGeneration: playbackGeneration,
            isCancelled: Task.isCancelled)
    }

    func recordIgnoredPlayerItemEvent(_ event: String,
                                              playerItem: AVPlayerItem,
                                              itemGeneration: Int,
                                              observedPlaybackGeneration: Int) {
        recordPlaybackDiagnostic("playback.item_event_ignored", fields: [
            "event": .label(event),
            "reason": .label("stale_item"),
            "current_item": .bool(player.currentItem === playerItem),
            "item_generation": .int(itemGeneration),
            "current_item_generation": .int(currentPlayerItemGeneration),
            "observed_playback_generation": .int(observedPlaybackGeneration),
            "playback_generation": .int(playbackGeneration),
        ])
    }

    func handleFailedToPlayToEnd(_ error: Error?,
                                         playerItem: AVPlayerItem,
                                         itemGeneration: Int,
                                         observedPlaybackGeneration: Int) {
        let snapshot = playbackFailureSnapshot(source: .failedToPlayToEnd,
                                               playerItem: playerItem,
                                               error: error)
        var fields: [String: DiagnosticFieldValue] = [:]
        if AppDiagnostics.isEnabled {
            fields = playbackFailureDiagnosticFields(snapshot: snapshot,
                                                     playerItem: playerItem,
                                                     error: error)
            fields["item_generation"] = .int(itemGeneration)
            fields["observed_playback_generation"] = .int(observedPlaybackGeneration)
        }
        guard isCurrentObservedItem(playerItem,
                                    itemGeneration: itemGeneration,
                                    observedPlaybackGeneration: observedPlaybackGeneration) else {
            if AppDiagnostics.isEnabled {
                fields["policy_action"] = .label(PlaybackFailureAction.ignoreStaleItem.rawValue)
                fields["reason"] = .label("stale_item")
                recordPlaybackDiagnostic("playback.failed_to_end", fields: fields)
                recordPlaybackDiagnostic("playback.failed_to_end_ignored", fields: fields)
            }
            return
        }
        let action = PlaybackFailurePolicy.action(for: snapshot)
        if AppDiagnostics.isEnabled {
            fields["policy_action"] = .label(action.rawValue)
            recordPlaybackDiagnostic("playback.failed_to_end", fields: fields)
        }

        switch action {
        case .ignoreStaleItem:
            if AppDiagnostics.isEnabled {
                fields["reason"] = .label("stale_item")
                recordPlaybackDiagnostic("playback.failed_to_end_ignored", fields: fields)
            }
        case .ignoreRecoverableBufferedRemoteHLS:
            ignoredRecoverableFailedToEndCount += 1
            if AppDiagnostics.isEnabled {
                fields["reason"] = .label("buffered_remote_hls_ready_playing")
                recordPlaybackDiagnostic("playback.failed_to_end_ignored", fields: fields)
            }
        case .surface:
            handlePlaybackFailure(error,
                                  source: .failedToPlayToEnd,
                                  playerItem: playerItem,
                                  itemGeneration: itemGeneration,
                                  observedPlaybackGeneration: observedPlaybackGeneration,
                                  contextFields: fields)
        }
    }

    func playbackFailureSnapshot(source: PlaybackFailureSource,
                                         playerItem: AVPlayerItem?,
                                         error: Error?) -> PlaybackFailureSnapshot {
        let itemIsCurrent = playerItem.map { player.currentItem === $0 } ?? true
        let nsError = error.map { $0 as NSError }
        let itemError = playerItem?.error.map { $0 as NSError }
        let playerError = player.error.map { $0 as NSError }
        let isRemoteHLS = sessionSource.kind == .mediaBrowser && remotePlayMethod != .directPlay
        return PlaybackFailureSnapshot(
            source: source,
            path: isRemoteHLS ? .remoteHLS : .other,
            isCurrentItem: itemIsCurrent,
            isItemReadyToPlay: playerItem?.status == .readyToPlay,
            isPlayerPlaying: player.timeControlStatus == .playing,
            bufferedAheadSeconds: playerItem.map(bufferedAheadSeconds) ?? diagnostics.bufferedAheadSeconds,
            notificationErrorCode: nsError?.code,
            itemErrorCode: itemError?.code,
            playerErrorCode: playerError?.code,
            ignoredRecoverableFailureCount: ignoredRecoverableFailedToEndCount)
    }

    func playbackFailureDiagnosticFields(snapshot: PlaybackFailureSnapshot,
                                                 playerItem: AVPlayerItem?,
                                                 error: Error?) -> [String: DiagnosticFieldValue] {
        var fields: [String: DiagnosticFieldValue] = [
            "error": .error(error),
            "failure_source": .label(snapshot.source.rawValue),
            "failure_path": .label(snapshot.path.rawValue),
            "current_item": .bool(snapshot.isCurrentItem),
            "item_ready": .bool(snapshot.isItemReadyToPlay),
            "player_playing": .bool(snapshot.isPlayerPlaying),
            "item_status": .label(playerItem.map { Self.itemStatusLabel($0.status) }),
            "player_status": .label(Self.playerStatusLabel(player.status)),
            "time_control_status": .label(Self.timeControlStatusLabel(player.timeControlStatus)),
            "buffer_ahead_seconds": .double(snapshot.bufferedAheadSeconds),
            "likely_to_keep_up": .bool(playerItem?.isPlaybackLikelyToKeepUp ?? false),
            "ignored_recoverable_failed_to_end": .int(snapshot.ignoredRecoverableFailureCount),
            "item_error": .error(playerItem?.error),
            "player_error": .error(player.error),
        ]
        if let code = snapshot.notificationErrorCode {
            fields["notification_error_code"] = .int(code)
        }
        if let nsError = error.map({ $0 as NSError }) {
            fields["notification_error_domain"] = .label(nsError.domain)
            fields["notification_error_domain_family"] = .label(Self.errorDomainFamily(nsError.domain))
        }
        if let code = snapshot.itemErrorCode {
            fields["item_error_code"] = .int(code)
        }
        if let itemError = playerItem?.error.map({ $0 as NSError }) {
            fields["item_error_domain_family"] = .label(Self.errorDomainFamily(itemError.domain))
        }
        if let code = snapshot.playerErrorCode {
            fields["player_error_code"] = .int(code)
        }
        if let playerError = player.error.map({ $0 as NSError }) {
            fields["player_error_domain_family"] = .label(Self.errorDomainFamily(playerError.domain))
        }
        if let errorEvent = playerItem?.errorLog()?.events.last {
            fields["error_log_status_code"] = .int(errorEvent.errorStatusCode)
            fields["error_log_domain"] = .label(errorEvent.errorDomain)
            fields["error_log_comment"] = .text(errorEvent.errorComment)
            fields["error_log_uri_shape"] = .urlShape(errorEvent.uri.flatMap(URL.init(string:)))
        }
        return fields
    }

    func bufferedAheadSeconds(for playerItem: AVPlayerItem) -> Double {
        PlaybackDiagnostics.bufferedAheadSeconds(
            at: player.currentTime().seconds,
            loadedTimeRangeValues: playerItem.loadedTimeRanges
        )
    }

    /// A failing native Emby file gets one copy-only HLS attempt before any video encode.
    @discardableResult
    func attemptEmbyVideoCopyFallback() -> Bool {
        guard mediaBrowserSession?.backend == .emby, maxVideoBitrateKbps <= 0,
              !videoTranscodeApprovedForCurrentItem, !preferEmbyVideoCopyHLS,
              remotePlayMethod == .directPlay || remotePlayMethod == .directStream else { return false }
        preferEmbyVideoCopyHLS = true
        diagnostics.clearDelivery()
        let resume = playheadSnapshotForRestart(cause: .directPlayRuntimeFallback).positionMs
        playbackLog.notice("remote.emby_static_fallback video_copy=true audio_conversion=true")
        playbackError.clear()
        endReconnectStatus()
        reopenRemoteStream(offsetMs: resume, bitrateKbps: 0)
        return true
    }

    /// #421: Emby can race two transcodes on one copy session's init segment around a
    /// seek-gap restart, and AVPlayer then fails to build its render pipeline (`fmt?`).
    /// Reopen the same verified copy lane once before asking to encode video.
    func attemptEmbyCopyReopenRetry(_ failure: PlaybackFailure) -> Bool {
        guard EmbyCopyReopenRetryPolicy.shouldRetry(
                isEmby: mediaBrowserSession?.backend == .emby,
                videoCopyEnforced: mediaBrowserVideoCopyEnforced,
                bitrateCeilingKbps: maxVideoBitrateKbps,
                videoTranscodeApproved: videoTranscodeApprovedForCurrentItem,
                retryAlreadyUsed: embyCopyReopenRetryUsed,
                failureIsTerminal: [.serverHTTP, .backendUnsupported, .authenticationRequired,
                                    .connectionUnavailable].contains(failure.code))
        else { return false }
        let resume = playheadSnapshotForRestart(cause: .directPlayRuntimeFallback).positionMs
        playbackLog.notice("remote.emby_copy_reopen_retry")
        recordPlaybackDiagnostic("playback.emby_copy_reopen_retry", fields: [
            "target": .millisecondsBucket(resume),
            "failure": .label(failure.code.rawValue),
        ])
        diagnostics.clearDelivery()
        playbackError.clear()
        endReconnectStatus()
        reopenRemoteStream(offsetMs: resume, bitrateKbps: 0, isEmbyCopyRetry: true)
        return true
    }

    /// Surface a playback failure to the UI. No silent auto-retry: a failed PMS stream must not
    /// become a hidden restart loop that can hammer the server. Retry is an explicit user action.
    /// The only automatic reopens are Emby's one-shot copy fallback and copy reopen retry, the
    /// startup-deadline one-shot, the Plex session-expiry one-shot (`attemptSessionExpiredReopen`),
    /// and the way back from a failed Adaptive Bitrate upshift (`undoFailedUpshift`).
    func handlePlaybackFailure(_ error: Error?,
                                       source: PlaybackFailureSource = .playerFailure,
                                       playerItem: AVPlayerItem? = nil,
                                       itemGeneration: Int? = nil,
                                       observedPlaybackGeneration: Int? = nil,
                                       contextFields: [String: DiagnosticFieldValue] = [:]) {
        // A waiting jump replaces the stream that failed, and the new one reports its own failures.
        guard !playbackError.isFailed, !videoTranscodeConsent.isPending, !isJumpWaiting else { return }
        if let playerItem,
           let itemGeneration,
           let observedPlaybackGeneration,
           !isCurrentObservedItem(playerItem,
                                  itemGeneration: itemGeneration,
                                  observedPlaybackGeneration: observedPlaybackGeneration) {
            recordIgnoredPlayerItemEvent(source.rawValue,
                                         playerItem: playerItem,
                                         itemGeneration: itemGeneration,
                                         observedPlaybackGeneration: observedPlaybackGeneration)
            return
        }
        let observedFailure = PlaybackFailure.classify(error, signals: (playerItem?.errorLog()?.events ?? []).map {
            .init(domain: $0.errorDomain, code: $0.errorStatusCode)
        })
        if observedFailure.code == .serverHTTP || observedFailure.code == .backendUnsupported {
            if attemptSessionExpiredReopen(observedFailure, trigger: source.rawValue) { return }
            if undoFailedUpshift(observedFailure) { return }
            surfaceFailure(observedFailure)
            return
        }
        if attemptEmbyVideoCopyFallback() { return }
        if attemptEmbyCopyReopenRetry(observedFailure) { return }
        if let backend = mediaBrowserSession?.backend,
           backend == .jellyfin || backend == .emby, maxVideoBitrateKbps <= 0,
           !videoTranscodeApprovedForCurrentItem {
            let resume = playheadSnapshotForRestart(cause: .directPlayRuntimeFallback).positionMs
            playbackTask?.cancel()
            playbackGeneration += 1
            let generation = playbackGeneration
            removeObservers()
            playbackTask = Task { @MainActor [weak self] in
                await self?.requestVideoTranscodeConsent(resumeMs: resume, generation: generation)
            }
            return
        }
        // A failed copy lane must never silently become a video encoder. Rebuild only
        // far enough to stop the old job and present the per-item consent choice.
        if directPlayFallbackArmed {
            directPlayFallbackArmed = false
            suppressDirectPlayProbe = true
            let snapshot = playheadSnapshotForRestart(cause: .directPlayRuntimeFallback)
            let resumeMs = snapshot.positionMs
            if AppDiagnostics.isEnabled {
                var fields = positionSnapshotDiagnosticFields(snapshot)
                fields["error"] = .error(error)
                fields["resume"] = .millisecondsBucket(resumeMs)
                fields["fallback"] = .label("request_video_transcode_consent")
                recordTranscodeDiagnostic("transcode.direct_play_runtime_fallback", fields: fields)
            }
            NSLog("PlaybackController: direct-play stream failed to load (%@); requesting permission for video transcoding",
                  Self.safeErrorSummary(error))
            stampPlaybackTarget(resumeMs, cause: .directPlayRuntimeFallback)
            finalTargetRebuildPolicy.reset()
            removeObservers()
            diagnostics.clearDelivery()
            beginStreaming(resumeOffsetMsOverride: resumeMs)
            return
        }
        // A sibling failure callback on the same dead direct-play item (status `.failed` and
        // `failedToPlayToEndTime` can both fire) — the fallback rebuild is already in flight, so
        // don't surface over it. `suppressDirectPlayProbe` stays set until that rebuild's
        // `startStreaming` consumes it, well before any new item could fail.
        if suppressDirectPlayProbe { return }
        // Before the startup-deadline retry, which would ask for the same quality again.
        if undoFailedUpshift(observedFailure) { return }
        // GH #196: startup-deadline failures also arrive HERE on the MediaBrowser lanes —
        // there the item genuinely flips `.failed` with the CoreMedia code (seen live: an
        // Emby transcode reopen at a deep offset died with -12889 "No response for media
        // file in 6s"). Same one-shot recovery as the error-log path: retry once (backend
        // reopen / warm Plex session), then surface normally. Still no retry LOOP — the
        // one-shot only re-arms after real playback is observed.
        var deadlineCodes = playerItem.map(Self.startupDeadlineCodes(in:)) ?? []
        if let code = (error as NSError?)?.code,
           HLSStartupDeadlinePolicy.isStartupDeadlineCode(code),
           !deadlineCodes.contains(code) {
            deadlineCodes.append(code)
        }
        if !deadlineCodes.isEmpty,
           attemptStartupDeadlineRetry(codes: deadlineCodes, trigger: source.rawValue) {
            return
        }
        if AppDiagnostics.isEnabled {
            var fields = contextFields
            fields["error"] = .error(error)
            fields["failure_source"] = .label(source.rawValue)
            if let itemGeneration {
                fields["item_generation"] = .int(itemGeneration)
            }
            if let observedPlaybackGeneration {
                fields["observed_playback_generation"] = .int(observedPlaybackGeneration)
            }
            recordPlaybackDiagnostic("playback.player_failure", fields: fields)
        }
        NSLog("PlaybackController: playback failed, surfacing to UI (%@)",
              Self.safeErrorSummary(error))
        surfaceFailure(error)
    }

    /// End the failed attempt immediately, independently of Close. Revoke callbacks,
    /// detach HLS request producers and stop the exact backend session while retaining
    /// the source, consent, pause intent and trustworthy position for explicit Retry.
    func surfaceFailure(_ error: Error?) {
        guard !playbackError.isFailed else { return }
        let resumeMs = playheadSnapshotForRestart(cause: .retry).positionMs
        let signals = (player.currentItem?.errorLog()?.events ?? []).map {
            PlaybackFailure.Signal(domain: $0.errorDomain, code: $0.errorStatusCode)
        }
        let failure = PlaybackFailure.classify(error, signals: signals)
        maybeRecordDiagnosticSnapshot(force: true)
        diagnostics.clearDelivery() // After the snapshot, which records the stream that failed.
        playbackError.set(failure)
        acceptedPlexSubtitle = nil
        cancelPausedKeepalive(reason: "failure")
        recordPlaybackDiagnostic("playback.failure_surfaced", fields: [
            "error": .error(error),
            "failure_code": .label(failure.code.rawValue),
            "http_status": .int(failure.httpStatus ?? 0),
            "backend_decision": .int(failure.backendDecision ?? 0),
            "resume": .millisecondsBucket(resumeMs),
        ])
        // Failure is terminal for this attempt, not for user intent. Preserve the source,
        // approved consent, pause intent and trustworthy position for explicit Retry.
        stampPlaybackTarget(resumeMs, cause: .restartTarget)
        playbackGeneration += 1
        metadataAudioSelectionAuthority.invalidate()
        if let task = playbackTask {
            task.cancel()
            pendingStopTasks.append(Task { await task.value })
        }
        playbackTask = nil
        upNextTask?.cancel()
        upNextTask = nil
        setSeeking(false)
        cancelPendingFinalTargetRebuild()
        finalTargetRebuildPolicy.reset()
        activeFinalTargetRebuildGeneration = nil
        player.pause()
        removeObservers()
        cancelTargetConversion()
        player.replaceCurrentItem(with: nil)
        stopRemoteHLSProxyIfNeeded()
        timeline.report(state: .stopped, force: true, positionMs: resumeMs)
        recordLocalPlaybackPosition(resumeMs)
        captionAppearance.stopPreview()
        // Each failure owns its own stop outcome (#539).
        failureEpoch += 1
        failedAttemptStopUnconfirmed = false
        failedAttemptSessionStop = nil
        sendTranscodeStop(tracksFailedAttempt: true)
        stopRemoteSessionIfNeeded(tracksFailedAttempt: true)
        stopVideoNowPlayingSession()
        refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: resumeMs, playbackRateOverride: 0)
        endReconnectStatus()
        endItemPreparation()
        updateTransportStatus()
    }

    /// Surface a "couldn't reconnect" failure when a recovery rebuild outlasts the View's
    /// reconnect watchdog (GH #33). A poisoned pooled connection can make the cold `start.m3u8`
    /// hang with no AVPlayer error and without ever entering `.waitingToPlayAtSpecifiedRate`, so
    /// neither `handlePlaybackFailure` nor the stall watchdog fires — the "Reconnecting…" spinner
    /// would hang forever. PlayerView calls this to convert that dead spinner into the same
    /// Retry/Close overlay every other failure uses. Idempotent.
    func surfaceReconnectTimeout() {
        guard !playbackError.isFailed else { return }
        recordPlaybackDiagnostic("playback.reconnect_watchdog_fired", fields: reconnectDataFields().merging([
            "resume": .millisecondsBucket(currentResumeMs),
        ]) { _, new in new })
        if attemptEmbyVideoCopyFallback() { return }
        if undoFailedUpshift() { return }
        NSLog("PlaybackController: reconnect watchdog timed out, surfacing failure (#33)")
        surfaceFailure(ReconnectTimeoutError())
    }

    // MARK: - Stall watchdog (#8 hardening)


    var isRemoteTranscode: Bool {
        sessionSource.kind == .mediaBrowser && remotePlayMethod == .transcode
    }

    var activeStallTimeoutSeconds: TimeInterval {
        if mediaBrowserSession?.backend == .emby, remotePlayMethod == .directPlay {
            return stallTimeoutSeconds
        }
        if isRemoteTranscode {
            return remoteTranscodeStallTimeoutSeconds
        }
        // Original (Direct Stream) can legally be a very high-bitrate HEVC remux. Initial fMP4
        // segments for 4K remuxes can be tens of MB and the simulator/media plane can take a long
        // time to reach ready/keep-up even when PMS is serving valid video-copy bytes. Do not trip
        // the generic 15s watchdog or convert this explicit user choice into a capped transcode.
        if maxVideoBitrateKbps <= 0 {
            return directPlayMaximumStallTimeoutSeconds
        }
        return stallTimeoutSeconds
    }

    /// Arm the stall watchdog if it isn't already running and no error is being shown. Idempotent
    /// so repeated `.waitingToPlayAtSpecifiedRate` callbacks don't reset the countdown.
    func armStallWatchdog() {
        guard stallWatchdogObservers.isEmpty, !playbackError.isFailed else { return }
        if stallWaitingSince == nil { stallWaitingSince = ProcessInfo.processInfo.systemUptime }
        stallProgressBaseline = currentStallProgressSignature()
        recordPlaybackDiagnostic("playback.stall_watchdog_armed", fields: [
            "timeout_seconds": .int(Int(activeStallTimeoutSeconds)),
            "baseline_bytes": .int(Int(min(stallProgressBaseline?.transferredBytes ?? 0,
                                           Int64(Int.max)))),
            "baseline_loaded_end_ms": .int(stallProgressBaseline?.loadedEndMs ?? 0),
        ])
        let observedPlaybackGeneration = playbackGeneration
        let timer = Timer(timeInterval: activeStallTimeoutSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
                self.handleStallTimeout()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stallWatchdogObservers.storeTimer(timer)
    }

    // MARK: - DV guard first-frame watchdog (GH #196)

    /// Arm the first-frame deadline for a DV-P5-guard-forced transcode. Jellyfin's own P5
    /// tone-map stalled server-side in live testing (segments never arrived, SEGPUMP -12889
    /// retry loop), so "force a transcode" alone can strand the viewer on a spinner. If real
    /// playback isn't observed within the deadline, surface a DV-specific failure.
    func armDVGuardWatchdog() {
        guard dvGuardWatchdogObservers.isEmpty, !playbackError.isFailed else { return }
        dvGuardProgressBaseline = currentStallProgressSignature()
        recordPlaybackDiagnostic("playback.dv_guard_watchdog_armed", fields: [
            "timeout_seconds": .int(Int(DolbyVisionGuard.firstFrameTimeoutSeconds)),
        ])
        let observedPlaybackGeneration = playbackGeneration
        let timer = Timer(timeInterval: DolbyVisionGuard.firstFrameTimeoutSeconds,
                          repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
                self.handleDVGuardTimeout()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dvGuardWatchdogObservers.storeTimer(timer)
    }

    func cancelDVGuardWatchdog() {
        dvGuardWatchdogObservers.reset()
        dvGuardProgressBaseline = nil
    }

    func handleDVGuardTimeout() {
        let baseline = dvGuardProgressBaseline
        dvGuardWatchdogObservers.reset()
        dvGuardProgressBaseline = nil
        // Any observed real playback cancels this watchdog at the `.playing` transition,
        // so firing means the forced transcode never produced a first frame.
        guard !playbackError.isFailed, !hasObservedPlayback else { return }
        // A slow-but-working tone-map prime (Emby re-priming a 4K transcode at a deep
        // offset was seen taking >20s live) keeps bytes flowing; only a wedged server
        // (the Jellyfin SEGPUMP no-segments loop) shows zero transport progress. Defer
        // while progress is being made rather than false-failing a working transcode.
        if stallMadeTransportProgress(since: baseline) {
            recordPlaybackDiagnostic("playback.dv_guard_watchdog_deferred")
            armDVGuardWatchdog()
            return
        }
        if AppDiagnostics.isEnabled {
            diagnostics.sample(player: player)
            var fields = runtimeSnapshotFields()
            fields["dv_guard"] = .bool(true)
            recordPlaybackDiagnostic("playback.dv_guard_watchdog_fired", fields: fields)
        }
        if undoFailedUpshift() { return }
        NSLog("PlaybackController: DV guard first-frame deadline expired, surfacing failure (#196)")
        surfaceFailure(PlaybackFailure(code: .mediaDeliveryTimeout))
    }

    /// Cancel the stall watchdog (genuine resume, teardown, or retry).
    func cancelStallWatchdog() {
        if !stallWatchdogObservers.isEmpty {
            recordPlaybackDiagnostic("playback.stall_watchdog_cancelled", fields: [
                "waited_ms": .int(stallWaitingSince.map {
                    Int((ProcessInfo.processInfo.systemUptime - $0) * 1000)
                } ?? 0),
            ])
        }
        stallWatchdogObservers.reset()
        stallProgressBaseline = nil
        stallWaitingSince = nil
    }

    /// Fired when a stall outlasts `stallTimeoutSeconds`. Confirm the player is genuinely starved
    /// — still TRYING to play (`.waitingToPlayAtSpecifiedRate`, so not a deliberate user pause)
    /// yet unable to keep up — then surface the failure. We deliberately do NOT also require
    /// `isPlaybackBufferEmpty`: a stream that primes a little and then wedges reaches
    /// `readyToPlay` with a frozen frame and a NON-empty buffer (seen live on a 503-ing server,
    /// expanded cinema), so the old empty-buffer condition let that case slip through — the
    /// watchdog cancelled itself without surfacing and stranded the viewer on AVKit's spinner
    /// with no Retry. Keying on `timeControlStatus` still spares a normal pause (which reports
    /// `.paused`, not `.waitingToPlayAtSpecifiedRate`).
    /// First tries a bounded client-driven ABR downshift for reopenable Plex/MediaBrowser streams:
    /// if the server only gave AVPlayer one rendition, a lower-cap reopen is the cheapest
    /// approximation of a bitrate downshift. Once the session reaches the lowest rung (or for
    /// non-reopenable/static streams), the same visible Retry failure path remains terminal.
    func handleStallTimeout() {
        let baseline = stallProgressBaseline
        stallWatchdogObservers.reset()
        stallProgressBaseline = nil
        guard !playbackError.isFailed, let current = player.currentItem else { return }
        guard !isJumpWaiting else {
            armStallWatchdog()
            return
        }
        // Not waiting anymore → genuine resume or pause; the next `.waiting` KVO transition
        // re-arms. But still-waiting with `isPlaybackLikelyToKeepUp` is a transient AVFoundation
        // state (the flag usually flips just before `.playing`): if we bail WITHOUT re-arming
        // and the player never resumes, no KVO transition ever comes and the safety net is
        // silently gone — unbounded spinner with no Retry. Re-arm instead.
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        let mayDefer = PlaybackStallDeadlinePolicy.allowsDeferral(
            waitingSince: stallWaitingSince ?? ProcessInfo.processInfo.systemUptime,
            now: ProcessInfo.processInfo.systemUptime, interval: activeStallTimeoutSeconds)
        if current.isPlaybackLikelyToKeepUp && mayDefer {
            recordPlaybackDiagnostic("playback.stall_watchdog_rearmed_keep_up")
            armStallWatchdog()
            return
        }
        var fields: [String: DiagnosticFieldValue] = [:]
        if AppDiagnostics.isEnabled {
            diagnostics.sample(player: player)
            fields = runtimeSnapshotFields()
            fields["keep_up"] = .bool(current.isPlaybackLikelyToKeepUp)
            fields["adaptive_bitrate_enabled"] = .bool(adaptiveBitrateEnabled)
        }

        if mayDefer && stallMadeTransportProgress(since: baseline) {
            if AppDiagnostics.isEnabled {
                fields["stall_progress_deferred"] = .bool(true)
                if let baseline {
                    fields["baseline_bytes"] = .int(Int(min(baseline.transferredBytes, Int64(Int.max))))
                    fields["baseline_loaded_end_ms"] = .int(baseline.loadedEndMs)
                }
                let currentSignature = currentStallProgressSignature()
                fields["current_bytes"] = .int(Int(min(currentSignature.transferredBytes,
                                                       Int64(Int.max))))
                fields["current_loaded_end_ms"] = .int(currentSignature.loadedEndMs)
                recordPlaybackDiagnostic("playback.stall_watchdog_deferred", fields: fields)
            }
            armStallWatchdog()
            return
        }

        if directPlayFallbackArmed {
            handlePlaybackFailure(NSError(domain: "Labstream.Playback", code: -291,
                userInfo: [NSLocalizedDescriptionKey: "Original video playback stalled."]))
            return
        }

        if attemptEmbyVideoCopyFallback() { return }
        if attemptAdaptiveBitrateFallback(fields: fields) {
            return
        }

        if let underlying = current.error {
            if AppDiagnostics.isEnabled {
                fields["error"] = .error(underlying)
                recordPlaybackDiagnostic("playback.stall_watchdog_fired", fields: fields)
            }
            NSLog("PlaybackController: stream stalled, surfacing failure (%@)",
                  Self.safeErrorSummary(underlying))
            surfaceFailure(underlying)
        } else {
            // GH #196: a "stall with no item error" is often not a stall at all — the item
            // error LOG (never `item.error` on this path) records AVFoundation abandoning
            // the copy lane's only variant after its hard startup deadlines
            // (-12889/-16830 → -12880). Surface the real story (and try the one-shot warm
            // retry) instead of the misleading capacity hint.
            let deadlineCodes = Self.startupDeadlineCodes(in: current)
            if !deadlineCodes.isEmpty, attemptStartupDeadlineRetry(codes: deadlineCodes,
                                                                   trigger: "stall_watchdog") {
                return
            }
            if AppDiagnostics.isEnabled {
                if let lastEvent = current.errorLog()?.events.last {
                    fields["error_log_status_code"] = .int(lastEvent.errorStatusCode)
                    fields["error_log_domain"] = .label(lastEvent.errorDomain)
                    fields["error_log_comment"] = .text(lastEvent.errorComment)
                }
                if maxVideoBitrateKbps <= 0 {
                    fields["failure_hint"] = .label("direct_play_capacity_or_player_limit")
                }
                recordPlaybackDiagnostic("playback.stall_watchdog_fired", fields: fields)
            }
            let message: String
            if !deadlineCodes.isEmpty {
                message = HLSStartupDeadlinePolicy.failureMessage(errorLogCodes: deadlineCodes)
                NSLog("PlaybackController: stall watchdog found startup-deadline error log; surfacing deadline failure (#196)")
            } else if maxVideoBitrateKbps <= 0 {
                message = "Original (Direct Stream) stalled before playback could start. The stream may be above this network or player path's capacity. Tap Retry, or choose a transcoded/lower quality."
                NSLog("PlaybackController: Original (Direct Stream) stalled with no item error; surfacing capacity hint")
            } else {
                message = "Playback stalled. The server or network may be unreachable. Tap Retry once your connection is back."
                NSLog("PlaybackController: stream stalled with no item error; surfacing generic failure")
            }
            surfaceFailure(NSError(
                domain: "Labstream.Playback", code: -1001,
                userInfo: [NSLocalizedDescriptionKey: message]))
        }
    }

    // MARK: - Startup-deadline recovery (GH #196)

    /// The startup-deadline CoreMedia codes recorded in the item's error log, oldest-first.
    static func startupDeadlineCodes(in playerItem: AVPlayerItem) -> [Int] {
        (playerItem.errorLog()?.events ?? [])
            .map(\.errorStatusCode)
            .filter(HLSStartupDeadlinePolicy.isStartupDeadlineCode)
    }

    /// One-shot retry after AVFoundation abandoned the stream on its startup deadlines.
    /// Plex lane: rebuild against the SAME session — transcoder deliberately NOT stopped —
    /// because the failed attempt already made PMS write the first segments, so the retry
    /// starts against media that now exists. MediaBrowser (Emby/Jellyfin) lane: renegotiate
    /// via the backend reopener at the current playhead (their sessions are re-minted per
    /// PlaybackInfo, so a fresh negotiation IS the retry). Returns true when launched.
    func attemptStartupDeadlineRetry(codes: [Int], trigger: String) -> Bool {
        guard !startupDeadlineRetryAttempted else { return false }
        let codesLabel = codes.map(String.init).joined(separator: ",")
        if sessionSource.kind == .mediaBrowser {
            startupDeadlineRetryAttempted = true
            let snapshot = playheadSnapshotForRestart(cause: .startupDeadlineRetry)
            let resumeMs = snapshot.positionMs
            if AppDiagnostics.isEnabled {
                var fields = positionSnapshotDiagnosticFields(snapshot)
                fields["trigger"] = .label(trigger)
                fields["lane"] = .label("remote_reopen")
                fields["error_log_codes"] = .text(codesLabel)
                fields["resume"] = .millisecondsBucket(resumeMs)
                recordPlaybackDiagnostic("playback.startup_deadline_retry", fields: fields)
            }
            NSLog("PlaybackController: startup deadlines missed (%@); reopening remote stream once (#196)",
                  codesLabel)
            finalTargetRebuildPolicy.reset()
            diagnostics.clearDelivery()
            reopenRemoteStream(offsetMs: resumeMs, bitrateKbps: maxVideoBitrateKbps)
            return true
        }
        guard isStreaming else { return false }
        startupDeadlineRetryAttempted = true
        let snapshot = playheadSnapshotForRestart(cause: .startupDeadlineRetry)
        let resumeMs = snapshot.positionMs
        if AppDiagnostics.isEnabled {
            var fields = positionSnapshotDiagnosticFields(snapshot)
            fields["trigger"] = .label(trigger)
            fields["lane"] = .label("plex_warm_session")
            fields["error_log_codes"] = .text(codesLabel)
            fields["resume"] = .millisecondsBucket(resumeMs)
            recordPlaybackDiagnostic("playback.startup_deadline_retry", fields: fields)
        }
        NSLog("PlaybackController: startup deadlines missed (%@); retrying once against the warm session (#196)",
              codesLabel)
        stampPlaybackTarget(resumeMs, cause: .startupDeadlineRetry)
        finalTargetRebuildPolicy.reset()
        removeObservers()
        // The abandoned item is dead weight; detach it so nothing it still requests can
        // disturb the warm session the retry is about to reuse.
        captionAppearance.stopPreview()
        player.replaceCurrentItem(with: nil)
        diagnostics.clearDelivery()
        beginStreaming(resumeOffsetMsOverride: resumeMs,
                       stoppingPreviousTranscode: false,
                       keepingSession: true)
        return true
    }

    /// Terminal `-12880` seen in the error log: the only variant was removed, so the item will
    /// never recover (nor flip `item.status`) on its own. Retry warm once, else surface an
    /// accurate failure now instead of letting the stall watchdog time out into a generic hint.
    func handleStartupVariantAbandonment(_ playerItem: AVPlayerItem) {
        guard !playbackError.isFailed else { return }
        let codes = Self.startupDeadlineCodes(in: playerItem)
        if undoFailedUpshift() { return }
        if attemptStartupDeadlineRetry(codes: codes, trigger: "error_log") { return }
        if AppDiagnostics.isEnabled {
            diagnostics.sample(player: player)
            var fields = runtimeSnapshotFields()
            fields["error_log_codes"] = .text(codes.map(String.init).joined(separator: ","))
            recordPlaybackDiagnostic("playback.startup_deadline_failure", fields: fields)
        }
        NSLog("PlaybackController: variant abandoned after startup deadlines and retry exhausted; surfacing failure (#196)")
        surfaceFailure(NSError(
            domain: "Labstream.Playback",
            code: HLSStartupDeadlinePolicy.variantsRemovedCode,
            userInfo: [NSLocalizedDescriptionKey: HLSStartupDeadlinePolicy.failureMessage(errorLogCodes: codes)]))
    }

    func currentStallProgressSignature() -> StallProgressSignature {
        if let receivedMediaForTesting { return receivedMediaForTesting() }
        guard let item = player.currentItem else {
            return StallProgressSignature(transferredBytes: 0, loadedEndMs: 0)
        }
        let transferredBytes = item.accessLog()?.events.reduce(Int64(0)) { total, event in
            total + max(0, Int64(event.numberOfBytesTransferred))
        } ?? 0
        let loadedEnd = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .map { ($0.start + $0.duration).seconds }
            .filter(\.isFinite)
            .max() ?? 0
        return StallProgressSignature(transferredBytes: transferredBytes,
                                      loadedEndMs: Int(max(0, loadedEnd * 1000)))
    }

    func stallMadeTransportProgress(since baseline: StallProgressSignature?) -> Bool {
        // Any network lane defers on progress — Plex (`isStreaming`) AND backend-resolved
        // Jellyfin/Emby remote streams, whose sessions carry no Plex server/token. Gating on
        // `isStreaming` alone made this permanently false for MediaBrowser backends, so the
        // slow-but-working deferral (Emby re-priming a deep-offset 4K transcode >20s) never
        // applied to the very case it documents. Local files still bypass: their "transport"
        // is disk I/O and a stall there should escalate on the plain timeout.
        guard sessionSource.kind != .offline, let baseline else { return false }
        let current = currentStallProgressSignature()
        return current.transferredBytes > baseline.transferredBytes
            || current.loadedEndMs > baseline.loadedEndMs
    }

    func attemptAdaptiveBitrateFallback(fields baseFields: @autoclosure () -> [String: DiagnosticFieldValue]) -> Bool {
        guard adaptiveBitrateEnabled else { return false }
        guard supportsQualityReload else { return false }
        // Do not silently convert an explicit Original (Direct Stream) selection into a capped
        // video transcode. That is worse than the user's chosen direct/remux path on fast links
        // and was the source of the apparent ~20 Mbps fallback. If Original (Direct Stream) truly
        // cannot play, surface Retry rather than automatically abandoning video-copy.
        guard maxVideoBitrateKbps > 0 else { return false }
        guard let decision = adaptiveBitratePolicy.recordStall(
            now: ProcessInfo.processInfo.systemUptime,
            currentKbps: maxVideoBitrateKbps,
            userSelectedMaximumKbps: userSelectedMaxVideoBitrateKbps) else { return false }
        return applyAdaptiveBitrateDecision(decision, baseFields: baseFields())
    }

    /// The app raised the quality by itself, so when the raised stream fails or the server refuses it,
    /// the app goes back down instead of showing the error (#821). The policy allows this once per
    /// upshift, and never for Original. A lower quality can't solve a sign-in problem, and an
    /// unconfirmed Emby stop must not be followed by another stream.
    func undoFailedUpshift(_ failure: PlaybackFailure? = nil) -> Bool {
        guard adaptiveBitrateEnabled, supportsQualityReload, maxVideoBitrateKbps > 0, !playbackError.isFailed,
              failure?.code != .authenticationRequired, failure?.code != .priorSessionStopUnconfirmed,
              ![401, 403].contains(failure?.httpStatus),
              let decision = adaptiveBitratePolicy.recordStreamFailure(
                now: ProcessInfo.processInfo.systemUptime,
                currentKbps: maxVideoBitrateKbps,
                userSelectedMaximumKbps: userSelectedMaxVideoBitrateKbps) else { return false }
        return applyAdaptiveBitrateDecision(decision, baseFields: runtimeSnapshotFields())
    }

    /// Lets the policy forget failed qualities when the device joins another network. Runs only for
    /// streams, and only while the setting is on when a stream loads.
    func watchNetworkForAdaptiveBitrate() {
        guard adaptiveBitrateEnabled, supportsQualityReload else {
            adaptiveNetworkWatcher = nil
            return
        }
        guard adaptiveNetworkWatcher == nil else { return }
        adaptiveNetworkWatcher = NetworkPathWatcher(
            comparesOnlyInterfaceInUse: true,
            onChange: { [weak self] in self?.adaptiveBitratePolicy.networkChanged($0) }, onReturn: {})
    }

    func maybeAdaptBitrateAfterHealthyPlayback() {
        guard adaptiveBitrateEnabled else { return }
        guard supportsQualityReload, !playbackError.isFailed, !userWantsPaused,
              player.timeControlStatus == .playing else { return }
        guard let decision = adaptiveBitratePolicy.recordHealthyPlayback(
            now: ProcessInfo.processInfo.systemUptime,
            currentKbps: maxVideoBitrateKbps,
            userSelectedMaximumKbps: userSelectedMaxVideoBitrateKbps,
            bufferedAheadSeconds: diagnostics.bufferedAheadSeconds,
            likelyToKeepUp: diagnostics.likelyToKeepUp,
            observedBitrateKbps: diagnostics.currentObservedBitrateForAdaptationKbps) else { return }
        _ = applyAdaptiveBitrateDecision(decision, baseFields: runtimeSnapshotFields())
    }

    func configureAdaptiveBitratePolicy(usesShortRemoteBuffer: Bool) {
        // Remote-HLS seek reopens intentionally use a short buffer (#43). If the ABR policy kept
        // the normal upshift-buffer requirement on that path, Jellyfin could downshift after a
        // stall but practically never climb back up. Keep the anti-oscillation time gates, but
        // align the buffer threshold with the active remote-HLS buffer mode.
        adaptiveBitratePolicy.configuration.minimumBufferedAheadForUpshift = usesShortRemoteBuffer
            ? Self.remoteTranscodeAdaptiveUpshiftBufferSeconds
            : Self.defaultAdaptiveUpshiftBufferSeconds
    }

    func applyAdaptiveBitrateDecision(_ decision: AdaptiveBitratePolicy.Decision,
                                      baseFields: @autoclosure () -> [String: DiagnosticFieldValue]) -> Bool {
        guard decision.targetKbps != maxVideoBitrateKbps else { return false }
        let previousActiveKbps = maxVideoBitrateKbps
        let snapshot = playheadSnapshotForRestart(cause: .adaptiveBitrate)
        let resumeMs = snapshot.positionMs
        if AppDiagnostics.isEnabled {
            var fields = baseFields()
            fields.merge(positionSnapshotDiagnosticFields(snapshot)) { _, new in new }
            fields["direction"] = .label(decision.direction.rawValue)
            fields["reason"] = .label(decision.reason)
            fields["from_quality"] = .label(StreamingQuality.label(kbps: previousActiveKbps))
            fields["to_quality"] = .label(StreamingQuality.label(kbps: decision.targetKbps))
            fields["from_kbps"] = .int(previousActiveKbps)
            fields["to_kbps"] = .int(decision.targetKbps)
            fields["user_selected_cap_kbps"] = .int(userSelectedMaxVideoBitrateKbps)
            fields["resume"] = .millisecondsBucket(resumeMs)
            fields["uses_remote_reopener"] = .bool(sessionSource.kind == .mediaBrowser)
            recordPlaybackDiagnostic("playback.adaptive_bitrate_change", fields: fields)
            recordTranscodeDiagnostic("transcode.adaptive_bitrate_change", fields: fields)
        }
        NSLog("PlaybackController: adaptive bitrate %@ from %@ to %@",
              decision.direction.rawValue,
              StreamingQuality.label(kbps: previousActiveKbps),
              StreamingQuality.label(kbps: decision.targetKbps))

        // The timer of an earlier reconnect must not end the replacement, which has its own.
        endReconnectStatus()
        applyAdaptiveMaxVideoBitrateKbps(decision.targetKbps)
        restartAtCurrentPosition(offsetMs: resumeMs,
                                 bitrateKbps: decision.targetKbps,
                                 intent: .adaptiveBitrate)
        return true
    }

    // MARK: - Seek final-target rebuild (#33 reset)

    /// Handle a playhead jump on the current item. If the target is already buffered or the stream is
    /// local/static/range-friendly, AVKit owns the seek natively. If it is outside a server-encoded
    /// HLS window, record the target and debounce so a drag collapses to one final-target rebuild.
    func handleSeekJump() {
        guard !playbackError.isFailed else { return }
        // The old stream must not cancel or replace a jump the viewer asked for.
        let mayBeViewer = isPictureInPictureActive()
        if isJumpWaiting, !mayBeViewer, finalTargetRebuildPolicy.pendingTarget?.askedByViewer == true { return }
        let now = player.currentTime().seconds
        guard now.isFinite, now >= 0 else { return }
        let targetMs = Int(now * 1000)

        if abs(targetMs - lastPrimedOffsetMs) <= Self.finalTargetEchoEpsilonMs {
            return
        }

        // Device-only AVFoundation behavior seen on Vision Pro hardware: after loading a
        // start.m3u8 primed at a non-zero offset, the item can emit an early
        // `timeJumpedNotification` at/near 0 before playback has settled at the primed offset.
        // The custom player already owns real user seek intent through `performUserSeek(toMs:)`;
        // treating this transient 0 as intent immediately rebuilds the stream back to 0:00 and
        // breaks resume, chapter jumps, and scrubber commits on capped transcodes.
        if lastPrimedOffsetMs > Self.finalTargetEchoEpsilonMs,
           targetMs <= Self.finalTargetEchoEpsilonMs {
            playbackLog.notice("seek: ignoring transient zero timeJump after primed offset targetMs=\(targetMs, privacy: .public) primedMs=\(self.lastPrimedOffsetMs, privacy: .public)")
            return
        }
        rememberTrustworthyPlaybackPosition(targetMs,
                                            cause: .timeJump,
                                            allowsNearZero: false)

        let targetIsWithinLoadedRange = isWithinLoadedRanges(seconds: now)
        let seekMode = RemoteSeekModePolicy.seekMode(streamKind: seekStreamKind,
                                                     targetIsWithinLoadedRange: targetIsWithinLoadedRange)
        guard seekMode == .reopenStreamAtTarget else {
            cancelPendingFinalTargetRebuild()
            return
        }

        scheduleFinalTargetRebuild(.init(offsetMs: targetMs, askedByViewer: mayBeViewer))
    }

    /// True if `seconds` falls within (a small slack around) any of the item's loaded time
    /// ranges — i.e. AVKit already has data there and can seek natively.
    func isWithinLoadedRanges(seconds: Double) -> Bool {
        guard let item = player.currentItem else { return false }
        for value in item.loadedTimeRanges {
            let r = value.timeRangeValue
            let start = r.start.seconds
            let end = (r.start + r.duration).seconds
            guard start.isFinite, end.isFinite else { continue }
            if seconds >= start - 1, seconds <= end + 1 { return true }
        }
        return false
    }

    /// A final target may restart the server at once only from a settled stream: an item is loaded,
    /// no restart is running and the last one is at least the restart cooldown ago. Everything else
    /// keeps the settle window, on all three backends.
    var canRestartWithoutSettling: Bool {
        guard player.currentItem != nil, !restartInFlight else { return false }
        guard let lastRestartUptime else { return true }
        return ProcessInfo.processInfo.systemUptime - lastRestartUptime >= Self.restartCooldownSeconds
    }

    /// A jump on Plex has yet to restart the server, and the old scene keeps playing until it does.
    /// That takes up to ten seconds after many jumps (`FinalTargetRebuildPolicy`).
    var isJumpWaiting: Bool {
        isStreaming && finalTargetSettleTask != nil
            && finalTargetSettleGeneration == playbackGeneration
            && finalTargetRebuildPolicy.pendingTarget != nil
    }

    /// Arm (or re-arm) the final-target rebuild. Each out-of-buffer jump during a drag records the
    /// latest target; only the settled target gets a PMS restart or backend re-open. Without
    /// `settles` the rebuild starts on the next main-actor turn.
    func scheduleFinalTargetRebuild(_ target: FinalTargetRebuildPolicy.Target, settles: Bool = true) {
        let targetMs = target.offsetMs
        // Hold the scrubber on this target and make even the fallback branch of `currentResumeMs`
        // return it (instead of the stale pre-seek offset) for the whole rebuild window (GH #110).
        setSeeking(true, targetMs: targetMs)
        stampPlaybackTarget(targetMs, cause: .seekRebuildTarget)
        finalTargetRebuildPolicy.recordFinalTarget(target)
        finalTargetSettleTask?.cancel()
        let observedPlaybackGeneration = playbackGeneration
        finalTargetSettleGeneration = observedPlaybackGeneration
        let settleNanos = settles ? finalTargetSettleNanos : 0
        finalTargetSettleTask = Task { @MainActor [weak self] in
            if settleNanos > 0 { try? await Task.sleep(nanoseconds: settleNanos) }
            guard let self else { return }
            // Any early-out here means the rebuild won't actually run, so release the hold to
            // avoid freezing the label. Cancellation = superseded by a newer seek (which set its
            // own hold) or stop(); leave the hold to the new owner / stop's reset.
            guard self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
            guard self.supportsSeekReprime, !self.playbackError.isFailed else {
                self.setSeeking(false); return
            }
            guard let target = self.finalTargetRebuildPolicy.consumePendingTarget() else {
                self.setSeeking(false); return
            }
            self.finalTargetSettleTask = nil
            // Keep the hold target aligned with the settled (possibly newer) target.
            self.setSeeking(true, targetMs: target.offsetMs)
            self.stampPlaybackTarget(target.offsetMs, cause: .seekRebuildSettledTarget)
            if self.sessionSource.kind == .mediaBrowser {
                self.reopenRemoteStream(offsetMs: target.offsetMs, bitrateKbps: self.maxVideoBitrateKbps)
            } else {
                guard self.isStreaming else { self.setSeeking(false); return }
                self.beginFinalTargetRebuild(target)
            }
        }
    }

    /// Centralized in-place restart at a known playhead. The typed intent supplies an ordered
    /// preparation plan so track, quality, Retry, and ABR callers cannot assemble Boolean recipes
    /// independently. Backend replacement ordering remains here and is unchanged: MediaBrowser
    /// uses its reopener, while Plex optionally refreshes the recovery control client before
    /// entering `beginStreaming`.
    func restartAtCurrentPosition(offsetMs: Int,
                                          bitrateKbps: Int,
                                          intent: PlaybackRestartIntent) {
        failureRetryTask?.cancel()
        failureRetryTask = nil
        // A quality, audio or subtitle change from the error overlay begins from a failure,
        // just like Retry: join the failed attempt's stops first, as retry() does, so its
        // failed transcode does not run beside the replacement (#530). Retry already joined before
        // calling here.
        if intent != .explicitRetry, playbackError.isFailed {
            let generation = playbackGeneration
            failureRetryTask = Task { @MainActor [weak self] in
                guard let self else { return }
                // The same join as Retry (#539): an unconfirmed failure stop is re-sent once,
                // bounded, and the change starts only once it is confirmed.
                let join = await self.joinFailedAttemptStop(generation: generation)
                guard !Task.isCancelled else { return }
                self.failureRetryTask = nil
                guard join != .superseded, self.playbackError.isFailed else { return }
                guard join == .confirmed else {
                    self.surfaceUnconfirmedFailedAttemptStop(restartInFlight: join == .restartInFlight)
                    return
                }
                self.performRestartAtCurrentPosition(offsetMs: offsetMs,
                                                     bitrateKbps: bitrateKbps,
                                                     intent: intent)
            }
            return
        }
        performRestartAtCurrentPosition(offsetMs: offsetMs, bitrateKbps: bitrateKbps, intent: intent)
    }

    func performRestartAtCurrentPosition(offsetMs: Int,
                                                 bitrateKbps: Int,
                                                 intent: PlaybackRestartIntent) {
        // Retry and a quality or track change may be delivered differently. A seek restart keeps
        // its method, so it does not come through here.
        diagnostics.clearDelivery()
        stampPlaybackTarget(offsetMs, cause: .restartTarget)
        refreshVideoNowPlayingMetadata(elapsedMillisecondsOverride: offsetMs,
                                       playbackRateOverride: 0)
        let recoveringFromFailure = playbackError.isFailed
        if recoveringFromFailure {
            playbackError.clear()
            beginReconnectStatus()
        }
        let plan = intent.plan
        for step in plan.preparationSteps {
            switch step {
            case .resetFinalTarget:
                finalTargetRebuildPolicy.reset(restoringUnattendedAllowance: intent.isAskedByViewer)
            case .resetAdaptiveBitrate:
                adaptiveBitratePolicy.resetForRetry()
            case .rearmStartupDeadlineRetry:
                // Every existing intentional restart re-arms the GH #196 one-shot allowance.
                startupDeadlineRetryAttempted = false
            case .removeObservers:
                removeObservers()
            }
        }
        if sessionSource.kind == .mediaBrowser {
            reopenRemoteStream(offsetMs: offsetMs,
                               bitrateKbps: bitrateKbps,
                               preferShortRemoteHLSBuffer: false)
        } else {
            if plan.plexControlClient == .refreshForRecovery {
                switchToRecoveryControlClient()
            }
            beginStreaming(resumeOffsetMsOverride: offsetMs, stoppingPreviousTranscode: !recoveringFromFailure)
        }
    }

    func reopenRemoteStream(offsetMs: Int,
                                    bitrateKbps: Int,
                                    preferShortRemoteHLSBuffer: Bool = true,
                                    isEmbyCopyRetry: Bool = false) {
        guard let session = mediaBrowserSession else { return }
        embyCopyReopenRetryUsed = isEmbyCopyRetry
        systemPaused = false // Only the viewer's own pause outlives the old stream.
        let remoteStreamReopener = session.reopener
        let predecessor = session.backend == .emby ? embyReopenTransactionTail : nil
        beginItemPreparation()
        // Hold the scrubber on the reopen target across the detach→renegotiate→ready window so the
        // label can't fall back to the stale offset while the item is nil (GH #110).
        setSeeking(true, targetMs: offsetMs)
        stampPlaybackTarget(offsetMs, cause: .remoteReopenTarget)
        playbackTask?.cancel()
        playbackGeneration += 1
        let generation = playbackGeneration
        lastPrimedOffsetMs = offsetMs
        cancelTargetConversion()
        var priorStop = didStopRemoteSession ? nil : onStopRemoteSession
        let priorPlaySessionId = remotePlaySessionId
        // Detach the old AVPlayerItem before asking the remote backend for a replacement stream. The
        // simulator logs for #43 showed AVPlayer surfacing NSURLErrorDomain -1008 immediately
        // after we deleted the active remote encoding during a seek/reopen; stale init/segment
        // loads can outlive observer teardown. Replacing the item first stops those resource
        // loads from racing with the new playlist.
        removeObservers()
        pausePlayer()
        captionAppearance.stopPreview()
        player.replaceCurrentItem(with: nil)
        // A reconnect that is under way now waits for the new stream. Its old timer could end that one at once.
        if reconnectInProgress { beginReconnectStatus() }
        var stopBarrier: Task<Bool, Never>?
        if session.backend == .emby {
            var acknowledgedStop = didStopRemoteSession ? nil : session.onStopAcknowledged
            if !didStopRemoteSession {
                // Unknown acknowledgement is a failure, never inferred from the legacy Void API.
                if acknowledgedStop == nil {
                    // Keep legacy cleanup authority intact; no permanent synthetic stop ticket.
                    stopBarrier = Task { false }
                } else {
                    session.onStop = nil
                    session.onStopAndWait = nil
                    session.onStopAcknowledged = nil
                    session.didStop = true
                }
            }
            if acknowledgedStop != nil || embyReopenStopBarrier.hasAuthority {
                stopBarrier = embyReopenStopBarrier.begin(stop: &acknowledgedStop)
            }
            priorStop = nil
        }
        playbackLog.notice("seek: remote stream re-open targetMs=\(offsetMs, privacy: .public) bitrateKbps=\(bitrateKbps, privacy: .public)")
        recordPlaybackDiagnostic("playback.remote_reopen", fields: [
            "target": .millisecondsBucket(offsetMs),
            "quality": .label(StreamingQuality.label(kbps: bitrateKbps)),
            "detached_prior_item": .bool(true),
            "deferred_prior_session_stop": .bool(priorStop != nil),
        ])
        restartInFlightGeneration = generation
        lastRestartUptime = ProcessInfo.processInfo.systemUptime
        playbackTask = Task { @MainActor [weak self] in
            // Even a cancelled intermediate waiter must join its predecessor so the chain
            // includes rejected-result cleanup before a newer transaction negotiates.
            await predecessor?.value
            guard let self else { return }
            defer { self.endRestartInFlight(generation: generation) }
            do {
                guard RemoteStreamLifecyclePolicy.acceptsReopenResult(
                    capturedGeneration: generation, currentGeneration: self.playbackGeneration,
                    isCancelled: Task.isCancelled) else { return }
                // Predecessor cleanup may have replaced the captured old ticket with a
                // newer failed stop. Current authority always wins; observation is not retry.
                let currentStopBarrier = session.backend == .emby
                    ? (self.embyReopenStopBarrier.currentTicket ?? stopBarrier) : stopBarrier
                if let currentStopBarrier {
                    let acknowledged = await currentStopBarrier.value
                    guard RemoteStreamLifecyclePolicy.acceptsReopenResult(
                        capturedGeneration: generation, currentGeneration: self.playbackGeneration,
                        isCancelled: Task.isCancelled) else { return }
                    self.recordPlaybackDiagnostic("playback.remote_reopen_stop", fields: [
                        "acknowledged": .bool(acknowledged),
                    ])
                    guard acknowledged else {
                        throw PlaybackFailure(code: .priorSessionStopUnconfirmed)
                    }
                }
                let request = RemoteStreamReopenRequest(offsetMs: offsetMs,
                                                        bitrateKbps: bitrateKbps,
                                                        videoTranscodeApproved: videoTranscodeApprovedForCurrentItem,
                                                        preferVideoCopyHLS: preferEmbyVideoCopyHLS,
                                                        audioStreamIndex: effectiveRemoteAudioStreamIndex(),
                                                        subtitleStreamIndex: effectiveRemoteSubtitleStreamIndex())
                let reopened = try await remoteStreamReopener(request)
                guard RemoteStreamLifecyclePolicy.acceptsReopenResult(
                    capturedGeneration: generation,
                    currentGeneration: self.playbackGeneration,
                    isCancelled: Task.isCancelled) else {
                    await self.stopRejectedRemoteStream(reopened, backend: session.backend)
                    return
                }
                let nextPlayMethod = reopened.playMethod ?? self.remotePlayMethod
                guard let playableURL = await self.playableRemoteStreamURL(reopened.url,
                                                                           headers: reopened.headers,
                                                                           resumeOffsetMs: offsetMs,
                                                                           playMethod: nextPlayMethod,
                                                                           generation: generation,
                                                                           sourceMetadata: reopened.sourceMetadata,
                                                                           transcodeReasons: reopened.transcodeReasons),
                      RemoteStreamLifecyclePolicy.acceptsReopenResult(
                          capturedGeneration: generation,
                          currentGeneration: self.playbackGeneration,
                          isCancelled: Task.isCancelled) else {
                    await self.stopRejectedRemoteStream(reopened, backend: session.backend)
                    return
                }
                self.remoteHTTPHeaders = reopened.headers
                self.remotePlaySessionId = reopened.playSessionId
                if var progressSession = self.mediaBrowserProgressSession {
                    if let playSessionId = reopened.playSessionId {
                        progressSession.playSessionID = playSessionId
                    }
                    if let mediaSourceId = reopened.mediaSourceId {
                        progressSession.mediaSourceID = mediaSourceId
                    }
                    if let nextPlayMethod {
                        progressSession.playMethod = nextPlayMethod
                    }
                    self.mediaBrowserProgressSession = progressSession
                }
                if let sourceMetadata = reopened.sourceMetadata {
                    self.remoteSourceMetadata = sourceMetadata
                }
                if let playMethod = reopened.playMethod {
                    self.remotePlayMethod = playMethod
                }
                if let transcodeReasons = reopened.transcodeReasons {
                    self.remoteTranscodeReasons = transcodeReasons
                }
                self.onStopRemoteSession = reopened.onStop
                self.mediaBrowserSession?.onStopAndWait = reopened.onStopAndWait
                self.mediaBrowserSession?.onStopAcknowledged = reopened.onStopAcknowledged
                self.didStopRemoteSession = false
                self.preferShortRemoteHLSBufferForNextLoad = preferShortRemoteHLSBuffer
                let priorStopDecision = RemoteStreamLifecyclePolicy.priorSessionStopDecision(
                    priorPlaySessionID: priorPlaySessionId,
                    reopenedPlaySessionID: reopened.playSessionId)
                // Free the server before it converts the new position. With both conversions running,
                // Jellyfin took over twice as long to send the first segment (#683). A request for the
                // old stream that is still on its way can restart the old conversion, so the delayed
                // stop below stays.
                if case .deferStop = priorStopDecision { priorStop?() }
                self.loadRemoteStream(playableURL, headers: reopened.headers, resumeOffsetMs: offsetMs)
                switch priorStopDecision {
                case .skip(let reason):
                    self.recordPlaybackDiagnostic("playback.remote_stop_skipped", fields: [
                        "reason": .label(reason),
                    ])
                case .deferStop(let reason):
                    self.scheduleDeferredRemoteSessionStop(priorStop,
                                                           reason: reason,
                                                           delaySeconds: 2.0)
                }
            } catch {
                // The predecessor owns cleanup even if a newer reopen cancelled its waiter.
                if let rejected = error as? EmbyBrowseService.UnconfirmedRejectedSession {
                    self.embyReopenStopBarrier.retainFailedStop(rejected.retryStop)
                    if self.offlinePlaybackClosed {
                        _ = await self.embyReopenStopBarrier.beginFinalStop()?.value
                    }
                }
                guard RemoteStreamLifecyclePolicy.acceptsReopenResult(
                    capturedGeneration: generation,
                    currentGeneration: self.playbackGeneration,
                    isCancelled: Task.isCancelled) else { return }
                self.recordPlaybackDiagnostic("playback.remote_reopen_failed", fields: [
                    "error": .error(error),
                    "target": .millisecondsBucket(offsetMs),
                ])
                NSLog("PlaybackController: remote stream reopen failed (%@)", Self.safeErrorSummary(error))
                if self.undoFailedUpshift(PlaybackFailure.classify(error)) { return }
                self.surfaceFailure(error)
            }
        }
        if session.backend == .emby { embyReopenTransactionTail = playbackTask }
    }

    func stopRejectedRemoteStream(_ reopened: RemoteStreamOpenResult, backend: MediaBackendID) async {
        if backend == .emby, let stop = reopened.onStopAcknowledged {
            var owned: (() async -> Bool)? = stop
            let barrier = embyReopenStopBarrier.begin(stop: &owned)
            _ = await barrier.value
        } else {
            await reopened.stopAndWaitIgnoringCancellation()
        }
    }

    func scheduleDeferredRemoteSessionStop(_ stop: (() -> Void)?,
                                                   reason: String,
                                                   delaySeconds: TimeInterval) {
        guard let stop else { return }
        recordPlaybackDiagnostic("playback.remote_stop_deferred", fields: [
            "reason": .label(reason),
            "delay_seconds": .double(delaySeconds),
        ])
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delaySeconds))
            stop()
        }
    }

    func beginFinalTargetRebuild(_ target: FinalTargetRebuildPolicy.Target) {
        let targetMs = target.offsetMs
        switch finalTargetRebuildPolicy.beginRebuild(target, now: ProcessInfo.processInfo.systemUptime) {
        case .start(let generation, let offsetMs):
            lastPrimedOffsetMs = offsetMs
            // Hold the scrubber on the Plex rebuild target across the restart (GH #110).
            setSeeking(true, targetMs: offsetMs)
            plexSeekHoldGeneration = seekHold.generation
            stampPlaybackTarget(offsetMs, cause: .plexRebuildTarget)
            recordPlaybackDiagnostic("playback.seek_rebuild_start", fields: [
                "target": .millisecondsBucket(offsetMs),
                "generation": .int(generation),
            ])
            removeObservers()
            beginStreaming(resumeOffsetMsOverride: offsetMs,
                           finalTargetRebuildGeneration: generation)
        case .alreadyRebuilding:
            recordPlaybackDiagnostic("playback.seek_rebuild_deferred", fields: [
                "reason": .label("already_rebuilding"),
                "target": .millisecondsBucket(targetMs),
            ])
            break
        case .deferred(let remaining):
            recordPlaybackDiagnostic("playback.seek_rebuild_deferred", fields: [
                "reason": .label("cooldown"),
                "remaining_seconds": .double(remaining),
                "target": .millisecondsBucket(targetMs),
            ])
            finalTargetSettleTask?.cancel()
            let observedPlaybackGeneration = playbackGeneration
            finalTargetSettleGeneration = observedPlaybackGeneration
            finalTargetSettleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(remaining))
                guard let self,
                      self.isCurrentPlaybackLifecycle(observedPlaybackGeneration) else { return }
                guard let target = self.finalTargetRebuildPolicy.consumePendingTarget() else {
                    // Cooldown elapsed but nothing left to rebuild — release the hold so the
                    // label doesn't freeze (GH #110).
                    self.setSeeking(false); return
                }
                self.finalTargetSettleTask = nil
                self.beginFinalTargetRebuild(target)
            }
            updateTransportStatus()                             // The wait shows as buffering.
        case .escalate:
            recordPlaybackDiagnostic("playback.seek_rebuild_escalated", fields: [
                "target": .millisecondsBucket(targetMs),
            ])
            surfaceFailure(PlaybackFailure(code: .restartLimitReached))
        }
    }

    func cancelPendingFinalTargetRebuild() {
        guard let task = finalTargetSettleTask else { return }
        task.cancel()
        finalTargetSettleTask = nil
        updateTransportStatus()
    }

}
