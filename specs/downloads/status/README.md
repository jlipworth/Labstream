# DownloadsStatus: speeds, progress bytes, stalls and row phase

`DownloadsStatus.tla` (with helper `DownloadsStatusPhase.tla`) models what the Downloads screen reports: aggregate speed, per-row speed, displayed bytes, forward-only stall detection/restarts, and row phase/caption across sleep/wake, pause/resume, staggered callbacks, stalls, and process death.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/status
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelStatusTests
```

## Checking the Downloads controls against Swift

`DownloadsFormalModelStatusTests.presentationMatchesModel` exercises the Swift policies and
`OfflineLibrarySnapshotBuilder`. The model checker compares two finite input grids with the
operators used by the live-status and admission models.

| Grid | Inputs | Checked result |
|---|---|---|
| Phase (13,824) | 9 lifecycles, zero bytes, completed progress, active work, 3 resume modes or none, backend availability, 4 prep states, 3 prep progress classes, queue title | Phase and active-work flag |
| Queue (1,296) | Lifecycle, admission intent, Pause All, row exemption, retry overlay, completed progress, optional paused or active companion | Stored status, waiting flag and reason, ordered row actions and bulk action |

Each observation is one TLC initial state. Missing inputs and conflicting results fail the
coverage check. The grid deliberately includes contradictory signals to test precedence.
The Swift test also checks numeric representatives and the action's attempt identity.
The time-dependent speed checks use the same phase operator without live server-prep signals.

The runner caches `DownloadsPresentationTable.tla` under `build/tla/generated/`. After reviewing
an intentional change to the inputs or Swift results, update only the digest and rerun TLC.

```sh
LABSTREAM_WRITE_PRESENTATION_TABLE=1 swift test --package-path PMSKit --no-parallel \
    --filter DownloadsFormalModelStatusTests.presentationMatchesModel
scripts/check-tla-specs.sh specs/downloads/status/DownloadsPresentationCheck.tla
```

The three `PresentationCheck-Mutant-*` cases drop the ready state, pass raw storage status to
the toolbar, or ignore the pause gate. Each must disagree with Swift. The separate
[admission checks](../admission/README.md) ask whether reachable controls meet the intended
behavior, including [#610](https://github.com/jlipworth/Labstream/issues/610).

## What is modelled

- **Swift coverage:** `DownloadAggregateRateEstimator`, `OfflineDownloadAggregateStats`, `DownloadRateEstimator`, `DownloadWatchdogPolicy`, `DownloadStallRecoveryPolicy`, `DownloadForwardOnlyStallTracker`, `DownloadLiveRangeProgressPolicy`, `DownloadRowStatusCaptionPolicy`, `DownloadProgressDisplay`, `OfflineSidebarStatusPolicy`, `DownloadHealthSnapshotPolicy`, and `DownloadLifecycleReducer`.
- **Timing assumptions:** A1 (post-wake catch-up within 4 s; lifted by `LateCatchUp`), A2 (refresh between callbacks doesn't zero a flowing rate), A3 (scheduled refresh runs before next tap), A4 (flowing row calls back within 3.5 s; lifted by `SlowRows`).
- **Bounds:** 1–2 rows, byte counters `0..2`, restart cap 2, bounded `EnvBudget` over pause/resume/stall/sleep/crash/backend faults.

## Published values

`PublishedBytesAgree` checks the effective media count at refresh against the record, active
live bytes and eligible resume watermark. The aggregate also includes side assets and inactive
rows. `Current-Mixed` gives one static row a side asset. For paused and queued rows the blob
cases assume positive evidence for the current attempt, path and artifact generation. A
downloading row can use the watermark without that lookup. `DownloadRowIOPerformanceTests`
covers the actual asynchronous lookup, replacement and invalidation.

`PublishedBytesMonotone` compares successive publications during a continuous transfer.
A pause, relaunch or change of the underlying file needs a different comparison.
The [range restart checks](../range-train/README.md#a-changed-resource)
cover discarding a prior file’s optimistic bytes after the server changes its validator.

`RowSampleVisible` requires a speed when the row has a baseline, new bytes and no suppression.
`FlowShowsRowRate` rejects an indefinitely blank row during sustained flow. These checks use
speed categories. `DownloadsFormalModelStatusTests` exercises numeric estimator behavior and
`OfflineLibrarySnapshotBuilderTests` checks the published totals with real byte counts.

## Key properties

- **Safety & action:** `NoPartialSum` (#379), `NoUnsharedWindow` (#379), `NoInflatedAggregate` (#224), `NoInflatedRowRate` (#224), `AggregateMatchesBatch`, `NoSpuriousReset` (#416), `PhaseNoGhostWork`, `PhaseNeverIdleWhileTaskRuns`, `PhaseBackendHonest`, `SidebarHonest`, `HealthHonest`, `WaitingReadsAsWaiting` (pu-33), `StallRestartsCapped` (#497), `NoRestartOfMovingStream` (#501), `ResumedBytesHonest` & `PublishedSampleMonotone` (#502), `BytesMonotone`, `RelaunchKeepsBytes` (S3).
- **Liveness:** `UpdatingResolves` (S1, S5), `SpeedSettlesAfterStall` (S2), `ForwardStallGetsVerdict` (S5), `SilenceStopsRefreshes` (#488), `EventuallyStable` (S6).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/status`.

- Fixed & regression-pinned via `Current-*` / `Faithful-*`: S1 (silent members count as zero), S2/#488 (watchdog/rate expiry without runaway polling), S5/#497 (stall cap fails row, high-water reset), S8/#501 (stall recheck/commit before cancel), #502 (latched resumed-task rebase), B09, pu-33.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-S3-RelaunchDip*`: unpersisted live bytes dip on relaunch back to the last persisted index snapshot.
  - `Finding-S4-LateCallbackInflatesRow`: a delayed post-wake callback outside the grace window inflates a row's rate.
  - `Finding-S6-SlowMemberFlapsSpeed`: a slow-callback member (> 3.5 s) causes published speeds to flap.
  - `Finding-S7-LateBacklogInflates*`: catch-up bytes arriving past the 4 s post-wake window inflate row/aggregate speed.

## Scope limits

- System clock changes are not modelled: every timer runs on a clock they cannot move (#510). `DownloadClockChangeTests` covers clock changes, sleep and relaunch in Swift.
- Time and estimator arithmetic are abstracted to stages (exact rate math is covered in `DownloadsFormalModelStatusTests`); `BytesMonotone` allows dropping optimistic bytes when leaving `downloading`.
