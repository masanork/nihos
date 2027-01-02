#!/usr/bin/env node
/**
 * Production-mode Mikaki OIDC RP, private_key_jwt, Back-Channel Logout,
 * /activate CSRF/Origin, and generate-rp-key.mjs verification suite.
 * Runs against REAL local Miniflare D1 + R2 (`wrangler dev --local`).
 * Never touches remote Cloudflare resources or auth.mikaki.org.
 */
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WORKER_ROOT = path.resolve(HERE, "..");
const BACKCHANNEL_EVENT = "http://schemas.openid.net/event/backchannel-logout";

function b64u(buf) {
  return Buffer.from(buf).toString("base64url");
}

function sha256B64u(input) {
  return crypto.createHash("sha256").update(input).digest("base64url");
}

async function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      srv.close(() => resolve(addr.port));
    });
    srv.on("error", reject);
  });
}

function runCmd(cmd, args, cwd, env = process.env) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    let err = "";
    child.stdout.on("data", (d) => (out += d.toString()));
    child.stderr.on("data", (d) => (err += d.toString()));
    child.on("close", (code) => {
      if (code === 0) resolve({ out, err });
      else reject(new Error(`${cmd} ${args.join(" ")} failed (${code}): ${out}\n${err}`));
    });
  });
}

async function waitForHealth(baseUrl, timeoutMs = 25000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`${baseUrl}/healthz`);
      if (res.ok) return;
    } catch {
      // Wait for Worker startup.
    }
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error(`Worker did not become healthy at ${baseUrl}`);
}

async function verifyEs256Assertion(jwt, pubJwk, expectedClientId, expectedAud, seenJtis) {
  const parts = jwt.split(".");
  assert.equal(parts.length, 3);
  const hdr = JSON.parse(Buffer.from(parts[0], "base64url").toString("utf8"));
  const pay = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8"));
  assert.equal(hdr.alg, "ES256");
  assert.equal(pay.iss, expectedClientId);
  assert.equal(pay.sub, expectedClientId);
  assert.equal(pay.aud, expectedAud);
  assert.ok(typeof pay.jti === "string" && pay.jti.length >= 8);
  assert.ok(!seenJtis.has(pay.jti), "client_assertion jti reused");
  seenJtis.add(pay.jti);
  const pubKey = await crypto.webcrypto.subtle.importKey(
    "jwk",
    pubJwk,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["verify"],
  );
  const sig = Buffer.from(parts[2], "base64url");
  const ok = await crypto.webcrypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    pubKey,
    sig,
    Buffer.from(`${parts[0]}.${parts[1]}`, "ascii"),
  );
  assert.equal(ok, true, "client_assertion signature invalid");
  return pay;
}

async function createEs256Identity() {
  const pair = await crypto.webcrypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const full = await crypto.webcrypto.subtle.exportKey("jwk", pair.publicKey);
  const pubJwk = { kty: "EC", crv: "P-256", x: full.x, y: full.y };
  return {
    pubJwk,
    async signJwt(header, payload) {
      const h = b64u(JSON.stringify(header));
      const p = b64u(JSON.stringify(payload));
      const sig = new Uint8Array(
        await crypto.webcrypto.subtle.sign(
          { name: "ECDSA", hash: "SHA-256" },
          pair.privateKey,
          Buffer.from(`${h}.${p}`, "ascii"),
        ),
      );
      return `${h}.${p}.${b64u(sig)}`;
    },
    async dpopProof(htm, htu, nonce) {
      const payload = {
        htm,
        htu,
        iat: Math.floor(Date.now() / 1000),
        jti: `jti-${crypto.randomBytes(10).toString("hex")}`,
      };
      if (nonce) payload.nonce = nonce;
      return this.signJwt({ typ: "dpop+jwt", alg: "ES256", jwk: pubJwk }, payload);
    },
  };
}

function cookiePair(setCookieHeader, name) {
  const arr = Array.isArray(setCookieHeader) ? setCookieHeader : setCookieHeader ? [setCookieHeader] : [];
  for (const c of arr) {
    const first = c.split(";")[0];
    if (first.startsWith(`${name}=`)) return first;
  }
  return null;
}

