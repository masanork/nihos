# Tab5 native device support inventory

Updated 2026-12-29 from the original 2026-10-28 baseline (`c54d9dd` / `76697c4`)
to reflect features landed on `main` (camera preview/hardware JPEG fixtures,
persistent `sqld` microSD owner, and `xy` Wi-Fi settings navigation).
Compiled availability, physical controller operation and a complete application
service remain separate gates. Hardware inventory follows
[M5Stack's board documentation](https://docs.m5stack.com/en/core/Tab5).
Card/touch/camera/sqld observations retain their original candidate and physical
qualification scopes recorded in the linked measurement files.
[ADR 0054](../adr/0054-normal-touch-input.md) covers normal touch input and
batched reads.

| Device | Native status on `main` | Remaining work |
| --- | --- | --- |
| LCD / backlight / console | Normal live display (`xy` Home/workspace by default; diagnostic launcher via `NIHOS_NATIVE_XY_WORKSPACE=0`); retained during Wi-Fi/BLE/device polling | Full application compositor/input integration |
| PSRAM / dual CPU / timers | Existing normal initialization and ownership | Other memory/scheduler work remains separate |
| C6 Wi-Fi | Default normal service; AP association/DHCP and bounded DNS/UDP public NTP physically observed; connection remains acquired during finite device operations; `xy` includes a Wi-Fi settings screen (`Home -> 表示設定 -> Wi-Fi設定`) | General TCP/DNS/TLS socket service, sustained mixed-traffic/load testing, global IPv6 qualification and C6 host offload |
| C6 Bluetooth LE | Shared SDIO HCI; real passive advertisements and acknowledged scan stop | C6 host offload, GATT/SMP/bonding, peripheral list/handles, HID keyboard |
| RX8130CE RTC, 0x32 | Validated UTC calendar; public NTP write/readback, advancing RTC and no-NTP warm-reset retention physically observed; failed NTP request leaves RTC usable until recovery | Time/settings UI; natural six-hour resync and drift, cold backup retention, VLF initialization, alarm/wakeup |
| INA226, 0x41 | Manufacturer/die verified; bus voltage and signed raw shunt voltage | Board shunt/calibration policy, current/power and battery service |
| BMI270 IMU, 0x68 | Native configuration/init and +/-4 g, +/-500 dps raw acquisition; continuous readings alongside connected Wi-Fi/NTP and finite device requests | Controlled movement, gyro bias/calibration, board axis mapping, FIFO/IRQ, application input service |
| PI4IOE5V6408, 0x43/0x44 | Existing display/C6 power sequencing; preserved handoff to shared I2C | Unified runtime GPIO/power service |
| Touch, GT911 or ST7123 family | Normal pointer/gray control and batched reads landed; earlier ST7121 candidate had operator-confirmed two-way views; earlier batched candidate has down/up/action and connected coexistence evidence, max read 14.281 ms | Exact-candidate operator/negative-gesture re-verification on current builds; other panels, full application routing, IRQ23 |
| ES8388 / ES7210 audio | Included in normal build, idle until explicitly requested; finite speaker and repeated microphone/controller cleanup observed with Wi-Fi connected; overlap rejected and lazy 1536-byte I2S storage reused | Audible/acoustic/slot calibration, long-duration/repeated stress, streaming/mixer and application API |
| SC2356 camera | Diagnostic launcher includes sampled grayscale preview (`camera` / `camera-live`; two 120 s Tab5 soak trials at ~19 updates/s); opt-in ISP+JPEG/DMA2D 1280×720 fixture and opt-in XY camera JPEG API landed ([normal trial](../measurements/2026-10-30-camera-normal-profile.md), [soak](../measurements/2026-10-31-camera-live-soak.md), [JPEG fixture](../measurements/2026-10-31-camera-hardware-jpeg.md), [XY API](../measurements/2026-10-31-xy-camera-jpeg.md)) | Normal color capture service, application buffer ownership and filesystem saving |
| microSD | Bounded read-only boot fixtures, ordinary FS/C6 shared-owner service ([contract](normal-storage-services.md)), and persistent `sqld` owner / checkpoint VFS on a provisioned microSD region ([sqld service](sqld-xy-service.md), [native qualification](../measurements/2026-10-31-sqld-native.md)) | Physical power-loss qualification, ordinary multi-client removal coexistence, and >4 MiB / >1 MiB dictionary store expansion |
| USB-A host / USB-C OTG | Opt-in native USB-A PaSoRi/CCID card profiles landed; earlier candidate read/photo physically confirmed | Merged candidate retest; USB-C role/power and other USB classes |
| RS485 SIT3088 (TX20/RX21/DIR34) | Included in normal build, idle until requested; repeated internal UART exchanges with DIR low and stopped cleanup observed alongside connected services | External A/B peer/transceiver/direction timing, application streaming service and optional DMA |
| Buttons / charging / USB power outputs | Hardware power behavior and limited boot expander setup | Debounced input and explicit charger/power policy |

The normal image initializes display/PSRAM/SMP, C6 transport, board sensor
polling and (when a provisioned microSD region is present) the persistent `sqld`
owner. With configured Wi-Fi, it also synchronizes UTC RTC through public NTP.
Speaker, microphone and RS485 are requestable without boot-time playback,
recording or bus transmission. Camera preview lives under the diagnostic
launcher profile (`NIHOS_NATIVE_XY_WORKSPACE=0`), while hardware JPEG encoding
and USB/card qualification profiles remain opt-in.

Evidence and contracts:

- [Default on-demand driver policy](../adr/0052-default-on-demand-device-drivers.md)
- [Public NTP-to-RTC policy](../adr/0053-network-time-to-rtc.md)
- [Connected device coexistence and NTP recovery](../measurements/2026-10-28-connected-devices.md)
- [RTC write/readback and no-NTP warm retention](../measurements/2026-10-28-network-rtc-sync.md)
- [Normal touch, batching, interrupted capture and verified recovery](../measurements/2026-10-28-normal-touch-interaction.md)
- [Persistent `sqld` native qualification](../measurements/2026-10-31-sqld-native.md)
- [Camera live capture soak trial](../measurements/2026-10-31-camera-live-soak.md)

The current application-input gate is physical normal-touch verification;
BLE keyboard input is still unimplemented. BLE needs a known HID-over-GATT peer, followed by connect, service/report
discovery, required security and report subscription. A Bluetooth Classic-only
keyboard/headphone is not a BLE qualification peer. Camera capture and current/
battery policy need their own hardware/register and buffer-ownership work.

Protocol/register references: [ESP-Hosted](https://github.com/espressif/esp-hosted-mcu)
(exact revisions in `provenance.toml`), [Epson RTC manual](https://download.epsondevice.com/td/pdf/app/RX8130CE_en.pdf),
[TI INA226 datasheet](https://www.ti.com/lit/ds/symlink/ina226.pdf),
[Bosch BMI270 datasheet](https://www.bosch-sensortec.com/media/boschsensortec/downloads/datasheets/bst-bmi270-ds000.pdf).
