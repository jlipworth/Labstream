#!/usr/bin/env bash
# Unified runner for opt-in live-server PMSKit probes.
#
# Replaces the 16 individual live-*-probe.sh wrappers and live-test-filter.sh
# with one table-driven entrypoint that preserves every secret guard, optional
# VERDICT: SKIP check, output filter regex, and swift-test exit code.
#
# Usage:
#   scripts/live-probe.sh --list
#   scripts/live-probe.sh [--fixtures] <probe-name>
#   scripts/live-probe.sh --fixtures          # every probe, in one test run
#
# --fixtures uses the local Docker servers from scripts/fixture-servers.py instead of private ones.
#
# Probes:
#   decision, download, download-status, offline-playback-decision, optimize,
#   phase6-download-candidate, playqueue-mutation, plex-browse, plex-identity, plex-late-start,
#   plex-restart, plex-timeline, segment, sidecar-subtitle, subtitle-burn, subtitle-off,
#   emby, emby-replaced-session, emby-trickplay, jellyfin-browse-timeline,
#   jellyfin-replaced-session, proxy-emby, proxy-plex
set -euo pipefail

ALL_PROBES=(
  decision
  download
  download-status
  offline-playback-decision
  optimize
  phase6-download-candidate
  playqueue-mutation
  plex-browse
  plex-identity
  plex-late-start
  plex-restart
  plex-timeline
  segment
  sidecar-subtitle
  subtitle-burn
  subtitle-off
  emby
  emby-replaced-session
  emby-trickplay
  jellyfin-browse-timeline
  jellyfin-replaced-session
  proxy-emby
  proxy-plex
)

usage() {
  cat <<'EOF'
Usage: scripts/live-probe.sh [--list | [--fixtures] <probe-name> | --fixtures]

Run an opt-in live-server PMSKit probe using its gitignored *-live.env file.
With --fixtures, use the local servers from scripts/fixture-servers.py. Without a
probe name, --fixtures runs every probe.
Use --list to print every supported probe name.
EOF
}

