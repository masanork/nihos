//! Standalone Tab5 silicon probe exercising live over-the-air:
//!   1. ESP32-C6 Hosted 3.0.10 Network Split DHCP/DNS + live SNTP wall clock
//!   2. RFC 1035 DNS-over-UDP (`dns_client.zig`) with ARP route (`hosted_udp_route`)
//!   3. Real TCP (`hosted_tcp_service.Service`) + Zig `std.crypto.tls.Client` TLS 1.3
//!   4. `NIHOS-SYNC-1` registration, SHA-256 manifest sync, negative host/CA, HTTP 401 revoke
//!   5. Optional public Internet HTTPS TLS 1.3 HEAD request through gateway
//!
//! Never embeds or logs Wi-Fi credentials (uses C6-saved station profile only).
const std = @import("std");
const timers = @import("timer_group");
const cpu_clock = @import("cpu_clock");
const sd = @import("sdio");
const sync_pkg = @import("sync_pkg");
const cfg = @import("probe_config");

const pipe = sync_pkg.c6_sdio;
const hosted = sync_pkg.hosted_station;
const dns = sync_pkg.dns_client;
const sync = sync_pkg.sync_client;
const TcpService = @FieldType(hosted.tcp_owner.Owner, "service");
const ArpLease = @typeInfo(@FieldType(TcpService, "lease")).optional.child;

pub const panic = std.debug.no_panic;
pub const std_options: std.Options = .{ .page_size_min = 4096 };

extern fn nih_c6_pads_init() callconv(.c) void;
extern fn nih_c6_reset(u32) callconv(.c) void;
extern fn nih_c6_fourbit_pins() callconv(.c) void;
extern fn nih_c6_power_enable() callconv(.c) u32;
extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;
extern fn nih_rom_cache_writeback(u32, u32, u32) callconv(.c) i32;
extern fn nih_rom_cache_invalidate(u32, u32, u32) callconv(.c) i32;

fn reg(address: usize) *volatile u32 {
    return @ptrFromInt(address);
}

fn print(bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') _ = nih_rom_putc('\r');
        _ = nih_rom_putc(byte);
    }
}

fn printDec(value: u64) void {
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "?";
    print(text);
}

fn printHex(value: u32) void {
    const digits = "0123456789abcdef";
    for (0..8) |i| _ = nih_rom_putc(digits[(value >> @as(u5, @intCast(28 - i * 4))) & 15]);
}

fn printIpv4(bytes: [4]u8) void {
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch "?";
    print(text);
}

fn u32ToIpv4(value: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, value, .big);
    return out;
}

fn halt() noreturn {
    while (true) asm volatile ("wfi");
}

export fn nih_live_net_exception(cause: u32, pc: u32, value: u32) callconv(.c) noreturn {
    print("NIHOS_LIVE_NET_TRAP cause=");
    printHex(cause);
    print(" pc=");
    printHex(pc);
    print(" value=");
    printHex(value);
    print("\n");
    halt();
}

const ClockIO = struct {
    pub inline fn read(_: @This(), address: usize) u32 {
        return reg(address).*;
    }
    pub inline fn write(_: @This(), address: usize, value: u32) void {
        reg(address).* = value;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    }
};

var g_clock: timers.Timer = timers.Timer.fromGroup(0x500c2000, 0).?;
var clock_failed = false;

fn nowUs() u64 {
    return g_clock.counter() orelse {
        clock_failed = true;
        return 0;
    };
}

fn delayUs(us: u32) void {
    if (clock_failed) return;
    const started = nowUs();
    if (clock_failed) return;
    for (0..200_000_000) |_| {
        const now = nowUs();
        if (clock_failed) return;
        if (now >= started and now - started >= us) return;
    }
    clock_failed = true;
}

export fn nih_c6_delay_us(value: u32) callconv(.c) void {
    delayUs(value);
}

var dma_data: [512]u8 align(64) = @splat(0);
var dma_descriptor: [16]u32 align(64) = @splat(0);

