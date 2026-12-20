# DownloadsStatus: speeds, progress bytes, stalls and row phase

`DownloadsStatus.tla` (with helper `DownloadsStatusPhase.tla`) models what the Downloads screen reports: aggregate speed, per-row speed, displayed bytes, forward-only stall detection/restarts, and row phase/caption across sleep/wake, pause/resume, staggered callbacks, stalls, and process death.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/status
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelStatusTests
```

## What is modelled

- **Swift coverage:** `DownloadAggregateRateEstimator`, `OfflineDownloadAggregateStats`, `DownloadRateEstimator`, `DownloadWatchdogPolicy`, `DownloadStallRecoveryPolicy`, `DownloadForwardOnlyStallTracker`, `DownloadLiveRangeProgressPolicy`, `DownloadRowStatusCaptionPolicy`, `DownloadProgressDisplay`, `OfflineSidebarStatusPolicy`, `DownloadHealthSnapshotPolicy`, and `DownloadLifecycleReducer`.
- **Timing assumptions:** A1 (post-wake catch-up within 4 s; lifted by `LateCatchUp`), A2 (refresh between callbacks doesn't zero a flowing rate), A3 (scheduled refresh runs before next tap), A4 (flowing row calls back within 3.5 s; lifted by `SlowRows`).
- **Bounds:** 1–2 rows, byte counters `0..2`, restart cap 2, bounded `EnvBudget` over pause/resume/stall/sleep/crash/backend faults.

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

- Time and estimator arithmetic are abstracted to stages (exact rate math is covered in `DownloadsFormalModelStatusTests`); `BytesMonotone` allows dropping optimistic bytes when leaving `downloading`.
