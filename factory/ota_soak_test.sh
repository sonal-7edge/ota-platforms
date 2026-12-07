#!/usr/bin/env bash
# Repeated update cycles across several simulated devices, with every result
# logged (SEIII-756), for the 50+ cycle run (SEIII-743) and its report (SEIII-749).
#
# Provisions DEVICES devices with 1.0.0, runs them all in QEMU at once, then
# publishes one new release per cycle (1.1.1, 1.1.2, ...) to the local test
# server and waits for every device to reach the expected outcome:
#   good release  -> installed, trial boot, confirmed
#   bad release   -> installed, trial boot fails, rolled back (BAD_EVERY)
# Optionally the server drops the first download of a cycle (DROP_EVERY), and
# the device must retry.
#
# A cycle counts as a success for a device when it reaches the expected outcome
# within CYCLE_TIMEOUT_S and reports a passing self-test. The run passes when
# at least 95% of device-cycles succeed and no device ends up unusable.
#
# Output in devices/soak-<profile>/: results.csv (one row per device and
# cycle) and summary.md.
#
# Run with: make ota-soak [PROFILE=...] [DEVICES=3] [CYCLES=10] [BAD_EVERY=0] [DROP_EVERY=0]
# Usage (inside the container): bash factory/ota_soak_test.sh <profile> <devices> <cycles> [bad_every] [drop_every]
set -euo pipefail

PROFILE="${1:-qemu}"
DEVICES="${2:-3}"
CYCLES="${3:-10}"
BAD_EVERY="${4:-0}"
DROP_EVERY="${5:-0}"
CYCLE_TIMEOUT_S="${CYCLE_TIMEOUT_S:-420}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=factory/lib_ota_test.sh
source "$REPO/factory/lib_ota_test.sh"

TAG="$( [[ "$PROFILE" == qemu-secure ]] && echo SEC || echo PLAIN )"
GOOD="$REPO/build/$PROFILE-local-release-1.0.1"
BAD="$REPO/build/$PROFILE-local-release-1.0.2-bad"
OUT="$REPO/devices/soak-$PROFILE"
WORK="$REPO/build/soak-$PROFILE"
CSV="$OUT/results.csv"

[[ "$DEVICES" =~ ^[0-9]+$ && "$DEVICES" -ge 1 ]] || fail "devices must be a number >= 1"
[[ "$CYCLES" =~ ^[0-9]+$ && "$CYCLES" -ge 1 ]] || fail "cycles must be a number >= 1"
[[ -f "$GOOD/esp32-ota.bin" ]] || fail "no release build in $GOOD; run: make release PROFILE=$PROFILE PLATFORM=local PUBLISH=0 VERSION=1.0.1"
(( BAD_EVERY == 0 )) || [[ -f "$BAD/esp32-ota.bin" ]] || fail "no bad build in $BAD; run: make release PROFILE=$PROFILE PLATFORM=local PUBLISH=0 VERSION=1.0.2 BAD=1"
trap stop_all EXIT

SERIALS=()
for i in $(seq -f '%02g' 1 "$DEVICES"); do SERIALS+=("SOAK-$TAG-$i"); done

step "Provision ${#SERIALS[@]} devices with 1.0.0 ($PROFILE)"
rm -rf "$OUT" "$WORK" "$REPO/dist/local"
mkdir -p "$OUT"
for s in "${SERIALS[@]}"; do provision "$s" "$PROFILE"; echo "ok: $s"; done

step "Start the test server and all devices"
server_start "$OUT/server.log"
declare -A RUNNING=()   # serial -> version it runs now
POWER_CYCLES=0
for s in "${SERIALS[@]}"; do qemu_start "$s"; done
for s in "${SERIALS[@]}"; do
    wait_status "$s" 1 '.version == "1.0.0" and .self_test == "pass"' "$s running 1.0.0" >/dev/null
    RUNNING[$s]=1.0.0
done
echo "ok: all running 1.0.0"

echo "cycle,device,kind,from,to,result,wait_s,download_s,install_to_confirm_s,total_s,image_bytes,note" > "$CSV"

# True if a regex appears in a device log after line <from>.
seen() { tail -n +"$2" "$REPO/devices/$1/test.log" | grep -qE "$3"; }

# Seconds between two wall-clock times, one decimal; empty if either is missing.
secs() { if [[ -n "$1" && -n "$2" ]]; then awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; fi; }

