//! Standalone Tab5 silicon probe exercising live over-the-air:
//!   1. ESP32-P4 SAR-ADC hardware RNG (`rng_noise` + `p4_entropy_clock` + `ssh_p4_sampler`)
//!      seeding a SHA-256 DRBG for BOTH P-256 device keys and TLS 1.3 ephemeral entropy
//!   2. Shared SDMMC host (`sdmmc_host.Host`) coexisting across slot 0 (microSD) and slot 1 (C6 SDIO)
//!   3. ESP32-C6 Hosted 3.0.10 Network Split DHCP/DNS + live SNTP wall clock
//!   4. RFC 1035 DNS-over-UDP (`dns_client.zig`) with ARP route (`hosted_udp_route`)
//!   5. Real TCP (`hosted_tcp_service.Service`) + Zig `std.crypto.tls.Client` TLS 1.3
//!   6. `NIHOS-SYNC-1` registration, SHA-256 manifest sync, negative host/CA, HTTP 401 revoke
//!   7. Optional 3-boot durable microSD persistence & revocation (`cfg.persist_lba != 0`)
//!
//! Never embeds or logs Wi-Fi credentials (uses C6-saved station profile only).
//! Never touches `NIHSQLD1` (`LBA 2048..10239`) or `NIHFONT1` (`LBA 16384..`).
const std = @import("std");
const timers = @import("timer_group");
const cpu_clock = @import("cpu_clock");
const sd = @import("sdio");
const sdmmc = @import("sdmmc");
const sdmmc_host = @import("sdmmc_host");
const rng_noise = @import("rng_noise");
const entropy_clock = @import("p4_entropy_clock");
const entropy_hw = @import("p4_entropy_hardware");
const sampler_mod = @import("ssh_p4_sampler");
const sync_pkg = @import("sync_pkg");
const cfg = @import("probe_config");

const pipe = sync_pkg.c6_sdio;
const hosted = sync_pkg.hosted_station;
const dns = sync_pkg.dns_client;
const sync = sync_pkg.sync_client;
const Sha256 = sync.device_key.Sha256;
const TcpService = @FieldType(hosted.tcp_owner.Owner, "service");
const ArpLease = @typeInfo(@FieldType(TcpService, "lease")).optional.child;

pub const panic = std.debug.no_panic;
pub const std_options: std.Options = .{ .page_size_min = 4096 };

extern fn nih_c6_pads_init() callconv(.c) void;
extern fn nih_c6_reset(u32) callconv(.c) void;
extern fn nih_c6_fourbit_pins() callconv(.c) void;
extern fn nih_c6_power_enable() callconv(.c) u32;
extern fn nih_sdmmc_clock_init() callconv(.c) void;
extern fn nih_sdmmc_power_off() callconv(.c) void;
extern fn nih_sdmmc_power_on() callconv(.c) void;
extern fn nih_sdmmc_fourbit_pins() callconv(.c) void;
extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;
extern fn nih_rom_cache_writeback(u32, u32, u32) callconv(.c) i32;
extern fn nih_rom_cache_invalidate(u32, u32, u32) callconv(.c) i32;

// Verified from ESP-IDF v5.4.4 hw_ver1/soc/{reg_base,lpperi_reg,hp_sys_clkrst_reg,pmu_reg}.h
const lpperi_clk_en_reg: usize = 0x50120000;
const lpperi_ck_en_lp_adc: u32 = 1 << 23;
const hp_soc_clk_ctrl2_reg: usize = 0x500e601c;
const hp_reg_adc_apb_clk_en: u32 = 1 << 5;
const hp_peri_clk_ctrl23_reg: usize = 0x500e60a0;
const hp_reg_adc_clk_en: u32 = 1 << 0;
const hp_peri_clk_ctrl24_reg: usize = 0x500e60a4;
const pmu_rf_pwc_reg: usize = 0x5011515c;
const pmu_xpd_perif_i2c: u32 = 1 << 27;

const adc_ctrl_reg: usize = 0x500de000;
const adc_ctrl2_reg: usize = 0x500de004;
const adc_int_ena_reg: usize = 0x500de050;
const adc_int_clr_reg: usize = 0x500de05c;
const adc_dma_reg: usize = 0x500de060;

const key_slot_magic = "NIHOSK1\x00";
const sync_slot_magic = "NIHOSS1\x00";
const scratch_lba_min: u32 = 12288;
const scratch_lba_max_excl: u32 = 16384;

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

