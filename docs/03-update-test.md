# 03 - End-to-end update test

Tests the update path every platform shares (download, verification, trial boot, confirm or roll back) without any cloud account. A small HTTPS server on your machine plays the platform's part.

## Run it

```bash
make local-cert                    # once: creates keys/local_ota_server.crt and .key
make ota-test                      # plain profile
make ota-test PROFILE=qemu-secure  # with Secure Boot V2 (needs make keys first)
```

`make ota-test` builds the factory firmware (1.0.0) and the releases it needs, then runs `factory/ota_cycle_test.sh`, which:

1. provisions `OTA-TEST-PLAIN` (or `OTA-TEST-SEC`) with 1.0.0 and `PLATFORM=local`
2. starts the test server and boots the device in QEMU, and keeps it running
3. publishes each release in turn and waits for the device's `OTA_STATUS` lines

| Check | Release | Expected |
| --- | --- | --- |
| 1. Good update | 1.0.1 | Installed into `ota_1`, trial boot passes, `action: marked_valid`, `last_event: updated` |
| 2. Bad update | 1.0.2 built with `BAD=1` (self-test always fails) | Trial boot prints `action: rollback`, the device is back on 1.0.1 in `ota_1` with `last_event: rolled_back` |
| 2b. No reinstall | 1.0.2 still offered | Installed exactly once; later checks log `refused: 1.0.2 rolled back on this device before` |
| 3. Unsigned update (secure profile only) | 1.0.3 from the unsigned `qemu` build | Download completes, verification fails, device stays on 1.0.1 with `last_event: install_failed` |

It ends with `PASS: update, rollback ... checks on OTA-TEST-...`. Logs are in `devices/OTA-TEST-*/`: `ota-test.log` (device), `server.log` (test server) and `provision.log`.

Expected duration: a few minutes per profile. QEMU downloads the 0.6 MB image in about 35 seconds.

## How the local platform works

| Part | File |
| --- | --- |
| Adapter | `firmware/esp32-ota/platforms/local/ota_platform/ota_platform_local.c` |
| Server | `release/local_server.py`: serves `dist/local/latest.txt` and `firmware.bin` over HTTPS, with HTTP Range support |
| Publish | `release/local.sh`, called by `make release PLATFORM=local VERSION=...` |

Every 10 seconds the device reads `latest.txt`. If that version is newer than the running one, it hands `firmware.bin` to `ota_core`. Inside QEMU the machine running QEMU is `10.0.2.2`, which is the address in the test certificate.

## Try it by hand

```bash
make factory PLATFORM=local SERIAL=LOC-0001
make run PLATFORM=local SERIAL=LOC-0001            # terminal 1: device and test server
make release PLATFORM=local VERSION=1.0.1          # terminal 2: publish
make release PLATFORM=local VERSION=1.0.2 BAD=1    # then watch it roll back
```

## What this proves, and what it does not

It proves the device side: the slot switching, the trial boot, the rollback on a failed self-test, the record of what happened across reboots, refusing a version that already failed, and, with Secure Boot, refusing an unsigned image at install time.

It does not test a platform: how releases are targeted, rolled out in stages, or stopped. That is what the Memfault, Mender and AWS trials are for.

Dropped downloads, power cuts and repeated cycles on several devices are covered by the next tests: [05 - Failure and soak tests](05-failure-and-soak-tests.md).

## Sources

Checked on 15 December 2026.

- [ESP-IDF: Over The Air Updates (OTA) (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/ota.html): the trial boot, confirm and rollback the checks rely on.
- [ESP-IDF: ESP HTTPS OTA (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/esp_https_ota.html): downloading the image in ranges.
- [RFC 9110: HTTP Semantics, section 14 Range Requests](https://www.rfc-editor.org/rfc/rfc9110#name-range-requests): HTTP Range requests served by the test server.
- [Python: `http.server` module](https://docs.python.org/3/library/http.server.html): the base of `release/local_server.py`.
- [Python: `ssl` module](https://docs.python.org/3/library/ssl.html): the test server's TLS.
