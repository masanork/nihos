const std = @import("std");
const station = @import("hosted_station.zig");
const wire = station.wire;
const dhcp = station.dhcp;
const mac = [_]u8{ 2, 3, 4, 5, 6, 7 };

test "in-place Hosted frames equal separate-buffer encoding" {
    const payload: [1242]u8 = @splat(0x57);
    for ([_]usize{ 106, 1242 }) |length| {
        var separate: [1254]u8 = undefined;
        var inplace: [1254]u8 = undefined;
        @memcpy(inplace[12..][0..length], payload[0..length]);
        const expected = try wire.frame(&separate, wire.station_interface, 0x7000, payload[0..length]);
        const actual = try wire.frameInPlace(&inplace, wire.station_interface, 0x7000, length);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
    var tiny: [12]u8 = undefined;
    try std.testing.expectError(error.Capacity, wire.frameInPlace(&tiny, 1, 0, 1));
}

test "Hosted framing overwrites the entire transmitted range" {
    const payload: [128]u8 = @splat(0x37);
    for ([_]usize{ 1, 64, 128 }) |length| {
        var zero: [144]u8 = @splat(0);
        var stale: [144]u8 = @splat(0xa5);
        const expected = try wire.frame(&zero, wire.station_interface, 17, payload[0..length]);
        const actual = try wire.frame(&stale, wire.station_interface, 17, payload[0..length]);
        try std.testing.expectEqual(@as(usize, length + 12), actual.len);
        try std.testing.expectEqualSlices(u8, expected, actual);
        try std.testing.expect(std.mem.allEqual(u8, stale[actual.len..], 0xa5));
    }
}

test "settings provider owns credentials and validates updates before replacing" {
    var config: station.Configuration = .{};
    var name = [_]u8{ 't', 'e', 's', 't' };
    try config.set(.{ .network = .{ .ssid = &name, .password = "temporary" } });
    @memset(&name, 0);
    try std.testing.expectEqualStrings("test", config.get().network.ssid);
    try std.testing.expectError(error.InvalidArgument, config.set(.{ .network = .{ .ssid = "", .password = "" } }));
    try std.testing.expectEqualStrings("test", config.get().network.ssid);
    try config.set(.disabled);
    try std.testing.expectEqual(station.Join.disabled, config.get());
    try std.testing.expect(std.mem.allEqual(u8, &config.password, 0));
}

test "unconfigured Hosted transport never initializes or joins Wi-Fi, even on old version timeout" {
    var client: station.Client = .{};
    client.begin(.disabled, 0);
    client.keep_serving = true;
    try client.receive(.{ .interface = 5, .payload = &.{ 0x22, 6, 0x12, 1, 13, 0x11, 1, 1 } }, 1);
    _ = try client.tx(1);
    client.sent(1);
    _ = try client.tx(2);
    try std.testing.expectEqual(@as(u32, 350), client.active_id.?);
    client.sent(2);
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(5_000_002)).len);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(client.dhcp_client == null);
    try std.testing.expectEqual(@as(u8, 1), client.peer_capabilities);
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(100_000_000)).len);
}

test "Hosted HCI type participates in checksum and survives stream decoding" {
    var out: [32]u8 = undefined;
    const bytes = try wire.typedFrame(&out, 4, 1, 4, &.{ 14, 4, 1, 3, 12, 0 });
    var decoder: wire.Decoder = .{};
    for (bytes) |b| if (try decoder.push(b)) |frame| {
        try std.testing.expectEqual(@as(u8, 4), frame.packet_type);
        try std.testing.expectEqual(@as(u8, 4), frame.interface);
        try std.testing.expectEqualSlices(u8, &.{ 14, 4, 1, 3, 12, 0 }, frame.payload);
    };
    out[11] = 1;
    decoder = .{};
    for (bytes[0 .. bytes.len - 1]) |b| _ = try decoder.push(b);
    try std.testing.expectError(error.Checksum, decoder.push(bytes[bytes.len - 1]));
}

test "Bluetooth feature RPC is correlated and failures do not prevent Wi-Fi setup" {
    var client: station.Client = .{};
    client.begin(.disabled, 0);
    client.peer_capabilities = 4;
    client.phase = .bt_init;
    client.deadline = 5_000_000;
    _ = try client.tx(0);
    try std.testing.expectEqual(@as(u32, 387), client.active_id.?);
    client.sent(0);
    var bytes: [128]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&bytes, 2, 643, client.uid, &.{ 16, 1, 24, 1 }) }, 1);
    try std.testing.expectEqual(station.Phase.bt_enable, client.phase);
    _ = try client.tx(2);
    client.sent(2);
    try client.receive(.{ .interface = 3, .payload = try reply(&bytes, 2, 643, client.uid - 1, &.{ 16, 1, 24, 3 }) }, 3);
    try std.testing.expect(!client.bluetooth_ready);
    try client.receive(.{ .interface = 3, .payload = try reply(&bytes, 2, 643, client.uid, &.{ 16, 1, 24, 3 }) }, 4);
    try std.testing.expect(client.bluetooth_ready);
    try std.testing.expectEqual(station.Phase.done, client.phase);

    client.begin(.saved, 0);
    client.phase = .bt_init;
    client.deadline = 5_000_000;
    _ = try client.tx(0);
    client.sent(0);
    try client.receive(.{ .interface = 3, .payload = try reply(&bytes, 2, 643, client.uid, &.{ 8, 1 }) }, 1);
    try std.testing.expectEqual(station.Phase.init_wifi, client.phase);
    try std.testing.expect(client.bluetooth_setup_done and !client.bluetooth_ready);
    try std.testing.expectEqual(@as(u32, 1), client.bluetooth_status);
}

