# DownloadsPrepLane: the server-preparation lane

`DownloadsPrepLane.tla` models the lane that Plex optimize and Emby Convert rows wait in: which
queued rows are submitted to a server, in what order, and how a row that was already submitted
gets its poller back after it lost it. It has several rows and two servers, which
`DownloadsServerPrep` (one row's runner) and `DownloadsAdmission` (the transfer lanes) do not.

Run it with:

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/prep-lane
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelPrepLaneTests
```

## Why it exists

Field report, 1.8.0 build 1667: a Plex optimize row stayed queued for good. It was `admitted`
with no poller. The recovery scanner skipped it because the prep lane, then one app-wide lane of
five, was full of Emby Convert jobs from another server. The row was not an occupant (no live
work) and not a waiting request, so nothing else looked at it again.

The earlier models could not reach that state. `DownloadsServerPrep` attached a poller
unconditionally and under weak fairness, with one row and one server. `DownloadsAdmission` left
the prep lane out. And a fair model drains a full lane in every run, so a check that waits for
room passes: the liveness configs here withhold fairness from the lane that does the blocking.

The fix has four parts, each a constant here (shipping value in bold):

| Constant | Meaning | Swift |
| --- | --- | --- |
| `CapPerServer` = **TRUE** | the prep cap counts each backend server apart; transfer lanes stay app-wide | `DownloadAdmissionPolicy.LaneSlot`, `DownloadAdmissionServerKey`, `maximumServerPreparationsPerServer` |
| `ReattachNeedsRoom` = **FALSE** | the scanner never waits for lane room; a reattach into a full bucket goes ahead and is reported | `ServerPrepRefreshPolicy.reattachDecision`, `noteServerPrepReattach` |
| `HandoffWaitHoldsPrepSlot` = **FALSE** | a finished render waiting for a transfer slot no longer occupies the prep lane | `admissionOccupants` (`staticHandoffWaiters`) |
| `PersistOrder` = **TRUE** | request order is saved beside the index and loaded at launch | `DownloadAdmissionCoordinator.attachOrderPersistence`, `persistOrder`, `noteRequestsInOrder` |

## What is modelled

A row has a phase. No reducer state is kept and no reducer transition is restated; the two
neighbouring modules carry the reducer.

| Phase | Lifecycles it stands for |
| --- | --- |
| `waiting` | `planned`, or `paused` / `failed` with `retryRequested`: the row has a request in the queue |
| `prep` | `admitted` on the Plex prep route, `serverPrep` for Emby Convert. `attached` says whether live work backs the row: a supervised start or a registered poller |
| `transfer` | `transferring` (and `finalizing`) after the hand-off: the row holds a static slot |
| `done` | `complete`, `unverified` |
| `paused` | `paused` by the user, with no request |

| Actor | Actions | Swift |
| --- | --- | --- |
| Coordinator | `PumpGrant` | `pumpAdmission`, `DownloadAdmissionPolicy.grants`, `launchAdmittedStart` |
| Scanner | `ScannerAttach`; the launch scan inside `Recover` | `resumePendingServerPrepDownloads`, `resumePendingEmbyConvertDownloadsAsync` |
| Poller | `PollerDrops`, `Handoff` | the poll loop's `plexSessionUnavailable` exit; `awaitStaticHandoffRoom` |
| Server | `JobFinishes`, `SessionLost`, `SessionReturns` | the render; sign-out, or a session for another server |
| Static lane | `TransferCompletes`, `OtherTakes`, `OtherReleases` | transfers of this model's rows and of other downloads |
| User | `UserPause`, `UserResume` | `pause(record:)`, `admitRowAction` |
| Process | `Crash`, `Relaunch`, `Recover` | process death; manager init; startup recovery up to `recoveryComplete` |

Durable: the phase and the order file (`saved`). Outside the app: each row's server job, the
session for each server, other downloads' transfers. In memory: `attached`, the coordinator's
order (`queue`), `recovered`. Ghost: the order the requests were really made in (`asked`) and
the rows attached without a room check that passed (`grandfathered`).

A row leaves the lane without leaving preparation in two ways, and both are how the field row
got there: its poll loop finds no session for its server and gives up its poller, or the app
relaunches while that session is missing and the launch scan skips the row.

## Bounds

Two servers. Two rows on each (or three and one with a cap of two), a prep cap of one and one
transfer slot, so every bucket fills. Safety runs use `SYMMETRY RowSymmetry` (rows of one server
are interchangeable) and leave the environment unbounded; liveness runs allow three user, crash
or lost-session steps.

## Properties

| Property | Kind | Meaning |
| --- | --- | --- |
| `SubmittedRowCanAttach` | invariant | once admission is open, a row in preparation with no live work and a session can always be reattached (the field bug) |
| `GrantRespectsPrepCap` | action | after a pump grant the row's bucket is within the cap, counting every occupant, grandfathered or not |
| `SubmittedWithinServerCap` | invariant | a bucket's occupants exceed the cap only by rows attached without a room check that passed: a scanner reattach into a full bucket, or rows startup recovery adopted |
| `TransfersWithinCap` | invariant | transfers never exceed the static lane, however many jobs were submitted |
| `GrantsInPersistedOrder` | action | a grant never passes over an older request that competes with it |
| `OrderIsKnown`, `RequestsAreWaitingRows` | invariant | the coordinator's order equals the real request order whenever the app runs; exactly the waiting rows have a request |
| `PreparingJobsWithinCap` | invariant | finding P1; not in the Current runs |
| `NoLimbo` | liveness | a row in preparation without live work is reattached or leaves preparation |
| `ServerIsolation` | liveness | a queued row on a fair server is granted, whatever the other server's jobs do |
| `PrepIndependentOfTransfers` | liveness | a queued row on a fair server is submitted and rendered, whatever the transfer lane does |
| `EveryRowSettles` | liveness | with everything fair, every row finishes or is parked |

Fairness: the app relaunches and recovers, a pump pass and a scanner pass run, a lost session
comes back. A server's jobs finish only for the servers in `FairServers`, and the hand-off, the
transfers and other downloads' slots drain only with `FairStatic`. The user, crashes and lost
sessions are capped by `EnvBudget`.

`SubmittedWithinServerCap` is the honest statement of the cap. The plain one (a bucket's
occupants never exceed the cap) is false in the shipping design, in seven states: grant `a1`,
its session drops and its poller leaves, the session returns, the pump grants `a2` into the
free bucket, and the scanner reattaches `a1` over the cap. That reattach is the `attachOverCap`
decision, and it is the price of never gating the scanner. The pump then grants nothing on
that server until the bucket is back under its cap (`GrantRespectsPrepCap`).

## Results (tla2tools v1.7.4, `TLC_WORKERS=4 TLC_HEAP=4g`)

| Config | Expectation | Result | Distinct states | Time |
| --- | --- | --- | --- | --- |
| `Current-TwoServers` | pass | pass | 166,632 | 2 s |
| `Current-CapTwo` | pass | pass | 116,612 | 2 s |
| `Liveness-TwoServers` | pass | pass | 20,765 | 3 s |
| `Liveness-Drain` | pass | pass | 20,765 | 2 s |
| `Faithful-Q1-off` | `SubmittedRowCanAttach` violated | violated | stops at first error | 1 s |
| `Faithful-Q1-off-Liveness` | `NoLimbo` violated (reported as `TEMPORAL`) | violated | 1,031 | 1 s |
| `Mutant-ReattachNeedsRoom` | `SubmittedRowCanAttach` violated | violated | stops at first error | 1 s |
| `Mutant-GlobalCap` | `ServerIsolation` violated (`TEMPORAL`) | violated | 1,051 | 1 s |
| `Mutant-HandoffHoldsPrepSlot` | `PrepIndependentOfTransfers` violated (`TEMPORAL`) | violated | 943 | 1 s |
| `Mutant-OrderInMemory` | `GrantsInPersistedOrder` violated | violated | stops at first error | < 1 s |
| `Finding-P1-DetachedJobFreesItsSlot` | `PreparingJobsWithinCap` violated | violated | stops at first error | 1 s |

`Liveness-TwoServers` is the hard environment: server SB's jobs never have to finish and the
transfer lane never has to drain. `Liveness-Drain` makes everything fair and checks that the
queue empties.

## Faithfulness: the model sees the field bug

`Faithful-Q1-off` turns the lane back into one app-wide lane with a gated scanner (6 states):

1. The pump grants `a1` on server SA. Its job runs and its poller is attached.
2. The session for SA is lost, and `a1`'s poll loop gives up its poller. `a1` stays in
   preparation; its job runs on.
3. The session returns. The lane looks empty, so the pump grants `b1` on server SB.
4. `a1` has a session and no poller, and the scanner's room check fails: SB's job fills the
   lane. `ScannerAttach` is not enabled.

`Faithful-Q1-off-Liveness` is the same run as a liveness failure: SB's job never finishes and
`a1` stays unattached for ever. With SB's jobs fair the property holds, because the lane drains
in the end. That is how a fair model passed the bug, and why the config leaves SB out of
`FairServers`.

`Mutant-ReattachNeedsRoom` keeps the per-server cap and restores only the gate. The same four
steps break it with `a2` in place of `b1`: a row's own server can fill its bucket. Per-server
caps narrow the bug to one server; the ungated reattach removes it.

`Mutant-GlobalCap` keeps the ungated reattach and restores the app-wide lane: a queued row on SA
waits for as long as SB's job holds the lane. `Mutant-HandoffHoldsPrepSlot` restores the old
occupancy of a finished render: with a transfer lane that does not drain, the next queued row
on that server is never submitted. `Mutant-OrderInMemory` drops the order file: after a crash
and relaunch the pump has no order for the waiting rows and grants the newer request first
(5 states).

## Finding P1: a row whose poller is gone frees its slot while its job runs on

Open; low severity. Found on the code as it stands, and equally present before the fix.

Trace (`Finding-P1-DetachedJobFreesItsSlot`, 6 states): the first three steps of the trace
above, with `a2` on the same server granted in step 3. Server SA now runs two of this app's
jobs under a cap of one. The scanner then reattaches `a1` over the cap.

Why it is real: `occupiesAdmissionLane` counts a row in preparation only while a slot, a
registered poller or a transfer backs it, and its comment says so ("residue without live work
... frees its lane"). `DownloadAdmissionLimits.maximumServerPreparationsPerServer` is documented
as the server jobs submitted at once to one server. Between a poller leaving and the scanner
reattaching it, the two differ. The other way in is a relaunch while the backend session is
still being restored: the launch scan skips every prep row, admission opens with an empty
lane, and the first pump pass after the session arrives can run before the scanner does.

Cost: after a sign-out and sign-in, or a relaunch, the server can be handed up to one more
cap's worth of jobs than the bound says, each time it happens (the pump's two-per-pass spacing
slows that). No row is
lost or stranded, and no further grant happens until occupancy is back under the cap. With the
cap at 25 this matters only for a queue longer than a season.

One sufficient design: count a row in preparation whose create was dispatched (a Plex queue
title with a dispatch stamp, an Emby job ID) as an occupant of its server's bucket whether or
not a poller is attached. That is not modelled as a `Proposed` config: it changes what "a lane
with room" means for `admissionHasRoom` and the scanner's diagnostic, and needs a decision
first.

Pin: `DownloadsFormalModelPrepLaneTests.detachedPrepRowStillCountsAgainstItsServer` (known
issue).

## Abstractions and what is not covered

- A grant creates the server job in the same step. The create request and its failures, the
  poll loop, the cleanup journal and Retry are `DownloadsServerPrep`'s.
- A pump pass is one grant. The code grants up to two prep rows per server per pass and runs
  again after `serverPreparationSubmissionSpacing` when it withheld one
  (`serverPrepSubmissionsWithheld`). The model has no pump schedule, wake timer or backoff:
  those are `DownloadsAdmission`'s, and that the spacing wake is armed is pinned by a Swift
  test, not by TLC.
- A grant needs the row's session. In the code the grant is issued and the start defers with
  backoff; the row waits either way.
- Every request has one origin. User before automatic, and the fall-back for a row with no
  saved order (automatic, oldest first, then by ID), are not modelled: a row with no known
  order sorts after every row that has one.
- The order file is written in the step that changes the order. A crash between a row's
  durable write and the order write loses that row's place only (it sorts as automatic); the
  30-day age limit and a corrupt file are not modelled.
- `admitRowAction` starts a resumed row at once when its lane has room, ahead of the queue.
  Here Resume always queues.
- Poll pacing (`ServerPrepRefreshPolicy.pollInterval`) is timing only and is not modelled.
- Pause All, which parks unattached Plex prep rows and re-requests them through the pump.
- The order among renders waiting for a transfer slot, and the Emby reuse that hands off
  without a slot (`DownloadsAdmission` has it as `ReuseRows`).
- Delete, failures, and rows added while the model runs.
- The scanner is in `DownloadManager.swift`, which `DownloadsServerPrep` lists; its gate is
  `AttachNeedsLaneRoom` there (`Mutant-LaneNeverFrees`).
