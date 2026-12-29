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
  of row count, unless a Delete spends one of its four reserved writes. The reserve
  is refilled only while no Delete is under way. The proposed cases let a deletion
  preempt a legacy promotion.
- Separate files per row. Abandonment, legacy tombstone import and quarantine import
  are outside this model. `DownloadStoreAttemptStagingTests.removalFollowsTheStoredPathOrder`
  checks which of the two files is removed first across four stable file names.

## Reproducible findings

| TLC case | Store behavior | Simulator check |
| --- | --- | --- |
| [B27](https://github.com/jlipworth/Labstream/issues/392) `Finding-B27-LegacyPromotionWedgesDelete` | When a legacy promotion has lost both bodies, the store refuses local deletion and the reservation for journaled deletion. | `DownloadStoreAttemptStagingTests.missingLegacyBodyDoesNotBlockDelete` |

## Delete on a full volume

`DownloadDeletionReserve` holds space for Delete's writes on a full volume
([#393](https://github.com/jlipworth/Labstream/issues/393), B30). The modeled rows need four. The
app keeps six, because a second server-cleanup entry, or a server job together with a failed queued
step, adds a write the model does not have. Also, a restarted deletion waits for
its own intent before it unlinks ([#479](https://github.com/jlipworth/Labstream/issues/479), C1).

| TLC case | What it shows |
| --- | --- |
| `Liveness-FullVolume` | Delete finishes on a volume that nothing else ever frees, with crashes and failed unlinks. |
| `Current-OneRow`, `Current-TwoRows`, `Current-NoReserve` | The disk index marks a row for deletion before its file goes. A playable row always has its body, also when the reserve is missing. |
| `Faithful-B30-off` | Without the reserve, Delete never finishes. |
| `Faithful-C1-off` | With the reserve used up, a restarted deletion that waits for nothing unlinks the body of a row the disk still calls playable. |
| `Mutant-B30-ReserveTooSmall` | Three writes are not enough for a row with a server job and no file. |
| `Mutant-B30-RetapNeedsFreshWrite` | If each new tap wrote the intent again, no fixed reserve would be enough. |

`DownloadDeleteOnFullVolumeTests` runs the same steps in Swift, on a simulated volume and on a
real full APFS image (Mac only), with a relaunch after each step.
`DownloadStorePersistenceTests.fullVolumeDeleteKeepsTheDiskIndexAndBodyConsistent` covers Delete
and recovery with no reserve left.
