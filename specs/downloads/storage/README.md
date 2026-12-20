# DownloadsStorage: storage accounting, caps and ENOSPC recovery

`DownloadsStorage.tla` models on-disk storage accounting for downloads: cap contributions and reservations, free-space preflights, duplication peak during segment appends, ENOSPC failure and automatic-redrive gating, and storage-audit balance. It transitions lifecycles via `Reduce`.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/storage/DownloadsStorage.tla
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelStorageTests
```

## What is modelled

- **Actors:** User (`Enqueue`, `UserRetry`, `UserPause`, `UserDelete`), Start (`CloneBegin`, `CloneCommit`, `Start` preflight), URLSession daemon (`DaemonWrites`, `DaemonOutOfSpace`, `DaemonFinishes`), Session (`DidFinish`, `AppendHeld`, `HandleOutOfSpace`, `Finalize`, `SideAsset`), Recovery (`AutoRedrive`, two-step `Relaunch`/`Reattach`), and Environment (`ForeignGrows`, `ForeignShrinks`, `BackendFlips`, `Crash`).
- **Policy parity:** `RequiredAdditional`, `Contribution`, `Usage`, `Projection`, `CapRejects`, and `AuditEnumeratedKinds` mirror the Swift policy functions tested in `DownloadsFormalModelStorageTests`.
- **Bounds:** 2–3 rows, `Size = 2`, 1 side-asset byte, disk 6, foreign bytes ≤ 4, cap 3 or Unlimited, headroom 0–1; `TypeOK` enforces `Used <= Disk`.

## Key properties

- **Safety & action:** `CountedOnce` (B24), `RetryCountedOnce` (B24), `CapRefusalJustified` (B24), `CapHonoured` (B24), `PreflightRefusalJustified` (B01/B23), `UnknownStaysUnknown`, `AuditCountsHiddenStaging` (B19), `AuditBalances`, `NoOrphanAfterStartup` (B86), `ParkIsDurable` (B31), `ParkedFailureSaysStorage` (B31), `NoBlindRedrive` (B31), `StorageFullClassified` (B26), `StorageFailureKeepsCheckpoint`, `PausedRowKeepsBytes` (#401), `OrphansOnlyReclaimedAtStartup` (#401).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/storage`.

- `Current-*`, `Faithful-B{01,19,24,24R,26,31,86}-off`, `Mutant-AuditSkipsHeld`, `Proposed-S1-DurableParkGate`.
- **Open finding:** `Finding-S1-RequeueErasesPark` (#486, low severity) — when a redelivered body hits ENOSPC before launch task enumeration and the backend session is absent, `deferStaticRangeResume` requeues the row and overwrites `lastError`, letting the next backend-return edge attempt one redrive before preflight re-latches storage full (`Proposed-S1-DurableParkGate` checks reading durable `lastFailure == .storage` before the backend check).

## Scope limits

- Multi-segment trains belong to `DownloadsRangeTrain`; admission lanes to `DownloadsAdmission`; cap does not gate side assets and concurrent transfers do not reserve free space against each other (ENOSPC is the backstop); unavailable free-space measurement fails open.
