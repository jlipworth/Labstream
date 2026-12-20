# DownloadsPrepLane: the server-preparation lane

`DownloadsPrepLane.tla` models the multi-row, multi-server preparation lane for Plex optimize and Emby Convert jobs: per-server caps, persisted request order, ungated scanner reattach, and handoff into the static transfer lane.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/prep-lane
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelPrepLaneTests
```

## What is modelled

- **Shipping design constants:** `CapPerServer = TRUE` (per-server prep cap; transfer lanes remain app-wide), `ReattachNeedsRoom = FALSE` (scanner reattaches without waiting for lane room), `HandoffWaitHoldsPrepSlot = FALSE` (finished renders waiting on a transfer slot do not occupy the prep lane), `PersistOrder = TRUE` (persisted request order across relaunch).
- **Actors:** Coordinator (`PumpGrant`), Scanner (`ScannerAttach`, launch scan), Poller (`PollerDrops`, `Handoff`), Server (`JobFinishes`, `SessionLost`, `SessionReturns`), Static lane, User (`UserPause`, `UserResume`), and Process (`Crash`, `Relaunch`, `Recover`).
- **Bounds:** 2 servers, 2–3 rows per server, prep cap 1–2, 1 transfer slot; `RowSymmetry` on safety runs. Liveness configs selectively withhold fairness from blocking servers/transfers (`FairServers`, `FairStatic`).

## Key properties

- **Safety & action:** `SubmittedRowCanAttach`, `GrantRespectsPrepCap`, `SubmittedWithinServerCap` (allows over-cap scanner reattach), `TransfersWithinCap`, `GrantsInPersistedOrder`, `OrderIsKnown`, `RequestsAreWaitingRows`, `PreparingJobsWithinCap` (P1).
- **Liveness:** `NoLimbo`, `ServerIsolation`, `PrepIndependentOfTransfers`, `EveryRowSettles`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/prep-lane`.

- `Current-*`, `Liveness-*`, `Faithful-Q1-off*` (reproduces the 1.8.0 build 1667 cross-server prep limbo bug), and `Mutant-*` (global cap, gated reattach, handoff holding prep slot, in-memory order).
- **Open finding:** `Finding-P1-DetachedJobFreesItsSlot` (low severity) — a prep row whose poller detached frees its admission slot while its server job still runs, allowing the pump to grant another job before the scanner reattaches over cap.

## Scope limits

- Single-row create/poll/retry/cleanup mechanics belong to `DownloadsServerPrep`; pump backoff and Pause All belong to `DownloadsAdmission`; per-pass submission spacing (2/pass) and poll pacing are unmodelled.
