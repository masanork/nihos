//! Standalone ESP32-P4 Tab5 qualification probe for RFC 1035 DNS-over-UDP,
//! X.509 3-tier P-256 chain/hostname verification (`NIHOS-TRUST-1`), and the
//! `NIHOS-SYNC-1` client state machine (power-loss rollback, key-loss, and
//! HTTP 401 revocation). Measures real silicon cycles, µs, and stack high-water.
const std = @import("std");
const timers = @import("timer_group");
const pkg = @import("sync_pkg");
const reader = @import("reader_pkg");
const kusa = @import("kusa_excerpt");
const dns = pkg.dns_client;
const sync = pkg.sync_client;
const dk = sync.device_key;
const dpop = sync.dpop;
const trust = sync.tls_trust;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const panic = std.debug.no_panic;

extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;
extern var __stack0_bottom: u8;
extern var __stack0_top: u8;

fn reg(address: usize) *volatile u32 {
    return @ptrFromInt(address);
}

fn readCycles() u32 {
    return asm volatile ("csrr %[v], mcycle"
        : [v] "=r" (-> u32),
    );
}

fn readSp() usize {
    return asm volatile ("mv %[v], sp"
        : [v] "=r" (-> usize),
    );
}

fn print(bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') _ = nih_rom_putc('\r');
        _ = nih_rom_putc(byte);
    }
}