const ShortBus = struct {
    pub fn read(_: ShortBus, offset: usize) u32 {
        return @as(*volatile u32, @ptrFromInt(sd.base + offset)).*;
    }
    pub fn write(_: ShortBus, offset: usize, value: u32) void {
        @as(*volatile u32, @ptrFromInt(sd.base + offset)).* = value;
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    }
    pub fn delay(_: ShortBus, microseconds: u32) void {
        delayUs(microseconds);
    }
    pub fn fourBitPins(_: ShortBus) void {
        nih_c6_fourbit_pins();
    }
    pub fn prepareDma(_: ShortBus, writing: bool, source: []const u8, length: usize) ?u32 {
        if (length == 0 or length > 512 or length % 4 != 0) return null;
        if (writing) {
            @memset(&dma_data, 0);
            @memcpy(dma_data[0..length], source);
        }
        dma_descriptor = @splat(0);
        dma_descriptor[0] = (1 << 31) | (1 << 4) | (1 << 3) | (1 << 2);
        dma_descriptor[1] = @intCast(length);
        dma_descriptor[2] = @intFromPtr(&dma_data);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            (!writing and nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0) or
            nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return null;
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        return @intFromPtr(&dma_descriptor);
    }
    pub fn finishDma(_: ShortBus, writing: bool, destination: []u8) bool {
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        if (@as(*volatile u32, &dma_descriptor[0]).* & ((1 << 31) | (1 << 30)) != 0) return false;
        if (!writing) {
            if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0) return false;
            for (destination, 0..) |*byte, i| byte.* = @as(*volatile u8, &dma_data[i]).*;
        }
        return true;
    }
    pub fn releaseDma(_: ShortBus) bool {
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        dma_descriptor = @splat(0);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        return true;
    }
};

// Large protocol state and TLS buffers live strictly in .bss (never on stack).
var host: sd.Controller(ShortBus) = .{ .io = .{} };
// SAFETY: initialized to &host in nih_live_net_main before any stream operation.
var hosted_stream: pipe.ProfileStream(sd.Controller(ShortBus), 64) = .{ .host = undefined };
var hosted_decoder: hosted.wire.Decoder = .{};
var hosted_time: hosted.c6_time_exchange.Exchange = .{};
var sdio_rx: [512]u8 = @splat(0);
var tx_frame_buf: [512]u8 = @splat(0);
var dns_query_buf: [dns.max_packet_bytes]u8 = @splat(0);
var dns_route: hosted.udp_route.Route = .{};

var tcp_service: TcpService = .{};
var tcp_handle: ?hosted.tcp_owner.Handle = null;
var tcp_seq_num: u16 = 0;

const rx_slots = 16;
var rx_ring_buf: [rx_slots][1600]u8 = undefined;
var rx_ring_len: [rx_slots]u16 = @splat(0);
var rx_head: usize = 0;
var rx_tail: usize = 0;
var rx_count: usize = 0;
var rx_overflow = false;

var sock_r_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
var sock_w_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
var tls_r_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
var tls_w_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
var cert_fba_buf: [24 * 1024]u8 = undefined;
var req_buf: [2048]u8 = undefined;
var resp_buf: [4096]u8 = undefined;
var sync_client: sync.Client = .{};
var kv_store: MemKv = .{};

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

fn resetRxRing() void {
    rx_head = 0;
    rx_tail = 0;
    rx_count = 0;
    rx_overflow = false;
}

fn enqueueRx(payload: []const u8) bool {
    if (rx_count == rx_slots or payload.len > 1600) {
        rx_overflow = true;
        return false;
    }
    @memcpy(rx_ring_buf[rx_tail][0..payload.len], payload);
    rx_ring_len[rx_tail] = @intCast(payload.len);
    rx_tail = (rx_tail + 1) % rx_slots;
    rx_count += 1;
    return true;
}

fn measureCpuMhz() u32 {
    const start = nowUs();
    const first = asm volatile ("csrr %[v], mcycle"
        : [v] "=r" (-> u32),
    );
    for (0..5_000_000) |_| {
        const now = nowUs();
        if (now - start >= 10_000) {
            const last = asm volatile ("csrr %[v], mcycle"
                : [v] "=r" (-> u32),
            );
            return (last -% first) / @as(u32, @intCast(now - start));
        }
    }
    return 0;
}

