# DownloadsServerPrep: Plex optimize and Emby Convert runners

`DownloadsServerPrep.tla` models single-row server preparation from first poll through handoff to the static transfer lane (`DownloadsSessionCore`), covering poller chains, ambiguous create dispatch, grace/render/adoption deadlines, cleanup intents, and crashes.

```sh
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/server-prep/DownloadsServerPrep.tla
swift test --package-path PMSKit --no-parallel --filter DownloadsFormalModelServerPrepTests
```

## What is modelled

- **Actors:** Poller chains (2–3 concurrent chains so stale pollers overlap the current one), Server & network (accept/reject, lost request/response, job finish/fail/vanish), Clocks (180 s create grace, 24 h render/adoption deadline), Static transfer slot, Backend session, User (`UserPause`, `UserResume`, `UserRetry`, `UserDelete`), Cleanup runner, and Process (`Crash`, `Relaunch`).
- **Backend differences:** Plex persists `admitted` and tracks dispatched/confirmed create; Emby persists `serverPrep` with ambiguous dispatch/adoption and retries by polling/recovering its existing job ID.
- **Bounds:** 1 row (Plex or Emby), `PollerSymmetry` on safety runs, counters bounded at 2. Transitions lifecycles via `Reduce`.

## Key properties

- **Safety & action:** `CreateDecisionSeesNoRender` (B35), `OneCreatePerIdentity`, `HandoffAtMostOnce`, `HandoffOnlyWhenActive`, `ParkedRowHasNoPoller`, `DeletedPrepHasCancelIntent` (B28, D2), `ClaimedJobNotCancelled` (B47), `ReplacedPrepHasCancelIntent` (S1), `HandedOffJobHasCancelIntent` (S1), `MissingCreateRejectedOnPoll` (B37), `WaitingForSlotFailsOnlyForStorage`, `NoTimeoutBeforeCreate` (S2).
- **Liveness:** `PrepSettles` under `FairSpec` (with `Mutant-SlotNeverReturns` and `Mutant-LaneNeverFrees` verifying slot/lane liveness dependencies).

### Poll timing and handoff

A day can elapse independently of a pending Plex poll. The poll first looks for a render,
then checks the 24-hour deadline measured from the original start, then inspects the queue.
The 180-second visibility grace runs from dispatch and can end later than that deadline.
`MissingCreateRejectedOnPoll` checks that a poll can actually fail a proven missing create
after the grace and before timeout. The B37 replay removes that decision. It does not
constrain time to wait for a successful poll.

A finished job needs transfer room before the storage check. Emby reuse can bypass that
wait. Both paths submit `storage` for the old attempt on refusal. The model combines the
submission and a successful durable write. `ServerPrepRunnerIntegrationTests` exercises
these outcomes, including a missing job, unavailable reads, a finished render after the
deadline and a relaunch without any dispatch.

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/server-prep`.

- `Current-*`, `Liveness-*`, `Faithful-B{28,35,37,47}-off`, `Mutant-*`, `Proposed-S1-*`, `Proposed-S2-*`.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-S1-RetryOrphansRender` / `Finding-S1-HandoffLeavesJob`: retrying a failed Plex prep row or handing off can leave an unfinished server job without a durable cancel intent ([#478](https://github.com/jlipworth/Labstream/issues/478)).
  - `Finding-S2-TimeoutBeforeCreate`: the 24 h render deadline can fail a Plex prep row before its create request was ever dispatched ([#500](https://github.com/jlipworth/Labstream/issues/500)).

## Scope limits

- Multi-row per-server prep caps, persisted request order, and ungated scanner reattach are modelled in [`DownloadsPrepLane`](../prep-lane/README.md); transfer execution after handoff belongs to `DownloadsSessionCore`.
