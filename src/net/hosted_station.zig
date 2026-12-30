//! Single-flight factory-Hosted station boot experiment. Keeps credentials
//! volatile, correlates RPC UID + ID, and requires an actual DHCP ACK.
const std = @import("std");
pub const pqc_handoff = @import("ssh_kem_handoff.zig");
pub const pqc_reply = @import("ssh_hybrid_reply.zig");
pub const pqc_stream = @import("ssh_stream.zig");
pub const pqc_ssh = @import("ssh.zig");
fn timeSection() []const u8 {
    const root = @import("root");
    if (@hasDecl(root, "HostedStationSection")) return root.HostedStationSection;
    if (@hasDecl(root, "C6TimeFlash") and root.C6TimeFlash) return ".flash.text.time";
    return if (@import("builtin").object_format == .macho) "__TEXT,__text" else ".text";
}
pub const wire = @import("hosted.zig");
/// Experimental CPU0-owned TCP boundary; not enabled by the station itself.
pub const tcp_owner = @import("hosted_tcp_owner.zig");
pub const ssh_tcp = @import("ssh_hosted_tcp_io.zig");
pub const ssh_session_owner = @import("ssh_hosted_session.zig");
pub const ssh_reservation = @import("ssh_reservation.zig");
pub const c6_time_exchange = @import("hosted_c6_time_exchange.zig");
pub const c6_time_policy = @import("hosted_c6_time_policy.zig");
pub const split_udp_owner = @import("hosted_split_udp_owner.zig");
pub const split_udp_generic_owner = @import("hosted_split_udp_generic_owner.zig");
pub const udp_route = @import("hosted_udp_route.zig");
pub const udp_lease = @import("hosted_udp_lease.zig");
pub const udp_shared = @import("hosted_udp_shared.zig");
pub const udp_socket = @import("hosted_udp_socket.zig");
pub const udp_ipv4 = @import("udp_ipv4.zig");
pub const udp_smoke = @import("hosted_udp_smoke.zig");
pub const long_udp_probe = @import("long_udp_probe.zig");
pub const c6_ota_info_exchange = @import("hosted_c6_ota_info_exchange.zig");
pub const diagnostics = @import("hosted_diagnostics.zig");
pub const ota_session = @import("hosted_ota_session.zig");
pub const ota_guard = @import("hosted_ota_guard.zig");
pub const ota_fake = @import("hosted_ota_fake.zig");
pub const ble = @import("ble_hci.zig");
pub const dhcp = @import("dhcp.zig");
pub const sntp = @import("sntp.zig");
pub const ipv6 = @import("ipv6.zig");
pub const Network = struct { ssid: []const u8, password: []const u8 };
pub const Join = union(enum) {
    disabled,
    saved,
    auto_saved,
    forget,
    scan_only,
    network: Network,
    persist_network: Network,
};
pub const max_scan_aps = 8;
pub const ScanAp = struct {
    ssid: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    rssi: i8 = -127,
    open: bool = false,
};
pub const ScanPhase = enum(u8) { idle, starting, waiting, get_num, get_record, done, failed };
/// Owned, bounded provider boundary. JSON is only the initial provider; a later
/// settings/SQLite service can replace it without retaining borrowed strings.
pub const Configuration = struct {
    ssid: [32]u8 = @splat(0),
    password: [63]u8 = @splat(0),
    ssid_len: u8 = 0,
    password_len: u8 = 0,
    mode: enum { disabled, saved, auto_saved, forget, scan_only, network, persist_network } = .disabled,
    pub fn set(self: *Configuration, join: Join) error{InvalidArgument}!void {
        const maybe_net = switch (join) {
            .network, .persist_network => |net| net,
            else => null,
        };
        if (maybe_net) |net| {
            if (net.ssid.len == 0 or net.ssid.len > 32 or net.password.len > 63) return error.InvalidArgument;
            for (net.ssid) |b| if (b < 32 or b == 127) return error.InvalidArgument;
            for (net.password) |b| if (b < 32 or b == 127) return error.InvalidArgument;
        }
        std.crypto.secureZero(u8, &self.password);
        self.* = .{};
        switch (join) {
            .disabled => {},
            .saved => self.mode = .saved,
            .auto_saved => self.mode = .auto_saved,
            .forget => self.mode = .forget,
            .scan_only => self.mode = .scan_only,
            .network => |net| {
                self.mode = .network;
                self.ssid_len = @intCast(net.ssid.len);
                self.password_len = @intCast(net.password.len);
                @memcpy(self.ssid[0..net.ssid.len], net.ssid);
                @memcpy(self.password[0..net.password.len], net.password);
            },
            .persist_network => |net| {
                self.mode = .persist_network;
                self.ssid_len = @intCast(net.ssid.len);
                self.password_len = @intCast(net.password.len);
                @memcpy(self.ssid[0..net.ssid.len], net.ssid);
                @memcpy(self.password[0..net.password.len], net.password);
            },
        }
    }
    pub fn get(self: *const Configuration) Join {
        return switch (self.mode) {
            .disabled => .disabled,
            .saved => .saved,
            .auto_saved => .auto_saved,
            .forget => .forget,
            .scan_only => .scan_only,
            .network => .{ .network = .{ .ssid = self.ssid[0..self.ssid_len], .password = self.password[0..self.password_len] } },
            .persist_network => .{ .persist_network = .{ .ssid = self.ssid[0..self.ssid_len], .password = self.password[0..self.password_len] } },
        };
    }
};
pub const Phase = enum { handshake, version, init_wifi, storage, mode, start, ps, mac, config, connect, link, lease, done, failed, bt_init, bt_enable, get_config, restore, scan_start, scan_wait, scan_num, scan_record, split_address };
pub const Error = wire.Error || dhcp.Error || ipv6.Error || error{ Timeout, Disconnected, InvalidArgument };
pub const Client = struct {
    join: Join = .saved,
    phase: Phase = .handshake,
    capabilities_pending: bool = false,
    active_id: ?u32 = null,
    uid: u32 = 0,
    sequence: u16 = 0,
    output: [512]u8 = @splat(0),
    output_len: usize = 0,
    transmitted: bool = false,
    started: u64 = 0,
    deadline: u64 = 0,
    connected: bool = false,
    disconnect_reason: u32 = 0,
    version: [3]u32 = @splat(0),
    version_known: bool = false,
    c6_diagnostics: ?diagnostics.Diagnostics = null,
    ignored_rpcs: u32 = 0,
    rpc_status: u32 = 0,
    last_response: u32 = 0,
    frames: u32 = 0,
    malformed_network: u32 = 0,
    mac_address: [6]u8 = @splat(0),
    dhcp_client: ?dhcp.Client = null,
    priv_events: u32 = 0,
    peer_chip: u32 = 0,
    peer_mode: u32 = 255,
    peer_version: u32 = 0,
    peer_capabilities: u8 = 0,
    peer_extended_capabilities: u32 = 0,
    peer_rpc_version: ?u8 = null,
    peer_sdio_buffer_blocks: ?[2]u8 = null,
    bluetooth_setup_done: bool = false,
    bluetooth_ready: bool = false,
    bluetooth_status: u32 = 0,
    ipv6_enabled: bool = false,
    ipv6_client: ?ipv6.Client = null,
    tx_ipv6: bool = false,
    /// Opt-in integration path; owner must bound session/address lifetime.
    keep_serving: bool = false,
    saved_ssid: [32]u8 = @splat(0),
    saved_ssid_len: u8 = 0,
    has_saved_network: bool = false,
    wifi_started: bool = false,
    scan_phase: ScanPhase = .idle,
    scan_remaining: u16 = 0,
    scan_aps: [max_scan_aps]ScanAp = @splat(.{}),
    scan_count: u8 = 0,
    split_ip: u32 = 0,
    split_mask: u32 = 0,
    split_gateway: u32 = 0,
    split_dns: u32 = 0,
    split_generation: u64 = 1,
    split_next_poll: u64 = 0,
    split_time_id: u32 = 1,
    split_time_outstanding: ?u32 = null,
    split_time_uid: u32 = 0,
    split_time_due: u64 = 0,
    split_time_sample: ?sntp.Sample = null,

    pub inline fn isHostedSplit(self: *const Client) bool {
        return self.keep_serving and self.version_known and ((std.mem.eql(u32, &self.version, &.{ 3, 0, 10 }) and self.peer_rpc_version == 2) or std.mem.eql(u32, &self.version, &.{ 2, 13, 1 }));
    }

    pub inline fn takeSplitTime(self: *Client) ?sntp.Sample {
        const sample = self.split_time_sample orelse return null;
        self.split_time_sample = null;
        return sample;
    }

    inline fn parseSplitIpv4(raw: []const u8) ?u32 {
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        const text = raw[0..end];
        if (text.len < 7 or text.len > 15) return null;
        var result: u32 = 0;
        var octet: u32 = 0;
        var digits: u8 = 0;
        var dots: u8 = 0;
        for (text) |ch| {
            if (ch == '.') {
                if (digits == 0 or dots >= 3 or octet > 255) return null;
                result = (result << 8) | octet;
                octet = 0;
                digits = 0;
                dots += 1;
            } else if (ch >= '0' and ch <= '9') {
                if (digits >= 3) return null;
                octet = octet * 10 + (ch - '0');
                digits += 1;
            } else return null;
        }
        if (digits == 0 or dots != 3 or octet > 255) return null;
        return (result << 8) | octet;
    }

    inline fn applySplitStatus(self: *Client, body: []const u8, now: u64) bool {
        const iface = wire.integer(body, 1) catch return false;
        const link_up = wire.integer(body, 2) catch return false;
        const dhcp_up = wire.integer(body, 3) catch return false;
        const resp = wire.integer(body, 10) catch return false;
        if (iface != 0 or resp != 0) return false;
        if (dhcp_up == 0 or link_up == 0) {
            self.split_ip = 0;
            self.split_mask = 0;
            self.split_gateway = 0;
            self.split_dns = 0;
            return false;
        }
        const ip_raw = (wire.data(body, 4) catch null) orelse return false;
        const ip = parseSplitIpv4(ip_raw) orelse return false;
        const first = ip >> 24;
        if (first == 0 or first == 127 or first >= 224 or ip >> 16 == 0xa9fe) return false;
        const mask = if (wire.data(body, 5) catch null) |m| (parseSplitIpv4(m) orelse 0) else 0;
        const gateway = if (wire.data(body, 6) catch null) |g| (parseSplitIpv4(g) orelse 0) else 0;
        const dns = if (wire.data(body, 8) catch null) |d| (parseSplitIpv4(d) orelse 0) else 0;
        if (self.split_ip != ip) {
            self.split_generation +%= 1;
            if (self.split_generation == 0) self.split_generation = 1;
        }
        self.split_ip = ip;
        self.split_mask = mask;
        self.split_gateway = gateway;
        self.split_dns = dns;
        if (self.split_time_due == 0) self.split_time_due = now;
        return true;
    }

    pub inline fn requestScan(self: *Client, now: u64) bool {
        if (self.phase != .done or !self.wifi_started) return false;
        switch (self.scan_phase) {
            .idle, .done, .failed => {},
            else => return false,
        }
        self.scan_aps = @splat(.{});
        self.scan_count = 0;
        self.scan_remaining = 0;
        self.scan_phase = .starting;
        self.advance(.scan_start, now);
        return true;
    }

    inline fn parseAsciiSsid(raw: []const u8) ?[]const u8 {
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        const ssid = raw[0..end];
        if (ssid.len == 0 or ssid.len > 32) return null;
        for (ssid) |b| if (b < 32 or b > 126) return null;
        return ssid;
    }

    inline fn insertScanAp(self: *Client, raw_ssid: []const u8, rssi_raw: u64, authmode: u64) void {
        const ssid = parseAsciiSsid(raw_ssid) orelse return;
        const rssi_i32: i32 = @truncate(@as(i64, @bitCast(rssi_raw)));
        const rssi: i8 = @intCast(std.math.clamp(rssi_i32, -127, 0));
        const is_open = authmode == 0;
        // Deduplicate by SSID, keeping the strongest RSSI observed.
        var found: ?usize = null;
        for (self.scan_aps[0..self.scan_count], 0..) |*entry, i| {
            if (entry.ssid_len == ssid.len and std.mem.eql(u8, entry.ssid[0..entry.ssid_len], ssid)) {
                if (rssi > entry.rssi) {
                    entry.rssi = rssi;
                    entry.open = is_open;
                }
                found = i;
                break;
            }
        }
        if (found == null) {
            if (self.scan_count < max_scan_aps) {
                var entry = ScanAp{ .ssid_len = @intCast(ssid.len), .rssi = rssi, .open = is_open };
                @memcpy(entry.ssid[0..ssid.len], ssid);
                self.scan_aps[self.scan_count] = entry;
                self.scan_count += 1;
            } else if (rssi > self.scan_aps[max_scan_aps - 1].rssi) {
                var entry = ScanAp{ .ssid_len = @intCast(ssid.len), .rssi = rssi, .open = is_open };
                @memcpy(entry.ssid[0..ssid.len], ssid);
                self.scan_aps[max_scan_aps - 1] = entry;
            } else return;
        }
        // Keep sorted by RSSI descending.
        var i: usize = 1;
        while (i < self.scan_count) : (i += 1) {
            const current = self.scan_aps[i];
            var j = i;
            while (j > 0 and current.rssi > self.scan_aps[j - 1].rssi) : (j -= 1) {
                self.scan_aps[j] = self.scan_aps[j - 1];
            }
            self.scan_aps[j] = current;
        }
    }

    pub fn begin(self: *Client, join: Join, now: u64) void {
        self.beginDual(join, now, false);
    }
    pub fn beginDual(self: *Client, join: Join, now: u64, enable_ipv6: bool) void {
        self.* = .{ .join = join, .started = now, .deadline = now + 5_000_000, .ipv6_enabled = enable_ipv6 };
    }
    pub noinline fn receive(self: *Client, frame: wire.Frame, now: u64) linksection(timeSection()) Error!void {
        self.frames +|= 1;
        if (frame.interface >> 4 != 0) return;
        switch (frame.interface & 15) {
            5 => {
                if (frame.payload.len < 2 or frame.payload[0] != 0x22) return;
                if (frame.payload[1] != frame.payload.len - 2) return error.Malformed;
                var pos: usize = 2;
                var chip_seen = false;
                while (pos < frame.payload.len) {
                    if (frame.payload.len - pos < 2) return error.Malformed;
                    const tag = frame.payload[pos];
                    const length = frame.payload[pos + 1];
                    pos += 2;
                    if (length > frame.payload.len - pos) return error.Malformed;
                    const value = frame.payload[pos..][0..length];
                    pos += length;
                    switch (tag) {
                        0x11 => {
                            if (length != 1) return error.Malformed;
                            self.peer_capabilities = value[0];
                        },
                        0x16 => {
                            if (length != 4) return error.Malformed;
                            self.peer_extended_capabilities = std.mem.readInt(u32, value[0..4], .little);
                        },
                        0x12 => {
                            if (length != 1 or chip_seen or value[0] != 13) return error.Malformed;
                            self.peer_chip = value[0];
                            chip_seen = true;
                        },
                        0x17 => {
                            if (length != 4) return error.Malformed;
                            self.peer_version = std.mem.readInt(u32, value[0..4], .little);
                        },
                        0x18 => {
                            if (length != 1 or value[0] != 1) return error.Malformed;
                            self.peer_mode = value[0];
                        },
                        // Hosted 3.x advertises its MCU RPC wire version. Echo
                        // it only when present: older firmware has no such TLV.
                        0x1a => {
                            if (length != 1 or self.peer_rpc_version != null or value[0] != 2) return error.Malformed;
                            self.peer_rpc_version = value[0];
                        },
                        0x1b => {
                            // Streaming in both directions, SDIO transport; our
                            // largest padded host transfer is three 512-byte blocks.
                            if (length != 5 or self.peer_sdio_buffer_blocks != null or value[0] != 0 or
                                value[1] != 1 or value[2] == 0 or value[3] != 1 or value[4] < 3) return error.Malformed;
                            self.peer_sdio_buffer_blocks = .{ value[2], value[4] };
                        },
                        else => {},
                    }
                }
                if (!chip_seen) return error.Malformed;
                self.priv_events +|= 1;
                if (self.phase != .handshake or self.capabilities_pending) return error.Malformed;
                self.capabilities_pending = true;
            },
            3 => {
                const response = try wire.rpc(frame.payload);
                if (response.kind == 3) {
                    if (response.id == 774 and self.phase == .scan_wait) {
                        self.scan_phase = .get_num;
                        self.advance(.scan_num, now);
                        return;
                    }
                    if (response.id == 777 and self.keep_serving) {
                        const has_ip = self.applySplitStatus(response.body, now);
                        if (has_ip and (self.phase == .split_address or (self.phase == .link and self.connected))) {
                            self.advance(.done, now);
                        }
                        return;
                    }
                    if (response.id == 788 and self.keep_serving) {
                        const status = wire.integer(response.body, 1) catch 1;
                        const msg_id = wire.integer(response.body, 2) catch 0;
                        const raw = (wire.data(response.body, 3) catch null) orelse return;
                        if (status == 0 and msg_id == 0x4e54_5152 and raw.len == 32 and raw[0] == 1 and raw[1] <= 1) {
                            const req_id = std.mem.readInt(u32, raw[4..8], .little);
                            const gen = std.mem.readInt(u64, raw[8..16], .little);
                            if (self.split_time_outstanding == req_id and gen == self.split_generation) {
                                self.split_time_outstanding = null;
                                self.split_time_uid = 0;
                                const seconds = std.mem.readInt(u64, raw[16..24], .little);
                                if (raw[1] == 1 and seconds >= 1_700_000_000) {
                                    self.split_time_sample = .{ .unix_us = seconds * 1_000_000, .received = now, .stratum = 0, .rtt_us = 0 };
                                    self.split_time_due = now +| (6 * 3600 * 1_000_000);
                                } else {
                                    self.split_time_due = now +| 10_000_000;
                                }
                            }
                        }
                        return;
                    }
                    if (response.id == 775) self.connected = true;
                    if (response.id == 776) {
                        const was_connected = self.connected;
                        self.connected = false;
                        self.split_ip = 0;
                        self.split_mask = 0;
                        self.split_gateway = 0;
                        self.split_dns = 0;
                        self.split_time_outstanding = null;
                        self.split_time_uid = 0;
                        self.split_time_due = 0;
                        const details = (try wire.data(response.body, 2)) orelse return error.Malformed;
                        self.disconnect_reason = try wire.integer(details, 4);
                        if (was_connected or self.dhcp_client != null or self.ipv6_client != null or self.phase == .connect or self.phase == .link or self.phase == .lease or self.phase == .split_address) {
                            self.dhcp_client = null;
                            self.ipv6_client = null;
                            self.phase = .failed;
                            return error.Disconnected;
                        }
                    }
                    return;
                }
                if (response.id == 644 and self.phase == .done and self.split_time_uid != 0 and response.uid == self.split_time_uid) {
                    self.split_time_uid = 0;
                    if ((wire.integer(response.body, 1) catch 1) != 0) {
                        self.split_time_outstanding = null;
                        self.split_time_due = now +| 60_000_000;
                    }
                    return;
                }
                if (!self.transmitted or self.active_id == null or response.uid != self.uid or response.id != self.active_id.? + 256) {
                    self.ignored_rpcs +|= 1;
                    return;
                }
                self.rpc_status = try wire.integer(response.body, if (self.phase == .mac) 2 else 1);
                self.last_response = response.id;
                if (self.phase == .bt_init or self.phase == .bt_enable) {
                    self.bluetooth_status = self.rpc_status;
                    if (self.rpc_status != 0) {
                        self.afterBluetooth(now);
                        return;
                    }
                    if (try wire.integer(response.body, 2) != 1 or try wire.integer(response.body, 3) != @as(u32, if (self.phase == .bt_init) 1 else 3)) return error.Malformed;
                    if (self.phase == .bt_init) self.advance(.bt_enable, now) else {
                        self.bluetooth_ready = true;
                        self.afterBluetooth(now);
                    }
                    return;
                }
                const allow_nonzero = self.phase == .version or self.phase == .get_config or self.phase == .scan_start or self.phase == .scan_num or self.phase == .scan_record or self.phase == .split_address;
                if (self.rpc_status != 0 and !allow_nonzero) {
                    self.phase = .failed;
                    return error.Rejected;
                }
                switch (self.phase) {
                    .version => {
                        if (self.rpc_status == 0) {
                            for (&self.version, 2..) |*value, field| value.* = try wire.integer(response.body, @intCast(field));
                            self.version_known = true;
                            // Optional extension must never block factory Hosted startup.
                            self.c6_diagnostics = diagnostics.parse(response.body) catch null;
                        }
                        self.afterVersion(now);
                    },
                    .init_wifi => self.advance(.storage, now),
                    .storage => self.advance(if (self.join == .forget) .restore else .mode, now),
                    .restore => {
                        @memset(&self.saved_ssid, 0);
                        self.saved_ssid_len = 0;
                        self.has_saved_network = false;
                        self.advance(.done, now);
                    },
                    .mode => self.advance(.start, now),
                    .start => {
                        self.wifi_started = true;
                        self.advance(.ps, now);
                    },
                    .ps => self.advance(.mac, now),
                    .mac => {
                        const mac = (try wire.data(response.body, 1)) orelse return error.Malformed;
                        if (mac.len != 6 or mac[0] & 1 != 0 or std.mem.allEqual(u8, mac, 0)) return error.Malformed;
                        @memcpy(&self.mac_address, mac);
                        switch (self.join) {
                            .saved => self.advance(.connect, now),
                            .auto_saved => self.advance(.get_config, now),
                            .scan_only => {
                                self.scan_aps = @splat(.{});
                                self.scan_count = 0;
                                self.scan_remaining = 0;
                                self.scan_phase = .starting;
                                self.advance(.scan_start, now);
                            },
                            else => self.advance(.config, now),
                        }
                    },
                    .get_config => {
                        @memset(&self.saved_ssid, 0);
                        self.saved_ssid_len = 0;
                        self.has_saved_network = false;
                        if (self.rpc_status == 0) {
                            const cfg = (wire.data(response.body, 3) catch null) orelse null;
                            const sta = if (cfg) |c| (wire.data(c, 2) catch null) else null;
                            const raw_ssid = if (sta) |s| (wire.data(s, 1) catch null) else null;
                            if (raw_ssid) |raw| if (parseAsciiSsid(raw)) |ssid| {
                                @memcpy(self.saved_ssid[0..ssid.len], ssid);
                                self.saved_ssid_len = @intCast(ssid.len);
                                self.has_saved_network = true;
                            };
                        }
                        self.advance(if (self.has_saved_network) .connect else .done, now);
                    },
                    .config => {
                        const net = switch (self.join) {
                            .network, .persist_network => |n| n,
                            else => return error.Malformed,
                        };
                        @memset(&self.saved_ssid, 0);
                        @memcpy(self.saved_ssid[0..net.ssid.len], net.ssid);
                        self.saved_ssid_len = @intCast(net.ssid.len);
                        self.has_saved_network = self.join == .persist_network;
                        self.advance(.connect, now);
                    },
                    .connect => self.advance(.link, now),
                    .scan_start => {
                        if (self.rpc_status != 0) {
                            self.scan_phase = .failed;
                            self.advance(.done, now);
                        } else {
                            self.scan_phase = .waiting;
                            self.advance(.scan_wait, now);
                            self.deadline = now + 10_000_000;
                        }
                    },
                    .scan_num => {
                        if (self.rpc_status != 0) {
                            self.scan_phase = .failed;
                            self.advance(.done, now);
                        } else {
                            const count = wire.integer(response.body, 2) catch 0;
                            self.scan_remaining = @intCast(@min(count, 32));
                            if (self.scan_remaining == 0) {
                                self.scan_phase = .done;
                                self.advance(.done, now);
                            } else {
                                self.scan_phase = .get_record;
                                self.advance(.scan_record, now);
                            }
                        }
                    },
                    .scan_record => {
                        if (self.rpc_status != 0) {
                            self.scan_phase = .done;
                            self.advance(.done, now);
                        } else {
                            const rec = (wire.data(response.body, 2) catch null) orelse null;
                            if (rec) |r| {
                                const raw_ssid = (wire.data(r, 2) catch null) orelse &.{};
                                const rssi_raw = wire.integer(r, 5) catch 0;
                                const authmode = wire.integer(r, 6) catch 0;
                                self.insertScanAp(raw_ssid, rssi_raw, authmode);
                            }
                            if (self.scan_remaining > 1) {
                                self.scan_remaining -= 1;
                                self.advance(.scan_record, now);
                            } else {
                                self.scan_remaining = 0;
                                self.scan_phase = .done;
                                self.advance(.done, now);
                            }
                        }
                    },
                    .split_address => {
                        if (self.rpc_status == 0 and self.applySplitStatus(response.body, now)) {
                            self.advance(.done, now);
                        } else {
                            self.transmitted = false;
                            self.active_id = null;
                            self.split_next_poll = now + 1_500_000;
                        }
                    },
                    else => return error.Malformed,
                }
            },
            1 => if (self.phase == .lease or ((self.phase == .done or self.phase == .scan_start or self.phase == .scan_wait or self.phase == .scan_num or self.phase == .scan_record) and self.keep_serving and (self.dhcp_client != null or self.ipv6_client != null))) {
                if (self.keep_serving) try self.maintain(now);
                if (self.dhcp_client) |*v4| {
                    const old_phase = v4.phase;
                    v4.receiveAt(frame.payload, now) catch |err| {
                        if (err == error.Rejected or err == error.LeaseExpired or err == error.Clock) {
                            self.phase = .failed;
                            self.ipv6_client = null;
                            self.dhcp_client = null;
                            self.output_len = 0;
                            return err;
                        }
                        self.malformed_network +|= 1;
                        return;
                    };
                    if (self.keep_serving and old_phase != v4.phase and !self.tx_ipv6) self.output_len = 0;
                }
                if (self.ipv6_client) |*client| client.receive(frame.payload, now) catch |err| {
                    if (err == error.Duplicate or err == error.Clock) {
                        self.phase = .failed;
                        self.ipv6_client = null;
                        self.dhcp_client = null;
                        self.output_len = 0;
                        return err;
                    }
                    client.dropped +|= 1;
                };
                self.finishIfReady();
            },
            else => {},
        }
    }
    fn advance(self: *Client, phase: Phase, now: u64) void {
        self.phase = phase;
        self.active_id = null;
        self.output_len = 0;
        self.transmitted = false;
        self.deadline = now + if (phase == .link) @as(u64, 30_000_000) else 5_000_000;
    }
    pub noinline fn tx(self: *Client, now: u64) linksection(timeSection()) Error![]const u8 {
        if (now < self.started) return error.Timeout;
        if (self.keep_serving) try self.maintain(now);
        if (self.phase == .done) {
            if (!self.keep_serving) return &.{};
            if (self.output_len != 0) return self.output[0..self.output_len];
            if (self.dhcp_client) |*v4| if (v4.due(now)) {
                var buffer: [342]u8 = undefined;
                self.tx_ipv6 = false;
                return self.encodeFrame(wire.station_interface, try v4.packet(&buffer));
            };
            if (self.ipv6_client) |*client| {
                const packet = try client.tx(now);
                if (packet.len != 0) {
                    self.tx_ipv6 = true;
                    return self.encodeFrame(wire.station_interface, packet);
                }
            }
            if (self.isHostedSplit() and self.split_ip != 0 and self.split_time_due != 0 and now >= self.split_time_due) {
                if (self.split_time_outstanding != null) {
                    self.split_time_outstanding = null;
                    self.split_time_uid = 0;
                    self.split_time_due = now +| 10_000_000;
                } else if (self.uid < std.math.maxInt(u32)) {
                    const req_id = self.split_time_id;
                    self.split_time_id +%= 1;
                    if (self.split_time_id == 0) self.split_time_id = 1;
                    self.uid += 1;
                    self.split_time_uid = self.uid;
                    self.split_time_outstanding = req_id;
                    self.split_time_due = now +| 30_000_000;
                    var raw: [16]u8 = @splat(0);
                    raw[0] = 1;
                    std.mem.writeInt(u32, raw[4..8], req_id, .little);
                    std.mem.writeInt(u64, raw[8..16], self.split_generation, .little);
                    var custom: [32]u8 = undefined;
                    var writer = wire.Writer{ .out = &custom };
                    try writer.uint(1, 0x4e54_5151);
                    try writer.data(2, &raw);
                    var payload: [64]u8 = undefined;
                    return self.encodeFrame(3, try wire.request(&payload, 388, self.uid, writer.slice()));
                }
            }
            return &.{};
        }
        if (self.phase == .failed) return error.Rejected;
        if (now >= self.deadline) {
            // Old factory versions may not implement the version request. Its
            // late reply has a distinct UID and cannot complete another request.
            if (self.phase == .version) {
                self.afterVersion(now);
                if (self.phase == .done) return &.{};
            } else if (self.phase == .bt_init or self.phase == .bt_enable) {
                self.bluetooth_status = 0xffffffff;
                self.afterBluetooth(now);
                if (self.phase == .done) return &.{};
            } else if (self.phase == .scan_start or self.phase == .scan_wait or self.phase == .scan_num or self.phase == .scan_record) {
                self.scan_phase = .failed;
                self.advance(.done, now);
                return &.{};
            } else {
                self.phase = .failed;
                return error.Timeout;
            }
        }
        if (self.phase == .scan_wait) return &.{};
        if (self.phase == .link and self.connected) {
            if (self.isHostedSplit()) {
                if (self.split_ip != 0) {
                    self.advance(.done, now);
                } else {
                    self.advance(.split_address, now);
                    self.deadline = now + 30_000_000;
                    self.split_next_poll = now;
                }
            } else {
                self.advance(.lease, now);
                self.deadline = now + 45_000_000;
                self.dhcp_client = .{ .mac = self.mac_address, .xid = @as(u32, @truncate(now)) ^ 0x4e49484f };
                if (self.ipv6_enabled) self.ipv6_client = ipv6.Client.init(self.mac_address, now);
            }
        }
        if (self.phase == .split_address and now < self.split_next_poll) return &.{};
        if (self.transmitted) return &.{};
        if (self.output_len != 0) return self.output[0..self.output_len];
        if (self.phase == .handshake) {
            if (!self.capabilities_pending) return &.{};
            if (self.peer_rpc_version) |version| {
                var caps: [wire.capabilities.len + 3]u8 = undefined;
                @memcpy(caps[0..wire.capabilities.len], &wire.capabilities);
                caps[1] += 3;
                caps[wire.capabilities.len..][0..3].* = .{ 0x1a, 1, version };
                return self.encodeFrame(5, &caps);
            }
            return self.encodeFrame(5, &wire.capabilities);
        }
        if (self.phase == .link) return &.{};
        if (self.phase == .lease) {
            if (self.ipv6_client) |*client| {
                const packet = try client.tx(now);
                if (packet.len != 0) {
                    self.tx_ipv6 = true;
                    return self.encodeFrame(wire.station_interface, packet);
                }
                self.finishIfReady();
                if (self.phase == .done) return &.{};
            }
            if (!self.dhcp_client.?.due(now)) return &.{};
            var buffer: [342]u8 = undefined;
            self.tx_ipv6 = false;
            return self.encodeFrame(wire.station_interface, try self.dhcp_client.?.packet(&buffer));
        }
        var body_buffer: [320]u8 = undefined;
        var body = wire.Writer{ .out = &body_buffer };
        const id: u32 = switch (self.phase) {
            .version => 350,
            .bt_init, .bt_enable => blk: {
                try body.uint(1, 1); // Bluetooth feature
                try body.uint(2, if (self.phase == .bt_init) 1 else 3);
                break :blk 387;
            },
            .init_wifi => blk: {
                var config_buffer: [128]u8 = undefined;
                var config = wire.Writer{ .out = &config_buffer };
                const values = [_]u64{ 10, 32, 1, 0, 32, 0, 0, 1, 1, 0, 1, 0, 6, 0, 752, 32, 1, 0, 7, 0x1f2f3f4f };
                for (values, 1..) |value, field| try config.uint(@intCast(field), value);
                try body.data(1, config.slice());
                break :blk 278;
            },
            .storage => blk: {
                const use_flash = self.join == .auto_saved or self.join == .forget or self.join == .persist_network;
                try body.uint(1, if (use_flash) 0 else 1);
                break :blk 313;
            },
            .restore => 291,
            .get_config => blk: {
                try body.uint(1, 0);
                break :blk 285;
            },
            .scan_start => blk: {
                try body.uint(2, 0);
                try body.uint(3, 0);
                break :blk 286;
            },
            .scan_num => 288,
            .scan_record => 351,
            .split_address => 353,
            .mode => blk: {
                try body.uint(1, 1);
                break :blk 260;
            },
            .start => 280,
            .ps => blk: {
                try body.uint(1, 0);
                break :blk 270;
            },
            .mac => blk: {
                try body.uint(1, 0);
                break :blk 257;
            },
            .config => blk: {
                const network = switch (self.join) {
                    .network, .persist_network => |n| n,
                    else => return error.InvalidArgument,
                };
                if (network.ssid.len == 0 or network.ssid.len > 32 or network.password.len > 63) return error.InvalidArgument;
                var sta_buffer: [192]u8 = undefined;
                var sta = wire.Writer{ .out = &sta_buffer };
                try sta.data(1, network.ssid);
                try sta.data(2, network.password);
                try sta.uint(3, 1);
                var threshold_buf: [24]u8 = undefined;
                var threshold = wire.Writer{ .out = &threshold_buf };
                try threshold.uint(1, @bitCast(@as(i64, -127)));
                try threshold.uint(2, 0);
                try sta.data(9, threshold.slice());
                // Both submessages must be present even for legacy C6 handlers.
                try sta.data(10, &.{ 8, 1, 16, 0 });
                try sta.uint(14, 0x1e);
                var cfg_buffer: [224]u8 = undefined;
                var cfg = wire.Writer{ .out = &cfg_buffer };
                try cfg.data(2, sta.slice());
                try body.uint(1, 0);
                try body.data(2, cfg.slice());
                break :blk 284;
            },
            .connect => 282,
            else => return error.Malformed,
        };
        if (self.uid == std.math.maxInt(u32)) return error.Stale;
        self.uid += 1;
        self.active_id = id;
        var payload: [384]u8 = undefined;
        return self.encodeFrame(3, try wire.request(&payload, id, self.uid, body.slice()));
    }
    fn encodeFrame(self: *Client, interface: u8, payload: []const u8) Error![]const u8 {
        const result = try wire.frame(&self.output, interface, self.sequence, payload);
        self.sequence +%= 1;
        self.output_len = result.len;
        return result;
    }
    fn afterVersion(self: *Client, now: u64) void {
        // Factory 1.4.1 initializes/enables the controller during C6 boot and
        // predates FeatureControl RPC 387. Verified against its registry source
        // ee11e08c, not inferred from the advertised capability alone.
        if (self.version_known and self.version[0] == 1 and self.version[1] == 4 and self.version[2] == 1) {
            self.bluetooth_ready = self.peer_capabilities & 4 != 0;
            self.afterBluetooth(now);
            return;
        }
        if (self.peer_capabilities & 4 != 0) self.advance(.bt_init, now) else self.afterBluetooth(now);
    }
    fn afterBluetooth(self: *Client, now: u64) void {
        self.bluetooth_setup_done = true;
        self.advance(if (self.join == .disabled) .done else .init_wifi, now);
    }
    pub noinline fn sent(self: *Client, now: u64) linksection(timeSection()) void {
        @memset(self.output[0..self.output_len], 0);
        self.output_len = 0;
        if (self.phase == .handshake) {
            self.advance(.version, now);
        } else if (self.phase == .done and self.split_time_uid != 0) {
            // Waiting for CustomRpc ack (644) / result event (788).
        } else if (self.phase == .lease or (self.phase == .done and self.keep_serving and (self.dhcp_client != null or self.ipv6_client != null))) {
            if (self.tx_ipv6) self.ipv6_client.?.sent(now) else self.dhcp_client.?.sent(now);
        } else if (self.phase == .split_address) {
            self.transmitted = true;
        } else {
            self.transmitted = true;
            self.deadline = now + 5_000_000;
        }
    }
    fn maintain(self: *Client, now: u64) Error!void {
        if (self.ipv6_client) |*v6| {
            const pending = v6.output_len;
            try v6.tick(now);
            // Drop the Hosted envelope too if lifetime maintenance retired
            // its IPv6 packet while the transport had no credits.
            if (self.tx_ipv6 and pending != 0 and v6.output_len == 0) self.output_len = 0;
        }
        if (self.dhcp_client) |*v4| {
            const previous = v4.phase;
            v4.tick(now) catch |err| {
                self.dhcp_client = null;
                self.ipv6_client = null;
                self.output_len = 0;
                self.phase = .failed;
                return err;
            };
            if (previous != v4.phase and !self.tx_ipv6) self.output_len = 0;
        }
    }
    fn finishIfReady(self: *Client) void {
        const v4 = self.dhcp_client != null and self.dhcp_client.?.lease != null;
        if (self.ipv6_client) |client| {
            if (client.finished() and (v4 or client.complete())) self.phase = .done;
        } else if (v4) self.phase = .done;
    }
};
