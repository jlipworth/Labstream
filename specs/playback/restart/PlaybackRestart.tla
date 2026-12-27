-------------------------- MODULE PlaybackRestart --------------------------
\* MODELS: Labstream/Shared/Player/PlaybackController.swift
\* MODELS: Labstream/Shared/Player/PlaybackRestartIntent.swift
\* MODELS: Labstream/Shared/Player/PlaybackPositionModels.swift
\* MODELS: Labstream/Shared/Player/PlayerChromeInteraction.swift
\* MODELS: PMSKit/Sources/PMSKit/Transcode/FinalTargetRebuildPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Transcode/AdaptiveBitratePolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/RemoteStreamLifecyclePolicy.swift
\* MODELS: Labstream/Shared/Player/PlaybackSessionSource.swift
\* MODELS: PMSKit/Sources/PMSKit/Playback/PlexSessionExpiryReopenPolicy.swift
\* MODELS: Labstream/Shared/Player/PlaybackController+Streaming.swift
\* MODELS: Labstream/Shared/Player/PlaybackController+Recovery.swift
(***************************************************************************)
(* PlaybackController's restart and cleanup core, with the backend's       *)
(* replacement order abstracted to "stop the prior session, then           *)
(* replace".  The Plex, Emby and Jellyfin orders are their own modules.    *)
(*                                                                         *)
(* Each MainActor run between two awaits is one action.                    *)
(*                                                                         *)
(*   User      UserSeek, UserQuality, UserPause, Retry, Close              *)
(*   Player    Fail, StallWatchdog, StartupDeadline, AbrSwitch,            *)
(*             ObservePlaying, SessionExpiredReopen, HealthyHeartbeat,    *)
(*             ReadyToPlay, ResumeSeekComplete, SeekComplete,              *)
(*             ScrubberTick                                                *)
(*   Timers    SeekSettle (finalTargetSettleTask), RestartSpacingElapsed,  *)
(*             RetryProceeds and                                           *)
(*             RetryBails (failureRetryTask after                          *)
(*             waitForPendingStopRequests)                                 *)
(*   Task      the playbackTask of one start or restart, current or        *)
(*             cancelled and still unwinding:                              *)
(*               awaitStop     waiting for the prior session's stop        *)
(*               negotiate     the start or reopen request is on the wire  *)
(*               negotiated    the server accepted it; the answer is on    *)
(*                             its way back                                *)
(*               standUp       await proxy.standUpLoopback                 *)
(*               oldProxyStop  await oldProxy.stop(generation:), the       *)
(*                             yield the stand-up is split at:             *)
(*                             ProxyStandUp before, ProxyInstall after     *)
(*               stopOwnProxy  await proxy.stop for the task's own proxy   *)
(*               awaitReject   stopRejectedRemoteStream is waiting         *)
(*   Cleanup   ProxyStopRuns (a pendingStopTasks entry stops a listener)   *)
(*   Server    NegotiateLands, ServerAck, ServerFail, ServerDelay          *)
(*                                                                         *)
(* A cancelled task is not removed: cancellation is cooperative, so it     *)
(* stays in `unwinding` and runs to its next check, or to completion once  *)
(* it is past its last one.                                                *)
(*                                                                         *)
(* Every replacement is given a session id the server has not used.  Id    *)
(* reuse is the subject of the Plex and Jellyfin modules; no property      *)
(* here depends on it.                                                     *)
(***************************************************************************)
EXTENDS PlaybackControllerOps, TLC

CONSTANTS
    \* Bounds.
    MaxUserActions,   \* seeks, quality changes, pauses and Retry taps
    RestartBudget,    \* FinalTargetRebuildPolicy.limit: rebuilds in a minute
                      \* before the next one waits longer
    AbrRungs,         \* adaptive-bitrate rungs below the user's cap
    AbrMaxChanges,    \* AdaptiveBitratePolicy.maxChangesPerWindow, inside one
                      \* change window
    AutoRestartBound, \* the most restarts in a row with no user action
    ExpiryRearms,     \* times sustained playback may re-arm the session-expiry
                      \* one-shot (a bound of the model, not of the code)
    RestartRoom,      \* generations a restart reserves: its own bump, its
                      \* load(), and one for a Close or failure after that

    \* What the run includes.
    UserSeeks,        \* the user seeks
    UserPauses,       \* the user pauses and resumes
    ResumeSeeks,      \* an attached item issues the client resume seek
    UsesProxy,        \* a replacement may stand up a loopback proxy
    EnvFails,         \* a negotiation or the player may fail
    AutoRecovery,     \* the stall watchdog, startup-deadline retry and ABR
    SessionExpiry,    \* the Plex session-expiry one-shot reopen (4dea9a26)

    \* The two shapes PlaybackController has for a session's cleanup.
    RejectedResultStopped,
        \* TRUE: reopenRemoteStream.  A result the generation check rejects
        \* is stopped by stopRejectedRemoteStream.  FALSE: startStreaming.
        \* Every check is a bare return.
    StopLatchPerSession,
        \* TRUE: MediaBrowserPlaybackSession.didStop, cleared by the reopen
        \* that installs the next session's callbacks.  FALSE:
        \* sentTranscodeStop, one latch per controller (cleared by retry()
        \* and, since #527, by every restart: FixRestartResetsStopLatch).

    \* Shipping behaviour.  TRUE is the code as it stands.
    StopDetachesFirst,
    AttachChecksGeneration,
    SeekClearChecksGeneration,
    SeekTickStep,          \* 1 for each scrubber poll, 24 to collapse a quiet interval
    SeekHoldMutation,      \* release early, skip the ceiling or keep an earlier target's timer
    ResumeSeekGuarded,
    RetryPreservesPause,
    AtRestartLimit,
        \* What a jump past the limit does.  "wait": it keeps its timer until
        \* an older rebuild leaves the window (the code since #694).
        \* "fail": surfaceFailure (before).  "ignore": it restarts at once.
    RestartsRefillBudget,
        \* TRUE: every other restart hands back the whole limit (before
        \* #538 was fixed).  FALSE: nothing but time does.
    StartupRetryOneShot,
    CleanupClearsProxySlot,
    CloseSendsFinalStop,
    RetryJoinsPendingStops,
    CancelDropsAnswer,
        \* cancelling a playbackTask cancels the URLSession request of
        \* remoteStreamReopener with it: an answer to a request the server
        \* already acted on is lost, the catch's acceptsReopenResult guard
        \* fails and the task returns without stopping the session.  FALSE
        \* is the proposed fix: the request runs without inheriting
        \* cancellation and the rejected result is stopped.
    ExpiryRequiresPlayback, \* FALSE lets a never-played item reopen
    ExpiryRearmTicks,       \* 3 in PlexSessionExpiryReopenPolicy
    ExpiryOneShot,
        \* PlexSessionExpiryReopenPolicy.evaluate consumes the allowance on
        \* .reopen (isArmed = false).  FALSE: every expiry reopens.

    \* Proposed fixes.  FALSE is the code as it stands.
    FixProxyRecheck,
        \* re-check the generation after `await oldProxy.stop` and stop
        \* the new proxy instead of installing it
    FixJoinCancelledTasks,
        \* every playbackTask?.cancel() also appends `await task.value`
        \* to pendingStopTasks, as surfaceFailure does
    FixSettleSurvivesAttach,
        \* load() does not fence out a pending final-target settle.
        \* Shipping since #528 (load() starts the timer again): TRUE is
        \* the code as it stands; FALSE is the old drop.
    FixRestartResetsStopLatch,
        \* every restart clears sentTranscodeStop, not only retry().
        \* Shipping since #527 (beginStreaming clears it): TRUE is the
        \* code as it stands; FALSE is the old latch.
    FixRetryBailClearsTask
        \* failureRetryTask clears itself when its generation check fails
        \* (shipping since #526)

ASSUME /\ MaxUserActions \in Nat
       /\ RestartBudget \in Nat
       /\ SeekTickStep \in {1, SeekDeadline}
       /\ SeekHoldMutation \in {"none", "noCeiling", "oldTimer", "early", "armOnReload", "onlyPlaying"}
       /\ AtRestartLimit \in {"wait", "fail", "ignore"}
       /\ AbrRungs \in Nat
       /\ AbrMaxChanges \in Nat
       /\ AutoRestartBound \in Nat
       /\ ExpiryRearms \in Nat
       /\ ExpiryRearmTicks \in 1..3
       /\ RestartRoom \in {2, 3}
       /\ MaxGeneration >= 2
       /\ \A b \in {UserSeeks, UserPauses, ResumeSeeks, UsesProxy, EnvFails,
                    AutoRecovery, SessionExpiry, ExpiryOneShot, ExpiryRequiresPlayback,
                    RejectedResultStopped,
                    StopLatchPerSession, StopDetachesFirst,
                    AttachChecksGeneration, SeekClearChecksGeneration,
                    ResumeSeekGuarded, RetryPreservesPause,
                    RestartsRefillBudget, StartupRetryOneShot,
                    CleanupClearsProxySlot, CloseSendsFinalStop,
                    RetryJoinsPendingStops, CancelDropsAnswer,
                    FixProxyRecheck,
                    FixJoinCancelledTasks, FixSettleSurvivesAttach,
                    FixRestartResetsStopLatch, FixRetryBailClearsTask} :
              b \in BOOLEAN

VARIABLES
    life,           \* "new", "open", "closed"; "closing" exists only with
                    \* StopDetachesFirst off
    failed,         \* playbackError.isFailed
    cur,            \* the session whose stop callbacks the controller holds
    latch,          \* sentTranscodeStop
    retryGen,       \* failureRetryTask: the generation it captured, 0 for nil
    seekDone,       \* native seek completions queued, by hold generation
    resumeGen,      \* the item generation the resume seek was last issued for
    resumeDone,     \* resume-seek completions queued, by item generation
    playing,        \* the player was told to play and not to pause
    wantPause,      \* ghost: what the user last asked for
    settle,         \* finalTargetSettleTask: its captured generation, 0 for nil
    pendingTarget,  \* FinalTargetRebuildPolicy.pendingOffsetMs is set
    startupArmed,   \* ~startupDeadlineRetryAttempted
    rung,           \* downshifts the adaptive-bitrate policy still has
    abrLeft,        \* changes AdaptiveBitratePolicy still allows in the window
    autoRun,        \* ghost: restarts in a row with no user action
    seekRun,        \* ghost: seek rebuilds still inside the window
    userLeft,       \* user actions left
    starts,         \* tasks started, all controllers: one session id each
    breach,         \* ghost: fencing breaks seen so far
    sawPlayback,   \* hasObservedPlayback for the item installed by load()
    healthyTicks,  \* healthyTicksSinceAttempt belongs to the controller
    expiryArmed,    \* PlexSessionExpiryReopenPolicy.isArmed
    expiryRun,      \* ghost: session-expiry reopens since sustained playback
                    \* last re-armed the one-shot
    rearmsLeft      \* re-arms the bound ExpiryRearms still allows

\* load() clears only sawPlayback. A pause, a Retry or a new item does
\* not reset accumulated heartbeats or grant another automatic reopen.
expiryPolicy == <<expiryArmed, expiryRun, rearmsLeft, healthyTicks>>
expiryVars == <<expiryPolicy, sawPlayback>>

ownVars ==
    <<life, failed, cur, latch, retryGen, seekDone, resumeGen, resumeDone,
      playing, wantPause, settle, pendingTarget, startupArmed, rung, abrLeft, autoRun,
      seekRun, userLeft, starts, breach>>

\* ownVars without settle, for the steps that run beginStreaming's tail.
ownRest ==
    <<life, failed, cur, latch, retryGen, seekDone, resumeGen, resumeDone,
      playing, wantPause, pendingTarget, startupArmed, rung, abrLeft, autoRun,
      seekRun, userLeft, starts, breach>>

\* ownRest without breach, for a rejected result.
ownRejected ==
    <<life, failed, cur, latch, retryGen, seekDone, resumeGen, resumeDone,
      playing, wantPause, pendingTarget, startupArmed, rung, abrLeft, autoRun,
      seekRun, userLeft, starts>>

vars == <<serverVars, ctlVars, ownVars, expiryVars>>

-----------------------------------------------------------------------------
(* Vocabulary                                                              *)

Lives == {"new", "open", "closing", "closed"}

\* The session the controller would stop on Close.  `stopped` is didStop:
\* a stop meant for it has been sent.
NoCur == [sid |-> NoSession, inc |-> 0, stopped |-> TRUE]

TaskPcs ==
    {"awaitStop", "negotiate", "negotiated", "standUp", "oldProxyStop",
     "stopOwnProxy", "awaitReject"}

\* A playbackTask.  `gen` is the generation it captured, and names it.
\* `sid` and `inc` are the job its request created.  `px` is the proxy it
\* stood up (its own generation, 0 for none) and `old` the proxy whose
\* stop it awaits.  `rb` marks a final-target rebuild.
RTask(g, pc, s, i, px, old, rb) ==
    [gen |-> g, pc |-> pc, sid |-> s, inc |-> i, px |-> px, old |-> old,
     rb |-> rb]

IsRTask(t) ==
    /\ DOMAIN t = {"gen", "pc", "sid", "inc", "px", "old", "rb"}
    /\ t.gen \in 1..MaxGeneration
    /\ t.pc \in TaskPcs
    /\ t.sid \in SessionIds \cup {NoSession}
    /\ t.inc \in Gens /\ t.px \in Gens /\ t.old \in Gens
    /\ t.rb \in BOOLEAN

\* A fencing break: its kind and, for a proxy the yield race touched, the
\* generation of that proxy (0 otherwise).
B(kind) == <<kind, 0>>
\* A session whose answer was lost to cancellation is marked with its id
\* (ids are never reused here, so the id names the job).
BreachKinds ==
    ({"staleAttach", "staleSeekRelease", "staleResume", "retryBeforeJoin",
      "yieldRace"} \X {0})
    \cup ({"racedProxy"} \X ProxyGens)
    \cup ({"lostAnswer"} \X SessionIds)

\* At most one hold generation per user action plus one at a restart
\* and one when its tail redispatches a pending target. Saturating this
\* counter could let an older native seek clear a newer hold at the bound.
SeekGens == 0..(MaxUserActions + 2 * MaxGeneration)

TypeOK ==
    /\ BaseTypeOK
    /\ \A c \in Controllers : seekHold[c].gen \in SeekGens
    /\ budget \in [Controllers -> 0..RestartBudget]
    /\ life \in [Controllers -> Lives]
    /\ failed \in [Controllers -> BOOLEAN]
    /\ cur \in [Controllers ->
                   [sid : SessionIds \cup {NoSession}, inc : Gens,
                    stopped : BOOLEAN]]
    /\ latch \in [Controllers -> BOOLEAN]
    /\ retryGen \in [Controllers -> Gens]
    /\ seekDone \in [Controllers -> SUBSET SeekGens]
    /\ resumeGen \in [Controllers -> Gens]
    /\ resumeDone \in [Controllers -> SUBSET Gens]
    /\ playing \in [Controllers -> BOOLEAN]
    /\ wantPause \in [Controllers -> BOOLEAN]
    /\ settle \in [Controllers -> Gens]
    /\ pendingTarget \in [Controllers -> BOOLEAN]
    /\ startupArmed \in [Controllers -> BOOLEAN]
    /\ rung \in [Controllers -> 0..AbrRungs]
    /\ abrLeft \in [Controllers -> 0..AbrMaxChanges]
    /\ autoRun \in [Controllers -> Nat]
    /\ seekRun \in [Controllers -> Nat]
    /\ userLeft \in [Controllers -> 0..MaxUserActions]
    /\ starts \in 0..Cardinality(SessionIds)
    /\ breach \in [Controllers -> SUBSET BreachKinds]
    /\ sawPlayback \in [Controllers -> BOOLEAN]
    /\ healthyTicks \in [Controllers -> 0..2]
    /\ expiryArmed \in [Controllers -> BOOLEAN]
    /\ expiryRun \in [Controllers -> Nat]
    /\ rearmsLeft \in [Controllers -> 0..ExpiryRearms]
    /\ \A c \in Controllers :
          /\ task[c] = NoTask \/ IsRTask(task[c])
          /\ \A t \in unwinding[c] : IsRTask(t)

Init ==
    /\ ServerInit
    /\ ControllerInit(RestartBudget)
    /\ life = [c \in Controllers |-> "new"]
    /\ failed = [c \in Controllers |-> FALSE]
    /\ cur = [c \in Controllers |-> NoCur]
    /\ latch = [c \in Controllers |-> FALSE]
    /\ retryGen = [c \in Controllers |-> 0]
    /\ seekDone = [c \in Controllers |-> {}]
    /\ resumeGen = [c \in Controllers |-> 0]
    /\ resumeDone = [c \in Controllers |-> {}]
    /\ playing = [c \in Controllers |-> FALSE]
    /\ wantPause = [c \in Controllers |-> FALSE]
    /\ settle = [c \in Controllers |-> 0]
    /\ pendingTarget = [c \in Controllers |-> FALSE]
    /\ startupArmed = [c \in Controllers |-> TRUE]
    /\ rung = [c \in Controllers |-> AbrRungs]
    /\ abrLeft = [c \in Controllers |-> AbrMaxChanges]
    /\ autoRun = [c \in Controllers |-> 0]
    /\ seekRun = [c \in Controllers |-> 0]
    /\ userLeft = [c \in Controllers |-> MaxUserActions]
    /\ starts = 0
    /\ breach = [c \in Controllers |-> {}]
    /\ sawPlayback = [c \in Controllers |-> FALSE]
    /\ healthyTicks = [c \in Controllers |-> 0]
    /\ expiryArmed = [c \in Controllers |-> TRUE]
    /\ expiryRun = [c \in Controllers |-> 0]
    /\ rearmsLeft = [c \in Controllers |-> ExpiryRearms]

-----------------------------------------------------------------------------
(* Reading the controller                                                  *)

\* FinalTargetRebuildPolicy.activeGeneration is set.  beginStreaming,
\* surfaceFailure and stop() clear it whenever they cancel the task.
RebuildActive(c) == task[c] # NoTask /\ task[c].rb

\* Every seek, including a new target during a drag, re-arms the ceiling.
HoldBegin(c) ==
    [gen |-> seekHold[c].gen + 1, held |-> TRUE,
     elapsed |-> IF SeekHoldMutation = "oldTimer" THEN seekHold[c].elapsed ELSE 0]
HoldClear(c) == ClearSeekHold(seekHold[c])

InFlightStops(c, s, i) ==
    {r \in StopsFor(c, s, i) : r.status = "inFlight"}

\* A wait for the stops meant for job i of s is over: each has an answer,
\* or the bounded wait gave up.
StopWaitOver(c, s, i) ==
    \A r \in StopsFor(c, s, i) : r.status # "inFlight" \/ r.late

-----------------------------------------------------------------------------
(* Pieces shared by several actions                                        *)

\* The breach set after the current task is cancelled: cancelling it at
\* the `await oldProxy.stop` yield is the race of suspect 1.
CancelBreach(c) ==
    IF task[c] # NoTask /\ task[c].pc = "oldProxyStop"
    THEN breach[c] \cup {B("yieldRace"), <<"racedProxy", task[c].px>>}
    ELSE breach[c]

\* The ticket the proposed fix adds when a task is cancelled.
CancelJoin(c) ==
    IF FixJoinCancelledTasks /\ task[c] # NoTask
    THEN {TaskJoinTicket(task[c].gen)}
    ELSE {}

\* beginStreaming's tail, which runs when a final-target rebuild task
\* returns, cancelled or not: a target recorded meanwhile is consumed and
\* scheduled again (scheduleFinalTargetRebuild), under generation g.
TailFires(c, t, failedNow) == t.rb /\ pendingTarget[c] /\ ~failedNow

Tail(c, t, failedNow, g) ==
    IF TailFires(c, t, failedNow)
    THEN /\ settle' = Upd(settle, c, g)
         /\ seekHold' = Upd(seekHold, c, HoldBegin(c))
    ELSE UNCHANGED <<settle, seekHold>>

\* The bounds leave room for one more task: a generation for the restart,
\* one for its load(), one for a Close or failure after the load()
\* (RestartRoom = 3), and a session id.  With RestartRoom = 2 the last
\* attach the bound allows leaves no generation for Close
\* (Mutant-RestartRoomTwo).
RoomToRestart(c) ==
    /\ gen[c] + RestartRoom <= MaxGeneration
    /\ starts < Cardinality(SessionIds)

\* playbackTask?.cancel(), playbackGeneration += 1, detach, and the new
\* task: the part beginStreaming and reopenRemoteStream share.  The prior
\* session's stop goes out here and the task waits for it.  The caller
\* sets budget, pendingTarget, seekRun, startupArmed, rung, autoRun,
\* userLeft, retryGen, latch, failed, paused and breach.
PlexStreaming == ~RejectedResultStopped /\ ~StopLatchPerSession

RestartCore(c, rb) ==
    /\ RoomToRestart(c)
    /\ starts' = starts + 1
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ unwinding' = Upd(unwinding, c, Running(c))
    /\ task' = Upd(task, c,
           RTask(gen[c] + 1,
                 IF cur[c] = NoCur THEN "negotiate" ELSE "awaitStop",
                 NoSession, 0, 0, 0, rb))
    /\ pendingStops' = Upd(pendingStops, c, pendingStops[c] \cup CancelJoin(c))
    /\ IF cur[c] # NoCur /\ ~cur[c].stopped
       THEN /\ SendStopFor(c, cur[c].sid, cur[c].inc)
            /\ cur' = Upd(cur, c, [cur[c] EXCEPT !.stopped = TRUE])
       ELSE UNCHANGED <<serverVars, cur>>
    /\ item' = Upd(item, c, Detached(c))
    /\ playing' = Upd(playing, c, FALSE)
    /\ settle' = Upd(settle, c, 0)
    \* reopenRemoteStream and a final-target rebuild dispatch a hold.
    \* Plex beginStreaming alone does not start or renew a seek timer.
    /\ IF rb \/ ~PlexStreaming \/ SeekHoldMutation = "armOnReload"
       THEN seekHold' = Upd(seekHold, c, HoldBegin(c))
       ELSE UNCHANGED seekHold
    /\ UNCHANGED <<itemGen, proxy, jellyfinWindow, life, seekDone, resumeGen,
                   resumeDone, wantPause>>

\* The steps of a PlaybackRestartPlan every intent has: resetFinalTarget
\* and rearmStartupDeadlineRetry.  The rebuilds of the last minute stay
\* counted, whoever asked for the restart (#538).
PlanReset(c) ==
    /\ budget' = Upd(budget, c,
           IF RestartsRefillBudget THEN RestartBudget ELSE budget[c])
    /\ pendingTarget' = Upd(pendingTarget, c, FALSE)
    /\ UNCHANGED seekRun

\* sendTranscodeStop / stopRemoteSessionIfNeeded would send a stop now.
FinalStopNeeded(c) ==
    /\ cur[c] # NoCur /\ ~cur[c].stopped
    /\ StopLatchPerSession \/ ~latch[c]

\* What pendingStopTasks gains: the stop sent now, and a stop already in
\* flight for the same session (Emby's beginFinalStop joins the barrier;
\* Plex sends the stop again under the same id).
FinalStopTickets(c) ==
    (IF FinalStopNeeded(c)
     THEN {ServerStopTicket(NextStopReq(c, cur[c].sid, cur[c].inc))}
     ELSE {})
    \cup (IF cur[c] = NoCur THEN {}
          ELSE {ServerStopTicket(r) :
                    r \in InFlightStops(c, cur[c].sid, cur[c].inc)})

\* What stop() and surfaceFailure share.  `inTask`: the failure is raised
\* by the current task itself, which then returns.  `join`: the cancelled
\* task is appended to pendingStopTasks.  `send`: server stops go out.
Terminal(c, inTask, join, send) ==
    /\ gen[c] < MaxGeneration
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ unwinding' =
           IF inTask THEN unwinding
           ELSE Upd(unwinding, c, Running(c))
    /\ task' = Upd(task, c, NoTask)
    /\ pendingStops' = Upd(pendingStops, c,
           pendingStops[c]
           \cup (IF join /\ task[c] # NoTask
                 THEN {TaskJoinTicket(task[c].gen)} ELSE {})
           \cup (IF CleanupClearsProxySlot /\ proxy[c].slot # 0
                 THEN {ProxyStopTicket(proxy[c].slot)} ELSE {})
           \cup (IF send THEN FinalStopTickets(c) ELSE {}))
    /\ proxy' = Upd(proxy, c,
           IF CleanupClearsProxySlot
           THEN [proxy[c] EXCEPT !.slot = 0] ELSE proxy[c])
    /\ IF send /\ FinalStopNeeded(c)
       THEN /\ SendStopFor(c, cur[c].sid, cur[c].inc)
            /\ cur' = Upd(cur, c, [cur[c] EXCEPT !.stopped = TRUE])
       ELSE UNCHANGED <<serverVars, cur>>
    /\ latch' = Upd(latch, c, send \/ latch[c])
    /\ seekHold' = Upd(seekHold, c, HoldClear(c))
    /\ settle' = Upd(settle, c, 0)
    /\ PlanReset(c)
    /\ playing' = Upd(playing, c, FALSE)
    /\ breach' = Upd(breach, c, IF inTask THEN breach[c] ELSE CancelBreach(c))

\* surfaceFailure, past its `guard !playbackError.isFailed`.  Playback
\* stays open, so the bound keeps a generation for the Close after it.
SurfaceFailure(c, inTask) ==
    /\ gen[c] + RestartRoom - 1 <= MaxGeneration
    /\ Terminal(c, inTask, TRUE, TRUE)
    /\ failed' = Upd(failed, c, TRUE)
    /\ item' = Upd(item, c, Detached(c))
    /\ UNCHANGED <<itemGen, paused, jellyfinWindow, life, retryGen, seekDone,
                   resumeGen, resumeDone, wantPause, startupArmed, rung, abrLeft,
                   autoRun, userLeft, starts>>

\* load(): the task hands its session to the controller and attaches the
\* item.  load() bumps playbackGeneration again and clears playbackError.
Attach(c, t, proxyNew) ==
    /\ gen[c] < MaxGeneration
    /\ LET g == gen[c] + 1 IN
       /\ gen' = Upd(gen, c, g)
       /\ itemGen' = Upd(itemGen, c, g)
       /\ IF TailFires(c, t, FALSE)
          THEN /\ settle' = Upd(settle, c, g)
               /\ seekHold' = Upd(seekHold, c, HoldBegin(c))
          ELSE /\ settle' = Upd(settle, c,
                      IF FixSettleSurvivesAttach /\ settle[c] # 0
                      THEN g ELSE settle[c])
               /\ UNCHANGED seekHold
    /\ item' = Upd(item, c, "attached")
    /\ cur' = Upd(cur, c, [sid |-> t.sid, inc |-> t.inc, stopped |-> FALSE])
    /\ failed' = Upd(failed, c, FALSE)
    /\ playing' = Upd(playing, c, ~paused[c])
    /\ proxy' = Upd(proxy, c, proxyNew)
    /\ EndTask(c, t)
    /\ breach' = Upd(breach, c,
           IF IsCurrentTask(c, t) THEN breach[c]
           ELSE breach[c] \cup {B("staleAttach")})
    /\ UNCHANGED <<serverVars, budget, paused, pendingStops, jellyfinWindow,
                   life, latch, retryGen, seekDone, resumeGen, resumeDone,
                   wantPause, pendingTarget, startupArmed, rung, abrLeft, autoRun,
                   seekRun, userLeft, starts>>

\* A cancelled task finds its result rejected.  reopenRemoteStream stops
\* the session it negotiated and waits; startStreaming returns.
Reject(c, t, proxyNew, breachNew) ==
    /\ proxy' = Upd(proxy, c, proxyNew)
    /\ breach' = Upd(breach, c, breachNew)
    /\ IF RejectedResultStopped
       THEN /\ SendStopFor(c, t.sid, t.inc)
            /\ SetTask(c, t, [t EXCEPT !.pc = "awaitReject"])
            /\ UNCHANGED <<settle, seekHold>>
       ELSE /\ EndTask(c, t)
            /\ Tail(c, t, failed[c], gen[c])
            /\ UNCHANGED serverVars
    /\ UNCHANGED <<gen, itemGen, item, budget, paused, pendingStops,
                   jellyfinWindow, ownRejected>>

-----------------------------------------------------------------------------
(* User                                                                    *)

\* start(), and beginStreaming or beginRemoteStream.
Start(c) ==
    /\ UNCHANGED expiryVars
    /\ life[c] = "new"
    /\ starts < Cardinality(SessionIds)
    /\ starts' = starts + 1
    /\ life' = Upd(life, c, "open")
    /\ gen' = Upd(gen, c, 1)
    /\ task' = Upd(task, c, RTask(1, "negotiate", NoSession, 0, 0, 0, FALSE))
    /\ UNCHANGED <<serverVars, itemGen, item, unwinding, seekHold, budget,
                   paused, proxy, pendingStops, jellyfinWindow, failed, cur,
                   latch, retryGen, seekDone, resumeGen, resumeDone, playing,
                   wantPause, settle, pendingTarget, startupArmed, rung, abrLeft,
                   autoRun, seekRun, userLeft, breach>>

\* reload(bitrateKbps:), and the audio and subtitle track changes: an
\* intent other than explicitRetry.  Nothing here asks whether playback
\* has failed, and the plan does not clear the error.
\* The historical #526 trace predates the overlay-error reset fixed in #552.
KeepOverlayErrorDuringRestart == FALSE
HistoricalOverlayError == TRUE

UserQuality(c) ==
    /\ UNCHANGED expiryVars
    /\ life[c] = "open"
    /\ userLeft[c] > 0
    /\ RestartCore(c, FALSE)
    /\ PlanReset(c)
    /\ startupArmed' = Upd(startupArmed, c, TRUE)
    /\ rung' = Upd(rung, c, AbrRungs)
    /\ abrLeft' = Upd(abrLeft, c, AbrMaxChanges)
    /\ autoRun' = Upd(autoRun, c, 0)
    /\ userLeft' = Upd(userLeft, c, userLeft[c] - 1)
    /\ retryGen' = Upd(retryGen, c, 0)
    /\ latch' = Upd(latch, c,
           IF FixRestartResetsStopLatch THEN FALSE ELSE latch[c])
    /\ breach' = Upd(breach, c, CancelBreach(c))
    /\ failed' = Upd(failed, c, KeepOverlayErrorDuringRestart /\ failed[c])
    /\ UNCHANGED paused

\* performUserSeek with a target AVPlayer can seek to itself (in the
\* buffer, on a lane that never reopens to seek, or after a failure):
\* hold the scrubber and wait for the completion handler.  The settle
\* timer is cancelled.  The Swift leaves the recorded target behind, but
\* nothing reads it before the next seek or reset overwrites it: only a
\* running rebuild's tail could, and while one runs there is no item to
\* seek natively.  The model clears it.
UserSeekNative(c) ==
    /\ ~RebuildActive(c)
    /\ seekHold' = Upd(seekHold, c, HoldBegin(c))
    /\ seekDone' = Upd(seekDone, c, seekDone[c] \cup {seekHold[c].gen + 1})
    /\ settle' = Upd(settle, c, 0)
    /\ pendingTarget' = Upd(pendingTarget, c, FALSE)

\* performUserSeek out of the buffer: record the target and arm the
\* debounced rebuild, which captures playbackGeneration.
UserSeekRebuild(c) ==
    /\ ~failed[c]
    /\ seekHold' = Upd(seekHold, c, HoldBegin(c))
    /\ pendingTarget' = Upd(pendingTarget, c, TRUE)
    /\ settle' = Upd(settle, c, gen[c])
    /\ UNCHANGED seekDone

UserSeek(c) ==
    /\ UNCHANGED expiryVars
    /\ UserSeeks
    /\ life[c] = "open"
    /\ userLeft[c] > 0
    /\ UserSeekNative(c) \/ UserSeekRebuild(c)
    /\ startupArmed' = Upd(startupArmed, c, TRUE)
    /\ autoRun' = Upd(autoRun, c, 0)
    /\ userLeft' = Upd(userLeft, c, userLeft[c] - 1)
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, budget,
                   paused, proxy, pendingStops, jellyfinWindow, life, failed,
                   cur, latch, retryGen, resumeGen, resumeDone, playing,
                   wantPause, rung, abrLeft, seekRun, starts, breach>>

\* requestPause and requestPlay.
UserPause(c) ==
    /\ UNCHANGED expiryVars
    /\ UserPauses
    /\ life[c] = "open"
    /\ userLeft[c] > 0
    /\ paused' = Upd(paused, c, ~paused[c])
    /\ wantPause' = Upd(wantPause, c, ~paused[c])
    /\ playing' = Upd(playing, c, paused[c] /\ item[c] = "attached")
    /\ userLeft' = Upd(userLeft, c, userLeft[c] - 1)
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, seekHold,
                   budget, proxy, pendingStops, jellyfinWindow, life, failed,
                   cur, latch, retryGen, seekDone, resumeGen, resumeDone,
                   settle, pendingTarget, startupArmed, rung, abrLeft, autoRun,
                   seekRun, starts, breach>>

\* retry(): start failureRetryTask, which first joins pendingStopTasks.
Retry(c) ==
    /\ UNCHANGED expiryVars
    /\ life[c] = "open"
    /\ failed[c]
    /\ retryGen[c] = 0
    /\ userLeft[c] > 0
    /\ RoomToRestart(c)
    /\ retryGen' = Upd(retryGen, c, gen[c])
    /\ userLeft' = Upd(userLeft, c, userLeft[c] - 1)
    /\ UNCHANGED <<serverVars, ctlVars, life, failed, cur, latch, seekDone,
                   resumeGen, resumeDone, playing, wantPause, settle,
                   pendingTarget, startupArmed, rung, abrLeft, autoRun, seekRun,
                   starts, breach>>

\* failureRetryTask after `await waitForPendingStopRequests()`:
\* restartAtCurrentPosition with the explicitRetry plan.
RetryProceeds(c) ==
    /\ UNCHANGED expiryVars
    /\ retryGen[c] # 0
    /\ retryGen[c] = gen[c]
    /\ RetryJoinsPendingStops => PendingStopsJoined(c)
    /\ RestartCore(c, FALSE)
    /\ PlanReset(c)
    /\ startupArmed' = Upd(startupArmed, c, TRUE)
    /\ rung' = Upd(rung, c, AbrRungs)
    /\ abrLeft' = Upd(abrLeft, c, AbrMaxChanges)
    /\ autoRun' = Upd(autoRun, c, 0)
    /\ retryGen' = Upd(retryGen, c, 0)
    /\ latch' = Upd(latch, c, FALSE)
    /\ failed' = Upd(failed, c, FALSE)
    /\ paused' = Upd(paused, c, RetryPreservesPause /\ paused[c])
    /\ breach' = Upd(breach, c,
           CancelBreach(c)
           \cup (IF PendingStopsJoined(c) THEN {} ELSE {B("retryBeforeJoin")}))
    /\ UNCHANGED userLeft

\* failureRetryTask wakes to a generation that is no longer the one it
\* captured, without having been cancelled: a restart begun before the
\* Retry tap reached load().  Since #526 the task clears failureRetryTask
\* before its generation check, so it ends here.  With the fix off
\* (FixRetryBailClearsTask = FALSE, the code before #526) it returned at
\* the guard with the slot still set, which is no step at all, and
\* retry() refused every later tap (Faithful-RetryWedgedByAttach-off).
RetryBails(c) ==
    /\ UNCHANGED expiryVars
    /\ FixRetryBailClearsTask
    /\ retryGen[c] # 0
    /\ retryGen[c] # gen[c]
    /\ RetryJoinsPendingStops => PendingStopsJoined(c)
    /\ retryGen' = Upd(retryGen, c, 0)
    /\ UNCHANGED <<serverVars, ctlVars, life, failed, cur, latch, seekDone,
                   resumeGen, resumeDone, playing, wantPause, settle,
                   pendingTarget, startupArmed, rung, abrLeft, autoRun, seekRun,
                   userLeft, starts, breach>>

\* stop().  With StopDetachesFirst off (the order before #327) the server
\* stops go out first and the item is released in a later step.
Close(c) ==
    /\ UNCHANGED expiryVars
    /\ life[c] = "open"
    /\ Terminal(c, FALSE, FixJoinCancelledTasks, CloseSendsFinalStop)
    /\ life' = Upd(life, c, IF StopDetachesFirst THEN "closed" ELSE "closing")
    /\ item' = Upd(item, c, IF StopDetachesFirst THEN Detached(c) ELSE item[c])
    /\ retryGen' = Upd(retryGen, c, 0)
    /\ UNCHANGED <<itemGen, paused, jellyfinWindow, failed, seekDone,
                   resumeGen, resumeDone, wantPause, startupArmed, rung, abrLeft,
                   autoRun, userLeft, starts>>

CloseDetach(c) ==
    /\ UNCHANGED expiryVars
    /\ life[c] = "closing"
    /\ life' = Upd(life, c, "closed")
    /\ item' = Upd(item, c, Detached(c))
    /\ UNCHANGED <<serverVars, gen, itemGen, task, unwinding, seekHold,
                   budget, paused, proxy, pendingStops, jellyfinWindow,
                   failed, cur, latch, retryGen, seekDone, resumeGen,
                   resumeDone, playing, wantPause, settle, pendingTarget,
                   startupArmed, rung, abrLeft, autoRun, seekRun, userLeft, starts,
                   breach>>

-----------------------------------------------------------------------------
(* Player and timers                                                       *)

\* The item fails, or the reconnect or preparation watchdog fires:
\* handlePlaybackFailure, surfaceReconnectTimeout,
\* handleItemPreparationTimeout.
Fail(c) ==
    /\ UNCHANGED expiryVars
    /\ EnvFails
    /\ life[c] = "open"
    /\ ~failed[c]
    /\ item[c] = "attached" \/ task[c] # NoTask
    /\ SurfaceFailure(c, FALSE)

\* handleStallTimeout: a downshift while the adaptive-bitrate policy has a
\* lower rung and a change left in its window (intent adaptiveBitrate),
\* then the Retry overlay.
StallWatchdog(c) ==
    /\ UNCHANGED expiryVars
    /\ AutoRecovery
    /\ life[c] = "open"
    /\ item[c] = "attached"
    /\ ~failed[c] /\ ~paused[c]
    /\ IF rung[c] > 0 /\ abrLeft[c] > 0
       THEN /\ RestartCore(c, FALSE)
            /\ PlanReset(c)
            /\ startupArmed' = Upd(startupArmed, c, TRUE)
            /\ rung' = Upd(rung, c, rung[c] - 1)
            /\ abrLeft' = Upd(abrLeft, c, abrLeft[c] - 1)
            /\ autoRun' = Upd(autoRun, c, autoRun[c] + 1)
            /\ breach' = Upd(breach, c, CancelBreach(c))
            /\ UNCHANGED <<failed, paused, latch, retryGen, userLeft>>
       ELSE SurfaceFailure(c, FALSE)

\* attemptStartupDeadlineRetry: one reopen per armed allowance, then the
\* Retry overlay.  It is not a restart intent: nothing re-arms it here.
StartupDeadline(c) ==
    /\ UNCHANGED expiryVars
    /\ AutoRecovery
    /\ life[c] = "open"
    /\ item[c] = "attached"
    /\ ~failed[c]
    /\ IF startupArmed[c]
       THEN /\ RestartCore(c, FALSE)
            /\ PlanReset(c)
            /\ startupArmed' = Upd(startupArmed, c, ~StartupRetryOneShot)
            /\ autoRun' = Upd(autoRun, c, autoRun[c] + 1)
            /\ breach' = Upd(breach, c, CancelBreach(c))
            /\ UNCHANGED <<failed, paused, latch, retryGen, userLeft, rung, abrLeft>>
       ELSE SurfaceFailure(c, FALSE)

\* maybeAdaptBitrateAfterHealthyPlayback: an upshift, while the policy
\* has a change left in its window.  It is not user intent: the run of
\* unattended restarts goes on, bounded by AdaptiveBitratePolicy's
\* maxChangesPerWindow (only reload and explicitRetry reset the policy).
AbrSwitch(c) ==
    /\ UNCHANGED expiryVars
    /\ AutoRecovery
    /\ life[c] = "open"
    /\ item[c] = "attached"
    /\ ~failed[c] /\ ~paused[c] /\ playing[c]
    /\ rung[c] < AbrRungs
    /\ abrLeft[c] > 0
    /\ RestartCore(c, FALSE)
    /\ PlanReset(c)
    /\ startupArmed' = Upd(startupArmed, c, TRUE)
    /\ rung' = Upd(rung, c, rung[c] + 1)
    /\ abrLeft' = Upd(abrLeft, c, abrLeft[c] - 1)
    /\ autoRun' = Upd(autoRun, c, autoRun[c] + 1)
    /\ breach' = Upd(breach, c, CancelBreach(c))
    /\ UNCHANGED <<failed, paused, latch, retryGen, userLeft>>

\* The Plex session-expiry one-shot (attemptSessionExpiredReopen, commit
\* 4dea9a26).  PMS reaped the transcode job, so the current item's segment
\* requests fail with HTTP 404/410 (handlePlaybackFailure, or the
\* delivery-error budget of the error-log observer).  Both callers first
\* pass isCurrentObservedItem, so only the current item of the current
\* generation reports it: itemGen = gen, which also means no restart is
\* in flight.  attemptSessionExpiredReopen then needs !playbackError.isFailed
\* and PlexSessionExpiryReopenPolicy.evaluate: Plex streaming, a session-gone
\* status, hasObservedPlayback and an armed allowance.  An armed allowance
\* is consumed and the controller calls restartAtCurrentPosition(intent:
\* .sessionExpiredReopen).  Because playback has not failed, that is
\* performRestartAtCurrentPosition directly (no failureRetryTask join) and
\* then beginStreaming(stoppingPreviousTranscode: true): the same
\* replacement as a quality change, with the playbackTask cancelled, the
\* generation bumped, sentTranscodeStop cleared and the prior job stopped
\* before the replacement starts.  Its plan is adaptiveBitrate's
\* (resetFinalTarget, rearmStartupDeadlineRetry, removeObservers, the Plex
\* control client preserved): not user intent, and the adaptive-bitrate
\* policy is not reset.  Pause intent is kept.  An allowance already used
\* surfaces the failure (Retry overlay).
\*
ExpiryItem(c) ==
    /\ SessionExpiry
    /\ PlexStreaming
    /\ life[c] = "open" /\ ~failed[c]
    /\ item[c] = "attached" /\ itemGen[c] = gen[c]

\* Telling the player to play need not produce a .playing observation.
\* handleTimeControlBuffering records the first one for this load.
ObservePlaying(c) ==
    /\ ExpiryItem(c) /\ playing[c] /\ ~sawPlayback[c]
    /\ sawPlayback' = Upd(sawPlayback, c, TRUE)
    /\ UNCHANGED <<serverVars, ctlVars, ownVars, expiryPolicy>>

SessionExpiredReopen(c) ==
    /\ ExpiryItem(c)
    /\ IF expiryArmed[c] /\ (sawPlayback[c] \/ ~ExpiryRequiresPlayback)
       THEN /\ RestartCore(c, FALSE)
            /\ PlanReset(c)
            /\ startupArmed' = Upd(startupArmed, c, TRUE)
            /\ autoRun' = Upd(autoRun, c, autoRun[c] + 1)
            /\ retryGen' = Upd(retryGen, c, 0)
            /\ latch' = Upd(latch, c,
                   IF FixRestartResetsStopLatch THEN FALSE ELSE latch[c])
            /\ breach' = Upd(breach, c, CancelBreach(c))
            /\ expiryArmed' = Upd(expiryArmed, c, ~ExpiryOneShot)
            /\ healthyTicks' = Upd(healthyTicks, c, 0)
            /\ UNCHANGED sawPlayback
            /\ expiryRun' = Upd(expiryRun, c, expiryRun[c] + 1)
            /\ UNCHANGED <<failed, paused, userLeft, rung, abrLeft, rearmsLeft>>
       ELSE /\ SurfaceFailure(c, FALSE)
            /\ UNCHANGED expiryVars

\* One periodic observer callback while the current item is genuinely
\* playing. This callback reads timeControlStatus independently of the
\* .playing observation above. Paused or stalled time adds no ticks.
HealthyHeartbeat(c) ==
    /\ ExpiryItem(c) /\ playing[c]
    /\ ~expiryArmed[c] /\ rearmsLeft[c] > 0
    /\ IF healthyTicks[c] + 1 >= ExpiryRearmTicks
       THEN /\ expiryArmed' = Upd(expiryArmed, c, TRUE)
            /\ expiryRun' = Upd(expiryRun, c, 0)
            /\ rearmsLeft' = Upd(rearmsLeft, c, rearmsLeft[c] - 1)
            /\ healthyTicks' = Upd(healthyTicks, c, 0)
       ELSE /\ healthyTicks' = Upd(healthyTicks, c, healthyTicks[c] + 1)
            /\ UNCHANGED <<expiryArmed, expiryRun, rearmsLeft>>
    /\ UNCHANGED <<serverVars, ctlVars, ownVars, sawPlayback>>

\* The .readyToPlay observer issues the client resume seek, once per item.
ReadyToPlay(c) ==
    /\ UNCHANGED expiryVars
    /\ ResumeSeeks
    /\ life[c] = "open"
    /\ item[c] = "attached"
    /\ resumeGen[c] # itemGen[c]
    /\ resumeGen' = Upd(resumeGen, c, itemGen[c])
    /\ resumeDone' = Upd(resumeDone, c, resumeDone[c] \cup {itemGen[c]})
    /\ UNCHANGED <<serverVars, ctlVars, life, failed, cur, latch, retryGen,
                   seekDone, playing, wantPause, settle, pendingTarget,
                   startupArmed, rung, abrLeft, autoRun, seekRun, userLeft, starts,
                   breach>>

\* The resume seek's completion: resumeAfterCompletedSeek, after
\* isCurrentObservedItem.
ResumeSeekComplete(c, g) ==
    /\ UNCHANGED expiryVars
    /\ g \in resumeDone[c]
    /\ resumeDone' = Upd(resumeDone, c, resumeDone[c] \ {g})
    /\ LET isCurrent == item[c] = "attached" /\ itemGen[c] = g /\ gen[c] = g
           resumes == IF ResumeSeekGuarded THEN isCurrent /\ ~paused[c]
                      ELSE TRUE
       IN /\ playing' = Upd(playing, c,
                 IF resumes THEN item[c] = "attached" ELSE playing[c])
          /\ breach' = Upd(breach, c,
                 IF resumes /\ ~isCurrent
                 THEN breach[c] \cup {B("staleResume")} ELSE breach[c])
    /\ UNCHANGED <<serverVars, ctlVars, life, failed, cur, latch, retryGen,
                   seekDone, resumeGen, wantPause, settle, pendingTarget,
                   startupArmed, rung, abrLeft, autoRun, seekRun, userLeft, starts>>

