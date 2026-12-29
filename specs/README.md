# specs/

TLA+ models of Labstream subsystems, checked with TLC. This page covers the layout and how to
run the checks. What each model covers, what it found and how it is kept equal to the Swift are
in each area's canonical doc and plan:

- downloads: [docs/DOWNLOADS-OFFLINE.md, "Formal model (TLA+)"](../docs/DOWNLOADS-OFFLINE.md#formal-model-tla)
  and each module's `README.md` under `specs/downloads/`;
- playback restart and cleanup: [docs/PLAYBACK-ARCHITECTURE.md, "Formal model (TLA+)"](../docs/PLAYBACK-ARCHITECTURE.md#formal-model-tla)
  and [docs/plans/2026-11-25-playback-tla-model.md](../docs/plans/2026-11-25-playback-tla-model.md).

## Layout

```text
specs/
  downloads/                  one area: the downloads manager
    base/                     modules every other folder imports
      DownloadsBase.tla         shared vocabulary, and the contract for writing a module
      DownloadsQueue.tla        status, waiting reasons, row controls and queue toolbar
      DownloadsReducer.tla      DownloadLifecycleReducer.reduce as pure operators
      DownloadsReducerTable.sha256 digest of generated reducer table (materialized on demand in build/tla/generated/)
      DownloadsReducerConformance.tla, configs.json
    session/                  DownloadsSessionCore.tla: transfer, finalize and sweep;
                              DownloadsKeepalive.tla (transfer gate and task replacement);
                              DownloadsCapturePublication.tla (forward-only capture/publication);
                              DownloadsSessionRowMap.tla (how the session stores a reducer
                              state) and DownloadsSessionRowMapCheck.tla
    admission/  server-prep/  prep-lane/  cleanup/  wake/
    side-assets/  storage/  range-train/  status/
    offline/                  availability scans and attempt-bound local Play
  playback/                   one area: playback restart, reopen, Retry and cleanup
    base/                     PlaybackBase.tla (abstract server: jobs per session id and
                              incarnation, stops, acks, recreated jobs),
                              PlaybackControllerOps.tla (controller state and steps), and
                              PlaybackBaseSmoke.tla (base smoke checks); the contract for
                              writing a module
    restart/                  PlaybackRestart.tla: the backend-agnostic controller core
    plex/  emby/  jellyfin/   each backend's replacement order over base/
    proxy/                    PlaybackProxy.tla: the PMSKit loopback proxy's listener,
                              request handlers and upstream session
```

Each subsystem has a main module, any helpers it uses, a `configs.json` manifest and a
`README.md` with the bounds, properties and findings. For example, admission checks the queue
and recovery protocol in `DownloadsAdmission.tla`, individual asynchronous write results in
`DownloadsAdmissionProof.tla`, season batch order and timing in `DownloadsSeasonQueue.tla`,
and overlapping metadata requests across Pause and Resume in `DownloadsSeasonRefresh.tla`.
Status checks the time-dependent display in `DownloadsStatus.tla` and compares the shared
queue and phase decisions with Swift in `DownloadsPresentationCheck.tla`.

### Investigating a Downloads problem

| Symptom | Start with |
| --- | --- |
| A row waits, ignores Pause, or starts twice | [Queue and season findings](downloads/admission/README.md#reproducible-findings), [write recovery A4–A5](downloads/admission/README.md#waiting-for-a-write) and [foreground recovery A10](downloads/admission/README.md#foreground-recovery-after-a-row-pause) |
| An Optimize job starts on a full server | [Preparation slots, scanner and Download Options P1–P2](downloads/prep-lane/README.md) |
| The Offline entry stays unavailable after foregrounding | [File checks and Play L1](downloads/offline/README.md) |
| A storage-limit error leaves space unused | [Cap reservations and season refresh S2](downloads/storage/README.md#storage-reservations-during-a-start) |
| A confirmed deletion targets a replacement, loses a shared file or cannot free space | [File ownership, recovery and full-volume deletion](downloads/cleanup/README.md) |
| A recovered download stays active at zero bytes | [Short first response R7](downloads/range-train/README.md#a-short-first-response-after-relaunch) |
| The same bytes download repeatedly or progress stays near completion | [Changed resources R5–R6](downloads/range-train/README.md#a-changed-resource) and [published totals](downloads/status/README.md#published-values) |

Each trace links the issue and the corresponding Swift check. Use the `Finding` case to see
the failing sequence and `Proposed` to try the modeled change. Once fixed, the pair becomes
`Faithful-…-off` and `Current`. For example, run both sides of the season refresh race with

```sh
scripts/check-tla-specs.sh specs/downloads/admission/SeasonRefresh-{Faithful-A9-off,Current-A9-CheckGeneration}.cfg
```

## Running

```sh
scripts/check-tla-specs.sh                                          # everything, default tier
scripts/check-tla-specs.sh specs/downloads/admission                # one module folder
scripts/check-tla-specs.sh specs/downloads/session/Current-Static.cfg   # one config
scripts/check-tla-specs.sh specs/downloads/base/DownloadsReducerConformance.tla  # parse one module, run its configs
scripts/check-tla-specs.sh --deep                                   # also the deep configs
TLC_WORKERS=2 TLC_HEAP=2g scripts/check-tla-specs.sh specs/downloads/status
```

The script needs a JDK (Homebrew `openjdk`, or `JAVA=`) and downloads a pinned `tla2tools.jar`
into the gitignored `build/tla/`. It runs SANY and TLC inside each folder with
`-DTLA-Library=<area>/base`. Checks importing `DownloadsReducerTable` or
`DownloadsPresentationTable` also use `build/tla/generated`. The runner invokes the corresponding
PMSKit test on a cache miss and verifies the generated module against the checked-in digest.
Run the Swift tests whenever a policy changes. They recompute the digests even on a warm cache.
See the [reducer](downloads/base/README.md) and [presentation](downloads/status/README.md)
instructions for updating the fixtures. Use the same library paths when running TLC by hand.

`TLC_WORKERS` defaults
to `auto` and `TLC_HEAP` to `4g`. Each config's log is kept at
`build/tla/<area>/<module>/<config>/tlc.log`.

Each invocation extracts the standard TLA+ modules into its own temporary directory.
Runs in the same worktree still share logs, generated configs and TLC state under `build/tla/`.
Run one at a time or give each invocation a different absolute `TLA_CACHE_DIR`.

### Reusing passed checks

A long run that is stopped, or repeated after a change that doesn't touch the model, can skip the
TLC checks that already passed. This is off by default. To turn it on, set `TLC_PASSED_DIR` to the
absolute path of a folder of your own outside the repository. Several worktrees can share it. Never
set it in CI, where every check must run.

Only a check with `EXPECT: pass` and no `SYMMETRY` or `VIEW` can be reused, because only then does TLC
have to visit every state. It stops at the first violation it meets, and with `SYMMETRY` or `VIEW` it
checks only the first state it meets of each group. With several workers, which one is first can
differ from run to run. So every `Faithful`, `Mutant`, `Finding` and `Witness` config runs each time.

Before each of these checks the script computes a fingerprint of everything that can affect the result. If a
check with that fingerprint passed before, the summary shows it as `reuse` with the date (UTC) and
TLC isn't started. Otherwise TLC runs, and the result is saved only when it passes. SANY
still parses every module on every run. The summary counts the checks run now and the reused ones
separately, so report both numbers when you quote a run.

The fingerprint covers:

- the raw bytes of the model, its config with defaults and presets applied, and every module it
  imports, including `base/` and generated tables. A comment or a space counts as a change;
- any file that would take the place of an imported or standard module, because TLC looks in the
  config's own folder before `base/`;
- `check-tla-specs.sh`, `tla_configs.py`, `tla2tools.jar`, the `java` program and what
  `java -version` prints;
- `TLC_WORKERS`, `TLC_HEAP`, the system type and the locale variables.

It leaves out file locations and the config's name, so identical files in two worktrees match.

Such a check still runs, and isn't saved, when its inputs are in doubt. The script then says why:

- an import can't be found, or is a standard module that can differ between runs (`Randomization`,
  `RealTime` or `Toolbox`);
- the model or config mentions `RandomElement`, `JavaTime`, `TLCGet` or `TLCSet`;
- `JAVA_TOOL_OPTIONS` or a similar variable gives Java extra options, or `CommunityModules.jar` is
  beside `tla2tools.jar`, or a `.class` file is beside the modules, where TLC would load it;
- an input file, or the list of files in a module folder, changed during the check, even if it was
  changed back;
- TLC's log lists a file that the fingerprint doesn't cover.

A damaged saved file counts as not checked. A reused check leaves the logs under `build/tla/` as they
were, so an old log there may be from another run. If several runs share a lock, take it before
starting the script, because it looks for each saved result just before that check. To check
everything again, unset the variable. Deleting the folder is always safe.

## Configs

Each module folder stores its TLC runs in a single `configs.json` manifest (shared `defaults`,
optional `presets`, and per-config deltas under `configs`). `scripts/check-tla-specs.sh`
materializes `.cfg` files on demand into `build/tla/generated-cfgs/` (using
`scripts/tla_configs.py`) and accepts folder paths, `configs.json`, `.tla` modules, or logical
`<dir>/<Kind>-<What>.cfg` paths on the command line (standalone `.cfg` files also remain
supported). Each config entry declares `expect` (`pass`, `violation <InvariantOrActionProperty>`,
`violation DEADLOCK`, `violation TEMPORAL`, or `violation TEMPORAL <Property>`) and optionally
`tier: "deep"`:

| Kind | Meaning | Must |
| --- | --- | --- |
| `Current` | The code as it stands. | pass |
| `Liveness` | A fairness run of the code as it stands. Never uses `SYMMETRY`. | pass |
| `Faithful` | One shipped fix turned off. Shows the model can see that bug. | be violated |
| `Mutant` | A deliberately injected bug, for a subsystem with no historical one, or the mutation that once slipped past a check, kept so the check's strength stays tested. | be violated |
| `Finding` | An open defect the model found on the current design. Conditional server assumptions are documented in each module's `README.md` (and optional `note` metadata in `configs.json`). | be violated until fixed |
| `Proposed` | Proposed fixes turned on. | pass |
| `Witness` | Checks that the scenario is reachable. A negative invariant forbids the target state so the trace must reach it. | be violated |
| `Projection` | Proves the reducer fields a module leaves out never affect the ones it keeps. Runs `DownloadsReducerConformance` from `base/`. | pass |
| `Deep` | Larger bounds, `"tier": "deep"` in `configs.json` (or `\* TIER: deep` in a standalone `.cfg`). Skipped unless `--deep`, `--deep-only` or `TLC_TIER` asks, or the config is named. | pass |

A config for a helper module keeps that module's name in front
(`wake/WakeLaunchGate-Current-Gate.cfg`, `session/SessionRowMapCheck-Current-RowMap.cfg`). A
module that tracks only some reducer fields puts its mapping operators in a helper module and
checks them against the reducer table (`session/SessionRowMapCheck-*.cfg`). That check runs the
operators the model runs; `Projection` only checks field names.

### What counts as a result

The runner accepts a run only when TLC's exit status, its banner and a clean finish agree:
status 0 with "No error has been found" for a pass; 12 for an invariant; 13 for a liveness
property or an action property; 11 for a deadlock. In every case there must be exactly one
violation banner, no other `Error:` line, and TLC's closing "Finished in" line. A crash, an
out-of-memory error, a killed JVM, an evaluation or configuration error, or a truncated log
fails the config whatever was printed first. This holds for `"expect": "violation ..."` configs
too, so a `Faithful`, `Mutant` or `Finding` config cannot pass because TLC died after printing the
expected banner.

### Liveness expectations

TLC reports a failed liveness property only as "Temporal properties were violated", without its
name. A config that checks one property sets `"expect": "violation TEMPORAL"` in `configs.json`
(or `\* EXPECT: violation TEMPORAL` in a standalone `.cfg`). A config that lists several properties
must name the one that fails: `"expect": "violation TEMPORAL WaitingRowIsServed"`.
The runner then runs TLC twice from copies of the config: once with only the named property,
which must be violated, and once with the others, which must hold. An unnamed `TEMPORAL`
expectation over several properties fails without running, and a name that is not in the
config's `PROPERTY` list is an error (exit 2). The copies and the second log
(`only-<Property>.cfg`, `without-<Property>.cfg`, `tlc.others.log`) are kept beside `tlc.log`.

## Keeping specs and code together

Each module lists the Swift files it models on `\* MODELS: <path>` lines under its `MODULE`
line. `scripts/check-tla-drift.py` (default range `origin/main...HEAD`) fails when a listed file
changed without an update for each declaring module. An update can change that module, a helper
it imports (including transitive `EXTENDS` and `INSTANCE` dependencies) or a config that runs it.
Editing notes or another model's config in the same folder does not count. For `configs.json` the
guard compares the effective entries, including inherited defaults. Helper modules that hold
no model of Swift of their own carry no `MODELS:` line
(the generated tables and their checks, the session row map, and the shared
`specs/playback/base/` modules `PlaybackBase.tla`,
`PlaybackControllerOps.tla`, and `PlaybackBaseSmoke.tla`). A change that leaves the model untouched
says so in the commit that makes it:

```text
Spec-Unaffected: comment-only change to the session
```

The guard reads everything from Git objects: the `MODELS:` lines, config ownership and the
modelled files come from the range's head commit, so uncommitted edits never change the answer
(`--list` reads `HEAD`). Commit before relying on it. Two cases are easy to miss:

- A merge commit touches a file when its recorded result differs from Git's own merge of its
  parents: a conflict resolution, or an edit made while merging. That merge needs its own
  trailer or a spec change in the range. A clean merge needs none, and merging the target branch
  in brings no drift. This needs git 2.36 or later.
- A config that the range deleted, moved or re-pointed counts as a change to the module it ran
  at the start of the range, so retiring a shared module's config alongside a code change is
  covered. Deleting a different module's config in `base/` is not.

A `MODELS:` line that names a file missing from the head commit is a failure, so renaming a
modelled file requires the declaration to follow in the same range.

`scripts/check-tla-drift.py --list` prints the map. The reducer table and its conformance check
are described in the docs linked above.
