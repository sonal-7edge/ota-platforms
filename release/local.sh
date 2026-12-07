#!/usr/bin/env bash
# Publishes a built firmware to the local test server (release/local_server.py).
# The cohort and rollout arguments are accepted for the same call shape as the
# other platforms, but the local server offers one release to every device.
#
# Called by: make release PLATFORM=local VERSION=<v>
# Usage (inside the container): bash release/local.sh <build dir | image.bin> <version> [cohort] [rollout %]
set -euo pipefail

BUILD="${1:?usage: local.sh <build dir | image.bin> <version>}"
VERSION="${2:?version missing}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$REPO/dist/local"

if [[ -f "$BUILD" ]]; then IMAGE="$BUILD"; else IMAGE="$BUILD/esp32-ota.bin"; fi
[[ -f "$IMAGE" ]] || { echo "FAIL: no firmware in $BUILD" >&2; exit 1; }
mkdir -p "$DIST"
# Firmware first, then the version, each replaced in one step, so a device
# never sees a version whose firmware is not there yet.
cp "$IMAGE" "$DIST/firmware.bin.tmp" && mv "$DIST/firmware.bin.tmp" "$DIST/firmware.bin"
echo "$VERSION" > "$DIST/latest.txt.tmp" && mv "$DIST/latest.txt.tmp" "$DIST/latest.txt"
echo "PASS: local test server now offers $VERSION ($(stat -c %s "$DIST/firmware.bin") bytes)"