fn printDec(value: u64) void {
    var buf: [20]u8 = undefined;
    var v = value;
    var start: usize = buf.len;
    while (true) {
        start -= 1;
        buf[start] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    print(buf[start..]);
}

fn printHex(value: u32) void {
    const digits = "0123456789abcdef";
    for (0..8) |i| {
        _ = nih_rom_putc(digits[(value >> @as(u5, @intCast(28 - i * 4))) & 15]);
    }
}

fn halt() noreturn {
    while (true) asm volatile ("wfi");
}

export fn nih_sync_exception(cause: u32, pc: u32, value: u32) callconv(.c) noreturn {
    print("\nNIHOS_SYNC_TRAP cause=");
    printHex(cause);
    print(" pc=");
    printHex(pc);
    print(" value=");
    printHex(value);
    print("\n");
    halt();
}

noinline fn paintStack() void {
    const bottom = @intFromPtr(&__stack0_bottom);
    const sp = readSp();
    if (sp <= bottom + 128) return;
    const limit = sp - 128;
    var p = bottom;
    while (p < limit) : (p += 1) {
        @as(*volatile u8, @ptrFromInt(p)).* = 0xa5;
    }
}

noinline fn measureStack() usize {
    const bottom = @intFromPtr(&__stack0_bottom);
    const top = @intFromPtr(&__stack0_top);
    var p = bottom;
    while (p < top) : (p += 1) {
        if (@as(*const volatile u8, @ptrFromInt(p)).* != 0xa5) break;
    }
    return top - p;
}

fn printOp(name: []const u8, ok: bool, cycles: u32, us: u64, stack_used: usize, mhz: u32) void {
    const cyc_360_us: u64 = @as(u64, cycles) / 360;
    print("NIHOS_SYNC_OP op=");
    print(name);
    print(" ok=");
    printDec(@intFromBool(ok));
    print(" cycles=");
    printDec(cycles);
    print(" us=");
    printDec(us);
    print(" proj360_us=");
    printDec(cyc_360_us);
    print(" stack=");
    printDec(stack_used);
    print(" boot_mhz=");
    printDec(mhz);
    print("\n");
}

// Static .bss buffers (never placed on stack).
var trust_store: trust.TrustStore = .{};
var reloaded_store: trust.TrustStore = .{};
var trust_rec_buf: [4096]u8 = @splat(0);
var sync_client: sync.Client = .{};
var sync_reboot: sync.Client = .{};
var req_buf: [1024]u8 = @splat(0);
var root_der_buf: [1280]u8 = @splat(0);
var inter_der_buf: [1280]u8 = @splat(0);
var leaf_der_buf: [1280]u8 = @splat(0);
var tampered_leaf_buf: [1280]u8 = @splat(0);
var root_der_len: usize = 0;
var inter_der_len: usize = 0;
var leaf_der_len: usize = 0;
var root_fp_store: [32]u8 = @splat(0);
var inter_fp_store: [32]u8 = @splat(0);
var kv_store: FakeKv = .{};

const FakeKv = struct {
    has_key: bool = false,
    key_len: usize = 0,
    key_buf: [512]u8 = @splat(0),
    has_sync: bool = false,
    sync_len: usize = 0,
    sync_buf: [512]u8 = @splat(0),
    fail_next_save: bool = false,

    pub fn save(self: *FakeKv, path: []const u8, bytes: []const u8) !void {
        if (self.fail_next_save) {
            self.fail_next_save = false;
            return error.StorageUnavailable;
        }
        if (std.mem.eql(u8, path, dk.default_store_name)) {
            @memcpy(self.key_buf[0..bytes.len], bytes);
            self.key_len = bytes.len;
            self.has_key = true;
        } else if (std.mem.eql(u8, path, sync.default_store_name)) {
            @memcpy(self.sync_buf[0..bytes.len], bytes);
            self.sync_len = bytes.len;
            self.has_sync = true;
        } else return error.StorageFailed;
    }

    pub fn load(self: *FakeKv, path: []const u8, out: []u8) ![]const u8 {
        if (std.mem.eql(u8, path, dk.default_store_name)) {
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

    pub fn remove(self: *FakeKv, path: []const u8) !void {
        if (std.mem.eql(u8, path, dk.default_store_name)) {
            if (!self.has_key) return error.StorageNotFound;
            self.has_key = false;
            self.key_len = 0;
            @memset(&self.key_buf, 0);
        } else return error.StorageNotFound;
    }
};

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
    try attr.writeTlv(0x06, &.{ 0x55, 0x04, 0x03 });
    try attr.writeTlv(0x0c, cn);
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

fn buildCert(
    out: []u8,
    subject_cn: []const u8,
    issuer_cn: []const u8,
    subject_pub: [65]u8,
    issuer_kp: Ecdsa.KeyPair,
    nb: *const [13]u8,
    na: *const [13]u8,
    is_ca: bool,
    san_dns: ?[]const u8,
) !usize {
    const oid_sig = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
    const oid_ec = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    const oid_p256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
    var sai_b: [32]u8 = undefined;
    var sai = DerBuilder{ .buf = &sai_b };
    try sai.writeTlv(0x06, &oid_sig);
    var sa_b: [40]u8 = undefined;
    var sa = DerBuilder{ .buf = &sa_b };
    try sa.writeTlv(0x30, sai.slice());
    var idn_b: [200]u8 = undefined;
    const idn = try buildName(&idn_b, issuer_cn);
    var sdn_b: [200]u8 = undefined;
    const sdn = try buildName(&sdn_b, subject_cn);
    var val_in: [30]u8 = undefined;
    val_in[0] = 0x17;
    val_in[1] = 13;
    @memcpy(val_in[2..15], nb);
    val_in[15] = 0x17;
    val_in[16] = 13;
    @memcpy(val_in[17..30], na);
    var val_b: [40]u8 = undefined;
    var val = DerBuilder{ .buf = &val_b };
    try val.writeTlv(0x30, &val_in);
    var spai_b: [48]u8 = undefined;
    var spai = DerBuilder{ .buf = &spai_b };
    try spai.writeTlv(0x06, &oid_ec);
    try spai.writeTlv(0x06, &oid_p256);
    var spa_b: [64]u8 = undefined;
    var spa = DerBuilder{ .buf = &spa_b };
    try spa.writeTlv(0x30, spai.slice());
    var bits: [66]u8 = undefined;
    bits[0] = 0;
    @memcpy(bits[1..66], &subject_pub);
    var spki_in_b: [160]u8 = undefined;
    var spki_in = DerBuilder{ .buf = &spki_in_b };
    try spki_in.writeAll(spa.slice());
    try spki_in.writeTlv(0x03, &bits);
    var spki_b: [180]u8 = undefined;
    var spki = DerBuilder{ .buf = &spki_b };
    try spki.writeTlv(0x30, spki_in.slice());
    var ex_seq_b: [256]u8 = undefined;
    var ex_seq = DerBuilder{ .buf = &ex_seq_b };
    if (is_ca) {
        var bc_b: [16]u8 = undefined;
        var bc = DerBuilder{ .buf = &bc_b };
        try bc.writeTlv(0x01, &.{0xff});
        var bcs_b: [20]u8 = undefined;
        var bcs = DerBuilder{ .buf = &bcs_b };
        try bcs.writeTlv(0x30, bc.slice());
        var ei_b: [64]u8 = undefined;
        var ei = DerBuilder{ .buf = &ei_b };
        try ei.writeTlv(0x06, &.{ 0x55, 0x1d, 0x13 });
        try ei.writeTlv(0x01, &.{0xff});
        try ei.writeTlv(0x04, bcs.slice());
        try ex_seq.writeTlv(0x30, ei.slice());
    }
    if (san_dns) |d| {
        var gn_b: [160]u8 = undefined;
        var gn = DerBuilder{ .buf = &gn_b };
        try gn.writeTlv(0x82, d);
        var gns_b: [180]u8 = undefined;
        var gns = DerBuilder{ .buf = &gns_b };
        try gns.writeTlv(0x30, gn.slice());
        var ei_b: [220]u8 = undefined;
        var ei = DerBuilder{ .buf = &ei_b };
        try ei.writeTlv(0x06, &.{ 0x55, 0x1d, 0x11 });
        try ei.writeTlv(0x04, gns.slice());
        try ex_seq.writeTlv(0x30, ei.slice());
    }
    var tbs_in_b: [1024]u8 = undefined;
    var tbs_in = DerBuilder{ .buf = &tbs_in_b };
    try tbs_in.writeAll(&.{ 0xa0, 0x03, 0x02, 0x01, 0x02 });
    try tbs_in.writeTlv(0x02, &.{ 0x01, 0x23 });
    try tbs_in.writeAll(sa.slice());
    try tbs_in.writeAll(idn);
    try tbs_in.writeAll(val.slice());
    try tbs_in.writeAll(sdn);
    try tbs_in.writeAll(spki.slice());
    if (ex_seq.pos > 0) {
        var exts_b: [280]u8 = undefined;
        var exts = DerBuilder{ .buf = &exts_b };
        try exts.writeTlv(0x30, ex_seq.slice());
        try tbs_in.writeTlv(0xa3, exts.slice());
    }
    var tbs_b: [1060]u8 = undefined;
    var tbs = DerBuilder{ .buf = &tbs_b };
    try tbs.writeTlv(0x30, tbs_in.slice());
    const sig = try issuer_kp.sign(tbs.slice(), null);
    var der_sig_b: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der_sig = sig.toDer(&der_sig_b);
    var sig_bits: [Ecdsa.Signature.der_encoded_length_max + 1]u8 = undefined;
    sig_bits[0] = 0;
    @memcpy(sig_bits[1 .. 1 + der_sig.len], der_sig);
    var cert_in_b: [1200]u8 = undefined;
    var cert_in = DerBuilder{ .buf = &cert_in_b };
    try cert_in.writeAll(tbs.slice());
    try cert_in.writeAll(sa.slice());
    try cert_in.writeTlv(0x03, sig_bits[0 .. 1 + der_sig.len]);
    var cert = DerBuilder{ .buf = out };
    try cert.writeTlv(0x30, cert_in.slice());
    return cert.pos;
}

noinline fn opDns() bool {
    var qbuf: [dns.max_packet_bytes]u8 = undefined;
    const q = dns.encodeQuery(&qbuf, 0x4242, "sync.nihos.example") catch return false;
    if (q.len != 36) return false;
    var rbuf: [128]u8 = @splat(0);
    std.mem.writeInt(u16, rbuf[0..2], 0x4242, .big);
    std.mem.writeInt(u16, rbuf[2..4], 0x8180, .big);
    std.mem.writeInt(u16, rbuf[4..6], 1, .big);
    std.mem.writeInt(u16, rbuf[6..8], 1, .big);
    const qn = "\x04sync\x05nihos\x07example\x00";
    @memcpy(rbuf[12..][0..qn.len], qn);
    var p: usize = 12 + qn.len;
    std.mem.writeInt(u16, rbuf[p..][0..2], 1, .big);
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big);
    p += 4;
    rbuf[p] = 0xc0;
    rbuf[p + 1] = 0x0c;
    p += 2;
    std.mem.writeInt(u16, rbuf[p..][0..2], 1, .big);
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big);
    std.mem.writeInt(u32, rbuf[p + 4 ..][0..4], 120, .big);
    std.mem.writeInt(u16, rbuf[p + 8 ..][0..2], 4, .big);
    p += 10;
    rbuf[p..][0..4].* = .{ 198, 51, 100, 9 };
    p += 4;
    const resp = dns.decodeResponse(rbuf[0..p], 0x4242, "sync.nihos.example") catch return false;
    if (resp.count != 1 or resp.answers[0].ip[0] != 198 or resp.answers[0].ip[3] != 9) return false;
    if (dns.decodeResponse(rbuf[0..p], 0x0001, "sync.nihos.example")) |_| return false else |_| {}
    rbuf[12] = 0xc0;
    rbuf[13] = 0x0c;
    if (dns.decodeResponse(rbuf[0..p], 0x4242, "sync.nihos.example")) |_| return false else |_| {}
    return true;
}

noinline fn opX509Build() bool {
    const root_kp = Ecdsa.KeyPair.generateDeterministic(@splat(0x11)) catch return false;
    const inter_kp = Ecdsa.KeyPair.generateDeterministic(@splat(0x22)) catch return false;
    const leaf_kp = Ecdsa.KeyPair.generateDeterministic(@splat(0x33)) catch return false;
    root_der_len = buildCert(&root_der_buf, "nihos Root CA", "nihos Root CA", root_kp.public_key.toUncompressedSec1(), root_kp, "250101000000Z", "350101000000Z", true, null) catch return false;
    inter_der_len = buildCert(&inter_der_buf, "nihos Inter CA", "nihos Root CA", inter_kp.public_key.toUncompressedSec1(), root_kp, "250101000000Z", "300101000000Z", true, null) catch return false;
    leaf_der_len = buildCert(&leaf_der_buf, "sync.nihos.example", "nihos Inter CA", leaf_kp.public_key.toUncompressedSec1(), inter_kp, "260101000000Z", "280101000000Z", false, "*.nihos.example") catch return false;
    return true;
}

noinline fn opX509Verify() bool {
    const now: i64 = 1798700000;
    const clock = trust.TrustedClock{ .unix_sec = now, .source = .host_test, .valid = true };
    trust_store.initInPlace();
    root_fp_store = trust_store.addAnchorDer("nihos-root", root_der_buf[0..root_der_len], now) catch return false;
    const chain = [_][]const u8{inter_der_buf[0..inter_der_len]};
    const leaf = leaf_der_buf[0..leaf_der_len];
    const verified = trust_store.verifyServerChain(leaf, &chain, "sync.nihos.example", clock) catch return false;
    if (verified.chain_depth != 2) return false;
    if (trust_store.verifyServerChain(leaf, &chain, "sync.nihos.example", .{})) |_| return false else |_| {}
    if (trust_store.verifyServerChain(leaf, &chain, "other.example", clock)) |_| return false else |_| {}
    if (trust_store.verifyServerChain(leaf, &chain, "a.b.nihos.example", clock)) |_| return false else |_| {}
    @memcpy(tampered_leaf_buf[0..leaf_der_len], leaf);
    tampered_leaf_buf[leaf_der_len - 2] ^= 0x01;
    if (trust_store.verifyServerChain(tampered_leaf_buf[0..leaf_der_len], &chain, "sync.nihos.example", clock)) |_| return false else |_| {}
    return true;
}

noinline fn opTrustRec() bool {
    const now: i64 = 1798700000;
    const clock = trust.TrustedClock{ .unix_sec = now, .source = .host_test, .valid = true };
    const encoded = trust_store.encodeRecord(&trust_rec_buf) catch return false;
    reloaded_store.decodeRecordInto(encoded) catch return false;
    dk.Sha256.hash(inter_der_buf[0..inter_der_len], &inter_fp_store, .{});
    reloaded_store.revokeFingerprint(inter_fp_store) catch return false;
    const chain = [_][]const u8{inter_der_buf[0..inter_der_len]};
    if (reloaded_store.verifyServerChain(leaf_der_buf[0..leaf_der_len], &chain, "sync.nihos.example", clock)) |_| return false else |_| {}
    const orig = trust_rec_buf[trust.ascii_header.len + 10];
    trust_rec_buf[trust.ascii_header.len + 10] = if (orig == 'a') 'b' else 'a';
    defer trust_rec_buf[trust.ascii_header.len + 10] = orig;
    if (reloaded_store.decodeRecordInto(encoded)) |_| return false else |_| {}
    return true;
}

noinline fn opSyncFull() bool {
    const now: i64 = 1798700000;
    const clock = trust.TrustedClock{ .unix_sec = now, .source = .host_test, .valid = true };
    const chain = [_][]const u8{inter_der_buf[0..inter_der_len]};
    kv_store = .{};
    sync_client.initInPlace("sync.nihos.example") catch return false;
    sync_client.bootFromStorage(&kv_store, dk.default_store_name, sync.default_store_name) catch return false;
    if (sync_client.phase != .need_key) return false;
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    sync_client.provisionKey(&seed, 1, &kv_store, dk.default_store_name) catch return false;
    _ = sync_client.beginTlsSession(&trust_store, leaf_der_buf[0..leaf_der_len], &chain, clock) catch return false;
    const req = sync_client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", "{}", clock, @splat('1'), null) catch return false;
    if (std.mem.indexOf(u8, req, "X-Nihos-Signature: ") == null) return false;
    const reg_resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
    kv_store.fail_next_save = true;
    if (sync_client.applyRegistrationResponse(reg_resp, @intCast(now), &kv_store, dk.default_store_name, sync.default_store_name)) |_| return false else |_| {}
    if (sync_client.phase != .need_registration) return false;
    sync_client.applyRegistrationResponse(reg_resp, @intCast(now), &kv_store, dk.default_store_name, sync.default_store_name) catch return false;
    const manifest = "{\"books\":[1,2]}";
    var sha: [32]u8 = undefined;
    dk.Sha256.hash(manifest, &sha, .{});
    const bad: [32]u8 = @splat(0xff);
    const sync_resp = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n" ++ manifest;
    if (sync_client.applyManifestSync(sync_resp, &bad, "\"v1\"", 2, @intCast(now), &kv_store, dk.default_store_name, sync.default_store_name)) |_| return false else |_| {}
    const updated = sync_client.applyManifestSync(sync_resp, &sha, "\"v1\"", 2, @intCast(now), &kv_store, dk.default_store_name, sync.default_store_name) catch return false;
    if (!updated or sync_client.checkpoint.sync_generation != 1) return false;

    // Reboot & key-loss check
    sync_reboot.initInPlace("sync.nihos.example") catch return false;
    sync_reboot.bootFromStorage(&kv_store, dk.default_store_name, sync.default_store_name) catch return false;
    if (sync_reboot.phase != .ready or sync_reboot.checkpoint.sync_generation != 1) return false;
    const saved_k = kv_store.has_key;
    kv_store.has_key = false;
    if (sync_reboot.bootFromStorage(&kv_store, dk.default_store_name, sync.default_store_name)) |_| return false else |_| {}
    if (sync_reboot.phase != .faulted) return false;
    kv_store.has_key = saved_k;

    // HTTP 401 revocation wipes key & persists revoked.
    sync_client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = 2000000000 };
    if (sync_client.applyManifestSync("HTTP/1.1 401 Unauthorized\r\n\r\n", &sha, "\"v2\"", 2, @intCast(now + 60), &kv_store, dk.default_store_name, sync.default_store_name)) |_| return false else |_| {}
    return sync_client.phase == .revoked and !kv_store.has_key;
}