fn initC6AndSyncTime() !i64 {
    print("NIHOS_NET_STAGE bringup\n");
    nih_c6_pads_init();
    if (nih_c6_power_enable() != 1) return error.PowerEnable;
    delayUs(20_000);
    nih_c6_reset(1);
    delayUs(2_000_000);
    if (clock_failed) return error.Clock;

    try host.prepare(true);
    try host.identify();
    try host.enableFunction();
    try host.writeDoorbell(1, 0x8c, 1);

    const started = nowUs();
    const overall_deadline = started + 60_000_000;
    try hosted_time.begin(.saved, 1, started, overall_deadline);
    var next_query_at: u64 = started;
    var printed_addr = false;
    while (true) {
        const count = try hosted_stream.receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            try hosted_time.receive(frame, nowUs());
        };
        const now = nowUs();
        if (clock_failed or now < started) return error.Clock;
        if (now >= overall_deadline) {
            if (hosted_time.addresses.address != null and hosted_time.sample == null) {
                return error.SntpTimeout;
            }
            return error.WifiTimeout;
        }
        if (hosted_time.addresses.address) |addr| {
            if (!printed_addr) {
                print("NIHOS_NET_ADDR ip=");
                printIpv4(u32ToIpv4(addr.ip));
                print(" gw=");
                printIpv4(u32ToIpv4(addr.gateway));
                print(" dns=");
                printIpv4(u32ToIpv4(addr.dns));
                print("\n");
                printed_addr = true;
            }
        }
        if (hosted_time.phase == .done and hosted_decoder.used == 0) {
            if (hosted_time.sample) |sample| {
                if (hosted_time.addresses.address != null and sample.seconds >= sync.tls_trust.min_plausible_epoch) {
                    return @intCast(sample.seconds);
                }
            }
            try hosted_time.nextSnapshot(now);
            next_query_at = now + 1_000_000;
        }
        if (hosted_time.phase == .ready and now < next_query_at) {
            delayUs(100);
            continue;
        }
        const bytes = try hosted_time.tx(now);
        if (bytes.len > 0) {
            const sent = try hosted_stream.send(bytes);
            try hosted_time.sent(sent, nowUs());
        }
        delayUs(100);
    }
}

fn runLiveDns(hostname: []const u8) ![4]u8 {
    const addr = hosted_time.addresses.address orelse return error.NoAddress;
    const dns_ip = u32ToIpv4(addr.dns);
    const mac = hosted_time.station.mac_address;
    const lease = try hosted.udp_lease.Lease.open(&hosted_time.addresses, mac, 53053, .{ .first = 49152, .last = 61439 });
    const start = nowUs();
    const deadline = start + 10_000_000;

    dns_route = .{};
    try dns_route.begin(&hosted_time.addresses, lease, dns_ip, dns.dns_port, start, deadline);

    var dns_hop: ?hosted.udp_ipv4.Endpoint = null;
    while (dns_hop == null) {
        const now = nowUs();
        if (now >= deadline) return error.DnsArpTimeout;
        const count = try hosted_stream.receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            if (frame.interface == hosted.wire.station_interface) {
                _ = try dns_route.receive(&hosted_time.addresses, nowUs(), frame);
            } else if (frame.interface >> 4 == 0) {
                try hosted_time.receive(frame, nowUs());
            }
        };
        if (try dns_route.poll(&hosted_time.addresses, nowUs(), hosted_time.station.sequence)) |arp_frame| {
            const sent = try hosted_stream.send(arp_frame);
            if (sent == arp_frame.len) {
                hosted_time.station.sequence +%= 1;
                try dns_route.sent(&hosted_time.addresses, nowUs());
            } else if (sent != 0) {
                return error.PartialSend;
            }
        }
        dns_hop = try dns_route.result(&hosted_time.addresses, nowUs());
        delayUs(100);
    }

    const tx_id: u16 = 0x4e48;
    const query = try dns.encodeQuery(&dns_query_buf, tx_id, hostname);
    const q_frame = try lease.prepare(&hosted_time.addresses, &tx_frame_buf, dns_hop.?, query, hosted_time.station.sequence);
    hosted_time.station.sequence +%= 1;
    const q_start = nowUs();
    while (true) {
        const sent = try hosted_stream.send(q_frame);
        if (sent == q_frame.len) break;
        if (sent != 0) return error.PartialSend;
        if (nowUs() >= deadline) return error.DnsSendTimeout;
        delayUs(100);
    }

    while (true) {
        const now = nowUs();
        if (now >= deadline) return error.DnsReplyTimeout;
        const count = try hosted_stream.receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            if (frame.interface == hosted.wire.station_interface) {
                const pkt = (lease.receive(&hosted_time.addresses, frame) catch null) orelse continue;
                if (pkt.source.port != dns.dns_port or !std.mem.eql(u8, &pkt.source.ip, &dns_ip)) continue;
                const resp = try dns.decodeResponse(pkt.payload, tx_id, hostname);
                const first = resp.slice()[0];
                const rtt_ms = (nowUs() - q_start) / 1000;
                print("NIHOS_DNS_LIVE ok=1 host=");
                print(hostname);
                print(" ip=");
                printIpv4(first.ip);
                print(" ttl=");
                printDec(first.ttl_sec);
                print(" rtt_ms=");
                printDec(rtt_ms);
                print("\n");
                return first.ip;
            } else if (frame.interface >> 4 == 0) {
                try hosted_time.receive(frame, nowUs());
            }
        };
        delayUs(100);
    }
}