\* A native seek's completion handler: clearSeekHold(ifGeneration:).
SeekComplete(c, g) ==
    /\ UNCHANGED expiryVars
    /\ g \in seekDone[c]
    /\ seekDone' = Upd(seekDone, c, seekDone[c] \ {g})
    /\ LET releases ==
               /\ seekHold[c].held
               /\ SeekClearChecksGeneration => seekHold[c].gen = g
       IN /\ seekHold' = Upd(seekHold, c,
                 IF releases THEN HoldClear(c) ELSE seekHold[c])
          /\ breach' = Upd(breach, c,
                 IF releases /\ seekHold[c].gen # g
                 THEN breach[c] \cup {B("staleSeekRelease")} ELSE breach[c])
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, budget,
                   paused, proxy, pendingStops, jellyfinWindow, life, failed,
                   cur, latch, retryGen, resumeGen, resumeDone, playing,
                   wantPause, settle, pendingTarget, startupArmed, rung, abrLeft,
                   autoRun, seekRun, userLeft, starts>>

\* A ready/tick observation can see the clock reach the target. A
\* seek completion has a separate generation check (SeekComplete).
PollHold(c, next) ==
    /\ seekHold[c].held
    /\ seekHold' = Upd(seekHold, c, next)
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, budget,
                   paused, proxy, pendingStops, jellyfinWindow, ownVars, expiryVars>>

