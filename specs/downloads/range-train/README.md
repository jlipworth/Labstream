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
- **Bounds:** 1 static row (`NSeg` = 1–3, `SegBytes` = 1 or 2 for short bodies and mid-append writes, `Depth` = 1–2, `MaxAttempt` = 1–2, `MaxRestarts` = 0–1).

## A changed resource

`DownloadsRangeRestart.tla` checks the link between the train and the Downloads total. One
active attempt sends two closed range requests before either has a validator. The head
appends first. The tail can disagree once, always, or never. Both responses are valid 206s
with strong validators. The model stops at the decision to finalize or fail. It allows one
progress callback to cross a restart and clamps live progress below completion as Swift does.

| Check | Historical counterexample | Current behavior |
|---|---|---|
| `AttemptSettles`, [R5 / #623](https://github.com/jlipworth/Labstream/issues/623) | Appending the same prefix restores the restart allowance. A different validator on each tail can keep the attempt running. | Retain charges when re-fetching that prefix. With a limit of three, the fourth mismatch exhausts the allowance. |
| `PublishedFromCurrentTrain`, [R6 / #624](https://github.com/jlipworth/Labstream/issues/624) | A single restart leaves the previous live count in the next snapshot. | Discard the old watermark and fence pending updates by train epoch. `Mutant-R6-ClearWithoutEpoch` tests the late callback separately. |

`Current-RestartStable`, `Current-RestartOnce` and `Current-RestartChanging` check both
properties. `Faithful-R5-ReplayedHead` and `Faithful-R6-RestartKeepsOldBytes` reproduce the
former failures. The model covers one attempt in one session.

`DownloadRecoveryRaceTests.changedResourceRestart` uses a local URL protocol stub and runs
both a short first response and two simultaneous 64 KiB requests before the first pin.
It checks the bytes sent to finalization, a queued callback before and after replacement
progress, exhaustion and a deliberate Retry. A separate test makes the old prefix
immutable to verify that a failed discard preserves its validator.

## A short first response after relaunch

[Issue #627](https://github.com/jlipworth/Labstream/issues/627) needs two events in order.
Recovery sees an untracked finish queued for disk work, then the validator check rejects
that body. The first segment returned only one of the two bytes requested. The file is
still empty, so a scan for positive partials cannot restore work.

- `Faithful-R7-ShortHeadStranded` reproduces the former violation of `EmptyCheckpointHasWork`. `Current-ShortHead`
  separately checks that the short response cannot advance the checkpoint.
- `Current-RejectedFullHead` checks that a complete response without a validator requests
  a rebuild. `Current-R7-RebuildAtZero` checks the same decision for a rejected short head.
  This check covers restoring work and honoring Pause. It does not bound repeated retries.
- `DownloadRecoveryRaceTests.rejectedAdoptedHeadLeavesWork` uses a real manager and a
  stubbed 206 response. It drops the in-memory task mapping to model redelivery, holds
  range I/O across foreground recovery and checks the outcome with and without an ETag.
- `SeasonPlannerIntegrationTests.rejectedHeadsStopAfterAuthenticatedRebuilds` drives
  Plex metadata refresh and transfer admission with a local transport. It checks three
  replacements and a pause on the fourth rejection, both immediately and after a wait
  for admission. `deferredRebuildRespectsRowAction` checks Pause and Delete during that wait.
  The recovery race tests also cover supersession, a live or pending replacement and a
  background wake with only time left to persist changes.

## Key properties

- **Safety & action:** `AppendsAligned`, `StaleTrainBodyInert`, `QueuedBodyNotSwept` (B03), `HeldBodyNotSweptBeforeManifest` (B22), `ManifestedBodyExists`, `HeldBodyExists`, `FinalizingHasBody`, `CompleteIsWhole`, `CheckpointNeverDiscarded` (B00), `PlannerRespectsDepth`, `PlannerFillsGapsOnly`, `NoStartWhileUserPaused`, `PauseKeepsHeldBodies`, `PauseKeepsFinishedSegment` (R3, fixed), `ReconcileKeepsQueuedBody` / `ReconcileNeverFailsOwnedWork` (R2, fixed).
- **Relaunch during transfer.** `RejectedFinishIsInert` checks that an invalid response adopted at finish changes neither the checkpoint, held bodies nor attempt. `FirstValidatorApplies` allows an aligned head to set the first pin and advance an empty file. `DownloadRecoveryRaceTests.adoptedSegmentChecksValidator` checks six real file and validator outcomes alongside the PMSKit policy tests.
- **Liveness:** `AdmittedEventuallyStable` under `SessionFairness`, `NetworkFairness`, and `ForegroundFairness` (`Mutant-NoForegroundRefresh` checks background-only fairness).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/range-train`.

- `Current-*`, `Deep-*`, `Liveness-*`, `Faithful-*`, `Mutant-*`, `Proposed-*`.
- **Open findings.** The larger train model also checks the following cases.
  - `Finding-R1-StrandedDrain` (`TrainNeverStranded`): a drain triggered by held-body removal can strand the train without refilling until foreground refresh heals it.
  - `Finding-R2-UndeliveredBodyLost` (`ReconcileKeepsUndeliveredBody`): reconcile can fail a row while the daemon still holds a finished, undelivered task for its attempt.
  - `Finding-R4-HeldBodiesStarveHead` (`TrainNeverWedged`, `SegBytes = 2`): held bodies after a mid-append crash can fill `Depth` and starve the gap at the checkpoint.

## Scope limits

- A body adopted at finish carries that restriction through the IO queue. Each run fixes the evidence at apply time. `match`, `missing`, `different` and `noPin` use complete 206 bodies. `shortHead` has a response validator but no saved pin and a short first body. The wider train runs use `match`. The model omits literal validator values and the pin write. `StaticRangeTrainIntegrityPolicyTests` covers the response checks.
- The larger train abstracts retries to `NetworkFairness`. The focused restart model checks the validator-change allowance. Offset mismatch, authentication and resume-blob retry counters remain outside both models. Storage limits and ENOSPC are covered by `DownloadsStorage`. Foreground refresh requires an active main-actor app.
