//! Bounded, freestanding X.509 certificate chain verification, hostname
//! matching, trusted wall-clock admission, and `NIHOS-TRUST-1` anchor lifecycle.
//!
//! Pure Zig, allocation-free, RV32 freestanding compatible (uses
//! `std.crypto.Certificate` directly). Fails closed whenever wall clock is not
//! qualified (aligning with ADR 0053), an anchor is missing/revoked, or a
//! certificate fails validity/signature/hostname verification.
const std = @import("std");
const Certificate = std.crypto.Certificate;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const min_plausible_epoch: i64 = 1735689600; // 2025-01-01T00:00:00Z
pub const max_anchors: usize = 16;
pub const max_der_bytes: usize = 24576;
pub const max_revoked: usize = 16;
pub const max_chain_depth: usize = 4;
pub const label_bytes: usize = 32;
pub const record_version: u8 = 1;
pub const ascii_header = "NIHOS-TRUST-1\n";
pub const default_store_name = "trust-anchors.v1";

const hex_digits = "0123456789abcdef";

pub const ClockSource = enum(u8) {
    none = 0,
    sntp = 1,
    rtc_verified = 2,
    host_test = 3,
};

pub const TrustedClock = struct {
    unix_sec: i64 = 0,
    source: ClockSource = .none,
    valid: bool = false,

    pub fn requireValid(self: TrustedClock) Error!i64 {
        if (!self.valid or self.source == .none or self.unix_sec < min_plausible_epoch) {
            return error.ClockNotQualified;
        }
        return self.unix_sec;
    }
};

pub const Error = error{
    ClockNotQualified,
    InvalidHostName,
    ChainTooDeep,
    CertificateRevoked,
    CertificateIssuerNotFound,
    TrustStoreFull,
    RevocationListFull,
    InvalidAnchor,
    InvalidRecord,
    ChecksumMismatch,
    BufferTooSmall,
    CertificateParseFailed,
    CertificateVerifyFailed,
    CertificateHostMismatch,
};

