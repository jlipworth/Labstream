----------------------- MODULE DownloadsRangeRestart -----------------------
\* MODELS: Labstream/Capabilities/Downloads/Core/BackgroundDownloadSession.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/StaticRangeTransferConfiguration.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/StaticRangeTrainIntegrityPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/StaticRangeSupportPolicies.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/StaticRangeContinuationPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadLiveRangeProgressPolicy.swift
\* MODELS: PMSKit/Sources/PMSKit/Downloads/OfflineDownloadAggregateStats.swift
EXTENDS Naturals

\* One active attempt. Two owned, closed requests issued concurrently
\* before a validator is pinned. The head always arrives first, pins
\* its validator and appends. The tail's validator may differ. A restart
\* reuses the request, deletes the partial and advances the train epoch,
\* without leaving .downloading. No relaunch, retry tap or transport loss.
\* Stop at the decision to finalize or fail, before the reducer handoff.
CONSTANTS Source, Limit, AllowLateSample,
          FixR5,        \* retain restart cost on replay
          FixR6,        \* reset and reject old progress by epoch
          ClearOnly     \* mutant: reset without fencing the callback
ASSUME /\ Source \in {"stable", "once", "changing"}
       /\ Limit \in Nat \ {0}
       /\ {AllowLateSample, FixR5, FixR6, ClearOnly} \subseteq BOOLEAN

VARIABLES phase, durable,     \* waiting for bytes, IO or terminal
          discards, charges,  \* prefixes discarded, session restart budget
          pending, stale,     \* one representative MainActor hop
          live, dirty, shown  \* manager watermark and published total
vars == <<phase, durable, discards, charges, pending, stale, live, dirty, shown>>

Init ==
    /\ phase = "waiting" /\ durable = 0
    /\ discards = 0 /\ charges = 0
    /\ pending = 0 /\ stale = FALSE /\ live = 0 /\ dirty = FALSE /\ shown = 0

Active == phase \in {"waiting", "io"}
\* Model two bytes per segment. The delegate clamps optimistic
\* progress to expectedBytes - 1 until all four bytes are durable.
DurableBytes == durable * 2
CurrentBytes == DurableBytes + (IF phase = "io" THEN 2 ELSE 0)
DelegateSample == IF durable = 0 THEN 2 ELSE 3
Mismatch == durable = 1 /\ (Source = "changing" \/ (Source = "once" /\ discards = 0))

\* A final didWriteData sample for a segment can cross the IO hop.
\* Later callbacks need not be sampled while the selected one is pending.
Receive ==
    /\ phase = "waiting" /\ phase' = "io"
    /\ pending' = IF pending = 0 THEN DelegateSample ELSE pending
    /\ UNCHANGED <<durable, discards, charges, stale, live, dirty, shown>>

Apply ==
    /\ phase = "io" /\ (AllowLateSample \/ pending = 0)
    /\ IF Mismatch THEN
          /\ phase' = IF charges = Limit THEN "exhausted" ELSE "waiting"
          /\ charges' = charges + 1 /\ durable' = 0
          /\ discards' = IF discards > Limit THEN discards ELSE discards + 1
          /\ stale' = (pending # 0)
          /\ live' = IF FixR6 \/ ClearOnly THEN 0 ELSE live
       ELSE
          /\ phase' = IF durable = 1 THEN "assembled" ELSE "waiting"
          /\ durable' = durable + 1
          \* Appending a prefix clears transport retries. Only the historical
          \* behavior also restores the allowance for changing resources.
          /\ charges' = IF FixR5 THEN charges ELSE 0
          /\ UNCHANGED <<discards, stale, live>>
    /\ dirty' = TRUE /\ UNCHANGED <<pending, shown>>

\* The callback carries its original attempt and train epoch. Clearing the
\* watermark alone lets a callback from the prior train raise it again.
Deliver ==
    /\ pending # 0 /\ pending' = 0 /\ stale' = FALSE
    /\ live' = IF stale /\ FixR6 THEN live
               ELSE IF pending > live THEN pending ELSE live
    /\ dirty' = TRUE /\ UNCHANGED <<phase, durable, discards, charges, shown>>

Refresh ==
    /\ dirty /\ dirty' = FALSE
    /\ shown' = IF Active /\ live > DurableBytes THEN live ELSE DurableBytes
    /\ UNCHANGED <<phase, durable, discards, charges, pending, stale, live>>

Advance == Receive \/ Apply
Next == Advance \/ Deliver \/ Refresh
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance) /\ WF_vars(Deliver) /\ WF_vars(Refresh)

TypeOK ==
    /\ phase \in {"waiting", "io", "assembled", "exhausted"}
    /\ durable \in 0..2 /\ charges \in 0..(Limit + 1)
    /\ discards \in 0..(Limit + 1)
    /\ {stale, dirty} \subseteq BOOLEAN
    /\ {pending, live} \subseteq 0..3 /\ shown \in 0..4
    /\ stale => pending > 0

\* Only compare after publication. An earlier snapshot can legitimately
\* survive until the manager refreshes. Durable bytes are always included.
PublishedFromCurrentTrain == ~dirty => (DurableBytes <= shown /\ shown <= CurrentBytes)
ExhaustionOnly == phase = "exhausted" => (Source = "changing" /\ discards = Limit + 1)
AttemptSettles == <>~Active
=============================================================================