fn reply(out: []u8, kind: u8, id: u32, uid: u32, body: []const u8) ![]const u8 {
    const result = try wire.request(out, id, uid, body);
    // Same envelope encoding, but the peer sends a response/event.
    out[13] = kind;
    if (kind == 3) @memcpy(out[3..9], "RPCEvt");
    return result;
}
fn boot(client: *station.Client, join: station.Join) !void {
    client.begin(join, 0);
    try client.receive(.{ .interface = 5, .payload = &.{ 0x22, 3, 0x12, 1, 13 } }, 1);
    const cap = try client.tx(1);
    try std.testing.expectEqual(@as(u8, 5), cap[0]);
    client.sent(1);
    const ids = [_]u32{ 350, 278, 313, 260, 280, 270, 257 };
    for (ids) |id| {
        const request = try client.tx(2);
        try std.testing.expect(request.len <= 512);
        try std.testing.expectEqual(id, client.active_id.?);
        // Decode the request body without the response-only outer validator.
        var reader = wire.Reader{ .bytes = request[24..] };
        while (try reader.next()) |field| if (field.number == id and id == 313) {
            try std.testing.expectEqual(@as(u32, 1), try wire.integer(field.bytes.?, 1));
        };
        client.sent(2);
        var body_buffer: [32]u8 = undefined;
        var body = wire.Writer{ .out = &body_buffer };
        if (id == 257) try body.data(1, &mac);
        if (id == 350) {
            try body.uint(2, 1);
            try body.uint(3, 4);
            try body.uint(4, 1);
        }
        var payload: [128]u8 = undefined;
        try client.receive(.{ .interface = 3, .payload = try reply(&payload, 2, id + 256, client.uid, body.slice()) }, 3);
    }
}
fn connect(client: *station.Client) !void {
    _ = try client.tx(4);
    try std.testing.expectEqual(@as(u32, 282), client.active_id.?);
    client.sent(4);
    var payload: [128]u8 = undefined;
    // The association event may precede its RPC response.
    try client.receive(.{ .interface = 3, .payload = try reply(&payload, 3, 775, 77, &.{}) }, 5);
    try client.receive(.{ .interface = 3, .payload = try reply(&payload, 2, 538, client.uid, &.{}) }, 5);
}
fn serverPacket(client: dhcp.Client, kind: u8, out: []u8) ![]const u8 {
    var template = dhcp.Client{ .mac = client.mac, .xid = client.xid };
    _ = try template.packet(out);
    @memcpy(out[0..6], &client.mac);
    dhcp.put32(out[26..30], 0xc0a80701);
    dhcp.put16(out[24..26], 0);
    dhcp.put16(out[24..26], dhcp.checksum(out[14..34]));
    dhcp.put16(out[34..36], 67);
    dhcp.put16(out[36..38], 68);
    const bp = out[42..342];
    bp[0] = 2;
    dhcp.put32(bp[16..20], 0xc0a8070c);
    @memset(bp[240..], 0);
    var pos: usize = 240;
    bp[pos] = 53;
    bp[pos + 1] = 1;
    bp[pos + 2] = kind;
    pos += 3;
    for ([_]u8{ 54, 1, 3, 51 }, [_]u32{ 0xc0a80701, 0xffffff00, 0xc0a80701, 3600 }) |code, value| {
        bp[pos] = code;
        bp[pos + 1] = 4;
        dhcp.put32(bp[pos + 2 ..], value);
        pos += 6;
    }
    bp[pos] = 255;
    return out[0..342];
}

test "factory Hosted sequence and full DHCP exchange require matching ACK" {
    var client: station.Client = .{};
    try boot(&client, .saved);
    try connect(&client);
    const discover = try client.tx(6);
    try std.testing.expectEqual(@as(u8, 1), discover[0]);
    try std.testing.expectEqual(station.Phase.lease, client.phase);
    try std.testing.expectEqual(@as(u8, 1), discover[12 + 42 + 242]);
    client.sent(6);
    var bytes: [342]u8 = undefined;
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 2, &bytes) }, 7);
    try std.testing.expect(client.dhcp_client.?.lease == null);
    const request = try client.tx(8);
    try std.testing.expectEqual(@as(u8, 3), request[12 + 42 + 242]);
    client.sent(8);
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 5, &bytes) }, 9);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expectEqual(@as(u32, 0xc0a8070c), client.dhcp_client.?.lease.?.ip);
    try std.testing.expectEqual(@as(u32, 3600), client.dhcp_client.?.lease.?.seconds);
}

test "Hosted stream handles every byte boundary and rejects corruption and fragmentation" {
    var buffer: [128]u8 = undefined;
    const encoded = try wire.frame(&buffer, 5, 3, &wire.capabilities);
    var decoder: wire.Decoder = .{};
    for (0..3) |_| {
        for (encoded, 0..) |byte, i| {
            const item = try decoder.push(byte);
            if (i + 1 == encoded.len) try std.testing.expectEqualSlices(u8, &wire.capabilities, item.?.payload) else try std.testing.expect(item == null);
        }
    }
    buffer[encoded.len - 1] ^= 1;
    for (buffer[0 .. encoded.len - 1]) |byte| _ = try decoder.push(byte);
    try std.testing.expectError(error.Checksum, decoder.push(buffer[encoded.len - 1]));
    try std.testing.expectError(error.Malformed, decoder.push(0));
    decoder = .{};
    buffer[1] = 1;
    for (buffer[0..11]) |byte| _ = try decoder.push(byte);
    try std.testing.expectError(error.Fragmented, decoder.push(buffer[11]));
}

test "Hosted framing preserves QUIC-sized Ethernet payload across 512-byte chunks" {
    // 14-byte Ethernet + 20-byte IPv4 + 8-byte UDP + 1200-byte QUIC datagram.
    var ethernet: [1242]u8 = undefined;
    for (&ethernet, 0..) |*byte, i| byte.* = @truncate(i);
    var encoded_buffer: [1513]u8 = undefined;
    const encoded = try wire.frame(&encoded_buffer, 1, 9, &ethernet);
    var decoder: wire.Decoder = .{};
    var received: usize = 0;
    var offset: usize = 0;
    while (offset < encoded.len) {
        const end = @min(offset + 512, encoded.len);
        for (encoded[offset..end]) |byte| {
            if (try decoder.push(byte)) |frame| {
                try std.testing.expectEqual(@as(u8, 1), frame.interface);
                try std.testing.expectEqualSlices(u8, &ethernet, frame.payload);
                received += 1;
            }
        }
        offset = end;
    }
    try std.testing.expectEqual(@as(usize, 1), received);
    var too_large: [1501]u8 = @splat(0);
    try std.testing.expectError(error.Capacity, wire.frame(&encoded_buffer, 1, 10, &too_large));
}

test "RPC rejects malformed TLV lengths and correlates UID and message ID" {
    var client: station.Client = .{};
    try boot(&client, .saved);
    _ = try client.tx(4);
    client.sent(4);
    var buffer: [128]u8 = undefined;
    const stale = try reply(&buffer, 2, 538, client.uid - 1, &.{});
    try client.receive(.{ .interface = 3, .payload = stale }, 5);
    try std.testing.expectEqual(station.Phase.connect, client.phase);
    try std.testing.expectEqual(@as(u32, 1), client.ignored_rpcs);
    const malformed = try reply(&buffer, 2, 538, client.uid, &.{});
    buffer[10] += 1;
    try std.testing.expectError(error.Malformed, wire.rpc(malformed));
    var reader = wire.Reader{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 2 } };
    try std.testing.expectError(error.Malformed, reader.next());
    const rejected = try reply(&buffer, 2, 538, client.uid, &.{ 8, 1 });
    try std.testing.expectError(error.Rejected, client.receive(.{ .interface = 3, .payload = rejected }, 5));
    try std.testing.expectEqual(station.Phase.failed, client.phase);
}

