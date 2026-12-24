------------------------ MODULE DownloadsStatusPhase ------------------------
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadRowStatusCaptionPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadProgressDisplay.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadJobSnapshot.swift
EXTENDS DownloadsQueue

\* DownloadRowStatusCaptionPolicy.phase without associated values.
\* The speed model supplies no live prep evidence. The presentation check
\* also covers the server-prep mode, queue title and live poller overlays.
PhaseOf(L, zero, done, active, mode, backend, prep, progress, titled) ==
    IF L \in {"failed", "paused"} THEN L
    ELSE IF L \in Playable THEN "complete"
    ELSE IF TransferFinalizing(L, done) THEN "transferFinalizing"
    ELSE IF ~zero THEN (IF active THEN "activeTransfer" ELSE "inactiveTransfer")
    ELSE IF active /\ mode = "staticByteRange" THEN "activeStaticZeroByteTransfer"
    ELSE IF ~active /\ ~backend THEN "waitingForBackend"
    ELSE IF prep = "ready" THEN "serverPrepReady"
    ELSE IF prep = "finalizing" \/ progress = "done" THEN "serverPrepFinalizing"
    ELSE IF progress = "partial" THEN "serverPrepProgressing"
    ELSE IF prep = "queued" \/ mode = "serverPrepThenStatic" THEN "serverPrepQueued"
    ELSE IF active THEN "activeServerPrep"
    ELSE IF titled THEN "serverPrepQueued"
    ELSE "queued"

\* DownloadJobPhase.isActiveWork
ActiveWorkPhases ==
    {"transferFinalizing", "activeStaticZeroByteTransfer", "activeServerPrep",
     "serverPrepFinalizing", "serverPrepProgressing", "serverPrepQueued", "serverPrepReady",
     "queued", "activeTransfer"}
=============================================================================