# One probe waits up to 20 minutes for a real conversion.
limits=(--stall 1500 --run 5400)
fixtures=0
fixture_cache="${LABSTREAM_FIXTURE_CACHE:-$HOME/.cache/labstream/fixture-servers}"
if [[ "${1:-}" == "--fixtures" ]]; then
  fixtures=1
  shift
  if ! "$(dirname "$0")/fixture-servers.py" status >/dev/null; then
    echo "ERROR: fixture servers are not up. Run scripts/fixture-servers.py up." >&2
    exit 1
  fi
  if [[ $# -eq 0 ]]; then
    set -a
    for backend in plex jellyfin emby; do
      # shellcheck disable=SC1090
      source "$fixture_cache/$backend-live.env"
    done
    set +a
    cd "$(dirname "$0")/../PMSKit"
    # The Plex probes share one client identity, so parallel runs would end each other's sessions.
    exec ../scripts/limit-test-run.py "${limits[@]}" -- swift test --no-parallel --filter 'Live.*Probe'
  fi
fi

if [[ $# -ne 1 ]]; then
  usage >&2
  exit 64
fi

case "$1" in
  -h|--help)
    usage
    exit 0
    ;;
  --list)
    printf '%s\n' "${ALL_PROBES[@]}"
    exit 0
    ;;
esac

probe="$1"
repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "ERROR: not in a git repo" >&2; exit 1; }
cd "$repo_root"

# Probe configuration:
#   env_var, default_env, missing_behavior (error|skip), skip_label,
#   filter_pattern, swift_filter
missing_behavior="error"
skip_label=""
env_var="PLEX_LIVE_ENV"
default_env="scripts/plex-live.env"
example_env="scripts/plex-live.env.example"

case "$probe" in
  decision)
    filter_pattern='^>>> LIVE|error:|warning: .*Live|Test run'
    swift_filter='LiveDecisionProbe'
    ;;
  download)
    filter_pattern='^>>> DL|error:|warning: .*Live|Test run'
    swift_filter='LiveDownloadProbe'
    ;;
  download-status)
    filter_pattern='^>>> DLSTAT|error:|warning: .*Live|Test run'
    swift_filter='LiveDownloadStatusProbe'
    ;;
  offline-playback-decision)
    filter_pattern='^>>> OFFLINEPLAY|error:|Test run'
    swift_filter='LiveOfflinePlaybackDecisionProbe'
    ;;
  optimize)
    filter_pattern='^>>> LIVE|^\{|error:|Test run'
    swift_filter='LiveOptimizeProbe'
    ;;
  phase6-download-candidate)
    filter_pattern='^>>> PHASE6|error:|warning: .*Live|Test run'
    swift_filter='LivePhase6DownloadCandidateProbe'
    ;;
  playqueue-mutation)
    filter_pattern='^>>> PLAYQUEUE|error:|Test run'
    swift_filter='LivePlayQueueMutationProbe'
    ;;
  plex-browse)
    missing_behavior="skip"
    skip_label="BROWSE"
    filter_pattern='^>>> BROWSE|error:|Test run'
    swift_filter='LivePlexBrowseProbe'
    ;;
  plex-identity)
    missing_behavior="skip"
    skip_label="IDENTITY"
    filter_pattern='^>>> IDENTITY|error:|Test run'
    swift_filter='LivePlexIdentityProbe'
    ;;
  plex-late-start)
    filter_pattern='^>>> LATESTART|error:|Test run'
    swift_filter='LivePlexLateStartProbe'
    ;;
  plex-restart)
    filter_pattern='^>>> RESTART|error:|Test run'
    swift_filter='LivePlexRestartProbe'
    ;;
  plex-timeline)
    filter_pattern='^>>> TIMELINE|error:|Test run'
    swift_filter='LivePlexTimelineProbe'
    ;;
  segment)
    filter_pattern='^>>> SEG|error:|Test run'
    swift_filter='LiveSegmentProbe'
    ;;
  sidecar-subtitle)
    filter_pattern='^>>> SIDECAR|error:|Test run'
    swift_filter='LiveSidecarSubtitleProbe'
    ;;
  subtitle-burn)
    filter_pattern='^>>> SUBBURN|error:|Test run'
    swift_filter='LiveSubtitleBurnProbe'
    ;;
  subtitle-off)
    filter_pattern='^>>> SUBOFF|error:|Test run'
    swift_filter='LiveSubtitleOffProbe'
    ;;
  emby)
    env_var="EMBY_LIVE_ENV"
    default_env="scripts/emby-live.env"
    example_env="scripts/emby-live.env.example"
    missing_behavior="skip"
    skip_label="EMBY"
    filter_pattern='^>>> (LIVE|EMBY)|error:|warning: .*Live|Test run'
    swift_filter='LiveEmbyProbe'
    ;;
  emby-replaced-session)
    env_var="EMBY_LIVE_ENV"
    default_env="scripts/emby-live.env"
    example_env="scripts/emby-live.env.example"
    missing_behavior="skip"
    skip_label="REPLACED"
    filter_pattern='^>>> REPLACED|error:|issue at|Test run'
    swift_filter='LiveReplacedSessionProbeTests/emby'
    ;;
  jellyfin-replaced-session)
    env_var="JELLYFIN_LIVE_ENV"
    default_env="scripts/jellyfin-live.env"
    example_env="scripts/jellyfin-live.env.example"
    missing_behavior="skip"
    skip_label="REPLACED"
    filter_pattern='^>>> REPLACED|error:|issue at|Test run'
    swift_filter='LiveReplacedSessionProbeTests/jellyfin'
    ;;
  emby-trickplay)
    env_var="EMBY_LIVE_ENV"
    default_env="scripts/emby-live.env"
    example_env="scripts/emby-live.env.example"
    missing_behavior="skip"
    skip_label="EMBY-TRICKPLAY"
    filter_pattern='^>>> EMBY-TRICKPLAY|error:|warning: .*Live|Test run'
    swift_filter='LiveEmbyTrickPlayProbeTests'
    ;;
  jellyfin-browse-timeline)
    env_var="JELLYFIN_LIVE_ENV"
    default_env="scripts/jellyfin-live.env"
    example_env="scripts/jellyfin-live.env.example"
    missing_behavior="skip"
    skip_label="JELLYFIN"
    filter_pattern='^>>> JELLYFIN|error:|warning: .*Live|Test run'
    swift_filter='LiveJellyfinBrowseTimelineProbe'
    ;;
  proxy-emby)
    env_var="EMBY_LIVE_ENV"
    default_env="scripts/emby-live.env"
    example_env="scripts/emby-live.env.example"
    filter_pattern='^>>> PROXY-EMBY|error:|issue at|Test run'
    swift_filter='LiveProxyStopProbeTests/emby'
    ;;
  proxy-plex)
    filter_pattern='^>>> PROXY-PLEX|error:|issue at|Test run'
    swift_filter='LiveProxyStopProbeTests/plex'
    ;;
  *)
    echo "ERROR: unknown live probe '$probe'. Run 'scripts/live-probe.sh --list' for valid names." >&2
    exit 64
    ;;
