#!/usr/bin/env bash
# Run the server-free native UI matrix one fresh simulator build at a time.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
  echo "Usage: scripts/run-ui-fixtures.sh iphone|iphone69|ipad|duo|tvos|visionos|all --allow-simulator"
  echo "Coordinate the simulator turn first. Private results go to build/ui-fixtures/."
}
case ${1:-} in
  -h|--help) usage; exit 0 ;;
  iphone|iphone69|ipad|duo|tvos|visionos|all) platform=$1 ;;
  *) usage >&2; exit 2 ;;
esac
if [[ $# != 2 || $2 != --allow-simulator ]]; then
  echo "Refusing to boot without --allow-simulator as the sole option." >&2
  exit 2
fi

trap 'exit 130' INT TERM HUP
if [[ $platform == all ]]; then
  targets=(iphone iphone69 ipad duo tvos visionos)
  mkdir -p build/ui-fixtures
  sweep=$(mktemp -d "$PWD/build/ui-fixtures/all-XXXXXX")
  failed=()
  for target in "${targets[@]}"; do
    LABSTREAM_UI_SWEEP="${sweep##*/}" scripts/run-ui-fixtures.sh "$target" --allow-simulator || {
      code=$?
      if ((code == 130)); then exit 130; fi
      failed+=("$target")
    }
  done
  if (( ${#failed[@]} )); then
    echo "Unsuccessful fixtures: ${failed[*]}" >&2
    exit 1
  fi
  python3 scripts/ui_fixture_results.py all "$sweep" "${targets[@]}"
  exit 0
fi

lane=$platform-ui-full
if ! scripts/xcodebuild-lease.py held; then
  exec scripts/xcodebuild-lease.py run --lane "$lane" -- scripts/run-ui-fixtures.sh "$@"
fi
source scripts/agent-simulator-common.sh
simid=$(scripts/worktree-sim.sh --platform "$platform" id)
check_simulator_available --require-shutdown
mkdir -p build/ui-fixtures
if [[ ${LABSTREAM_UI_SWEEP:-} =~ ^all-[[:alnum:]]{6}$ ]]; then
  out="$PWD/build/ui-fixtures/$LABSTREAM_UI_SWEEP/$platform"
  mkdir "$out"
else
  out=$(mktemp -d "$PWD/build/ui-fixtures/$platform-XXXXXX")
fi
echo "$lane results: $out"
shopt -s nullglob
shutdown_pending=1
# shellcheck disable=SC2329 # Registered as the EXIT trap below.
cleanup() {
  local rc=$?
  if ((shutdown_pending)); then xcrun simctl shutdown "$simid" || true; fi
  [[ -e $out/rc ]] || printf '%s\n' "$rc" > "$out/rc"
  # A failed build can leave gigabytes of DerivedData without an xcresult.
  # Only discard this run's lane, and preserve any bundles we couldn't move.
  local remaining=("$out/$lane/Logs/Test/"*.xcresult)
  if (( ${#remaining[@]} == 0 )); then rm -rf "${out:?}/${lane:?}"; fi
}
trap cleanup EXIT
scripts/run-bounded-command.py --timeout 180 --output "$out/boot.log" -- \
  xcrun simctl bootstatus "$simid" -b
command=(scripts/native-test-matrix.py full "--$platform-sim-id" "$simid"
         --allow-simulator --run --lane "$lane" --output-dir "$out")
if [[ $platform == visionos ]]; then
  driver=(scripts/ui-test-checkpoints.py --udid "$simid" --out "$out")
else
  # limit-test-run.py stops the tests after 30 minutes and names them. This is only a backstop.
  driver=(scripts/run-bounded-command.py --timeout "$(( ${LABSTREAM_TEST_RUN_LIMIT:-1800} + 300 ))" --output "$out/test.log")
fi
code=0
"${driver[@]}" -- "${command[@]}" || code=$?
xcrun simctl shutdown "$simid"
shutdown_pending=0
# Preserve driver failures. Only the exit trap can record success after evidence checks.
if ((code)); then printf '%s\n' "$code" > "$out/rc"; fi
if ((code == 130)); then exit 130; fi

bundles=("$out/$lane/Logs/Test/"*.xcresult)
if (( ${#bundles[@]} != 1 )); then
  echo "$lane expected one result bundle. See $out/test.log" >&2
  exit 1
fi
mv "${bundles[0]}" "$out/Test.xcresult"
for report in summary tests; do
  xcrun xcresulttool get test-results "$report" --path "$out/Test.xcresult" >"$out/$report.json"
done
xcrun xcresulttool export attachments --path "$out/Test.xcresult" \
  --output-path "$out/screens" >"$out/export.log" 2>&1
python3 scripts/ui_fixture_results.py "$platform" "$out"
exit "$code"
