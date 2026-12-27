# Transfer sessions, keepalives and publication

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
| `DownloadsCapturePublication.tla` | Models the publication of a finished body that replaces the working file: claim-before-capture (`FinishedBodyPublicationLedger`), working-path lease, idempotent publication, and parked-retry wakeup/backstop (`CapturePublication-*` configs). `Lane` selects a forward-only body or a static whole-file body. |
| `DownloadsKeepalive.tla` | Tracks one Jellyfin or Emby keepalive across transfer gaps, play session changes and login replacement. |

## Redelivery and failed publication

A second delivery can arrive when the only durable copy is still at the capture path.
`SavedBodyKept` requires that copy to survive every step, even when a temporary file
also exists. `RenameErrorRecoverable` checks the first failed rename to the working
path. The row must survive with a captured body. `FairReconcileSpec` assumes one later
reconcile while the capture is retryable and no second disk error. Only under that
assumption does the error case require eventual publication.

The two `Faithful-554` cases restore the unlink window and the deletion on rename failure
independently ([#554](https://github.com/jlipworth/Labstream/issues/554)).
`DownloadRecoveryRaceTests` exercises redelivery during recovery and a real failed move
followed by a successful retry. This model covers nonempty durable captures. Ephemeral
stashes and errors during the first move out of the URLSession temp directory are outside it.

## Static whole-file replacement

A server can answer a range request with the whole file (HTTP 200). That body replaces the
working file, so it needs the same lease as a forward-only publication, and it once kept its
claim with nothing queued when the wait ran out
([#516](https://github.com/jlipworth/labstream/issues/516)). `Lane = "static"` runs it through
the same wait, park, wake and timer.

| Config | Checks |
| --- | --- |
| `CapturePublication-Current-Static` | One owner, no lost body, no write of an obsolete body and no restart while it waits. |
| `CapturePublication-Liveness-Static` | The release of the lease alone gets the body written. |
| `CapturePublication-Liveness-StaticObsolete` | A deleted, cancelled, signed-out or replaced download drops the stash and its claim even if the path stays busy. |
| `CapturePublication-Faithful-516-off` | Without parking, the claim has no owner. |
| `CapturePublication-Mutant-Static*` | A parked body not counted as session work is downloaded again. An obsolete body that waits for the lease stays behind. One that skips the ownership check is written. |

This lives here rather than in `DownloadsRangeTrain` because the train model has no path leases
and treats a finished body's write as one step. The checks of the body itself (validator and
length), the pause that follows a write, and the launch sweep of a stash are outside this model.
`DownloadRecoveryRaceTests` covers them.

## Keepalive ownership

`Keepalive-Current-Ownership` starts with an eligible Jellyfin transcode or compatible remux,
or an Emby compatible remux. The registry key fixes the backend and attempt. A new play session
cancels the old loop even when there is no tracked transfer to take its place. A cancelled
task's deferred removal cannot delete a replacement. `DownloadKeepaliveCoordinatorTests`
checks both backends, sibling attempts, stale generations and session replacement.

At tick entry, a tracked transfer can send. One missing tick sends nothing, and a second
consecutive miss stops the loop. A 401 or 403 suppresses restarts for the current login.
A new login clears that suppression on reconciliation, and a response for the previous login
cannot reinstate it. The Swift transfer gate and quarantine tests cover those decisions.

The model permits one change each of login and play session, unlimited changes of tracking
and a cancelled task still unwinding. A batch spans dispatch and response. Individual HTTP
requests, wire payloads, server idle timeouts and watch history are outside this model.
`Stops` and `Restarts` assume ticks, responses and refreshes keep arriving when enabled.
The never-stop mutant makes no state change on the second miss, so `Stops` must catch it
even when a check of individual transitions cannot.

## Key properties

- **Session core:** `NoStartWhileUserPaused` (B02), `QueuedBodyNotSwept` (B03), `UserPauseSticky` (B09, F2), `WorkingBodyKept` (B10), `StaleCallbackInert` (B12), `ReplayedOutcomeIsNoOp`, `FinishedBodyNotLost` (F1/#472, fixed via `DurableCapture`), `FinishedBodySurvivesPause` (F3/#474, fixed on both forward-only and static lanes including halted progress), `FinalizingHasBody`, `VerdictSurvivesCrash` (F4).
- **Capture publication:** `BodyKept`, `OnePublication`, `ClaimHasOwner`, `EventuallyPublished`; static lane also `ObsoleteNeverPublished`, `ObsoleteDropped`, `NoNeedlessRestart`.
- **Row map:** `RowMapSound` (`SessionRowMapCheck-Current-RowMap`), `ProjectionSound` (`Projection-SessionCore`).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list --deep specs/downloads/session`.

- `Current-*`, `Deep-TwoStatic`, `Liveness-*`, `Faithful-*`, `CapturePublication-*`, `Keepalive-*`, `SessionRowMapCheck-*`, `Projection-SessionCore`, `Proposed-*`.
- **Open finding:** `Finding-F4-FinalizingRowWithoutBody` / `Finding-F4-VerdictRenameCrash` (#491, low severity) — a crash between renaming a truncated body to `condemned-*` and committing the truncation verdict drops the strike count and fails the row as `internalError` on relaunch (`Proposed-F4-VerdictBeforeRename` shows committing first).

## Scope limits

- Multi-segment static trains and held-body manifests belong to `DownloadsRangeTrain`; admission windows to `DownloadsAdmission`; retry budgets are abstracted to fairness.
