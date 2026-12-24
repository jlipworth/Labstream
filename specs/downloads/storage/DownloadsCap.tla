--------------------------- MODULE DownloadsCap -----------------------------
\* MODELS: PMSKit/Sources/PMSKit/Downloads/DownloadStorageAdmissionPolicy.swift
\* MODELS: Labstream/Capabilities/Downloads/Core/DownloadManager.swift
EXTENDS DownloadsBase

\* DownloadStorageAdmissionPolicy. An estimate of zero means unknown.
RECURSIVE SumOver(_, _)
SumOver(S, f) ==
    IF S = {} THEN 0
    ELSE LET x == CHOOSE y \in S : TRUE IN f[x] + SumOver(S \ {x}, f)

Monus(a, b) == IF a >= b THEN a - b ELSE 0

CapContribution(retained, extras, estimate, reserve) ==
    retained + extras + (IF reserve THEN Monus(estimate, retained) ELSE 0)

\* Exclude the row being replaced. Its cached side assets survive.
CapProjection(ids, charges, id, estimate, extras) ==
    IF estimate = 0 THEN SumOver(ids, charges)
    ELSE SumOver(ids \ {id}, charges) + estimate + extras

OverLimit(limit, estimate, projected) ==
    limit > 0 /\ estimate > 0 /\ projected > limit
=============================================================================
