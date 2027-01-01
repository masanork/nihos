# Issue #112 Qualification: Tab5 Device Keys, Hardware RNG, Shared SDMMC, TLS 1.3 & Durable Persistence (2027-01-01)

This report consolidates the qualification evidence for **Issue #112** (*Qualify Tab5 device keys, HTTPS, and durable cloud sync prerequisites*), combining:

1. Target RV32 emulator (`esp-emu` v0.50.0) execution of the DNS / X.509 / `NIHOS-SYNC-1` client state machine (**target-emulator-only**, NOT hardware qualification).
2. Physical M5Stack Tab5 silicon 3-boot campaign integrating:
   - ESP32-P4 SAR-ADC hardware RNG (`rng_noise` + `p4_entropy_clock` + `ssh_p4_sampler`) → SHA-256 counter DRBG driving **both** P-256 device keys and `std.crypto.tls.Client` ephemeral entropy / nonces.
   - Shared SDMMC host arbitration (`src/io/sdmmc_host.zig`) coexisting across **slot 0** (microSD) and **slot 1** (ESP32-C6 SDIO).
   - Live over-the-air ESP-Hosted 3.0.10 Network Split DHCP/DNS, SNTP wall clock, RFC 1035 DNS-over-UDP, and TLS 1.3 positive/negative verification.
   - Durable microSD key + checkpoint persistence across `CHIP_USB_UART_RESET`, reload authentication without re-registration, HTTP 401 revocation wipe, and post-reboot fail-closed verification.
   - Host-side OpenSSL 3 ES256 signature verification on every authenticated request.

## 1. Cross-Referenced Prior Evidence (`main`)

| PR | Scope | Evidence File |
| --- | --- | --- |
| #262 | P-256 device key, ES256 signing & zeroization on Tab5 | [2026-12-30-tab5-p256-device-key.md](2026-12-30-tab5-p256-device-key.md) |
| #264 | DNS / X.509 / trust-anchor / `NIHOS-SYNC-1` timing & stack on Tab5 | [2027-01-01-tab5-sync-tls-trust.md](2027-01-01-tab5-sync-tls-trust.md) |
| #265 | Live over-the-air DNS-over-UDP, TLS 1.3 & `NIHOS-SYNC-1` (in-memory) | [2027-01-01-tab5-live-dns-tls.md](2027-01-01-tab5-live-dns-tls.md) |
| #266 | ESP32-P4 SAR-ADC hardware RNG entropy qualification on Tab5 | [2027-01-01-tab5-rng-entropy.md](2027-01-01-tab5-rng-entropy.md) |
| #267 | `sqld` microSD mid-write hard-reset harness & durability on Tab5 | [2027-01-01-tab5-sqld-powerloss.md](2027-01-01-tab5-sqld-powerloss.md) |
| #268 | USB-Serial/JTAG microSD maint probe & `BunsenMincho-VF.otc` provisioning | [2027-01-01-tab5-sd-font-usb.md](2027-01-01-tab5-sd-font-usb.md) |

## 2. Target Emulator Execution (`esp-emu` v0.50.0 — Emulator Only)

> **Scope warning**: Results in this section are **target emulator evidence only** and do not qualify physical Tab5 hardware timing, entropy, or storage durability.

- **Command**: `/opt/homebrew/bin/python3 tools/run-emu-sync-client.py`
- **Build**: `tools/build-sync-client-probe.sh --target emulator` (ESP32-P4 rev `300..399`, merged flash image for `esp-emu` v0.50.0, ROM `esp32p4-eco5-20250430`)
- **Section sizes**: `executable_bytes = 646,560`, `readonly_bytes = 20,520`, `writable_bytes = 54,256`, `nobits_bytes = 48,192`
- **Artifacts**:
  - `nihos-sync-client-probe.elf`: `5,660,348 B`, `sha256: ce857f967b257bae1e1847e781c782ad855658b4058867484dc85f89dbab1e66`
  - `nihos-sync-client-probe.bin`: `721,440 B`, `sha256: 3d4c0caf959ac87b285fb1eff50059839b4400ae97ab38d2ce73f84b6be3f18a`
  - `nihos-sync-client-flash.bin`: `786,976 B`, `sha256: 3116186aea80fb601c167395c01d5ef2b32d15b5752991e4f418b3be9a23fcdf`

```text
NIHOS_SYNC_PROBE_START
NIHOS_SYNC_OP op=dns_rt ok=1 cycles=4266 us=44 proj360_us=11 stack=1896 boot_mhz=99
NIHOS_SYNC_OP op=x509_build ok=1 cycles=42761532 us=427616 proj360_us=118782 stack=12344 boot_mhz=99
NIHOS_SYNC_OP op=x509_verify ok=1 cycles=25106531 us=251066 proj360_us=69740 stack=8936 boot_mhz=99
NIHOS_SYNC_OP op=trust_rec ok=1 cycles=160390 us=1603 proj360_us=445 stack=1928 boot_mhz=99
NIHOS_SYNC_OP op=sync_full ok=1 cycles=43856846 us=438569 proj360_us=121824 stack=9128 boot_mhz=99
NIHOS_SYNC_DONE pass=1
EMU_SYNC_CLIENT_PASS scope=target-emulator-only
```

