import {
  errorResponse,
  importEs256PublicKey,
  jsonResponse,
  parsePublicEcJwk,
  randomBase64Url,
  randomUserCode,
  readBoundedJson,
  sha256Hex,
  verifyEs256Jwt,
} from "./crypto";
import {
  acceptDpopProof,
  currentDpopNonce,
  DpopError,
  expectedAccessTokenHash,
  normalizeHtu,
  verifyDpopProof,
} from "./dpop";

export interface AuthenticatedDevice {
  deviceId: string;
  accountSub: string;
  dpopJkt: string;
  tokenHash: string;
}

export interface AuthenticatedOwner {
  sessionId: string;
  accountSub: string;
  mikakiSid: string;
}

interface JwksPayload {
  keys: Array<Record<string, unknown>>;
}

interface SessionCheckPayload {
  active?: boolean;
  sub?: string;
  expires_at?: number;
}

interface OwnerSessionRow {
  session_id: string;
  account_sub: string;
  mikaki_sid: string;
  expires_at: number;
  revoked: number;
}

interface DeviceAuthRow {
  device_code_hash: string;
  user_code: string;
  dpop_jkt: string;
  pub_jwk_json: string;
  device_label: string;
  status: string;
  account_sub: string | null;
  expires_at: number;
}

interface DeviceTokenRow {
  token_hash: string;
  device_id: string;
  account_sub: string;
  dpop_jkt: string;
  expires_at: number;
  revoked: number;
}

function nowSec(): number {
  return Math.floor(Date.now() / 1000);
}

function parseBearerToken(request: Request): string | null {
  const auth = request.headers.get("Authorization");
  if (!auth || !auth.startsWith("Bearer ")) return null;
  const token = auth.slice(7).trim();
  return token.length >= 16 && token.length <= 256 ? token : null;
}

function parseDpopToken(request: Request): string | null {
  const auth = request.headers.get("Authorization");
  if (!auth || !auth.startsWith("DPoP ")) return null;
  const token = auth.slice(5).trim();
  return token.length >= 16 && token.length <= 256 ? token : null;
}

function parseSessionCookie(request: Request): string | null {
  const cookie = request.headers.get("Cookie");
  if (!cookie) return null;
  for (const part of cookie.split(";")) {
    const [k, ...rest] = part.trim().split("=");
    if (k === "__Host-nihos-session") {
      const val = rest.join("=").trim();
      return val.length >= 16 && val.length <= 256 ? val : null;
    }
  }
  return null;
}

export function resolveExpectedHtu(request: Request, publicOrigin: string): string {
  const reqUrl = new URL(request.url);
  if (reqUrl.hostname === "127.0.0.1" || reqUrl.hostname === "localhost") {
    return normalizeHtu(request.url);
  }
  const base = new URL(publicOrigin);
  base.pathname = reqUrl.pathname;
  base.search = "";
  base.hash = "";
  return base.toString();
}

export async function dpopChallengeResponse(db: D1Database, scope: "as" | "rs", err: DpopError): Promise<Response> {
  const nonce = await currentDpopNonce(db, scope);
  return errorResponse(err.code, 401, err.message, {
    "DPoP-Nonce": nonce,
    "WWW-Authenticate": `DPoP error="${err.code}"`,
  });
}

async function fetchMikakiSessionCheck(
  env: Env,
  sid: string,
): Promise<SessionCheckPayload> {
  const res = await fetch(env.MIKAKI_SESSION_CHECK_URI, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ client_id: env.MIKAKI_CLIENT_ID, sid }),
  });
  if (!res.ok) {
    throw new Error("session_check_unavailable");
  }
  return (await res.json()) as SessionCheckPayload;
}

