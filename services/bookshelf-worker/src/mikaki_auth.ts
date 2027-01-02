import {
  base64UrlDecode,
  errorResponse,
  htmlEscape,
  importEs256PrivateKey,
  importEs256PublicKey,
  jsonResponse,
  parsePublicEcJwk,
  randomBase64Url,
  randomUserCode,
  readBoundedBytes,
  readBoundedJson,
  sha256Base64Url,
  sha256Hex,
  signEs256Jwt,
  timingSafeEqualStr,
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

const JWT_BEARER_ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";
const BACKCHANNEL_LOGOUT_EVENT = "http://schemas.openid.net/event/backchannel-logout";
const ACTIVATE_CSP = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'";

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
  lease_ttl?: number;
}

interface TokenEndpointPayload {
  id_token?: string;
  error?: string;
}

interface OwnerSessionRow {
  session_id: string;
  account_sub: string;
  mikaki_sid: string;
  expires_at: number;
  lease_until: number;
  revoked: number;
}

interface OidcTxRow {
  nonce: string;
  code_verifier: string;
  return_to: string;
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

function isLocalHttp(request: Request): boolean {
  const u = new URL(request.url);
  return u.protocol === "http:" && (u.hostname === "127.0.0.1" || u.hostname === "localhost");
}

function sessionCookieName(request: Request): string {
  return isLocalHttp(request) ? "nihos-session" : "__Host-nihos-session";
}

function txCookieName(request: Request): string {
  return isLocalHttp(request) ? "nihos-oidc-tx" : "__Host-nihos-oidc-tx";
}

function buildCookieHeader(request: Request, name: string, value: string, maxAgeSec: number): string {
  const secure = isLocalHttp(request) ? "" : "; Secure";
  return `${name}=${value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${maxAgeSec}${secure}`;
}

function parseCookie(request: Request, targetName: string): string | null {
  const cookie = request.headers.get("Cookie");
  if (!cookie) return null;
  for (const part of cookie.split(";")) {
    const [k, ...rest] = part.trim().split("=");
    if (k === targetName) {
      const val = rest.join("=").trim();
      return val.length >= 16 && val.length <= 256 ? val : null;
    }
  }
  return null;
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

function sanitizeReturnTo(raw: string | null): string {
  if (!raw || raw.length === 0 || raw.length > 256) return "/activate";
  if (!raw.startsWith("/") || raw.startsWith("//") || raw.includes("\\")) return "/activate";
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return "/activate";
  }
  return raw;
}

function resolveRedirectUri(request: Request, env: Env): string {
  const reqUrl = new URL(request.url);
  if (reqUrl.hostname === "127.0.0.1" || reqUrl.hostname === "localhost") {
    return `${reqUrl.origin}/oidc/callback`;
  }
  const base = new URL(env.BOOKS_PUBLIC_ORIGIN);
  return `${base.origin}/oidc/callback`;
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

export async function dpopChallengeResponse(
  db: D1Database,
  scope: "as" | "rs",
  err: DpopError,
): Promise<Response> {
  const nonce = await currentDpopNonce(db, scope);
  return errorResponse(err.code, 401, err.message, {
    "DPoP-Nonce": nonce,
    "WWW-Authenticate": `DPoP error="${err.code}"`,
  });
}

async function buildClientAssertion(env: Env, audience: string): Promise<string> {
  if (!env.MIKAKI_RP_PRIVATE_JWK) {
    throw new Error("rp_private_key_missing");
  }
  const privateKey = await importEs256PrivateKey(env.MIKAKI_RP_PRIVATE_JWK);
  const now = nowSec();
  return signEs256Jwt(
    { alg: "ES256", typ: "JWT", kid: env.MIKAKI_RP_KEY_ID },
    {
      iss: env.MIKAKI_CLIENT_ID,
      sub: env.MIKAKI_CLIENT_ID,
      aud: audience,
      jti: randomBase64Url(24),
      iat: now,
      exp: now + 60,
    },
    privateKey,
  );
}

async function verifyJwtWithJwks(jwt: string, env: Env): Promise<Record<string, unknown>> {
  let jwksRes: Response;
  try {
    jwksRes = await fetch(env.MIKAKI_JWKS_URI);
  } catch {
    throw new Error("jwks_fetch_failed");
  }
  if (!jwksRes.ok) {
    throw new Error("jwks_http_error");
  }
  const jwks = (await jwksRes.json()) as JwksPayload;
  if (!Array.isArray(jwks.keys) || jwks.keys.length === 0) {
    throw new Error("empty_jwks");
  }
  const parts = jwt.split(".");
  if (parts.length !== 3) {
    throw new Error("malformed_jwt");
  }
  let kid: string | undefined;
  try {
    const hdrJson = JSON.parse(new TextDecoder().decode(base64UrlDecode(parts[0]))) as Record<
      string,
      unknown
    >;
    kid = typeof hdrJson.kid === "string" ? hdrJson.kid : undefined;
  } catch {
    throw new Error("invalid_header");
  }
  const candidateKey = jwks.keys.find((k) => (kid ? k.kid === kid : true)) ?? jwks.keys[0];
  const jwk = parsePublicEcJwk(candidateKey);
  const cryptoKey = await importEs256PublicKey(jwk);
  const { payload } = await verifyEs256Jwt(jwt, cryptoKey);
  return payload;
}

async function fetchMikakiSessionCheck(
  env: Env,
  sid: string,
): Promise<{ check: SessionCheckPayload; startedAt: number }> {
  const startedAt = nowSec();
  const payload: Record<string, string> = {
    client_id: env.MIKAKI_CLIENT_ID,
    sid,
  };
  if (env.MIKAKI_RP_PRIVATE_JWK) {
    payload.client_assertion_type = JWT_BEARER_ASSERTION_TYPE;
    payload.client_assertion = await buildClientAssertion(env, env.MIKAKI_SESSION_CHECK_URI);
  } else if (env.ALLOW_DIRECT_ID_TOKEN_LOGIN !== "1") {
    throw new Error("rp_private_key_missing");
  }
  const res = await fetch(env.MIKAKI_SESSION_CHECK_URI, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  if (!res.ok) {
    throw new Error("session_check_unavailable");
  }
  return { check: (await res.json()) as SessionCheckPayload, startedAt };
}

function validateIdTokenClaims(
  payload: Record<string, unknown>,
  env: Env,
  expectedNonce: string | undefined,
): { sub: string; sid: string; exp: number } | null {
  const now = nowSec();
  if (payload.iss !== env.MIKAKI_ISSUER) return null;
  const aud = payload.aud;
  const audMatches =
    aud === env.MIKAKI_CLIENT_ID || (Array.isArray(aud) && aud.includes(env.MIKAKI_CLIENT_ID));
  if (!audMatches) return null;
  if (typeof payload.exp !== "number" || payload.exp <= now) return null;
  if (typeof payload.iat !== "number" || payload.iat > now + 30) return null;
  if (expectedNonce !== undefined && payload.nonce !== expectedNonce) return null;
  if (typeof payload.sub !== "string" || payload.sub.length < 1 || payload.sub.length > 256) {
    return null;
  }
  if (typeof payload.sid !== "string" || payload.sid.length < 1 || payload.sid.length > 256) {
    return null;
  }
  return { sub: payload.sub, sid: payload.sid, exp: payload.exp };
}

async function createOwnerSession(
  env: Env,
  sub: string,
  sid: string,
  idTokenExp: number,
  check: SessionCheckPayload,
  checkStartedAt: number,
): Promise<{ sessionToken: string; expiresAt: number; leaseUntil: number }> {
  const now = nowSec();
  const expiresAt = Math.min(idTokenExp, check.expires_at ?? now + 3600, now + 3600);
  const leaseTtl =
    typeof check.lease_ttl === "number" && Number.isFinite(check.lease_ttl) && check.lease_ttl > 0
      ? Math.min(Math.floor(check.lease_ttl), 3600)
      : 300;
  const leaseUntil = Math.min(checkStartedAt + leaseTtl, expiresAt);
  const sessionToken = randomBase64Url(32);
  const sessionHash = await sha256Hex(sessionToken);

  await env.DB.batch([
    env.DB.prepare(
      "INSERT INTO accounts(account_sub, shelf_generation, updated_at) VALUES (?1, 0, ?2) " +
        "ON CONFLICT(account_sub) DO NOTHING",
    ).bind(sub, now),
    env.DB.prepare(
      "INSERT INTO owner_sessions(session_id, account_sub, mikaki_sid, expires_at, lease_until, revoked) " +
        "VALUES (?1, ?2, ?3, ?4, ?5, 0)",
    ).bind(sessionHash, sub, sid, expiresAt, leaseUntil),
  ]);
  return { sessionToken, expiresAt, leaseUntil };
}

/** GET /v1/auth/oidc/login — Start Mikaki OIDC Authorization Code + PKCE S256 login. */
export async function handleOidcLogin(request: Request, env: Env): Promise<Response> {
  if (!env.MIKAKI_RP_PRIVATE_JWK) {
    return errorResponse("oidc_not_configured", 503, "rp_private_key_missing");
  }
  const url = new URL(request.url);
  const returnTo = sanitizeReturnTo(url.searchParams.get("return_to"));
  const state = randomBase64Url(32);
  const nonce = randomBase64Url(32);
  const codeVerifier = randomBase64Url(32);
  const browserBind = randomBase64Url(32);
  const codeChallenge = await sha256Base64Url(codeVerifier);
  const stateHash = await sha256Hex(state);
  const browserBindHash = await sha256Hex(browserBind);
  const now = nowSec();

  await env.DB.batch([
    env.DB.prepare("DELETE FROM oidc_transactions WHERE expires_at <= ?1 OR consumed = 1").bind(now),
    env.DB.prepare(
      "INSERT INTO oidc_transactions(state_hash, browser_bind_hash, nonce, code_verifier, return_to, expires_at, consumed, created_at) " +
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7)",
    ).bind(stateHash, browserBindHash, nonce, codeVerifier, returnTo, now + 300, now),
  ]);

  const authUrl = new URL(env.MIKAKI_AUTHORIZATION_URI);
  authUrl.searchParams.set("client_id", env.MIKAKI_CLIENT_ID);
  authUrl.searchParams.set("redirect_uri", resolveRedirectUri(request, env));
  authUrl.searchParams.set("response_type", "code");
  authUrl.searchParams.set("scope", "openid");
  authUrl.searchParams.set("state", state);
  authUrl.searchParams.set("nonce", nonce);
  authUrl.searchParams.set("code_challenge", codeChallenge);
  authUrl.searchParams.set("code_challenge_method", "S256");

  return new Response(null, {
    status: 302,
    headers: {
      Location: authUrl.toString(),
      "Cache-Control": "no-store",
      "Set-Cookie": buildCookieHeader(request, txCookieName(request), browserBind, 300),
    },
  });
}

/** GET /oidc/callback — Validate state/cookie, exchange code with private_key_jwt, verify session. */
export async function handleOidcCallback(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  if (url.searchParams.has("error")) {
    return errorResponse("oidc_error", 400, url.searchParams.get("error") ?? "authorization_failed");
  }
  const issParam = url.searchParams.get("iss");
  if (issParam !== null && issParam !== env.MIKAKI_ISSUER) {
    return errorResponse("invalid_callback", 401, "issuer_mismatch");
  }
  const code = url.searchParams.get("code");
  const state = url.searchParams.get("state");
  const browserBind = parseCookie(request, txCookieName(request));
  if (!code || !state || !browserBind) {
    return errorResponse("invalid_callback", 401, "missing_code_state_or_tx_cookie");
  }

  const stateHash = await sha256Hex(state);
  const browserBindHash = await sha256Hex(browserBind);
  const now = nowSec();
  const txRow = await env.DB.prepare(
    "UPDATE oidc_transactions SET consumed = 1 " +
      "WHERE state_hash = ?1 AND browser_bind_hash = ?2 AND consumed = 0 AND expires_at > ?3 " +
      "RETURNING nonce, code_verifier, return_to",
  )
    .bind(stateHash, browserBindHash, now)
    .first<OidcTxRow>();
  if (!txRow) {
    return errorResponse("invalid_callback", 401, "invalid_or_replayed_transaction");
  }

  let tokenAssertion: string;
  try {
    tokenAssertion = await buildClientAssertion(env, env.MIKAKI_TOKEN_URI);
  } catch {
    return errorResponse("oidc_not_configured", 503, "rp_private_key_missing");
  }

  const form = new URLSearchParams();
  form.set("grant_type", "authorization_code");
  form.set("code", code);
  form.set("redirect_uri", resolveRedirectUri(request, env));
  form.set("code_verifier", txRow.code_verifier);
  form.set("client_id", env.MIKAKI_CLIENT_ID);
  form.set("client_assertion_type", JWT_BEARER_ASSERTION_TYPE);
  form.set("client_assertion", tokenAssertion);

  let tokenRes: Response;
  try {
    tokenRes = await fetch(env.MIKAKI_TOKEN_URI, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: form.toString(),
    });
  } catch {
    return errorResponse("idp_unavailable", 503, "token_exchange_failed");
  }
  if (!tokenRes.ok) {
    return errorResponse("invalid_grant", 401, "token_endpoint_rejected");
  }
  const tokenJson = (await tokenRes.json()) as TokenEndpointPayload;
  if (typeof tokenJson.id_token !== "string") {
    return errorResponse("invalid_id_token", 401, "missing_id_token");
  }

  let claims: { sub: string; sid: string; exp: number } | null;
  try {
    const payload = await verifyJwtWithJwks(tokenJson.id_token, env);
    claims = validateIdTokenClaims(payload, env, txRow.nonce);
  } catch (err) {
    const msg = err instanceof Error ? err.message : "verification_failed";
    if (msg === "jwks_fetch_failed" || msg === "jwks_http_error" || msg === "empty_jwks") {
      return errorResponse("idp_unavailable", 503, msg);
    }
    return errorResponse("invalid_id_token", 401, msg);
  }
  if (!claims) {
    return errorResponse("invalid_id_token", 401, "id_token_claims_rejected");
  }

  let checkResult: { check: SessionCheckPayload; startedAt: number };
  try {
    checkResult = await fetchMikakiSessionCheck(env, claims.sid);
  } catch {
    return errorResponse("idp_unavailable", 503, "session_check_failed");
  }
  if (checkResult.check.active !== true || checkResult.check.sub !== claims.sub) {
    return errorResponse("session_inactive", 401, "mikaki_session_not_active");
  }

  const created = await createOwnerSession(
    env,
    claims.sub,
    claims.sid,
    claims.exp,
    checkResult.check,
    checkResult.startedAt,
  );
  const maxAge = Math.max(0, created.expiresAt - nowSec());
  const headers = new Headers();
  headers.set("Location", sanitizeReturnTo(txRow.return_to));
  headers.set("Cache-Control", "no-store");
  headers.append("Set-Cookie", buildCookieHeader(request, txCookieName(request), "", 0));
  headers.append(
    "Set-Cookie",
    buildCookieHeader(request, sessionCookieName(request), created.sessionToken, maxAge),
  );
  return new Response(null, { status: 302, headers });
}

/** POST /backchannel — OIDC Back-Channel Logout receiver. */
export async function handleBackchannelLogout(request: Request, env: Env): Promise<Response> {
  let rawBytes: Uint8Array;
  try {
    rawBytes = await readBoundedBytes(request, 16 * 1024);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_body");
  }
  const form = new URLSearchParams(new TextDecoder().decode(rawBytes));
  const logoutToken = form.get("logout_token");
  if (!logoutToken || logoutToken.length > 8192) {
    return errorResponse("invalid_request", 400, "missing_logout_token");
  }

  let payload: Record<string, unknown>;
  try {
    payload = await verifyJwtWithJwks(logoutToken, env);
  } catch (err) {
    const msg = err instanceof Error ? err.message : "verification_failed";
    if (msg === "jwks_fetch_failed" || msg === "jwks_http_error" || msg === "empty_jwks") {
      return errorResponse("idp_unavailable", 503, msg);
    }
    return errorResponse("invalid_request", 400, msg);
  }

  const now = nowSec();
  if (payload.iss !== env.MIKAKI_ISSUER) {
    return errorResponse("invalid_request", 400, "issuer_mismatch");
  }
  const aud = payload.aud;
  const audMatches =
    aud === env.MIKAKI_CLIENT_ID || (Array.isArray(aud) && aud.includes(env.MIKAKI_CLIENT_ID));
  if (!audMatches) {
    return errorResponse("invalid_request", 400, "audience_mismatch");
  }
  if (payload.nonce !== undefined) {
    return errorResponse("invalid_request", 400, "logout_token_must_not_contain_nonce");
  }
  if (typeof payload.iat !== "number" || payload.iat > now + 30) {
    return errorResponse("invalid_request", 400, "invalid_iat");
  }
  if (typeof payload.exp !== "number" || payload.exp <= now) {
    return errorResponse("invalid_request", 400, "expired_logout_token");
  }
  if (typeof payload.jti !== "string" || payload.jti.length < 4 || payload.jti.length > 256) {
    return errorResponse("invalid_request", 400, "invalid_jti");
  }
  const events = payload.events;
  if (
    typeof events !== "object" ||
    events === null ||
    !(BACKCHANNEL_LOGOUT_EVENT in (events as Record<string, unknown>))
  ) {
    return errorResponse("invalid_request", 400, "missing_logout_event");
  }
  const sid = typeof payload.sid === "string" && payload.sid.length > 0 ? payload.sid : null;
  const sub = typeof payload.sub === "string" && payload.sub.length > 0 ? payload.sub : null;
  if (!sid && !sub) {
    return errorResponse("invalid_request", 400, "missing_sid_and_sub");
  }

  const jtiHash = await sha256Hex(payload.jti);
  const retainUntil = Math.max(payload.exp, now + 600);
  const replayResults = await env.DB.batch([
    env.DB.prepare("DELETE FROM revoked_logout_jti WHERE retain_until < ?1").bind(now),
    env.DB.prepare(
      "INSERT INTO revoked_logout_jti(jti_hash, retain_until) VALUES (?1, ?2) " +
        "ON CONFLICT(jti_hash) DO NOTHING RETURNING jti_hash",
    ).bind(jtiHash, retainUntil),
  ]);
  const inserted = replayResults[1].results as unknown as Array<{ jti_hash: string }>;
  if (!inserted || inserted.length === 0) {
    return errorResponse("invalid_request", 400, "logout_token_replayed");
  }

  if (sid) {
    await env.DB.prepare("UPDATE owner_sessions SET revoked = 1 WHERE mikaki_sid = ?1")
      .bind(sid)
      .run();
  } else if (sub) {
    await env.DB.prepare("UPDATE owner_sessions SET revoked = 1 WHERE account_sub = ?1")
      .bind(sub)
      .run();
  }
  return new Response(null, { status: 200, headers: { "Cache-Control": "no-store" } });
}

/** POST /v1/auth/owner/login — Local preview/test direct ID token login (disabled in production). */
export async function handleOwnerLogin(request: Request, env: Env): Promise<Response> {
  if (env.ALLOW_DIRECT_ID_TOKEN_LOGIN !== "1") {
    return errorResponse("not_found", 404);
  }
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

  let claims: { sub: string; sid: string; exp: number } | null;
  try {
    const payload = await verifyJwtWithJwks(idToken, env);
    claims = validateIdTokenClaims(payload, env, expectedNonce);
  } catch (err) {
    const msg = err instanceof Error ? err.message : "verification_failed";
    if (msg === "jwks_fetch_failed" || msg === "jwks_http_error" || msg === "empty_jwks") {
      return errorResponse("idp_unavailable", 503, msg);
    }
    return errorResponse("invalid_id_token", 401, msg);
  }
  if (!claims) {
    return errorResponse("invalid_id_token", 401, "id_token_claims_rejected");
  }

  let checkResult: { check: SessionCheckPayload; startedAt: number };
  try {
    checkResult = await fetchMikakiSessionCheck(env, claims.sid);
  } catch {
    return errorResponse("idp_unavailable", 503, "session_check_failed");
  }
  if (checkResult.check.active !== true || checkResult.check.sub !== claims.sub) {
    return errorResponse("session_inactive", 401, "mikaki_session_not_active");
  }

  const created = await createOwnerSession(
    env,
    claims.sub,
    claims.sid,
    claims.exp,
    checkResult.check,
    checkResult.startedAt,
  );
  const headers = new Headers();
  if (!isLocalHttp(request)) {
    headers.set(
      "Set-Cookie",
      buildCookieHeader(
        request,
        sessionCookieName(request),
        created.sessionToken,
        Math.max(0, created.expiresAt - nowSec()),
      ),
    );
  }
  return jsonResponse(
    {
      session_token: created.sessionToken,
      account_sub: claims.sub,
      expires_at: created.expiresAt,
      lease_until: created.leaseUntil,
    },
    200,
    headers,
  );
}

export async function authenticateOwner(
  request: Request,
  env: Env,
): Promise<AuthenticatedOwner | Response> {
  const token =
    parseBearerToken(request) ??
    parseCookie(request, "__Host-nihos-session") ??
    parseCookie(request, "nihos-session");
  if (!token) {
    return errorResponse("unauthorized", 401, "missing_owner_session");
  }
  const sessionHash = await sha256Hex(token);
  const row = await env.DB.prepare(
    "SELECT session_id, account_sub, mikaki_sid, expires_at, lease_until, revoked FROM owner_sessions WHERE session_id = ?1",
  )
    .bind(sessionHash)
    .first<OwnerSessionRow>();
  const now = nowSec();
  if (!row || row.revoked !== 0 || row.expires_at <= now) {
    return errorResponse("unauthorized", 401, "invalid_or_expired_owner_session");
  }
  // Trust confirmed lease until lease_until; recheck /session/check once expired.
  if (now >= row.lease_until) {
    try {
      const { check, startedAt } = await fetchMikakiSessionCheck(env, row.mikaki_sid);
      if (check.active !== true || check.sub !== row.account_sub) {
        await env.DB.prepare("UPDATE owner_sessions SET revoked = 1 WHERE session_id = ?1")
          .bind(sessionHash)
          .run();
        return errorResponse("unauthorized", 401, "parent_mikaki_session_revoked");
      }
      const leaseTtl =
        typeof check.lease_ttl === "number" && Number.isFinite(check.lease_ttl) && check.lease_ttl > 0
          ? Math.min(Math.floor(check.lease_ttl), 3600)
          : 300;
      const newLeaseUntil = Math.min(startedAt + leaseTtl, row.expires_at);
      await env.DB.prepare("UPDATE owner_sessions SET lease_until = ?2 WHERE session_id = ?1")
        .bind(sessionHash, newLeaseUntil)
        .run();
    } catch {
      return errorResponse("idp_unavailable", 503, "session_check_failed");
    }
  }
  return {
    sessionId: row.session_id,
    accountSub: row.account_sub,
    mikakiSid: row.mikaki_sid,
  };
}

function htmlPage(title: string, bodyHtml: string, status = 200): Response {
  const html =
    `<!doctype html><html lang="ja"><head><meta charset="utf-8">` +
    `<meta name="viewport" content="width=device-width,initial-scale=1">` +
    `<title>${htmlEscape(title)}</title>` +
    `<style>body{font-family:system-ui,sans-serif;max-width:32rem;margin:3rem auto;padding:0 1rem;line-height:1.5}` +
    `input,button{font-size:1.1rem;padding:0.5rem 0.75rem}button{margin-left:0.5rem}</style>` +
    `</head><body><h1>${htmlEscape(title)}</h1>${bodyHtml}</body></html>`;
  return new Response(html, {
    status,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "Content-Security-Policy": ACTIVATE_CSP,
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "strict-origin",
    },
  });
}

