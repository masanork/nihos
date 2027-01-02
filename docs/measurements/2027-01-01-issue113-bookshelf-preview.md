# Issue #113: Authenticated Cloud Bookshelf Preview & Emulator Sync Vertical Slice (2027-01-01)

This report documents the isolated local vertical slice for **Issue #113** (*Build authenticated cloud bookshelf and emulator sync vertical slice*).

> **Evidence boundary**: All Worker tests execute against an **isolated local Miniflare D1 + R2 preview** (`wrangler dev --local`) with a local ES256 Mikaki OIDC test IdP. The RV32 sync/DPoP/offline-reader probe runs inside **`esp-emu` v0.50.0** (**target-emulator-only**). **No remote Cloudflare resources (`nihos.mikaki.org`, remote D1, remote R2) were deployed or modified**, and **physical Tab5 integration with the live Worker remains separate future work**.

## 1. Architecture Summary

- **Cloudflare Worker preview (`services/bookshelf-worker/`)**:
  - Account-isolated D1 schema (`migrations/0001_init.sql`): `accounts`, `owner_sessions`, `dpop_nonce`, `dpop_proof_use`, `device_auth_requests`, `device_tokens`, `catalog_books`, `shelf_items`, `idempotency_keys`, `pending_r2_deletes`.
  - Mikaki OIDC RP integration (`src/mikaki_auth.ts`): verifies ES256 ID Tokens against `MIKAKI_JWKS_URI` (`iss`/`aud`/`exp`/`iat`/`nonce`) + `/session/check` active-session confirmation before issuing owner sessions.
  - RFC 9449 DPoP device authorization profile (`src/dpop.ts`, `src/mikaki_auth.ts`): `POST /v1/auth/device/start` → owner `POST /v1/auth/device/approve` → `POST /v1/auth/device/token` bound to P-256 JWK thumbprint (`jkt`), atomic D1 `dpop_nonce` challenge rotation, single-use `dpop_proof_use` replay ledger, and `ath` access-token binding.
  - Account-isolated bookshelf API (`src/bookshelf.ts`): all queries scoped by `WHERE account_sub = ?`; client-supplied `r2_key` rejected (`400`); two-phase R2→D1 `PUT` with orphan R2 rollback on D1 commit failure; tombstone-first `DELETE` with `pending_r2_deletes` GC queue on R2 delete failure; `If-None-Match` → `304`, `Idempotency-Key` replay, optimistic `expected_revision` / `If-Match` → `409 Conflict`, and `tombstone_wins`.
- **Bounded Aozora ingestion (`services/bookshelf-worker/catalog/`, `scripts/ingest-aozora.mjs`)**:
  - Reads **only** pinned local files listed in `catalog/aozora-catalog.json` (no arbitrary URL fetching, rejects `http(s)://`, `..` traversal, symlinks, SHA-256 mismatch, and oversized payloads).
  - Pinned source: `third_party/xy-reading/kusamakura.html` (夏目漱石『草枕』, public domain in Japan, `source_sha256: 30834ec60c6b554cb92efd857355848c369ecea8396e83fbd390bbbe11d42d87`, full Aozora bibliographical attribution retained).
  - Deterministic output (`nihos-book-v1`): 13 sections, `446,833 B`, `content_sha256: 7fa2ace7da7de7d83ca55b90a46c77a9d665637085492fefa32240228094576c`.
- **Zig RFC 9449 DPoP & Sync Client (`src/security/dpop.zig`, `src/net/https_client.zig`, `src/sync/client.zig`)**:
  - Allocation-free, freestanding RV32-compatible RFC 7638 `jkt`, RFC 9449 `ath`, and ES256 `dpop+jwt` builder.
  - `https_client.findHeader` for bounded case-insensitive extraction of `ETag`, `DPoP-Nonce`, `WWW-Authenticate`, and `X-Content-SHA256`.
  - `Client.buildDpopRequest` and `Client.classifyAuthChallenge` distinguishing `401 use_dpop_nonce` retries from permanent `device_revoked` wipes.
  - RV32 static-RAM gate (`tools/check-sync-client-rv32.sh`): `executable_bytes = 620,140`, `readonly_bytes = 30,657`, `writable_bytes = 0`, `nobits_bytes = 0`.

## 2. Verification Outputs

### A. Worker Preview Typecheck & Dry-Run Deploy

- `cd services/bookshelf-worker && npm run typecheck`: PASS (`tsc --noEmit`, 0 errors)
- `cd services/bookshelf-worker && npm run dry-run`: PASS (`Total Upload: 53.37 KiB / gzip: 12.03 KiB`)

### B. Multi-Account Isolation, DPoP Security & R2/D1 Partial-Failure Suite (Local Miniflare D1 + R2)

Command: `cd services/bookshelf-worker && npm test`

