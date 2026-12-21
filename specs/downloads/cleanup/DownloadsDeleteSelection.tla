---------------------- MODULE DownloadsDeleteSelection -----------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/OfflineLibraryView.swift
\* MODELS: Labstream/Capabilities/Downloads/UI/DownloadOptionsModel.swift
\* MODELS: Labstream/Capabilities/Downloads/UI/DownloadOptionsSheet.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/OfflineLibrarySnapshot.swift
EXTENDS DownloadsBase

\* One confirmation for attempt 1. Its key can be replaced by attempt 2
\* at the same path. A different row can also reference the stable file.
\* Successful local commits only. DownloadsCleanup handles failed commits,
\* the server journal and replay of a pending deletion after a restart.
CONSTANT Mutation
ASSUME Mutation \in {"none", "byKey", "replacePending", "ignoreOther", "noReservation", "keepAll", "skipFinish"}

VARIABLES owner, phase, shared, file
vars == <<owner, phase, shared, file>>
Pending == {"queued", "unlink", "preserve"}

Init ==
    /\ owner = 1 /\ phase = "dialog" /\ file = TRUE
    /\ shared \in BOOLEAN

\* A queued deletion blocks new owners until its terminal commit.
Replace ==
    /\ owner = 1 /\ (phase = "dialog" \/ (Mutation = "replacePending" /\ phase \in Pending))
    /\ owner' = 2 /\ UNCHANGED <<phase, shared, file>>

\* Both surfaces carry the displayed attempt through to manager.delete.
Confirm ==
    /\ phase = "dialog"
    /\ phase' = IF owner = 1 \/ Mutation = "byKey" THEN "queued" ELSE "stale"
    /\ UNCHANGED <<owner, shared, file>>

\* The worker excludes other rows' references and reserves the remaining
\* paths under the store lock, then drops the lock before the unlink.
Reserve ==
    /\ phase = "queued"
    /\ phase' = IF (shared /\ Mutation # "ignoreOther") \/ Mutation = "keepAll"
                THEN "preserve" ELSE "unlink"
    /\ UNCHANGED <<owner, shared, file>>

Adopt ==
    /\ file /\ ~shared
    /\ phase # "unlink" \/ Mutation = "noReservation"
    /\ shared' = TRUE /\ UNCHANGED <<owner, phase, file>>

Finish ==
    /\ Mutation # "skipFinish"
    /\ phase \in {"unlink", "preserve"}
    /\ file' = (phase = "preserve") /\ owner' = 0 /\ phase' = "removed"
    /\ UNCHANGED shared

Worker == Reserve \/ Finish
Next == Confirm \/ Replace \/ Adopt \/ Worker
FairSpec == Init /\ [][Next]_vars /\ WF_vars(Worker)

TypeOK ==
    /\ owner \in 0..2 /\ phase \in Pending \cup {"dialog", "stale", "removed"}
    /\ {shared, file} \subseteq BOOLEAN

ExactOwner == (phase \in Pending => owner = 1) /\ (phase = "stale" => owner = 2)
OtherRowKeepsFile == shared => file
LastOwnerReclaims == owner = 0 /\ ~shared => ~file
DeletionFinishes == phase = "queued" ~> phase = "removed"
=============================================================================
