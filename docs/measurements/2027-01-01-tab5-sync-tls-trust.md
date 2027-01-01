# Tab5 DNS / X.509 / `NIHOS-SYNC-1` Silicon Measurements (2027-01-01)

## Environment & Image Identity

- **Device**: M5Stack Tab5 (ESP32-P4 revision v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, USB-Serial/JTAG `/dev/cu.usbmodem101`)
- **Boot clock measured**: `89 MHz` (calibrated against 1 MHz `timer_group 0` channel 0 over 10 ms)
- **Probe layout**: standalone CPU0 XIP+SRAM (`probes/sync-client/esp32p4.ld`, 2 mapped Flash segments: `.flash.rodata` @ `0x40000020`, `.flash.text` @ `0x40010020`; `.data`/`.bss` @ `0x4ff00000`; stack @ `0x4ff60000`)
- **Toolchain**: Zig `0.17.0` (`-target riscv32-freestanding-none -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O ReleaseSafe`)
- **ELF**: `nihos-sync-client-probe.elf` (`5,660,348 B`, `sha256: 909b5fc25fbdb2596d4ef80eee186e7de17ac43694a2ec990493223c81d17e11`)
- **BIN**: `nihos-sync-client-probe.bin` (`721,440 B`, `sha256: 7961d0ab55023f85eb03c04b2693a1dad083e92aedf241dbadae942df68d6e69`)
- **Section sizes (`probes/pqc-ssh/measure.py`)**: `executable_bytes = 646,560`, `readonly_bytes = 20,520`, `writable_bytes = 54,256`, `nobits_bytes = 48,192`
- **Flash offset**: `0x10000` only (bootloader `0x2000`, partition table `0x8000`, NVS `0x9000`, PHY `0xf000` preserved)

## Raw Silicon Output

```text
NIHOS_SYNC_PROBE_START
NIHOS_SYNC_OP op=dns_rt ok=1 cycles=23440 us=267 proj360_us=65 stack=1896 boot_mhz=89
NIHOS_SYNC_OP op=x509_build ok=1 cycles=49431272 us=549241 proj360_us=137309 stack=12344 boot_mhz=89
NIHOS_SYNC_OP op=x509_verify ok=1 cycles=29139369 us=323780 proj360_us=80942 stack=8936 boot_mhz=89
NIHOS_SYNC_OP op=trust_rec ok=1 cycles=229205 us=2547 proj360_us=636 stack=1928 boot_mhz=89
NIHOS_SYNC_OP op=sync_full ok=1 cycles=50692811 us=563262 proj360_us=140813 stack=9128 boot_mhz=89
NIHOS_SYNC_DONE pass=1
```

## Summary Table

| Operation | Result | Cycles | Actual @ ~89 MHz | Projected @ 360 MHz | Peak Stack |
| --- | --- | ---: | ---: | ---: | ---: |
| `dns_rt` (query encode + A decode + TXID/loop reject) | `ok=1` | 23,440 | 0.267 ms | 0.065 ms | 1,896 B |
| `x509_build` (3-tier P-256 DER chain) | `ok=1` | 49,431,272 | 549.24 ms | 137.31 ms | 12,344 B |
| `x509_verify` (valid wildcard + 4 negative checks) | `ok=1` | 29,139,369 | 323.78 ms | 80.94 ms | 8,936 B |
| `trust_rec` (`NIHOS-TRUST-1` encode/decode/revoke/CRC) | `ok=1` | 229,205 | 2.55 ms | 0.64 ms | 1,928 B |
| `sync_full` (register + rollback + digest + reboot + key-loss + 401 revoke) | `ok=1` | 50,692,811 | 563.26 ms | 140.81 ms | 9,128 B |

## Key Findings

1. **ESP-IDF bootloader 2-segment limit**: the stock ESP32-P4 bootloader enforces `rom_index < 2` for MMU-mapped Flash segments (`bootloader_utility.c:777`). Packing `.flash.appdesc` + `.rodata` into one mapped DROM segment (`0x40000020`) and `.flash.text` into one IROM segment (`0x40010020`) boots XIP code cleanly.
2. **Watchdog & timer initialization**: standalone bare-metal probes must disable RWDT/TG0WDT and start `timer_group 0` channel 0 before timing loops (matching `probes/device-key/main.zig`).
3. **Stack budget**: `x509_verify` peaks at **8,936 B** and `sync_full` peaks at **9,128 B** on RV32 ReleaseSafe — fitting comfortably inside a 16–32 KiB task/PSRAM stack, with zero dynamic allocation.

## Evidence Boundary

- **Verified on Tab5 silicon**: RFC 1035 DNS codec, real 3-tier P-256 X.509 parsing/chain/hostname/tamper verification, `NIHOS-TRUST-1` persistence/revocation/CRC32, and `NIHOS-SYNC-1` lifecycle/rollback/key-loss/HTTP-401 revocation state machine using in-memory `FakeKv`.
- **Not yet verified on Tab5 silicon**: live over-the-air DNS-over-UDP + TLS 1.3 handshake over ESP32-C6 Network Split TCP, qualified SAR-ADC hardware RNG entropy for ephemeral ECDHE keys, and physical power-loss interruption against `sqld` microSD storage.
