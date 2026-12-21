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

## A changed resource

`DownloadsRangeRestart.tla` checks the link between the train and the Downloads total. One
active attempt sends two closed range requests before either has a validator. The head
appends first. The tail can disagree once, always, or never. Both responses are valid 206s
with strong validators. The model stops at the decision to finalize or fail. It allows one
progress callback to cross a restart and clamps live progress below completion as Swift does.

| Check | Counterexample | Proposed behavior |
|---|---|---|
| `AttemptSettles`, [R5 / #623](https://github.com/jlipworth/Labstream/issues/623) | Appending the same prefix restores the restart allowance. A different validator on each tail can keep the attempt running. | Retain charges when re-fetching that prefix. With a limit of three, the fourth mismatch exhausts the allowance. |
| `PublishedFromCurrentTrain`, [R6 / #624](https://github.com/jlipworth/Labstream/issues/624) | A single restart leaves the previous live count in the next snapshot. | Discard the old watermark and fence pending updates by train epoch. `Mutant-R6-ClearWithoutEpoch` tests the late callback separately. |

`DownloadRecoveryRaceTests.changedResourceRestart` exercises a server returning a short first
range and an inconsistent second response. The app's debug argument
`--vp-probe-range-segment-bytes 65536` also exercises two overlapping requests before the
first pin. After an isolated change, the file handed to finalization must contain only the
new version. This uses a local URL protocol stub. It does not measure server behavior.

## Key properties

- **Safety & action:** `AppendsAligned`, `StaleTrainBodyInert`, `QueuedBodyNotSwept` (B03), `HeldBodyNotSweptBeforeManifest` (B22), `ManifestedBodyExists`, `HeldBodyExists`, `FinalizingHasBody`, `CompleteIsWhole`, `CheckpointNeverDiscarded` (B00), `PlannerRespectsDepth`, `PlannerFillsGapsOnly`, `NoStartWhileUserPaused`, `PauseKeepsHeldBodies`, `PauseKeepsFinishedSegment` (R3, fixed), `ReconcileKeepsQueuedBody` / `ReconcileNeverFailsOwnedWork` (R2, fixed).
- **Relaunch during transfer.** `RejectedFinishIsInert` checks that an invalid response adopted at finish changes neither the checkpoint, held bodies nor attempt. `FirstValidatorApplies` allows an aligned head to set the first pin and advance an empty file. `DownloadRecoveryRaceTests.adoptedSegmentChecksValidator` checks six real file and validator outcomes alongside the PMSKit policy tests.
- **Liveness:** `AdmittedEventuallyStable` under `SessionFairness`, `NetworkFairness`, and `ForegroundFairness` (`Mutant-NoForegroundRefresh` checks background-only fairness).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/range-train`.

- `Current-*`, `Deep-*`, `Liveness-*`, `Faithful-*`, `Mutant-*`, `Proposed-*`.
- **Open findings.** R5 and R6 are described above. The larger train model also checks the following cases.
  - `Finding-R1-StrandedDrain` (`TrainNeverStranded`): a drain triggered by held-body removal can strand the train without refilling until foreground refresh heals it.
  - `Finding-R2-UndeliveredBodyLost` (`ReconcileKeepsUndeliveredBody`): reconcile can fail a row while the daemon still holds a finished, undelivered task for its attempt.
  - `Finding-R4-HeldBodiesStarveHead` (`TrainNeverWedged`, `SegBytes = 2`): held bodies after a mid-append crash can fill `Depth` and starve the gap at the checkpoint.

## Scope limits

- A body adopted at finish carries that restriction through the IO queue. Each run fixes the evidence at apply time (`match`, `missing`, `different` or `noPin` with a response validator). The wider train runs use `match`. The model assumes well-formed, complete 206 bodies and does not track literal validator values or the write of a pin. `StaticRangeTrainIntegrityPolicyTests` covers the response checks.
- The larger train abstracts retries to `NetworkFairness`. The focused restart model checks the validator-change allowance. Offset mismatch, authentication and resume-blob retry counters remain outside both models. Storage limits and ENOSPC are covered by `DownloadsStorage`. Foreground refresh requires an active main-actor app.
