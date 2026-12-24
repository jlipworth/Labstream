# DownloadsStorage: storage accounting, caps and ENOSPC recovery

`DownloadsStorage.tla` models on-disk storage accounting for downloads: cap contributions and reservations, free-space preflights, duplication peak during segment appends, ENOSPC failure and automatic-redrive gating, and storage-audit balance. It transitions lifecycles via `Reduce`.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/storage
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelStorageTests
```

## Storage reservations during a start

`DownloadsCap.tla` shares the contribution, replacement projection and limit check
between two models. `DownloadsStorage.tla` treats the cap decision and starting
reservation as one step. Its `CapHonoured` result assumes that ordering.
`DownloadsStarts.tla` checks the interval between two admission grants,
source refreshes, cap checks and transfer starts. It follows two separately
confirmed Plex plans behind Pause All. Each needs one unit, there are two static
slots, and both are granted before either source replies. There are no side
assets, prior bytes, crashes, write failures or other downloads in this check.

[Storage S2](https://github.com/jlipworth/Labstream/issues/625) is a seven-state
trace. With room for one episode, both admitted rows reserve their saved sizes.
The valid one is refused before the other refresh reports its selected Part
missing. Neither transfers, even though the first now fits. The iPhone simulator
test `SeasonPlannerIntegrationTests.capAdmitsTheOnlyUsableEpisode` reverses
the two responses and also checks a cap that fits both valid Parts.

```sh
scripts/check-tla-specs.sh specs/downloads/storage/Starts-{Finding-S2-PendingRefresh,Proposed-S2-ReserveAtCheck}.cfg
```

The proposed model reserves space at the final cap check and keeps the
reservation until the transfer starts. Ignoring approved starts during that
handoff lets both through (`Starts-Mutant-ChargeOnlyTransfers`). `AllDecided`
also requires start and failure callbacks to settle under weak fairness.

## Storage accounting and recovery

- **Actors:** User (`Enqueue`, `UserRetry`, `UserPause`, `UserDelete`), Start (`CloneBegin`, `CloneCommit`, `Start` preflight), URLSession daemon (`DaemonWrites`, `DaemonOutOfSpace`, `DaemonFinishes`), Session (`DidFinish`, `AppendHeld`, `HandleOutOfSpace`, `Finalize`, `SideAsset`), Recovery (`AutoRedrive`, two-step `Relaunch`/`Reattach`), and Environment (`ForeignGrows`, `ForeignShrinks`, `BackendFlips`, `Crash`).
- **Policy parity.** `DownloadsFormalModelStorageTests` checks the arithmetic of `RequiredAdditional`, `Contribution`, `Usage`, `Projection` and `CapRejects` against Swift over small bounds. It also checks the lifecycle reducer on a storage failure.
- **Inventory.** `P6StoreInventoryTests.auditAllBytes` and `DownloadStoreLookupTests.embyBIFHydratesCountsAuditsAndDeletesWithItsRecord` compare audit output against fixture files. `BackgroundDownloadStartupAdmissionTests.invalidHeldManifestDeleteFaultRetainsIntentUntilHealthyRelaunch` checks that a failed deletion stays accounted for until cleanup.
- **Session ownership.** `DownloadRecoveryRaceTests.adoptedBodyRequestsARebuild` delivers the same partial response on a tracked task and on one whose in-memory mapping has been lost. Only the latter needs a manager request rebuild. Both advance the file by the same number of bytes.
- **Bounds:** 2–3 rows, `Size = 2`, 1 side-asset byte, disk 6, foreign bytes ≤ 4, cap 3 or Unlimited, headroom 0–1; `TypeOK` enforces `Used <= Disk`.

## Key properties

- **Safety & action:** `CountedOnce` (B24), `RetryCountedOnce` (B24), `CapRefusalJustified` (B24), `CapHonoured` (B24), `PreflightRefusalJustified` (B01/B23), `UnknownStaysUnknown`, `AuditCountsHiddenStaging` (B19), `AuditBalances`, `NoOrphanAfterStartup` (B86), `ParkIsDurable` (B31), `ParkedFailureSaysStorage` (B31), `NoBlindRedrive` (B31), `StorageFullClassified` (B26), `StorageFailureKeepsCheckpoint`, `PausedRowKeepsBytes` (#401), `OrphansOnlyReclaimedAtStartup` (#401).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/storage`.

- `Current-*`, `Faithful-B{01,19,24,24R,26,31,86}-off`, `Mutant-AuditSkipsHeld`, `Proposed-S1-DurableParkGate`.

### A storage failure during launch

[Storage S1](https://github.com/jlipworth/Labstream/issues/486) starts with an active
static download. Launch saves its key, then an out-of-space failure arrives before
reconciliation. If the backend is unavailable, the automatic resume path queues the
row and overwrites the failure. The backend's return triggers an unnecessary retry.
`Finding-S1-RequeueErasesPark` checks this order. `Proposed-S1-DurableParkGate`
checks the durable storage reason before backend availability.

`SeasonPlannerIntegrationTests.interruptedRecoveryKeepsStorageFailure` runs startup
with and without an available backend. During session enumeration it supplies the
failure event and error callback that a full-disk append produces. A source larger
than available space exercises the real free-space gate without filling the simulator.
The test observes whether the manager issues another metadata request.

## Scope limits

- Multi-segment trains belong to `DownloadsRangeTrain`; admission lanes to `DownloadsAdmission`; cap does not gate side assets and concurrent transfers do not reserve free space against each other (ENOSPC is the backstop); unavailable free-space measurement fails open.
