---------------------- MODULE DownloadsStorageStarts ------------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+SeasonPlanner.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Plex.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadOfflineMetadataBuilder.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadPlanningAndSelectionPolicies.swift
EXTENDS DownloadsReducer, DownloadsCap

\* Two separately confirmed Plex plans during Pause All, followed by
\* Resume All with two static slots. Each saved version costs one unit.
\* Both grants precede the first reply. Store writes succeed and there are
\* no other rows or cached side assets.
CONSTANTS Limit, Sources, ReserveAtGate, Mutation
Episodes == 1..2
ASSUME /\ Limit \in 1..2 /\ Sources \subseteq SUBSET Episodes /\ Sources # {}
       /\ ReserveAtGate \in BOOLEAN /\ Mutation \in {"none", "skipReservation", "skipStart"}

VARIABLES rows, phase, valid
vars == <<rows, phase, valid>>
Init ==
    \* Both confirmations fit. A waiting plan contributes zero.
    /\ rows = [i \in Episodes |-> [InitialState("planned") EXCEPT !.admissionIntent = "seasonPlanned"]]
    /\ phase = [i \in Episodes |-> "waiting"]
    /\ valid \in Sources

Advance(i, target) == phase' = [phase EXCEPT ![i] = target]
Apply(i, event) ==
    LET t == Reduce(rows[i], event, NoFacts)
    IN IsApplied(t) /\ rows' = [rows EXCEPT ![i] = t.state]

Grant(i) ==
    /\ phase[i] = "waiting" /\ \A j \in 1..(i-1) : phase[j] # "waiting"
    /\ Apply(i, Ev("admissionGranted")) /\ Advance(i, "refresh")

Refresh(i) ==
    /\ phase[i] = "refresh" /\ phase[2] # "waiting"
    /\ IF i \in valid THEN Advance(i, "checked") /\ UNCHANGED rows
       ELSE Apply(i, EvReason("transferFailed", "sourceMissing")) /\ Advance(i, "missing")

\* storageCapRows reserves the known Part size at admission, even before
\* refresh. The proposal reserves at the last cap check and continues
\* charging that grant across the asynchronous handoff to URLSession.
Reserves(i) ==
    IF ReserveAtGate THEN phase[i] = "transfer" \/
        (phase[i] = "starting" /\ Mutation # "skipReservation")
    ELSE rows[i].lifecycle \in Active
Charges == [i \in Episodes |-> CapContribution(0, 0, 1, Reserves(i))]

Check(i) ==
    /\ phase[i] = "checked"
    /\ Advance(i, IF OverLimit(Limit, 1, CapProjection(Episodes, Charges, i, 1, 0))
                   THEN "aborting" ELSE "starting")
    /\ UNCHANGED rows

\* markStartAbortedBeforeTransfer queues a manager operation.
Resolve(i) ==
    \/ /\ phase[i] = "aborting"
       /\ Apply(i, EvReason("transferFailed", "aborted")) /\ Advance(i, "refused")
    \/ /\ phase[i] = "starting" /\ Mutation # "skipStart"
       /\ Apply(i, Ev("transferStarted")) /\ Advance(i, "transfer")

Step == /\ \E i \in Episodes : Grant(i) \/ Refresh(i) \/ Check(i) \/ Resolve(i)
        /\ UNCHANGED valid
FairSpec == Init /\ [][Step]_vars /\ WF_vars(Step)

TypeOK ==
    /\ valid \in Sources
    /\ phase \in [Episodes -> {"waiting", "refresh", "checked", "starting", "transfer",
                               "aborting", "refused", "missing"}]
    /\ \A i \in Episodes : rows[i].lifecycle \in {"planned", "admitted", "transferring", "failed"}
Settled == \A i \in Episodes : phase[i] \in {"transfer", "missing", "refused"}
Started == {i \in Episodes : phase[i] = "transfer"}
OnlyValidParts == Started \subseteq valid
TransfersFit == Cardinality(Started) <= Limit
NoUnusedCapacity == Settled => (Started = valid \/ Cardinality(Started) = Limit)
AllDecided == <>Settled
=============================================================================