esac

env_file="${!env_var:-$default_env}"
if ((fixtures)); then env_file="$fixture_cache/$(basename "$default_env")"; fi
if [[ ! -f "$env_file" ]]; then
  if [[ "$missing_behavior" == "skip" ]]; then
    echo ">>> $skip_label VERDICT: SKIP — $env_file is absent; copy $example_env and fill in the required values."
    exit 0
  fi
  echo "ERROR: $env_file not found. Copy $example_env to it and fill in creds." >&2
  exit 1
fi

if git ls-files --error-unmatch -- "$env_file" >/dev/null 2>&1; then
  echo "ERROR: $env_file is TRACKED by git — it holds secrets and must stay gitignored." >&2
  exit 1
fi

if [[ "$probe" == "subtitle-off" && -z "${PLEX_LIVE_SUBTITLE_OFF_QUERY:-}" ]]; then
  echo "ERROR: set PLEX_LIVE_SUBTITLE_OFF_QUERY=\"<title>\" (kept out of the repo — it's a media title)." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "$env_file"
set +a

case "$probe" in
  plex-browse)
    if [[ -z "${PLEX_LIVE_SERVER:-}" || -z "${PLEX_LIVE_TOKEN:-}" ||
          -z "${PLEX_LIVE_SECTION_KEY:-}" || -z "${PLEX_LIVE_SHOW_METADATA_KEY:-}" ]]; then
      echo ">>> BROWSE VERDICT: SKIP — PLEX_LIVE_SERVER / PLEX_LIVE_TOKEN / PLEX_LIVE_SECTION_KEY / PLEX_LIVE_SHOW_METADATA_KEY are required."
      exit 0
    fi
    ;;
  emby)
    if [[ -z "${EMBY_LIVE_SERVER:-}" || -z "${EMBY_LIVE_TOKEN:-}" ||
          -z "${EMBY_LIVE_USER_ID:-}" || -z "${EMBY_LIVE_ITEM_ID:-}" ]]; then
      echo ">>> EMBY VERDICT: SKIP — EMBY_LIVE_SERVER / EMBY_LIVE_TOKEN / EMBY_LIVE_USER_ID / EMBY_LIVE_ITEM_ID are required."
      exit 0
    fi
    if [[ "${EMBY_LIVE_ALLOW_TIMELINE_WRITE:-}" != "1" ||
          -z "${EMBY_LIVE_TIMELINE_OFFSET_SECONDS:-}" ]]; then
      echo ">>> EMBY TIMELINE: SKIP — browse/playback proof will run, but timeline acceptance mutates a TEST ACCOUNT and requires EMBY_LIVE_ALLOW_TIMELINE_WRITE=1 plus a distinct offset."
    fi
    ;;
  jellyfin-browse-timeline)
    if [[ -z "${JELLYFIN_SERVER_URL:-}" || -z "${JELLYFIN_ACCESS_TOKEN:-}" ||
          -z "${JELLYFIN_USER_ID:-}" || -z "${JELLYFIN_LIVE_ITEM_ID:-}" ]]; then
      echo ">>> JELLYFIN VERDICT: SKIP — JELLYFIN_SERVER_URL / JELLYFIN_ACCESS_TOKEN / JELLYFIN_USER_ID / JELLYFIN_LIVE_ITEM_ID are required."
      exit 0
    fi
    if [[ "${JELLYFIN_LIVE_ALLOW_TIMELINE_WRITE:-}" != "1" ||
          -z "${JELLYFIN_LIVE_TIMELINE_OFFSET_SECONDS:-}" ]]; then
      echo ">>> JELLYFIN TIMELINE: SKIP — browse proof will run, but timeline acceptance mutates a TEST ACCOUNT and requires JELLYFIN_LIVE_ALLOW_TIMELINE_WRITE=1 plus a distinct offset."
    fi
    ;;
esac

cd PMSKit
set +e
../scripts/limit-test-run.py "${limits[@]}" -- swift test --filter "$swift_filter" 2>&1 |
  grep -E "$filter_pattern|^limit-test-run: "
cmd_status=${PIPESTATUS[0]}
exit "$cmd_status"
