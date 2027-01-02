#!/usr/bin/env node
/**
 * Isolated end-to-end verification suite for nihos-bookshelf-preview Worker.
 * Runs against REAL local Miniflare D1 + R2 (`wrangler dev --local`), with a
 * local ES256 Mikaki OIDC test IdP (/jwks.json + /session/check).
 * Never touches remote Cloudflare resources or production nihos.mikaki.org.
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
import { ingestEntry } from "../scripts/ingest-aozora.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WORKER_ROOT = path.resolve(HERE, "..");
const REPO_ROOT = path.resolve(WORKER_ROOT, "../..");
const ADMIN_TOKEN = `test-admin-${crypto.randomBytes(16).toString("hex")}`;

function b64u(buf) {
  return Buffer.from(buf).toString("base64url");
}

function sha256B64u(input) {
  return crypto.createHash("sha256").update(input).digest("base64url");
}

function sha256Hex(input) {
  return crypto.createHash("sha256").update(input).digest("hex");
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

async function createEs256Identity() {
  const pair = await crypto.webcrypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const fullJwk = await crypto.webcrypto.subtle.exportKey("jwk", pair.publicKey);
  const pubJwk = { kty: "EC", crv: "P-256", x: fullJwk.x, y: fullJwk.y };
  const canonical = `{"crv":"P-256","kty":"EC","x":"${pubJwk.x}","y":"${pubJwk.y}"}`;
  const jkt = sha256B64u(canonical);
  return {
    privateKey: pair.privateKey,
    pubJwk,
    jkt,
    async signJwt(header, payload) {
      const h = b64u(JSON.stringify(header));
      const p = b64u(JSON.stringify(payload));
      const input = Buffer.from(`${h}.${p}`, "ascii");
      const sig = new Uint8Array(
        await crypto.webcrypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pair.privateKey, input),
      );
      return `${h}.${p}.${b64u(sig)}`;
    },
    async dpopProof(htm, htu, { nonce, ath, jti } = {}) {
      const payload = {
        htm,
        htu,
        iat: Math.floor(Date.now() / 1000),
        jti: jti ?? `jti-${crypto.randomBytes(12).toString("hex")}`,
      };
      if (nonce) payload.nonce = nonce;
      if (ath) payload.ath = ath;
      return this.signJwt({ typ: "dpop+jwt", alg: "ES256", jwk: pubJwk }, payload);
    },
  };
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
      // Keep waiting until Worker starts listening.
    }
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error(`Worker did not become healthy at ${baseUrl}`);
}

async function dpopFetch(baseUrl, pathStr, method, identity, { token, nonce, body, headers = {} } = {}) {
  const htu = `${baseUrl}${pathStr}`;
  const ath = token ? sha256B64u(token) : undefined;
  let useNonce = nonce;
  const makeHeaders = async (n, jti) => {
    const proof = await identity.dpopProof(method, htu, { nonce: n, ath, jti });
    const h = { DPoP: proof, ...headers };
    if (token) h.Authorization = `DPoP ${token}`;
    if (body !== undefined && !h["Content-Type"]) h["Content-Type"] = "application/json";
    return h;
  };
  let res = await fetch(`${baseUrl}${pathStr}`, {
    method,
    headers: await makeHeaders(useNonce),
    body: body !== undefined ? (typeof body === "string" ? body : JSON.stringify(body)) : undefined,
  });
  if (res.status === 401 && (res.headers.get("WWW-Authenticate") ?? "").includes("use_dpop_nonce")) {
    useNonce = res.headers.get("DPoP-Nonce");
    res = await fetch(`${baseUrl}${pathStr}`, {
      method,
      headers: await makeHeaders(useNonce),
      body: body !== undefined ? (typeof body === "string" ? body : JSON.stringify(body)) : undefined,
    });
  }
  return { res, nextNonce: res.headers.get("DPoP-Nonce") };
}

async function main() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "nihos-bookshelf-test-"));
  const persistDir = path.join(tmpDir, "wrangler-state");
  const idp = await createEs256Identity();
  const activeSessions = new Map();
  let idpServer;
  let workerProc;

  try {
    // 1. Start local mock Mikaki OIDC IdP (JWKS + /session/check).
    const idpPort = await freePort();
    const idpOrigin = `http://127.0.0.1:${idpPort}`;
    idpServer = http.createServer((req, res) => {
      if (req.method === "GET" && req.url === "/.well-known/jwks.json") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ keys: [{ ...idp.pubJwk, kid: "mikaki-test-1", alg: "ES256" }] }));
        return;
      }
      if (req.method === "POST" && req.url === "/session/check") {
        let raw = "";
        req.on("data", (c) => (raw += c));
        req.on("end", () => {
          const parsed = JSON.parse(raw || "{}");
          const sess = activeSessions.get(parsed.sid);
          res.writeHead(200, { "Content-Type": "application/json" });
          if (sess && sess.active) {
            res.end(JSON.stringify({ active: true, sub: sess.sub, expires_at: sess.exp }));
          } else {
            res.end(JSON.stringify({ active: false }));
          }
        });
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise((resolve) => idpServer.listen(idpPort, "127.0.0.1", resolve));

    // 2. Apply local D1 migrations.
    for (const mig of ["migrations/0001_init.sql", "migrations/0002_oidc_rp.sql"]) {
      await runCmd(
        "wrangler",
        ["d1", "execute", "DB", "--local", "--persist-to", persistDir, "--file", mig],
        WORKER_ROOT,
      );
    }

    // 3. Start isolated local Worker preview with fault injection enabled for test only.
    const workerPort = await freePort();
    const workerUrl = `http://127.0.0.1:${workerPort}`;
    const envFile = path.join(tmpDir, "preview.env");
    fs.writeFileSync(
      envFile,
      [
        `MIKAKI_ISSUER=${idpOrigin}`,
        `MIKAKI_AUTHORIZATION_URI=${idpOrigin}/authorize`,
        `MIKAKI_TOKEN_URI=${idpOrigin}/token`,
        `MIKAKI_JWKS_URI=${idpOrigin}/.well-known/jwks.json`,
        `MIKAKI_SESSION_CHECK_URI=${idpOrigin}/session/check`,
        `MIKAKI_CLIENT_ID=nihos-bookshelf-preview`,
        `MIKAKI_RP_KEY_ID=nihos-test-1`,
        `BOOKS_PUBLIC_ORIGIN=${workerUrl}`,
        `ALLOW_DIRECT_ID_TOKEN_LOGIN=1`,
        `ENABLE_FAULT_INJECTION=1`,
        `ADMIN_INGEST_TOKEN=${ADMIN_TOKEN}`,
      ].join("\n") + "\n",
      "utf8",
    );

    workerProc = spawn(
      "wrangler",
      ["dev", "--local", "--ip", "127.0.0.1", "--port", String(workerPort), "--persist-to", persistDir, "--env-file", envFile],
      { cwd: WORKER_ROOT, stdio: ["ignore", "pipe", "pipe"] },
    );
    let workerLogs = "";
    workerProc.stdout.on("data", (d) => (workerLogs += d.toString()));
    workerProc.stderr.on("data", (d) => (workerLogs += d.toString()));
    await waitForHealth(workerUrl);

    const pass = (name) => console.log(`PASS ${name}`);

    // 4. Bounded Aozora ingestion negative & positive checks.
    assert.throws(() => ingestEntry({ local_path: "https://evil.example/book.html" }), /arbitrary_url_forbidden/);
    assert.throws(() => ingestEntry({ local_path: "../outside.html" }), /path_traversal_forbidden/);
    assert.throws(
      () => ingestEntry({ local_path: "third_party/xy-reading/kusamakura.html", source_sha256: "0".repeat(64) }),
      /source_sha256_mismatch/,
    );
    const catalog = JSON.parse(fs.readFileSync(path.join(WORKER_ROOT, "catalog/aozora-catalog.json"), "utf8"));
    const kusa = ingestEntry(catalog.entries[0], REPO_ROOT);

    const ingestUrlReject = await fetch(`${workerUrl}/v1/admin/ingest`, {
      method: "POST",
      headers: { Authorization: `Bearer ${ADMIN_TOKEN}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ...kusa.doc, source_url: "https://example.com/arbitrary.html" }),
    });
    assert.equal(ingestUrlReject.status, 400);

    const ingestBadSha = await fetch(`${workerUrl}/v1/admin/ingest`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${ADMIN_TOKEN}`,
        "Content-Type": "application/json",
        "X-Expected-Content-SHA256": "f".repeat(64),
      },
      body: kusa.serialized,
    });
    assert.equal(ingestBadSha.status, 400);

    const ingestUnknown = await fetch(`${workerUrl}/v1/admin/ingest`, {
      method: "POST",
      headers: { Authorization: `Bearer ${ADMIN_TOKEN}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ...kusa.doc, book_id: "unlisted-book" }),
    });
    assert.equal(ingestUnknown.status, 403);

    const ingestOk = await fetch(`${workerUrl}/v1/admin/ingest`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${ADMIN_TOKEN}`,
        "Content-Type": "application/json",
        "X-Expected-Content-SHA256": kusa.content_sha256,
      },
      body: kusa.serialized,
    });
    assert.equal(ingestOk.status, 200);
    const catRes = await fetch(`${workerUrl}/v1/catalog`);
    const catJson = await catRes.json();
    assert.equal(catJson.books.length, 1);
    assert.equal(catJson.books[0].book_id, "kusamakura");
    assert.equal(catJson.books[0].content_sha256, kusa.content_sha256);
    pass("aozora_bounded_ingest_and_negatives");

    // 5. Mikaki OIDC owner logins for Alice & Bob.
    const makeIdToken = async (sub, sid, nonce, overrides = {}) => {
      const now = Math.floor(Date.now() / 1000);
      activeSessions.set(sid, { active: true, sub, exp: now + 3600 });
      return idp.signJwt(
        { alg: "ES256", typ: "JWT", kid: "mikaki-test-1" },
        { iss: idpOrigin, aud: "nihos-bookshelf-preview", sub, sid, nonce, iat: now, exp: now + 3600, ...overrides },
      );
    };

    const badIssToken = await makeIdToken("acct-alice", "sid-bad", "n-bad", { iss: "https://wrong.example" });
    const badLogin = await fetch(`${workerUrl}/v1/auth/owner/login`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id_token: badIssToken, expected_nonce: "n-bad" }),
    });
    assert.equal(badLogin.status, 401);

    const aliceIdTok = await makeIdToken("acct-alice", "sid-alice", "nonce-a");
    const aliceLogin = await (
      await fetch(`${workerUrl}/v1/auth/owner/login`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id_token: aliceIdTok, expected_nonce: "nonce-a" }),
      })
    ).json();
    assert.equal(aliceLogin.account_sub, "acct-alice");

    const bobIdTok = await makeIdToken("acct-bob", "sid-bob", "nonce-b");
    const bobLogin = await (
      await fetch(`${workerUrl}/v1/auth/owner/login`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id_token: bobIdTok, expected_nonce: "nonce-b" }),
      })
    ).json();
    assert.equal(bobLogin.account_sub, "acct-bob");
    pass("mikaki_oidc_login_and_issuer_rejection");

    // 6. DPoP device authorization flow for Alice & Bob.
    const pairDevice = async (ownerSessionToken, label) => {
      const devKey = await createEs256Identity();
      const startProof = await devKey.dpopProof("POST", `${workerUrl}/v1/auth/device/start`);
      const startRes = await fetch(`${workerUrl}/v1/auth/device/start`, {
        method: "POST",
        headers: { DPoP: startProof, "Content-Type": "application/json" },
        body: JSON.stringify({ device_label: label }),
      });
      assert.equal(startRes.status, 200);
      const asNonce = startRes.headers.get("DPoP-Nonce");
      const started = await startRes.json();

      // Token before approval fails with authorization_pending.
      const pendingProof = await devKey.dpopProof("POST", `${workerUrl}/v1/auth/device/token`, { nonce: asNonce });
      const pendingRes = await fetch(`${workerUrl}/v1/auth/device/token`, {
        method: "POST",
        headers: { DPoP: pendingProof, "Content-Type": "application/json" },
        body: JSON.stringify({ device_code: started.device_code }),
      });
      assert.equal(pendingRes.status, 400);

      // Owner approves user_code.
      const approveRes = await fetch(`${workerUrl}/v1/auth/device/approve`, {
        method: "POST",
        headers: { Authorization: `Bearer ${ownerSessionToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ user_code: started.user_code }),
      });
      assert.equal(approveRes.status, 200);

      // Wrong key cannot claim Alice's device_code.
      const rogueKey = await createEs256Identity();
      const rogueProof = await rogueKey.dpopProof("POST", `${workerUrl}/v1/auth/device/token`, { nonce: asNonce });
      const rogueRes = await fetch(`${workerUrl}/v1/auth/device/token`, {
        method: "POST",
        headers: { DPoP: rogueProof, "Content-Type": "application/json" },
        body: JSON.stringify({ device_code: started.device_code }),
      });
      assert.equal(rogueRes.status, 401);

      // Right key claims token.
      const tokProof = await devKey.dpopProof("POST", `${workerUrl}/v1/auth/device/token`, { nonce: asNonce });
      const tokRes = await fetch(`${workerUrl}/v1/auth/device/token`, {
        method: "POST",
        headers: { DPoP: tokProof, "Content-Type": "application/json" },
        body: JSON.stringify({ device_code: started.device_code }),
      });
      assert.equal(tokRes.status, 200);
      const rsNonce = tokRes.headers.get("DPoP-Nonce");
      const tokJson = await tokRes.json();
      assert.equal(tokJson.token_type, "DPoP");
      return { devKey, token: tokJson.access_token, deviceId: tokJson.device_id, rsNonce };
    };

    const alice = await pairDevice(aliceLogin.session_token, "alice-tab5");
    const bob = await pairDevice(bobLogin.session_token, "bob-tab5");
    pass("device_auth_dpop_pairing_and_wrong_key_reject");

    // 7. DPoP security negatives (missing nonce, replay jti, wrong htm, wrong ath, wrong key).
    const noNonceProof = await alice.devKey.dpopProof("GET", `${workerUrl}/v1/bookshelf/manifest`, {
      ath: sha256B64u(alice.token),
    });
    const noNonceRes = await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
      headers: { Authorization: `DPoP ${alice.token}`, DPoP: noNonceProof },
    });
    assert.equal(noNonceRes.status, 401);
    assert.match(noNonceRes.headers.get("WWW-Authenticate") ?? "", /use_dpop_nonce/);
    const rsNonce = noNonceRes.headers.get("DPoP-Nonce");

    const replayJti = `replay-${crypto.randomBytes(8).toString("hex")}`;
    const replayProof = await alice.devKey.dpopProof("GET", `${workerUrl}/v1/bookshelf/manifest`, {
      nonce: rsNonce,
      ath: sha256B64u(alice.token),
      jti: replayJti,
    });
    const r1 = await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
      headers: { Authorization: `DPoP ${alice.token}`, DPoP: replayProof },
    });
    assert.equal(r1.status, 200);
    const r2 = await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
      headers: { Authorization: `DPoP ${alice.token}`, DPoP: replayProof },
    });
    assert.equal(r2.status, 401);

    const wrongHtmProof = await alice.devKey.dpopProof("POST", `${workerUrl}/v1/bookshelf/manifest`, {
      nonce: rsNonce,
      ath: sha256B64u(alice.token),
    });
    assert.equal(
      (
        await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
          headers: { Authorization: `DPoP ${alice.token}`, DPoP: wrongHtmProof },
        })
      ).status,
      401,
    );
    const wrongAthProof = await alice.devKey.dpopProof("GET", `${workerUrl}/v1/bookshelf/manifest`, {
      nonce: rsNonce,
      ath: sha256B64u("wrong-token"),
    });
    assert.equal(
      (
        await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
          headers: { Authorization: `DPoP ${alice.token}`, DPoP: wrongAthProof },
        })
      ).status,
      401,
    );
    const bobKeyWithAliceTok = await bob.devKey.dpopProof("GET", `${workerUrl}/v1/bookshelf/manifest`, {
      nonce: rsNonce,
      ath: sha256B64u(alice.token),
    });
    assert.equal(
      (
        await fetch(`${workerUrl}/v1/bookshelf/manifest`, {
          headers: { Authorization: `DPoP ${alice.token}`, DPoP: bobKeyWithAliceTok },
        })
      ).status,
      401,
    );
    pass("dpop_nonce_replay_htm_ath_jkt_negatives");

    // 8. R2/D1 partial failures + idempotency + sync semantics + 304 + 409.
    const r2KeyForbid = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      body: { source: "catalog", r2_key: "accounts/other/secret.json" },
    });
    assert.equal(r2KeyForbid.res.status, 400);

    const r2Fail = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "X-Preview-Fault": "r2_put_fail", "Idempotency-Key": "idem-kusa-1" },
      body: { source: "catalog" },
    });
    assert.equal(r2Fail.res.status, 503);

    const d1Fail = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "X-Preview-Fault": "d1_put_fail", "Idempotency-Key": "idem-kusa-1" },
      body: { source: "catalog" },
    });
    assert.equal(d1Fail.res.status, 503);

    const manEmpty = await dpopFetch(workerUrl, "/v1/bookshelf/manifest", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
    });
    assert.equal((await manEmpty.res.json()).items.length, 0);

    const putOk = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "Idempotency-Key": "idem-kusa-1" },
      body: { source: "catalog" },
    });
    assert.equal(putOk.res.status, 200);
    const putJson = await putOk.res.json();
    assert.equal(putJson.revision, 1);
    assert.equal(putJson.content_sha256, kusa.content_sha256);

    // Idempotent retry replays without bumping revision or generation.
    const putReplay = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "Idempotency-Key": "idem-kusa-1" },
      body: { source: "catalog" },
    });
    assert.equal(putReplay.res.status, 200);
    assert.equal(putReplay.res.headers.get("Idempotency-Replayed"), "true");
    assert.equal((await putReplay.res.json()).revision, 1);

    // Manifest 200 + ETag -> 304 Not Modified.
    const man1 = await dpopFetch(workerUrl, "/v1/bookshelf/manifest", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
    });
    assert.equal(man1.res.status, 200);
    const etag1 = man1.res.headers.get("ETag");
    const man1Json = await man1.res.json();
    assert.equal(man1Json.generation, 1);
    assert.equal(man1Json.items.length, 1);
    const man304 = await dpopFetch(workerUrl, "/v1/bookshelf/manifest", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "If-None-Match": etag1 },
    });
    assert.equal(man304.res.status, 304);

    // Missing R2 content returns 503 (never empty 200); normal download verifies SHA-256.
    const missingContent = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/content", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "X-Preview-Fault": "r2_missing" },
    });
    assert.equal(missingContent.res.status, 503);

    const contentOk = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/content", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
    });
    assert.equal(contentOk.res.status, 200);
    const contentBuf = new Uint8Array(await contentOk.res.arrayBuffer());
    assert.equal(sha256Hex(contentBuf), kusa.content_sha256);

    // Progress update + 409 conflict on stale expected_revision.
    const progOk = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/progress", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "Idempotency-Key": "idem-prog-1" },
      body: { expected_revision: 1, section: 0, byte_offset: 120 },
    });
    assert.equal(progOk.res.status, 200);
    const progConflict = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/progress", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      body: { expected_revision: 1, section: 0, byte_offset: 240 },
    });
    assert.equal(progConflict.res.status, 409);
    assert.equal((await progConflict.res.json()).current.revision, 2);
    pass("sync_semantics_idempotency_304_409_and_put_faults");

    // 9. Cross-account isolation: Bob cannot access/modify/delete Alice's item or revoke Alice's device.
    const bobMan = await dpopFetch(workerUrl, "/v1/bookshelf/manifest", "GET", bob.devKey, {
      token: bob.token,
      nonce: rsNonce,
    });
    assert.equal((await bobMan.res.json()).items.length, 0);
    assert.equal(
      (
        await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/content", "GET", bob.devKey, {
          token: bob.token,
          nonce: rsNonce,
        })
      ).res.status,
      404,
    );
    assert.equal(
      (
        await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/progress", "PUT", bob.devKey, {
          token: bob.token,
          nonce: rsNonce,
          body: { expected_revision: 2, section: 0, byte_offset: 99 },
        })
      ).res.status,
      404,
    );
    assert.equal(
      (
        await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "DELETE", bob.devKey, {
          token: bob.token,
          nonce: rsNonce,
        })
      ).res.status,
      404,
    );
    assert.equal(
      (
        await fetch(`${workerUrl}/v1/devices/${alice.deviceId}/revoke`, {
          method: "POST",
          headers: { Authorization: `Bearer ${bobLogin.session_token}` },
        })
      ).status,
      404,
    );
    pass("cross_account_isolation");

    // 10. Deletion tombstone FIRST + R2 delete fault -> pending_r2_deletes GC drain + tombstone_wins.
    const delFailR2 = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura", "DELETE", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      headers: { "X-Preview-Fault": "r2_delete_fail", "Idempotency-Key": "idem-del-1" },
    });
    assert.equal(delFailR2.res.status, 200);
    const delJson = await delFailR2.res.json();
    assert.equal(delJson.deleted, true);
    assert.equal(delJson.gc_queued, true);

    const staleProgAfterDel = await dpopFetch(workerUrl, "/v1/bookshelf/items/kusamakura/progress", "PUT", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
      body: { expected_revision: 3, section: 0, byte_offset: 300 },
    });
    assert.equal(staleProgAfterDel.res.status, 409);
    assert.equal((await staleProgAfterDel.res.json()).error, "tombstone_wins");

    const gcRes = await fetch(`${workerUrl}/v1/admin/gc-r2`, {
      method: "POST",
      headers: { Authorization: `Bearer ${ADMIN_TOKEN}` },
    });
    assert.equal(gcRes.status, 200);
    const gcJson = await gcRes.json();
    assert.equal(gcJson.deleted, 1);
    assert.equal(gcJson.failed, 0);
    pass("tombstone_first_r2_delete_fault_and_gc");

    // 11. Owner revokes Alice's device -> immediate 401 device_revoked.
    const revRes = await fetch(`${workerUrl}/v1/devices/${alice.deviceId}/revoke`, {
      method: "POST",
      headers: { Authorization: `Bearer ${aliceLogin.session_token}` },
    });
    assert.equal(revRes.status, 200);
    const afterRev = await dpopFetch(workerUrl, "/v1/bookshelf/manifest", "GET", alice.devKey, {
      token: alice.token,
      nonce: rsNonce,
    });
    assert.equal(afterRev.res.status, 401);
    assert.equal((await afterRev.res.json()).error, "device_revoked");
    pass("device_revocation_enforcement");

    console.log("WORKER_PREVIEW_TESTS_PASS total=8 scope=local-miniflare-d1-r2");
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
