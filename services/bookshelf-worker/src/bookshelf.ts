import aozoraCatalog from "../catalog/aozora-catalog.json";
import {
  errorResponse,
  jsonResponse,
  readBoundedBytes,
  readBoundedJson,
  sha256Hex,
  timingSafeEqualStr,
} from "./crypto";
import { authenticateDevice } from "./mikaki_auth";

const MAX_INGEST_BYTES = 2 * 1024 * 1024;
const MAX_NOTE_BYTES = 64 * 1024;
const MAX_SECTIONS = 64;
const MAX_RUBIES_PER_SECTION = 4096;

interface CatalogEntrySpec {
  book_id: string;
  title: string;
  author: string;
  source_url: string;
  source_sha256: string;
  rights: Record<string, unknown>;
  attribution: Record<string, unknown>;
}

interface CatalogBookRow {
  book_id: string;
  catalog_version: number;
  title: string;
  author: string;
  rights_json: string;
  attribution_json: string;
  source_sha256: string;
  content_sha256: string;
  bytes: number;
  r2_key: string;
  ingested_at: number;
}

interface ShelfItemRow {
  account_sub: string;
  book_id: string;
  revision: number;
  deleted: number;
  content_sha256: string;
  bytes: number;
  r2_key: string;
  reading_cursor_json: string;
  updated_at: number;
}

interface AccountRow {
  account_sub: string;
  shelf_generation: number;
}

interface IdempotencyRow {
  response_status: number;
  response_body: string;
}

interface PendingDeleteRow {
  r2_key: string;
  attempts: number;
}

function nowSec(): number {
  return Math.floor(Date.now() / 1000);
}

function isValidBookId(bookId: string): boolean {
  return /^[a-z0-9][a-z0-9\-_]{0,63}$/.test(bookId);
}

function faultHeader(request: Request, env: Env): string | null {
  if (env.ENABLE_FAULT_INJECTION !== "1") return null;
  return request.headers.get("X-Preview-Fault");
}

function requireAdmin(request: Request, env: Env): Response | null {
  const configured = env.ADMIN_INGEST_TOKEN;
  if (!configured || configured.length < 16) {
    return errorResponse("admin_disabled", 503, "admin_token_not_configured");
  }
  const auth = request.headers.get("Authorization");
  if (!auth || !auth.startsWith("Bearer ")) {
    return errorResponse("unauthorized", 401);
  }
  const provided = auth.slice(7).trim();
  if (!timingSafeEqualStr(provided, configured)) {
    return errorResponse("unauthorized", 401);
  }
  return null;
}

async function checkIdempotency(
  db: D1Database,
  accountSub: string,
  idemKey: string | null,
): Promise<{ keyHash: string | null; cached: Response | null }> {
  if (!idemKey || idemKey.length < 4 || idemKey.length > 128) {
    return { keyHash: null, cached: null };
  }
  const keyHash = await sha256Hex(idemKey);
  const row = await db
    .prepare(
      "SELECT response_status, response_body FROM idempotency_keys WHERE account_sub = ?1 AND key_hash = ?2",
    )
    .bind(accountSub, keyHash)
    .first<IdempotencyRow>();
  if (!row) {
    return { keyHash, cached: null };
  }
  return {
    keyHash,
    cached: new Response(row.response_body, {
      status: row.response_status,
      headers: {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "no-store",
        "Idempotency-Replayed": "true",
      },
    }),
  };
}

