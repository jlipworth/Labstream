# Native macOS CI

Labstream keeps its portable Linux Woodpecker pipelines and adds a separate
native Apple Silicon lane for Xcode-only validation. Mac agents with the required
labels are enrolled. The lane stays manual until the
[activation checklist](#activation-checklist) is complete.

## Rollout state and trust boundary

`.woodpecker/macos.yml` is deliberately restricted to a manual build of
`main` and requires all of these agent labels:

```yaml
platform: darwin/arm64
backend: local
purpose: mac-ci
```

The Woodpecker local backend runs repository commands directly on the host; it
is not a container security boundary. Do not add `pull_request` events. In
particular, fork code must never execute on this runner. Owner-controlled push
events may be considered only after enrollment, host isolation, cleanup, and
repository trust have been validated on the real machine.

`.woodpecker/tla.yml` uses the same labels and the same manual, `main`-only
trigger for the TLA+ model check (`scripts/check-tla-specs.sh` and
`scripts/check-tla-drift.py`). It needs Homebrew `openjdk` on the runner and
fails with a message when no JDK is found. `.woodpecker/hygiene.yml` validates
these files and `.woodpecker/codecs.yml` with `scripts/validate-macos-pipeline.py`.

## What the job proves

`scripts/ci-macos-apple-platforms.sh` checks one commit, one platform at a time:

| Platform | App build | App-hosted tests |
| --- | --- | --- |
| `pmskit` | – | The package's own tests, without the live probes |
| `visionos` | `Labstream` | None exist yet |
| `macos` | `LabstreamMac` | On the Mac itself |
| `iphone` | `LabstreamMobile`, for iPhone and iPad | On an iPhone simulator |
| `tvos` | `LabstreamTV` | On an Apple TV simulator |

- **Same commands as elsewhere.** The builds and tests are lanes of `scripts/native-test-matrix.py`, with
  the usual [time limits](TESTING-STRATEGY.md#time-limits-for-test-runs). A build may take 15 minutes, and
  a question to Xcode or the simulators 2 minutes, so nothing can hang while the run holds the Mac.
- **One turn.** The run holds the [Xcode lease](DEVELOPMENT.md#shared-xcode-host-lease) from start to end, or
  uses its caller's.
- **One simulator.** It sets up this checkout's own simulator, boots it only when no other one is on, and
  shuts it down before it goes on. It leaves the simulators of platforms you didn't select alone. It deletes
  a simulator that it created itself. After an interruption, the next run does that. If the deletion fails,
  the table says so, the run fails and the next run tries again.
- **Every result.** A failure doesn't stop the other platforms. The run ends with one table, also saved as
  `summary.txt`. It exits with 1 when anything failed or was skipped, or when no test passed in a test run.
  The table counts single tests that were skipped, but they don't fail the run. A missing tool or SDK
  stops the run before it starts.

## Check main on a shared Mac

After a batch of merges, run this from a clean checkout of `main`. It waits for its turn, then
holds the Mac for about 10 minutes.

```bash
./scripts/ci-macos-apple-platforms.sh
```

Choose platforms to repeat a failure or to keep the turn short. `--platform` also takes a comma-separated list:

```bash
./scripts/ci-macos-apple-platforms.sh --platform macos --platform iphone
```

It needs 100 GB free by default. Set `MACOS_CI_MIN_FREE_GB` on a Mac with less.

## Evidence and cleanup

Logs, toolchain facts and the test runs' `.xcresult` bundles go to `build/ci-macos/<run>/evidence`. Build
output is removed after each platform and when the run is interrupted. If the script is killed before it can
do that, the next run removes it. It cleans only folders with the `.ci-macos-run` file that the script puts
in each run's folder, and never follows a link. The PMSKit tests build in `PMSKit/.build`, as they do outside CI. Each log
is cut to its last `MACOS_CI_MAX_LOG_MB` (default 10), and an `.xcresult` larger than
`MACOS_CI_MAX_RESULT_MB` (default 250) is deleted and fails the run. `MACOS_CI_OUTPUT_DIR` overrides the
run's directory, which must not hold `evidence` or `work` yet. The Woodpecker workflow sets `MACOS_CI_ARTIFACT_ROOT` to the runner-owned
persistent artifact directory. Runs there older than seven days are deleted and at most ten are retained.
These defaults can be tightened with `MACOS_CI_RETENTION_DAYS` and `MACOS_CI_MAX_RUNS`.

This is deliberately runner-local retention, not a claim that Woodpecker has a
built-in artifact store. Off-host upload remains disabled until an existing
S3-compatible destination and scoped credentials are selected. The local
backend would also need a trusted uploader executable installed on the host;
no storage secrets belong in this repository.

The workflow never requests signing, provisioning, a developer identity,
physical devices, TestFlight, or App Store access.

The app-hosted tests have not run on an enrolled agent yet. They start the real Mac app and simulators, so
the agent may need a logged-in desktop session, as for [codec playback](#codec-playback). Simulator use,
cancellation and cleanup must be validated there before the lane is used routinely.

## Codec playback

`.woodpecker/codecs.yml` runs the [codec check](TESTING-STRATEGY.md#codec-check): it plays short
clips of the codecs found in films, TV and music from local Plex, Jellyfin and Emby servers in the
real Mac app. It has the same labels and trust boundary as the other native jobs. It runs only when
a manual pipeline on `main` sets `CODEC_SET`, and the build and TLA+ jobs skip that pipeline:

```sh
woodpecker-cli pipeline create --branch main --var CODEC_SET=all jlipworth/Labstream
```

The job opens real windows, so it needs more from the runner than a build does:

- Docker, for the servers and for making the clips;
- the agent running inside a logged-in, unlocked desktop session, not as a background daemon;
- Accessibility and Screen Recording permission for the agent, granted once by hand;
- about 10 GB free for the server images, clips and one Mac build.

Without the permissions the check stops with `Blocked` and never reports a pass. This job has not
run on an enrolled agent yet. Until it has, run the same command on a development Mac.

## Runner prerequisites

The runner-provisioning repository owns:

- Xcode 27.1 or newer and its first-launch components (the iOS 27.1 SDK is required for the
  iPhone Duo layout; visionOS, tvOS and macOS still build on the bundled 27.0 SDKs);
- current iOS/iPadOS, tvOS and visionOS simulator SDKs, and iOS and tvOS runtimes for the app-hosted tests;
- Git, Swift, Xcode Command Line Tools, and at least 100 GB free space;
- the Woodpecker agent and mandatory labels;
- one-workflow concurrency and workspace retention limits.

Check a prepared host without compiling:

```bash
./scripts/ci-macos-apple-platforms.sh --preflight
```

For local diagnosis, the free-space threshold can be changed explicitly and
build state can be retained:

```bash
MACOS_CI_MIN_FREE_GB=20 \
MACOS_CI_KEEP_BUILD_DIRS=true \
./scripts/ci-macos-apple-platforms.sh
```

Those overrides are diagnostic controls and should not be set in routine CI.

## Activation checklist

Before changing the pipeline beyond manual/main-only:

- confirm the agent advertises exactly the required labels and runs as the
  non-admin CI account;
- confirm an unlabelled job cannot schedule on the Mac;
- run the preflight and this workflow from a trusted `main` revision;
- verify `.xcresult` and logs are collected and bounded;
- interrupt a build and prove the isolated work directories are removed;
- confirm no personal home, Keychain, signing, or device credentials enter the
  job environment;
- keep fork pull requests permanently excluded.

The portable hygiene workflow runs `scripts/validate-macos-pipeline.py`. It
requires all three exact labels, a manual-only event and the `main` branch. It
is a review regression check, not an agent-side event filter. Woodpecker must
continue to require approval for fork pipelines, and fork pipelines must never
be approved for execution while the native agent is eligible.
