# restart: PlaybackController's restart and cleanup core

`PlaybackRestart.tla` models `PlaybackController`'s generation fencing, active and unwinding `playbackTask`s, seek holds, final-target rebuilds and restart budgets, `failureRetryTask`, loopback proxy ownership, Plex session-expiry one-shot reopens, and `pendingStopTasks`. Backend-specific stop/replace orders live in `../plex`, `../emby`, and `../jellyfin`.

```sh
scripts/check-tla-specs.sh specs/playback/restart
```

## What is modelled

- **Swift coverage:** `PlaybackController`, `PlaybackSessionSource`, `PlaybackPositionModels` (`PlaybackSeekHold`), `SeekRestartBudget`, `FinalTargetRebuildPolicy`, `RemoteStreamLifecyclePolicy`, `AdaptiveBitratePolicy`, and `PlexSessionExpiryReopenPolicy` (PR #565 one-shot reopen + rearm after sustained playback).
- **Cleanup shapes:** parameterized across Plex (shared session ID, `sentTranscodeStop` latch) and MediaBrowser (per-session `didStop` latch, `stopRejectedRemoteStream`).
- **Bounds:** 1 controller, bounded `MaxGeneration`, `RestartBudget`, `AutoRestartBound`, `ExpiryRearms`, and `AbrMaxChanges`; `CloseStaysEnabled` confirms no open state exhausts `MaxGeneration`.

## Seek holds

The scrubber polls a held target every 500 ms while the UI is active. A landing, a matching
native seek completion, failure or Close can clear it sooner. If none arrives, the first
poll at or after 12 seconds must release the hold. A newer target starts its own timer.
An ordinary Plex quality change preserves the current hold. A MediaBrowser reopen or a
final-target rebuild explicitly arms one.

`Current-SeekDeadline` explores all 24 half-second steps with two user actions. It checks
the deadline, re-arming and release with a fair polling clock. Other runs collapse the
quiet interval into a single tick. Time here represents observed uptime under regular
polling. The model makes no wall-clock promise while the UI is suspended.

A paused or stalled player can report the same position on every poll. The controller
still checks the deadline before the scrub store suppresses an unchanged UI update.
`Mutant-SeekPollOnlyWhilePlaying` strands a hold by tying the poll to playback.
The Swift test `pausedScrubberTickReleasesExpiredHoldWithoutPublishingAnUnchangedPosition`
checks this boundary in the shared window and Cinema clock.

The focused run separates a five-rebuild allowance from four playback generations. Seek
completion IDs have their own bound and never wrap. The tests in `PlaybackPositionModelsTests`
check the Swift timer at 11.9 and 12 seconds. The mutants cover early release, a missing
ceiling, an inherited deadline and an unintended Plex hold.

## Plex session expiry

`Current-SessionExpiry` combines delivery failures with automatic recovery.
`Current-SessionExpiryUser` adds user actions such as pause and Retry. Both permit one
re-arm and check the same three rules.

- `ExpiryAfterPlayback` requires an observed `.playing` for the current load before a Plex
  HTTP 404 or 410 can trigger a silent reopen. A command to play can precede that observation.
  `load()` clears `hasObservedPlayback`, even when the previous item played.
- `ExpiryReopenOneShot` limits silent reopens to one per allowance. The next failure
  surfaces until enough healthy heartbeats have arrived.
- `ExpiryRearmAfterThree` checks that the third healthy heartbeat restores the allowance.
  Each heartbeat reads the player's status separately from the `.playing` observer. A pause
  adds no credit. Existing credit belongs to the controller and survives a pause or load.

The mutants allow a reopen before playback, reuse a spent allowance, or re-arm at the
first tick. `PlexSessionKeepaliveTests.swift` checks the same threshold against the Swift
policy. `Witness-ExpiryRearms` requires a second attachment after spending the restored
allowance. Heartbeats count qualifying callbacks independently of the scrubber clock. The
model assumes a Plex stream with consent resolved when the session-gone failure arrives.

## Key properties

- **Safety & action:** `GenerationFencing`, `SeekIntentSurvivesAttach`, `SeekHoldFencing`, `BoundedRestarts`, the three expiry rules above, `PauseIntent`, `DetachBeforeStop`, `ProxyOwnership` / `ProxyOwnershipOutsideYieldRace`, `NoOrphans` / `NoOrphansOutsideLostAnswer`, `JoinCoversCleanup`, `CloseStaysEnabled`.
- **Liveness (`FairSpec`):** `CloseCleansUp`, `CloseCleansUpOutsideRaceAndLost`, `AbandonedSessionStopped` / `AbandonedSessionStoppedOutsideLost`, `RetryRuns`, `SeekHoldReleased`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/playback/restart`.

- `Current-*`, `Liveness-*`, `Faithful-RetryWedgedByAttach-off` (#526, fixed), `Faithful-RestartAfterFailureSkipsFinalStop-off` (#527, fixed), `Mutant-*`.
- **Open findings (plausible from code review, none reproduced in the app; each has a `Finding-*.cfg`):**
  - `Finding-ProxyEvictsPlayingItem` ([#524](https://github.com/jlipworth/Labstream/issues/524)) follows two restarts. A cancelled task can replace the proxy slot of the attached item. `Proposed-ProxyDoesNotEvict` checks the generation again after stopping the previous proxy.
  - `Finding-ProxyAfterCleanup*`: a task cancelled while suspended at `await oldProxy.stop` can install a stale proxy into the slot after cleanup.
  - `Finding-StopNoJoin*`: `stop()` cancels `playbackTask` without joining it, so unwinding work or a late start can reach the server after `waitForPendingStopRequests` returns.
  - `Finding-SeekDroppedByAttach`: a seek recorded during an in-flight restart can be dropped on attach.
  - `Finding-CancelledReopenLosesAnswer*`: a cancelled `reopenRemoteStream` whose request the server already acted on exits via `CancellationError` without sending a stop.
  - `Finding-UnattendedRestartResetsSeekBudget`: an unattended restart resets the seek restart budget.

`Mutant-NoStop-*` omits the final server stop with proxy races disabled. This tests the
unconditional and scoped abandoned-session properties as well as Close's cleanup obligation.

## Scope limits

- Abstracts backend replacement order to "stop prior, then replace" (backend-specific orders and stop races live in `../plex`, `../emby`, `../jellyfin`; proxy internals in `../proxy`).
