//! Versioned cloud sync client state machine (`NIHOS-SYNC-1`) composing
//! P-256 device identity (`device_key.zig`), X.509/hostname/clock trust
//! verification (`tls_trust.zig`), and bounded HTTP/1.1 framing
//! (`https_client.zig`).
//!
//! Pure Zig, allocation-free, RV32 freestanding compatible. Fails closed on
//! unqualified clock, unverified TLS, key loss, key-epoch mismatch, manifest
//! digest mismatch, storage failure mid-commit, or server revocation.
const std = @import("std");
pub const device_key = @import("../security/device_key.zig");
pub const dpop = @import("../security/dpop.zig");
pub const tls_trust = @import("../security/tls_trust.zig");
pub const https_client = @import("../net/https_client.zig");

pub const record_version: u8 = 1;
pub const ascii_header = "NIHOS-SYNC-1\n";
pub const binary_record_bytes: usize = 144;
pub const ascii_record_bytes: usize = ascii_header.len + binary_record_bytes * 2 + 1;
pub const default_store_name = "sync-state.v1";
pub const max_host_bytes: usize = 128;
pub const max_etag_bytes: usize = 64;

const binary_magic: [16]u8 = "NIHOS-SYNC-1\x00\x00\x00\x00".*;
const hex_digits = "0123456789abcdef";

pub const Error = error{
    InvalidHost,
    InvalidState,
    InvalidRecord,
    ChecksumMismatch,
    KeyLost,
    KeyEpochMismatch,
    KeyUnavailable,
    TlsNotVerified,
    DeviceRevoked,
    ClientFaulted,
    DigestMismatch,
    IncompleteBody,
    HttpRejected,
    BufferTooSmall,
    EtagTooLong,
};

pub const Phase = enum(u8) {
    uninitialized = 0,
    need_key = 1,
    need_registration = 2,
    ready = 3,
    syncing = 4,
    revoked = 5,
    faulted = 6,
};

fn encodeHexLower(src: []const u8, dst: []u8) void {
    for (src, 0..) |b, i| {
        dst[i * 2] = hex_digits[b >> 4];
        dst[i * 2 + 1] = hex_digits[b & 0x0f];
    }
}