test "explicit AP configuration is escaped by protobuf and stays in RAM storage" {
    var client: station.Client = .{};
    const ssid = "教室,\"\\";
    try boot(&client, .{ .network = .{ .ssid = ssid, .password = "test-secret" } });
    const request = try client.tx(4);
    try std.testing.expectEqual(@as(u32, 284), client.active_id.?);
    var reader = wire.Reader{ .bytes = request[24..] };
    var body: ?[]const u8 = null;
    while (try reader.next()) |field| if (field.number == 284) {
        body = field.bytes;
    };
    const cfg = (try wire.data(body.?, 2)).?;
    const sta = (try wire.data(cfg, 2)).?;
    try std.testing.expectEqualStrings(ssid, (try wire.data(sta, 1)).?);
    try std.testing.expect(try wire.data(sta, 9) != null);
    try std.testing.expect(try wire.data(sta, 10) != null);
    const count = request.len;
    client.sent(4);
    try std.testing.expect(std.mem.allEqual(u8, client.output[0..count], 0));
}

test "DHCP ignores wrong xid MAC and server, rejects truncated options, NAK revokes acquisition" {
    var client = dhcp.Client{ .mac = mac, .xid = 0x12345678 };
    var packet: [342]u8 = undefined;
    _ = try serverPacket(client, 2, &packet);
    packet[46] ^= 1;
    try client.receive(&packet);
    try std.testing.expectEqual(.discover, client.phase);
    _ = try serverPacket(client, 2, &packet);
    packet[70] ^= 1;
    try client.receive(&packet);
    try std.testing.expectEqual(.discover, client.phase);
    _ = try serverPacket(client, 2, &packet);
    packet[42 + 244] = 250;
    try std.testing.expectError(error.Malformed, client.receive(&packet));
    try client.receive(try serverPacket(client, 2, &packet));
    _ = try serverPacket(client, 5, &packet);
    dhcp.put32(packet[42 + 245 ..], 0xc0a80702);
    try client.receive(&packet);
    try std.testing.expect(client.lease == null);
    try std.testing.expectError(error.Rejected, client.receive(try serverPacket(client, 6, &packet)));
    try std.testing.expectEqual(.failed, client.phase);
}

test "disconnect after lease revokes success, and bounded deadlines stop a silent peer" {
    var client: station.Client = .{};
    try boot(&client, .saved);
    try connect(&client);
    _ = try client.tx(6);
    client.sent(6);
    var packet: [342]u8 = undefined;
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 2, &packet) }, 7);
    _ = try client.tx(8);
    client.sent(8);
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 5, &packet) }, 9);
    var payload: [128]u8 = undefined;
    const event = try reply(&payload, 3, 776, 55, &.{ 18, 3, 32, 201, 1 });
    try std.testing.expectError(error.Disconnected, client.receive(.{ .interface = 3, .payload = event }, 10));
    try std.testing.expect(client.dhcp_client == null);
    try std.testing.expectEqual(@as(u32, 201), client.disconnect_reason);
    client.begin(.saved, 0);
    try std.testing.expectError(error.Timeout, client.tx(5_000_001));
}

test "independent Scapy fixtures validate UDP checksums and actual Offer ACK framing" {
    var client = dhcp.Client{ .mac = mac, .xid = 0x12345678 };
    try client.receive(@embedFile("fixtures/dhcp-offer.bin"));
    try std.testing.expectEqual(.request, client.phase);
    const ack = @embedFile("fixtures/dhcp-ack.bin");
    var corrupt: [ack.len]u8 = ack.*;
    corrupt[corrupt.len - 2] ^= 1;
    try std.testing.expectError(error.Malformed, client.receive(&corrupt));
    try std.testing.expect(client.lease == null);
    try client.receive(ack);
    try std.testing.expectEqual(@as(u32, 0xc000020c), client.lease.?.ip);
    try std.testing.expectEqual(@as(u32, 0xc0000201), client.lease.?.gateway);
    try std.testing.expectEqual(@as(u32, 3600), client.lease.?.seconds);
}

test "INIT identity and SDIO mode are checked before any RPC" {
    var client: station.Client = .{};
    client.begin(.saved, 0);
    try std.testing.expectError(error.Malformed, client.receive(.{ .interface = 5, .payload = &.{ 0x22, 3, 0x12, 1, 2 } }, 1));
    client.begin(.saved, 0);
    try std.testing.expectError(error.Malformed, client.receive(.{ .interface = 5, .payload = &.{ 0x22, 6, 0x12, 1, 13, 0x18, 1, 0 } }, 1));
    client.begin(.saved, 0);
    try client.receive(.{ .interface = 5, .payload = &.{ 0x22, 6, 0x12, 1, 13, 0x18, 1, 1 } }, 1);
    try std.testing.expectEqual(@as(u32, 13), client.peer_chip);
    try std.testing.expectEqual(@as(u32, 1), client.peer_mode);
    try std.testing.expect(client.active_id == null);
}

test "Hosted 3 MCU handshake negotiates RPC v2 and rejects incompatible SDIO" {
    const init = [_]u8{ 0x22, 16, 0x12, 1, 13, 0x18, 1, 1, 0x1a, 1, 2, 0x1b, 5, 0, 1, 7, 1, 7 };
    var client: station.Client = .{};
    client.begin(.saved, 0);
    try client.receive(.{ .interface = 5, .payload = &init }, 1);
    const output = try client.tx(1);
    var decoder: wire.Decoder = .{};
    var seen = false;
    for (output) |byte| if (try decoder.push(byte)) |frame| {
        try std.testing.expectEqualSlices(u8, &.{ 0x22, 18, 0x44, 1, 0, 0x45, 1, 13, 0x46, 1, 0, 0x47, 1, 80, 0x48, 1, 60, 0x1a, 1, 2 }, frame.payload);
        seen = true;
    };
    try std.testing.expect(seen);
    var invalid = init;
    invalid[10] = 3;
    client.begin(.saved, 0);
    try std.testing.expectError(error.Malformed, client.receive(.{ .interface = 5, .payload = &invalid }, 1));
    invalid = init;
    invalid[14] = 0; // software aggregation is unsupported
    client.begin(.saved, 0);
    try std.testing.expectError(error.Malformed, client.receive(.{ .interface = 5, .payload = &invalid }, 1));
    invalid = init;
    invalid[17] = 2; // less than one maximum-sized host transfer
    client.begin(.saved, 0);
    try std.testing.expectError(error.Malformed, client.receive(.{ .interface = 5, .payload = &invalid }, 1));
}

