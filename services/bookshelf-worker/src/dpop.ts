import {
  base64UrlDecode,
  computeJwkThumbprint,
  importEs256PublicKey,
  parsePublicEcJwk,
  type PublicEcJwk,
  randomBase64Url,
  sha256Base64Url,
  sha256Hex,
  verifyEs256Jwt,
} from "./crypto";

export type NonceScope = "as" | "rs";

export interface VerifiedDpopProof {
  jkt: string;
  jwk: PublicEcJwk;
  jtiHash: string;
  iat: number;
  retainUntil: number;
  nonce: string | null;
}

export class DpopError extends Error {
  readonly code: "invalid_dpop_proof" | "use_dpop_nonce";
  constructor(code: "invalid_dpop_proof" | "use_dpop_nonce", message: string) {
    super(message);
    this.code = code;
  }
}

interface NonceRow {
  nonce: string;
}

interface ReceiptRow {
  accepted_by: string;
}

function nowSec(): number {
  return Math.floor(Date.now() / 1000);
}

/** Issue or return the active DPoP nonce for the given scope (matches Mikaki dpop.rs). */
export async function currentDpopNonce(db: D1Database, scope: NonceScope): Promise<string> {
  const now = nowSec();
  const candidate = randomBase64Url(32);
  const results = await db.batch([
    db.prepare("DELETE FROM dpop_nonce WHERE accept_until <= ?1").bind(now),
    db
      .prepare(
        "INSERT INTO dpop_nonce(scope, nonce, challenge_until, accept_until) " +
          "SELECT ?1, ?2, ?3, ?4 " +
          "WHERE NOT EXISTS (SELECT 1 FROM dpop_nonce WHERE scope = ?1 AND challenge_until > ?5) " +
          "AND (SELECT count(*) FROM dpop_nonce WHERE scope = ?1) < 4",
      )
      .bind(scope, candidate, now + 60, now + 120, now),
    db
      .prepare(
        "SELECT nonce FROM dpop_nonce WHERE scope = ?1 AND challenge_until > ?2 " +
          "ORDER BY challenge_until DESC, nonce LIMIT 1",
      )
      .bind(scope, now),
  ]);
  const rows = results[2].results as unknown as NonceRow[];
  if (!rows || rows.length === 0) {
    throw new Error("nonce_issue_failed");
  }
  return rows[0].nonce;
}

export function normalizeHtu(rawUrl: string): string {
  const u = new URL(rawUrl);
  u.search = "";
  u.hash = "";
  return u.toString();
}

