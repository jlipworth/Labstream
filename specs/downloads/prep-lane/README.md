# Server preparation and transfer handoff

`DownloadsPrepLane.tla` checks Plex Optimize and Emby Convert requests sharing the manager.
Each server has its own prep limit. All servers use the same static transfer lane.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/prep-lane
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelPrepLaneTests
```

## What occupies a slot

| Step | Swift behavior | Model accounting |
|---|---|---|
| `PumpGrant` | Admit a planned row or a waiting retry on its server. | A supervised start or attached poller holds one prep slot. |
| `PollerDrops`, `ScannerAttach` | A lost backend can leave a submitted job without a poller. Reattachment never waits for room. | Only attached work occupies a slot. A scanner can reattach over cap. |
| `JobFinishes` | The server finishes even if the app is down or the poller is asleep. | The server changes state. Local accounting still sees the old owner. |
| `AwaitStaticRoom` | `awaitStaticHandoffRoom` takes an available slot or registers the waiter behind earlier arrivals. | Either releases the prep slot. A reservation already counts toward the static cap. |
| `Handoff` | The start finishes and `endStaticHandoff` releases the matching reservation. | The transfer replaces the reservation in the same step. |

`HandoffPriority` orders waiting renders by arrival at the manager. A new transfer yields to
the first waiter, while a new prep grant can still proceed. `HandoffOwnership` checks that
each position and reservation belongs to one live poller. Pause, poller exit and process death
clear them. A recovered render has to register again. Mutants ignore a reservation, skip the
head of the queue, or start an unrelated transfer first. `ServerPrepHandoffTests` exercises
the manager paths for both observed work and supervised starts.

## Launch and finding P1

Plex attaches available pollers in the launch scan. The manager enqueues Emby recovery,
which can suspend on an earlier candidate's commit. For `AsyncServers`, `ScannerAttach` and
the first new grant can occur in either order. This distinction matters even with a healthy
session throughout.

- `Finding-P1-DetachedJobFreesItsSlot` loses a poller. Its server job can keep running while the
  pump grants another job. `P6ManagerReworkTests.detachedPrepRowStillCountsAgainstItsServer`
  checks the manager's view of that snapshot.
- `Finding-P1-EmbyLaunch` ([#613](https://github.com/jlipworth/Labstream/issues/613)) keeps the
  session available, grants a job, crashes and relaunches. Another request can use the same
  slot before the scan reaches the existing job. `embyLaunchCountsSubmittedJobs` holds that
  first repair with 25 job IDs present and observes a new grant. It stops before a server POST.
- `Proposed-P1-JoinLaunchScan` waits for the scan in the same bounded launch scenario. The
  separate detached-poller case remains open. `Faithful-Q1-off` captures the older failure
  where gating reattachment could keep an existing job from ever getting its poller back.

## Download Options and P2

`SheetSpec` starts with an empty store. Each `ChoosePrep` is a fresh choice from the sheet.
The session knows its destination. Before the first seed, `admissionServerKey(forID:)` finds
no stored metadata and checks the backend's unknown bucket. All prior seeds in these runs
contain a concrete server key, so the unknown bucket is empty.

- `Current-SheetSeparateServers` gives each destination its own slot.
- `Finding-P2-SheetUnknownServer` ([#619](https://github.com/jlipworth/Labstream/issues/619))
  chooses two items on the same server with one slot. Both start, breaking `GrantRespectsPrepCap`.
  `SeasonPlannerIntegrationTests.newOptimizeTapChecksTheDestinationServer` makes 26 individual
  Plex Optimize requests with a held local transport. The manager counts 26 occupants on one
  server with a limit of 25 and registers the extra poller. Server acceptance is outside the test.
- `Proposed-P2-UseSessionServer` checks the session key before the first seed. A full bucket
  sends a new choice to the queue. The ordinary pump can grant it when a slot opens.

## Bounds and limits

There are two servers, up to four rows, one or two prep slots per server and one or two
static slots. The model treats each queued request as a user action with a recent, successfully
saved order. `GrantsInPersistedOrder` checks order within a server. `FairSpec` lets the pump,
scanner, registration checks and session restoration run. `FairServers` and `FairStatic`
control which servers and transfers have to finish. A stalled transfer lane must still let a
different job reach its server. With all lanes fair, every row eventually finishes or parks.

One grant stands for the start and submission. The model collapses token cleanup into poller
exit and omits network timing, order-file write failures and the 30-day expiry. The
[admission models](../admission/README.md) cover backoff, Pause All, spacing between batches
and Emby reuse without a persisted job. [Server prep](../server-prep/README.md) covers one
job's create, poll, retry and cleanup.
