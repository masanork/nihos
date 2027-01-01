# Tab5 Live DNS-over-UDP, TLS 1.3 & `NIHOS-SYNC-1` Silicon Measurements (2027-01-01)

## Environment & Image Identity

- **Device**: M5Stack Tab5 (ESP32-P4 revision v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, USB-Serial/JTAG `/dev/cu.usbmodem101`)
- **Co-processor**: ESP32-C6 running ESP-Hosted 3.0.10 Network Split (using C6-saved Wi-Fi profile; no credentials embedded or logged)
- **CPU clock**: scaled `89 MHz` → `359 MHz` via `src/soc/esp32p4/cpu_clock.zig`
- **Probe layout**: standalone CPU0 2-segment XIP+SRAM (`probes/live-net-tls/esp32p4.ld`, `esptool elf2image --use_segments`, mapped Flash segments @ `0x40000020` and `0x40020040`, `.data`/`.bss` @ `0x4ff00000`, stack @ `0x4ff60000`)
- **Toolchain**: Zig `0.17.0` (`-target riscv32-freestanding-none -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O safe`)
- **ELF**: `nihos-live-net-tls-probe.elf` (`sha256: 7cfa56cca38fcd029c353eb53b447f571b8da10ef510c426f1002896112b607a`)
- **BIN**: `nihos-live-net-tls-probe.bin` (`1,347,728 B`, `sha256: eb88c6af16e8098e9812f3c1b9dfb9bb9c0735df0f8ad10eaadc02c1fd5d902a`)
- **Section sizes (`probes/pqc-ssh/measure.py`)**: `executable_bytes = 1,282,088`, `readonly_bytes = 42,216`, `writable_bytes = 7,176`, `nobits_bytes = 189,072`
- **Flash offset**: `0x10000` only (bootloader `0x2000`, partition table `0x8000`, NVS `0x9000`, PHY `0xf000` preserved)

## Raw Silicon Output

```text
NIHOS_LIVE_NET_START
NIHOS_LIVE_NET_CLOCK before_mhz=89 after_mhz=359 scaled=1
NIHOS_NET_STAGE bringup
NIHOS_NET_ADDR ip=192.168.1.21 gw=192.168.1.1 dns=192.168.1.1
NIHOS_NET_READY sntp_sec=1798787158
NIHOS_DNS_LIVE ok=1 host=one.one.one.one ip=1.0.0.1 ttl=76273 rtt_ms=338
NIHOS_TLS_CASE name=register ok=1 tls=1.3 ms=585
NIHOS_TLS_CASE name=manifest ok=1 tls=1.3 ms=485
NIHOS_TLS_CASE name=wrong_host ok=1 err=CertificateHostMismatch
NIHOS_TLS_CASE name=untrusted_ca ok=1 err=TlsCertificateNotVerified
NIHOS_TLS_CASE name=revoke_401 ok=1
NIHOS_LIVE_NET_DONE pass=1
```

Host TLS 1.3 server (`tools/run-tab5-live-net-tls.py`, OpenSSL 3 P-256 `named_curve` ephemeral CA + leaf cert, Python 3 `PROTOCOL_TLS_SERVER` with `minimum_version = TLSv1_3`):

```json
[
  "POST /v1/devices/register 200 TLSv1.3",
  "GET /v1/bookshelf/manifest 200 TLSv1.3",
  "GET /v1/bookshelf/revoked 401 TLSv1.3"
]
```

## Summary Table

| Case | Protocol / Path | Result | Latency |
| --- | --- | --- | ---: |
| `dns_live` (`one.one.one.one`) | ARP + RFC 1035 DNS-over-UDP (`53053` → `192.168.1.1:53`) | `ok=1` (`1.0.0.1`, TTL `76273`) | 338 ms |
| `register` | TCP (`54001`) + TLS 1.3 + signed `POST /v1/devices/register` | `ok=1` (`HTTP 200`, `phase=ready`) | 585 ms |
| `manifest` | TCP (`54002`) + TLS 1.3 + signed `GET /v1/bookshelf/manifest` + SHA-256 | `ok=1` (`HTTP 200`, `gen=1`) | 485 ms |
| `wrong_host` | TCP (`54003`) + TLS 1.3 hostname mismatch (`wrong.nihos.local`) | `ok=1` (`CertificateHostMismatch`) | — |
| `untrusted_ca` | TCP (`54004`) + TLS 1.3 rogue CA anchor | `ok=1` (`TlsCertificateNotVerified`) | — |
| `revoke_401` | TCP (`54005`) + TLS 1.3 + `GET /v1/bookshelf/revoked` (`HTTP 401`) | `ok=1` (key wiped, `phase=revoked`) | — |

## Key Findings

1. **`std.crypto.tls.Client` runs freestanding on ESP32-P4 RV32**: with `std_options.page_size_min = 4096`, `std.Io.failing` for the uncontended `RwLock`, static `.bss` record buffers, and a 48 KiB stack, Zig's TLS 1.3 client (including X25519+ML-KEM-768 hybrid key share) handshakes cleanly over `hosted_tcp_service.Service` (`max_write = 446 B` per segment).
2. **`--use_segments` packs 64-byte-aligned `.rodata` with `.flash.appdesc`**: keeping `.flash.appdesc` at `0x40000020` and `.flash.rodata` inside one `PT_LOAD` PHDR plus `esptool elf2image --use_segments` satisfies the stock ESP32-P4 bootloader's 2-mapped-segment limit.
3. **Normal `xy` firmware restored**: flashed `0x10000` with `verify_flash` OK and verified `NIHOS_NATIVE_DISPLAY_IRQ_PASS frames=00000020 fault=00000000`, `NIHOS_NATIVE_UI_SETTLED`, `NIHOS_NATIVE_XY_READY`.

## Evidence Boundary

- **Verified live on Tab5 silicon**: C6-saved Wi-Fi association, Network Split DHCP/DNS + live SNTP UTC clock, over-the-air RFC 1035 DNS-over-UDP (`1.0.0.1`), over-the-air TLS 1.3 positive/negative verification and `NIHOS-SYNC-1` registration/manifest/revocation against a LAN HTTPS server.
- **Not yet established by this probe**: TLS 1.3 ephemeral entropy used a non-cryptographic test PRNG (SAR-ADC hardware RNG qualification is performed separately in the dedicated RNG entropy probe); persistence used in-memory `MemKv` rather than `sqld` microSD with physical power interruption.
