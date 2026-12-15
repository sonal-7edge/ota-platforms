# 07 - Staged rollout and fleet view

How a release reaches a few devices first, how it is widened or stopped, and how you see where every device stands (SEIII-744). The local test server does all of this without a cloud account, so the behaviour can be tested in QEMU. Memfault and AWS IoT do the same with their own tools; the mapping is at the end.

## How the local server decides

Each device sends its serial, version and hardware revision with every update check:

```
GET /latest.txt?serial=SIM-0001&version=1.0.0&hw=esp32-devkitv1-qemu
```

The server offers the release only if `dist/local/rollout.json` allows it, and answers `404` (nothing to install) otherwise:

| Rule | Set in | Meaning |
| --- | --- | --- |
| `cohort` | `rollout.json`, devices in `cohorts.json` | `default` is every device; any other name is a list of serials |
| `percent` | `rollout.json` | Only devices whose bucket is below N. The bucket is `sha256("<version>:<serial>") mod 100`, fixed per device and version, so raising N only ever adds devices |
| `paused` | `rollout.json` | Offers the release to nobody new, to stop a bad rollout |

A device that already installed the release keeps it; pausing does not roll anyone back. To undo a bad release, publish a newer version.

After every check the device also POSTs its status to `/status`. The server keeps the latest one per device in `dist/local/fleet.json`, together with the last offer decision, and shows them at `https://localhost:8070/fleet` (refreshes every 5 seconds) and `/fleet.json`.

A device reports an update event (`updated`, `rolled_back`, `install_failed`) until the server accepts it, then clears it. So the server also keeps each device's last 20 events in an `events` list, and the fleet page shows the newest one with its time and reason, for example `rolled_back 1.1.2 -> 1.1.3 (self-test failed: forced failure (test build))`. A rollback therefore stays visible after the device has moved on. The soak test checks that every rollback it caused appears there (`make ota-soak BAD_EVERY=3`).

## Commands

```bash
make release PLATFORM=local VERSION=1.0.1 COHORT=beta ROLLOUT=100   # publish to a cohort
make cohort NAME=beta SERIALS="SIM-0001 SIM-0002"                    # define a cohort
make rollout TO=default          # widen to every device
make rollout PERCENT=25          # first 25% of the cohort
make rollout PAUSE=1             # stop offering the release
make rollout RESUME=1            # start again
make fleet                       # print the fleet view
```

With `make run PLATFORM=local`, the server's port is published, so the fleet view opens in a browser on your machine. The certificate is the self-signed test one, so the browser warns once.

## The test

```bash
make ota-rollout-test                  # plain profile
make ota-rollout-test PROFILE=qemu-secure
```

Two devices, `ROLL-PLAIN-01` and `ROLL-PLAIN-02`, start on 1.0.0:

| Step | What happens | What is checked |
| --- | --- | --- |
| 1. Cohort | 1.0.1 to `beta` (device 01 only), then to `default` | 01 confirms 1.0.1; 02 is not offered it for 45 s (`not in cohort beta`); after widening, 02 confirms it |
| 2. Percentage | 1.0.2 to the first N% of every device, N chosen so only one device is inside, then 100% | Only the device inside N confirms; the other is told `outside the first N%`, then confirms at 100% |
| 3. Pause | 1.0.3 to `beta`, paused, widened to `default` while paused, then resumed | 01 confirms; 02 is not offered it while paused (`rollout paused`), even though the cohort is now everyone; after resuming, 02 confirms |
| 4. Fleet view | | `fleet.json` lists both devices on 1.0.3, and the `/fleet` page is served |

Results are in `devices/rollout-<profile>/`: `server.log`, `fleet.json`, `fleet.html` and `fleet.txt`.

## The same on each platform

| Need | Local test server | Memfault | AWS IoT |
| --- | --- | --- | --- |
| Cohort | `cohorts.json` | Cohorts, set per device in the web app or API | Thing groups; `release/aws.sh` targets `<trial>-<cohort>` |
| Percentage | `percent` with a fixed bucket per device | `deploy-release --rollout-percent` | No percentage; a smaller thing group, or a slow start with `jobExecutionsRolloutConfig` |
| Stop | `paused` | `deploy-release --deactivate` | `cancel-job`, or automatically with `abortConfig` when too many devices fail |
| Fleet view | `/fleet` page | Devices list and release dashboards | Device Shadow plus fleet indexing, or the Jobs console per job |

The Memfault and AWS columns come from their documentation and are confirmed in each trial (SEIII-738, SEIII-740).

## Sources

Checked on 15 December 2026.

- [Memfault: Over-the-Air Updates (OTA)](https://docs.memfault.com/docs/platform/ota): cohorts, releases and staged rollouts.
- [Memfault CLI: deploy-release](https://docs.memfault.com/docs/ci/cli/deploy-release): `--cohort`, `--rollout-percent` and `--deactivate`.
- [AWS IoT API: CreateJob](https://docs.aws.amazon.com/iot/latest/apireference/API_CreateJob.html): `targets`, `targetSelection`, `jobExecutionsRolloutConfig` and `abortConfig`.
- [AWS IoT API: AbortCriteria](https://docs.aws.amazon.com/iot/latest/apireference/API_AbortCriteria.html): failure types and threshold used to cancel a job.
- [AWS IoT Device Shadow service](https://docs.aws.amazon.com/iot/latest/developerguide/iot-thing-shadows.html): the per-device reported state.
