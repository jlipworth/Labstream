---------------------------- MODULE PlaybackPlex ----------------------------
\* MODELS: Labstream/Shared/Player/PlaybackController.swift
\* MODELS: Labstream/Shared/Networking/PlexClient.swift
\* MODELS: PMSKit/Sources/PMSKit/PlexSessionConfiguration.swift
\* MODELS: PMSKit/Sources/PMSKit/Transcode/TranscodeRequest.swift
\* MODELS: PMSKit/Sources/PMSKit/Transcode/PlexLateStartPolicy.swift
\* MODELS: Labstream/Shared/Player/PlaybackController+Streaming.swift
\* MODELS: Labstream/Shared/Player/PlaybackController+Recovery.swift
\* MODELS: Labstream/Shared/Player/PlaybackRestartIntent.swift
(***************************************************************************)
(* The Plex replacement order.  Every start a PlaybackController makes has *)
(* its own sessionID (#529), except the startup-deadline retry, which asks *)
(* for the job already running.  An in-place restart (startStreaming with  *)
(* stoppingPreviousTranscode) is, in this order:                           *)
(*                                                                         *)
(*   1. send /video/:/transcode/universal/stop?session=<id> and wait for   *)
(*      the answer, for at most two seconds (stopPreviousTranscode);       *)
(*   2. detach the old item, which stayed attached through the wait;       *)
(*   3. request the replacement under a new id;                            *)
(*   4. attach the new item (load).                                        *)
(*                                                                         *)
(* stop() and surfaceFailure send the same stop, detached and unawaited    *)
(* (sendTranscodeStop), behind the one-shot latch sentTranscodeStop.       *)
(* That request is a pendingStopTasks entry, which ends when the request   *)
(* is answered or its URLSession request timeout passes (5 s on the        *)
(* recovery client Retry switches to); a request that timed out stays on   *)
(* the wire.                                                               *)
(*                                                                         *)
(* Each MainActor run between two awaits is one action.                    *)
(*                                                                         *)
(*   User      UserQuality, Retry, Close, Approve, Decline                 *)
(*   Player    Fail, AbrSwitch (a capped stream changes bitrate),         *)
(*             WarmRetry (the startup-deadline retry, which sends         *)
(*             no stop), PlayerNeedsConsent (the copy lane fails and the   *)
(*             rebuild asks for consent to encode)                         *)
(*   Timers    RetryProceeds, RetryRestops, RetryRestopConfirmed,           *)
(*             RetryRefused (failureRetryTask after                        *)
(*             waitForPendingStopRequests)                                 *)
(*   Task      the playbackTask of one start or restart:                   *)
(*               begin       created, not yet run                          *)
(*               awaitStop   inside stopPreviousTranscode                  *)
(*               consentStop inside the stopPreviousTranscode of           *)
(*                           requestVideoTranscodeConsent                  *)
(*               decide      it has a new session id and awaits the        *)
(*                           decision                                      *)
(*               negotiate   its start request is on the wire              *)
(*               negotiated  the server acted on it; the answer is on its  *)
(*                           way back                                      *)
(*             A cancelled task returns at its next check.                 *)
(*   Server    StartLands, ServerResolves (a stop is applied or fails),    *)
(*             ClockTicks (two seconds pass for a stop a task awaits, or   *)
(*             the request timeout for a detached stop)                    *)
(*                                                                         *)
(* What the restart core (specs/playback/restart) already covers is left   *)
(* out: seeks and their budget, pause intent, the loopback proxy and       *)
(* attach fencing.  The restart core leaves the consent boundary out too;  *)
(* this module models Plex's (ConsentPossible).  seekHold, budget,         *)
(* paused, proxy and jellyfinWindow never change here.                     *)
(***************************************************************************)
EXTENDS PlaybackControllerOps, TLC

CONSTANTS
    \* Bound.
    MaxUserActions,   \* user changes, Approve and Retry taps
    MaxAdaptations,   \* automatic decisions from AdaptiveBitratePolicy

    \* What the run includes.
    EnvFails,         \* a start request or the player may fail
    RestartFromFailure,
        \* the user changes quality or track while a failure shows
    WarmRetries,      \* the startup-deadline retry
    StopsCanFail,     \* a stop may end unacknowledged
    StopsCanBeLate,   \* a stop may go unanswered for two seconds
    LateStarts,
        \* a start request may be overtaken by a stop sent after it, or
        \* land after its task was cancelled or its item detached
    ConsentPossible,
        \* the copy lane may fail on a playing item, and the rebuild ask
        \* for the user's consent to encode

    \* What the server does.  See the README for what was measured.
    StartEndsOtherJobs,
        \* a start ends the other jobs of the same client, whatever their
        \* id.  Measured on PMS 1.43.6 (#536).  FALSE keeps them, so what
        \* passes then rests on the client's own order alone
    CancelledStopCanLand,
        \* measured (#536): PMS applies it.  A stop whose URLSession request the client cancelled may still
        \* be applied
    WarmStartJoinsJob,
        \* the startup-deadline retry's start is served by the job already
        \* running under the id (the premise of that retry)

    \* Shipping behaviour.  TRUE is the code as it stands.
    StopsPreviousFirst,     \* #27: stop the old job before a restart
    WaitsForPreviousStop,   \* the stop is awaited
    BoundedStopWait,        \* for at most two seconds
    DetachesBeforeStart,    \* #196: detach the old item after the wait
    RetryJoinsPendingStops,
    RetryNeedsConfirmedStop,
        \* #539: the failure's stop is tracked on its own bounded client.
        \* Retry (or a restart from the error overlay, #530) proceeds at once
        \* only if it was answered within that bound; otherwise the task
        \* re-sends the stop once, bypassing the latch, proceeds if the
        \* re-send is answered and fails with priorSessionStopUnconfirmed if
        \* not
    FailureRestartJoinsPendingStops,
        \* #530: a quality or track change while a failure shows joins
        \* pendingStopTasks first, as retry() does
    CloseSendsFinalStop,
    CloseRepeatsStop,
        \* #525: Close or a failure repeats its stop while a start is
        \* unanswered.  FALSE is the old single stop

    FreshIdPerRestart,
        \* #529: renewPlexSession.  A stop then ends only jobs of the ids it
        \* names, nothing cancels it, and the final stop also names replaced
        \* sessions whose stop was not confirmed.  FALSE is the old single id
    FixRestartResetsStopLatch
        \* every restart clears sentTranscodeStop, not only retry().
        \* Shipping since #527 (beginStreaming clears it): TRUE is the
        \* code as it stands; FALSE is the old latch.

ASSUME /\ MaxUserActions \in Nat
       /\ MaxAdaptations \in Nat
       /\ MaxGeneration >= 3
       /\ Cardinality(SessionIds) >= Cardinality(Controllers)
       /\ \A b \in {EnvFails, RestartFromFailure, WarmRetries, StopsCanFail,
                    StopsCanBeLate, LateStarts, CancelledStopCanLand,
                    WarmStartJoinsJob, StopsPreviousFirst,
                    WaitsForPreviousStop, BoundedStopWait,
                    DetachesBeforeStart, RetryJoinsPendingStops,
                    RetryNeedsConfirmedStop, FailureRestartJoinsPendingStops,
                    CloseSendsFinalStop, CloseRepeatsStop, FreshIdPerRestart,
                    StartEndsOtherJobs,
                    FixRestartResetsStopLatch} :
              b \in BOOLEAN
       /\ ConsentPossible \in BOOLEAN

VARIABLES
    st,     \* in memory, per controller: what PlaybackController holds
    wire,   \* remote: start requests sent and not yet acted on
    ghost   \* per controller: bookkeeping for the properties.  No client
            \* action decides anything from it; `issued` also bounds the
            \* model.

ownVars == <<st, wire, ghost>>
\* Controller state this module never changes.
idleVars == <<seekHold, budget, paused, proxy, jellyfinWindow>>
vars == <<serverVars, ctlVars, ownVars>>

-----------------------------------------------------------------------------
(* Vocabulary                                                              *)

\* The base's name for everything one controller runs.  With
\* FreshIdPerRestart the id on the wire is the `build` of the start it was
\* minted for: st[c].sess is PlaybackController.sessionID, and each
\* stop records in stopLog the ids it names.
SidOf ==
    CHOOSE f \in [Controllers -> SessionIds] :
        \A a, b \in Controllers : a # b => f[a] # f[b]
Sid(c) == SidOf[c]

\* A start request is numbered in the order the client sent it.  The top
\* incarnation is never started (see Aim), so there is one start fewer
\* than incarnations.
Seqs == 0..(MaxGeneration - 1)

\* A stop is named by the incarnation it is aimed at and its count among
\* the stops aimed there, as in the base's request records.
StopIds == Incarnations \X Nat
NoStop == <<0, 0>>

TaskPcs == {"begin", "awaitStop", "consentStop", "decide", "negotiate", "negotiated"}
\* The places where a task awaits a stop in stopPreviousTranscode.
StopWaits == {"awaitStop", "consentStop"}

\* A playbackTask.  `gen` is the generation it captured.  `stopping` is
\* stoppingPreviousTranscode, `warm` marks the startup-deadline retry,
\* `ask` the copy-lane rebuild that asks for consent instead of starting,
\* `stop` is the stop it awaits and `seq` its start request.
PTask(g, stopping, warm, ask) ==
    [gen |-> g, pc |-> "begin", sid |-> NoSession, seq |-> 0,
     stop |-> NoStop, stopping |-> stopping, warm |-> warm, ask |-> ask]

IsPTask(t) ==
    /\ DOMAIN t = {"gen", "pc", "sid", "seq", "stop", "stopping", "warm",
                   "ask"}
    /\ t.ask \in BOOLEAN
    /\ t.gen \in 1..MaxGeneration
    /\ t.pc \in TaskPcs
    /\ t.sid = NoSession
    /\ t.seq \in Seqs
    /\ t.stop \in StopIds \cup {NoStop}
    /\ t.stopping \in BOOLEAN /\ t.warm \in BOOLEAN

\* st[c].  `latch` is sentTranscodeStop; `retryGen` the generation
\* failureRetryTask captured (0 for nil); `retryKind` what that task
\* restarts with: "retry" (retry()) or "restart" (a quality or track
\* change while a failure shows, FailureRestartJoinsPendingStops); `warmArmed` is
\* ~startupDeadlineRetryAttempted; `consent` is
\* videoTranscodeConsent.generation (0 for nil); `approved` is
\* videoTranscodeApprovedForCurrentItem; `unconf` is unconfirmedPlexStops;
\* `due` holds the sessions whose stop is to be repeated; `sess` numbers
\* sessionID.
StRecords ==
    [life : {"new", "open", "closed"}, failed : BOOLEAN, latch : BOOLEAN,
     retryGen : Gens, retryKind : {"retry", "restart"},
     warmArmed : BOOLEAN, userLeft : 0..MaxUserActions, abrLeft : 0..MaxAdaptations,
     consent : Gens, approved : BOOLEAN,
     unconf : SUBSET Seqs, due : SUBSET Seqs, sess : Seqs \ {0},
     failStop : StopIds \cup {NoStop}, restop : StopIds \cup {NoStop}]

\* ghost[c].
\*   issued      start requests sent so far
\*   landed      the newest incarnation a start of this controller created
\*   itemSeq     the start request the attached item plays from
\*   jobSeq[g]   the start request that created incarnation g
\*   jobBuild[g] the `build` of the request that created incarnation g:
\*               the session it was sent for
\*   stopLog     every stop sent: its id, the sessions it `names`, and
\*               `at`, the value of `issued` when it went out.  A stop covers the starts sent before
\*               it and no start sent after it.
\*   cancelled   stops whose request the client cancelled: the bounded
\*               wait gave up, or the task awaiting it was cancelled
\*   wrongKills  how a stop that ended a job it does not cover had been
\*               left: "cancelled" or "live"
\*   closeStops  the stops Close sent, repeats included
\*   late        sessions whose start was unanswered when a restart,
\*               failure or Close cancelled it.  PlexLateStartPolicy forgets
\*               a replaced one after 30 seconds; here it never does
\*   repeats     the repeated stops (RepeatStop)
KillKinds == {"cancelled", "live"}

IsGhost(g) ==
    /\ DOMAIN g = {"issued", "landed", "itemSeq", "jobSeq", "jobBuild", "stopLog", "cancelled", "wrongKills",
                   "closeStops", "repeats", "late"}
    /\ g.issued \in Seqs /\ g.landed \in Seqs /\ g.itemSeq \in Seqs
    /\ g.jobSeq \in [Incarnations -> Seqs]
    /\ g.jobBuild \in [Incarnations -> Seqs]
    /\ \A e \in g.stopLog :
          /\ DOMAIN e = {"id", "at", "names"}
          /\ e.id \in StopIds /\ e.at \in Seqs /\ e.names \subseteq Seqs
    /\ g.cancelled \subseteq StopIds
    /\ g.wrongKills \subseteq KillKinds
    /\ g.closeStops \subseteq StopIds /\ g.late \subseteq Seqs
    /\ g.repeats \subseteq StopIds

\* A start request on the wire: its number, and the `build` it asks for.
WireRecords == [seq : Seqs \ {0}, build : Seqs \ {0}]

TypeOK ==
    /\ BaseTypeOK
    /\ st \in [Controllers -> StRecords]
    /\ wire \in [Controllers -> SUBSET WireRecords]
    /\ DOMAIN ghost = Controllers
    /\ \A c \in Controllers :
          /\ IsGhost(ghost[c])
          /\ task[c] = NoTask \/ IsPTask(task[c])
          /\ \A t \in unwinding[c] : IsPTask(t)

Init ==
    /\ ServerInit
    /\ ControllerInit(0)
    /\ st = [c \in Controllers |->
                [life |-> "new", failed |-> FALSE, latch |-> FALSE,
                 retryGen |-> 0, retryKind |-> "retry", warmArmed |-> TRUE,
                 userLeft |-> MaxUserActions, abrLeft |-> MaxAdaptations, consent |-> 0,
                 approved |-> FALSE, unconf |-> {}, due |-> {}, sess |-> 1,
                 failStop |-> NoStop, restop |-> NoStop]]
    /\ wire = [c \in Controllers |-> {}]
    /\ ghost = [c \in Controllers |->
                   [issued |-> 0, landed |-> 0, itemSeq |-> 0,
                    jobSeq |-> [g \in Incarnations |-> 0],
                    jobBuild |-> [g \in Incarnations |-> 0],
                    stopLog |-> {},
                    cancelled |-> {}, wrongKills |-> {},
                    closeStops |-> {}, repeats |-> {}, late |-> {}]]

-----------------------------------------------------------------------------
(* Reading the controller                                                  *)

\* The incarnation a stop sent now is recorded as aimed at.  A Plex stop
\* carries the session id and nothing else (TranscodeRequest.stop), so
\* this is bookkeeping for the base's judgements and not something the
\* client chooses: the newest job a start of this controller created, or,
\* when none has, the top incarnation, which no start ever reaches (Seqs).
\* A stop sent before any job exists therefore never counts as a stop for
\* a job that arrives later.
Blank == MaxGeneration
\* With FreshIdPerRestart: the newest job of the sessions in `names`.
Aim(c, names) ==
    LET G == IF FreshIdPerRestart
             THEN {g \in 1..ghost[c].landed : ghost[c].jobBuild[g] \in names}
             ELSE 1..ghost[c].landed
    IN IF G = {} THEN Blank ELSE CHOOSE g \in G : \A h \in G : h <= g

\* The stop a controller would send now, its id and its ticket.  The code
\* sends one request for each session.  They are one here, answered
\* together.
NewStop(c, names) == NextStopReq(c, Sid(c), Aim(c, names))
NewStopId(c, names) == <<NewStop(c, names).gen, NewStop(c, names).n>>
SendStop(c, names) == RecordStop(c, Sid(c), Aim(c, names))
LoggedStop(c, names) ==
    [id |-> NewStopId(c, names), at |-> ghost[c].issued, names |-> names]
\* Every stop names the current session and each unconfirmed one.
Names(c) == {st[c].sess} \cup st[c].unconf

\* The request behind a stop id.
StopReq(c, id) ==
    {r \in StopsFor(c, Sid(c), id[1]) : r.n = id[2]}

\* stopPreviousTranscode returns: the stop was answered, or two seconds
\* passed.
StopWaitOver(c, id) ==
    \/ ~WaitsForPreviousStop
    \/ StopAnswered(c, Sid(c), id[1], id[2], BoundedStopWait)

\* A detached stop (a pendingStopTasks entry) ends when its request is
\* answered or its URLSession request timeout passes: `late` on such a
\* request is that timeout, and `try?` drops the error.
DetachedStop(r) == ServerStopTicket(r) \in pendingStops[r.c]
TimedOut(r) == r.late /\ DetachedStop(r)

\* waitForPendingStopRequests would return now.
Joined(c) == JoinedWithTimeout(c, TRUE)

\* A rejected HTTP stop or a transport failure is unconfirmed. A lost reply
\* can leave the request on the wire after its local deadline (r.late).
Unconfirmed(c, id) == id # NoStop /\ \E r \in StopReq(c, id) : r.late \/ r.status = "failed"
StopUnconfirmed(c) == Unconfirmed(c, st[c].failStop)

\* The stop a task awaits when it stops waiting with no answer: the wait
\* gave up, or the task was cancelled.  Either way the task group cancels
\* the request (group.cancelAll, or structured cancellation), and
\* PlexClient.send maps that to CancellationError.
\* With FreshIdPerRestart nothing cancels the stop (sendPlexStop).
AbandonedStop(c, t) ==
    IF t # NoTask /\ t.pc \in StopWaits /\ WaitsForPreviousStop
       /\ ~FreshIdPerRestart
       /\ \E r \in StopReq(c, t.stop) : r.status = "inFlight"
    THEN {t.stop} ELSE {}

\* The start requests still on the wire after the current task is
\* cancelled.  Without LateStarts a cancelled request never reaches the
\* server, and the only request on the wire is the current task's.
WireAfterCancel(c) == IF LateStarts THEN wire[c] ELSE {}

\* The sessions whose start may still arrive, once the task is cancelled.
Late(c) == ghost[c].late \cup {w.build : w \in WireAfterCancel(c)}

-----------------------------------------------------------------------------
(* Pieces shared by several actions                                        *)

\* beginStreaming: playbackTask?.cancel(), playbackGeneration += 1 and the
\* new task.  The item stays attached and nothing is sent: the stop goes
\* out when the task first runs.  The startup-deadline retry detaches the
\* item itself before it calls beginStreaming.  The caller sets st.
RestartCore(c, stopping, warm, ask) ==
    /\ gen[c] + 2 <= MaxGeneration
    /\ ghost[c].issued + 1 < MaxGeneration
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ unwinding' = Upd(unwinding, c, Running(c))
    /\ task' = Upd(task, c, PTask(gen[c] + 1, stopping, warm, ask))
    /\ wire' = Upd(wire, c, WireAfterCancel(c))
    /\ item' = Upd(item, c, IF warm THEN Detached(c) ELSE item[c])
    /\ ghost' = [ghost EXCEPT ![c].cancelled = @ \cup AbandonedStop(c, task[c]),
                              ![c].late = Late(c)]
    /\ UNCHANGED <<serverVars, itemGen, pendingStops, idleVars>>

\* sendTranscodeStop repeats its stop for them.
DueAfter(c) == IF CloseRepeatsStop THEN st[c].due \cup Late(c) ELSE st[c].due

\* What stop() and surfaceFailure share: the generation bump, the
\* cancelled task, the detach and sendTranscodeStop.  `inTask`: the
\* failure is raised by the current task, which then returns.  `join`:
\* the cancelled task is appended to pendingStopTasks.  `send`:
\* sendTranscodeStop is reached.  The caller sets st.
Terminal(c, inTask, join, send) ==
    LET names == IF st[c].latch THEN st[c].unconf ELSE Names(c)
        \* Close after a failure stops again what is still unconfirmed.
        sends == send /\ (~st[c].latch \/ (FreshIdPerRestart /\ ~join /\ names # {}))
    IN
    /\ gen[c] < MaxGeneration
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ unwinding' =
           IF inTask THEN unwinding
           ELSE Upd(unwinding, c, Running(c))
    /\ task' = Upd(task, c, NoTask)
    /\ wire' = Upd(wire, c, WireAfterCancel(c))
    /\ item' = Upd(item, c, Detached(c))
    /\ pendingStops' = Upd(pendingStops, c,
           pendingStops[c]
           \cup (IF join /\ ~inTask /\ task[c] # NoTask
                 THEN {TaskJoinTicket(task[c].gen)} ELSE {})
           \cup (IF sends THEN {ServerStopTicket(NewStop(c, names))} ELSE {}))
    /\ IF sends THEN SendStop(c, names) ELSE UNCHANGED serverVars
    /\ ghost' = [ghost EXCEPT
           ![c].cancelled =
               @ \cup (IF inTask THEN {} ELSE AbandonedStop(c, task[c])),
           ![c].stopLog = IF sends THEN @ \cup {LoggedStop(c, names)} ELSE @,
           ![c].late = Late(c),
           ![c].closeStops =
               IF sends /\ ~join THEN @ \cup {NewStopId(c, names)} ELSE @]
    /\ UNCHANGED <<itemGen, idleVars>>

\* surfaceFailure, past its `guard !playbackError.isFailed`.
SurfaceFailure(c, inTask) ==
    /\ Terminal(c, inTask, TRUE, TRUE)
    /\ st' = [st EXCEPT ![c].failed = TRUE, ![c].latch = TRUE,
                        ![c].due = DueAfter(c),
                        ![c].unconf = IF st[c].latch THEN @ ELSE Names(c),
                        ![c].failStop =
                            IF st[c].latch THEN NoStop ELSE NewStopId(c, Names(c))]

-----------------------------------------------------------------------------
(* User, player and timers                                                 *)

\* start(): beginStreaming with stoppingPreviousTranscode false.
Start(c) ==
    /\ st[c].life = "new"
    /\ st' = [st EXCEPT ![c].life = "open"]
    /\ gen' = Upd(gen, c, 1)
    /\ task' = Upd(task, c, PTask(1, FALSE, FALSE, FALSE))
    /\ UNCHANGED <<serverVars, itemGen, item, unwinding, pendingStops,
                   idleVars, wire, ghost>>

\* PlaybackRestartIntent gives manual and adaptive changes the same
\* stop-before-start order. Only reload clears the approval bit.
BeginChange(c, isReload, automatic) ==
    /\ RestartCore(c, TRUE, FALSE, FALSE)
    /\ st' = [st EXCEPT
           ![c].userLeft = IF automatic THEN @ ELSE @ - 1,
           ![c].abrLeft = IF automatic THEN @ - 1 ELSE @,
           ![c].retryGen = 0, ![c].warmArmed = TRUE, ![c].restop = NoStop,
           ![c].latch = IF FixRestartResetsStopLatch THEN FALSE ELSE @,
           ![c].consent = 0, ![c].approved = @ /\ ~isReload]

\* applyAdaptiveBitrateDecision on an attached capped stream. The policy's
\* cooldown and ladder are abstracted by a bound on eligible decisions.
AbrSwitch(c) ==
    /\ st[c].abrLeft > 0
    /\ st[c].life = "open" /\ ~st[c].failed
    /\ item[c] = "attached" /\ task[c] = NoTask
    /\ BeginChange(c, FALSE, TRUE)

\* reload(bitrateKbps:) and the audio and subtitle track changes:
\* restartAtCurrentPosition with an intent other than explicitRetry.
\* beginStreaming clears sentTranscodeStop (#527; before it only retry()
\* did).  reload clears
\* videoTranscodeApprovedForCurrentItem; a track change keeps it
\* (`isReload` picks which one the step is).  While a failure shows,
\* FailureRestartJoinsPendingStops (#530) makes the restart a
\* failureRetryTask that joins pendingStopTasks first (RetryProceeds);
\* without it the restart begins at once.
UserQuality(c) ==
    /\ st[c].life = "open"
    /\ st[c].userLeft > 0
    /\ st[c].failed => RestartFromFailure
    /\ \E isReload \in BOOLEAN :
        IF st[c].failed /\ FailureRestartJoinsPendingStops
        THEN /\ st' = [st EXCEPT
                   ![c].userLeft = @ - 1, ![c].retryGen = gen[c],
                   ![c].retryKind = "restart",
                   ![c].failStop = IF st[c].restop # NoStop THEN st[c].restop ELSE @,
                   ![c].restop = NoStop,
                   ![c].consent = 0, ![c].approved = @ /\ ~isReload]
             /\ UNCHANGED <<serverVars, ctlVars, wire, ghost>>
        ELSE BeginChange(c, isReload, FALSE)

\* The failureRetryTask's join: Retry's under RetryJoinsPendingStops, a
\* restart's (#530) always.
TaskJoined(c) ==
    IF st[c].retryKind = "retry" THEN RetryJoinsPendingStops => Joined(c)
    ELSE Joined(c)

\* st after the failureRetryTask restarts: Retry clears the error and
\* sentTranscodeStop; a quality restart also clears the error and clears the latch
\* with FixRestartResetsStopLatch (#527).
AfterTaskRestart(c) ==
    LET isRetry == st[c].retryKind = "retry" IN
    [st EXCEPT
        ![c].retryGen = 0,
        ![c].latch = IF isRetry \/ FixRestartResetsStopLatch THEN FALSE ELSE @,
        ![c].failed = FALSE,
        ![c].warmArmed = TRUE, ![c].failStop = NoStop, ![c].restop = NoStop]

\* retry(): failureRetryTask, which first joins pendingStopTasks.
Retry(c) ==
    /\ st[c].life = "open"
    /\ st[c].failed
    /\ st[c].retryGen = 0
    /\ st[c].userLeft > 0
    /\ st' = [st EXCEPT ![c].retryGen = gen[c], ![c].retryKind = "retry",
                        ![c].userLeft = @ - 1]
    /\ UNCHANGED <<serverVars, ctlVars, wire, ghost>>

\* failureRetryTask after `await waitForPendingStopRequests()`.  A task
\* that wakes to another generation clears failureRetryTask and returns
\* (#526; the restart core's RetryBails); it is left out here, no step.
\* A "restart" task that wakes to another generation also takes no step,
\* where the Swift clears the slot; no action bumps the generation during
\* the wait without cancelling the task, so nothing is lost.
\* The join returns when every detached stop is answered or its request
\* timed out (Joined).  A "restart" task (a quality or track change while
\* the failure showed) clears the error and skips the stop already joined.
RetryProceeds(c) ==
    LET isRetry == st[c].retryKind = "retry" IN
    /\ st[c].retryGen # 0
    /\ st[c].retryGen = gen[c]
    /\ TaskJoined(c)
    /\ RetryNeedsConfirmedStop => ~StopUnconfirmed(c)
    /\ st[c].restop = NoStop
    /\ RestartCore(c, FALSE, FALSE, FALSE)
    /\ st' = AfterTaskRestart(c)

\* The same task (Retry's, or a restart's from the overlay: joinFailedAttemptStop)
\* finding failedAttemptStopUnconfirmed set (#539): it re-sends the session's
\* stop once (plexFailedAttemptStop, not behind the latch) as
\* a pendingStopTasks entry and awaits it, bounded.  Not while a restart
\* from the error overlay runs (playbackTask != nil): that is refused.
RetryRestops(c) ==
    /\ RetryNeedsConfirmedStop
    /\ st[c].retryGen # 0
    /\ st[c].retryGen = gen[c]
    /\ st[c].restop = NoStop
    /\ TaskJoined(c)
    /\ StopUnconfirmed(c)
    /\ task[c] = NoTask
    /\ pendingStops' = Upd(pendingStops, c,
           pendingStops[c] \cup {ServerStopTicket(NewStop(c, Names(c)))})
    /\ SendStop(c, Names(c))
    /\ st' = [st EXCEPT ![c].restop = NewStopId(c, Names(c)), ![c].unconf = Names(c)]
    /\ ghost' = [ghost EXCEPT ![c].stopLog = @ \cup {LoggedStop(c, Names(c))}]
    /\ UNCHANGED <<gen, itemGen, item, task, unwinding, idleVars, wire>>

\* The re-sent stop is answered within its bound and the generation is
\* unchanged: the flag is cleared and the task restarts in the same run,
\* with its own kind's plan.  An answer that ended nothing (404) counts too:
\* the failed start may never have reached the server.
RetryRestopConfirmed(c) ==
    /\ st[c].restop # NoStop
    /\ st[c].retryGen # 0
    /\ st[c].retryGen = gen[c]
    /\ \E r \in StopReq(c, st[c].restop) : r.status = "acked" /\ ~r.late
    /\ RestartCore(c, FALSE, FALSE, FALSE)
    /\ st' = AfterTaskRestart(c)

\* The re-sent stop passed its bound: priorSessionStopUnconfirmed,
\* failureRetryTask cleared, so the next tap re-sends again.  Nothing
\* starts.
RetryRefused(c) ==
    /\ st[c].retryGen # 0
    /\ st[c].retryGen = gen[c]
    /\ \/ Unconfirmed(c, st[c].restop)
       \/ /\ st[c].restop = NoStop
          /\ TaskJoined(c)
          /\ StopUnconfirmed(c)
          /\ task[c] # NoTask
    /\ st' = [st EXCEPT ![c].retryGen = 0, ![c].restop = NoStop]
    /\ UNCHANGED <<serverVars, ctlVars, wire, ghost>>

\* stop().
Close(c) ==
    /\ st[c].life = "open"
    /\ Terminal(c, FALSE, FALSE, CloseSendsFinalStop)
    /\ st' = [st EXCEPT
           ![c].life = "closed", ![c].retryGen = 0, ![c].restop = NoStop,
           ![c].latch = CloseSendsFinalStop \/ @, ![c].consent = 0,
           ![c].due = DueAfter(c)]

\* The last repeat of a stop (PlexLateStartPolicy) after Close or a
\* failure.  It names the sessions whose start was unanswered then.  The
\* client cannot see a late start land.  That the schedule outlasts it is an
\* assumption, made here by waiting until none of those starts is on the
\* wire.  The earlier repeats end nothing this one would not, so they are
\* left out.  Only Close's repeats are joined: Retry does not wait.
RepeatStop(c) ==
    LET names == st[c].due
        closed == st[c].life = "closed"
    IN
    /\ names # {}
    /\ \A w \in wire[c] : w.build \notin names
    /\ SendStop(c, names)
    /\ pendingStops' = IF closed
           THEN Upd(pendingStops, c, pendingStops[c] \cup {ServerStopTicket(NewStop(c, names))})
           ELSE pendingStops
    /\ st' = [st EXCEPT ![c].due = {}]
    /\ ghost' = [ghost EXCEPT
           ![c].stopLog = @ \cup {LoggedStop(c, names)},
           ![c].closeStops = IF closed THEN @ \cup {NewStopId(c, names)} ELSE @,
           ![c].repeats = @ \cup {NewStopId(c, names)}]
    /\ UNCHANGED <<gen, itemGen, item, task, unwinding, idleVars, wire>>

\* The item fails or a watchdog fires: handlePlaybackFailure and the
\* timeouts that end in surfaceFailure.
Fail(c) ==
    /\ EnvFails
    /\ st[c].life = "open"
    /\ ~st[c].failed
    /\ item[c] = "attached" \/ task[c] # NoTask
    /\ SurfaceFailure(c, FALSE)

\* attemptStartupDeadlineRetry on the Plex lane: detach the abandoned
\* item and rebuild against the same session with no stop, once per armed
\* allowance.  Its triggers are item observers, which a restart removes,
\* so it fires only with an item and no restart under way.
WarmRetry(c) ==
    /\ WarmRetries
    /\ st[c].life = "open"
    /\ ~st[c].failed
    /\ st[c].warmArmed
    /\ item[c] = "attached"
    /\ task[c] = NoTask
    /\ RestartCore(c, FALSE, TRUE, FALSE)
    /\ st' = [st EXCEPT ![c].warmArmed = FALSE]

\* handlePlaybackFailure on a failed copy lane (directPlayFallbackArmed):
\* removeObservers and beginStreaming, whose startStreaming stops the
\* job, then finds the copy lane failed (suppressDirectPlayProbe) and
\* calls requestVideoTranscodeConsent instead of starting.  Not once the
\* user approved encoding for the item; the Original-quality condition
\* is not modelled.
PlayerNeedsConsent(c) ==
    /\ ConsentPossible
    /\ st[c].life = "open"
    /\ ~st[c].failed
    /\ ~st[c].approved
    /\ st[c].consent = 0
    /\ item[c] = "attached"
    /\ task[c] = NoTask
    /\ RestartCore(c, TRUE, FALSE, TRUE)
    /\ UNCHANGED st

\* approveVideoTranscoding: beginStreaming, an in-place restart.
Approve(c) ==
    /\ st[c].life = "open"
    /\ st[c].consent # 0 /\ st[c].consent = gen[c]
    /\ st[c].userLeft > 0
    /\ RestartCore(c, TRUE, FALSE, FALSE)
    /\ st' = [st EXCEPT
           ![c].consent = 0, ![c].approved = TRUE, ![c].userLeft = @ - 1,
           ![c].retryGen = 0, ![c].warmArmed = TRUE, ![c].restop = NoStop,
           ![c].latch = IF FixRestartResetsStopLatch THEN FALSE ELSE @]

\* declineVideoTranscoding: surfaceFailure.
Decline(c) ==
    /\ st[c].life = "open"
    /\ st[c].consent # 0 /\ st[c].consent = gen[c]
    /\ Terminal(c, FALSE, TRUE, TRUE)
    /\ st' = [st EXCEPT ![c].failed = TRUE, ![c].latch = TRUE,
                        ![c].due = DueAfter(c), ![c].consent = 0,
                        ![c].unconf = IF st[c].latch THEN @ ELSE Names(c)]

