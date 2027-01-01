# Testing strategy

Labstream uses layered validation. Fast, hermetic tests protect the codebase by default; live-server and physical-device checks are opt-in because they depend on private servers, credentials, network conditions, and hardware.

```mermaid
flowchart TD
  accTitle: Validation lanes by change type
  accDescr: Every change runs repository hygiene. Documentation changes also run strict site, link, and Mermaid checks; pure package changes run PMSKit tests; app-owned deterministic changes run hosted tests; runtime changes add the affected platform build and smoke. Private-server and hardware-only behavior use separate opt-in gates.
  Change[Proposed change] --> Hygiene[Repository hygiene]
  Change --> Kind{What owns the behavior?}
  Kind --> Docs[Documentation or path]
  Kind --> Pure[Pure PMSKit request, model, or policy]
  Kind --> App[App-owned deterministic logic]
  Kind --> Runtime[Platform runtime or UI]
  Docs --> DocGate[Strict MkDocs, repository links, and Mermaid structure]
  Pure --> Package[PMSKit package tests]
  App --> Hosted[App-hosted tests on affected hosts]
  Runtime --> Smoke[Affected platform build, install or host launch, logs, and smoke]
  Change --> Private{Needs private server or physical behavior?}
  Private --> Live[Opt-in live-server probe]
  Private --> Device[Physical-device acceptance]
```

## Required local checks

