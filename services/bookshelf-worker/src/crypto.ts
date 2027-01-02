export interface PublicEcJwk {
  kty: "EC";
  crv: "P-256";
  x: string;
  y: string;
  kid?: string;
  alg?: string;
}

const encoder = new TextEncoder();

export function base64UrlEncode(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function base64UrlDecode(input: string): Uint8Array {
  if (!/^[A-Za-z0-9\-_]*$/.test(input)) {
    throw new Error("invalid_base64url");
  }
  const padded = input.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(input.length / 4) * 4, "=");
  const binary = atob(padded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

export async function sha256Bytes(data: string | Uint8Array): Promise<Uint8Array> {
  const bytes = typeof data === "string" ? encoder.encode(data) : data;
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  const digest = await crypto.subtle.digest("SHA-256", copy);
  return new Uint8Array(digest);
}

export async function sha256Hex(data: string | Uint8Array): Promise<string> {
  return bytesToHex(await sha256Bytes(data));
}

export async function sha256Base64Url(data: string | Uint8Array): Promise<string> {
  return base64UrlEncode(await sha256Bytes(data));
}

export function randomBase64Url(byteLength = 32): string {
  const buf = new Uint8Array(byteLength);
  crypto.getRandomValues(buf);
  return base64UrlEncode(buf);
}

export function randomUserCode(): string {
  const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const buf = new Uint8Array(8);
  crypto.getRandomValues(buf);
  let out = "";
  for (let i = 0; i < 8; i++) {
    if (i === 4) out += "-";
    out += alphabet[buf[i] % alphabet.length];
  }
  return out;
}

export function timingSafeEqualStr(a: string, b: string): boolean {
  const ab = encoder.encode(a);
  const bb = encoder.encode(b);
  const maxLen = Math.max(ab.length, bb.length);
  let diff = ab.length ^ bb.length;
  for (let i = 0; i < maxLen; i++) {
    diff |= (ab[i] ?? 0) ^ (bb[i] ?? 0);
  }
  return diff === 0;
}

export function parsePublicEcJwk(raw: unknown): PublicEcJwk {
  if (typeof raw !== "object" || raw === null) {
    throw new Error("invalid_jwk");
  }
  const obj = raw as Record<string, unknown>;
  if ("d" in obj) {
    throw new Error("private_jwk_rejected");
  }
  if (obj.kty !== "EC" || obj.crv !== "P-256" || typeof obj.x !== "string" || typeof obj.y !== "string") {
    throw new Error("invalid_jwk");
  }
  const xBytes = base64UrlDecode(obj.x);
  const yBytes = base64UrlDecode(obj.y);
  if (xBytes.length !== 32 || yBytes.length !== 32) {
    throw new Error("invalid_jwk_coords");
  }
  const jwk: PublicEcJwk = { kty: "EC", crv: "P-256", x: obj.x, y: obj.y };
  if (typeof obj.kid === "string") jwk.kid = obj.kid;
  if (typeof obj.alg === "string") jwk.alg = obj.alg;
  return jwk;
}

/** RFC 7638 canonical SHA-256 thumbprint for an EC P-256 public JWK. */
export async function computeJwkThumbprint(jwk: PublicEcJwk): Promise<string> {
  const canonical = `{"crv":"${jwk.crv}","kty":"${jwk.kty}","x":"${jwk.x}","y":"${jwk.y}"}`;
  return sha256Base64Url(canonical);
}

export async function importEs256PublicKey(jwk: PublicEcJwk): Promise<CryptoKey> {
  const clean: JsonWebKey = {
    kty: "EC",
    crv: "P-256",
    x: jwk.x,
    y: jwk.y,
    ext: true,
    key_ops: ["verify"],
  };
  return crypto.subtle.importKey("jwk", clean, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
}

export async function importEs256PrivateKey(jwkJson: string): Promise<CryptoKey> {
  const parsed: unknown = JSON.parse(jwkJson);
  if (typeof parsed !== "object" || parsed === null) {
    throw new Error("invalid_private_jwk");
  }
  const obj = parsed as Record<string, unknown>;
  if (
    obj.kty !== "EC" ||
    obj.crv !== "P-256" ||
    typeof obj.x !== "string" ||
    typeof obj.y !== "string" ||
    typeof obj.d !== "string"
  ) {
    throw new Error("invalid_private_jwk");
  }
  const clean: JsonWebKey = {
    kty: "EC",
    crv: "P-256",
    x: obj.x,
    y: obj.y,
    d: obj.d,
    ext: false,
    key_ops: ["sign"],
  };
  return crypto.subtle.importKey("jwk", clean, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
}

export async function signEs256Jwt(
  header: Record<string, unknown>,
  payload: Record<string, unknown>,
  privateKey: CryptoKey,
): Promise<string> {
  const hdrB64 = base64UrlEncode(encoder.encode(JSON.stringify(header)));
  const payB64 = base64UrlEncode(encoder.encode(JSON.stringify(payload)));
  const signingInput = encoder.encode(`${hdrB64}.${payB64}`);
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, privateKey, signingInput);
  return `${hdrB64}.${payB64}.${base64UrlEncode(new Uint8Array(sig))}`;
}

export function htmlEscape(s: string): string {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export async function verifyEs256Jwt(
  jwt: string,
  publicKey: CryptoKey,
): Promise<{ header: Record<string, unknown>; payload: Record<string, unknown> }> {
  const parts = jwt.split(".");
  if (parts.length !== 3) {
    throw new Error("malformed_jwt");
  }
  const [headerB64, payloadB64, sigB64] = parts;
  const headerRaw = new TextDecoder().decode(base64UrlDecode(headerB64));
  const payloadRaw = new TextDecoder().decode(base64UrlDecode(payloadB64));
  const header = JSON.parse(headerRaw) as Record<string, unknown>;
  const payload = JSON.parse(payloadRaw) as Record<string, unknown>;
  if (header.alg !== "ES256") {
    throw new Error("unsupported_alg");
  }
  const sigBytes = base64UrlDecode(sigB64);
  if (sigBytes.length !== 64) {
    throw new Error("invalid_signature_length");
  }
  const sigCopy = new Uint8Array(64);
  sigCopy.set(sigBytes);
  const signingInput = encoder.encode(`${headerB64}.${payloadB64}`);
  const ok = await crypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    publicKey,
    sigCopy,
    signingInput,
  );
  if (!ok) {
    throw new Error("invalid_signature");
  }
  return { header, payload };
}

export function jsonResponse(body: unknown, status = 200, extraHeaders?: HeadersInit): Response {
  const headers = new Headers(extraHeaders);
  headers.set("Content-Type", "application/json; charset=utf-8");
  headers.set("Cache-Control", "no-store");
  headers.set("X-Content-Type-Options", "nosniff");
  return new Response(JSON.stringify(body), { status, headers });
}

export function errorResponse(
  error: string,
  status: number,
  detail?: string,
  extraHeaders?: HeadersInit,
): Response {
  return jsonResponse(detail ? { error, detail } : { error }, status, extraHeaders);
}

export async function readBoundedBytes(request: Request, maxBytes: number): Promise<Uint8Array> {
  const declared = request.headers.get("Content-Length");
  if (declared !== null) {
    const parsed = Number(declared);
    if (!Number.isFinite(parsed) || parsed < 0 || parsed > maxBytes) {
      throw new Error("payload_too_large");
    }
  }
  if (!request.body) {
    return new Uint8Array(0);
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      await reader.cancel();
      throw new Error("payload_too_large");
    }
    chunks.push(value);
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    merged.set(c, offset);
    offset += c.byteLength;
  }
  return merged;
}

export async function readBoundedJson(request: Request, maxBytes: number): Promise<Record<string, unknown>> {
  const bytes = await readBoundedBytes(request, maxBytes);
  if (bytes.byteLength === 0) {
    throw new Error("empty_body");
  }
  const parsed: unknown = JSON.parse(new TextDecoder().decode(bytes));
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error("invalid_json_object");
  }
  return parsed as Record<string, unknown>;
}