-----------------------------------------------------------------------------
(* The task                                                                *)

\* The task first runs: past its guard, an in-place restart sends the
\* stop and suspends in stopPreviousTranscode.
TaskSendsStop(c) ==
    /\ task[c] # NoTask
    /\ task[c].pc = "begin"
    /\ task[c].stopping /\ StopsPreviousFirst
    /\ SendStop(c, Names(c))
    /\ task' = Upd(task, c,
           [task[c] EXCEPT !.pc = "awaitStop", !.stop = NewStopId(c, Names(c))])
    /\ ghost' = [ghost EXCEPT ![c].stopLog = @ \cup {LoggedStop(c, Names(c))}]
    /\ st' = [st EXCEPT ![c].unconf = Names(c)]
    /\ UNCHANGED <<gen, itemGen, item, unwinding, pendingStops, idleVars, wire>>

\* The first start and the startup-deadline retry keep their session.
KeepsSession(t) == t.warm \/ t.gen = 1

\* stopPreviousTranscode has returned, or there was nothing to stop: the old
\* item is detached and the start gets its own session (renewPlexSession).
\* The decision follows, so a failure from here on names a session that may
\* never exist.
TaskRenews(c) ==
    LET t == task[c] IN
    /\ t # NoTask
    /\ ~t.ask /\ ~KeepsSession(t)
    /\ \/ t.pc = "begin" /\ ~(t.stopping /\ StopsPreviousFirst)
       \/ t.pc = "awaitStop" /\ StopWaitOver(c, t.stop)
    /\ st[c].sess + 1 < MaxGeneration
    /\ st' = [st EXCEPT ![c].sess = @ + 1]
    /\ item' = Upd(item, c, IF DetachesBeforeStart /\ t.stopping THEN Detached(c)
                            ELSE item[c])
    /\ task' = Upd(task, c, [t EXCEPT !.pc = "decide"])
    /\ ghost' = [ghost EXCEPT ![c].cancelled = @ \cup AbandonedStop(c, t)]
    /\ UNCHANGED <<serverVars, gen, itemGen, unwinding, pendingStops, idleVars, wire>>

