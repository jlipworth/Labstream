# proxy: the loopback HLS proxy's listener, handlers and upstream

`PlaybackProxy.tla` models the PMSKit loopback HLS proxy: `MediaSessionProxy`, `LoopbackOrigin` (`NWListener` on a serial queue), per-connection handler tasks, and `UpstreamConnection` / `SessionBox` socket rotation. Does not extend `../base`; the controller's `remoteHLSProxy` slot lives in [`../restart`](../restart/README.md).

```sh
scripts/check-tla-specs.sh specs/playback/proxy
scripts/check-tla-specs.sh --deep specs/playback/proxy    # adds Deep-Reopen
```

## What is modelled

- **Swift coverage:** `PMSKit/Sources/PMSKit/MediaSession/{MediaSessionProxy,LoopbackOrigin,UpstreamConnection}.swift`, `SeekRestartBudget.swift` (`RotateBudget`), and `PlaybackController.swift` stand-up cancellation/recheck (`CallerCancels`, `CallerRechecks`).
- **Caller modes:** `Current-Controller` (single-use proxy per stand-up, as in `PlaybackController`), `Current-Reopen` (API caller stopping and reopening one proxy), and two overlapping API callers (`Controllers = {c1, c2}`).
- **Key switches:** `StopChecksGeneration`, `ReopenStopsPrior`, `RotateFenced` (`adada9d3`), `RotateCAS`, plus proposed fixes `FixCancelHandlers` and `FixInvalidateOnStop`.

## Key properties

- **Safety:** `TeardownNotLost`, `NoFetchAfterStop`, `NoAcceptAfterStop`, `UpstreamSessionReleased`, `SingleReachableListener`, `StaleStopIgnored`, `CancelHitsOwnListener`, `RotateRetiresFailedGeneration`.
- **Liveness (`FairSpec`):** `TeardownCompletes`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/proxy`.

- `Current-*`, `Deep-Reopen`, `Liveness-*`, `Faithful-RotateFenced-off`, `Mutant-*`, `Proposed-*`.
- **Open findings (none reproduced in the app; each has a `Finding-*.cfg`):**
  - `Finding-HandlerOutlivesListener`: accepted handler tasks are untracked and can start upstream fetches after `stop(generation:)` tears down the listener (`Proposed-*` with `FixCancelHandlers` fixes this).
  - `Finding-AcceptAfterStop`: `origin.stop()` queues cancellation asynchronously on the serial queue, so connections can still be accepted after `stop` returns.
  - `Finding-UpstreamSessionNeverInvalidated`: `stop` does not invalidate `SessionBox`'s `URLSession` (`FixInvalidateOnStop`).
  - `Finding-ConcurrentStandUp*`: API-only (never reached by `PlaybackController`); two overlapping `standUpLoopback` callers on one proxy can cancel/leak each other's listeners.

`Witness-RetryAfterRotation` checks that two requests can share a session, one rotates
it, and the other retries on the new session when its old attempt fails.
`Mutant-SilentPeer` drops the assumption that a client sends its request headers or
closes the socket. The head read has no deadline, so `HandlersFinish` depends on that
assumption even when the upstream request and teardown steps are fair.

## Scope limits

- Serial-queue ordering covers proxy-queued `build`/`cancel` blocks; `NWListener` callbacks interleave freely; HTTP framing, playlist rewriting, and post-`.ready` listener failures are unmodelled.