```text
PASS aozora_bounded_ingest_and_negatives
PASS mikaki_oidc_login_and_issuer_rejection
PASS device_auth_dpop_pairing_and_wrong_key_reject
PASS dpop_nonce_replay_htm_ath_jkt_negatives
PASS sync_semantics_idempotency_304_409_and_put_faults
PASS cross_account_isolation
PASS tombstone_first_r2_delete_fault_and_gc
PASS device_revocation_enforcement
WORKER_PREVIEW_TESTS_PASS total=8 scope=local-miniflare-d1-r2
```

### C. Zig Client ↔ Local Worker Preview E2E & Offline Reading (`草枕`)

Command: `/opt/homebrew/bin/python3 tools/run-bookshelf-e2e.py`

```text
INGESTED book_id=kusamakura sections=13 bytes=446833 content_sha256=7fa2ace7da7de7d83ca55b90a46c77a9d665637085492fefa32240228094576c
PROVISIONED phase=need_registration key_id=9ab5dc92a4a212000b355b7e8783362e41770204c8b063d04b069eae0349a416 jkt=SjuVfDPgzAq7ZU9ONsyRFJf2bMFMCFRwT5nCCQ5a9SY
REGISTERED phase=ready
MANIFEST_COMMITTED updated=1 gen=1 etag="g1-27e34ff98ba2fc16"
OFFLINE_READ_OK book_id=kusamakura sections=13 page_bytes=360 ruby_spans=10 shorter_end=269 gen=1
REVOKED_WIPED phase=revoked
REVOKED_PERSISTED phase=revoked fail_closed=1
BOOKSHELF_ZIG_E2E_PASS scope=local-worker-preview-and-host-zig
```

Step 5 stopped the local Worker preview process completely before restarting the Zig client from persisted state to validate and paginate chapter 1 of `草枕` offline via `src/xy/reader.zig`.

### D. Target `esp-emu` RV32 Probe (Target-Emulator-Only)

Command: `/opt/homebrew/bin/python3 tools/run-emu-sync-client.py`

- **Artifacts**:
  - `nihos-sync-client-probe.elf`: `6,353,896 B`, `sha256: c0ac3d68f467a84efa867737ee769cbe8700c19b13b34be34868b36c932de5cb`
  - `nihos-sync-client-probe.bin`: `741,312 B`, `sha256: a40e902982c3aa13b16e859b1a19fa3aa227fa2f623309efd5069721c9b25e0a`
  - `nihos-sync-client-flash.bin`: `806,848 B`, `sha256: 75ce2a5c9eccf96974fda75a219458a8b0e6d88b1091af9e9fcb5e2072382563`
- **Section sizes**: `executable_bytes = 656,404`, `readonly_bytes = 30,548`, `writable_bytes = 54,256`, `nobits_bytes = 50,240`

```text
NIHOS_SYNC_PROBE_START
NIHOS_SYNC_OP op=dns_rt ok=1 cycles=4266 us=43 proj360_us=11 stack=1960 boot_mhz=99
NIHOS_SYNC_OP op=x509_build ok=1 cycles=42761532 us=427616 proj360_us=118782 stack=12408 boot_mhz=99
NIHOS_SYNC_OP op=x509_verify ok=1 cycles=25109296 us=251094 proj360_us=69748 stack=10136 boot_mhz=99
NIHOS_SYNC_OP op=trust_rec ok=1 cycles=160391 us=1602 proj360_us=445 stack=1992 boot_mhz=99
NIHOS_SYNC_OP op=sync_full ok=1 cycles=43859149 us=438592 proj360_us=121830 stack=10104 boot_mhz=99
NIHOS_SYNC_OP op=dpop_read ok=1 cycles=29116521 us=291167 proj360_us=80879 stack=9048 boot_mhz=99
NIHOS_SYNC_DONE pass=1
EMU_SYNC_CLIENT_PASS scope=target-emulator-only
```

## 3. Remaining Production & Hardware Gates

1. **Remote Cloudflare provisioning & deployment**: Create remote D1/R2 resources, configure `ADMIN_INGEST_TOKEN` via Wrangler secret, register `nihos-bookshelf-preview` / production RP client with `auth.mikaki.org`, and bind `nihos.mikaki.org` custom domain. Not performed here.
2. **Mikaki `/session/check` production client assertion**: Production `auth.mikaki.org/session/check` requires ES256 `private_key_jwt` `client_assertion` (`aud = https://auth.mikaki.org/session/check`); the preview Worker currently omits the RP backend assertion in the local mock check.
3. **Interactive `xy` UI & Tab5 hardware integration**: Connect the `NIHOS-SYNC-1` DPoP client to `xy`'s bookshelf UI over ESP32-C6 TLS 1.3 and qualify against the deployed preview on physical Tab5 hardware.