test "Hosted 3 upstream TLV builder fixture is accepted" {
    const payload = @embedFile("fixtures/hosted-3.0.10-init.bin");
    var client: station.Client = .{};
    client.begin(.saved, 0);
    try client.receive(.{ .interface = 5, .payload = payload }, 1);
    try std.testing.expectEqual(@as(u32, 0x03000a), client.peer_version);
    try std.testing.expectEqual(@as(?u8, 2), client.peer_rpc_version);
    try std.testing.expectEqual(@as(?[2]u8, .{ 7, 7 }), client.peer_sdio_buffer_blocks);
    try std.testing.expect((try client.tx(1)).len > 0);
}

test "dual stack waits beyond IPv4 ACK and can also finish on IPv6-only networking" {
    const ip6 = station.ipv6;
    const peer_mac = [_]u8{ 2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee };
    const router: ip6.Address = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    for ([_]bool{ true, false }) |use_ipv4| {
        var client: station.Client = .{};
        try boot(&client, .saved);
        client.ipv6_enabled = true;
        try connect(&client);
        _ = try client.tx(6);
        client.sent(6);
        if (use_ipv4) {
            var bytes: [342]u8 = undefined;
            try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 2, &bytes) }, 7);
            _ = try client.tx(8);
            client.sent(8);
            try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 5, &bytes) }, 9);
            try std.testing.expectEqual(station.Phase.lease, client.phase);
        }
        _ = try client.tx(1_000_000);
        client.sent(1_000_000); // MLD
        _ = try client.tx(1_000_000);
        client.sent(1_000_000); // DAD
        _ = try client.tx(2_000_000);
        client.sent(2_000_000); // RS
        try client.receive(.{ .interface = 1, .payload = @embedFile("fixtures/ipv6-ra.bin") }, 2_000_001);
        _ = try client.tx(2_000_002);
        client.sent(2_000_002); // SLAAC DAD
        const ping = try client.tx(3_000_002);
        try std.testing.expectEqual(@as(u8, 128), ping[12 + 54]);
        var message: [16]u8 = ping[12 + 54 ..][0..16].*;
        message[0] = 129;
        client.sent(3_000_002);
        var response: [128]u8 = undefined;
        try client.receive(.{ .interface = 1, .payload = try ip6.packet(&response, peer_mac, mac, router, client.ipv6_client.?.ll, 64, &message, false) }, 3_000_003);
        try std.testing.expectEqual(station.Phase.done, client.phase);
        try std.testing.expect(client.ipv6_client.?.complete());
        try std.testing.expectEqual(use_ipv4, client.dhcp_client.?.lease != null);
    }
}

test "integrated Hosted owner responds after acquisition and retains unsent reply" {
    const ip6 = station.ipv6;
    const peer_mac = [_]u8{ 2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee };
    var client: station.Client = .{};
    client.beginDual(.saved, 0, true);
    client.keep_serving = true;
    client.phase = .done;
    client.ipv6_client = ip6.Client.init(mac, 0);
    client.ipv6_client.?.ll_valid = true;
    client.ipv6_client.?.stage = .no_router;
    var bytes: [128]u8 = undefined;
    const request = try ip6.packet(&bytes, peer_mac, mac, ip6.linkLocal(peer_mac), ip6.linkLocal(mac), 64, &.{ 128, 0, 0, 0, 0x12, 0x34, 0, 1 }, false);
    try client.receive(.{ .interface = 1, .payload = request }, 20_000_000);
    const packet = try client.tx(20_000_001);
    var retained: [512]u8 = undefined;
    @memcpy(retained[0..packet.len], packet);
    try std.testing.expectEqual(@as(u8, 129), packet[12 + 54]);
    try std.testing.expectEqualSlices(u8, retained[0..packet.len], try client.tx(20_000_002));
    client.sent(20_000_003);
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(20_000_004)).len);
    try std.testing.expectEqual(@as(u32, 1), client.ipv6_client.?.echo_requests);
    // The original finite probe retains its stop-at-acquisition behavior.
    client.keep_serving = false;
    try client.receive(.{ .interface = 1, .payload = request }, 20_000_005);
    try std.testing.expectEqual(@as(u32, 1), client.ipv6_client.?.echo_requests);
    // A disconnect must revoke the integrated owner's addresses as well.
    var detail_buf: [32]u8 = undefined;
    var detail = wire.Writer{ .out = &detail_buf };
    try detail.uint(4, 201);
    var body_buf: [64]u8 = undefined;
    var body = wire.Writer{ .out = &body_buf };
    try body.data(2, detail.slice());
    var event: [128]u8 = undefined;
    try std.testing.expectError(error.Disconnected, client.receive(.{ .interface = 3, .payload = try reply(&event, 3, 776, 1, body.slice()) }, 20_000_006));
    try std.testing.expect(client.ipv6_client == null and client.dhcp_client == null);
    try std.testing.expectError(error.Rejected, client.tx(20_000_007));
}

