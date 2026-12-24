------------------------- MODULE DownloadsRedrive ---------------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/BackgroundDownloadSession.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadPausePolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/StaticRangeRecoveryPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadReconcileSnapshotPolicy.swift
EXTENDS DownloadsReducer, DownloadsQueue

\* Follow one static row through the foreground pass *after* startup.
\* Authentication and capacity are available. The queue stays open.
\* No replacement, delete, user Resume or old metadata reply during the pass.
CONSTANTS Starts, Mutation
ASSUME /\ Starts \subseteq {"refresh", "noCheckpoint", "partial", "live"} /\ Starts # {}
       /\ Mutation \in {"none", "includePaused", "ignorePause", "skipRetry", "skipDispatch"}

VARIABLES start, row, phase, candidate, paused
vars == <<start, row, phase, candidate, paused>>

Init ==
    /\ start \in Starts
    /\ row = InitialState(IF start = "refresh" THEN "admitted" ELSE "transferring")
    /\ phase = "before" /\ candidate = FALSE /\ paused = FALSE

Apply(e, f) == LET t == Reduce(row, e, f) IN IsApplied(t) /\ row' = t.state

\* User pause withdraws supervision and any pending retry. It cannot
\* change the local interruptedStaticKeys captured by an existing pass.
Pause ==
    /\ ~paused /\ phase \in {"before", "listing"}
    /\ Apply(EvPause("user"), NoFacts) /\ paused' = TRUE
    /\ UNCHANGED <<start, phase, candidate>>

Snapshot ==
    /\ phase = "before" /\ phase' = "listing"
    /\ candidate' = ((start # "refresh" /\ StatusOf(row.lifecycle) \in {"queued", "downloading"})
                     \/ Mutation = "includePaused")
    /\ UNCHANGED <<start, row, paused>>

\* A pending refresh is supervised (#517). A user pause during enumeration
\* also excludes an interrupted transfer via the store's generation guard.
Reconcile ==
    /\ phase = "listing" /\ phase' = "decide"
    /\ IF start = "refresh" \/ (paused /\ candidate) THEN UNCHANGED row
       ELSE Apply(Ev("relaunchObserved"),
                  Fx("staticRange", FALSE, IF start = "partial" THEN "partial" ELSE "none",
                     "none", FALSE, FALSE, start = "live", TRUE))
    /\ UNCHANGED <<start, candidate, paused>>

\* A10 (#626): a candidate can have been paused since the snapshot.
\* Check the current attempt's lifecycle and cause before admitting a retry.
Decide ==
    /\ phase = "decide"
    /\ IF /\ candidate /\ start # "live"
          /\ row.lifecycle \in {"paused", "failed"}
          /\ (row.pauseCause # "user" \/ Mutation = "ignorePause")
          /\ Mutation # "skipRetry"
       THEN /\ Apply(EvRetry(IF start = "partial" THEN "staticCheckpoint" ELSE "freshAttempt"), NoFacts)
            /\ phase' = "retry"
       ELSE /\ UNCHANGED row /\ phase' = "idle"
    /\ UNCHANGED <<start, candidate, paused>>

\* A successful retry refresh starts the media request. Stop before progress.
Dispatch ==
    /\ phase = "retry" /\ Mutation # "skipDispatch" /\ phase' = "sent"
    /\ UNCHANGED <<start, row, candidate, paused>>

Work == Snapshot \/ Reconcile \/ Decide \/ Dispatch
FairSpec == Init /\ [][Pause \/ Work]_vars /\ WF_vars(Work)

TypeOK ==
    /\ start \in Starts /\ {candidate, paused} \subseteq BOOLEAN
    /\ phase \in {"before", "listing", "decide", "retry", "idle", "sent"}
    /\ row.lifecycle \in {"admitted", "transferring", "paused", "failed"}
SnapshotSkipsPaused == [][(phase = "before" /\ paused /\ phase' = "listing") => ~candidate']_vars
PauseStopsRetry == paused => phase # "retry"
PauseStopsTransfer == paused => phase # "sent"
LiveTaskNotDuplicated == start = "live" => phase \notin {"retry", "sent"}
SupervisedStartPreserved == start = "refresh" /\ ~paused => row.lifecycle = "admitted"
\* An interrupted transfer must restart even if its first body never committed.
InterruptedWorkResumes ==
    (phase = "decide" /\ ~paused /\ start \in {"noCheckpoint", "partial"}) ~> phase = "sent"
RecoveryFinishes == <>(phase \in {"sent", "idle"})
=============================================================================
