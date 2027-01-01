//! Host E2E Zig client exercising the real NIHOS-SYNC-1 state machine,
//! RFC 9449 DPoP proof signing (`dpop.zig`), HTTP/1.1 framing (`https_client.zig`),
//! durable key/checkpoint persistence, and offline `草枕` validation/pagination
//! (`src/xy/reader.zig`) against the isolated local Worker preview.
const std = @import("std");
const pkg = @import("sync_pkg");
const reader = @import("reader_pkg");
const sync = pkg.sync_client;
const dk = sync.device_key;
const dpop = sync.dpop;
const https = sync.https_client;

const FsKv = struct {
    io: std.Io,
    dir: []const u8,

    fn fullPath(self: *const FsKv, buf: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.dir, name });
    }

    pub fn save(self: *FsKv, name: []const u8, bytes: []const u8) !void {
        var pbuf: [512]u8 = undefined;
        const p = try self.fullPath(&pbuf, name);
        const file = try std.Io.Dir.cwd().createFile(self.io, p, .{ .truncate = true });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, bytes);
    }

    pub fn load(self: *FsKv, name: []const u8, out: []u8) ![]const u8 {
        var pbuf: [512]u8 = undefined;
        const p = try self.fullPath(&pbuf, name);
        const file = std.Io.Dir.cwd().openFile(self.io, p, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.StorageNotFound,
            else => return err,
        };
        defer file.close(self.io);
        const n = try file.readPositionalAll(self.io, out, 0);
        return out[0..n];
    }

    pub fn remove(self: *FsKv, name: []const u8) !void {
        var pbuf: [512]u8 = undefined;
        const p = try self.fullPath(&pbuf, name);
        std.Io.Dir.cwd().deleteFile(self.io, p) catch |err| switch (err) {
            error.FileNotFound => return error.StorageNotFound,
            else => return err,
        };
    }
};

fn readAllFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024));
}

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

fn printOut(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, fmt, args);
    try writeStdout(io, text);
}

fn dummyPeer() sync.tls_trust.VerifiedPeer {
    return .{
        .leaf_sha256 = @splat(1),
        .anchor_sha256 = @splat(2),
        .chain_depth = 2,
        .not_after = 2_000_000_000,
    };
}