\* While a jump waits on Plex the old scene still plays, so its clock and
\* its .playing say nothing about that jump (isJumpWaiting).
JumpWaiting(c) == PlexStreaming /\ settle[c] # 0 /\ settle[c] = gen[c] /\ pendingTarget[c]

SeekLanded(c) ==
    /\ item[c] = "attached"
    /\ ~JumpWaiting(c)
    /\ PollHold(c, HoldClear(c))

\* tickCustomScrubberClock checks elapsed uptime even while not playing.
\* Fairness is on observation. It cannot force a missing release.
ScrubberTick(c) ==
    /\ (SeekHoldMutation # "onlyPlaying" \/ playing[c])
    /\ LET hold == seekHold[c]
           age == hold.elapsed + SeekTickStep
       IN PollHold(c,
              CASE SeekHoldMutation = "early" /\ age >= SeekDeadline - 1 -> HoldClear(c)
                [] SeekHoldMutation = "noCeiling" /\ age >= SeekDeadline ->
                     [hold EXCEPT !.elapsed = SeekDeadline]
                [] OTHER -> SeekHoldAfterPoll(hold, SeekTickStep))

\* A jump past the limit: the policy answers .deferred, and the timer is
\* set again for the rest of the wait.
AtLimit(c) == budget[c] = 0 /\ AtRestartLimit = "wait"

\* Time passes until the policy allows one more rebuild.  In the code that
\* is ten seconds after the last one, at most ten in any minute.  The model
\* has no clock: it lets one rebuild leave the window.  Only a waiting jump
\* can tell the difference, so the step is taken only then.
RestartSpacingElapsed(c) ==
    /\ UNCHANGED expiryVars
    /\ settle[c] # 0 /\ settle[c] = gen[c]
    /\ pendingTarget[c] /\ ~failed[c] /\ ~RebuildActive(c)
    /\ AtLimit(c) /\ RestartBudget > 0
    /\ budget' = Upd(budget, c, 1)
    /\ seekRun' = Upd(seekRun, c, seekRun[c] - 1)
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, seekHold,
                   paused, proxy, pendingStops, jellyfinWindow, life, failed,
                   cur, latch, retryGen, seekDone, resumeGen, resumeDone,
                   playing, wantPause, settle, pendingTarget, startupArmed,
                   rung, abrLeft, autoRun, userLeft, starts, breach>>

\* finalTargetSettleTask wakes after its debounce, which is zero for a
\* single jump on a settled stream (#683): no step here waits for it.  The
\* two-second .deferred answer only sets the same timer again and is left
\* out.  Every rebuild here is the user's.  Jumps the player makes by itself
\* (handleSeekJump) and their own limit are tested in PMSKit.
SeekSettle(c) ==
    /\ UNCHANGED expiryVars
    /\ settle[c] # 0
    /\ IF settle[c] # gen[c]
       THEN \* isCurrentPlaybackLifecycle fails: a bare return.
            /\ settle' = Upd(settle, c, 0)
            /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding,
                           seekHold, budget, paused, proxy, pendingStops,
                           jellyfinWindow, life, failed, cur, latch,
                           retryGen, seekDone, resumeGen, resumeDone,
                           playing, wantPause, pendingTarget, startupArmed,
                           rung, abrLeft, autoRun, seekRun, userLeft, starts, breach>>
       ELSE IF failed[c] \/ ~pendingTarget[c]
       THEN \* nothing to rebuild: setSeeking(false)
            /\ settle' = Upd(settle, c, 0)
            /\ seekHold' = Upd(seekHold, c, HoldClear(c))
            /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding,
                           budget, paused, proxy, pendingStops,
                           jellyfinWindow, life, failed, cur, latch,
                           retryGen, seekDone, resumeGen, resumeDone,
                           playing, wantPause, pendingTarget, startupArmed,
                           rung, abrLeft, autoRun, seekRun, userLeft, starts, breach>>
       ELSE IF RebuildActive(c)
       THEN \* .alreadyRebuilding: the target is recorded again and the
            \* running rebuild's tail picks it up.
            /\ settle' = Upd(settle, c, 0)
            /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding,
                           seekHold, budget, paused, proxy, pendingStops,
                           jellyfinWindow, life, failed, cur, latch,
                           retryGen, seekDone, resumeGen, resumeDone,
                           playing, wantPause, pendingTarget, startupArmed,
                           rung, abrLeft, autoRun, seekRun, userLeft, starts, breach>>
       ELSE IF AtLimit(c)
       THEN FALSE \* .deferred: RestartSpacingElapsed comes first.
       ELSE IF budget[c] = 0 /\ AtRestartLimit = "fail"
       THEN SurfaceFailure(c, FALSE)
       ELSE \* .start: beginStreaming as a final-target rebuild
            /\ RestartCore(c, TRUE)
            /\ budget' = Upd(budget, c,
                   IF budget[c] > 0 THEN budget[c] - 1 ELSE 0)
            /\ seekRun' = Upd(seekRun, c, seekRun[c] + 1)
            /\ pendingTarget' = Upd(pendingTarget, c, FALSE)
            /\ breach' = Upd(breach, c, CancelBreach(c))
            /\ UNCHANGED <<failed, paused, latch, retryGen, startupArmed,
                           rung, abrLeft, autoRun, userLeft>>

-----------------------------------------------------------------------------
(* The task                                                                *)

\* The wait for the prior session's stop ends (acknowledged, failed, or
\* the bounded wait gave up) and the request for the replacement goes out.
\* What an unconfirmed stop does next is the backend's: Plex goes on, Emby
\* fails with priorSessionStopUnconfirmed.
TaskStopWaitDone(c) ==
    /\ task[c] # NoTask
    /\ task[c].pc = "awaitStop"
    /\ StopWaitOver(c, cur[c].sid, cur[c].inc)
    /\ task' = Upd(task, c, [task[c] EXCEPT !.pc = "negotiate"])
    /\ UNCHANGED <<serverVars, gen, itemGen, item, unwinding, seekHold,
                   budget, paused, proxy, pendingStops, jellyfinWindow,
                   ownVars>>

