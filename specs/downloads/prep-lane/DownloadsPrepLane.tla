------------------------- MODULE DownloadsPrepLane -------------------------
(***************************************************************************)
(* The server-preparation lane: which queued Plex optimize and Emby        *)
(* Convert rows are submitted to a server, in what order, and how a row    *)
(* that was submitted gets its poller back after it lost it.               *)
(*                                                                         *)
(* DownloadsServerPrep follows one row's runner in detail and              *)
(* DownloadsAdmission follows the transfer lanes.  Neither has two rows    *)
(* that compete for the prep lane, or two servers.  This module has both,  *)
(* and abstracts everything else to phases:                                *)
(*                                                                         *)
(*   waiting   the row asks for a lane (`planned`, or parked with          *)
(*             `retryRequested`); it has a request in the queue            *)
(*   prep      the row was granted and is being prepared (`admitted` for   *)
(*             Plex, `serverPrep` for Emby).  `attached` says whether live *)
(*             work backs it (a supervised start or a registered poller)   *)
(*   transfer  the render was handed to the static lane and holds a        *)
(*             transfer slot                                               *)
(*   done      the transfer finished                                       *)
(*   paused    the user parked the row                                     *)
(*                                                                         *)
(*   Coordinator  PumpGrant (pumpAdmission, DownloadAdmissionPolicy.grants)*)
(*   Scanner      ScannerAttach (resumePendingServerPrepDownloads and      *)
(*                resumePendingEmbyConvertDownloadsAsync, after startup    *)
(*                recovery); Recover holds the launch scan                 *)
(*   Poller       PollerDrops (the poll finds its backend session gone and *)
(*                parks the row for the scanner), Handoff                  *)
(*                (awaitStaticHandoffRoom)                                 *)
(*   Server       JobFinishes, SessionLost, SessionReturns                 *)
(*   Static lane  TransferCompletes, OtherTakes, OtherReleases             *)
(*   User         UserPause, UserResume                                    *)
(*   Crash        Crash, Relaunch, Recover                                 *)
(*                                                                         *)
(* The four parts of the fix under test are BOOLEAN constants.  The        *)
(* shipping values are CapPerServer = TRUE, ReattachNeedsRoom = FALSE,     *)
(* HandoffWaitHoldsPrepSlot = FALSE and PersistOrder = TRUE.               *)
(*                                                                         *)
(* Abstractions (README.md lists what is not covered):                     *)
(*  - No reducer state.  A phase is coarser than a lifecycle and this      *)
(*    module restates no reducer transition; README.md maps each phase to  *)
(*    the lifecycles it stands for.  DownloadsServerPrep and               *)
(*    DownloadsAdmission keep the reducer.                                 *)
(*  - Two servers, SA and SB.  RowsOnA are the rows whose work runs on SA. *)
(*  - A grant creates the server job in the same step.  The create         *)
(*    request, its failures and the poll loop are DownloadsServerPrep's.   *)
(*  - A row occupies the prep lane while it is in `prep` with live work    *)
(*    behind it (occupiesAdmissionLane).  An attached row whose job is     *)
(*    done is a hand-off waiter (staticHandoffWaiters): the poll that      *)
(*    finds the render is folded into JobFinishes.                         *)
(*  - A pump pass is one grant.  The code grants up to two rows per server *)
(*    per pass and runs again after the spacing                            *)
(*    (serverPrepSubmissionsWithheld); one grant at a time, in the same    *)
(*    order, reaches the same states.  The pump is always due: the         *)
(*    schedule, the wake timer and backoff are DownloadsAdmission's.       *)
(*  - A grant needs the row's backend session.  In the code the grant is   *)
(*    issued and the start defers; the row waits either way.               *)
(*  - The queue is the coordinator's request order.  Every request has the *)
(*    same origin (a user request); a row with no known order sorts after  *)
(*    every row that has one, and rows with no order are granted in any    *)
(*    order (the code falls back to the row ID).                           *)
(*  - The static lane is a count: this model's transfers plus `other`      *)
(*    downloads.  A new transfer start waits while a render can hand off   *)
(*    (staticHandoffIsPending).  The order among waiting renders is not    *)
(*    modelled.                                                            *)
(*  - Index and order-file writes are atomic per action.                   *)
(***************************************************************************)
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadAdmissionPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/ServerPrepRefreshPolicy.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadAdmissionCoordinator.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
EXTENDS DownloadsBase, TLC

CONSTANTS
    Rows,               \* download keys
    RowsOnA,            \* the rows whose server work runs on SA; the rest run on SB
    SA, SB,             \* the two backend servers (DownloadAdmissionServerKey)
    PrepCap,            \* server jobs the lane admits (code: 25 per server; was 5 app-wide)
    StaticCap,          \* static transfer slots, app-wide
    CapPerServer,       \* the prep cap counts each server apart (FALSE: one app-wide lane)
    ReattachNeedsRoom,  \* the scanner reattaches a row only when its lane has room (FALSE:
                        \*   ServerPrepRefreshPolicy.reattachDecision never refuses)
    HandoffWaitHoldsPrepSlot,
                        \* a finished render waiting for a transfer slot still occupies the
                        \*   prep lane (FALSE: admissionOccupants leaves it out)
    PersistOrder,       \* request order is saved beside the index and loaded at launch
    FairServers,        \* the servers whose jobs finish under FairSpec
    FairStatic,         \* the static lane drains under FairSpec
    BoundEnvironment,   \* TRUE: at most EnvBudget user, crash and fault steps
    EnvBudget

Servers == {SA, SB}
ServerOf(r) == IF r \in RowsOnA THEN SA ELSE SB
RowsOf(s) == {r \in Rows : ServerOf(r) = s}

ASSUME /\ RowsOnA \subseteq Rows /\ SA # SB
       /\ PrepCap \in Nat \ {0} /\ StaticCap \in Nat \ {0}
       /\ {CapPerServer, ReattachNeedsRoom, HandoffWaitHoldsPrepSlot, PersistOrder,
           FairStatic, BoundEnvironment} \subseteq BOOLEAN
       /\ FairServers \subseteq Servers
       /\ EnvBudget \in Nat

\* Rows of one server are interchangeable.
RowSymmetry == Permutations(RowsOnA) \cup Permutations(Rows \ RowsOnA)

VARIABLES
    \* ---- durable: the index row and the order file (survive Crash) ----
    phase,          \* [Rows -> Phases]
    saved,          \* Seq(Rows): admission-order-v1.json
    \* ---- the servers and the transfer daemon (outlive the app) ----
    job,            \* [Rows -> {"none", "running", "done"}]: the row's server job
    session,        \* [Servers -> BOOLEAN]: the app holds a session for that server
    other,          \* 0..StaticCap: static transfers of downloads outside this model
    \* ---- in memory (lost on Crash) ----
    up,             \* BOOLEAN: the app process is alive
    recovered,      \* BOOLEAN: startup recovery finished; admission is open
    attached,       \* [Rows -> BOOLEAN]: live work backs the prep row
    queue,          \* Seq(Rows): the coordinator's request order (requestStates)
    \* ---- ghost (never read by a guard) ----
    asked,          \* Seq(Rows): the order the requests were made in
    grandfathered,  \* SUBSET Rows: rows attached without a room check that passed
    budget          \* 0..EnvBudget

vars == <<phase, saved, job, session, other, up, recovered, attached, queue, asked,
          grandfathered, budget>>

Phases == {"waiting", "prep", "transfer", "done", "paused"}

-----------------------------------------------------------------------------
(* Helpers                                                                 *)

InSeq(q, x) == \E i \in 1..Len(q) : q[i] = x
Pos(q, x) == CHOOSE i \in 1..Len(q) : q[i] = x
Without(q, x) == SelectSeq(q, LAMBDA y : y # x)
\* a is granted before b: a known request is older, and a row with no known
\* order goes after every row that has one.
Precedes(q, a, b) == InSeq(q, a) /\ (~InSeq(q, b) \/ Pos(q, a) < Pos(q, b))

\* Every order the requests can have been made in.
Orders ==
    {q \in [1..Cardinality(Rows) -> Rows] : \A i, j \in DOMAIN q : i # j => q[i] # q[j]}

\* occupiesAdmissionLane and admissionOccupants, for the prep lane.
PrepOccupant(r) ==
    /\ phase[r] = "prep" /\ attached[r]
    /\ HandoffWaitHoldsPrepSlot \/ job[r] # "done"
\* DownloadAdmissionPolicy.LaneSlot: the rows a row shares its prep cap with.
Bucket(r) == IF CapPerServer THEN RowsOf(ServerOf(r)) ELSE Rows
Buckets == IF CapPerServer THEN {RowsOf(s) : s \in Servers} ELSE {Rows}
Occupants(B) == {x \in B : PrepOccupant(x)}
\* admissionHasRoom / mayEnter: the row's own occupancy is not counted.
PrepRoom(r) == Cardinality(Occupants(Bucket(r)) \ {r}) < PrepCap

\* A finished render that waits for a transfer slot.
Waiter(r) == phase[r] = "prep" /\ attached[r] /\ job[r] = "done"
StaticUsed == Cardinality({r \in Rows : phase[r] = "transfer"}) + other

\* The requests that compete with r's in a pump pass: waiting rows of the same
\* bucket whose start would not defer.
Competing(r) ==
    {x \in Bucket(r) \ {r} : phase[x] = "waiting" /\ session[ServerOf(x)]}

Spend == IF BoundEnvironment THEN budget > 0 /\ budget' = budget - 1
                             ELSE UNCHANGED budget

-----------------------------------------------------------------------------
TypeOK ==
    /\ phase \in [Rows -> Phases]
    /\ job \in [Rows -> {"none", "running", "done"}]
    /\ session \in [Servers -> BOOLEAN]
    /\ other \in 0..StaticCap
    /\ up \in BOOLEAN /\ recovered \in BOOLEAN
    /\ attached \in [Rows -> BOOLEAN]
    /\ \A r \in Rows : attached[r] => up /\ phase[r] = "prep"
    /\ \A q \in {queue, saved, asked} : \A i \in 1..Len(q) : q[i] \in Rows
    /\ grandfathered \subseteq {r \in Rows : attached[r]}
    /\ budget \in 0..EnvBudget

\* Every row is a queued request (a season plan), in some order.
Init ==
    /\ phase = Const(Rows, "waiting")
    /\ queue \in Orders
    /\ asked = queue
    /\ saved = IF PersistOrder THEN queue ELSE <<>>
    /\ job = Const(Rows, "none")
    /\ session = Const(Servers, TRUE)
    /\ other = 0
    /\ up = TRUE
    /\ recovered = TRUE
    /\ attached = Const(Rows, FALSE)
    /\ grandfathered = {}
    /\ budget = IF BoundEnvironment THEN EnvBudget ELSE 0

-----------------------------------------------------------------------------
(* Coordinator and scanner                                                 *)

\* One grant of a pump pass: the oldest request of a bucket that has room.  The
\* granted start creates the server job (a resumed row keeps the job it has)
\* and is the row's live work from then on.  finishAdmittedStart forgets the
\* request.
PumpGrant(r) ==
    /\ up /\ recovered /\ phase[r] = "waiting" /\ session[ServerOf(r)]
    /\ PrepRoom(r)
    /\ \A x \in Competing(r) : ~Precedes(queue, x, r)
    /\ phase' = Upd(phase, r, "prep")
    /\ job' = Upd(job, r, IF job[r] = "none" THEN "running" ELSE job[r])
    /\ attached' = Upd(attached, r, TRUE)
    /\ queue' = Without(queue, r) /\ saved' = Without(saved, r)
    /\ asked' = Without(asked, r)
    /\ UNCHANGED <<session, other, up, recovered, grandfathered, budget>>

\* The prep scanner, once admission is open: a row in preparation with no live
\* work gets a poller.  The row is neither an occupant nor a waiting request,
\* so nothing else would revive it.  The fix: it never waits for lane room
\* (attach, or attachOverCap and a diagnostic).
ScannerAttach(r) ==
    /\ up /\ recovered /\ phase[r] = "prep" /\ ~attached[r] /\ session[ServerOf(r)]
    /\ ReattachNeedsRoom => PrepRoom(r)
    /\ attached' = Upd(attached, r, TRUE)
    /\ grandfathered' = IF PrepRoom(r) THEN grandfathered ELSE grandfathered \cup {r}
    /\ UNCHANGED <<phase, saved, job, session, other, up, recovered, queue, asked, budget>>

\* The poll loop finds no session for its server (signed out, or a session for
\* another server): it keeps the row as it is and gives up its slot and its
\* poller (plexSessionUnavailable).
PollerDrops(r) ==
    /\ up /\ phase[r] = "prep" /\ attached[r] /\ ~session[ServerOf(r)]
    /\ attached' = Upd(attached, r, FALSE)
    /\ grandfathered' = grandfathered \ {r}
    /\ UNCHANGED <<phase, saved, job, session, other, up, recovered, queue, asked, budget>>

\* awaitStaticHandoffRoom: the finished render takes a free transfer slot.
Handoff(r) ==
    /\ up /\ Waiter(r)
    /\ StaticUsed < StaticCap
    /\ phase' = Upd(phase, r, "transfer")
    /\ attached' = Upd(attached, r, FALSE)
    /\ grandfathered' = grandfathered \ {r}
    /\ UNCHANGED <<saved, job, session, other, up, recovered, queue, asked, budget>>

-----------------------------------------------------------------------------
(* Servers and the static lane                                             *)

\* The server finishes a render, whether or not the app is watching.
JobFinishes(r) ==
    /\ job[r] = "running"
    /\ job' = Upd(job, r, "done")
    /\ UNCHANGED <<phase, saved, session, other, up, recovered, attached, queue, asked,
                   grandfathered, budget>>

SessionLost(s) ==
    /\ session[s] /\ Spend
    /\ session' = Upd(session, s, FALSE)
    /\ UNCHANGED <<phase, saved, job, other, up, recovered, attached, queue, asked,
                   grandfathered>>

SessionReturns(s) ==
    /\ ~session[s]
    /\ session' = Upd(session, s, TRUE)
    /\ UNCHANGED <<phase, saved, job, other, up, recovered, attached, queue, asked,
                   grandfathered, budget>>

TransferCompletes(r) ==
    /\ phase[r] = "transfer"
    /\ phase' = Upd(phase, r, "done")
    /\ UNCHANGED <<saved, job, session, other, up, recovered, attached, queue, asked,
                   grandfathered, budget>>

\* Another download starts a static transfer.  It yields to a render that can
\* hand off now.
OtherTakes ==
    /\ up /\ recovered /\ Spend
    /\ StaticUsed < StaticCap /\ ~\E r \in Rows : Waiter(r)
    /\ other' = other + 1
    /\ UNCHANGED <<phase, saved, job, session, up, recovered, attached, queue, asked,
                   grandfathered>>

OtherReleases ==
    /\ other > 0
    /\ other' = other - 1
    /\ UNCHANGED <<phase, saved, job, session, up, recovered, attached, queue, asked,
                   grandfathered, budget>>

-----------------------------------------------------------------------------
(* The user                                                                *)

\* Pause forgets the row's request (invalidate) and releases its poller.  The
\* server job keeps running.
UserPause(r) ==
    /\ up /\ phase[r] \in {"waiting", "prep"} /\ Spend
    /\ phase' = Upd(phase, r, "paused")
    /\ attached' = Upd(attached, r, FALSE)
    /\ grandfathered' = grandfathered \ {r}
    /\ queue' = Without(queue, r) /\ saved' = Without(saved, r)
    /\ asked' = Without(asked, r)
    /\ UNCHANGED <<job, session, other, up, recovered>>

\* Resume asks for a lane again, as the newest request.  (admitRowAction starts
\* the row at once when its lane has room; that is this step and a grant.)
UserResume(r) ==
    /\ up /\ phase[r] = "paused" /\ Spend
    /\ phase' = Upd(phase, r, "waiting")
    /\ queue' = Append(queue, r) /\ asked' = Append(asked, r)
    /\ saved' = IF PersistOrder THEN Append(saved, r) ELSE saved
    /\ UNCHANGED <<job, session, other, up, recovered, attached, grandfathered>>

-----------------------------------------------------------------------------
(* Process death                                                           *)

Crash ==
    /\ up /\ Spend
    /\ up' = FALSE /\ recovered' = FALSE
    /\ attached' = Const(Rows, FALSE)
    /\ queue' = <<>>
    /\ grandfathered' = {}
    /\ UNCHANGED <<phase, saved, job, session, other, asked>>

\* attachOrderPersistence runs at manager init, before any request is noted.
Relaunch ==
    /\ ~up
    /\ up' = TRUE
    /\ queue' = IF PersistOrder THEN saved ELSE <<>>
    /\ UNCHANGED <<phase, saved, job, session, other, recovered, attached, asked,
                   grandfathered, budget>>

\* Startup recovery: the launch scan attaches every prep row whose session is
\* there, with no room check, and then admission opens (recoveryComplete).  A
\* row whose session is missing is left for the scanner.
Recover ==
    /\ up /\ ~recovered
    /\ LET adopted == {r \in Rows : phase[r] = "prep" /\ session[ServerOf(r)]}
       IN /\ attached' = [r \in Rows |-> r \in adopted]
          /\ grandfathered' = adopted
    /\ recovered' = TRUE
    /\ UNCHANGED <<phase, saved, job, session, other, up, queue, asked, budget>>

-----------------------------------------------------------------------------
Next ==
    \/ Crash \/ Relaunch \/ Recover \/ OtherTakes \/ OtherReleases
    \/ \E s \in Servers : SessionLost(s) \/ SessionReturns(s)
    \/ \E r \in Rows :
          \/ PumpGrant(r) \/ ScannerAttach(r) \/ PollerDrops(r) \/ Handoff(r)
          \/ JobFinishes(r) \/ TransferCompletes(r)
          \/ UserPause(r) \/ UserResume(r)

Spec == Init /\ [][Next]_vars

\* Liveness assumptions: the app relaunches and recovers, a pump pass and a
\* scanner pass run, and a lost session comes back.  A server's jobs finish
\* only for the servers in FairServers, and the static lane (the hand-off, the
\* transfers and other downloads' slots) drains only with FairStatic: the
\* liveness properties must hold without the help of a lane that happens to
\* empty.  The user, crashes and lost sessions are bounded by EnvBudget.
Fairness ==
    /\ WF_vars(Relaunch) /\ WF_vars(Recover)
    /\ \A s \in Servers : WF_vars(SessionReturns(s))
    /\ \A r \in Rows :
          /\ WF_vars(PumpGrant(r)) /\ WF_vars(ScannerAttach(r))
          /\ ServerOf(r) \in FairServers => WF_vars(JobFinishes(r))
          /\ FairStatic => WF_vars(Handoff(r)) /\ WF_vars(TransferCompletes(r))
    /\ FairStatic => WF_vars(OtherReleases)

FairSpec == Spec /\ Fairness

-----------------------------------------------------------------------------
(* Safety                                                                  *)

\* The field bug (1.8.0 build 1667).  Once admission is open, a row in
\* preparation that has no live work and whose session is there can always be
\* reattached: the scanner is the only thing that moves it.
SubmittedRowCanAttach ==
    \A r \in Rows :
        (up /\ recovered /\ phase[r] = "prep" /\ ~attached[r] /\ session[ServerOf(r)])
            => ENABLED ScannerAttach(r)

\* A grant respects observed occupancy: after a pump grant the row's bucket is
\* within the cap, counting every occupant there is, grandfathered or not.
GrantRespectsPrepCap ==
    [][\A r \in Rows :
          (phase[r] = "waiting" /\ phase'[r] = "prep")
             => Cardinality({x \in Bucket(r) :
                               /\ phase'[x] = "prep" /\ attached'[x]
                               /\ HandoffWaitHoldsPrepSlot \/ job'[x] # "done"})
                  <= PrepCap]_vars

\* What the cap bounds.  A bucket's occupants exceed the cap only by rows that
\* were attached without a room check that passed: a scanner reattach into a
\* full bucket (attachOverCap), or a row startup recovery adopted.
SubmittedWithinServerCap ==
    \A B \in Buckets :
        Cardinality(Occupants(B)) <= PrepCap + Cardinality(Occupants(B) \cap grandfathered)

\* Transfers stay within the static lane: a render takes a slot only when one
\* is free, however many jobs were submitted.
TransfersWithinCap == StaticUsed <= StaticCap

\* The order the pump uses is the order the requests were made in, across
\* Pause, Resume and relaunch.
OrderIsKnown == (up /\ PersistOrder) => queue = asked
RequestsAreWaitingRows == \A r \in Rows : InSeq(asked, r) <=> phase[r] = "waiting"

\* First come, first served: a grant never passes over an older request that
\* competes with it.
GrantsInPersistedOrder ==
    [][\A r \in Rows :
          (phase[r] = "waiting" /\ phase'[r] = "prep")
             => \A x \in Competing(r) : ~Precedes(asked, x, r)]_vars

\* Finding P1.  The cap is stated as a bound on the jobs submitted to one
\* server at once.  It bounds attached pollers: a row in preparation whose
\* poller is gone leaves the lane while its job runs on.
PreparingJobsWithinCap ==
    \A s \in Servers :
        Cardinality({r \in RowsOf(s) : phase[r] = "prep" /\ job[r] = "running"}) <= PrepCap

-----------------------------------------------------------------------------
(* Liveness (FairSpec)                                                     *)

\* A row in preparation does not stay without live work: it is reattached, or
\* it leaves preparation.
NoLimbo ==
    \A r \in Rows :
        (phase[r] = "prep" /\ ~attached[r]) ~> (attached[r] \/ phase[r] # "prep")

\* One server's jobs never hold up another server's queue.  Meaningful when
\* FairServers leaves a server out: that server's jobs may run for ever.
ServerIsolation ==
    \A r \in Rows :
        ServerOf(r) \in FairServers => ((phase[r] = "waiting") ~> (phase[r] # "waiting"))

\* A queued row reaches its server and is rendered whatever the transfer lane
\* does.  Meaningful with FairStatic = FALSE: no render is ever handed off.
PrepIndependentOfTransfers ==
    \A r \in Rows :
        ServerOf(r) \in FairServers
            => ((phase[r] \in {"waiting", "prep"}) ~> (job[r] = "done" \/ phase[r] = "paused"))

\* With every server and the static lane fair, every row finishes or is parked.
EveryRowSettles == \A r \in Rows : <>[](phase[r] \in {"done", "paused"})
=============================================================================