\* The task reaches its start request: at once on the first start and on
\* the startup-deadline retry, otherwise after TaskRenews and the decision.
\*
\* The request that starts a transcoder is the fetch of the session's
\* media playlist.  `early` FALSE: the task makes it and waits (the
\* Original lane's start.m3u8 fetch and prewarm).  `early` TRUE: the task
\* attaches the item and AVPlayer makes it (every capped quality).
\* Without LateStarts requests are served in the order sent, so the two
\* differ by nothing a stop could see and only the first is taken.
TaskIssuesStart(c, early) ==
    LET t == task[c]
        q == ghost[c].issued + 1
        b == st[c].sess
        detached ==
            IF DetachesBeforeStart /\ t.stopping THEN Detached(c)
            ELSE item[c]
    IN
    /\ t # NoTask
    /\ ~t.ask
    /\ t.pc = IF KeepsSession(t) THEN "begin" ELSE "decide"
    /\ q < MaxGeneration
    /\ early => LateStarts
    /\ wire' = Upd(wire, c, wire[c] \cup {[seq |-> q, build |-> b]})
    /\ IF early
       THEN \* load(): a new generation, a clean error surface.
            /\ gen[c] < MaxGeneration
            /\ gen' = Upd(gen, c, gen[c] + 1)
            /\ itemGen' = Upd(itemGen, c, gen[c] + 1)
            /\ item' = Upd(item, c, "attached")
            /\ task' = Upd(task, c, NoTask)
            /\ st' = [st EXCEPT ![c].failed = FALSE]
            /\ ghost' = [ghost EXCEPT
                   ![c].issued = q, ![c].itemSeq = q]
       ELSE /\ item' = Upd(item, c, detached)
            /\ task' = Upd(task, c, [t EXCEPT !.pc = "negotiate", !.seq = q])
            /\ ghost' = [ghost EXCEPT
                   ![c].issued = q]
            /\ UNCHANGED <<gen, itemGen, st>>
    /\ UNCHANGED <<serverVars, unwinding, pendingStops, idleVars>>

