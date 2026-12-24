----------------------- MODULE PlaybackControllerOps -----------------------
(***************************************************************************)
(* The state of one PlaybackController, as every playback module names     *)
(* it, the shared task operations and the shared property                  *)
(* OneEncoder.  PlaybackBase holds the contract for writing a module.      *)
(*                                                                         *)
(* These helpers leave the choice of step and its guards to the client.    *)
(* Ownership of Swift paths stays with each model. The module that models  *)
(* PlaybackController.swift names it.                                      *)
(*                                                                         *)
(* All of this state is in memory.  It belongs to one controller, on the   *)
(* MainActor: a module models each MainActor run between two awaits as     *)
(* one atomic action.                                                      *)
(*                                                                         *)
(*   gen[c]           playbackGeneration.  Bumped by every restart, by     *)
(*                    stop() and by a surfaced failure; a continuation     *)
(*                    that captured an older value must give up.           *)
(*   itemGen[c]       the generation the player item was attached under,   *)
(*                    0 with no item yet.                                  *)
(*   item[c]          the AVPlayerItem: "none" before the first attach,    *)
(*                    "attached", or "detached" after                      *)
(*                    replaceCurrentItem(with: nil).                       *)
(*   task[c]          playbackTask, the current start or reopen task, or   *)
(*                    NoTask.                                              *)
(*   unwinding[c]     tasks that were cancelled and have not returned.     *)
(*                    Cancellation is cooperative: such a task runs on     *)
(*                    until its next check.                                *)
(*   seekHold[c]      PlaybackSeekHold: its latest generation and whether  *)
(*                    the scrubber is held.  This generation is the        *)
(*                    hold's own, not gen[c].                              *)
(*   budget[c]        restarts SeekRestartBudget still allows.             *)
(*   paused[c]        the user asked for pause.                            *)
(*   proxy[c]         the remote HLS proxy: `slot` is the generation of    *)
(*                    the proxy in remoteHLSProxy (0 for nil), `live`      *)
(*                    the generations whose loopback listener is still     *)
(*                    listening.  A listener outside the slot is one       *)
(*                    being stopped, or a leak.                            *)
(*   pendingStops[c]  pendingStopTasks: tickets for the cleanup that       *)
(*                    waitForPendingStopRequests joins.  Cleanup started   *)
(*                    without a ticket is not joined.                      *)
(*   jellyfinWindow[c] ghost: TRUE between the Jellyfin replacement        *)
(*                    request and the end of the prior session's deferred  *)
(*                    cleanup.  Only the Jellyfin module sets it.          *)
(***************************************************************************)
EXTENDS PlaybackBase

VARIABLES
    gen, itemGen, item, task, unwinding, seekHold, budget, paused, proxy,
    pendingStops, jellyfinWindow

ctlVars ==
    <<gen, itemGen, item, task, unwinding, seekHold, budget, paused, proxy,
      pendingStops, jellyfinWindow>>

-----------------------------------------------------------------------------
(* Vocabulary                                                              *)

ItemStates == {"none", "attached", "detached"}

\* A task: the generation it captured, where it is (the module's own
\* labels), and a session it negotiated and has not yet handed over.
Task(g, pc, s) == [gen |-> g, pc |-> pc, sid |-> s]
NoTask == Task(0, "none", NoSession)

IsTask(t) ==
    /\ t.gen \in Gens
    /\ t.pc \in STRING
    /\ t.sid \in SessionIds \cup {NoSession}

\* Half-second units for PlaybackController's 12 s seek ceiling.
SeekDeadline == 24
SeekHolds == [gen : Nat, held : BOOLEAN, elapsed : 0..SeekDeadline]
NoHold == [gen |-> 0, held |-> FALSE, elapsed |-> 0]
ClearSeekHold(hold) == [hold EXCEPT !.held = FALSE, !.elapsed = 0]

\* The hold uses uptime, independent of AVPlayer rate and whether a scrub
\* view receives a new position. Clearing keeps the generation fence.
SeekHoldAfterPoll(hold, step) ==
    IF hold.elapsed + step >= SeekDeadline THEN ClearSeekHold(hold)
    ELSE [hold EXCEPT !.elapsed = @ + step]

ProxyGens == 1..MaxGeneration
ProxyStates == [slot : Gens, live : SUBSET ProxyGens]
NoProxy == [slot |-> 0, live |-> {}]

\* What a pending stop task waits for.
StopKinds == {"serverStop", "proxyStop", "taskJoin"}

\* A stop request: pass NextStopReq(c, s, g) in the step that sends it,
\* with the incarnation g the controller stored when it started the job.
ServerStopTicket(r) ==
    [kind |-> "serverStop", sid |-> r.sid, gen |-> r.gen, n |-> r.n]
\* proxy.stop(generation:) for the listener of generation g.
ProxyStopTicket(g) ==
    [kind |-> "proxyStop", sid |-> NoSession, gen |-> g, n |-> 0]
\* `await task.value` for the cancelled task that captured generation g.
TaskJoinTicket(g) ==
    [kind |-> "taskJoin", sid |-> NoSession, gen |-> g, n |-> 0]

IsTicket(t) ==
    /\ t.kind \in StopKinds
    /\ t.sid \in SessionIds \cup {NoSession}
    /\ t.gen \in Gens
    /\ t.n \in Nat

ControllerTypeOK ==
    /\ gen \in [Controllers -> Gens]
    /\ itemGen \in [Controllers -> Gens]
    /\ item \in [Controllers -> ItemStates]
    /\ \A c \in Controllers :
        /\ IsTask(task[c])
        /\ \A t \in unwinding[c] : IsTask(t)
        /\ \A t \in pendingStops[c] : IsTicket(t)
    /\ seekHold \in [Controllers -> SeekHolds]
    /\ budget \in [Controllers -> Nat]
    /\ paused \in [Controllers -> BOOLEAN]
    /\ proxy \in [Controllers -> ProxyStates]
    /\ jellyfinWindow \in [Controllers -> BOOLEAN]

BaseTypeOK == ServerTypeOK /\ ControllerTypeOK

\* Every controller starts idle with `restarts` in its budget.
ControllerInit(restarts) ==
    /\ gen = [c \in Controllers |-> 0]
    /\ itemGen = [c \in Controllers |-> 0]
    /\ item = [c \in Controllers |-> "none"]
    /\ task = [c \in Controllers |-> NoTask]
    /\ unwinding = [c \in Controllers |-> {}]
    /\ seekHold = [c \in Controllers |-> NoHold]
    /\ budget = [c \in Controllers |-> restarts]
    /\ paused = [c \in Controllers |-> FALSE]
    /\ proxy = [c \in Controllers |-> NoProxy]
    /\ pendingStops = [c \in Controllers |-> {}]
    /\ jellyfinWindow = [c \in Controllers |-> FALSE]

-----------------------------------------------------------------------------
(* Reading the controller                                                  *)

Upd(f, k, v) == [f EXCEPT ![k] = v]

\* isCurrentPlaybackLifecycle: a continuation that captured g may go on.
IsCurrent(c, g) == gen[c] = g

Detached(c) == IF item[c] = "attached" THEN "detached" ELSE item[c]

\* Tasks still running, including cancelled continuations. A restart moves
\* this set into unwinding before replacing the current slot.
Running(c) == IF task[c] = NoTask THEN unwinding[c] ELSE unwinding[c] \cup {task[c]}
TaskRuns(c, g) == \E t \in Running(c) : t.gen = g

\* Every generation bump replaces or clears the slot. For a running task
\* this checks both cancellation and generation, as acceptsReopenResult does.
IsCurrentTask(c, t) == t = task[c]

\* Listeners that are not the proxy in the slot.
UnslottedListeners(c) == proxy[c].live \ {proxy[c].slot}

TicketSettled(c, t, allowTimeout) ==
    CASE t.kind = "serverStop" -> StopAnswered(c, t.sid, t.gen, t.n, allowTimeout)
      [] t.kind = "proxyStop" -> t.gen \notin proxy[c].live
      [] t.kind = "taskJoin" -> ~TaskRuns(c, t.gen)

TicketDone(c, t) == TicketSettled(c, t, FALSE)

\* waitForPendingStopRequests would return now. A local timeout does
\* not remove the request from the wire.
JoinedWithTimeout(c, allowTimeout) ==
    \A t \in pendingStops[c] : TicketSettled(c, t, allowTimeout)
PendingStopsJoined(c) == JoinedWithTimeout(c, FALSE)

-----------------------------------------------------------------------------
(* Shared task updates. Callers choose the guard and all other state.       *)

\* A late continuation updates or leaves the unwinding set. It cannot replace
\* the current task. NoTask marks completion and is never inserted into a set.
SetTask(c, t, next) ==
    IF IsCurrentTask(c, t)
    THEN task' = Upd(task, c, next) /\ UNCHANGED unwinding
    ELSE /\ unwinding' = Upd(unwinding, c, (unwinding[c] \ {t}) \cup ({next} \ {NoTask}))
         /\ UNCHANGED task

EndTask(c, t) == SetTask(c, t, NoTask)

\* MediaBrowser load() increments the generation and installs the item.
\* Each backend owns its stop order and any change to jellyfinWindow.
AttachCore(c, idle) ==
    /\ gen[c] < MaxGeneration
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ itemGen' = Upd(itemGen, c, gen[c] + 1)
    /\ item' = Upd(item, c, "attached")
    /\ task' = Upd(task, c, NoTask)
    /\ UNCHANGED <<unwinding, pendingStops, idle>>

-----------------------------------------------------------------------------
(* The shared property                                                     *)

\* At most one encoding job the client still owns per controller, and two
\* (the prior job and its replacement) inside Jellyfin's
\* replace-then-clean-up window.  Two jobs under one reused session id
\* count as two.
OneEncoder ==
    \A c \in Controllers :
        Cardinality(Owned(c)) <= IF jellyfinWindow[c] THEN 2 ELSE 1
=============================================================================
