CREATE TABLE IF NOT EXISTS accounts (
  account_sub TEXT PRIMARY KEY,
  shelf_generation INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS owner_sessions (
  session_id TEXT PRIMARY KEY,
  account_sub TEXT NOT NULL,
  mikaki_sid TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS dpop_nonce (
  scope TEXT NOT NULL,
  nonce TEXT NOT NULL,
  challenge_until INTEGER NOT NULL,
  accept_until INTEGER NOT NULL,
  PRIMARY KEY (scope, nonce)
);

CREATE TABLE IF NOT EXISTS dpop_proof_use (
  jkt TEXT NOT NULL,
  jti_hash TEXT NOT NULL,
  accepted_by TEXT NOT NULL,
  retain_until INTEGER NOT NULL,
  PRIMARY KEY (jkt, jti_hash)
);

CREATE TABLE IF NOT EXISTS device_auth_requests (
  device_code_hash TEXT PRIMARY KEY,
  user_code TEXT UNIQUE NOT NULL,
  dpop_jkt TEXT NOT NULL,
  pub_jwk_json TEXT NOT NULL,
  device_label TEXT NOT NULL,
  status TEXT NOT NULL,
  account_sub TEXT,
  expires_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS device_tokens (
  token_hash TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  account_sub TEXT NOT NULL,
  dpop_jkt TEXT NOT NULL,
  pub_jwk_json TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_device_tokens_account ON device_tokens (account_sub, device_id);

CREATE TABLE IF NOT EXISTS catalog_books (
  book_id TEXT PRIMARY KEY,
  catalog_version INTEGER NOT NULL,
  title TEXT NOT NULL,
  author TEXT NOT NULL,
  rights_json TEXT NOT NULL,
  attribution_json TEXT NOT NULL,
  source_sha256 TEXT NOT NULL,
  content_sha256 TEXT NOT NULL,
  bytes INTEGER NOT NULL,
  r2_key TEXT NOT NULL,
  ingested_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS shelf_items (
  account_sub TEXT NOT NULL,
  book_id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0,
  content_sha256 TEXT NOT NULL,
  bytes INTEGER NOT NULL,
  r2_key TEXT NOT NULL,
  reading_cursor_json TEXT NOT NULL DEFAULT '{}',
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (account_sub, book_id)
);

CREATE TABLE IF NOT EXISTS idempotency_keys (
  account_sub TEXT NOT NULL,
  key_hash TEXT NOT NULL,
  method TEXT NOT NULL,
  path TEXT NOT NULL,
  response_status INTEGER NOT NULL,
  response_body TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (account_sub, key_hash)
);

CREATE TABLE IF NOT EXISTS pending_r2_deletes (
  r2_key TEXT PRIMARY KEY,
  created_at INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0
);