fn dhcpNumber(packet: []u8, code: u8, value: u32) void {
    var pos: usize = 42 + 240;
    while (packet[pos] != 255) {
        if (packet[pos] == code) {
            dhcp.put32(packet[pos + 2 ..], value);
            return;
        }
        pos += 2 + packet[pos + 1];
    }
    packet[pos] = code;
    packet[pos + 1] = 4;
    dhcp.put32(packet[pos + 2 ..], value);
    packet[pos + 6] = 255;
}
fn shortLease() !dhcp.Client {
    var v4 = dhcp.Client{ .mac = mac, .xid = 0x1234 };
    var packet: [342]u8 = undefined;
    try v4.receiveAt(try serverPacket(v4, 2, &packet), 10);
    _ = try v4.packet(&packet);
    v4.sent(20);
    _ = try serverPacket(v4, 5, &packet);
    @memcpy(packet[6..12], &[_]u8{ 2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee });
    dhcpNumber(&packet, 51, 12);
    dhcpNumber(&packet, 58, 3);
    dhcpNumber(&packet, 59, 9);
    try v4.receiveAt(&packet, 30);
    return v4;
}
fn hasDhcpOption(packet: []const u8, code: u8) bool {
    var pos: usize = 42 + 240;
    while (packet[pos] != 255) {
        if (packet[pos] == code) return true;
        pos += 2 + packet[pos + 1];
    }
    return false;
}
test "DHCP T1 unicast, T2 broadcast and ACK restart the lease clock with a new transaction" {
    var v4 = try shortLease();
    const old_xid = v4.xid;
    try std.testing.expectEqual(@as(u64, 3_000_020), v4.renew_at);
    try std.testing.expectEqual(@as(u64, 9_000_020), v4.rebind_at);
    try std.testing.expectEqual(@as(u64, 12_000_020), v4.expires_at);
    try v4.tick(v4.renew_at - 1);
    try std.testing.expectEqual(.bound, v4.phase);
    try v4.tick(v4.renew_at);
    try std.testing.expectEqual(.renewing, v4.phase);
    try std.testing.expect(v4.xid != old_xid);
    var packet: [342]u8 = undefined;
    const request = try v4.packet(&packet);
    try std.testing.expectEqualSlices(u8, &v4.server_mac, request[0..6]);
    try std.testing.expectEqual(v4.lease.?.ip, dhcp.get32(request[26..30]));
    try std.testing.expectEqual(v4.server, dhcp.get32(request[30..34]));
    try std.testing.expectEqual(v4.lease.?.ip, dhcp.get32(request[54..58]));
    try std.testing.expect(!hasDhcpOption(request, 50) and !hasDhcpOption(request, 54));
    try std.testing.expectEqual(@as(u16, 0), dhcp.checksum(request[14..34]));
    v4.sent(3_000_020);
    try std.testing.expect(!v4.due(3_000_021));
    _ = try serverPacket(v4, 5, &packet);
    dhcp.put32(packet[46..50], old_xid);
    try v4.receiveAt(&packet, 3_000_021);
    try std.testing.expectEqual(.renewing, v4.phase);
    try v4.tick(v4.rebind_at);
    const broadcast = try v4.packet(&packet);
    try std.testing.expectEqualSlices(u8, &@as([6]u8, @splat(255)), broadcast[0..6]);
    try std.testing.expectEqual(@as(u32, 0xffffffff), dhcp.get32(broadcast[30..34]));
    try std.testing.expect(!hasDhcpOption(broadcast, 50) and !hasDhcpOption(broadcast, 54));
    v4.sent(9_000_020);
    _ = try serverPacket(v4, 5, &packet);
    dhcpNumber(&packet, 54, 0xc0a80702); // Rebinding accepts a new server.
    try v4.receiveAt(&packet, 9_000_030);
    try std.testing.expectEqual(.bound, v4.phase);
    try std.testing.expectEqual(@as(u32, 1), v4.renewals);
    // Lifetime starts at the first REQUEST send, not delayed ACK reception.
    try std.testing.expectEqual(@as(u64, 3_603_000_020), v4.expires_at);
    try std.testing.expectEqual(@as(u32, 0xc0a80702), v4.server);
}
test "DHCP expiry and NAK revoke both families and discard a retained outgoing packet" {
    for ([_]bool{ false, true }) |nak| {
        var client: station.Client = .{};
        client.beginDual(.saved, 0, true);
        client.keep_serving = true;
        client.phase = .done;
        client.dhcp_client = try shortLease();
        client.ipv6_client = station.ipv6.Client.init(mac, 0);
        client.ipv6_client.?.ll_valid = true;
        client.ipv6_client.?.stage = .no_router;
        _ = try client.tx(3_000_020); // Queued renewal; not consumed yet.
        if (nak) {
            client.sent(3_000_020);
            var packet: [342]u8 = undefined;
            try std.testing.expectError(error.Rejected, client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 6, &packet) }, 3_000_021));
        } else try std.testing.expectError(error.LeaseExpired, client.tx(12_000_020));
        try std.testing.expect(client.dhcp_client == null and client.ipv6_client == null);
        try std.testing.expectEqual(@as(usize, 0), client.output_len);
    }
}
test "leased IPv4 ARP response cannot acknowledge an unsent renewal or survive expiry" {
    var v4 = try shortLease();
    v4.requestRenewal(100);
    var packet: [342]u8 = undefined;
    _ = try v4.packet(&packet); // DHCP selected before ARP arrives.
    var arp: [42]u8 = @splat(0);
    @memset(arp[0..6], 255);
    @memcpy(arp[6..12], &[_]u8{ 2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee });
    dhcp.put16(arp[12..14], 0x0806);
    dhcp.put16(arp[14..16], 1);
    dhcp.put16(arp[16..18], 0x0800);
    arp[18] = 6;
    arp[19] = 4;
    dhcp.put16(arp[20..22], 1);
    @memcpy(arp[22..28], arp[6..12]);
    dhcp.put32(arp[28..32], 0xc0a80701);
    dhcp.put32(arp[38..42], v4.lease.?.ip);
    try v4.receiveAt(&arp, 101);
    v4.sent(102); // This was DHCP, not the later ARP request.
    try std.testing.expectEqual(@as(?u64, 102), v4.last_sent);
    const response = try v4.packet(&packet);
    try std.testing.expectEqual(@as(usize, 42), response.len);
    try std.testing.expectEqual(@as(u16, 2), dhcp.get16(response[20..22]));
    try std.testing.expectEqual(v4.lease.?.ip, dhcp.get32(response[28..32]));
    v4.sent(103);
    try std.testing.expectEqual(@as(?u64, 102), v4.last_sent);
    try std.testing.expect(!v4.arp_pending);
    try v4.receiveAt(&arp, 104);
    try std.testing.expectError(error.LeaseExpired, v4.tick(v4.expires_at));
    try std.testing.expect(!v4.arp_pending and v4.lease == null);
}
test "invalid DHCP T1 T2 leave the previous lease and expiration unchanged" {
    var v4 = try shortLease();
    v4.requestRenewal(100);
    var packet: [342]u8 = undefined;
    _ = try v4.packet(&packet);
    v4.sent(101);
    _ = try serverPacket(v4, 5, &packet);
    dhcpNumber(&packet, 58, 9);
    dhcpNumber(&packet, 59, 3);
    const expiry = v4.expires_at;
    try std.testing.expectError(error.InvalidLease, v4.receiveAt(&packet, 102));
    try std.testing.expectEqual(expiry, v4.expires_at);
    try std.testing.expectEqual(.renewing, v4.phase);
}