var dpop_req_buf: [2048]u8 = @splat(0);

noinline fn opDpopOfflineRead() bool {
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 19 + 11);
    var kp = dk.KeyPair.generate(&seed, 1) catch return false;
    defer kp.wipe();

    var jkt_buf: [43]u8 = undefined;
    const jkt = dpop.computeJkt(&kp.public_sec1, &jkt_buf) catch return false;
    if (jkt.len != 43) return false;
    var ath_buf: [43]u8 = undefined;
    const ath = dpop.computeAth("emu-access-token", &ath_buf) catch return false;

    const proof = dpop.buildProof(&dpop_req_buf, &kp, .{
        .htm = "GET",
        .htu = "https://preview.nihos.mikaki.org/v1/bookshelf/items/kusamakura/content",
        .iat = 1798800000,
        .jti = "emu-jti-00000001",
        .nonce = "emu-nonce-1",
        .ath = ath,
    }) catch return false;
    const dot2 = std.mem.lastIndexOfScalar(u8, proof, '.') orelse return false;
    var sig_raw: [64]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(&sig_raw, proof[dot2 + 1 ..]) catch return false;
    const sig = Ecdsa.Signature.fromBytes(sig_raw);
    const pk = Ecdsa.PublicKey.fromSec1(&kp.public_sec1) catch return false;
    sig.verify(proof[0..dot2], pk) catch return false;

    // Offline validate & paginate real 草枕 chapter 1 prose with ruby spans.
    reader.validateBounded(4096, 1024, 64, kusa.excerpt_text, kusa.excerpt_readings, &kusa.excerpt_spans) catch return false;
    const cut = reader.shorter(kusa.excerpt_text, kusa.excerpt_text.len, &kusa.excerpt_spans) catch return false;
    return cut > 0 and cut < kusa.excerpt_text.len and reader.closeBoundary(cut, &kusa.excerpt_spans) == cut;
}

