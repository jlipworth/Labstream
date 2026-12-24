# DownloadsSideAssets: optional side-asset caching and repair

`DownloadsSideAssets.tla` models optional download side assets — posters, chapter images, Plex/Emby BIF indices, Jellyfin trickplay playlists/tiles, and external text subtitles — focusing on durability, rate limits, cancellation ordering, asset identity, and delete cleanup.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/side-assets
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelSideAssetsTests
```

## What is modelled

- **Asset pipelines:** `poster` (exempt from Pause), `chapters` / Emby BIF (batched task group), `bif` (Plex BIF via source-metadata refresh), `subs` (external text subtitles), `tiles` (Jellyfin trickplay playlist + tile batch), and `refresh` (shared source-metadata fetch).
- **Lifecycle & triggers:** initial transfer pass, early poster, same-attempt resume, completed-row inventory scans (launch, foreground, backend ready/switch, Resume All), multi-backend hydration (including Pause All gating, #494), source drift & part identity (#503, #504), 3-step promotion (`FinePromotion`), and delete fencing (`ZombieConfirm`).
- **Bounds:** 1–2 rows, selectable asset kinds and environment fault switches per config (`MaxDispatch` 1–3, `MaxConcurrent` 1–3, 1–2 attempts).

## Repair at launch

A missing asset can be durably discoverable (`MissingIsDurablyOwed`) even if no worker ever starts.
`DiscoveryDispatch` observes the new worker and its fetch entry when a source refresh succeeds.
For Plex, `Current-LaunchReorderedPart` follows the saved Part ID through a media reorder.
`Current-LaunchLegacyPart` has no saved ID and `Current-LaunchRemovedPart` has no matching Part.
Both still allow chapter repair, but neither may start subtitle or BIF work by index.
`SideAssetRefreshReviewTests.completedRepairDispatchesOnlyForTheSavedPart` records the HTTP
requests for all three cases with the real manager.

`NeverForgotten` checks each playable row with saved credentials separately. `LaunchSpec` gives
completed rows one launch scan with no later foreground event or process restart. Losing another
backend's credentials cannot excuse skipping a healthy row. One 30-second inventory timeout
can still leave the app idle ([#493](https://github.com/jlipworth/Labstream/issues/493)).
`Proposed-S5-RerunWithinLaunch` checks a bounded retry. `DurableFairSpec` separately assumes
repeated launches, which replenish the per-resource dispatch budget.

## Publication and pause checks

`P7SideAssetOrderingTests` checks a new poster fetch after cancellation, Resume All on a
completed row and the session's finalizer callback after a pause. The last case already
has a finalizer registered, so the callback must unpark the owner before it checks for
a duplicate. `DownloadSideAssetRetryBudgetTests` charges the five allowed dispatches
and checks that a sixth is refused. `SideAssetFetchCoordinatorTests` checks the two
concurrent requests allowed per origin.

[Issue #496](https://github.com/jlipworth/Labstream/issues/496) concerns the transition
from staging to a usable file. `SideAssetRefreshReviewTests.promotionChecksTheSource`
holds the rename and changes the playback position. The store rejects the poster even
though the attempt and Part are unchanged. With no intervening write, the file is published.
Changing the Part correctly prevents publication. The model tracks published files.
A rejected write may leave a reusable staging path, which is outside this check.

## Key properties

- **Liveness:** `NeverForgotten` (`LaunchSpec` and `DurableFairSpec` while `Quiet(r)`), `CachedThisLaunch` (`FairSpec`).
- **Safety & action:** `MissingIsDurablyOwed`, `NoEdgeLost` / `NoEdgeOutsidePass` (S5), `CachedBifIsForChosenPart` (S7), `CachedAssetIsForDownloadedPart` (#503), `ServedAssetInInventory` (#504), `PromotionNotLostToRace` (S8), `RepairWithinRateLimit` (B25), `ControlsApplyInRequestOrder` (B32), `PausedRowNotFetching`, `NoOrphanAfterDelete`, `PayloadsBounded` (#394), `PausedLaunchHydratesNoSideAssetBackend` (#494).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/side-assets`.

- Fixed & regression-pinned via `Current-*` / `Faithful-*`: S1 (cancelled poster owner), S2 (Pause All stranding), S6/#494 (inactive-backend hydration & Pause All gating), S7 (chosen-part Plex BIF), #503 (reordered Plex part identity), #504 (late chapters & empty primary thumb), B25, B32.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-394-*` (#394): task-group chapter/tile payloads can exceed in-memory preparation bounds.
  - `Finding-S3-*`: server outages spend the per-launch retry budget (design limit).
  - `Finding-S4-RefusedResumeUnparks`: a refused resume can leave a paused row unparked.
  - `Finding-S5-*`: a dropped/timed-out/stale completed-row repair pass is not automatically rerun.
  - `Finding-S8-PromotionLostToRowMutation`: a promotion gives up on a concurrent row mutation between snapshot and confirmation.
  - `Finding-st39-*`: crash or attempt replacement during deletion/promotion can leave an orphan side-asset file.

## Scope limits

- Main transfer internals are abstracted; disk space / ENOSPC accounting belongs to `DownloadsStorage`; per-config environment switches isolate unrelated findings so unaffected properties still check cleanly.
