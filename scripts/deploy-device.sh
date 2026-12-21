#!/usr/bin/env bash
# Shared development-signed physical device deploy helper for visionOS and iOS/iPadOS.
#
# Invoked directly (`scripts/deploy-device.sh --platform visionos|ios [options]`) or via
# the platform wrappers `scripts/deploy-to-device.sh` and `scripts/deploy-mobile-to-device.sh`.
#
# Why a shared script: device signing has two non-obvious traps on both platforms —
#   1. The real DEVELOPMENT_TEAM is the signing cert's **OU**, NOT the parenthetical
#      in its common name.
#   2. Device builds land in Debug-xros / Debug-iphoneos (not simulator slices) and
#      MUST be code-signed (no CODE_SIGNING_ALLOWED=NO).
#
# Usage:
#   scripts/deploy-device.sh --platform visionos [--launch] [--no-build] [--verbose]
#   scripts/deploy-device.sh --platform ios      [--launch] [--no-build] [--verbose]
#
# Env overrides:
#   visionOS: VP_DEVICE_ID, VP_DEVELOPMENT_TEAM, VP_REFRESH_SHORT_DEV_PROFILES=0
#   iOS/iPad: IOS_DEVICE_ID / MOBILE_DEVICE_ID, IOS_DEVELOPMENT_TEAM / MOBILE_DEVELOPMENT_TEAM,
#             IOS_REFRESH_SHORT_DEV_PROFILES=0
set -euo pipefail

PLATFORM=""
LAUNCH=0
BUILD=1
VERBOSE=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --platform)
      shift
      [ "$#" -gt 0 ] || { echo "deploy-device: --platform requires visionos or ios" >&2; exit 2; }
      PLATFORM="$1"
      ;;
    --platform=*)
      PLATFORM="${1#*=}"
      ;;
    --launch)    LAUNCH=1 ;;
    --no-build)  BUILD=0 ;;
    --verbose|--full-ids) VERBOSE=1 ;;
    -h|--help)   sed -n '1,21p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$PLATFORM" in
  visionos)
    CALLER_NAME="deploy-to-device"
    SCHEME="Labstream"
    DEST_PLATFORM="visionOS"
    PRODUCT_SLICE="Debug-xros"
    DD_SUBDIR="DerivedData-device-visionos"
    BUILD_LOG="/tmp/vp-device-build.log"
    BUILD_LABEL="Debug, visionOS device, signed, versioned"
    DEVICE_GREP='vision|reality'
    DEVICE_LABEL="Vision Pro"
    REQUIRE_SINGLE_DEVICE=0
    DEVICE_ID="${VP_DEVICE_ID:-}"
    TEAM="${VP_DEVELOPMENT_TEAM:-}"
    REFRESH_SHORT="${VP_REFRESH_SHORT_DEV_PROFILES:-1}"
    REFRESH_ENV_NAME="VP_REFRESH_SHORT_DEV_PROFILES"
    TEAM_ENV_NAME="VP_DEVELOPMENT_TEAM"
    DEVICE_ENV_NAME="VP_DEVICE_ID"
    ;;
  ios)
    CALLER_NAME="deploy-mobile-to-device"
    SCHEME="LabstreamMobile"
    DEST_PLATFORM="iOS"
    PRODUCT_SLICE="Debug-iphoneos"
    DD_SUBDIR="DerivedData-device-ios"
    BUILD_LOG="/tmp/labstream-mobile-device-build.log"
    BUILD_LABEL="Debug, iOS/iPadOS device, signed, versioned"
    DEVICE_GREP='iphone|ipad|ipod'
    DEVICE_LABEL="iPhone/iPad"
    REQUIRE_SINGLE_DEVICE=1
    DEVICE_ID="${IOS_DEVICE_ID:-${MOBILE_DEVICE_ID:-}}"
    TEAM="${IOS_DEVELOPMENT_TEAM:-${MOBILE_DEVELOPMENT_TEAM:-}}"
    REFRESH_SHORT="${IOS_REFRESH_SHORT_DEV_PROFILES:-1}"
    REFRESH_ENV_NAME="IOS_REFRESH_SHORT_DEV_PROFILES"
    TEAM_ENV_NAME="IOS_DEVELOPMENT_TEAM"
    DEVICE_ENV_NAME="IOS_DEVICE_ID"
    ;;
  *)
    echo "deploy-device: specify --platform visionos or --platform ios" >&2
    exit 2
    ;;
