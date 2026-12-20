# DownloadsSessionCore: transfer session, finalization and capture publication

`DownloadsSessionCore.tla` models a download row from `admitted` to terminal lifecycle through `BackgroundDownloadSession`, finalization, staging sweeps, and relaunch recovery across process death.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/session
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelFindingsTests
```

## Modules

| Module | Role |
| --- | --- |
| `DownloadsSessionCore.tla` | Core single/two-row transfer session, finalizer, sweep, and relaunch recovery model. |
| `DownloadsSessionRowMap.tla` | Maps between full reducer state and the 5-field session row (`SessionStored`, `SessionRow`). |
| `DownloadsSessionRowMapCheck.tla` | Verifies the row mapping against the on-demand `DownloadsReducerTable`. |
| `DownloadsCapturePublication.tla` | Models forward-only captured body publication: claim-before-capture (`ForwardOnlyPublicationLedger`), working-path lease, idempotent publication, and parked-retry wakeup/backstop (`CapturePublication-*` configs). |

## Key properties

- **Session core:** `NoStartWhileUserPaused` (B02), `QueuedBodyNotSwept` (B03), `UserPauseSticky` (B09, F2), `WorkingBodyKept` (B10), `StaleCallbackInert` (B12), `ReplayedOutcomeIsNoOp`, `FinishedBodyNotLost` (F1/#472, fixed via `DurableCapture`), `FinishedBodySurvivesPause` (F3/#474, fixed on both forward-only and static lanes including halted progress), `FinalizingHasBody`, `VerdictSurvivesCrash` (F4).
- **Capture publication:** `BodyKept`, `OnePublication`, `ClaimHasOwner`, `EventuallyPublished`.
- **Row map:** `RowMapSound` (`SessionRowMapCheck-Current-RowMap`), `ProjectionSound` (`Projection-SessionCore`).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/session`.

- `Current-*`, `Deep-TwoStatic`, `Liveness-*`, `Faithful-*`, `CapturePublication-*`, `SessionRowMapCheck-*`, `Projection-SessionCore`, `Proposed-*`.
- **Open finding:** `Finding-F4-FinalizingRowWithoutBody` / `Finding-F4-VerdictRenameCrash` (#491, low severity) — a crash between renaming a truncated body to `condemned-*` and committing the truncation verdict drops the strike count and fails the row as `internalError` on relaunch (`Proposed-F4-VerdictBeforeRename` shows committing first).

## Scope limits

- Multi-segment static trains and held-body manifests belong to `DownloadsRangeTrain`; admission windows to `DownloadsAdmission`; retry budgets are abstracted to fairness; static whole-file `.replaceWhole` lease-timeout parking is unmodelled.
