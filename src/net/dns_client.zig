//! Freestanding RFC 1035 DNS-over-UDP (A record) wire codec.
//! Pure Zig, allocation-free, RV32 compatible. Pairs directly with
//! `udp_ipv4.zig` and `hosted_network_split.Address.dns`.
const std = @import("std");
const udp_ipv4 = @import("udp_ipv4.zig");

pub const dns_port: u16 = 53;
pub const max_packet_bytes: usize = 512;
pub const max_hostname_bytes: usize = 253;
pub const max_label_bytes: usize = 63;
pub const max_answers: usize = 4;
pub const max_compression_jumps: usize = 8;
pub const min_ttl_sec: u32 = 30;
pub const max_ttl_sec: u32 = 86400;

pub const Error = error{
    InvalidHostname,
    BufferTooSmall,
    MalformedPacket,
    CompressionLoop,
    TransactionIdMismatch,
    QuestionMismatch,
    ResponseTruncated,
    ServerError,
    NoAddressRecord,
};

pub const Answer = struct {
    ip: [4]u8,
    ttl_sec: u32,
};

pub const Response = struct {
    count: u8 = 0,
    answers: [max_answers]Answer = @splat(.{ .ip = .{ 0, 0, 0, 0 }, .ttl_sec = 0 }),
    rcode: u4 = 0,

    pub fn slice(self: *const Response) []const Answer {
        return self.answers[0..self.count];
    }
};

fn isLabelChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-';
}

fn isIpv4Literal(host: []const u8) bool {
    if (host.len == 0) return false;
    var dots: usize = 0;
    for (host) |c| {
        if (c == '.') {
            dots += 1;
        } else if (c < '0' or c > '9') {
            return false;
        }
    }
    return dots == 3;
}

pub fn validateHostname(hostname: []const u8) Error!void {
    if (hostname.len == 0 or hostname.len > max_hostname_bytes) return error.InvalidHostname;
    if (hostname[0] == '.' or hostname[hostname.len - 1] == '.') return error.InvalidHostname;
    if (isIpv4Literal(hostname)) return error.InvalidHostname;
    var label_len: usize = 0;
    var label_start: usize = 0;
    for (hostname, 0..) |c, i| {
        if (c == '.') {
            if (label_len == 0 or label_len > max_label_bytes) return error.InvalidHostname;
            if (hostname[label_start] == '-' or hostname[i - 1] == '-') return error.InvalidHostname;
            label_len = 0;
            label_start = i + 1;
        } else {
            if (!isLabelChar(c)) return error.InvalidHostname;
            label_len += 1;
        }
    }
    if (label_len == 0 or label_len > max_label_bytes) return error.InvalidHostname;
    if (hostname[label_start] == '-' or hostname[hostname.len - 1] == '-') return error.InvalidHostname;
}

/// Encode a single recursion-desired IPv4 A query into `out`.
pub fn encodeQuery(out: []u8, tx_id: u16, hostname: []const u8) Error![]const u8 {
    try validateHostname(hostname);
    // 12B header + QNAME (hostname.len + 2) + QTYPE (2) + QCLASS (2)
    const needed = 12 + hostname.len + 2 + 4;
    if (needed > max_packet_bytes or needed > out.len) return error.BufferTooSmall;

    @memset(out[0..12], 0);
    std.mem.writeInt(u16, out[0..2], tx_id, .big);
    std.mem.writeInt(u16, out[2..4], 0x0100, .big); // RD = 1
    std.mem.writeInt(u16, out[4..6], 1, .big); // QDCOUNT = 1

    var pos: usize = 12;
    var start: usize = 0;
    while (start < hostname.len) {
        const dot = std.mem.indexOfScalarPos(u8, hostname, start, '.') orelse hostname.len;
        const label = hostname[start..dot];
        out[pos] = @intCast(label.len);
        pos += 1;
        @memcpy(out[pos..][0..label.len], label);
        pos += label.len;
        start = dot + 1;
    }
    out[pos] = 0; // root terminator
    pos += 1;
    std.mem.writeInt(u16, out[pos..][0..2], 1, .big); // QTYPE = A
    pos += 2;
    std.mem.writeInt(u16, out[pos..][0..2], 1, .big); // QCLASS = IN
    pos += 2;
    return out[0..pos];
}

const DecodedName = struct {
    next_offset: usize,
    name_len: usize,
};