async function main() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "nihos-oidc-rp-test-"));
  const keyDir = path.join(tmpDir, "rp-keys");
  const persistDir = path.join(tmpDir, "wrangler-state");
  const idp = await createEs256Identity();
  const seenAssertionJtis = new Set();
  const codes = new Map();
  const sessions = new Map();
  let forceInactiveSession = false;
  let idpServer;
  let workerProc;

  try {
    // 1. Verify generate-rp-key.mjs refuses tracked repo path and writes valid public + 0600 private JWK.
    await assert.rejects(
      () => runCmd("node", ["scripts/generate-rp-key.mjs", "--out-dir", path.join(WORKER_ROOT, "src/bad")], WORKER_ROOT),
      /refusing_to_write_private_key_inside_tracked_repo/,
    );
    const keygenRes = await runCmd(
      "node",
      ["scripts/generate-rp-key.mjs", "--out-dir", keyDir, "--sector", "preview.nihos.mikaki.org", "--kid", "nihos-rp-test-1"],
      WORKER_ROOT,
    );
    const keyMeta = JSON.parse(keygenRes.out);
    assert.ok(!keygenRes.out.includes('"d"'), "stdout must not contain private key field");
    const pubReg = JSON.parse(fs.readFileSync(keyMeta.public_file, "utf8"));
    const privJwk = JSON.parse(fs.readFileSync(keyMeta.private_file, "utf8"));
    assert.equal("d" in pubReg.key.jwk, false);
    assert.equal(fs.statSync(keyMeta.private_file).mode & 0o777, 0o600);
    const clientId = pubReg.client_id;
    const rpPubJwk = pubReg.key.jwk;
    console.log("PASS keygen_safety_and_permissions");

    // 2. Start mock Mikaki OP verifying ES256 private_key_jwt + PKCE S256.
    const idpPort = await freePort();
    const idpOrigin = `http://127.0.0.1:${idpPort}`;
    idpServer = http.createServer(async (req, res) => {
      if (req.method === "GET" && req.url === "/.well-known/jwks.json") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ keys: [{ ...idp.pubJwk, kid: "mikaki-op-1", alg: "ES256" }] }));
        return;
      }
      if (req.method === "POST" && req.url === "/token") {
        let raw = "";
        for await (const chunk of req) raw += chunk;
        const form = new URLSearchParams(raw);
        try {
          assert.equal(form.get("grant_type"), "authorization_code");
          assert.equal(form.get("client_id"), clientId);
          assert.equal(
            form.get("client_assertion_type"),
            "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
          );
          await verifyEs256Assertion(
            form.get("client_assertion"),
            rpPubJwk,
            clientId,
            `${idpOrigin}/token`,
            seenAssertionJtis,
          );
          const rec = codes.get(form.get("code"));
          assert.ok(rec, "unknown code");
          codes.delete(form.get("code"));
          assert.equal(form.get("redirect_uri"), rec.redirectUri);
          assert.equal(sha256B64u(form.get("code_verifier")), rec.codeChallenge);
          const now = Math.floor(Date.now() / 1000);
          sessions.set(rec.sid, { sub: rec.sub, exp: now + 3600, active: true });
          const idToken = await idp.signJwt(
            { alg: "ES256", typ: "JWT", kid: "mikaki-op-1" },
            {
              iss: idpOrigin,
              aud: clientId,
              sub: rec.sub,
              sid: rec.sid,
              nonce: rec.nonce,
              iat: now,
              exp: now + 3600,
            },
          );
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ id_token: idToken, token_type: "Bearer", access_token: "unused" }));
        } catch (err) {
          res.writeHead(400, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "invalid_grant", detail: String(err) }));
        }
        return;
      }
      if (req.method === "POST" && req.url === "/session/check") {
        let raw = "";
        for await (const chunk of req) raw += chunk;
        const body = JSON.parse(raw || "{}");
        try {
          assert.equal(body.client_id, clientId);
          assert.equal(
            body.client_assertion_type,
            "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
          );
          await verifyEs256Assertion(
            body.client_assertion,
            rpPubJwk,
            clientId,
            `${idpOrigin}/session/check`,
            seenAssertionJtis,
          );
          const sess = sessions.get(body.sid);
          res.writeHead(200, { "Content-Type": "application/json" });
          if (sess && sess.active && !forceInactiveSession) {
            res.end(
              JSON.stringify({
                active: true,
                sub: sess.sub,
                expires_at: sess.exp,
                lease_ttl: 300,
              }),
            );
          } else {
            res.end(JSON.stringify({ active: false }));
          }
        } catch (err) {
          res.writeHead(401, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: String(err) }));
        }
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise((resolve) => idpServer.listen(idpPort, "127.0.0.1", resolve));

    // 3. Apply both D1 migrations and start Worker in production OIDC mode.
    for (const mig of ["migrations/0001_init.sql", "migrations/0002_oidc_rp.sql"]) {
      await runCmd(
        "wrangler",
        ["d1", "execute", "DB", "--local", "--persist-to", persistDir, "--file", mig],
        WORKER_ROOT,
      );
    }
    const workerPort = await freePort();
    const workerUrl = `http://127.0.0.1:${workerPort}`;
    const envFile = path.join(tmpDir, "prod.env");
    fs.writeFileSync(
      envFile,
      [
        `MIKAKI_ISSUER=${idpOrigin}`,
        `MIKAKI_AUTHORIZATION_URI=${idpOrigin}/authorize`,
        `MIKAKI_TOKEN_URI=${idpOrigin}/token`,
        `MIKAKI_JWKS_URI=${idpOrigin}/.well-known/jwks.json`,
        `MIKAKI_SESSION_CHECK_URI=${idpOrigin}/session/check`,
        `MIKAKI_CLIENT_ID=${clientId}`,
        `MIKAKI_RP_KEY_ID=${pubReg.key.kid}`,
        `BOOKS_PUBLIC_ORIGIN=${workerUrl}`,
        `ALLOW_DIRECT_ID_TOKEN_LOGIN=0`,
        `ENABLE_FAULT_INJECTION=0`,
        `MIKAKI_RP_PRIVATE_JWK=${JSON.stringify(privJwk)}`,
      ].join("\n") + "\n",
      "utf8",
    );

    workerProc = spawn(
      "wrangler",
      ["dev", "--local", "--ip", "127.0.0.1", "--port", String(workerPort), "--persist-to", persistDir, "--env-file", envFile],
      { cwd: WORKER_ROOT, stdio: ["ignore", "pipe", "pipe"] },
    );
    await waitForHealth(workerUrl);

    // 4. Direct ID token login MUST be disabled (404) in production mode.
    const directRes = await fetch(`${workerUrl}/v1/auth/owner/login`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id_token: "ignored" }),
    });
    assert.equal(directRes.status, 404);
    console.log("PASS direct_login_disabled_in_prod_mode");

    // 5. Full OIDC Authorization Code + PKCE S256 + private_key_jwt + /session/check flow.
    const startLogin = async () => {
      const r = await fetch(`${workerUrl}/v1/auth/oidc/login?return_to=/activate`, { redirect: "manual" });
      assert.equal(r.status, 302);
      const loc = new URL(r.headers.get("Location"));
      assert.equal(loc.origin, idpOrigin);
      assert.equal(loc.searchParams.get("code_challenge_method"), "S256");
      const txCookie = cookiePair(r.headers.getSetCookie(), "nihos-oidc-tx");
      assert.ok(txCookie, "missing tx cookie");
      const code = `code-${crypto.randomBytes(8).toString("hex")}`;
      const sid = `sid-${crypto.randomBytes(8).toString("hex")}`;
      codes.set(code, {
        redirectUri: loc.searchParams.get("redirect_uri"),
        codeChallenge: loc.searchParams.get("code_challenge"),
        nonce: loc.searchParams.get("nonce"),
        sub: "acct-oidc-owner",
        sid,
      });
      return { code, state: loc.searchParams.get("state"), txCookie, sid };
    };

    const tx1 = await startLogin();
    // Missing TX cookie rejected.
    assert.equal(
      (await fetch(`${workerUrl}/oidc/callback?code=${tx1.code}&state=${tx1.state}`, { redirect: "manual" })).status,
      401,
    );
    // iss mismatch rejected.
    assert.equal(
      (
        await fetch(`${workerUrl}/oidc/callback?code=${tx1.code}&state=${tx1.state}&iss=https://evil.example`, {
          headers: { Cookie: tx1.txCookie },
          redirect: "manual",
        })
      ).status,
      401,
    );
    // Valid callback creates session cookie using two distinct client_assertions (/token and /session/check).
    const cbOk = await fetch(`${workerUrl}/oidc/callback?code=${tx1.code}&state=${tx1.state}&iss=${encodeURIComponent(idpOrigin)}`, {
      headers: { Cookie: tx1.txCookie },
      redirect: "manual",
    });
    assert.equal(cbOk.status, 302);
    assert.equal(cbOk.headers.get("Location"), "/activate");
    const sessCookie = cookiePair(cbOk.headers.getSetCookie(), "nihos-session");
    assert.ok(sessCookie, "missing session cookie");
    assert.equal(seenAssertionJtis.size, 2, "expected distinct client_assertion for /token and /session/check");

    // Replayed state rejected.
    assert.equal(
      (
        await fetch(`${workerUrl}/oidc/callback?code=${tx1.code}&state=${tx1.state}`, {
          headers: { Cookie: tx1.txCookie },
          redirect: "manual",
        })
      ).status,
      401,
    );

    // /session/check returning active:false rejects login.
    const tx2 = await startLogin();
    forceInactiveSession = true;
    const cbInactive = await fetch(`${workerUrl}/oidc/callback?code=${tx2.code}&state=${tx2.state}`, {
      headers: { Cookie: tx2.txCookie },
      redirect: "manual",
    });
    forceInactiveSession = false;
    assert.equal(cbInactive.status, 401);
    console.log("PASS oidc_auth_code_pkce_private_key_jwt_and_negatives");

    // 6. /activate zero-JS HTML form + CSRF + Origin checks approving a real device user_code.
    const devKey = await createEs256Identity();
    const startDev = await fetch(`${workerUrl}/v1/auth/device/start`, {
      method: "POST",
      headers: { DPoP: await devKey.dpopProof("POST", `${workerUrl}/v1/auth/device/start`), "Content-Type": "application/json" },
      body: JSON.stringify({ device_label: "tab5-oidc-test" }),
    });
    assert.equal(startDev.status, 200);
    const { user_code: userCode } = await startDev.json();

    const actGet = await fetch(`${workerUrl}/activate`, { headers: { Cookie: sessCookie } });
    assert.equal(actGet.status, 200);
    assert.match(actGet.headers.get("Content-Security-Policy") ?? "", /default-src 'none'/);
    const actHtml = await actGet.text();
    const csrfMatch = /name="csrf_token" value="([a-f0-9]+)"/.exec(actHtml);
    assert.ok(csrfMatch, "csrf token missing from /activate");
    const csrf = csrfMatch[1];

    // Bad Origin rejected.
    const badOrigin = await fetch(`${workerUrl}/activate`, {
      method: "POST",
      headers: { Cookie: sessCookie, Origin: "https://evil.example", "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ csrf_token: csrf, user_code: userCode }).toString(),
    });
    assert.equal(badOrigin.status, 403);
    // Bad CSRF rejected.
    const badCsrf = await fetch(`${workerUrl}/activate`, {
      method: "POST",
      headers: { Cookie: sessCookie, Origin: workerUrl, "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ csrf_token: "deadbeef", user_code: userCode }).toString(),
    });
    assert.equal(badCsrf.status, 403);
    // Valid approval succeeds.
    const okAct = await fetch(`${workerUrl}/activate`, {
      method: "POST",
      headers: { Cookie: sessCookie, Origin: workerUrl, "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ csrf_token: csrf, user_code: userCode }).toString(),
    });
    assert.equal(okAct.status, 200);
    assert.match(await okAct.text(), /Approved/);
    console.log("PASS activate_html_csrf_origin_approval");

    // 7. Back-Channel Logout revokes owner_sessions; replay and nonce rejected.
    const now = Math.floor(Date.now() / 1000);
    const withNonceTok = await idp.signJwt(
      { alg: "ES256", typ: "logout+jwt", kid: "mikaki-op-1" },
      {
        iss: idpOrigin,
        aud: clientId,
        sid: tx1.sid,
        jti: `lo-nonce-${crypto.randomBytes(6).toString("hex")}`,
        nonce: "forbidden",
        iat: now,
        exp: now + 300,
        events: { [BACKCHANNEL_EVENT]: {} },
      },
    );
    assert.equal(
      (
        await fetch(`${workerUrl}/backchannel`, {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded" },
          body: new URLSearchParams({ logout_token: withNonceTok }).toString(),
        })
      ).status,
      400,
    );

    const logoutJti = `lo-${crypto.randomBytes(8).toString("hex")}`;
    const validLogout = await idp.signJwt(
      { alg: "ES256", typ: "logout+jwt", kid: "mikaki-op-1" },
      {
        iss: idpOrigin,
        aud: clientId,
        sid: tx1.sid,
        sub: "acct-oidc-owner",
        jti: logoutJti,
        iat: now,
        exp: now + 300,
        events: { [BACKCHANNEL_EVENT]: {} },
      },
    );
    assert.equal(
      (
        await fetch(`${workerUrl}/backchannel`, {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded" },
          body: new URLSearchParams({ logout_token: validLogout }).toString(),
        })
      ).status,
      200,
    );
    // Replay rejected.
    assert.equal(
      (
        await fetch(`${workerUrl}/backchannel`, {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded" },
          body: new URLSearchParams({ logout_token: validLogout }).toString(),
        })
      ).status,
      400,
    );
    // Revoked session is no longer authenticated on /activate.
    const afterLogout = await fetch(`${workerUrl}/activate`, { headers: { Cookie: sessCookie } });
    assert.match(await afterLogout.text(), /Sign in with Mikaki/);
    console.log("PASS backchannel_logout_revocation_and_negatives");

    console.log("OIDC_RP_TESTS_PASS total=5 scope=local-miniflare-production-mode");
  } finally {
    if (workerProc) {
      workerProc.kill("SIGTERM");
      await new Promise((r) => setTimeout(r, 300));
    }
    if (idpServer) {
      await new Promise((resolve) => idpServer.close(() => resolve()));
    }
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
