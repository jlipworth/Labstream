#!/usr/bin/env bash
# Shared by the visionOS, iOS and tvOS evidence runners after acquiring the host lease.
# The caller owns the simulator ID, paths, capture settings, timestamps, PIDs and cleanup state.
# shellcheck disable=SC2154,SC2034

check_simulator_available() {
  python3 - "$simid" "${1:-}" <<'PY'
import json, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"], timeout=30))
devices = [d for runtime in data["devices"].values() for d in runtime]
if not any(d["udid"] == sys.argv[1] and d.get("isAvailable", True) for d in devices):
    raise SystemExit("The worktree simulator is missing or unavailable.")
# Named runners may reuse this worktree's own --keep-booted session.
# A full sweep always starts from shutdown and owns the entire boot cycle.
for device in devices:
    if device.get("state") not in ("Booting", "Booted", "Shutting Down"):
        continue
    if sys.argv[2] != "--require-shutdown" and device["udid"] == sys.argv[1] and device["state"] == "Booted":
        continue
    raise SystemExit("A simulator is active. Wait for its owner to shut it down.")
PY
}

# Debug builds put most code in a separate dylib. Matching the launcher UUID alone
# cannot establish that the simulator received the new code.
install_simulator_build() {
  local product=$1 started=$2 installed binary
  if [[ ! -x $product/Labstream ]]; then
    printf 'Built app missing: %s\n' "$product" >&2
    return 2
  fi
  for binary in Labstream Labstream.debug.dylib; do
    [[ -f $product/$binary ]] || continue
    if [[ $started != 0 && $(stat -f '%m' "$product/$binary") -lt $started ]]; then
      printf 'Build did not produce a fresh %s.\n' "$binary" >&2
      return 1
    fi
  done
  scripts/run-bounded-command.py --timeout 90 --output "$outdir/install.log" -- \
    xcrun simctl install "$simid" "$product" || return 1
  installed=$(xcrun simctl get_app_container "$simid" org.labstream.Labstream app) || return 1
  for binary in Labstream Labstream.debug.dylib; do
    [[ -e $product/$binary || -e $installed/$binary ]] || continue
    cmp -s "$product/$binary" "$installed/$binary" || {
      printf 'Installed %s does not match the built product.\n' "$binary" >&2
      return 1
    }
  done
}

# Guest runtimes need not ship /bin/kill. Match the exact PID and bundle in launchd,
# including for --keep-booted, without terminating the app to test it.
verify_simulator_process() {
  python3 - "$simid" "$app_pid" <<'PY'
import subprocess, sys
listing = subprocess.check_output(["xcrun", "simctl", "spawn", sys.argv[1], "launchctl", "list"],
                                  text=True, timeout=15)
pid = sys.argv[2]
for line in listing.splitlines():
    fields = line.split()
    if (pid.isdigit() and int(pid) > 0 and len(fields) >= 3 and fields[0] == pid
            and fields[2].startswith("UIKitApplication:org.labstream.Labstream[")):
        break
else:
    raise SystemExit("The launched Labstream process is no longer running.")
PY
}

capture_screen() {
  local display=()
  if [[ -n $2 ]]; then display=("--display=$2"); fi
  scripts/run-bounded-command.py --timeout 15 --output "$outdir/screenshot-$1.log" -- \
    xcrun simctl io "$simid" screenshot ${display[@]+"${display[@]}"} "$outdir/screen-$1.png"
}

start_recording() {
  local display=()
  if [[ -n $capture_display ]]; then display=("--display=$capture_display"); fi
  xcrun simctl io "$simid" recordVideo ${display[@]+"${display[@]}"} \
    "$outdir/screen-recording.mp4" >"$outdir/record-video.log" 2>&1 &
  video_pid=$!
}

# Give simctl and devicectl a chance to finalize their output, but bound teardown.
stop_capture_process() {
  local pid=$1 rc=0
  if ! kill -INT "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    return 1
  fi
  for _ in {1..40}; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" || rc=$?
      [[ $rc == 0 || $rc == 130 ]]
      return
    fi
    sleep 0.25
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return 1
}

