//! P-256 (ECDSA / SHA-256) device identity, canonical request signing, and
//! versioned durable record encoding for Tab5 cloud authentication.
//!
//! Pure Zig, allocation-free, freestanding RV32 compatible. Does not claim
//! hardware entropy qualification or hardware-sealed key storage.
const std = @import("std");

pub const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Protection = enum(u8) {
    unsealed_sqld = 1,
    hardware_sealed = 2,
};

pub const Error = error{
    WeakEntropy,
    InvalidKey,
    InvalidSignature,
    InvalidRecord,
    ChecksumMismatch,
    KeyMismatch,
    BufferTooSmall,
};

pub const record_version: u8 = 1;
pub const binary_record_bytes: usize = 128;
pub const ascii_header = "NIHOS-DEVKEY-1\n";
pub const ascii_record_bytes: usize = ascii_header.len + binary_record_bytes * 2 + 1;
pub const default_store_name = "device-key.v1";

const binary_magic: [16]u8 = "NIHOS-DEVKEY-1\x00\x00".*;
const auth_domain = "NIHOS-AUTH-V1\n";
const hex_digits = "0123456789abcdef";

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

fn isConstantBytes(bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    return std.mem.allEqual(u8, bytes, bytes[0]);
}

fn updateAuthPayload(
    target: anytype,
    method: []const u8,
    path: []const u8,
    timestamp_unix: u64,
    body_sha256: *const [32]u8,
) void {
    target.update(auth_domain);
    target.update(method);
    target.update("\n");
    target.update(path);
    target.update("\n");

    var ts_buf: [20]u8 = undefined;
    var value = timestamp_unix;
    var start: usize = ts_buf.len;
    while (true) {
        start -= 1;
        ts_buf[start] = '0' + @as(u8, @intCast(value % 10));
        value /= 10;
        if (value == 0) break;
    }
    target.update(ts_buf[start..]);
    target.update("\n");

    var body_hex: [64]u8 = undefined;
    encodeHexLower(body_sha256, &body_hex);
    target.update(&body_hex);
    target.update("\n");
}

