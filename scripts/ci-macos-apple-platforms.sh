#!/usr/bin/env bash
# Build all four apps and run every app-hosted test suite, one platform at a time. The lanes come from
# native-test-matrix.py, the queue from xcodebuild-lease.py and the test limits from limit-test-run.py.
# A Mac's own bash can run this, so keep it to bash 3.2.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
all_platforms="pmskit visionos macos iphone tvos"
mode=run
selected=""

usage() {
  cat <<'USAGE'
Usage: scripts/ci-macos-apple-platforms.sh [--platform NAME[,NAME...]]... [--preflight]

Check a commit on Apple platforms: the PMSKit tests, unsigned builds of all four apps, and the
app-hosted tests on Mac, iPhone and Apple TV. A failure doesn't stop the other platforms. It ends
with one table of results and exits with 1 if anything failed or was skipped.

  --platform   Check only these: pmskit, visionos, macos, iphone, tvos (default: all)
  --preflight  Check the host's tools and SDKs without building

It takes the Xcode lease for the whole run, or uses the one its caller holds. It boots at most one
simulator at a time, shuts it down again, and deletes it if this run created it.

Environment:
  MACOS_CI_OUTPUT_DIR       Evidence directory (default: build/ci-macos/<run>)
  MACOS_CI_ARTIFACT_ROOT    Persistent runner evidence root (Woodpecker sets it)
  MACOS_CI_RETENTION_DAYS   Delete completed runs older than this (default: 7)
  MACOS_CI_MAX_RUNS         Keep at most this many evidence runs (default: 10)
  MACOS_CI_MIN_FREE_GB      Required free space before work (default: 100)
  MACOS_CI_MAX_LOG_MB       Maximum retained megabytes per log (default: 10)
  MACOS_CI_MAX_RESULT_MB    Maximum retained megabytes per xcresult (default: 250)
  MACOS_CI_KEEP_BUILD_DIRS  Keep build output until the next run (true/false)
USAGE
}

fail() {
  printf 'ci-macos: ERROR: %s\n' "$*" >&2
  exit 1
}

