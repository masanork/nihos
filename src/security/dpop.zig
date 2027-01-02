//! RFC 9449 DPoP (Demonstrating Proof-of-Possession) proof builder and
//! RFC 7638 P-256 JWK thumbprint (`jkt`) computation for nihos clients.
//!
//! Pure Zig, allocation-free, freestanding RV32 compatible, zero static RAM.
const std = @import("std");
pub const device_key = @import("device_key.zig");
const Sha256 = device_key.Sha256;

pub const max_jwk_json_bytes: usize = 256;
pub const max_proof_bytes: usize = 1024;

pub const Error = device_key.Error || error{
    BufferTooSmall,
    InvalidClaim,
};

pub const ProofSpec = struct {
    htm: []const u8,
    htu: []const u8,
    iat: u64,
    jti: []const u8,
    nonce: ?[]const u8 = null,
    ath: ?[]const u8 = null,
    noise: ?[32]u8 = null,
};

const b64url = std.base64.url_safe_no_pad.Encoder;

pub fn base64UrlLen(src_len: usize) usize {
    return b64url.calcSize(src_len);
}

pub fn encodeBase64Url(src: []const u8, dst: []u8) Error![]const u8 {
    const needed = b64url.calcSize(src.len);
    if (dst.len < needed) return error.BufferTooSmall;
    return b64url.encode(dst[0..needed], src);
}

fn isSafeClaim(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| {
        if (b < 0x20 or b >= 0x7f or b == '"' or b == '\\') return false;
    }
    return true;
}

fn appendSlice(buf: []u8, pos: *usize, s: []const u8) Error!void {
    if (s.len > buf.len - pos.*) return error.BufferTooSmall;
    @memcpy(buf[pos.*..][0..s.len], s);
    pos.* += s.len;
}