pub const KeyPair = struct {
    secret: [32]u8 = @splat(0),
    public_sec1: [65]u8 = @splat(0),
    key_id: [32]u8 = @splat(0),
    epoch: u32 = 0,
    protection: Protection = .unsealed_sqld,

    /// Derive a P-256 device keypair from a 32-byte entropy seed.
    /// Rejects constant-byte seeds (all-0x00, all-0xff, etc.) fail-closed.
    pub fn generate(seed: *const [32]u8, epoch: u32) Error!KeyPair {
        if (isConstantBytes(seed)) return error.WeakEntropy;
        var kp = Ecdsa.KeyPair.generateDeterministic(seed.*) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        var result = KeyPair{
            .secret = kp.secret_key.toBytes(),
            .public_sec1 = kp.public_key.toUncompressedSec1(),
            .key_id = @splat(0),
            .epoch = epoch,
            .protection = .unsealed_sqld,
        };
        Sha256.hash(&result.public_sec1, &result.key_id, .{});
        return result;
    }

    /// Reconstruct a KeyPair and verify derived public key / key_id from a secret scalar.
    pub fn fromSecret(secret: *const [32]u8, epoch: u32, protection: Protection) Error!KeyPair {
        if (std.mem.allEqual(u8, secret, 0)) return error.InvalidKey;
        var sk = Ecdsa.SecretKey.fromBytes(secret.*) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        var result = KeyPair{
            .secret = kp.secret_key.toBytes(),
            .public_sec1 = kp.public_key.toUncompressedSec1(),
            .key_id = @splat(0),
            .epoch = epoch,
            .protection = protection,
        };
        Sha256.hash(&result.public_sec1, &result.key_id, .{});
        return result;
    }

    pub fn publicCompressed(self: *const KeyPair) Error![33]u8 {
        const pk = Ecdsa.PublicKey.fromSec1(&self.public_sec1) catch return error.InvalidKey;
        return pk.toCompressedSec1();
    }

    pub fn keyIdHex(self: *const KeyPair) [64]u8 {
        var out: [64]u8 = undefined;
        encodeHexLower(&self.key_id, &out);
        return out;
    }

    /// Produce a raw 64-byte (r || s) big-endian ES256 signature.
    pub fn sign(self: *const KeyPair, message: []const u8, noise: ?[32]u8) Error![64]u8 {
        if (noise) |n| {
            if (isConstantBytes(&n)) return error.WeakEntropy;
        }
        var sk = Ecdsa.SecretKey.fromBytes(self.secret) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        const sig = kp.sign(message, noise) catch return error.InvalidSignature;
        return sig.toBytes();
    }

    /// Produce a DER-encoded ES256 signature into caller-owned storage.
    pub fn signDer(
        self: *const KeyPair,
        message: []const u8,
        noise: ?[32]u8,
        out: *[Ecdsa.Signature.der_encoded_length_max]u8,
    ) Error![]const u8 {
        if (noise) |n| {
            if (isConstantBytes(&n)) return error.WeakEntropy;
        }
        var sk = Ecdsa.SecretKey.fromBytes(self.secret) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        const sig = kp.sign(message, noise) catch return error.InvalidSignature;
        return sig.toDer(out);
    }

    /// Sign a canonical NIHOS-AUTH-V1 HTTP request digest incrementally.
    pub fn signAuthRequest(
        self: *const KeyPair,
        method: []const u8,
        path: []const u8,
        timestamp_unix: u64,
        body_sha256: *const [32]u8,
        noise: ?[32]u8,
    ) Error![64]u8 {
        if (noise) |n| {
            if (isConstantBytes(&n)) return error.WeakEntropy;
        }
        var sk = Ecdsa.SecretKey.fromBytes(self.secret) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        var st = kp.signer(noise) catch return error.InvalidSignature;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&st));
        updateAuthPayload(&st, method, path, timestamp_unix, body_sha256);
        const sig = st.finalize() catch return error.InvalidSignature;
        return sig.toBytes();
    }

    pub fn wipe(self: *KeyPair) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

pub fn verify(public_sec1: *const [65]u8, message: []const u8, sig_raw: *const [64]u8) Error!void {
    const pk = Ecdsa.PublicKey.fromSec1(public_sec1) catch return error.InvalidKey;
    const sig = Ecdsa.Signature.fromBytes(sig_raw.*);
    sig.verify(message, pk) catch return error.InvalidSignature;
}

pub fn verifyDer(public_sec1: *const [65]u8, message: []const u8, sig_der: []const u8) Error!void {
    const pk = Ecdsa.PublicKey.fromSec1(public_sec1) catch return error.InvalidKey;
    const sig = Ecdsa.Signature.fromDer(sig_der) catch return error.InvalidSignature;
    sig.verify(message, pk) catch return error.InvalidSignature;
}

pub fn verifyAuthRequest(
    public_sec1: *const [65]u8,
    method: []const u8,
    path: []const u8,
    timestamp_unix: u64,
    body_sha256: *const [32]u8,
    sig_raw: *const [64]u8,
) Error!void {
    const pk = Ecdsa.PublicKey.fromSec1(public_sec1) catch return error.InvalidKey;
    const sig = Ecdsa.Signature.fromBytes(sig_raw.*);
    var v = sig.verifier(pk) catch return error.InvalidSignature;
    updateAuthPayload(&v, method, path, timestamp_unix, body_sha256);
    v.verify() catch return error.InvalidSignature;
}

