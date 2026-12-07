#!/usr/bin/env bash
# Failure tests for the update path: interrupted downloads (SEIII-753) and power
# loss at the worst moments of an install (SEIII-755). Passes only if, after
# every fault, the device boots a working firmware and still reaches the
# release in the end: no fault may leave it unusable.
#
#   A. interrupted download: the connection drops halfway, twice in a row
#   B. power cut at five moments of an install:
#      B1 during the download (40%)
#      B2 the moment the download completes (verifying, switching the slot)
#      B3 after the switch, before the restart
#      B4 during the trial boot, before the new firmware confirms itself
#      B5 power cut during the first boot of the old firmware after B4
#
# Every release is made from one build by restamping its version (and, for
# Secure Boot, signing it again), so no rebuilds are needed.
#
# Run with: make ota-failure-test [PROFILE=qemu-secure]
# Usage (inside the container): bash factory/ota_failure_test.sh <profile>
set -euo pipefail

PROFILE="${1:-qemu}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=factory/lib_ota_test.sh
source "$REPO/factory/lib_ota_test.sh"

SERIAL="FAIL-TEST-$( [[ "$PROFILE" == qemu-secure ]] && echo SEC || echo PLAIN )"
BASE="$REPO/build/$PROFILE-local-release-1.0.1"
WORK="$REPO/build/failure-test-$PROFILE"
[[ -f "$REPO/build/$PROFILE-local/esp32-ota.bin" ]] || fail "no factory build; run: make build PROFILE=$PROFILE PLATFORM=local"
[[ -f "$BASE/esp32-ota.bin" ]] || fail "no release build; run: make release PROFILE=$PROFILE PLATFORM=local PUBLISH=0 VERSION=1.0.1"
trap stop_all EXIT

RESULTS=()
result() { RESULTS+=("$1"); echo "ok: $1"; }

# After a power cut: boot again and check the device comes up working.
power_on_and_check() { # <what>
    local from s
    from=$(log_lines "$SERIAL")
    POWER_FROM=$from
    qemu_start "$SERIAL"
    s=$(wait_status "$SERIAL" "$from" '.self_test != null' "first status after power returned ($1)")
    jq -e '.self_test == "pass"' <<<"$s" >/dev/null || fail "$1: device came back unhealthy: $s"
    echo "   after power returned: $(jq -c '{version,partition,state,action,last_event,event_reason}' <<<"$s")"
    LAST_STATUS="$s"
}

# Publishes <version>, waits for <log regex>, then cuts power.
cut_power_at() { # <version> <regex> <what>
    local from
    from=$(log_lines "$SERIAL")
    publish "$(make_image "$BASE" "$1" "$PROFILE" "$WORK")" "$1"
    wait_log "$SERIAL" "$from" "$2" "$3"
    qemu_kill "$SERIAL"
    echo "   power cut: $3"
}

# Waits for <version> to be running and confirmed, anywhere since power returned.
wait_version_confirmed() { # <version>
    wait_status "$SERIAL" "$POWER_FROM" \
        ".version == \"$1\" and .state == \"valid\" and .self_test == \"pass\"" "device confirmed on $1" >/dev/null
}

step "Provision $SERIAL with 1.0.0 ($PROFILE) and start the test server"
provision "$SERIAL" "$PROFILE"
rm -rf "$REPO/dist/local" "$WORK"
server_start "$REPO/devices/$SERIAL/server.log"
qemu_start "$SERIAL"
wait_status "$SERIAL" 1 '.version == "1.0.0" and .self_test == "pass"' "device running 1.0.0" >/dev/null
echo "ok: running 1.0.0"

step "A. Interrupted download: connection drops at 50%, two attempts in a row"
from=$(log_lines "$SERIAL")
set_fault 0.5 2
publish "$(make_image "$BASE" 1.0.1 "$PROFILE" "$WORK")" 1.0.1
s=$(wait_status "$SERIAL" "$from" '.action == "install_failed"' "first failed download")
jq -e '.version == "1.0.0" and .partition == "ota_0" and .state == "valid" and (.event_reason | test("download interrupted"))' <<<"$s" >/dev/null \
    || fail "unexpected status after a dropped download: $s"
