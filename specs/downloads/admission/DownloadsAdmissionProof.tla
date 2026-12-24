---------------------- MODULE DownloadsAdmissionProof ----------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Admission.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStoreAsyncContract.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/RevisionedPersistenceWriter.swift
EXTENDS DownloadsReducer, DownloadsQueue

\* A single parked attempt, recovery open, queue running and a free lane.
\* Stop at beginSupervision. DownloadsAdmission covers the start itself.
\* A Pause can fence a waiter already inside flushPersistence. A later Resume All
\* may request the very same state again on the same attempt. Each new request
\* here writes a distinct revision, so its number also names its fresh proof UUID.
CONSTANTS MaxRequests, CanFail, Mutation,
          FixRecheck   \* retry the same ticket after an uncertain wait (#611)
ASSUME /\ MaxRequests \in Nat \ {0} /\ {CanFail, FixRecheck} \subseteq BOOLEAN
       /\ Mutation \in {"none", "ignoreProof", "ignoreID"}

VARIABLES disk, committed,      \* durable full snapshot and its revision
          row, revision,        \* accepted in the store, possibly still dirty
          proof,                \* admissionPersistenceProofs[key], 0 means absent
          resolving,            \* requests whose deadline has not returned
          granted               \* supervised start
vars == <<disk, committed, row, revision, proof, resolving, granted>>

Parked == [InitialState("paused") EXCEPT !.pauseCause = "user"]
Request == EvIntent("admissionRequested", "retryRequested")
Requested == Reduce(Parked, Request, NoFacts).state

Init ==
    /\ disk = Parked /\ committed = 0
    /\ row = disk /\ revision = 0
    /\ proof = 0 /\ resolving = {} /\ granted = FALSE

\* requestAdmission submits the event synchronously and starts a bounded wait.
Resume ==
    /\ ~granted /\ ~WaitingIn(row) /\ revision < 2 * MaxRequests
    /\ LET t == Reduce(row, Request, NoFacts) IN IsApplied(t) /\ row' = t.state
    /\ revision' = revision + 1 /\ proof' = revision'
    /\ resolving' = resolving \cup {proof'}
    /\ UNCHANGED <<disk, committed, granted>>

\* fenceManagerOperations drops this proof immediately. An earlier result
\* may still reach its guard after a subsequent request has replaced it.
Pause ==
    /\ ~granted /\ WaitingIn(row)
    /\ LET t == Reduce(row, Ev("admissionWithdrawn"), NoFacts) IN IsApplied(t) /\ row' = t.state
    /\ revision' = revision + 1 /\ proof' = 0
    /\ UNCHANGED <<disk, committed, resolving, granted>>

\* The worker can finish late. A flush of the dirty revision or a newer
\* full snapshot also proves every earlier ticket through this revision.
Commit ==
    /\ committed < revision
    /\ disk' = row /\ committed' = revision
    /\ UNCHANGED <<row, revision, proof, resolving, granted>>

\* All waiting submissions capture the same lifecycle and history (Requested).
\* The UUID check still matters when the row goes away and comes back to it.
Resolve(id) ==
    /\ id \in resolving /\ committed >= id
    /\ resolving' = resolving \ {id}
    /\ proof' = IF row = Requested /\ (proof = id \/ Mutation = "ignoreID")
                THEN 0 ELSE proof
    /\ UNCHANGED <<disk, committed, row, revision, granted>>

\* The async flush(through:deadline:) waiter can fail or expire independently
\* of runWorker. Returning from that wait neither clears the admission proof
\* nor cancels a later Commit for this revision.
FailedWait ==
    /\ CanFail /\ proof \in resolving /\ committed < proof
    /\ resolving' = resolving \ {proof}
    /\ UNCHANGED <<disk, committed, row, revision, proof, granted>>

\* A backoff wake observes the original ticket again. The commit may already
\* have occurred, or this wait can fail, expire, or be fenced by another Pause.
\* Only Resolve checks the committed revision and releases the matching proof.
Recheck ==
    /\ FixRecheck /\ proof # 0 /\ proof \notin resolving
    /\ proof = revision /\ row = Requested
    /\ resolving' = resolving \cup {proof}
    /\ UNCHANGED <<disk, committed, row, revision, proof, granted>>

Pump ==
    /\ ~granted /\ WaitingIn(row) /\ (proof = 0 \/ Mutation = "ignoreProof")
    /\ granted' = TRUE
    /\ UNCHANGED <<disk, committed, row, revision, proof, resolving>>

ResolveAny == \E id \in resolving : Resolve(id)
Next == Resume \/ Pause \/ Commit \/ ResolveAny \/ FailedWait \/ Recheck \/ Pump
Spec == Init /\ [][Next]_vars
\* No fairness on the user or the disk. Progress is conditional on an actual
\* commit. Without Recheck, scheduling the pump alone cannot clear the proof.
FairSpec == Spec /\ WF_vars(ResolveAny) /\ WF_vars(Recheck) /\ WF_vars(Pump)

TypeOK ==
    /\ {row, disk} \subseteq {Parked, Requested}
    /\ revision \in 0..(2 * MaxRequests) /\ committed \in 0..revision
    /\ proof \in {0, revision} /\ resolving \subseteq 1..revision
    /\ granted \in BOOLEAN
GrantRequiresCommit == granted => WaitingIn(row) /\ committed = revision /\ disk = row
PauseFencesProof == ~WaitingIn(row) => proof = 0 /\ ~granted
DurableRequestServed == (WaitingIn(row) /\ committed = revision) ~> (granted \/ ~WaitingIn(row))
=============================================================================
