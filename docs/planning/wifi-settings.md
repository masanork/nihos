# Wi-Fi settings

From Home, open Settings and select **Wi-Fi** (or press `w`). The screen
shows connection progress, the current/saved SSID, and the IPv4 address when a
lease is available.

Actions on the Wi-Fi screen (keyboard or touch action bar):

- **Scan** (`s`): starts a non-blocking nearby AP scan via ESP-Hosted
  (`Req_WifiScanStart`, `Event_StaScanDone`, `Req_WifiScanGetApNum`,
  `Req_WifiScanGetApRecord`). Up to 8 unique ASCII SSIDs are listed, sorted by
  RSSI descending with `OPEN`/`WPA` indication. Tap a row, press `1`–`8`, or
  use Up/Down + Enter to select an AP and jump directly to password entry.
- **Connect** (`c`): manually enters an ASCII SSID and password. An empty
  password is accepted for an open network. The password is masked; Escape
  cancels and clears the input.
- **Disconnect** (`d`): stops the active connection for this session without
  erasing the saved C6 configuration.
- **Forget** (`f`): switches C6 storage to Flash and sends `Req_WifiRestore`
  to clear the saved credentials on the C6 coprocessor.

## Persistence across reboot

The normal `xy` workspace starts with `.auto_saved`, switching ESP32-C6 Wi-Fi
storage to Flash (`WIFI_STORAGE_FLASH`) and querying `Req_WifiGetConfig`. If a
valid saved SSID exists on the C6, it automatically connects on boot; if no
network is saved (or the query fails), the station stays idle and ready for
scanning or manual setup.

Credentials submitted from the Wi-Fi screen use `.persist_network`
(`WIFI_STORAGE_FLASH`), so a successful connection is retained by the C6 across
reboots. Do not place credentials in the editor, logs, or source tree.

The form uses the private input path rather than the document or command
history. Only the public target SSID is exposed for display during password
entry; password bytes are masked and zeroed on close, cancel, workspace
failure, and after submission.

## Home status and clock

The Home screen (landscape and portrait) shows a compact Wi-Fi status line
(including SSID when known) and, once NTP synchronizes the RX8130CE RTC, the
current time converted from UTC to JST (`YYYY-MM-DD HH:MM JST`). If the
RX8130CE reports `VLF` (`NeedsInitialization` per ADR 0053), Home falls back to
a volatile software clock anchored to the latest accepted SNTP sample without
clearing hardware `VLF`.

Host tests, static analysis, and image audits do not establish physical
SD/Wi-Fi coexistence, wireless authentication, Flash wear/power-loss behavior,
or hardware security properties.