\* The server accepts the start or reopen request, of a current task or
\* of a cancelled one whose request was already on the wire.  The server
\* mints the session id: one it has not used.  Which one makes no
\* difference while ids are never reused, so the model takes a fixed
\* choice instead of every permutation.
FreshIds == {s \in SessionIds : Latest(s) = 0}

NegotiateLands(c, t) ==
    /\ t \in Running(c)
    /\ t.pc = "negotiate"
    /\ FreshIds # {}
    /\ LET s == CHOOSE x \in FreshIds : TRUE IN
       /\ StartJob(c, s)
       /\ SetTask(c, t, [t EXCEPT !.pc = "negotiated", !.sid = s,
                                  !.inc = NextIncarnation(s)])
    /\ UNCHANGED <<gen, itemGen, item, seekHold, budget, paused, proxy,
                   pendingStops, jellyfinWindow, ownVars>>

\* The current task's request fails: its catch calls surfaceFailure,
\* which does nothing when playback has already failed.
NegotiateFails(c) ==
    /\ UNCHANGED expiryVars
    /\ EnvFails
    /\ life[c] = "open"
    /\ task[c] # NoTask
    /\ task[c].pc = "negotiate"
    /\ IF failed[c]
       THEN /\ task' = Upd(task, c, NoTask)
            /\ UNCHANGED <<serverVars, gen, itemGen, item, unwinding,
                           seekHold, budget, paused, proxy, pendingStops,
                           jellyfinWindow, ownVars>>
       ELSE SurfaceFailure(c, TRUE)

