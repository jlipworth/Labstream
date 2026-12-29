# plex: the Plex replacement order

`PlaybackPlex.tla` models how `PlaybackController` replaces a Plex transcode in place. A restart sends the stop (waiting up to 2 s), detaches the old item, requests the replacement under a new `sessionID`, and attaches it. Only the startup-deadline retry keeps the id.

```sh
scripts/check-tla-specs.sh specs/playback/plex
scripts/check-tla-specs.sh --deep specs/playback/plex/Deep-BackToBack.cfg
```

## What is modelled

- **Swift coverage:** `PlaybackController` Plex `beginStreaming`/`startStreaming`/`stopPreviousTranscode`/retry/consent/failure paths, `PlexClient` (cancellation & recovery timeout), and `PlexSessionConfiguration`.
- **Stop judgement:** a Plex stop carries only a `sessionID`. Each stop records the sessions it names and the number of starts sent before it; `StopNeverKillsSuccessor` fails if a stop ends a job started after the stop.
- **Recent fixes verified:** #527 & #530 (failure-overlay restart joins `pendingStopTasks` and sends final stop), #539 (Retry re-sends an unconfirmed failure stop and requires HTTP confirmation, else LS-PB-008), #529 (`FreshIdPerRestart`: a new id for each restart, a stop nothing cancels, and a final stop that also names unconfirmed sessions).
- **Session change before the decision:** `TaskRenews` is its own step. If the decision then fails, the current session never existed, so every stop also names the unconfirmed older ones. `Current-RetryAfterLostStop` checks that Retry starts only once they are all stopped.
- **Simplifications:** a stop's requests, one per session, are a single request here and are answered together. The app stops repeating for a replaced start after 30 seconds, and then Close stops it once; the model always repeats. A quick second restart sends its own stop here and shares the first one's in the app.

## Bitrate changes and late stops

`AbrSwitch` takes a decision on an attached capped stream without consuming a user tap.
It shares the stop and restart sequence with a manual change. The restart model covers
the adaptation budget. The Plex checks start at an eligible decision.

- `Current-LateAck`, `Current-LateFail` and `Current-LateAdaptive` let a stop be slow, lost or
  applied after the client gave up. No stop ends a replacement
  ([#529](https://github.com/jlipworth/Labstream/issues/529)). That one encoder runs is the server
  behavior assumed here, not a result.
- `Faithful-LateStopKillsReplacement*-off` is the old single id, where a late stop ends the
  replacement.
- `PlaybackFormalModelFindingsTests` holds the stop response and checks that the replacement has
  its own session after both a quality change and an adaptive downshift.

## What the server does

Measured on PMS 1.43.6 for [#536](https://github.com/jlipworth/Labstream/issues/536).
`LivePlexRestartProbeTests` repeats the first and third.

- A start ends the client's other transcode, whatever its id (`StartEndsOtherJobs`). The default is
  `FALSE`, so most configs rest on the client's order alone. The late-stop configs need `TRUE`:
  `Mutant-ServerKeepsOldJob` shows two encoders without it.
- PMS applies a stop whose connection the client already closed (`CancelledStopCanLand`).
- A stop ends what runs under its id and nothing else. For an unknown id it answers 404.

## A start that lands after its stop

Close and a failure repeat their stop while a start is unanswered (#525, `CloseRepeatsStop`), including
one that a restart replaced. The repeats name only those sessions, so none can end what Retry starts.

- `Current-LateStartAfterClose` and, with lost stops, `Current-LateStartLostStop` pass. The second
  is a deep config: it takes about 40 minutes.
  `Faithful-LateStartOutlivesStop-off` and `Faithful-FailureRepeatsStop-off` are the old single stop. The two `Witness-*RepeatsAfterLateStart`
  configs show that a repeated stop is what ends a late job.
- The model assumes that the last repeat is sent after the start lands. The app allows 30 seconds.
- It also assumes that the app knows of every start on the wire. The app has to track each request that
  can create a session: the copy lane's, the limited HDR lane's (#680), the
  prewarm's and AVPlayer's.

`scripts/live-probe.sh --fixtures plex-late-start` checks the order against a real server.

## Key properties

- With a new id for each restart, no config shows what Retry's join (#530) and confirmation (#539) still protect except `Current-RetryAfterLostStop`. Their `Faithful-*` and `Mutant-*` configs use the old single id.
- **Safety:** `OneEncoder`, `NoWrongKill`, `StopNeverKillsSuccessor`, `NoZombieItem`, `NoOrphans`, `CleanAfterAckedClose`, `ConsentBoundary`.
- **Liveness.** `RestartSettles` and `CloseCleansUp` require progress. The clock-only runs
  isolate the two-second replacement wait from the detached cleanup request timeout.
  Without that timeout, an unanswered stop can keep Close waiting indefinitely.
- Note: `DetachBeforeStop` and the second half of `GenerationFencing` from `../restart` intentionally do not hold for Plex in-place restarts (stop is sent before detach); `NoZombieItem` is checked instead.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/playback/plex`.

- `Current-*`, `Deep-BackToBack`, `Liveness-*`, `Faithful-*` (#525, #527, #529, #530, #539), `Mutant-*`.
- **Open findings (none reproduced against a live server; each has a `Finding-*.cfg`):**
  - `Finding-LateStartEndsNewJob`: a start that a restart or Retry replaced can arrive last and end the newer job, because a start ends the client's other transcode. Plex does the same for a late decision, which is not modelled.
  - `Finding-LateStartPilesUp` / `Finding-WarmStartAddsJob`: an in-flight start or a warm startup retry can add a job. Plex 1.43.6 did not do this: a later start replaced the earlier transcode.
  - `Finding-ConsentShowsOverRunningJob`: copy-lane failure consent can surface over a running job.

## Scope limits

- Seeks, budgets, pause intent, and loopback proxy are modelled in [`../restart`](../restart/README.md).