fn decodeName(packet: []const u8, start: usize, out: *[max_hostname_bytes]u8) Error!DecodedName {
    if (start >= packet.len) return error.MalformedPacket;
    var cursor = start;
    var next_offset: ?usize = null;
    var out_len: usize = 0;
    var jumps: usize = 0;

    while (true) {
        if (cursor >= packet.len) return error.MalformedPacket;
        const b = packet[cursor];
        if (b == 0) {
            if (next_offset == null) next_offset = cursor + 1;
            break;
        }
        const tag = b & 0xc0;
        if (tag == 0xc0) {
            if (cursor + 1 >= packet.len) return error.MalformedPacket;
            const ptr: usize = (@as(usize, b & 0x3f) << 8) | packet[cursor + 1];
            // Backward-only pointers prevent trivial forward/self loops.
            if (ptr >= cursor or ptr < 12) return error.CompressionLoop;
            jumps += 1;
            if (jumps > max_compression_jumps) return error.CompressionLoop;
            if (next_offset == null) next_offset = cursor + 2;
            cursor = ptr;
            continue;
        }
        if (tag != 0) return error.MalformedPacket;
        const label_len: usize = b;
        if (label_len > max_label_bytes or cursor + 1 + label_len > packet.len) return error.MalformedPacket;
        if (out_len != 0) {
            if (out_len >= max_hostname_bytes) return error.MalformedPacket;
            out[out_len] = '.';
            out_len += 1;
        }
        if (out_len + label_len > max_hostname_bytes) return error.MalformedPacket;
        @memcpy(out[out_len..][0..label_len], packet[cursor + 1 ..][0..label_len]);
        out_len += label_len;
        cursor += 1 + label_len;
    }

    return .{ .next_offset = next_offset.?, .name_len = out_len };
}

fn clampTtl(raw: u32) u32 {
    if (raw < min_ttl_sec) return min_ttl_sec;
    if (raw > max_ttl_sec) return max_ttl_sec;
    return raw;
}

fn isValidAnswerIp(ip: [4]u8) bool {
    // Reject unspecified (0.0.0.0) and multicast/reserved (224.0.0.0+).
    if (ip[0] == 0 or ip[0] >= 224) return false;
    return true;
}

/// Validate and decode a DNS A response matching `expected_tx_id` and `expected_hostname`.
pub fn decodeResponse(packet: []const u8, expected_tx_id: u16, expected_hostname: []const u8) Error!Response {
    try validateHostname(expected_hostname);
    if (packet.len < 12 or packet.len > max_packet_bytes) return error.MalformedPacket;

    const tx_id = std.mem.readInt(u16, packet[0..2], .big);
    if (tx_id != expected_tx_id) return error.TransactionIdMismatch;

    const flags = std.mem.readInt(u16, packet[2..4], .big);
    if (flags & 0x8000 == 0) return error.MalformedPacket; // QR must be 1
    if (flags & 0x0200 != 0) return error.ResponseTruncated; // TC bit set
    const rcode: u4 = @intCast(flags & 0x000f);
    if (rcode != 0) return error.ServerError;

    const qdcount = std.mem.readInt(u16, packet[4..6], .big);
    const ancount = std.mem.readInt(u16, packet[6..8], .big);
    if (qdcount != 1) return error.MalformedPacket;

    var qname_buf: [max_hostname_bytes]u8 = undefined;
    const qname = try decodeName(packet, 12, &qname_buf);
    var offset = qname.next_offset;
    if (offset + 4 > packet.len) return error.MalformedPacket;
    if (!std.ascii.eqlIgnoreCase(qname_buf[0..qname.name_len], expected_hostname)) {
        return error.QuestionMismatch;
    }
    const qtype = std.mem.readInt(u16, packet[offset..][0..2], .big);
    const qclass = std.mem.readInt(u16, packet[offset + 2 ..][0..2], .big);
    if (qtype != 1 or qclass != 1) return error.QuestionMismatch;
    offset += 4;

    var result = Response{ .rcode = rcode };
    var skip_buf: [max_hostname_bytes]u8 = undefined;
    for (0..ancount) |_| {
        const name = try decodeName(packet, offset, &skip_buf);
        offset = name.next_offset;
        if (offset + 10 > packet.len) return error.MalformedPacket;
        const rtype = std.mem.readInt(u16, packet[offset..][0..2], .big);
        const rclass = std.mem.readInt(u16, packet[offset + 2 ..][0..2], .big);
        const ttl = std.mem.readInt(u32, packet[offset + 4 ..][0..4], .big);
        const rdlen = std.mem.readInt(u16, packet[offset + 8 ..][0..2], .big);
        offset += 10;
        if (offset + rdlen > packet.len) return error.MalformedPacket;
        if (rtype == 1 and rclass == 1 and rdlen == 4) {
            const ip: [4]u8 = packet[offset..][0..4].*;
            if (isValidAnswerIp(ip) and result.count < max_answers) {
                result.answers[result.count] = .{ .ip = ip, .ttl_sec = clampTtl(ttl) };
                result.count += 1;
            }
        }
        offset += rdlen;
    }

    if (result.count == 0) return error.NoAddressRecord;
    return result;
}