echo "   $(jq -c '{version,partition,action,event_reason}' <<<"$s")"
s=$(wait_status "$SERIAL" "$from" '.version == "1.0.1" and .action == "marked_valid"' "1.0.1 installed after the drops")
drops=$(grep -c "fault: dropping" "$REPO/devices/$SERIAL/server.log" || true)
(( drops == 2 )) || fail "expected 2 dropped downloads, server dropped $drops"
result "A  download dropped twice at 50%: device stayed on 1.0.0, retried, and confirmed 1.0.1"

step "B1. Power cut during the download (40%)"
cut_power_at 1.0.2 "download 40%" "1.0.2 download at 40%"
power_on_and_check "B1"
jq -e '.version == "1.0.1" and .partition == "ota_1"' <<<"$LAST_STATUS" >/dev/null || fail "B1: expected 1.0.1 in ota_1: $LAST_STATUS"
wait_version_confirmed 1.0.2
result "B1 power cut at 40% of the download: booted 1.0.1, downloaded again, confirmed 1.0.2"

step "B2. Power cut as the download completes (verifying, switching the slot)"
cut_power_at 1.0.3 "download complete, verifying 1.0.3" "1.0.3 downloaded, verifying"
power_on_and_check "B2"
case "$(jq -r .version <<<"$LAST_STATUS")" in
    1.0.2) b2="booted 1.0.2 (switch not done), $(jq -r .last_event <<<"$LAST_STATUS") reported, installed again" ;;
    1.0.3) b2="booted 1.0.3 on trial (switch already done)" ;;
    *) fail "B2: unexpected version: $LAST_STATUS" ;;
esac
wait_version_confirmed 1.0.3
result "B2 power cut while verifying: $b2, confirmed 1.0.3"

step "B3. Power cut after the switch, before the restart"
cut_power_at 1.0.4 "staged in the spare slot" "1.0.4 staged, restart pending"
power_on_and_check "B3"
jq -e '.version == "1.0.4" and .action == "marked_valid"' <<<"$LAST_STATUS" >/dev/null || fail "B3: expected 1.0.4 to boot on trial and confirm: $LAST_STATUS"
result "B3 power cut before the restart: booted 1.0.4 on trial and confirmed it"

step "B4. Power cut during the trial boot, before 1.0.5 confirms itself"
cut_power_at 1.0.5 "firmware 1.0.5 in ota_[01], state pending_verify" "1.0.5 on trial, not yet confirmed"
power_on_and_check "B4"
jq -e '.version == "1.0.4" and .last_event == "rolled_back" and .event_to == "1.0.5"' <<<"$LAST_STATUS" >/dev/null \
    || fail "B4: expected a rollback to 1.0.4: $LAST_STATUS"
from=$(log_lines "$SERIAL")
wait_log "$SERIAL" "$from" "1.0.5 rolled back on this device before" "1.0.5 refused after the rollback" 60
result "B4 power cut on trial boot: bootloader went back to 1.0.4, rollback reported, 1.0.5 not retried"

step "B5. Power cut during the next boot, then a newer release"
qemu_kill "$SERIAL"
power_on_and_check "B5"
jq -e '.version == "1.0.4" and .state == "valid"' <<<"$LAST_STATUS" >/dev/null || fail "B5: expected 1.0.4: $LAST_STATUS"
publish "$(make_image "$BASE" 1.0.6 "$PROFILE" "$WORK")" 1.0.6
wait_version_confirmed 1.0.6
result "B5 power cut on a normal boot: 1.0.4 booted again; the fix release 1.0.6 installed and confirmed"

echo
echo "Summary ($SERIAL, $PROFILE):"
printf '  %s\n' "${RESULTS[@]}"
echo
echo "PASS: no fault left $SERIAL unusable"
