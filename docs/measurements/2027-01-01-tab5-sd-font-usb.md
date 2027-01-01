# Tab5 USB-Serial/JTAG microSD Maintenance & `BunsenMincho-VF` `NIHFONT1` Provisioning (2027-01-01)

## Environment & Tool Identity

- **Device**: M5Stack Tab5 (ESP32-P4 revision v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, USB-Serial/JTAG `/dev/cu.usbmodem101`)
- **microSD media**: `cid_crc=f50daecc`, `sectors=30,867,456` (14.72 GiB)
- **Probe layout**: standalone CPU0 all-SRAM layout (`probes/sd-maint/esp32p4.ld`, matching `probes/c6-sdio/esp32p4.ld`)
- **ELF**: `nihos-sd-maint-probe.elf` (`sha256: b9b18057e13701783a6d3a7d18ebc5458e8e0bea616db24f1a1d4c174d60413f`)
- **BIN**: `nihos-sd-maint-probe.bin` (`65,616 B`, `sha256: 29491bfa8baa3430f64cde84f8760943e25b38b3c66ef7305ed80d81ed4984cc`)
- **Section sizes (`probes/pqc-ssh/measure.py`)**: `executable_bytes = 21,014`, `readonly_bytes = 2,555`, `writable_bytes = 88`, `nobits_bytes = 71,232`
- **Flash offset**: `0x10000` only (bootloader, partition table, NVS, PHY preserved)
- **Source font**: `/Users/masanork/Library/Fonts/BunsenMincho-VF.otc` (`72,383,240 B`, 2 faces, `crc32=0x9032d15c`)
- **Packed partition image**: `build/bunsen-sd/bunsenmincho-vf.nihfont1` (`141,375` sectors ≈ 69.0 MiB)

## MBR Layout Before / After

| Slot | Before | After |
| --- | --- | --- |
| Marker (`400..408`) | `NIHSQLD1` | `NIHSQLD1` (preserved byte-for-byte) |
| MBR CRC32 | `0xb2b45331` | `0x6f57589d` |
| Slot 0 | `0xDA`, `LBA 2048..10239` (8,192 sectors) | `0xDA`, `LBA 2048..10239` (unchanged) |
| Slot 1 | empty | `0xDB`, `LBA 16384..157758` (141,375 sectors, `NIHFONT1`) |
| Slot 2–3 | empty | empty |

## Provisioning & Verification Results

- **Transfer**: 69.0 / 69.0 MiB streamed over USB-Serial/JTAG in 32 KiB CRC32-checked chunks with **0 retries** (`0.13–0.14 MiB/s`).
- **On-device CRC32 verification (`CMD_VERIFY_CRC32`)**: `VERIFY_OK crc32=0x9032d15c bytes=72383240`.
- **On-device safety checks**: `WRITE_CHUNK` hard-refuses any `LBA < 16384` or `>= sectors`; `WRITE_MBR` requires matching old-MBR CRC32, valid `0x55AA`, and byte-identical `NIHSQLD1` marker + slot 0.
- **Normal `xy` restore & `sqld` preservation**: flashed `nihos-native.bin` at `0x10000` (`verify_flash` OK), verified `NIHOS_NATIVE_DISPLAY_IRQ_PASS frames=00000020 fault=00000000`, `NIHOS_NATIVE_XY_READY`, and `NIHOS_NATIVE_SQLD phase=00000002 error_code=00000000 cid_crc=f50daecc generation=0000003f`.

## Scope & Visual Follow-up

- Verified on Tab5 silicon: reusable USB-Serial/JTAG microSD inspection, chunked write, on-device CRC32 verification, MBR safety gating, normal `xy` boot, and intact `sqld` generation `63`.
- Post-provisioning cleanup: updated `cpu_clock.initialize` error handling in `probes/sd-maint/main.zig` to satisfy `zlint --deny-warnings` (rebuilt BIN `sha256: 711403f1ab2898a65d37506a09f1db86ea6f793c97055ed3d8f69686d212f8ba`; provisioning itself ran with `29491bfa...`).
- Current `tryAttachPagedFont` attaches `NIHFONT1` silently (no dedicated serial log line in the existing `nihos-native.bin` binary); visual multi-weight rendering (`[` / `]` keys or `(view/set! #:weight 300|700)`) should be inspected directly on the Tab5 panel.