fn printBytesHex(bytes: []const u8) void {
    const digits = "0123456789abcdef";
    for (bytes) |b| {
        _ = nih_rom_putc(digits[b >> 4]);
        _ = nih_rom_putc(digits[b & 15]);
    }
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

// =========================================================================
// ESP32-P4 SAR-ADC hardware RNG -> SHA-256 counter DRBG
// =========================================================================
var g_rng_access: entropy_hw.NativeAccess = .{};
var g_drbg_key: [32]u8 = @splat(0);
var g_drbg_ctr: u64 = 0;
var g_drbg_ready = false;

const BootClockAdapter = struct {
    pub fn owned(_: *@This()) bool {
        return true;
    }
    pub fn read(_: *@This(), address: usize) u32 {
        return g_rng_access.read(address);
    }
    pub fn counter(_: *@This()) ?u64 {
        return g_clock.counter();
    }
};

const ClockGuard = entropy_clock.Guard(BootClockAdapter);
const RngHw = entropy_hw.Hardware(entropy_hw.NativeAccess, ClockGuard);

const NoiseIO = struct {
    hw: *RngHw,
    pub fn owned(_: *@This()) bool {
        return true;
    }
    pub fn clockReady(self: *@This()) bool {
        return self.hw.clockReady();
    }
    pub fn read(self: *@This(), addr: usize) u32 {
        return self.hw.read(addr);
    }
    pub fn write(self: *@This(), addr: usize, value: u32) void {
        self.hw.write(addr, value);
    }
};

const SamplerIO = struct {
    hw: *RngHw,
    pub fn ready(self: *@This()) bool {
        return self.hw.clockReady();
    }
    pub fn cpuHz(self: *@This()) u32 {
        return self.hw.cpuHz();
    }
    pub fn apbHz(self: *@This()) u32 {
        return self.hw.apbHz();
    }
    pub fn cycles(self: *@This()) u32 {
        return self.hw.cycles();
    }
    pub fn nowMicros(self: *@This()) u64 {
        return self.hw.nowMicros();
    }
    pub fn readRng(self: *@This()) u32 {
        return self.hw.readRng();
    }
    pub fn lowTimerByte(self: *@This()) u8 {
        return self.hw.lowTimerByte();
    }
};

const BootReport = struct {
    status: u32,
    error_code: u32,
    source: u32,
    cpll_mhz: u32,
    after_mhz: u32,
    mem_mhz: u32,
    apb_mhz: u32,
    rom_mhz: u32,
    ctrl0: u32,
    ctrl1: u32,
    ctrl2: u32,
};

fn initHwRng(clk: cpu_clock.Result, measured_mhz: u32) !void {
    const boot_report = BootReport{
        .status = 1,
        .error_code = 0,
        .source = reg(entropy_clock.source).* & 3,
        .cpll_mhz = clk.cpll_mhz,
        .after_mhz = measured_mhz,
        .mem_mhz = clk.mem_mhz,
        .apb_mhz = clk.apb_mhz,
        .rom_mhz = clk.cpu_mhz,
        .ctrl0 = clk.ctrl0,
        .ctrl1 = clk.ctrl1,
        .ctrl2 = clk.ctrl2,
    };
    var boot_adapter: BootClockAdapter = .{};
    const receipt = entropy_clock.receiptFromBoot(boot_report, &boot_adapter) orelse return error.ClockReceiptInvalid;
    var guard = ClockGuard.init(&boot_adapter, receipt);
    if (!guard.begin()) return error.ClockGuardFailed;
    var hw = RngHw{ .access = &g_rng_access, .clock = &guard };

    const saved_lpperi = reg(lpperi_clk_en_reg).*;
    const saved_soc2 = reg(hp_soc_clk_ctrl2_reg).*;
    const saved_peri23 = reg(hp_peri_clk_ctrl23_reg).*;
    const saved_peri24 = reg(hp_peri_clk_ctrl24_reg).*;
    const saved_pmu = reg(pmu_rf_pwc_reg).*;
    defer {
        reg(lpperi_clk_en_reg).* = saved_lpperi;
        reg(hp_soc_clk_ctrl2_reg).* = saved_soc2;
        reg(hp_peri_clk_ctrl23_reg).* = saved_peri23;
        reg(hp_peri_clk_ctrl24_reg).* = saved_peri24;
        reg(pmu_rf_pwc_reg).* = saved_pmu;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    }

    reg(lpperi_clk_en_reg).* = saved_lpperi | lpperi_ck_en_lp_adc;
    reg(hp_soc_clk_ctrl2_reg).* = saved_soc2 | hp_reg_adc_apb_clk_en;
    reg(hp_peri_clk_ctrl23_reg).* = saved_peri23 | hp_reg_adc_clk_en;
    reg(pmu_rf_pwc_reg).* = saved_pmu | pmu_xpd_perif_i2c;
    if ((reg(hp_peri_clk_ctrl24_reg).* & 0xff) == 0) {
        reg(hp_peri_clk_ctrl24_reg).* = (saved_peri24 & ~@as(u32, 0xff)) | 4;
    }
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });

    // Ordered quiesce of bootloader_random_enable() state before fail-closed rng_adc.
    reg(adc_ctrl2_reg).* &= ~@as(u32, 1 << 24);
    reg(adc_ctrl_reg).* &= ~@as(u32, 0x1e);
    reg(adc_int_ena_reg).* &= ~@as(u32, 0xfc00_0000);
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    delayUs(500);
    reg(adc_dma_reg).* |= (1 << 30);
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    reg(adc_dma_reg).* &= ~@as(u32, 1 << 30);
    reg(adc_int_clr_reg).* = 0xfc00_0000;
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });

    var noise: rng_noise.Noise = .{};
    var nio: NoiseIO = .{ .hw = &hw };
    try noise.begin(&nio, nowUs(), 50_000, 5_000);
    defer noise.stop(&nio);
    while (true) {
        const st = noise.poll(&nio, nowUs());
        if (st == .ready) break;
        if (st != .pending) return error.NoiseSetupFailed;
    }

    var sampler: sampler_mod.Sampler = .{};
    var sio: SamplerIO = .{ .hw = &hw };
    try sampler.begin(&sio, 360);
    defer sampler.clear();

    var raw_entropy: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &raw_entropy);
    var collected: usize = 0;
    var rct_run: u32 = 1;
    var prev_b: u8 = 0;
    var rct_max: u32 = 1;
    while (collected < raw_entropy.len) {
        if (try sampler.sample(&sio)) |byte| {
            raw_entropy[collected] = byte;
            if (collected > 0) {
                if (byte == prev_b) {
                    rct_run += 1;
                    if (rct_run > rct_max) rct_max = rct_run;
                } else rct_run = 1;
            }
            prev_b = byte;
            collected += 1;
        }
    }
    if (rct_max >= 6) return error.RngHealthFailed;

    var seed_hash: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed_hash);
    var h = Sha256.init(.{});
    h.update("NIHOS-LIVE-NET-DRBG-V1\n");
    h.update(&raw_entropy);
    h.final(&seed_hash);
    g_drbg_key = seed_hash;
    g_drbg_ctr = 1;
    g_drbg_ready = true;

    // Public non-secret commitment (double-hashed) to prove cross-boot freshness.
    var commit: [32]u8 = undefined;
    var ch = Sha256.init(.{});
    ch.update("NIHOS-RNG-COMMIT\n");
    ch.update(&raw_entropy);
    ch.final(&commit);
    print("NIHOS_HW_RNG ok=1 bytes=64 sha256=");
    printBytesHex(commit[0..8]);
    print("\n");
}