\* The copy-lane rebuild's task, past stopPreviousTranscode, its guard
\* and the detach (#196): the copy lane failed, so startStreaming calls
\* requestVideoTranscodeConsent, which detaches again and calls
\* stopPreviousTranscode a second time.  The first stop's result was
\* discarded; a request the wait gave up on was cancelled.
TaskAsksConsent(c) ==
    LET t == task[c] IN
    /\ t # NoTask
    /\ \/ /\ t.ask
          /\ \/ t.pc = "begin" /\ ~(t.stopping /\ StopsPreviousFirst)
             \/ t.pc = "awaitStop" /\ StopWaitOver(c, t.stop)
       \* The decision itself can ask for consent.
       \/ t.pc = "decide" /\ ConsentPossible /\ ~st[c].approved
    /\ item' = Upd(item, c, Detached(c))
    /\ SendStop(c, Names(c))
    /\ task' = Upd(task, c,
           [t EXCEPT !.pc = "consentStop", !.stop = NewStopId(c, Names(c))])
    /\ ghost' = [ghost EXCEPT ![c].stopLog = @ \cup {LoggedStop(c, Names(c))},
                              ![c].cancelled = @ \cup AbandonedStop(c, t)]
    /\ st' = [st EXCEPT ![c].unconf = Names(c)]
    /\ UNCHANGED <<gen, itemGen, unwinding, pendingStops, idleVars, wire>>

