#!/usr/bin/env bash
# Publishes a built firmware to Memfault so devices can download it.
#
#   1. upload the firmware as the OTA payload for this hardware and software type
#   2. upload the symbol file, so Memfault can decode crashes from this version
#   3. deploy the release to a cohort, to a percentage of its devices
#
# Called by: make release PLATFORM=memfault VERSION=<v> [COHORT=default] [ROLLOUT=100]
# Usage (inside the container): bash release/memfault.sh <build dir> <version> <cohort> <rollout %>
set -euo pipefail

BUILD="${1:?usage: memfault.sh <build dir> <version> <cohort> <rollout %>}"
VERSION="${2:?version missing}"
COHORT="${3:-default}"
ROLLOUT="${4:-100}"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO/keys/memfault.env"

# Must match what the device reports: hw_rev is written by the factory
# (factory/provision.sh) and the software type is set in the Memfault adapter.
HARDWARE_VERSION="esp32-devkitv1-qemu"
SOFTWARE_TYPE="esp32-ota"

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || fail "no $ENV_FILE; copy release/memfault.env.example there and fill it in"
# shellcheck disable=SC1090
source "$ENV_FILE"
for v in MEMFAULT_ORG MEMFAULT_PROJECT MEMFAULT_EMAIL MEMFAULT_USER_API_KEY; do
    [[ -n "${!v:-}" ]] || fail "$v is empty in $ENV_FILE"
done
[[ "$ROLLOUT" =~ ^[0-9]+$ ]] && (( ROLLOUT >= 1 && ROLLOUT <= 100 )) || fail "rollout must be 1-100, got '$ROLLOUT'"
[[ -f "$BUILD/esp32-ota.bin" && -f "$BUILD/esp32-ota.elf" ]] || fail "no firmware in $BUILD"

# The version inside the image is what the device compares against, so make
# sure the build really is the version being published.
BUILT_VERSION="$(python3 - "$BUILD/esp32-ota.bin" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
# esp_app_desc_t follows the 24-byte image header and the 8-byte first segment
# header; its version field is 32 bytes at offset 16.
desc = data[24 + 8:]
assert int.from_bytes(desc[0:4], "little") == 0xABCD5432, "no app description"
print(desc[16:48].split(b"\0")[0].decode())
PY
)"
[[ "$BUILT_VERSION" == "$VERSION" ]] || fail "$BUILD/esp32-ota.bin is version '$BUILT_VERSION', not '$VERSION'"

mflt() {
    memfault --email "$MEMFAULT_EMAIL" --password "$MEMFAULT_USER_API_KEY" \
             --org "$MEMFAULT_ORG" --project "$MEMFAULT_PROJECT" "$@"
}

echo "== 1. Upload firmware $VERSION ($HARDWARE_VERSION / $SOFTWARE_TYPE)"
mflt upload-ota-payload \
    --hardware-version "$HARDWARE_VERSION" \
    --software-type "$SOFTWARE_TYPE" \
    --software-version "$VERSION" \
    "$BUILD/esp32-ota.bin"

echo "== 2. Upload symbols"
mflt upload-mcu-symbols "$BUILD/esp32-ota.elf"

echo "== 3. Deploy $VERSION to cohort '$COHORT' ($ROLLOUT% of devices)"
mflt deploy-release --release-version "$VERSION" --cohort "$COHORT" --rollout-percent "$ROLLOUT"

echo
echo "PASS: $VERSION is live for $ROLLOUT% of '$COHORT'. Devices pick it up on their next check."