pub const AnchorMeta = struct {
    label: [label_bytes]u8 = @splat(0),
    label_len: u8 = 0,
    sha256: [32]u8 = @splat(0),
    der_offset: u32 = 0,
    der_len: u32 = 0,
    subject_offset: u32 = 0,
    subject_len: u32 = 0,
    not_after: u64 = 0,
    active: bool = false,

    pub fn labelSlice(self: *const AnchorMeta) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const VerifiedPeer = struct {
    leaf_sha256: [32]u8,
    anchor_sha256: [32]u8,
    chain_depth: u8,
    not_after: u64,
};

fn isValidHostQuery(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    for (host) |b| {
        if (b <= 0x20 or b >= 0x7f) return false;
    }
    if (host[0] == '.' or host[host.len - 1] == '.') return false;
    return true;
}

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

fn certSha256(der_bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(der_bytes, &out, .{});
    return out;
}

fn parseDer(der_bytes: []const u8) Error!Certificate.Parsed {
    const cert = Certificate{ .buffer = der_bytes, .index = 0 };
    return cert.parse() catch return error.CertificateParseFailed;
}

pub const TrustStore = struct {
    generation: u32 = 1,
    anchor_count: u8 = 0,
    revoked_count: u8 = 0,
    der_used: u32 = 0,
    anchors: [max_anchors]AnchorMeta = @splat(.{}),
    revoked: [max_revoked][32]u8 = @splat(@splat(0)),
    der_arena: [max_der_bytes]u8 = @splat(0),

    pub fn initInPlace(self: *TrustStore) void {
        self.generation = 1;
        self.anchor_count = 0;
        self.revoked_count = 0;
        self.der_used = 0;
        for (&self.anchors) |*a| a.* = .{};
        for (&self.revoked) |*r| r.* = @splat(0);
    }

    pub fn isRevoked(self: *const TrustStore, fp: *const [32]u8) bool {
        for (self.revoked[0..self.revoked_count]) |*entry| {
            if (std.mem.eql(u8, entry, fp)) return true;
        }
        return false;
    }

    pub fn revokeFingerprint(self: *TrustStore, fp: [32]u8) Error!void {
        if (self.isRevoked(&fp)) return;
        if (self.revoked_count >= max_revoked) return error.RevocationListFull;
        self.revoked[self.revoked_count] = fp;
        self.revoked_count += 1;
        for (&self.anchors) |*a| {
            if (a.active and std.mem.eql(u8, &a.sha256, &fp)) {
                a.active = false;
            }
        }
        self.generation +%= 1;
    }

    pub fn addAnchorDer(self: *TrustStore, label: []const u8, der_bytes: []const u8, now_sec: i64) Error![32]u8 {
        if (der_bytes.len == 0 or label.len == 0 or label.len > label_bytes) return error.InvalidAnchor;
        if (now_sec < min_plausible_epoch) return error.ClockNotQualified;
        const parsed = try parseDer(der_bytes);
        const now_u64: u64 = @intCast(now_sec);
        if (now_u64 < parsed.validity.not_before or now_u64 > parsed.validity.not_after) return error.InvalidAnchor;
        const fp = certSha256(der_bytes);
        if (self.isRevoked(&fp)) return error.CertificateRevoked;
        for (self.anchors[0..self.anchor_count]) |*existing| {
            if (existing.active and std.mem.eql(u8, &existing.sha256, &fp)) return fp;
        }
        if (self.anchor_count >= max_anchors) return error.TrustStoreFull;
        if (der_bytes.len > self.der_arena.len - self.der_used) return error.TrustStoreFull;

        const off = self.der_used;
        @memcpy(self.der_arena[off..][0..der_bytes.len], der_bytes);
        self.der_used += @intCast(der_bytes.len);

        var meta = AnchorMeta{
            .label_len = @intCast(label.len),
            .sha256 = fp,
            .der_offset = off,
            .der_len = @intCast(der_bytes.len),
            .subject_offset = off + parsed.subject_slice.start,
            .subject_len = parsed.subject_slice.end - parsed.subject_slice.start,
            .not_after = parsed.validity.not_after,
            .active = true,
        };
        @memcpy(meta.label[0..label.len], label);
        self.anchors[self.anchor_count] = meta;
        self.anchor_count += 1;
        self.generation +%= 1;
        return fp;
    }

    /// Verify a leaf certificate and optional intermediate chain against this store.
    /// Order: `intermediates_der[0]` signs `leaf_der`, `intermediates_der[i+1]` signs
    /// `intermediates_der[i]`, and an active non-revoked anchor signs the top cert.
    pub fn verifyServerChain(
        self: *const TrustStore,
        leaf_der: []const u8,
        intermediates_der: []const []const u8,
        hostname: []const u8,
        clock: TrustedClock,
    ) Error!VerifiedPeer {
        const now_sec = try clock.requireValid();
        if (!isValidHostQuery(hostname)) return error.InvalidHostName;
        if (intermediates_der.len + 1 > max_chain_depth) return error.ChainTooDeep;

        const leaf_fp = certSha256(leaf_der);
        if (self.isRevoked(&leaf_fp)) return error.CertificateRevoked;
        const leaf = try parseDer(leaf_der);
        leaf.verifyHostName(hostname) catch return error.CertificateHostMismatch;

        var current = leaf;
        for (intermediates_der) |inter_der| {
            const inter_fp = certSha256(inter_der);
            if (self.isRevoked(&inter_fp)) return error.CertificateRevoked;
            const issuer = try parseDer(inter_der);
            current.verify(issuer, now_sec) catch return error.CertificateVerifyFailed;
            current = issuer;
        }

        const issuer_dn = current.issuer();
        var saw_revoked = false;
        for (self.anchors[0..self.anchor_count]) |*meta| {
            const subject_dn = self.der_arena[meta.subject_offset..][0..meta.subject_len];
            if (!std.mem.eql(u8, issuer_dn, subject_dn)) continue;
            if (!meta.active or self.isRevoked(&meta.sha256)) {
                saw_revoked = true;
                continue;
            }
            const anchor_der = self.der_arena[meta.der_offset..][0..meta.der_len];
            const anchor = try parseDer(anchor_der);
            current.verify(anchor, now_sec) catch return error.CertificateVerifyFailed;
            return .{
                .leaf_sha256 = leaf_fp,
                .anchor_sha256 = meta.sha256,
                .chain_depth = @intCast(intermediates_der.len + 1),
                .not_after = leaf.validity.not_after,
            };
        }
        return if (saw_revoked) error.CertificateRevoked else error.CertificateIssuerNotFound;
    }

    /// Encode store state as a versioned ASCII-hex `NIHOS-TRUST-1` record with CRC32.
    /// Layout (binary before hex):
    ///   [0]      version (u8)
    ///   [1]      anchor_count (u8)
    ///   [2]      revoked_count (u8)
    ///   [3]      reserved (0)
    ///   [4..8]   generation (u32 LE)
    ///   [8..12]  payload_bytes (u32 LE)
    ///   payload: revoked_count * 32B fingerprints, then each anchor:
    ///            label_len(1) + label(32) + active(1) + der_len(u32 LE) + der_bytes
    ///   trailer: crc32 (u32 LE over entire binary prefix)
    pub fn encodeRecord(self: *const TrustStore, out: []u8) Error![]const u8 {
        var bin_len: usize = 12 + @as(usize, self.revoked_count) * 32;
        for (self.anchors[0..self.anchor_count]) |*a| {
            bin_len += 1 + label_bytes + 1 + 4 + a.der_len;
        }
        const total_bin = bin_len + 4;
        const total_ascii = ascii_header.len + total_bin * 2 + 1;
        if (total_ascii > out.len) return error.BufferTooSmall;

        @memcpy(out[0..ascii_header.len], ascii_header);
        const hex_dst = out[ascii_header.len..][0 .. total_bin * 2];

        var crc = std.hash.Crc32.init();
        var cursor: usize = 0;
        const Emitter = struct {
            crc_state: *std.hash.Crc32,
            dst: []u8,
            pos: *usize,
            fn emit(e: @This(), bytes: []const u8) void {
                e.crc_state.update(bytes);
                encodeHexLower(bytes, e.dst[e.pos.*..][0 .. bytes.len * 2]);
                e.pos.* += bytes.len * 2;
            }
        };
        const em = Emitter{ .crc_state = &crc, .dst = hex_dst, .pos = &cursor };

        var hdr: [12]u8 = @splat(0);
        hdr[0] = record_version;
        hdr[1] = self.anchor_count;
        hdr[2] = self.revoked_count;
        std.mem.writeInt(u32, hdr[4..8], self.generation, .little);
        std.mem.writeInt(u32, hdr[8..12], @intCast(bin_len - 12), .little);
        em.emit(&hdr);

        for (self.revoked[0..self.revoked_count]) |*fp| em.emit(fp);
        for (self.anchors[0..self.anchor_count]) |*a| {
            var meta_hdr: [1 + label_bytes + 1 + 4]u8 = @splat(0);
            meta_hdr[0] = a.label_len;
            @memcpy(meta_hdr[1 .. 1 + label_bytes], &a.label);
            meta_hdr[1 + label_bytes] = @intFromBool(a.active);
            std.mem.writeInt(u32, meta_hdr[2 + label_bytes ..][0..4], a.der_len, .little);
            em.emit(&meta_hdr);
            em.emit(self.der_arena[a.der_offset..][0..a.der_len]);
        }

        var crc_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc_bytes, crc.final(), .little);
        encodeHexLower(&crc_bytes, hex_dst[cursor..][0..8]);
        out[total_ascii - 1] = '\n';
        return out[0..total_ascii];
    }

    pub fn decodeRecordInto(self: *TrustStore, encoded: []const u8) Error!void {
        if (!std.mem.startsWith(u8, encoded, ascii_header)) return error.InvalidRecord;
        if (encoded.len < ascii_header.len + 16 * 2 + 1 or encoded[encoded.len - 1] != '\n') return error.InvalidRecord;
        const hex = encoded[ascii_header.len .. encoded.len - 1];
        if (hex.len % 2 != 0) return error.InvalidRecord;
        const total_bin = hex.len / 2;
        if (total_bin < 16) return error.InvalidRecord;

        // Verify CRC32 over all hex-encoded bytes before mutating `self`.
        var crc = std.hash.Crc32.init();
        const body_bin_len = total_bin - 4;
        var pos: usize = 0;
        var tmp: [64]u8 = undefined;
        while (pos < body_bin_len) {
            const chunk: usize = @min(tmp.len, body_bin_len - pos);
            try decodeHexLower(hex[pos * 2 ..][0 .. chunk * 2], tmp[0..chunk]);
            crc.update(tmp[0..chunk]);
            pos += chunk;
        }
        var crc_raw: [4]u8 = undefined;
        try decodeHexLower(hex[body_bin_len * 2 ..][0..8], &crc_raw);
        const expected_crc = std.mem.readInt(u32, &crc_raw, .little);
        if (crc.final() != expected_crc) return error.ChecksumMismatch;

        var hdr: [12]u8 = undefined;
        try decodeHexLower(hex[0..24], &hdr);
        if (hdr[0] != record_version) return error.InvalidRecord;
        const anchor_count = hdr[1];
        const revoked_count = hdr[2];
        const generation = std.mem.readInt(u32, hdr[4..8], .little);
        const payload_len = std.mem.readInt(u32, hdr[8..12], .little);
        if (anchor_count > max_anchors or revoked_count > max_revoked) return error.InvalidRecord;
        if (@as(usize, payload_len) + 12 != body_bin_len) return error.InvalidRecord;

        self.initInPlace();
        self.generation = generation;
        var off: usize = 12;
        for (0..revoked_count) |i| {
            if (off + 32 > body_bin_len) return error.InvalidRecord;
            try decodeHexLower(hex[off * 2 ..][0..64], &self.revoked[i]);
            off += 32;
        }
        self.revoked_count = revoked_count;

        for (0..anchor_count) |i| {
            const mh_len = 1 + label_bytes + 1 + 4;
            if (off + mh_len > body_bin_len) return error.InvalidRecord;
            var meta_hdr: [mh_len]u8 = undefined;
            try decodeHexLower(hex[off * 2 ..][0 .. mh_len * 2], &meta_hdr);
            off += mh_len;
            const l_len = meta_hdr[0];
            const active = meta_hdr[1 + label_bytes];
            const der_len = std.mem.readInt(u32, meta_hdr[2 + label_bytes ..][0..4], .little);
            if (l_len == 0 or l_len > label_bytes or active > 1 or der_len == 0) return error.InvalidRecord;
            if (off + der_len > body_bin_len or der_len > self.der_arena.len - self.der_used) return error.InvalidRecord;

            const dst_off = self.der_used;
            try decodeHexLower(hex[off * 2 ..][0 .. der_len * 2], self.der_arena[dst_off..][0..der_len]);
            off += der_len;
            self.der_used += der_len;

            const der_slice = self.der_arena[dst_off..][0..der_len];
            const parsed = try parseDer(der_slice);
            var meta = AnchorMeta{
                .label_len = l_len,
                .sha256 = certSha256(der_slice),
                .der_offset = dst_off,
                .der_len = der_len,
                .subject_offset = dst_off + parsed.subject_slice.start,
                .subject_len = parsed.subject_slice.end - parsed.subject_slice.start,
                .not_after = parsed.validity.not_after,
                .active = active == 1,
            };
            @memcpy(&meta.label, meta_hdr[1 .. 1 + label_bytes]);
            self.anchors[i] = meta;
        }
        if (off != body_bin_len) return error.InvalidRecord;
        self.anchor_count = anchor_count;
    }

    pub fn saveToStorage(self: *const TrustStore, client: anytype, path: []const u8, scratch: []u8) !void {
        const encoded = try self.encodeRecord(scratch);
        try client.save(path, encoded);
    }

    pub fn loadFromStorage(self: *TrustStore, client: anytype, path: []const u8, scratch: []u8) !void {
        const loaded = try client.load(path, scratch);
        try self.decodeRecordInto(loaded);
    }
};

