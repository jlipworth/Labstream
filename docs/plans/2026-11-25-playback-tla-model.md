# Playback and session-lifecycle formal models (TLA+)

The [playback architecture](../PLAYBACK-ARCHITECTURE.md#formal-model-tla) describes the
six models, the restart and cleanup rules they check and the limits of the server model.
The [spec guide](../../specs/README.md) covers running the checks. Each module's README
under `specs/playback/` gives its bounds, properties and counterexamples.

## Phase 1 results (2026-11-26)

Playback restart and cleanup (#519) shipped in #547. Independent reviewers compared each
module with the Swift and then reviewed the six together. The second round exposed missing
behaviours around cancellation, timeouts, generation bounds and server responses. Correcting
the models revealed #537–#540.

`emby/Faithful-EmbyOverlap-off` reproduces the [Emby reopen overlap](../evidence/audits/2026-10-04-emby-reopen-session-overlap.md).
`jellyfin/Faithful-JellyfinReusedIdStop-off` shows a late stop ending a replacement.
The [Jellyfin cleanup audit](../evidence/audits/2026-09-17-jellyfin-terminal-cleanup.md)
also found that an accepted HLS request can recreate a job after an acknowledged stop.
The model checks which jobs the client owns and sends stops for. An acknowledgement
does not prove that a server process exited.

### Findings

| Issue | Finding | Kind | Status |
| --- | --- | --- | --- |
| #524 | A restart can install a proxy after cleanup, leaking a listener or leaving playback without an owner | unconditional | open, pinned |
| #525 | A cancelled Plex start can outlive Close and start a transcode after the stop | unconditional | **fixed** for Plex; the two MediaBrowser joins below are open |
| #526 | Retry stops responding after a quality change from the error overlay | unconditional | **fixed** |
| #527 | Close sends no Plex stop after a restart from the error overlay | unconditional | **fixed** |
| #528 | A seek just before a restart's item loads is dropped | unconditional | **fixed** |
| #529 | A Plex stop that arrives late ends the replacement started under the same id | confirmed on PMS 1.43.6 (the pile-up half was not: PMS ends the old job) | **fixed** |
| #530 | A restart from the error overlay skips Retry's pending-stop join | unconditional | **fixed** |
| #531 | A Jellyfin consent request marks a newer session stopped | unconditional | **fixed** |
| #532 | Two quick Jellyfin reopens leave three encoders | unconditional | narrowed by #683 to stops the server has not answered yet, open |
| #533 | Proxy handlers keep fetching after the proxy stops | unconditional | **fixed** |
| #534 | The proxy never invalidates its upstream URLSession | unconditional | **fixed** |
| #535 | A reopen while the consent choice shows leaves it undismissable | needs repro | open, pinned |
| #536 | Server behaviours that decide the conditional findings | checklist | open |
| #537 | A reopen cancelled after the server minted its session leaks it | conditional on PlaybackInfo starting an encoder | open |
| #538 | Unattended restarts reset the seek-rebuild budget | unconditional, low | **fixed** |
| #539 | Retry's stop join gave up at the request timeout | unconditional (Jellyfin), conditional (Plex) | **fixed** |
| #540 | The Plex consent choice can show while the copy job runs | unconditional | open |

### What still needs server evidence

Two cases in #536 depend on how the server handles a reused session id.

- Confirming a second stop may leave the first, timed-out request free to arrive later and
  end a replacement. See `jellyfin/Finding-RetryRestopDoesNotFence-ReusedId`. Plex no longer
  reuses an id (#529).
- A server might apply the first stop but lose its response, then give the id to another
  controller. Retry can then end that other playback. `jellyfin/Finding-RetryRestopKillsOtherPlayback`
  isolates this case. `jellyfin/Deep-BackToBack` excludes it with `CONSTRAINT NoRestop`.

### What #525 leaves open

`stop()` still does not join the cancelled task. On Jellyfin and Emby, the stop of a rejected
reopen result can be sent after `waitForPendingStopRequests` returns, and Jellyfin's repeated stop
two seconds after a reopen is not joined either. Both stops are still sent. Only the final report of a
debug probe can miss them (`{restart,emby,jellyfin}/Finding-StopNoJoin`,
`jellyfin/Finding-DeferredStopNotJoined`).

### Regression tests outside the models

`PlaybackAttemptReportingTests` covers #523. Progress and final stops resume after a failure
and Retry or a seek back from the end. The PMSKit proxy tests cover #533 and #534.
The #526 test uses `advancePlaybackGenerationForTesting` because fixing #530 removed
the public route to the stuck Retry task.

## Remaining phases

The scenarios below are **unconfirmed**. Check them against the Swift before filing findings.

- **SharePlay on visionOS (#521).** Model session, route, launch epoch, attach and leave in
  `WatchTogetherCoordinator`. Check whether a late `playerLaunchEpoch` capture lets a stale
  player attach or prevents the current player from attaching. Check whether leaving during
  `activate()` turns the user's own share into an incoming invite.
- **Audio and Now Playing (#522).** Model both `AudioSessionCoordinator`s, leases, music's
  `suspendedForVideo` and pending queue, video stop, Picture in Picture, sign-out and backend
  changes. Check for an unowned `setActive(false)`, music starting over video after a late
  queue fetch, overlapping switches clearing `isSwitchingBackend` early and video continuing
  after sign-out.

## Verification

- Document the abstraction and bounds. Show each property can fail under a mutation.
  Have an independent reviewer compare the model with the Swift. Confirm findings in both,
  keep a `Finding-*` config and add a `withKnownIssue` test where possible. After a fix,
  keep the failing `Faithful-*-off` case and run the test as a regression.
- Run `scripts/check-tla-specs.sh specs/playback` for playback or select the relevant area.
  Match every config's `expect` entry. Run one check at a time per worktree because the
  default cache is shared. Declare owners with `\* MODELS:` and run `scripts/check-tla-drift.py`.
- Run hermetic PMSKit tests and the app tests for pinned findings. Follow the simulator
  leases and shutdown rules in [CLAUDE.md](../../CLAUDE.md). For documentation changes,
  run the [core checks](../DEVELOPMENT.md#core-validation-commands), including strict
  MkDocs, rendered links, Mermaid and repository hygiene.
