# jellyfin: the Jellyfin replacement order

`PlaybackJellyfin.tla` models how `PlaybackController` replaces a Jellyfin stream: capturing the prior stop callback and play-session ID, detaching, negotiating, attaching the replacement, and stopping the prior session once with the attach and again after a 2-second sleep (`scheduleDeferredRemoteSessionStop`), skipping both if the server returned the same ID (`RemoteStreamLifecyclePolicy.priorSessionStopDecision`) or a consent request already sent the prior session's stop.

```sh
scripts/check-tla-specs.sh specs/playback/jellyfin
scripts/check-tla-specs.sh --deep specs/playback/jellyfin/Deep-BackToBack.cfg
```

## What is modelled

- **Swift coverage:** `PlaybackController` Jellyfin reopen/retry/consent/failure/stop paths, `DetailPlaybackLauncher`, `PlaybackSessionSource`, `JellyfinPlayback`, `RemoteStreamLifecyclePolicy`, and `MediaBrowserActiveEncodingStopExecutor` / `Policy`.
- **Recent fixes verified:** #530 (restarting from a failure joins `pendingStopTasks`), #539 (Retry and failure-overlay restarts re-send an unconfirmed failure stop once and require acknowledgement before negotiating, else LS-PB-008), `94a9ca4e` (same-ID deferred-stop skip), and #531 (a consent request records the playing session's stop as it hands it over, on its own joined task, a consent request that replaces it waits for that stop, and a failure tracks it so Retry re-sends it if unconfirmed).
- **Bounds:** 1–2 controllers, bounded generations/incarnations, `IdReuse` modes (`never`, `latest`, `live`, `stopped`), `ServerRecreate` enabled.

## Key properties

- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoOrphans`, `ConsentBoundary`, `ConsentWaitsForStop`, `StopsNotRepeated`, `JoinCoversCleanup`.
- **Liveness (`FairSpec`):** `CloseCleansUp`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/jellyfin`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-*` (reproducing #530, #531, #539, and `94a9ca4e`), `Mutant-*`.
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - **Unconditional:** `Finding-ThirdEncoder*` (no transaction tail allows overlapping quick reopens; since #821 the app can cause one itself when a raised Adaptive Bitrate stream fails within about two seconds), `Finding-DeferredStopNotJoined` (deferred stop task is unjoined by `stop()`/`retry()`), and `Finding-StopNoJoin`.
  - **Conditional on server ID reuse / late-stop delivery (#536):** `Finding-DeferredStopUnfenced*`, `Finding-RejectedStopKillsReusedId`, `Finding-RetryAfterTimedOutRejectStop-ReusedId`, `Finding-RetryRestopDoesNotFence-ReusedId`, `Finding-RetryRestopKillsOtherPlayback`, `Finding-BackToBackStaleStop`, and `Finding-SameIdSkipLeavesPrior`.

`Current-ConsentLateStop` allows one user action and no quick reopen. A quality change during the
consent stop whose negotiation then fails is covered only by the Swift test
`retryResendsAnUnconfirmedConsentStop`.

`Witness-Overlap` requires two owned jobs in the deferred cleanup window.
`Mutant-TooFewGenerations` and `Mutant-TooFewIds` check that tight bounds cannot
silently disable the next replacement.

## Scope limits

- Restart core mechanics (seek hold, budgets, pause intent, loopback proxy) belong to [`../restart`](../restart/README.md).
