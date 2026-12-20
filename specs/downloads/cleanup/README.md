# DownloadsCleanup: Delete, the cleanup journal and a full volume

`DownloadsCleanup.tla` models deletion from user tap to byte reclamation: the index deletion barrier, the artifact deletion worker, the server-cleanup intent journal and runner, legacy validated-promotion recovery, and full-volume persistence failures.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/cleanup/DownloadsCleanup.tla
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelCleanupTests
```

## What is modelled

- **Swift coverage:** `DownloadManager` delete/finish flow, `DownloadStore` deletion barrier & artifact worker (`executeRowDeletion`, `executeValidatedPromotion`, `recoverPendingArtifactIntents`), `RevisionedPersistenceWriter`, `DownloadCleanupIntentJournal`, `DownloadCleanupIntentRunner`, and `CleanupIntentEligibilityPolicy`.
- **Row kinds:** `complete`, `completeJob`, `prep`, `failedJob`, `finalizing`, and `legacy` (`pendingValidatedPromotionStatus`).
- **Faults:** process `Crash`, `PowerLoss` (drops unsynced journal entries), full volume (`FillDisk`/`FreeDisk`), and rename/unlink/sync I/O failures.
- **Bounds:** 1–2 rows, 1 attempt, up to 2 files and 1 server job per row, artifact queue depth ≤ 2, `Proposed` reserved-capacity units (`ReserveUnits`).

## Key properties

- **Safety:** `NoOrphanFile`, `JobAccountable` (B18), `JobKeptWhileNeeded` (B28, B44), `DeletionIntentDurableBeforeUnlink` (C1), `DurablePlayableHasBody` (C1).
- **Liveness:** `DeleteReclaims` (`DeleteNotWedgedBehindPromotion` / `DeleteReclaimsOnFullVolume`), `DeletedRowJobCancelled`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/cleanup`.

- `Current-*`, `Liveness-*`, `Faithful-B{18,28,44}-off`, `Mutant-*`, and `Proposed-*` (reserved delete capacity + legacy promotion preemption).
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-C1-UnlinkBeforeDurableIntent` (#479): explicit artifact recovery registers a queued row deletion with `preparedRevision = 0`, allowing unlinks before the deletion intent is durable on disk.
  - `Finding-B27-LegacyPromotionWedgesDelete` (#392): a stale legacy `pendingValidatedPromotionStatus` with missing bodies causes Delete and Retry to be refused.
  - `Finding-B30-FullVolumeDelete` (#393): on a completely full volume, Delete cannot commit its deletion intent or reservation and reclaims nothing (needs reserved write capacity + retap snapshot reuse).

## Scope limits

- Single attempt per row (no cross-row shared-path exclusion or retry-by-replacement), no abandonment intents, no legacy tombstone/quarantine import, and full-volume failure models whole-snapshot failure without row-count size scaling.