\* requestVideoTranscodeConsent's stopPreviousTranscode returns, answered
\* or after two seconds, its result discarded (`try?`).  For Plex
\* mediaBrowserSession is nil, so the generation check follows and the
\* choice shows.
ConsentShows(c) ==
    LET t == task[c] IN
    /\ t # NoTask
    /\ t.pc = "consentStop"
    /\ StopWaitOver(c, t.stop)
    /\ task' = Upd(task, c, NoTask)
    /\ st' = [st EXCEPT ![c].consent = gen[c]]
    /\ ghost' = [ghost EXCEPT ![c].cancelled = @ \cup AbandonedStop(c, t)]
    /\ UNCHANGED <<serverVars, gen, itemGen, item, unwinding, pendingStops,
                   idleVars, wire>>

\* The current task's request fails.  Its catch surfaces the failure,
\* which does nothing when one is already showing.
StartFails(c) ==
    /\ EnvFails
    /\ task[c] # NoTask
    /\ task[c].pc = "negotiate"
    /\ IF st[c].failed
       THEN /\ task' = Upd(task, c, NoTask)
            /\ wire' = Upd(wire, c, WireAfterCancel(c))
            /\ UNCHANGED <<serverVars, gen, itemGen, item, unwinding,
                           pendingStops, idleVars, st, ghost>>
       ELSE SurfaceFailure(c, TRUE)