## 3. Physical Tab5 Silicon 3-Boot Qualification Campaign

- **Device**: M5Stack Tab5 (ESP32-P4 rev v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, `/dev/cu.usbmodem101`)
- **Co-processor**: ESP32-C6 running ESP-Hosted 3.0.10 Network Split (C6-saved Wi-Fi profile; no credentials embedded or logged)
- **microSD**: `30,867,456` sectors (`cid_crc=f50daecc`); MBR-checked scratch slots at `LBA 15360..15361` (guarded to `12288 <= lba <= 16380` with zero MBR partition overlap, strictly disjoint from `NIHSQLD1` `2048..10239` and `NIHFONT1` `16384..`)
- **Command**: `/opt/homebrew/bin/python3 tools/run-tab5-live-net-tls.py --mode persist-campaign`
- **Section sizes (`probes/pqc-ssh/measure.py`)**: `executable_bytes = 1,328,940`, `readonly_bytes = 44,744`, `writable_bytes = 7,296`, `nobits_bytes = 189,264`
- **Artifacts**:
  - `nihos-live-net-tls-probe.elf`: `sha256: f5fc9a4e1215d645fcccec02266e871369ed7777b25d3dfb5e987b8d042361ba`
  - `nihos-live-net-tls-probe.bin`: `1,394,576 B`, `sha256: e97a58962a1f8fd84f28317768ceaef204bd38a88c5427bb415584b34c708383`
- **Flash offset**: `0x10000` only (`verify_flash` digest matched; bootloader, partition table, NVS, and PHY preserved)

### Verbatim Silicon Output

#### Boot 1 — Attempt 1 (transient C6 SNTP timeout; retried cleanly)

C6 returned `rpc_id=788 rpc_kind=3 sec=none` for 84 snapshots until the 90 s deadline (`NIHOS_LIVE_NET_FAIL err=SntpTimeout`), verifying timeout fail-closed behavior before automatic retry.

#### Boot 1 — Attempt 2 (`stage=1`: HW RNG key + persist + DNS + TLS 1.3 register & manifest `gen=1`)

```text
NIHOS_LIVE_NET_START
NIHOS_LIVE_NET_CLOCK before_mhz=89 after_mhz=359 scaled=1
NIHOS_HW_RNG ok=1 bytes=64 sha256=0855f1c4daed1826
NIHOS_SD_INIT ok=1 sectors=30867456 persist_lba=15360
NIHOS_NET_STAGE bringup
NIHOS_NET_ADDR ip=192.168.1.21 gw=192.168.1.1 dns=192.168.1.1
... (24 C6 SNTP warmup polls returning sec=none) ...
NIHOS_NET_READY sntp_sec=1798809151
NIHOS_DNS_LIVE ok=1 host=one.one.one.one ip=1.1.1.1 ttl=39458 rtt_ms=233
NIHOS_TLS_CASE name=register ok=1 tls=1.3 ms=2618
NIHOS_TLS_CASE name=manifest ok=1 tls=1.3 ms=615
NIHOS_PERSIST_BOOT stage=1 key_id=5ca2e6824e931090a96bdce5bfbf8db9e104e36a0098479978663143605acb56 gen=1 saved=1
NIHOS_LIVE_NET_DONE pass=1
```

#### Boot 2 (`stage=2`: reload persisted key across hard reset, `gen=1→2`, negative TLS, HTTP 401 revoke wipe)

```text
NIHOS_LIVE_NET_START
NIHOS_LIVE_NET_CLOCK before_mhz=89 after_mhz=359 scaled=1
NIHOS_HW_RNG ok=1 bytes=64 sha256=890e214209f0ca7c
NIHOS_SD_INIT ok=1 sectors=30867456 persist_lba=15360
NIHOS_NET_STAGE bringup
NIHOS_NET_ADDR ip=192.168.1.21 gw=192.168.1.1 dns=192.168.1.1
... (24 C6 SNTP warmup polls returning sec=none) ...
NIHOS_NET_READY sntp_sec=1798809187
NIHOS_TLS_CASE name=manifest_reloaded ok=1 tls=1.3 ms=802
NIHOS_TLS_CASE name=wrong_host ok=1 err=CertificateHostMismatch
NIHOS_TLS_CASE name=untrusted_ca ok=1 err=TlsCertificateNotVerified
NIHOS_TLS_CASE name=revoke_401 ok=1
NIHOS_PERSIST_BOOT stage=2 key_id=5ca2e6824e931090a96bdce5bfbf8db9e104e36a0098479978663143605acb56 reloaded=1 gen=2 revoked=1 key_wiped=1
NIHOS_LIVE_NET_DONE pass=1
```