/// Encode a KeyPair into the 272-byte ASCII hex NIHOS-DEVKEY-1 record.
/// Safe to store directly via xy storage.Client.save (UTF-8 / ASCII).
pub fn encodeRecord(key: *const KeyPair, out: *[ascii_record_bytes]u8) void {
    var bin: [binary_record_bytes]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &bin);
    @memcpy(bin[0..16], &binary_magic);
    bin[16] = record_version;
    bin[17] = @backingInt(key.protection);
    std.mem.writeInt(u16, bin[18..20], 0, .little);
    std.mem.writeInt(u32, bin[20..24], key.epoch, .little);
    @memcpy(bin[24..56], &key.secret);
    @memcpy(bin[56..121], &key.public_sec1);
    const crc = std.hash.Crc32.hash(bin[0..124]);
    std.mem.writeInt(u32, bin[124..128], crc, .little);

    @memcpy(out[0..ascii_header.len], ascii_header);
    encodeHexLower(&bin, out[ascii_header.len .. ascii_header.len + binary_record_bytes * 2]);
    out[ascii_record_bytes - 1] = '\n';
}

/// Decode, checksum-verify, and re-derive a KeyPair from an ASCII NIHOS-DEVKEY-1 record.
pub fn decodeRecord(encoded: []const u8) Error!KeyPair {
    if (encoded.len != ascii_record_bytes) return error.InvalidRecord;
    if (!std.mem.startsWith(u8, encoded, ascii_header)) return error.InvalidRecord;
    if (encoded[ascii_record_bytes - 1] != '\n') return error.InvalidRecord;

    var bin: [binary_record_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &bin);
    try decodeHexLower(encoded[ascii_header.len .. ascii_header.len + binary_record_bytes * 2], &bin);

    if (!std.mem.eql(u8, bin[0..16], &binary_magic)) return error.InvalidRecord;
    if (bin[16] != record_version) return error.InvalidRecord;
    const protection: Protection = switch (bin[17]) {
        @backingInt(Protection.unsealed_sqld) => .unsealed_sqld,
        @backingInt(Protection.hardware_sealed) => .hardware_sealed,
        else => return error.InvalidRecord,
    };
    if (std.mem.readInt(u16, bin[18..20], .little) != 0) return error.InvalidRecord;
    if (!std.mem.allEqual(u8, bin[121..124], 0)) return error.InvalidRecord;

    const expected_crc = std.mem.readInt(u32, bin[124..128], .little);
    const actual_crc = std.hash.Crc32.hash(bin[0..124]);
    if (expected_crc != actual_crc) return error.ChecksumMismatch;

    const epoch = std.mem.readInt(u32, bin[20..24], .little);
    var derived = try KeyPair.fromSecret(bin[24..56], epoch, protection);
    if (!std.crypto.timing_safe.eql([65]u8, derived.public_sec1, bin[56..121].*)) {
        derived.wipe();
        return error.KeyMismatch;
    }
    return derived;
}

/// Persist an encoded device key via a storage client providing save(name, bytes).
pub fn saveToStorage(client: anytype, name: []const u8, key: *const KeyPair) !void {
    var record: [ascii_record_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &record);
    encodeRecord(key, &record);
    try client.save(name, &record);
}

/// Load and validate a device key via a storage client providing load(name, dst).
pub fn loadFromStorage(client: anytype, name: []const u8) !KeyPair {
    var scratch: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    const loaded = try client.load(name, &scratch);
    return decodeRecord(loaded);
}

/// Revoke (remove) a stored device key via a storage client providing remove(name).
pub fn revokeFromStorage(client: anytype, name: []const u8) !void {
    try client.remove(name);
}

test "weak entropy seeds and noise are rejected fail-closed" {
    const zeros: [32]u8 = @splat(0x00);
    const ones: [32]u8 = @splat(0xff);
    const repeated: [32]u8 = @splat(0x5a);
    try std.testing.expectError(error.WeakEntropy, KeyPair.generate(&zeros, 1));
    try std.testing.expectError(error.WeakEntropy, KeyPair.generate(&ones, 1));
    try std.testing.expectError(error.WeakEntropy, KeyPair.generate(&repeated, 1));

    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i + 1);
    var kp = try KeyPair.generate(&seed, 1);
    defer kp.wipe();
    try std.testing.expectError(error.WeakEntropy, kp.sign("msg", zeros));
    try std.testing.expectError(error.WeakEntropy, kp.sign("msg", ones));
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    try std.testing.expectError(error.WeakEntropy, kp.signDer("msg", repeated, &der_buf));
    const body_hash: [32]u8 = @splat(0x11);
    try std.testing.expectError(error.WeakEntropy, kp.signAuthRequest("POST", "/v1/sync", 1700000000, &body_hash, zeros));
}