export async function verifyDpopProof(
  request: Request,
  opts: {
    expectedHtm: string;
    expectedHtu: string;
    expectedAth?: string;
    maxSkewSec?: number;
  },
): Promise<VerifiedDpopProof> {
  const proofJwt = request.headers.get("DPoP");
  if (!proofJwt || proofJwt.length > 4096) {
    throw new DpopError("invalid_dpop_proof", "missing_or_oversized_dpop_header");
  }
  const parts = proofJwt.split(".");
  if (parts.length !== 3) {
    throw new DpopError("invalid_dpop_proof", "malformed_dpop_jwt");
  }
  let headerObj: Record<string, unknown>;
  try {
    headerObj = JSON.parse(new TextDecoder().decode(base64UrlDecode(parts[0]))) as Record<string, unknown>;
  } catch {
    throw new DpopError("invalid_dpop_proof", "invalid_dpop_header_json");
  }
  if (headerObj.typ !== "dpop+jwt" || headerObj.alg !== "ES256") {
    throw new DpopError("invalid_dpop_proof", "invalid_dpop_typ_or_alg");
  }
  let jwk: PublicEcJwk;
  let pubKey: CryptoKey;
  let jkt: string;
  try {
    jwk = parsePublicEcJwk(headerObj.jwk);
    pubKey = await importEs256PublicKey(jwk);
    jkt = await computeJwkThumbprint(jwk);
  } catch {
    throw new DpopError("invalid_dpop_proof", "invalid_dpop_jwk");
  }
  let payload: Record<string, unknown>;
  try {
    ({ payload } = await verifyEs256Jwt(proofJwt, pubKey));
  } catch {
    throw new DpopError("invalid_dpop_proof", "dpop_signature_invalid");
  }

  const htm = payload.htm;
  const htu = payload.htu;
  const jti = payload.jti;
  const iat = payload.iat;
  if (typeof htm !== "string" || htm.toUpperCase() !== opts.expectedHtm.toUpperCase()) {
    throw new DpopError("invalid_dpop_proof", "dpop_htm_mismatch");
  }
  if (typeof htu !== "string" || htu !== opts.expectedHtu) {
    throw new DpopError("invalid_dpop_proof", "dpop_htu_mismatch");
  }
  if (typeof jti !== "string" || jti.length < 8 || jti.length > 128) {
    throw new DpopError("invalid_dpop_proof", "dpop_jti_invalid");
  }
  if (typeof iat !== "number" || !Number.isInteger(iat)) {
    throw new DpopError("invalid_dpop_proof", "dpop_iat_invalid");
  }
  const skew = opts.maxSkewSec ?? 60;
  const now = nowSec();
  if (iat > now + 10 || iat < now - skew) {
    throw new DpopError("invalid_dpop_proof", "dpop_iat_out_of_window");
  }
  if (opts.expectedAth !== undefined) {
    if (typeof payload.ath !== "string" || payload.ath !== opts.expectedAth) {
      throw new DpopError("invalid_dpop_proof", "dpop_ath_mismatch");
    }
  }
  const nonce = typeof payload.nonce === "string" ? payload.nonce : null;
  const jtiHash = await sha256Hex(jti);
  return { jkt, jwk, jtiHash, iat, retainUntil: now + skew + 60, nonce };
}

/**
 * Atomically record a DPoP proof in D1 (single-use per jkt+jti_hash) and
 * optionally enforce an active DPoP-Nonce for the given scope.
 */
export async function acceptDpopProof(
  db: D1Database,
  proof: VerifiedDpopProof,
  operation: string,
  scope: NonceScope,
  requireNonce: boolean,
): Promise<void> {
  const now = nowSec();
  if (requireNonce) {
    if (!proof.nonce) {
      throw new DpopError("use_dpop_nonce", "missing_dpop_nonce");
    }
    const validNonce = await db
      .prepare("SELECT 1 AS ok FROM dpop_nonce WHERE scope = ?1 AND nonce = ?2 AND accept_until > ?3")
      .bind(scope, proof.nonce, now)
      .first<{ ok: number }>();
    if (!validNonce) {
      throw new DpopError("use_dpop_nonce", "stale_or_unknown_dpop_nonce");
    }
  }
  const results = await db.batch([
    db.prepare(
      "DELETE FROM dpop_proof_use WHERE rowid IN " +
        "(SELECT rowid FROM dpop_proof_use WHERE retain_until < ?1 ORDER BY retain_until LIMIT 1000)",
    ).bind(now),
    db
      .prepare(
        "INSERT INTO dpop_proof_use(jkt, jti_hash, accepted_by, retain_until) " +
          "SELECT ?1, ?2, ?3, ?4 WHERE ?5 <= ?6 + 10 AND ?4 >= ?6 " +
          "AND (SELECT count(*) FROM dpop_proof_use) < 10000 " +
          "ON CONFLICT(jkt, jti_hash) DO NOTHING RETURNING accepted_by",
      )
      .bind(proof.jkt, proof.jtiHash, operation, proof.retainUntil, proof.iat, now),
  ]);
  const receipts = results[1].results as unknown as ReceiptRow[];
  if (!receipts || !receipts.some((r) => r.accepted_by === operation)) {
    throw new DpopError("invalid_dpop_proof", "dpop_proof_replayed");
  }
}

export async function expectedAccessTokenHash(token: string): Promise<string> {
  return sha256Base64Url(token);
}
