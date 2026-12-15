# 04 - Memfault

How the Memfault trial (SEIII-738) is set up: what the adapter does, how a device gets its project key, and how a release reaches the fleet.

## How it fits together

| Part | Where | What it does |
| --- | --- | --- |
| Adapter | `firmware/esp32-ota/platforms/memfault/` | Asks Memfault for the release URL, sends diagnostics, reports rollbacks and failed installs as trace events |
| Shared update logic | `firmware/esp32-ota/components/ota_core/` | Downloads, verifies, trial boot, confirm or roll back (same as every platform) |
| Project key | `keys/memfault.env`, written into NVS at the factory | Never compiled into the firmware or committed |
| Release script | `release/memfault.sh` (via `make release`) | Uploads the firmware and symbols, deploys to a cohort |

Memfault identifies a device by its **serial**, and a release by **hardware version**, **software type** and **software version**. In this project:

| Field | Value | Set by |
| --- | --- | --- |
| Serial | e.g. `MF-0001` | The factory (NVS `factory/serial`) |
| Hardware version | `esp32-devkitv1-qemu` | The factory (NVS `factory/hw_rev`) |
| Software type | `esp32-ota` | The adapter (`SOFTWARE_TYPE`) and `release/memfault.sh` |
| Software version | e.g. `1.0.1` | `version.txt`, or `VERSION=` for a release |

The hardware version and software type in `release/memfault.sh` must match what the device reports, or Memfault will not offer the release to it.

## Step 1. Create the Memfault project

1. Sign up at https://app.memfault.com. Memfault is now part of Nordic's nRF Cloud, and its free Developer plan covers up to 10 non-production devices (see Sources).
2. Create a project for the ESP32 (platform: ESP-IDF).
3. Copy the settings template and fill it in:

```bash
cp release/memfault.env.example keys/memfault.env
```

| Setting | Where to find it |
| --- | --- |
| `MEMFAULT_PROJECT_KEY` | Project → Settings → General → Project Key |
| `MEMFAULT_ORG`, `MEMFAULT_PROJECT` | The slugs in the web app URL: `/organizations/<org>/projects/<project>/` |
| `MEMFAULT_EMAIL` | Your login email |
| `MEMFAULT_USER_API_KEY` | Your avatar → User API Key |

`keys/` is git-ignored. Do not paste these values anywhere else.

## Step 2. Rebuild the Docker image

The image now includes the Memfault CLI:

```bash
make image
```

## Step 3. Provision a device

```bash
make factory PLATFORM=memfault SERIAL=MF-0001
```

Differences from the plain factory run:

- Step 4 writes the project key into NVS next to the serial, and prints only its first four characters.
- Step 6's self-test asks Memfault for the latest release, so it needs internet access from the container. It fails if the key is wrong or Memfault cannot be reached; the device is then set aside.
- The record has `"platform": "memfault"`.

Expected at step 6:

```
device reported: {"serial":"MF-0001","version":"1.0.0","partition":"ota_0","state":"valid","secure_boot":"off","platform":"memfault","self_test":"pass",...}
ok: platform = memfault
```

The device then appears in Memfault under **Devices** with serial `MF-0001` and software version `1.0.0` within a minute or two.

## Step 4. Run it

```bash
make run PLATFORM=memfault SERIAL=MF-0001
```

Every 60 seconds the device uploads its data and asks for a release. Leave it running for the next step.

## Step 5. Publish a release

In a second terminal:

```bash
make release PLATFORM=memfault VERSION=1.0.1
```

This builds 1.0.1 into `build/qemu-memfault-release-1.0.1/`, checks that the image really is 1.0.1, and then:

1. uploads `esp32-ota.bin` as the OTA payload (`memfault upload-ota-payload`)
2. uploads `esp32-ota.elf` so crashes from 1.0.1 can be decoded (`memfault upload-mcu-symbols`)
3. deploys 1.0.1 to the `default` cohort (`memfault deploy-release`)

Within a minute the running device logs `installing 1.0.1`, reboots, and prints:

```
OTA_STATUS {..."version":"1.0.1","partition":"ota_1","state":"valid",...,"action":"marked_valid","last_event":"updated",...}
```

### Staged rollout

```bash
make release PLATFORM=memfault VERSION=1.0.2 ROLLOUT=50     # half of the cohort, picked at random
make release PLATFORM=memfault VERSION=1.0.2 COHORT=beta    # a different cohort (create it in the web app first)
```

### Test a rollback through Memfault

```bash
make release PLATFORM=memfault VERSION=1.0.2 BAD=1
```