test "encodeQuery and decodeResponse handle single A, CNAME+compression, and UDP framing" {
    var qbuf: [max_packet_bytes]u8 = undefined;
    const query = try encodeQuery(&qbuf, 0x1234, "sync.nihos.example");
    try std.testing.expectEqual(@as(usize, 12 + 18 + 2 + 4), query.len);

    // Pair with udp_ipv4 Ethernet/IPv4/UDP codec.
    var frame: [udp_ipv4.mtu + 14]u8 = undefined;
    const src = udp_ipv4.Endpoint{ .mac = .{ 0x02, 0, 0, 0, 0, 1 }, .ip = .{ 192, 168, 1, 50 }, .port = 53000 };
    const dst = udp_ipv4.Endpoint{ .mac = .{ 0x02, 0, 0, 0, 0, 2 }, .ip = .{ 192, 168, 1, 1 }, .port = dns_port };
    const encoded_frame = try udp_ipv4.encode(&frame, src, dst, query);
    const decoded_udp = try udp_ipv4.decode(encoded_frame);
    try std.testing.expectEqual(dns_port, decoded_udp.destination.port);
    try std.testing.expectEqualSlices(u8, query, decoded_udp.payload);

    // Build response with CNAME + compressed pointer + two A records (one low TTL, one high TTL).
    var rbuf: [max_packet_bytes]u8 = @splat(0);
    std.mem.writeInt(u16, rbuf[0..2], 0x1234, .big);
    std.mem.writeInt(u16, rbuf[2..4], 0x8180, .big); // QR=1 RD=1 RA=1
    std.mem.writeInt(u16, rbuf[4..6], 1, .big); // QDCOUNT
    std.mem.writeInt(u16, rbuf[6..8], 3, .big); // ANCOUNT
    const qname_bytes = "\x04SYNC\x05NIHOS\x07example\x00";
    @memcpy(rbuf[12..][0..qname_bytes.len], qname_bytes);
    var p: usize = 12 + qname_bytes.len;
    std.mem.writeInt(u16, rbuf[p..][0..2], 1, .big); // QTYPE A
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big); // QCLASS IN
    p += 4;

    // Answer 1: CNAME pointing back to question (0x0c) -> "a.nihos.example"
    rbuf[p] = 0xc0;
    rbuf[p + 1] = 0x0c;
    p += 2;
    std.mem.writeInt(u16, rbuf[p..][0..2], 5, .big); // CNAME
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big); // IN
    std.mem.writeInt(u32, rbuf[p + 4 ..][0..4], 300, .big);
    const cname_target = "\x01a\xc0\x11"; // "a.nihos.example"
    std.mem.writeInt(u16, rbuf[p + 8 ..][0..2], cname_target.len, .big);
    p += 10;
    @memcpy(rbuf[p..][0..cname_target.len], cname_target);
    p += cname_target.len;

    // Answer 2: A 93.184.216.34 TTL=5 (clamped to 30)
    rbuf[p] = 0xc0;
    rbuf[p + 1] = 0x0c;
    p += 2;
    std.mem.writeInt(u16, rbuf[p..][0..2], 1, .big);
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big);
    std.mem.writeInt(u32, rbuf[p + 4 ..][0..4], 5, .big);
    std.mem.writeInt(u16, rbuf[p + 8 ..][0..2], 4, .big);
    p += 10;
    rbuf[p..][0..4].* = .{ 93, 184, 216, 34 };
    p += 4;

    // Answer 3: A 192.0.2.10 TTL=999999 (clamped to 86400)
    rbuf[p] = 0xc0;
    rbuf[p + 1] = 0x0c;
    p += 2;
    std.mem.writeInt(u16, rbuf[p..][0..2], 1, .big);
    std.mem.writeInt(u16, rbuf[p + 2 ..][0..2], 1, .big);
    std.mem.writeInt(u32, rbuf[p + 4 ..][0..4], 999999, .big);
    std.mem.writeInt(u16, rbuf[p + 8 ..][0..2], 4, .big);
    p += 10;
    rbuf[p..][0..4].* = .{ 192, 0, 2, 10 };
    p += 4;

    const resp = try decodeResponse(rbuf[0..p], 0x1234, "sync.nihos.example");
    try std.testing.expectEqual(@as(u8, 2), resp.count);
    try std.testing.expectEqualSlices(u8, &.{ 93, 184, 216, 34 }, &resp.answers[0].ip);
    try std.testing.expectEqual(min_ttl_sec, resp.answers[0].ttl_sec);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 10 }, &resp.answers[1].ip);
    try std.testing.expectEqual(max_ttl_sec, resp.answers[1].ttl_sec);
}

