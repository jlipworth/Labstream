------------------------- MODULE DownloadsOffline --------------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/OfflinePlayableAvailability.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+OfflinePlayback.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/OfflinePlaybackLaunchFactory.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/OfflineLibraryView.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
EXTENDS DownloadsBase

\* One terminal row under a fixed rating key. 1 and 2 identify different
\* (attempt, local URL) pairs. A view change publishes a new store snapshot.
\* The store owns lifecycle changes. Scan and Play each suspend for a
\* file check. Sampling the file and resuming on the main actor are separate.
CONSTANTS MaxPlays, RestoreFile, FixRefresh, Mutation
\* PROPOSED FixRefresh (#617) replaces the scan even for an unchanged candidate
\* when foreground requests a refresh during an outstanding file check.
ASSUME /\ MaxPlays \in 0..2 /\ {RestoreFile, FixRefresh} \subseteq BOOLEAN
       /\ Mutation \in {"none", "oldScan", "oldRequest", "oldAttempt", "missingFile",
                        "deleting", "demoted", "opaque", "noWorker"}

Views == {"original", "replacement", "deleting", "demoted", "blocked", "opaque"}
Attempt(v) == IF v = "replacement" THEN 2 ELSE 1
\* A readable recovery block stops mutations but still permits local Play.
\* "deleting" starts when the store stages deletion and ownsAttempt fails.
\* Showing or cancelling OfflineLibraryView's prompt leaves the candidate
\* playable. DownloadsDeleteSelection models that decision before staging.
\* An opaque index cannot open.
Candidate(v) == v \notin {"deleting", "demoted", "opaque"}
Result(a, filesOnDisk) == IF a \in filesOnDisk THEN "present" ELSE "missing"
Probe(kind, id, a) == [kind |-> kind, id |-> id, attempt |-> a, result |-> "pending"]
Scan(g, v) == IF Candidate(v) THEN {Probe("scan", g, Attempt(v))} ELSE {}

VARIABLES view, files,             \* published row, file visibility outside the cache
          generation, answer,      \* availability cache (pending iff it owns a worker)
          requests, work,          \* last presentation ID and all outstanding probes
          foreground,              \* bound the foreground edge to one
          source, admitted         \* ghosts: publisher and last launch handed to the UI
vars == <<view, files, generation, answer, requests, work, foreground, source, admitted>>

Init ==
    /\ view = "original" /\ files \in SUBSET {1, 2}
    /\ generation = 1 /\ answer = "pending" /\ work = Scan(1, view)
    /\ requests = 0 /\ foreground = FALSE /\ source = 0 /\ admitted = 0

\* Cancellation cannot retract a detached file check. Only a current
\* generation can publish. Empty or inaccessible snapshots resolve at once.
Refresh(v) ==
    /\ generation' = generation + 1
    /\ work' = work \cup Scan(generation', v)
    /\ answer' = IF Candidate(v) THEN "pending" ELSE "missing"
    /\ source' = IF Candidate(v) THEN 0 ELSE generation'

PublishSnapshot ==
    /\ view = "original" /\ view' \in Views \ {view}
    /\ Refresh(view')
    /\ files' = IF view' = "demoted" THEN files \ {Attempt(view)} ELSE files
    /\ UNCHANGED <<requests, foreground, admitted>>

\* Same terminal attempt and URL. The file can become visible again
\* immediately before aggregateSceneBecameActive. Reconciliation of a
\* vanished file can withdraw the candidate via PublishSnapshot instead.
Foreground ==
    /\ ~foreground /\ Candidate(view)
    /\ foreground' = TRUE
    /\ files' = IF RestoreFile THEN files \cup {Attempt(view)} ELSE files
    /\ IF answer # "pending" \/ FixRefresh THEN Refresh(view)
       ELSE UNCHANGED <<generation, work, answer, source>>
    /\ UNCHANGED <<view, requests, admitted>>

\* Detail and Downloads share the factory's counter. Tapping Play supersedes
\* the earlier request even while this surface still awaits orientation.
Play ==
    /\ Candidate(view) /\ requests < MaxPlays
    /\ requests' = requests + 1
    /\ work' = work \cup {[Probe("play", requests', Attempt(view)) EXCEPT !.result = "orienting"]}
    /\ UNCHANGED <<view, files, generation, answer, foreground, source, admitted>>