fn hwRandomBytes(out: []u8) !void {
    if (!g_drbg_ready) return error.RngNotReady;
    var off: usize = 0;
    var block: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &block);
    while (off < out.len) {
        var ctr_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &ctr_bytes, g_drbg_ctr, .little);
        g_drbg_ctr +%= 1;
        var h = Sha256.init(.{});
        h.update(&g_drbg_key);
        h.update(&ctr_bytes);
        h.final(&block);
        const take = @min(out.len - off, block.len);
        @memcpy(out[off..][0..take], block[0..take]);
        off += take;
    }
}

// =========================================================================
// Shared SDMMC Host (slot 0 = microSD, slot 1 = C6 SDIO)
// =========================================================================
var dma_data: [512]u8 align(64) = @splat(0);
var dma_descriptor: [16]u32 align(64) = @splat(0);
var sd_dma_data: [512]u8 align(64) = @splat(0);
var sd_dma_desc: [16]u32 align(64) = @splat(0);

fn releaseC6Dma() bool {
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
        nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
    dma_descriptor = @splat(0);
    if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    return true;
}

fn releaseCardDma() bool {
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_data), 512) != 0 or
        nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0) return false;
    sd_dma_desc = @splat(0);
    if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0) return false;
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    return true;
}

const SharedHostIO = struct {
    pub fn read(_: @This(), register: usize) u32 {
        return @as(*volatile u32, @ptrFromInt(sd.base + register)).*;
    }
    pub fn write(_: @This(), register: usize, value: u32) void {
        @as(*volatile u32, @ptrFromInt(sd.base + register)).* = value;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    }
    fn clear(self: @This(), register: usize, mask: u32) bool {
        const started = nowUs();
        for (0..200_000) |_| {
            if (self.read(register) & mask == 0) return true;
            if (nowUs() -| started >= 20_000) return false;
        }
        return false;
    }
    pub fn idle(self: @This()) bool {
        return self.read(0x2c) & (1 << 31) == 0 and self.read(0x48) & (1 << 9) == 0 and
            self.read(0) & ((1 << 25) | (1 << 5) | (1 << 4) | 7) == 0 and
            self.read(0x80) == 0 and self.read(0x8c) & (15 << 13) == 0 and self.read(0x88) == 0;
    }
    pub fn reset(self: @This()) bool {
        nih_sdmmc_clock_init();
        self.write(0, 7);
        if (!self.clear(0, 7)) return false;
        self.write(0, 0);
        self.write(0x24, 0);
        self.write(0x90, 0);
        self.write(0x80, 0);
        self.write(0x88, 0);
        self.write(0x44, 0xffffffff);
        self.write(0x8c, 0xffffffff);
        return self.idle();
    }
    pub fn fence(self: @This(), slot: sdmmc_host.Slot) bool {
        self.write(0x24, 0);
        self.write(0x90, 0);
        self.write(0x80, 0);
        self.write(0, (self.read(0) & ~@as(u32, (1 << 25) | (1 << 5) | (1 << 4))) | 4);
        if (!self.clear(0, 4) or !self.clear(0x8c, 15 << 13) or !self.clear(0x48, 1 << 9) or
            !self.clear(0x2c, 1 << 31)) return false;
        self.write(0x88, 0);
        if (self.read(0x88) != 0) return false;
        const ok = switch (slot) {
            .card => releaseCardDma(),
            .c6 => releaseC6Dma(),
        };
        if (!ok) return false;
        self.write(0x44, 0xffffffff);
        self.write(0x8c, 0xffffffff);
        return self.idle();
    }
};

var g_sd_host = sdmmc_host.Host(SharedHostIO){ .io = .{} };