esac

BUNDLE_ID="org.labstream.Labstream"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE_HELPER="$REPO/scripts/provisioning-profile-info.py"
# Worktree-local DerivedData: never build into, delete from, or install out of
# another worktree's (or Xcode's global) DerivedData.
DD="$REPO/build/$DD_SUBDIR"
APP="$DD/Build/Products/$PRODUCT_SLICE/Labstream.app"
cd "$REPO"

die() { echo "$CALLER_NAME: $*" >&2; exit 1; }
[ -x "$PROFILE_HELPER" ] || die "missing helper: $PROFILE_HELPER"

mask_id() {
  local value="$1"
  if [ "$VERBOSE" -eq 1 ] || [ ${#value} -le 8 ]; then
    printf '%s' "$value"
  else
    printf '%s…%s' "${value:0:4}" "${value: -4}"
  fi
}

redact_stream() {
  if [ "$VERBOSE" -eq 1 ]; then
    cat
  else
    sed \
      -e "s/${DEVICE_ID:-__NO_DEVICE_ID__}/$(mask_id "${DEVICE_ID:-__NO_DEVICE_ID__}")/g" \
      -e "s/${TEAM:-__NO_TEAM_ID__}/$(mask_id "${TEAM:-__NO_TEAM_ID__}")/g" \
      -e "s/${SIGNED_TEAM:-__NO_SIGNED_TEAM__}/$(mask_id "${SIGNED_TEAM:-__NO_SIGNED_TEAM__}")/g"
  fi
}

# --- Resolve the target physical device ---------------------------------------
if [ -z "$DEVICE_ID" ]; then
  MATCHING_IDS=()
  while IFS= read -r id; do
    [ -n "$id" ] && MATCHING_IDS+=("$id")
  done < <(xcrun devicectl list devices 2>/dev/null \
    | grep -iE "$DEVICE_GREP" \
    | grep -oiE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' \
    | awk '!seen[$0]++' || true)
  if [ "$REQUIRE_SINGLE_DEVICE" -eq 1 ] && [ "${#MATCHING_IDS[@]}" -gt 1 ]; then
    die "multiple $DEVICE_LABEL devices found; set $DEVICE_ENV_NAME to one of:
$(printf '  %s\n' "${MATCHING_IDS[@]}" | sed 's/^/  /')"
  fi
  DEVICE_ID="${MATCHING_IDS[0]:-}"
fi
[ -n "$DEVICE_ID" ] || die "no paired $DEVICE_LABEL found. Plug it in / pair it, or set $DEVICE_ENV_NAME.
  Check with: xcrun devicectl list devices"
echo "device:  $(mask_id "$DEVICE_ID")"

DEVICE_LINE=$(xcrun devicectl list devices 2>/dev/null | grep -i "$DEVICE_ID" | head -1 || true)
DEVICE_STATE=$(printf '%s\n' "$DEVICE_LINE" | grep -oiE 'available|unavailable' | head -1 || true)
if [ "$DEVICE_STATE" = "unavailable" ]; then
  if [ "$PLATFORM" = "visionos" ]; then
    echo "  ⚠️  device reports 'unavailable' — wake/put on the headset and keep it on the same Wi-Fi."
  else
    echo "  ⚠️  device reports 'unavailable' — unlock it, keep it connected/on Wi-Fi, and trust this Mac."
  fi
fi

# --- Resolve the signing team (cert OU, NOT the CN parenthetical) -------------
if [ -z "$TEAM" ]; then
  TEAM=$(security find-certificate -a -c "Apple Development" -p 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null \
    | grep -oE 'OU=[^,/]+' | head -1 | cut -d= -f2 || true)
fi
[ -n "$TEAM" ] || die "could not derive a development team. Is an Apple Development cert in
  the keychain and an Apple ID signed into Xcode (Settings ▸ Accounts)? Or set $TEAM_ENV_NAME."
echo "team:    $(mask_id "$TEAM")"

# Prune only matching short-lived/expired development profiles before building so
# -allowProvisioningUpdates fetches a fresh profile instead of re-embedding a stale one.
if [ "$REFRESH_SHORT" != "0" ]; then
  "$PROFILE_HELPER" prune \
    --bundle-id "$BUNDLE_ID" \
    --team "$TEAM" \
    --kind development \
    --short-ttl-days 14 || true
fi

# --- Build (signed, device slice) ---------------------------------------------
# LINK-SKIP guard (see CLAUDE.md): wipe this worktree's device DerivedData first so
# the build is clean (no incremental link to skip) and a stale binary can't survive.
if [ "$BUILD" -eq 1 ]; then
  rm -rf "$DD"
  VERSION_ARGS=()
  while IFS= read -r arg; do VERSION_ARGS+=("$arg"); done < <(scripts/build-version-args.sh -configuration Debug)
  echo "building ($BUILD_LABEL)…"
  xcodebuild "${VERSION_ARGS[@]}" -project Labstream.xcodeproj -scheme "$SCHEME" \
    -destination "platform=$DEST_PLATFORM,id=$DEVICE_ID" \
    -configuration Debug \
    -derivedDataPath "$DD" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    DEVELOPMENT_TEAM="$TEAM" \
    build >"$BUILD_LOG" 2>&1 \
    || { tail -25 "$BUILD_LOG" | redact_stream >&2; die "build failed (full log: $BUILD_LOG)"; }
fi

# --- Locate and sanity-check this worktree's device build product -------------
[ -d "$APP" ] || die "no device build product for this worktree at $APP. Build first (omit --no-build)."

SIGNED_TEAM=$(codesign -dvvv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -1)
[ "$SIGNED_TEAM" = "$TEAM" ] || echo "  ⚠️  built app TeamIdentifier=$(mask_id "$SIGNED_TEAM") (expected $(mask_id "$TEAM"))"
echo "app:     $APP  (team $(mask_id "$SIGNED_TEAM"))"

if [ -f "$APP/embedded.mobileprovision" ]; then
  eval "$("$PROFILE_HELPER" summary --format env "$APP/embedded.mobileprovision")"
  echo "profile: profile_expires=$PROFILE_EXPIRATION time_to_live_days=$PROFILE_TIME_TO_LIVE_DAYS get_task_allow=$PROFILE_GET_TASK_ALLOW remaining_hours=$PROFILE_REMAINING_HOURS remaining_days=$PROFILE_REMAINING_DAYS"
  if [ -n "$PROFILE_TIME_TO_LIVE_DAYS" ] && [ "$PROFILE_TIME_TO_LIVE_DAYS" -le 14 ]; then
    echo "  ⚠️  short-lived development profile; reinstalling before expiry usually does not roll the date forward."
    if [ "$PLATFORM" = "visionos" ]; then
      echo "     For travel/offline use, prefer scripts/deploy-ad-hoc-to-device.sh or TestFlight/App Store."
    fi
    if [ -n "$PROFILE_REMAINING_HOURS" ] && [ "$PROFILE_REMAINING_HOURS" -lt 144 ]; then
      echo "  ❌ refusing to install a short-lived profile with <6 days remaining."
      echo "     Re-run with $REFRESH_ENV_NAME=1, check Xcode account signing,"
      echo "     or use Ad Hoc/TestFlight for longer-lived installs."
      exit 1
    fi
  elif [ -n "$PROFILE_REMAINING_HOURS" ] && [ "$PROFILE_REMAINING_HOURS" -lt 72 ]; then
    echo "  ⚠️  provisioning profile expires soon; regenerate/reinstall before relying on it offline."
  fi
fi

# --- Install and optionally launch --------------------------------------------
echo "installing to device…"
xcrun devicectl device install app --device "$DEVICE_ID" "$APP" 2>&1 | redact_stream

if [ "$LAUNCH" -eq 1 ]; then
  if [ "$PLATFORM" = "visionos" ]; then
    echo "launching… (the headset must be awake/worn to actually appear)"
    xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID" 2>&1 | redact_stream || \
      echo "  (launch failed — open it from the Home View on the headset instead)"
  else
    echo "launching…"
    xcrun devicectl device process launch --device "$DEVICE_ID" --terminate-existing "$BUNDLE_ID" 2>&1 | redact_stream || \
      echo "  (launch failed — if install succeeded, open it from the device Home Screen instead)"
  fi
fi

if [ "$PLATFORM" = "visionos" ]; then
  echo "✅ $BUNDLE_ID deployed to $(mask_id "$DEVICE_ID")"
else
  echo "✅ $BUNDLE_ID ($SCHEME) deployed to $(mask_id "$DEVICE_ID")"
fi