// ============================================================================
// Tests (real P-256 DER X.509 v3 chain generation & negative verification)
// ============================================================================
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

const DerBuilder = struct {
    buf: []u8,
    pos: usize = 0,

    fn writeAll(self: *DerBuilder, bytes: []const u8) !void {
        if (bytes.len > self.buf.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    fn writeLen(self: *DerBuilder, len: usize) !void {
        if (len < 128) {
            try self.writeAll(&.{@intCast(len)});
        } else if (len < 256) {
            try self.writeAll(&.{ 0x81, @intCast(len) });
        } else {
            try self.writeAll(&.{ 0x82, @intCast(len >> 8), @intCast(len & 0xff) });
        }
    }

    fn writeTlv(self: *DerBuilder, tag: u8, content: []const u8) !void {
        try self.writeAll(&.{tag});
        try self.writeLen(content.len);
        try self.writeAll(content);
    }

    fn slice(self: *const DerBuilder) []const u8 {
        return self.buf[0..self.pos];
    }
};

fn buildName(out: []u8, cn: []const u8) ![]const u8 {
    var attr_buf: [128]u8 = undefined;
    var attr = DerBuilder{ .buf = &attr_buf };
    try attr.writeTlv(0x06, &.{ 0x55, 0x04, 0x03 }); // OID CN
    try attr.writeTlv(0x0c, cn); // UTF8String
    var atav_buf: [160]u8 = undefined;
    var atav = DerBuilder{ .buf = &atav_buf };
    try atav.writeTlv(0x30, attr.slice());
    var rdn_buf: [180]u8 = undefined;
    var rdn = DerBuilder{ .buf = &rdn_buf };
    try rdn.writeTlv(0x31, atav.slice());
    var name = DerBuilder{ .buf = out };
    try name.writeTlv(0x30, rdn.slice());
    return name.slice();
}

fn buildUtcTime(out: *[15]u8, text: *const [13]u8) []const u8 {
    out[0] = 0x17;
    out[1] = 13;
    @memcpy(out[2..15], text);
    return out;
}

fn buildTestCert(
    out: []u8,
    subject_cn: []const u8,
    issuer_cn: []const u8,
    subject_pub_sec1: [65]u8,
    issuer_kp: Ecdsa.KeyPair,
    not_before_utc: *const [13]u8,
    not_after_utc: *const [13]u8,
    is_ca: bool,
    san_dns: ?[]const u8,
) ![]const u8 {
    const oid_ecdsa_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
    const oid_ec_pub = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    const oid_p256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };

    var sig_alg_inner_buf: [32]u8 = undefined;
    var sig_alg_inner = DerBuilder{ .buf = &sig_alg_inner_buf };
    try sig_alg_inner.writeTlv(0x06, &oid_ecdsa_sha256);
    var sig_alg_buf: [40]u8 = undefined;
    var sig_alg = DerBuilder{ .buf = &sig_alg_buf };
    try sig_alg.writeTlv(0x30, sig_alg_inner.slice());

    var issuer_buf: [200]u8 = undefined;
    const issuer_dn = try buildName(&issuer_buf, issuer_cn);
    var subject_buf: [200]u8 = undefined;
    const subject_dn = try buildName(&subject_buf, subject_cn);

    var nb_buf: [15]u8 = undefined;
    var na_buf: [15]u8 = undefined;
    var val_inner: [30]u8 = undefined;
    @memcpy(val_inner[0..15], buildUtcTime(&nb_buf, not_before_utc));
    @memcpy(val_inner[15..30], buildUtcTime(&na_buf, not_after_utc));
    var val_buf: [40]u8 = undefined;
    var val = DerBuilder{ .buf = &val_buf };
    try val.writeTlv(0x30, &val_inner);

    var spki_alg_inner_buf: [48]u8 = undefined;
    var spki_alg_inner = DerBuilder{ .buf = &spki_alg_inner_buf };
    try spki_alg_inner.writeTlv(0x06, &oid_ec_pub);
    try spki_alg_inner.writeTlv(0x06, &oid_p256);
    var spki_alg_buf: [64]u8 = undefined;
    var spki_alg = DerBuilder{ .buf = &spki_alg_buf };
    try spki_alg.writeTlv(0x30, spki_alg_inner.slice());

    var spki_bits: [66]u8 = undefined;
    spki_bits[0] = 0; // unused bits
    @memcpy(spki_bits[1..66], &subject_pub_sec1);
    var spki_inner_buf: [160]u8 = undefined;
    var spki_inner = DerBuilder{ .buf = &spki_inner_buf };
    try spki_inner.writeAll(spki_alg.slice());
    try spki_inner.writeTlv(0x03, &spki_bits);
    var spki_buf: [180]u8 = undefined;
    var spki = DerBuilder{ .buf = &spki_buf };
    try spki.writeTlv(0x30, spki_inner.slice());

    var ext_seq_buf: [256]u8 = undefined;
    var ext_seq = DerBuilder{ .buf = &ext_seq_buf };
    if (is_ca) {
        var bc_buf: [16]u8 = undefined;
        var bc = DerBuilder{ .buf = &bc_buf };
        try bc.writeTlv(0x01, &.{0xff}); // cA = TRUE
        var bc_seq_buf: [20]u8 = undefined;
        var bc_seq = DerBuilder{ .buf = &bc_seq_buf };
        try bc_seq.writeTlv(0x30, bc.slice());
        var ext_in_buf: [64]u8 = undefined;
        var ext_in = DerBuilder{ .buf = &ext_in_buf };
        try ext_in.writeTlv(0x06, &.{ 0x55, 0x1d, 0x13 }); // basicConstraints
        try ext_in.writeTlv(0x01, &.{0xff}); // critical
        try ext_in.writeTlv(0x04, bc_seq.slice());
        try ext_seq.writeTlv(0x30, ext_in.slice());
    }
    if (san_dns) |dns| {
        var gn_buf: [160]u8 = undefined;
        var gn = DerBuilder{ .buf = &gn_buf };
        try gn.writeTlv(0x82, dns); // [2] dNSName
        var gns_buf: [180]u8 = undefined;
        var gns = DerBuilder{ .buf = &gns_buf };
        try gns.writeTlv(0x30, gn.slice());
        var ext_in_buf: [220]u8 = undefined;
        var ext_in = DerBuilder{ .buf = &ext_in_buf };
        try ext_in.writeTlv(0x06, &.{ 0x55, 0x1d, 0x11 }); // subjectAltName
        try ext_in.writeTlv(0x04, gns.slice());
        try ext_seq.writeTlv(0x30, ext_in.slice());
    }

    var tbs_inner_buf: [1024]u8 = undefined;
    var tbs_inner = DerBuilder{ .buf = &tbs_inner_buf };
    try tbs_inner.writeAll(&.{ 0xa0, 0x03, 0x02, 0x01, 0x02 }); // [0] v3
    try tbs_inner.writeTlv(0x02, &.{ 0x01, 0x23 }); // serialNumber
    try tbs_inner.writeAll(sig_alg.slice());
    try tbs_inner.writeAll(issuer_dn);
    try tbs_inner.writeAll(val.slice());
    try tbs_inner.writeAll(subject_dn);
    try tbs_inner.writeAll(spki.slice());
    if (ext_seq.pos > 0) {
        var exts_buf: [280]u8 = undefined;
        var exts = DerBuilder{ .buf = &exts_buf };
        try exts.writeTlv(0x30, ext_seq.slice());
        try tbs_inner.writeTlv(0xa3, exts.slice());
    }

    var tbs_buf: [1060]u8 = undefined;
    var tbs = DerBuilder{ .buf = &tbs_buf };
    try tbs.writeTlv(0x30, tbs_inner.slice());

    const sig = try issuer_kp.sign(tbs.slice(), null);
    var der_sig_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der_sig = sig.toDer(&der_sig_buf);
    var sig_bits: [Ecdsa.Signature.der_encoded_length_max + 1]u8 = undefined;
    sig_bits[0] = 0;
    @memcpy(sig_bits[1 .. 1 + der_sig.len], der_sig);

    var cert_inner_buf: [1200]u8 = undefined;
    var cert_inner = DerBuilder{ .buf = &cert_inner_buf };
    try cert_inner.writeAll(tbs.slice());
    try cert_inner.writeAll(sig_alg.slice());
    try cert_inner.writeTlv(0x03, sig_bits[0 .. 1 + der_sig.len]);

    var cert = DerBuilder{ .buf = out };
    try cert.writeTlv(0x30, cert_inner.slice());
    return cert.slice();
}

test "X.509 P-256 3-tier chain verification, negative cases, and NIHOS-TRUST-1 lifecycle" {
    const now: i64 = 1798600000; // 2026-12-30 UTC
    const clock = TrustedClock{ .unix_sec = now, .source = .host_test, .valid = true };

    const root_kp = try Ecdsa.KeyPair.generateDeterministic(@splat(0x11));
    const inter_kp = try Ecdsa.KeyPair.generateDeterministic(@splat(0x22));
    const leaf_kp = try Ecdsa.KeyPair.generateDeterministic(@splat(0x33));
    const rogue_kp = try Ecdsa.KeyPair.generateDeterministic(@splat(0x44));

    var root_buf: [1280]u8 = undefined;
    var inter_buf: [1280]u8 = undefined;
    var leaf_buf: [1280]u8 = undefined;
    var rogue_root_buf: [1280]u8 = undefined;
    var expired_buf: [1280]u8 = undefined;
    var future_buf: [1280]u8 = undefined;

    const root_der = try buildTestCert(&root_buf, "nihos Root CA", "nihos Root CA", root_kp.public_key.toUncompressedSec1(), root_kp, "250101000000Z", "350101000000Z", true, null);
    const inter_der = try buildTestCert(&inter_buf, "nihos Inter CA", "nihos Root CA", inter_kp.public_key.toUncompressedSec1(), root_kp, "250101000000Z", "300101000000Z", true, null);
    const leaf_der = try buildTestCert(&leaf_buf, "sync.nihos.example", "nihos Inter CA", leaf_kp.public_key.toUncompressedSec1(), inter_kp, "260101000000Z", "280101000000Z", false, "*.nihos.example");
    const rogue_root_der = try buildTestCert(&rogue_root_buf, "Rogue Root CA", "Rogue Root CA", rogue_kp.public_key.toUncompressedSec1(), rogue_kp, "250101000000Z", "350101000000Z", true, null);
    const expired_der = try buildTestCert(&expired_buf, "sync.nihos.example", "nihos Inter CA", leaf_kp.public_key.toUncompressedSec1(), inter_kp, "250101000000Z", "260101000000Z", false, "sync.nihos.example");
    const future_der = try buildTestCert(&future_buf, "sync.nihos.example", "nihos Inter CA", leaf_kp.public_key.toUncompressedSec1(), inter_kp, "280101000000Z", "290101000000Z", false, "sync.nihos.example");

    const store = try std.testing.allocator.create(TrustStore);
    defer std.testing.allocator.destroy(store);
    store.initInPlace();
    const root_fp = try store.addAnchorDer("nihos-root", root_der, now);

    const chain = [_][]const u8{inter_der};
    // Valid wildcard single-label match.
    const verified = try store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", clock);
    try std.testing.expectEqual(@as(u8, 2), verified.chain_depth);
    try std.testing.expectEqual(root_fp, verified.anchor_sha256);

    // Unqualified clocks fail closed (ADR 0053).
    try std.testing.expectError(error.ClockNotQualified, store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", .{}));
    try std.testing.expectError(error.ClockNotQualified, store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", .{ .unix_sec = now, .source = .none, .valid = true }));
    try std.testing.expectError(error.ClockNotQualified, store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", .{ .unix_sec = 1700000000, .source = .sntp, .valid = true }));

    // Hostname / wildcard depth violations.
    try std.testing.expectError(error.InvalidHostName, store.verifyServerChain(leaf_der, &chain, "", clock));
    try std.testing.expectError(error.InvalidHostName, store.verifyServerChain(leaf_der, &chain, "bad host", clock));
    try std.testing.expectError(error.CertificateHostMismatch, store.verifyServerChain(leaf_der, &chain, "other.example", clock));
    try std.testing.expectError(error.CertificateHostMismatch, store.verifyServerChain(leaf_der, &chain, "a.b.nihos.example", clock));

    // Validity window errors.
    try std.testing.expectError(error.CertificateVerifyFailed, store.verifyServerChain(expired_der, &chain, "sync.nihos.example", clock));
    try std.testing.expectError(error.CertificateVerifyFailed, store.verifyServerChain(future_der, &chain, "sync.nihos.example", clock));

    // Untrusted root (missing intermediate / empty store).
    const empty_store = try std.testing.allocator.create(TrustStore);
    defer std.testing.allocator.destroy(empty_store);
    empty_store.initInPlace();
    try std.testing.expectError(error.CertificateIssuerNotFound, empty_store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", clock));
    _ = try empty_store.addAnchorDer("rogue", rogue_root_der, now);
    try std.testing.expectError(error.CertificateIssuerNotFound, empty_store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", clock));

    // Tampered leaf signature / TBS byte.
    var tampered_leaf: [1280]u8 = undefined;
    @memcpy(tampered_leaf[0..leaf_der.len], leaf_der);
    tampered_leaf[leaf_der.len - 2] ^= 0x01;
    try std.testing.expectError(error.CertificateVerifyFailed, store.verifyServerChain(tampered_leaf[0..leaf_der.len], &chain, "sync.nihos.example", clock));

    // Revoke intermediate -> fail closed.
    const inter_fp = certSha256(inter_der);
    try store.revokeFingerprint(inter_fp);
    try std.testing.expectError(error.CertificateRevoked, store.verifyServerChain(leaf_der, &chain, "sync.nihos.example", clock));

    // Encode -> decode round-trip & CRC32 tamper detection.
    const rec_buf = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(rec_buf);
    const encoded = try store.encodeRecord(rec_buf);
    const reloaded = try std.testing.allocator.create(TrustStore);
    defer std.testing.allocator.destroy(reloaded);
    try reloaded.decodeRecordInto(encoded);
    try std.testing.expectEqual(store.generation, reloaded.generation);
    try std.testing.expect(reloaded.isRevoked(&inter_fp));
    try std.testing.expectError(error.CertificateRevoked, reloaded.verifyServerChain(leaf_der, &chain, "sync.nihos.example", clock));

    var corrupt = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(corrupt);
    corrupt[ascii_header.len + 10] = if (corrupt[ascii_header.len + 10] == 'a') 'b' else 'a';
    try std.testing.expectError(error.ChecksumMismatch, reloaded.decodeRecordInto(corrupt));

    // Root revocation + rotation (leaf issued directly under root_kp).
    var direct_leaf_buf: [1280]u8 = undefined;
    const direct_leaf_der = try buildTestCert(&direct_leaf_buf, "direct.nihos.example", "nihos Root CA", leaf_kp.public_key.toUncompressedSec1(), root_kp, "260101000000Z", "280101000000Z", false, "direct.nihos.example");
    _ = try reloaded.verifyServerChain(direct_leaf_der, &.{}, "direct.nihos.example", clock);
    try reloaded.revokeFingerprint(root_fp);
    try std.testing.expectError(error.CertificateRevoked, reloaded.verifyServerChain(direct_leaf_der, &.{}, "direct.nihos.example", clock));
}