const ShortBus = struct {
    pub const shared_host = true;
    lease: ?sdmmc_host.Lease = null,

    pub fn ownsSlot(self: ShortBus, slot_num: u32) bool {
        const l = self.lease orelse return false;
        return slot_num == 1 and l.slot == .c6 and g_sd_host.owns(l);
    }
    pub fn read(self: ShortBus, offset: usize) u32 {
        const l = self.lease orelse return 0xffffffff;
        return g_sd_host.read(l, offset);
    }
    pub fn write(self: ShortBus, offset: usize, value: u32) void {
        const l = self.lease orelse return;
        g_sd_host.write(l, offset, value);
    }
    pub fn delay(_: ShortBus, microseconds: u32) void {
        delayUs(microseconds);
    }
    pub fn fourBitPins(_: ShortBus) void {
        nih_c6_fourbit_pins();
    }
    pub fn prepareDma(self: ShortBus, writing: bool, source: []const u8, length: usize) ?u32 {
        if (!self.ownsSlot(1) or length == 0 or length > 512 or length % 4 != 0) return null;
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
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        return @intFromPtr(&dma_descriptor);
    }
    pub fn finishDma(self: ShortBus, writing: bool, destination: []u8) bool {
        if (!self.ownsSlot(1)) return false;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        if (@as(*volatile u32, &dma_descriptor[0]).* & ((1 << 31) | (1 << 30)) != 0) return false;
        if (!writing) {
            if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0) return false;
            for (destination, 0..) |*byte, i| byte.* = @as(*volatile u8, &dma_data[i]).*;
        }
        return true;
    }
    pub fn releaseDma(_: ShortBus) bool {
        return releaseC6Dma();
    }
};

const CardBus = struct {
    pub const shared_host = true;
    pub const experimental_sd_write = true;
    lease: ?sdmmc_host.Lease = null,

    pub fn ownsSlot(self: CardBus, slot_num: u32) bool {
        const l = self.lease orelse return false;
        return slot_num == 0 and l.slot == .card and g_sd_host.owns(l);
    }
    pub fn read(self: CardBus, offset: usize) u32 {
        const l = self.lease orelse return 0xffffffff;
        return g_sd_host.read(l, offset);
    }
    pub fn write(self: CardBus, offset: usize, value: u32) void {
        const l = self.lease orelse return;
        g_sd_host.write(l, offset, value);
    }
    pub fn delay(_: CardBus, microseconds: u32) void {
        delayUs(microseconds);
    }
    pub fn fourBitPins(_: CardBus) void {
        nih_sdmmc_fourbit_pins();
    }
    pub fn prepareDma(self: CardBus, length: u32) ?u32 {
        if (!self.ownsSlot(0) or (length != 8 and length != 512)) return null;
        sd_dma_desc = @splat(0);
        sd_dma_desc[0] = (1 << 31) | (1 << 4) | (1 << 3) | (1 << 2);
        sd_dma_desc[1] = length;
        sd_dma_desc[2] = @intFromPtr(&sd_dma_data);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&sd_dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_data), 512) != 0 or
            nih_rom_cache_writeback(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0) return null;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        return @intFromPtr(&sd_dma_desc);
    }
    pub fn prepareWriteDma(self: CardBus, source: *const [512]u8) ?u32 {
        if (!self.ownsSlot(0)) return null;
        @memcpy(&sd_dma_data, source);
        sd_dma_desc = @splat(0);
        sd_dma_desc[0] = (1 << 31) | (1 << 4) | (1 << 3) | (1 << 2);
        sd_dma_desc[1] = 512;
        sd_dma_desc[2] = @intFromPtr(&sd_dma_data);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&sd_dma_data), 512) != 0 or
            nih_rom_cache_writeback(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0) return null;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        return @intFromPtr(&sd_dma_desc);
    }
    pub fn finishDma(self: CardBus, destination: *[512]u8, length: u32) bool {
        if (!self.ownsSlot(0) or (length != 8 and length != 512)) return false;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0 or
            @as(*volatile u32, &sd_dma_desc[0]).* & ((1 << 31) | (1 << 30)) != 0) return false;
        for (destination[0..length], 0..) |*byte, i| byte.* = @as(*volatile u8, &sd_dma_data[i]).*;
        return true;
    }
    pub fn finishWriteDma(self: CardBus) bool {
        if (!self.ownsSlot(0)) return false;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&sd_dma_desc), 64) != 0) return false;
        return @as(*volatile u32, &sd_dma_desc[0]).* & ((1 << 31) | (1 << 30)) == 0;
    }
    pub fn releaseDma(_: CardBus) bool {
        return releaseCardDma();
    }
};

// Large protocol state and TLS buffers live strictly in .bss (never on stack).
var host: sd.Controller(ShortBus) = .{ .io = .{} };
var card: sdmmc.Controller(CardBus) = .{ .io = .{} };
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
var sd_sector_buf: [512]u8 = @splat(0);
var sync_client: sync.Client = .{};
var kv_store: MemKv = .{};
var sd_kv: SdKv = .{};
var c6_ready = false;

fn acquireC6() !sdmmc_host.Lease {
    const l = try g_sd_host.acquire(.c6);
    host.io.lease = l;
    return l;
}

fn releaseC6(l: sdmmc_host.Lease) void {
    host.io.lease = null;
    g_sd_host.release(l) catch |err| {
        print("NIHOS_SDHOST_REL_FAIL slot=c6 err=");
        print(@errorName(err));
        print("\n");
    };
}

fn acquireCard() !sdmmc_host.Lease {
    const l = try g_sd_host.acquire(.card);
    card.io.lease = l;
    return l;
}

fn releaseCard(l: sdmmc_host.Lease) void {
    card.io.lease = null;
    g_sd_host.release(l) catch |err| {
        print("NIHOS_SDHOST_REL_FAIL slot=card err=");
        print(@errorName(err));
        print("\n");
    };
}

fn c6Receive(dst: []u8) !usize {
    const l = try acquireC6();
    defer releaseC6(l);
    return try hosted_stream.receive(dst);
}

fn c6Send(src: []const u8) !usize {
    const l = try acquireC6();
    defer releaseC6(l);
    return try hosted_stream.send(src);
}