test "dns_client rejects invalid hostnames, loops, truncation, and bad answers" {
    var qbuf: [max_packet_bytes]u8 = undefined;
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, ""));
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, "a..b.com"));
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, "-bad.example"));
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, "127.0.0.1"));
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, "a\nb.com"));
    var long_label: [72]u8 = @splat('a');
    @memcpy(long_label[64..], ".example");
    try std.testing.expectError(error.InvalidHostname, encodeQuery(&qbuf, 1, &long_label));

    // Minimal valid single-A response template.
    var pkt: [64]u8 = @splat(0);
    std.mem.writeInt(u16, pkt[0..2], 0xabcd, .big);
    std.mem.writeInt(u16, pkt[2..4], 0x8180, .big);
    std.mem.writeInt(u16, pkt[4..6], 1, .big);
    std.mem.writeInt(u16, pkt[6..8], 1, .big);
    const qn = "\x01a\x07example\x00";
    @memcpy(pkt[12..][0..qn.len], qn);
    var p: usize = 12 + qn.len;
    std.mem.writeInt(u16, pkt[p..][0..2], 1, .big);
    std.mem.writeInt(u16, pkt[p + 2 ..][0..2], 1, .big);
    p += 4;
    pkt[p] = 0xc0;
    pkt[p + 1] = 0x0c;
    p += 2;
    std.mem.writeInt(u16, pkt[p..][0..2], 1, .big);
    std.mem.writeInt(u16, pkt[p + 2 ..][0..2], 1, .big);
    std.mem.writeInt(u32, pkt[p + 4 ..][0..4], 60, .big);
    std.mem.writeInt(u16, pkt[p + 8 ..][0..2], 4, .big);
    p += 10;
    pkt[p..][0..4].* = .{ 198, 51, 100, 7 };
    p += 4;

    try std.testing.expectError(error.TransactionIdMismatch, decodeResponse(pkt[0..p], 0x0001, "a.example"));
    try std.testing.expectError(error.QuestionMismatch, decodeResponse(pkt[0..p], 0xabcd, "b.example"));

    // TC=1 truncated
    var tc = pkt;
    std.mem.writeInt(u16, tc[2..4], 0x8380, .big);
    try std.testing.expectError(error.ResponseTruncated, decodeResponse(tc[0..p], 0xabcd, "a.example"));

    // NXDOMAIN (RCODE=3)
    var nx = pkt;
    std.mem.writeInt(u16, nx[2..4], 0x8183, .big);
    try std.testing.expectError(error.ServerError, decodeResponse(nx[0..p], 0xabcd, "a.example"));

    // Unspecified 0.0.0.0 answer rejected
    var zero_ip = pkt;
    zero_ip[p - 4 ..][0..4].* = .{ 0, 0, 0, 0 };
    try std.testing.expectError(error.NoAddressRecord, decodeResponse(zero_ip[0..p], 0xabcd, "a.example"));

    // Truncated RDATA
    try std.testing.expectError(error.MalformedPacket, decodeResponse(pkt[0 .. p - 1], 0xabcd, "a.example"));

    // Compression self-loop pointer at question name (offset 12 -> 0x0c)
    var loop_pkt = pkt;
    loop_pkt[12] = 0xc0;
    loop_pkt[13] = 0x0c;
    try std.testing.expectError(error.CompressionLoop, decodeResponse(loop_pkt[0..p], 0xabcd, "a.example"));
}
