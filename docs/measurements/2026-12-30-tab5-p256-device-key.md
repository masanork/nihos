# Tab5 ESP32-P4 P-256 デバイス鍵 実機プローブ計測（2026-12-30）

Issue #112 の前提計測として、スタンドアロンベアメタルプローブ `probes/device-key/` を M5Stack Tab5（ESP32-P4 rev v1.3、MAC `e8:f6:0a:e2:e8:9c`）の `0x10000` に一時書き込みし、実シリコン上で P-256（ECDSA / SHA-256）の動作・サイクル数・レイテンシ・スタック使用量を計測した。計測直後に通常 `xy` ファームウェアへ復元し、`verify_flash` と通常起動ログを確認済み。

## ビルド・バイナリ識別情報

- ベースコミット: `ec0bf618`（`security/tab5-device-key` ブランチ作業ツリー）
- RV32 コンパイルゲート（`build/device-key-rv32/probe.o`）:
  - `executable_bytes`: `126,494 B`
  - `readonly_bytes`: `7,888 B`
  - `writable_bytes`: `0 B`
  - `nobits_bytes`: `0 B`
- Tab5 プローブイメージ（`build/device-key-probe/`）:
  - `nihos-device-key-probe.elf`: `2,217,684 B`, `sha256: decf42b1510193ddf612a884d8d99876809d97e96d77431f139868affc1feb65`
  - `nihos-device-key-probe.bin`: `138,432 B`, `sha256: ffe34292f5341088c97de6942975f5b8c04b7af459fd1733d9b9bf2f533b72c9`
  - セクションサイズ: `executable=133,248 B`, `readonly=4,812 B`, `writable=272 B`, `nobits=29,104 B`（スタック 24 KiB + IRQ スタック 4 KiB 含む）

## 実機計測結果（ESP32-P4 rev v1.3 / ブートクロック 90 MHz）

シリアルログ:

```text
NIHOS_DEVKEY_BOOT mhz=90 cycles_10ms=000dbbd4 stack_total=24576
NIHOS_DEVKEY_RNG samples=32 nonzero=32 unique=32 bits=579 lp_unique=32 adc_noise=0
NIHOS_DEVKEY_OP op=keygen ok=1 cycles=7796393 us=86628 proj360_us=21656 stack=4904 boot_mhz=90
NIHOS_DEVKEY_OP op=sign ok=1 cycles=15546947 us=172745 proj360_us=43185 stack=5784 boot_mhz=90
NIHOS_DEVKEY_OP op=verify_neg ok=1 cycles=28494398 us=316605 proj360_us=79151 stack=6824 boot_mhz=90
NIHOS_DEVKEY_OP op=auth_rt ok=1 cycles=34626184 us=384736 proj360_us=96183 stack=7784 boot_mhz=90
NIHOS_DEVKEY_OP op=record_rt ok=1 cycles=7689264 us=85438 proj360_us=21359 stack=6120 boot_mhz=90
NIHOS_DEVKEY_OP op=wipe ok=1 cycles=4481 us=51 proj360_us=12 stack=672 boot_mhz=90
NIHOS_DEVKEY_DONE pass=1
```

| 操作 | 結果 | サイクル数 | 実測 @ 90 MHz | 360 MHz 換算（参考） | ピークスタック |
| --- | --- | ---: | ---: | ---: | ---: |
| `keygen` | PASS | 7,796,393 | 86.6 ms | 21.7 ms | 4,904 B |
| `sign`（hedged ES256） | PASS | 15,546,947 | 172.7 ms | 43.2 ms | 5,784 B |
| `verify_neg`（正 1 + 負 2） | PASS | 28,494,398 | 316.6 ms | 79.2 ms | 6,824 B |
| `auth_rt`（`signAuthRequest` + 正負検証） | PASS | 34,626,184 | 384.7 ms | 96.2 ms | 7,784 B |
| `record_rt`（encode + decode + 改竄拒否） | PASS | 7,689,264 | 85.4 ms | 21.4 ms | 6,120 B |
| `wipe` | PASS | 4,481 | 51 µs | 12 µs | 672 B |

## 制限・未認定範囲

- 本計測は 192 KiB 内部 SRAM の独立プローブ（CPU1 停止・割込み無効・ブートクロック 90 MHz）であり、通常 `xy` イメージ上での PSRAM/Flash キャッシュ競合や 360 MHz 実測ではない。
- `NIHOS_DEVKEY_RNG` の `adc_noise=0` のとおり、ブート直後の `0x501101a4` と LP タイマーを観測したものであり、**暗号学的適格エントロピーの認定ではない**（SAR ADC ノイズ源の排他所有が別途必要）。
- `hardware_sealed`（eFuse/HMAC/DS ペリフェラル）による秘密鍵封印、HTTPS/TLS 証明書検証、および通常 OS タスクへの組み込みは後続ステップで扱う。
- 書き込み領域は `0x10000` のみで、`0x2000` / `0x8000` / NVS（`0x9000`）/ PHY（`0xf000`）には触れていない。
