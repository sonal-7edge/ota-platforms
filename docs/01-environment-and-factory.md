# 01 - Environment, build and factory provisioning

This guide takes you from a fresh clone to a provisioned ESP32 running in QEMU. Each step lists the command and what you should see. If the output differs, stop at that step and check the "If it fails" note before going on.

Log lines below are examples: timestamps, addresses and hashes will differ on your machine.

## Step 1. Build the Docker image

```bash
make image
```

This pulls Espressif's official `espressif/idf:v6.0.3` image, which already contains ESP-IDF, its Python environment and QEMU, and adds `jq` and `xxd`. The first run downloads a few GB.

Check it:

```bash
make shell
idf.py --version            # ESP-IDF v6.0.3
which qemu-system-xtensa    # a path under /opt/esp/tools/
exit
```

If it fails: if Docker reports the tag `v6.0.3` is not found, pick another v6.0 tag from Docker Hub and run `make image IDF_VERSION=v6.0.x`. Use the same `IDF_VERSION` for every later command.

## Step 2. Build the firmware

```bash
make build
```

This builds three things from `firmware/esp32-ota/` with the QEMU profile (`sdkconfig.defaults` plus `sdkconfig.qemu`):

- the second-stage bootloader, with app rollback turned on
- the partition table from `partitions.csv`
- the firmware, version 1.0.0 from `version.txt`

The first build also downloads Espressif's `ethernet_init` component, which ESP-IDF 6 uses for the emulated Ethernet port, into `firmware/esp32-ota/managed_components/` (git-ignored).

The build ends with a summary like this:

```
Project build complete. To flash, run:
 idf.py flash
or
 python -m esptool --chip esp32 ... write-flash ... 0x1000 build/qemu/bootloader/bootloader.bin 0x10000 build/qemu/partition_table/partition-table.bin 0x17000 build/qemu/ota_data_initial.bin 0x20000 build/qemu/esp32-ota.bin
```

Check the addresses: the bootloader at `0x1000`, the partition table at `0x10000`, the OTA data at `0x17000` and the firmware at `0x20000` (`ota_0`).

If it fails with an error about `ETHERNET_OPENETH_SUPPORT` or Ethernet not being set up: check that `sdkconfig.qemu` turns off `CONFIG_ETHERNET_INTERNAL_SUPPORT` and `CONFIG_ETHERNET_SPI_SUPPORT`, then delete `build/qemu` and build again.

If it fails: delete `build/qemu` and build again, so no settings are left over from an earlier build.

## Step 3. Provision a simulated device

```bash
make factory SERIAL=SIM-0001
```

`factory/provision.sh` follows the factory flow from doc 001. Steps that need Secure Boot or a fleet platform print `SKIP` in this run (the plain profile, `PLATFORM=none`).

```
== 1. Test the board
SKIP: simulated board, no hardware to test

== 2. Flash bootloader and factory firmware (1.0.0, profile qemu, platform none)
flash image: /project/devices/SIM-0001/flash.bin

== 3. Turn on secure boot
SKIP: plain profile, blank eFuses (chip revision 3). Use PROFILE=qemu-secure for Secure Boot V2

== 4. Give the device its identity
Created NVS binary: ===> /project/devices/SIM-0001/nvs.bin
identity written at 0x11000: serial SIM-0001

== 5. Register in the fleet
SKIP: no platform; use PLATFORM=memfault (AWS IoT comes later)

== 6. Check the device boots signed firmware and refuses anything else
first boot (QEMU stops itself once the device reports its status)
device reported: {"serial":"SIM-0001","version":"1.0.0","partition":"ota_0","state":"valid","secure_boot":"off","platform":"none","self_test":"pass","action":"none","last_event":"none","event_from":"","event_to":"","event_reason":""}
ok: serial = SIM-0001
ok: version = 1.0.0
ok: partition = ota_0
ok: self_test = pass
ok: platform = none

== 7. Lock the debug port
SKIP: plain profile; on the real board this is the JTAG-disable eFuse

== 8. Write the manufacturing record
record: /project/factory/records/SIM-0001.json

PASS: SIM-0001 provisioned. Boot it with: make run PROFILE=qemu PLATFORM=none SERIAL=SIM-0001
```

A factory image is not on trial, so it reports `state` `valid` and `action` `none`. The trial-and-rollback path only applies to an image installed by an OTA update.

The device now exists as:

| File | What it is |
| --- | --- |
| `devices/SIM-0001/flash.bin` | The device's 4 MB flash |
| `devices/SIM-0001/efuse.bin` | Its eFuse bits |
| `devices/SIM-0001/first-boot.log` | Serial output from the factory boot check |
| `factory/records/SIM-0001.json` | Manufacturing record: serial, firmware version, image hashes, security state |

If it fails:

- `no OTA_STATUS line within 90s`: open `devices/SIM-0001/first-boot.log`. If it stops before `ota_app` lines, the bootloader or partition table is wrong; rebuild from step 2. If it stops at the network, check that the build used the QEMU profile.
- `self_test is 'fail'`: the log line `self-test failed (identity ..., network ...)` says which check failed.
- `device SIM-0001 already exists`: run `make new-device SERIAL=SIM-0001`, or use another serial.

## Step 4. Boot the device

```bash
make run SERIAL=SIM-0001
```

This runs `idf.py qemu monitor` with the device's own flash and eFuse files. Look for:

```
I (...) ota_core: firmware 1.0.0 in ota_0, state valid, secure boot off, last update event none
I (...) ethernet_connect: Ethernet Link Up
I (...) ethernet_connect: Waiting for IP(s).
I (...) ethernet_connect: Got IPv4 event: Interface "example_netif_eth" address: 10.0.2.15
I (...) example_common: Connected to example_netif_eth
I (...) example_common: - IPv4 address: 10.0.2.15,
I (...) ota_app: self-test passed (identity ok, network ok, platform none ok)
OTA_STATUS {"serial":"SIM-0001","version":"1.0.0","partition":"ota_0",...}
I (...) ota_app: heartbeat serial=SIM-0001 version=1.0.0 uptime_s=3 free_heap=...
```

`10.0.2.15` is the address QEMU's built-in network gives the device, so it can reach the internet through your machine. Press `Ctrl-]` to exit.

## What comes next

1. **Secure Boot V2 and signed images:** see [02 - Secure Boot V2 and signed images](02-secure-boot.md).
2. **The whole update cycle without an account:** see [03 - End-to-end update test](03-update-test.md).
3. **Memfault:** see [04 - Memfault](04-memfault.md).
4. **AWS IoT** (identity approach A, OTA through AWS IoT Jobs).

## Sources

Checked on 15 December 2026.

- [ESP-IDF: IDF Docker Image (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-guides/tools/idf-docker-image.html): the `espressif/idf` image used in step 1.
- [ESP-IDF: QEMU Emulator (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-guides/tools/qemu.html): running a device from its own flash and eFuse files.
- [ESP-IDF: Partition Tables (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-guides/partition-tables.html): the partition table and its offsets.
- [ESP-IDF: NVS Partition Generator Utility (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/storage/nvs_partition_gen.html): building the identity NVS image in step 3.
- [ESP Component Registry: espressif/ethernet_init](https://components.espressif.com/components/espressif/ethernet_init): the Ethernet component the QEMU build downloads.
- [ESP-IDF: Over The Air Updates (OTA) (v6.0.3)](https://docs.espressif.com/projects/esp-idf/en/v6.0.3/esp32/api-reference/system/ota.html): app rollback, and why a factory image boots as `valid`.
