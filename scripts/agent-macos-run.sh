#!/usr/bin/env bash
# Bounded, credential-free native macOS fixture scenario.
set -euo pipefail
lease_original_args=("$@")

usage() {
  cat <<'USAGE'
Usage: scripts/agent-macos-run.sh <fixture-home-passive|fixture-detail> [options]

Options:
  --artifact-root PATH  Default: artifacts/agent-platform-runs.
  --timeout SECONDS     AX target/assertion timeout. Default: 15.
  --skip-build          Reuse this worktree's staged isolated app.
  fixture-home-passive only:
  --fixture browse|player  Debug fixture kind. Default: browse.
  --settle SECONDS      Wait after launch before the window capture. Default: 0.
  --launch-arg ARG      Extra --ui-testing-* capture-route argument or plain value (repeatable).

Exit codes: 0 passed, 1 failed, 2 blocked/precondition missing.
USAGE
}

scenario=${1:-}
if [[ -z $scenario || $scenario == -h || $scenario == --help ]]; then usage; exit 0; fi
[[ $scenario == fixture-home-passive || $scenario == fixture-detail ]] || { usage >&2; exit 2; }
shift

artifact_root=artifacts/agent-platform-runs
timeout=15
skip_build=0
fixture=browse
extra_launch_args=()
settle=0
while (($#)); do
  case "$1" in
    --settle) settle=${2:-}; shift 2 ;;
    --fixture) fixture=${2:-}; shift 2 ;;
    --launch-arg) extra_launch_args+=("${2:-}"); shift 2 ;;
    --artifact-root) artifact_root=${2:-}; shift 2 ;;
    --timeout) timeout=${2:-}; shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