test "a retained T1 unicast is replaced at T2 and only the selected server renews" {
    var client: station.Client = .{};
    client.begin(.saved, 0);
    client.keep_serving = true;
    client.phase = .done;
    client.dhcp_client = try shortLease();
    const unicast_request = try client.tx(3_000_020);
    try std.testing.expectEqual(@as(u32, 0xc0a80701), dhcp.get32(unicast_request[12 + 30 ..]));
    const broadcast_request = try client.tx(9_000_020); // No credit for the old packet.
    try std.testing.expectEqual(@as(u32, 0xffffffff), dhcp.get32(broadcast_request[12 + 30 ..]));
    var v4 = try shortLease();
    v4.requestRenewal(100);
    var packet: [342]u8 = undefined;
    _ = try v4.packet(&packet);
    v4.sent(101);
    _ = try serverPacket(v4, 5, &packet);
    dhcpNumber(&packet, 54, 0xc0a80702);
    try v4.receiveAt(&packet, 102);
    try std.testing.expectEqual(.renewing, v4.phase);
    dhcpNumber(&packet, 54, 0xc0a80701);
    try v4.receiveAt(&packet, 103);
    try std.testing.expectEqual(.bound, v4.phase);
    try std.testing.expectEqual(@as(u64, 3_600_000_101), v4.expires_at);
}

test "DHCP carries resolver address into a lease and preserves it on renewal" {
    var v4 = dhcp.Client{ .mac = mac, .xid = 0x1234 };
    var packet: [342]u8 = @splat(0);
    try v4.receiveAt(try serverPacket(v4, 2, &packet), 10);
    _ = try v4.packet(&packet);
    v4.sent(20);
    _ = try serverPacket(v4, 5, &packet);
    dhcpNumber(&packet, 6, 0xc0a80701);
    try v4.receiveAt(&packet, 30);
    try std.testing.expectEqual(@as(u32, 0xc0a80701), v4.lease.?.dns);
    v4.requestRenewal(100);
    _ = try v4.packet(&packet);
    v4.sent(101);
    _ = try serverPacket(v4, 5, &packet);
    try v4.receiveAt(&packet, 102);
    try std.testing.expectEqual(@as(u32, 0xc0a80701), v4.lease.?.dns);
}

test "SLAAC lifetime maintenance preserves IPv4 lease, station and queued DHCP traffic" {
    var client = station.Client{};
    client.beginDual(.saved, 0, true);
    client.keep_serving = true;
    client.phase = .done;
    client.connected = true;
    client.dhcp_client = try shortLease();
    client.ipv6_client = station.ipv6.Client.init(mac, 0);
    const v6 = &client.ipv6_client.?;
    v6.stage = .done;
    v6.ll_valid = true;
    v6.slaac_valid = true;
    v6.address = .{ 0x20, 1, 0xdb, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    v6.preferred_until = 1_000_000;
    v6.valid_until = 2_000_000;
    const lease = client.dhcp_client.?.lease.?;
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(1_000_000)).len);
    try std.testing.expect(v6.slaac_deprecated and v6.slaac_valid);
    // Simulate an unsent IPv6 packet wrapped for Hosted transport.
    v6.output_len = 64;
    client.output_len = 80;
    client.tx_ipv6 = true;
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(2_000_000)).len);
    try std.testing.expect(!v6.slaac_valid and v6.ll_valid);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(client.connected);
    try std.testing.expectEqualDeep(lease, client.dhcp_client.?.lease.?);
    client.output_len = 20;
    client.tx_ipv6 = false;
    try std.testing.expectEqual(@as(usize, 20), (try client.tx(2_500_000)).len);
}

test "IPv6 disabled keeps acquisition IPv4-only" {
    var client = station.Client{};
    try boot(&client, .saved);
    try std.testing.expect(!client.ipv6_enabled);
    try connect(&client);
    _ = try client.tx(6);
    try std.testing.expect(client.dhcp_client != null);
    try std.testing.expect(client.ipv6_client == null);
    client.sent(6);
    var packet: [342]u8 = undefined;
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 2, &packet) }, 7);
    _ = try client.tx(8);
    client.sent(8);
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 5, &packet) }, 9);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(client.ipv6_client == null);
}

test "version RPC exposes optional C6 diagnostics while factory stays compatible" {
    var client: station.Client = .{};
    client.begin(.disabled, 0);
    client.phase = .version;
    client.active_id = 350;
    client.uid = 1;
    client.transmitted = true;
    var b: [64]u8 = undefined;
    var body: wire.Writer = .{ .out = &b };
    try body.uint(2, 1);
    try body.uint(3, 4);
    try body.uint(4, 1);
    try body.uint(100, 1);
    try body.uint(101, 125);
    try body.uint(102, 134217);
    var r: [128]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 606, 1, body.slice()) }, 1);
    try std.testing.expectEqual(@as(u32, 125), client.c6_diagnostics.?.uptime_seconds);
    try std.testing.expectEqual(@as(u32, 134217), client.c6_diagnostics.?.free_heap_bytes);
    try std.testing.expectEqual(station.Phase.done, client.phase);
}

fn stepRpc(client: *station.Client, now: u64, body_out: *[256]u8) !struct { id: u32, uid: u32, body: []const u8 } {
    const frame_bytes = try client.tx(now);
    try std.testing.expect(frame_bytes.len > 24);
    const payload = frame_bytes[12..];
    try std.testing.expectEqualStrings("RPCRsp", payload[3..9]);
    const proto_len = std.mem.readInt(u16, payload[10..12], .little);
    var reader = wire.Reader{ .bytes = payload[12..][0..proto_len] };
    var id: u32 = 0;
    var uid: u32 = 0;
    var body: []const u8 = &.{};
    while (try reader.next()) |f| {
        if (f.number == 1 and f.kind == 0) try std.testing.expectEqual(@as(u64, 1), f.value);
        if (f.number == 2 and f.kind == 0) id = @intCast(f.value);
        if (f.number == 3 and f.kind == 0) uid = @intCast(f.value);
        if (f.number == id and f.kind == 2) body = f.bytes.?;
    }
    try std.testing.expect(body.len <= body_out.len);
    @memcpy(body_out[0..body.len], body);
    client.sent(now);
    return .{ .id = id, .uid = uid, .body = body_out[0..body.len] };
}

test "persist_network uses flash storage and records public SSID" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    client.begin(.{ .persist_network = .{ .ssid = "HomeWiFi", .password = "password123" } }, 0);
    client.phase = .storage;
    const req = try stepRpc(&client, 1, &b);
    try std.testing.expectEqual(@as(u32, 313), req.id);
    try std.testing.expectEqual(@as(u32, 0), try wire.integer(req.body, 1));
    var r: [64]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 569, req.uid, &.{ 8, 0 }) }, 2);
    try std.testing.expectEqual(station.Phase.mode, client.phase);

    client.phase = .mac;
    const mac_req = try stepRpc(&client, 3, &b);
    try std.testing.expectEqual(@as(u32, 257), mac_req.id);
    var mac_body: [32]u8 = undefined;
    var mw = wire.Writer{ .out = &mac_body };
    try mw.uint(2, 0);
    try mw.data(1, &.{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 });
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 513, mac_req.uid, mw.slice()) }, 4);
    try std.testing.expectEqual(station.Phase.config, client.phase);

    const cfg_req = try stepRpc(&client, 5, &b);
    try std.testing.expectEqual(@as(u32, 284), cfg_req.id);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 540, cfg_req.uid, &.{ 8, 0 }) }, 6);
    try std.testing.expectEqual(station.Phase.connect, client.phase);
    try std.testing.expect(client.has_saved_network);
    try std.testing.expectEqualStrings("HomeWiFi", client.saved_ssid[0..client.saved_ssid_len]);
}

