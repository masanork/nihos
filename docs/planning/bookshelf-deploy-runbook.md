# nihos Bookshelf Worker Deployment Runbook

This runbook documents the exact operator steps to provision and deploy `services/bookshelf-worker/` to **preview** (`https://preview.nihos.mikaki.org`) and **production** (`https://nihos.mikaki.org`). **Nothing in this runbook runs automatically; execute each remote step deliberately after reviewing the target account and environment.**

> **Security notice**: Worker preview URLs (`*.workers.dev` or custom preview domains) are publicly reachable unless protected by Cloudflare Access or similar controls. Never commit `mikaki-rp-private.jwk.json`, `.dev.vars`, or `ADMIN_INGEST_TOKEN`.

## 0. Prerequisites

- Cloudflare account: `4b749427a0c80c547e726a42aff4b6fc` (verify with `wrangler whoami`).
- Access to Mikaki operator CLI (`~/repo/mikaki/scripts/client-admin.ts`) and `crates/worker/wrangler.production.jsonc` for RP registration.
- Note: `preview` and `production` environments in [wrangler.jsonc](../../services/bookshelf-worker/wrangler.jsonc) use **separate** D1 databases, R2 buckets, Mikaki client UUIDs, and ES256 RP keys.

## 1. Create Isolated D1 Databases & R2 Buckets

Run once per environment:

```sh
cd services/bookshelf-worker

# Preview
wrangler d1 create nihos-bookshelf-preview-db
wrangler r2 bucket create nihos-bookshelf-preview-r2

# Production (only when ready)
wrangler d1 create nihos-bookshelf-db
wrangler r2 bucket create nihos-bookshelf-r2
```

Copy the returned D1 `database_id` values into `env.preview.d1_databases[0].database_id` and `env.production.d1_databases[0].database_id` in `services/bookshelf-worker/wrangler.jsonc`.

## 2. Generate ES256 RP Keys (Outside Repo)

```sh
# Preview keypair (mode 0600 private JWK, public-only registration JSON)
npm run keygen -- \
  --out-dir ~/.config/nihos-bookshelf/preview \
  --sector preview.nihos.mikaki.org \
  --kid nihos-preview-20270102

# Production keypair (separate UUIDv4 and key!)
npm run keygen -- \
  --out-dir ~/.config/nihos-bookshelf/production \
  --sector nihos.mikaki.org \
  --kid nihos-prod-20270102
```

Copy each generated `client_id` and `kid` into `MIKAKI_CLIENT_ID` and `MIKAKI_RP_KEY_ID` inside the matching `env.<name>.vars` block of `wrangler.jsonc`.

## 3. Register RP Client with Mikaki (`auth.mikaki.org`)

From `~/repo/mikaki/`, validate first (`--apply no`), then apply (`--apply yes`):

```sh
# Preview RP registration
node scripts/client-admin.ts \
  --config crates/worker/wrangler.production.jsonc --remote yes \
  --action register \
  --input ~/.config/nihos-bookshelf/preview/mikaki-rp-public.json \
  --actor operator --reason 'register nihos bookshelf preview RP' \
  --apply no

# Repeat with --apply yes after reviewing validation output.
# Register Back-Channel Logout endpoint separately:
printf '{"backchannel_logout_uri":"https://preview.nihos.mikaki.org/backchannel"}\n' > /tmp/bcl.json
node scripts/client-admin.ts \
  --config crates/worker/wrangler.production.jsonc --remote yes \
  --action set-backchannel-logout \
  --client <PREVIEW_CLIENT_ID> \
  --input /tmp/bcl.json \
  --actor operator --reason 'enable backchannel logout for nihos preview' \
  --apply yes
rm -f /tmp/bcl.json
```

Repeat with the production key JSON and `https://nihos.mikaki.org/backchannel` for production.

## 4. Apply D1 Migrations (Remote)

```sh
cd services/bookshelf-worker
wrangler d1 migrations apply DB --env preview --remote
# Production (when ready):
wrangler d1 migrations apply DB --env production --remote
```

## 5. Set Worker Secrets

Keep secret values out of shell arguments (`wrangler secret put` reads from stdin):

```sh
cd services/bookshelf-worker

# Preview
wrangler secret put MIKAKI_RP_PRIVATE_JWK --env preview < ~/.config/nihos-bookshelf/preview/mikaki-rp-private.jwk.json
openssl rand -hex 32 | wrangler secret put ADMIN_INGEST_TOKEN --env preview

# Production (use a distinct ADMIN_INGEST_TOKEN)
wrangler secret put MIKAKI_RP_PRIVATE_JWK --env production < ~/.config/nihos-bookshelf/production/mikaki-rp-private.jwk.json
openssl rand -hex 32 | wrangler secret put ADMIN_INGEST_TOKEN --env production
```

Note: `wrangler secret put` creates and deploys a new Worker version immediately.

## 6. Deploy & Bind Custom Domain

```sh
cd services/bookshelf-worker
npm run types
npm run typecheck
npm run dry-run:preview
wrangler deploy --env preview
```

Bind custom domains in Cloudflare Dashboard / Wrangler routes:
- `preview.nihos.mikaki.org` → `nihos-bookshelf-preview`
- `nihos.mikaki.org` → `nihos-bookshelf`

Consider placing Cloudflare Access in front of `preview.nihos.mikaki.org` during qualification while keeping `/oidc/callback`, `/backchannel`, and `/v1/auth/device/*` reachable as required.

## 7. Seed Pinned Aozora Catalog (`草枕`)

```sh
cd services/bookshelf-worker
read -rs ADMIN_INGEST_TOKEN && export ADMIN_INGEST_TOKEN
npm run seed -- --origin https://preview.nihos.mikaki.org
unset ADMIN_INGEST_TOKEN
```

## 8. Post-Deploy Smoke Checks

1. `curl -fsS https://preview.nihos.mikaki.org/healthz` → `{"ok":true,"service":"nihos-bookshelf-preview"}`.
2. `curl -fsS https://preview.nihos.mikaki.org/v1/catalog` → contains `kusamakura` with `content_sha256: 7fa2ace7da7de7d83ca55b90a46c77a9d665637085492fefa32240228094576c`.
3. `POST /v1/auth/owner/login` returns `404` (`ALLOW_DIRECT_ID_TOKEN_LOGIN = "0"`).
4. Open `https://preview.nihos.mikaki.org/activate` in a browser, complete Mikaki Passkey OIDC login, verify `/oidc/callback` redirects back to `/activate`, approve a test device `user_code`, and verify Tab5 / Zig client DPoP pairing and `草枕` sync.
5. Verify Back-Channel Logout delivery from Mikaki revokes the active owner session on `/activate`.

## 9. Rollback Limitations

- Rolling back Worker code with `wrangler rollback` does **not** roll back D1 schema migrations, D1 data (`shelf_items`, `device_tokens`, `revoked_logout_jti`), or R2 objects.
- To disable a compromised RP immediately without redeploying the Worker, run `client-admin.ts --action disable --client <CLIENT_ID> --apply yes` on Mikaki and rotate `MIKAKI_RP_PRIVATE_JWK` using overlapping keys (`add-key` → deploy → `retire-key`).
