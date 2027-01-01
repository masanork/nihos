# Tab5 `sqld` microSD Abrupt Mid-Write Hard-Reset Qualification (2027-01-01)

## Environment & Image Identity

- **Device**: M5Stack Tab5 (ESP32-P4 revision v1.3, MAC `e8:f6:0a:e2:e8:9c`, 16 MB Flash, USB-Serial/JTAG `/dev/cu.usbmodem101`)
- **Firmware**: unmodified default `xy` + `sqld` build (`build/native-device-network-devices-camera-sqld/nihos-native.bin`, `4,943,344 B`, `sha256: f3fa18ff4e35cbf8362feff20d898ad17fee52154febbe0c16ed82b88b0fc306`, verified via `esptool verify_flash 0x10000`)
- **microSD media**: `cid_crc=f50daecc`, `sectors=30,867,456` (~14.7 GiB), `NIHSQLD1` store partition
- **Runner**: `tools/run-tab5-sqld-powerloss.py --port /dev/cu.usbmodem101 --mode hard-reset`
- **Initial ROM reset reason**: `rst:0x17 (CHIP_USB_UART_RESET),boot:0x20c (SPI_FAST_FLASH_BOOT)`

## Observed Generation & Recovery Sequence (`NIHOS_SQLD_POWERLOSS_DONE pass=1`)

| Phase | Action | Result | `generation` | `requests / completed` | `reads / writes / syncs` | `stack_used` | `heap_used` |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| Boot 0 | Clean reset & mount | `phase=2`, `error_code=0`, `display_pass=true` | 41 | — | — | — | — |
| Phase A | Create `power_probe`, insert `(1,'v1-ok')`, save `"pwr-1.txt"` (`"NIHOS-PWR-V1"`) | committed | 50 | 8 / 8 | 128 / 848 / 18 | 9,040 B | 214,464 B |
| Cut 1 | Uncommitted multi-row SQL txn, hard reset at `120 ms` | `phase=2`, `cid_crc` unchanged | 50 | — | — | — | — |
| Cut 2 | Uncommitted multi-row SQL txn, hard reset at `280 ms` | `phase=2`, `cid_crc` unchanged | 50 | — | — | — | — |
| Cut 3 | Uncommitted multi-row SQL txn, hard reset at `500 ms` | `phase=2`, `cid_crc` unchanged | 50 | — | — | — | — |
| Phase C.1 | Conditional insert iff `(id=1, val='v1-ok')` exists | `ok=1` | 54 | 2 / 2 | 112 / 464 / 8 | 9,040 B | 214,464 B |
| Phase C.2 | Conditional insert iff dirty row `id=99` absent | `ok=1` | 58 | 4 / 4 | 112 / 928 / 16 | 9,040 B | 214,464 B |
| Phase C.3 | Conditional insert iff `(sql/check)` equals `'(("ok"))` | `ok=1` | 62 | 6 / 6 | 136 / 1,392 / 24 | 9,040 B | 232,704 B |
| Phase C.4 | `buffer/load!`, `fs/verify`, exact string check → conditional `buffer/save! "pwr-ok.txt"` | `ok=1` | 63 | 13 / 13 | 96 / 80 / 2 | 14,348 B | 210,304 B |
| Final boot | Clean hard reset & recovery | `phase=2`, `error_code=0`, `display_pass=true` | 63 | — | — | — | — |

## Key Findings

1. All 3 abrupt mid-transaction hardware resets (`120 ms`, `280 ms`, `500 ms`) recovered cleanly to the last committed generation (`50`), with zero `NIHOS_NATIVE_SQLD` errors and unchanged `cid_crc=f50daecc`.
2. Uncommitted writes (`UPDATE` to `'dirty'`, inserts `id=99`/`id=100`) were completely absent after recovery; `PRAGMA integrity_check` (`sql/check`) returned `"ok"`; committed file `"pwr-1.txt"` passed block-level `fs/verify` and exact content verification.
3. Peak observed `sqld` owner stack usage was `14,348 B` and SQLite heap usage was `232,704 B` during verification.

## Evidence Boundary

- **Verified on Tab5 silicon**: abrupt `CHIP_USB_UART_RESET` hardware resets injected at `120 ms`, `280 ms`, and `500 ms` during open multi-statement SQL transactions against the unmodified default `xy` + `sqld` image (`physical_power_cut_tested = false`).
- **Not yet verified by this run**: true cold power removal (`POWERON_RESET`, `rst:0x01`) cutting microSD Vcc mid-write. `tools/run-tab5-sqld-powerloss.py --mode physical-power-cut` is provided to run that interactive test when physically unplugging Tab5.
- **Note on ROM reset banner**: subsequent in-session resets via USB-Serial/JTAG RTS toggle occasionally dropped the earliest ROM `rst:` line before USB re-enumerated (`rst=""` in cuts 1–3 and final boot).