fn appendU64(buf: []u8, pos: *usize, value: u64) Error!void {
    var tmp: [20]u8 = undefined;
    var v = value;
    var start: usize = tmp.len;
    while (true) {
        start -= 1;
        tmp[start] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    try appendSlice(buf, pos, tmp[start..]);
}

/// Write canonical RFC 7638 P-256 public JWK JSON: {"crv":"P-256","kty":"EC","x":"...","y":"..."}
pub fn formatCanonicalJwk(pub_sec1: *const [65]u8, out: []u8) Error![]const u8 {
    if (pub_sec1[0] != 0x04) return error.InvalidKey;
    var x_b64: [43]u8 = undefined;
    var y_b64: [43]u8 = undefined;
    const x_str = try encodeBase64Url(pub_sec1[1..33], &x_b64);
    const y_str = try encodeBase64Url(pub_sec1[33..65], &y_b64);
    var pos: usize = 0;
    try appendSlice(out, &pos, "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"");
    try appendSlice(out, &pos, x_str);
    try appendSlice(out, &pos, "\",\"y\":\"");
    try appendSlice(out, &pos, y_str);
    try appendSlice(out, &pos, "\"}");
    return out[0..pos];
}

/// Compute RFC 7638 SHA-256 JWK thumbprint encoded as base64url (43 bytes).
pub fn computeJkt(pub_sec1: *const [65]u8, out: *[43]u8) Error![]const u8 {
    var jwk_buf: [max_jwk_json_bytes]u8 = undefined;
    const canonical = try formatCanonicalJwk(pub_sec1, &jwk_buf);
    var digest: [32]u8 = undefined;
    Sha256.hash(canonical, &digest, .{});
    return encodeBase64Url(&digest, out);
}

/// Compute RFC 9449 `ath` (base64url SHA-256 of ASCII access token).
pub fn computeAth(access_token: []const u8, out: *[43]u8) Error![]const u8 {
    if (access_token.len == 0) return error.InvalidClaim;
    var digest: [32]u8 = undefined;
    Sha256.hash(access_token, &digest, .{});
    return encodeBase64Url(&digest, out);
}

/// Build and ES256-sign an RFC 9449 DPoP proof JWT directly into `out`.
pub fn buildProof(
    out: []u8,
    key: *const device_key.KeyPair,
    spec: ProofSpec,
) Error![]const u8 {
    if (!isSafeClaim(spec.htm) or !isSafeClaim(spec.htu) or !isSafeClaim(spec.jti)) {
        return error.InvalidClaim;
    }
    if (spec.jti.len < 8 or spec.jti.len > 128) return error.InvalidClaim;
    if (spec.nonce) |n| {
        if (!isSafeClaim(n)) return error.InvalidClaim;
    }
    if (spec.ath) |a| {
        if (!isSafeClaim(a)) return error.InvalidClaim;
    }

    var jwk_buf: [max_jwk_json_bytes]u8 = undefined;
    const canonical_jwk = try formatCanonicalJwk(&key.public_sec1, &jwk_buf);

    var hdr_json: [320]u8 = undefined;
    var hpos: usize = 0;
    try appendSlice(&hdr_json, &hpos, "{\"typ\":\"dpop+jwt\",\"alg\":\"ES256\",\"jwk\":");
    try appendSlice(&hdr_json, &hpos, canonical_jwk);
    try appendSlice(&hdr_json, &hpos, "}");

    var pay_json: [512]u8 = undefined;
    var ppos: usize = 0;
    try appendSlice(&pay_json, &ppos, "{\"htm\":\"");
    try appendSlice(&pay_json, &ppos, spec.htm);
    try appendSlice(&pay_json, &ppos, "\",\"htu\":\"");
    try appendSlice(&pay_json, &ppos, spec.htu);
    try appendSlice(&pay_json, &ppos, "\",\"iat\":");
    try appendU64(&pay_json, &ppos, spec.iat);
    try appendSlice(&pay_json, &ppos, ",\"jti\":\"");
    try appendSlice(&pay_json, &ppos, spec.jti);
    try appendSlice(&pay_json, &ppos, "\"");
    if (spec.nonce) |n| {
        try appendSlice(&pay_json, &ppos, ",\"nonce\":\"");
        try appendSlice(&pay_json, &ppos, n);
        try appendSlice(&pay_json, &ppos, "\"");
    }
    if (spec.ath) |a| {
        try appendSlice(&pay_json, &ppos, ",\"ath\":\"");
        try appendSlice(&pay_json, &ppos, a);
        try appendSlice(&pay_json, &ppos, "\"");
    }
    try appendSlice(&pay_json, &ppos, "}");

    var pos: usize = 0;
    const hdr_b64 = try encodeBase64Url(hdr_json[0..hpos], out[pos..]);
    pos += hdr_b64.len;
    try appendSlice(out, &pos, ".");
    const pay_b64 = try encodeBase64Url(pay_json[0..ppos], out[pos..]);
    pos += pay_b64.len;

    const sig_raw = try key.sign(out[0..pos], spec.noise);
    try appendSlice(out, &pos, ".");
    const sig_b64 = try encodeBase64Url(&sig_raw, out[pos..]);
    pos += sig_b64.len;
    return out[0..pos];
}

test "dpop proof builds valid RFC 9449 ES256 JWT with RFC 7638 jkt and ath" {
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 11 + 5);
    var kp = try device_key.KeyPair.generate(&seed, 1);
    defer kp.wipe();

    var jkt_buf: [43]u8 = undefined;
    const jkt = try computeJkt(&kp.public_sec1, &jkt_buf);
    try std.testing.expectEqual(@as(usize, 43), jkt.len);

    var ath_buf: [43]u8 = undefined;
    const ath = try computeAth("sample-access-token-1234", &ath_buf);
    try std.testing.expectEqual(@as(usize, 43), ath.len);

    var proof_buf: [max_proof_bytes]u8 = undefined;
    const jwt = try buildProof(&proof_buf, &kp, .{
        .htm = "GET",
        .htu = "https://preview.nihos.mikaki.org/v1/bookshelf/manifest",
        .iat = 1798800000,
        .jti = "jti-0123456789abcdef",
        .nonce = "nonce-abcdef0123456789",
        .ath = ath,
    });

    const dot1 = std.mem.indexOfScalar(u8, jwt, '.') orelse return error.MalformedJwt;
    const dot2 = std.mem.indexOfScalarPos(u8, jwt, dot1 + 1, '.') orelse return error.MalformedJwt;
    try std.testing.expect(std.mem.indexOfScalarPos(u8, jwt, dot2 + 1, '.') == null);

    var sig_raw: [64]u8 = undefined;
    try std.base64.url_safe_no_pad.Decoder.decode(&sig_raw, jwt[dot2 + 1 ..]);
    const sig = device_key.Ecdsa.Signature.fromBytes(sig_raw);
    const pk = try device_key.Ecdsa.PublicKey.fromSec1(&kp.public_sec1);
    try sig.verify(jwt[0..dot2], pk);

    var pay_decoded: [512]u8 = undefined;
    const pay_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(jwt[dot1 + 1 .. dot2]);
    try std.base64.url_safe_no_pad.Decoder.decode(pay_decoded[0..pay_len], jwt[dot1 + 1 .. dot2]);
    const pay_str = pay_decoded[0..pay_len];
    try std.testing.expect(std.mem.indexOf(u8, pay_str, "\"nonce\":\"nonce-abcdef0123456789\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pay_str, "\"ath\":\"") != null);

    // Reject claim injection and short jti.
    try std.testing.expectError(error.InvalidClaim, buildProof(&proof_buf, &kp, .{
        .htm = "GET\"",
        .htu = "https://preview.nihos.mikaki.org/v1/bookshelf/manifest",
        .iat = 1798800000,
        .jti = "jti-0123456789abcdef",
    }));
    try std.testing.expectError(error.InvalidClaim, buildProof(&proof_buf, &kp, .{
        .htm = "GET",
        .htu = "https://preview.nihos.mikaki.org/v1/bookshelf/manifest",
        .iat = 1798800000,
        .jti = "short",
    }));
}
