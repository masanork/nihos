#!/usr/bin/env node
/**
 * Generate an ES256/P-256 RP keypair for Mikaki confidential client registration.
 * - Refuses to write private key material inside tracked repository paths (only
 *   allows paths outside the repo root or inside `.wrangler/`).
 * - Writes private JWK with mode 0o600 and public registration JSON with zero `d` field.
 * - Never prints private key material to stdout.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WORKER_ROOT = path.resolve(HERE, "..");
const REPO_ROOT = path.resolve(WORKER_ROOT, "../..");

function parseArgs(argv) {
  const out = {
    outDir: "",
    sector: "nihos-preview.mikaki.org",
    kid: "",
    clientId: "",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--out-dir") out.outDir = argv[++i] ?? "";
    else if (a === "--sector") out.sector = argv[++i] ?? "";
    else if (a === "--kid") out.kid = argv[++i] ?? "";
    else if (a === "--client-id") out.clientId = argv[++i] ?? "";
    else throw new Error(`unknown_arg:${a}`);
  }
  if (!out.outDir) {
    throw new Error("usage: generate-rp-key.mjs --out-dir <dir-outside-repo> [--sector host] [--kid id] [--client-id uuid]");
  }
  return out;
}

function isSafeOutDir(dirPath) {
  const resolved = path.resolve(dirPath);
  const insideRepo = resolved === REPO_ROOT || resolved.startsWith(REPO_ROOT + path.sep);
  if (!insideRepo) return true;
  const rel = path.relative(REPO_ROOT, resolved).split(path.sep);
  return rel.includes(".wrangler");
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!/^[a-z0-9.\-]+$/i.test(args.sector) || !args.sector.includes(".")) {
    throw new Error("invalid_sector_identifier");
  }
  if (!isSafeOutDir(args.outDir)) {
    throw new Error("refusing_to_write_private_key_inside_tracked_repo");
  }
  const clientId = args.clientId || crypto.randomUUID();
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(clientId)) {
    throw new Error("invalid_uuidv4_client_id");
  }
  const today = new Date().toISOString().slice(0, 10).replace(/-/g, "");
  const kid = args.kid || `nihos-${args.sector.split(".")[0]}-${today}`;

  const { publicKey, privateKey } = crypto.generateKeyPairSync("ec", { namedCurve: "P-256" });
  const pubFull = publicKey.export({ format: "jwk" });
  const privFull = privateKey.export({ format: "jwk" });

  const pubJwk = { kty: "EC", crv: "P-256", x: pubFull.x, y: pubFull.y };
  const privJwk = { kty: "EC", crv: "P-256", x: privFull.x, y: privFull.y, d: privFull.d };

  // Exact 4-field schema required by mikaki/scripts/client-admin-store.ts.
  const publicReg = {
    client_id: clientId,
    sector_identifier: args.sector,
    redirect_uris: [`https://${args.sector}/oidc/callback`],
    key: {
      kid,
      jwk: pubJwk,
    },
  };
  const backchannelReg = {
    backchannel_logout_uri: `https://${args.sector}/backchannel`,
  };

  const outDir = path.resolve(args.outDir);
  fs.mkdirSync(outDir, { recursive: true, mode: 0o700 });
  const pubPath = path.join(outDir, "mikaki-rp-public.json");
  const bclPath = path.join(outDir, "mikaki-rp-backchannel.json");
  const privPath = path.join(outDir, "mikaki-rp-private.jwk.json");

  fs.writeFileSync(pubPath, JSON.stringify(publicReg, null, 2) + "\n", { encoding: "utf8", mode: 0o644 });
  fs.writeFileSync(bclPath, JSON.stringify(backchannelReg, null, 2) + "\n", { encoding: "utf8", mode: 0o644 });
  fs.writeFileSync(privPath, JSON.stringify(privJwk) + "\n", { encoding: "utf8", mode: 0o600 });
  fs.chmodSync(privPath, 0o600);

  console.log(
    JSON.stringify({
      generated: true,
      client_id: clientId,
      kid,
      sector_identifier: args.sector,
      public_file: pubPath,
      backchannel_file: bclPath,
      private_file: privPath,
    }),
  );
}

main();
