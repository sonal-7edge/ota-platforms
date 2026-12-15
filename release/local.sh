#!/usr/bin/env bash
# Publishes a built firmware to the local test server (release/local_server.py).
# The release goes to the cohort (default: every device) and the first
# rollout % of it; change either later with release/local_rollout.py.
#
# Called by: make release PLATFORM=local VERSION=<v>
# Usage (inside the container): bash release/local.sh <build dir | image.bin> <version> [cohort] [rollout %]
set -euo pipefail

BUILD="${1:?usage: local.sh <build dir | image.bin> <version>}"
VERSION="${2:?version missing}"
COHORT="${3:-default}"
ROLLOUT="${4:-100}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$REPO/dist/local"

if [[ -f "$BUILD" ]]; then IMAGE="$BUILD"; else IMAGE="$BUILD/esp32-ota.bin"; fi
[[ -f "$IMAGE" ]] || { echo "FAIL: no firmware in $BUILD" >&2; exit 1; }
mkdir -p "$DIST"
# Firmware first, then the version, each replaced in one step, so a device
# never sees a version whose firmware is not there yet.
cp "$IMAGE" "$DIST/firmware.bin.tmp" && mv "$DIST/firmware.bin.tmp" "$DIST/firmware.bin"
# Rollout rules before the version, so the new version is never offered
# more widely than asked, even for a moment.
[[ "$ROLLOUT" =~ ^[0-9]+$ && "$ROLLOUT" -le 100 ]] || { echo "FAIL: rollout must be 0-100" >&2; exit 1; }
printf '{"version": "%s", "cohort": "%s", "percent": %s, "paused": false}\n' "$VERSION" "$COHORT" "$ROLLOUT" \
    > "$DIST/rollout.json.tmp" && mv "$DIST/rollout.json.tmp" "$DIST/rollout.json"
echo "$VERSION" > "$DIST/latest.txt.tmp" && mv "$DIST/latest.txt.tmp" "$DIST/latest.txt"
echo "PASS: local test server now offers $VERSION ($(stat -c %s "$DIST/firmware.bin") bytes) to cohort $COHORT, $ROLLOUT%"
