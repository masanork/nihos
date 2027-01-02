# Bookshelf Worker Preview Deployment Verification (`nihos-preview.mikaki.org`, 2027-01-02)

This report records the live provisioning, Mikaki OIDC RP registration, remote D1 migration, `草枕` catalog seeding, and smoke-test verification of the **preview** Cloudflare Worker (`nihos-bookshelf-preview`). **No production resources (`nihos.mikaki.org`, `nihos-bookshelf-db`, `nihos-bookshelf-r2`) were created or modified.**

## 1. Deployed Infrastructure Inventory

| Resource | Identifier / Value |
| --- | --- |
| Cloudflare Account | `4b749427a0c80c547e726a42aff4b6fc` |
| Worker | `nihos-bookshelf-preview` (`env.preview`) |
| Worker Version ID (pre-secret) | `c5e9f5f2-8b94-4cd3-aee2-acd05f52e4d3` |
| Custom Domain | `https://nihos-preview.mikaki.org` (`workers_dev: false`, `preview_urls: false`) |
| D1 Database | `nihos-bookshelf-preview-db` (`d3336de9-3f1d-4770-8b32-8e4f5459b764`, APAC) |
| Applied Migrations | `0001_init.sql`, `0002_oidc_rp.sql` |
| R2 Bucket | `nihos-bookshelf-preview-r2` |
| Mikaki RP Client ID (active) | `be3f8f98-376a-4352-8dcf-00247191b6b6` (`kid: nihos-preview-20270102b`, ES256) |
| Mikaki Redirect URI | `https://nihos-preview.mikaki.org/oidc/callback` |
| Mikaki Back-Channel Logout URI | `https://nihos-preview.mikaki.org/backchannel` |
| Superseded Mikaki RP Client | `2f4f6be5-8bdb-4a46-9fbf-619d1f9b80e3` (`active: 0`, disabled) |
| Secrets (set via stdin, not stored in repo) | `MIKAKI_RP_PRIVATE_JWK`, `ADMIN_INGEST_TOKEN` |

### Domain Note (Cloudflare Universal SSL)

The initial attempt bound second-level subdomain `preview.nihos.mikaki.org`, which failed TLS handshake (`SSL alert number 40`) because Cloudflare Universal SSL only covers first-level subdomains (`*.mikaki.org`) without Advanced Certificate Manager (ACM). The preview environment was moved to first-level subdomain **`nihos-preview.mikaki.org`**, the old Mikaki RP registration (`2f4f6be5-8bdb-4a46-9fbf-619d1f9b80e3`) was disabled (`active: 0`), and a new RP registration (`be3f8f98-376a-4352-8dcf-00247191b6b6`) was issued.

Also verified against live `https://auth.mikaki.org/.well-known/openid-configuration`: Mikaki's `jwks_uri` is `https://auth.mikaki.org/jwks` (updated across `wrangler.jsonc` and runbook).

## 2. Live Smoke-Test Results (`https://nihos-preview.mikaki.org`)

```text
HEALTHZ_OK attempt=1 {"ok":true,"service":"nihos-bookshelf-preview"}
SEEDED book_id=kusamakura bytes=446833 content_sha256=7fa2ace7da7de7d83ca55b90a46c77a9d665637085492fefa32240228094576c
SEED_VERIFY_OK origin=https://nihos-preview.mikaki.org books=1
--- DIRECT_LOGIN_404 ---
status=404
--- ACTIVATE ---
HTTP/2 200
content-type: text/html; charset=utf-8
cache-control: no-store
content-security-policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'
referrer-policy: strict-origin
x-content-type-options: nosniff
--- OIDC_LOGIN_REDIRECT ---
HTTP/2 302
location: https://auth.mikaki.org/authorize?client_id=be3f8f98-376a-4352-8dcf-00247191b6b6&redirect_uri=https%3A%2F%2Fnihos-preview.mikaki.org%2Foidc%2Fcallback&response_type=code&scope=openid&...&code_challenge_method=S256
cache-control: no-store
set-cookie: __Host-nihos-oidc-tx=...; Path=/; HttpOnly; SameSite=Lax; Max-Age=300; Secure
--- LIVE_DPOP_DEVICE_START ---
status=200 has_nonce=true
{"verification_uri":"https://nihos-preview.mikaki.org/activate","expires_in":300,"interval":2,"has_user_code":true,"has_dpop_jkt":true}
```

`GET /v1/catalog` returned `kusamakura` with full public-domain rights metadata, Aozora bibliographical attribution, `source_sha256: 30834ec60c6b554cb92efd857355848c369ecea8396e83fbd390bbbe11d42d87`, and `content_sha256: 7fa2ace7da7de7d83ca55b90a46c77a9d665637085492fefa32240228094576c` (`446,833 B`).

## 3. Security & Remaining Verification

- **Public preview notice**: `https://nihos-preview.mikaki.org` is publicly reachable (no Cloudflare Access policy is configured yet). Enable Cloudflare Access before exposing non-public test content, keeping `/oidc/callback`, `/backchannel`, and `/v1/auth/device/*` reachable as required.
- **Not yet exercised end-to-end against live `auth.mikaki.org`**:
  - Interactive browser Passkey login through `https://nihos-preview.mikaki.org/activate` → `/oidc/callback` → `user_code` approval.
  - Live Back-Channel Logout delivery from `auth.mikaki.org` to `https://nihos-preview.mikaki.org/backchannel`.
  - Physical Tab5 Wi-Fi/TLS 1.3 pairing, `草枕` sync, and offline reading against `https://nihos-preview.mikaki.org`.
  - Production deployment (`nihos.mikaki.org`).
