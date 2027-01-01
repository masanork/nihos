//! Standalone Tab5 silicon probe qualifying ESP32-P4 SAR-ADC hardware RNG
//! entropy using the actual repo modules (`rng_noise`, `p4_entropy_clock`,
//! `p4_entropy_hardware`, `ssh_p4_sampler`, `device_key`).
const std = @import("std");
const timers = @import("timer_group");
const cpu_clock = @import("cpu_clock");
const rng_noise = @import("rng_noise");
const entropy_clock = @import("p4_entropy_clock");
const entropy_hw = @import("p4_entropy_hardware");
const sampler_mod = @import("ssh_p4_sampler");
const device_key = @import("device_key");

pub const panic = std.debug.no_panic;

extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;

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
const adc_pattern_reg: usize = 0x500de018;
const adc_int_ena_reg: usize = 0x500de050;
const adc_int_raw_reg: usize = 0x500de054;
const adc_int_clr_reg: usize = 0x500de05c;
const adc_dma_reg: usize = 0x500de060;
const rtcadc_mux_reg: usize = 0x50127010;

const total_samples: usize = 8192;
const dump_bytes: usize = 2048;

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

fn halt() noreturn {
    while (true) asm volatile ("wfi");
}

export fn nih_rng_exception(cause: u32, pc: u32, value: u32) callconv(.c) noreturn {
    print("NIHOS_RNG_TRAP cause=");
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
var g_access: entropy_hw.NativeAccess = .{};
var g_dump: [dump_bytes]u8 = @splat(0);
var g_hist: [256]u32 = @splat(0);

const BootClockAdapter = struct {
    pub fn owned(_: *@This()) bool {
        return true;
    }
    pub fn read(_: *@This(), address: usize) u32 {
        return g_access.read(address);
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

fn nowUs() u64 {
    return g_clock.counter() orelse 0;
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

fn runQualification() !void {
    const before_mhz = measureCpuMhz();
    const clk = try cpu_clock.initialize(ClockIO{}, 100_000);
    const after_mhz = measureCpuMhz();
    print("NIHOS_RNG_CLOCK before_mhz=");
    printDec(before_mhz);
    print(" after_mhz=");
    printDec(after_mhz);
    print(" mem_mhz=");
    printDec(clk.mem_mhz);
    print(" apb_mhz=");
    printDec(clk.apb_mhz);
    print("\n");

    const boot_report = BootReport{
        .status = 1,
        .error_code = 0,
        .source = reg(entropy_clock.source).* & 3,
        .cpll_mhz = clk.cpll_mhz,
        .after_mhz = after_mhz,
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
    var hw = RngHw{ .access = &g_access, .clock = &guard };

    // Save initial ADC/clock/PMU state before enabling SAR-ADC noise source.
    const saved_lpperi = reg(lpperi_clk_en_reg).*;
    const saved_soc2 = reg(hp_soc_clk_ctrl2_reg).*;
    const saved_peri23 = reg(hp_peri_clk_ctrl23_reg).*;
    const saved_peri24 = reg(hp_peri_clk_ctrl24_reg).*;
    const saved_pmu = reg(pmu_rf_pwc_reg).*;

    reg(lpperi_clk_en_reg).* = saved_lpperi | lpperi_ck_en_lp_adc;
    reg(hp_soc_clk_ctrl2_reg).* = saved_soc2 | hp_reg_adc_apb_clk_en;
    reg(hp_peri_clk_ctrl23_reg).* = saved_peri23 | hp_reg_adc_clk_en;
    reg(pmu_rf_pwc_reg).* = saved_pmu | pmu_xpd_perif_i2c;
    if ((reg(hp_peri_clk_ctrl24_reg).* & 0xff) == 0) {
        reg(hp_peri_clk_ctrl24_reg).* = (saved_peri24 & ~@as(u32, 0xff)) | 4;
    }
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });

    // Log raw state left by ESP-IDF v5.4.4 bootloader_random_enable(), then
    // quiesce the digital timer/FSM/latched interrupt before fail-closed
    // rng_adc.prepare() runs (keeping src/soc/esp32p4/rng_adc.zig unchanged).
    print("NIHOS_RNG_BOOTLOADER ctrl=");
    printHex(reg(adc_ctrl_reg).*);
    print(" ctrl2=");
    printHex(reg(adc_ctrl2_reg).*);
    print(" dma=");
    printHex(reg(adc_dma_reg).*);
    print(" int_ena=");
    printHex(reg(adc_int_ena_reg).*);
    print(" int_raw=");
    printHex(reg(adc_int_raw_reg).*);
    print("\n");

    reg(adc_ctrl2_reg).* &= ~@as(u32, 1 << 24);
    reg(adc_ctrl_reg).* &= ~@as(u32, 0x1e);
    reg(adc_int_ena_reg).* &= ~@as(u32, 0xfc00_0000);
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    const settle_t0 = nowUs();
    while (nowUs() - settle_t0 < 500) {}
    reg(adc_dma_reg).* |= (1 << 30);
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
    reg(adc_dma_reg).* &= ~@as(u32, 1 << 30);
    reg(adc_int_clr_reg).* = 0xfc00_0000;
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });

    const pre_ctrl = reg(adc_ctrl_reg).*;
    const pre_ctrl2 = reg(adc_ctrl2_reg).*;
    const pre_pattern = reg(adc_pattern_reg).*;
    const pre_mux = reg(rtcadc_mux_reg).*;
    const pre_dma = reg(adc_dma_reg).*;
    const pre_ena = reg(adc_int_ena_reg).*;
    const pre_raw = reg(adc_int_raw_reg).*;
    print("NIHOS_RNG_PRE div=");
    printDec(reg(hp_peri_clk_ctrl24_reg).* & 0xff);
    print(" ctrl=");
    printHex(pre_ctrl);
    print(" ctrl2=");
    printHex(pre_ctrl2);
    print(" dma=");
    printHex(pre_dma);
    print(" int_ena=");
    printHex(pre_ena);
    print(" int_raw=");
    printHex(pre_raw);
    print("\n");

    const late_raw = reg(adc_int_raw_reg).*;
    if (late_raw & 0xfc00_0000 != 0) {
        print("NIHOS_RNG_LATE_INT raw=");
        printHex(late_raw);
        print("\n");
    }

    var noise: rng_noise.Noise = .{};
    var nio: NoiseIO = .{ .hw = &hw };
    const setup_t0 = nowUs();
    const setup_c0 = hw.cycles();
    try noise.begin(&nio, setup_t0, 50_000, 5_000);
    while (true) {
        const st = noise.poll(&nio, nowUs());
        if (st == .ready) break;
        if (st != .pending) {
            print("NIHOS_RNG_NOISE_FAIL status=");
            print(@tagName(st));
            print(" phase=");
            print(@tagName(noise.phase));
            print("\n");
            return error.NoiseSetupFailed;
        }
    }
    const setup_us = nowUs() - setup_t0;
    const setup_cyc = hw.cycles() -% setup_c0;
    print("NIHOS_RNG_NOISE_READY us=");
    printDec(setup_us);
    print(" cycles=");
    printDec(setup_cyc);
    print("\n");

    var sampler: sampler_mod.Sampler = .{};
    var sio: SamplerIO = .{ .hw = &hw };
    try sampler.begin(&sio, 360);

    @memset(&g_hist, 0);
    var ones: u32 = 0;
    var rct_max: u32 = 1;
    var rct_run: u32 = 1;
    var prev_b: u8 = 0;
    var apt_max: u32 = 0;
    var apt_ref: u8 = 0;
    var apt_count: u32 = 0;
    var seed: [32]u8 = undefined;

    const sample_t0 = nowUs();
    const sample_c0 = hw.cycles();
    var collected: usize = 0;
    while (collected < total_samples) {
        if (try sampler.sample(&sio)) |byte| {
            if (collected < dump_bytes) g_dump[collected] = byte;
            if (collected < seed.len) seed[collected] = byte;
            g_hist[byte] += 1;
            ones += @popCount(byte);
            if (collected > 0) {
                if (byte == prev_b) {
                    rct_run += 1;
                    if (rct_run > rct_max) rct_max = rct_run;
                } else {
                    rct_run = 1;
                }
            }
            prev_b = byte;
            if (collected % 512 == 0) {
                if (apt_count > apt_max) apt_max = apt_count;
                apt_ref = byte;
                apt_count = 1;
            } else if (byte == apt_ref) {
                apt_count += 1;
            }
            collected += 1;
        }
    }
    if (apt_count > apt_max) apt_max = apt_count;
    const sample_us = nowUs() - sample_t0;
    const sample_cyc = hw.cycles() -% sample_c0;
    sampler.clear();

    var unique: u32 = 0;
    var bin_min: u32 = total_samples;
    var bin_max: u32 = 0;
    for (g_hist) |c| {
        if (c > 0) unique += 1;
        if (c < bin_min) bin_min = c;
        if (c > bin_max) bin_max = c;
    }
    const health_ok = (rct_max < 6) and (apt_max <= 20) and (unique == 256);
    print("NIHOS_RNG_STATS bytes=");
    printDec(total_samples);
    print(" us=");
    printDec(sample_us);
    print(" cycles=");
    printDec(sample_cyc);
    print(" bps=");
    printDec((@as(u64, total_samples) * 1_000_000) / @max(sample_us, 1));
    print(" ones=");
    printDec(ones);
    print(" unique=");
    printDec(unique);
    print(" rct_max=");
    printDec(rct_max);
    print(" apt_max=");
    printDec(apt_max);
    print(" bin_min=");
    printDec(bin_min);
    print(" bin_max=");
    printDec(bin_max);
    print(" health_ok=");
    printDec(@intFromBool(health_ok));
    print("\n");

    // Emit 2,048 B sample in 64-byte hex chunks for host-side statistical audit.
    var off: usize = 0;
    while (off < dump_bytes) : (off += 64) {
        print("NIHOS_RNG_SAMPLE off=");
        printDec(off);
        print(" hex=");
        printBytesHex(g_dump[off..][0..64]);
        print("\n");
    }

    // Generate real P-256 device keypair from hardware RNG entropy & verify signature.
    const key = try device_key.KeyPair.generate(&seed, 1);
    std.crypto.secureZero(u8, &seed);
    const sig = try key.sign("nihos-rng-p256-check", null);
    try device_key.verify(&key.public_sec1, "nihos-rng-p256-check", &sig);
    print("NIHOS_RNG_P256 ok=1 pub=");
    printBytesHex(&key.public_sec1);
    print("\n");

    // Stop noise source and verify original ADC register state restored.
    noise.stop(&nio);
    const stop_deadline = nowUs() + 50_000;
    while (nowUs() < stop_deadline) {
        const st = noise.poll(&nio, nowUs());
        if (st == .stopped) break;
        if (st == .failed or st == .unavailable) return error.NoiseStopFailed;
    }
    const post_ctrl = reg(adc_ctrl_reg).*;
    const post_ctrl2 = reg(adc_ctrl2_reg).*;
    const post_pattern = reg(adc_pattern_reg).*;
    const post_mux = reg(rtcadc_mux_reg).*;
    const restore_ok = (post_ctrl == pre_ctrl) and (post_ctrl2 == pre_ctrl2) and (post_pattern == pre_pattern) and (post_mux == pre_mux);
    print("NIHOS_RNG_RESTORE ok=");
    printDec(@intFromBool(restore_ok));
    print(" ctrl_match=");
    printDec(@intFromBool(post_ctrl == pre_ctrl));
    print(" ctrl2_match=");
    printDec(@intFromBool(post_ctrl2 == pre_ctrl2));
    print(" patt_match=");
    printDec(@intFromBool(post_pattern == pre_pattern));
    print(" mux_match=");
    printDec(@intFromBool(post_mux == pre_mux));
    print("\n");

    if (!health_ok) return error.HealthTestFailed;
    if (!restore_ok) return error.RestoreMismatch;
}

export fn nih_rng_main() callconv(.c) noreturn {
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

    print("\nNIHOS_RNG_START\n");
    runQualification() catch |err| {
        print("NIHOS_RNG_FAIL err=");
        print(@errorName(err));
        print("\n");
        print("NIHOS_RNG_DONE pass=0\n");
        halt();
    };
    print("NIHOS_RNG_DONE pass=1\n");
    halt();
}