\* A cancelled task wakes at a check before it has a session and returns:
\* its request was dropped, or it was still waiting for the prior stop.
TaskUnwindExit(c, t) ==
    /\ t \in unwinding[c]
    /\ t.pc \in {"awaitStop", "negotiate"}
    /\ EndTask(c, t)
    /\ Tail(c, t, failed[c], gen[c])
    /\ UNCHANGED <<serverVars, gen, itemGen, item, budget, paused, proxy,
                   pendingStops, jellyfinWindow, ownRest>>

\* The answer reaches the task.  Current: attach, or begin standing up a
\* proxy.  Cancelled: the result is rejected.
TaskResume(c, t) ==
    /\ t \in Running(c)
    /\ t.pc = "negotiated"
    /\ IF IsCurrentTask(c, t)
       THEN \/ Attach(c, t, proxy[c])
            \/ /\ UsesProxy
               /\ SetTask(c, t, [t EXCEPT !.pc = "standUp"])
               /\ UNCHANGED <<serverVars, gen, itemGen, item, seekHold,
                              budget, paused, proxy, pendingStops,
                              jellyfinWindow, ownVars>>
       ELSE IF AttachChecksGeneration
            THEN Reject(c, t, proxy[c], breach[c])
            ELSE Attach(c, t, proxy[c])