`BAD=1` builds a firmware whose self-test always fails. The device installs it, fails its trial boot and goes back to 1.0.1. It then sends an `ota_rollback` trace event with the reason, visible on the device's page in Memfault, and does not install 1.0.2 again. To move on, publish 1.0.3.

## Things to record for the comparison (SEIII-757)

| Question | How to find out |
| --- | --- |
| Time from `deploy-release` to the device starting the download | Timestamps in the device log against the CLI output |
| How a stuck rollout is stopped | `deploy-release --deactivate` and the web app |
| What Memfault shows for a rollback | The `ota_rollback` trace event and the device timeline |
| Crash report quality | Add a deliberate crash in a test build and check the decoded backtrace |
| Cost beyond 10 devices | Memfault pricing page, for 100, 1,000 and 10,000 devices |

## Trial results, 15 December 2026

Run on Sonal's machine with the `7edge` / `nrf-project` Memfault project, one device (`MF-0001`, plain profile, QEMU with real internet access).

| Step | What happened |
| --- | --- |
| Provision and first boot | Self-test passed (`platform memfault ok`); the device sent its first data to Memfault |
| Publish 1.0.1, 1.0.2 (`BAD=1`), 1.0.3 | Each release: image and symbols uploaded, deployed to `default` at 100%, no errors |
| 1.0.1 | Never installed: 1.0.2 was deployed before the device's next check, and Memfault offers only the newest release |
| Bad 1.0.2 | Downloaded and installed over 1.0.0, then rolled back to 1.0.0; the device reported `rolled_back` with the reason `new firmware did not confirm itself (crash or reset)` and uploaded it to Memfault (213 bytes) |
| 1.0.3 | 710 KB downloaded in 34 s, verified, trial boot passed, confirmed, and the update reported to Memfault |

Two things to know:

- After the rollback, 1.0.0 crashed on every software restart until QEMU was restarted. This is the simulator gap described in [05](05-failure-and-soak-tests.md) (timers are not reset by `esp_restart()` in QEMU), not a firmware or Memfault fault. It is also why 1.0.2 rolled back as a crash rather than through its forced self-test failure.
- During those crashes Memfault's crash handler failed itself ("Re-entered core dump! Exception happened during core dump!"): it writes a log line from inside the watchdog interrupt and hits a lock, so no crash report was saved. The trigger was the simulator, but the same path would run on a real crash in that interrupt. Check on the real board.

Checked in the web app afterwards: MF-0001 shows software version 1.0.3, cohort `default`, "On Target Version". The rollback trace did arrive ("Received trace event" in the device's processing log) but was not shown under Traces, because Memfault had no symbol file for the 1.0.0 factory firmware ("Symbol file missing", build ID `eacb9639c8b8`). Only release builds uploaded their symbols. The factory step now uploads the factory firmware's symbols too (step 5 of `factory/provision.sh`). For a device provisioned before that change, upload them once by hand:

```bash
make shell
source keys/memfault.env
memfault --email "$MEMFAULT_EMAIL" --password "$MEMFAULT_USER_API_KEY" \
    --org "$MEMFAULT_ORG" --project "$MEMFAULT_PROJECT" \
    upload-mcu-symbols build/qemu-memfault/esp32-ota.elf
```

Still to check: a percentage rollout and `--deactivate`.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `self_test is 'fail'` with `Memfault not reachable (error -29674)` | No internet from the container, or DNS blocked |
| `no Memfault project key in NVS` | The device was provisioned without `PLATFORM=memfault`; run `make new-device`, then provision again |
| The device never offers the release | Hardware version or software type does not match; check the device page in Memfault |
| `refused: 1.0.2 rolled back on this device before` | Expected after a bad release; publish a newer version |

## Sources

Checked on 15 December 2026.

- [Memfault: Espressif ESP32 ESP-IDF Integration Guide](https://docs.memfault.com/docs/mcu/esp32-guide): project key, coredump partition and the ESP-IDF port.
- [Memfault: Over-the-Air Updates (OTA)](https://docs.memfault.com/docs/platform/ota): releases, cohorts and staged rollouts.
- [Memfault CLI: upload-ota-payload](https://docs.memfault.com/docs/ci/cli/upload-ota-payload): step 5, uploading the payload.
- [Memfault CLI: upload-mcu-symbols](https://docs.memfault.com/docs/ci/cli/upload-mcu-symbols): step 5, uploading symbols.
- [Memfault CLI: deploy-release](https://docs.memfault.com/docs/ci/cli/deploy-release): step 5, deploying to a cohort and `--deactivate`.
- [nRF Cloud pricing](https://nrfcloud.nordicsemi.com/pricing/) (memfault.com/pricing redirects here): the free Developer plan, up to 10 non-production devices.
