# Tab5 P-256 デバイス鍵・認証署名契約（Issue #112 Step 1）

2026-12-30。Issue #112（Tab5 デバイス鍵・HTTPS・永続同期の前提条件）の最初の縦切りとして、P-256（ECDSA / SHA-256）デバイス鍵の生成・署名・検証・永続化フォーマット・破棄契約を `src/security/device_key.zig` に実装し、M5Stack Tab5 実機（ESP32-P4 rev v1.3）で独立プローブによる動作・レイテンシ・スタック計測を完了した。

## 契約の概要

| 項目 | 仕様 |
| --- | --- |
| 署名方式 | `ECDSA P-256 / SHA-256`（`std.crypto.sign.ecdsa.EcdsaP256Sha256`、raw 64B `r‖s` および DER） |
| 鍵識別子 | `key_id = SHA-256(uncompressed SEC-1 65B public key)` |
| 弱エントロピー拒否 | 鍵生成 seed および署名 hedging noise が全バイト同一（`0x00` / `0xff` / 任意定数）なら `error.WeakEntropy` で fail-closed |
| メモリ消去 | 秘密鍵・ローカル `Signer`・エンコード用スタックバッファは `std.crypto.secureZero` で消去 |
| リクエスト署名形式 | `NIHOS-AUTH-V1\n<METHOD>\n<PATH>\n<UNIX_TS_DEC>\n<BODY_SHA256_HEX>\n` |
| 保存形式 | `NIHOS-DEVKEY-1`（ASCII hex 272 bytes、既定名 `device-key.v1`） |

## `NIHOS-DEVKEY-1` 永続レコード形式

`xy/storage.zig` の `Client.save` / `Client.load` が扱う UTF-8 / ASCII ファイルとしてそのまま保存できるよう、128-byte バイナリレコードを小文字 hex 化して保存する。

```text
ASCII: "NIHOS-DEVKEY-1\n" (15 B) + hex(binary[0..128]) (256 B) + "\n" (1 B) = 272 B

Binary (128 B):
  [0..16]   magic = "NIHOS-DEVKEY-1\0\0"
  [16]      version = 1
  [17]      protection (1 = unsealed_sqld, 2 = hardware_sealed)
  [18..20]  flags = 0 (u16 LE)
  [20..24]  epoch (u32 LE)
  [24..56]  secret scalar (32 B)
  [56..121] uncompressed SEC-1 public key (65 B)
  [121..124] reserved = 0, 0, 0
  [124..128] CRC32(binary[0..124]) (u32 LE)
```

読込み時は以下をすべて検証し、いずれか失敗すれば秘密鍵をゼロ化してエラーを返す。

1. 長さ・ヘッダ・末尾改行・厳密な小文字 hex 形式。
2. マジック・バージョン・保護区分 enum・flags・reserved ゼロ。
3. CRC32 一致（`error.ChecksumMismatch`）。
4. `secret` から公開鍵を再導出し、保存済み公開鍵と `timing_safe.eql` で一致確認（`error.KeyMismatch`）。

失効（revoke）は `revokeFromStorage` により `sqld` から該当レコードを削除する。

## ハードウェア保護の現状とギャップ

| 層 | 現状 | 残課題（#112） |
| --- | --- | --- |
| P-256 鍵生成・署名・検証・消去 | 実装済み・Tab5 実機プローブで計測済み | 通常 `xy` ランタイム／バックグラウンドタスクへの組み込み（常駐 SRAM 48 KiB 下限を維持しつつ Flash/PSRAM 配置） |
| 永続化 | `unsealed_sqld`（`sqld` 透過保存）の契約を実装・ホスト検証済み | ESP32-P4 eFuse / HMAC / DS ペリフェラルによる `hardware_sealed` 保護の評価と鍵紛失・電断試験 |
| エントロピー | 弱シード拒否＋プローブでブート時 RNG を観測（`adc_noise=0`） | SAR ADC ノイズ源・LP タイマー排他所有を含む適格エントロピーオーナー（[owner inventory](../measurements/2026-11-09-ssh-p4-owner-inventory.md)） |
| 通信保護（HTTPS/TLS） | 未接続（Wi-Fi 接続・C6 Network Split 稼働済み） | TLS クライアント・証明書/ホスト名検証・トラストアンカー更新・時刻検証 |

## 検証・計測ゲート

- RV32 コード生成・セクションサイズ監査: `sh tools/check-device-key-rv32.sh`（`tools/run-static-analysis.sh` に統合済み）
- ホスト単体テスト・`storage.Client` 障害注入テスト: `.tools/zig-0.17.0/zig build test`
- Tab5 実機プローブビルド: `sh tools/build-device-key-probe.sh`
- Tab5 実機計測記録: [2026-12-30-tab5-p256-device-key.md](../measurements/2026-12-30-tab5-p256-device-key.md)
