# DownloadsAdmission: the admission window

`DownloadsAdmission.tla` models how downloads acquire transfer lanes: waiting rows, the admission pump, supervised starts, Pause All / Resume All, foreground reconciliation, and process death. It extends `DownloadsReducer` and transitions lifecycles exclusively via `Reduce`.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/admission/DownloadsAdmission.tla
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelAdmissionTests
```

## What is modelled

- **Actors:** User (`UserPause`, `UserResume`, `PauseAll`, `ResumeAll`, `SetCap`), Coordinator (`Pump`, `BackoffElapsed`), Start supervisor (`StartApply`, `StartSucceeds`, `StartNoWork`, `StartFails`, `Finish`), Transfer (`TransferCompletes`, `TransferFails`), Backend (`OutageBegins`, `OutageEnds`), Crash/Relaunch/Recover, and Foreground reconcile (`ForegroundBegins`, `ForegroundReconciles`, guarded by `DownloadReconcileSnapshotPolicy`).
- **Supported ways past a cap:** runtime cap lowering (`SetCap` leaves running work untouched), Emby Convert source reuse (`ReuseRows`, `waitsForTransferSlot: false`), and async pause-cancel lag (`AsyncCancel`).
- **Bounds:** `liveForward` (cap 1) + `staticFile` (cap `max(1, cap - 1)`) under total `cap`; 2–3 rows, `MaxDeferrals = 1`, `RowSymmetry` on safety runs.

## Key properties

- **Safety & action:** `GrantRespectsObservedOccupancy`, `OccupancyBoundedByHistory`, `DaemonTasksBounded`, `LaneCapRespected` (fixed cap, no reuse), `FirstStartGoesThroughWindow`, `ActiveRowHasOwner`, `NothingGrantedBeforeRecovery`, `QueuePauseHolds`, `ExemptOnlyWhilePaused`, `UserPauseHolds`, `PauseKeepsFirstStart`, `OutageDefersFirstStart`, `RelaunchKeepsUnstartedRow` (#475), `ForegroundKeepsSupervisedStart`.
- **Liveness (`FairSpec`):** `WaitingRowIsServed`, `SupervisedStartEnds`.

## Configs

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/admission`.

- `Current-*` / `Deep-*` / `Liveness-*`: verify fixed-cap, lowered-cap, Emby reuse, and foreground reconcile scenarios.
- `Faithful-*` / `Mutant-*`: reproduce historical fixes (B63, B65, B66, B67, A1/#475, stale foreground snapshot) and injected mutations.

## Scope limits

- Server-preparation lane caps and submission order are modelled in [`DownloadsPrepLane`](../prep-lane/README.md) and `DownloadsServerPrep`; storage caps in `DownloadsStorage`.
- Atomic per-action index writes (no persistence proof timeout/failure), no row deletion/addition mid-run, and foreground reconcile exclusions cover forward-only rows only.
