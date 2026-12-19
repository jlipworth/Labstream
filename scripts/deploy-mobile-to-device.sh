#!/usr/bin/env bash
# Deploy the LabstreamMobile app to a physical iPhone or iPad.
# Delegates to scripts/deploy-device.sh --platform ios.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deploy-device.sh" --platform ios "$@"
