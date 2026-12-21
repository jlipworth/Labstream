------------------------- MODULE DownloadsSeasonQueue ------------------------
\* MODELS: Labstream/Capabilities/Downloads/UI/SeasonDownloadPlannerSheet.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+SeasonPlanner.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadAdmissionCoordinator.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadAdmissionPolicy.swift
EXTENDS DownloadsBase

\* One running manager, one server, one homogeneous lane. Follow grants only.
\* Episode numbers are user request order. With RetryFirst, a retry-only
\* season commit precedes a second plan of new episodes. Otherwise every
\* episode is new. No prior order entries, backoff, deletions or manual taps.
\* All eligibleAt offsets have elapsed by the pass of interest.
CONSTANTS Count, Prep, RetryFirst,
          FixRetryOrder,    \* PROPOSED (#615): record the user's retry requests too
          FixSpacing,       \* PROPOSED (#616): keep a per-server budget across pumps
          Mutation          \* inject early grants or a missing spacing wake
ASSUME /\ Count \in 2..6 /\ {Prep, RetryFirst, FixRetryOrder, FixSpacing} \subseteq BOOLEAN
       /\ Mutation \in {"none", "early", "noWake"}

Rows == 1..Count
Retries == IF RetryFirst THEN {1} ELSE {}
PerPass == 2  \* DownloadAdmissionLimits.serverPreparationSubmissionsPerPass

VARIABLES durable, ordered,    \* committed index entries and saved user order
          visible, phase,      \* candidate published in memory while committing
          busy, due, timer,    \* static slot, scheduled pump, spacing wake
          granted, recent      \* grants overall and since this spacing window began
vars == <<durable, ordered, visible, phase, busy, due, timer, granted, recent>>

Init ==
    /\ visible = IF RetryFirst THEN Retries ELSE Rows
    /\ durable = {} /\ ordered = {} /\ phase = "writing"
    /\ busy = ~Prep /\ due = TRUE /\ timer = FALSE
    /\ granted = {} /\ recent = {}

\* Publish under the store lock. The earlier user request may still be
\* waiting for the one static slot when the later plan is confirmed.
PublishLaterPlan ==
    /\ phase = "ready" /\ visible # Rows
    /\ visible' = Rows /\ phase' = "writing"
    /\ UNCHANGED <<durable, ordered, busy, due, timer, granted, recent>>

\* persistPlannedSeeds schedules a pump after the store returns. On success
\* commitSeasonPlan calls noteRequestsInOrder with new record IDs. Failed
\* plans withdraw their own effects. Unprovable rollback blocks all grants.
Settle(result) ==
    /\ phase = "writing" /\ phase' = result
    /\ IF result = "ready" THEN
           /\ durable' = visible /\ UNCHANGED visible
           /\ ordered' = IF FixRetryOrder THEN visible ELSE visible \ Retries
       ELSE
           /\ visible' = durable /\ UNCHANGED <<durable, ordered>>
    /\ due' = TRUE
    /\ UNCHANGED <<busy, timer, granted, recent>>
ResolvePlan == \E result \in {"ready", "rejected", "blocked"} : Settle(result)

\* request(for:) uses automatic origin and time zero for an unknown ID.
\* User origin sorts first. IDs break ties in episode order here.
Ahead(a, b) == IF (a \in ordered) = (b \in ordered) THEN a < b ELSE a \in ordered
Waiting == visible \ granted
Limit == IF ~Prep THEN (IF busy THEN 0 ELSE 1)
         ELSE IF FixSpacing THEN PerPass - Cardinality(recent) ELSE PerPass
Batch == {b \in Waiting : Cardinality({a \in Waiting : Ahead(a, b)}) < Limit}

\* The prep bucket has room for this whole season. Swift recomputes its
\* per-pass allowance whenever the pump runs, including on an early refresh.
Pump ==
    /\ due /\ phase # "blocked" /\ (phase # "writing" \/ Mutation = "early")
    /\ granted' = granted \cup Batch
    /\ recent' = IF Prep THEN recent \cup Batch ELSE recent
    /\ busy' = (busy \/ (~Prep /\ Batch # {}))
    /\ due' = FALSE
    /\ timer' = (Prep /\ Waiting \ Batch # {} /\ Mutation # "noWake")
    /\ UNCHANGED <<durable, ordered, visible, phase>>

\* noteAdmissionOccupancy can request another pass before the timer fires.
Refresh ==
    /\ Prep /\ recent # {} /\ Waiting # {} /\ ~due
    /\ due' = TRUE
    /\ UNCHANGED <<durable, ordered, visible, phase, busy, timer, granted, recent>>

\* A spacing interval elapses after the grants in recent. A wake is needed
\* even when there is no other queue activity. Allow arbitrarily many earlier
\* refreshes. No assumptions about HTTP requests or server completion times.
IntervalEnds ==
    /\ recent # {}
    /\ recent' = {} /\ due' = (due \/ timer) /\ timer' = FALSE
    /\ UNCHANGED <<durable, ordered, visible, phase, busy, granted>>

SlotFreed ==
    /\ busy
    /\ busy' = FALSE /\ due' = TRUE
    /\ UNCHANGED <<durable, ordered, visible, phase, timer, granted, recent>>

Next == PublishLaterPlan \/ ResolvePlan \/ Pump \/ Refresh \/ IntervalEnds \/ SlotFreed
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(ResolvePlan) /\ WF_vars(Pump) /\ WF_vars(IntervalEnds) /\ WF_vars(SlotFreed)

TypeOK ==
    /\ ordered \subseteq durable /\ durable \subseteq visible /\ visible \subseteq Rows
    /\ phase \in {"writing", "ready", "rejected", "blocked"}
    /\ {busy, due, timer} \subseteq BOOLEAN
    /\ recent \subseteq granted /\ granted \subseteq Rows
GrantsNeedProof == granted \subseteq durable
GrantsRespectBarrier == [][granted' # granted => phase \in {"ready", "rejected"}]_vars
PassBound == [][Cardinality(granted' \ granted) <= (IF Prep THEN PerPass ELSE 1)]_vars
PlanOrder == \A b \in granted : \A a \in Rows : a < b => a \in granted
SpacingBound == Cardinality(recent) <= PerPass
ConfirmedWorkProgresses == \A r \in Rows : r \in durable ~> (r \in granted \/ phase = "blocked")
=============================================================================
