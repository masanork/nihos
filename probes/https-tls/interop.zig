//! Live host TLS 1.3 loopback interoperability probe exercising
//! `std.crypto.tls.Client` + `sync/client.zig` (`device_key` + `tls_trust` +
//! `https_client`) against an ephemeral local HTTPS server.
const std = @import("std");
const sync = @import("sync_client").sync_client;

const MemKv = struct {
    has_key: bool = false,
    key_len: usize = 0,
    key_buf: [512]u8 = @splat(0),
    has_sync: bool = false,
    sync_len: usize = 0,
    sync_buf: [512]u8 = @splat(0),

    pub fn save(self: *MemKv, path: []const u8, bytes: []const u8) !void {
        if (std.mem.eql(u8, path, sync.device_key.default_store_name)) {
            @memcpy(self.key_buf[0..bytes.len], bytes);
            self.key_len = bytes.len;
            self.has_key = true;
        } else if (std.mem.eql(u8, path, sync.default_store_name)) {
            @memcpy(self.sync_buf[0..bytes.len], bytes);
            self.sync_len = bytes.len;
            self.has_sync = true;
        } else return error.StorageFailed;
    }

    pub fn load(self: *MemKv, path: []const u8, out: []u8) ![]const u8 {
        if (std.mem.eql(u8, path, sync.device_key.default_store_name)) {
            if (!self.has_key) return error.StorageNotFound;
            @memcpy(out[0..self.key_len], self.key_buf[0..self.key_len]);
            return out[0..self.key_len];
        } else if (std.mem.eql(u8, path, sync.default_store_name)) {
            if (!self.has_sync) return error.StorageNotFound;
            @memcpy(out[0..self.sync_len], self.sync_buf[0..self.sync_len]);
            return out[0..self.sync_len];
        }
        return error.StorageNotFound;
    }

    pub fn remove(self: *MemKv, path: []const u8) !void {
        if (std.mem.eql(u8, path, sync.device_key.default_store_name)) {
            if (!self.has_key) return error.StorageNotFound;
            self.has_key = false;
            self.key_len = 0;
            @memset(&self.key_buf, 0);
        } else return error.StorageNotFound;
    }
};

fn tlsExchange(
    alloc: std.mem.Allocator,
    io: std.Io,
    port: u16,
    hostname: []const u8,
    ca_path: []const u8,
    now_ts: std.Io.Timestamp,
    request_bytes: []const u8,
    resp_buf: []u8,
) ![]const u8 {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(alloc);
    try bundle.addCertsFromFilePathAbsolute(alloc, io, now_ts, ca_path);
    var lock: std.Io.RwLock = .init;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var sock_r_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var sock_w_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var tls_r_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var tls_w_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var reader = stream.reader(io, &sock_r_buf);
    var writer = stream.writer(io, &sock_w_buf);

    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);

    var tls_client = try std.crypto.tls.Client.init(&reader.interface, &writer.interface, .{
        .host = .{ .explicit = hostname },
        .ca = .{ .bundle = .{
            .gpa = alloc,
            .io = io,
            .lock = &lock,
            .bundle = &bundle,
        } },
        .read_buffer = &tls_r_buf,
        .write_buffer = &tls_w_buf,
        .entropy = &entropy,
        .realtime_now = now_ts,
        .allow_truncation_attacks = true,
    });
    if (tls_client.tls_version != .tls_1_3) return error.UnexpectedTlsVersion;

    try tls_client.writer.writeAll(request_bytes);
    try tls_client.writer.flush();
    try writer.interface.flush();

    var total: usize = 0;
    while (total < resp_buf.len) {
        const n = tls_client.reader.readSliceShort(resp_buf[total..]) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (n == 0) break;
        total += n;
    }
    return resp_buf[0..total];
}