Run the canonical [core validation commands](DEVELOPMENT.md#core-validation-commands) before
publishing code changes.

Production changes should also run focused tests from the owning layer. Pure request/model/policy
coverage belongs in `PMSKit/Tests/PMSKitTests`. App-owned deterministic coverage lives in
`LabstreamTests/`; the same sources are hosted by `LabstreamTests` on an iOS simulator,
`LabstreamMacTests` on macOS, and `LabstreamTVTests` on tvOS. Run the affected host(s), or all
three for shared app infrastructure, using the exact test-plan commands in Development setup.

The app suites are host-app unit tests. They do not replace the canonical
[install/launch/log/screenshot smoke](DEVELOPMENT.md#install-and-observe-a-simulator-smoke),
interactive UI checks, live-server probes, or physical-device acceptance.

The checked `LabstreamTests`, `LabstreamMacTests`, and `LabstreamTVTests` plans set
`LABSTREAM_UNIT_TEST_HOST=1`; in DEBUG builds `AppLaunchMode.isUnitTestHost` then keeps the Mobile,
Mac, and TV app scenes inert so hosted tests do not boot the real app. UI tests must set
`app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"` explicitly, and any new test plan must
choose `1` or `0` deliberately; otherwise a UI test can silently drive an inert host app.

### Downloads overhaul pin suites

Pure lifecycle, admission, cleanup, container, storage and presentation pins run in the hermetic
PMSKit suite. App-owned pins use `LabstreamTests/` on the mobile host or `LabstreamMacTests` on
macOS; tvOS excludes the Downloads capability. There is still no visionOS-hosted target.

| Phase | Principal guards |
| --- | --- |
| P1 | `BackgroundDownloadRangeOwnershipTests`, startup admission/registry tests and backend route/source policy regressions. |
| P2 | `DurableJournalCommitTests`, `DownloadCleanupIntentRunnerTests`, `CleanupRunnerManagerTests`, `CleanupAuthorityContractTests` and cleanup ordering/journal tests. |
| P3a | `DownloadLifecycleReducerTests` (PMSKit), `DownloadLifecycleStoreTests`: finalization/relaunch, condemnation, exact ownership and recovery. |
| P3b | `DownloadSchemaUpgradeTests`, `ManagerSchemaUpgradeTests`: v5-only schema admission, fail-closed pre-v5 destructive reset (preserving embedded v4 cleanup intents before quarantine), unreadable/future index rejection, and row-deletion barriers/capsules. |
| P4 | `DownloadAdmissionCoordinatorTests`, `SeasonPlannerIntegrationTests`, `ServerPrepRunnerIntegrationTests`, admission/prep policy tests. |
| P5 | `@Suite` `P5SessionTransportTests` (grouped in consolidated `LabstreamTests/` files), storage admission/estimate/source-size tests and season cap/fallback integration controls. |
| P6 | `@Suite` `P6ContractTests` (grouped in consolidated `LabstreamTests/` files), store resolution/I/O/load/inventory/artifact/reconcile/path-lease suites, manager persistence/rework/review suites and session wake/checkpoint/opaque-resume/lease suites. |
| P7 | `@Suite` `P7OfflinePlaybackTests` (grouped in consolidated `LabstreamTests/` files), subtitle/source-recovery, availability/return, MediaBrowser negotiation, row, joined-control and side-asset ordering suites; PMSKit P7 container/presentation/lifecycle tests. |

Use the no-simulator Mac hosted lane for deterministic app-level download checks:

```sh
scripts/native-test-matrix.py affected \
  --changed-file Labstream/Capabilities/Downloads/Core/DownloadManager.swift \
  --run --lane macos-hosted
```

Run one Xcode lane at a time; do not launch competing build/test processes. Keep the checked
manifest and normal test parallelism for the final combined gate. A focused serialized diagnostic
run can isolate deliberately held workers, but it is not a substitute for the full normal-parallel
hosted run. Fixtures must isolate coordinators/identities and acknowledge worker entry, commit or
recovery completion with bounded waits; do not widen heartbeat deadlines to hide ordering races.
Download file fixtures use `@Suite(.downloadTestFiles)` and
`DownloadTestFiles.temporaryDirectory`. Each test case owns a fresh root; fixture bases
must be children of that root so their hidden durable-authority siblings remain owned too.
Create each base URL with `isDirectory: true`, as the app does: the store compares folder URLs, and
without the trailing slash the same folder may not match.
Create stores with `DownloadTestFiles.store` so startup, artifact workers and index writes
are drained before removal, including stores created by detached probes. Use
`DownloadTestFiles.manager` to stop callbacks and admission work before draining its stores.
The scope awaits registered asynchronous cleanup before removing its exact root on success,
throw or early return. The root is renamed first and then deleted, so a write that arrives late
from any task or callback has nowhere to land. Do not add removal retries. XCTest side-asset
fixtures use `DownloadFileTestCase`, with an instance-owned root and awaited teardown block for
the same lifetime guarantee.
Register resource teardown with `DownloadTestFiles.onCleanup` before
throwing startup waits; do not rely on fixture `deinit` or launch an unawaited cleanup task.
This also keeps fixture debris out of the app temporary-directory range-stash sweep.

`scripts/native-test-matrix.py` gives each `macos-hosted` run its own folder for
`DownloadTestFiles` fixtures under `build/native-test-matrix/macos-hosted/` and removes it
afterwards. The run fails if a passing suite leaves anything there or never used the folder. A
killed run can leave its folder in the build output, but not in the shared temporary directory. Setting `TMPDIR` or `TEST_RUNNER_TMPDIR`
does not work here, because macOS ignores it for `FileManager.temporaryDirectory`. Direct
`xcodebuild` runs and simulator lanes use the normal temporary directory.

Current-store startup inventories its base and authority, then schedules interrupted
unsupported-root reclamation. That reclamation intentionally lists their parent to select only that root's exact pending quarantine and
retired-root prefix; range-body recovery lists its configured temp directory, while durable
held-range recovery lists the store base. These are distinct ownership boundaries.

Require terminal xcodebuild success and the result bundle, not merely a printed test summary.
Expected known issues must be named explicitly. No hosted suite establishes live backend or physical-device acceptance.

### Suspended-request integration regressions

Keep async ownership tests at the production publication boundary, not only in pure authority
helpers. `SeasonPlannerIntegrationTests` commits real durable season rows, holds a Plex metadata
response through an injected URLSession protocol, and deletes through `DownloadManager` before
releasing that response. It checks the reopened index, absent negotiation/transfer requests,
later admitted-row deletion, stale errors, pause refusal, and exactly-once unchanged admission.
It also pauses and resumes a held start. For Plex it then releases the older and newer replies in
both orders. Jellyfin and Emby do not read the item again on Resume, so only the older reply is late.
The successful control observes the real background transfer request but does not deliver media.

`ArtistDiscographyIntegrationTests` calls the same provider-to-controller operation used by
Artist Play and Shuffle. A suspended provider covers backend/server changes, sign-out, newer
album/artist intent, stop, cancellation, and unchanged publication. An injected stream resolver
records which identifiers reach resolution without starting AVFoundation or network playback.
These are hermetic integration checks, not live playback or physical-device acceptance.

## Native Apple matrix driver

`scripts/native-test-matrix.py` is the checked source of truth for compile/package smoke,
affected-platform, hosted/UI, and full planning. It does not perform the runtime
install/launch/log/screenshot smoke. Planning is side-effect free and is always the default:

```sh
# Compile/package smoke plan for all four app schemes plus hermetic PMSKit tests.
scripts/native-test-matrix.py smoke

# Plan from committed changes relative to main, or include local changes as well.
scripts/native-test-matrix.py affected --base main
scripts/native-test-matrix.py affected --base main --include-working-tree

# Plan one known path without consulting Git (useful in tooling and review automation).
scripts/native-test-matrix.py affected \
  --changed-file Labstream/Platforms/tvOS/App/LabstreamTV.swift

# Full correctness, hosted and fixture plan. Check BLOCKED lanes for missing simulator IDs.
# The visionOS hosted target remains PLANNED.
scripts/native-test-matrix.py full
```

The driver reads `scripts/native-test-matrix.json`. The current source topology is explicit:
`Labstream/Shared/` selects all four app builds, the available hosted suites and UI smoke tests;
`Labstream/Capabilities/Downloads/` selects visionOS, mobile, and Mac but not tvOS; and each
`Labstream/Platforms/<platform>/` root selects only its owning product lanes. A conservative
fallback still selects all app lanes for an unclassified path under `Labstream/`. Update the
manifest and its topology tests in the same change whenever target membership or an ownership
root changes. Git discovery includes deleted paths and both endpoints of renames, including
working-tree changes when requested; filenames are read with NUL delimiters.

### Early check of the app tests

After the lanes, the `affected` plan names the app-hosted suites that use the changed code and
prints a command that runs only those. Run it after each fix to find a stale app test early. It
reads the Swift source as text, so planning works on Linux without Xcode. It keeps no list to
maintain.

A suite is picked when it, or a helper in its file, names:

- a top-level type or function with changed lines, or
- a type together with one of its methods or properties that leads to the change. For example, no
  app test names `DownloadLifecycleReducer`, but many call `DownloadStore.reconcile`, which uses it.

**The early check never replaces the full lanes.** It can miss a suite, for example one that reaches
the change through two other types or only through an initializer. The plan also says when it can't
help:

- **Too many:** more than half of the suites match. Run the full lane it names.
- **No suite found**, listed per file: only the full lanes cover that change. This is normal for
  project settings, resources and much of the interface code.
- **Only partly traced:** some changed code has no name to follow, such as an extension of a system
  type. Suites may be missing.

Suites found on `macos-hosted` are listed there, because that lane needs no simulator. A suite gets a
second command only if just its iPhone or Apple TV code uses the change. `--changed-file` counts the
whole file as changed, so it usually picks more suites than a comparison of commits.

`--suite` limits any hosted lane in the same way:

```sh
scripts/native-test-matrix.py full --run --lane macos-hosted --suite DownloadLifecycleStoreTests
```

The run uses the same build wrapper as the full lane, with its host lease and time limit. An unknown
suite, or one that the lane doesn't compile, is refused before the build. Afterwards the result
bundle must show a passed test in every named suite, because `xcodebuild` also succeeds when a
filter matches nothing. The bundle is kept at `build/native-test-matrix/<lane>/suites.xcresult`.

### Server-free UI suites

Use `full` for the complete fixture classes on a device. The `affected` tier keeps the
shorter smoke tests. Each full lane explicitly selects synthetic suites. Live authentication,
catalog and download-queue tests require a separate opt-in. The runner disables parallel UI
destinations and automatic failure diagnostics. Direct matrix runs leave their
`.xcresult` under `build/native-test-matrix/<lane>/Logs/Test/`. The fixture runner below
collects that bundle and its screenshots in a private directory per run.

| Full lane | Simulator flag | Coverage |
| --- | --- | --- |
| `iphone-ui-full` | `--iphone-sim-id` | Sign-in forms, Offline, canceling download deletion, player geometry, buffering, Skip Intro, failure actions and Stats |
| `iphone69-ui-full` | `--iphone69-sim-id` | Same mobile suite on the 6.9-inch Pro Max |
| `ipad-ui-full` | `--ipad-sim-id` | Mobile suite with upright player and landscape and tabletop layouts |
| `duo-ui-full` | `--duo-sim-id` | Mobile suite on the folded display, plus book pose |
| `tvos-ui-full` | `--tvos-sim-id` | Sign-in choices, streaming-only composition, remote focus in the player, player menus, recovery, Skip Intro and Stats |
| `visionos-ui-full` | `--visionos-sim-id` | Sign-in, Offline, canceling download deletion, failure actions and paused player reopen |

Journeys through Home, libraries, search, shows, music and Settings run against the
[local fixture servers](#local-fixture-servers) instead, so they are not part of these lanes. What
stays here needs no server or a state that a healthy server cannot provide: sign-in forms, player
layouts and player failures. The `offline` fixture checks cold-launch recovery controls. Its
synthetic Downloads rows verify that the delete prompt names the selected title and Cancel leaves
the row intact.

The four `*-ui-smoke` lanes start the app against the fixture servers, so run
`scripts/fixture-servers.py up` first. Each opens a title from the server, plays it and returns, and
some add a few server-free checks. They boot this worktree's simulator themselves after the build, so leave
it off, and no other simulator may be on. They call `scripts/fixture-simulator-check.py`, so their results
are in `build/fixture-simulator-check/PLATFORM/`.

`duo-ui-smoke` runs on this worktree's iPhone Duo simulator (`--duo-sim-id`, `.simid-duo`, folded
outer display by default). It includes these player fixture checks:
the landscape lock follows the measured scene class (phone-class scenes lock, large scenes keep the
device orientation), the chrome envelope stays put across reveal and hide, and the DEBUG book pose
moves the control group into the trailing half. `LabstreamMobileLiveDuoUITests` adds browse → detail
→ playback in folded portrait and both folded-landscape rotations (the DEBUG
`--ui-testing-orientation` route, because the Duo simulator ignores `XCUIDevice.orientation`),
checking that content clears the measured vertical-bar column. Each test first puts the
episode's saved position back. It checks the resume point in the app's first report to Jellyfin and on the
player's clock, then pauses and checks the Play, Close and timeline controls. It plays on until the clock
advances, closes the player and checks the original episode and window orientation.
`scripts/fixture-simulator-check.py duo` also checks the show grid in both rotations, plays an album track,
switches to Libraries, then checks the inset player and advances to the next track.
Shared and mobile-platform paths also select `mobile-ui-smoke` for playing a film and the lock check.
The Duo tests prove the posture the simulator booted in only. `scripts/duo-appresize.sh` drives the
inner-size proxy by hand (`launch [--pose book|tabletop|flat]`, `start`, `set WxH`, `shot`, `stop`):
`--pose` sets the DEBUG-only `LABSTREAM_DEBUG_DUO_POSE` override so book and tabletop layouts can
be captured against the pose seam. During the session `shot PATH` captures the resizable window.
Use `shot PATH --display primary` to check the folded display separately. XCUITest
cannot observe an `appResize` session (it keeps reporting the outer-display window), so inner-size
and resize-during-playback runs are judged from screenshots and `AppDiagnostics`; a real
fold/unfold, Device Hub and physical-device checks remain open.

The bounded command and playback runners terminate their owned process group on timeout or
cancellation. Cleanup waits for surviving descendants, not just the leader, before escalating;
it never uses application-name or system-wide process matching.

After the matrix builds/tests selected for a runtime change, complete the canonical
[install/launch/log/screenshot smoke](DEVELOPMENT.md#install-and-observe-a-simulator-smoke) or the
applicable named evidence runner. A successful matrix lane alone is not runtime evidence.

### Time limits for test runs

Every test run that the repository's scripts start on a Mac has time limits, and so do the PMSKit
tests in CI. A hung test therefore
ends in minutes and gives the Xcode lease back. `scripts/xcodebuild-versioned.sh` applies them to the
`test` and `test-without-building` actions. The limits without progress and for the whole run come
from `scripts/limit-test-run.py`, which every script that calls `swift test` also uses.

| Run | One test | No test starts or ends | Whole run, with its build |
| --- | --- | --- | --- |
| Hosted app tests | – | 6 minutes | 20 minutes |
| PMSKit | – | 6 minutes | 20 minutes |
| UI tests | 8 minutes | 10 minutes | 30 minutes |
| Live probes | – | 25 minutes | 90 minutes |

Xcode enforces the limit for one UI test. It reports the test, restarts the test host and goes on
with the other tests, so the run fails with its usual status and the result bundle names the test.
The three Duo playback tests get 9 minutes, because XCTest can wait a minute before and after each tap.
The other limits end the whole run.

`native-test-matrix.py`, `fixture-simulator-check.py` and `ci-macos-apple-platforms.sh` also limit their
questions to Xcode, the simulators and result bundles to 2 minutes each, and a build to 15. A stuck one fails
the run.

In a test, don't wait without a limit for the code under test. `ControlledAsyncCall`, `TestGate.waitUntilOpen`
and `yieldUntil` in the two test-support files fail the test after 30 seconds and say what never happened.
`TestWaiters` gives other helpers the same wait. In the app tests, `completion(of:)` does this for completion
handlers and `endAtLimit` for streams. `TestGate.wait` and `P6Acknowledgement.wait()` have no limit:
they hold the code under test until the test lets it go.

Don't turn on Xcode's test timeouts (`-test-timeouts-enabled`) for hosted app tests. About a thousand
of them start at once. In full Mac runs with the timeouts on, none finished for the first 3 to 6
seconds, and 3 to 21 tests failed in each of eight runs because short waits ran out.

The limit without progress counts from the first test. A slow but healthy run keeps starting and ending tests,
so only a hang reaches it. Time spent waiting for the lease never counts. For comparison, full hosted
runs took 1 to 8 minutes with their builds on a busy Mac.

When a whole run is stopped, the script prints the tests that were still running, stops the command and its child
processes, stops apps from that run's own build folder, shuts down the simulator named by the
destination and exits with 124. Look for lines that start with `limit-test-run:`. Set
`LABSTREAM_TEST_STALL_LIMIT` or `LABSTREAM_TEST_RUN_LIMIT` to a number of seconds for one run that
needs other limits. `agent-tvos-run.sh` and `agent-playback-run.py` keep their own shorter limits.

These two limits work from the output because it names the tests of both libraries as they start and end.
A Swift Testing test can also set its own `.timeLimit`, which Xcode enforces in the same way. With
`swift test` it only cancels the test's task, so a test that ignores cancellation still hangs.

`scripts/check-test-limits.py LANE` proves the limits on a Mac or simulator. It runs one test that
hangs on purpose for each library and checks what is left behind. Those tests are compiled only for
that script. Run it after changing the limits, the wrapper or the Xcode version.

### Run one simulator lane

Coordinate the [simulator turn](DEVELOPMENT.md#simulator-verification-rules) first.
Provision the [golden simulator](DEVELOPMENT.md#bootstrap-the-first-visionos-simulator)
before visionOS setup. Use `iphone`, `iphone69`, `ipad`, `duo`, `tvos` or `visionos`
for one lane. Use `all` to run them in that order.

```sh
scripts/run-ui-fixtures.sh ipad --allow-simulator
scripts/run-ui-fixtures.sh all --allow-simulator
```

Each lane takes the [host lock](DEVELOPMENT.md#shared-xcode-host-lease), refuses an active
simulator, resolves and boots its worktree device, runs the matching native matrix lane with
fresh DerivedData and shuts down. The matrix validates the exact UDID and sole booted device.
The runner writes `0` to the lane's `rc` file only after a successful run with one result
bundle, matching test counts, a pass in every selected class and saved screenshots. A failed
lane makes the sweep fail. Other lanes can still run once the device shuts down.

Inspect `summary.json`, `tests.json`, `screens/` and the visionOS host PNGs in the printed
lane directory. Keep `test.log`, `Test.xcresult` and recordings local.

Each lane checks XCTest results against the zero-argument test methods declared in its
selected Swift classes and their extensions. An extension missing from the test target
therefore fails the check even if the rest of the class passes.

After all six lanes succeed, check `build/ui-fixtures/all-<id>/coverage.json`. The sweep
also fails if a case never passes anywhere. For example, the larger portrait and
tabletop layouts can skip on a phone when they pass on iPad. Review individual skips
and screenshots before reporting coverage.

XCTest can time out waiting for animations and still pass a test. The runner warns
when it finds this diagnostic in a case's log. In `coverage.json`, `animationTimeouts`
groups those cases by device. Each entry records the warning count and the whole
test duration in seconds when available. Check the affected interactions before
attributing a delay to the app. These diagnostics leave the XCTest verdict unchanged.

`pmskit-correctness` explicitly skips `Live.*ProbeTests`; app-hosted lanes skip the Debug Plex
browse probe. Credentialless probe returns are readiness signals, not hermetic correctness
passes. Live probes remain separate opt-in commands. Timing benchmarks must likewise use a future
optimized benchmark target/lane and must not be added to smoke, affected, or ordinary hosted
correctness suites.

### Shared data-plane contracts

Phase 2 data-plane changes have deterministic contracts at their owning layer: opaque browse
authority replacement and repository fencing; off-main Plex/Jellyfin/Emby decode witnesses;
bounded fail-fast/partial fan-out; catalog force/failure/cancellation behavior; metadata
fresh/stale/provenance/action admission and watched-patch ordering; progressive Home snapshots and
failed-key-only retry; page-flight waiter cancellation; incremental movie-version projection;
duplicate-preserving long-playlist paging; `DecodedImage` color/orientation/crop bridges; and
artwork joining, priority, downsampling, privacy, cache cost, and clear epochs.

These hosted/package checks are not all-target or live-backend acceptance. Shared source still
requires the affected native matrix builds and isolated host/simulator smokes, and live Plex,
Jellyfin, and Emby request behavior remains an opt-in credentialed gate where a hermetic fixture
cannot establish server truth. Emby Home poster/rail corrections needing physical-device
confirmation should be verified on a physical iPhone signed into Emby: check Recently Added TV
Shows portrait art, a movie rail, and the episode Thumb/Backdrop fallback before closing the
tracking issue.

### visionOS hosted-test migration

There is no visionOS-hosted test target at this checkpoint. The matrix therefore includes a
non-executable `visionos-hosted` lane with a visible `PLANNED` result instead of implying coverage.
Use this migration sequence:

1. Move request/model/wire-format and platform-independent playback decisions into PMSKit with
   hermetic package tests. Keep app-owned lifecycle, presentation ownership, and Cinema handoff
   policy in the app layer.
2. The platform source split (`Shared/`, `Capabilities/Downloads/`, `Platforms/`) is already
   complete, so only the remaining `LabstreamVisionTests` Xcode target wiring is still needed to
   host shared app-core plus narrow vision integration seams without compiling mobile, TV, or Mac
   shell code.
3. Add `LabstreamVisionTests`, a checked `.xctestplan`, and a concrete visionOS-simulator command
   to the existing `visionos-hosted` manifest lane. Start with window/Cinema handoff, scoped Now
   Playing, SharePlay attachment, and vision-only capability composition.
4. Keep physical Apple Vision Pro acceptance for media-plane rendering, spatial placement, and
   long Cinema transitions. Hosted tests and the simulator cannot promote those gates.

Do not create duplicate platform copies of pure policy merely to populate a hosted target. The
strategy is a small vision integration suite over shared tested policy, not a second PMSKit suite.

## Shared app-test support

`LabstreamTests/TestSupport.swift` owns the common temporary directory, locked box, continuation
gate, manual clock, and `TestURLProtocolStub`. The stub gives every session a uniquely routed
handler rather than replacing process-global state, so parallel tests remain isolated. New
deterministic app tests should use these helpers instead of adding file-local copies. Existing
local helpers can migrate when their own test files are touched; avoid a broad mechanical rewrite
that obscures safety-test changes.

`LabstreamTests/TestHTTPServer.swift` is a real loopback HTTP server. Use it where a stub would replace
the thing being tested, such as URLSession's caching, cookies or connection reuse, and for code that
owns its session.

## CI checks

Woodpecker provides the repository's default public, portable CI surface:

- `.woodpecker/docs.yml` builds MkDocs strictly, runs `scripts/check-doc-links.py --site-dir site`
  and `scripts/check-docs-mermaid.py`, and deploys the static site on relevant pushes to `main`
  (or a manual run).
- `.woodpecker/hygiene.yml` first runs the [secret scan](DEVELOPMENT.md#secret-scan) and its rule
  tests in the pinned Gitleaks image. It checks all three native pipelines with
  `scripts/validate-macos-pipeline.py <pipeline> --default-branch main`, then runs `scripts/ci-hygiene.sh`
  on pushes, pull requests and manual runs. This includes Python tests, strict MkDocs, rendered
  links and Mermaid checks without a deployment key.
- `.woodpecker/tla-drift.yml` runs `scripts/check-tla-drift.py` on pull requests, against the
  pull request's own target branch (`origin/$CI_COMMIT_TARGET_BRANCH...HEAD`), so a PR into a
  release or stacked branch is measured from that branch. The step stops if the variable is unset
  or malformed and never falls back to `main`. A change to a Swift file that a spec models must
  change the spec or carry a `Spec-Unaffected:` commit trailer. See
  `docs/DOWNLOADS-OFFLINE.md#formal-model-tla`.
- `.woodpecker/pmskit.yml` runs PMSKit's credential-free Linux suite. Live probe tests are designed
  to skip when their opt-in environment is absent; the pipeline does not select them as live
  acceptance. XCTest and
  Swift Testing are separate invocations because their combined runner deadlocks under
  swift-corelibs-foundation; see that pipeline for the exact flags. Both run through
  `scripts/limit-test-run.py`, so a hung test is stopped, named and fails the job
  ([time limits](#time-limits-for-test-runs)).

In these Linux jobs, every other step that downloads something or runs tests is limited with `timeout`.
It ends a hung step with an error, but can't say which test was running.

[Native macOS CI](MACOS-CI.md) uses enrolled, labelled agents. The three pipelines run
only on manual builds of `main`. Never run fork pull requests on these agents. `macos.yml`
tests PMSKit, builds all four apps unsigned and runs the app-hosted tests on Mac, iPhone and
Apple TV. [The same script](MACOS-CI.md#check-main-on-a-shared-mac) checks `main` on a shared Mac
after a batch of merges. `tla.yml` runs the default
TLA+ tier and drift check with Homebrew `openjdk`. Setting `CODEC_SET` selects `codecs.yml`
and skips the other two. UI tests, simulator smoke and host Mac smoke remain local checks.

## Simulator checks

Use platform-specific worktree simulators and the exact-product procedures in Development setup:

- Before the first visionOS build or linked visionOS worktree, [bootstrap the first visionOS simulator](DEVELOPMENT.md#bootstrap-the-first-visionos-simulator), then [build the `Labstream` scheme](DEVELOPMENT.md#build-for-the-visionos-simulator).
- iPhone/iPad-only work needs no visionOS bootstrap: [build the universal `LabstreamMobile` scheme](DEVELOPMENT.md#build-for-an-iphone-or-ipad-simulator) with `PLATFORM=iphone` or `PLATFORM=ipad`.
- tvOS work uses a fresh worktree-owned simulator rather than the visionOS golden clone: [build the streaming-only `LabstreamTV` scheme](DEVELOPMENT.md#build-for-an-apple-tv-simulator) and keep the download/offline absence gates enabled.
- Every path must complete the [observable smoke and shutdown](DEVELOPMENT.md#install-and-observe-a-simulator-smoke). Linked-worktree simulators must also follow the [closeout cleanup](DEVELOPMENT.md#linked-worktree-simulator-cleanup) when the worktree is removed.

Simulator builds are useful for compile coverage, sign-in UI, settings, browse flows, compact/regular
mobile shell regressions, TV focus/remote fixtures, and many download/playback routing checks. They
are not a full substitute for headset playback, physical iPhone/iPad media-background behavior,
cellular-transfer policy, PiP/AirPlay handoff, physical Apple TV Siri Remote/HDR/audio/HDMI and
long-play behavior, or system search/Shortcuts invocation.

### tvOS UI and evidence tiers

The affected-platform tier checks launch, then resumes a film from Home with the remote against the
[local fixture servers](#local-fixture-servers). Run `tvos-ui-full` for the
[player checks](TVOS.md#deterministic-fixtures) and `scripts/fixture-simulator-check.py tvos` for the
[browse, music and Settings journeys](#server-backed-ui-journeys).

The DEBUG-only `UIWindow.sendEvent` evidence swizzle is never installed by default. Only launches
with `--tv-input-evidence` enable it; the exhaustive player UI fixture opts in explicitly. Ordinary
Debug launches, unit tests, and the small UI smoke plan therefore exercise the unswizzled event
path. Release builds still compile the recorder out entirely.

### Named agent evidence runners

The native matrix is the selection/execution authority; the named runners are the evidence-bundle
boundary for repeatable agent scenarios:

```sh
scripts/agent-mobile-run.sh duo fixture-home-passive --duo-display inner --allow-simulator
scripts/agent-mobile-run.sh iphone fixture-home-passive --backend emby --allow-simulator \
  --launch-arg --ui-testing-open-item --launch-arg "Amber Coast"
scripts/agent-tvos-run.sh fixture-player-basic --allow-simulator
scripts/agent-macos-run.sh fixture-home-passive --fixture player --settle 5 \
  --launch-arg --ui-testing-player-consent
scripts/agent-sim-run.sh launch-fixture-home-passive --allow-simulator
scripts/agent-sim-run.sh launch-fixture-home-passive --allow-simulator \
  --fixture player --launch-arg --ui-testing-player-paused
```

Each simulator runner requires `--allow-simulator`, resolves its worktree device, refuses
a second booted device and shuts down on exit unless explicitly retained. Passive runs check
the installed executable and any Debug dylib against the build, then require the launched PID
to remain registered through capture. Review `run.json`, the screenshots, the video and
bounded logs.

The default `browse` fixture shows the library of the [local fixture servers](#local-fixture-servers).
The runner rewinds their watch state first and stops if they are not running. `--backend` picks the
server on iPhone and iPad. The others use Plex. `run.json` lists the launch options without the
server address or token. `player` and `offline` need no server.

`fixture-player-basic` retains the test result and requires the named in-app screenshot.
Open `artifacts.screenCheckpoint` in `run.json` for the TV player controls.
`screenEnd` can show the simulator Home Screen after XCTest closes the app.

On Mac the Accessibility driver targets the new process in an isolated development
identity. The consent scenario captures the transcode prompt without accepting it. Substitute
`--ui-testing-player-buffering` or `--ui-testing-player-failed` to review those states.

For the Duo inner-size proxy, the runner starts both screenshots and video on the resizable
display after the session opens. The folded display can show only wallpaper during this time.

### visionOS XCUITest

The `LabstreamVisionUITests` plan supports element queries for window content and the ornament
tab bar. For example, the Home button has identifier `house`. The `visionos-ui-smoke` test
opens a film from the fixture servers, plays and pauses it, closes playback and checks that its
detail page still works. For the standalone player, the full lane closes and reopens a paused clip.

- Use the [single-lane example](#run-one-simulator-lane) with `visionos`.
  Both `XCUIScreen.main.screenshot()` and `app.screenshot()` return a 1×1 image there.
  `checkpoint("name")` writes `name.ready` under `LABSTREAM_UI_CHECKPOINT_DIR` and waits
  for `name.done`. The host driver captures `name.png` and reports the output directory.
- Direct Xcode invocations should pass `-collect-test-diagnostics never` to avoid lengthy
  simulator diagnostic collection after failures. Retain the test result.
- Use semantic taps only. Xcode Device Interaction is an iOS simulator tool. Gaze hover,
  pinch-drag, immersive spaces and Cinema require headset review. Server playback needs
  separate, authorized live evidence.

### Live-catalog sign-in tests

`LabstreamMobileLiveCatalogUITests` (iPhone/iPad), `LabstreamTVLiveCatalogUITests`, and
`LabstreamVisionLiveCatalogUITests` sign in to the Jellyfin review server with username and
password, then go Home → Movies → Spring details → play. They pause at the `home`, `library`,
`detail` and `playback` checkpoints. They skip unless the runner environment has
`LABSTREAM_LIVE_CATALOG_ALLOWED=1` and the private `LABSTREAM_LIVE_AUTH_SERVER`,
`LABSTREAM_LIVE_AUTH_USERNAME` and `LABSTREAM_LIVE_AUTH_PASSWORD`. Those values live only in the
gitignored `scripts/app-review-live.env` (template: `scripts/app-review-live.env.example`) or the
caller's environment, and reach the test as xcodebuild `TEST_RUNNER_` variables. The tests never
sign out. On an app that is already signed in to another account they fail at the catalog check.

`LabstreamMobileLiveDownloadQueueUITests` uses the same configuration to check the Downloads
queue on iPhone against real transfers: it queues two of the catalog's films, pauses and resumes the
queue (including a download added behind Pause All and a mixed queue), changes the
simultaneous-downloads setting, then deletes the downloads and restores the default limit. It
holds at the `added-while-paused`, `resumed-all`, `mixed`, `mixed-paused` and `mixed-resumed`
checkpoints so the host can capture the rows and their posters. Two limits of the review catalog
shape it: the films are small, so the pause and resume steps use server-converted downloads
(which Jellyfin runs one at a time whatever the setting), and the limit itself is checked with
original files at 3, where both transfer together. Run it with
`scripts/live-download-queue-check.py --allow-simulator`, which redacts private values from the log. Simulator
evidence only; background transfers need a device.

XCUITest's activity log prints typed text, including the server address and username. On tvOS,
where the system keyboard types into the app, it also prints the password. Run the tests through
`scripts/app-store-screenshots.py live drive`, which redacts every private value from the
log it keeps and deletes the result bundle. See [App Store screenshots](APP-STORE-SCREENSHOTS.md).
With placeholder values (`https://jellyfin.example.invalid`), the sign-in form path was verified up to
Submit on the iPhone, Apple TV, and visionOS simulators on 2026-11-05. The test then failed, as
designed, waiting for Home. On macOS the same sign-in and
navigation run through the Accessibility driver's `live` mode (`live drive` on a `macos` session);
private values reach it only as environment variables, so nothing typed is logged.

### Download transport fault probes

DEBUG builds can inject Plex download transport faults through an in-process `URLProtocol`
(`--vp-probe-download-fault MODE`, or `--vp-probe-range-drop-after-bytes N` for a single
connection drop). Drive them through the simulator-only entry point, which uses the visionOS
worktree simulator's existing Plex sign-in and writes logs under `build/probes/plex-range-drop/`:

```sh
scripts/probe-plex-range-drop.sh --query TEXT --fault MODE   # or --rating-key KEY
```

Modes: `connection-drop` (default; `--drop-after-bytes N`), `double-connection-drop`,
`validator-flip`, `401-mid-train`, `write-failure`, `416-restart`, `200-replace`,
`held-body-pause` (needs `--pause-resume`), `held-body-delete` (needs
`--delete-during-transfer`), `held-body-relaunch` (needs `--relaunch-held`), `drain-pause` (needs
`--pause-only`), and `drain-delete` (needs `--delete-during-transfer`). Run `--help` for the
remaining options. These probes need the simulator lease and are transport evidence only, not
physical background-transfer acceptance.

## macOS host checks

macOS has no simulator lane; the hosted unit-test command, `agent-macos-run.sh` semantic loop,
and host-validation limits are documented in [macOS validation](MACOS.md#validation).

### Bounded playback troubleshooting

The [agent playback troubleshooting guide](AGENT-PLAYBACK-TROUBLESHOOTING.md) defines the
versioned progress/report contract, the synthetic hosted-controller command, CUA-only
semantic player checks, and separately admitted live scenarios. Start with the fixture;
only use live probes with explicit admission and existing sign-in. Video encoding needs
separate approval. Reported controller progress is not visible-frame or hardware evidence.

## Local fixture servers

`scripts/fixture-servers.py` runs real Plex, Jellyfin and Emby servers in Docker with one generated
library, so app checks need no private server, account or media. It needs Docker and Python 3.9. When `docker`
isn't on the `PATH`, as in a noninteractive SSH command on a Mac, it looks in the usual install folders. A check
that finds the servers unusable prints what `status` said, so run `up` only when that says so.

| Command | Use |
| --- | --- |
| `scripts/fixture-servers.py up` | Generate the media, start and set up the servers. The first run on a machine takes several minutes. Later runs restore a saved state in seconds. |
| `scripts/fixture-servers.py reset` | Go back to the saved state in seconds, dropping everything a check changed. |
| `scripts/fixture-servers.py rewind` | Put only watched marks and resume positions back, in under a second. |
| `scripts/fixture-servers.py verify` | Compare what the servers report with `scripts/fixture-servers-manifest.json`. |
| `scripts/live-probe.sh --fixtures` | Run every PMSKit live probe against the servers. |
| `swift test --package-path PMSKit --filter LivePlexRetryJobProbe` | Create, find, cancel and delete real Plex conversions (#478). Use a throwaway Plex container from the same image, never the shared fixture. The variables are listed at the top of the test. |
| `scripts/fixture-app-check.py` | Play every film from every server in the real Mac app. |
| `scripts/fixture-simulator-check.py PLATFORM --allow-simulator` | Run the [server-backed UI journeys](#server-backed-ui-journeys) on one simulator. Needs the simulator lease. |
| `scripts/fixture-benchmark.py` | Count requests and time each step in the optimized Mac app. See [Benchmarks](#benchmarks). |
| `scripts/fixture-servers.py down` | Delete the servers. Generated media and saved states stay in the cache. |

`status` prints what each film is for: direct play, HDR remux, multiple versions, forced video
transcode, AV1, and audio and subtitle selection. Every frame shows the film title and a running
clock, so a screenshot shows which item is playing and where a seek landed. The Catalog library has
1,500 titles for paging, search and scrolling.

`up`, `reset`, `rewind` and `down` take turns when several run at once, for example from two
worktrees. A waiting command names the one it waits for. The lock is a file in the cache directory and
ends with its command, also after a crash. Runs with different cache directories do not wait for each
other, although they use the same containers and ports. The lock does not reserve the servers: after
`up` returns, a command from another worktree can still change or delete the servers your tests are using.

The repository holds only the recipe (`scripts/fixture_media.py`), the pinned image digests and the
small manifest. Media, server states and tokens stay in `~/.cache/labstream/fixture-servers`, or
`LABSTREAM_FIXTURE_CACHE`. Each machine generates its own copy, and `up` fails when a server reports a
library that differs from the manifest. Item IDs, tokens and exact file bytes can differ between
machines, so tests must look items up instead of hard-coding IDs. After an intended change to the
media or an image, run `reset`, review `verify`, then record it with `verify --update`.

`status` calls a server outdated when its media, image or setup would come out differently today. The
media part is a dry run of the generator with each encode replaced by its FFmpeg command and inputs, so
a new film or generation step counts by itself. The setup part follows the setup functions to every
function and constant they use, and an edited comment in one of those counts too, for every server that
shares it. Container names, CPU limits, cleanup and timeouts don't count, so changing them never asks for a new `up`.

Debug and PerformanceAudit builds open a session directly with the arguments from
`scripts/fixture-servers.py launch-args plex|jellyfin|emby`. The app accepts them only for loopback
HTTP addresses and keeps the session in memory. Plex runs without an account, so Plex sign-in and
plex.tv discovery are not covered. The servers listen on loopback only and use at most four CPU
cores each.

The app check asks for Original quality, and prints how each film was delivered. Pass
`--quality 8000` to repeat it with the app's default remote limit.

Run `scripts/fixture-app-check.py --check-seeks` to check discontinuous seeks on all three
servers. The Mac app opens Amber Coast, jumps to 8:00 and then 2:00, and opens Stats after
each jump. The test requires the clock to advance near the target and the Network section
to show a positive buffer within the remaining duration. Inspect the frame and Stats captures
in `build/fixture-app-check/` and compare the burned-in clock with the timeline. Eight more jumps
follow in a row. On Plex the later ones wait up to ten seconds, and none may fail (#694). The test
changes the fixture's resume position. Use `--backend` to limit it to one server.
For Jellyfin, repeat with `--quality 8000` and confirm Stats shows transcoding. Start
around 2:05 to exercise the reported resume followed by a seek past the initial buffer.

Add `--vm` to run either check in a throwaway macOS VM, so the Mac's own screen can stay locked. The
app is built on the Mac, the servers stay on its loopback, and screenshots return to the same
directory. It needs a `mac-test-vm` command on the Mac, by default at
`/Volumes/MacTestVM/bin/mac-test-vm`, or at the path in `LABSTREAM_MAC_TEST_VM`. This repository does
not set that up. The command must accept `run --push DIR --pull GUEST:HOST --forward PORT -- COMMAND`,
start `COMMAND` in the copied directory on an unlocked desktop with Accessibility and Screen
Recording allowed, and return its exit status. VM results do not cover HDR output, direct AV1
playback, audio or timings, so benchmarks stay on real hardware.

The Docker Plex fixture lets its transcoder prepare 600 seconds, the length of the chaptered
film. With a shorter window, Plex sometimes stopped serving a requested segment after
throttling a remux. The app keeps its usual buffer target and still requests new segments
after the jump. This check does not cover a real server’s default throttle behavior.

If Plex stalls, check the server log and run `docker exec labstream-fixture-plex df -h /transcode`
during playback. Plex writes temporary HLS segments there even when copying video. Docker’s
virtual disk can fill while the host still has free space. Check whether the server delivered
the requested segment before diagnosing the player’s seek or buffer reading.

These checks do not replace hardware, HDR, private corpus or remote-network evidence.

### Server-backed UI journeys

`scripts/fixture-simulator-check.py` accepts `iphone`, `iphone69`, `ipad`, `duo`, `tvos` and
`visionos`. Run it directly once per platform without wrapping the loop in a lease.
It releases the [Xcode host lease](DEVELOPMENT.md#shared-xcode-host-lease) after the build,
then queues again and holds the lease through the simulator check, watch-state rewind,
journeys and shutdown. Screenshots land in `build/fixture-simulator-check/PLATFORM/screenshots/`.
XCTest can wait a minute for animations and still pass a test. The runner warns about each test that
did and saves the counts and durations as `animationTimeouts` in `animation-timeouts.json` beside the
screenshots folder. The warnings don't change the result.

| Platform | Journeys |
| --- | --- |
| All | Jellyfin sign-in, browse and play |
| iPhone and iPad | Play and close on each server, alphabet jump through 1,500 films, sort and filter, Plex collections, show to resumed episode, search editing and View All, album playback, converted songs on Jellyfin and Emby, the handoff between music and video, song search beyond 20 results, Play Next, shuffle and repeat, mixed artwork shapes, the Emby download sheet while it looks for copies, Settings, the Home quality limit on Jellyfin and Emby, Report a problem, and the message when an item's details can't be loaded |
| iPhone Duo | The iPhone journeys, plus browse, detail and playback in folded portrait and both landscape rotations, the show grid, music controls and the Settings sheet beside the vertical bar |
| Apple TV | Siri Remote focus through Home, View All, watched marks, file choice, alphabet jump, collections, sort and filter, episode stepping, typed search, Settings pickers and the options each server supports, the mini player, Now Playing and the queue, the handoff between music and video, the search keyboard, Report a problem, Send log to iPhone, and [failed and slow requests](#failed-and-slow-requests) |
| Vision Pro | A film from Home to the player and back, alphabet picker, music ornament and Now Playing, Downloads settings |

A wide iPad also rotates the show test into its split view and back. The tests share one server state,
so a new test that plays or marks something should use a title that no other test on that server
depends on. Look titles up by name because item IDs differ between machines. The runner also clears
the sort and filter the app saved for these servers, so a failed test cannot change the next run.

While writing a test, `--only testName` runs just that method, `--only Class/testName` runs one from
another class, and `--skip-build` reuses the last build. `--own-plex` points the Plex tests at a throwaway
server with the shared server's saved state and its own copy of one film, then deletes it.
`testAPlexDownloadReportsAVersionRemovedFromTheServer` needs it because it deletes a file, and other runs
leave that test out. `LabstreamMobileLiveProxyUITests` runs only when
named this way. `testPlexQualityChangesSurviveLateAndLostStops` changes quality on Plex while its stops
arrive late or not at all, and checks which transcode the server keeps. The Emby test resumes a
converted film through the app's local playback proxy, seeks, changes
quality and closes it while it waits for a segment, then checks that the server gets no more requests for
it. `testEmbyCloseStraightAfterASeekStopsTheProxy` is a smoke check that closes the player
as soon as a seek starts. Give each
of the two its own run, because closing the film moves the point it resumes from and only a new run
rewinds it. The requests the server got and the app's diagnostic log are kept beside the screenshots. The Emby library has no album covers, so check music artwork on Plex or Jellyfin.

On iPhone, `testShowResumeFollowsWatchingOn…` plays part of an episode, then marks episodes and a season
watched, on each server. On Apple TV, `testSteppingThroughEpisodesLoadsTheListOnce` lets one episode list
through the proxy below and fails any later one, so it notices a second download.

### Failed and slow requests

A healthy server never fails on request, so these tests reach it through `scripts/fault_proxy.py`.
The simulator check starts one proxy per server. A test posts rules to `/__faults` on the proxy, and
each rule fails or delays the requests whose path matches it:

```json
[{"path": "^/hubs/search", "fail": 503}, {"path": "/library/sections/.*/all", "delay": 5, "times": 1}]
```

A delayed request whose client leaves is dropped, unless the rule also has `"deliver": true`. Then it
reaches the server late, as one already on its way would. `testPlexStopsAStartThatArrivesAfterClose`
uses that to check that Plex converts nothing after Close, and `testPlexQualityChangesSurviveLateAndLostStops`
to deliver a stop after its replacement started.

`times` limits how often a rule applies. An empty list restores normal service. A GET
returns the rules with the uses left, so a test can check that its fault happened. `GET /__requests` lists
every request that arrived, when the server began to answer it (`forwarded`, null until then or if it was never passed on),
and whether the app, AVPlayer or the app's local playback proxy sent it. The list covers the whole run, so a
test should skip what was there when it started. For a
Jellyfin or Emby playback report it adds the play session, play method and position. The Apple TV tests use
the rules to check Retry on Home and in Search, moving on while a library page loads, stepping to an episode
that loads slowly or not at all, and Back and Play/Pause while a video prepares. The iPhone and iPad
tests use them to fail Emby's first `PlaybackInfo`, when a film opens and when a download starts, and to
fail a Plex item's lookup while a paused download resumes.

The `…CountsOnePlay…` tests read the play count from Jellyfin and Emby after a track change, a
quality change, jumps, a start report that the server refused, and Retry. Each viewing must add one play.
The test with jumps reads the resume position again 70 seconds after closing, because Emby can save an older one when it
times out a session that a reopened stream left behind.
They use Amber Coast, Fen Light and Dusk Meridian, and put those films' watch state back afterwards.

On iPhone, iPad and Apple TV they also check that Play and Mark Watched say when an item's details
can't be loaded. The page reuses details for ten seconds, so those tests wait before pressing a button.
The code in the message shows that the request failed. When no message should appear, a GET of
`/__faults` shows that the request was made.

### Slow connections

A rule with `mbps` holds every response it matches to one shared speed, so `[{"path": "", "mbps": 5}]`
gives the app a 5 Mbps connection. `LabstreamMobileLiveSlowConnectionUITests` uses it to play a converted
film for five minutes over a connection that is too slow. These tests run only when named, one at a time:

```sh
LABSTREAM_TEST_STALL_LIMIT=900 scripts/fixture-simulator-check.py iphone --allow-simulator \
  --only LabstreamMobileLiveSlowConnectionUITests/testPlexSlowConnection
scripts/playback-freezes.py build/fixture-simulator-check/iphone/app-diagnostics.jsonl
```

With the wait for a quiet Mac, one test can take more than ten minutes. The tests allow themselves 14, and
the variable raises the limit of `scripts/limit-test-run.py`, which otherwise stops a UI test after ten.

Each server has a `…SlowConnection` test at 90% of the speed the film needs and a `…SlowerConnection` test at
75%. They start with speed to spare, because on a slow start AVPlayer first buffers more than five minutes
can use up. `testEmbyResumesOnASlowConnection` resumes a film through the app's local playback proxy instead.

The tests measure and don't judge: a pass only means that the player opened. The `…AdaptiveBitrate` tests
also fail when the film ends with an error, or when the time shown in the player never advances for 30
seconds in a row. They don't check the picture or that the quality was lowered, so look at the screenshots
and the log too. `playback-freezes.py` reads the
app's diagnostic log and lists each freeze, any automatic quality change and any failure, for each launch in
the log. The last launch is the newest. The next run deletes the results folder, so copy it first.

Keep three things in mind when reading the numbers:

- The synthetic film needs less than its quality setting allows. The speeds in the test were measured from
  the servers' own segments. Measure them again if the film, the setting or a server version changes.
- A busy Mac can also stop a film. Each test waits up to four minutes for the load to fall and prints it.
- Adaptive Bitrate is off, except in the `…AdaptiveBitrate` tests. Those are slow from the start and run for
  seven minutes. The app reads no connection speed from a loopback address, so after a step down it has to
  stay at the lower quality (#821). A change back up in the output of `playback-freezes.py` is a bug, and a
  run without a step down proves nothing.

### Codec check

`scripts/codec-check.py` plays a short clip of each codec found in films, TV and music from real
Plex, Jellyfin and Emby servers in the real Mac app, and compares the result with
`scripts/codec-check-expected.json`. It starts its own servers, so it never touches the fixture
servers above. It needs Docker, Accessibility and Screen Recording permission for the terminal, and an
unlocked screen. It keeps the display awake while it runs, and stops if the screen locks.

| Command | Use |
| --- | --- |
| `scripts/codec_media.py --list` | List the clips. |
| `scripts/codec-check.py` | Build the clips and the app, then play every clip on every server, in about ten minutes. |
| `scripts/codec-check.py --backend emby --clip hevc-hev1 --skip-build` | Repeat part of it with the app already built. |
| `scripts/codec-check.py --update` | Record the results as the expected ones. Look at the screenshots first. |
| `scripts/codec-check.py --down` | Delete its servers. The clips stay in the cache. |

Runs from several worktrees take turns, and `--down` and `scripts/codec_media.py` wait too. A waiting run
names the one it waits for. A run builds its app first, then keeps the lock until its last clip has played,
because another run could otherwise replace or delete the servers under it. A second run's build can
therefore load the Mac while the first one plays, so repeat any changed result. The lock is a file in the
`codecs` folder of the cache and ends with its run, also after a crash. It is separate from the fixture
servers' lock, so those commands never wait for a codec check. Runs with different cache directories do not
wait for each other, although they use the same containers and ports. Do not start two runs in one
checkout: the second build replaces the app that the first one is playing.

The repository holds only the recipe, `scripts/codec_media.py`. It makes the clips on each machine with
pinned tools, checks the format and the length of picture and sound with ffprobe, and decodes it in
full. Formats that free tools cannot make come from FFmpeg's public test samples, pinned by checksum.
No clip comes from a real film. The clips take about 300 MB in the same cache as the fixture media.

For each clip the check records:

- **delivery** — what Stats says the server did, and what this device receives;
- **stream** — the codec, HDR type and channels in the bytes the server sent, read by a small
  recording proxy. A direct play is the original file, already checked when it was made;
- **picture** — the six colour bars in two screenshots, and a white mark whose position gives the time
  of the frame. A black or frozen picture, or one more than 1.5 seconds away from the player's clock,
  fails;
- **seek** — the same after skipping ten seconds. `ended early` means the player closed itself while its
  clock was still well short of the end, and `playback failed` that the app showed its error;
- **sound** — the tone in each channel of the delivered bytes, or its level for a public sample.

Songs are played from an album. They have no picture, and the check does not skip through them.

Any difference from the recorded result fails, so a server or app change that starts re-encoding a
format shows up. An entry with a `problem` note is a known defect. It passes while it stays the same,
and fails when it changes, including when it is fixed. A problem that comes and goes lists every
outcome seen. `not checked` means the script could not drive the app or Plex could not download a
decoder. It is tried twice, never recorded, and says nothing about the codec. Screenshots, measured
times and delivered streams stay in the ignored `build/codec-check/` directory.

Run it on a Mac that is not busy. Real playback stalls and fails when other builds or simulators take
the processor, so the check prints `OVERLOADED` above twice as much load as there are cores, and then
refuses to record results.

The check does not listen to the speakers. HDR output, Atmos, other Apple devices and slow networks
still need their own evidence. [The CI job](MACOS-CI.md#codec-playback) runs the same command.

### Benchmarks

`scripts/fixture-benchmark.py` launches a PerformanceAudit build and repeats one journey on each
server. Use `--part` to run one part of it:

- **`browse`** opens Home and the 1,500-title Catalog, opens a title and goes back, then searches.
- **`playback`** opens a film and times five waits: the start, a 30-second skip, a jump to 8:00, a
  change to 4 Mbps, and a jump back to 2:00 while the server converts. Before the skip it plays for ten
  seconds and stays paused for ten seconds, to measure what each costs.
- **`resume`** continues a partly watched episode. On Plex it then skips to the end and starts the
  next one, because the app offers Up Next only there.
- **`films`** starts an HDR, an AV1 and an MPEG-2 film at Original quality and skips 30 seconds ahead in
  each. It resumes the MPEG-2 one. Servers copy or convert these in ways the H.264 film never needs. When
  the app asks whether to convert the video, the wait for that question is its own `ask` step, and the
  start is timed from the answer.
- **`long`** starts a two-hour MPEG-2 film and jumps to 40:00. Servers list every segment of a
  converted film, so this shows what length costs. Add `--mbps 20` or `--mbps 10` to see it.
- **`dropout`** runs only when named. It plays a film converted at 8 Mbps and cuts the connection for
  `--outage` seconds, after a normal start and again after a jump. It reports the seconds buffered, how
  long the film froze and whether it went on by itself, and saves pictures.

`--quality 8000` starts playback converted. `--mbps 20` limits the connection to 20 Mbps, shared by all
requests. It is a separate lane and never part of the hosted, smoke or affected suites.

The Mac must stay unlocked. This script, `fixture-app-check.py` and `codec-check.py` click through the
real app, and macOS hides windows from them while the screen is locked. They stop with a message if it
is.

```sh
scripts/fixture-servers.py reset
scripts/fixture-benchmark.py --name before
# make the change
scripts/fixture-servers.py reset
scripts/fixture-benchmark.py --compare build/fixture-benchmark/before.json
```

A small proxy between the app and each server adds 40 ms to every request, so extra round trips show
up as time, and counts the requests. Request and repeat counts barely vary between runs, even on a
busy Mac, so treat a change in them as real. `chain` is the most requests in a step that ran strictly
one after another. Each costs a full round trip, so a long chain is what makes a distant server feel
slow. `--trace` lists the requests of each playback wait in order.

Times come from the app's own performance spans. A seek or quality change ends when the player's clock
moves on at the new position, not when it first shows it. Times that start with `whole` run from the
app's launch or the press to the end of the last span the viewer waits for, so they include work that
no single span covers. Times that start with `moving` run from the press until the player's clock has
really moved on from where the step lands. Trust those over the app's own report: a resume once
reported 0.7 seconds while the first frame stayed frozen for up to 7 (#678). The clock updates twice a
second, so they can read up to half a second high. Compare times only on the same Mac under similar load. A slow result never fails
the command. The saved JSON keeps the value of every run.

The `playing`, `paused` and `idle` lines show the app's own CPU, wakeups and disk writes. macOS decodes
video in helper processes, which are not counted. `seconds stalled` is how far the player's clock fell
behind, read in whole seconds. `footprint` is the memory system limits count. `resident` also includes
freed pages macOS can take back.

Results stay in the ignored `build/fixture-benchmark/` directory, with tokens and session values
removed from the recorded requests. The numbers describe a Mac on loopback. They do not replace
device, tvOS, memory or energy measurements.

## Optional live-server checks

Live probes are opt-in and must stay secret-gated. They validate real Plex/Jellyfin/Emby wire
behavior without committing tokens, URLs, item IDs, media titles, or logs. Run
`scripts/live-probe.sh --list` or `scripts/live-probe.sh <probe-name>` to inspect and invoke
wrapped PMSKit probes (see [Scripts](SCRIPTS.md)). Keep their env files gitignored and review
generated output before sharing.

## Physical-device checks

Use real hardware for behavior the simulator cannot prove reliably. Follow the canonical
[Apple Vision Pro install](DEVELOPMENT.md#physical-apple-vision-pro-install) or
[iPhone/iPad install](DEVELOPMENT.md#physical-iphone-or-ipad-install) procedure first. Use Apple
Vision Pro for visionOS media-plane and immersive/Cinema checks; use physical iPhone/iPad hardware
for mobile background playback, PiP/AirPlay, cellular-transfer policy, Control Center/lock-screen
behavior, and App Intents/Spotlight invocation. Physical Apple TV is still required for Siri
Remote, HDR, HDMI, audio-route, and long-play cells in [TVOS.md](TVOS.md) and the
[manual validation checklist](https://github.com/jlipworth/Labstream/blob/main/TESTING-CHECKLIST.md);
there is no `deploy-tvos` helper yet, so those cells stay open until a physical
deploy/acceptance path exists. Simulator evidence cannot close them.

- AVPlayer media-plane rendering, especially on Apple Vision Pro;
- immersive/Cinema presentation on visionOS;
- background, locked, off-head, and cellular download scheduling;
- audio route/interruption behavior;
- Spotlight, Shortcuts, and App Intents end-to-end;
- [physical Siri Remote navigation](TVOS.md#what-simulator-evidence-cannot-prove), HDR/HDMI and
  audio routing on an Apple TV running the TestFlight build.

For the Mac target, use a real signed-in host session for keyboard/fullscreen behavior, menu
commands, system media keys, live playback, and download reconciliation. Record the exact build
and whether it came from the local host helper, TestFlight or the App Store.

Semantic macOS Accessibility runs (`scripts/agent-macos-run.sh` / `scripts/agent-macos-ax-driver.swift`)
require an unlocked interactive Mac session with Accessibility and Screen Recording
permission for the invoking process. The driver checks both without prompting and reports
missing permission as blocked. It activates the exact app process through Accessibility and
captures only its window.

When a headset-only bug is reproduced, collect a bounded bundle with
`scripts/headset-evidence.sh` before trying ad hoc log collection, then triage it first with
`scripts/diagnostics-summarize.py <bundle> --auto-baseline`. Read `analysis/triage.md` and
`analysis/summary.json` before raw artifacts; open only a named, bounded source window when those
summaries leave a specific causal question. For later pulls, review the baseline delta reported in
those summaries and `analysis/novel-events.jsonl` instead of re-reading whole diagnostic directories
or broad unified logs.

## Private release media corpus

Synthetic codec, channel-layout and native-control regressions that need no media server are
covered by [Headless playback testing](HEADLESS-PLAYBACK-TESTING.md).

Use the [private media corpus workflow](MEDIA-CORPUS-TESTING.md) to inventory
observed codec/container/audio/subtitle combinations and choose bounded release cases.
The metadata scanner is read-only, resumable, and requires gitignored output; its unit
tests run in the existing repository-hygiene CI lane. It does not download media or
prove playback support. Full live-library playback is not a per-commit requirement.

Backend-specific packaging, exact-source probe rules, frame-review and transition-evidence
requirements, opt-in authentication, and future release-CI constraints are documented in
[Private media corpus testing](MEDIA-CORPUS-TESTING.md#verified-findings-and-current-limits).
