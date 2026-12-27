----------------------- MODULE DownloadsSeasonRefresh -----------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+SeasonPlanner.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Plex.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadAdmissionCoordinator.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadItemPlanner.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadRetryPolicies.swift
EXTENDS DownloadsReducer, DownloadsQueue

\* One Plex existing-version episode, no bytes yet, one free lane. Stop at
\* backend dispatch or source rejection. Two metadata reads can observe
\* different Part lists. An item that is gone counts as a list without the Part.
CONSTANTS AllowResume, Mutation,
          FixRefreshFence \* TRUE is current Swift; FALSE is the start before #622
ASSUME /\ {AllowResume, FixRefreshFence} \subseteq BOOLEAN
       /\ Mutation \in {"none", "ignoreID", "ignoreStatus", "dropRetry"}

VARIABLES row,                  \* persisted lifecycle and history
          owner,                \* 0 idle, 1 first start, 2 retry, 3 different attempt
          pending, outcome,     \* requests in flight and first dispatch decision
          present               \* whether each response contains the chosen Part
vars == <<row, owner, pending, outcome, present>>

Init ==
    /\ row = [InitialState("planned") EXCEPT !.admissionIntent = "seasonPlanned"]
    /\ owner = 0 /\ pending = {} /\ outcome = "none" /\ present \in [1..2 -> BOOLEAN]

Apply(event) == LET t == Reduce(row, event, NoFacts) IN IsApplied(t) /\ row' = t.state

Grant ==
    /\ row.lifecycle = "planned" /\ Apply(Ev("admissionGranted"))
    /\ owner' = 1 /\ pending' = {1}
    /\ UNCHANGED <<outcome, present>>

\* Pause withdraws supervision. The first task can still return.
Pause ==
    /\ outcome = "none" /\ owner = 1 /\ Apply(EvPause("user"))
    /\ owner' = 0 /\ UNCHANGED <<pending, outcome, present>>

\* The grant cleared seasonPlanned. With capacity, Resume takes the retry
\* path, promoting the same static attempt to admitted before looking it up.
Resume ==
    /\ AllowResume /\ row.lifecycle = "paused" /\ Apply(EvRetry("freshAttempt"))
    /\ owner' = 2 /\ pending' = pending \cup {2}
    /\ UNCHANGED <<outcome, present>>

\* A control with a different attempt ID and the same visible status.
Replace ==
    /\ outcome = "none" /\ owner = 1 /\ row' = InitialState("admitted") /\ owner' = 3
    /\ UNCHANGED <<pending, outcome, present>>

Accept(g) ==
    IF g = 1 THEN
        /\ owner # 3 \/ Mutation = "ignoreID"
        /\ StatusOf(row.lifecycle) = "queued" \/ Mutation = "ignoreStatus"
        /\ ~FixRefreshFence \/ owner = g
    ELSE owner = g /\ Mutation # "dropRetry"

Reply ==
    /\ outcome = "none"
    /\ \E g \in pending :
        /\ pending' = pending \ {g}
        /\ IF ~Accept(g) THEN UNCHANGED <<row, outcome>>
           ELSE IF present[g] THEN outcome' = "start" /\ UNCHANGED row
           ELSE /\ outcome' = "missing"
                /\ Apply(EvReason(IF g = 1 THEN "transferFailed" ELSE "retryRejected",
                                  "sourceMissing"))
    /\ UNCHANGED <<owner, present>>

Next == Grant \/ Pause \/ Resume \/ Replace \/ Reply
FairSpec == Init /\ [][Next]_vars /\ WF_vars(Reply)

TypeOK ==
    /\ row.lifecycle \in {"planned", "admitted", "paused", "failed"}
    /\ owner \in 0..3 /\ pending \subseteq {1, 2}
    /\ outcome \in {"none", "start", "missing"} /\ present \in [1..2 -> BOOLEAN]

OnlyCurrentRefreshDecides == [][outcome' # outcome => owner \in (pending \ pending')]_vars

\* A fence must still let the newest caller use its own response.
RetryResolves ==
    (owner = 2) ~> (IF present[2] THEN outcome = "start"
                    ELSE outcome = "missing" /\ row.lifecycle = "failed" /\ row.lastFailure = "sourceMissing")
=============================================================================
