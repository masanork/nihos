//! RV32 freestanding compile/size probe for RFC 1035 DNS-over-UDP codec and
//! versioned cloud sync client (`NIHOS-SYNC-1`) state machine.
pub const dns_client = @import("net/dns_client.zig");
const dns = dns_client;
pub const sync_client = @import("sync/client.zig");
const sync = sync_client;
pub const hosted_station = @import("net/hosted_station.zig");
pub const c6_sdio = @import("net/c6_sdio.zig");

test {
    _ = dns;
    _ = sync;
    _ = sync.dpop;
}

export fn nih_dns_rv32_encode(out: [*]u8, cap: usize, tx_id: u16, host: [*]const u8, host_len: usize) callconv(.c) i32 {
    const encoded = dns.encodeQuery(out[0..cap], tx_id, host[0..host_len]) catch return -1;
    return @intCast(encoded.len);
}

export fn nih_dns_rv32_decode(pkt: [*]const u8, pkt_len: usize, tx_id: u16, host: [*]const u8, host_len: usize, out: *dns.Response) callconv(.c) i32 {
    out.* = dns.decodeResponse(pkt[0..pkt_len], tx_id, host[0..host_len]) catch return -1;
    return 0;
}

export fn nih_sync_rv32_encode_cp(cp: *const sync.Checkpoint, out: *[sync.ascii_record_bytes]u8) callconv(.c) void {
    cp.encodeRecord(out);
}

export fn nih_sync_rv32_decode_cp(raw: [*]const u8, len: usize, out: *sync.Checkpoint) callconv(.c) i32 {
    out.* = sync.Checkpoint.decodeRecord(raw[0..len]) catch return -1;
    return 0;
}

export fn nih_sync_rv32_init(client: *sync.Client, host: [*]const u8, host_len: usize) callconv(.c) i32 {
    client.initInPlace(host[0..host_len]) catch return -1;
    return 0;
}

export fn nih_sync_rv32_begin_tls(
    client: *sync.Client,
    store: *const sync.tls_trust.TrustStore,
    leaf: [*]const u8,
    leaf_len: usize,
    unix_sec: i64,
    valid: bool,
) callconv(.c) i32 {
    const clock = sync.tls_trust.TrustedClock{
        .unix_sec = unix_sec,
        .source = if (valid) .sntp else .none,
        .valid = valid,
    };
    _ = client.beginTlsSession(store, leaf[0..leaf_len], &.{}, clock) catch return -1;
    return 0;
}

export fn nih_sync_rv32_sign_request(
    client: *const sync.Client,
    out: [*]u8,
    cap: usize,
    method: [*]const u8,
    method_len: usize,
    path: [*]const u8,
    path_len: usize,
    body: [*]const u8,
    body_len: usize,
    unix_sec: i64,
    nonce: *const [32]u8,
) callconv(.c) i32 {
    const clock = sync.tls_trust.TrustedClock{
        .unix_sec = unix_sec,
        .source = .sntp,
        .valid = true,
    };
    const req = client.buildSignedRequest(
        out[0..cap],
        method[0..method_len],
        path[0..path_len],
        "application/json",
        body[0..body_len],
        clock,
        nonce.*,
        null,
    ) catch return -1;
    return @intCast(req.len);
}