\* The answer reaches the current task, which passes its last check and
\* calls load().
TaskAttaches(c) ==
    /\ task[c] # NoTask
    /\ task[c].pc = "negotiated"
    /\ gen[c] < MaxGeneration
    /\ gen' = Upd(gen, c, gen[c] + 1)
    /\ itemGen' = Upd(itemGen, c, gen[c] + 1)
    /\ item' = Upd(item, c, "attached")
    /\ task' = Upd(task, c, NoTask)
    /\ st' = [st EXCEPT ![c].failed = FALSE]
    /\ ghost' = [ghost EXCEPT ![c].itemSeq = task[c].seq]
    /\ UNCHANGED <<serverVars, unwinding, pendingStops, idleVars, wire>>

\* A cancelled task wakes at a check and returns.  Every check of
\* startStreaming is a bare return: whatever its request created stays.
TaskUnwindExit(c, t) ==
    /\ t \in unwinding[c]
    /\ unwinding' = Upd(unwinding, c, unwinding[c] \ {t})
    /\ UNCHANGED <<serverVars, gen, itemGen, item, task, pendingStops,
                   idleVars, ownVars>>

TaskStep(c) ==
    \/ TaskSendsStop(c) \/ TaskRenews(c) \/ TaskAsksConsent(c) \/ ConsentShows(c)
    \/ TaskIssuesStart(c, FALSE) \/ TaskIssuesStart(c, TRUE)
    \/ TaskAttaches(c)
    \/ \E t \in unwinding[c] : TaskUnwindExit(c, t)

