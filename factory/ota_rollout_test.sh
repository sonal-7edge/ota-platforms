#!/usr/bin/env bash
# Staged rollout on the local test server (SEIII-744), with two devices:
#   1. a release to a "beta" cohort reaches only the beta device, then
#      widening to every device brings the other one up
#   2. a percentage rollout reaches only the devices in the first N percent,
#      then 100% brings the rest
#   3. a paused rollout reaches nobody new, even when widened, until resumed
#   4. the fleet view lists both devices with the version and last event each
#      reported
# Run with: make ota-rollout-test [PROFILE=...]
# Usage (inside the container): bash factory/ota_rollout_test.sh <profile>
set -euo pipefail

PROFILE="${1:-qemu}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=factory/lib_ota_test.sh
source "$REPO/factory/lib_ota_test.sh"

TAG="$( [[ "$PROFILE" == qemu-secure ]] && echo SEC || echo PLAIN )"
A="ROLL-$TAG-01"
B="ROLL-$TAG-02"
GOOD="$REPO/build/$PROFILE-local-release-1.0.1"
OUT="$REPO/devices/rollout-$PROFILE"
WORK="$REPO/build/rollout-$PROFILE"
ROLL="python3 $REPO/release/local_rollout.py"
FLEET_JSON="$REPO/dist/local/fleet.json"
# Long enough for several update checks (every 10 s), to show a device is not offered a release.
HOLD_S="${HOLD_S:-45}"

[[ -f "$GOOD/esp32-ota.bin" ]] || fail "no release build in $GOOD; run: make release PROFILE=$PROFILE PLATFORM=local PUBLISH=0 VERSION=1.0.1"
trap stop_all EXIT

# Waits until a device confirms <version>.
confirmed() { # <serial> <from line> <version>
    wait_status "$1" "$2" ".version == \"$3\" and .action == \"marked_valid\"" "$1 confirms $3" >/dev/null
    echo "ok: $1 confirmed $3"
}

# Checks a device stays on its version for HOLD_S seconds and was told why.
held_back() { # <serial> <from line> <version not to install> <expected reason regex>
    sleep "$HOLD_S"
    if tail -n +"$2" "$REPO/devices/$1/test.log" | grep -qE "server offers $3|installing $3"; then
        fail "$1 was offered $3 but should not have been"
    fi
    local offer
    offer="$(jq -r --arg s "$1" '.[$s].offer // ""' "$FLEET_JSON")"
    [[ "$offer" =~ $4 ]] || fail "$1: server decision was '$offer', expected /$4/"
    echo "ok: $1 not offered $3 for ${HOLD_S}s ($offer)"
}

publish_to() { # <version> <cohort> <percent>
    local image
    image="$(make_image "$GOOD" "$1" "$PROFILE" "$WORK")"
    bash "$REPO/release/local.sh" "$image" "$1" "$2" "$3"
}

step "Provision $A and $B with 1.0.0 ($PROFILE)"
rm -rf "$OUT" "$WORK" "$REPO/dist/local"
mkdir -p "$OUT"
provision "$A" "$PROFILE"; provision "$B" "$PROFILE"
server_start "$OUT/server.log"
qemu_start "$A"; qemu_start "$B"
for s in "$A" "$B"; do
    wait_status "$s" 1 '.version == "1.0.0" and .self_test == "pass"' "$s running 1.0.0" >/dev/null
done
deadline=$(( $(date +%s) + 120 ))
until [[ -f "$FLEET_JSON" ]] && [[ "$(jq -r '[.[] | select(.version == "1.0.0")] | length' "$FLEET_JSON")" == 2 ]]; do
    (( $(date +%s) < deadline )) || fail "fleet view never listed both devices on 1.0.0"
    sleep 2
done
echo "ok: both running 1.0.0 and listed in the fleet view"

step "1. Cohort: 1.0.1 to beta ($A only), then to every device"
$ROLL set-cohort beta "$A"
fa=$(log_lines "$A"); fb=$(log_lines "$B")
publish_to 1.0.1 beta 100
confirmed "$A" "$fa" 1.0.1
held_back "$B" "$fb" 1.0.1 'not in cohort beta'
fb=$(log_lines "$B")
$ROLL cohort default
confirmed "$B" "$fb" 1.0.1

step "2. Percentage: 1.0.2 to the first N% of every device, then 100%"
ba=$($ROLL bucket "$A" 1.0.2); bb=$($ROLL bucket "$B" 1.0.2)
echo "rollout buckets for 1.0.2: $A $ba, $B $bb"
if (( ba == bb )); then fail "both devices share bucket $ba; pick other serials"; fi
if (( ba < bb )); then first="$A"; rest="$B"; pct=$(( ba + 1 )); else first="$B"; rest="$A"; pct=$(( bb + 1 )); fi
ff=$(log_lines "$first"); fr=$(log_lines "$rest")
publish_to 1.0.2 default "$pct"
confirmed "$first" "$ff" 1.0.2
held_back "$rest" "$fr" 1.0.2 "outside the first $pct%"
fr=$(log_lines "$rest")
$ROLL percent 100
confirmed "$rest" "$fr" 1.0.2

step "3. Pause: 1.0.3 to beta, paused, widened while paused, then resumed"
fa=$(log_lines "$A")
publish_to 1.0.3 beta 100
confirmed "$A" "$fa" 1.0.3
$ROLL pause
$ROLL cohort default
fb=$(log_lines "$B")
held_back "$B" "$fb" 1.0.3 'rollout paused'
fb=$(log_lines "$B")
$ROLL resume
confirmed "$B" "$fb" 1.0.3

step "4. Fleet view"
deadline=$(( $(date +%s) + 60 ))
until [[ "$(jq -r '[.[] | select(.version == "1.0.3")] | length' "$FLEET_JSON")" == 2 ]]; do
    (( $(date +%s) < deadline )) || fail "fleet view does not show both devices on 1.0.3"
    sleep 2
done
python3 -c 'import ssl, sys, urllib.request
sys.stdout.write(urllib.request.urlopen("https://127.0.0.1:8070/fleet", context=ssl._create_unverified_context()).read().decode())' \
    > "$OUT/fleet.html" || fail "fleet page not served"
grep -q "Fleet: 2 devices" "$OUT/fleet.html" || fail "fleet page does not list 2 devices"
cp "$FLEET_JSON" "$OUT/fleet.json"
$ROLL show | tee "$OUT/fleet.txt"
echo "ok: fleet view lists both devices on 1.0.3 (saved in $OUT)"

echo
echo "PASS: cohort, percentage and paused rollouts, and the fleet view, on $A and $B ($PROFILE)"
