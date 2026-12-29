# plex: the Plex replacement order

`PlaybackPlex.tla` models how `PlaybackController` replaces a Plex transcode in place. One controller mints a single `sessionID` reused across restarts: send stop (waiting up to 2 s), detach the old item, request the replacement, and attach.

```sh
scripts/check-tla-specs.sh specs/playback/plex
scripts/check-tla-specs.sh --deep specs/playback/plex/Deep-BackToBack.cfg
```

## What is modelled

- **Swift coverage:** `PlaybackController` Plex `beginStreaming`/`startStreaming`/`stopPreviousTranscode`/retry/consent/failure paths, `PlexClient` (cancellation & recovery timeout), and `PlexSessionConfiguration`.
- **Stop judgement:** because Plex stops carry only `sessionID`, each stop records the sequence number of starts sent before it; `StopNeverKillsSuccessor` fails if a stop ends a job started after the stop.
- **Recent fixes verified:** #527 & #530 (failure-overlay restart joins `pendingStopTasks` and sends final stop), #539 (Retry re-sends an unconfirmed failure stop and requires HTTP confirmation, else LS-PB-008).

## Bitrate changes and late stops

`AbrSwitch` takes a decision on an attached capped stream without consuming a user tap.
It shares the stop and restart sequence with a manual change. The restart model covers
the adaptation budget. The Plex checks start at an eligible decision.

- `Finding-AdaptiveStartBeforeStop` reaches [#529](https://github.com/jlipworth/Labstream/issues/529)
  with zero user actions. A replacement request goes out while the session's stop is still
  unanswered after the two-second wait.
- `Proposed-AdaptiveWaits` checks request ordering. `Witness-AdaptiveAfterLateAck` requires
  the same model to reach a replacement attachment once the overdue answer arrives.
  Progress here depends on an eventual response.
- `PlaybackFormalModelFindingsTests` holds the stop response and observes a replacement
  decision for the same session after both a quality change and an adaptive downshift.
  The fixture does not observe server-side encoder lifetime.

## A start that lands after Close

Close repeats its stop while a start is unanswered (#525, `CloseRepeatsStop`).
`Faithful-LateStartOutlivesStop-off` is the old single stop. `Current-LateStartAfterClose` passes,
and `Witness-CloseRepeatsAfterLateStart` shows that it reaches a repeated stop. The model assumes the last
repeat is sent after the start lands. The app allows 30 seconds for that. It also assumes that Close knows of every start on the wire. The
app has to track each request that can create a session: the copy lane's, the limited HDR lane's (#680), the prewarm's and AVPlayer's. The config sets
`StopEndsAllUnderId`, which matches Plex 1.43.6. `scripts/live-probe.sh --fixtures plex-late-start`
checks the order against a real server.

## Key properties

- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoZombieItem`, `NoOrphans`, `CleanAfterAckedClose`, `ConsentBoundary`.
- **Liveness.** `RestartSettles` and `CloseCleansUp` require progress. The clock-only runs
  isolate the two-second replacement wait from the detached cleanup request timeout.
  Without that timeout, an unanswered stop can keep Close waiting indefinitely.
- Note: `DetachBeforeStop` and the second half of `GenerationFencing` from `../restart` intentionally do not hold for Plex in-place restarts (stop is sent before detach); `NoZombieItem` is checked instead.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/plex`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-*` (#525, #527, #530, #539), `Mutant-*`, `Proposed-*`.
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - `Finding-LateStopKillsReplacement*` / `Finding-LateStopPilesUp`: a 2 s timed-out or cancelled stop on the reused `sessionID` can kill the replacement or let old and new jobs overlap.
  - `Finding-LateStartPilesUp` / `Finding-WarmStartAddsJob`: an in-flight start or a warm startup retry can add a job. Plex 1.43.6 did not do this: a second start under the same id replaced the first one's transcoder, and one stop ended it.
  - `Finding-ConsentShowsOverRunningJob` / `Finding-CancelledConsentStopKillsApproved`: copy-lane failure consent can surface over a running job or its cancelled stop can hit the approved encode.
  - `Finding-RetryRestopDoesNotFence` / `Finding-StopEndsOnlySome`: conditional on PMS stop semantics and abandoned-stop delivery.

## Scope limits

- Seeks, budgets, pause intent, and loopback proxy are modelled in [`../restart`](../restart/README.md).
