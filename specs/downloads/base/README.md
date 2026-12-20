# base: the reducer and its conformance check

`DownloadsReducer.tla` models `DownloadLifecycleReducer.reduce` as pure TLA+ operators, verified against the Swift implementation via a generated conformance table rather than manual review.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/base
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelReducerTests
LABSTREAM_WRITE_REDUCER_TABLE=1 swift test --package-path PMSKit --no-parallel \
    --filter DownloadsFormalModelReducerTests        # update SHA-256 after a reducer change
```

## On-demand reducer table

`DownloadsFormalModelReducerTests` renders `DownloadsReducerTable.tla` (~8,300 lines, 1.4 MB) from `DownloadLifecycleReducer.reduce` and compares its SHA-256 against the checked-in `DownloadsReducerTable.sha256`. `scripts/check-tla-specs.sh` materializes `build/tla/generated/DownloadsReducerTable.tla` on demand (and verifies its digest) whenever a run references `DownloadsReducerTable`.

- **States (1,728):** all 9 lifecycles × 192 history combinations (empty, single-field, pairwise, and all-set).
- **Events (126):** every event case and payload except `relaunchObserved` (217,728 state×event checks on default facts).
- **Relaunch grid (63 × 1,280 facts = 80,640 results):** `relaunchObserved` across every lifecycle, `pauseCause`, and `DownloadRowFacts` combination.
- **Equivalence lemmas** (checked in both Swift and TLA+): `RelaunchLocal` (`relaunchObserved` reads/writes only `lifecycle`, `pauseCause`, `lastFailure`, and `admissionIntent`), `EventsIgnoreFacts` (no other event reads `DownloadRowFacts`), and `TableCovers`.

## Configs

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/base`.

- `Reducer-Conformance.cfg`: full table conformance pass.
- `Mutant-*.cfg`: wrong readings of relaunch guards (`DeletionGuardStaticOnly`, `IneligibleSnapshotFailsFinalizing`, `PendingHeadIgnoredWithLiveTask`) — all must violate `TableMatches`.

Modules tracking only a subset of reducer fields check their mapping against the table (see `session/DownloadsSessionRowMap.tla` and `session/DownloadsSessionRowMapCheck.tla`) or via `Projection-<Name>.cfg` (`ProjectionSound`).