/** POST /v1/auth/owner/login — Verify Mikaki OIDC ID Token + /session/check. */
export async function handleOwnerLogin(request: Request, env: Env): Promise<Response> {
  let body: Record<string, unknown>;
  try {
    body = await readBoundedJson(request, 16 * 1024);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_json_body");
  }
  const idToken = body.id_token;
  const expectedNonce = body.expected_nonce;
  if (typeof idToken !== "string" || idToken.length > 8192) {
    return errorResponse("invalid_request", 400, "missing_id_token");
  }
  if (expectedNonce !== undefined && typeof expectedNonce !== "string") {
    return errorResponse("invalid_request", 400, "invalid_expected_nonce");
  }

  let jwksRes: Response;
  try {
    jwksRes = await fetch(env.MIKAKI_JWKS_URI);
  } catch {
    return errorResponse("idp_unavailable", 503, "jwks_fetch_failed");
  }
  if (!jwksRes.ok) {
    return errorResponse("idp_unavailable", 503, "jwks_http_error");
  }
  const jwks = (await jwksRes.json()) as JwksPayload;
  if (!Array.isArray(jwks.keys) || jwks.keys.length === 0) {
    return errorResponse("idp_unavailable", 503, "empty_jwks");
  }

  const parts = idToken.split(".");
  if (parts.length !== 3) {
    return errorResponse("invalid_id_token", 401, "malformed_jwt");
  }
  let kid: string | undefined;
  try {
    const hdrJson = JSON.parse(atob(parts[0].replace(/-/g, "+").replace(/_/g, "/"))) as Record<string, unknown>;
    kid = typeof hdrJson.kid === "string" ? hdrJson.kid : undefined;
  } catch {
    return errorResponse("invalid_id_token", 401, "invalid_header");
  }

  const candidateKey = jwks.keys.find((k) => (kid ? k.kid === kid : true)) ?? jwks.keys[0];
  let payload: Record<string, unknown>;
  try {
    const jwk = parsePublicEcJwk(candidateKey);
    const cryptoKey = await importEs256PublicKey(jwk);
    ({ payload } = await verifyEs256Jwt(idToken, cryptoKey));
  } catch {
    return errorResponse("invalid_id_token", 401, "signature_verification_failed");
  }

  const now = nowSec();
  if (payload.iss !== env.MIKAKI_ISSUER) {
    return errorResponse("invalid_id_token", 401, "issuer_mismatch");
  }
  const aud = payload.aud;
  const audMatches =
    aud === env.MIKAKI_CLIENT_ID || (Array.isArray(aud) && aud.includes(env.MIKAKI_CLIENT_ID));
  if (!audMatches) {
    return errorResponse("invalid_id_token", 401, "audience_mismatch");
  }
  if (typeof payload.exp !== "number" || payload.exp <= now) {
    return errorResponse("invalid_id_token", 401, "token_expired");
  }
  if (typeof payload.iat !== "number" || payload.iat > now + 30) {
    return errorResponse("invalid_id_token", 401, "token_iat_invalid");
  }
  if (expectedNonce !== undefined && payload.nonce !== expectedNonce) {
    return errorResponse("invalid_id_token", 401, "nonce_mismatch");
  }
  if (typeof payload.sub !== "string" || payload.sub.length < 1 || payload.sub.length > 256) {
    return errorResponse("invalid_id_token", 401, "missing_sub");
  }
  if (typeof payload.sid !== "string" || payload.sid.length < 1 || payload.sid.length > 256) {
    return errorResponse("invalid_id_token", 401, "missing_sid");
  }

  let check: SessionCheckPayload;
  try {
    check = await fetchMikakiSessionCheck(env, payload.sid);
  } catch {
    return errorResponse("idp_unavailable", 503, "session_check_failed");
  }
  if (check.active !== true || check.sub !== payload.sub) {
    return errorResponse("session_inactive", 401, "mikaki_session_not_active");
  }
  const expiresAt = Math.min(payload.exp, check.expires_at ?? now + 3600, now + 3600);
  const sessionToken = randomBase64Url(32);
  const sessionHash = await sha256Hex(sessionToken);

  await env.DB.batch([
    env.DB.prepare(
      "INSERT INTO accounts(account_sub, shelf_generation, updated_at) VALUES (?1, 0, ?2) " +
        "ON CONFLICT(account_sub) DO NOTHING",
    ).bind(payload.sub, now),
    env.DB.prepare(
      "INSERT INTO owner_sessions(session_id, account_sub, mikaki_sid, expires_at, revoked) " +
        "VALUES (?1, ?2, ?3, ?4, 0)",
    ).bind(sessionHash, payload.sub, payload.sid, expiresAt),
  ]);

  const headers = new Headers();
  if (new URL(request.url).protocol === "https:") {
    headers.set(
      "Set-Cookie",
      `__Host-nihos-session=${sessionToken}; Path=/; Secure; HttpOnly; SameSite=Lax`,
    );
  }
  return jsonResponse(
    {
      session_token: sessionToken,
      account_sub: payload.sub,
      expires_at: expiresAt,
    },
    200,
    headers,
  );
}