\* ProxyStandUp, first half: standUpLoopback returns with the listener
\* bound.  A cancelled task stops it.  A current one installs it at once
\* when the slot is empty, and otherwise awaits oldProxy.stop.
ProxyStandUp(c, t) ==
    /\ t \in Running(c)
    /\ t.pc = "standUp"
    /\ LET listening == [proxy[c] EXCEPT !.live = @ \cup {t.gen}] IN
       IF ~IsCurrentTask(c, t)
       THEN /\ SetTask(c, t, [t EXCEPT !.pc = "stopOwnProxy", !.px = t.gen])
            /\ proxy' = Upd(proxy, c, listening)
            /\ UNCHANGED <<serverVars, gen, itemGen, item, seekHold, budget,
                           paused, pendingStops, jellyfinWindow, ownVars>>
       ELSE IF proxy[c].slot = 0
       THEN Attach(c, t, [listening EXCEPT !.slot = t.gen])
       ELSE /\ SetTask(c, t, [t EXCEPT !.pc = "oldProxyStop", !.px = t.gen,
                                       !.old = proxy[c].slot])
            /\ proxy' = Upd(proxy, c, listening)
            /\ UNCHANGED <<serverVars, gen, itemGen, item, seekHold, budget,
                           paused, pendingStops, jellyfinWindow, ownVars>>

