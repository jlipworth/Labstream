# jellyfin: the Jellyfin replacement order

`PlaybackJellyfin.tla` models how `PlaybackController` replaces a Jellyfin stream: capturing the prior stop callback and play-session ID, detaching, negotiating, attaching the replacement, and stopping the prior session once with the attach and again after a 2-second sleep (`scheduleDeferredRemoteSessionStop`), skipping both if the server returned the same ID (`RemoteStreamLifecyclePolicy.priorSessionStopDecision`).

```sh
scripts/check-tla-specs.sh specs/playback/jellyfin
scripts/check-tla-specs.sh --deep specs/playback/jellyfin/Deep-BackToBack.cfg
```

## What is modelled

- **Swift coverage:** `PlaybackController` Jellyfin reopen/retry/consent/failure/stop paths, `DetailPlaybackLauncher`, `PlaybackSessionSource`, `JellyfinPlayback`, `RemoteStreamLifecyclePolicy`, and `MediaBrowserActiveEncodingStopExecutor` / `Policy`.
- **Recent fixes verified:** #530 (restarting from a failure joins `pendingStopTasks`), #539 (Retry and failure-overlay restarts re-send an unconfirmed failure stop once and require acknowledgement before negotiating, else LS-PB-008), and `94a9ca4e` (same-ID deferred-stop skip).
- **Bounds:** 1–2 controllers, bounded generations/incarnations, `IdReuse` modes (`never`, `latest`, `live`, `stopped`), `ServerRecreate` enabled.

## Key properties

- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoOrphans`, `ConsentBoundary`, `JoinCoversCleanup`.
- **Liveness (`FairSpec`):** `CloseCleansUp`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/jellyfin`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-*` (reproducing #530, #539, and `94a9ca4e`), `Mutant-*`.
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - **Unconditional:** `Finding-ConsentClobbersDidStop*` (`requestVideoTranscodeConsent` unconditionally sets `session.didStop = true` after await), `Finding-ThirdEncoder*` (no transaction tail allows overlapping quick reopens), `Finding-DeferredStopNotJoined` (deferred stop task is unjoined by `stop()`/`retry()`), and `Finding-StopNoJoin`.
  - **Conditional on server ID reuse / late-stop delivery (#536):** `Finding-DeferredStopUnfenced*`, `Finding-RejectedStopKillsReusedId`, `Finding-RetryAfterTimedOutRejectStop-ReusedId`, `Finding-RetryRestopDoesNotFence-ReusedId`, `Finding-RetryRestopKillsOtherPlayback`, `Finding-BackToBackStaleStop`, and `Finding-SameIdSkipLeavesPrior`.

`Witness-Overlap` requires two owned jobs in the deferred cleanup window.
`Mutant-TooFewGenerations` and `Mutant-TooFewIds` check that tight bounds cannot
silently disable the next replacement.

## Scope limits

- Restart core mechanics (seek hold, budgets, pause intent, loopback proxy) belong to [`../restart`](../restart/README.md).