while (($#)); do
  case "$1" in
    --preflight) mode=preflight ;;
    --platform)
      [[ -n "${2:-}" ]] || { usage >&2; exit 2; }
      for name in ${2//,/ }; do
        [[ " $all_platforms " == *" $name "* ]] ||
          { printf 'ci-macos: unknown platform: %s\n' "$name" >&2; exit 2; }
        selected="$selected $name"
      done
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
[[ -n "${selected// /}" ]] || selected="$all_platforms"

is_selected() { [[ " $selected " == *" $1 "* ]]; }

whole_number() {
  [[ "$2" =~ ^[0-9]+$ ]] || fail "$1 must be a whole number"
}

min_free_gb="${MACOS_CI_MIN_FREE_GB:-100}"
retention_days="${MACOS_CI_RETENTION_DAYS:-7}"
max_runs="${MACOS_CI_MAX_RUNS:-10}"
max_log_mb="${MACOS_CI_MAX_LOG_MB:-10}"
max_result_mb="${MACOS_CI_MAX_RESULT_MB:-250}"
whole_number MACOS_CI_MIN_FREE_GB "$min_free_gb"
whole_number MACOS_CI_RETENTION_DAYS "$retention_days"
whole_number MACOS_CI_MAX_RUNS "$max_runs"
whole_number MACOS_CI_MAX_LOG_MB "$max_log_mb"
whole_number MACOS_CI_MAX_RESULT_MB "$max_result_mb"
((max_runs > 0)) || fail "MACOS_CI_MAX_RUNS must be at least 1"
artifact_root="${MACOS_CI_ARTIFACT_ROOT:-}"
[[ -z "$artifact_root" || "$artifact_root" == /* ]] || fail "MACOS_CI_ARTIFACT_ROOT must be an absolute path"

[[ "$(uname -s)" == Darwin ]] || fail "native Apple CI requires macOS"
[[ "$(uname -m)" == arm64 ]] || fail "native Apple CI requires Apple Silicon (arm64)"
for command_name in git python3 xcode-select xcodebuild xcrun swift df awk; do
  command -v "$command_name" >/dev/null 2>&1 || fail "required command is missing: $command_name"
done

cd "$repo_root"

# For quick questions to Xcode and the simulators. They can hang too, and this run holds the lease.
query_limit=120

bounded() { # seconds, log, command...
  local seconds="$1" log="$2"
  shift 2
  python3 scripts/run-bounded-command.py --timeout "$seconds" --output "$log" -- "$@"
}

# Prints the command's output. Fails when the command fails or doesn't answer in time.
query() { # command...
  local answer
  # /dev/stdout is the pipe of this substitution, so it needs no file.
  answer="$(bounded "$query_limit" /dev/stdout "$@")" || { printf '%s\n' "$answer" >&2; return 1; }
  printf '%s\n' "$answer"
}

# One turn for the whole run. The lanes, the simulators and the limits all share it.
if [[ "$mode" == run ]] && ! python3 scripts/xcodebuild-lease.py held; then
  printf 'ci-macos: waiting for the Xcode lease\n'
  exec python3 scripts/xcodebuild-lease.py run --lane ci-macos -- \
    "$repo_root/scripts/ci-macos-apple-platforms.sh" --platform "$(printf '%s' "$selected" | tr -s ' ' ',')"
fi

developer_dir="$(query xcode-select -p)" || fail "no active Xcode developer directory"
[[ -d "$developer_dir" ]] || fail "active developer directory does not exist: $developer_dir"
free_kb="$(df -Pk "$repo_root" | awk 'NR == 2 {print $4}')"
[[ "$free_kb" =~ ^[0-9]+$ ]] || fail "could not determine free disk space"
free_gb=$((free_kb / 1024 / 1024))
((free_gb >= min_free_gb)) || fail "${free_gb} GB free; ${min_free_gb} GB required"

printf 'ci-macos: host=%s arch=%s free_gb=%s\n' "$(sw_vers -productVersion)" "$(uname -m)" "$free_gb"
xcode_version="$(query xcodebuild -version)" || fail "xcodebuild doesn't answer"
printf '%s\n' "$xcode_version"
printf 'ci-macos: developer_dir=%s\n' "$developer_dir"
for pair in visionos:xrsimulator macos:macosx iphone:iphonesimulator tvos:appletvsimulator; do
  is_selected "${pair%%:*}" || continue
  sdk="${pair#*:}"
  version="$(query xcrun --sdk "$sdk" --show-sdk-version)" || fail "required SDK is unavailable: $sdk"
  printf 'ci-macos: %s_sdk=%s\n' "$sdk" "$version"
done

if [[ "$mode" == preflight ]]; then
  printf 'ci-macos: preflight passed\n'
  exit 0
fi

run_id="${CI_PIPELINE_NUMBER:-${WOODPECKER_BUILD_NUMBER:-local}}-$(date -u +%Y%m%dT%H%M%SZ)-$$"
runs_root="${artifact_root:-$repo_root/build/ci-macos}"
output_dir="${MACOS_CI_OUTPUT_DIR:-$runs_root/$run_id}"
run_marker=.ci-macos-run
# Old results in the same place could be read as this run's, and "work" is deleted at the end. Writing to
# a linked marker would empty the file behind it.
for name in evidence work "$run_marker"; do
  [[ ! -e "$output_dir/$name" && ! -L "$output_dir/$name" ]] ||
    fail "$output_dir already holds $name from another run"
done
mkdir -p "$output_dir" "$runs_root"
# Shows a later run that this script made the folder and may clean it.
: >"$output_dir/$run_marker"
mkdir "$output_dir/evidence" "$output_dir/work"
output_dir="$(cd -- "$output_dir" && pwd -P)"
evidence_dir="$output_dir/evidence"
work_dir="$output_dir/work"

prune_artifacts() {
  local root="$1"
  local run_dir
  local -a run_dirs=()

  # Only direct child directories of the dedicated Labstream artifact root are
  # eligible. Never follow symlinks or clean a caller-provided parent tree.
  find -P "$root" -mindepth 1 -maxdepth 1 -type d -mtime "+$retention_days" \
    -exec rm -rf -- {} +
  while IFS= read -r run_dir; do
    run_dirs+=("$run_dir")
  done < <(
    find -P "$root" -mindepth 1 -maxdepth 1 -type d -exec stat -f '%m %N' {} + \
      | sort -rn | cut -d' ' -f2-
  )
  if ((${#run_dirs[@]} > max_runs)); then
    rm -rf -- "${run_dirs[@]:max_runs}"
  fi
}

if [[ -n "$artifact_root" ]]; then
  prune_artifacts "$artifact_root"
fi
# This run holds the lease, so no other run is using these. An interrupted run can leave them behind.
# A linked folder can be anywhere, so leave it alone, and any folder that this script didn't make.
for old in "$runs_root"/*; do
  if [[ -d "$old" && ! -L "$old" && -f "$old/$run_marker" && ! -L "$old/$run_marker" && -d "$old/work" && ! -L "$old/work" ]] &&
    [[ ! "$old/work" -ef "$work_dir" ]]; then
    rm -rf -- "${old:?}/work"
  fi
done

rows=()
problems=0
platform=-
check=""
step_started=0
step_pid=""
simulator=""

# Platform, check, result, seconds, details. Anything but "passed" and "none" fails the run.
record() {
  rows+=("$(printf '%-9s %-17s %-8s %6s  %s' "$1" "$2" "$3" "$4" "$5")")
  case "$3" in passed|none) ;; *) problems=$((problems + 1)) ;; esac
}

print_table() {
  {
    printf '\nci-macos: results for %s\n' "$(git rev-parse --short=12 HEAD)"
    printf '%-9s %-17s %-8s %6s  %s\n' PLATFORM CHECK RESULT TIME DETAILS
    ((${#rows[@]} == 0)) || printf '%s\n' "${rows[@]}"
    for name in $all_platforms; do
      is_selected "$name" || printf '%-9s not selected\n' "$name"
    done
  } | tee "$evidence_dir/summary.txt"
}

# Returns 1 when the simulator is still on, or when that can't be told.
shut_down_simulator() { # id
  local booted
  # It fails when the simulator is already off, as it is after a test run was stopped at a limit.
  bounded 60 "$evidence_dir/simulator-shutdown.log" xcrun simctl shutdown "$1" || true
  booted="$(query xcrun simctl list devices booted)" && [[ "$booted" != *"$1"* ]]
}

# Each simulator that a run creates has such a file until it is deleted. An interrupted run can leave
# one behind, and a CI agent's next run can have another checkout, so the files are beside the runs.
created_prefix="$runs_root/created-simulator-"

delete_created_simulator() { # id
  local id_file
  bounded 120 "$evidence_dir/simulator-delete.log" xcrun simctl delete "$1" ||
    [[ "$(query xcrun simctl list devices || printf '%s' "$1")" != *"$1"* ]] || return 1
  rm -f -- "$created_prefix$1"
  for id_file in .simid-iphone .simid-tvos; do
    if [[ -f "$id_file" && "$(cat "$id_file")" == "$1" ]]; then rm -f -- "$id_file"; fi
  done
}

free_build_output() {
  [[ "${MACOS_CI_KEEP_BUILD_DIRS:-false}" == true ]] || rm -rf -- "${work_dir:?}"
}

cleanup() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP
  set +e
  # The lease kills an interrupted run after 5 seconds. Start what matters most first, and leave what the
  # next run can do for last. The shutdown has its own session, so it goes on even then.
  if [[ -n "$step_pid" ]]; then
    kill "$step_pid" 2>/dev/null
    record "$platform" "$check" stopped "$((SECONDS - step_started))s" "the run was interrupted, and later checks didn't run"
  fi
  if [[ -n "$simulator" ]]; then
    bounded 60 "$evidence_dir/simulator-shutdown.log" xcrun simctl shutdown "$simulator" &
  fi
  print_table
  wait
  if [[ -n "$simulator" ]]; then
    # Again, because a test run that was still stopping can have turned it back on.
    if ! shut_down_simulator "$simulator"; then
      printf 'ci-macos: simulator %s may still be running\n' "$simulator" >&2
    elif [[ -f "$created_prefix$simulator" ]] && ! delete_created_simulator "$simulator"; then
      printf 'ci-macos: simulator %s, which this run created, could not be deleted; the next run tries again\n' \
        "$simulator" >&2
    fi
  fi
  free_build_output
  printf 'ci-macos: evidence=%s status=%s\n' "$evidence_dir" "$status"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

bound_log() {
  local log="$1" max_bytes=$((max_log_mb * 1024 * 1024))
  if (($(wc -c <"$log") > max_bytes)); then
    tail -c "$max_bytes" "$log" >"$log.tail"
    mv "$log.tail" "$log"
    printf 'ci-macos: retained the last %s MB of %s\n' "$max_log_mb" "$(basename "$log")"
  fi
}

# Sets step_status and step_time. The step runs in the background so a signal reaches the trap at once.
run_step() { # name, seconds, command...
  local step="$1" seconds="$2" log="$evidence_dir/$1.log"
  step_started=$SECONDS
  shift 2
  printf 'ci-macos: running %s\n' "$step"
  # Not through bounded(): bash 3.2 would then put its own process between this one and the step.
  python3 scripts/run-bounded-command.py --timeout "$seconds" --output "$log" -- "$@" &
  step_pid=$!
  step_status=0
  wait "$step_pid" || step_status=$?
  step_pid=""
  step_time="$((SECONDS - step_started))s"
  bound_log "$log"
  if ((step_status == 0)); then
    printf 'ci-macos: finished %s in %s\n' "$step" "$step_time"
  else
    printf 'ci-macos: failed %s with status %s (last 120 log lines)\n' "$step" "$step_status" >&2
    tail -n 120 "$log" >&2 || true
  fi
}

run_lane() { # lane, seconds, extra native-test-matrix.py arguments...
  local lane="$1" seconds="$2"
  shift 2
  run_step "$lane" "$seconds" python3 scripts/native-test-matrix.py full --run --lane "$lane" \
    --output-dir "$work_dir" "$@"
}

failure_details() { # name
  local limits
  limits="$(LC_ALL=C grep -E '^(limit-test-run: (stopped|still running|no test|and [0-9]+ more)|run-bounded-command: timed out)' \
    "$evidence_dir/$1.log" | LC_ALL=C sed 's/^[a-z-]*: //; s/\.$//' | head -n 5 | paste -sd ';' - | sed 's/;/; /g' || true)"
  printf 'exit %s%s' "$step_status" "${limits:+: $limits}"
}

build() { # platform, lane. Returns 1 after a failed build.
  platform="$1"
  check="app build"
  # A clean build takes a few minutes. The limit is for one that hangs.
  run_lane "$2" 900
  if ((step_status)); then
    record "$1" "app build" FAILED "$step_time" "$(failure_details "$2"), see $2.log"
    return 1
  fi
  record "$1" "app build" passed "$step_time" ""
}

# Prints the counts and the failed tests from a result bundle. Fails when no test passed.
read_results() {
  python3 - "$1" <<'PY'
import json, sys
text = open(sys.argv[1], errors="replace").read()
try:
    data = json.JSONDecoder().raw_decode(text, text.index("{"))[0]
    counts = {name: int(data[f"{name}Tests"]) for name in ("passed", "failed", "skipped")}
    counts["failed as expected"] = int(data.get("expectedFailures", 0))
except (ValueError, KeyError, TypeError):
    sys.exit("no readable test results")
names = list(dict.fromkeys(item.get("testName", "?") for item in data.get("testFailures", [])))
print(", ".join(f"{count} {name}" for name, count in counts.items() if count or name == "passed")
      + (": " + ", ".join(names[:10]) + (" ..." if len(names) > 10 else "") if names else ""))
sys.exit(counts["passed"] == 0)
PY
}

hosted_tests() { # platform, lane, extra native-test-matrix.py arguments...
  local lane="$2" result=passed details bundle
  platform="$1"
  check="app-hosted tests"
  shift 2
  # limit-test-run.py stops a hung run after 20 minutes at most and names the test. This only backs it up.
  run_lane "$lane" 1500 "$@"
  bundle="$(find "$work_dir/$lane/Logs/Test" -maxdepth 1 -name '*.xcresult' 2>/dev/null | head -n 1 || true)"
  if [[ -n "$bundle" ]]; then
    mv "$bundle" "$evidence_dir/$lane.xcresult"
    bundle="$evidence_dir/$lane.xcresult"
    bounded 120 "$evidence_dir/$lane-summary.json" xcrun xcresulttool get test-results summary \
      --path "$bundle" || true
    details="$(read_results "$evidence_dir/$lane-summary.json" 2>&1)" || result=FAILED
    if (($(du -sk "$bundle" | awk '{print $1}') > max_result_mb * 1024)); then
      rm -rf -- "${bundle:?}"
      result=FAILED
      details="$details; removed a result bundle over $max_result_mb MB"
    fi
  else
    result=FAILED
    details="no test results"
  fi
  if ((step_status)); then
    result=FAILED
    details="$(failure_details "$lane"); $details"
  fi
  record "$platform" "app-hosted tests" "$result" "$step_time" "$details"
}

# Sets simulator, or sets reason and returns 1.
boot_simulator() { # platform
  local before booted id
  before="$(query xcrun simctl list devices)" || { reason="the simulators couldn't be listed"; return 1; }
  bounded 300 "$evidence_dir/$1-simulator-setup.log" scripts/worktree-sim.sh --platform "$1" setup ||
    { reason="the simulator couldn't be set up, see $1-simulator-setup.log"; return 1; }
  id="$(cat ".simid-$1")"
  if [[ "$before" != *"$id"* ]]; then : >"$created_prefix$id"; fi
  # Never boot a second one. It isn't this run's to shut down.
  booted="$(query xcrun simctl list devices booted)" || { reason="the simulators couldn't be listed"; return 1; }
  if [[ "$booted" == *"(Booted)"* ]]; then
    printf '%s\n' "$booted" >"$evidence_dir/$1-already-booted.log"
    reason="another simulator is already booted, see $1-already-booted.log"
    return 1
  fi
  simulator="$id"
  check="app-hosted tests"
  run_step "$1-simulator-boot" 300 xcrun simctl bootstatus "$simulator" -b
  ((step_status == 0)) || { reason="the simulator didn't boot, see $1-simulator-boot.log"; return 1; }
}

simulator_tests() { # platform, lane
  local id
  reason=""
  if boot_simulator "$1"; then
    hosted_tests "$1" "$2" "--$1-sim-id" "$simulator" --allow-simulator
  else
    record "$1" "app-hosted tests" SKIPPED "" "$reason"
  fi
  if [[ -n "$simulator" ]] && ! shut_down_simulator "$simulator"; then
    record "$1" "shut down" FAILED "" "the simulator may still be running"
    simulator=""
    return
  fi
  simulator=""
  id="$(cat ".simid-$1" 2>/dev/null || true)"
  if [[ -n "$id" && -f "$created_prefix$id" ]]; then
    delete_created_simulator "$id" ||
      record "$1" "delete simulator" FAILED "" "$id, which this run created, is still there; the next run tries again"
  fi
}

{
  printf 'commit=%s\n' "$(git rev-parse HEAD)"
  printf 'uncommitted_files=%s\n' "$(git status --porcelain | wc -l | tr -d ' ')"
  printf 'xcode=%s\n' "$(printf '%s' "$xcode_version" | tr '\n' ' ')"
  printf 'developer_dir=%s\n' "$developer_dir"
  printf 'free_gb_at_start=%s\n' "$free_gb"
} >"$evidence_dir/toolchain.txt"
query xcodebuild -showsdks >>"$evidence_dir/toolchain.txt" || fail "xcodebuild couldn't list its SDKs"

# An interrupted run can also leave its simulator behind, or one of this checkout's own ones on.
for name in "$created_prefix"*; do
  [[ -f "$name" ]] || continue
  id="${name#"$created_prefix"}"
  shut_down_simulator "$id" && delete_created_simulator "$id" ||
    record - "delete simulator" FAILED "" "$id, which an earlier run created, is still there; the next run tries again"
done
for name in iphone tvos; do
  # Someone can be using the simulator of a platform that isn't checked.
  if is_selected "$name" && [[ -f ".simid-$name" ]]; then
    shut_down_simulator "$(cat ".simid-$name")" || true  # One that stays on is reported before the next boot.
  fi
done

if is_selected pmskit; then
  platform=pmskit
  check="package tests"
  run_lane pmskit-correctness 1500
  # Each library prints its own total last.
  count="$(LC_ALL=C awk '/Executed [0-9]+ tests?/ {sub(/.*Executed /, ""); xctest = $1}
                /Test run with [0-9]+ tests?/ {sub(/.*Test run with /, ""); testing = $1}
                END {print xctest + testing}' "$evidence_dir/pmskit-correctness.log")"
  if ((step_status)); then
    record pmskit "package tests" FAILED "$step_time" "$(failure_details pmskit-correctness), see pmskit-correctness.log"
  elif ((count == 0)); then
    record pmskit "package tests" FAILED "$step_time" "no test ran"
  else
    record pmskit "package tests" passed "$step_time" "$count tests"
  fi
fi

if is_selected visionos; then
  build visionos visionos-build || true
  record visionos "app-hosted tests" none "" "Vision Pro has no app-hosted tests yet"
  free_build_output
fi

for spec in macos:macos iphone:mobile tvos:tvos; do
  name="${spec%%:*}"
  lane="${spec#*:}"
  is_selected "$name" || continue
  if ! build "$name" "$lane-build"; then
    record "$name" "app-hosted tests" SKIPPED "" "the app doesn't build"
  elif [[ "$name" == macos ]]; then
    hosted_tests macos macos-hosted
  else
    simulator_tests "$name" "$lane-hosted"
  fi
  free_build_output
done

if ((problems)); then
  printf 'ci-macos: %s check(s) failed or were skipped\n' "$problems" >&2
  exit 1
fi
printf 'ci-macos: all selected checks passed\n'
