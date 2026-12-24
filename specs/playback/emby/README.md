# emby: the Emby replacement order

`PlaybackEmby.tla` models how `PlaybackController` replaces an Emby stream using `EmbyReopenStopBarrier`: detaching the old item, joining any prior reopen, waiting for the exact-session stop acknowledgement before negotiating, and failing with `priorSessionStopUnconfirmed` (LS-PB-008) while retaining the stop for Retry when unconfirmed.

```sh
scripts/check-tla-specs.sh specs/playback/emby
scripts/check-tla-specs.sh --deep specs/playback/emby/Deep-BackToBack.cfg
```

## What is modelled

- **Swift coverage:** `PlaybackController` Emby reopen/retry/consent/failure/stop paths, `EmbyReopenStopBarrier`, `DetailPlaybackLauncher`, `PlaybackSessionSource`, `EmbyPlayback`, `RemoteStreamLifecyclePolicy`, and `MediaBrowserActiveEncodingStopExecutor` / `MediaBrowserActiveEncodingStopPolicy`.
- **Key mechanics:** transaction tail (`predecessor?.value`), single-stop barrier authority and retained failed-stop retry (`EmbyReopenStopBarrier`), rejected-result and `InvalidSource` cleanup ownership, consent stop barriers, and server-recreated jobs (#421).
- **Bounds:** 1–2 controllers, bounded generations/incarnations, `IdReuse` modes (`never`, `live`, `stopped`).

## Key properties

- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoOrphans`, `BarrierPreconditions`, `ConsentBoundary`, `JoinCoversCleanup`.
- **Liveness (`FairSpec`):** `CloseCleansUp`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/emby`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-EmbyOverlap-off` (2026-10-04 overlap), and `Mutant-NoTransactionTail*` (shows the barrier's preconditions depend on the transaction tail).
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - `Finding-StopNoJoin`: `stop()` does not join the cancelled task, so rejected-session cleanup can fire after `waitForPendingStopRequests` returns.
  - `Finding-AcknowledgedJobSurvives`: conditional — if Emby acknowledges an exact-session DELETE while leaving the encoder running, `OneEncoder` fails.
  - `Finding-LateStopKillsReusedId` / `Finding-BackToBackStaleStop`: conditional on server ID reuse + late stop delivery.
  - `Finding-AbandonedNegotiateOrphans`: conditional — a cancelled PlaybackInfo request that the server still acts on can orphan an encoder.

`Witness-AttachAfterBarrier` requires a successful stop ticket followed by attachment
of a different job. `Mutant-TooFewGenerations` checks that the model detects a bound
that blocks a required transition.

## Scope limits

- Restart core mechanics (seek hold, budgets, pause intent, loopback proxy) belong to [`../restart`](../restart/README.md).
