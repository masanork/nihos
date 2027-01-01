# Tab5 ESP32-P4 SAR-ADC Hardware RNG Entropy Silicon Measurements (2027-01-01)

## Environment & Image Identity

- **Device**: M5Stack Tab5 (ESP32-P4 revision v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, USB-Serial/JTAG `/dev/cu.usbmodem101`)
- **CPU / bus clocks**: scaled `89 MHz` → `359 MHz` (`mem=180 MHz`, `apb=90 MHz`) via `src/soc/esp32p4/cpu_clock.zig` and verified via `p4_entropy_clock.receiptFromBoot` + `Guard`
- **Modules exercised**: `rng_noise.zig` (`rng_analog.zig`, `rng_adc.zig`, `sar_regi2c.zig`), `p4_entropy_clock.zig`, `p4_entropy_hardware.zig`, `ssh_p4_sampler.zig`, `device_key.zig`
- **Probe layout**: standalone CPU0 2-segment XIP+SRAM (`probes/rng-entropy/esp32p4.ld`, `.flash.rodata` @ `0x40000020`, `.flash.text` @ `0x40010020`, `.data`/`.bss` @ `0x4ff00000`, stack @ `0x4ff60000`)
- **Toolchain**: Zig `0.17.0` (`-target riscv32-freestanding-none -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O safe`)
- **ELF**: `nihos-rng-entropy-probe.elf` (`sha256: 35ddfa52caa960b5debb87afe11453ec398e5295648fee0e1b55d5d7bab0729f`)
- **BIN**: `nihos-rng-entropy-probe.bin` (`205,216 B`, `sha256: 3d8811d70faf14adc15591d45ad618f03dba13fec5050138265d8c6ead27b15c`)
- **Section sizes (`probes/pqc-ssh/measure.py`)**: `executable_bytes = 139,576`, `readonly_bytes = 3,864`, `writable_bytes = 0`, `nobits_bytes = 39,936`
- **Flash offset**: `0x10000` only (bootloader `0x2000`, partition table `0x8000`, NVS `0x9000`, PHY `0xf000` preserved)

## Key Finding: Bootloader Leaves `bootloader_random_enable()` Active

On both cold USB-UART resets, the stock ESP-IDF v5.4.4 second-stage bootloader jumped to the app with the SAR-ADC noise timer and `ADC_SAR1_DONE_INT_RAW` still active:

```text
NIHOS_RNG_BOOTLOADER ctrl=7c3c0120 ctrl2=010641fe dma=000000ff int_ena=00000000 int_raw=80000000
NIHOS_RNG_PRE        div=4 ctrl=7c3c0120 ctrl2=000641fe dma=000000ff int_ena=00000000 int_raw=00000000
```

`src/soc/esp32p4/rng_adc.zig` remains strictly fail-closed (rejecting the active timer/interrupt with `error.Busy`). Clearing `ADC_TIMER_EN`, waiting `500 us` for any in-flight conversion, pulsing `reset_fsm`, and clearing `ADC_INT_CLR` quiesced the controller cleanly before `rng_noise.begin(...)`. Any future native firmware integration of `rng_adc.zig` must perform this boot-time quiesce first.

## Two-Boot Silicon Results (`NIHOS_RNG_DONE pass=1`, `HOST_RNG_AUDIT pass=1`)

### On-Device Measurements (8,192 B per boot)

| Metric | Boot 1 | Boot 2 |
| --- | ---: | ---: |
| `rng_noise` setup latency | 310 us (`114,166` cycles) | 310 us (`114,166` cycles) |
| Sampling duration (8,192 B) | 145,522 us (`52,388,773` cycles) | 145,522 us (`52,388,773` cycles) |
| Throughput | 56,293 B/s (17.76 us/B) | 56,293 B/s (17.76 us/B) |
| Monobit ones (of 65,536 bits) | 32,820 (50.08%) | 32,647 (49.82%) |
| Unique byte values | 256 / 256 | 256 / 256 |
| RCT max run (`< 6`) | 3 | 2 |
| APT max count / 512 B (`<= 20`) | 6 | 5 |
| Histogram bin min / max | 16 / 52 | 18 / 48 |
| `health_ok` | `1` | `1` |
| `NIHOS_RNG_P256` sign+verify | `ok=1` | `ok=1` |
| `NIHOS_RNG_RESTORE` | `ok=1` (ctrl/ctrl2/patt/mux match) | `ok=1` (ctrl/ctrl2/patt/mux match) |

P-256 public keys generated from hardware RNG seed (distinct across boots):

- Boot 1: `045d040b5c6d05e4e12db817a073a97f24bb9db6a128fe31571c5b186fb75bd84ac33c07ca0849fed61583a699a46a5cd9f2ce8f4d59ea862da485c61239228e7d`
- Boot 2: `041088bccc4dbec0e6b9acab27f3f1d40cc76ac7935c8a58a7b3acd36e9dde46e021d2c3e763c0b669cd96ee52c77557654cb6efffcb6cb4e1c8fe59550ce406b4`

### Host Statistical Audit (2,048 B sample per boot)

| Sample | Bytes | Unique | Shannon (bits/B) | Monobit Ones | Chi² (255 dof) | Lag-1 Autocorr | SHA-256 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| Boot 1 | 2,048 | 256 | 7.9085 | 0.5038 | 256.50 | 0.0351 | `3f09b0cd495fa02730cd1fbdf4fa941ddbb6d53db6747427e56a1758a65cb6e0` |
| Boot 2 | 2,048 | 256 | 7.9077 | 0.4974 | 251.00 | -0.0140 | `e775e4ec7085dfc5e798cd962e1c8d729e2a774d56048dc5648e2b950ce2c5cd` |
| Combined | 4,096 | 256 | 7.9520 | 0.5006 | 272.88 | 0.0114 | `c763c4116de120a7cf812262ab930d6a7b73ec87f41a616ec23b31d57cd6cd4d` |

- **Cross-boot Hamming distance ratio** (Boot 1 vs Boot 2, 16,384 bits): `0.5004`
- **Normal `xy` firmware restored**: flashed `0x10000` with `verify_flash` OK and verified `NIHOS_NATIVE_DISPLAY_IRQ_PASS frames=00000020 fault=00000000`, `NIHOS_NATIVE_UI_SETTLED`, `NIHOS_NATIVE_XY_READY`.

## Evidence Boundary

- **Verified on Tab5 silicon**: actual `rng_noise` + `p4_entropy_clock` + `ssh_p4_sampler` execution on ESP32-P4 rev v1.3, 56 KB/s conditioned throughput, RCT/APT/monobit/chi²/lag-1 statistical sanity checks, cross-boot non-repeatability (distinct samples & distinct P-256 keys), and clean ADC register restoration on `stop()`.
- **Not established by this probe**: formal NIST SP 800-90B IID/non-IID min-entropy certification (which requires 1M+ raw unconditioned samples across temperature/voltage corners) or runtime wiring into the normal `xy` / TLS 1.3 image.