for c in $(seq 1 "$CYCLES"); do
    version="1.1.$c"
    kind=good
    (( BAD_EVERY > 0 && c % BAD_EVERY == 0 )) && kind=bad
    drop=0
    (( DROP_EVERY > 0 && c % DROP_EVERY == 0 )) && drop=1

    if [[ $kind == bad ]]; then image=$(make_image "$BAD" "$version" "$PROFILE" "$WORK"); else image=$(make_image "$GOOD" "$version" "$PROFILE" "$WORK"); fi
    bytes=$(stat -c %s "$image")
    (( drop )) && set_fault 0.5 1

    declare -A FROM=() T_START=() T_STAGED=() T_DONE=() RESULT=() NOTE=() PREV=() LOOP_FROM=()
    for s in "${SERIALS[@]}"; do FROM[$s]=$(log_lines "$s"); PREV[$s]=${RUNNING[$s]}; done
    t0=$(now)
    publish "$image" "$version"
    printf '\n== cycle %d/%d: %s (%s%s)\n' "$c" "$CYCLES" "$version" "$kind" "$( (( drop )) && echo ', first download dropped' )"

    pending=${#SERIALS[@]}
    deadline=$(( $(date +%s) + CYCLE_TIMEOUT_S ))
    while (( pending > 0 && $(date +%s) < deadline )); do
        for s in "${SERIALS[@]}"; do
            [[ -n "${RESULT[$s]:-}" ]] && continue
            if ! kill -0 "${QEMU_PIDS[$s]}" 2>/dev/null; then
                RESULT[$s]=fail; NOTE[$s]="QEMU stopped"; pending=$((pending - 1)); continue
            fi
            f=${FROM[$s]}
            # Crash loop: QEMU keeps some peripheral state across a software
            # reset, and very rarely an interrupt left pending by the old run
            # crashes every following boot (seen in testing; both firmware
            # slots crash at the same point in startup, before app_main).
            # Cut power once, as a person would. If the device still loops
            # after that, the flash itself is broken: a real failure.
            panics=$(tail -n +"${LOOP_FROM[$s]:-$f}" "$REPO/devices/$s/test.log" | grep -c "Guru Meditation" || true)
            if (( panics >= 3 )); then
                if [[ -z "${LOOP_FROM[$s]:-}" ]]; then
                    qemu_kill "$s"; LOOP_FROM[$s]=$(log_lines "$s"); qemu_start "$s"
                    POWER_CYCLES=$((POWER_CYCLES + 1))
                    NOTE[$s]="crash loop after a software restart (QEMU); recovered by a power cycle. "
                    echo "   $s: crash loop, power-cycled"
                else
                    RESULT[$s]=fail; NOTE[$s]="${NOTE[$s]:-}still crash-looping after a power cycle"; pending=$((pending - 1)); continue
                fi
            fi
            [[ -z "${T_START[$s]:-}" ]] && seen "$s" "$f" "installing $version " && T_START[$s]=$(now)
            [[ -z "${T_STAGED[$s]:-}" ]] && seen "$s" "$f" "update $version staged" && T_STAGED[$s]=$(now)
            if [[ $kind == good ]]; then
                st=$(tail -n +"$f" "$REPO/devices/$s/test.log" | sed -n 's/.*OTA_STATUS //p' \
                     | jq -c "select(.version == \"$version\" and .action == \"marked_valid\")" 2>/dev/null | head -1)
                if [[ -n "$st" ]]; then
                    T_DONE[$s]=$(now); RUNNING[$s]=$version
                    RESULT[$s]=$(jq -r 'if .self_test == "pass" then "updated" else "fail" end' <<<"$st")
                    pending=$((pending - 1))
                    continue
                fi
                # A good release that rolled back did not land: the device is
                # safe on the old firmware, but the cycle failed.
                st=$(tail -n +"$f" "$REPO/devices/$s/test.log" | sed -n 's/.*OTA_STATUS //p' \
                     | jq -c "select(.last_event == \"rolled_back\" and .event_to == \"$version\")" 2>/dev/null | head -1)
                if [[ -n "$st" ]]; then
                    T_DONE[$s]=$(now)
                    RESULT[$s]=rolled_back_unexpected
                    NOTE[$s]="${NOTE[$s]:-}$(jq -r '.event_reason' <<<"$st")"
                    pending=$((pending - 1))
                fi
            else
                st=$(tail -n +"$f" "$REPO/devices/$s/test.log" | sed -n 's/.*OTA_STATUS //p' \
                     | jq -c "select(.version == \"${PREV[$s]}\" and .last_event == \"rolled_back\" and .event_to == \"$version\")" 2>/dev/null | head -1)
                if [[ -n "$st" ]]; then
                    T_DONE[$s]=$(now)
                    RESULT[$s]=$(jq -r 'if .self_test == "pass" then "rolled_back" else "fail" end' <<<"$st")
                    pending=$((pending - 1))
                fi
            fi
        done
        sleep 0.5
    done

    for s in "${SERIALS[@]}"; do
        r=${RESULT[$s]:-timeout}
        [[ $r == timeout ]] && NOTE[$s]="no outcome within ${CYCLE_TIMEOUT_S}s"
        (( drop )) && grep -q "download interrupted" <(tail -n +"${FROM[$s]}" "$REPO/devices/$s/test.log") \
            && NOTE[$s]="${NOTE[$s]:-}download dropped once and retried"
        ts=${T_START[$s]:-}; tg=${T_STAGED[$s]:-}; td=${T_DONE[$s]:-}
        w=$(secs "$t0" "$ts"); d=$(secs "$ts" "$tg"); i=$(secs "$tg" "$td"); t=$(secs "$t0" "$td")
        printf '%d,%s,%s,%s,%s,%s,%s,%s,%s,%s,%d,%s\n' "$c" "$s" "$kind" "${PREV[$s]}" "$version" "$r" \
            "$w" "$d" "$i" "$t" "$bytes" "${NOTE[$s]:-}" >> "$CSV"
        printf '   %-14s %-11s total %6ss\n' "$s" "$r" "${t:-n/a}"
    done
    unset FROM T_START T_STAGED T_DONE RESULT NOTE PREV LOOP_FROM
    rm -f "$REPO/dist/local/faults.json"
done

step "Summary"
status=0
python3 - "$CSV" "$OUT/summary.md" "$PROFILE" "$DEVICES" "$CYCLES" "$POWER_CYCLES" <<'PY' || status=$?
import csv, statistics, sys
path, out, profile, devices, cycles, power_cycles = sys.argv[1:]
rows = list(csv.DictReader(open(path)))
ok = [r for r in rows if r['result'] in ('updated', 'rolled_back')]
good = [r for r in rows if r['result'] == 'updated']
back = [r for r in rows if r['result'] == 'rolled_back']
rate = 100.0 * len(ok) / len(rows) if rows else 0.0
def stats(vals):
    vals = [float(v) for v in vals if v and float(v) > 0]
    if not vals:
        return 'n/a'
    return f'mean {statistics.mean(vals):.1f} s, min {min(vals):.1f} s, max {max(vals):.1f} s'
lines = [
    f'# OTA soak test: {profile}, {devices} devices, {cycles} cycles',
    '',
    '| Measure | Value |',
    '| --- | --- |',
    f'| Device-cycles | {len(rows)} |',
    f'| Succeeded | {len(ok)} ({rate:.1f}%) |',
    f'| Updated and confirmed | {len(good)} |',
    f'| Bad releases rolled back as expected | {len(back)} |',
    f'| Failed or timed out | {len(rows) - len(ok)} |',
    f'| Power cycles needed (QEMU crash loop after a software restart) | {power_cycles} |',
    f'| Time from publish to confirmed (good releases) | {stats(r["total_s"] for r in good)} |',
    f'| Download time | {stats(r["download_s"] for r in rows)} |',
    f'| Install to confirmed (restart, trial boot, self-test) | {stats(r["install_to_confirm_s"] for r in good)} |',
    f'| Rollback time (staged to back on the old firmware) | {stats(r["install_to_confirm_s"] for r in back)} |',
    f'| Image size | {rows[0]["image_bytes"] if rows else "n/a"} bytes |',
    '',
    'Times are wall-clock on the host running QEMU, so they show trends, not real-hardware speed.',
]
failed = [r for r in rows if r['result'] not in ('updated', 'rolled_back')]
if failed:
    lines += ['', '## Failures', '', '| Cycle | Device | Result | Note |', '| --- | --- | --- | --- |']
    lines += [f"| {r['cycle']} | {r['device']} | {r['result']} | {r['note']} |" for r in failed]
open(out, 'w').write('\n'.join(lines) + '\n')
print('\n'.join(lines))
sys.exit(0 if rate >= 95.0 else 1)
PY

# Every device must still be running and healthy at the end.
for s in "${SERIALS[@]}"; do
    kill -0 "${QEMU_PIDS[$s]}" 2>/dev/null || fail "$s is not running at the end"
done
echo
echo "Results: $CSV"
(( status == 0 )) && echo "PASS: at least 95% of device-cycles succeeded" || fail "success rate below 95%"
