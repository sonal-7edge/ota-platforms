# OTA soak test: qemu, 2 devices, 12 cycles

| Measure | Value |
| --- | --- |
| Device-cycles | 24 |
| Succeeded | 23 (95.8%) |
| Updated and confirmed | 15 |
| Bad releases rolled back as expected | 8 |
| Rollbacks shown in the fleet view (device event history) | 8 of 8 |
| Failed or timed out | 1 |
| Power cycles needed (simulator incidents) | 2 |
| Succeeded, not counting device-cycles hit by a simulator incident | 22 of 22 (100.0%) |
| Time from publish to confirmed (good releases) | mean 54.8 s, min 44.9 s, max 63.1 s |
| Download time | mean 37.8 s, min 30.6 s, max 45.8 s |
| Install to confirmed (restart, trial boot, self-test) | mean 9.0 s, min 5.8 s, max 12.2 s |
| Rollback time (staged to back on the old firmware) | mean 15.6 s, min 11.4 s, max 18.7 s |
| Image size | 633024 bytes |

Times are wall-clock on the host running QEMU, so they show trends, not real-hardware speed.

## Failures

| Cycle | Device | Result | Note |
| --- | --- | --- | --- |
| 5 | SOAK-PLAIN-02 | rolled_back_unexpected | [simulator] crash loop after a software restart; power-cycled. new firmware did not confirm itself (crash or reset) |
