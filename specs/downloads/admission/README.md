# Downloads admission and recovery

The manager makes two decisions before a transfer starts. Is a request safe to grant, and is
there room for it? Check the folder to run all its models, including the expected counterexamples.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/admission
scripts/check-tla-specs.sh --list --deep specs/downloads/admission
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelAdmissionTests
```

## Queue and startup

`DownloadsAdmission.tla` runs the lifecycle reducer and the [shared queue operators](../base/DownloadsQueue.tla).
A fresh snapshot determines which row and bulk actions a user can tap. A planned first start
waits for a slot. A paused or failed retry waits only while it carries `retryRequested`.
A manually resumed row can still ask for a slot during Pause All. Crashing loses that exemption.

| Swift decision | Model | What TLC checks |
|---|---|---|
| `pumpAdmission`, `admissionHasRoom` | `PumpPass`, `HasRoom` | New grants fit the current limits, even after a cap change. Existing occupants can remain over the new limit. |
| `admitRowAction`, `pauseQueue`, `resumeQueue` | `UserResume`, `UserPause`, `PauseAll`, `ResumeAll` | A user pause withdraws a retry and preserves a first start's route. Only exempt rows can start during Pause All. |
| `launchAdmittedStart`, `finishAdmittedStart` | `StartApply`, negotiation, `Finish` | A start that returns without work reaches its supervisor. Refresh outages put first starts back in the queue. |
| `performInitialStartupReattachIfNeeded` | `Relaunch`, `ExpireLaunchWait`, `LoseReconcileProof`, `Recover` | Controls can be ready before admission opens. Grants and foreground listings wait for the launch scan. |
| `recoverStaticRangeTransfersAfterForeground` | `ForegroundBegins`, `ForegroundReconciles` | The snapshot excludes waiting and supervised starts on both routes. A subsequent change to the attempt or mutation generation also protects a row. |
| `parkPlexRetryForSavedServer` | `StartApply`, `StartFindsOtherServer` | Another selected Plex server, before or during the item lookup, parks a static retry. The row waits again and is served once its server is back (#829). An outage stands for the other server. A failed conversion instead stays failed and waits without the deferral limit; this model has no server-prep rows. |

Safety cases use one to three rows, one live-forward slot and `max(1, total - 1)` static slots.
The pump can grant any maximal eligible set. Separate cases cover a lower cap, an Emby
conversion reused without waiting for a slot, and the lag between cancelling and actual task exit.
`SeasonPlannerIntegrationTests` changes the live limit and reopens an out-of-key-order queue.
`ServerPrepRunnerIntegrationTests` checks start-time reuse with every static slot reserved.
`P6OpaqueResumeTests` checks the immediate loss of opaque task tracking on pause. The model
counts cancelling rows, collapsing multiple outstanding cancellations of the same row.
`FairSpec` bounds user actions, faults and crashes and lets continuously enabled internal steps
run. It checks `WaitingRowIsServed` and `SupervisedStartEnds`. `Liveness-Foreground` also checks
`RecoveryCompletes` with successful writes. One backoff stands for repeated deferrals.

`DeferralSpec` separates the release of supervision and publication of `admissionDeferred`
from the later call to `recordDeferral`. A records refresh can run the pump at either point.
One outage can interrupt metadata refresh. The counterexample stops at the first early grant.
The proposed case keeps supervision until the delay is recorded, then requires that both
a static and a forward-only row reach transfer under fair writes, wakes and backend recovery.
Disabling the wake must break this progress check.

## Waiting for a write

`DownloadsAdmissionProof.tla` isolates `requestAdmission` on one parked attempt with a free
lane. Each Resume All accepts a new store revision and installs a proof ID. A full snapshot
can commit later, including after a failed wait. A second request on the same key can produce
the same lifecycle and history. The first waiter's completion must leave the second proof alone.

`GrantRequiresCommit` and `PauseFencesProof` check safety. `DurableRequestServed` requires
progress once a request actually commits. There is no fairness assumption on disk writes or
user actions. The two-request bound exercises pause, re-request and stale completion. Mutants
that skip either the proof or the ID comparison must grant too early.

For [#611](https://github.com/jlipworth/Labstream/issues/611), `Recheck` puts the original
ticket back into the set of waiters. Another failed wait can precede or follow a pause.
Only `Resolve` releases the current proof after the writer covers its revision.
`AdmissionProof-Faithful-A4-LateCommit` disables the recheck and strands a durable request.
`P6ManagerPersistenceTests.admissionCommitFence`, `resumeAllRetriesDirtyRequest` and
`timedOutAdmissionIsFenced` exercise the real writer through repeated failures, supersession,
lifecycle changes and deletion.

For [#612](https://github.com/jlipworth/Labstream/issues/612), `Current-A5-LaunchRetry` checks
that an expired launch wait retains the original worker. A failed write requires another
pass after the repair commits. `LaunchOwnsReconciliation` excludes simultaneous foreground
listings and `NothingGrantedBeforeRecovery` keeps admission closed. With retries disabled,
`Faithful-A5-LaunchProof` strands the queue. `Faithful-A5-OverlappingForeground` reproduces
an overlapping listing even when storage is healthy. The hosted test
`P6ManagerPersistenceTests.launchReconcileCanRecover` holds the writer through expiry,
covers late success and failure, and checks that Resume All can queue work before recovery
finishes. `SeasonPlannerIntegrationTests.failedLaunchRepairResumesTheOriginalTransferOnce`
checks the requested byte offset and a Pause between the two listings.

## Season plans and batch timing

`DownloadsSeasonQueue.tla` follows one server through an in-memory publication, its off-lock
persistence wait and the next pump passes. A successful plan records user order. Compensation
withdraws unproven rows. An indeterminate result blocks further grants. The static case holds
the only slot while two plans are confirmed. The prep case has spare capacity, with two
grants allowed per pass. When grants change the occupancy signature, a refresh can schedule
another pass before the spacing wake. An unchanged refresh cannot keep waking the pump.

`GrantsNeedProof`, `GrantsRespectBarrier` and `PassBound` check every pass. Under weak
fairness, confirmed work must progress unless the queue enters blocked recovery. Mutants
grant from the visible candidate too early or forget the wake for withheld work. The model
uses two to six rows. It abstracts the byte comparisons and rollback worker into their final
outcome, assumes all request timestamps are eligible and measures grants between wakes,
without making claims about actual server request times.

## Metadata after Pause and Resume

`DownloadsSeasonRefresh.tla` follows one granted Plex episode up to backend dispatch or
rejection. Either response can list the saved Part or report it missing, and the replies can
arrive in either order. The model distinguishes replacing an attempt from resuming that
same attempt under a new supervisor.

`OnlyCurrentRefreshDecides` requires the response that decides the start to belong to the
current supervisor. `RetryResolves` requires a valid retry to start and a missing Part to
fail the row when replies are delivered. Separate mutations remove the attempt or status
check, or suppress a valid retry. The first two run without the supervisor check, which would
hide them. There is one free slot and no crash during the lookup.

For A9 ([#622](https://github.com/jlipworth/Labstream/issues/622)), `startPlannedRecord` carries
its supervision generation through the refresh and the later route probe.
`SeasonRefresh-Current-A9-CheckGeneration` checks that rule. `SeasonRefresh-Faithful-A9-off`
removes it, and an older reply then decides the resumed row.
`SeasonPlannerIntegrationTests.supersededSeasonRefreshCannotStartAfterResume` covers both reply
orders in Swift for a listed Part, a missing Part, a missing item and an outage.
`supersededRouteProbeCannotDecideTheResumedRow` covers the route probe.

Jellyfin and Emby first starts use the same refresh. Their Resume does not read the item again,
so `supersededMediaBrowserRefreshCannotDecideTheResumedRow` holds the Resume write to keep the
old attempt in place. The model stops at dispatch. Waits after that point, such as PlaybackInfo,
are fenced by the start-attempt token. Pause clears it, including for a start that has not saved
its replacement attempt yet (`pauseEndsAStartThatHasNotSavedItsAttempt`).
`supersededNegotiationErrorLeavesTheRowAlone` checks a late PlaybackInfo failure, and
`supersededAudioSelectionLeavesTheResumedPrepAlone` a late Plex audio selection.

## Foreground recovery after a row pause

`DownloadsRedrive.tla` separates the store's reconciliation from the manager's
later automatic retry. It follows one static row, with the queue open, the backend
available and a free lane. It distinguishes an outstanding metadata request,
interrupted transfers with and without a checkpoint, and a live task. The user can pause before
the snapshot or during enumeration. There is no Resume, replacement, deletion or
old metadata response in this run.

The store skips rows whose generation changed during enumeration. The manager also
checks the current attempt's pause cause before retrying a key from the earlier snapshot
(A10, [#626](https://github.com/jlipworth/Labstream/issues/626)). `Redrive-Current-A10-RespectPause`
checks that a user pause prevents both admission and transfer. Under weak fairness,
interrupted transfers must resume and the pass must finish. A live task must not be
duplicated. The two `NoRetry` cases suppress the retry for each checkpoint condition
separately. Each must violate `InterruptedWorkResumes`.

An outstanding metadata request still belongs to its supervisor
(A2, [#517](https://github.com/jlipworth/Labstream/issues/517)). The foreground pass leaves
that start alone. `Faithful-A2-StaticSupervision` restores the old exclusion for forward-only
rows and fails `ForegroundKeepsStaticStart`. In Swift, `foregroundReconcileKeepsSupervisedStaticStart`
covers both checkpoint sizes and `foregroundRecoveryKeepsTheOriginalStart` releases the
pending metadata response and checks that exactly one transfer starts.

`Redrive-Faithful-A10-off` removes the cause check and catches the unwanted retry.
`Redrive-Faithful-A10-off-PauseDuringListing` lets that retry proceed to the media request.
`SeasonPlannerIntegrationTests.foregroundRecoveryRespectsPause` covers both pause timings
in Swift. `foregroundRecoveryResumesInterruptedStaticTransfer` checks the requested byte
offset with and without a checkpoint, then repeats recovery with the task still live.

## Reproducible findings

Each `Finding` uses the current behavior. The paired `Proposed` case changes only the modeled
policy under test and may explore a wider bound. The Swift tests keep the failing expectation
inside `withKnownIssue` so a change in behavior requires review.

| Case | Short trace and proposed rule | Swift reproduction |
|---|---|---|
| A3 [#610](https://github.com/jlipworth/Labstream/issues/610) | Manually resume during Pause All, then defer the start. The row offers Pause while the toolbar offers Resume All. Count an exempt waiter as requested work. | `DownloadsFormalModelAdmissionTests.exemptWaitOffersPauseAll` and `SeasonPlannerIntegrationTests.aRefreshOutageDefersAPlannedRowInsteadOfFailingIt` |
| A6 [#615](https://github.com/jlipworth/Labstream/issues/615) | Confirm a retry, then a later plan. Only new rows get user order, so the retry can be overtaken. Save confirmed retries with user priority too. | `SeasonPlannerIntegrationTests.seasonRetryKeepsItsPlaceAheadOfALaterPlan` |
| A7 [#616](https://github.com/jlipworth/Labstream/issues/616) | Grant two prep starts. An occupancy refresh grants a third before the timer. Retain the per-server budget across passes. | `SeasonPlannerIntegrationTests.prepSpacingSurvivesAnOccupancyRefresh` |
| A8 [#621](https://github.com/jlipworth/Labstream/issues/621) | A refresh grants the same episode while its deferral write is pending. Keep the row ineligible through the backoff update. | `SeasonPlannerIntegrationTests.deferralWriteKeepsTheNextGrantBehindBackoff` |

## Limits

The queue model combines a row request and its commit into one step. A5 models expiry
separately from a failed write. It combines a failed write and eventual dirty flush into
one step and assumes the next launch pass succeeds. The proof model covers individual retry
revisions separately. Neither checks arbitrary I/O failures, replacement or deletion mid-start,
or delayed UI snapshots.
[Prep lane](../prep-lane/README.md) covers server buckets, request order and handoff.
[Status](../status/README.md) compares row and toolbar decisions with Swift.
