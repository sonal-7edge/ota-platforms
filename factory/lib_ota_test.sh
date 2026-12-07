# Shared helpers for the QEMU update tests (sourced, not run).
# Expects REPO to be set. Each test runs devices from devices/<serial>/ and the
# local test server from release/local_server.py.

TOOLS="python3 $REPO/factory/factory_tools.py"
SIGNING_KEY="$REPO/keys/dev_secure_boot_signing_key.pem"
STEP_TIMEOUT_S="${STEP_TIMEOUT_S:-240}"

declare -A QEMU_PIDS=()   # serial -> pid
SERVER_PID=""

fail() { echo "FAIL: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }
now() { date +%s.%N; }

# Prints the current number of lines in a device log, as a "from" marker.
log_lines() { wc -l < "$REPO/devices/$1/test.log"; }

server_start() {
    python3 "$REPO/release/local_server.py" >> "$1" 2>&1 &
    SERVER_PID=$!
    sleep 1
    kill -0 "$SERVER_PID" 2>/dev/null || fail "test server did not start (see $1)"
}

# Boots a device in the background, appending its serial output to test.log.
qemu_start() { # <serial>
    local dev="$REPO/devices/$1"
    echo "---- power on $(date +%T) ----" >> "$dev/test.log"
    rm -f "$dev/serial.tmp"   # so the log copy below never re-reads the last run
    qemu-system-xtensa -M esp32 -m 4M \
        -drive "file=$dev/flash.bin,if=mtd,format=raw" \
        -drive "file=$dev/efuse.bin,if=none,format=raw,id=efuse" \
        -global driver=nvram.esp32.efuse,property=drive,value=efuse \
        -global driver=timer.esp32.timg,property=wdt_disable,value=true \
        -nic user,model=open_eth \
        -display none -monitor none -serial "file:$dev/serial.tmp" >/dev/null 2>&1 &
    QEMU_PIDS[$1]=$!
    # QEMU truncates its serial file on start, so copy it into the running log.
    tail -n +1 -F "$dev/serial.tmp" 2>/dev/null >> "$dev/test.log" &
    eval "TAIL_PID_${1//-/_}=$!"
}

# Cuts power: kills QEMU at once, with no chance to finish what it is doing.
qemu_kill() { # <serial>
    local pid="${QEMU_PIDS[$1]:-}" tvar="TAIL_PID_${1//-/_}"
    # "wait" returns QEMU's exit status (137 after SIGKILL), so ignore it.
    if [[ -n "$pid" ]]; then kill -9 "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    sleep 0.3
    if [[ -n "${!tvar:-}" ]]; then kill "${!tvar}" 2>/dev/null || true; fi
    echo "---- power cut $(date +%T) ----" >> "$REPO/devices/$1/test.log"
    QEMU_PIDS[$1]=""
}

stop_all() {
    local s
    for s in "${!QEMU_PIDS[@]}"; do if [[ -n "${QEMU_PIDS[$s]}" ]]; then qemu_kill "$s"; fi; done
    if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID" 2>/dev/null || true; fi
    pkill -f "tail -n \+1 -F $REPO/devices/" 2>/dev/null || true
    wait 2>/dev/null || true
}

# Waits until a log line after <from> matches a regex. Polls quickly, so it can
# be used to cut power at a precise moment.
wait_log() { # <serial> <from line> <regex> <what> [timeout s]
    local dev="$REPO/devices/$1" deadline=$(( $(date +%s) + ${5:-$STEP_TIMEOUT_S} ))
    while (( $(date +%s) < deadline )); do
        tail -n +"$2" "$dev/test.log" | grep -qE "$3" && return 0
        [[ -n "${QEMU_PIDS[$1]:-}" ]] && ! kill -0 "${QEMU_PIDS[$1]}" 2>/dev/null && fail "$1: QEMU stopped while waiting for: $4"
        sleep 0.1
    done
    fail "$1: timed out waiting for: $4 (log: $dev/test.log)"
}

# Waits until an OTA_STATUS line after <from> matches a jq test; prints its JSON.
wait_status() { # <serial> <from line> <jq test> <what> [timeout s]
    local dev="$REPO/devices/$1" deadline=$(( $(date +%s) + ${5:-$STEP_TIMEOUT_S} )) line
    while (( $(date +%s) < deadline )); do
        while IFS= read -r line; do
            if jq -e "$3" <<<"$line" >/dev/null 2>&1; then echo "$line"; return 0; fi
        done < <(tail -n +"$2" "$dev/test.log" | sed -n 's/.*OTA_STATUS //p')
        [[ -n "${QEMU_PIDS[$1]:-}" ]] && ! kill -0 "${QEMU_PIDS[$1]}" 2>/dev/null && fail "$1: QEMU stopped while waiting for: $4"
        sleep 0.5
    done
    fail "$1: timed out after ${5:-$STEP_TIMEOUT_S}s waiting for: $4 (log: $dev/test.log)"
}

# Makes <version> from a release build without rebuilding: restamps the
# version and, for Secure Boot, signs it with the development key.
# Prints the image path.
make_image() { # <release build dir> <version> <profile> <work dir>
    local build="$1" version="$2" profile="$3" work="$4" out
    mkdir -p "$work"
    out="$work/esp32-ota-$version.bin"
    if [[ "$profile" == qemu-secure ]]; then
        [[ -f "$build/esp32-ota-unsigned.bin" ]] || fail "no unsigned image in $build"
        $TOOLS restamp "$build/esp32-ota-unsigned.bin" "$version" "$work/unsigned-$version.bin"
        python -m espsecure sign-data --version 2 --keyfile "$SIGNING_KEY" \
            --output "$out" "$work/unsigned-$version.bin" >/dev/null
    else
        $TOOLS restamp "$build/esp32-ota.bin" "$version" "$out"
    fi
    echo "$out"
}

publish() { # <image> <version>
    bash "$REPO/release/local.sh" "$1" "$2" >/dev/null
}

set_fault() { # <drop_at fraction> <times>
    mkdir -p "$REPO/dist/local"
    printf '{"drop_at": %s, "times": %s}\n' "$1" "$2" > "$REPO/dist/local/faults.json"
}

provision() { # <serial> <profile>
    rm -rf "$REPO/devices/$1" "$REPO/factory/records/$1.json"
    mkdir -p "$REPO/devices"
    bash "$REPO/factory/provision.sh" "$1" "$2" local > "$REPO/devices/$1.provision.log" 2>&1 \
        || { tail -20 "$REPO/devices/$1.provision.log"; fail "provisioning $1 failed"; }
    mv "$REPO/devices/$1.provision.log" "$REPO/devices/$1/provision.log"
    : > "$REPO/devices/$1/test.log"
}
