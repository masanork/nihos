//! RV32 freestanding compile/size probe for X.509 trust store, hostname
//! verification, NIHOS-TRUST-1 encoding, and bounded HTTPS request/response framing.
const trust = @import("tls_trust.zig");
const https = @import("https_client");

export fn nih_trust_rv32_init(store: *trust.TrustStore) callconv(.c) void {
    store.initInPlace();
}

export fn nih_trust_rv32_add_anchor(store: *trust.TrustStore, label: [*]const u8, label_len: usize, der: [*]const u8, der_len: usize, now_sec: i64, out_fp: *[32]u8) callconv(.c) i32 {
    out_fp.* = store.addAnchorDer(label[0..label_len], der[0..der_len], now_sec) catch return -1;
    return 0;
}

export fn nih_trust_rv32_verify(store: *const trust.TrustStore, leaf: [*]const u8, leaf_len: usize, host: [*]const u8, host_len: usize, unix_sec: i64, source: u8, valid: bool, out: *trust.VerifiedPeer) callconv(.c) i32 {
    const src: trust.ClockSource = switch (source) {
        0 => .none,
        1 => .sntp,
        2 => .rtc_verified,
        3 => .host_test,
        else => return -1,
    };
    const clock = trust.TrustedClock{ .unix_sec = unix_sec, .source = src, .valid = valid };
    out.* = store.verifyServerChain(leaf[0..leaf_len], &.{}, host[0..host_len], clock) catch return -1;
    return 0;
}

export fn nih_trust_rv32_encode(store: *const trust.TrustStore, out: [*]u8, cap: usize) callconv(.c) i32 {
    const encoded = store.encodeRecord(out[0..cap]) catch return -1;
    return @intCast(encoded.len);
}

export fn nih_trust_rv32_decode(store: *trust.TrustStore, encoded: [*]const u8, len: usize) callconv(.c) i32 {
    store.decodeRecordInto(encoded[0..len]) catch return -1;
    return 0;
}

export fn nih_https_rv32_format(out: [*]u8, cap: usize, host: [*]const u8, host_len: usize, path: [*]const u8, path_len: usize) callconv(.c) i32 {
    const req = https.formatRequest(out[0..cap], .{
        .method = "GET",
        .host = host[0..host_len],
        .path = path[0..path_len],
    }) catch return -1;
    return @intCast(req.len);
}

export fn nih_https_rv32_parse(data: [*]const u8, len: usize, max_body: usize, out: *https.ParsedResponse) callconv(.c) i32 {
    out.* = https.parseResponseHead(data[0..len], max_body) catch return -1;
    return 0;
}
