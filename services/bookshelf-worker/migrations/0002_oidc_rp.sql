CREATE TABLE IF NOT EXISTS oidc_transactions (
  state_hash TEXT PRIMARY KEY,
  browser_bind_hash TEXT NOT NULL,
  nonce TEXT NOT NULL,
  code_verifier TEXT NOT NULL,
  return_to TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  consumed INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);

ALTER TABLE owner_sessions ADD COLUMN lease_until INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS revoked_logout_jti (
  jti_hash TEXT PRIMARY KEY,
  retain_until INTEGER NOT NULL
);