export async function authenticateOwner(request: Request, env: Env): Promise<AuthenticatedOwner | Response> {
  const token = parseBearerToken(request) ?? parseSessionCookie(request);
  if (!token) {
    return errorResponse("unauthorized", 401, "missing_owner_session");
  }
  const sessionHash = await sha256Hex(token);
  const row = await env.DB.prepare(
    "SELECT session_id, account_sub, mikaki_sid, expires_at, revoked FROM owner_sessions WHERE session_id = ?1",
  )
    .bind(sessionHash)
    .first<OwnerSessionRow>();
  if (!row || row.revoked !== 0 || row.expires_at <= nowSec()) {
    return errorResponse("unauthorized", 401, "invalid_or_expired_owner_session");
  }
  try {
    const check = await fetchMikakiSessionCheck(env, row.mikaki_sid);
    if (check.active !== true || check.sub !== row.account_sub) {
      await env.DB.prepare("UPDATE owner_sessions SET revoked = 1 WHERE session_id = ?1")
        .bind(sessionHash)
        .run();
      return errorResponse("unauthorized", 401, "parent_mikaki_session_revoked");
    }
  } catch {
    return errorResponse("idp_unavailable", 503, "session_check_failed");
  }
  return {
    sessionId: row.session_id,
    accountSub: row.account_sub,
    mikakiSid: row.mikaki_sid,
  };
}

/** POST /v1/auth/device/start — Begin RFC 8628-style device authorization bound to DPoP JWK. */
export async function handleDeviceStart(request: Request, env: Env): Promise<Response> {
  let body: Record<string, unknown> = {};
  try {
    body = await readBoundedJson(request, 4096);
  } catch {
    body = {};
  }
  const label =
    typeof body.device_label === "string" && body.device_label.length > 0 && body.device_label.length <= 64
      ? body.device_label
      : "nihos-tab5";

  const expectedHtu = resolveExpectedHtu(request, env.BOOKS_PUBLIC_ORIGIN);
  let proof;
  try {
    proof = await verifyDpopProof(request, { expectedHtm: "POST", expectedHtu });
    await acceptDpopProof(env.DB, proof, "device_start", "as", false);
  } catch (err) {
    if (err instanceof DpopError) {
      return dpopChallengeResponse(env.DB, "as", err);
    }
    return errorResponse("server_error", 500);
  }

  const deviceCode = randomBase64Url(32);
  const deviceCodeHash = await sha256Hex(deviceCode);
  const userCode = randomUserCode();
  const now = nowSec();
  const expiresIn = 300;
  const nonce = await currentDpopNonce(env.DB, "as");

  await env.DB.prepare(
    "INSERT INTO device_auth_requests(device_code_hash, user_code, dpop_jkt, pub_jwk_json, device_label, status, account_sub, expires_at, created_at) " +
      "VALUES (?1, ?2, ?3, ?4, ?5, 'pending', NULL, ?6, ?7)",
  )
    .bind(
      deviceCodeHash,
      userCode,
      proof.jkt,
      JSON.stringify(proof.jwk),
      label,
      now + expiresIn,
      now,
    )
    .run();

  return jsonResponse(
    {
      device_code: deviceCode,
      user_code: userCode,
      verification_uri: `${env.BOOKS_PUBLIC_ORIGIN}/activate`,
      expires_in: expiresIn,
      interval: 2,
      dpop_jkt: proof.jkt,
    },
    200,
    { "DPoP-Nonce": nonce },
  );
}

