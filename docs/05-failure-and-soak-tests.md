# 05 - Failure and soak tests

Two test scripts build on the end-to-end update test ([03](03-update-test.md)):

| Test | Cards | Question it answers |
| --- | --- | --- |
| `make ota-failure-test` | SEIII-753, SEIII-755 | Can a dropped connection or a power cut at the worst moment leave a device unusable? |
| `make ota-soak` | SEIII-756 (and SEIII-743, SEIII-749) | Over many releases and several devices, how often does an update succeed, and how long does it take? |

Both use the local test server, so no cloud account is needed. Both make every release they need from one build: `factory_tools.py restamp` changes the version inside the image and fixes its checksum and SHA-256, and with Secure Boot the result is signed again with the development key. The code in every release is the same; only the version differs.

## Failure test

```bash
make ota-failure-test                       # plain profile
make ota-failure-test PROFILE=qemu-secure   # with Secure Boot V2 (needs make keys)
```

One device, `FAIL-TEST-PLAIN` or `FAIL-TEST-SEC`, starts on 1.0.0 and goes through six faults, one release each.

| Check | Fault | What must happen |
| --- | --- | --- |
| A | The connection drops at 50% of the download, on two attempts in a row | The device stays on 1.0.0 and reports `download interrupted`, then retries on the next check and confirms 1.0.1 |
| B1 | Power cut at 40% of the download of 1.0.2 | It boots 1.0.1 again, downloads from the start and confirms 1.0.2 |
| B2 | Power cut the moment the download of 1.0.3 completes, while the image is verified and the boot slot switched | It boots a working firmware either way: the old one if the switch was not done (then reports `install interrupted before the switch` and installs again), or the new one on trial |
| B3 | Power cut after the switch to 1.0.4, before the restart | It boots 1.0.4 on trial and confirms it |
| B4 | Power cut during the trial boot of 1.0.5, before it confirms itself | The bootloader goes back to 1.0.4; the rollback is reported and 1.0.5 is not installed again |
| B5 | Power cut during an ordinary boot, then release 1.0.6 | 1.0.4 boots again; 1.0.6 installs and confirms |

After every power cut the test checks that the device came back with a passing self-test. It passes only if no fault left the device unusable.

### How a power cut is simulated

The test watches the device's log and kills QEMU with `SIGKILL` at the moment it is looking for, so the device gets no chance to finish anything. Flash writes made before that moment are kept in the device's `flash.bin`, as they would be on a real chip.

QEMU stops between instructions, so it never leaves a half-written flash word. A real power cut can, which is what the two copies of `otadata` and the per-slot checks are designed for. The same test should be repeated on the DevKit V1 with a relay or a USB power switch before this card is closed for production.

### Results, 7 December 2026

| Check | Plain (`qemu`) | Secure Boot (`qemu-secure`) |
| --- | --- | --- |
| A | ✅ stayed on 1.0.0, `download interrupted: ESP_FAIL`, retried, confirmed 1.0.1 | ✅ same |
| B1 | ✅ booted 1.0.1, downloaded again, confirmed 1.0.2 | ✅ same |
| B2 | ✅ booted 1.0.2 (switch not done), `install interrupted before the switch`, installed again, confirmed 1.0.3 | ✅ same, switch not done |
| B3 | ✅ booted 1.0.4 on trial, confirmed | ✅ same |
| B4 | ✅ back on 1.0.4, `new firmware did not confirm itself (crash or reset)`, 1.0.5 refused | ✅ same |
| B5 | ✅ 1.0.4 booted again, 1.0.6 confirmed | ✅ same |

### What the tests changed in the firmware

Check B2 found a wrong report. `ota_core` records "installing 1.0.3" just before it switches the boot slot, so that a rollback after the restart can be recognised. If power is cut between that record and the switch, the new firmware never ran, yet the old code reported it as rolled back. It now checks whether the bootloader actually marked that version's slot invalid:

| After the restart | Reported as | Installed again? |
| --- | --- | --- |
| The new firmware ran on trial and the bootloader went back | `rolled_back` | No, until a newer version is published |
| The switch never happened | `install_failed`: install interrupted before the switch | Yes, on the next check |

### A behaviour to know about

Check B4 shows that a power cut during the few seconds of a trial boot counts as a failed trial. The device goes back to the old firmware and will not install that version again, even though nothing was wrong with it. This is the safe choice, because the device cannot tell a power cut from a crash. The fix is the same as for a real bad release: publish a newer version. A platform should alert on rollbacks so this is noticed.

## Soak test

