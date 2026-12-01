#!/usr/bin/env bash
# End-to-end update test with the local test server (PLATFORM=local).
#
# Provisions a device with firmware 1.0.0, keeps it running in QEMU, and checks:
#   1. a good release (1.0.1) is downloaded, boots on trial and is confirmed
#   2. a bad release (1.0.2, self-test always fails) rolls back to 1.0.1,
#      and the device does not try to install 1.0.2 again
#   3. secure profile only: an unsigned release (1.0.3) is refused at install,
#      and the device stays on 1.0.1
#
# Run with: make ota-test [PROFILE=qemu-secure]  (builds everything it needs first)
# Usage (inside the container): bash factory/ota_cycle_test.sh <profile>
set -euo pipefail

PROFILE="${1:-qemu}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
SERIAL="OTA-TEST-$( [[ "$PROFILE" == qemu-secure ]] && echo SEC || echo PLAIN )"
DEVICE="$REPO/devices/$SERIAL"
LOG="$DEVICE/ota-test.log"
TOOLS="python3 $REPO/factory/factory_tools.py"
B="$REPO/build"
STEP_TIMEOUT_S=240

fail() { echo "FAIL: $*" >&2; echo "log: $LOG" >&2; exit 1; }
step() { echo; echo "== $*"; }

need() { [[ -f "$1/esp32-ota.bin" ]] || fail "no build in $1 (run through: make ota-test PROFILE=$PROFILE)"; }
need "$B/$PROFILE-local"
need "$B/$PROFILE-local-release-1.0.1"
need "$B/$PROFILE-local-release-1.0.2-bad"
[[ "$PROFILE" == qemu-secure ]] && need "$B/qemu-local-release-1.0.3"

SERVER_PID=""; QEMU_PID=""
cleanup() {
    [[ -n "$QEMU_PID" ]] && kill "$QEMU_PID" 2>/dev/null || true
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true
    wait 2>/dev/null || true
}
trap cleanup EXIT

# Waits until an OTA_STATUS line printed after line <from> matches a jq test.
# Prints that line's JSON.
wait_status() { # <from line> <jq test> <what>
    local from="$1" test="$2" what="$3" line
    for _ in $(seq "$STEP_TIMEOUT_S"); do
        while IFS= read -r line; do
            if jq -e "$test" <<<"$line" >/dev/null 2>&1; then echo "$line"; return 0; fi
        done < <(tail -n +"$from" "$LOG" | sed -n 's/.*OTA_STATUS //p')
        kill -0 "$QEMU_PID" 2>/dev/null || fail "QEMU stopped while waiting for: $what"
        sleep 1
    done
    fail "timed out after ${STEP_TIMEOUT_S}s waiting for: $what"
}
log_lines() { wc -l < "$LOG"; }

step "Provision $SERIAL with 1.0.0 ($PROFILE)"
rm -rf "$DEVICE" "$REPO/factory/records/$SERIAL.json" "$REPO/dist/local"
mkdir -p "$REPO/devices"
bash "$REPO/factory/provision.sh" "$SERIAL" "$PROFILE" local > "$DEVICE.provision.log" 2>&1 \
    || { cat "$DEVICE.provision.log"; fail "provisioning failed"; }
mv "$DEVICE.provision.log" "$DEVICE/provision.log"
echo "ok: provisioned (see $DEVICE/provision.log)"

step "Start the test server and the device"
python3 "$REPO/release/local_server.py" > "$DEVICE/server.log" 2>&1 &
SERVER_PID=$!
: > "$LOG"
qemu-system-xtensa -M esp32 -m 4M \
    -drive "file=$DEVICE/flash.bin,if=mtd,format=raw" \
    -drive "file=$DEVICE/efuse.bin,if=none,format=raw,id=efuse" \
    -global driver=nvram.esp32.efuse,property=drive,value=efuse \
    -global driver=timer.esp32.timg,property=wdt_disable,value=true \
    -nic user,model=open_eth \
    -display none -monitor none -serial "file:$LOG" >/dev/null 2>&1 &
QEMU_PID=$!
wait_status 1 '.version == "1.0.0" and .self_test == "pass"' "device running 1.0.0" >/dev/null
echo "ok: device running 1.0.0, nothing offered yet"

step "1. Good release 1.0.1: installed, trial boot, confirmed"
from=$(log_lines)
bash "$REPO/release/local.sh" "$B/$PROFILE-local-release-1.0.1" 1.0.1
s=$(wait_status "$from" '.version == "1.0.1"' "device booting 1.0.1")
jq -e '.action == "marked_valid" and .partition == "ota_1" and .last_event == "updated"' <<<"$s" >/dev/null \
    || fail "1.0.1 not confirmed: $s"
echo "ok: $s"

step "2. Bad release 1.0.2: trial boot fails, device rolls back to 1.0.1"
from=$(log_lines)
bash "$REPO/release/local.sh" "$B/$PROFILE-local-release-1.0.2-bad" 1.0.2
s=$(wait_status "$from" '.version == "1.0.2"' "device booting 1.0.2 on trial")
jq -e '.action == "rollback" and .self_test == "fail"' <<<"$s" >/dev/null || fail "1.0.2 not rolled back: $s"
echo "ok: trial boot: $s"
s=$(wait_status "$from" '.version == "1.0.1" and .last_event == "rolled_back"' "device back on 1.0.1")
jq -e '.partition == "ota_1" and .state == "valid"' <<<"$s" >/dev/null || fail "unexpected state after rollback: $s"
echo "ok: after rollback: $s"

echo "waiting 30 s to check 1.0.2 is not installed again"
sleep 30
installs=$(tail -n +"$from" "$LOG" | grep -c "installing 1.0.2" || true)
(( installs == 1 )) || fail "1.0.2 was installed $installs times"
grep -q "1.0.2 rolled back on this device before" "$LOG" || fail "no refusal of 1.0.2 in the log"
echo "ok: 1.0.2 refused on later checks (rolled back on this device before)"

if [[ "$PROFILE" == qemu-secure ]]; then
    step "3. Unsigned release 1.0.3: refused at install, device stays on 1.0.1"
    from=$(log_lines)
    bash "$REPO/release/local.sh" "$B/qemu-local-release-1.0.3" 1.0.3
    s=$(wait_status "$from" '.action == "install_failed"' "install of 1.0.3 failing")
    jq -e '.version == "1.0.1" and .last_event == "install_failed"' <<<"$s" >/dev/null \
        || fail "unexpected status: $s"
    grep -q "image failed verification" "$LOG" || fail "1.0.3 failed, but not on verification"
    echo "ok: $s"
fi

echo
echo "PASS: update, rollback$( [[ "$PROFILE" == qemu-secure ]] && echo ' and signature' ) checks on $SERIAL ($PROFILE)"
