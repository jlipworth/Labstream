---------------------------- MODULE DownloadsQueue ---------------------------
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadLifecycle.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/OfflineLibrarySnapshotBuilder.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadQueueToolbarPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadRowStatusCaptionPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadRowPresentation.swift
EXTENDS DownloadsBase

\* DownloadLifecycle.derivedStatus. Finalization still counts as downloading
\* in the snapshot, although the row no longer offers a Pause button.
StatusOf(L) ==
    CASE L \in {"planned", "admitted"} -> "queued"
      [] L = "serverPrep" -> "preparing"
      [] L \in {"transferring", "finalizing"} -> "downloading"
      [] OTHER -> L

\* A paused first start keeps its seasonPlanned route without requesting a slot.
WaitingIn(s) ==
    \/ s.lifecycle = "planned"
    \/ s.lifecycle \in {"paused", "failed"} /\ s.admissionIntent = "retryRequested"

WaitingCaption(s, paused, exempt) ==
    IF ~WaitingIn(s) THEN "none"
    ELSE IF paused /\ ~exempt THEN "held" ELSE "slot"

\* OfflineLibrarySnapshotBuilder overrides storage status before calling
\* DownloadQueueToolbarPolicy. The toolbar doesn't see per-row exemptions.
ToolbarStatus(s, paused, retrying) ==
    IF retrying THEN "queued"
    ELSE IF WaitingIn(s) THEN (IF paused THEN "paused" ELSE "queued")
    ELSE StatusOf(s.lifecycle)

QueueAction(statuses, paused) ==
    IF statuses \cap {"queued", "preparing", "downloading"} # {} THEN "pauseQueue"
    ELSE IF paused \/ statuses \cap {"paused", "failed"} # {} THEN "resumeQueue"
    ELSE "none"

TransferFinalizing(L, done) == L = "finalizing" \/ (L = "transferring" /\ done)

\* Actions in display order. A retry overlay suppresses all but Delete.
RowActions(s, paused, exempt, retrying, done) ==
    LET L == s.lifecycle IN
    IF retrying THEN <<"delete">>
    ELSE IF WaitingIn(s) THEN
        <<IF WaitingCaption(s, paused, exempt) = "held" THEN "resume" ELSE "pause", "delete">>
    ELSE IF TransferFinalizing(L, done) THEN <<"delete">>
    ELSE IF L \in Playable THEN <<"play", "delete">>
    ELSE IF L = "paused" THEN <<"resume", "delete">>
    ELSE IF L = "failed" THEN <<"retry", "delete">>
    ELSE <<"pause", "delete">>
=============================================================================
