# restart: PlaybackController's restart and cleanup core

`PlaybackRestart.tla` models `PlaybackController`'s generation fencing, active and unwinding `playbackTask`s, seek holds, final-target rebuilds and restart budgets, `failureRetryTask`, loopback proxy ownership, Plex session-expiry one-shot reopens, and `pendingStopTasks`. Backend-specific stop/replace orders live in `../plex`, `../emby`, and `../jellyfin`.

```sh
scripts/check-tla-specs.sh specs/playback/restart
```

## What is modelled

- **Swift coverage:** `PlaybackController`, `PlaybackSessionSource`, `PlaybackPositionModels` (`PlaybackSeekHold`), `SeekRestartBudget`, `FinalTargetRebuildPolicy`, `RemoteStreamLifecyclePolicy`, `AdaptiveBitratePolicy`, and `PlexSessionExpiryReopenPolicy` (PR #565 one-shot reopen + rearm after sustained playback).
- **Cleanup shapes:** parameterized across Plex (shared session ID, `sentTranscodeStop` latch) and MediaBrowser (per-session `didStop` latch, `stopRejectedRemoteStream`).
- **Bounds:** 1 controller, bounded `MaxGeneration`, `RestartBudget`, `AutoRestartBound`, `ExpiryRearms`, and `AbrMaxChanges`; `CloseStaysEnabled` confirms no open state exhausts `MaxGeneration`.

## Key properties

- **Safety & action:** `GenerationFencing`, `SeekIntentSurvivesAttach`, `SeekHoldFencing`, `BoundedRestarts`, `ExpiryReopenOneShot`, `PauseIntent`, `DetachBeforeStop`, `ProxyOwnership` / `ProxyOwnershipOutsideYieldRace`, `NoOrphans` / `NoOrphansOutsideLostAnswer`, `JoinCoversCleanup`, `CloseStaysEnabled`.
- **Liveness (`FairSpec`):** `CloseCleansUp`, `CloseCleansUpOutsideRaceAndLost`, `AbandonedSessionStopped` / `AbandonedSessionStoppedOutsideLost`, `RetryRuns`, `SeekHoldReleased`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/playback/restart`.

- `Current-*`, `Liveness-*`, `Faithful-RetryWedgedByAttach-off` (#526, fixed), `Faithful-RestartAfterFailureSkipsFinalStop-off` (#527, fixed), `Mutant-*`.
- **Open findings (plausible from code review, none reproduced in the app; each has a `Finding-*.cfg`):**
  - `Finding-ProxyAfterCleanup*`: a task cancelled while suspended at `await oldProxy.stop` can install a stale proxy into the slot after cleanup.
  - `Finding-StopNoJoin*`: `stop()` cancels `playbackTask` without joining it, so unwinding work or a late start can reach the server after `waitForPendingStopRequests` returns.
  - `Finding-SeekDroppedByAttach`: a seek recorded during an in-flight restart can be dropped on attach.
  - `Finding-CancelledReopenLosesAnswer*`: a cancelled `reopenRemoteStream` whose request the server already acted on exits via `CancellationError` without sending a stop.
  - `Finding-UnattendedRestartResetsSeekBudget`: an unattended restart resets the seek restart budget.

## Scope limits

- Abstracts backend replacement order to "stop prior, then replace" (backend-specific orders and stop races live in `../plex`, `../emby`, `../jellyfin`; proxy internals in `../proxy`).
