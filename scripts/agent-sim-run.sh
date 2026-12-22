#!/usr/bin/env bash
set -euo pipefail
lease_original_args=("$@")

usage() {
  cat <<'USAGE'
Usage: scripts/agent-sim-run.sh <scenario> [options]

Scenarios:
  launch-home-passive        Build/install/launch visionOS app, capture video/screenshots/logs/run.json.
  launch-fixture-home-passive
                             Same evidence loop with a credential-free synthetic fixture.

Options:
  --skip-build               Reuse this worktree's last visionOS agent build.
  --duration SECONDS         Positive whole seconds to record after launch. Default: 8.
  --artifact-root PATH       Artifact root. Default: artifacts/agent-sim-runs.
  --keep-booted              Do not shut down the visionOS worktree simulator after the run.
  --allow-simulator          Required assertion that the caller owns the simulator lease.
  --fixture browse|player|offline  Fixture scenario only. Default: browse.
  --launch-arg ARG           launch-fixture-home-passive only: extra --ui-testing-* capture-route
                             argument or plain value (repeatable), e.g. --ui-testing-initial-tab.

Exit codes:
  0 passed with artifacts
  1 scenario failed with artifacts
  2 blocked by missing simulator/build/app precondition
  75 timed out waiting for the Xcode lease
USAGE
}

scenario="${1:-}"
case "$scenario" in -h|--help) usage; exit 0 ;; esac
[ -n "$scenario" ] || { usage >&2; exit 2; }
shift || true

skip_build=0
duration=8
artifact_root="artifacts/agent-sim-runs"
shutdown_on_exit=1
allow_simulator=0
extra_launch_args=()
fixture=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --fixture)
      [[ ${2:-} == browse || ${2:-} == player || ${2:-} == offline ]] || {
        echo "Expected --fixture browse|player|offline" >&2; exit 2
      }
      fixture=$2; shift 2 ;;
    --launch-arg)
      [[ -n ${2:-} ]] || { echo "missing --launch-arg value" >&2; exit 2; }
      extra_launch_args+=("$2"); shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    --duration) duration="${2:-}"; [ -n "$duration" ] || { echo "missing --duration value" >&2; exit 2; }; shift 2 ;;
    --artifact-root) artifact_root="${2:-}"; [ -n "$artifact_root" ] || { echo "missing --artifact-root value" >&2; exit 2; }; shift 2 ;;
    --keep-booted) shutdown_on_exit=0; shift ;;
    --allow-simulator) allow_simulator=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ $duration =~ ^[1-9][0-9]*$ ]] || { echo "Duration must be a positive integer." >&2; exit 2; }
case "$scenario" in
  launch-home-passive|launch-fixture-home-passive) ;;
  *) echo "unknown scenario: $scenario" >&2; usage >&2; exit 2 ;;
esac
if [[ $scenario == launch-fixture-home-passive ]]; then
  fixture=${fixture:-browse}