fn hexNibbleLower(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

fn decodeHexLower(src: []const u8, dst: []u8) Error!void {
    if (src.len != dst.len * 2) return error.InvalidRecord;
    for (dst, 0..) |*out, i| {
        const hi = hexNibbleLower(src[i * 2]) orelse return error.InvalidRecord;
        const lo = hexNibbleLower(src[i * 2 + 1]) orelse return error.InvalidRecord;
        out.* = (hi << 4) | lo;
    }
}

fn isValidHost(host: []const u8) bool {
    if (host.len == 0 or host.len > max_host_bytes) return false;
    for (host) |b| {
        if (b <= 0x20 or b >= 0x7f) return false;
    }
    return true;
}

pub const Checkpoint = struct {
    version: u8 = record_version,
    registered: bool = false,
    revoked: bool = false,
    key_epoch: u32 = 0,
    sync_generation: u64 = 0,
    last_sync_unix: u64 = 0,
    etag_len: u8 = 0,
    etag: [max_etag_bytes]u8 = @splat(0),
    last_manifest_sha256: [32]u8 = @splat(0),
    books_synced: u32 = 0,

    pub fn etagSlice(self: *const Checkpoint) []const u8 {
        return self.etag[0..self.etag_len];
    }

    /// Encode checkpoint as fixed-length lowercase hex `NIHOS-SYNC-1` record with CRC32.
    /// Binary layout (144 bytes):
    ///   [0..16]    magic "NIHOS-SYNC-1\0\0\0\0"
    ///   [16]       version (u8)
    ///   [17]       flags (bit0 = registered, bit1 = revoked)
    ///   [18]       etag_len (u8, <= 64)
    ///   [19]       reserved (0)
    ///   [20..24]   key_epoch (u32 LE)
    ///   [24..32]   sync_generation (u64 LE)
    ///   [32..40]   last_sync_unix (u64 LE)
    ///   [40..44]   books_synced (u32 LE)
    ///   [44..76]   last_manifest_sha256 (32 B)
    ///   [76..140]  etag (64 B, zero-padded)
    ///   [140..144] CRC32(binary[0..140]) (u32 LE)
    pub fn encodeRecord(self: *const Checkpoint, out: *[ascii_record_bytes]u8) void {
        var bin: [binary_record_bytes]u8 = @splat(0);
        @memcpy(bin[0..16], &binary_magic);
        bin[16] = self.version;
        bin[17] = (@as(u8, @intFromBool(self.registered))) | (@as(u8, @intFromBool(self.revoked)) << 1);
        bin[18] = self.etag_len;
        std.mem.writeInt(u32, bin[20..24], self.key_epoch, .little);
        std.mem.writeInt(u64, bin[24..32], self.sync_generation, .little);
        std.mem.writeInt(u64, bin[32..40], self.last_sync_unix, .little);
        std.mem.writeInt(u32, bin[40..44], self.books_synced, .little);
        @memcpy(bin[44..76], &self.last_manifest_sha256);
        @memcpy(bin[76..140], &self.etag);
        const crc = std.hash.Crc32.hash(bin[0..140]);
        std.mem.writeInt(u32, bin[140..144], crc, .little);

        @memcpy(out[0..ascii_header.len], ascii_header);
        encodeHexLower(&bin, out[ascii_header.len..][0 .. binary_record_bytes * 2]);
        out[ascii_record_bytes - 1] = '\n';
    }

    pub fn decodeRecord(encoded: []const u8) Error!Checkpoint {
        if (encoded.len != ascii_record_bytes) return error.InvalidRecord;
        if (!std.mem.startsWith(u8, encoded, ascii_header)) return error.InvalidRecord;
        if (encoded[ascii_record_bytes - 1] != '\n') return error.InvalidRecord;

        var bin: [binary_record_bytes]u8 = undefined;
        try decodeHexLower(encoded[ascii_header.len .. encoded.len - 1], &bin);
        if (!std.mem.eql(u8, bin[0..16], &binary_magic)) return error.InvalidRecord;
        if (bin[16] != record_version) return error.InvalidRecord;
        const flags = bin[17];
        if (flags & ~@as(u8, 0x03) != 0) return error.InvalidRecord;
        const etag_len = bin[18];
        if (etag_len > max_etag_bytes or bin[19] != 0) return error.InvalidRecord;
        const stored_crc = std.mem.readInt(u32, bin[140..144], .little);
        if (std.hash.Crc32.hash(bin[0..140]) != stored_crc) return error.ChecksumMismatch;

        var cp = Checkpoint{
            .version = bin[16],
            .registered = (flags & 0x01) != 0,
            .revoked = (flags & 0x02) != 0,
            .key_epoch = std.mem.readInt(u32, bin[20..24], .little),
            .sync_generation = std.mem.readInt(u64, bin[24..32], .little),
            .last_sync_unix = std.mem.readInt(u64, bin[32..40], .little),
            .books_synced = std.mem.readInt(u32, bin[40..44], .little),
            .etag_len = etag_len,
        };
        @memcpy(&cp.last_manifest_sha256, bin[44..76]);
        @memcpy(&cp.etag, bin[76..140]);
        return cp;
    }

    pub fn saveToStorage(self: *const Checkpoint, storage_client: anytype, path: []const u8) !void {
        var buf: [ascii_record_bytes]u8 = undefined;
        self.encodeRecord(&buf);
        try storage_client.save(path, &buf);
    }

    pub fn loadFromStorage(storage_client: anytype, path: []const u8) !Checkpoint {
        var buf: [ascii_record_bytes]u8 = undefined;
        const loaded = try storage_client.load(path, &buf);
        return decodeRecord(loaded);
    }
};

pub const Client = struct {
    phase: Phase = .uninitialized,
    checkpoint: Checkpoint = .{},
    key: device_key.KeyPair = .{},
    has_key: bool = false,
    active_peer: ?tls_trust.VerifiedPeer = null,
    host: [max_host_bytes]u8 = @splat(0),
    host_len: u8 = 0,

    pub fn initInPlace(self: *Client, host: []const u8) Error!void {
        if (!isValidHost(host)) return error.InvalidHost;
        self.phase = .uninitialized;
        self.checkpoint = .{};
        self.key.wipe();
        self.has_key = false;
        self.active_peer = null;
        @memset(&self.host, 0);
        @memcpy(self.host[0..host.len], host);
        self.host_len = @intCast(host.len);
    }

    pub fn hostSlice(self: *const Client) []const u8 {
        return self.host[0..self.host_len];
    }

    pub fn wipe(self: *Client) void {
        self.key.wipe();
        self.has_key = false;
        self.active_peer = null;
    }

    /// Reconcile durable device key and sync checkpoint across reboots.
    /// Fails closed on key loss, epoch mismatch, or record corruption.
    pub fn bootFromStorage(
        self: *Client,
        storage_client: anytype,
        key_path: []const u8,
        sync_path: []const u8,
    ) !void {
        self.wipe();
        var loaded_cp: ?Checkpoint = null;
        if (Checkpoint.loadFromStorage(storage_client, sync_path)) |cp| {
            loaded_cp = cp;
        } else |err| switch (err) {
            error.StorageNotFound => loaded_cp = null,
            else => {
                self.phase = .faulted;
                return err;
            },
        }

        if (loaded_cp) |cp| {
            self.checkpoint = cp;
            if (cp.revoked) {
                self.phase = .revoked;
                return;
            }
        } else {
            self.checkpoint = .{};
        }

        if (device_key.loadFromStorage(storage_client, key_path)) |kp| {
            if (self.checkpoint.registered and kp.epoch != self.checkpoint.key_epoch) {
                var tmp = kp;
                tmp.wipe();
                self.phase = .faulted;
                return error.KeyEpochMismatch;
            }
            self.key = kp;
            self.has_key = true;
            self.phase = if (self.checkpoint.registered) .ready else .need_registration;
        } else |err| switch (err) {
            error.StorageNotFound => {
                if (self.checkpoint.registered) {
                    self.phase = .faulted;
                    return error.KeyLost;
                }
                self.phase = .need_key;
            },
            else => {
                self.phase = .faulted;
                return err;
            },
        }
    }

    pub fn provisionKey(
        self: *Client,
        seed: *const [32]u8,
        epoch: u32,
        storage_client: anytype,
        key_path: []const u8,
    ) !void {
        if (self.phase != .need_key) return error.InvalidState;
        var kp = try device_key.KeyPair.generate(seed, epoch);
        errdefer kp.wipe();
        try device_key.saveToStorage(storage_client, key_path, &kp);
        self.key = kp;
        self.has_key = true;
        self.phase = .need_registration;
    }

    pub fn beginTlsSession(
        self: *Client,
        trust_store: *const tls_trust.TrustStore,
        leaf_der: []const u8,
        intermediates_der: []const []const u8,
        clock: tls_trust.TrustedClock,
    ) tls_trust.Error!tls_trust.VerifiedPeer {
        const peer = try trust_store.verifyServerChain(leaf_der, intermediates_der, self.hostSlice(), clock);
        self.active_peer = peer;
        return peer;
    }

    pub fn endTlsSession(self: *Client) void {
        self.active_peer = null;
    }

    pub fn buildSignedRequest(
        self: *const Client,
        out_buf: []u8,
        method: []const u8,
        path: []const u8,
        content_type: ?[]const u8,
        body: []const u8,
        clock: tls_trust.TrustedClock,
        nonce_hex: [32]u8,
        noise: ?[32]u8,
    ) ![]const u8 {
        if (self.phase == .revoked) return error.DeviceRevoked;
        if (self.phase == .faulted) return error.ClientFaulted;
        if (self.active_peer == null) return error.TlsNotVerified;
        if (!self.has_key) return error.KeyUnavailable;
        const now_sec = try clock.requireValid();

        var body_hash: [32]u8 = undefined;
        device_key.Sha256.hash(body, &body_hash, .{});
        const sig = try self.key.signAuthRequest(method, path, @intCast(now_sec), &body_hash, noise);
        return https_client.formatRequest(out_buf, .{
            .method = method,
            .host = self.hostSlice(),
            .path = path,
            .content_type = content_type,
            .body = body,
            .auth = .{
                .key_id_hex = self.key.keyIdHex(),
                .timestamp_unix = @intCast(now_sec),
                .nonce_hex = nonce_hex,
                .sig_raw = sig,
            },
        });
    }

    pub fn buildDpopRequest(
        self: *const Client,
        out_buf: []u8,
        method: []const u8,
        path: []const u8,
        htu: []const u8,
        content_type: ?[]const u8,
        body: []const u8,
        clock: tls_trust.TrustedClock,
        jti: []const u8,
        access_token: ?[]const u8,
        dpop_nonce: ?[]const u8,
        extra_headers: []const https_client.Header,
        noise: ?[32]u8,
    ) ![]const u8 {
        if (self.phase == .revoked) return error.DeviceRevoked;
        if (self.phase == .faulted) return error.ClientFaulted;
        if (self.active_peer == null) return error.TlsNotVerified;
        if (!self.has_key) return error.KeyUnavailable;
        const now_sec = try clock.requireValid();

        var ath_buf: [43]u8 = undefined;
        const ath: ?[]const u8 = if (access_token) |tok|
            try dpop.computeAth(tok, &ath_buf)
        else
            null;

        var proof_buf: [dpop.max_proof_bytes]u8 = undefined;
        const proof = try dpop.buildProof(&proof_buf, &self.key, .{
            .htm = method,
            .htu = htu,
            .iat = @intCast(now_sec),
            .jti = jti,
            .nonce = dpop_nonce,
            .ath = ath,
            .noise = noise,
        });

        var auth_hdr_buf: [300]u8 = undefined;
        var hdrs: [8]https_client.Header = undefined;
        var count: usize = 0;
        hdrs[count] = .{ .name = "DPoP", .value = proof };
        count += 1;
        if (access_token) |tok| {
            const prefix = "DPoP ";
            if (prefix.len + tok.len > auth_hdr_buf.len) return error.BufferTooSmall;
            @memcpy(auth_hdr_buf[0..prefix.len], prefix);
            @memcpy(auth_hdr_buf[prefix.len..][0..tok.len], tok);
            hdrs[count] = .{ .name = "Authorization", .value = auth_hdr_buf[0 .. prefix.len + tok.len] };
            count += 1;
        }
        if (extra_headers.len > hdrs.len - count) return error.BufferTooSmall;
        for (extra_headers) |eh| {
            hdrs[count] = eh;
            count += 1;
        }

        return https_client.formatRequest(out_buf, .{
            .method = method,
            .host = self.hostSlice(),
            .path = path,
            .content_type = content_type,
            .body = body,
            .headers = hdrs[0..count],
        });
    }

    pub fn classifyAuthChallenge(raw_response: []const u8) enum { ok, use_dpop_nonce, revoked, other_error } {
        const parsed = https_client.parseResponseHead(raw_response, 65536) catch return .other_error;
        if (parsed.status_code < 400) return .ok;
        if (parsed.status_code == 401 or parsed.status_code == 403) {
            if (https_client.findHeader(raw_response, parsed, "www-authenticate")) |wa| {
                if (std.mem.indexOf(u8, wa, "use_dpop_nonce") != null) return .use_dpop_nonce;
            }
            return .revoked;
        }
        return .other_error;
    }

    pub fn applyRegistrationResponse(
        self: *Client,
        raw_response: []const u8,
        now_unix: u64,
        storage_client: anytype,
        key_path: []const u8,
        sync_path: []const u8,
    ) !void {
        if (self.phase != .need_registration) return error.InvalidState;
        if (self.active_peer == null) return error.TlsNotVerified;
        const parsed = try https_client.parseResponseHead(raw_response, 4096);
        if (parsed.status_code == 401 or parsed.status_code == 403) {
            try self.revokeDevice(storage_client, key_path, sync_path);
            return error.DeviceRevoked;
        }
        if (parsed.status_code != 200 and parsed.status_code != 201) return error.HttpRejected;

        var next = self.checkpoint;
        next.registered = true;
        next.revoked = false;
        next.key_epoch = self.key.epoch;
        next.last_sync_unix = now_unix;
        // Persist checkpoint before mutating live state so a write fault rolls back cleanly.
        try next.saveToStorage(storage_client, sync_path);
        self.checkpoint = next;
        self.phase = .ready;
    }

    pub fn applyManifestSync(
        self: *Client,
        raw_response: []const u8,
        expected_sha256: *const [32]u8,
        etag: []const u8,
        book_count: u32,
        now_unix: u64,
        storage_client: anytype,
        key_path: []const u8,
        sync_path: []const u8,
    ) !bool {
        if (self.phase != .ready and self.phase != .syncing) return error.InvalidState;
        if (self.active_peer == null) return error.TlsNotVerified;
        if (etag.len > max_etag_bytes) return error.EtagTooLong;

        const parsed = try https_client.parseResponseHead(raw_response, 65536);
        if (parsed.status_code == 401 or parsed.status_code == 403) {
            try self.revokeDevice(storage_client, key_path, sync_path);
            return error.DeviceRevoked;
        }
        if (parsed.status_code == 304) {
            var next = self.checkpoint;
            next.last_sync_unix = now_unix;
            try next.saveToStorage(storage_client, sync_path);
            self.checkpoint = next;
            self.phase = .ready;
            return false;
        }
        if (parsed.status_code != 200) return error.HttpRejected;

        const body = raw_response[parsed.body_offset..];
        if (parsed.content_length) |cl| {
            if (body.len < cl) return error.IncompleteBody;
        }
        const checked_body = if (parsed.content_length) |cl| body[0..cl] else body;
        var actual_sha256: [32]u8 = undefined;
        device_key.Sha256.hash(checked_body, &actual_sha256, .{});
        if (!std.mem.eql(u8, &actual_sha256, expected_sha256)) return error.DigestMismatch;

        var next = self.checkpoint;
        next.sync_generation +%= 1;
        next.last_sync_unix = now_unix;
        next.books_synced = book_count;
        next.last_manifest_sha256 = actual_sha256;
        @memset(&next.etag, 0);
        @memcpy(next.etag[0..etag.len], etag);
        next.etag_len = @intCast(etag.len);
        // Atomic commit: persist before flipping in-memory checkpoint.
        try next.saveToStorage(storage_client, sync_path);
        self.checkpoint = next;
        self.phase = .ready;
        return true;
    }

    pub fn revokeDevice(
        self: *Client,
        storage_client: anytype,
        key_path: []const u8,
        sync_path: []const u8,
    ) !void {
        self.wipe();
        device_key.revokeFromStorage(storage_client, key_path) catch |err| {
            if (err != error.StorageNotFound) return err;
        };
        var next = self.checkpoint;
        next.revoked = true;
        try next.saveToStorage(storage_client, sync_path);
        self.checkpoint = next;
        self.phase = .revoked;
    }
};

// ============================================================================
// Tests (lifecycle, power-loss rollback, key loss, digest mismatch, revocation)
// ============================================================================
const FakeKvStore = struct {
    has_key: bool = false,
    key_len: usize = 0,
    key_buf: [512]u8 = @splat(0),
    has_sync: bool = false,
    sync_len: usize = 0,
    sync_buf: [512]u8 = @splat(0),
    fail_next_save: bool = false,

    pub fn save(self: *FakeKvStore, path: []const u8, bytes: []const u8) !void {
        if (self.fail_next_save) {
            self.fail_next_save = false;
            return error.StorageUnavailable;
        }
        if (std.mem.eql(u8, path, device_key.default_store_name)) {
            @memcpy(self.key_buf[0..bytes.len], bytes);
            self.key_len = bytes.len;
            self.has_key = true;
        } else if (std.mem.eql(u8, path, default_store_name)) {
            @memcpy(self.sync_buf[0..bytes.len], bytes);
            self.sync_len = bytes.len;
            self.has_sync = true;
        } else return error.StorageFailed;
    }

    pub fn load(self: *FakeKvStore, path: []const u8, out: []u8) ![]const u8 {
        if (std.mem.eql(u8, path, device_key.default_store_name)) {
            if (!self.has_key) return error.StorageNotFound;
            @memcpy(out[0..self.key_len], self.key_buf[0..self.key_len]);
            return out[0..self.key_len];
        } else if (std.mem.eql(u8, path, default_store_name)) {
            if (!self.has_sync) return error.StorageNotFound;
            @memcpy(out[0..self.sync_len], self.sync_buf[0..self.sync_len]);
            return out[0..self.sync_len];
        }
        return error.StorageNotFound;
    }

    pub fn remove(self: *FakeKvStore, path: []const u8) !void {
        if (std.mem.eql(u8, path, device_key.default_store_name)) {
            if (!self.has_key) return error.StorageNotFound;
            self.has_key = false;
            self.key_len = 0;
            @memset(&self.key_buf, 0);
        } else return error.StorageNotFound;
    }
};

test "sync checkpoint encode/decode and CRC32 tamper detection" {
    var cp = Checkpoint{
        .registered = true,
        .key_epoch = 2,
        .sync_generation = 7,
        .last_sync_unix = 1798700000,
        .books_synced = 3,
        .etag_len = 8,
        .last_manifest_sha256 = @splat(0x42),
    };
    @memcpy(cp.etag[0..8], "\"abc123\"");
    var encoded: [ascii_record_bytes]u8 = undefined;
    cp.encodeRecord(&encoded);
    const decoded = try Checkpoint.decodeRecord(&encoded);
    try std.testing.expectEqual(cp.registered, decoded.registered);
    try std.testing.expectEqual(cp.sync_generation, decoded.sync_generation);
    try std.testing.expectEqualStrings("\"abc123\"", decoded.etagSlice());

    var corrupt = encoded;
    corrupt[ascii_header.len + 60] = if (corrupt[ascii_header.len + 60] == 'a') 'b' else 'a';
    try std.testing.expectError(error.ChecksumMismatch, Checkpoint.decodeRecord(&corrupt));
}

test "sync client full lifecycle, power-loss rollback, key-loss, and revocation" {
    var kv = FakeKvStore{};
    var client: Client = .{};
    try client.initInPlace("sync.nihos.example");
    defer client.wipe();

    // Fresh boot -> need_key.
    try client.bootFromStorage(&kv, device_key.default_store_name, default_store_name);
    try std.testing.expectEqual(Phase.need_key, client.phase);

    // Provision key -> need_registration.
    const seed: [32]u8 = @splat(0x3a);
    try std.testing.expectError(error.WeakEntropy, client.provisionKey(&seed, 1, &kv, device_key.default_store_name));
    var good_seed: [32]u8 = undefined;
    for (&good_seed, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    try client.provisionKey(&good_seed, 1, &kv, device_key.default_store_name);
    try std.testing.expectEqual(Phase.need_registration, client.phase);

    const now: i64 = 1798700000;
    const clock = tls_trust.TrustedClock{ .unix_sec = now, .source = .host_test, .valid = true };
    var req_buf: [1024]u8 = undefined;
    // Unverified TLS fails closed.
    try std.testing.expectError(error.TlsNotVerified, client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", "{}", clock, @splat('1'), null));

    // Simulate verified TLS peer (real chain check tested in tls_trust.zig & interop harness).
    client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = 2000000000 };
    // Unqualified clock fails closed.
    try std.testing.expectError(error.ClockNotQualified, client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", "{}", .{}, @splat('1'), null));
    const reg_req = try client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", "{}", clock, @splat('1'), null);
    try std.testing.expect(std.mem.indexOf(u8, reg_req, "X-Nihos-Signature: ") != null);

    // Simulated power-loss mid-registration preserves need_registration.
    kv.fail_next_save = true;
    const reg_resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
    try std.testing.expectError(error.StorageUnavailable, client.applyRegistrationResponse(reg_resp, @intCast(now), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(Phase.need_registration, client.phase);

    // Registration succeeds.
    try client.applyRegistrationResponse(reg_resp, @intCast(now), &kv, device_key.default_store_name, default_store_name);
    try std.testing.expectEqual(Phase.ready, client.phase);

    // Manifest digest mismatch does not advance generation.
    const manifest = "{\"books\":[1,2]}";
    var manifest_sha: [32]u8 = undefined;
    device_key.Sha256.hash(manifest, &manifest_sha, .{});
    const bad_sha: [32]u8 = @splat(0xff);
    const sync_resp = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n" ++ manifest;
    try std.testing.expectError(error.DigestMismatch, client.applyManifestSync(sync_resp, &bad_sha, "\"v1\"", 2, @intCast(now), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(@as(u64, 0), client.checkpoint.sync_generation);

    // Power-loss mid-sync preserves generation 0.
    kv.fail_next_save = true;
    try std.testing.expectError(error.StorageUnavailable, client.applyManifestSync(sync_resp, &manifest_sha, "\"v1\"", 2, @intCast(now), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(@as(u64, 0), client.checkpoint.sync_generation);

    // Successful sync -> generation 1.
    try std.testing.expect(try client.applyManifestSync(sync_resp, &manifest_sha, "\"v1\"", 2, @intCast(now), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(@as(u64, 1), client.checkpoint.sync_generation);

    // Idempotent 304 keeps generation 1.
    const not_mod = "HTTP/1.1 304 Not Modified\r\n\r\n";
    try std.testing.expect(!try client.applyManifestSync(not_mod, &manifest_sha, "\"v1\"", 2, @intCast(now + 60), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(@as(u64, 1), client.checkpoint.sync_generation);

    // Reboot recovers registered ready state + generation 1.
    var rebooted: Client = .{};
    try rebooted.initInPlace("sync.nihos.example");
    defer rebooted.wipe();
    try rebooted.bootFromStorage(&kv, device_key.default_store_name, default_store_name);
    try std.testing.expectEqual(Phase.ready, rebooted.phase);
    try std.testing.expectEqual(@as(u64, 1), rebooted.checkpoint.sync_generation);
    try std.testing.expectEqualStrings("\"v1\"", rebooted.checkpoint.etagSlice());

    // Key-loss detection across reboot.
    const saved_key = kv.key_buf;
    const saved_key_len = kv.key_len;
    kv.has_key = false;
    var lost: Client = .{};
    try lost.initInPlace("sync.nihos.example");
    try std.testing.expectError(error.KeyLost, lost.bootFromStorage(&kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(Phase.faulted, lost.phase);
    kv.key_buf = saved_key;
    kv.key_len = saved_key_len;
    kv.has_key = true;

    // Server HTTP 401 revokes, wipes key, and stays revoked across reboot.
    rebooted.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = 2000000000 };
    try std.testing.expectError(error.DeviceRevoked, rebooted.applyManifestSync("HTTP/1.1 401 Unauthorized\r\n\r\n", &manifest_sha, "\"v2\"", 2, @intCast(now + 120), &kv, device_key.default_store_name, default_store_name));
    try std.testing.expectEqual(Phase.revoked, rebooted.phase);
    try std.testing.expect(!kv.has_key);

    var after_revoke: Client = .{};
    try after_revoke.initInPlace("sync.nihos.example");
    try after_revoke.bootFromStorage(&kv, device_key.default_store_name, default_store_name);
    try std.testing.expectEqual(Phase.revoked, after_revoke.phase);
    try std.testing.expectError(error.DeviceRevoked, after_revoke.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, @splat('2'), null));
}

test "sync client builds RFC 9449 DPoP request and distinguishes nonce challenge from revocation" {
    var kv = FakeKvStore{};
    var client: Client = .{};
    try client.initInPlace("preview.nihos.mikaki.org");
    defer client.wipe();
    try client.bootFromStorage(&kv, device_key.default_store_name, default_store_name);
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 13 + 7);
    try client.provisionKey(&seed, 1, &kv, device_key.default_store_name);
    client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = 2000000000 };

    const clock = tls_trust.TrustedClock{ .unix_sec = 1798800000, .source = .host_test, .valid = true };
    var req_buf: [2048]u8 = undefined;
    const extra = [_]https_client.Header{
        .{ .name = "If-None-Match", .value = "\"g1-abcd\"" },
    };
    const req = try client.buildDpopRequest(
        &req_buf,
        "GET",
        "/v1/bookshelf/manifest",
        "https://preview.nihos.mikaki.org/v1/bookshelf/manifest",
        null,
        "",
        clock,
        "jti-unique-0001",
        "tok_test_access_token",
        "nonce_test_1234",
        &extra,
        null,
    );
    try std.testing.expect(std.mem.indexOf(u8, req, "Authorization: DPoP tok_test_access_token\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "DPoP: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "If-None-Match: \"g1-abcd\"\r\n") != null);

    const nonce_resp =
        "HTTP/1.1 401 Unauthorized\r\n" ++
        "WWW-Authenticate: DPoP error=\"use_dpop_nonce\"\r\n" ++
        "DPoP-Nonce: fresh-nonce-99\r\n\r\n";
    try std.testing.expectEqual(.use_dpop_nonce, Client.classifyAuthChallenge(nonce_resp));
    const parsed = try https_client.parseResponseHead(nonce_resp, 1024);
    try std.testing.expectEqualStrings("fresh-nonce-99", https_client.findHeader(nonce_resp, parsed, "DPoP-Nonce").?);

    const revoke_resp = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: DPoP error=\"invalid_token\"\r\n\r\n";
    try std.testing.expectEqual(.revoked, Client.classifyAuthChallenge(revoke_resp));
}
