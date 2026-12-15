# 06 - Device-to-platform interface

What the firmware expects from any fleet platform, and what it reports back (SEIII-742). The device side is fixed in code; the platform side is filled in one platform at a time as the trials run.

## The split

```
 main.c  ──►  ota_core       (shared, never changes per platform)
          ──►  ota_platform   (one adapter per platform, chosen with PLATFORM=)
```

| Part | Owns | Code |
| --- | --- | --- |
| `ota_core` | Download, verification, slot switch, trial boot, rollback, remembering what happened across reboots, refusing old or failed versions | `components/ota_core/ota_core.c` |
| `ota_platform` adapter | Talking to the platform: identity, health check, reporting, asking for a release | `platforms/<name>/ota_platform/` |

A platform never writes to flash and never decides whether firmware is safe. It only says "this release, from this URL".

## What an adapter implements

Defined in `components/ota_core/include/ota_platform.h`.

| Function | Called | Must do |
| --- | --- | --- |
| `ota_platform_name()` | Any time | Return a short name, e.g. `memfault` |
| `ota_platform_boot(identity)` | Once at boot, before the network | Read the platform's settings (key, certificate) from the factory NVS namespace and start the SDK. Nothing is compiled into the firmware |
| `ota_platform_self_test(reason)` | Every boot, as part of the self-test | Return true if the platform is reachable with this device's credentials. On a trial boot a failure here rolls the update back |
| `ota_platform_report(status)` | Every check | Send the version, running slot, state and the last update event. Return true only if the platform accepted it, so the event is kept until it is delivered |
| `ota_platform_check_update(out)` | Every check (default 60 s) | Return `ESP_OK` with an HTTPS URL (and root certificate) if a release is waiting for this device, `ESP_ERR_NOT_FOUND` if not |
| `ota_platform_free_update(update)` | After an install attempt | Free what `check_update` allocated |

## What the device reports

Every adapter receives the same status (`ota_core_status_t`). The firmware also prints it as one line per boot and after every event, which the tests read:

```
OTA_STATUS {"serial":"SIM-0001","version":"1.0.1","partition":"ota_1","state":"valid",
 "secure_boot":"on","platform":"local","self_test":"pass","action":"marked_valid",
 "last_event":"updated","event_from":"1.0.0","event_to":"1.0.1","event_reason":""}
```

| Field | Values | Meaning |
| --- | --- | --- |
| `serial` | e.g. `SIM-0001` | Written at the factory |
| `version` | e.g. `1.0.1` | Running firmware |
| `partition` | `ota_0`, `ota_1` | Running slot |
| `state` | `valid`, `pending_verify` | `pending_verify` means this is a trial boot |
| `secure_boot` | `on`, `off` | From eFuse |
| `self_test` | `pass`, `fail` | This boot's self-test |
| `action` | `none`, `marked_valid`, `rollback`, `install_failed` | What this firmware just did |
| `last_event` | `none`, `updated`, `rolled_back`, `install_failed` | Outcome of the last update, kept until the platform accepts it |
| `event_from`, `event_to` | versions | The update the event is about |
| `event_reason` | text | Why it rolled back or failed |

### Event reasons a platform will see

| Event | Reason text | Cause |
| --- | --- | --- |
| `rolled_back` | `self-test failed: <check>` | The new firmware ran, its self-test failed, it rolled itself back |
| `rolled_back` | `new firmware did not confirm itself (crash or reset)` | The new firmware crashed or lost power before confirming; the bootloader went back |
| `install_failed` | `download interrupted: <error>` | The connection dropped; nothing changed, retried on the next check |
| `install_failed` | `image failed verification (signature or checksum)` | Unsigned, tampered or corrupt image; nothing changed |
| `install_failed` | `install interrupted before the switch (power loss or reset)` | Power lost while switching; nothing changed, retried |
| `install_failed` | `refused: <v> is not newer than <running>` | The platform offered an old version |
| `install_failed` | `refused: <v> rolled back on this device before` | The platform still offers a release that failed here; reported once per boot |

## What a platform must provide

| Need | Why |
| --- | --- |
| Per-device targeting by serial, hardware version and current version | So each device is offered the right release |
| An HTTPS download URL the device can fetch with plain GET and HTTP Range requests | `ota_core` downloads in 16 KB ranges and retries from scratch after a failure |
| A way to record the events above against the device | So rollbacks and failures are visible in the fleet view |
| Cohorts and percentage rollouts | Staged rollout (SEIII-744) |
| A way to stop a rollout | Recovery from a bad release |

## How each platform maps to it

| Function | Memfault (built) | Mender (planned) | AWS IoT (planned) |
| --- | --- | --- | --- |
| Identity | Project key from NVS; device serial | Device key pair, accepted in Mender | X.509 certificate from the factory (approach A in doc 003) |
| `self_test` | Ask for the latest release URL | Authenticate with the Mender server | MQTT connect with the certificate |
| `report` | Trace events and data upload | Inventory and deployment status | Device Shadow `reported` state |
| `check_update` | `memfault_esp_port_ota_get_release_url()` | Deployment poll (mender-mcu client) | IoT Job document with a pre-signed S3 URL |

The Mender and AWS columns are the expected mapping; each is confirmed or corrected during its trial.

## Questions to explore

- Should the device report every check (simple, more traffic) or only when something changed?
- Mender's MCU client has its own update module. Does it fit behind `check_update`, or does it need to drive the install itself?
- AWS IoT Jobs expects the device to update the job status (`IN_PROGRESS`, `SUCCEEDED`, `FAILED`). Is that a fourth adapter call, or part of `report`?
- How long should a device keep an unreported event if the platform is unreachable for days?

## Sources

Checked on 15 December 2026.

- [ESP-IDF: ESP HTTPS OTA (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/esp_https_ota.html): range downloads the platform URL must support.
- [Memfault firmware SDK: ESP-IDF port `http_client.h`](https://github.com/memfault/memfault-firmware-sdk/blob/master/ports/esp_idf/memfault/include/memfault/esp_port/http_client.h): `memfault_esp_port_ota_get_release_url()`.
- [Mender: Microcontroller (preview)](https://docs.mender.io/get-started/microcontroller-preview): Mender's MCU client, the planned mapping.
- [AWS IoT Jobs](https://docs.aws.amazon.com/iot/latest/developerguide/jobs-what-is.html): AWS IoT Jobs, the planned mapping.
- [AWS IoT: Devices and jobs](https://docs.aws.amazon.com/iot/latest/developerguide/jobs-devices.html): job status updates from the device.
- [AWS IoT Device Shadow service](https://docs.aws.amazon.com/iot/latest/developerguide/iot-thing-shadows.html): the Device Shadow `reported` state.