fn cardRead(lba: u32, dst: *[512]u8) !void {
    const l = try acquireCard();
    defer releaseCard(l);
    try card.readSector(lba, dst);
}

fn cardWriteVerified(lba: u32, src: *const [512]u8) !void {
    {
        const l = try acquireCard();
        defer releaseCard(l);
        try card.writeSectorControlled(lba, src, sdmmc.Proceed{});
    }
    var check: [512]u8 = undefined;
    try cardRead(lba, &check);
    if (!std.mem.eql(u8, &check, src)) return error.SdVerifyMismatch;
}

fn initCardSafe(base_lba: u32) !void {
    if (base_lba < scratch_lba_min or base_lba > scratch_lba_max_excl - 4) return error.UnsafePersistLba;
    nih_sdmmc_power_off();
    delayUs(1000);
    nih_sdmmc_power_on();
    delayUs(5000);
    {
        const l = try acquireCard();
        defer releaseCard(l);
        try card.prepareShared();
        try card.identify();
    }
    if (card.sectors <= base_lba + 4) return error.CardTooSmall;
    var mbr: [512]u8 = undefined;
    try cardRead(0, &mbr);
    if (mbr[510] != 0x55 or mbr[511] != 0xaa) return error.InvalidMbr;
    for (0..4) |slot_i| {
        const entry = mbr[446 + slot_i * 16 ..][0..16];
        const first = std.mem.readInt(u32, entry[8..12], .little);
        const count = std.mem.readInt(u32, entry[12..16], .little);
        if (count == 0) continue;
        const end = std.math.add(u32, first, count) catch return error.InvalidMbr;
        if (first < base_lba + 4 and end > base_lba) return error.PersistOverlapsPartition;
    }
    print("NIHOS_SD_INIT ok=1 sectors=");
    printDec(card.sectors);
    print(" persist_lba=");
    printDec(base_lba);
    print("\n");
}

const SdKv = struct {
    base_lba: u32 = 0,

    fn slotInfo(self: *const SdKv, path: []const u8) !struct { lba: u32, magic: *const [8]u8 } {
        if (std.mem.eql(u8, path, sync.device_key.default_store_name)) {
            return .{ .lba = self.base_lba, .magic = key_slot_magic };
        } else if (std.mem.eql(u8, path, sync.default_store_name)) {
            return .{ .lba = self.base_lba + 1, .magic = sync_slot_magic };
        }
        return error.StorageFailed;
    }

    pub fn save(self: *SdKv, path: []const u8, bytes: []const u8) !void {
        const info = try self.slotInfo(path);
        if (bytes.len == 0 or bytes.len > 512 - 14) return error.StorageFull;
        @memset(&sd_sector_buf, 0);
        @memcpy(sd_sector_buf[0..8], info.magic);
        std.mem.writeInt(u16, sd_sector_buf[8..10], @intCast(bytes.len), .little);
        std.mem.writeInt(u32, sd_sector_buf[10..14], sdmmc.crc32(bytes), .little);
        @memcpy(sd_sector_buf[14..][0..bytes.len], bytes);
        try cardWriteVerified(info.lba, &sd_sector_buf);
    }

    pub fn load(self: *SdKv, path: []const u8, out: []u8) ![]const u8 {
        const info = try self.slotInfo(path);
        try cardRead(info.lba, &sd_sector_buf);
        if (std.mem.allEqual(u8, &sd_sector_buf, 0)) return error.StorageNotFound;
        if (!std.mem.eql(u8, sd_sector_buf[0..8], info.magic)) return error.StorageNotFound;
        const len = std.mem.readInt(u16, sd_sector_buf[8..10], .little);
        const crc = std.mem.readInt(u32, sd_sector_buf[10..14], .little);
        if (len == 0 or len > 512 - 14 or len > out.len) return error.StorageCorrupt;
        const payload = sd_sector_buf[14..][0..len];
        if (sdmmc.crc32(payload) != crc) return error.StorageCorrupt;
        @memcpy(out[0..len], payload);
        return out[0..len];
    }

    pub fn remove(self: *SdKv, path: []const u8) !void {
        const info = try self.slotInfo(path);
        @memset(&sd_sector_buf, 0);
        try cardWriteVerified(info.lba, &sd_sector_buf);
    }
};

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

fn printHostedTimeState(tag: []const u8, snaps: u32, rx_frames: u32) void {
    print("NIHOS_SNTP_DIAG tag=");
    print(tag);
    print(" phase=");
    print(@tagName(hosted_time.phase));
    print(" ack=");
    printDec(@intFromBool(hosted_time.acknowledged));
    print(" got=");
    printDec(@intFromBool(hosted_time.got_result));
    print(" rpc_id=");
    printDec(hosted_time.last_rpc_id);
    print(" rpc_kind=");
    printDec(hosted_time.last_rpc_kind);
    print(" snaps=");
    printDec(snaps);
    print(" rx=");
    printDec(rx_frames);
    if (hosted_time.sample) |s| {
        print(" sec=");
        printDec(s.seconds);
        print(" age=");
        printDec(s.age_seconds);
    } else {
        print(" sec=none");
    }
    print("\n");
}

