# base: the playback vocabulary

Shared vocabulary and judgements imported by playback modules (`EXTENDS PlaybackControllerOps, TLC`). No `\* MODELS:` line appears here because these files define the abstract server and controller schema rather than a specific Swift file.

```sh
scripts/check-tla-specs.sh specs/playback/base
```

## Modules

| Module | Role |
| --- | --- |
| `PlaybackBase.tla` | Constants, abstract server (`server[s][g]`), stop requests (`stopReqs`), client/server actions (`StartJob`, `SendStopFor`, `ServerAck`, `ServerFail`, `ServerDelay`, `ServerRecreate`), and ownership judgements. |
| `PlaybackControllerOps.tla` | Controller in-memory state (`gen`, `itemGen`, `item`, `task`, `unwinding`, `seekHold`, `budget`, `paused`, `proxy`, `pendingStops`, `jellyfinWindow`), shared task and attach operations, and `OneEncoder`. |
| `PlaybackBaseSmoke.tla` | Toy client exercising `PlaybackBase` and `PlaybackControllerOps` (not an app model). |

## Task ownership

`Running(c)` includes both the current task and any cancelled continuations that can still
return. `SetTask` advances the matching continuation, and `EndTask` removes just that task.
The caller chooses the guards for accepting or discarding its result. The Emby and Jellyfin
models share `AttachCore` for generation and item installation. Each still specifies when
to detach, when to stop, and whether an overlap window is open. The restart model tracks
additional state at attachment, including the seek intent and proxy.

## Stops and teardown

A targeted `SendStopFor` refers to an incarnation that has already started. This is a
well-formedness check in the model. The client still sends only a session ID. Plex can send
a stop before the first start lands, so it uses `RecordStop` with a reserved tag for that
case. Such a stop can reach a later job.

`StopAnswered` matches the controller, session, incarnation and send number. An unsent
ticket stays pending even if an earlier send got an answer. `TicketSettled` and
`JoinedWithTimeout` let a backend count a local timeout where the client actually does.
Emby's barrier stores its own ticket results, including the failure of an unconfirmed stop.

`BaseSmoke-Current-StopGuards` exercises the two boundary conditions. The reuse witness
requires a later job under the same ID after the first stop is acknowledged.

## Contract & constants

- **Guard rule:** client guards may read only controller state, sent stops and their outcomes (`SentStopFor`, `StopAckedFor`, `StopFailedFor`, `StopInFlightFor`, `PendingStopsJoined`), never `server` or ownership judgements.
- **Constants:** `Controllers`, `SessionIds`, `MaxGeneration`, `RecreateCountsAgainstServer` (`TRUE` outside mutant), `IdsNeverShared` (`TRUE` for Plex client-minted IDs; MediaBrowser configs state their assumption), and `StopEndsAllUnderId` (`FALSE` allows a stop to end any non-empty subset of live jobs under the ID; `TRUE` assumes it ends all of them).
- **Judgements (properties only):** `Live(c)`, `Owned(c)` (excludes server-recreated jobs and jobs whose stop failed), `OneEncoder` (at most 1 owned job, or 2 inside `jellyfinWindow[c]`), `NoWrongKill`, `OneOwnerPerId`, and `JoinCoversCleanup`.

## Configs

List all configs with `scripts/check-tla-specs.sh --list specs/playback/base`.

- `BaseSmoke-Current-*`: toy client passes for single controller, two controllers, and careful ID reuse (`StopEndsAllUnderId = TRUE`).
- `BaseSmoke-Mutant-*`: verifies each judgement catches its intended violation (`RecreateCountsAgainstClient`, `StartUnderLiveId`, `ReusedId`, `WindowNotFlagged`, `StartBeforeStopResolves`, `SharedId`, `CleanupNotTicketed`).