test "auto_saved connects when NUL-padded SSID exists and stays idle when absent" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    client.begin(.auto_saved, 0);
    client.phase = .get_config;
    const req = try stepRpc(&client, 1, &b);
    try std.testing.expectEqual(@as(u32, 285), req.id);
    try std.testing.expectEqual(@as(u32, 0), try wire.integer(req.body, 1));
    var sta_buf: [64]u8 = undefined;
    var sta = wire.Writer{ .out = &sta_buf };
    try sta.data(1, "CafeAP\x00\x00\x00");
    var cfg_buf: [96]u8 = undefined;
    var cfg = wire.Writer{ .out = &cfg_buf };
    try cfg.data(2, sta.slice());
    var body_buf: [128]u8 = undefined;
    var body = wire.Writer{ .out = &body_buf };
    try body.uint(1, 0);
    try body.uint(2, 0);
    try body.data(3, cfg.slice());
    var r: [160]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 541, req.uid, body.slice()) }, 2);
    try std.testing.expectEqual(station.Phase.connect, client.phase);
    try std.testing.expect(client.has_saved_network);
    try std.testing.expectEqualStrings("CafeAP", client.saved_ssid[0..client.saved_ssid_len]);

    // Empty SSID finishes cleanly in .done without failing.
    client.begin(.auto_saved, 10);
    client.phase = .get_config;
    client.wifi_started = true;
    const req2 = try stepRpc(&client, 11, &b);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 541, req2.uid, &.{ 8, 0, 16, 0 }) }, 12);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(!client.has_saved_network);
    try std.testing.expect(client.wifi_started);

    // Non-zero status also finishes cleanly in .done.
    client.phase = .get_config;
    const req3 = try stepRpc(&client, 13, &b);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 541, req3.uid, &.{ 8, 1 }) }, 14);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(!client.has_saved_network);
}

test "forget uses flash storage and sends WifiRestore" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    client.begin(.forget, 0);
    client.has_saved_network = true;
    @memcpy(client.saved_ssid[0..4], "Test");
    client.saved_ssid_len = 4;
    client.phase = .storage;
    const req = try stepRpc(&client, 1, &b);
    try std.testing.expectEqual(@as(u32, 313), req.id);
    try std.testing.expectEqual(@as(u32, 0), try wire.integer(req.body, 1));
    var r: [64]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 569, req.uid, &.{ 8, 0 }) }, 2);
    try std.testing.expectEqual(station.Phase.restore, client.phase);

    const rest_req = try stepRpc(&client, 3, &b);
    try std.testing.expectEqual(@as(u32, 291), rest_req.id);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 547, rest_req.uid, &.{ 8, 0 }) }, 4);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(!client.has_saved_network);
    try std.testing.expectEqual(@as(u8, 0), client.saved_ssid_len);
}

test "AP scan deduplicates, handles negative RSSI, sorts descending, caps at 8, and keeps DHCP lease" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    try boot(&client, .saved);
    try connect(&client);
    client.keep_serving = true;
    client.wifi_started = true;
    _ = try client.tx(6);
    client.sent(6);
    var packet: [342]u8 = undefined;
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 2, &packet) }, 7);
    _ = try client.tx(8);
    client.sent(8);
    try client.receive(.{ .interface = 1, .payload = try serverPacket(client.dhcp_client.?, 5, &packet) }, 9);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(client.dhcp_client.?.lease != null);

    try std.testing.expect(client.requestScan(10));
    try std.testing.expectEqual(station.Phase.scan_start, client.phase);
    try std.testing.expectEqual(station.ScanPhase.starting, client.scan_phase);

    const start_req = try stepRpc(&client, 11, &b);
    try std.testing.expectEqual(@as(u32, 286), start_req.id);
    try std.testing.expectEqual(@as(u32, 0), try wire.integer(start_req.body, 2));
    var r: [256]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 542, start_req.uid, &.{ 8, 0 }) }, 12);
    try std.testing.expectEqual(station.Phase.scan_wait, client.phase);

    // Event_StaScanDone (774) transitions to scan_num.
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 3, 774, 1, &.{ 8, 0 }) }, 13);
    try std.testing.expectEqual(station.Phase.scan_num, client.phase);

    const num_req = try stepRpc(&client, 14, &b);
    try std.testing.expectEqual(@as(u32, 288), num_req.id);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 544, num_req.uid, &.{ 8, 0, 16, 10 }) }, 15);
    try std.testing.expectEqual(station.Phase.scan_record, client.phase);
    try std.testing.expectEqual(@as(u16, 10), client.scan_remaining);

    const samples = [_]struct { ssid: []const u8, rssi: i32, auth: u64 }{
        .{ .ssid = "Weak", .rssi = -90, .auth = 3 },
        .{ .ssid = "Strong", .rssi = -42, .auth = 3 },
        .{ .ssid = "Strong", .rssi = -70, .auth = 3 }, // duplicate, weaker
        .{ .ssid = "OpenAP", .rssi = -55, .auth = 0 },
        .{ .ssid = "AP4", .rssi = -60, .auth = 3 },
        .{ .ssid = "AP5", .rssi = -65, .auth = 3 },
        .{ .ssid = "AP6", .rssi = -72, .auth = 3 },
        .{ .ssid = "AP7", .rssi = -75, .auth = 3 },
        .{ .ssid = "AP8", .rssi = -78, .auth = 3 },
        .{ .ssid = "AP9", .rssi = -50, .auth = 3 },
    };
    for (samples, 0..) |sample, idx| {
        const rec_req = try stepRpc(&client, 16 + idx * 2, &b);
        try std.testing.expectEqual(@as(u32, 351), rec_req.id);
        var rec_buf: [96]u8 = undefined;
        var rec = wire.Writer{ .out = &rec_buf };
        try rec.data(2, sample.ssid);
        try rec.uint(5, @bitCast(@as(i64, sample.rssi)));
        try rec.uint(6, sample.auth);
        var body_buf: [128]u8 = undefined;
        var body = wire.Writer{ .out = &body_buf };
        try body.uint(1, 0);
        try body.data(2, rec.slice());
        try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 607, rec_req.uid, body.slice()) }, 17 + idx * 2);
    }
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expectEqual(station.ScanPhase.done, client.scan_phase);
    try std.testing.expectEqual(@as(u8, 8), client.scan_count);
    try std.testing.expectEqualStrings("Strong", client.scan_aps[0].ssid[0..client.scan_aps[0].ssid_len]);
    try std.testing.expectEqual(@as(i8, -42), client.scan_aps[0].rssi);
    try std.testing.expectEqualStrings("AP9", client.scan_aps[1].ssid[0..client.scan_aps[1].ssid_len]);
    try std.testing.expectEqual(@as(i8, -50), client.scan_aps[1].rssi);
    try std.testing.expectEqualStrings("OpenAP", client.scan_aps[2].ssid[0..client.scan_aps[2].ssid_len]);
    try std.testing.expect(client.scan_aps[2].open);
    try std.testing.expect(client.dhcp_client.?.lease != null);
}

