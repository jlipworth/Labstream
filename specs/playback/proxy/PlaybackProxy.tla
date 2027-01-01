--------------------------- MODULE PlaybackProxy ---------------------------
\* MODELS: PMSKit/Sources/PMSKit/MediaSession/MediaSessionProxy.swift
\* MODELS: PMSKit/Sources/PMSKit/MediaSession/LoopbackOrigin.swift
\* MODELS: PMSKit/Sources/PMSKit/MediaSession/UpstreamConnection.swift
\* MODELS: PMSKit/Sources/PMSKit/Transcode/SeekRestartBudget.swift
\* MODELS: Labstream/Shared/Player/PlaybackController.swift
\* MODELS: Labstream/Shared/Player/PlaybackController+Streaming.swift
(***************************************************************************)
(* The PMSKit side of the loopback HLS proxy: one MediaSessionProxy actor, *)
(* and for each open its own LoopbackOrigin (an NWListener on a serial     *)
(* dispatch queue, and the handler Tasks it tracks), UpstreamConnection    *)
(* and SessionBox, which fetch upstream.  The controller side (the         *)
(* remoteHLSProxy slot) is specs/playback/restart; here the caller is      *)
(* abstract.                                                               *)
(*                                                                         *)
(* Each run of an actor between two awaits is one action, and so is each  *)
(* block on the origin's serial queue.                                     *)
(*                                                                         *)
(*   Caller   CallStandUp (standUpLoopback up to `await origin.start`),    *)
(*            Resume (the rest of standUpLoopback, plus the caller's       *)
(*            re-check), Teardown, CallerStop                              *)
(*   Proxy    DeliverStop (stop(generation:), called from a Task)          *)
(*   Queue    QueueStep: a `build` block (origin.listen) or, before #533,  *)
(*            a `cancel` block; ListenerReady, ListenerFails (the          *)
(*            listener's state handler), Accept (newConnectionHandler)     *)
(*   Handler  HeadArrives, HeadAbort (readHead), FetchStart (serve calls   *)
(*            UpstreamConnection.open), FetchOk, FetchFail (open's catch,  *)
(*            on the connection actor), Rotate (SessionBox.rotate and the  *)
(*            retry), FetchFail2, StartBody and BodyEnds (media is passed  *)
(*            on as it arrives), BodyBlocks, PlayerLeaves                *)
(*                                                                         *)
(* A standUpLoopback call is an attempt o in 1..MaxOpens.  Its listener,   *)
(* its UpstreamConnection and the handlers that listener accepts are       *)
(* indexed by o; the generation the proxy hands out for it is genOf[o].    *)
(* The origin and the SessionBox are indexed by Slot(o): o itself, or one  *)
(* slot for all opens when the proxy shared them (before #533/#534).       *)
(*                                                                         *)
(* origin.stop() then transport.close() is one step here.  In between, a   *)
(* handler can still rotate or start a fetch; close() then ends both, all  *)
(* before stop(generation:) returns.                                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    \* Bounds.
    Controllers,       \* callers of the one proxy (the app: one, once)
    MaxOpens,          \* standUpLoopback calls, all callers together
    MaxConns,          \* connections the listeners accept, all together
    RotateBudget,      \* SeekRestartBudget.burstLimit per UpstreamConnection

    \* What the run includes.
    AllowReopen,       \* a caller may call standUpLoopback again on the same proxy
    EnvFails,          \* a listener may fail to bind or start

    \* Shipping behaviour; TRUE is the code.
    StopChecksGeneration,  \* stop(generation:)'s guard
    ReopenStopsPrior,      \* standUpLoopback stops the prior listener first
    RotateFenced,          \* adada9d3: stale-generation retry, compare-and-swap
                           \* rotate, draining (not cancelling) the old session
    RotateCAS,             \* SessionBox.rotate(ifCurrent:)'s compare

    \* The caller.  TRUE is what PlaybackController does.
    CallerCancels,     \* teardown cancels the task awaiting standUpLoopback
    CallerRechecks,    \* after standUpLoopback returns, a torn-down caller stops it

    \* Shipped fixes; TRUE is the code.
    FixCancelHandlers,     \* #533: origin.stop() acts at once: it cancels the listener and the
                           \* handler Tasks, closes the connections and refuses new ones.
                           \* FALSE only queues the listener cancel
    FixInvalidateOnStop,   \* #534: ending a session invalidates its upstream URLSession
    FixOwnPerOpen          \* each open owns its origin and SessionBox.  FALSE shares one of
                           \* each between all opens of the proxy

ASSUME MaxOpens \in Nat \ {0} /\ MaxConns \in Nat /\ RotateBudget \in Nat

Attempts == 1..MaxOpens
HandlerPcs == {"head", "pre", "fetch", "rotate", "fetch2", "body", "done"}
CallerPcs == {"idle", "awaitStart", "open", "done"}

VARIABLES
    \* Callers.
    cpc,        \* where the caller is
    catt,       \* the attempt it is awaiting or holds
    chgen,      \* the generation of the handle it holds
    cwant,      \* it has torn down (Close, failure, superseded)
    copens,     \* standUpLoopback calls it made

    \* MediaSessionProxy.
    current,    \* current?.generation, 0 for nil
    genCounter, \* generationCounter
    nAtt,       \* attempts made
    owner,      \* the caller of each attempt
    genOf,      \* the generation each attempt was handed, 0 until it succeeds

    \* LoopbackOrigin.
    lref,       \* by slot: the listener the origin's `listener` refers to, 0 for nil
    lstate,     \* each attempt's listener: none starting ready failed cancelled
    sres,       \* each ListenerStartState result: none ok fail cancel
    queue,      \* by slot: blocks waiting on the origin's serial queue

    stops,      \* stop(generation:) calls in flight

    hs,         \* handlers: [o, pc, g (session generation of its fetch), cx (Task
                \* cancelled), late (accepted after its session was torn
                \* down), lf (started a fetch after that)]

    \* SessionBox (by slot) and UpstreamConnection (by attempt).
    boxGen,     \* SessionBox.generation
    boxValid,   \* the current URLSession is not invalidated
    deadGens,   \* generations whose session was cancelled
    budget,     \* rotates each attempt's UpstreamConnection still allows
    busy,       \* the handler inside a connection actor's catch, 0 for none

    \* Ghosts.
    down,         \* the proxy has torn the attempt's session down
    stopKill,     \* the generation of the stop that tore it down, 0 for none
    crossCancel,  \* a cancel issued for one attempt cancelled another's listener
    lateFetch,    \* a handler started an upstream fetch after its session was torn down
    lateAccept,   \* a connection was served after its session was torn down
    badRotate,    \* a rotate retired a generation the rotating fetch did not use
    staleIgnored, \* a stop for another live generation was ignored
    stopSawNil,   \* a stop arrived while no session was current
    casRejected,  \* SessionBox.rotate refused a stale generation
    staleRetry,   \* open's catch took the stale-generation retry
    reopenTore    \* a re-open tore down a live session

callerVars == <<cpc, catt, chgen, cwant, copens>>
proxyVars == <<current, genCounter, nAtt, owner, genOf>>
originVars == <<lref, lstate, sres, queue>>
upVars == <<boxGen, boxValid, deadGens, budget, busy>>
ghostVars == <<down, stopKill, crossCancel, lateFetch, lateAccept, badRotate,
               staleIgnored, stopSawNil, casRejected, staleRetry, reopenTore>>
vars == <<callerVars, proxyVars, originVars, stops, hs, upVars, ghostVars>>

-----------------------------------------------------------------------------
\* Helpers.

Live(o) == lstate[o] \in {"starting", "ready"}

AttOf(g) == CHOOSE o \in Attempts : genOf[o] = g

CurAtt == IF current = 0 THEN 0 ELSE AttOf(current)

Cancel(o) == [k |-> "cancel", o |-> o]
Build(o) == [k |-> "build", o |-> o]

Slot(o) == IF FixOwnPerOpen THEN o ELSE 1

Awaited(o) == \E c \in Controllers : cpc[c] = "awaitStart" /\ catt[c] = o

\* origin.stop() for attempt o, issued by the stop of attempt `issuer` (the same one unless the
\* generation guard is off).  Shipped: under the origin's lock it takes the listener, completes
\* the start with CancellationError and cancels.  Before #533 it queued the cancel.
LstateAfter(o) ==
    IF FixCancelHandlers /\ lref[Slot(o)] # 0 /\ Live(lref[Slot(o)])
    THEN [lstate EXCEPT ![lref[Slot(o)]] = "cancelled"] ELSE lstate

LrefAfter(o) == IF FixCancelHandlers THEN [lref EXCEPT ![Slot(o)] = 0] ELSE lref

SresAfter(o) ==
    IF FixCancelHandlers /\ sres[o] = "none" THEN [sres EXCEPT ![o] = "cancel"] ELSE sres

QueueAfter(o, issuer) ==
    IF FixCancelHandlers THEN queue ELSE [queue EXCEPT ![Slot(o)] = Append(@, Cancel(issuer))]

CrossAfter(o, issuer) ==
    \/ crossCancel
    \/ /\ FixCancelHandlers
       /\ lref[Slot(o)] # 0
       /\ Live(lref[Slot(o)])
       /\ lref[Slot(o)] # issuer

StopOrigin(o, issuer) ==
    /\ lstate' = LstateAfter(o)
    /\ lref' = LrefAfter(o)
    /\ sres' = SresAfter(o)
    /\ queue' = QueueAfter(o, issuer)
    /\ crossCancel' = CrossAfter(o, issuer)

\* What ending sessions S does to the handlers: a connection still reading its head is closed,
\* and a running handler's Task is cancelled.
DownAfter(S) == [o \in Attempts |-> down[o] \/ o \in S]

HsAfterTeardown(S) ==
    IF FixCancelHandlers
    THEN [i \in 1..Len(hs) |->
            IF hs[i].o \in S
            THEN [hs[i] EXCEPT !.cx = TRUE, !.pc = IF @ = "head" THEN "done" ELSE @]
            ELSE hs[i]]
    ELSE hs

\* SessionBox.close() for sessions S.
Closed(S) == {k \in Attempts : FixInvalidateOnStop /\ \E o \in S : Slot(o) = k}
ValidAfter(S) == [k \in Attempts |-> boxValid[k] /\ k \notin Closed(S)]
DeadAfter(S) ==
    [k \in Attempts |-> IF k \in Closed(S) THEN deadGens[k] \cup {boxGen[k]} ELSE deadGens[k]]

\* A handler about to call makeAttempt() and fetch on the current session.  SessionBox makes no
\* task for a cancelled handler or on a closed box.
CanFetch(h) == ~h.cx /\ boxValid[Slot(h.o)]

FetchOn(h, nxt, gen) ==
    IF CanFetch(h) THEN [h EXCEPT !.pc = nxt, !.g = gen, !.lf = (h.lf \/ down[h.o])]
                   ELSE [h EXCEPT !.pc = "done"]

LateIf(h) == lateFetch \/ (CanFetch(h) /\ down[h.o])

-----------------------------------------------------------------------------
Init ==
    /\ cpc = [c \in Controllers |-> "idle"]
    /\ catt = [c \in Controllers |-> 0]
    /\ chgen = [c \in Controllers |-> 0]
    /\ cwant = [c \in Controllers |-> FALSE]
    /\ copens = [c \in Controllers |-> 0]
    /\ current = 0
    /\ genCounter = 0
    /\ nAtt = 0
    /\ owner = [o \in Attempts |-> CHOOSE c \in Controllers : TRUE]
    /\ genOf = [o \in Attempts |-> 0]
    /\ lref = [k \in Attempts |-> 0]
    /\ lstate = [o \in Attempts |-> "none"]
    /\ sres = [o \in Attempts |-> "none"]
    /\ queue = [k \in Attempts |-> <<>>]
    /\ stops = {}
    /\ hs = <<>>
    /\ boxGen = [k \in Attempts |-> 0]
    /\ boxValid = [k \in Attempts |-> TRUE]
    /\ deadGens = [k \in Attempts |-> {}]
    /\ budget = [o \in Attempts |-> RotateBudget]
    /\ busy = [o \in Attempts |-> 0]
    /\ down = [o \in Attempts |-> FALSE]
    /\ stopKill = [o \in Attempts |-> 0]
    /\ crossCancel = FALSE
    /\ lateFetch = FALSE
    /\ lateAccept = FALSE
    /\ badRotate = FALSE
    /\ staleIgnored = FALSE
    /\ stopSawNil = FALSE
    /\ casRejected = FALSE
    /\ staleRetry = FALSE
    /\ reopenTore = FALSE

-----------------------------------------------------------------------------
\* Callers and the proxy actor.

\* standUpLoopback up to `await origin.start`: end a current session (re-open), make this open's
\* session, and run start's continuation body (install, queue.async the build).
CallStandUp(c) ==
    /\ nAtt < MaxOpens
    /\ ~cwant[c]
    /\ \/ cpc[c] = "idle" /\ (AllowReopen \/ copens[c] = 0)
       \/ cpc[c] = "open" /\ AllowReopen
    /\ LET o == nAtt + 1
           prior == CurAtt
           tear == current # 0
           S == IF tear THEN {prior} ELSE {}
           stopsPrior == tear /\ ReopenStopsPrior
           q == IF stopsPrior THEN QueueAfter(prior, prior) ELSE queue
           valid == ValidAfter(S)
           k == Slot(o)
       IN /\ nAtt' = o
          /\ owner' = [owner EXCEPT ![o] = c]
          /\ queue' = [q EXCEPT ![k] = Append(@, Build(o))]
          /\ IF stopsPrior
             THEN /\ lstate' = LstateAfter(prior)
                  /\ lref' = LrefAfter(prior)
                  /\ crossCancel' = CrossAfter(prior, prior)
             ELSE UNCHANGED <<lstate, lref, crossCancel>>
          /\ current' = 0
          /\ down' = DownAfter(S)
          /\ hs' = HsAfterTeardown(S)
          /\ deadGens' = DeadAfter(S)
          /\ boxGen' = IF valid[k] THEN boxGen ELSE [boxGen EXCEPT ![k] = @ + 1]
          /\ boxValid' = [valid EXCEPT ![k] = TRUE]
          /\ reopenTore' = (reopenTore \/ tear)
          /\ cpc' = [cpc EXCEPT ![c] = "awaitStart"]
          /\ catt' = [catt EXCEPT ![c] = o]
          /\ copens' = [copens EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<chgen, cwant, genCounter, genOf, sres, stops,
                   budget, busy, stopKill, lateFetch, lateAccept, badRotate,
                   staleIgnored, stopSawNil, casRejected, staleRetry>>

\* The rest of standUpLoopback once start's continuation has resumed, and the caller's own
\* step after it returns.  Success ends a session another caller opened during the await, hands
\* out the next generation and sets `current`; the PlaybackController caller then re-checks
\* `!Task.isCancelled, generation == playbackGeneration` and stops the handle it was just
\* given.  Failure runs the catch, which ends this open's own session.  With one shared
\* origin, success overwrote `current` and failure cleared it, whoever's it was.
Resume(c) ==
    /\ cpc[c] = "awaitStart"
    /\ LET o == catt[c] IN
       /\ sres[o] # "none"
       /\ IF sres[o] = "ok"
          THEN LET g == genCounter + 1
                   displaces == FixOwnPerOpen /\ current # 0
                   S == IF displaces THEN {CurAtt} ELSE {}
               IN
               /\ genCounter' = g
               /\ genOf' = [genOf EXCEPT ![o] = g]
               /\ current' = g
               /\ IF cwant[c]
                  THEN /\ stops' = IF CallerRechecks THEN stops \cup {g} ELSE stops
                       /\ cpc' = [cpc EXCEPT ![c] = "done"]
                       /\ chgen' = chgen
                  ELSE /\ stops' = stops
                       /\ cpc' = [cpc EXCEPT ![c] = "open"]
                       /\ chgen' = [chgen EXCEPT ![c] = g]
               /\ IF displaces THEN StopOrigin(CurAtt, CurAtt)
                               ELSE UNCHANGED <<originVars, crossCancel>>
               /\ down' = DownAfter(S)
               /\ hs' = HsAfterTeardown(S)
               /\ boxValid' = ValidAfter(S)
               /\ deadGens' = DeadAfter(S)
          ELSE LET S == {o} \cup (IF ~FixOwnPerOpen /\ current # 0 THEN {CurAtt} ELSE {}) IN
               /\ StopOrigin(o, o)
               /\ current' = IF FixOwnPerOpen THEN current ELSE 0
               /\ down' = DownAfter(S)
               /\ hs' = HsAfterTeardown(S)
               /\ boxValid' = ValidAfter(S)
               /\ deadGens' = DeadAfter(S)
               /\ cpc' = [cpc EXCEPT ![c] = IF cwant[c] THEN "done" ELSE "idle"]
               /\ UNCHANGED <<genCounter, genOf, stops, chgen>>
    /\ UNCHANGED <<catt, cwant, copens, nAtt, owner, boxGen,
                   budget, busy, stopKill, lateFetch, lateAccept, badRotate,
                   staleIgnored, stopSawNil, casRejected, staleRetry, reopenTore>>

\* The caller tears down (Close, a surfaced failure, a superseding restart).  While it awaits
\* standUpLoopback that is playbackTask.cancel(): start's onCancel stops that open's origin,
\* which completes the start with CancellationError if nothing else has.  An open caller sends
\* stop(generation:) from a Task (pendingStopTasks).
Teardown(c) ==
    /\ ~cwant[c]
    /\ cpc[c] \in {"idle", "awaitStart", "open"}
    /\ cwant' = [cwant EXCEPT ![c] = TRUE]
    /\ CASE cpc[c] = "awaitStart" ->
              /\ IF CallerCancels
                 THEN LET o == catt[c] IN
                      /\ sres' = IF sres[o] = "none" THEN [sres EXCEPT ![o] = "cancel"] ELSE sres
                      /\ lstate' = LstateAfter(o)
                      /\ lref' = LrefAfter(o)
                      /\ queue' = QueueAfter(o, o)
                      /\ crossCancel' = CrossAfter(o, o)
                 ELSE UNCHANGED <<originVars, crossCancel>>
              /\ UNCHANGED <<cpc, stops>>
         [] cpc[c] = "open" ->
              /\ stops' = stops \cup {chgen[c]}
              /\ cpc' = [cpc EXCEPT ![c] = "done"]
              /\ UNCHANGED <<originVars, crossCancel>>
         [] OTHER ->
              /\ cpc' = [cpc EXCEPT ![c] = "done"]
              /\ UNCHANGED <<originVars, crossCancel, stops>>
    /\ UNCHANGED <<catt, chgen, copens, proxyVars, hs, upVars, down, stopKill, lateFetch,
                   lateAccept, badRotate, staleIgnored, stopSawNil, casRejected, staleRetry,
                   reopenTore>>

\* A caller that reuses the proxy stops its session and may later re-open (the API allows it;
\* PlaybackController builds a new proxy per stand-up).
CallerStop(c) ==
    /\ AllowReopen
    /\ ~cwant[c]
    /\ cpc[c] = "open"
    /\ stops' = stops \cup {chgen[c]}
    /\ cpc' = [cpc EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<catt, chgen, cwant, copens, proxyVars, originVars, hs, upVars, ghostVars>>

\* stop(generation:): guard current's generation == generation, then end that session:
\* origin.stop(), transport.close(), current = nil.
DeliverStop(g) ==
    /\ g \in stops
    /\ stops' = stops \ {g}
    /\ IF current # 0 /\ (~StopChecksGeneration \/ current = g)
       THEN LET o == CurAtt IN
            /\ StopOrigin(o, AttOf(g))
            /\ current' = 0
            /\ down' = DownAfter({o})
            /\ hs' = HsAfterTeardown({o})
            /\ boxValid' = ValidAfter({o})
            /\ deadGens' = DeadAfter({o})
            /\ stopKill' = [stopKill EXCEPT ![o] = g]
            /\ UNCHANGED <<staleIgnored, stopSawNil>>
       ELSE /\ staleIgnored' = (staleIgnored \/ current # 0)
            /\ stopSawNil' = (stopSawNil \/ current = 0)
            /\ UNCHANGED <<originVars, crossCancel, current, down, hs, boxValid, deadGens, stopKill>>
    /\ UNCHANGED <<callerVars, genCounter, nAtt, owner, genOf,
                   boxGen, budget, busy, lateFetch, lateAccept, badRotate,
                   casRejected, staleRetry, reopenTore>>

-----------------------------------------------------------------------------
\* The origin's serial queue and the listener.

\* One block.  `build` is origin.listen: skip if the start already completed (a stop completes
\* it), else make the listener and record it, or fail to make it.  `cancel` (before #533) is
\* `self.listener?.cancel(); self.listener = nil`, whichever listener that is when it runs.
QueueStep(k) ==
    /\ queue[k] # <<>>
    /\ queue' = [queue EXCEPT ![k] = Tail(@)]
    /\ LET it == Head(queue[k])
           ref == lref[k]
       IN
       IF it.k = "build"
       THEN IF sres[it.o] # "none"
            THEN UNCHANGED <<lref, lstate, sres, crossCancel>>
            ELSE \/ /\ lref' = [lref EXCEPT ![k] = it.o]
                    /\ lstate' = [lstate EXCEPT ![it.o] = "starting"]
                    /\ UNCHANGED <<sres, crossCancel>>
                 \/ /\ EnvFails
                    /\ sres' = [sres EXCEPT ![it.o] = "fail"]
                    /\ UNCHANGED <<lref, lstate, crossCancel>>
       ELSE IF ref # 0
            THEN /\ lstate' = [lstate EXCEPT ![ref] = IF Live(ref) THEN "cancelled" ELSE @]
                 /\ crossCancel' = (crossCancel \/ (Live(ref) /\ ref # it.o))
                 /\ lref' = [lref EXCEPT ![k] = 0]
                 /\ UNCHANGED sres
            ELSE UNCHANGED <<lref, lstate, sres, crossCancel>>
    /\ UNCHANGED <<callerVars, proxyVars, stops, hs, upVars, down, stopKill, lateFetch,
                   lateAccept, badRotate, staleIgnored, stopSawNil, casRejected, staleRetry,
                   reopenTore>>

ListenerReady(o) ==
    /\ lstate[o] = "starting"
    /\ lstate' = [lstate EXCEPT ![o] = "ready"]
    /\ sres' = IF sres[o] = "none" THEN [sres EXCEPT ![o] = "ok"] ELSE sres
    /\ UNCHANGED <<callerVars, proxyVars, lref, queue, stops, hs, upVars, ghostVars>>

ListenerFails(o) ==
    /\ EnvFails
    /\ lstate[o] = "starting"
    /\ lstate' = [lstate EXCEPT ![o] = "failed"]
    /\ sres' = IF sres[o] = "none" THEN [sres EXCEPT ![o] = "fail"] ELSE sres
    /\ UNCHANGED <<callerVars, proxyVars, lref, queue, stops, hs, upVars, ghostVars>>

\* newConnectionHandler -> handle(conn): start the connection and read its head.  A client
\* can only connect to a port it was given: the attempt's handle must have been returned to
\* a caller that kept it (not one that re-checked and stopped it).  A stopped origin refuses
\* the connection.
Accept(o) ==
    /\ lstate[o] = "ready"
    /\ genOf[o] # 0
    /\ \E c \in Controllers : chgen[c] = genOf[o]
    /\ Len(hs) < MaxConns
    /\ ~(FixCancelHandlers /\ down[o])
    /\ hs' = Append(hs, [o |-> o, pc |-> "head", g |-> 0, cx |-> FALSE,
                          late |-> down[o], lf |-> FALSE])
    /\ lateAccept' = (lateAccept \/ down[o])
    /\ UNCHANGED <<callerVars, proxyVars, originVars, stops, upVars, down, stopKill,
                   crossCancel, lateFetch, badRotate, staleIgnored, stopSawNil, casRejected,
                   staleRetry, reopenTore>>

-----------------------------------------------------------------------------
\* Handlers: readHead, the handler Task, serve and UpstreamConnection.open.

HandlerStep(i, newH) ==
    /\ hs' = [hs EXCEPT ![i] = newH]

HUnchanged == UNCHANGED <<callerVars, proxyVars, originVars, stops>>

\* readHead delivers the head and the Task starts (serve's P7 resource await folded in).
HeadArrives(i) ==
    /\ hs[i].pc = "head"
    /\ HandlerStep(i, [hs[i] EXCEPT !.pc = "pre"])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* The client closes or the read fails: done(nil), conn.cancel().
HeadAbort(i) ==
    /\ hs[i].pc = "head"
    /\ HandlerStep(i, [hs[i] EXCEPT !.pc = "done"])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* connection.open: makeAttempt() captures the current session and generation and the
\* request goes out.  An actor step of the attempt's UpstreamConnection.
FetchStart(i) ==
    /\ hs[i].pc = "pre"
    /\ busy[hs[i].o] = 0
    /\ HandlerStep(i, FetchOn(hs[i], "fetch", boxGen[Slot(hs[i].o)]))
    /\ lateFetch' = LateIf(hs[i])
    /\ HUnchanged
    /\ UNCHANGED <<upVars, down, stopKill, crossCancel, lateAccept, badRotate, staleIgnored,
                   stopSawNil, casRejected, staleRetry, reopenTore>>

\* A fetch returns a whole response (a playlist); the handler sends it and closes.  A cancelled session's
\* fetches only fail.
FetchOk(i) ==
    /\ hs[i].pc \in {"fetch", "fetch2"}
    /\ hs[i].g \notin deadGens[Slot(hs[i].o)]
    /\ HandlerStep(i, [hs[i] EXCEPT !.pc = "done"])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* The first bytes of media arrive.  The handler answers the player and passes the rest on, still
\* reading from the session its fetch used.
StartBody(i) ==
    /\ hs[i].pc \in {"fetch", "fetch2"}
    /\ ~hs[i].cx
    /\ hs[i].g \notin deadGens[Slot(hs[i].o)]
    /\ HandlerStep(i, [hs[i] EXCEPT !.pc = "body"])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* The body ends or fails.  Bytes have been sent, so there is no retry.  A wedge may still replace
\* the session for later requests (bodyFailed, one step on the connection actor).
BodyEnds(i) ==
    /\ hs[i].pc = "body"
    /\ LET h == hs[i]
           o == h.o
           k == Slot(o)
       IN
       /\ HandlerStep(i, [h EXCEPT !.pc = "done"])
       /\ \/ UNCHANGED upVars
          \/ /\ ~h.cx /\ busy[o] = 0 /\ budget[o] > 0
             /\ boxGen[k] = h.g
             /\ budget' = [budget EXCEPT ![o] = @ - 1]
             /\ boxGen' = IF boxValid[k] THEN [boxGen EXCEPT ![k] = @ + 1] ELSE boxGen
             /\ UNCHANGED <<boxValid, deadGens, busy>>
    /\ HUnchanged /\ UNCHANGED ghostVars

\* The player has stopped reading and a suspend had no effect: the blocked session is replaced for
\* later requests, without using the budget.  This body stays on it.
BodyBlocks(i) ==
    /\ hs[i].pc = "body"
    /\ LET k == Slot(hs[i].o) IN
       /\ boxValid[k]
       /\ boxGen[k] = hs[i].g
       /\ boxGen' = [boxGen EXCEPT ![k] = @ + 1]
    /\ HUnchanged /\ UNCHANGED <<hs, boxValid, deadGens, budget, busy, ghostVars>>

\* The player closes its connection while its handler runs: the handler's Task is cancelled, as by
\* a stop, but the proxy stays open.
PlayerLeaves(i) ==
    /\ hs[i].pc \in {"pre", "fetch", "rotate", "fetch2", "body"}
    /\ ~hs[i].cx
    /\ HandlerStep(i, [hs[i] EXCEPT !.cx = TRUE])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* The single retry fails: the error surfaces as a 502.
FetchFail2(i) ==
    /\ hs[i].pc = "fetch2"
    /\ HandlerStep(i, [hs[i] EXCEPT !.pc = "done"])
    /\ HUnchanged /\ UNCHANGED <<upVars, ghostVars>>

\* The first fetch throws; open's catch on the connection actor.  A cancelled handler ends
\* there.  If the session generation moved on, retry once on the current session.  Otherwise a
\* cancelled fetch is not a wedge, a non-wedge error surfaces, and a wedge with budget left
\* takes the budget and goes on to rotate in the same actor step (busy holds the actor).
FetchFail(i) ==
    /\ hs[i].pc = "fetch"
    /\ LET h == hs[i]
           o == h.o
           gen == boxGen[Slot(o)]
       IN
       /\ busy[o] = 0
       /\ IF h.cx
          THEN /\ HandlerStep(i, [h EXCEPT !.pc = "done"])
               /\ UNCHANGED <<budget, busy, lateFetch, staleRetry>>
          ELSE IF RotateFenced /\ gen # h.g
          THEN /\ HandlerStep(i, FetchOn(h, "fetch2", gen))
               /\ lateFetch' = LateIf(h)
               /\ staleRetry' = TRUE
               /\ UNCHANGED <<budget, busy>>
          ELSE IF h.g \in deadGens[Slot(o)]
          THEN /\ HandlerStep(i, [h EXCEPT !.pc = "done"])
               /\ UNCHANGED <<budget, busy, lateFetch, staleRetry>>
          ELSE \E wedge \in BOOLEAN :
               IF wedge /\ budget[o] > 0
               THEN /\ budget' = [budget EXCEPT ![o] = @ - 1]
                    /\ busy' = [busy EXCEPT ![o] = i]
                    /\ HandlerStep(i, [h EXCEPT !.pc = "rotate"])
                    /\ UNCHANGED <<lateFetch, staleRetry>>
               ELSE /\ HandlerStep(i, [h EXCEPT !.pc = "done"])
                    /\ UNCHANGED <<budget, busy, lateFetch, staleRetry>>
    /\ HUnchanged
    /\ UNCHANGED <<boxGen, boxValid, deadGens, down, stopKill, crossCancel, lateAccept,
                   badRotate, staleIgnored, stopSawNil, casRejected, reopenTore>>

\* rotate(attempt.generation), then `makeAttempt().response`: the retry on whatever session
\* is current.  SessionBox's lock makes the compare-and-swap atomic.  A stop can run between
\* the catch's check and this step; with a shared SessionBox so could another session's
\* handlers.  Before adada9d3 the rebuild was unconditional and invalidateAndCancel()
\* killed the old session's in-flight fetches.
Rotate(i) ==
    /\ hs[i].pc = "rotate"
    /\ LET h == hs[i]
           o == h.o
           k == Slot(o)
           doIt == /\ boxValid[k]
                   /\ (~(RotateFenced /\ RotateCAS) \/ boxGen[k] = h.g)
           ng == IF doIt THEN boxGen[k] + 1 ELSE boxGen[k]
       IN
       /\ boxGen' = [boxGen EXCEPT ![k] = ng]
       /\ badRotate' = (badRotate \/ (doIt /\ boxGen[k] # h.g))
       /\ casRejected' = (casRejected \/ (boxValid[k] /\ ~doIt))
       /\ deadGens' = IF doIt /\ ~RotateFenced
                      THEN [deadGens EXCEPT ![k] = @ \cup {boxGen[k]}] ELSE deadGens
       /\ busy' = [busy EXCEPT ![o] = 0]
       /\ HandlerStep(i, FetchOn(h, "fetch2", ng))
       /\ lateFetch' = LateIf(h)
    /\ HUnchanged
    /\ UNCHANGED <<boxValid, budget, down, stopKill, crossCancel, lateAccept, staleIgnored,
                   stopSawNil, staleRetry, reopenTore>>

-----------------------------------------------------------------------------
HandlerProgress(i) ==
    \/ HeadArrives(i) \/ HeadAbort(i) \/ FetchStart(i) \/ FetchOk(i)
    \/ FetchFail(i) \/ FetchFail2(i) \/ Rotate(i) \/ StartBody(i) \/ BodyEnds(i)

Next ==
    \/ \E c \in Controllers : CallStandUp(c) \/ Resume(c) \/ Teardown(c) \/ CallerStop(c)
    \/ \E g \in stops : DeliverStop(g)
    \/ \E k \in Attempts : QueueStep(k)
    \/ \E o \in Attempts : ListenerReady(o) \/ ListenerFails(o) \/ Accept(o)
    \/ \E i \in 1..Len(hs) : HandlerProgress(i) \/ PlayerLeaves(i) \/ BodyBlocks(i)

Spec == Init /\ [][Next]_vars

\* Weak fairness on everything the proxy, the queue, the network and the client do once they
\* have started; none on the caller's choices (stand up, tear down, stop) or on a client
\* connecting.  The head read is fair: readHead has no deadline, so this assumes the client
\* eventually sends its head or closes (AVPlayer releases its sockets).  A fetch is fair
\* because StreamReceiver gives up on a server that is silent for 20 s, assuming
\* that a server which keeps sending also ends.  A body is fair too:
\* this assumes the player keeps reading, leaves, or is stopped.
Fairness(responsivePeer) ==
    /\ \A k \in Attempts : WF_vars(QueueStep(k))
    /\ \A o \in Attempts : WF_vars(ListenerReady(o))
    /\ \A c \in Controllers : WF_vars(Resume(c))
    /\ \A g \in 1..MaxOpens : WF_vars(DeliverStop(g))
    /\ \A i \in 1..MaxConns :
          WF_vars(i <= Len(hs) /\ (responsivePeer \/ hs[i].pc # "head")
                  /\ HandlerProgress(i))

FairSpec == Spec /\ Fairness(TRUE)
\* A client can hold its socket open without ever completing the request.
\* Other handlers, the listener, and the upstream fetches still run.
SilentPeerSpec == Spec /\ Fairness(FALSE)

-----------------------------------------------------------------------------
\* Properties.

TypeOK ==
    /\ cpc \in [Controllers -> CallerPcs]
    /\ catt \in [Controllers -> 0..MaxOpens]
    /\ chgen \in [Controllers -> 0..MaxOpens]
    /\ cwant \in [Controllers -> BOOLEAN]
    /\ copens \in [Controllers -> 0..MaxOpens]
    /\ current \in 0..MaxOpens
    /\ genCounter \in 0..MaxOpens
    /\ nAtt \in 0..MaxOpens
    /\ owner \in [Attempts -> Controllers]
    /\ genOf \in [Attempts -> 0..MaxOpens]
    /\ lref \in [Attempts -> 0..MaxOpens]
    /\ lstate \in [Attempts -> {"none", "starting", "ready", "failed", "cancelled"}]
    /\ sres \in [Attempts -> {"none", "ok", "fail", "cancel"}]
    /\ \A k \in Attempts : \A i \in 1..Len(queue[k]) :
          queue[k][i].k \in {"build", "cancel"} /\ queue[k][i].o \in Attempts
    /\ stops \subseteq 1..MaxOpens
    /\ Len(hs) <= MaxConns
    /\ \A i \in 1..Len(hs) : /\ hs[i].o \in Attempts /\ hs[i].pc \in HandlerPcs
                             /\ hs[i].g \in Nat /\ hs[i].cx \in BOOLEAN
                             /\ hs[i].late \in BOOLEAN /\ hs[i].lf \in BOOLEAN
    /\ boxGen \in [Attempts -> Nat] /\ boxValid \in [Attempts -> BOOLEAN]
    /\ \A k \in Attempts : deadGens[k] \subseteq 0..boxGen[k]
    /\ budget \in [Attempts -> 0..RotateBudget]
    /\ busy \in [Attempts -> 0..MaxConns]

\* The queue has run and every stop call has arrived.
Drained == (\A k \in Attempts : queue[k] = <<>>) /\ stops = {}

\* Suspect 5.  Once the proxy has torn a session down (stop, re-open or a failed start), no
\* handler of that session starts another upstream fetch.
NoFetchAfterStop == ~lateFetch

\* Once the proxy has torn a session down, its listener serves no new connection.
NoAcceptAfterStop == ~lateAccept

\* A stop for an older generation never tears down a newer session.
StaleStopIgnored == \A o \in Attempts : stopKill[o] \in {0, genOf[o]}

\* A listener cancel only ever cancels the listener of the attempt it was issued for (or the
\* prior session a re-open meant to replace).
CancelHitsOwnListener == ~crossCancel

\* Every live listener is the one its origin refers to, and belongs to the open session, to a
\* start still awaited, or (before #533) to a cancel already queued: no listener leaks.
SingleReachableListener ==
    \A o \in Attempts :
        Live(o) =>
            /\ lref[Slot(o)] = o
            /\ \/ CurAtt = o
               \/ Awaited(o)
               \/ \E i \in 1..Len(queue[Slot(o)]) : queue[Slot(o)][i].k = "cancel"

\* A caller's teardown is not lost: once it is done and the queue and its stop calls have
\* run, none of its listeners is live.  Covers a teardown during standUpLoopback's await.
TeardownNotLost ==
    Drained =>
        \A c \in Controllers :
            (cwant[c] /\ cpc[c] = "done") =>
                \A o \in 1..nAtt : owner[o] = c => ~Live(o)

\* A rotate retires exactly the session generation the failed fetch used.
RotateRetiresFailedGeneration == ~badRotate

\* A valid upstream URLSession belongs to the open session or to a start still awaited, so stop,
\* a failed start and a re-open all release it.  Not meaningful for a shared SessionBox.
UpstreamSessionReleased ==
    \A o \in 1..nAtt : boxValid[Slot(o)] => (CurAtt = o \/ Awaited(o))

\* Liveness.

\* Every accepted connection's handler finishes.
HandlersFinish ==
    \A i \in 1..MaxConns : (Len(hs) >= i) ~> (Len(hs) >= i /\ hs[i].pc = "done")

\* A torn-down session's listener stops listening.
StoppedListenerDies == \A o \in Attempts : down[o] ~> ~Live(o)

\* A caller's teardown completes: it is done and none of its listeners is live.
TeardownCompletes ==
    \A c \in Controllers :
        cwant[c] ~> (cpc[c] = "done" /\ \A o \in Attempts : (o <= nAtt /\ owner[o] = c) => ~Live(o))

\* Negative reachability check. A second request retries on the new session.
NoStaleRetry ==
    ~staleRetry

=============================================================================
