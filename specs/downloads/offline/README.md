# Offline library entry and Play

`DownloadsOffline.tla` follows two file checks that can overlap on the same rating key.
`OfflinePlayableAvailabilityCache` answers whether there is a local candidate for restricted
Offline. Play from Detail or Downloads asks `DownloadManager.makeLaunch` for a particular attempt.
It checks the file again, even when the cached answer is positive.

```sh
scripts/check-tla-specs.sh specs/downloads/offline
```

## Bounds and checks

The starting snapshot has one complete or unverified row. File visibility can differ between
the original and replacement URLs. One publication can replace the attempt, start deletion,
withdraw a demoted row, block mutations while keeping the index readable, or make the index
opaque. One foreground event can restore file visibility with no change to the terminal
row. Up to two Play requests can overlap. A detached file read and its return to the main
actor are separate steps.

| Check | What it establishes |
| --- | --- |
| `CurrentScan` | A late check cannot publish over a newer generation, including after deletion or loss of index access. |
| `ScanSettles` | With finitely many refreshes and weak fairness for reads and callbacks the cache eventually resolves. |
| `ExactLaunch` | At handoff the latest request owns the attempt and URL, the index permits Play, deletion is clear and that request saw the file. |
| `RefreshSeesFile` | After foreground the resolved cache reflects the file visible at refresh, assuming no later external file changes. |

`Current-Play` allows the file to change. `Liveness-Scan` keeps it stable. Mutants remove
each Play guard separately, admit a stale scan or prevent workers from returning.
`LabstreamTests/OfflinePlaybackTests.swift` exercises the real manager, store and local files.

## L1. Foreground during a scan ([#617](https://github.com/jlipworth/Labstream/issues/617))

1. A scan observes a missing file. Its result has yet to return to the main actor.
2. The file becomes readable again at the same URL and the scene becomes active.
3. `refresh(force: true)` sees an outstanding worker and unchanged candidates and index access.
   It keeps the old generation.
4. The earlier negative result publishes and restricted Offline can remain unavailable.

`Finding-L1-ForegroundScan` allows a file to become readable again at the same URL.
`Proposed-L1-Refresh` starts a new generation on a forced refresh, which fences the old callback.
`foregroundDuringFileCheckObservesRestoredFile` holds the first real read through the foreground
callback. In the reverse test `foregroundDuringFileCheckObservesFileRemoval`, reconciliation
demotes the completed row and the resulting publication withdraws the candidate.

## Scope

Play spans the initial request, the wait for orientation, the two ownership checks and
handoff. The model leaves out credentials, view state, the device rotation itself, decoding
and progress writes. A successful file check cannot guarantee the file stays readable after
the check. The gate is one input to the app's restore decision. These checks do not model
authentication or require a network connection.