/** POST /v1/auth/device/approve — Mikaki-authenticated owner approves user_code. */
export async function handleDeviceApprove(request: Request, env: Env): Promise<Response> {
  const owner = await authenticateOwner(request, env);
  if (owner instanceof Response) return owner;

  let body: Record<string, unknown>;
  try {
    body = await readBoundedJson(request, 2048);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_json_body");
  }
  const userCode = body.user_code;
  if (typeof userCode !== "string" || userCode.length < 4 || userCode.length > 32) {
    return errorResponse("invalid_request", 400, "invalid_user_code");
  }
  const now = nowSec();
  const res = await env.DB.prepare(
    "UPDATE device_auth_requests SET status = 'approved', account_sub = ?1 " +
      "WHERE user_code = ?2 AND status = 'pending' AND expires_at > ?3",
  )
    .bind(owner.accountSub, userCode, now)
    .run();
  if ((res.meta.changes ?? 0) === 0) {
    return errorResponse("not_found", 404, "unknown_or_expired_user_code");
  }
  return jsonResponse({ approved: true, user_code: userCode, account_sub: owner.accountSub });
}

/** POST /v1/auth/device/token — Exchange approved device_code for a DPoP-bound access token. */
export async function handleDeviceToken(request: Request, env: Env): Promise<Response> {
  const expectedHtu = resolveExpectedHtu(request, env.BOOKS_PUBLIC_ORIGIN);
  let proof;
  try {
    proof = await verifyDpopProof(request, { expectedHtm: "POST", expectedHtu });
    await acceptDpopProof(env.DB, proof, "device_token", "as", true);
  } catch (err) {
    if (err instanceof DpopError) {
      return dpopChallengeResponse(env.DB, "as", err);
    }
    return errorResponse("server_error", 500);
  }

  let body: Record<string, unknown>;
  try {
    body = await readBoundedJson(request, 2048);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_json_body");
  }
  const deviceCode = body.device_code;
  if (typeof deviceCode !== "string" || deviceCode.length < 16 || deviceCode.length > 256) {
    return errorResponse("invalid_request", 400, "invalid_device_code");
  }

  const codeHash = await sha256Hex(deviceCode);
  const reqRow = await env.DB.prepare(
    "SELECT device_code_hash, user_code, dpop_jkt, pub_jwk_json, device_label, status, account_sub, expires_at " +
      "FROM device_auth_requests WHERE device_code_hash = ?1",
  )
    .bind(codeHash)
    .first<DeviceAuthRow>();
  if (!reqRow) {
    return errorResponse("invalid_grant", 400, "unknown_device_code");
  }
  if (reqRow.dpop_jkt !== proof.jkt) {
    return errorResponse("invalid_dpop_proof", 401, "dpop_key_mismatch");
  }
  const now = nowSec();
  if (reqRow.expires_at <= now) {
    return errorResponse("expired_token", 400, "device_code_expired");
  }
  if (reqRow.status === "pending") {
    return errorResponse("authorization_pending", 400);
  }
  if (reqRow.status !== "approved" || !reqRow.account_sub) {
    return errorResponse("invalid_grant", 400, "device_code_already_consumed");
  }

  const accessToken = randomBase64Url(32);
  const tokenHash = await sha256Hex(accessToken);
  const deviceId = `dev_${randomBase64Url(12)}`;
  const expiresIn = 3600;

  const consumeRes = await env.DB.prepare(
    "UPDATE device_auth_requests SET status = 'consumed' " +
      "WHERE device_code_hash = ?1 AND status = 'approved' AND dpop_jkt = ?2 AND expires_at > ?3",
  )
    .bind(codeHash, proof.jkt, now)
    .run();
  if ((consumeRes.meta.changes ?? 0) === 0) {
    return errorResponse("invalid_grant", 400, "device_code_already_consumed");
  }

  await env.DB.batch([
    env.DB.prepare(
      "INSERT INTO accounts(account_sub, shelf_generation, updated_at) VALUES (?1, 0, ?2) " +
        "ON CONFLICT(account_sub) DO NOTHING",
    ).bind(reqRow.account_sub, now),
    env.DB.prepare(
      "INSERT INTO device_tokens(token_hash, device_id, account_sub, dpop_jkt, pub_jwk_json, expires_at, revoked, created_at) " +
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7)",
    ).bind(tokenHash, deviceId, reqRow.account_sub, proof.jkt, reqRow.pub_jwk_json, now + expiresIn, now),
  ]);

  const nextNonce = await currentDpopNonce(env.DB, "rs");
  return jsonResponse(
    {
      access_token: accessToken,
      token_type: "DPoP",
      device_id: deviceId,
      account_sub: reqRow.account_sub,
      expires_in: expiresIn,
    },
    200,
    { "DPoP-Nonce": nextNonce },
  );
}

