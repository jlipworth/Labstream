# proxy: the loopback HLS proxy's listener, handlers and upstream

`PlaybackProxy.tla` models the PMSKit loopback HLS proxy: `MediaSessionProxy`, `LoopbackOrigin` (`NWListener` on a serial queue), the handler tasks it tracks, and `UpstreamConnection` / `SessionBox` socket rotation. Does not extend `../base`; the controller's `remoteHLSProxy` slot lives in [`../restart`](../restart/README.md).

```sh
scripts/check-tla-specs.sh specs/playback/proxy
scripts/check-tla-specs.sh --deep specs/playback/proxy    # adds Deep-Reopen
```

## What is modelled

- **Swift coverage:** `PMSKit/Sources/PMSKit/MediaSession/{MediaSessionProxy,LoopbackOrigin,UpstreamConnection}.swift`, `SeekRestartBudget.swift` (`RotateBudget`), and `PlaybackController.swift` stand-up cancellation/recheck (`CallerCancels`, `CallerRechecks`).
- **Caller modes:** `Current-Controller` (single-use proxy per stand-up, as in `PlaybackController`), `Current-Reopen` (API caller stopping and reopening one proxy), and `Current-ConcurrentStandUp` (two overlapping API callers, `Controllers = {c1, c2}`).
- **Key switches:** `StopChecksGeneration`, `ReopenStopsPrior`, `RotateFenced` (`adada9d3`), `RotateCAS`, and the shipped fixes `FixCancelHandlers` ([#533](https://github.com/jlipworth/Labstream/issues/533)), `FixInvalidateOnStop` ([#534](https://github.com/jlipworth/Labstream/issues/534)) and `FixOwnPerOpen` (each open has its own origin and `SessionBox`; off, all opens share one).

## Key properties

- **Safety:** `TeardownNotLost`, `NoFetchAfterStop`, `NoAcceptAfterStop`, `UpstreamSessionReleased`, `SingleReachableListener`, `StaleStopIgnored`, `CancelHitsOwnListener`, `RotateRetiresFailedGeneration`.
- **Liveness (`FairSpec`):** `TeardownCompletes`.

## Configs & findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/proxy`.

- `Current-*`, `Deep-Reopen`, `Liveness-*`, `Faithful-RotateFenced-off`, `Mutant-*`. There are no open findings.
- **Fixed findings, each kept with its fix turned off:**
  - `Faithful-HandlerOutlivesListener-off` (#533): handler tasks were untracked and could start upstream fetches after `stop(generation:)`.
  - `Faithful-HandlerOutlivesListener-SessionOnly-off`: invalidating a session the opens share does not fix #533. After a re-open the old handler fetches on the new session.
  - `Faithful-AcceptAfterStop-off` (#533): `origin.stop()` only queued the listener cancel, so a connection could still be served after `stop` returned.
  - `Faithful-UpstreamSessionNeverInvalidated-off` (#534): `stop` left the `URLSession` valid.
  - `Faithful-ConcurrentStandUp*-off`: two overlapping `standUpLoopback` callers sharing one origin cancelled or leaked each other's listeners. `PlaybackController` never did this. Now the open that finishes last replaces the other and ends it.

`Faithful-RotateFenced-off` and `Mutant-RotateUnconditional` also turn `FixOwnPerOpen` off. With one
`SessionBox` per open, the connection actor alone already keeps a rotate on the right generation.

`Witness-RetryAfterRotation` checks that two requests can share a session, one rotates
it, and the other retries on the new session when its old attempt fails.
`Mutant-SilentPeer` drops the assumption that a client sends its request headers or
closes the socket. The head read has no deadline, so `HandlersFinish` depends on that
assumption even when the upstream request and teardown steps are fair.

## Scope limits

- Media is passed on as it arrives (#822). `StartBody` is the moment the first bytes reach the player. After
  it a failure cannot be retried, only replace the session for later requests (`BodyEnds`). `PlayerLeaves`
  cancels one handler while the proxy stays open. `BodyBlocks` replaces the session of a body that the
  player does not read and a suspend did not stop. Not modelled: that this can also happen just before
  `StartBody`, and that other requests on the blocked session wait, at most until the 20-second limit. Framing, lengths and holding back a fast server are not
  modelled: `ProxiedStreamTests` and `MediaSessionProxyStreamingTests` cover them.
- `UpstreamSessionReleased` follows the current session of each `SessionBox`. That a rotated-out session drains and is then released, and that each session is released exactly once, is covered by `MediaSessionProxyLifecycleTests`.
- `FetchStart` picks the session and starts the request in one step. In Swift a rotate can land between them. `SessionBox` then refuses the request, and `open` retries it once on the current session.
- Dropping a proxy without `stop` is not modelled. Its `deinit` ends the session.
- Ending a session (`origin.stop()`, then `transport.close()`) is one step. A handler running between the two can still rotate or start a fetch, which `close()` ends before `stop(generation:)` returns.
- Serial-queue ordering covers proxy-queued `build`/`cancel` blocks; `NWListener` callbacks interleave freely; HTTP framing, playlist rewriting, and post-`.ready` listener failures are unmodelled.