\* ProxyStandUp, second half: the task resumes after
\* `await oldProxy.stop(generation:)` and writes remoteHLSProxy with no
\* check in between.  The next check is the caller's, after the write.
ProxyInstall(c, t) ==
    /\ t \in Running(c)
    /\ t.pc = "oldProxyStop"
    /\ LET oldGone == [proxy[c] EXCEPT !.live = @ \ {t.old}]
           installed == [oldGone EXCEPT !.slot = t.px]
       IN IF IsCurrentTask(c, t)
          THEN Attach(c, t, installed)
          ELSE IF FixProxyRecheck
          THEN /\ SetTask(c, t, [t EXCEPT !.pc = "stopOwnProxy"])
               /\ proxy' = Upd(proxy, c, oldGone)
               /\ UNCHANGED <<serverVars, gen, itemGen, item, seekHold,
                              budget, paused, pendingStops, jellyfinWindow,
                              ownVars>>
          ELSE \* The late write.  A proxy another task put in the slot
               \* meanwhile loses it, and is marked with the raced one.
               Reject(c, t, installed,
                      breach[c] \cup
                          (IF proxy[c].slot \in {0, t.old} THEN {}
                           ELSE {<<"racedProxy", proxy[c].slot>>}))

\* A cancelled task's own proxy has stopped; its result is rejected.
ProxyOwnStopped(c, t) ==
    /\ t \in unwinding[c]
    /\ t.pc = "stopOwnProxy"
    /\ Reject(c, t, [proxy[c] EXCEPT !.live = @ \ {t.px}], breach[c])

\* A cancelled task at `negotiated` loses its answer: cancelling the task
\* cancelled the URLSession request inside remoteStreamReopener
\* (PlaybackController.swift 5839) after the server had acted on it, the
\* await throws CancellationError, and the catch (5903 to 5907) fails
\* acceptsReopenResult and returns.  stopRejectedRemoteStream is never
\* reached and the client never learns the session.  Only the
\* reopenRemoteStream shape (the startStreaming shape drops a rejected
\* result in Reject already), and only a restart's task: start()'s task
\* (generation 1) is beginRemoteStream, whose session the launcher
\* negotiated before the controller existed.  The session is marked
\* lostAnswer.
NegotiatedLost(c, t) ==
    /\ CancelDropsAnswer
    /\ RejectedResultStopped
    /\ t \in unwinding[c]
    /\ t.gen > 1
    /\ t.pc = "negotiated"
    /\ EndTask(c, t)
    /\ Tail(c, t, failed[c], gen[c])
    /\ breach' = Upd(breach, c, breach[c] \cup {<<"lostAnswer", t.sid>>})
    /\ UNCHANGED <<serverVars, gen, itemGen, item, budget, paused, proxy,
                   pendingStops, jellyfinWindow, ownRejected>>

\* stopRejectedRemoteStream returns and the cancelled task with it.
TaskRejectDone(c, t) ==
    /\ t \in unwinding[c]
    /\ t.pc = "awaitReject"
    /\ StopWaitOver(c, t.sid, t.inc)
    /\ EndTask(c, t)
    /\ Tail(c, t, failed[c], gen[c])
    /\ UNCHANGED <<serverVars, gen, itemGen, item, budget, paused, proxy,
                   pendingStops, jellyfinWindow, ownRest>>

\* A pendingStopTasks entry runs proxy.stop(generation:).
ProxyStopRuns(c, g) ==
    /\ UNCHANGED expiryVars
    /\ ProxyStopTicket(g) \in pendingStops[c]
    /\ g \in proxy[c].live
    /\ proxy' = Upd(proxy, c, [proxy[c] EXCEPT !.live = @ \ {g}])
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, unwinding, seekHold,
                   budget, paused, pendingStops, jellyfinWindow, ownVars>>

-----------------------------------------------------------------------------
(* Server                                                                  *)

ServerStep ==
    /\ \/ \E s \in SessionIds : ServerAck(s) \/ ServerFail(s)
       \/ ServerDelay
    /\ UNCHANGED <<ctlVars, ownVars, expiryVars>>

TaskStep(c) ==
    /\ UNCHANGED expiryPolicy
    /\ \/ TaskStopWaitDone(c)
       \/ \E t \in Running(c) :
             \/ NegotiateLands(c, t)
             \/ TaskUnwindExit(c, t)
             \/ TaskResume(c, t)
             \/ ProxyStandUp(c, t)
             \/ ProxyInstall(c, t)
             \/ ProxyOwnStopped(c, t)
             \/ TaskRejectDone(c, t)
             \/ NegotiatedLost(c, t)
    \* All paths to load() go through Attach in a task step.
    /\ sawPlayback' = IF SessionExpiry /\ itemGen'[c] # itemGen[c]
                      THEN Upd(sawPlayback, c, FALSE) ELSE sawPlayback

Next ==
    \/ ServerStep
    \/ \E c \in Controllers :
          \/ Start(c) \/ UserQuality(c) \/ UserSeek(c) \/ UserPause(c)
          \/ Retry(c) \/ RetryProceeds(c) \/ RetryBails(c)
          \/ Close(c) \/ CloseDetach(c)
          \/ Fail(c) \/ NegotiateFails(c)
          \/ StallWatchdog(c) \/ StartupDeadline(c) \/ AbrSwitch(c)
          \/ ObservePlaying(c) \/ SessionExpiredReopen(c) \/ HealthyHeartbeat(c)
          \/ ReadyToPlay(c) \/ SeekSettle(c) \/ RestartSpacingElapsed(c)
          \/ SeekLanded(c) \/ ScrubberTick(c)
          \/ \E g \in seekDone[c] : SeekComplete(c, g)
          \/ \E g \in resumeDone[c] : ResumeSeekComplete(c, g)
          \/ TaskStep(c)
          \/ \E g \in ProxyGens : ProxyStopRuns(c, g)

Spec == Init /\ [][Next]_vars

\* The app's own continuations run when they can, and every stop the
\* client sent gets an answer or fails.  The user, the player's failures
\* and the watchdogs are never forced.
Fairness ==
    /\ \A s \in SessionIds :
          WF_vars((ServerAck(s) \/ ServerFail(s))
                  /\ UNCHANGED <<ctlVars, ownVars, expiryVars>>)
    /\ \A c \in Controllers :
          /\ WF_vars(TaskStep(c))
          /\ WF_vars(RetryProceeds(c))
          /\ WF_vars(RetryBails(c))
          /\ WF_vars(SeekSettle(c))
          /\ WF_vars(RestartSpacingElapsed(c))
          /\ WF_vars(ScrubberTick(c))
          /\ WF_vars(CloseDetach(c))
          /\ WF_vars(\E g \in seekDone[c] : SeekComplete(c, g))
          /\ WF_vars(\E g \in ProxyGens : ProxyStopRuns(c, g))

FairSpec == Spec /\ Fairness

-----------------------------------------------------------------------------
(* Properties                                                              *)

\* The jobs the server holds that c's requests created.  A judgement.
JobsOf(c) == {j \in Jobs : server[j[1]][j[2]].owner = c}

HeldByTask(c, j) ==
    \E t \in Running(c) : t.sid = j[1] /\ t.inc = j[2]

\* j is the session the item plays from: only while playback is open and
\* has not failed.
IsCur(c, j) ==
    /\ cur[c].sid = j[1] /\ cur[c].inc = j[2] /\ ~cur[c].stopped
    /\ life[c] = "open" /\ ~failed[c]

\* A stale replacement never attaches over a newer intent: only the
\* current task attaches, and an attached item has no restart behind it.
GenerationFencing ==
    \A c \in Controllers :
        /\ B("staleAttach") \notin breach[c]
        /\ item[c] = "attached" /\ life[c] = "open" =>
               task[c] = NoTask /\ itemGen[c] = gen[c]

\* The other half of the same rule (#528, see
\* Faithful-SeekDroppedByAttach-off): an older replacement's attach does not
\* discard a newer seek target.  A recorded target always has something
\* that will act on it: its settle timer, still current, or a running
\* rebuild whose tail consumes it.
SeekIntentSurvivesAttach ==
    \A c \in Controllers :
        pendingTarget[c] /\ life[c] = "open" /\ ~failed[c] =>
            settle[c] = gen[c] \/ RebuildActive(c)

\* A stale seek completion never releases a newer seek hold.
SeekHoldFencing ==
    \A c \in Controllers : B("staleSeekRelease") \notin breach[c]