export fn nih_sync_main() callconv(.c) noreturn {
    // Disable watchdogs and park CPU1 (mirrors probes/device-key/main.zig).
    reg(0x50116018).* = 0x50d83aa1;
    reg(0x50116000).* &= ~@as(u32, 1 << 31);
    nih_rom_set_cpu1_entry(0);

    // Enable 1 MHz timer_group 0 channel 0.
    reg(0x500e601c).* |= 1 << 21;
    reg(0x500e60c4).* |= 1 << 6;
    reg(0x500e60c4).* &= ~@as(u32, 1 << 6);
    reg(0x500c2064).* = 0x50d83aa1;
    reg(0x500c2048).* = 0;
    reg(0x500c2064).* = 0;
    reg(0x500e6094).* = (reg(0x500e6094).* & ~@as(u32, 3 << 22)) | (1 << 24);
    const timer = timers.Timer.fromGroup(0x500c2000, 0).?;
    timer.channel.config = 40 << 13;
    if (!timer.configureOneShot(10_000_000)) {
        print("\nNIHOS_SYNC_FAIL timer\n");
        halt();
    }
    timer.start();

    print("\nNIHOS_SYNC_PROBE_START\n");
    const t0 = timer.counter() orelse 0;
    const c0 = readCycles();
    while ((timer.counter() orelse t0) -% t0 < 10_000) {}
    const c1 = readCycles();
    const mhz: u32 = (c1 -% c0) / 10_000;
    var all_ok = true;

    inline for (.{
        .{ "dns_rt", opDns },
        .{ "x509_build", opX509Build },
        .{ "x509_verify", opX509Verify },
        .{ "trust_rec", opTrustRec },
        .{ "sync_full", opSyncFull },
        .{ "dpop_read", opDpopOfflineRead },
    }) |entry| {
        paintStack();
        const start_t = timer.counter() orelse 0;
        const start_c = readCycles();
        const ok = entry[1]();
        const end_c = readCycles();
        const end_t = timer.counter() orelse start_t;
        const used = measureStack();
        if (!ok) all_ok = false;
        printOp(entry[0], ok, end_c -% start_c, end_t -% start_t, used, mhz);
    }
    print("NIHOS_SYNC_DONE pass=");
    printDec(@intFromBool(all_ok));
    print("\n");
    halt();
}