-----------------------------------------------------------------------------
(* Server                                                                  *)

\* The server acts on a start request.  It adds a job under the id
\* whatever already runs there (#27).  The exception is the one the
\* startup-deadline retry is designed on: a request that asks again for
\* what a running job was started for is served by that job.
AddJob(c, s) ==
    IF ~StartEndsOtherJobs THEN StartJob(c, s)
    ELSE /\ Latest(s) < MaxGeneration
         /\ server' = Settled(
                [server EXCEPT ![s] = [g \in Incarnations |->
                    IF g = NextIncarnation(s)
                    THEN [state |-> "encoding", owner |-> c, gen |-> g,
                          serverRecreated |-> FALSE, endedBy |-> 0]
                    ELSE IF g \in LiveUnder(s)
                    THEN [server[s][g] EXCEPT !.state = "stopped"]
                    ELSE server[s][g]]],
                stopReqs)
         /\ UNCHANGED stopReqs

StartLands(c, w) ==
    /\ w \in wire[c]
    /\ wire' = Upd(wire, c, wire[c] \ {w})
    /\ IF /\ WarmStartJoinsJob
          /\ \E g \in LiveUnder(Sid(c)) : ghost[c].jobBuild[g] = w.build
       THEN UNCHANGED <<serverVars, ghost>>
       ELSE /\ AddJob(c, Sid(c))
            /\ ghost' = [ghost EXCEPT
                   ![c].landed = NextIncarnation(Sid(c)),
                   ![c].jobSeq[NextIncarnation(Sid(c))] = w.seq,
                   ![c].jobBuild[NextIncarnation(Sid(c))] = w.build]
    /\ IF task[c] # NoTask /\ task[c].pc = "negotiate" /\ task[c].seq = w.seq
       THEN task' = Upd(task, c, [task[c] EXCEPT !.pc = "negotiated"])
       ELSE UNCHANGED task
    /\ UNCHANGED <<gen, itemGen, item, unwinding, pendingStops, idleVars, st>>

\* Jobs ended by the server action that changed TouchedReq.
Ended(s) ==
    {g \in Incarnations :
        /\ server[s][g].state \in LiveStates
        /\ server'[s][g].state = "stopped"}
WasCancelled(r) == <<r.gen, r.n>> \in ghost[r.c].cancelled
SentAt(r) ==
    (CHOOSE e \in ghost[r.c].stopLog : e.id = <<r.gen, r.n>>).at

\* The running jobs a stop can reach.  With FreshIdPerRestart: those of the
\* sessions it names.
NamedLive(r) ==
    LET e == CHOOSE x \in ghost[r.c].stopLog : x.id = <<r.gen, r.n>>
    IN {g \in LiveUnder(r.sid) : ghost[r.c].jobBuild[g] \in e.names}
Resolves(s, status) ==
    IF ~FreshIdPerRestart
    THEN IF status = "acked" THEN ServerAck(s) ELSE ServerFail(s)
    ELSE \E r \in InFlight(s) :
         \E G \in {NamedLive(r)} \cup (IF status = "failed" THEN {{}} ELSE {}) :
            /\ stopReqs' = Resolved(r, status)
            /\ server' = Settled(EndedBy(s, G, r), stopReqs')

\* A stop is applied, or ends unacknowledged.  A request the client
\* cancelled, or whose URLSession request timed out, is answered to
\* nobody; without CancelledStopCanLand it is also never applied.  The
\* ghost records a job ended by a stop that was sent before the job's own
\* start request: "cancelled" for a request the client's own code
\* cancelled (the excuse the weaker properties make), "live" otherwise,
\* a timed-out detached stop included.
Dropped(r) == WasCancelled(r) \/ TimedOut(r)
ServerResolves(s) ==
    /\ \/ /\ Resolves(s, "acked")
          /\ Dropped(TouchedReq) => CancelledStopCanLand
       \/ /\ Resolves(s, "failed")
          /\ IF Dropped(TouchedReq)
             THEN CancelledStopCanLand \/ Ended(s) = {}
             ELSE StopsCanFail
    /\ LET r == TouchedReq
           wrong == {g \in Ended(s) : ghost[r.c].jobSeq[g] > SentAt(r)}
       IN ghost' = [ghost EXCEPT ![r.c].wrongKills =
              @ \cup (IF wrong = {} THEN {}
                      ELSE {IF WasCancelled(r) THEN "cancelled" ELSE "live"})]
          \* Success and 404 both confirm (confirmPlexStop).
          /\ st' = [st EXCEPT ![r.c].unconf =
                 IF ~Dropped(r) /\ (\E x \in stopReqs' :
                        <<x.c, x.gen, x.n, x.status>> = <<r.c, r.gen, r.n, "acked">>)
                 THEN @ \ (CHOOSE x \in ghost[r.c].stopLog : x.id = <<r.gen, r.n>>).names
                 ELSE @]
    /\ UNCHANGED <<ctlVars, wire>>

\* Two seconds pass for a stop a task is awaiting, or the request timeout
\* for a detached stop (a pendingStopTasks entry).  For a stop nobody
\* awaits, late is no different from on time.
ClockTicks ==
    /\ StopsCanBeLate
    /\ ServerDelay
    /\ LET r == TouchedReq IN
       \/ /\ task[r.c] # NoTask /\ task[r.c].pc \in StopWaits
          /\ task[r.c].stop = <<r.gen, r.n>>
       \/ DetachedStop(r)
    /\ UNCHANGED <<ctlVars, ownVars>>

ServerStarts(c) == \E w \in wire[c] : StartLands(c, w)

Next ==
    \/ \E s \in SessionIds : ServerResolves(s)
    \/ ClockTicks
    \/ \E c \in Controllers :
          \/ Start(c) \/ UserQuality(c) \/ Retry(c) \/ RetryProceeds(c)
          \/ RetryRestops(c) \/ RetryRestopConfirmed(c) \/ RetryRefused(c)
          \/ Close(c) \/ RepeatStop(c) \/ Fail(c) \/ StartFails(c) \/ WarmRetry(c)
          \/ AbrSwitch(c) \/ PlayerNeedsConsent(c) \/ Approve(c) \/ Decline(c)
          \/ TaskStep(c)
          \/ ServerStarts(c)

Spec == Init /\ [][Next]_vars

\* The current task's own request is acted on.
CurrentStartLands(c) ==
    \E w \in wire[c] :
        /\ task[c] # NoTask /\ task[c].seq = w.seq
        /\ StartLands(c, w)

ClientFairness ==
    \A c \in Controllers :
        /\ WF_vars(TaskStep(c))
        /\ WF_vars(RetryProceeds(c))
        /\ WF_vars(RetryRestops(c))
        /\ WF_vars(RetryRestopConfirmed(c))
        /\ WF_vars(RetryRefused(c))
        /\ WF_vars(CurrentStartLands(c))