\* Rebuilds inside one window stay within the limit, and restarts with no
\* user action are bounded.  Both are counts kept beside the code's own.
BoundedRestarts ==
    [][\A c \in Controllers :
           /\ seekRun'[c] <= RestartBudget
           /\ autoRun'[c] <= AutoRestartBound]_vars

\* The limit never ends playback (#694).  For runs in which nothing else
\* can fail.
NoFailure == \A c \in Controllers : ~failed[c]

\* A jump that waits is carried out, replaced by a newer target or dropped
\* by a restart or Close.
WaitingJumpRuns ==
    \A c \in Controllers : pendingTarget[c] ~> ~pendingTarget[c]

\* The session-expiry reopen is one-shot until sustained playback re-arms
\* it: never two automatic expiry reopens without a period of real
\* playback between them.  With BoundedRestarts (an expiry reopen counts
\* in autoRun) this rules out a hidden restart loop.
ExpiryReopenOneShot ==
    \A c \in Controllers : expiryRun[c] <= 1

ExpiryAfterPlayback ==
    [][\A c \in Controllers :
          /\ itemGen'[c] # itemGen[c] => ~sawPlayback'[c]
          /\ expiryRun'[c] > expiryRun[c] => sawPlayback[c]]_vars

ExpiryRearmAfterThree ==
    [][\A c \in Controllers :
          ~expiryArmed[c] /\ expiryArmed'[c] =>
             healthyTicks[c] = 2 /\ playing[c] /\ healthyTicks'[c] = 0]_vars

\* The player never plays against the user's pause, a resume-seek
\* completion resumes only its own current item, and nothing but the user
\* changes the pause intent.
PauseIntent ==
    \A c \in Controllers :
        /\ wantPause[c] => ~playing[c]
        /\ paused[c] = wantPause[c]
        /\ B("staleResume") \notin breach[c]

\* No stop is on the wire for the session an attached item plays from.
DetachBeforeStop ==
    \A c \in Controllers :
        item[c] = "attached" /\ cur[c] # NoCur =>
            ~SentStopFor(c, cur[c].sid, cur[c].inc)

\* #524's two-restart ordering. Attach installs the proxy of generation
\* g and the item of generation g+1. A late task cannot put an older
\* proxy in the slot while that same item stays attached.
NeverEvicted ==
    [][\A c \in Controllers :
          (/\ item[c] = "attached" /\ item'[c] = "attached"
           /\ itemGen'[c] = itemGen[c] /\ proxy[c].slot + 1 = itemGen[c]
           /\ proxy[c].slot \in proxy[c].live /\ proxy'[c].slot # 0)
          => proxy'[c].slot >= proxy[c].slot]_vars

\* Every listener is the one in the slot or is being stopped, and the
\* slot is empty after Close and while a failure is showing.
\* X is a set of listeners left out of the judgement.
ListenersAccounted(c, X) ==
    \A g \in proxy[c].live \ X :
        \/ g = proxy[c].slot
        \/ ProxyStopTicket(g) \in pendingStops[c]
        \/ \E t \in Running(c) :
              \/ t.pc \in {"oldProxyStop", "stopOwnProxy"} /\ t.px = g
              \/ t.pc = "oldProxyStop" /\ t.old = g
NoProxyAfterCleanup(c, X) ==
    life[c] \in {"closing", "closed"} \/ failed[c] =>
        proxy[c].slot \in {0} \cup X

ProxyOwnership ==
    \A c \in Controllers :
        ListenersAccounted(c, {}) /\ NoProxyAfterCleanup(c, {})

\* The proxies the yield race touched: one a task had stood up when it
\* was cancelled while suspended at `await oldProxy.stop`, and one that
\* task's late write then pushed out of the slot.
Raced(c) == {g \in ProxyGens : <<"racedProxy", g>> \in breach[c]}

\* What the code as it stands keeps: the same for every listener but
\* those.  Any other listener is still held to the full property.
ProxyOwnershipOutsideYieldRace ==
    \A c \in Controllers :
        ListenersAccounted(c, Raced(c)) /\ NoProxyAfterCleanup(c, Raced(c))

\* Every session a request of c's created is the one playing, has had a
\* stop sent, or is in the hands of a task that will attach or stop it;
\* and Retry restarts only after pendingStopTasks is joined.
\* L(c) is a set of session ids left out of the judgement.
NoOrphansExcept(L(_)) ==
    \A c \in Controllers :
        /\ \A j \in JobsOf(c) :
              \/ j[1] \in L(c)
              \/ SentStopFor(c, j[1], j[2])
              \/ HeldByTask(c, j)
              \/ IsCur(c, j)
        /\ B("retryBeforeJoin") \notin breach[c]

NoOrphans == NoOrphansExcept(LAMBDA c : {})

\* The sessions whose answer a cancelled task lost (NegotiatedLost).
LostAnswer(c) == {s \in SessionIds : <<"lostAnswer", s>> \in breach[c]}

\* What the code as it stands keeps: the same for every session but one
\* whose answer was lost to cancellation (Finding-CancelledReopenLosesAnswer).
\* Every other session in the same behaviour is still held to it.
NoOrphansOutsideLostAnswer == NoOrphansExcept(LostAnswer)

\* A task that can still reach the server: its request may yet create a
\* job, or it has a job or a listener to dispose of.
ReachesServer(t) == t.pc # "awaitStop"

\* Once waitForPendingStopRequests would return after Close, or after a
\* surfaced failure with no restart under way, nothing of this playback
\* is left to happen on the server.  The code does not keep this (see
\* Finding-StopNoJoin).  The consequent asks that a stop was sent, not
\* that it was answered: the prior session's stop of a restart is not
\* ticketed, and a late one may still be on the wire (see the README).
JoinCoversCleanup ==
    \A c \in Controllers :
        /\ life[c] = "closed" \/ (failed[c] /\ task[c] = NoTask)
        /\ PendingStopsJoined(c)
        => /\ \A t \in unwinding[c] : ~ReachesServer(t)
           /\ \A j \in JobsOf(c) : SentStopFor(c, j[1], j[2])

-----------------------------------------------------------------------------
(* Liveness, under FairSpec                                                *)

\* After Close every task returns, the joined cleanup finishes, every
\* session has had a stop sent and no listener but those in X is left.
CleanedUp(c, X) ==
    /\ unwinding[c] = {}
    /\ PendingStopsJoined(c)
    /\ \A j \in JobsOf(c) : SentStopFor(c, j[1], j[2])
    /\ proxy[c].live \subseteq X

\* The code does not keep this with proxies (suspect 1; see
\* Finding-ProxyAfterCleanup-Liveness).
CloseCleansUp ==
    \A c \in Controllers : life[c] = "closed" ~> CleanedUp(c, {})

\* CloseCleansUp and AbandonedSessionStopped scoped for Raced(c) and
\* CancelDropsAnswer = TRUE: a session in LostAnswer(c) is excused (nobody
\* holds its id to stop it; Finding-CancelledReopenLosesAnswer), every other
\* session is held to the full property.
CleanedUpL(c, X) ==
    /\ unwinding[c] = {}
    /\ PendingStopsJoined(c)
    /\ \A j \in JobsOf(c) : SentStopFor(c, j[1], j[2]) \/ j[1] \in LostAnswer(c)
    /\ proxy[c].live \subseteq X
CloseCleansUpOutsideRaceAndLost ==
    \A c \in Controllers : life[c] = "closed" ~> CleanedUpL(c, Raced(c))
AbandonedSessionStoppedOutsideLost ==
    \A c \in Controllers :
        []<>(\A j \in JobsOf(c) : SentStopFor(c, j[1], j[2]) \/ IsCur(c, j) \/ j[1] \in LostAnswer(c))

\* A session that is not the one playing gets a stop.
AbandonedSessionStopped ==
    \A c \in Controllers :
        []<>(\A j \in JobsOf(c) : SentStopFor(c, j[1], j[2]) \/ IsCur(c, j))

\* Retry's wait for the previous attempt's cleanup ends, and the task
\* with it, so that Retry can be tapped again.  The code before #526 did
\* not keep this (see Faithful-RetryWedgedByAttach-off).
RetryRuns ==
    \A c \in Controllers : retryGen[c] # 0 ~> retryGen[c] = 0

\* No landing, cancellation or completion on this step. Only the
\* observation at 12 seconds can clear a target held for the whole interval.
SeekDeadlineHonored ==
    [][\A c \in Controllers : ScrubberTick(c) =>
          LET tick == seekHold[c].elapsed + SeekTickStep
          IN IF tick < 24 THEN seekHold'[c].held /\ seekHold'[c].elapsed = tick
             ELSE ~seekHold'[c].held]_vars

\* A later seek cannot inherit elapsed time from an earlier target.
SeekRearms ==
    [][\A c \in Controllers :
          (seekHold'[c].gen > seekHold[c].gen /\ seekHold'[c].held)
          => seekHold'[c].elapsed = 0]_vars

PlexReloadPreservesHold ==
    [][\A c \in Controllers : PlexStreaming /\ UserQuality(c) =>
          seekHold'[c] = seekHold[c]]_vars

\* During a missed landing the active UI must still poll the hold.
\* User and automatic seek initiations are bounded in these runs.
SeekHoldReleased ==
    \A c \in Controllers : seekHold[c].held ~> ~seekHold[c].held

-----------------------------------------------------------------------------
(* The bound of the model                                                  *)

\* Close's guard holds in every open state: no behaviour reaches an open
\* controller that the generation bound forbids to close.  Close needs
\* only life = "open" and room for Terminal's bump.
CloseStaysEnabled ==
    \A c \in Controllers : life[c] = "open" => gen[c] < MaxGeneration

\* Negative reachability check. Spend a rearmed allowance and attach again.
NoSecondReopen ==
    \A c \in Controllers :
        (ExpiryRearms = 1 /\ rearmsLeft[c] = 0 /\ ~expiryArmed[c]) => ~ExpiryItem(c)

=============================================================================