function parseIfMatchRevision(headerVal: string | null): number | null {
  if (!headerVal) return null;
  const cleaned = headerVal.trim().replace(/^W\//, "").replace(/^"|"$/g, "");
  if (!/^[0-9]+$/.test(cleaned)) return null;
  const n = Number(cleaned);
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}

/** GET /v1/catalog — Public-domain ingested catalog listing with provenance & rights. */
export async function handleListCatalog(env: Env): Promise<Response> {
  const res = await env.DB.prepare(
    "SELECT book_id, catalog_version, title, author, rights_json, attribution_json, source_sha256, content_sha256, bytes, ingested_at " +
      "FROM catalog_books ORDER BY book_id ASC",
  ).all<CatalogBookRow>();
  const books = (res.results ?? []).map((row) => ({
    book_id: row.book_id,
    catalog_version: row.catalog_version,
    title: row.title,
    author: row.author,
    rights: JSON.parse(row.rights_json) as Record<string, unknown>,
    attribution: JSON.parse(row.attribution_json) as Record<string, unknown>,
    source_sha256: row.source_sha256,
    content_sha256: row.content_sha256,
    bytes: row.bytes,
    ingested_at: row.ingested_at,
  }));
  return jsonResponse({ catalog_version: 1, books });
}

/** POST /v1/admin/ingest — Bounded ingestion restricted to pinned catalog entries (no URL fetch). */
export async function handleAdminIngest(request: Request, env: Env): Promise<Response> {
  const denied = requireAdmin(request, env);
  if (denied) return denied;

  let rawBytes: Uint8Array;
  try {
    rawBytes = await readBoundedBytes(request, MAX_INGEST_BYTES);
  } catch {
    return errorResponse("payload_too_large", 413);
  }
  let doc: Record<string, unknown>;
  try {
    doc = JSON.parse(new TextDecoder().decode(rawBytes)) as Record<string, unknown>;
  } catch {
    return errorResponse("invalid_json", 400);
  }
  if ("source_url" in doc && typeof doc.source_url === "string" && doc.source_url.startsWith("http")) {
    // Reject arbitrary URL ingestion requests; Worker only accepts pinned pre-verified bundles.
    return errorResponse("url_fetch_forbidden", 400, "only_pinned_local_bundles_accepted");
  }
  const bookId = doc.book_id;
  if (typeof bookId !== "string" || !isValidBookId(bookId)) {
    return errorResponse("invalid_book_id", 400);
  }
  const catalogEntries = aozoraCatalog.entries as CatalogEntrySpec[];
  const spec = catalogEntries.find((e) => e.book_id === bookId);
  if (!spec) {
    return errorResponse("unknown_catalog_entry", 403, "book_not_in_pinned_catalog");
  }
  if (doc.schema !== "nihos-book-v1") {
    return errorResponse("invalid_schema", 400);
  }
  if (doc.source_sha256 !== spec.source_sha256) {
    return errorResponse("source_digest_mismatch", 400);
  }
  const sections = doc.sections;
  if (!Array.isArray(sections) || sections.length === 0 || sections.length > MAX_SECTIONS) {
    return errorResponse("invalid_sections", 400);
  }
  for (const s of sections) {
    if (typeof s !== "object" || s === null) return errorResponse("invalid_section_entry", 400);
    const sec = s as Record<string, unknown>;
    if (typeof sec.title !== "string" || typeof sec.text !== "string") {
      return errorResponse("invalid_section_fields", 400);
    }
    if (sec.ruby !== undefined) {
      if (!Array.isArray(sec.ruby) || sec.ruby.length > MAX_RUBIES_PER_SECTION) {
        return errorResponse("invalid_ruby_bounds", 400);
      }
    }
  }

  const expectedContentSha = request.headers.get("X-Expected-Content-SHA256");
  const canonicalBytes = new TextEncoder().encode(JSON.stringify(doc));
  if (canonicalBytes.byteLength > MAX_INGEST_BYTES) {
    return errorResponse("payload_too_large", 413);
  }
  const contentSha256 = await sha256Hex(canonicalBytes);
  if (expectedContentSha && expectedContentSha !== contentSha256) {
    return errorResponse("content_digest_mismatch", 400);
  }
  const r2Key = `books/catalog/${bookId}/${contentSha256}.json`;
  await env.BOOKS_BUCKET.put(r2Key, canonicalBytes, {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    customMetadata: { book_id: bookId, sha256: contentSha256 },
  });

  const now = nowSec();
  await env.DB.prepare(
    "INSERT INTO catalog_books(book_id, catalog_version, title, author, rights_json, attribution_json, source_sha256, content_sha256, bytes, r2_key, ingested_at) " +
      "VALUES (?1, 1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10) " +
      "ON CONFLICT(book_id) DO UPDATE SET catalog_version = catalog_version + 1, content_sha256 = excluded.content_sha256, " +
      "bytes = excluded.bytes, r2_key = excluded.r2_key, ingested_at = excluded.ingested_at",
  )
    .bind(
      spec.book_id,
      spec.title,
      spec.author,
      JSON.stringify(spec.rights),
      JSON.stringify(spec.attribution),
      spec.source_sha256,
      contentSha256,
      canonicalBytes.byteLength,
      r2Key,
      now,
    )
    .run();

  return jsonResponse({
    ingested: true,
    book_id: spec.book_id,
    content_sha256: contentSha256,
    bytes: canonicalBytes.byteLength,
  });
}

/** GET /v1/bookshelf/manifest — Account-isolated manifest with ETag / 304 & SHA-256. */
export async function handleGetManifest(request: Request, env: Env): Promise<Response> {
  const auth = await authenticateDevice(request, env, "bookshelf_manifest");
  if (auth instanceof Response) return auth;
  const { device, nextNonce } = auth;

  const account = await env.DB.prepare(
    "SELECT account_sub, shelf_generation FROM accounts WHERE account_sub = ?1",
  )
    .bind(device.accountSub)
    .first<AccountRow>();
  const generation = account?.shelf_generation ?? 0;

  const rowsRes = await env.DB.prepare(
    "SELECT account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at " +
      "FROM shelf_items WHERE account_sub = ?1 ORDER BY book_id ASC",
  )
    .bind(device.accountSub)
    .all<ShelfItemRow>();
  const rows = rowsRes.results ?? [];

  const items = rows
    .filter((r) => r.deleted === 0)
    .map((r) => ({
      book_id: r.book_id,
      revision: r.revision,
      content_sha256: r.content_sha256,
      bytes: r.bytes,
      reading_cursor: JSON.parse(r.reading_cursor_json) as Record<string, unknown>,
      updated_at: r.updated_at,
    }));
  const tombstones = rows
    .filter((r) => r.deleted !== 0)
    .map((r) => ({
      book_id: r.book_id,
      revision: r.revision,
      deleted_at: r.updated_at,
    }));

  const payload = JSON.stringify({
    schema: "nihos-manifest-v1",
    account_sub: device.accountSub,
    generation,
    items,
    tombstones,
  });
  const bodySha = await sha256Hex(payload);
  const etag = `"g${generation}-${bodySha.slice(0, 16)}"`;
  const headers: Record<string, string> = {
    ETag: etag,
    "X-Content-SHA256": bodySha,
    "DPoP-Nonce": nextNonce,
  };

  const inm = request.headers.get("If-None-Match");
  if (inm && inm.trim() === etag) {
    return new Response(null, { status: 304, headers });
  }
  return new Response(payload, {
    status: 200,
    headers: {
      ...headers,
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

/** PUT /v1/bookshelf/items/:bookId — Two-phase R2->D1 commit with rollback on D1 fault. */
export async function handlePutItem(
  request: Request,
  env: Env,
  bookId: string,
): Promise<Response> {
  if (!isValidBookId(bookId)) {
    return errorResponse("invalid_book_id", 400);
  }
  const auth = await authenticateDevice(request, env, "bookshelf_put_item");
  if (auth instanceof Response) return auth;
  const { device, nextNonce } = auth;
  const baseHeaders = { "DPoP-Nonce": nextNonce };

  const idemHeader = request.headers.get("Idempotency-Key");
  const { keyHash, cached } = await checkIdempotency(env.DB, device.accountSub, idemHeader);
  if (cached) {
    cached.headers.set("DPoP-Nonce", nextNonce);
    return cached;
  }

  let body: Record<string, unknown>;
  try {
    body = await readBoundedJson(request, MAX_NOTE_BYTES + 4096);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_or_oversized_body", baseHeaders);
  }
  if ("r2_key" in body) {
    return errorResponse("forbidden_field", 400, "client_cannot_specify_r2_key", baseHeaders);
  }

  const expectedRev =
    typeof body.expected_revision === "number" && Number.isSafeInteger(body.expected_revision)
      ? body.expected_revision
      : parseIfMatchRevision(request.headers.get("If-Match"));

  const existing = await env.DB.prepare(
    "SELECT account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at " +
      "FROM shelf_items WHERE account_sub = ?1 AND book_id = ?2",
  )
    .bind(device.accountSub, bookId)
    .first<ShelfItemRow>();
  const currentRev = existing?.revision ?? 0;
  if (expectedRev !== null && expectedRev !== currentRev) {
    return errorResponse("conflict", 409, "revision_mismatch", {
      ...baseHeaders,
      "X-Conflict-Revision": String(currentRev),
    });
  }

  let contentBytes: Uint8Array;
  let contentSha256: string;
  if (body.source === "catalog") {
    const cat = await env.DB.prepare(
      "SELECT book_id, content_sha256, bytes, r2_key FROM catalog_books WHERE book_id = ?1",
    )
      .bind(bookId)
      .first<CatalogBookRow>();
    if (!cat) {
      return errorResponse("not_found", 404, "catalog_book_not_found", baseHeaders);
    }
    const obj = await env.BOOKS_BUCKET.get(cat.r2_key);
    if (!obj) {
      return errorResponse("storage_unavailable", 503, "catalog_object_missing", baseHeaders);
    }
    contentBytes = new Uint8Array(await obj.arrayBuffer());
    contentSha256 = await sha256Hex(contentBytes);
    if (contentSha256 !== cat.content_sha256) {
      return errorResponse("integrity_error", 503, "catalog_digest_mismatch", baseHeaders);
    }
  } else if (body.source === "note" && typeof body.text === "string") {
    const encoded = new TextEncoder().encode(body.text);
    if (encoded.byteLength > MAX_NOTE_BYTES) {
      return errorResponse("payload_too_large", 413, "note_exceeds_limit", baseHeaders);
    }
    const noteDoc = JSON.stringify({
      schema: "nihos-note-v1",
      book_id: bookId,
      title: typeof body.title === "string" ? body.title.slice(0, 128) : bookId,
      text: body.text,
    });
    contentBytes = new TextEncoder().encode(noteDoc);
    contentSha256 = await sha256Hex(contentBytes);
  } else {
    return errorResponse("invalid_request", 400, "unsupported_source", baseHeaders);
  }

  const subHash = (await sha256Hex(device.accountSub)).slice(0, 24);
  const accountR2Key = `accounts/${subHash}/items/${bookId}/${contentSha256}.json`;
  const fault = faultHeader(request, env);

  // Phase 1: Write immutable content-addressed object to R2 first.
  if (fault === "r2_put_fail") {
    return errorResponse("storage_unavailable", 503, "injected_r2_put_failure", baseHeaders);
  }
  await env.BOOKS_BUCKET.put(accountR2Key, contentBytes, {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    customMetadata: { account_sub_hash: subHash, book_id: bookId, sha256: contentSha256 },
  });

  const now = nowSec();
  const nextRev = currentRev + 1;
  const responseObj = {
    book_id: bookId,
    revision: nextRev,
    deleted: false,
    content_sha256: contentSha256,
    bytes: contentBytes.byteLength,
    updated_at: now,
  };
  const responseBody = JSON.stringify(responseObj);

  // Phase 2: Atomic D1 commit (shelf_items + shelf_generation + idempotency).
  try {
    if (fault === "d1_put_fail") {
      throw new Error("injected_d1_commit_failure");
    }
    const stmts: D1PreparedStatement[] = [
      env.DB.prepare(
        "INSERT INTO accounts(account_sub, shelf_generation, updated_at) VALUES (?1, 1, ?2) " +
          "ON CONFLICT(account_sub) DO UPDATE SET shelf_generation = shelf_generation + 1, updated_at = excluded.updated_at",
      ).bind(device.accountSub, now),
      env.DB.prepare(
        "INSERT INTO shelf_items(account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at) " +
          "VALUES (?1, ?2, ?3, 0, ?4, ?5, ?6, '{}', ?7) " +
          "ON CONFLICT(account_sub, book_id) DO UPDATE SET revision = excluded.revision, deleted = 0, " +
          "content_sha256 = excluded.content_sha256, bytes = excluded.bytes, r2_key = excluded.r2_key, updated_at = excluded.updated_at",
      ).bind(device.accountSub, bookId, nextRev, contentSha256, contentBytes.byteLength, accountR2Key, now),
    ];
    if (keyHash) {
      stmts.push(
        env.DB.prepare(
          "INSERT INTO idempotency_keys(account_sub, key_hash, method, path, response_status, response_body, created_at) " +
            "VALUES (?1, ?2, 'PUT', ?3, 200, ?4, ?5)",
        ).bind(device.accountSub, keyHash, `/v1/bookshelf/items/${bookId}`, responseBody, now),
      );
    }
    await env.DB.batch(stmts);
  } catch {
    // Roll back orphan R2 object when D1 commit fails.
    try {
      await env.BOOKS_BUCKET.delete(accountR2Key);
    } catch {
      await env.DB.prepare(
        "INSERT INTO pending_r2_deletes(r2_key, created_at, attempts) VALUES (?1, ?2, 0) " +
          "ON CONFLICT(r2_key) DO NOTHING",
      )
        .bind(accountR2Key, now)
        .run();
    }
    return errorResponse("commit_failed", 503, "d1_commit_rolled_back", baseHeaders);
  }

  return jsonResponse(responseObj, 200, {
    ...baseHeaders,
    ETag: `"${nextRev}"`,
    "X-Content-SHA256": contentSha256,
  });
}

/** PUT /v1/bookshelf/items/:bookId/progress — Optimistic concurrency + tombstone wins. */
export async function handlePutProgress(
  request: Request,
  env: Env,
  bookId: string,
): Promise<Response> {
  if (!isValidBookId(bookId)) return errorResponse("invalid_book_id", 400);
  const auth = await authenticateDevice(request, env, "bookshelf_put_progress");
  if (auth instanceof Response) return auth;
  const { device, nextNonce } = auth;
  const baseHeaders = { "DPoP-Nonce": nextNonce };

  const { keyHash, cached } = await checkIdempotency(
    env.DB,
    device.accountSub,
    request.headers.get("Idempotency-Key"),
  );
  if (cached) {
    cached.headers.set("DPoP-Nonce", nextNonce);
    return cached;
  }

  let body: Record<string, unknown>;
  try {
    body = await readBoundedJson(request, 4096);
  } catch {
    return errorResponse("invalid_request", 400, "invalid_json", baseHeaders);
  }
  const expectedRev = body.expected_revision;
  if (typeof expectedRev !== "number" || !Number.isSafeInteger(expectedRev)) {
    return errorResponse("invalid_request", 400, "missing_expected_revision", baseHeaders);
  }
  const existing = await env.DB.prepare(
    "SELECT account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at " +
      "FROM shelf_items WHERE account_sub = ?1 AND book_id = ?2",
  )
    .bind(device.accountSub, bookId)
    .first<ShelfItemRow>();
  if (!existing) {
    return errorResponse("not_found", 404, "item_not_found", baseHeaders);
  }
  if (existing.deleted !== 0) {
    return jsonResponse(
      {
        error: "tombstone_wins",
        current: { book_id: existing.book_id, revision: existing.revision, deleted: true },
      },
      409,
      baseHeaders,
    );
  }
  if (existing.revision !== expectedRev) {
    return jsonResponse(
      {
        error: "conflict",
        current: {
          book_id: existing.book_id,
          revision: existing.revision,
          deleted: false,
          reading_cursor: JSON.parse(existing.reading_cursor_json) as Record<string, unknown>,
        },
      },
      409,
      baseHeaders,
    );
  }

  const cursor = {
    section: typeof body.section === "number" ? Math.max(0, Math.floor(body.section)) : 0,
    byte_offset: typeof body.byte_offset === "number" ? Math.max(0, Math.floor(body.byte_offset)) : 0,
  };
  const nextRev = existing.revision + 1;
  const now = nowSec();
  const responseObj = { book_id: bookId, revision: nextRev, reading_cursor: cursor, updated_at: now };
  const responseBody = JSON.stringify(responseObj);

  const stmts: D1PreparedStatement[] = [
    env.DB.prepare(
      "UPDATE accounts SET shelf_generation = shelf_generation + 1, updated_at = ?2 WHERE account_sub = ?1",
    ).bind(device.accountSub, now),
    env.DB.prepare(
      "UPDATE shelf_items SET revision = ?3, reading_cursor_json = ?4, updated_at = ?5 " +
        "WHERE account_sub = ?1 AND book_id = ?2 AND revision = ?6 AND deleted = 0",
    ).bind(device.accountSub, bookId, nextRev, JSON.stringify(cursor), now, existing.revision),
  ];
  if (keyHash) {
    stmts.push(
      env.DB.prepare(
        "INSERT INTO idempotency_keys(account_sub, key_hash, method, path, response_status, response_body, created_at) " +
          "VALUES (?1, ?2, 'PUT', ?3, 200, ?4, ?5)",
      ).bind(device.accountSub, keyHash, `/v1/bookshelf/items/${bookId}/progress`, responseBody, now),
    );
  }
  await env.DB.batch(stmts);
  return jsonResponse(responseObj, 200, { ...baseHeaders, ETag: `"${nextRev}"` });
}

/** DELETE /v1/bookshelf/items/:bookId — D1 tombstone FIRST, then R2 delete (GC queue on fault). */
export async function handleDeleteItem(
  request: Request,
  env: Env,
  bookId: string,
): Promise<Response> {
  if (!isValidBookId(bookId)) return errorResponse("invalid_book_id", 400);
  const auth = await authenticateDevice(request, env, "bookshelf_delete_item");
  if (auth instanceof Response) return auth;
  const { device, nextNonce } = auth;
  const baseHeaders = { "DPoP-Nonce": nextNonce };

  const { keyHash, cached } = await checkIdempotency(
    env.DB,
    device.accountSub,
    request.headers.get("Idempotency-Key"),
  );
  if (cached) {
    cached.headers.set("DPoP-Nonce", nextNonce);
    return cached;
  }

  const existing = await env.DB.prepare(
    "SELECT account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at " +
      "FROM shelf_items WHERE account_sub = ?1 AND book_id = ?2",
  )
    .bind(device.accountSub, bookId)
    .first<ShelfItemRow>();
  if (!existing) {
    return errorResponse("not_found", 404, "item_not_found", baseHeaders);
  }
  const expectedRev = parseIfMatchRevision(request.headers.get("If-Match"));
  if (expectedRev !== null && expectedRev !== existing.revision) {
    return jsonResponse(
      { error: "conflict", current: { book_id: bookId, revision: existing.revision, deleted: existing.deleted !== 0 } },
      409,
      baseHeaders,
    );
  }

  const now = nowSec();
  const nextRev = existing.deleted !== 0 ? existing.revision : existing.revision + 1;
  const fault = faultHeader(request, env);
  let r2DeleteQueued = false;

  // Phase 1: D1 tombstone FIRST so no dangling metadata pointer can remain.
  const responseObj = { book_id: bookId, revision: nextRev, deleted: true, updated_at: now };
  const stmts: D1PreparedStatement[] = [
    env.DB.prepare(
      "UPDATE accounts SET shelf_generation = shelf_generation + 1, updated_at = ?2 WHERE account_sub = ?1",
    ).bind(device.accountSub, now),
    env.DB.prepare(
      "UPDATE shelf_items SET revision = ?3, deleted = 1, updated_at = ?4 WHERE account_sub = ?1 AND book_id = ?2",
    ).bind(device.accountSub, bookId, nextRev, now),
  ];
  if (keyHash) {
    stmts.push(
      env.DB.prepare(
        "INSERT INTO idempotency_keys(account_sub, key_hash, method, path, response_status, response_body, created_at) " +
          "VALUES (?1, ?2, 'DELETE', ?3, 200, ?4, ?5)",
      ).bind(device.accountSub, keyHash, `/v1/bookshelf/items/${bookId}`, JSON.stringify(responseObj), now),
    );
  }
  await env.DB.batch(stmts);

  // Phase 2: Best-effort R2 delete; enqueue for GC on partial failure.
  try {
    if (fault === "r2_delete_fail") {
      throw new Error("injected_r2_delete_failure");
    }
    await env.BOOKS_BUCKET.delete(existing.r2_key);
  } catch {
    r2DeleteQueued = true;
    await env.DB.prepare(
      "INSERT INTO pending_r2_deletes(r2_key, created_at, attempts) VALUES (?1, ?2, 1) " +
        "ON CONFLICT(r2_key) DO UPDATE SET attempts = attempts + 1",
    )
      .bind(existing.r2_key, now)
      .run();
  }

  return jsonResponse({ ...responseObj, gc_queued: r2DeleteQueued }, 200, baseHeaders);
}

/** GET /v1/bookshelf/items/:bookId/content — Stream account-owned R2 content with SHA-256. */
export async function handleGetContent(
  request: Request,
  env: Env,
  bookId: string,
): Promise<Response> {
  if (!isValidBookId(bookId)) return errorResponse("invalid_book_id", 400);
  const auth = await authenticateDevice(request, env, "bookshelf_get_content");
  if (auth instanceof Response) return auth;
  const { device, nextNonce } = auth;
  const baseHeaders = { "DPoP-Nonce": nextNonce };

  const row = await env.DB.prepare(
    "SELECT account_sub, book_id, revision, deleted, content_sha256, bytes, r2_key, reading_cursor_json, updated_at " +
      "FROM shelf_items WHERE account_sub = ?1 AND book_id = ?2 AND deleted = 0",
  )
    .bind(device.accountSub, bookId)
    .first<ShelfItemRow>();
  if (!row) {
    return errorResponse("not_found", 404, "item_not_found", baseHeaders);
  }
  if (faultHeader(request, env) === "r2_missing") {
    return errorResponse("storage_unavailable", 503, "content_object_missing", baseHeaders);
  }
  const obj = await env.BOOKS_BUCKET.get(row.r2_key);
  if (!obj) {
    return errorResponse("storage_unavailable", 503, "content_object_missing", baseHeaders);
  }
  return new Response(obj.body, {
    status: 200,
    headers: {
      ...baseHeaders,
      "Content-Type": "application/json; charset=utf-8",
      "Content-Length": String(obj.size),
      "X-Content-SHA256": row.content_sha256,
      ETag: `"${row.revision}"`,
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

/** POST /v1/admin/gc-r2 — Drain pending R2 deletes after partial failure. */
export async function handleAdminGcR2(request: Request, env: Env): Promise<Response> {
  const denied = requireAdmin(request, env);
  if (denied) return denied;

  const res = await env.DB.prepare(
    "SELECT r2_key, attempts FROM pending_r2_deletes ORDER BY created_at ASC LIMIT 20",
  ).all<PendingDeleteRow>();
  const rows = res.results ?? [];
  let deleted = 0;
  let failed = 0;
  for (const row of rows) {
    try {
      await env.BOOKS_BUCKET.delete(row.r2_key);
      await env.DB.prepare("DELETE FROM pending_r2_deletes WHERE r2_key = ?1")
        .bind(row.r2_key)
        .run();
      deleted += 1;
    } catch {
      await env.DB.prepare("UPDATE pending_r2_deletes SET attempts = attempts + 1 WHERE r2_key = ?1")
        .bind(row.r2_key)
        .run();
      failed += 1;
    }
  }
  return jsonResponse({ processed: rows.length, deleted, failed });
}