```bash
make ota-soak                                       # 3 devices, 10 cycles
make ota-soak DEVICES=3 CYCLES=50                   # the 50+ cycle run (SEIII-743)
make ota-soak CYCLES=20 BAD_EVERY=5 DROP_EVERY=4    # with bad releases and dropped downloads mixed in
```

It provisions `DEVICES` devices (`SOAK-PLAIN-01`, ...), runs them all at once, and publishes one release per cycle: 1.1.1, 1.1.2, and so on. For each device and cycle it waits for the expected outcome:

| Release | Expected outcome |
| --- | --- |
| Good | Installed, trial boot passed, confirmed |
| Bad (`BAD_EVERY`) | Installed, trial boot failed, rolled back to the previous version |
| Any, with `DROP_EVERY` | The first download is dropped at 50% and the device retries |

A device-cycle succeeds when it reaches the expected outcome with a passing self-test within 7 minutes. The run passes when at least 95% succeed, leaving out device-cycles hit by a QEMU fault (described below), and every device is still running at the end. The summary always shows the raw rate too.

Output in `devices/soak-<profile>/`:

| File | Contents |
| --- | --- |
| `results.csv` | One row per device and cycle: outcome, wait before the download started, download time, install-to-confirmed time, total time, image size, notes |
| `summary.md` | Success rate and timing statistics, plus a list of failures |

Times are measured on the machine running QEMU. They show trends and outliers, not the speed of a real device.

### What the first soak run found

A short run (3 devices, 6 cycles, a bad release every 3rd cycle, a dropped download every 2nd) scored 16 of 18 (88.9%). Both failures were the same device, `SOAK-PLAIN-02`:

1. It downloaded 1.1.5 and restarted for the trial boot.
2. 1.1.5 crashed early in startup, while the timer driver was setting up its interrupt, before `app_main`. The bootloader correctly went back to 1.1.4.
3. 1.1.4 then crashed at the same point, and so on every boot: 682 crashes until the cycle timed out.

The backtrace showed a level-1 interrupt firing with no handler as soon as the timer driver (`esp_timer_init`) enabled interrupts. A fresh QEMU on the same `flash.bin` booted 1.1.4 normally and reported the 1.1.5 rollback correctly. So the flash was never damaged.

