# OTA soak test: qemu, 2 devices, 50 cycles

| Measure | Value |
| --- | --- |
| Device-cycles | 100 |
| Succeeded | 98 (98.0%) |
| Updated and confirmed | 98 |
| Bad releases rolled back as expected | 0 |
| Failed or timed out | 2 |
| Power cycles needed (simulator incidents) | 2 |
| Succeeded, not counting device-cycles hit by a simulator incident | 98 of 98 (100.0%) |
| Time from publish to confirmed (good releases) | mean 54.2 s, min 41.1 s, max 80.4 s |
| Download time | mean 35.7 s, min 23.7 s, max 69.7 s |
| Install to confirmed (restart, trial boot, self-test) | mean 7.9 s, min 5.7 s, max 11.3 s |
| Rollback time (staged to back on the old firmware) | n/a |
| Image size | 632128 bytes |

Times are wall-clock on the host running QEMU, so they show trends, not real-hardware speed.

## Failures

| Cycle | Device | Result | Note |
| --- | --- | --- | --- |
| 16 | SOAK-PLAIN-02 | rolled_back_unexpected | [simulator] crash loop after a software restart; power-cycled. new firmware did not confirm itself (crash or reset) |
| 45 | SOAK-PLAIN-02 | rolled_back_unexpected | [simulator] crash loop after a software restart; power-cycled. new firmware did not confirm itself (crash or reset) |
