------------------------ MODULE DownloadsSideAssets ------------------------
(***************************************************************************)
(* Optional side assets of a download: the poster, chapter images, the     *)
(* trick-play index (Plex BIF, Emby BIF), Jellyfin trickplay (a playlist   *)
(* and its tiles) and external text subtitles.  The question the model     *)
(* answers is whether an asset can be forgotten: missing, the server has   *)
(* it, and nothing durable leads to a fetch that asks for it.              *)
(*                                                                         *)
(* Actors:                                                                 *)
(*   User       UserPause, PauseAll, ResumeAll, ResumeSameAttempt,         *)
(*              ResumeFreshAttempt, ResumeRefused, UserDelete, UserAdd,    *)
(*              SwitchBackend                                              *)
(*   Transfer   the main download, abstract: StartTransfer, BodyFinished,  *)
(*              Finalized, TransferFails, StorageInterrupt,                *)
(*              ReleaseKeepingRow                                          *)
(*   Passes     what offers side-asset work: the initial pass inside       *)
(*              StartTransfer, EarlyPoster, the pass inside                *)
(*              ResumeSameAttempt, and the completed-row scan.  The scan   *)
(*              is an edge (launch, foreground, backend ready or           *)
(*              switched, Resume All) that starts one inventory pass:      *)
(*              Edge, PassApply, PassTimeout, PassRerun                    *)
(*   Workers    one registered task per row and work kind: LoopNext,       *)
(*              TilesEnter, PlaylistDrop, Promote (or PromoteCheck,        *)
(*              PromoteRename, PromoteConfirm), ZombieConfirm,             *)
(*              TaskFinish, RefreshDone                                    *)
(*   Fetches    SideAssetFetchCoordinator: Deliver (a park, unpark or      *)
(*              cancel command reaching the coordinator), Admit            *)
(*   Store      DeleteFinish (the row-deletion worker)                     *)
(*   Server     Respond; ServerDown and ServerUp; SessionLost and          *)
(*              SessionBack (sign-out and sign-in of one backend)          *)
(*   Process    Crash, Quit, Relaunch                                      *)
(*                                                                         *)
(* A work kind is one registry entry (DownloadWorkRegistry.startIfAbsent): *)
(*   poster     one request, under its own coordinator owner that Pause    *)
(*              never parks                                                *)
(*   chapters   NChapters requests, all entered at once (a task group),    *)
(*              prepared one at a time, recorded in one batch              *)
(*   bif        one request for the BIF of one Plex part; on a completed   *)
(*              row its availability is only known after a                 *)
(*              source-metadata refresh                                    *)
(*   subs       NSubs requests entered one after the other, recorded in    *)
(*              one batch; a completed row always offers a refresh for     *)
(*              them                                                       *)
(*   tiles      Jellyfin trickplay: the playlist request, then NTiles      *)
(*              tile requests entered at once (a task group) and prepared  *)
(*              one at a time, then the local playlist; tiles and          *)
(*              playlist are recorded in one batch, and only when the      *)
(*              playlist was written                                       *)
(*   refresh    the source-metadata request that rediscovers bif and subs  *)
(*                                                                         *)
(* Abstractions (README.md lists what is not covered):                     *)
(*  - One server origin per backend.  The coordinator's                    *)
(*    one-start-per-second pacing is not modelled; its concurrency cap     *)
(*    and the retry budget are.                                            *)
(*  - A fetch-entry command and the fetch that follows it are two steps:   *)
(*    the command is issued (req "entering"), then Deliver applies it and  *)
(*    queues the request.  Commands issued in one step share a version.    *)
(*  - Versions are kept as ranks (NormPending), which preserves their      *)
(*    order and keeps the state finite.                                    *)
(*  - Cancelling a registered task resets its requests in the same step,   *)
(*    after recording what it had already promoted.                        *)
(*  - A replacement attempt is a new coordinator owner and a new registry  *)
(*    key, so the row's in-memory side-asset state restarts empty.  A      *)
(*    rename the old attempt had in flight is kept as a "zombie" and runs  *)
(*    into the store's fence.                                              *)
(*  - Delete is two steps: UserDelete stages the deletion (the durable     *)
(*    barrier and the list of paths), DeleteFinish removes the files and   *)
(*    the row.  The server-cleanup journal is DownloadsCleanup's.          *)
(*  - With FinePromotion a promotion is the store's three steps: the       *)
(*    snapshot, the rename (after the generation check) and the            *)
(*    confirmation under the lock.  Without it a promotion is one step.    *)
(*  - A session means a hydrated session for the row's own backend that    *)
(*    matches the server and user the row was downloaded from              *)
(*    (BackendSession.matchesPersistedServer).  A session for another      *)
(*    server or user of the same backend is no session.                    *)
(*  - The main transfer is the reducer's lifecycle and nothing else.       *)
(*  - Drift (#503, #504) is how the server's item differs from the saved   *)
(*    row; it is fixed for the run.  The item the transfer starts from is  *)
(*    the saved one; any later refresh sees the drifted item.              *)
(*                                                                         *)
(* Lifecycle changes only through Reduce (DownloadsReducer.tla); each row  *)
(* keeps a whole reducer state.                                            *)
(***************************************************************************)
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+SideCache.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager+Jellyfin.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadSideAssetService.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/CompletedSideAssetInventory.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadWorkRegistry.swift
\* MODELS: Labstream/Shared/Player/SideAssetFetchCoordinator.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadSideAssetPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadSideAssetParkPolicy.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadStore.swift
\* MODELS: Labstream/Shared/App/ContentView.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/BackendSession.swift
EXTENDS DownloadsReducer, TLC

CONSTANTS
    Rows,                 \* download keys
    Kinds,                \* the side-asset kinds a row is eligible for
    NChapters,            \* chapter images per row
    NSubs,                \* compatible text subtitle streams per row
    NTiles,               \* Jellyfin trickplay tiles per row
    ServerHas,            \* the kinds the server can produce for the row's chosen source
    UnownedRows,          \* rows that start complete with no attempt ID (a malformed index)
    OtherBackendRows,     \* rows on the backend that is not selected at the start
    ChosenPartIsFirst,    \* Plex: the downloaded part is the media's first part
    BifOnFirstPart,       \* Plex: the first part advertises a BIF (only read when the chosen part is not first)
    MaxAttempt,           \* attempt IDs are 1..MaxAttempt
    MaxConcurrent,        \* SideAssetRequestPolicy.maximumConcurrentRequests
    MaxDispatch,          \* DownloadSideAssetRetryBudget.defaultMaximumDispatches
    MaxPending,           \* bound on undelivered user commands per row
    PayloadLimit,         \* PayloadsBounded: payloads of one task group allowed to wait for preparation
    FinePromotion,        \* TRUE: a promotion is three steps (snapshot, rename, confirm)
    TrackEdges,           \* TRUE: record repair edges for NoEdgeLost, and let an edge arrive while a pass runs
    FixB25,               \* the source-metadata refresh goes through the coordinator and the budget
    FixB32,               \* the coordinator drops a command older than one it has applied
    FixPublicationOwners, \* Delete also removes a file that is renamed but not yet recorded
    FixPosterReregisters, \* a poster fetch reopens its cancelled owner (S1, #482; in the code)
    FixResumeAllUnparks,  \* Resume All unparks every row that is not paused (S2, #483; in the code)
    FixFinishUnparks,     \* a body that finishes behind a user pause unparks its row (F3, #474; in the code)
    FixUnparkOnAccept,    \* PROPOSED (not in the code): Resume unparks only once the resume is accepted (S4)
    FixPassReruns,        \* PROPOSED (not in the code): a dropped, timed-out or stale repair pass runs again (S5)
    FixHydrateCompleted,  \* launch restores the session of a backend whose completed rows miss assets (S6, #494; in the code)
    FixPausedHydration,   \* FIXED (#494 review): under Pause All launch restores no side-asset-only session; Resume All does
    FixBifChosenPart,     \* FIXED (#495): the BIF request names the downloaded part (S7); configs with ChosenPartIsFirst ignore it
    Drift,                \* how the server's item has drifted from the saved row (#503, #504); "none" otherwise
    FixRepairByPartID,    \* FIXED (#503): the Plex repair resolves the downloaded part by its persisted ID
    FixSourceInventory,   \* FIXED (#504): a refresh adds chapter thumbs to the saved row; a blank artwork field is skipped
    PayloadWindow,        \* PROPOSED (#394): payloads of one task group fetched but not yet promoted; 0 = no window
    Mutation,             \* an injected bug for a Mutant config; "none" otherwise
    AllowCrash,           \* environment switches: what the user, the transfer and the server may do
    AllowQuit,
    AllowPauseAll,
    AllowCancelKeepingAttempt,
    AllowRefusedResume,
    AllowStoragePark,
    AllowPausedFinish,    \* a transfer may finish as a user pause lands (F3, #474)
    AllowSessionLoss,
    AllowServerOutage,
    AllowPassTimeout,
    AllowBackendSwitch,
    BoundEnvironment,     \* TRUE: at most EnvBudget environment steps
    EnvBudget

AllKinds == {"poster", "chapters", "bif", "subs", "tiles"}
\* Kinds whose availability a completed row can only learn from the server.
Discovered == {"bif", "subs"}
\* Kinds fetched as a task group whose payloads wait for one serial preparation.
Grouped == {"chapters", "tiles"}
\* Injected bugs:
\*   noDiscovery          the refresh never starts the kinds it discovers
\*   allCredentials       one signed-out backend blocks the entire pass
\*   payloadsFail         no asset request ever returns a payload
\*   windowChaptersOnly   the #394 window covers chapter images and not tiles
\*   confirmUnfenced      a rename that lost its row keeps its file
Mutations == {"none", "noDiscovery", "allCredentials", "payloadsFail", "windowChaptersOnly", "confirmUnfenced"}
\* Drift of the server's item (#503, #504):
\*   reordered       Plex reordered the item's media after the download; the part now at the
\*                   downloaded part's index advertises the discovered kinds the downloaded
\*                   part has
\*   reorderedBare   the same, and the part now at that index advertises nothing
\*   lateChapters    the row was saved before the server had chapter thumbnails
\*   emptyThumb      the item's primary artwork field is "" and the next one is valid
\*   legacyPart      the saved Plex row has no sourcePartID
\*   removedPart     the saved ID is absent from the refreshed media
Drifts == {"none", "reordered", "reorderedBare", "lateChapters", "emptyThumb",
           "legacyPart", "removedPart"}

ASSUME /\ Kinds \subseteq AllKinds /\ Kinds # {}
       /\ ServerHas \subseteq AllKinds
       /\ UnownedRows \subseteq Rows /\ OtherBackendRows \subseteq Rows
       /\ NChapters \in Nat \ {0} /\ NSubs \in Nat \ {0} /\ NTiles \in Nat \ {0}
       /\ MaxAttempt \in Nat \ {0} /\ MaxConcurrent \in Nat \ {0}
       /\ MaxDispatch \in Nat \ {0} /\ MaxPending \in Nat \ {0}
       /\ PayloadLimit \in Nat /\ PayloadWindow \in Nat /\ EnvBudget \in Nat
       /\ Mutation \in Mutations
       /\ Drift \in Drifts

\* SYMMETRY for safety configs: nothing tells two rows apart, unless
\* UnownedRows or OtherBackendRows does.
RowSymmetry == Permutations(Rows)

\* A request is <<kind, index>>.
RefreshItem == <<"refresh", 1>>
NoItem == <<"none", 0>>
\* The trickplay playlist: the request for the server's playlist, and the
\* local playlist the task writes once its tiles are in.
PlaylistItem == <<"tiles", 0>>
TileItems == {<<"tiles", i>> : i \in 1..NTiles}
ItemsOf(k) ==
    CASE k = "chapters" -> {<<"chapters", i>> : i \in 1..NChapters}
      [] k = "subs" -> {<<"subs", i>> : i \in 1..NSubs}
      [] k = "tiles" -> {PlaylistItem} \cup TileItems
      [] OTHER -> {<<k, 1>>}
AssetItems == UNION {ItemsOf(k) : k \in Kinds}
HasDiscovery == Kinds \cap Discovered # {}
WorkKinds == Kinds \cup (IF HasDiscovery THEN {"refresh"} ELSE {})
Items == AssetItems \cup (IF HasDiscovery THEN {RefreshItem} ELSE {})
KindOf(it) == it[1]
\* The members of a task group: the requests whose payloads queue for preparation.
GroupItems(k) == IF k = "tiles" THEN TileItems ELSE ItemsOf(k)

\* DownloadManager.sideAssetOwner and posterSideAssetOwner.
Owners == {"attempt", "poster"}
OwnerOf(it) == IF KindOf(it) = "poster" THEN "poster" ELSE "attempt"

\* The two backends a config can tell apart.  "a" is selected at the start.
Backends == IF OtherBackendRows = {} THEN {"a"} ELSE {"a", "b"}
BackendOf(r) == IF r \in OtherBackendRows THEN "b" ELSE "a"

\* Plex BIF.  DownloadSideAssetPolicy.selectedPlexBIFPart(from:mediaIndex:
\* partIndex:) looks at the chosen part, the one the transfer downloads
\* (FixBifChosenPart, #495); before the fix it looked at the media's first
\* part (FixBifChosenPart = FALSE, the Faithful-S7-off configs).  "bif" in
\* ServerHas means the chosen part has a BIF.
AsksChosenPart == ChosenPartIsFirst \/ FixBifChosenPart
BifAdvertised == IF AsksChosenPart THEN "bif" \in ServerHas ELSE BifOnFirstPart
\* What the item the code looks at advertises for a discovered kind.
Advertised(k) == IF k = "bif" THEN BifAdvertised ELSE k \in ServerHas

\* #503.  The completed-row repair looks the downloaded part up in the
\* refreshed item: by media and part index before the fix, so after a
\* reorder it finds another part; by the persisted sourcePartID with
\* FixRepairByPartID (DownloadSideAssetPolicy.plexRepairPart and
\* selectedPlexBIFPart(sourcePartID:)).  The initial pass uses the item
\* the transfer starts from, which is right either way.
SavedPartID == IF Drift = "legacyPart" THEN "none" ELSE "downloaded"
RefreshedParts == IF Drift = "removedPart" THEN {"other"} ELSE {"other", "downloaded"}
AtSavedIndex ==
    IF Drift \in {"reordered", "reorderedBare", "legacyPart", "removedPart"}
    THEN "other" ELSE "downloaded"
RepairPart ==
    IF ~FixRepairByPartID THEN AtSavedIndex
    ELSE IF SavedPartID \in RefreshedParts THEN SavedPartID ELSE "none"
RepairHitsOther == RepairPart = "other"
RepairAdvertised(k) ==
    CASE RepairHitsOther -> Drift # "reorderedBare" /\ k \in ServerHas
      [] RepairPart = "none" -> FALSE
      [] OTHER -> Advertised(k)

\* A repair obligation requires both server data and a way to address
\* the source. A row without an attempt ID is a separate case.
IdentifiablePart == Drift \notin {"legacyPart", "removedPart"}
Repairable(it) ==
    /\ KindOf(it) \in ServerHas
    /\ KindOf(it) \in Discovered => IdentifiablePart

\* idle      not part of a running task, or a later step of a task
\* entering  its fetch-entry command is issued and not yet delivered
\* queued    waiting in the coordinator
\* inflight  admitted; the transport is running
\* ready     the payload is in memory, waiting for validation and promotion
\* checked   FinePromotion: the store took its snapshot of the row
\* renamed   FinePromotion: the file is at its stable path, unconfirmed
\* promoted  at its stable path and owned; the metadata record is still to come
\* resolved  finished with nothing to record (failed, cancelled, or reused)
ReqStates == {"idle", "entering", "queued", "inflight", "ready", "checked", "renamed",
              "promoted", "resolved"}

VARIABLES
    \* ---- durable: the index row (survives Crash) ----
    present,      \* [Rows -> BOOLEAN]              the row exists
    st,           \* [Rows -> reducer state]        DownloadLifecycleState
    attempt,      \* [Rows -> 0..MaxAttempt]        the row's attempt ID; 0 = none
    recorded,     \* [Rows -> SUBSET AssetItems]    paths recorded in OfflineMetadata
    deleting,     \* [Rows -> BOOLEAN]              a row-deletion intent is pending
    delPaths,     \* [Rows -> SUBSET AssetItems]    the paths that intent lists
    seedChapters, \* [Rows -> BOOLEAN]              the saved chapters carry thumbnails (#504)
    \* ---- durable: files and defaults (survive Crash) ----
    file,         \* [Rows -> SUBSET AssetItems]    files at their stable paths
    queuePaused,  \* BOOLEAN                        the Pause All gate (UserDefaults)
    selected,     \* Backends                       the selected browse backend
    creds,        \* [Backends -> BOOLEAN]          a saved session for the rows' own server and user
    \* ---- outside the process (survives Crash) ----
    serverUp,     \* BOOLEAN                        the server answers
    \* ---- in memory (lost at Crash) ----
    up,           \* BOOLEAN                        the app process is alive
    session,      \* [Backends -> BOOLEAN]          that saved session is hydrated
    reg,          \* [Rows -> SUBSET WorkKinds]     DownloadWorkRegistry side-cache entries
    req,          \* [Rows -> [Items -> ReqStates]]
    parked,       \* [Rows -> [Owners -> BOOLEAN]]  SideAssetFetchCoordinator.parkedOwners
    cancelled,    \* [Rows -> [Owners -> BOOLEAN]]  cancelledDownloadOwners
    applied,      \* [Rows -> [Owners -> Nat]]      downloadControlVersions
    pending,      \* commands reserved on the main actor and not yet delivered
    budget,       \* [Rows -> [Items -> 0..MaxDispatch]]  completedRowSideAssetRetryBudget
    pub,          \* [Rows -> SUBSET AssetItems]    sideAssetPublicationOwners
    earlyOffer,   \* [Rows -> BOOLEAN]              earlyPosterOffers
    exempt,       \* [Rows -> BOOLEAN]              manual-resume exemption from Pause All
    pass,         \* "idle" or "running"            completedSideAssetInventoryWorker
    passRows,     \* SUBSET Rows                    the rows the running pass observed
    passStale,    \* SUBSET Rows                    of those, the rows mutated since
    rerun,        \* BOOLEAN                        FixPassReruns: run the pass again
    stale,        \* [Rows -> SUBSET AssetItems]    promotions whose snapshot is out of date
    zombie,       \* [Rows -> SUBSET AssetItems]    renames in flight for an attempt that lost the row
    misaddr,      \* [Rows -> SUBSET Discovered]   tasks the repair started on another part (#503)
    \* ---- ghosts (observe only; never read by an action's guard) ----
    sent,         \* [Rows -> [Items -> 0..MaxDispatch+1]]  transports started this launch
    ctlReordered, \* BOOLEAN   a command took effect after a later-requested one
    env,          \* 0..EnvBudget
    owedEdge,     \* SUBSET Rows   TrackEdges: rows an edge arrived for that no pass has scanned since
    raceDropped,  \* BOOLEAN   a promotion of a live row was dropped by a concurrent row mutation
    foreign       \* [Rows -> SUBSET AssetItems]  files holding another part's asset (#503)

rowVars == <<present, st, attempt, recorded, deleting, delPaths>>
authVars == <<selected, creds, session>>
ctlVars == <<parked, cancelled, applied, pending>>
passVars == <<pass, passRows, passStale, rerun, owedEdge>>
promoVars == <<stale, zombie, raceDropped>>
driftVars == <<seedChapters, misaddr, foreign>>
vars == <<rowVars, file, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
          budget, pub, earlyOffer, exempt, passVars, promoVars, sent, ctlReordered, env,
          driftVars>>

Life(r) == st[r].lifecycle
\* The row exists and no deletion is staged: what every store fence checks.
Live(r) == present[r] /\ ~deleting[r]
\* The row has an attempt ID.  Every side-asset entry point needs one.
Owned(r) == attempt[r] > 0
Sess(r) == session[BackendOf(r)]
\* The asset is cached: the file exists and the metadata names it.
Have(r, it) == it \in recorded[r] /\ it \in file[r]
Missing(r, k) == {it \in ItemsOf(k) : ~Have(r, it)}
\* The request, as the code builds it, returns a payload.  A task the
\* repair started on another part (misaddr) fetches that part's asset.
Produces(r, it) ==
    CASE it = RefreshItem -> TRUE
      [] Mutation = "payloadsFail" -> FALSE
      [] KindOf(it) \in misaddr[r] -> RepairAdvertised(KindOf(it))
      [] KindOf(it) = "bif" -> BifAdvertised
      [] OTHER -> KindOf(it) \in ServerHas
\* The truth the code cannot see: cached, and the downloaded part's own asset.
Correct(r, it) == Have(r, it) /\ it \notin foreign[r]

\* #504.  The kind is in the inventory the code derives from the saved row
\* (and, before the transfer, from the item it starts from).  The poster
\* needs a non-blank artwork field: before the fix the selector returned
\* the empty primary field.  Chapter images need saved chapter thumbnails.
PosterSelected == Drift # "emptyThumb" \/ FixSourceInventory
InInventory(r, k) ==
    CASE k = "poster" -> PosterSelected
      [] k = "chapters" -> seedChapters[r]
      [] OTHER -> TRUE
\* A successful refresh adds what it learns to the saved row: chapter
\* thumbnails (FixSourceInventory, adoptRefreshedChapterImages).
RefreshLearns(k) == k = "chapters" /\ FixSourceInventory
IdleReqs == [it \in Items |-> "idle"]
BothOwners(v) == [o \in Owners |-> v]
ZeroItems == [it \in Items |-> 0]
Upd2(f, r, k, v) == [f EXCEPT ![r][k] = v]
\* The reducer's lifecycles that DownloadStatus.isActiveWork covers.
ActiveWork == {"planned", "admitted", "serverPrep", "transferring", "finalizing"}

-----------------------------------------------------------------------------
(* Commands and their versions (OptionalSideAssetControlOrder)             *)

Ctl(r, o, cmd, ver, registers, it) ==
    [r |-> r, o |-> o, cmd |-> cmd, ver |-> ver, registers |-> registers, item |-> it]

VersIn(P, r, o, a) == {d.ver : d \in {x \in P : x.r = r /\ x.o = o}} \cup {a}
MaxOf(S) == CHOOSE m \in S : \A x \in S : x <= m
NextVer(r, o) == MaxOf(VersIn(pending, r, o, applied[r][o])) + 1
\* Versions as ranks among the versions still in play for the owner.
RankIn(V, v) == Cardinality({u \in V : u < v})
NormPending(P, A) ==
    {[d EXCEPT !.ver = RankIn(VersIn(P, d.r, d.o, A[d.r][d.o]), d.ver)] : d \in P}
NormApplied(P, A) ==
    [r \in Rows |-> [o \in Owners |-> RankIn(VersIn(P, r, o, A[r][o]), A[r][o])]]
SetCtl(P, A) == pending' = NormPending(P, A) /\ applied' = NormApplied(P, A)

\* A model bound: the user does not queue more than MaxPending commands.
UserCtlRoom(r) == Cardinality({d \in pending : d.r = r /\ d.item = NoItem}) < MaxPending

\* What fetchOptionalSideAsset computes at the entry of a non-poster fetch.
EntryParks(r, lifecycle, isExempt) ==
    lifecycle = "paused" \/ (queuePaused /\ ~isExempt)

Spend == IF BoundEnvironment THEN env > 0 /\ env' = env - 1 ELSE UNCHANGED env

-----------------------------------------------------------------------------
(* Row mutations seen by optimistic readers                                *)

\* DownloadStore.setRowLocked advances the row's mutation generation.  The
\* inventory pass drops a row whose generation moved since it was observed
\* (CompletedSideAssetInventory.matches), and a promotion that has taken
\* its snapshot gives up at its pre-rename check.
TouchPass(R) == passStale' = IF pass = "running" THEN passStale \cup (R \cap passRows) ELSE passStale
TouchPromo(R) ==
    stale' = [r \in Rows |->
                 IF r \in R THEN stale[r] \cup {it \in AssetItems : req[r][it] = "checked"}
                            ELSE stale[r]]
Touch(R) == TouchPass(R) /\ TouchPromo(R)

-----------------------------------------------------------------------------
(* Starting work (startIfAbsent, then the task's first fetch entries)      *)

Startable(r, k) == k \notin reg[r] /\ Missing(r, k) # {} /\ InInventory(r, k)

\* The requests a new task enters at once.
EnterNow(r, w) ==
    CASE w = "refresh" -> {RefreshItem}
      [] w = "subs" ->
            LET missing == {it[2] : it \in Missing(r, "subs")}
            IN IF missing = {} THEN {}
               ELSE {<<"subs", CHOOSE i \in missing : \A j \in missing : i <= j>>}
      \* The trickplay task always fetches the server's playlist first.
      [] w = "tiles" -> {PlaylistItem}
      [] OTHER -> Missing(r, w)
Entering(r, W) == UNION {EnterNow(r, w) : w \in W}

EntryState(r, it) ==
    \* B25 off: the refresh used the shared client, outside the coordinator.
    IF it = RefreshItem /\ ~FixB25 THEN "inflight"
    \* Fix off (before #482): the poster fetch delivers no command; a cancelled
    \* owner throws at once.  With the fix it registers like every other kind.
    ELSE IF KindOf(it) = "poster" /\ ~FixPosterReregisters
        THEN (IF cancelled[r]["poster"] THEN "resolved" ELSE "queued")
    ELSE "entering"

ReqAfterStart(r, W) ==
    [it \in Items |->
        IF KindOf(it) \notin W THEN req[r][it]
        ELSE IF it \in Entering(r, W) THEN EntryState(r, it)
        \* Tiles are decided once the playlist is parsed (TilesEnter).
        ELSE IF KindOf(it) = "tiles" THEN "idle"
        \* A file the attempt already owns is reused, not fetched.
        ELSE IF it # RefreshItem /\ Have(r, it) THEN "resolved"
        ELSE "idle"]

\* The fetch-entry commands of the requests entered now.  `bump` is 1 when
\* the same step already issued a command for the attempt owner.
EntryCtls(r, its, parks, bump) ==
    {Ctl(r, OwnerOf(it),
         IF OwnerOf(it) = "attempt" /\ parks THEN "park" ELSE "unpark",
         NextVer(r, OwnerOf(it)) + (IF OwnerOf(it) = "attempt" THEN bump ELSE 0),
         TRUE, it) : it \in {x \in its : EntryState(r, x) = "entering"}}

\* The row's transport counts after W starts (B25 off: the refresh goes out at once).
SentAfterStart(r, W) ==
    IF "refresh" \in W /\ ~FixB25 /\ sent[r][RefreshItem] <= MaxDispatch
        THEN [sent[r] EXCEPT ![RefreshItem] = @ + 1]
        ELSE sent[r]

\* Cancel every registered side-cache task of the row.  A fetch-entry command
\* already reserved is still delivered; it no longer carries a request.
StripItems(P, r) == {IF d.r = r THEN [d EXCEPT !.item = NoItem] ELSE d : d \in P}
\* A cancelled task still records what it has promoted: nothing checks for
\* cancellation between the rename and the metadata update.  The subtitle
\* loop is the exception; it returns at its next cancellation check and
\* drops the tracks it has collected.  The trickplay task records its batch
\* only once its local playlist is promoted.
RecordsWhenDone(r, it) ==
    /\ req[r][it] = "promoted"
    /\ KindOf(it) = "tiles" => req[r][PlaylistItem] = "promoted"
RecordedAfterCancel(r) ==
    recorded[r] \cup {it \in AssetItems : RecordsWhenDone(r, it) /\ KindOf(it) # "subs"}
\* A rename the cancelled task or the old attempt still has in flight.
Renaming(r) == {it \in AssetItems : req[r][it] = "renamed"}

-----------------------------------------------------------------------------
(* The completed-row inventory                                             *)

\* CompletedSideAssetInventory.observe and the offer filter of
\* rehydrateMissingOptionalSideAssetsForCompletedRows, for one row, given a
\* retry budget and a registry.  The inventory offers a kind only while some
\* resource of it has budget left; text subtitles are always offered, because
\* persisted metadata cannot enumerate streams that were never cached; the
\* trickplay offer is gated by the playlist's budget alone.
OffersWith(r, b, g) ==
    LET posterOffer ==
            IF "poster" \in Kinds /\ InInventory(r, "poster") /\ Missing(r, "poster") # {}
               /\ b[<<"poster", 1>>] < MaxDispatch
               THEN {"poster"} ELSE {}
        chapterOffer ==
            IF "chapters" \in Kinds /\ InInventory(r, "chapters")
               /\ \E it \in Missing(r, "chapters") : b[it] < MaxDispatch
               THEN {"chapters"} ELSE {}
        tilesOffer ==
            IF "tiles" \in Kinds /\ Missing(r, "tiles") # {}
               /\ b[PlaylistItem] < MaxDispatch
               THEN {"tiles"} ELSE {}
        refreshOffer ==
            IF HasDiscovery /\ b[RefreshItem] < MaxDispatch
               /\ ("subs" \in Kinds \/ Missing(r, "bif") # {})
               THEN {"refresh"} ELSE {}
    IN (posterOffer \cup chapterOffer \cup tilesOffer \cup refreshOffer) \ g
RepairOffers(r) == OffersWith(r, budget[r], reg[r])

\* The rows a pass observes: complete or unverified, with an attempt ID.
Candidates == {r \in Rows : Live(r) /\ Owned(r) /\ Life(r) \in Playable}
\* A backend owed for side assets alone: with FixHydrateCompleted (#494,
\* backendsOwingCompletedSideAssets) it has a completed row that misses a
\* side asset.
OwedForSideAssets(b) ==
    /\ FixHydrateCompleted
    /\ \E r \in Candidates : BackendOf(r) = b /\ OffersWith(r, ZeroItems, {}) # {}

\* A pass started now would start something.
EdgeUseful == \E r \in Candidates : Sess(r) /\ RepairOffers(r) # {}

\* An edge reaches rehydrateMissingOptionalSideAssetsForCompletedRows after
\* the Pause All gate. ContentView.mainBody supplies the launch, backend-ready
\* and backend-switch triggers. A standalone Debug player fixture bypasses
\* those observers and cannot supply a repair edge.
EdgeArrives ==
    /\ IF pass = "idle" /\ Candidates # {}
          THEN /\ pass' = "running" /\ passRows' = Candidates /\ passStale' = {}
               /\ UNCHANGED rerun
          ELSE /\ UNCHANGED <<pass, passRows, passStale>>
               /\ rerun' = (rerun \/ (FixPassReruns /\ pass = "running"))
    /\ owedEdge' = IF TrackEdges THEN owedEdge \cup Candidates ELSE owedEdge

-----------------------------------------------------------------------------
InitialRows(launch) ==
    /\ present = Const(Rows, TRUE)
    /\ st = [r \in Rows |-> IF launch \/ r \in UnownedRows
                           THEN InitialState("complete") ELSE InitialState("admitted")]
    /\ attempt = [r \in Rows |-> IF r \in UnownedRows THEN 0 ELSE 1]
    \* An unowned row's cached bundle was retired when the index was loaded.
    /\ recorded = Const(Rows, {})
    /\ deleting = Const(Rows, FALSE)
    /\ delPaths = Const(Rows, {})
    /\ file = Const(Rows, {})
    /\ queuePaused = FALSE
    /\ selected = "a"
    \* In the focused cold launch the selected backend is signed in.
    \* A second backend, when present, has no saved credentials.
    /\ creds = [b \in Backends |-> ~launch \/ b = "a"]
    /\ serverUp = TRUE
    /\ up = ~launch
    /\ session = Const(Backends, ~launch)
    /\ reg = Const(Rows, {})
    /\ req = Const(Rows, IdleReqs)
    /\ parked = Const(Rows, BothOwners(FALSE))
    /\ cancelled = Const(Rows, BothOwners(FALSE))
    /\ applied = Const(Rows, BothOwners(0))
    /\ pending = {}
    /\ budget = Const(Rows, ZeroItems)
    /\ pub = Const(Rows, {})
    /\ earlyOffer = Const(Rows, FALSE)
    /\ exempt = Const(Rows, FALSE)
    /\ pass = "idle"
    /\ passRows = {}
    /\ passStale = {}
    /\ rerun = FALSE
    /\ stale = Const(Rows, {})
    /\ zombie = Const(Rows, {})
    /\ sent = Const(Rows, ZeroItems)
    /\ ctlReordered = FALSE
    /\ env = EnvBudget
    /\ owedEdge = {}
    /\ raceDropped = FALSE
    /\ seedChapters = Const(Rows, Drift # "lateChapters")
    /\ misaddr = Const(Rows, {})
    /\ foreign = Const(Rows, {})

Init == InitialRows(FALSE)

-----------------------------------------------------------------------------
(* The main transfer, abstract                                             *)

\* A backend entry point starts the transfer and enqueues every side asset
\* from the item it just fetched, so no refresh is needed here.
StartTransfer(r) ==
    /\ up /\ Live(r) /\ Life(r) = "admitted" /\ Sess(r)
    /\ ~queuePaused \/ exempt[r]
    /\ LET t == Reduce(st[r], Ev("transferStarted"), NoFacts)
           W == {k \in Kinds : Startable(r, k) /\ (k \in Discovered => Advertised(k))}
       IN /\ IsApplied(t)
          /\ st' = Upd(st, r, t.state)
          /\ reg' = Upd(reg, r, reg[r] \cup W)
          /\ req' = Upd(req, r, ReqAfterStart(r, W))
          /\ SetCtl(pending \cup EntryCtls(r, Entering(r, W),
                                           EntryParks(r, "transferring", exempt[r]), 0),
                    applied)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, parked, cancelled, budget, pub, earlyOffer,
                   exempt, pass, passRows, rerun, owedEdge, zombie, raceDropped, sent,
                   ctlReordered, env, driftVars>>

BodyFinished(r) ==
    /\ up /\ Live(r) /\ Life(r) = "transferring"
    /\ LET t == Reduce(st[r], Ev("bodyAtWorking"), NoFacts)
       IN IsApplied(t) /\ st' = Upd(st, r, t.state)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, reg, req, ctlVars, budget, pub, earlyOffer,
                   exempt, pass, passRows, rerun, owedEdge, zombie, raceDropped, sent,
                   ctlReordered, env, driftVars>>

\* F3 (#474).  A forward-only transfer finishes as a user pause lands: the
\* body is captured and the paused row finalizes (reducer: bodyCaptured).  The
\* pause parked the attempt owner and left its tasks registered, and a
\* finished row has no Resume.  The publishing finalizer's admission unparks
\* it (unparkOptionalSideAssetsForFinishedBody), unless Pause All holds the
\* row; before the fix nothing did.
PausedBodyFinished(r) ==
    /\ AllowPausedFinish /\ up /\ Live(r)
    /\ Life(r) = "paused" /\ st[r].pauseCause = "user"
    /\ LET t == Reduce(st[r], Ev("bodyCaptured"), NoFacts)
       IN IsApplied(t) /\ st' = Upd(st, r, t.state)
    /\ IF FixFinishUnparks /\ ~(queuePaused /\ ~exempt[r])
          THEN SetCtl(pending \cup {Ctl(r, "attempt", "unpark", NextVer(r, "attempt"),
                                         FALSE, NoItem)}, applied)
          ELSE UNCHANGED <<pending, applied>>
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, reg, req, parked, cancelled, budget, pub,
                   earlyOffer, exempt, pass, passRows, rerun, owedEdge, zombie,
                   raceDropped, sent, ctlReordered, env, driftVars>>

\* The terminal refresh releases the attempt with
\* .preservingFinalizerAndSideCache: side-asset work carries on.
Finalized(r) ==
    /\ up /\ Live(r) /\ Life(r) = "finalizing"
    /\ LET t1 == Reduce(st[r], EvFinalize(1, "complete", "src"), NoFacts)
           t2 == Reduce(t1.state, EvPromotion("promotionCommitted", "complete"), NoFacts)
       IN IsApplied(t1) /\ IsApplied(t2) /\ st' = Upd(st, r, t2.state)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, reg, req, ctlVars, budget, pub, earlyOffer,
                   exempt, pass, passRows, rerun, owedEdge, zombie, raceDropped, sent,
                   ctlReordered, env, driftVars>>

\* Cancel the row's side-cache tasks and keep its attempt.  A rename already
\* in flight still runs into the store's confirmation.
CancelTasks(r) ==
    /\ recorded' = Upd(recorded, r, RecordedAfterCancel(r))
    /\ reg' = Upd(reg, r, {})
    /\ req' = Upd(req, r, IdleReqs)
    /\ zombie' = Upd(zombie, r, zombie[r] \cup Renaming(r))
    /\ stale' = Upd(stale, r, {})
    /\ misaddr' = Upd(misaddr, r, {})

\* A failed row is released with .preservingFinalizer: its side-cache tasks
\* are cancelled, the coordinator owners are not.
TransferFails(r) ==
    /\ up /\ Live(r) /\ Life(r) = "transferring" /\ Spend
    /\ LET t == Reduce(st[r], EvReason("transferFailed", "network"), NoFacts)
       IN IsApplied(t) /\ st' = Upd(st, r, t.state)
    /\ CancelTasks(r)
    /\ SetCtl(StripItems(pending, r), applied)
    /\ TouchPass({r})
    /\ UNCHANGED <<present, attempt, deleting, delPaths, file, queuePaused, authVars,
                   serverUp, up, parked, cancelled, budget, pub, earlyOffer, exempt,
                   pass, passRows, rerun, owedEdge, raceDropped, sent, ctlReordered,
                   seedChapters, foreign>>

\* A storage-parked row: paused by the reducer, no command to the coordinator.
StorageInterrupt(r) ==
    /\ AllowStoragePark /\ up /\ Live(r) /\ Life(r) = "transferring" /\ Spend
    /\ LET t == Reduce(st[r], EvReason("transferInterrupted", "storage"), NoFacts)
       IN IsApplied(t) /\ st' = Upd(st, r, t.state)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, reg, req, ctlVars, budget, pub, earlyOffer,
                   exempt, pass, passRows, rerun, owedEdge, zombie, raceDropped, sent,
                   ctlReordered, driftVars>>

\* releaseInFlight with the default .allCancellable mode for a row that
\* keeps its attempt: a Plex prep poller that finds no session, for one.
\* It cancels the tasks and both coordinator owners.
ReleaseKeepingRow(r) ==
    /\ AllowCancelKeepingAttempt /\ up /\ Live(r) /\ Life(r) = "admitted"
    /\ UserCtlRoom(r) /\ Spend
    /\ CancelTasks(r)
    /\ SetCtl(StripItems(pending, r)
                \cup {Ctl(r, o, "cancel", NextVer(r, o), FALSE, NoItem) : o \in Owners},
              applied)
    /\ TouchPass({r})
    /\ UNCHANGED <<present, st, attempt, deleting, delPaths, file, queuePaused, authVars,
                   serverUp, up, parked, cancelled, budget, pub, earlyOffer, exempt,
                   pass, passRows, rerun, owedEdge, raceDropped, sent, ctlReordered,
                   seedChapters, foreign>>

-----------------------------------------------------------------------------
(* The user                                                                *)

PauseCtl(r) == Ctl(r, "attempt", "park", NextVer(r, "attempt"), FALSE, NoItem)
UnparkCtl(r) == Ctl(r, "attempt", "unpark", NextVer(r, "attempt"), FALSE, NoItem)
PausedState(r) == Reduce(st[r], EvPause("user"), NoFacts).state

\* pause(record:): a finalizing row ignores it.  The side-cache tasks stay
\* registered (.preservingSideCache); the attempt owner is parked.
UserPause(r) ==
    /\ up /\ Live(r) /\ Life(r) \in Active /\ UserCtlRoom(r) /\ Spend
    /\ st' = Upd(st, r, PausedState(r))
    /\ SetCtl(pending \cup {PauseCtl(r)}, applied)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, reg, req, parked, cancelled, budget, pub,
                   earlyOffer, exempt, pass, passRows, rerun, owedEdge, zombie,
                   raceDropped, sent, ctlReordered, driftVars>>

\* pauseQueue: pauses the active rows.  A finalizing or completed row gets
\* no command.  A pass that is running starts nothing once the gate is set.
PauseAll ==
    /\ AllowPauseAll /\ up /\ ~queuePaused /\ Spend
    /\ LET hit == {r \in Rows : Live(r) /\ Life(r) \in Active}
       IN /\ \A r \in hit : UserCtlRoom(r)
          /\ st' = [r \in Rows |-> IF r \in hit THEN PausedState(r) ELSE st[r]]
          /\ SetCtl(pending \cup {PauseCtl(r) : r \in hit}, applied)
          /\ Touch(hit)
    /\ queuePaused' = TRUE
    /\ exempt' = Const(Rows, FALSE)
    /\ owedEdge' = {}
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, authVars,
                   serverUp, up, reg, req, parked, cancelled, budget, pub, earlyOffer,
                   pass, passRows, rerun, zombie, raceDropped, sent, ctlReordered, driftVars>>

\* resumeQueue: clears the gate.  Paused rows are re-admitted one by one
\* (the Resume actions below); completed rows get a repair edge
\* ("queue_resumed").  With FixResumeAllUnparks (#483) every live row that is
\* not paused is unparked; without it (before the fix) nothing is.  With
\* FixPausedHydration the repair pass first restores the saved session of
\* each backend that is not selected and is owed for side assets
\* (completedSideAssetHydrationOwed), the hydration launch skipped.
ResumeAll ==
    /\ up /\ queuePaused /\ Spend
    /\ queuePaused' = FALSE
    /\ session' = IF FixPausedHydration
                     THEN [b \in Backends |->
                             session[b] \/ (b # selected /\ creds[b] /\ OwedForSideAssets(b))]
                     ELSE session
    /\ exempt' = Const(Rows, FALSE)
    /\ IF FixResumeAllUnparks
          THEN LET hit == {r \in Rows : Live(r) /\ Life(r) # "paused"}
               IN /\ \A r \in hit : UserCtlRoom(r)
                  /\ SetCtl(pending \cup {UnparkCtl(r) : r \in hit}, applied)
          ELSE UNCHANGED <<pending, applied>>
    /\ EdgeArrives
    /\ UNCHANGED <<rowVars, file, selected, creds, serverUp, up, reg, req, parked, cancelled,
                   budget, pub, earlyOffer, promoVars, sent, ctlReordered, driftVars>>

\* retryRecordAsync continuing the same attempt (a resume blob).  It unparks
\* first, then restarts the URLSession task and offers every missing asset
\* ("transfer_resume").  The discovered kinds go through a refresh.
ResumeSameAttempt(r) ==
    /\ up /\ Live(r) /\ Life(r) \in {"paused", "failed"} /\ UserCtlRoom(r) /\ Spend
    /\ LET t == Reduce(st[r], EvRetry("resumeBlob"), NoFacts)
           isExempt == exempt[r] \/ queuePaused
           W == IF Sess(r)
                   THEN {k \in Kinds \ Discovered : Startable(r, k)}
                        \cup (IF HasDiscovery /\ "refresh" \notin reg[r]
                                 THEN {"refresh"} ELSE {})
                   ELSE {}
       IN /\ IsApplied(t)
          /\ st' = Upd(st, r, t.state)
          /\ exempt' = Upd(exempt, r, isExempt)
          /\ reg' = Upd(reg, r, reg[r] \cup W)
          /\ req' = Upd(req, r, ReqAfterStart(r, W))
          /\ sent' = Upd(sent, r, SentAfterStart(r, W))
          /\ SetCtl(pending \cup {UnparkCtl(r)}
                      \cup EntryCtls(r, Entering(r, W),
                                     EntryParks(r, t.state.lifecycle, isExempt), 1),
                    applied)
    /\ Touch({r})
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   authVars, serverUp, up, parked, cancelled, budget, pub, earlyOffer,
                   pass, passRows, rerun, owedEdge, zombie, raceDropped, ctlReordered, driftVars>>

\* The memory of a row whose attempt is replaced or deleted: the registry
\* key and both coordinator owners belong to the old attempt.  The store's
\* publication owners stay until the row or the attempt is gone for good.
ForgetRowMemory(r) ==
    /\ reg' = Upd(reg, r, {})
    /\ req' = Upd(req, r, IdleReqs)
    /\ parked' = Upd(parked, r, BothOwners(FALSE))
    /\ cancelled' = Upd(cancelled, r, BothOwners(FALSE))
    /\ SetCtl({d \in pending : d.r # r}, Upd(applied, r, BothOwners(0)))
    /\ budget' = Upd(budget, r, ZeroItems)
    /\ sent' = Upd(sent, r, ZeroItems)
    /\ pub' = Upd(pub, r, {})
    /\ earlyOffer' = Upd(earlyOffer, r, FALSE)
    /\ zombie' = Upd(zombie, r, zombie[r] \cup Renaming(r))
    /\ stale' = Upd(stale, r, {})
    /\ misaddr' = Upd(misaddr, r, {})

\* A retry that seeds a replacement attempt.  The cached bundle is fenced to
\* the old attempt: the store clears the recorded paths and retires those
\* files.  A file that was renamed but not yet recorded is not among them.
ResumeFreshAttempt(r) ==
    /\ up /\ Live(r) /\ Life(r) \in {"paused", "failed"}
    /\ attempt[r] < MaxAttempt /\ Spend
    /\ LET t == Reduce(st[r], EvRetry("freshAttempt"), NoFacts)
       IN IsApplied(t) /\ st' = Upd(st, r, t.state)
    /\ attempt' = Upd(attempt, r, attempt[r] + 1)
    /\ file' = Upd(file, r, file[r] \ recorded[r])
    /\ recorded' = Upd(recorded, r, {})
    /\ exempt' = Upd(exempt, r, exempt[r] \/ queuePaused)
    /\ ForgetRowMemory(r)
    /\ TouchPass({r})
    /\ UNCHANGED <<present, deleting, delPaths, queuePaused, authVars, serverUp, up,
                   pass, passRows, rerun, owedEdge, raceDropped, ctlReordered,
                   seedChapters, foreign>>

\* retryRecordAsync unparks before its own guards.  A resume the storage cap
\* or a missing backend then refuses leaves the row paused and unparked.
ResumeRefused(r) ==
    /\ AllowRefusedResume /\ up /\ Live(r) /\ Life(r) = "paused"
    /\ UserCtlRoom(r) /\ Spend
    /\ IF FixUnparkOnAccept THEN UNCHANGED <<pending, applied>>
                            ELSE SetCtl(pending \cup {UnparkCtl(r)}, applied)
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, req, parked,
                   cancelled, budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, driftVars>>

\* delete(record:) submits the row deletion: the store appends a durable
\* rowDeletion intent that lists the paths the row references (the recorded
\* ones and the ones a rename has published but metadata has not recorded
\* yet).  From here every store fence rejects the row's side-asset work, and
\* the manager cancels its tasks.
UserDelete(r) ==
    /\ up /\ Live(r) /\ Spend
    /\ deleting' = Upd(deleting, r, TRUE)
    /\ delPaths' = Upd(delPaths, r, recorded[r] \cup
                                    (IF FixPublicationOwners THEN pub[r] ELSE {}))
    /\ exempt' = Upd(exempt, r, FALSE)
    /\ ForgetRowMemory(r)
    /\ TouchPass({r})
    /\ owedEdge' = owedEdge \ {r}
    /\ UNCHANGED <<present, st, attempt, recorded, file, queuePaused, authVars, serverUp,
                   up, pass, passRows, rerun, raceDropped, ctlReordered, seedChapters, foreign>>

\* executeRowDeletion: the artifact worker removes the listed files and then
\* the row.  A prepared intent is replayed after a relaunch.
DeleteFinish(r) ==
    /\ up /\ present[r] /\ deleting[r]
    /\ present' = Upd(present, r, FALSE)
    /\ deleting' = Upd(deleting, r, FALSE)
    /\ delPaths' = Upd(delPaths, r, {})
    /\ st' = Upd(st, r, InitialState("admitted"))
    /\ file' = Upd(file, r, file[r] \ delPaths[r])
    /\ recorded' = Upd(recorded, r, {})
    /\ UNCHANGED <<attempt, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, driftVars>>

\* The same item is downloaded again under a new attempt.
UserAdd(r) ==
    /\ up /\ ~present[r] /\ attempt[r] < MaxAttempt /\ Spend
    /\ present' = Upd(present, r, TRUE)
    /\ attempt' = Upd(attempt, r, attempt[r] + 1)
    \* The new row is saved from the item as the server has it now.
    /\ seedChapters' = Upd(seedChapters, r, TRUE)
    /\ UNCHANGED <<st, recorded, deleting, delPaths, file, queuePaused, authVars,
                   serverUp, up, reg, req, ctlVars, budget, pub, earlyOffer, exempt,
                   passVars, promoVars, sent, ctlReordered, misaddr, foreign>>

-----------------------------------------------------------------------------
(* Passes that offer work                                                  *)

\* scheduleEarlyPosters: once per launch and attempt, also for a paused row
\* and a row waiting behind Pause All.  A missing session does not consume
\* the offer.
EarlyPoster(r) ==
    /\ up /\ Live(r) /\ Owned(r) /\ "poster" \in Kinds /\ Sess(r) /\ ~earlyOffer[r]
    /\ Life(r) \in {"admitted", "transferring", "finalizing", "paused"}
    /\ Startable(r, "poster")
    /\ earlyOffer' = Upd(earlyOffer, r, TRUE)
    /\ reg' = Upd(reg, r, reg[r] \cup {"poster"})
    /\ req' = Upd(req, r, ReqAfterStart(r, {"poster"}))
    /\ SetCtl(pending \cup EntryCtls(r, Entering(r, {"poster"}), FALSE, 0), applied)
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, parked, cancelled,
                   budget, pub, exempt, passVars, promoVars, sent, ctlReordered, env, driftVars>>

\* A foreground edge ("scene_active").  It is not a step when it would
\* change nothing.  While a pass runs it is dropped: the code keeps no note
\* of it.
Edge ==
    /\ up /\ ~queuePaused
    /\ \/ pass = "idle" /\ (EdgeUseful \/ (TrackEdges /\ Candidates # {}))
       \/ /\ pass = "running"
          /\ \/ TrackEdges /\ ~(Candidates \subseteq owedEdge)
             \/ FixPassReruns /\ ~rerun
    /\ EdgeArrives
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, promoVars, sent, ctlReordered, env, driftVars>>

\* The inventory worker returns and the pass dispatches.  A row whose
\* generation moved, that left the playable states or that is being deleted
\* is skipped; a row with no matching session starts nothing.
PassApply ==
    /\ up /\ pass = "running"
    /\ LET scanned == {r \in passRows \ passStale : Live(r) /\ Life(r) \in Playable}
           allowed == Mutation # "allCredentials" \/ \A b \in Backends : creds[b]
           W(r) == IF allowed /\ r \in scanned /\ ~queuePaused /\ Sess(r)
                   THEN RepairOffers(r) ELSE {}
       IN /\ reg' = [r \in Rows |-> reg[r] \cup W(r)]
          /\ req' = [r \in Rows |-> ReqAfterStart(r, W(r))]
          /\ sent' = [r \in Rows |-> SentAfterStart(r, W(r))]
          /\ SetCtl(pending \cup UNION {EntryCtls(r, Entering(r, W(r)),
                                                  EntryParks(r, Life(r), exempt[r]), 0)
                                        : r \in Rows},
                    applied)
          /\ rerun' = (FixPassReruns /\ (rerun \/ passRows # scanned))
          /\ owedEdge' = owedEdge \ scanned
    /\ pass' = "idle" /\ passRows' = {} /\ passStale' = {}
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, parked, cancelled,
                   budget, pub, earlyOffer, exempt, promoVars, ctlReordered, env, driftVars>>

\* The worker misses its 30 s deadline: the pass ends and starts nothing.
PassTimeout ==
    /\ AllowPassTimeout /\ up /\ pass = "running" /\ Spend
    /\ pass' = "idle" /\ passRows' = {} /\ passStale' = {}
    /\ rerun' = FixPassReruns
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, owedEdge, promoVars, sent,
                   ctlReordered, driftVars>>

\* PROPOSED (FixPassReruns): the pass that was asked for while one ran, or
\* that could not scan every row, runs again.
PassRerun ==
    /\ up /\ pass = "idle" /\ rerun
    /\ rerun' = FALSE
    /\ IF ~queuePaused /\ Candidates # {}
          THEN pass' = "running" /\ passRows' = Candidates /\ passStale' = {}
          ELSE UNCHANGED <<pass, passRows, passStale>>
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, owedEdge, promoVars, sent,
                   ctlReordered, env, driftVars>>

-----------------------------------------------------------------------------
(* The coordinator                                                         *)

\* applyDownloadControl.
Deliver(d) ==
    /\ up /\ d \in pending
    /\ LET r == d.r
           o == d.o
           fresh == IF FixB32 THEN d.ver > applied[r][o] ELSE TRUE
           \* A fetch entry reopens a cancelled owner; nothing else does.
           wasCancelled == IF fresh /\ d.registers THEN FALSE ELSE cancelled[r][o]
           acts == fresh /\ ~wasCancelled
           nowCancelled == (acts /\ d.cmd = "cancel") \/ wasCancelled
           nowParked == IF acts THEN d.cmd = "park" ELSE parked[r][o]
           afterCmd ==
               [it \in Items |->
                   IF OwnerOf(it) # o THEN req[r][it]
                   \* Parked in-flight work is cancelled and keeps its place.
                   ELSE IF acts /\ d.cmd = "park" /\ req[r][it] = "inflight" THEN "queued"
                   ELSE IF acts /\ d.cmd = "cancel" /\ req[r][it] \in {"queued", "inflight"}
                       THEN "resolved"
                   ELSE req[r][it]]
           \* The fetch that reserved this command now enters the coordinator.
           afterEntry ==
               IF d.item # NoItem /\ afterCmd[d.item] = "entering"
                  THEN [afterCmd EXCEPT ![d.item] =
                            IF nowCancelled THEN "resolved" ELSE "queued"]
                  ELSE afterCmd
       IN /\ req' = Upd(req, r, afterEntry)
          /\ parked' = Upd2(parked, r, o, nowParked)
          /\ cancelled' = Upd2(cancelled, r, o, nowCancelled)
          /\ SetCtl(pending \ {d},
                    IF fresh /\ d.ver > applied[r][o] THEN Upd2(applied, r, o, d.ver)
                                                      ELSE applied)
          /\ ctlReordered' = (ctlReordered \/ (fresh /\ d.ver < applied[r][o]))
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, budget, pub,
                   earlyOffer, exempt, passVars, promoVars, sent, env, driftVars>>

ActiveCount == Cardinality({x \in Rows \X Items : req[x[1]][x[2]] = "inflight"})

\* Payloads of the task group that are fetched, or being fetched, and not
\* yet promoted.
InWindow(r, k) ==
    {c \in GroupItems(k) : req[r][c] \in {"inflight", "ready", "checked", "renamed"}}
Windowed(it) ==
    /\ PayloadWindow > 0 /\ KindOf(it) \in Grouped /\ it # PlaylistItem
    /\ Mutation = "windowChaptersOnly" => KindOf(it) = "chapters"

\* schedule + admitEligibleWaiter: the concurrency cap, then the budget
\* charge at transport admission.
Admit(r, it) ==
    /\ up /\ req[r][it] = "queued" /\ ~parked[r][OwnerOf(it)]
    /\ ActiveCount < MaxConcurrent
    /\ Windowed(it) => Cardinality(InWindow(r, KindOf(it))) < PayloadWindow
    /\ IF budget[r][it] < MaxDispatch
          THEN /\ req' = Upd2(req, r, it, "inflight")
               /\ budget' = Upd2(budget, r, it, budget[r][it] + 1)
               /\ sent' = Upd2(sent, r, it, sent[r][it] + 1)
          ELSE /\ req' = Upd2(req, r, it, "resolved")
               /\ UNCHANGED <<budget, sent>>
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, ctlVars, pub,
                   earlyOffer, exempt, passVars, promoVars, ctlReordered, env, driftVars>>

\* The transport ends: a payload, or an error (an outage, or an asset the
\* server does not have).  Either way the dispatch stays charged.
Respond(r, it) ==
    /\ up /\ req[r][it] = "inflight"
    /\ req' = Upd2(req, r, it, IF serverUp /\ Produces(r, it) THEN "ready" ELSE "resolved")
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, ctlVars,
                   budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, driftVars>>

-----------------------------------------------------------------------------
(* Workers                                                                 *)

\* The trickplay task's tiles are all in, and whether any is usable.
TilesDone(r) == \A t \in TileItems : req[r][t] \in {"promoted", "resolved"}
AnyTile(r) == \E t \in TileItems : req[r][t] = "promoted" \/ Have(r, t)
\* The local playlist is written only after the tiles, and only with one.
Promotable(r, it) ==
    /\ it # RefreshItem /\ req[r][it] = "ready"
    /\ it = PlaylistItem => TilesDone(r) /\ AnyTile(r)

\* The ghost record of whose asset now sits at the stable path.
ForeignAfterWrite(r, it) ==
    IF KindOf(it) \in misaddr[r] THEN foreign[r] \cup {it} ELSE foreign[r] \ {it}

\* prepareSideAsset + promoteSideAsset in one step: the file reaches its
\* stable path and the store remembers the publication in memory.  The
\* store refuses a row that is gone or being deleted.
Promote(r, it) ==
    /\ ~FinePromotion /\ up /\ Promotable(r, it)
    /\ IF Live(r)
          THEN /\ file' = Upd(file, r, file[r] \cup {it})
               /\ foreign' = Upd(foreign, r, ForeignAfterWrite(r, it))
               /\ pub' = Upd(pub, r, pub[r] \cup {it})
               /\ req' = Upd2(req, r, it, "promoted")
               /\ TouchPass({r})
          ELSE /\ req' = Upd2(req, r, it, "resolved")
               /\ UNCHANGED <<file, pub, passStale, foreign>>
    /\ UNCHANGED <<rowVars, queuePaused, authVars, serverUp, up, reg, ctlVars, budget,
                   earlyOffer, exempt, pass, passRows, rerun, owedEdge, promoVars, sent,
                   ctlReordered, env, seedChapters, misaddr>>

\* promoteSideAssetStagingFile, first part: the path lease and the snapshot
\* of the row's generations.  A lease another promotion of the same path
\* holds, or a row that is gone or being deleted, ends the promotion.
PromoteCheck(r, it) ==
    /\ FinePromotion /\ up /\ Promotable(r, it)
    /\ req' = Upd2(req, r, it, IF Live(r) /\ it \notin zombie[r] THEN "checked"
                                                                 ELSE "resolved")
    /\ stale' = Upd(stale, r, stale[r] \ {it})
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, ctlVars,
                   budget, pub, earlyOffer, exempt, passVars, zombie, raceDropped, sent,
                   ctlReordered, env, driftVars>>

\* Second part: the generation check, then the rename.  Any mutation of the
\* row since the snapshot ends the promotion; the caller does not retry.
PromoteRename(r, it) ==
    /\ FinePromotion /\ up /\ req[r][it] = "checked"
    /\ IF it \in stale[r]
          THEN /\ req' = Upd2(req, r, it, "resolved")
               /\ stale' = Upd(stale, r, stale[r] \ {it})
               /\ raceDropped' = (raceDropped \/ Live(r))
               /\ UNCHANGED <<file, foreign>>
          ELSE /\ req' = Upd2(req, r, it, "renamed")
               /\ file' = Upd(file, r, file[r] \cup {it})
               /\ foreign' = Upd(foreign, r, ForeignAfterWrite(r, it))
               /\ UNCHANGED <<stale, raceDropped>>
    /\ UNCHANGED <<rowVars, queuePaused, authVars, serverUp, up, reg, ctlVars, budget,
                   pub, earlyOffer, exempt, passVars, zombie, sent, ctlReordered, env,
                   seedChapters, misaddr>>

\* The paths a row still references: recorded, published in memory, or
\* listed by its pending deletion.
Referenced(r) == recorded[r] \cup pub[r] \cup delPaths[r]

\* Third part, under the lock: the row must still be the snapshot's, with no
\* other promotion confirmed in between.  Otherwise the file is removed,
\* unless some row references the path.
PromoteConfirm(r, it) ==
    /\ FinePromotion /\ up /\ req[r][it] = "renamed"
    /\ IF Live(r) /\ it \notin stale[r]
          THEN /\ pub' = Upd(pub, r, pub[r] \cup {it})
               /\ req' = Upd2(req, r, it, "promoted")
               \* The confirmation advances both generations.
               /\ stale' = Upd(stale, r, {x \in AssetItems \ {it} :
                                             req[r][x] \in {"checked", "renamed"}})
               /\ TouchPass({r})
               /\ UNCHANGED <<file, raceDropped>>
          ELSE /\ req' = Upd2(req, r, it, "resolved")
               /\ file' = Upd(file, r, IF it \in Referenced(r) THEN file[r]
                                                               ELSE file[r] \ {it})
               /\ stale' = Upd(stale, r, stale[r] \ {it})
               /\ raceDropped' = (raceDropped \/ Live(r))
               /\ UNCHANGED <<pub, passStale>>
    /\ UNCHANGED <<rowVars, queuePaused, authVars, serverUp, up, reg, ctlVars, budget,
                   earlyOffer, exempt, pass, passRows, rerun, owedEdge, zombie, sent,
                   ctlReordered, env, driftVars>>

\* The confirmation of a rename whose task was cancelled, or whose attempt
\* was replaced or deleted: the store finds no owner and removes the file,
\* unless a row references the path.
ZombieConfirm(r, it) ==
    /\ up /\ it \in zombie[r]
    /\ zombie' = Upd(zombie, r, zombie[r] \ {it})
    /\ file' = Upd(file, r, IF it \in Referenced(r) \/ Mutation = "confirmUnfenced"
                               THEN file[r] ELSE file[r] \ {it})
    /\ UNCHANGED <<rowVars, queuePaused, authVars, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, passVars, stale, raceDropped, sent,
                   ctlReordered, env, driftVars>>

\* The subtitle task fetches its streams one after the other; each is a new
\* fetch entry.
LoopNext(r, i) ==
    /\ up /\ "subs" \in Kinds /\ "subs" \in reg[r] /\ i \in 1..NSubs
    /\ req[r][<<"subs", i>>] = "idle"
    /\ \A j \in 1..(i - 1) : req[r][<<"subs", j>>] \in {"promoted", "resolved"}
    /\ req' = Upd2(req, r, <<"subs", i>>, "entering")
    /\ SetCtl(pending \cup EntryCtls(r, {<<"subs", i>>},
                                     EntryParks(r, Life(r), exempt[r]), 0),
              applied)
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, parked,
                   cancelled, budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, driftVars>>

\* The trickplay playlist is parsed: every tile the row does not already
\* own enters its fetch at once (a task group).
TilesEnter(r) ==
    /\ up /\ "tiles" \in Kinds /\ "tiles" \in reg[r]
    /\ req[r][PlaylistItem] = "ready"
    /\ \A t \in TileItems : req[r][t] = "idle"
    /\ LET fetch == {t \in TileItems : ~Have(r, t)}
       IN /\ req' = Upd(req, r, [it \in Items |->
                                    IF it \in fetch THEN "entering"
                                    ELSE IF it \in TileItems THEN "resolved"
                                    ELSE req[r][it]])
          /\ SetCtl(pending \cup EntryCtls(r, fetch, EntryParks(r, Life(r), exempt[r]), 0),
                    applied)
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, parked,
                   cancelled, budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, driftVars>>

\* No tile was cached or reused: the task ends without a local playlist.
PlaylistDrop(r) ==
    /\ up /\ "tiles" \in Kinds /\ "tiles" \in reg[r]
    /\ req[r][PlaylistItem] = "ready" /\ TilesDone(r) /\ ~AnyTile(r)
    /\ req' = Upd2(req, r, PlaylistItem, "resolved")
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, reg, ctlVars,
                   budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, driftVars>>

\* The task has nothing left to do.
TaskDone(r, k) ==
    IF k = "tiles"
       THEN /\ req[r][PlaylistItem] \in {"promoted", "resolved"}
            /\ \A t \in TileItems : req[r][t] \in {"idle", "promoted", "resolved"}
       ELSE \A it \in ItemsOf(k) : req[r][it] \in {"promoted", "resolved"}

\* The task's one metadata update, and the end of its registry entry.  The
\* store refuses the update for a row that is gone or being deleted.
TaskFinish(r, k) ==
    /\ up /\ k \in Kinds /\ k \in reg[r] /\ TaskDone(r, k)
    /\ LET adds == {it \in ItemsOf(k) : RecordsWhenDone(r, it)}
       IN IF Live(r) /\ adds # {}
             THEN recorded' = Upd(recorded, r, recorded[r] \cup adds) /\ Touch({r})
             ELSE UNCHANGED <<recorded, passStale, stale>>
    /\ reg' = Upd(reg, r, reg[r] \ {k})
    /\ req' = Upd(req, r, [it \in Items |-> IF KindOf(it) = k THEN "idle" ELSE req[r][it]])
    /\ misaddr' = Upd(misaddr, r, misaddr[r] \ {k})
    /\ UNCHANGED <<present, st, attempt, deleting, delPaths, file, queuePaused, authVars,
                   serverUp, up, ctlVars, budget, pub, earlyOffer, exempt, pass, passRows,
                   rerun, owedEdge, zombie, raceDropped, sent, ctlReordered, env,
                   seedChapters, foreign>>

\* The refresh ends.  With the current item it starts the discovered kinds
\* the part it looks at advertises, unless the row is failed or paused by
\* then.  With FixSourceInventory it also saves the chapter thumbnails the
\* row was saved without, and fetches them (#504).
RefreshDone(r) ==
    /\ up /\ Live(r) /\ "refresh" \in reg[r]
    /\ req[r][RefreshItem] \in {"ready", "resolved"}
    /\ LET ok == req[r][RefreshItem] = "ready" /\ Life(r) \notin {"failed", "paused"}
           learns == /\ ok /\ "chapters" \in Kinds \cap ServerHas /\ ~seedChapters[r]
                     /\ RefreshLearns("chapters")
           D == IF ok /\ Mutation # "noDiscovery"
                   THEN {k \in Kinds \cap Discovered : Startable(r, k) /\ RepairAdvertised(k)}
                   ELSE {}
           W == D \cup (IF learns /\ "chapters" \notin reg[r] /\ Missing(r, "chapters") # {}
                           THEN {"chapters"} ELSE {})
           started == [ReqAfterStart(r, W) EXCEPT ![RefreshItem] = "idle"]
       IN /\ seedChapters' = IF learns THEN Upd(seedChapters, r, TRUE) ELSE seedChapters
          /\ misaddr' = Upd(misaddr, r, misaddr[r] \cup (IF RepairHitsOther THEN D ELSE {}))
          /\ reg' = Upd(reg, r, (reg[r] \ {"refresh"}) \cup W)
          /\ req' = Upd(req, r, started)
          /\ SetCtl(pending \cup EntryCtls(r, Entering(r, W),
                                           EntryParks(r, Life(r), exempt[r]), 0),
                    applied)
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, serverUp, up, parked, cancelled,
                   budget, pub, earlyOffer, exempt, passVars, promoVars, sent,
                   ctlReordered, env, foreign>>

-----------------------------------------------------------------------------
(* The server, the sessions and the process                                *)

ServerDown ==
    /\ AllowServerOutage /\ serverUp /\ Spend /\ serverUp' = FALSE
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, up, reg, req, ctlVars, budget,
                   pub, earlyOffer, exempt, passVars, promoVars, sent, ctlReordered, driftVars>>

ServerUp ==
    /\ ~serverUp /\ Spend /\ serverUp' = TRUE
    /\ UNCHANGED <<rowVars, file, queuePaused, authVars, up, reg, req, ctlVars, budget,
                   pub, earlyOffer, exempt, passVars, promoVars, sent, ctlReordered, driftVars>>

\* Sign-out of one backend, or sign-in to it as another user or on another
\* server: the rows' own session is gone, in memory and in the keychain.
\* pauseDownloadsForBackendSignOut pauses the active rows first.
SessionLost(b) ==
    /\ AllowSessionLoss /\ up /\ creds[b] /\ Spend
    /\ creds' = Upd(creds, b, FALSE)
    /\ session' = Upd(session, b, FALSE)
    /\ LET hit == {r \in Rows : BackendOf(r) = b /\ Live(r) /\ Life(r) \in Active}
       IN /\ \A r \in hit : UserCtlRoom(r)
          /\ st' = [r \in Rows |-> IF r \in hit THEN PausedState(r) ELSE st[r]]
          /\ SetCtl(pending \cup {PauseCtl(r) : r \in hit}, applied)
          /\ Touch(hit)
    /\ UNCHANGED <<present, attempt, recorded, deleting, delPaths, file, queuePaused,
                   selected, serverUp, up, reg, req, parked, cancelled, budget, pub,
                   earlyOffer, exempt, pass, passRows, rerun, owedEdge, zombie,
                   raceDropped, sent, ctlReordered, driftVars>>

\* The user signs back in to the rows' own server and user.  The backend
\* becomes the selected one, and browse-ready fires a repair edge.
SessionBack(b) ==
    /\ up /\ ~creds[b] /\ Spend
    /\ creds' = Upd(creds, b, TRUE)
    /\ session' = Upd(session, b, TRUE)
    /\ selected' = b
    /\ IF queuePaused THEN UNCHANGED passVars ELSE EdgeArrives
    /\ UNCHANGED <<rowVars, file, queuePaused, serverUp, up, reg, req, ctlVars, budget,
                   pub, earlyOffer, exempt, promoVars, sent, ctlReordered, driftVars>>

\* The user selects the other backend: its saved session is restored, and
\* the switch fires a repair edge ("backend_switched").
SwitchBackend(b) ==
    /\ AllowBackendSwitch /\ up /\ b # selected /\ creds[b] /\ Spend
    /\ selected' = b
    /\ session' = Upd(session, b, TRUE)
    /\ IF queuePaused THEN UNCHANGED passVars ELSE EdgeArrives
    /\ UNCHANGED <<rowVars, file, queuePaused, creds, serverUp, up, reg, req, ctlVars,
                   budget, pub, earlyOffer, exempt, promoVars, sent, ctlReordered, driftVars>>

\* Process death: every in-memory variable returns to its Init value.
ProcessEnds ==
    /\ up' = FALSE
    /\ session' = Const(Backends, FALSE)
    /\ reg' = Const(Rows, {})
    /\ req' = Const(Rows, IdleReqs)
    /\ parked' = Const(Rows, BothOwners(FALSE))
    /\ cancelled' = Const(Rows, BothOwners(FALSE))
    /\ applied' = Const(Rows, BothOwners(0))
    /\ pending' = {}
    /\ budget' = Const(Rows, ZeroItems)
    /\ pub' = Const(Rows, {})
    /\ earlyOffer' = Const(Rows, FALSE)
    /\ exempt' = Const(Rows, FALSE)
    /\ pass' = "idle" /\ passRows' = {} /\ passStale' = {} /\ rerun' = FALSE
    /\ stale' = Const(Rows, {})
    /\ zombie' = Const(Rows, {})
    /\ sent' = Const(Rows, ZeroItems)
    /\ owedEdge' = {}
    /\ misaddr' = Const(Rows, {})
    /\ UNCHANGED <<rowVars, file, queuePaused, selected, creds, serverUp, ctlReordered,
                   raceDropped, seedChapters, foreign>>

Crash == AllowCrash /\ up /\ Spend /\ ProcessEnds

\* runLaunchDownloadRecovery restores the selected backend, then hydrates
\* the other backends that own active work (pending server cleanup is
\* DownloadsCleanup's) and those owed for side assets, then fires the
\* launch repair edge.  With FixPausedHydration a backend owed for side
\* assets alone is not hydrated while Pause All holds the queue: the launch
\* pass dispatches nothing then, and Resume All hydrates it.
HydratedAtLaunch(b) ==
    /\ creds[b]
    /\ \/ b = selected
       \/ \E r \in Rows : BackendOf(r) = b /\ Live(r) /\ Life(r) \in ActiveWork
       \/ /\ ~(FixPausedHydration /\ queuePaused)
          /\ OwedForSideAssets(b)

Relaunch ==
    /\ ~up /\ up' = TRUE
    /\ session' = [b \in Backends |-> HydratedAtLaunch(b)]
    /\ IF queuePaused THEN UNCHANGED passVars ELSE EdgeArrives
    /\ UNCHANGED <<rowVars, file, queuePaused, selected, creds, serverUp, reg, req,
                   ctlVars, budget, pub, earlyOffer, exempt, promoVars, sent,
                   ctlReordered, env, driftVars>>

-----------------------------------------------------------------------------
EnvironmentNext ==
    \/ PauseAll \/ ResumeAll \/ ServerDown \/ ServerUp \/ Crash \/ PassTimeout
    \/ \E b \in Backends : SessionLost(b) \/ SessionBack(b) \/ SwitchBackend(b)
    \/ \E r \in Rows :
          \/ UserPause(r) \/ ResumeSameAttempt(r) \/ ResumeFreshAttempt(r)
          \/ ResumeRefused(r) \/ UserDelete(r) \/ UserAdd(r)
          \/ TransferFails(r) \/ StorageInterrupt(r) \/ ReleaseKeepingRow(r)

TransferNext ==
    \E r \in Rows : StartTransfer(r) \/ BodyFinished(r) \/ PausedBodyFinished(r) \/ Finalized(r)
DeliverNext == \E d \in pending : Deliver(d)
AdmitNext == \E r \in Rows, it \in Items : Admit(r, it)
RespondNext == \E r \in Rows, it \in Items : Respond(r, it)
\* One asset's promotion, and one task's own steps.
PromotionStep(r, it) ==
    \/ Promote(r, it) \/ PromoteCheck(r, it) \/ PromoteRename(r, it)
    \/ PromoteConfirm(r, it) \/ ZombieConfirm(r, it)
TaskStep(r, w) ==
    \/ w \in Kinds /\ TaskFinish(r, w)
    \/ w = "subs" /\ \E i \in 1..NSubs : LoopNext(r, i)
    \/ w = "tiles" /\ (TilesEnter(r) \/ PlaylistDrop(r))
    \/ w = "refresh" /\ RefreshDone(r)
WorkerNext ==
    \E r \in Rows :
        \/ \E it \in AssetItems : PromotionStep(r, it)
        \/ \E w \in WorkKinds : TaskStep(r, w)
PassNext == PassApply \/ PassRerun
DeleteNext == \E r \in Rows : DeleteFinish(r)
EarlyPosterNext == \E r \in Rows : EarlyPoster(r)

\* Everything the app does without a new event from outside.
SystemNext ==
    \/ TransferNext \/ DeliverNext \/ AdmitNext \/ RespondNext \/ WorkerNext
    \/ PassNext \/ DeleteNext \/ EarlyPosterNext

\* The app is terminated while it has nothing left to do, as the system
\* does to a suspended app.  A death in the middle of work is Crash.
Quit == AllowQuit /\ up /\ ~ENABLED SystemNext /\ ProcessEnds /\ UNCHANGED env

Next == EnvironmentNext \/ Relaunch \/ Quit \/ Edge \/ SystemNext

Spec == Init /\ [][Next]_vars

\* Fairness for the liveness checks.  The transfer, the coordinator, the
\* server, every task and every promotion, the pass and the deletion worker
\* keep going, and a dead process is relaunched.  Tasks are fair one by one:
\* a task that keeps restarting (S1's poster) must not stand in for another
\* task's progress.  The environment is not fair and is bounded by
\* EnvBudget.
SystemFair ==
    /\ WF_vars(Relaunch)
    /\ WF_vars(TransferNext)
    /\ WF_vars(DeliverNext)
    /\ WF_vars(AdmitNext)
    /\ WF_vars(RespondNext)
    /\ \A r \in Rows :
          /\ \A it \in AssetItems : WF_vars(PromotionStep(r, it))
          /\ \A w \in WorkKinds : WF_vars(TaskStep(r, w))
    /\ WF_vars(PassNext)
    /\ WF_vars(DeleteNext)
    /\ WF_vars(EarlyPosterNext)

\* For CachedThisLaunch: the app stays alive and repair edges keep coming.
FairSpec == Spec /\ SystemFair /\ WF_vars(Edge)

\* Already complete on disk, with no cached assets. One launch edge,
\* no future quit or refresh edge, and at most EnvBudget timeouts.
LaunchSpec ==
    /\ InitialRows(TRUE)
    /\ [][Relaunch \/ SystemNext \/ PassTimeout]_vars
    /\ SystemFair

\* For NeverForgotten: no edge is assumed beyond the one each launch fires,
\* and launches keep coming (configs set AllowQuit).
DurableFairSpec == Spec /\ SystemFair /\ SF_vars(Quit)

-----------------------------------------------------------------------------
(* Properties                                                              *)

TypeOK ==
    /\ present \in [Rows -> BOOLEAN]
    /\ \A r \in Rows : st[r].lifecycle \in Lifecycles /\ st[r].pauseCause \in PauseCauses
    /\ attempt \in [Rows -> 0..MaxAttempt]
    /\ recorded \in [Rows -> SUBSET AssetItems]
    /\ deleting \in [Rows -> BOOLEAN]
    /\ delPaths \in [Rows -> SUBSET AssetItems]
    /\ file \in [Rows -> SUBSET AssetItems]
    /\ queuePaused \in BOOLEAN /\ serverUp \in BOOLEAN /\ up \in BOOLEAN
    /\ selected \in Backends
    /\ creds \in [Backends -> BOOLEAN] /\ session \in [Backends -> BOOLEAN]
    /\ reg \in [Rows -> SUBSET WorkKinds]
    /\ req \in [Rows -> [Items -> ReqStates]]
    /\ parked \in [Rows -> [Owners -> BOOLEAN]]
    /\ cancelled \in [Rows -> [Owners -> BOOLEAN]]
    /\ \A r \in Rows, o \in Owners : applied[r][o] \in Nat
    /\ \A d \in pending :
          /\ d.r \in Rows /\ d.o \in Owners /\ d.cmd \in {"park", "unpark", "cancel"}
          /\ d.ver \in Nat /\ d.registers \in BOOLEAN /\ d.item \in Items \cup {NoItem}
    /\ budget \in [Rows -> [Items -> 0..MaxDispatch]]
    /\ pub \in [Rows -> SUBSET AssetItems]
    /\ earlyOffer \in [Rows -> BOOLEAN]
    /\ exempt \in [Rows -> BOOLEAN]
    /\ pass \in {"idle", "running"}
    /\ passRows \subseteq Rows /\ passStale \subseteq passRows
    /\ rerun \in BOOLEAN
    /\ stale \in [Rows -> SUBSET AssetItems]
    /\ zombie \in [Rows -> SUBSET AssetItems]
    /\ sent \in [Rows -> [Items -> 0..(MaxDispatch + 1)]]
    /\ ctlReordered \in BOOLEAN
    /\ env \in 0..EnvBudget
    /\ owedEdge \subseteq Rows
    /\ raceDropped \in BOOLEAN
    /\ seedChapters \in [Rows -> BOOLEAN]
    /\ misaddr \in [Rows -> SUBSET Discovered]
    /\ foreign \in [Rows -> SUBSET AssetItems]

\* A request that is not idle belongs to a registered task, a row that does
\* not exist or is being deleted has no work, and a pass that is not running
\* holds no rows.
WorkIsRegistered ==
    /\ \A r \in Rows :
          /\ \A it \in Items : req[r][it] # "idle" => KindOf(it) \in reg[r]
          /\ ~Live(r) => reg[r] = {}
    /\ pass = "idle" => passRows = {}

\* B25.  Every side-asset request, the source-metadata refresh included, is
\* inside the coordinator's concurrency cap and the per-launch budget.
RepairWithinRateLimit ==
    /\ ActiveCount <= MaxConcurrent
    /\ \A r \in Rows, it \in Items : sent[r][it] <= MaxDispatch

\* B32.  No park, unpark or cancel takes effect after a later-requested one.
ControlsApplyInRequestOrder == ~ctlReordered

\* Once every command for a user-paused row has landed, none of its parked
\* payloads is on the network.  The poster is exempt by design.
PausedRowNotFetching ==
    \A r \in Rows :
        (/\ Live(r) /\ Life(r) = "paused" /\ st[r].pauseCause = "user"
         /\ \A d \in pending : ~(d.r = r /\ d.o = "attempt"))
        => \A it \in Items : OwnerOf(it) = "attempt" => req[r][it] # "inflight"

\* Delete leaves no side-asset file behind, once every rename that was in
\* flight has met the store's fence.
NoOrphanAfterDelete == \A r \in Rows : (~present[r] /\ zombie[r] = {}) => file[r] = {}

\* #394.  The payloads of one task group (chapter images, trickplay tiles)
\* that wait in memory for the serial preparation are bounded.
PayloadsBounded ==
    \A r \in Rows, k \in Kinds \cap Grouped :
        Cardinality({c \in GroupItems(k) : req[r][c] = "ready"}) <= PayloadLimit

\* S5.  Every repair edge is followed by a pass that scans the row as it is
\* after the edge, or by a note to run one.
NoEdgeLost == (up /\ pass = "idle" /\ ~rerun) => owedEdge = {}
\* The busy case on its own: a row an edge arrived for is one the running
\* pass observed, unless a rerun is noted.
NoEdgeOutsidePass == (up /\ pass = "running" /\ ~rerun) => owedEdge \subseteq passRows

\* S7.  A cached BIF is the index of the part that was downloaded.
CachedBifIsForChosenPart == \A r \in Rows : <<"bif", 1>> \in file[r] => AsksChosenPart

\* #503, asset identity.  No file at a stable path holds an asset of a part
\* other than the one the row downloaded.  A recorded path and a present
\* file are not enough: the code cannot tell whose asset it is.
CachedAssetIsForDownloadedPart == \A r \in Rows : foreign[r] \cap file[r] = {}

\* #504, source inventory.  Every asset the server holds for a playable row
\* that the code does not discover from the server is in the inventory
\* derived from the saved row, or a fresh launch's refresh adds it there.
ServedAssetInInventory ==
    \A r \in Rows :
        (Live(r) /\ Owned(r) /\ Life(r) \in Playable)
        => \A k \in (Kinds \cap ServerHas) \ Discovered :
              \/ InInventory(r, k)
              \/ "refresh" \in OffersWith(r, ZeroItems, {}) /\ RefreshLearns(k)

\* S8.  No promotion of a live row is thrown away because another mutation
\* of the same row came between its snapshot and its confirmation.
PromotionNotLostToRace == ~raceDropped

\* The durable record of a missing asset.  It is read from durable state
\* alone: the row has an attempt ID, the inventory of a fresh launch (an
\* empty budget, an empty registry) offers the work that fetches the asset,
\* and that fetch asks for the resource that holds it.
\* A kind missing from the saved inventory can only come back through a
\* refresh that learns it (#504); a discovered kind is reached only when
\* the repair asks the downloaded part (#495, #503).
OfferFor(r, it) ==
    IF KindOf(it) \in Discovered \/ ~InInventory(r, KindOf(it)) THEN "refresh" ELSE KindOf(it)
RetryReaches(r, it) ==
    /\ KindOf(it) = "bif" => AsksChosenPart
    /\ KindOf(it) \in Discovered => IdentifiablePart /\ ~RepairHitsOther
    /\ ~InInventory(r, KindOf(it)) => RefreshLearns(KindOf(it))
DurablyOwed(r, it) ==
    /\ Owned(r)
    /\ OfferFor(r, it) \in OffersWith(r, ZeroItems, {})
    /\ RetryReaches(r, it)

PlayableRows(S) == {r \in S : Live(r) /\ Life(r) \in Playable}
OwnedRows == {r \in Rows : Owned(r)}

\* Every addressable asset for a playable row is cached, or durably owed.
MissingIsDurablyOwnedIn(S) ==
    \A r \in PlayableRows(S), it \in AssetItems :
        Repairable(it) => Correct(r, it) \/ DurablyOwed(r, it)
MissingIsDurablyOwed == MissingIsDurablyOwnedIn(OwnedRows)
MissingIsDurablyOwedAnyRow == MissingIsDurablyOwnedIn(Rows)

\* Observe the handoff after successful metadata discovery, independently
\* of the offer and per-resource transport budget. For each advertised kind
\* require a new worker and a fetch entry, or no worker for an unknown part.
DiscoveryDispatch ==
    [][\A r \in Candidates :
          (/\ HasDiscovery /\ RefreshDone(r) /\ req[r][RefreshItem] = "ready") =>
          \A k \in Kinds \cap Discovered :
            (k \notin reg[r] /\ Missing(r, k) # {}) =>
            IF IdentifiablePart /\ k \in ServerHas
            THEN /\ k \in reg'[r]
                 /\ \E it \in Missing(r, k) : req'[r][it] = "entering"
            ELSE k \notin reg'[r]]_vars

\* Missing credentials on a different backend cannot excuse this row.
\* The launch checks use saved credentials so a missed hydration cannot
\* discharge the obligation. Repeated-edge checks require a live session.
Cached(r) == \A it \in AssetItems : Repairable(it) => Correct(r, it)
Quiet(r) == r \in Candidates /\ serverUp /\ ~queuePaused /\ creds[BackendOf(r)]
Calm(r) == up /\ Quiet(r) /\ Sess(r)

\* DurableFairSpec allows repeated launches. LaunchSpec only permits one.
NeverForgotten == \A r \in Rows : Quiet(r) ~> (Cached(r) \/ ~Quiet(r))

\* #494 review: a launch under Pause All restores only the sessions it needs
\* for something other than side assets (the selected backend, a backend
\* with active work).  Restoring an inactive session runs network
\* discovery, and the launch pass dispatches nothing while the queue is
\* paused.  An action property: checked on the Relaunch step.
PausedLaunchHydratesNoSideAssetBackend ==
    [][(~up /\ up' /\ queuePaused) =>
         \A b \in Backends : session'[b] =>
             \/ b = selected
             \/ \E r \in Rows : BackendOf(r) = b /\ Live(r) /\ Life(r) \in ActiveWork]_vars

\* The stronger reading, checked under FairSpec: an asset the server holds
\* is cached without a relaunch, as long as repair edges keep coming.
CachedThisLaunch == \A r \in Rows : Calm(r) ~> (Cached(r) \/ ~Calm(r))
=============================================================================
