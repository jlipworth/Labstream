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
CONSTANTS Starts, PauseDuringListing, RespectPause, Mutation
ASSUME /\ Starts \subseteq {"refresh", "partial", "live"} /\ Starts # {}
       /\ {PauseDuringListing, RespectPause} \subseteq BOOLEAN
       /\ Mutation \in {"none", "includePaused", "skipRetry", "skipDispatch"}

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
    /\ ~paused /\ (phase = "before" \/ (PauseDuringListing /\ phase = "listing"))
    /\ Apply(EvPause("user"), NoFacts) /\ paused' = TRUE
    /\ UNCHANGED <<start, phase, candidate>>

Snapshot ==
    /\ phase = "before" /\ phase' = "listing"
    /\ candidate' = (StatusOf(row.lifecycle) \in {"queued", "downloading"} \/ Mutation = "includePaused")
    /\ UNCHANGED <<start, row, paused>>

\* The enumeration finds the live task or no task. If a user pause
\* changed the observed row, the store's generation guard skips it.
Reconcile ==
    /\ phase = "listing" /\ phase' = "decide"
    /\ IF paused /\ candidate THEN UNCHANGED row
       ELSE Apply(Ev("relaunchObserved"),
                  Fx("staticRange", FALSE, IF start = "partial" THEN "partial" ELSE "none",
                     "none", FALSE, FALSE, start = "live", TRUE))
    /\ UNCHANGED <<start, candidate, paused>>

\* resumeInterruptedStaticByteRangeDownloads separately consults the
\* original keys, the task list and the *current* published status.
Decide ==
    /\ phase = "decide"
    /\ IF /\ candidate /\ start # "live"
          /\ StatusOf(row.lifecycle) \in {"paused", "failed"}
          /\ (~RespectPause \/ row.pauseCause # "user") /\ Mutation # "skipRetry"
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
PauseStopsTransfer == paused => phase # "sent"
LiveTaskNotDuplicated == start = "live" => phase \notin {"retry", "sent"}
InterruptedWorkResumes == (phase = "decide" /\ ~paused /\ start # "live") ~> phase = "sent"
RecoveryFinishes == <>(phase \in {"sent", "idle"})
=============================================================================
