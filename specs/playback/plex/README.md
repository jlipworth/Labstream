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

## Key properties

- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoZombieItem`, `NoOrphans`, `CleanAfterAckedClose`, `ConsentBoundary`.
- **Liveness.** `RestartSettles` and `CloseCleansUp` require progress. The clock-only runs
  isolate the two-second replacement wait from the detached cleanup request timeout.
  Without that timeout, an unanswered stop can keep Close waiting indefinitely.
- Note: `DetachBeforeStop` and the second half of `GenerationFencing` from `../restart` intentionally do not hold for Plex in-place restarts (stop is sent before detach); `NoZombieItem` is checked instead.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/plex`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-*` (#527, #530, #539), `Mutant-*`, `Proposed-*`.
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - `Finding-LateStopKillsReplacement*` / `Finding-LateStopPilesUp`: a 2 s timed-out or cancelled stop on the reused `sessionID` can kill the replacement or let old and new jobs overlap.
  - `Finding-LateStartOutlivesStop` / `Finding-LateStartPilesUp` / `Finding-WarmStartAddsJob`: an in-flight start arriving after stop or warm startup retry can add/outlive a job.
  - `Finding-ConsentShowsOverRunningJob` / `Finding-CancelledConsentStopKillsApproved`: copy-lane failure consent can surface over a running job or its cancelled stop can hit the approved encode.
  - `Finding-RetryRestopDoesNotFence` / `Finding-StopEndsOnlySome`: conditional on PMS stop semantics and abandoned-stop delivery.

## Scope limits

- Seeks, budgets, pause intent, and loopback proxy are modelled in [`../restart`](../restart/README.md).