stop_recording() {
  [[ -n $video_pid ]] || return 0
  local pid=$video_pid
  video_pid=""
  # An early exit or timeout can leave a partial MP4 on disk.
  stop_capture_process "$pid"
}

collect_tail_artifacts() {
  local rc=0 predicate='process == "Labstream"'
  tail_collected=1
  [[ $app_pid =~ ^[1-9][0-9]*$ ]] && predicate+=" AND processIdentifier == $app_pid"
  # Keep the requested display until after the capture, including a Duo appResize session.
  capture_screen end "$capture_display" || rc=1
  scripts/run-bounded-command.py --timeout 30 --output "$outdir/app.log" -- \
    xcrun simctl spawn "$simid" log show --start "$log_start" --style compact \
    --predicate "$predicate" || rc=1
  scripts/run-bounded-command.py --timeout 30 --output "$outdir/$system_log" -- \
    xcrun simctl spawn "$simid" log show --start "$log_start" --style compact \
    --predicate 'process == "SpringBoard" OR process == "PineBoard" OR process == "launchd_sim" OR eventMessage CONTAINS[c] "Labstream"' || rc=1
  local artifact
  for artifact in screen-start.png screen-end.png screen-recording.mp4 app.log "$system_log"; do
    if [[ ! -s $outdir/$artifact ]]; then
      printf 'Missing or empty evidence: %s\n' "$artifact" >&2
      rc=1
    fi
  done
  if grep -Eiq 'Fatal error:|fatalError|uncaught exception|assertion failed:|assertion failure in|precondition failed:' "$outdir/app.log"; then
    printf 'Detected a fatal error, assertion or exception in the app log.\n' >&2
    rc=1
  fi
  return "$rc"
}

# Always allow xcresult export, even when independent screen or log capture failed.
finish_recording() {
  local rc=0
  if ! stop_recording; then
    printf 'The screen recording ended early or did not stop. See record-video.log.\n' >&2
    rc=1
  fi
  collect_tail_artifacts || rc=1
  return "$rc"
}

# XCTest can close the app before screen-end.png. Return the in-app screenshot
# by its attachment label, never the simulator Home Screen or an arbitrary PNG.
export_test_checkpoint() {
  local passes=$1 label=$2 bundle="$outdir/Test.xcresult" rc=0
  [[ -d $bundle ]] || return 1
  xcrun xcresulttool get test-results summary --path "$bundle" \
    >"$outdir/test-summary.json" 2>"$outdir/xcresult-summary.log" || rc=1
  mkdir -p "$outdir/attachments" || return 1
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$outdir/attachments" \
    >"$outdir/xcresult-attachments.log" 2>&1 || rc=1
  ((rc == 0)) || return 1
  python3 - "$outdir" "$passes" "$label" <<'PY'
import json, sys
from pathlib import Path
out, passes, label = Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
summary = json.loads((out / "test-summary.json").read_text())
if (summary.get("result") != "Passed" or summary.get("failedTests") != 0
        or summary.get("passedTests") != passes):
    raise SystemExit(f"Expected {passes} passing tests. See {out / 'test-summary.json'}")
attachments = out / "attachments"
matches = []
for test in json.loads((attachments / "manifest.json").read_text()):
    for entry in test["attachments"]:
        if not entry.get("suggestedHumanReadableName", "").startswith(label + "_"):
            continue
        name = entry["exportedFileName"]
        path = attachments / name
        if (path.name == name and path.suffix.lower() in {".png", ".jpg", ".jpeg", ".heic"}
                and not path.is_symlink() and path.is_file() and path.stat().st_size):
            matches.append(path)
if len(matches) != 1:
    raise SystemExit(f"Expected one screenshot for {label!r}, found {len(matches)}")
print(matches[0])
PY
}