test "keygen, ES256 raw/DER/auth signing, verification, and tamper rejection" {
    var seed_a: [32]u8 = undefined;
    var seed_b: [32]u8 = undefined;
    var noise: [32]u8 = undefined;
    for (0..32) |i| {
        seed_a[i] = @truncate(i * 7 + 3);
        seed_b[i] = @truncate(i * 11 + 5);
        noise[i] = @truncate(i * 13 + 9);
    }

    var kp_a = try KeyPair.generate(&seed_a, 7);
    defer kp_a.wipe();
    var kp_b = try KeyPair.generate(&seed_b, 8);
    defer kp_b.wipe();

    const compressed = try kp_a.publicCompressed();
    try std.testing.expect(compressed[0] == 0x02 or compressed[0] == 0x03);
    const id_hex = kp_a.keyIdHex();
    try std.testing.expectEqual(@as(usize, 64), id_hex.len);

    const msg = "nihos device key signature test";
    const sig_det = try kp_a.sign(msg, null);
    try verify(&kp_a.public_sec1, msg, &sig_det);

    const sig_hedged = try kp_a.sign(msg, noise);
    try verify(&kp_a.public_sec1, msg, &sig_hedged);

    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_der = try kp_a.signDer(msg, noise, &der_buf);
    try verifyDer(&kp_a.public_sec1, msg, sig_der);

    var body_hash: [32]u8 = undefined;
    Sha256.hash("{\"books\":[]}", &body_hash, .{});
    const auth_sig = try kp_a.signAuthRequest("POST", "/v1/bookshelf/sync", 1_767_067_200, &body_hash, noise);
    try verifyAuthRequest(&kp_a.public_sec1, "POST", "/v1/bookshelf/sync", 1_767_067_200, &body_hash, &auth_sig);

    // Negative checks: flipped message, flipped signature, wrong key, wrong auth fields.
    try std.testing.expectError(error.InvalidSignature, verify(&kp_a.public_sec1, "nihos device key signature tesu", &sig_det));
    var bad_sig = sig_det;
    bad_sig[63] ^= 0x01;
    try std.testing.expectError(error.InvalidSignature, verify(&kp_a.public_sec1, msg, &bad_sig));
    try std.testing.expectError(error.InvalidSignature, verify(&kp_b.public_sec1, msg, &sig_det));
    try std.testing.expectError(error.InvalidSignature, verifyAuthRequest(&kp_a.public_sec1, "GET", "/v1/bookshelf/sync", 1_767_067_200, &body_hash, &auth_sig));
    try std.testing.expectError(error.InvalidSignature, verifyAuthRequest(&kp_a.public_sec1, "POST", "/v1/bookshelf/sync", 1_767_067_201, &body_hash, &auth_sig));

    // Wipe zeroes the entire struct.
    kp_a.wipe();
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&kp_a), 0));
}

