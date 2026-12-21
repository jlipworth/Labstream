# DownloadsRangeTrain: static-range segment train

`DownloadsRangeTrain.tla` models the static-range download lane: parallel segment tasks, out-of-order finished bodies held on disk under a durable manifest, in-order working-file assembly, orphan sweeps, mid-append crash recovery, and stale-row self-healing. It extends `DownloadsReducer` and transitions lifecycles via `Reduce`.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/range-train/DownloadsRangeTrain.tla
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh --deep-only specs/downloads/range-train
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelRangeTrainTests
```

## What is modelled

- **Swift coverage:** `StaticRangeSegmentQueuePolicy`, `StaticRangeSegmentAssemblyPolicy`, `StaticRangeFinishedBodyPolicy`, `StaticRangeTrainIntegrityPolicy`, `StaticRangeReattachPolicy`, `DownloadReconcileLiveWorkPolicy`, `DownloadRetryPolicy`, and `BackgroundDownloadSession` range/reattach/sweep paths.
- **Three-stage stash/claim protection:** `tmp/` stash claimed by queued apply (B03), durable held file claimed before manifest commit (B22), and durable manifest referenced by the row.
- **Bounds:** 1 static row (`NSeg` = 2–3, `SegBytes` = 1 or 2 for mid-append partial writes, `Depth` = 2, `MaxAttempt` = 1–2, `MaxRestarts` = 0–1).

## Key properties

- **Safety & action:** `AppendsAligned`, `StaleTrainBodyInert`, `QueuedBodyNotSwept` (B03), `HeldBodyNotSweptBeforeManifest` (B22), `ManifestedBodyExists`, `HeldBodyExists`, `FinalizingHasBody`, `CompleteIsWhole`, `CheckpointNeverDiscarded` (B00), `PlannerRespectsDepth`, `PlannerFillsGapsOnly`, `NoStartWhileUserPaused`, `PauseKeepsHeldBodies`, `PauseKeepsFinishedSegment` (R3, fixed), `ReconcileKeepsQueuedBody` / `ReconcileNeverFailsOwnedWork` (R2, fixed).
- **Relaunch during transfer.** `RejectedFinishIsInert` checks that an invalid response adopted at finish changes neither the checkpoint, held bodies nor attempt. `FirstValidatorApplies` allows an aligned head to set the first pin and advance an empty file. `DownloadRecoveryRaceTests.adoptedSegmentChecksValidator` checks six real file and validator outcomes alongside the PMSKit policy tests.
- **Liveness:** `AdmittedEventuallyStable` under `SessionFairness`, `NetworkFairness`, and `ForegroundFairness` (`Mutant-NoForegroundRefresh` checks background-only fairness).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/range-train`.

- `Current-*`, `Deep-*`, `Liveness-*`, `Faithful-*`, `Mutant-*`, `Proposed-*`.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-R1-StrandedDrain` (`TrainNeverStranded`): a drain triggered by held-body removal can strand the train without refilling until foreground refresh heals it.
  - `Finding-R2-UndeliveredBodyLost` (`ReconcileKeepsUndeliveredBody`): reconcile can fail a row while the daemon still holds a finished, undelivered task for its attempt.
  - `Finding-R4-HeldBodiesStarveHead` (`TrainNeverWedged`, `SegBytes = 2`): held bodies after a mid-append crash can fill `Depth` and starve the gap at the checkpoint.

## Scope limits

- A body adopted at finish carries that restriction through the IO queue. Each run fixes the evidence at apply time (`match`, `missing`, `different` or `noPin` with a response validator). The wider train runs use `match`. The model assumes well-formed, complete 206 bodies and does not track literal validator values or the write of a pin. `StaticRangeTrainIntegrityPolicyTests` covers the response checks.
- Retry budgets are abstracted to `NetworkFairness`; whole-file storage cap/ENOSPC accounting belongs to `DownloadsStorage`; foreground refresh requires an active main-actor app.