if [[ ! $settle =~ ^[0-9]+$ ]] || ((10#$settle > 60)); then
  printf 'Settle must be an integer from 0 through 60.\n' >&2; exit 2;
fi
[[ $fixture == browse || $fixture == player ]] || {
  printf 'Unsupported macOS fixture: %s\n' "$fixture" >&2; exit 2;
}
if [[ $scenario != fixture-home-passive ]] && { [[ $fixture != browse ]] ||
  ((${#extra_launch_args[@]} > 0)); }; then
  printf -- '--fixture and --launch-arg apply to fixture-home-passive only.\n' >&2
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
if [[ ! $timeout =~ ^[1-9][0-9]*$ ]] || ((timeout > 60)); then
  printf 'Timeout must be an integer from 1 through 60.\n' >&2; exit 2;
fi

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
# Hold the same host lease across build/install/UI/teardown, not just compilation.
if ! python3 "$repo_root/scripts/xcodebuild-lease.py" held; then
  exec python3 "$repo_root/scripts/xcodebuild-lease.py" run --lane agent-macos-run -- "$repo_root/scripts/agent-macos-run.sh" "${lease_original_args[@]}"
fi
timestamp=$(date -u +%Y%m%dT%H%M%SZ)
started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log_start=$(date '+%Y-%m-%d %H:%M:%S')
mkdir -p "$artifact_root"
outdir=$(mktemp -d "$artifact_root/$timestamp-macos-$scenario-XXXXXX")
outdir=$(cd "$outdir" && pwd -P)
suffix="agent-fixture-$(printf '%s' "$repo_root" | shasum -a 256 | awk '{print substr($1,1,8)}')"
app_pid=
app_path=
status=failed
result_code=1

write_result() {
  OUTDIR="$outdir" STATUS="$status" RESULT_CODE="$result_code" STARTED_AT="$started_at" \
  APP_PATH="$app_path" APP_PID="$app_pid" SCENARIO="$scenario" COMMIT="$(git rev-parse HEAD)" \
  python3 - <<'PY'
import json, os
out = os.environ["OUTDIR"]
driver_path = f"{out}/driver.json"
driver = None
if os.path.exists(driver_path):
    try:
        with open(driver_path) as handle:
            driver = json.load(handle)
    except (OSError, json.JSONDecodeError):
        pass
payload = {
    "schemaVersion": 1,
    "platform": "macos",
    "scenario": os.environ["SCENARIO"],
    "backend": "plex",
    "status": os.environ["STATUS"],
    "exitCode": int(os.environ["RESULT_CODE"]),
    "commit": os.environ["COMMIT"],
    "startedAt": os.environ["STARTED_AT"],
    "appPath": os.environ["APP_PATH"],
    "appPID": int(os.environ["APP_PID"]) if os.environ["APP_PID"].isdigit() else None,
    "driver": "macos-accessibility" if os.environ["SCENARIO"] == "fixture-detail" else "macos-window-capture",
    "credentialPolicy": "synthetic-fixture-only",
    "driverResult": driver,
    "artifacts": {
        "screenBefore": f"{out}/screen-before.png",
        "screenAfter": f"{out}/screen-after.png",
        "appLog": f"{out}/app.log",
        "processLog": f"{out}/process.log",
        "launchArguments": f"{out}/launch-args.txt",
        "buildLog": f"{out}/deploy.log",
        "driverResult": driver_path,
    },
}
payload["artifacts"] = {key: path for key, path in payload["artifacts"].items() if os.path.isfile(path)}
if "launchArguments" in payload["artifacts"]:
    with open(payload["artifacts"]["launchArguments"]) as handle:
        args = handle.read().splitlines()
    payload["launchArguments"] = args
    payload["fixture"] = args[args.index("--ui-testing-fixture") + 1]
with open(f"{out}/run.json", "w") as handle:
    json.dump(payload, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

# Match the full executable path even when the worktree contains spaces. open -n
# asks Launch Services for a new instance. Never claim or stop an older window.
fixture_pids() {
  ps -axww -o pid=,command= | awk -v prefix="$executable --ui-testing " '
    { pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "") }
    index($0, prefix) == 1 { print pid }'
}
owns_fixture_process() {
  [[ $app_pid =~ ^[1-9][0-9]*$ ]] &&
    [[ $(ps -ww -p "$app_pid" -o command= 2>/dev/null) == "$executable --ui-testing "* ]]
}

cleanup() {
  local ec=$?
  if owns_fixture_process; then
    kill "$app_pid" 2>/dev/null || true
    for _ in {1..20}; do kill -0 "$app_pid" 2>/dev/null || break; sleep 0.1; done
    if owns_fixture_process; then kill -9 "$app_pid" 2>/dev/null || true; fi
  fi
  if [[ $app_pid =~ ^[1-9][0-9]*$ ]]; then
    if ! scripts/run-bounded-command.py --timeout 30 --output "$outdir/app.log" -- \
      /usr/bin/log show --start "$log_start" --style compact \
      --predicate "process == \"Labstream\" AND processIdentifier == $app_pid" || [[ ! -s $outdir/app.log ]]; then
      echo "Mac app log collection failed." >&2
      if ((ec == 0)); then ec=1; fi
    fi
  fi
  if ((ec != 0)) && ((result_code == 0)); then result_code=$ec; status=failed; fi
  write_result
  if ((ec == 0)); then printf 'PASS: %s\n' "$outdir"; fi
  exit "$ec"
}
trap cleanup EXIT

deploy_args=(--bundle-id-suffix "$suffix")
((skip_build == 0)) || deploy_args+=(--no-build)
scripts/deploy-macos-to-host.sh "${deploy_args[@]}" >"$outdir/deploy.log" 2>&1 || {
  tail -60 "$outdir/deploy.log" >&2 || true
  exit 1
}
app_path=$(awk -F'app:[[:space:]]+' '/^app:/ {print $2}' "$outdir/deploy.log" | tail -1)
[[ -d $app_path ]] || { printf 'Could not resolve staged app.\n' >&2; result_code=2; exit 2; }
executable="$app_path/Contents/MacOS/Labstream"
[[ -x $executable ]] || { printf 'Staged executable is missing.\n' >&2; result_code=2; exit 2; }

driver="$repo_root/build/agent-macos-ax-driver"
if ((skip_build == 0)) || [[ ! -x $driver || scripts/agent-macos-ax-driver.swift -nt $driver ]]; then
  xcrun swiftc scripts/agent-macos-ax-driver.swift -o "$driver"
fi
previous_pids=" $(fixture_pids | paste -sd ' ' -) "
launch_args=(--ui-testing --ui-testing-backend plex --ui-testing-fixture "$fixture"
  ${extra_launch_args[@]+"${extra_launch_args[@]}"})
printf '%s\n' "${launch_args[@]}" >"$outdir/launch-args.txt"
open -n "$app_path" --args "${launch_args[@]}" >"$outdir/process.log" 2>&1
for _ in {1..100}; do
  for candidate in $(fixture_pids); do
    [[ $previous_pids == *" $candidate "* ]] && continue
    app_pid=$candidate
    break
  done
  [[ -n $app_pid ]] && break
  sleep 0.1
done
if ! owns_fixture_process; then
  printf 'App did not register a running process.\n' >&2; result_code=2; exit 2;
fi
# The driver activates the exact PID through Accessibility after checking trust.
((settle == 0)) || sleep "$settle"
driver_args=(--pid "$app_pid" --output "$outdir/driver.json"
  --screenshot-before "$outdir/screen-before.png"
  --screenshot-after "$outdir/screen-after.png" --timeout "$timeout")
[[ $scenario == fixture-detail ]] || driver_args+=(--capture-only)
set +e
"$driver" "${driver_args[@]}"
driver_code=$?
set -e
if ((driver_code != 0)); then
  result_code=$driver_code
  [[ $driver_code -eq 2 ]] && status=blocked
  exit "$driver_code"
fi

[[ -s $outdir/screen-before.png && -s $outdir/screen-after.png ]] || exit 1
owns_fixture_process || { echo "App exited during capture." >&2; exit 1; }
status=passed
result_code=0
