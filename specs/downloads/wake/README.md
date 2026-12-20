# DownloadsWake: background wakes, completion registry and launch gate

Models `BackgroundDownloadCompletionRegistry`, `BackgroundDownloadCompletionHandlerStore`, `BackgroundDownloadWakeCoordinator`, `DownloadWakeBudgetContract`, `BackgroundDownloadSession` startup admission, and `LaunchDownloadRecoveryGate`. Neither module touches download rows or `Reduce`.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/wake
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelWakeTests
```

## Modules

| Module | Role |
| --- | --- |
| `DownloadsWake.tla` | One background-session identifier: handler storage, exact-token claim & MainActor release hop, wake/operation/reserve/registry timers with bounded `TimerSlack`, startup admission & blocks, and process death. |
| `DownloadsWakeLaunchGate.tla` | `LaunchDownloadRecoveryGate` and its two callers (launch task + browse-ready observer). |

- **Bounds:** 2 handlers, 2 operations, clock `0..4` (`WholeWake = 2`, `OpBudget = 1`, `Reserve = 1`, `TimerSlack = 1` modelling 25 s / 20 s / 5 s), `Handlers`/`Ops` symmetry in safety configs.

## Key properties

- **Safety:** `NoOrphanHandler` (B06, B11), `HandlerClaimedWithinBudget`, `OperationHoldBounded` (B13), `AwaitingHandlerIsOwedFinishEvents` (B11), `BlockedStartupHoldsNoHandler` (B06), `GateHoldsForSuccessor` (B04), `LiveHoldsSurviveStartupBlock` (B05), `CalledOnlyAfterClaim`, `NoStaleDeadline` / `NoHandlerBornExpired` (W1), `NoDrainWithUnsettledWork` (W2).
- **Liveness:** `HandlerEventuallyCalled` (forces only clock, timers, and MainActor queue).
- **Launch gate:** `LaunchPassSawServers` (B77), `NoOverlappingPasses`, `RerunAtMostOnce`, `NormalLaunchRunsOnce`.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/wake`.

- `Current-Wake`, `Liveness-HandlerCalled`, `WakeLaunchGate-*`, `Faithful-B{04,05,06,11,13}-off`, `Mutant-*`, `Proposed-W1-FreshDeadline`.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-W1-StaleDeadline` (#480): a handler arriving between claim and MainActor release inherits the claimed batch's expired receipt deadline, immediately timing out the new wake (`Proposed-W1-FreshDeadline` ignores claimed tokens when computing deadlines).
  - `Finding-W2-UnsettledWork` (#481): an operation started while an expired operation from a prior timed-out wake lingers is also marked expired, so it fails to hold the next wake open.

## Scope limits

- Single background-session identifier; timer arming is derived from state rather than explicit arm/disarm calls; rebuild grace and unsupported-schema reset paths are unmodelled.
