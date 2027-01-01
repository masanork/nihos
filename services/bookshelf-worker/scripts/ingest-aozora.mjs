#!/usr/bin/env node
/**
 * Bounded offline Aozora ingestion pipeline for nihos bookshelf preview.
 * - Reads ONLY pinned local files declared in catalog/aozora-catalog.json.
 * - Rejects arbitrary URLs, path traversal, symlinks, SHA-256 mismatch, and oversized input/output.
 * - Converts Shift_JIS Aozora HTML (with ruby & JIS X 0213 gaiji) into deterministic nihos-book-v1 JSON.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WORKER_ROOT = path.resolve(HERE, "..");
const REPO_ROOT = path.resolve(WORKER_ROOT, "../..");
const CATALOG_PATH = path.join(WORKER_ROOT, "catalog/aozora-catalog.json");
const OUT_DIR = path.join(WORKER_ROOT, "catalog/generated");
const EMU_EXCERPT_PATH = path.join(REPO_ROOT, "probes/sync-client/kusamakura_excerpt.zig");

const MAX_INPUT_BYTES = 2 * 1024 * 1024;
const MAX_OUTPUT_BYTES = 2 * 1024 * 1024;
const MAX_SECTIONS = 64;
const MAX_RUBIES_PER_SECTION = 4096;

const utf8 = new TextEncoder();
const sjis = new TextDecoder("shift_jis");
const eucjp = new TextDecoder("euc-jp");

function sha256Hex(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

function decodeHtmlEntities(s) {
  return s
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&#x([0-9a-fA-F]+);/g, (_m, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/&#([0-9]+);/g, (_m, d) => String.fromCodePoint(parseInt(d, 10)));
}

function decodeGaiji(src, alt) {
  const m = /([12])-(\d{2})-(\d{2})/.exec(src);
  if (m) {
    const plane = Number(m[1]);
    const row = Number(m[2]);
    const cell = Number(m[3]);
    const raw =
      plane === 2
        ? new Uint8Array([0x8f, row + 160, cell + 160])
        : new Uint8Array([row + 160, cell + 160]);
    const decoded = eucjp.decode(raw);
    if (decoded && !decoded.includes("\uFFFD")) {
      return decoded;
    }
  }
  return alt || "［外字］";
}

function parseAttr(attrStr, name) {
  const re = new RegExp(`${name}\\s*=\\s*"([^"]*)"`, "i");
  const m = re.exec(attrStr);
  return m ? decodeHtmlEntities(m[1]) : "";
}

function parseAozoraHtml(html) {
  const startMatch = /<div\s+class="main_text">/i.exec(html);
  if (!startMatch) throw new Error("missing_main_text_div");
  const afterStart = html.slice(startMatch.index + startMatch[0].length);
  const endMatch = /<div\s+class="bibliographical_information">/i.exec(afterStart);
  const bodyHtml = endMatch ? afterStart.slice(0, endMatch.index) : afterStart;

  const parts = [];
  const rubies = [];
  const chapters = [];
  let byteLen = 0;
  let inRt = false;
  let inRp = false;
  let inHeading = false;
  let baseStart = 0;
  let reading = "";
  let heading = "";

  const append = (text) => {
    if (!text) return;
    parts.push(text);
    byteLen += utf8.encode(text).byteLength;
  };

  const tokenRe = /(<\/?[a-zA-Z0-9]+[^>]*>|[^<]+)/g;
  let match;
  while ((match = tokenRe.exec(bodyHtml)) !== null) {
    const tok = match[1];
    if (tok.startsWith("<")) {
      const close = tok.startsWith("</");
      const nameMatch = /^<\/?([a-zA-Z0-9]+)/.exec(tok);
      if (!nameMatch) continue;
      const tag = nameMatch[1].toLowerCase();
      if (!close) {
        if (tag === "ruby") {
          baseStart = byteLen;
        } else if (tag === "rt") {
          inRt = true;
          reading = "";
        } else if (tag === "rp") {
          inRp = true;
        } else if (tag === "br") {
          append("\n");
        } else if (tag === "h4") {
          inHeading = true;
          heading = "";
        } else if (tag === "img") {
          const src = parseAttr(tok, "src");
          const alt = parseAttr(tok, "alt");
          append(decodeGaiji(src, alt));
        }
      } else {
        if (tag === "rt") {
          inRt = false;
          rubies.push({ start: baseStart, end: byteLen, text: reading });
        } else if (tag === "rp") {
          inRp = false;
        } else if (tag === "h4") {
          inHeading = false;
          chapters.push({ title: heading.trim(), start: byteLen });
        }
      }
    } else {
      const text = decodeHtmlEntities(tok);
      if (inRt) {
        reading += text;
      } else if (inHeading) {
        heading += text;
      } else if (!inRp) {
        append(text.replace(/[\r\n]/g, ""));
      }
    }
  }

  const fullBytes = utf8.encode(parts.join(""));
  const utf8Dec = new TextDecoder("utf-8", { fatal: true });
  const sections = [];
  for (let i = 0; i < chapters.length; i++) {
    const ch = chapters[i];
    const start = ch.start;
    const end = i + 1 < chapters.length ? chapters[i + 1].start : fullBytes.byteLength;
    const secText = utf8Dec.decode(fullBytes.subarray(start, end));
    const secRuby = rubies
      .filter((r) => r.start >= start && r.end <= end && r.end > r.start)
      .map((r) => ({ start: r.start - start, end: r.end - start, text: r.text }));
    if (secRuby.length > MAX_RUBIES_PER_SECTION) {
      throw new Error(`ruby_bound_exceeded_in_section_${i}`);
    }
    sections.push({ title: ch.title, text: secText, ruby: secRuby });
  }
  if (sections.length === 0 || sections.length > MAX_SECTIONS) {
    throw new Error(`invalid_section_count:${sections.length}`);
  }
  return sections;
}

export function ingestEntry(entry, repoRoot = REPO_ROOT) {
  if (typeof entry.local_path !== "string" || /^https?:\/\//i.test(entry.local_path)) {
    throw new Error("arbitrary_url_forbidden");
  }
  if (entry.local_path.includes("..") || path.isAbsolute(entry.local_path)) {
    throw new Error("path_traversal_forbidden");
  }
  const absPath = path.resolve(repoRoot, entry.local_path);
  if (!absPath.startsWith(repoRoot + path.sep)) {
    throw new Error("path_outside_repo");
  }
  const stat = fs.lstatSync(absPath);
  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error("symlink_or_nonfile_forbidden");
  }
  if (stat.size > MAX_INPUT_BYTES) {
    throw new Error("input_too_large");
  }
  const raw = fs.readFileSync(absPath);
  const actualSha = sha256Hex(raw);
  if (actualSha !== entry.source_sha256) {
    throw new Error(`source_sha256_mismatch:${actualSha}`);
  }
  const sections = parseAozoraHtml(sjis.decode(raw));
  const doc = {
    schema: "nihos-book-v1",
    book_id: entry.book_id,
    title: entry.title,
    author: entry.author,
    source_sha256: entry.source_sha256,
    rights: entry.rights,
    attribution: entry.attribution,
    sections,
  };
  const serialized = JSON.stringify(doc);
  const outBytes = utf8.encode(serialized);
  if (outBytes.byteLength > MAX_OUTPUT_BYTES) {
    throw new Error("output_too_large");
  }
  return {
    doc,
    serialized,
    bytes: outBytes.byteLength,
    content_sha256: sha256Hex(outBytes),
  };
}

function writeEmuExcerpt(bookDoc) {
  const ch1 = bookDoc.sections[0];
  const text = ch1.text.trimStart();
  const trimOffset = utf8.encode(ch1.text).byteLength - utf8.encode(text).byteLength;
  const maxExcerptBytes = 360;
  // Cut cleanly at a UTF-8 character and ruby span boundary.
  const fullBytes = utf8.encode(text);
  let cut = Math.min(maxExcerptBytes, fullBytes.byteLength);
  while (cut > 0 && (fullBytes[cut] & 0xc0) === 0x80) cut -= 1;
  const adjustedRubies = ch1.ruby
    .map((r) => ({ start: r.start - trimOffset, end: r.end - trimOffset, text: r.text }))
    .filter((r) => r.start >= 0 && r.start < cut);
  for (const r of adjustedRubies) {
    if (r.end > cut) cut = r.start;
  }
  const excerptBytes = fullBytes.subarray(0, cut);
  const excerptText = new TextDecoder("utf-8", { fatal: true }).decode(excerptBytes);
  const keptRubies = adjustedRubies.filter((r) => r.end <= cut).slice(0, 12);

  let readingBytes = "";
  const spanLines = [];
  let rOff = 0;
  for (const r of keptRubies) {
    const rb = utf8.encode(r.text);
    spanLines.push(
      `    .{ .base_start = ${r.start}, .base_end = ${r.end}, .ruby_start = ${rOff}, .ruby_end = ${rOff + rb.byteLength} },`,
    );
    readingBytes += r.text;
    rOff += rb.byteLength;
  }

  const zigSrc = [
    "//! Generated from pinned third_party/xy-reading/kusamakura.html by services/bookshelf-worker/scripts/ingest-aozora.mjs.",
    "//! Public domain in Japan (Natsume Soseki). Attribution retained in catalog/aozora-catalog.json.",
    'const reader = @import("reader_pkg");',
    "",
    `pub const book_id = ${JSON.stringify(bookDoc.book_id)};`,
    `pub const chapter_title = ${JSON.stringify(ch1.title)};`,
    `pub const excerpt_text = ${JSON.stringify(excerptText)};`,
    `pub const excerpt_readings = ${JSON.stringify(readingBytes)};`,
    "pub const excerpt_spans = [_]reader.RubySpan{",
    ...spanLines,
    "};",
    "",
  ].join("\n");
  fs.writeFileSync(EMU_EXCERPT_PATH, zigSrc, "utf8");
}

function main() {
  const catalog = JSON.parse(fs.readFileSync(CATALOG_PATH, "utf8"));
  if (catalog.schema !== "nihos-aozora-catalog-v1" || !Array.isArray(catalog.entries)) {
    throw new Error("invalid_catalog_schema");
  }
  fs.mkdirSync(OUT_DIR, { recursive: true });
  for (const entry of catalog.entries) {
    const result = ingestEntry(entry);
    const outFile = path.join(OUT_DIR, `${entry.book_id}.json`);
    const metaFile = path.join(OUT_DIR, `${entry.book_id}.meta.json`);
    fs.writeFileSync(outFile, result.serialized, "utf8");
    fs.writeFileSync(
      metaFile,
      JSON.stringify(
        {
          book_id: entry.book_id,
          source_sha256: entry.source_sha256,
          content_sha256: result.content_sha256,
          bytes: result.bytes,
          sections: result.doc.sections.length,
        },
        null,
        2,
      ) + "\n",
      "utf8",
    );
    console.log(
      `INGESTED book_id=${entry.book_id} sections=${result.doc.sections.length} bytes=${result.bytes} content_sha256=${result.content_sha256}`,
    );
    if (entry.book_id === "kusamakura") {
      writeEmuExcerpt(result.doc);
      console.log(`WROTE_EMU_EXCERPT ${EMU_EXCERPT_PATH}`);
    }
  }
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  main();
}