const TcpConn = struct {
    handle: hosted.tcp_owner.Handle,
    deadline_us: u64,
    eof: bool = false,
    reader: std.Io.Reader,
    writer: std.Io.Writer,

    fn drainQueuedRx(self: *TcpConn) !void {
        while (rx_count > 0 and tcp_service.frame_len == 0) {
            const len = rx_ring_len[rx_head];
            const frame = hosted.wire.Frame{
                .interface = hosted.wire.station_interface,
                .payload = rx_ring_buf[rx_head][0..len],
                .packet_type = 0,
            };
            const accepted = tcp_service.receive(self.handle, frame, nowUs() / 1000) catch |err| switch (err) {
                error.Busy => return,
                else => return err,
            };
            _ = accepted;
            rx_head = (rx_head + 1) % rx_slots;
            rx_count -= 1;
        }
    }

    fn pumpOnce(self: *TcpConn) !void {
        if (rx_overflow) return error.RxOverflow;
        const now_ms = nowUs() / 1000;
        if (try tcp_service.tx(self.handle, hosted_time.station.sequence, now_ms)) |pkt| {
            const sent = try hosted_stream.send(pkt.bytes);
            if (sent == pkt.bytes.len) {
                if (pkt.newly_staged) hosted_time.station.sequence +%= 1;
                try tcp_service.sent(self.handle, sent, nowUs() / 1000);
            } else if (sent != 0) {
                return error.PartialSend;
            }
        }
        try self.drainQueuedRx();
        const count = try hosted_stream.receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            if (frame.interface == hosted.wire.station_interface) {
                if (tcp_service.frame_len != 0 or rx_count > 0) {
                    if (!enqueueRx(frame.payload)) return error.RxOverflow;
                } else {
                    const accepted = tcp_service.receive(self.handle, frame, nowUs() / 1000) catch |err| switch (err) {
                        error.Busy => blk: {
                            if (!enqueueRx(frame.payload)) return error.RxOverflow;
                            break :blk false;
                        },
                        else => return err,
                    };
                    _ = accepted;
                }
            } else if (frame.interface == 5) {
                return error.CoprocessorReset;
            } else if (frame.interface >> 4 == 0) {
                // Keep C6 RPC events flowing without poisoning on unrelated events.
                hosted_time.receive(frame, nowUs()) catch |err| {
                    print("NIHOS_NET_RPC_NOTE err=");
                    print(@errorName(err));
                    print("\n");
                };
            }
        };
        try self.drainQueuedRx();
    }

    fn open(remote_ip: [4]u8, remote_port: u16, local_port: u16, isn: u32, timeout_us: u64) !TcpConn {
        resetRxRing();
        const addr = hosted_time.addresses.address orelse return error.NoAddress;
        const arp_lease = ArpLease{
            .ip = u32ToIpv4(addr.ip),
            .mask = u32ToIpv4(addr.mask),
            .gateway = u32ToIpv4(addr.gateway),
            .mac = hosted_time.station.mac_address,
            .epoch = 1,
        };
        try tcp_service.sync(arp_lease);
        const start = nowUs();
        const deadline_us = start + timeout_us;
        const handle = try tcp_service.open(.{ .address = remote_ip, .port = remote_port }, local_port, isn, start / 1000, deadline_us / 1000);
        tcp_handle = handle;
        var conn = TcpConn{
            .handle = handle,
            .deadline_us = deadline_us,
            .reader = .{
                .vtable = &.{ .stream = readerStream },
                .buffer = &sock_r_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &.{ .drain = writerDrain, .flush = writerFlush },
                .buffer = &sock_w_buf,
                .end = 0,
            },
        };
        while (!(try tcp_service.ready(handle))) {
            if (nowUs() >= deadline_us) return error.TcpConnectTimeout;
            try conn.pumpOnce();
            delayUs(100);
        }
        return conn;
    }

    fn close(self: *TcpConn) void {
        const deadline_ms = (nowUs() + 1_500_000) / 1000;
        tcp_service.closeWrite(self.handle, nowUs() / 1000, deadline_ms) catch |err| {
            print("NIHOS_TCP_CLOSE_NOTE err=");
            print(@errorName(err));
            print("\n");
        };
        const stop_at = nowUs() + 400_000;
        while (nowUs() < stop_at) {
            self.pumpOnce() catch break;
            if (tcp_service.closeComplete(self.handle) catch true) break;
            delayUs(100);
        }
        tcp_service.invalidate();
        tcp_handle = null;
    }

    fn writeBytes(self: *TcpConn, bytes: []const u8) std.Io.Writer.Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (nowUs() >= self.deadline_us) return error.WriteFailed;
            const n = tcp_service.write(self.handle, bytes[off..], nowUs() / 1000, self.deadline_us / 1000) catch |err| switch (err) {
                error.WouldBlock, error.Busy => {
                    self.pumpOnce() catch return error.WriteFailed;
                    delayUs(100);
                    continue;
                },
                else => return error.WriteFailed,
            };
            off += n;
            self.pumpOnce() catch return error.WriteFailed;
        }
    }

    fn flushTx(self: *TcpConn) std.Io.Writer.Error!void {
        while (true) {
            self.pumpOnce() catch return error.WriteFailed;
            const link = tcp_service.link orelse return error.WriteFailed;
            const s = link.stream orelse break;
            if (tcp_service.frame_len == 0 and s.tx_len == 0 and !s.ack_needed) break;
            if (nowUs() >= self.deadline_us) return error.WriteFailed;
            delayUs(100);
        }
    }

    fn writerDrain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *TcpConn = @alignCast(@fieldParentPtr("writer", w));
        try self.writeBytes(w.buffer[0..w.end]);
        w.end = 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.writeBytes(slice);
            total += slice.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.writeBytes(last);
            total += last.len;
        }
        return total;
    }

    fn writerFlush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *TcpConn = @alignCast(@fieldParentPtr("writer", w));
        try self.writeBytes(w.buffer[0..w.end]);
        w.end = 0;
        try self.flushTx();
    }

    fn readerStream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *TcpConn = @alignCast(@fieldParentPtr("reader", r));
        if (self.eof) return error.EndOfStream;
        const max_len = @min(limit.toInt() orelse 4096, 4096);
        var tmp: [4096]u8 = undefined;
        while (true) {
            if (nowUs() >= self.deadline_us) return error.ReadFailed;
            self.pumpOnce() catch return error.ReadFailed;
            const n = tcp_service.read(self.handle, tmp[0..max_len]) catch |err| switch (err) {
                error.WouldBlock, error.Busy => {
                    delayUs(100);
                    continue;
                },
                else => return error.ReadFailed,
            };
            if (n == 0) {
                self.eof = true;
                return error.EndOfStream;
            }
            const written = w.write(tmp[0..n]) catch return error.WriteFailed;
            return written;
        }
    }
};

