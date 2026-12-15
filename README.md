# ota-platforms

Reference implementation of safe over-the-air (OTA) updates for ESP32 devices, built for the OTA and fleet management OKR. It runs on a simulated ESP32 in QEMU first, then on an ESP32 DevKit V1.

One firmware is used for every platform under test. The shared update logic (download, verification, trial boot, confirm or roll back) is in `ota_core`; each fleet platform is a small adapter chosen at build time with `PLATFORM=...`.

Background and decisions are in the team documentation folder:

- *001 - OTA Updates for MCU Production Devices Using a Prebuilt Bootloader*: how a safe update works, the flash layout and the factory flow
- *003 - Decision Record: OTA Platform Choice*: boot chain, device identity and the AWS IoT trial architecture

## What works today

| Step | Status |
| --- | --- |
| Docker environment with ESP-IDF v6.0.3 and QEMU | Done |
| Firmware: two OTA slots, rollback, self-test, status line, `ota_core` + platform adapters | Done |
| Simulated factory: flash image, eFuses, identity, first-boot check, manufacturing record | Done |
| Secure Boot V2 and signed images, with unsigned and tampered images refused at the factory | Done |
| End-to-end update test without a cloud account (`make ota-test`): update, rollback, no reinstall of a rolled-back version, unsigned release refused | Done |
| Failure tests (`make ota-failure-test`): dropped downloads and power cuts at five moments of an install, no device left unusable | Done (simulated; real-board repeat pending) |
| Soak test (`make ota-soak`): repeated update cycles on several devices, results CSV and summary | Done: 98 of 100 over 50 cycles in QEMU (real-board run pending) |
| Staged rollout and fleet view on the local test server (`make ota-rollout-test`): cohorts, percentage, pause, fleet page | Done (simulated) |
| CI (`.github/workflows/ci.yml`): builds and runs the update tests from a clean clone | Done |
| Memfault (SEIII-738): adapter, project key from the factory, release script | Builds and boots; live test waiting on network access to Memfault |
| Mender (SEIII-739) | Tried and set aside |
| AWS IoT Jobs and Device Shadow (SEIII-740): infrastructure as code in `infra/aws`, release script `release/aws.sh` | Infrastructure checked offline, not deployed; firmware adapter next |

## Requirements

- Docker (Docker Desktop on macOS or Windows, Docker Engine on Linux)
- `make`
- About 4 GB of free disk space for the ESP-IDF image

Nothing else is installed on your machine; every step runs in the container.

## Quick start

```bash
make image                    # once: builds the Docker image (pulls espressif/idf:v6.0.3)
make build                    # builds bootloader, partition table and firmware for QEMU
make factory SERIAL=SIM-0001  # provisions a simulated device
make run SERIAL=SIM-0001      # boots it in QEMU; press Ctrl-] to exit
```

`make factory` ends with `PASS: SIM-0001 provisioned.` when the device booted and passed its self-test. Step-by-step instructions with the expected output are in [docs/01-environment-and-factory.md](docs/01-environment-and-factory.md).

### With Secure Boot V2

```bash
make keys                                         # once: creates keys/dev_secure_boot_signing_key.pem
make factory PROFILE=qemu-secure SERIAL=SEC-0001  # signed build, Secure Boot on, refusal tests
make run PROFILE=qemu-secure SERIAL=SEC-0001
```

Details and expected output: [docs/02-secure-boot.md](docs/02-secure-boot.md).

### Test the whole update cycle, no account needed

```bash
make local-cert                    # once: certificate for the local test server
make ota-test                      # update 1.0.0 -> 1.0.1, bad 1.0.2 rolls back
make ota-test PROFILE=qemu-secure  # the same, plus an unsigned 1.0.3 is refused
```

Details: [docs/03-update-test.md](docs/03-update-test.md).

### Failure and soak tests

```bash
make ota-failure-test              # dropped downloads, power cuts during an install
make ota-soak DEVICES=3 CYCLES=50  # repeated updates on several devices, with a report
```

Details and results: [docs/05-failure-and-soak-tests.md](docs/05-failure-and-soak-tests.md).

### Staged rollout and fleet view

```bash
make ota-rollout-test                              # cohort, percentage and paused rollouts on two devices
make release PLATFORM=local VERSION=1.0.1 COHORT=beta
make rollout PERCENT=25                            # or TO=default, PAUSE=1, RESUME=1
make fleet                                         # where every device stands
```

Details: [docs/07-staged-rollout-and-fleet-view.md](docs/07-staged-rollout-and-fleet-view.md).

### AWS infrastructure

The AWS resources for the AWS IoT trial are a CDK stack in [infra/aws](infra/aws/README.md), checked offline with `npm test`.

### With Memfault

```bash
cp release/memfault.env.example keys/memfault.env   # then fill it in
make factory PLATFORM=memfault SERIAL=MF-0001
make run PLATFORM=memfault SERIAL=MF-0001
make release PLATFORM=memfault VERSION=1.0.1 ROLLOUT=50
```

Details: [docs/04-memfault.md](docs/04-memfault.md).

## Profiles and platforms

`PROFILE` picks the security setup, `PLATFORM` the fleet platform. Use the same pair for `build`, `factory`, `run` and `release`. Each pair builds into its own folder: `build/<profile>` for `PLATFORM=none`, otherwise `build/<profile>-<platform>`.