/** Verify DPoP-bound access token and nonce for bookshelf RS endpoints. */
export async function authenticateDevice(
  request: Request,
  env: Env,
  operation: string,
): Promise<{ device: AuthenticatedDevice; nextNonce: string } | Response> {
  const token = parseDpopToken(request);
  if (!token) {
    const nonce = await currentDpopNonce(env.DB, "rs");
    return errorResponse("invalid_token", 401, "missing_dpop_access_token", {
      "DPoP-Nonce": nonce,
      "WWW-Authenticate": 'DPoP error="invalid_token"',
    });
  }
  const expectedHtu = resolveExpectedHtu(request, env.BOOKS_PUBLIC_ORIGIN);
  const expectedAth = await expectedAccessTokenHash(token);
  let proof;
  try {
    proof = await verifyDpopProof(request, {
      expectedHtm: request.method,
      expectedHtu,
      expectedAth,
    });
    await acceptDpopProof(env.DB, proof, operation, "rs", true);
  } catch (err) {
    if (err instanceof DpopError) {
      return dpopChallengeResponse(env.DB, "rs", err);
    }
    return errorResponse("server_error", 500);
  }

  const tokenHash = await sha256Hex(token);
  const row = await env.DB.prepare(
    "SELECT token_hash, device_id, account_sub, dpop_jkt, expires_at, revoked FROM device_tokens WHERE token_hash = ?1",
  )
    .bind(tokenHash)
    .first<DeviceTokenRow>();
  if (!row || row.revoked !== 0 || row.expires_at <= nowSec()) {
    return errorResponse("device_revoked", 401, "token_revoked_or_expired", {
      "WWW-Authenticate": 'DPoP error="invalid_token"',
    });
  }
  if (row.dpop_jkt !== proof.jkt) {
    return errorResponse("invalid_dpop_proof", 401, "dpop_binding_mismatch", {
      "WWW-Authenticate": 'DPoP error="invalid_dpop_proof"',
    });
  }
  const nextNonce = await currentDpopNonce(env.DB, "rs");
  return {
    device: {
      deviceId: row.device_id,
      accountSub: row.account_sub,
      dpopJkt: row.dpop_jkt,
      tokenHash: row.token_hash,
    },
    nextNonce,
  };
}

/** POST /v1/devices/:deviceId/revoke — Owner revokes own device (cross-account returns 404). */
export async function handleDeviceRevoke(
  request: Request,
  env: Env,
  deviceId: string,
): Promise<Response> {
  const owner = await authenticateOwner(request, env);
  if (owner instanceof Response) return owner;

  if (!/^dev_[A-Za-z0-9\-_]{8,64}$/.test(deviceId)) {
    return errorResponse("not_found", 404);
  }
  const res = await env.DB.prepare(
    "UPDATE device_tokens SET revoked = 1 WHERE device_id = ?1 AND account_sub = ?2",
  )
    .bind(deviceId, owner.accountSub)
    .run();
  if ((res.meta.changes ?? 0) === 0) {
    return errorResponse("not_found", 404, "device_not_found");
  }
  return jsonResponse({ revoked: true, device_id: deviceId });
}