\* makeLaunch checks the request and exact owner before dispatching the
\* file check. It never consults the cache. A superseded surface drops out.
AfterOrientation ==
    /\ \E p \in work :
           /\ p.result = "orienting"
           /\ work' = IF p.id = requests /\ p.attempt = Attempt(view) /\ Candidate(view)
                      THEN (work \ {p}) \cup {[p EXCEPT !.result = "pending"]}
                      ELSE work \ {p}
    /\ UNCHANGED <<view, files, generation, answer, requests, foreground, source, admitted>>

ReadFile ==
    /\ \E p \in work :
           /\ p.result = "pending"
           /\ work' = (work \ {p}) \cup {[p EXCEPT !.result = Result(p.attempt, files)]}
    /\ UNCHANGED <<view, files, generation, answer, requests, foreground, source, admitted>>

CanLaunch(p) ==
    /\ p.id = requests \/ Mutation = "oldRequest"
    /\ p.attempt = Attempt(view) \/ Mutation = "oldAttempt"
    /\ view # "deleting" \/ Mutation = "deleting"
    /\ view # "demoted" \/ Mutation = "demoted"
    /\ view # "opaque" \/ Mutation = "opaque"
    /\ p.result = "present" \/ Mutation = "missingFile"

Return(p) ==
    /\ p.result \in {"missing", "present"}
    /\ work' = work \ {p}
    /\ IF p.kind = "scan"
       THEN /\ Mutation # "noWorker"
            /\ IF p.id = generation \/ Mutation = "oldScan"
               THEN answer' = p.result /\ source' = p.id
               ELSE UNCHANGED <<answer, source>>
            /\ UNCHANGED admitted
       ELSE /\ admitted' = IF CanLaunch(p) THEN p.id ELSE admitted
            /\ UNCHANGED <<answer, source>>
    /\ UNCHANGED <<view, files, generation, requests, foreground>>

ReturnAny == \E p \in work : Return(p)
Next == PublishSnapshot \/ Foreground \/ Play \/ AfterOrientation \/ ReadFile \/ ReturnAny
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(AfterOrientation) /\ WF_vars(ReadFile) /\ WF_vars(ReturnAny)

TypeOK ==
    /\ view \in Views /\ files \subseteq {1, 2} /\ foreground \in BOOLEAN
    /\ generation \in 1..3 /\ source \in 0..generation
    /\ answer \in {"pending", "present", "missing"}
    /\ requests \in 0..MaxPlays /\ admitted \in 0..requests
    /\ work \subseteq [kind : {"scan", "play"}, id : 1..3, attempt : {1, 2},
                        result : {"orienting", "pending", "present", "missing"}]

CurrentScan == IF answer = "pending" THEN Candidate(view) /\ source = 0
               ELSE source = generation /\ (answer = "present" => Candidate(view))
RefreshSeesFile ==
    foreground /\ Candidate(view) /\ answer # "pending" => answer = Result(Attempt(view), files)

\* Judge each admission at the handoff, using the result of its own probe.
\* A later file removal cannot retrospectively invalidate an earlier launch.
ExactLaunch ==
    [][admitted' # admitted =>
           /\ admitted' = requests /\ Candidate(view)
           /\ \E p \in work \ work' :
                 /\ p.kind = "play" /\ p.id = requests
                 /\ p.attempt = Attempt(view) /\ p.result = "present"]_vars

ScanSettles == (answer = "pending") ~> (answer # "pending")
=============================================================================
