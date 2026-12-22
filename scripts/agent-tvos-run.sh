#!/usr/bin/env bash
# Bounded, credential-free tvOS simctl and XCUITest/XCUIRemote evidence runner.
set -euo pipefail
lease_original_args=("$@")

usage() {
  cat <<'USAGE'
Usage: scripts/agent-tvos-run.sh <scenario> --allow-simulator [options]

Scenarios:
  fixture-home-passive   Build/install/launch the synthetic Home and capture it without input.
  fixture-home-semantic  Launch and drive the synthetic Home-to-detail journey.
  fixture-player-basic   Exercise deterministic local playback chrome and Back behavior.

Options:
  --artifact-root PATH  Default: artifacts/agent-platform-runs.
  --keep-booted         Leave the leased simulator booted after the run.
  --allow-simulator     Required assertion that the caller owns the one-simulator lease.
  fixture-home-passive only:
  --fixture browse|player  Debug fixture kind. Default: browse.
  --launch-arg ARG      Extra --ui-testing-* capture-route argument or plain value (repeatable).
  --skip-build          Reuse the last passive build (still installs and verifies the executable).
  --duration SECONDS    Settle time after launch before the capture. Default: 5.

Exit codes: 0 passed, 1 failed, 2 blocked/precondition missing.
USAGE
}

scenario=${1:-}
if [[ -z $scenario || $scenario == -h || $scenario == --help ]]; then usage; exit 0; fi
[[ $scenario == fixture-home-passive || $scenario == fixture-home-semantic || $scenario == fixture-player-basic ]] || {
  usage >&2; exit 2;
}
shift

artifact_root=artifacts/agent-platform-runs
allow_simulator=0
keep_booted=0
fixture=browse
extra_launch_args=()
skip_build=0
duration=5
while (($#)); do
  case "$1" in
    --fixture) fixture=${2:-}; shift 2 ;;
    --launch-arg) extra_launch_args+=("${2:-}"); shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    --duration) duration=${2:-}; shift 2 ;;
    --artifact-root) artifact_root=${2:-}; shift 2 ;;
    --allow-simulator) allow_simulator=1; shift ;;
    --keep-booted) keep_booted=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ $duration =~ ^[1-9][0-9]*$ ]] || { printf 'Duration must be a positive integer.\n' >&2; exit 2; }