| Profile | Files | What it builds |
| --- | --- | --- |
| `qemu` (default) | `sdkconfig.defaults` + `sdkconfig.qemu` | Unsigned firmware for QEMU, no Secure Boot |
| `qemu-secure` | `sdkconfig.defaults` + `sdkconfig.qemu-secure` | Signed bootloader and firmware, Secure Boot V2 turned on at first boot |

| Platform | Adapter | What it is |
| --- | --- | --- |
| `none` (default) | `platforms/none` | No cloud: boots, self-tests and reports its status |
| `local` | `platforms/local` | A test update server on your machine (`release/local_server.py`) |
| `memfault` | `platforms/memfault` | Memfault releases, cohorts and staged rollouts, plus crash reports |

What an adapter must implement, what the device reports and how each platform maps to it: [docs/06-device-interface.md](docs/06-device-interface.md).

## Make targets

| Command | What it does |
| --- | --- |
| `make image` | Builds the Docker image from `docker/Dockerfile` |
| `make shell` | Opens a shell in the container, with `idf.py`, `esptool`, QEMU and the Memfault CLI on the path |
| `make keys` | Creates the development Secure Boot signing key in `keys/`; never overwrites an existing key |
| `make local-cert` | Creates the local test server's certificate in `keys/`; never overwrites it |
| `make build` | Builds the firmware for the chosen profile and platform |
| `make factory SERIAL=<serial>` | Builds, then provisions a new simulated device in `devices/<serial>/` |
| `make run SERIAL=<serial>` | Boots that device in QEMU; with `PLATFORM=local` the test server runs alongside |
| `make release VERSION=<v>` | Builds that version and publishes it to the platform. `BAD=1` builds a firmware whose self-test always fails; `ROLLOUT` and `COHORT` control the rollout (local and Memfault); `PUBLISH=0` only builds |
| `make ota-test` | Builds what it needs and runs the end-to-end update test |
| `make ota-failure-test` | Interrupted downloads and power cuts during an install, on one device |
| `make ota-soak` | `DEVICES` devices, `CYCLES` releases; `BAD_EVERY` and `DROP_EVERY` mix in bad releases and dropped downloads. Results in `devices/soak-<profile>/` |
| `make ota-rollout-test` | Cohort, percentage and paused rollouts on two devices, and the fleet view. Results in `devices/rollout-<profile>/` |
| `make rollout` / `make cohort` / `make fleet` | Change the local test server's rollout (`PERCENT`, `TO`, `PAUSE=1`, `RESUME=1`), define a cohort (`NAME`, `SERIALS`), print the fleet view |
| `make new-device SERIAL=<serial>` | Deletes a simulated device and its record, so the serial can be provisioned again |
| `make clean` | Deletes the build output |

## Repository layout

| Path | Contents |
| --- | --- |
| `docker/` | Dockerfile for the build environment |
| `firmware/esp32-ota/` | ESP-IDF project: `partitions.csv`, sdkconfig files, `version.txt` |
| `firmware/esp32-ota/main/` | The app: boot sequence, self-test, status line, update loop |
| `firmware/esp32-ota/components/ota_core/` | Shared update logic and the platform interface (`ota_platform.h`) |
| `firmware/esp32-ota/platforms/<name>/` | One adapter per platform |
| `factory/` | `provision.sh` (the simulated factory station), the test scripts (`ota_cycle_test.sh`, `ota_failure_test.sh`, `ota_soak_test.sh`, `ota_rollout_test.sh`, shared `lib_ota_test.sh`) and `factory_tools.py` |
| `release/` | Release scripts per platform (`local.sh`, `memfault.sh`, `aws.sh`), the local test server and its rollout tool, settings templates |
| `infra/aws/` | AWS CDK stack for the AWS IoT trial: firmware bucket, thing group, device policy, presigned-URL role |
| `.github/workflows/` | CI: builds and runs the tests on every push |
| `keys/` | Signing key, test certificate and platform settings (git-ignored; keep a backup of the signing key) |
| `devices/`, `factory/records/`, `dist/` | Simulated devices, manufacturing records, local releases (all git-ignored) |
| `docs/` | Setup notes and test results |

## A simulated device

Each device is two files: `devices/<serial>/flash.bin` (its 4 MB flash) and `devices/<serial>/efuse.bin` (its one-time eFuse bits). Changes the device makes to its flash, such as an OTA update, stay in those files between runs. Deleting the folder gives a brand-new device, so settings that are permanent on a real chip, such as Secure Boot, can be tried here first.

## Flash layout

| Partition | Offset | Size | Use |
| --- | --- | --- | --- |
| `nvs` | 0x11000 | 24 KB | Factory identity, platform key, update bookkeeping |
| `otadata` | 0x17000 | 8 KB | Which slot boots, and whether it is on trial |
| `phy_init` | 0x19000 | 4 KB | Radio calibration |
| `nvs_keys` | 0x1A000 | 4 KB | Reserved for NVS encryption |
| `ota_0`, `ota_1` | 0x20000, 0x1C0000 | 1.6 MB each | The two firmware slots |
| `coredump` | 0x360000 | 384 KB | Last crash dump (Memfault needs about 330 KB) |
| `storage` | 0x3C0000 | 256 KB | Application files |

The coredump partition was 128 KB until the Memfault integration showed it needs about 330 KB. Devices provisioned with the old layout must be provisioned again (`make new-device`, then `make factory`).