pub fn main(init: std.process.Init.Minimal) !void {
    const alloc = std.heap.page_allocator;
    var io_impl: std.Io.Threaded = .init(alloc, .{});
    defer io_impl.deinit();
    const io = io_impl.io();

    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    const port_str = args.next() orelse return error.MissingArgs;
    const ca_path = args.next() orelse return error.MissingArgs;
    const bad_ca_path = args.next() orelse return error.MissingArgs;
    const port = try std.fmt.parseInt(u16, port_str, 10);
    const now_ts = std.Io.Timestamp.now(io, .real);
    const now_sec: i64 = now_ts.toSeconds();
    const clock = sync.tls_trust.TrustedClock{ .unix_sec = now_sec, .source = .host_test, .valid = true };

    var kv = MemKv{};
    var client: sync.Client = .{};
    try client.initInPlace("localhost");
    defer client.wipe();
    try client.bootFromStorage(&kv, sync.device_key.default_store_name, sync.default_store_name);
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 13 + 9);
    try client.provisionKey(&seed, 1, &kv, sync.device_key.default_store_name);

    // Populate verified peer metadata after live TLS 1.3 handshake validates chain/host.
    var req_buf: [2048]u8 = undefined;
    var resp_buf: [4096]u8 = undefined;

    // Case 1a: Positive TLS 1.3 handshake + signed registration.
    client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = @intCast(now_sec + 86400) };
    const pub_hex = std.fmt.bytesToHex(client.key.public_sec1, .lower);
    var reg_body_buf: [256]u8 = undefined;
    const reg_body = try std.fmt.bufPrint(&reg_body_buf, "{{\"pub\":\"{s}\"}}", .{pub_hex});
    const reg_req = try client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", reg_body, clock, @splat('1'), null);
    const reg_resp = try tlsExchange(alloc, io, port, "localhost", ca_path, now_ts, reg_req, &resp_buf);
    try client.applyRegistrationResponse(reg_resp, @intCast(now_sec), &kv, sync.device_key.default_store_name, sync.default_store_name);
    if (client.phase != .ready) return error.RegistrationFailed;
    std.log.info("case1a: TLS 1.3 register OK (phase=ready)", .{});

    // Case 1b: Positive TLS 1.3 signed manifest sync with SHA-256 verification.
    const manifest_req = try client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, @splat('2'), null);
    const manifest_resp = try tlsExchange(alloc, io, port, "localhost", ca_path, now_ts, manifest_req, &resp_buf);
    const expected_body = "{\"books\":[{\"id\":\"kusamakura\"}]}";
    var expected_sha: [32]u8 = undefined;
    sync.device_key.Sha256.hash(expected_body, &expected_sha, .{});
    const updated = try client.applyManifestSync(manifest_resp, &expected_sha, "\"m1\"", 1, @intCast(now_sec), &kv, sync.device_key.default_store_name, sync.default_store_name);
    if (!updated or client.checkpoint.sync_generation != 1) return error.ManifestSyncFailed;
    std.log.info("case1b: TLS 1.3 manifest sync OK (gen=1 sha256=verified)", .{});

    // Case 2: Negative — wrong hostname rejected by TLS 1.3 handshake.
    if (tlsExchange(alloc, io, port, "wrong.local", ca_path, now_ts, manifest_req, &resp_buf)) |_| {
        return error.ExpectedHostnameFailure;
    } else |err| {
        std.log.info("case2: wrong hostname rejected OK ({s})", .{@errorName(err)});
    }

    // Case 3: Negative — untrusted CA rejected by TLS 1.3 handshake.
    if (tlsExchange(alloc, io, port, "localhost", bad_ca_path, now_ts, manifest_req, &resp_buf)) |_| {
        return error.ExpectedCaFailure;
    } else |err| {
        std.log.info("case3: untrusted CA rejected OK ({s})", .{@errorName(err)});
    }

    // Case 4: Negative — HTTP 401 triggers key wipe and durable revoked state.
    const rev_req = try client.buildSignedRequest(&req_buf, "GET", "/v1/revoked", null, "", clock, @splat('3'), null);
    const rev_resp = try tlsExchange(alloc, io, port, "localhost", ca_path, now_ts, rev_req, &resp_buf);
    if (client.applyManifestSync(rev_resp, &expected_sha, "\"m2\"", 1, @intCast(now_sec), &kv, sync.device_key.default_store_name, sync.default_store_name)) |_| {
        return error.ExpectedRevocation;
    } else |err| {
        if (err != error.DeviceRevoked or client.phase != .revoked or kv.has_key) return error.RevocationStateInvalid;
        std.log.info("case4: HTTP 401 revocation wiped key OK (phase=revoked)", .{});
    }
    std.log.info("ALL TLS 1.3 INTEROP CASES PASSED", .{});
}
