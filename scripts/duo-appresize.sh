#!/usr/bin/env bash
# Headless iPhone Duo inner-display proxy for this worktree's Duo simulator.
#
# Folding cannot be driven headlessly (Device Hub's hinge control is GUI-only). This wrapper
# combines `devicectl device appResize` (a resizable app session at the inner-display size) with
# the app's DEBUG-only pose override (LABSTREAM_DEBUG_DUO_POSE) so book (951x669) and tabletop
# (669x951) layouts can be captured against the pose seam. Captures prove layout against the
# seam only; real Device Hub / hardware fold frames remain an open gate.
#
# Usage:
#   scripts/duo-appresize.sh launch [--pose book|tabletop|flat] [-- <extra app launch args>]
#       Terminate and relaunch the Debug app on the Duo sim, optionally with the pose override.
#   scripts/duo-appresize.sh start [--size WxH]     (default 669x951; app must be portrait+frontmost)
#       Start a resizable session in the background (pid in build/duo-appresize.pid).
#   scripts/duo-appresize.sh set WxH                e.g. 951x669 (book) or 669x951 (tabletop/upright)
#   scripts/duo-appresize.sh stop                   End the resizable session.
#   scripts/duo-appresize.sh shot PATH [--display resizable|primary|primary-1]
#       Capture the appResize session (default), folded display or unfolded display.
#
# The simulator must already be booted (and hold the one machine-wide simulator lease).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="org.labstream.Labstream"
PID_FILE="$ROOT/build/duo-appresize.pid"
LOG_FILE="$ROOT/build/duo-appresize.log"

die() { echo "duo-appresize: $*" >&2; exit 1; }

simid() {
  "$ROOT/scripts/worktree-sim.sh" --platform duo id
}

require_booted() {
  local id="$1"
  xcrun simctl list devices | grep -q "$id) (Booted)" || die "Duo simulator $id is not booted"
}

# The PID file can outlive a simulator shutdown. Never signal a recycled PID.
session_pid() {
  local pid command
  [[ -f $PID_FILE ]] || return 1
  pid=$(cat "$PID_FILE")
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  command=$(ps -ww -p "$pid" -o command=) || return 1
  [[ $command == *"/devicectl device appResize start --device $SIMID "* ]] || return 1
  printf '%s\n' "$pid"
}

cmd="${1:-}"
[ -n "$cmd" ] || { sed -n '2,24p' "$0"; exit 2; }
shift

SIMID="$(simid)"
[ -n "$SIMID" ] || die "no Duo simulator for this worktree (run scripts/worktree-sim.sh --platform duo setup)"

case "$cmd" in
  launch)
    pose=""
    extra=()
    while [ $# -gt 0 ]; do
      case "$1" in
        --pose) pose="${2:-}"; shift 2 ;;
        --) shift; extra=("$@"); break ;;
        *) die "unknown launch option: $1" ;;
      esac
    done
    require_booted "$SIMID"
    xcrun simctl terminate "$SIMID" "$BUNDLE_ID" 2>/dev/null || true
    if [ -n "$pose" ]; then
      case "$pose" in book|tabletop|flat) ;; *) die "--pose must be book, tabletop or flat" ;; esac
      SIMCTL_CHILD_LABSTREAM_DEBUG_DUO_POSE="$pose" \
        xcrun simctl launch "$SIMID" "$BUNDLE_ID" ${extra[@]+"${extra[@]}"}
    else
      xcrun simctl launch "$SIMID" "$BUNDLE_ID" ${extra[@]+"${extra[@]}"}
    fi
    ;;
  start)
    size="669x951"
    if [ "${1:-}" = "--size" ]; then size="${2:-}"; shift 2; fi
    require_booted "$SIMID"
    if pid=$(session_pid); then
      die "a resizable session is already running (pid $pid)"
    fi
    mkdir -p "$ROOT/build"
    nohup xcrun devicectl device appResize start --device "$SIMID" --preferred-size "$size" \
      >"$LOG_FILE" 2>&1 &
    pid=$!
    echo "$pid" >"$PID_FILE"
    # Wait for xcrun to hand off to devicectl before a caller can run stop.
    for _ in {1..50}; do
      if session_pid >/dev/null; then
        echo "started resizable session at $size (pid $pid, log $LOG_FILE)"
        exit 0
      fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    die "could not confirm the appResize process (see $LOG_FILE)"
    ;;
  set)
    size="${1:-}"
    [ -n "$size" ] || die "usage: set WxH"
    xcrun devicectl device appResize set --device "$SIMID" --preferred-size "$size"
    ;;
  stop)
    if pid=$(session_pid); then
      kill -INT "$pid" 2>/dev/null || true
      echo "stopped resizable session"
    else
      echo "no matching resizable session recorded"
    fi
    rm -f "$PID_FILE"
    ;;
  shot)
    # The Duo exposes two primary displays. simctl cannot infer which one to use,
    # and neither shows the app while the resizable window is active.
    [[ $# == 1 || ( $# == 3 && $2 == --display ) ]] || die "usage: shot PATH [--display NAME]"
    display=${3:-resizable}
    case "$display" in resizable|primary|primary-1) ;; *) die "unknown display: $display" ;; esac
    require_booted "$SIMID"
    xcrun simctl io "$SIMID" screenshot "--display=$display" "$1"
    ;;
  *)
    die "unknown command: $cmd"
    ;;
esac