\* Every stop is answered or fails.  The user, failures and the watchdog
\* are never forced.
FairSpec ==
    /\ Spec
    /\ ClientFairness
    /\ \A s \in SessionIds : WF_vars(ServerResolves(s))

\* No stop is ever forced to an answer; only the clock runs.  This is the
\* dead connection the two-second bound exists for.
ClockFairSpec == Spec /\ ClientFairness /\ WF_vars(ClockTicks)

-----------------------------------------------------------------------------
(* Properties                                                              *)

\* The incarnations the server holds that c's requests created.
JobsOf(c) == {g \in Incarnations : server[Sid(c)][g].owner = c}

\* A stop that ends a job covers it: it was sent after the job's own
\* start request.  A stop sent before that request was meant for what
\* came earlier, and ending the newer job with it is the late stop of
\* proxy-review finding C.
StopNeverKillsSuccessor ==
    \A c \in Controllers : ghost[c].wrongKills = {}

\* What the code as it stands keeps: the same for every stop but those
\* whose request the client had cancelled (the bounded wait gave up, or
\* the awaiting task was cancelled).
LiveStopNeverKillsSuccessor ==
    \A c \in Controllers : "live" \notin ghost[c].wrongKills

\* The jobs a cancelled, unanswered stop is aimed at.
CancelNamed(c) ==
    {<<Sid(c), r.gen>> : r \in {x \in InFlightFrom(c, Sid(c)) : WasCancelled(x)}}

\* What the code as it stands keeps of OneEncoder: one owned job, beside
\* those a cancelled and still unanswered stop was aimed at.
OneEncoderOutsideCancelledStops ==
    \A c \in Controllers : Cardinality(Owned(c) \ CancelNamed(c)) <= 1

\* #196: no start request goes out while an older item is still attached.
\* Requests are routed by session id alone, so that item's pending media
\* request would land on the replacement.
NoZombieItem ==
    \A c \in Controllers :
        item[c] = "attached" => ghost[c].itemSeq = ghost[c].issued

\* A start that lands late, from a restart that was itself replaced, does
\* not end a newer job.
OldStartSparesNewJob ==
    [][\A c \in Controllers :
          \A w \in wire[c] \ wire'[c] :
          \A g \in Incarnations :
              (server[Sid(c)][g].state \in LiveStates /\ ghost[c].jobSeq[g] > w.seq)
              => server'[Sid(c)][g].state \in LiveStates]_vars

\* After Close, and while a failure shows with nothing under way, a stop
\* has been sent that covers every job this controller's requests
\* created.  "Sent" is the design's judgement: a stop that fails counts.
Covered(c, g) ==
    \E e \in ghost[c].stopLog :
        /\ e.at >= ghost[c].jobSeq[g]
        /\ FreshIdPerRestart => ghost[c].jobBuild[g] \in e.names
NoOrphans ==
    \A c \in Controllers :
        (\/ st[c].life = "closed"
         \/ st[c].failed /\ task[c] = NoTask /\ st[c].retryGen = 0)
        => \A g \in JobsOf(c) : Covered(c, g)

\* The same question asked of the server: once Close's stops, if it had any
\* to send, are acknowledged and nothing of this controller's is on the wire, the
\* server runs nothing for it.
CloseStopsAcked(c) ==
    \A id \in ghost[c].closeStops : \A r \in StopReq(c, id) : r.status = "acked"
CleanAfterAckedClose ==
    \A c \in Controllers :
        (/\ st[c].life = "closed"
         /\ st[c].due = {}
         /\ CloseStopsAcked(c)
         /\ wire[c] = {}
         /\ InFlightFrom(c, Sid(c)) = {})
        => Live(c) = {}

\* The same while a failure shows, once every stop is acknowledged.
CleanAfterAckedFailure ==
    \A c \in Controllers :
        (/\ st[c].failed /\ task[c] = NoTask
         /\ st[c].due = {} /\ wire[c] = {}
         /\ \A r \in stopReqs : r.c = c => r.status = "acked")
        => Live(c) = {}

\* Retry, or a change from the error overlay, starts only after every job
\* sent so far was stopped, also one whose own stop was lost before a
\* restart failed.  On a server that keeps old jobs nothing else ends it.
RetryLeavesNothing ==
    [][\A c \in Controllers :
          (st[c].retryGen # 0 /\ st[c].failed /\ st'[c].life = "open" /\ ~st'[c].failed)
          => Live(c) = {}]_vars

\* Negative witness for it: such a Retry follows a lost stop.
NoRetryAfterLostStop ==
    \A c \in Controllers :
        ~(/\ task[c] # NoTask /\ task[c].pc = "decide" /\ ~task[c].stopping
          /\ st[c].sess > 2
          /\ \E r \in StopsFor(c, Sid(c), 1) : r.status = "failed")

\* Negative witnesses: a repeated stop is what ends a job, after Close or
\* while a failure shows.
RepeatEndedJob(c) ==
    \E id \in ghost[c].repeats, j \in JobsOf(c) :
        /\ \E r \in StopReq(c, id) : r.status = "acked"
        /\ id[1] = j /\ server[Sid(c)][j].endedBy = j
NoRepeatAfterClose ==
    \A c \in Controllers : ~(st[c].life = "closed" /\ RepeatEndedJob(c))
NoRepeatAfterFailure ==
    \A c \in Controllers : ~(st[c].failed /\ st[c].life = "open" /\ RepeatEndedJob(c))

\* While the consent choice shows, nothing is attached and no job the
\* client owns runs: "Stop any copy/audio-conversion job before
\* presenting the choice" (requestVideoTranscodeConsent).  A stop still
\* unanswered, cancelled or not, leaves its job owned.
ConsentShowing(c) == st[c].consent # 0 /\ st[c].consent = gen[c]
ConsentBoundary ==
    \A c \in Controllers :
        ConsentShowing(c) => item[c] # "attached" /\ Owned(c) = {}

-----------------------------------------------------------------------------
(* Route constraints.  A Finding config that must show one route to a      *)
(* violation, where a shorter route exists, names one as its CONSTRAINT.   *)

\* The consent route: the only user action is Approve (no quality change,
\* no Retry), and the Approve restart's own stop is answered within its
\* wait, so a stale stop that ends the encode is one the consent request
\* sent.
ConsentRoute ==
    \A c \in Controllers :
        /\ st[c].userLeft = MaxUserActions \/ st[c].approved
        /\ (st[c].approved /\ task[c] # NoTask /\ task[c].pc \in StopWaits)
           => \A r \in StopReq(c, task[c].stop) : ~r.late

-----------------------------------------------------------------------------
(* Liveness                                                                *)

\* A start or restart ends: it attaches, fails or is closed.  Under
\* ClockFairSpec this is what the two-second bound buys.
RestartSettles ==
    \A c \in Controllers : task[c] # NoTask ~> task[c] = NoTask

\* After Close every task returns and the joined cleanup ends.
CloseCleansUp ==
    \A c \in Controllers :
        st[c].life = "closed" ~> unwinding[c] = {} /\ Joined(c)
=============================================================================