The cause is a gap in the simulator. On a real ESP32, `esp_restart()` resets the timer groups, the Ethernet MAC, SPI, UART and other peripherals through the DPORT reset registers before resetting the CPUs (`esp_system_reset_modules_on_exit()` in ESP-IDF's `components/esp_system/port/soc/esp32/system_internal.c`). Espressif's QEMU ignores writes to those registers (`hw/misc/esp32_dport.c` handles only the CPU, cache and flash-encryption registers). So timer state from the previous run survives the restart in QEMU, and sometimes fires as the new firmware starts. It appeared in about 1 restart in 8 with two or three QEMUs sharing two CPU cores, and never in the single-device tests.

This must still be checked on the real board: a crash loop in both slots there would be critical, because rollback cannot help when the old firmware also fails to start.

What changed in the soak test:

| Case | What the test does now |
| --- | --- |
| A device crashes 3 or more times in a cycle | Power-cycles it once and notes it in `results.csv` with a `[simulator]` tag; the summary counts power cycles |
| It still crashes after the power cycle | Counts it as a failure: a fault that survives a power cycle is in the flash |
| A good release rolls back | Records it as `rolled_back_unexpected` at once, instead of waiting for the timeout |

A first attempt at the 50-cycle run (3 devices) found two more problems and was stopped at cycle 14:

| Problem | Cause | Fix |
| --- | --- | --- |
| One device could not reach the server for 15 minutes, though it kept running | QEMU's emulated network card (`opencores.emac`, simulator only) dropped received frames under host load (`RX frame dropped`) and then stopped receiving. Three QEMUs on a 2-core machine starve the guests | The soak test treats 4 failed checks in a row as a simulator incident and power-cycles the device once. Runs here use 2 devices |
| The two healthy devices waited about 275 s before downloading | A bug in the test server: TLS handshakes ran inside `accept()`, so one silent client blocked every other device | Each connection now does its handshake in its own thread, with a 30 s timeout |

Both kinds of simulator incident, crash loop and frozen network, are tagged `[simulator]` in `results.csv`. The summary gives the success rate with and without them. A device still stuck after its power cycle always counts as a failure.

Lessons for the real fleet:

- Rollback only helps when the old firmware still boots. A fault that crashes both slots, such as broken stored data read at startup, needs another way out (for example a recovery image or a safe mode). That is worth exploring for production.
- A power cut or crash during a trial boot blocks that version on the device (see B4 above), so the platform must show rollbacks clearly.
- A network stack can freeze while the device otherwise runs, and only a restart brings it back. A connectivity watchdog (restart after N minutes without reaching the platform) is worth considering for production, once the Wi-Fi driver on the real board has been soak-tested.

### Results

50-cycle run, 7 December 2026: `make ota-soak DEVICES=2 CYCLES=50 DROP_EVERY=5`, plain profile. Two devices were used because three QEMUs on this 2-core machine starve the guests; use three or more on a faster machine.

| Measure | Value |
| --- | --- |
| Device-cycles (2 devices × 50 releases) | 100 |
| Updated and confirmed | 98 (98.0%) |
| Not counting the 2 simulator incidents | 98 of 98 (100%) |
| Simulator incidents (crash loop after a restart, recovered by one power cycle) | 2: cycles 16 and 45, both on `SOAK-PLAIN-02` |
| Devices left unusable | 0 |
| Downloads dropped at 50% (first download of every 5th cycle), all retried and confirmed | 10 |
| Publish to confirmed | mean 54 s, min 41 s, max 80 s |
| Download (632 KB) | mean 36 s |
| Restart, trial boot and self-test | mean 8 s |

In both incidents the device was safe throughout: the bootloader went back to the previous firmware, and a power cycle brought it up on that firmware, after which the next release installed normally.

The full results are in [results/soak-qemu-2-devices-50-cycles.csv](results/soak-qemu-2-devices-50-cycles.csv), with the summary in [results/soak-qemu-2-devices-50-cycles.md](results/soak-qemu-2-devices-50-cycles.md).

An earlier run with the same settings stopped at cycle 48 on a bug in the test script (a half-written log line, now fixed). Its 96 device-cycles gave the same picture: 90 confirmed (93.8%), 7 simulator incidents (6 crash loops, 1 frozen network), and 89 of 89 without them.

### Rollback time and rollbacks in the fleet view

Run on 15 December 2026: `make ota-soak DEVICES=2 CYCLES=12 BAD_EVERY=3`, plain profile. Every 3rd release was a bad one whose self-test always fails, so each device had to install it, fail its trial boot and go back.

| Measure | Value |
| --- | --- |
| Device-cycles (2 devices × 12 releases) | 24 |
| Succeeded | 23 (95.8%); 22 of 22 (100%) not counting 1 simulator incident |
| Bad releases rolled back as expected | 8 of 8 |
| Rollbacks shown in the fleet view (device event history) | 8 of 8 |
| Rollback time (bad release staged to back on the old firmware) | mean 15.6 s, min 11.4 s, max 18.7 s |
| Install to confirmed for good releases | mean 9.0 s |
| Image size | 633,024 bytes |

A rollback takes longer than a confirmed update (15.6 s against 9.0 s) because the device boots twice: once into the bad firmware, which fails its self-test, and once back into the old one. The simulator incident was the known QEMU crash loop after a software restart (cycle 5, device 02), recovered by one power cycle.

Results: [results/soak-qemu-2-devices-12-cycles-bad-every-3.csv](results/soak-qemu-2-devices-12-cycles-bad-every-3.csv) and [.md](results/soak-qemu-2-devices-12-cycles-bad-every-3.md).

Still to do before KR4 is met on real devices: the same run on physical DevKit V1 boards over Wi-Fi, where the simulator incidents should not occur.

## Sources

Checked on 15 December 2026.

- [ESP-IDF: Over The Air Updates (OTA) (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/ota.html): rollback, `esp_ota_get_last_invalid_partition()` and the two copies of `otadata`.
- [ESP-IDF: App Image Format (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/app_image_format.html): what `factory_tools.py restamp` changes and recomputes.
- [ESP-IDF: Secure Boot v2 (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/security/secure-boot-v2.html): why restamped images are signed again in the secure profile.
- [ESP-IDF source: `system_internal.c` (v6.0.3)](https://github.com/espressif/esp-idf/blob/v6.0.3/components/esp_system/port/soc/esp32/system_internal.c): the peripheral reset `esp_restart()` performs on ESP32.
- [Espressif QEMU source: `hw/misc/esp32_dport.c`](https://github.com/espressif/qemu/blob/esp-develop/hw/misc/esp32_dport.c): the simulator does not act on those reset registers.
- [Python: `ssl` module](https://docs.python.org/3/library/ssl.html): the per-connection TLS handshake fix in the test server.
