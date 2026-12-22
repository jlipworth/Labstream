# Downloads cleanup

Use `DownloadsDeleteSelection.tla` for a stale confirmation or shared file. Use
`DownloadsCleanup.tla` for a pending deletion, failed persistence or server cleanup.

```sh
scripts/check-tla-specs.sh specs/downloads/cleanup
scripts/check-tla-specs.sh specs/downloads/cleanup/DownloadsDeleteSelection.tla
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelCleanupTests
```

## Confirmation and file ownership

The Offline library and Download Options carry the displayed attempt into
`DownloadManager.delete`. The model starts at the confirmation dialog. A second attempt
may replace the first under the same key. Cancel or dismissal clears the pending
selection. A late confirmation for that dialog cannot queue a deletion, even if the
row still has the same owner. Once a matching deletion is queued the store
blocks replacement, leaves other rows' files alone and reserves paths before releasing
the lock for the unlink. Another row can already reference the file or try to adopt it
between selection and unlink.

`DeleteSelection-Current-Confirm` checks cancellation, exact ownership, preservation
of shared files, reclamation after the last reference and eventual completion under
weak fairness of the worker. The late-confirmation mutation reuses a cancelled selection
and must violate `CancelIsFinal`. Six other mutations separately break the attempt check,
the replacement barrier, shared reference check, path reservation, reclamation and
completion. The model uses one stable path, up to two attempts under one key and one
other reference. It assumes successful commits and omits the other row's subsequent
deletion.

The mobile and visionOS fixture tests tap Cancel and check that the row stays actionable.
`P7DownloadRowsTests.staleSheetConfirmationCannotDeleteReplacement` exercises the UI
boundary. `DownloadStorePersistenceTests.deletionRespectsOtherRowsAtTheSamePath` checks
both an existing reference and adoption during a blocked unlink with a real file.

## Persistence and server cleanup

`DownloadsCleanup.tla` follows the index barrier, artifact worker, validated promotion,
server intent journal and cleanup runner. It checks that files and jobs stay accounted
for, needed jobs survive and deletion can reclaim storage and cancel server work.

- One or two rows, one attempt per row, up to two files and one server job per row,
  and an artifact queue of depth two. Rows can be complete, preparing, failed with
  a job, finalizing or awaiting a legacy promotion.
- Crash, power loss that drops unsynced journal entries, full volume and failed
  rename, unlink or sync. Full-volume writes fail for a whole snapshot, independent
  of row count. The proposed cases vary the reserved write capacity and whether a
  deletion can preempt a legacy promotion.
- Separate files per row. Abandonment, legacy tombstone import and quarantine import
  are outside this model. `DownloadStoreAttemptStagingTests.removalFollowsTheStoredPathOrder`
  checks which of the two files is removed first across four stable file names.

## Reproducible findings

| TLC case | Store behavior | Simulator check |
| --- | --- | --- |
| [C1](https://github.com/jlipworth/Labstream/issues/479) `Finding-C1-UnlinkBeforeDurableIntent` | Recovery registers the failed deletion with `preparedRevision = 0`. It can unlink the body while the disk index still describes it as playable. | `DownloadStorePersistenceTests.fullVolumeDeleteKeepsTheDiskIndexAndBodyConsistent(explicitRecovery: true)` |
| [B27](https://github.com/jlipworth/Labstream/issues/392) `Finding-B27-LegacyPromotionWedgesDelete` | When a legacy promotion has lost both bodies, the store refuses local deletion and the reservation for journaled deletion. | `DownloadStoreAttemptStagingTests.missingLegacyBodyDoesNotBlockDelete` |
| [B30](https://github.com/jlipworth/Labstream/issues/393) `Finding-B30-FullVolumeDelete` | A second Delete cannot write the intent on a full volume, so it frees no space. The same deletion completes once writes succeed. | `DownloadStorePersistenceTests.fullVolumeDeleteKeepsTheDiskIndexAndBodyConsistent(explicitRecovery: false)` |

The C1 and B30 tests inject a file-write-out-of-space error at the index writer and
inspect actual file and index contents. They leave the simulator volume intact.
