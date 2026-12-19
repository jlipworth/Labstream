#!/usr/bin/env bash
# Deploy the locally-built Labstream app to a physical Apple Vision Pro over Wi-Fi.
# Delegates to scripts/deploy-device.sh --platform visionos.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deploy-device.sh" --platform visionos "$@"
