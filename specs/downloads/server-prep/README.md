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

- **Safety & action:** `CreateDecisionSeesNoRender` (B35), `OneCreatePerIdentity`, `HandoffAtMostOnce`, `HandoffOnlyWhenActive`, `ParkedRowHasNoPoller`, `DeletedPrepHasCancelIntent` (B28, D2), `ClaimedJobNotCancelled` (B47), `ReplacedPrepHasCancelIntent` (S1), `HandedOffJobHasCancelIntent` (S1), `MissingCreateFailsBeforeDeadline` (B37), `WaitingForSlotFailsOnlyForStorage`, `NoTimeoutBeforeCreate` (S2).
- **Liveness:** `PrepSettles` under `FairSpec` (with `Mutant-SlotNeverReturns` and `Mutant-LaneNeverFrees` verifying slot/lane liveness dependencies).

## Configs & open findings

List all configs with `scripts/check-tla-specs.sh --list specs/downloads/server-prep`.

- `Current-*`, `Liveness-*`, `Faithful-B{28,35,37,47}-off`, `Mutant-*`, `Proposed-S1-*`, `Proposed-S2-*`.
- **Open findings (each has a `Finding-*.cfg`):**
  - `Finding-S1-RetryOrphansRender` / `Finding-S1-HandoffLeavesJob`: retrying a failed Plex prep row or handing off can leave an unfinished server job without a durable cancel intent.
  - `Finding-S2-TimeoutBeforeCreate`: the 24 h render deadline can fail a Plex prep row before its create request was ever dispatched.

## Scope limits

- Multi-row per-server prep caps, persisted request order, and ungated scanner reattach are modelled in [`DownloadsPrepLane`](../prep-lane/README.md); transfer execution after handoff belongs to `DownloadsSessionCore`.
