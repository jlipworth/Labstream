#!/usr/bin/env bash
set -euo pipefail

# Prints xcodebuild arguments that stamp the app with a source-derived internal
# Build ID without rewriting project/source files on every build.
# Usage from bash:
#   mapfile -t args < <(./scripts/build-version-args.sh)
#   xcodebuild "${args[@]}" ...
# Prefer scripts/xcodebuild-versioned.sh for normal local use.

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
# UTC timestamp so repeated builds do not churn LABSTREAM_BUILD_DATE_UTC every
# second. Dirty trees, Release/PerformanceAudit/archive builds, and invocations
# omitting -configuration (project default is Release) keep the live UTC clock.
is_debug=false
use_live_date=false
prev_arg=""
for arg in "$@"; do
  if [ "$prev_arg" = "-configuration" ] || [ "$prev_arg" = "--configuration" ]; then
    if [ "$arg" = "Debug" ]; then
      is_debug=true
    else
      is_debug=false
      use_live_date=true
    fi
    prev_arg=""
    continue
  fi
  if [ "$arg" = "archive" ] || [ "$arg" = "--live-date" ]; then
    use_live_date=true
  fi
  prev_arg="$arg"
done

if [ "$dirty" = "clean" ] && [ "$is_debug" = true ] && [ "$use_live_date" = false ]; then
  built_at="$(TZ=UTC0 git show -s --format=%cd --date=format-local:%Y%m%dT%H%M%SZ HEAD 2>/dev/null || date -u +%Y%m%dT%H%M%SZ)"
else
  built_at="$(date -u +%Y%m%dT%H%M%SZ)"
fi

printf 'LABSTREAM_BUILD_SLUG=%s-%s-%s\n' "$commit_count" "$commit" "$dirty"
printf 'LABSTREAM_BUILD_DATE_UTC=%s\n' "$built_at"
