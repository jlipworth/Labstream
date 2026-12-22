#!/usr/bin/env bash
# Bounded credential-free iPhone/iPad/iPhone Duo agent scenario runner.
#
# Passive launches use simctl. Semantic runs use the requested backend's XCUITest.
# Never run without the repository's simulator lease.
set -euo pipefail
lease_original_args=("$@")

usage() {
  cat <<'USAGE'
Usage: scripts/agent-mobile-run.sh <iphone|iphone69|ipad|duo> <scenario> --allow-simulator [options]

Platforms resolve this worktree's simulator through scripts/worktree-sim.sh --platform <platform>:
iphone (default 6.3-inch lane), iphone69 (6.9-inch Pro Max lane), ipad, or duo (iPhone Duo).

Scenarios:
  fixture-home-passive    Launch fixture and collect passive evidence.
  fixture-detail-semantic Run the durable accessibility-targeted XCUITest and collect evidence.

Options:
  --backend plex|jellyfin|emby  Synthetic browse lane. Default: plex.
  --duration SECONDS            Recording/settle time after launch. Default: 5.
  --artifact-root PATH          Default: artifacts/agent-platform-runs.
  --keep-booted                 Leave the leased simulator booted after the run.
  --allow-simulator             Required assertion that the caller owns the one-simulator lease.
  Passive-only options:
  --fixture browse|player|offline  Debug fixture kind. Default: browse.
  --launch-arg ARG              Extra fixture launch argument (repeatable). Only --ui-testing-*
                                flags and their plain values are accepted.
  --skip-build                  Reuse this platform's last agent build (still installs and
                                verifies the installed executable).
  --duo-display outer|inner     iPhone Duo only. outer (default) captures the folded 1398x2034
                                display; inner starts a 669x951-point appResize session and
                                captures the Resizable display as the inner-display proxy.

Exit codes: 0 passed, 1 failed, 2 blocked/precondition missing.
USAGE
}

platform=${1:-}
scenario=${2:-}
if [[ $platform == -h || $platform == --help || -z $platform ]]; then usage; exit 0; fi
[[ $platform == iphone || $platform == iphone69 || $platform == ipad || $platform == duo ]] || {
  usage >&2; exit 2;
}
[[ $scenario == fixture-home-passive || $scenario == fixture-detail-semantic ]] || {
  usage >&2; exit 2;
}
shift 2

backend=plex
duration=5
artifact_root=artifacts/agent-platform-runs
allow_simulator=0
keep_booted=0
status_bar_overridden=0
fixture=browse
extra_launch_args=()
skip_build=0
duo_display=outer
appresize_pid=
while (($#)); do
  case "$1" in
    --fixture) fixture=${2:-}; shift 2 ;;
    --launch-arg) extra_launch_args+=("${2:-}"); shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    --duo-display) duo_display=${2:-}; shift 2 ;;
    --backend) backend=${2:-}; shift 2 ;;
    --duration) duration=${2:-}; shift 2 ;;
    --artifact-root) artifact_root=${2:-}; shift 2 ;;
    --allow-simulator) allow_simulator=1; shift ;;
    --keep-booted) keep_booted=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$backend" in
  plex) detail_test=testFixtureHomeOpensDetailSemantically ;;
  jellyfin) detail_test=testJellyfinFixtureHomeOpensDetailSemantically ;;
  emby) detail_test=testEmbyFixtureHomeOpensDetailSemantically ;;
  *) printf 'Unsupported backend: %s\n' "$backend" >&2; exit 2 ;;