fn parseHex32(hex: []const u8) ![32]u8 {
    if (hex.len != 64) return error.InvalidHex;
    var out: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, hex);
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) return error.InvalidArgs;

    const cmd = args[1];
    const state_dir = args[2];
    const host = args[3];
    var kv = FsKv{ .io = io, .dir = state_dir };
    var client: sync.Client = .{};
    try client.initInPlace(host);
    defer client.wipe();

    if (std.mem.eql(u8, cmd, "provision")) {
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        if (client.phase == .need_key) {
            var seed: [32]u8 = undefined;
            for (&seed, 0..) |*b, i| b.* = @truncate(i * 17 + 23);
            try client.provisionKey(&seed, 1, &kv, dk.default_store_name);
        }
        var jkt_buf: [43]u8 = undefined;
        const jkt = try dpop.computeJkt(&client.key.public_sec1, &jkt_buf);
        const kid = client.key.keyIdHex();
        try printOut(io, "PROVISIONED phase={s} key_id={s} jkt={s}\n", .{ @tagName(client.phase), &kid, jkt });
        return;
    }

    if (std.mem.eql(u8, cmd, "dpop-request")) {
        if (args.len < 12) return error.InvalidArgs;
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        client.active_peer = dummyPeer();
        const method = args[4];
        const path = args[5];
        const htu = args[6];
        const jti = args[7];
        const tok_arg = args[8];
        const nonce_arg = args[9];
        const now_sec = try std.fmt.parseInt(i64, args[10], 10);
        const body_arg = args[11];
        const extra_inm = if (args.len > 12) args[12] else "";
        const extra_idem = if (args.len > 13) args[13] else "";

        var extra_buf: [2]https.Header = undefined;
        var extra_count: usize = 0;
        if (extra_inm.len > 0) {
            extra_buf[extra_count] = .{ .name = "If-None-Match", .value = extra_inm };
            extra_count += 1;
        }
        if (extra_idem.len > 0) {
            extra_buf[extra_count] = .{ .name = "Idempotency-Key", .value = extra_idem };
            extra_count += 1;
        }

        const clock = sync.tls_trust.TrustedClock{ .unix_sec = now_sec, .source = .host_test, .valid = true };
        var req_buf: [4096]u8 = undefined;
        const req = try client.buildDpopRequest(
            &req_buf,
            method,
            path,
            htu,
            if (body_arg.len > 0) "application/json" else null,
            body_arg,
            clock,
            jti,
            if (tok_arg.len > 0) tok_arg else null,
            if (nonce_arg.len > 0) nonce_arg else null,
            extra_buf[0..extra_count],
            null,
        );
        try writeStdout(io, req);
        return;
    }

    if (std.mem.eql(u8, cmd, "mark-registered")) {
        if (args.len < 5) return error.InvalidArgs;
        const now_unix = try std.fmt.parseInt(u64, args[4], 10);
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        client.active_peer = dummyPeer();
        try client.applyRegistrationResponse("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}", now_unix, &kv, dk.default_store_name, sync.default_store_name);
        try printOut(io, "REGISTERED phase={s}\n", .{@tagName(client.phase)});
        return;
    }

    if (std.mem.eql(u8, cmd, "commit-manifest")) {
        if (args.len < 9) return error.InvalidArgs;
        const resp_path = args[4];
        const expected_sha = try parseHex32(args[5]);
        const etag = args[6];
        const book_count = try std.fmt.parseInt(u32, args[7], 10);
        const now_unix = try std.fmt.parseInt(u64, args[8], 10);
        const raw_resp = try readAllFile(io, gpa, resp_path);
        defer gpa.free(raw_resp);

        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        client.active_peer = dummyPeer();
        const updated = try client.applyManifestSync(raw_resp, &expected_sha, etag, book_count, now_unix, &kv, dk.default_store_name, sync.default_store_name);
        try printOut(io, "MANIFEST_COMMITTED updated={d} gen={d} etag={s}\n", .{ @intFromBool(updated), client.checkpoint.sync_generation, client.checkpoint.etagSlice() });
        return;
    }

    if (std.mem.eql(u8, cmd, "verify-offline-read")) {
        if (args.len < 6) return error.InvalidArgs;
        const book_path = args[4];
        const expected_sha_hex = args[5];
        const expected_sha = try parseHex32(expected_sha_hex);

        // Fresh client reload from durable state with NO network server running.
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        if (client.phase != .ready) return error.NotReadyOffline;

        const book_bytes = try readAllFile(io, gpa, book_path);
        defer gpa.free(book_bytes);
        var actual_sha: [32]u8 = undefined;
        dk.Sha256.hash(book_bytes, &actual_sha, .{});
        if (!std.mem.eql(u8, &actual_sha, &expected_sha)) return error.BookDigestMismatch;

        // Parse JSON and validate chapter 1 prose + ruby spans via real src/xy/reader.zig.
        const ParsedBook = struct {
            book_id: []const u8,
            title: []const u8,
            author: []const u8,
            sections: []const struct {
                title: []const u8,
                text: []const u8,
                ruby: []const struct {
                    start: u32,
                    end: u32,
                    text: []const u8,
                },
            },
        };
        const parsed = try std.json.parseFromSlice(ParsedBook, gpa, book_bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const ch1 = parsed.value.sections[0];
        if (!std.unicode.utf8ValidateSlice(ch1.text)) return error.InvalidUtf8;

        // Trim leading whitespace and build a bounded page excerpt for reader.validateBounded.
        const trimmed = std.mem.trimStart(u8, ch1.text, " \t\r\n");
        const trim_off: u32 = @intCast(ch1.text.len - trimmed.len);
        var page_end: usize = @min(trimmed.len, 360);
        while (page_end > 0 and (trimmed[page_end] & 0xc0) == 0x80) page_end -= 1;

        var spans: [64]reader.RubySpan = undefined;
        var span_count: usize = 0;
        var readings_buf: [1024]u8 = undefined;
        var readings_pos: usize = 0;
        for (ch1.ruby) |r| {
            if (r.start < trim_off) continue;
            const rs = r.start - trim_off;
            const re = r.end - trim_off;
            if (rs >= page_end) break;
            if (re > page_end) {
                page_end = rs;
                break;
            }
            if (span_count >= spans.len or readings_pos + r.text.len > readings_buf.len) break;
            @memcpy(readings_buf[readings_pos..][0..r.text.len], r.text);
            spans[span_count] = .{
                .base_start = rs,
                .base_end = re,
                .ruby_start = @intCast(readings_pos),
                .ruby_end = @intCast(readings_pos + r.text.len),
            };
            readings_pos += r.text.len;
            span_count += 1;
        }
        const page_text = trimmed[0..page_end];
        const page_readings = readings_buf[0..readings_pos];
        const active_spans = spans[0..span_count];
        try reader.validateBounded(4096, 1024, 64, page_text, page_readings, active_spans);
        const shorter_end = try reader.shorter(page_text, page_text.len, active_spans);
        try printOut(
            io,
            "OFFLINE_READ_OK book_id={s} sections={d} page_bytes={d} ruby_spans={d} shorter_end={d} gen={d}\n",
            .{ parsed.value.book_id, parsed.value.sections.len, page_text.len, active_spans.len, shorter_end, client.checkpoint.sync_generation },
        );
        return;
    }

    if (std.mem.eql(u8, cmd, "apply-revoke")) {
        if (args.len < 6) return error.InvalidArgs;
        const resp_path = args[4];
        const now_unix = try std.fmt.parseInt(u64, args[5], 10);
        const raw_resp = try readAllFile(io, gpa, resp_path);
        defer gpa.free(raw_resp);
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        client.active_peer = dummyPeer();
        const dummy_sha: [32]u8 = @splat(0);
        if (client.applyManifestSync(raw_resp, &dummy_sha, "\"rev\"", 0, now_unix, &kv, dk.default_store_name, sync.default_store_name)) |_| {
            return error.RevokeIgnored;
        } else |err| {
            if (err != error.DeviceRevoked or client.phase != .revoked) return err;
        }
        try printOut(io, "REVOKED_WIPED phase={s}\n", .{@tagName(client.phase)});
        return;
    }

    if (std.mem.eql(u8, cmd, "assert-revoked")) {
        try client.bootFromStorage(&kv, dk.default_store_name, sync.default_store_name);
        if (client.phase != .revoked or client.has_key) return error.NotRevoked;
        var tmp_buf: [1024]u8 = undefined;
        const clock = sync.tls_trust.TrustedClock{ .unix_sec = 1798800000, .source = .host_test, .valid = true };
        if (client.buildDpopRequest(&tmp_buf, "GET", "/v1/bookshelf/manifest", "http://127.0.0.1/v1/bookshelf/manifest", null, "", clock, "jti-after-revoke", "tok", "n", &.{}, null)) |_| {
            return error.RevokedClientSigned;
        } else |err| {
            if (err != error.DeviceRevoked) return err;
        }
        try printOut(io, "REVOKED_PERSISTED phase=revoked fail_closed=1\n", .{});
        return;
    }

    return error.UnknownCommand;
}