elif [[ -n $fixture ]] || ((${#extra_launch_args[@]} > 0)); then
  echo "--fixture and --launch-arg require launch-fixture-home-passive" >&2; exit 2
fi
for arg in ${extra_launch_args[@]+"${extra_launch_args[@]}"}; do
  [[ $arg =~ ^--ui-testing-[a-z0-9-]+$ || $arg =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || {
    printf 'Rejected launch argument: %s\n' "$arg" >&2; exit 2;
  }
  [[ $arg != --ui-testing-backend && $arg != --ui-testing-fixture ]] || {
    printf 'The visionOS fixture runner sets %s itself.\n' "$arg" >&2; exit 2;
  }
done
[ "$allow_simulator" -eq 1 ] || {
  echo "Refusing to boot a simulator without --allow-simulator (lease assertion)." >&2
  exit 2
}

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
# shellcheck source=scripts/agent-simulator-common.sh
source scripts/agent-simulator-common.sh
# Hold the same host lease across build/install/UI/teardown, not just compilation.
if ! python3 "$repo_root/scripts/xcodebuild-lease.py" held; then
  exec python3 "$repo_root/scripts/xcodebuild-lease.py" run --lane agent-sim-run -- "$repo_root/scripts/agent-sim-run.sh" "${lease_original_args[@]}"
fi
derived_data="$repo_root/build/DerivedData-agent-visionos"

simid=$(scripts/worktree-sim.sh --platform visionos id) || { echo "failed to resolve visionOS worktree simulator" >&2; exit 2; }
commit=$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
timestamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$artifact_root"
# A retry in the same second must never inherit a previous run's captures.
outdir=$(mktemp -d "$artifact_root/${timestamp}-${scenario}-XXXXXX")
outdir=$(cd "$outdir" && pwd -P)
notes="$outdir/notes.md"
status="failed"
boot_requested=0
video_pid=""
capture_display=
system_log=sim.log
build_started=0
app=""
app_pid=""
log_start=""
tail_collected=0
launch_exit_code=""

log_note() { printf '%s\n' "$*" | tee -a "$notes"; }

# shellcheck disable=SC2329 # Called by the EXIT trap.
write_run_json() {
  OUTDIR="$outdir" SCENARIO="$scenario" STATUS="$status" EXIT_CODE="$1" SIMID="$simid" \
    COMMIT="$commit" STARTED_AT="$timestamp" DURATION="$duration" SKIP_BUILD="$skip_build" \
    SHUTDOWN="$shutdown_on_exit" APP_PATH="$app" APP_PID="$app_pid" LAUNCH_CODE="$launch_exit_code" \
    FIXTURE="$fixture" python3 - <<'PY'
import json, os, time
from pathlib import Path

env = os.environ
out = Path(env["OUTDIR"])
args = out / "launch-args.txt"
fixture = env["SCENARIO"] == "launch-fixture-home-passive"
payload = {
    "schemaVersion": 1,
    "platform": "visionos",
    "scenario": env["SCENARIO"],
    "driver": "simctl-passive-fixture" if fixture else "simctl-passive-launch",
    "status": env["STATUS"],
    "exitCode": int(env["EXIT_CODE"]),
    "humanAssistRequired": False,
    "simulatorUDID": env["SIMID"],
    "commit": env["COMMIT"],
    "startedAt": env["STARTED_AT"],
    "endedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "durationSeconds": int(env["DURATION"]),
    "buildSkipped": env["SKIP_BUILD"] == "1",
    "shutdownOnExit": env["SHUTDOWN"] == "1",
    "appPath": env["APP_PATH"],
    "appPID": int(env["APP_PID"]) if env["APP_PID"].isdigit() else None,
    "launchExitCode": int(env["LAUNCH_CODE"]) if env["LAUNCH_CODE"] else None,
    "launchArguments": args.read_text().splitlines() if args.exists() else [],
    "artifacts": {
        "notes": str(out / "notes.md"),
        "bootLog": str(out / "boot.log"),
        "screenStart": str(out / "screen-start.png"),
        "screenEnd": str(out / "screen-end.png"),
        "screenRecording": str(out / "screen-recording.mp4"),
        "appLog": str(out / "app.log"),
        "simLog": str(out / "sim.log"),
        "xcodebuildLog": str(out / "xcodebuild.log"),
        "installLog": str(out / "install.log"),
        "launchLog": str(out / "launch.log"),
    },
}
payload["artifacts"] = {key: path for key, path in payload["artifacts"].items() if Path(path).is_file()}
if fixture:
    payload.update(fixture=env["FIXTURE"], backend="plex")
(out / "run.json").write_text(json.dumps(payload, indent=2) + "\n")
PY
}

# shellcheck disable=SC2329 # Registered as the EXIT trap below.
cleanup() {
  local ec=$?
  stop_recording || true
  if [[ -n $log_start && $tail_collected == 0 ]]; then
    collect_tail_artifacts || true
  fi
  if [[ $shutdown_on_exit == 1 && $boot_requested == 1 ]]; then
    log_note "Shutting down simulator $simid."
    xcrun simctl shutdown "$simid" >/dev/null 2>&1 || true
  fi
  write_run_json "$ec"
}
trap cleanup EXIT

log_note "# Agent simulator run: $scenario"
log_note "- simulator: $simid"
log_note "- commit: $commit"
log_note "- artifact dir: $outdir"

if ! check_simulator_available; then
  log_note "Simulator unavailable for this run."
  status="blocked"
  exit 2
fi

log_note "Booting simulator if needed..."
boot_requested=1
scripts/run-bounded-command.py --timeout 180 --output "$outdir/boot.log" -- \
  xcrun simctl bootstatus "$simid" -b || {
    log_note "Simulator did not finish booting. See boot.log."
    status="blocked"
    exit 2
  }

if [ "$skip_build" -eq 0 ]; then
  log_note "Building Labstream for simulator..."
  rm -rf "$derived_data"
  build_started=$(date +%s)
  scripts/run-bounded-command.py --timeout 600 --output "$outdir/xcodebuild.log" -- \
    scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj -scheme Labstream \
    -destination "platform=visionOS Simulator,id=$simid" \
    -configuration Debug -derivedDataPath "$derived_data" \
    build CODE_SIGNING_ALLOWED=NO -quiet || {
      log_note "Build failed. See xcodebuild.log."
      exit 1
    }
else
  log_note "Skipping build by request."
fi

app="$derived_data/Build/Products/Debug-xrsimulator/Labstream.app"
log_note "Installing $app"
install_simulator_build "$app" "$build_started" || {
  code=$?
  [[ $code != 2 ]] || status="blocked"
  log_note "Simulator installation or product verification failed."
  exit "$code"
}

log_note "Launching Labstream..."
launch_args=()
if [ "$scenario" = "launch-fixture-home-passive" ]; then
  launch_args=(--ui-testing --ui-testing-backend plex --ui-testing-fixture "$fixture"
    ${extra_launch_args[@]+"${extra_launch_args[@]}"})
  printf '%s\n' "${launch_args[@]}" >"$outdir/launch-args.txt"
fi
log_start=$(date '+%Y-%m-%d %H:%M:%S')
launch_exit_code=0
scripts/run-bounded-command.py --timeout 60 --output "$outdir/launch.log" -- \
  xcrun simctl launch --terminate-running-process "$simid" org.labstream.Labstream \
  ${launch_args[@]+"${launch_args[@]}"} || launch_exit_code=$?
if [ "$launch_exit_code" -ne 0 ]; then
  log_note "Launch failed. See launch.log."
  exit 1
fi
app_pid=$(awk '$1 == "org.labstream.Labstream:" {print $2}' "$outdir/launch.log")
[[ $app_pid =~ ^[1-9][0-9]*$ ]] || { log_note "No app PID in launch.log."; exit 1; }
sleep 2

capture_screen start "$capture_display" || { log_note "Initial screenshot failed."; exit 1; }
log_note "Starting video recording..."
start_recording
sleep 1

sleep "$duration"
stop_recording || { log_note "Video recording ended early or failed to finalize."; exit 1; }
collect_tail_artifacts || { log_note "Final screenshot or log collection failed."; exit 1; }
verify_simulator_process || { log_note "The launched process is no longer running."; exit 1; }

status="passed"
log_note "Scenario passed."
exit 0