#### Boot 3 (`stage=3`: post-reset revocation persistence & scratch cleanup)

```text
NIHOS_LIVE_NET_START
NIHOS_LIVE_NET_CLOCK before_mhz=89 after_mhz=359 scaled=1
NIHOS_HW_RNG ok=1 bytes=64 sha256=55361220fe838f2f
NIHOS_SD_INIT ok=1 sectors=30867456 persist_lba=15360
NIHOS_PERSIST_BOOT stage=3 key_absent=1 phase=revoked cleaned=1
NIHOS_LIVE_NET_DONE pass=1
```

### Host-Side OpenSSL 3 ES256 Verification Events

```json
[
  "POST /v1/devices/register 200 TLSv1.3 sig_ok=1",
  "GET /v1/bookshelf/manifest 200 TLSv1.3 sig_ok=1",
  "GET /v1/bookshelf/manifest 200 TLSv1.3 sig_ok=1",
  "GET /v1/bookshelf/revoked 401 TLSv1.3 sig_ok=1"
]
```

Summary marker:

```text
CAMPAIGN_PASS=1 key_id=5ca2e6824e931090a96bdce5bfbf8db9e104e36a0098479978663143605acb56 rng_commits=['0855f1c4daed1826', '890e214209f0ca7c', '55361220fe838f2f']
```

### Summary Matrix

| Requirement | Result | Key Measurement |
| --- | --- | --- |
| Hardware RNG entropy & cross-boot freshness | PASS | 3 distinct double-hashed commitments (`0855f1c4daed1826`, `890e214209f0ca7c`, `55361220fe838f2f`), RCT max `< 6` |
| Shared SDMMC slot-0/slot-1 coexistence | PASS | `sdmmc_host.Host` arbitrated microSD + C6 SDIO with DMA/cache fencing |
| Live DNS-over-UDP | PASS | `one.one.one.one` → `1.1.1.1` (TTL `39458`, RTT `233 ms`) |
| TLS 1.3 + HW-RNG P-256 register & manifest (`gen=1`) | PASS | `register`: `2618 ms`, `manifest`: `615 ms`, OpenSSL 3 `sig_ok=1` |
| Key survival across reset & auth without re-register (`gen=2`) | PASS | Identical `key_id` (`5ca2e682...acb56`), `manifest_reloaded`: `802 ms`, OpenSSL 3 `sig_ok=1` |
| Negative TLS verification (`wrong_host`, `untrusted_ca`) | PASS | `CertificateHostMismatch`, `TlsCertificateNotVerified` |
| Revocation wipe & post-reset fail-closed | PASS | HTTP 401 wiped `LBA 15360`, Boot 3 confirmed `key_absent=1 phase=revoked cleaned=1` |
| Normal `xy` firmware restore | PASS | `verify_flash` OK, `NIHOS_NATIVE_DISPLAY_IRQ_PASS`, `NIHOS_NATIVE_XY_READY`, `NIHOS_NATIVE_SQLD phase=00000002 cid_crc=f50daecc generation=0000003f`, `NIHOS_NATIVE_FONT state=00000001 rc=00000000` |

## 4. Residual Limitations & Follow-Up (Issue #113)

1. **No eFuse Secure Boot / Flash Encryption burned**: Dev unit eFuses remain unburned so device keys stored in microSD scratch sectors are not hardware-wrapped at rest. Production device-key protection requires either a hardware-backed root key (eFuse/HMAC/DS peripheral) or explicit user-accepted dev-board risk.
2. **Hard reset vs physical power-cord pull**: This 3-boot campaign used `CHIP_USB_UART_RESET` via USB-Serial/JTAG; mid-write `sqld` hard-reset recovery is separately documented in [2027-01-01-tab5-sqld-powerloss.md](2027-01-01-tab5-sqld-powerloss.md). Physical battery/USB removal during key provisioning remains unqualified.
3. **Standalone probe vs interactive `xy` UI integration**: `probes/live-net-tls/` validates the protocol, crypto, RNG, shared SDMMC, and persistence stack against a LAN OpenSSL 3 server. Integrating authenticated cloud sync with the real Worker backend (`nihos.mikaki.org`), Mikaki device authorization profile, Aozora catalog ingestion, and interactive `xy` offline reading is tracked under **Issue #113**.
4. **C6 SNTP warmup latency**: Cold-boot ESP-Hosted 3.0.10 SNTP took ~25 s on successful boots and timed out once at 90 s (`Attempt 1`), confirming that callers must handle delayed/unavailable SNTP gracefully without blocking offline reading.
5. **Custom local signature profile**: Requests used the `NIHOS-AUTH-V1` ES256 header format for qualification against the local OpenSSL 3 test server; Issue #113 will adopt the chosen Mikaki device authorization profile.