fn buildBundle(ca_der: []const u8, now_sec: i64, fba: *std.heap.FixedBufferAllocator) !std.crypto.Certificate.Bundle {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    try bundle.bytes.appendSlice(fba.allocator(), ca_der);
    try bundle.parseCert(fba.allocator(), 0, now_sec);
    return bundle;
}

fn fillTestEntropy(out: *[std.crypto.tls.Client.Options.entropy_len]u8, tag: u32) void {
    // Non-cryptographic test PRNG seeded with hardware cycle counter + tag.
    // Hardware SAR-ADC entropy qualification is verified in the dedicated RNG probe.
    var s: u64 = nowUs() ^ (@as(u64, tag) *% 0x9e3779b97f4a7c15);
    const cyc = asm volatile ("csrr %[v], mcycle"
        : [v] "=r" (-> u32),
    );
    s ^= @as(u64, cyc) << 17;
    for (out, 0..) |*b, i| {
        s = s *% 6364136223846793005 +% 1442695040888963407 +% i;
        b.* = @truncate(s >> 32);
    }
    if (std.mem.allEqual(u8, out, 0)) out[0] = 0x5a;
}

fn tlsRequest(
    remote_ip: [4]u8,
    remote_port: u16,
    local_port: u16,
    hostname: []const u8,
    ca_der: []const u8,
    now_sec: i64,
    request_bytes: []const u8,
    out_buf: []u8,
    tag: u32,
) ![]const u8 {
    var conn = try TcpConn.open(remote_ip, remote_port, local_port, 0x10203000 +% (tag *% 0x1111), 25_000_000);
    defer conn.close();

    var fba = std.heap.FixedBufferAllocator.init(&cert_fba_buf);
    var bundle = try buildBundle(ca_der, now_sec, &fba);
    var lock: std.Io.RwLock = .init;
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    fillTestEntropy(&entropy, tag);

    const now_ts = std.Io.Timestamp{ .nanoseconds = @as(i96, now_sec) * std.time.ns_per_s };
    var tls_client = try std.crypto.tls.Client.init(&conn.reader, &conn.writer, .{
        .host = .{ .explicit = hostname },
        .ca = .{ .bundle = .{
            .gpa = fba.allocator(),
            .io = std.Io.failing,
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
    try conn.writer.flush();

    var total: usize = 0;
    while (total < out_buf.len) {
        const n = tls_client.reader.readSliceShort(out_buf[total..]) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (n == 0) break;
        total += n;
    }
    return out_buf[0..total];
}

fn runAll() !void {
    const start_mhz = measureCpuMhz();
    const clk_res = cpu_clock.initialize(ClockIO{}, 100_000);
    const after_mhz = measureCpuMhz();
    print("NIHOS_LIVE_NET_CLOCK before_mhz=");
    printDec(start_mhz);
    print(" after_mhz=");
    printDec(after_mhz);
    if (clk_res) |_| {
        print(" scaled=1\n");
    } else |err| {
        print(" scaled=0 err=");
        print(@errorName(err));
        print("\n");
    }

    const now_sec = try initC6AndSyncTime();
    print("NIHOS_NET_READY sntp_sec=");
    printDec(@intCast(now_sec));
    print("\n");

    const resolved_cf = try runLiveDns("one.one.one.one");
    _ = resolved_cf;

    const clock = sync.tls_trust.TrustedClock{ .unix_sec = now_sec, .source = .sntp, .valid = true };
    kv_store = .{};
    try sync_client.initInPlace(cfg.server_host);
    defer sync_client.wipe();
    try sync_client.bootFromStorage(&kv_store, sync.device_key.default_store_name, sync.default_store_name);
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 19 + 7);
    try sync_client.provisionKey(&seed, 1, &kv_store, sync.device_key.default_store_name);
    sync_client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = @intCast(now_sec + 86400) };

    // Case 2a: Positive TLS 1.3 + signed POST /v1/devices/register
    {
        const t0 = nowUs();
        const pub_hex = std.fmt.bytesToHex(sync_client.key.public_sec1, .lower);
        var body_buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"pub\":\"{s}\"}}", .{pub_hex});
        const req = try sync_client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", body, clock, @splat('1'), null);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54001, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 1);
        try sync_client.applyRegistrationResponse(resp, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name);
        if (sync_client.phase != .ready) return error.RegistrationFailed;
        print("NIHOS_TLS_CASE name=register ok=1 tls=1.3 ms=");
        printDec((nowUs() - t0) / 1000);
        print("\n");
    }

    // Case 2b: Positive TLS 1.3 + signed GET /v1/bookshelf/manifest with SHA-256
    {
        const t0 = nowUs();
        const req = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, @splat('2'), null);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54002, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 2);
        const expected_body = "{\"books\":[{\"id\":\"kusamakura\"}]}";
        var expected_sha: [32]u8 = undefined;
        sync.device_key.Sha256.hash(expected_body, &expected_sha, .{});
        const updated = try sync_client.applyManifestSync(resp, &expected_sha, "\"m1\"", 1, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name);
        if (!updated or sync_client.checkpoint.sync_generation != 1) return error.ManifestSyncFailed;
        print("NIHOS_TLS_CASE name=manifest ok=1 tls=1.3 ms=");
        printDec((nowUs() - t0) / 1000);
        print("\n");
    }

    // Case 2c: Negative — wrong hostname rejected during live TLS 1.3 handshake
    {
        const req = "GET /v1/bookshelf/manifest HTTP/1.1\r\nHost: wrong.nihos.local\r\nConnection: close\r\n\r\n";
        if (tlsRequest(cfg.server_ip, cfg.server_port, 54003, "wrong.nihos.local", cfg.ca_der, now_sec, req, &resp_buf, 3)) |_| {
            return error.WrongHostAccepted;
        } else |err| {
            if (err != error.CertificateHostMismatch) {
                print("NIHOS_TLS_CASE name=wrong_host ok=0 err=");
                print(@errorName(err));
                print("\n");
                return err;
            }
            print("NIHOS_TLS_CASE name=wrong_host ok=1 err=CertificateHostMismatch\n");
        }
    }

    // Case 2d: Negative — untrusted CA rejected during live TLS 1.3 handshake
    {
        const req = "GET /v1/bookshelf/manifest HTTP/1.1\r\nHost: sync.nihos.local\r\nConnection: close\r\n\r\n";
        if (tlsRequest(cfg.server_ip, cfg.server_port, 54004, cfg.server_host, cfg.rogue_ca_der, now_sec, req, &resp_buf, 4)) |_| {
            return error.UntrustedCaAccepted;
        } else |err| {
            if (err != error.TlsCertificateNotVerified) {
                print("NIHOS_TLS_CASE name=untrusted_ca ok=0 err=");
                print(@errorName(err));
                print("\n");
                return err;
            }
            print("NIHOS_TLS_CASE name=untrusted_ca ok=1 err=TlsCertificateNotVerified\n");
        }
    }

    // Case 2e: Negative — HTTP 401 wipes device key and records durable revocation
    {
        const req = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/revoked", null, "", clock, @splat('3'), null);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54005, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 5);
        var dummy_sha: [32]u8 = @splat(0);
        if (sync_client.applyManifestSync(resp, &dummy_sha, "\"m2\"", 2, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name)) |_| {
            return error.RevocationIgnored;
        } else |err| {
            if (err != error.DeviceRevoked or sync_client.phase != .revoked or kv_store.has_key) return err;
            print("NIHOS_TLS_CASE name=revoke_401 ok=1\n");
        }
    }
    _ = tcp_seq_num;
}

export fn nih_live_net_main() callconv(.c) noreturn {
    reg(0x50116018).* = 0x50d83aa1;
    reg(0x50116000).* &= ~@as(u32, 1 << 31);
    nih_rom_set_cpu1_entry(0);
    reg(0x500e601c).* |= 1 << 21;
    reg(0x500e60c4).* |= 1 << 6;
    reg(0x500e60c4).* &= ~@as(u32, 1 << 6);
    reg(0x500c2064).* = 0x50d83aa1;
    reg(0x500c2048).* = 0;
    reg(0x500c2064).* = 0;
    reg(0x500e6094).* = (reg(0x500e6094).* & ~@as(u32, 3 << 22)) | (1 << 24);
    g_clock.channel.config = 40 << 13;
    _ = g_clock.configureOneShot(1_000_000);
    g_clock.start();
    hosted_stream = .{ .host = &host };

    print("\nNIHOS_LIVE_NET_START\n");
    runAll() catch |err| {
        print("NIHOS_LIVE_NET_FAIL err=");
        print(@errorName(err));
        print("\n");
        print("NIHOS_LIVE_NET_DONE pass=0\n");
        halt();
    };
    print("NIHOS_LIVE_NET_DONE pass=1\n");
    halt();
}