fn initC6AndSyncTime() !i64 {
    print("NIHOS_NET_STAGE bringup\n");
    nih_c6_pads_init();
    if (nih_c6_power_enable() != 1) return error.PowerEnable;
    delayUs(20_000);
    nih_c6_reset(1);
    delayUs(2_000_000);
    if (clock_failed) return error.Clock;

    {
        const l = try acquireC6();
        defer releaseC6(l);
        try host.prepareShared();
        try host.identify();
        try host.enableFunction();
        try host.writeDoorbell(1, 0x8c, 1);
    }

    const started = nowUs();
    const overall_deadline = started + 90_000_000;
    try hosted_time.begin(.saved, 1, started, overall_deadline);
    var next_query_at: u64 = started;
    var next_diag_at: u64 = started + 10_000_000;
    var printed_addr = false;
    var snaps: u32 = 0;
    var rx_frames: u32 = 0;
    while (true) {
        const count = try c6Receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            rx_frames +|= 1;
            try hosted_time.receive(frame, nowUs());
        };
        const now = nowUs();
        if (clock_failed or now < started) return error.Clock;
        if (now >= overall_deadline) {
            printHostedTimeState("timeout", snaps, rx_frames);
            if (hosted_time.addresses.address != null and hosted_time.sample == null) {
                return error.SntpTimeout;
            }
            return error.WifiTimeout;
        }
        if (now >= next_diag_at) {
            printHostedTimeState("wait", snaps, rx_frames);
            next_diag_at = now + 10_000_000;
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
                    c6_ready = true;
                    return @intCast(sample.seconds);
                }
            }
            snaps +|= 1;
            if (snaps <= 3 or snaps % 10 == 0) {
                printHostedTimeState("retry", snaps, rx_frames);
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
            const sent = try c6Send(bytes);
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
        const count = try c6Receive(&sdio_rx);
        for (sdio_rx[0..count]) |byte| if (try hosted_decoder.push(byte)) |frame| {
            if (frame.interface == hosted.wire.station_interface) {
                _ = try dns_route.receive(&hosted_time.addresses, nowUs(), frame);
            } else if (frame.interface >> 4 == 0) {
                try hosted_time.receive(frame, nowUs());
            }
        };
        if (try dns_route.poll(&hosted_time.addresses, nowUs(), hosted_time.station.sequence)) |arp_frame| {
            const sent = try c6Send(arp_frame);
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
        const sent = try c6Send(q_frame);
        if (sent == q_frame.len) break;
        if (sent != 0) return error.PartialSend;
        if (nowUs() >= deadline) return error.DnsSendTimeout;
        delayUs(100);
    }

    while (true) {
        const now = nowUs();
        if (now >= deadline) return error.DnsReplyTimeout;
        const count = try c6Receive(&sdio_rx);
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
            const sent = try c6Send(pkt.bytes);
            if (sent == pkt.bytes.len) {
                if (pkt.newly_staged) hosted_time.station.sequence +%= 1;
                try tcp_service.sent(self.handle, sent, nowUs() / 1000);
            } else if (sent != 0) {
                return error.PartialSend;
            }
        }
        try self.drainQueuedRx();
        const count = try c6Receive(&sdio_rx);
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
    var isn_buf: [4]u8 = undefined;
    try hwRandomBytes(&isn_buf);
    const isn = std.mem.readInt(u32, &isn_buf, .little) ^ (tag *% 0x1111);
    var conn = try TcpConn.open(remote_ip, remote_port, local_port, isn, 25_000_000);
    defer conn.close();

    var fba = std.heap.FixedBufferAllocator.init(&cert_fba_buf);
    var bundle = try buildBundle(ca_der, now_sec, &fba);
    var lock: std.Io.RwLock = .init;
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &entropy);
    try hwRandomBytes(&entropy);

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

fn runNegativeTlsCases(now_sec: i64) !void {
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
    delayUs(500_000);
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
}