esac
[[ $fixture == browse || $fixture == player || $fixture == offline ]] || {
  printf 'Unsupported fixture: %s\n' "$fixture" >&2; exit 2;
}
for arg in ${extra_launch_args[@]+"${extra_launch_args[@]}"}; do
  [[ $arg =~ ^--ui-testing-[a-z0-9-]+$ || $arg =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || {
    printf 'Rejected launch argument: %s\n' "$arg" >&2; exit 2;
  }
  [[ $arg != --ui-testing-backend && $arg != --ui-testing-fixture ]] || {
    printf 'Use --backend/--fixture instead of %s.\n' "$arg" >&2; exit 2;
  }
done
[[ $duo_display == outer || $duo_display == inner ]] || {
  printf 'Unsupported --duo-display: %s\n' "$duo_display" >&2; exit 2;
}
[[ $duo_display == outer || $platform == duo ]] || {
  printf '%s\n' '--duo-display inner requires the duo platform.' >&2; exit 2;
}
if [[ $scenario == fixture-detail-semantic ]] && {
  [[ $fixture != browse ]] || ((${#extra_launch_args[@]} > 0)) || ((skip_build == 1)) ||
  [[ $duo_display != outer ]]; }; then
  printf 'Fixture, launch-arg, skip-build and duo-display options apply to fixture-home-passive only.\n' >&2
  exit 2
fi
[[ $duration =~ ^[1-9][0-9]*$ ]] || { printf 'Duration must be a positive integer.\n' >&2; exit 2; }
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
  exec python3 "$repo_root/scripts/xcodebuild-lease.py" run --lane agent-mobile-run -- "$repo_root/scripts/agent-mobile-run.sh" "${lease_original_args[@]}"
fi
simid=$(scripts/worktree-sim.sh --platform "$platform" id) || {
  printf 'No worktree-owned %s simulator. Run worktree-sim setup only after acquiring the lease.\n' "$platform" >&2
  exit 2
}

check_simulator_available || exit 2

timestamp=$(date -u +%Y%m%dT%H%M%SZ)
started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log_start=$(date '+%Y-%m-%d %H:%M:%S')
mkdir -p "$artifact_root"
outdir=$(mktemp -d "$artifact_root/$timestamp-$platform-$scenario-$backend-XXXXXX")
outdir=$(cd "$outdir" && pwd -P)
derived_data="$repo_root/build/DerivedData-agent-$platform"
video_pid=
tail_collected=0
build_started=0
system_log=simulator.log
status=failed
result_code=1
app_path=
app_pid=
screen_checkpoint=

# The Duo has two primary displays. Choose the folded screen or the appResize window explicitly.
capture_display=
if [[ $platform == duo ]]; then
  if [[ $duo_display == inner ]]; then capture_display=resizable; else capture_display=primary; fi
fi
fixture_launch_args=(--ui-testing --ui-testing-backend "$backend" --ui-testing-fixture "$fixture"
  ${extra_launch_args[@]+"${extra_launch_args[@]}"})

write_result() {
  OUTDIR="$outdir" PLATFORM="$platform" SCENARIO="$scenario" BACKEND="$backend" \
  STATUS="$status" RESULT_CODE="$result_code" SIMID="$simid" STARTED_AT="$started_at" \
  APP_PATH="$app_path" APP_PID="$app_pid" COMMIT="$(git rev-parse HEAD)" \
  FIXTURE="$fixture" DUO_DISPLAY="$duo_display" DETAIL_TEST="$detail_test" SCREEN_CHECKPOINT="$screen_checkpoint" \
  LAUNCH_ARGS="$(printf '%s\n' "${fixture_launch_args[@]}")" python3 - <<'PY'
import json, os
out=os.environ["OUTDIR"]
artifacts={
  "screenStart": f"{out}/screen-start.png",
  "screenEnd": f"{out}/screen-end.png",
  "screenCheckpoint": os.environ["SCREEN_CHECKPOINT"],
  "screenRecording": f"{out}/screen-recording.mp4",
  "appLog": f"{out}/app.log",
  "simulatorLog": f"{out}/simulator.log",
  "buildLog": f"{out}/xcodebuild.log",
  "installLog": f"{out}/install.log",
  "launchLog": f"{out}/launch.log",
}
payload={
  "schemaVersion": 1,
  "platform": os.environ["PLATFORM"],
  "scenario": os.environ["SCENARIO"],
  "backend": os.environ["BACKEND"],
  "status": os.environ["STATUS"],
  "exitCode": int(os.environ["RESULT_CODE"]),
  "simulatorUDID": os.environ["SIMID"],
  "commit": os.environ["COMMIT"],
  "startedAt": os.environ["STARTED_AT"],
  "appPath": os.environ["APP_PATH"] if os.path.isdir(os.environ["APP_PATH"]) else None,
  "appPID": int(os.environ["APP_PID"]) if os.environ["APP_PID"].isdigit() else None,
  "driver": ("xcuitest-accessibility" if os.environ["SCENARIO"] == "fixture-detail-semantic"
             else "simctl-passive-fixture"),
  "fixture": os.environ["FIXTURE"],
  "launchArguments": os.environ["LAUNCH_ARGS"].splitlines(),
  "artifacts": {key: path for key, path in artifacts.items() if os.path.isfile(path)},
}
if os.environ["FIXTURE"] == "browse":
  backend = os.environ["BACKEND"]
  rail = "fixture-resume" if backend == "plex" else f"{backend}-fixture-resume"
  payload["semanticTargets"] = {
    "fixtureRoot": "labstream.fixture.browse.root",
    "firstHomeItem": f"labstream.home.{rail}.{backend}-orbit",
    "detailText": "A research crew follows a signal",
    "detailTextMatch": "beginsWith",
  }
if os.environ["PLATFORM"] == "duo":
  payload["duoDisplay"] = os.environ["DUO_DISPLAY"]
if os.environ["SCENARIO"] == "fixture-detail-semantic":
  payload["testMethod"] = os.environ["DETAIL_TEST"]
  for key, directory in (("testResult", "Test.xcresult"), ("attachments", "attachments")):
    path = f"{out}/{directory}"
    if os.path.isdir(path) and os.listdir(path):
      payload[key] = path
  try:
    with open(f"{out}/test-summary.json") as handle:
      summary = json.load(handle)
    payload["testSummary"] = f"{out}/test-summary.json"
    payload["assertions"] = {
      "result": summary.get("result"),
      "passedTests": summary.get("passedTests"),
      "failedTests": summary.get("failedTests"),
    }
  except (OSError, json.JSONDecodeError):
    payload["assertions"] = None
with open(f"{out}/run.json", "w") as f:
    json.dump(payload, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

cleanup() {
  local ec=$?
  stop_recording || true
  if ((tail_collected == 0)); then collect_tail_artifacts || true; fi
  if [[ -n ${appresize_pid:-} ]]; then stop_capture_process "$appresize_pid" || true; fi
  if ((status_bar_overridden == 1)); then
    xcrun simctl status_bar "$simid" clear >/dev/null 2>&1 || true
  fi
  if ((keep_booted == 0)); then xcrun simctl shutdown "$simid" >/dev/null 2>&1 || true; fi
  if ((ec != 0)) && ((result_code == 0)); then result_code=$ec; status=failed; fi
  write_result
}
trap cleanup EXIT

scripts/run-bounded-command.py --timeout 180 --output "$outdir/boot.log" -- \
  xcrun simctl bootstatus "$simid" -b
if xcrun simctl status_bar "$simid" override --time 09:41 \
    --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --operatorName '' \
    --batteryState charged --batteryLevel 100 >/dev/null 2>&1; then
  status_bar_overridden=1
fi

if [[ $scenario == fixture-detail-semantic ]]; then
  rm -rf "$derived_data-ui"
  capture_screen start "$capture_display"
  start_recording
  set +e
  scripts/run-bounded-command.py --timeout 300 --output "$outdir/xcodebuild.log" -- \
    scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj -scheme LabstreamMobile \
    -testPlan LabstreamTests -destination "platform=iOS Simulator,id=$simid" \
    -derivedDataPath "$derived_data-ui" -resultBundlePath "$outdir/Test.xcresult" \
    "-only-testing:LabstreamMobileUITests/LabstreamMobileFixtureUITests/$detail_test" \
    -collect-test-diagnostics never -parallel-testing-enabled NO \
    test CODE_SIGNING_ALLOWED=NO -enableCodeCoverage NO
  test_code=$?
  set -e
  evidence_code=0
  finish_recording || evidence_code=$?
  screen_checkpoint=$(export_test_checkpoint 1 "fixture-detail-$backend") || evidence_code=1
  app_path="$derived_data-ui/Build/Products/Debug-iphonesimulator/Labstream.app"
  [[ $test_code -eq 0 && $evidence_code -eq 0 ]] || {
    result_code=$test_code
    ((result_code != 0)) || result_code=1
    exit "$result_code"
  }
  status=passed
  result_code=0
  printf 'PASS: %s\n' "$outdir"
  exit 0
fi

if ((skip_build == 0)); then
  # Clean DerivedData so the Ld step cannot be skipped (see CLAUDE.md LINK-SKIP TRAP).
  rm -rf "$derived_data"
  build_started=$(date +%s)
  scripts/run-bounded-command.py --timeout 300 --output "$outdir/xcodebuild.log" -- \
    scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj -scheme LabstreamMobile \
    -configuration Debug -destination "platform=iOS Simulator,id=$simid" \
    -derivedDataPath "$derived_data" build CODE_SIGNING_ALLOWED=NO
else
  printf 'skip-build: reusing %s\n' "$derived_data" >"$outdir/xcodebuild.log"
fi

app_path="$derived_data/Build/Products/Debug-iphonesimulator/Labstream.app"
install_simulator_build "$app_path" "$build_started" || { result_code=$?; exit "$result_code"; }

# Recording binds to one display for its entire lifetime. The inner display only
# exists after appResize starts, so recording it at launch would capture the wallpaper.
if [[ $duo_display != inner ]]; then
  capture_screen start "$capture_display"
  start_recording
fi
log_start=$(date '+%Y-%m-%d %H:%M:%S')
scripts/run-bounded-command.py --timeout 60 --output "$outdir/launch.log" -- \
  xcrun simctl launch --terminate-running-process "$simid" org.labstream.Labstream "${fixture_launch_args[@]}"
app_pid=$(awk -F': ' '/org\.labstream\.Labstream:/{print $2}' "$outdir/launch.log" | tail -1)
if [[ $platform == duo && $duo_display == inner ]]; then
  # The simulator can return a PID before the portrait app is frontmost. Allow
  # one more attempt only for that specific startup race and the same process.
  sleep 2
  for attempt in 1 2; do
    xcrun devicectl device appResize start --device "$simid" --preferred-size 669x951 \
      >"$outdir/appresize.log" 2>&1 &
    appresize_pid=$!
    sleep 3
    if kill -0 "$appresize_pid" 2>/dev/null; then break; fi
    wait "$appresize_pid" 2>/dev/null || true
    appresize_pid=
    if ((attempt == 1)) && grep -Fq 'There is no foreground application' "$outdir/appresize.log"; then
      verify_simulator_process
      mv "$outdir/appresize.log" "$outdir/appresize-initial.log"
      continue
    fi
    printf 'The inner-display session exited before capture. See appresize.log.\n' >&2
    exit 1
  done
  capture_screen start "$capture_display"
  start_recording
fi
sleep "$duration"
[[ $app_pid =~ ^[0-9]+$ ]] || { printf 'Launch did not return an app PID.\n' >&2; exit 1; }

finish_recording
verify_simulator_process

status=passed
result_code=0
printf 'PASS: %s\n' "$outdir"
