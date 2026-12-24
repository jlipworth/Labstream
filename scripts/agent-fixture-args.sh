#!/usr/bin/env bash
# Launch arguments shared by the visionOS, iOS, tvOS and macOS evidence runners.
# shellcheck disable=SC2034  # The runners read launch_args and recorded_args.

# Allow only capture-route flags and plain values. A run must not turn on a probe, change another
# setting, or point the app at a different server.
check_launch_args() {
  local arg
  for arg in "$@"; do
    [[ $arg =~ ^--ui-testing-[a-z0-9-]+$ || $arg =~ ^[A-Za-z0-9._]([A-Za-z0-9._ -]*[A-Za-z0-9._-])?$ ]] || {
      printf 'Rejected launch argument: %s\n' "$arg" >&2; return 2;
    }
    [[ $arg != --ui-testing-backend && $arg != --ui-testing-fixture ]] || {
      printf 'The runner sets %s itself.\n' "$arg" >&2; return 2;
    }
  done
}

# set_fixture_launch_args BACKEND FIXTURE [EXTRA...]
# `browse` opens the library of the local fixture servers. Other fixtures need no server.
# recorded_args is launch_args without the server address and token, for receipts.
set_fixture_launch_args() {
  local backend=$1 fixture=$2 server arg
  shift 2
  launch_args=()
  if [[ $fixture == browse ]]; then
    # rewind resets watch state, so every run starts from the same Home.
    if ! scripts/fixture-servers.py rewind || ! server=$(scripts/fixture-servers.py launch-args "$backend"); then
      printf 'Start the local servers with scripts/fixture-servers.py up.\n' >&2
      return 2
    fi
    while IFS= read -r arg; do launch_args+=("$arg"); done <<<"$server"
    recorded_args=(--ui-testing-capture "$@")
  else
    recorded_args=(--ui-testing --ui-testing-backend "$backend" --ui-testing-fixture "$fixture" "$@")
  fi
  launch_args+=("${recorded_args[@]}")
}
