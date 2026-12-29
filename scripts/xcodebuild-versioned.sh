#!/usr/bin/env bash
set -euo pipefail

# Wrapper for local/agent builds that stamps a source-derived internal Build ID
# into the generated Info.plist without mutating source/project files.
# Pass normal xcodebuild arguments after this script. Test actions run under the time limits
# in limit-test-run.py.

commit="$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
commit_count="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
dirty="clean"
# Treat tracked edits/staged edits and relevant untracked sources/assets as dirty.
# File-system-synchronized Xcode groups mean a new Swift/resource file can affect
# the app build before it is tracked, so build IDs must not stamp that state as clean.
if ! git diff --quiet --ignore-submodules -- 2>/dev/null || \
   ! git diff --cached --quiet --ignore-submodules -- 2>/dev/null || \
   [ -n "$(git ls-files --others --exclude-standard -- Labstream PMSKit 2>/dev/null | grep -E '\.(swift|metal|json|plist|strings|storyboard|xib|entitlements|xcconfig|png|jpe?g|heic|svg|pdf|mp4|mov|m4v|mp3|wav|srt|vtt|ttf|otf)$|Assets\.xcassets/' | head -1)" ]; then
  dirty="dirty"
fi

# Clean builds explicitly targeting Debug (and not archive) use the HEAD commit
# UTC timestamp so repeated builds do not rewrite Info.plist every second and
# invalidate Xcode's incremental build graph. Dirty trees, Release/PerformanceAudit/
# archive builds, and invocations omitting -configuration (project default is Release)
# keep the live UTC clock.
is_debug=false
use_live_date=false
limit=()
timeouts=()
ui_tests=false
prev_arg=""
for arg in "$@"; do
  if [ "$prev_arg" = "-configuration" ]; then
    if [ "$arg" = "Debug" ]; then
      is_debug=true
    else
      is_debug=false
      use_live_date=true
    fi
    prev_arg=""
    continue
  fi
  if [ "$arg" = "archive" ]; then
    use_live_date=true
  fi
  # The limits start once the lease is held, so time in the queue never counts.
  if [ "$arg" = "test" ] || [ "$arg" = "test-without-building" ]; then
    limit=(python3 "$(dirname "${BASH_SOURCE[0]}")/limit-test-run.py" --)
  fi
  case "$arg" in *UITests*) ui_tests=true ;; esac
  prev_arg="$arg"
done
# Xcode ends one hung UI test, reports it and goes on with the others. This is shorter than the
# limit without progress in limit-test-run.py, so Xcode gets there first. It stays off for hosted
# tests: about a thousand start at once, and with it on they stalled and failed (#823).
if ((${#limit[@]})) && [ "$ui_tests" = true ]; then
  timeouts=(-test-timeouts-enabled YES -default-test-execution-time-allowance 480)
fi

if [ "$dirty" = "clean" ] && [ "$is_debug" = true ] && [ "$use_live_date" = false ]; then
  built_at="$(TZ=UTC0 git show -s --format=%cd --date=format-local:%Y%m%dT%H%M%SZ HEAD 2>/dev/null || date -u +%Y%m%dT%H%M%SZ)"
else
  built_at="$(date -u +%Y%m%dT%H%M%SZ)"
fi

slug="${commit_count}-${commit}-${dirty}"
echo "xcodebuild-versioned: LABSTREAM_BUILD_SLUG=${slug} LABSTREAM_BUILD_DATE_UTC=${built_at}" >&2
exec python3 "$(dirname "${BASH_SOURCE[0]}")/xcodebuild-lease.py" run --lane xcodebuild -- \
  ${limit[@]+"${limit[@]}"} xcodebuild "LABSTREAM_BUILD_SLUG=${slug}" "LABSTREAM_BUILD_DATE_UTC=${built_at}" \
  ${timeouts[@]+"${timeouts[@]}"} "$@"
