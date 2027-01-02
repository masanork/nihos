#!/usr/bin/env node
/**
 * Seed pinned Aozora catalog entries into a deployed bookshelf Worker preview/prod.
 * - Requires HTTPS origin (unless --allow-http-localhost for local smoke testing).
 * - Reads ADMIN_INGEST_TOKEN strictly from process.env (never CLI arguments).
 * - Verifies GET /v1/catalog readback matches the exact computed content_sha256.
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ingestEntry } from "./ingest-aozora.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WORKER_ROOT = path.resolve(HERE, "..");
const REPO_ROOT = path.resolve(WORKER_ROOT, "../..");
const CATALOG_PATH = path.join(WORKER_ROOT, "catalog/aozora-catalog.json");

function parseArgs(argv) {
  const out = { origin: "", allowHttpLocalhost: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--origin") out.origin = (argv[++i] ?? "").replace(/\/+$/, "");
    else if (a === "--allow-http-localhost") out.allowHttpLocalhost = true;
    else throw new Error(`unknown_arg:${a}`);
  }
  if (!out.origin) {
    throw new Error("usage: ADMIN_INGEST_TOKEN=... seed-remote-catalog.mjs --origin <https://...>");
  }
  const u = new URL(out.origin);
  const isLocal = u.hostname === "127.0.0.1" || u.hostname === "localhost";
  if (u.protocol !== "https:" && !(out.allowHttpLocalhost && isLocal && u.protocol === "http:")) {
    throw new Error("https_origin_required");
  }
  return out;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const token = process.env.ADMIN_INGEST_TOKEN ?? "";
  if (token.length < 16) {
    throw new Error("ADMIN_INGEST_TOKEN_env_required_min_16_chars");
  }
  const catalog = JSON.parse(fs.readFileSync(CATALOG_PATH, "utf8"));
  if (catalog.schema !== "nihos-aozora-catalog-v1" || !Array.isArray(catalog.entries)) {
    throw new Error("invalid_catalog_schema");
  }

  const expected = new Map();
  for (const entry of catalog.entries) {
    const bundle = ingestEntry(entry, REPO_ROOT);
    const res = await fetch(`${args.origin}/v1/admin/ingest`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        "X-Expected-Content-SHA256": bundle.content_sha256,
      },
      body: bundle.serialized,
    });
    if (!res.ok) {
      const txt = await res.text();
      throw new Error(`ingest_failed:${entry.book_id}:${res.status}:${txt}`);
    }
    const json = await res.json();
    if (json.content_sha256 !== bundle.content_sha256) {
      throw new Error(`ingest_digest_mismatch:${entry.book_id}`);
    }
    expected.set(entry.book_id, bundle.content_sha256);
    console.log(`SEEDED book_id=${entry.book_id} bytes=${bundle.bytes} content_sha256=${bundle.content_sha256}`);
  }

  const catRes = await fetch(`${args.origin}/v1/catalog`);
  if (!catRes.ok) {
    throw new Error(`catalog_readback_failed:${catRes.status}`);
  }
  const catJson = await catRes.json();
  for (const [bookId, sha] of expected) {
    const found = (catJson.books ?? []).find((b) => b.book_id === bookId);
    if (!found || found.content_sha256 !== sha) {
      throw new Error(`catalog_verify_mismatch:${bookId}`);
    }
  }
  console.log(`SEED_VERIFY_OK origin=${args.origin} books=${expected.size}`);
}

main().catch((err) => {
  console.error(err.message || err);
  process.exit(1);
});