test "NIHOS-DEVKEY-1 record round-trip and corruption rejection" {
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i * 5 + 1);
    var kp = try KeyPair.generate(&seed, 42);
    defer kp.wipe();

    var rec: [ascii_record_bytes]u8 = undefined;
    encodeRecord(&kp, &rec);
    try std.testing.expect(std.mem.startsWith(u8, &rec, ascii_header));
    try std.testing.expectEqual(@as(u8, '\n'), rec[ascii_record_bytes - 1]);

    var restored = try decodeRecord(&rec);
    defer restored.wipe();
    try std.testing.expectEqual(kp.epoch, restored.epoch);
    try std.testing.expectEqual(kp.protection, restored.protection);
    try std.testing.expectEqualSlices(u8, &kp.secret, &restored.secret);
    try std.testing.expectEqualSlices(u8, &kp.public_sec1, &restored.public_sec1);
    try std.testing.expectEqualSlices(u8, &kp.key_id, &restored.key_id);

    // Flipped header.
    var bad_header = rec;
    bad_header[0] = 'X';
    try std.testing.expectError(error.InvalidRecord, decodeRecord(&bad_header));

    // Uppercase / invalid hex digit.
    var bad_hex = rec;
    bad_hex[ascii_header.len] = 'G';
    try std.testing.expectError(error.InvalidRecord, decodeRecord(&bad_hex));

    // Flipped CRC character.
    var bad_crc = rec;
    const last_hex = ascii_record_bytes - 2;
    bad_crc[last_hex] = if (bad_crc[last_hex] == '0') '1' else '0';
    try std.testing.expectError(error.ChecksumMismatch, decodeRecord(&bad_crc));

    // Tampered secret with recomputed CRC must fail KeyMismatch against stored public key.
    var tampered_bin: [binary_record_bytes]u8 = undefined;
    try decodeHexLower(rec[ascii_header.len .. ascii_header.len + binary_record_bytes * 2], &tampered_bin);
    tampered_bin[24] ^= 0x01;
    std.mem.writeInt(u32, tampered_bin[124..128], std.hash.Crc32.hash(tampered_bin[0..124]), .little);
    var tampered_rec = rec;
    encodeHexLower(&tampered_bin, tampered_rec[ascii_header.len .. ascii_header.len + binary_record_bytes * 2]);
    try std.testing.expectError(error.KeyMismatch, decodeRecord(&tampered_rec));
}

test "durable device key lifecycle and fault injection via storage client contract" {
    const FakeClient = struct {
        exists: bool = false,
        len: usize = 0,
        data: [512]u8 = @splat(0),
        fail_next: ?anyerror = null,

        fn save(self: *@This(), _: []const u8, bytes: []const u8) !void {
            if (self.fail_next) |err| {
                self.fail_next = null;
                return err;
            }
            if (bytes.len > self.data.len) return error.StorageFull;
            @memcpy(self.data[0..bytes.len], bytes);
            self.len = bytes.len;
            self.exists = true;
        }

        fn load(self: *@This(), _: []const u8, dst: []u8) ![]const u8 {
            if (self.fail_next) |err| {
                self.fail_next = null;
                return err;
            }
            if (!self.exists) return error.StorageNotFound;
            @memcpy(dst[0..self.len], self.data[0..self.len]);
            return dst[0..self.len];
        }

        fn remove(self: *@This(), _: []const u8) !void {
            if (self.fail_next) |err| {
                self.fail_next = null;
                return err;
            }
            self.exists = false;
            self.len = 0;
            @memset(&self.data, 0);
        }
    };

    var store = FakeClient{};
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i * 3 + 17);
    var kp = try KeyPair.generate(&seed, 1);
    const saved_id = kp.key_id;
    const saved_pub = kp.public_sec1;

    try saveToStorage(&store, default_store_name, &kp);
    kp.wipe();
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&kp), 0));

    var reloaded = try loadFromStorage(&store, default_store_name);
    defer reloaded.wipe();
    try std.testing.expectEqualSlices(u8, &saved_id, &reloaded.key_id);
    try std.testing.expectEqualSlices(u8, &saved_pub, &reloaded.public_sec1);
    const sig = try reloaded.sign("after reboot", null);
    try verify(&saved_pub, "after reboot", &sig);

    store.fail_next = error.StorageUnavailable;
    try std.testing.expectError(error.StorageUnavailable, loadFromStorage(&store, default_store_name));
    store.fail_next = error.StorageFull;
    try std.testing.expectError(error.StorageFull, saveToStorage(&store, default_store_name, &reloaded));

    try revokeFromStorage(&store, default_store_name);
    try std.testing.expectError(error.StorageNotFound, loadFromStorage(&store, default_store_name));
}
