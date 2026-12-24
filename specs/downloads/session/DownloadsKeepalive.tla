------------------------- MODULE DownloadsKeepalive -------------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadKeepaliveCoordinator.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/BackgroundDownloadSession.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadAuthAndNetworkPolicies.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/JellyfinDownloadKeepalivePolicy.swift
EXTENDS DownloadsBase

\* One (backend, attempt) registry slot for an eligible Jellyfin transcode
\* or Emby remux. The per-backend request lists differ. Both use the same
\* transfer gate, cancellation guard, login check and rejection handling.
\* One tick sends a batch. A rejection ends it at the first 401 or 403.
CONSTANT Mutation
ASSUME Mutation \in {"none", "startIdle", "sendIdle", "noGrace", "neverStop", "forgetGeneration",
                     "trustOldLogin", "ignoreQuarantine", "noReconcile"}

VARIABLES tracked, stream, login,    \* exact transfer, play session and login
          slot, missed, pending,      \* loop's play session, missed tick and login on wire
          retiring, quarantine        \* cancelled generation, rejected login
inputs == <<tracked, stream, login>>
worker == <<slot, missed, pending>>
vars == <<inputs, worker, retiring, quarantine>>

Init ==
    /\ tracked \in BOOLEAN /\ stream = 1 /\ login = 1
    /\ slot = 0 /\ missed = FALSE /\ pending = 0
    /\ retiring = FALSE /\ quarantine = 0

\* A missing transfer can be a brief stall restart. Session and credential
\* changes can each happen once, even while a request is suspended.
Environment ==
    /\ \/ tracked' = ~tracked /\ UNCHANGED <<stream, login>>
       \/ stream = 1 /\ stream' = 2 /\ UNCHANGED <<tracked, login>>
       \/ login = 1 /\ login' = 2 /\ UNCHANGED <<tracked, stream>>
    /\ UNCHANGED <<worker, retiring, quarantine>>

\* reconcile cancels a handle for a different play session. Registration
\* requires tracking, including on replacement. A new login clears the
\* quarantine for this row. The old task can still run its defer.
Reconcile ==
    /\ Mutation # "noReconcile"
    /\ login # quarantine \/ Mutation = "ignoreQuarantine"
    /\ slot # stream
    /\ retiring' = (retiring \/ slot # 0)
    /\ slot' = IF tracked \/ Mutation = "startIdle" THEN stream ELSE 0
    /\ missed' = FALSE /\ pending' = 0 /\ quarantine' = 0
    /\ UNCHANGED inputs

Exit == slot' = 0 /\ missed' = FALSE /\ pending' = 0

\* The transfer gate is sampled at tick entry. Losing tracking in mid-batch
\* need not retract a request that already left.
Tick ==
    /\ slot # 0 /\ pending = 0
    /\ IF slot # stream THEN Exit
       ELSE IF tracked \/ Mutation = "sendIdle"
       THEN pending' = login /\ missed' = FALSE /\ UNCHANGED slot
       ELSE IF Mutation = "noGrace" \/ (missed /\ Mutation # "neverStop") THEN Exit
       ELSE missed' = TRUE /\ UNCHANGED <<slot, pending>>
    /\ UNCHANGED <<inputs, retiring, quarantine>>

\* A response from a former login ends the loop without applying the
\* response. A cancelled task's response is discarded by the generation
\* guard. Only its deferred removal, below, remains executable.
Reply ==
    /\ pending # 0
    /\ IF pending # login /\ Mutation # "trustOldLogin"
       THEN Exit /\ UNCHANGED quarantine
       ELSE \/ Exit /\ quarantine' = pending
            \/ pending' = 0 /\ UNCHANGED <<slot, missed, quarantine>>
    /\ UNCHANGED <<inputs, retiring>>

LateRemoval ==
    /\ retiring /\ retiring' = FALSE
    /\ IF Mutation = "forgetGeneration" THEN Exit ELSE UNCHANGED worker
    /\ UNCHANGED <<inputs, quarantine>>

Next == Environment \/ Reconcile \/ Tick \/ Reply \/ LateRemoval
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(Reconcile) /\ WF_vars(Tick) /\ WF_vars(Reply) /\ WF_vars(LateRemoval)

TypeOK ==
    /\ {tracked, missed, retiring} \subseteq BOOLEAN
    /\ {stream, login} \subseteq 1..2 /\ {slot, pending, quarantine} \subseteq 0..2
    /\ slot = 0 => pending = 0 /\ ~missed

StartIsEligible == [][slot' # 0 /\ slot' # slot => tracked /\ quarantine # login]_vars
SendRequiresTransfer == [][pending = 0 /\ pending' # 0 => tracked /\ slot = stream]_vars
TwoMissesStop ==
    [][Tick /\ slot = stream /\ ~tracked =>
          IF missed THEN slot' = 0 ELSE missed' /\ slot' = slot]_vars
LateRemovalIsInert == [][retiring /\ ~retiring' => UNCHANGED worker]_vars
OnlyCurrentLoginBlocked ==
    [][quarantine' # 0 /\ quarantine' # quarantine => quarantine' = login]_vars

\* Conditional on delivery of ticks, responses and recurring refreshes.
\* Recovery is required only while tracking and the current login allow it.
CanRun == tracked /\ login # quarantine
Restarts == (CanRun /\ slot # stream) ~> (~CanRun \/ slot = stream)
Stops == (~tracked /\ slot # 0) ~> (tracked \/ slot = 0)
=============================================================================