fn runAll() !void {
    const start_mhz = measureCpuMhz();
    const clk = try cpu_clock.initialize(ClockIO{}, 100_000);
    const after_mhz = measureCpuMhz();
    print("NIHOS_LIVE_NET_CLOCK before_mhz=");
    printDec(start_mhz);
    print(" after_mhz=");
    printDec(after_mhz);
    print(" scaled=1\n");

    try initHwRng(clk, after_mhz);
    try g_sd_host.initialize();

    if (cfg.persist_lba != 0) {
        try initCardSafe(cfg.persist_lba);
        sd_kv = .{ .base_lba = cfg.persist_lba };
        try sync_client.initInPlace(cfg.server_host);
        defer sync_client.wipe();
        try sync_client.bootFromStorage(&sd_kv, sync.device_key.default_store_name, sync.default_store_name);

        if (sync_client.phase == .revoked) {
            // Stage 3: revocation and key wipe survived hard reset!
            var tmp: [512]u8 = undefined;
            if (sd_kv.load(sync.device_key.default_store_name, &tmp)) |_| {
                return error.KeyStillPresentAfterRevoke;
            } else |err| {
                if (err != error.StorageNotFound) return err;
            }
            const dummy_clock = sync.tls_trust.TrustedClock{ .unix_sec = sync.tls_trust.min_plausible_epoch, .source = .sntp, .valid = true };
            if (sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", dummy_clock, @splat('9'), null)) |_| {
                return error.RevokedClientSigned;
            } else |err| {
                if (err != error.DeviceRevoked) return err;
            }
            // Cleanly zero both scratch sectors so no test artifacts remain on microSD.
            try sd_kv.remove(sync.device_key.default_store_name);
            try sd_kv.remove(sync.default_store_name);
            print("NIHOS_PERSIST_BOOT stage=3 key_absent=1 phase=revoked cleaned=1\n");
            return;
        }
        if (sync_client.phase != .need_key and sync_client.phase != .ready) {
            // Prior interrupted run left a partial key (e.g. need_registration); clean scratch slots cleanly.
            try sd_kv.remove(sync.device_key.default_store_name);
            try sd_kv.remove(sync.default_store_name);
            print("NIHOS_PERSIST_RESET cleaned=1 phase=");
            print(@tagName(sync_client.phase));
            print("\n");
            return;
        }
        if (sync_client.phase == .ready and (!sync_client.has_key or sync_client.checkpoint.sync_generation != 1)) {
            // Prior interrupted run left a stale checkpoint (> gen 1); wipe scratch slots cleanly.
            try sd_kv.remove(sync.device_key.default_store_name);
            try sd_kv.remove(sync.default_store_name);
            print("NIHOS_PERSIST_RESET cleaned=1 phase=stale_ready\n");
            return;
        }

        const now_sec = try initC6AndSyncTime();
        print("NIHOS_NET_READY sntp_sec=");
        printDec(@intCast(now_sec));
        print("\n");
        const clock = sync.tls_trust.TrustedClock{ .unix_sec = now_sec, .source = .sntp, .valid = true };
        sync_client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = @intCast(now_sec + 86400) };

        const expected_body = "{\"books\":[{\"id\":\"kusamakura\"}]}";
        var expected_sha: [32]u8 = undefined;
        Sha256.hash(expected_body, &expected_sha, .{});

        if (sync_client.phase == .need_key) {
            // Stage 1: live DNS + HW RNG P-256 key + persist to microSD while Wi-Fi active + register + sync gen=1.
            _ = try runLiveDns("one.one.one.one");
            var key_seed: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &key_seed);
            try hwRandomBytes(&key_seed);
            try sync_client.provisionKey(&key_seed, 1, &sd_kv, sync.device_key.default_store_name);

            const t0 = nowUs();
            const pub_hex = std.fmt.bytesToHex(sync_client.key.public_sec1, .lower);
            var body_buf: [256]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf, "{{\"pub\":\"{s}\"}}", .{pub_hex});
            var nonce1: [16]u8 = undefined;
            try hwRandomBytes(&nonce1);
            var noise1: [32]u8 = undefined;
            try hwRandomBytes(&noise1);
            const req1 = try sync_client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", body, clock, std.fmt.bytesToHex(nonce1, .lower), noise1);
            const resp1 = try tlsRequest(cfg.server_ip, cfg.server_port, 54001, cfg.server_host, cfg.ca_der, now_sec, req1, &resp_buf, 1);
            try sync_client.applyRegistrationResponse(resp1, @intCast(now_sec), &sd_kv, sync.device_key.default_store_name, sync.default_store_name);
            if (sync_client.phase != .ready) return error.RegistrationFailed;
            print("NIHOS_TLS_CASE name=register ok=1 tls=1.3 ms=");
            printDec((nowUs() - t0) / 1000);
            print("\n");

            const t1 = nowUs();
            var nonce2: [16]u8 = undefined;
            try hwRandomBytes(&nonce2);
            var noise2: [32]u8 = undefined;
            try hwRandomBytes(&noise2);
            const req2 = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, std.fmt.bytesToHex(nonce2, .lower), noise2);
            const resp2 = try tlsRequest(cfg.server_ip, cfg.server_port, 54002, cfg.server_host, cfg.ca_der, now_sec, req2, &resp_buf, 2);
            const updated = try sync_client.applyManifestSync(resp2, &expected_sha, "\"m1\"", 1, @intCast(now_sec), &sd_kv, sync.device_key.default_store_name, sync.default_store_name);
            if (!updated or sync_client.checkpoint.sync_generation != 1) return error.ManifestSyncFailed;
            print("NIHOS_TLS_CASE name=manifest ok=1 tls=1.3 ms=");
            printDec((nowUs() - t1) / 1000);
            print("\n");

            const kid = sync_client.key.keyIdHex();
            print("NIHOS_PERSIST_BOOT stage=1 key_id=");
            print(&kid);
            print(" gen=1 saved=1\n");
            return;
        }

        if (sync_client.phase == .ready) {
            if (!sync_client.has_key or sync_client.checkpoint.sync_generation != 1) {
                // Prior interrupted run left a stale checkpoint (> gen 1); wipe scratch slots cleanly.
                try sd_kv.remove(sync.device_key.default_store_name);
                try sd_kv.remove(sync.default_store_name);
                print("NIHOS_PERSIST_RESET cleaned=1\n");
                return;
            }
            // Stage 2: authenticate with RELOADED persisted key (no re-register), gen 1->2, negative TLS, revoke 401.
            const kid = sync_client.key.keyIdHex();

            const t1 = nowUs();
            var nonce2: [16]u8 = undefined;
            try hwRandomBytes(&nonce2);
            var noise2: [32]u8 = undefined;
            try hwRandomBytes(&noise2);
            const req2 = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, std.fmt.bytesToHex(nonce2, .lower), noise2);
            const resp2 = try tlsRequest(cfg.server_ip, cfg.server_port, 54012, cfg.server_host, cfg.ca_der, now_sec, req2, &resp_buf, 12);
            const updated = try sync_client.applyManifestSync(resp2, &expected_sha, "\"m2\"", 2, @intCast(now_sec), &sd_kv, sync.device_key.default_store_name, sync.default_store_name);
            if (!updated or sync_client.checkpoint.sync_generation != 2) return error.ManifestSyncFailed;
            print("NIHOS_TLS_CASE name=manifest_reloaded ok=1 tls=1.3 ms=");
            printDec((nowUs() - t1) / 1000);
            print("\n");

            try runNegativeTlsCases(now_sec);

            var nonce3: [16]u8 = undefined;
            try hwRandomBytes(&nonce3);
            var noise3: [32]u8 = undefined;
            try hwRandomBytes(&noise3);
            const req3 = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/revoked", null, "", clock, std.fmt.bytesToHex(nonce3, .lower), noise3);
            const resp3 = try tlsRequest(cfg.server_ip, cfg.server_port, 54015, cfg.server_host, cfg.ca_der, now_sec, req3, &resp_buf, 15);
            var dummy_sha: [32]u8 = @splat(0);
            if (sync_client.applyManifestSync(resp3, &dummy_sha, "\"m3\"", 3, @intCast(now_sec), &sd_kv, sync.device_key.default_store_name, sync.default_store_name)) |_| {
                return error.RevocationIgnored;
            } else |err| {
                if (err != error.DeviceRevoked or sync_client.phase != .revoked) return err;
            }
            var check_key: [512]u8 = undefined;
            if (sd_kv.load(sync.device_key.default_store_name, &check_key)) |_| {
                return error.KeyNotWipedOnSd;
            } else |err| {
                if (err != error.StorageNotFound) return err;
            }
            print("NIHOS_TLS_CASE name=revoke_401 ok=1\n");
            print("NIHOS_PERSIST_BOOT stage=2 key_id=");
            print(&kid);
            print(" reloaded=1 gen=2 revoked=1 key_wiped=1\n");
            return;
        }
        return error.UnexpectedPersistPhase;
    }

    // Legacy single-boot in-memory mode (now using real hardware SAR-ADC RNG).
    const now_sec = try initC6AndSyncTime();
    print("NIHOS_NET_READY sntp_sec=");
    printDec(@intCast(now_sec));
    print("\n");
    _ = try runLiveDns("one.one.one.one");

    const clock = sync.tls_trust.TrustedClock{ .unix_sec = now_sec, .source = .sntp, .valid = true };
    kv_store = .{};
    try sync_client.initInPlace(cfg.server_host);
    defer sync_client.wipe();
    try sync_client.bootFromStorage(&kv_store, sync.device_key.default_store_name, sync.default_store_name);
    var seed: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    try hwRandomBytes(&seed);
    try sync_client.provisionKey(&seed, 1, &kv_store, sync.device_key.default_store_name);
    sync_client.active_peer = .{ .leaf_sha256 = @splat(1), .anchor_sha256 = @splat(2), .chain_depth = 2, .not_after = @intCast(now_sec + 86400) };

    {
        const t0 = nowUs();
        const pub_hex = std.fmt.bytesToHex(sync_client.key.public_sec1, .lower);
        var body_buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"pub\":\"{s}\"}}", .{pub_hex});
        var nonce1: [16]u8 = undefined;
        try hwRandomBytes(&nonce1);
        var noise1: [32]u8 = undefined;
        try hwRandomBytes(&noise1);
        const req = try sync_client.buildSignedRequest(&req_buf, "POST", "/v1/devices/register", "application/json", body, clock, std.fmt.bytesToHex(nonce1, .lower), noise1);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54001, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 1);
        try sync_client.applyRegistrationResponse(resp, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name);
        if (sync_client.phase != .ready) return error.RegistrationFailed;
        print("NIHOS_TLS_CASE name=register ok=1 tls=1.3 ms=");
        printDec((nowUs() - t0) / 1000);
        print("\n");
    }
    {
        const t0 = nowUs();
        var nonce2: [16]u8 = undefined;
        try hwRandomBytes(&nonce2);
        var noise2: [32]u8 = undefined;
        try hwRandomBytes(&noise2);
        const req = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/manifest", null, "", clock, std.fmt.bytesToHex(nonce2, .lower), noise2);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54002, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 2);
        const expected_body = "{\"books\":[{\"id\":\"kusamakura\"}]}";
        var expected_sha: [32]u8 = undefined;
        Sha256.hash(expected_body, &expected_sha, .{});
        const updated = try sync_client.applyManifestSync(resp, &expected_sha, "\"m1\"", 1, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name);
        if (!updated or sync_client.checkpoint.sync_generation != 1) return error.ManifestSyncFailed;
        print("NIHOS_TLS_CASE name=manifest ok=1 tls=1.3 ms=");
        printDec((nowUs() - t0) / 1000);
        print("\n");
    }
    try runNegativeTlsCases(now_sec);
    {
        var nonce3: [16]u8 = undefined;
        try hwRandomBytes(&nonce3);
        var noise3: [32]u8 = undefined;
        try hwRandomBytes(&noise3);
        const req = try sync_client.buildSignedRequest(&req_buf, "GET", "/v1/bookshelf/revoked", null, "", clock, std.fmt.bytesToHex(nonce3, .lower), noise3);
        const resp = try tlsRequest(cfg.server_ip, cfg.server_port, 54005, cfg.server_host, cfg.ca_der, now_sec, req, &resp_buf, 5);
        var dummy_sha: [32]u8 = @splat(0);
        if (sync_client.applyManifestSync(resp, &dummy_sha, "\"m2\"", 2, @intCast(now_sec), &kv_store, sync.device_key.default_store_name, sync.default_store_name)) |_| {
            return error.RevocationIgnored;
        } else |err| {
            if (err != error.DeviceRevoked or sync_client.phase != .revoked or kv_store.has_key) return err;
            print("NIHOS_TLS_CASE name=revoke_401 ok=1\n");
        }
    }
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