[[ $fixture == browse || $fixture == player ]] || {
  printf 'Unsupported tvOS fixture: %s\n' "$fixture" >&2; exit 2;
}
if [[ $scenario != fixture-home-passive ]] && { [[ $fixture != browse ]] ||
  ((${#extra_launch_args[@]} > 0)) || ((skip_build == 1)); }; then
  printf -- '--fixture, --launch-arg and --skip-build apply to fixture-home-passive only.\n' >&2
  exit 2
fi
for arg in ${extra_launch_args[@]+"${extra_launch_args[@]}"}; do
  [[ $arg =~ ^--ui-testing-[a-z0-9-]+$ || $arg =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || {
    printf 'Rejected launch argument: %s\n' "$arg" >&2; exit 2;
  }
  [[ $arg != --ui-testing-backend && $arg != --ui-testing-fixture ]] || {
    printf 'Use --fixture instead of %s.\n' "$arg" >&2; exit 2;
  }
done
((allow_simulator == 1)) || {
  printf 'Refusing to boot a simulator without --allow-simulator (lease assertion).\n' >&2
  exit 2
}

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
# shellcheck source=scripts/agent-simulator-common.sh
source scripts/agent-simulator-common.sh
# Hold the same host lease across build/install/UI/teardown, not just compilation.
if ! python3 "$repo_root/scripts/xcodebuild-lease.py" held; then
  exec python3 "$repo_root/scripts/xcodebuild-lease.py" run --lane agent-tvos-run -- "$repo_root/scripts/agent-tvos-run.sh" "${lease_original_args[@]}"
fi
simid=$(scripts/worktree-sim.sh --platform tvos id) || {
  printf 'No worktree-owned tvOS simulator. Acquire the lease before setup.\n' >&2
  exit 2
}
check_simulator_available || exit 2

timestamp=$(date -u +%Y%m%dT%H%M%SZ)
started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log_start=$(date '+%Y-%m-%d %H:%M:%S')
mkdir -p "$artifact_root"
outdir=$(mktemp -d "$artifact_root/$timestamp-tvos-$scenario-XXXXXX")
outdir=$(cd "$outdir" && pwd -P)
derived_data="$repo_root/build/DerivedData-agent-tvos-ui"
screen_checkpoint=
video_pid=
tail_collected=0
build_started=0
system_log=simulator.log
status=failed
result_code=1
blocker=
app_pid=
capture_display=

write_result() {
  OUTDIR="$outdir" STATUS="$status" RESULT_CODE="$result_code" SCENARIO="$scenario" \
    SIMID="$simid" STARTED_AT="$started_at" BLOCKER="$blocker" APP_PID="$app_pid" FIXTURE="$fixture" \
    SCREEN_CHECKPOINT="$screen_checkpoint" COMMIT="$(git rev-parse HEAD)" python3 - <<'PY'
import json, os
out = os.environ["OUTDIR"]
passive = os.environ["SCENARIO"] == "fixture-home-passive"
artifacts = {
    "screenStart": f"{out}/screen-start.png",
    "screenEnd": f"{out}/screen-end.png",
    "screenCheckpoint": os.environ["SCREEN_CHECKPOINT"],
    "screenRecording": f"{out}/screen-recording.mp4",
    "appLog": f"{out}/app.log",
    "simulatorLog": f"{out}/simulator.log",
    "buildLog": f"{out}/xcodebuild.log",
}
summary = None
if passive:
    artifacts.update(installLog=f"{out}/install.log", launchLog=f"{out}/launch.log",
                     launchArguments=f"{out}/launch-args.txt")
else:
    try:
        with open(f"{out}/test-summary.json") as handle:
            summary = json.load(handle)
        artifacts["testSummary"] = f"{out}/test-summary.json"
    except (OSError, json.JSONDecodeError):
        pass
    artifacts.update(testResult=f"{out}/Test.xcresult", attachments=f"{out}/attachments")
payload = {
    "schemaVersion": 1,
    "platform": "tvos",
    "scenario": os.environ["SCENARIO"],
    "status": os.environ["STATUS"],
    "exitCode": int(os.environ["RESULT_CODE"]),
    "simulatorUDID": os.environ["SIMID"],
    "commit": os.environ["COMMIT"],
    "startedAt": os.environ["STARTED_AT"],
    "driver": "simctl-passive-fixture" if passive else "xcuitest-xcuiremote",
    "credentialPolicy": "synthetic-fixture-only",
    "blocker": os.environ["BLOCKER"] or None,
    "assertions": None if summary is None else {
        "result": summary.get("result"),
        "passedTests": summary.get("passedTests"),
        "failedTests": summary.get("failedTests"),
    },
    "artifacts": {key: path for key, path in artifacts.items()
                  if os.path.isfile(path) or (os.path.isdir(path) and os.listdir(path))},
}
if passive:
    payload["fixture"] = os.environ["FIXTURE"]
    payload["backend"] = "plex"
    payload["appPID"] = int(os.environ["APP_PID"]) if os.environ["APP_PID"].isdigit() else None
with open(f"{out}/run.json", "w") as handle:
    json.dump(payload, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

cleanup() {
  local ec=$?
  stop_recording || true
  if ((tail_collected == 0)); then collect_tail_artifacts || true; fi
  ((keep_booted == 1)) || xcrun simctl shutdown "$simid" >/dev/null 2>&1 || true
  if ((ec != 0)) && ((result_code == 0)); then result_code=$ec; status=failed; fi
  write_result
}
trap cleanup EXIT

scripts/run-bounded-command.py --timeout 180 --output "$outdir/boot.log" -- \
  xcrun simctl bootstatus "$simid" -b

if [[ $scenario == fixture-home-passive ]]; then
  derived_data="$repo_root/build/DerivedData-agent-tvos-passive"
  if ((skip_build == 0)); then
    rm -rf "$derived_data"
    build_started=$(date +%s)
    scripts/run-bounded-command.py --timeout 300 --output "$outdir/xcodebuild.log" -- \
      scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj -scheme LabstreamTV \
      -configuration Debug -destination "platform=tvOS Simulator,id=$simid" \
      -derivedDataPath "$derived_data" build CODE_SIGNING_ALLOWED=NO
  else
    printf 'skip-build: reusing %s\n' "$derived_data" >"$outdir/xcodebuild.log"
  fi
  app_path="$derived_data/Build/Products/Debug-appletvsimulator/Labstream.app"
  install_simulator_build "$app_path" "$build_started" || { result_code=$?; exit "$result_code"; }
  capture_screen start "$capture_display"
  start_recording
  launch_args=(--ui-testing --ui-testing-backend plex --ui-testing-fixture "$fixture"
    ${extra_launch_args[@]+"${extra_launch_args[@]}"})
  printf '%s\n' "${launch_args[@]}" >"$outdir/launch-args.txt"
  log_start=$(date '+%Y-%m-%d %H:%M:%S')
  scripts/run-bounded-command.py --timeout 60 --output "$outdir/launch.log" -- \
    xcrun simctl launch --terminate-running-process "$simid" org.labstream.Labstream "${launch_args[@]}"
  app_pid=$(awk '$1 == "org.labstream.Labstream:" {print $2}' "$outdir/launch.log")
  sleep "$duration"
  finish_recording
  verify_simulator_process
  status=passed
  result_code=0
  printf 'PASS: %s\n' "$outdir"
  exit 0
fi

selectors=()
expected_passes=2
if [[ $scenario == fixture-home-semantic ]]; then
  checkpoint_label="TV leaf detail"
  selectors+=(
    -only-testing:LabstreamTVUITests/LabstreamTVLaunchTests/testAppLaunches
    -only-testing:LabstreamTVUITests/LabstreamTVLaunchTests/testRemoteBrowsesFromFixtureHomeIntoDetailAndBack
  )
else
  checkpoint_label="basic playback chrome revealed"
  selectors+=(
    -only-testing:LabstreamTVUITests/LabstreamTVPlayerTests/testBasicPlaybackRevealAndExit
  )
  expected_passes=1
fi

rm -rf "$derived_data"
capture_screen start "$capture_display"
start_recording
set +e
scripts/run-bounded-command.py --timeout 300 --output "$outdir/xcodebuild.log" -- \
  scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj -scheme LabstreamTV \
  -testPlan LabstreamTVUITests -destination "platform=tvOS Simulator,id=$simid" \
  -derivedDataPath "$derived_data" -resultBundlePath "$outdir/Test.xcresult" \
  "${selectors[@]}" -collect-test-diagnostics never -parallel-testing-enabled NO test CODE_SIGNING_ALLOWED=NO -enableCodeCoverage NO
test_code=$?
set -e
evidence_code=0
finish_recording || evidence_code=$?

screen_checkpoint=$(export_test_checkpoint "$expected_passes" "$checkpoint_label") || evidence_code=1
[[ $test_code -eq 0 && $evidence_code -eq 0 ]] || {
  if [[ $test_code -eq 124 ]]; then
    status=blocked
    blocker=xcodebuild-test-log-finalization-timeout
    result_code=2
    exit 2
  fi
  result_code=$test_code
  ((result_code != 0)) || result_code=1
  exit "$result_code"
}
status=passed
result_code=0
printf 'PASS: %s\n' "$outdir"