/** GET /activate — Zero-JS device activation page for Tab5 user_code approval. */
export async function handleActivateGet(request: Request, env: Env): Promise<Response> {
  const owner = await authenticateOwner(request, env);
  if (owner instanceof Response) {
    return htmlPage(
      "nihos 端末認証 / Device Activation",
      `<p>端末を本棚に接続するには、まず Mikaki でサインインしてください。</p>` +
        `<p><a href="/v1/auth/oidc/login?return_to=/activate">Mikaki でサインイン / Sign in with Mikaki</a></p>`,
    );
  }
  const csrf = await sha256Hex(`${owner.sessionId}:activate-csrf`);
  return htmlPage(
    "nihos 端末認証 / Device Activation",
    `<p>アカウント: <code>${htmlEscape(owner.accountSub)}</code></p>` +
      `<form method="POST" action="/activate">` +
      `<input type="hidden" name="csrf_token" value="${htmlEscape(csrf)}">` +
      `<label>端末コード (XXXX-XXXX): <input name="user_code" required minlength="4" maxlength="32" autocomplete="off"></label>` +
      `<button type="submit">承認 / Approve</button></form>`,
  );
}

/** POST /activate — CSRF- and Origin-checked form submission approving user_code. */
export async function handleActivatePost(request: Request, env: Env): Promise<Response> {
  const expectedOrigin = new URL(request.url).origin;
  const origin = request.headers.get("Origin");
  if (!origin || origin !== expectedOrigin) {
    return htmlPage("エラー / Error", `<p>不正な送信元 (Origin mismatch)。</p>`, 403);
  }
  const owner = await authenticateOwner(request, env);
  if (owner instanceof Response) {
    return htmlPage(
      "認証が必要です / Sign-in Required",
      `<p><a href="/v1/auth/oidc/login?return_to=/activate">Mikaki でサインイン</a></p>`,
      401,
    );
  }
  let rawBytes: Uint8Array;
  try {
    rawBytes = await readBoundedBytes(request, 2048);
  } catch {
    return htmlPage("エラー / Error", `<p>リクエストが大きすぎます。</p>`, 400);
  }
  const form = new URLSearchParams(new TextDecoder().decode(rawBytes));
  const csrfProvided = form.get("csrf_token") ?? "";
  const csrfExpected = await sha256Hex(`${owner.sessionId}:activate-csrf`);
  if (!timingSafeEqualStr(csrfProvided, csrfExpected)) {
    return htmlPage("エラー / Error", `<p>CSRF トークンが一致しません。</p>`, 403);
  }
  const userCode = (form.get("user_code") ?? "").trim().toUpperCase();
  if (userCode.length < 4 || userCode.length > 32) {
    return htmlPage("エラー / Error", `<p>端末コードの形式が正しくありません。</p>`, 400);
  }
  const res = await env.DB.prepare(
    "UPDATE device_auth_requests SET status = 'approved', account_sub = ?1 " +
      "WHERE user_code = ?2 AND status = 'pending' AND expires_at > ?3",
  )
    .bind(owner.accountSub, userCode, nowSec())
    .run();
  if ((res.meta.changes ?? 0) === 0) {
    return htmlPage(
      "承認できませんでした / Not Approved",
      `<p>端末コード <code>${htmlEscape(userCode)}</code> が見つからないか、期限切れです。</p>` +
        `<p><a href="/activate">戻る</a></p>`,
      404,
    );
  }
  return htmlPage(
    "承認完了 / Approved",
    `<p>端末コード <code>${htmlEscape(userCode)}</code> を承認しました。端末画面に戻ってください。</p>`,
  );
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
    typeof body.device_label === "string" &&
    body.device_label.length > 0 &&
    body.device_label.length <= 64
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