test "scan timeout and RPC rejection degrade gracefully without failing station" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    client.begin(.scan_only, 0);
    client.wifi_started = true;
    client.phase = .scan_wait;
    client.scan_phase = .waiting;
    client.deadline = 100;
    const out = try client.tx(100);
    try std.testing.expectEqual(@as(usize, 0), out.len);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expectEqual(station.ScanPhase.failed, client.scan_phase);

    // Non-zero scan_start response degrades gracefully.
    try std.testing.expect(client.requestScan(101));
    const req = try stepRpc(&client, 102, &b);
    var r: [64]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 542, req.uid, &.{ 8, 1 }) }, 103);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expectEqual(station.ScanPhase.failed, client.scan_phase);

    // Stray disconnect during idle scan_only does not fail the station.
    var disc_details: [16]u8 = undefined;
    var dw = wire.Writer{ .out = &disc_details };
    try dw.uint(4, 201);
    var disc_body: [32]u8 = undefined;
    var db = wire.Writer{ .out = &disc_body };
    try db.data(2, dw.slice());
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 3, 776, 1, db.slice()) }, 104);
    try std.testing.expectEqual(station.Phase.done, client.phase);
}

test "Hosted 3.0.10 Network Split adopts IPv4, fetches C6 SNTP time, and keeps split_ip during scan" {
    var client: station.Client = .{};
    var b: [256]u8 = undefined;
    client.beginDual(.auto_saved, 0, true);
    client.keep_serving = true;
    client.version = .{ 3, 0, 10 };
    client.version_known = true;
    client.peer_rpc_version = 2;
    client.wifi_started = true;
    client.connected = true;
    client.phase = .link;

    // On link-up, Hosted 3.0.10 enters split_address and queries RPC 353 instead of P4 DHCP.
    const req = try stepRpc(&client, 100, &b);
    try std.testing.expectEqual(@as(u32, 353), req.id);
    try std.testing.expectEqual(station.Phase.split_address, client.phase);
    try std.testing.expect(client.dhcp_client == null);

    // Initial dhcp_up=0 response keeps waiting in split_address without failing.
    var r: [256]u8 = undefined;
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 609, req.uid, &.{ 8, 0, 16, 1, 24, 0, 80, 0 }) }, 110);
    try std.testing.expectEqual(station.Phase.split_address, client.phase);
    try std.testing.expectEqual(@as(u32, 0), client.split_ip);
    try std.testing.expectEqual(@as(usize, 0), (try client.tx(120)).len);

    // Event_DhcpDnsStatus (777) delivers full IPv4 snapshot and finishes in .done.
    var ev_buf: [128]u8 = undefined;
    var ev = wire.Writer{ .out = &ev_buf };
    try ev.uint(1, 0);
    try ev.uint(2, 1);
    try ev.uint(3, 1);
    try ev.data(4, "192.168.10.42\x00");
    try ev.data(5, "255.255.255.0\x00");
    try ev.data(6, "192.168.10.1\x00");
    try ev.uint(7, 1);
    try ev.data(8, "192.168.10.1\x00");
    try ev.uint(10, 0);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 3, 777, 1, ev.slice()) }, 200);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expectEqual(@as(u32, 0xc0a80a2a), client.split_ip);
    try std.testing.expectEqual(@as(u32, 0xffffff00), client.split_mask);
    try std.testing.expectEqual(@as(u32, 0xc0a80a01), client.split_gateway);
    try std.testing.expectEqual(@as(u32, 0xc0a80a01), client.split_dns);

    // Next tx in .done issues C6 SNTP CustomRpc (388).
    const t_req = try stepRpc(&client, 200, &b);
    try std.testing.expectEqual(@as(u32, 388), t_req.id);
    try std.testing.expectEqual(@as(u32, 0x4e54_5151), try wire.integer(t_req.body, 1));
    const t_raw = (try wire.data(t_req.body, 2)).?;
    try std.testing.expectEqual(@as(usize, 16), t_raw.len);
    const req_id = std.mem.readInt(u32, t_raw[4..8], .little);
    const gen = std.mem.readInt(u64, t_raw[8..16], .little);

    // Accept ack (644) and receive SNTP result event (788).
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 644, t_req.uid, &.{ 8, 0 }) }, 210);
    var res_data: [32]u8 = @splat(0);
    res_data[0] = 1;
    res_data[1] = 1;
    std.mem.writeInt(u32, res_data[4..8], req_id, .little);
    std.mem.writeInt(u64, res_data[8..16], gen, .little);
    std.mem.writeInt(u64, res_data[16..24], 1_798_600_000, .little);
    var res_buf: [64]u8 = undefined;
    var rw = wire.Writer{ .out = &res_buf };
    try rw.uint(1, 0);
    try rw.uint(2, 0x4e54_5152);
    try rw.data(3, &res_data);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 3, 788, 1, rw.slice()) }, 220);
    const sample = client.takeSplitTime().?;
    try std.testing.expectEqual(@as(u64, 1_798_600_000_000_000), sample.unix_us);
    try std.testing.expect(client.takeSplitTime() == null);

    // Non-zero CustomRpc ack degrades gracefully without failing station.
    client.split_time_due = 300;
    const t_req2 = try stepRpc(&client, 300, &b);
    try std.testing.expectEqual(@as(u32, 388), t_req2.id);
    try client.receive(.{ .interface = 3, .payload = try reply(&r, 2, 644, t_req2.uid, &.{ 8, 1 }) }, 310);
    try std.testing.expectEqual(station.Phase.done, client.phase);
    try std.testing.expect(client.split_time_outstanding == null);

    // AP scan preserves split_ip.
    try std.testing.expect(client.requestScan(400));
    try std.testing.expectEqual(@as(u32, 0xc0a80a2a), client.split_ip);
}
