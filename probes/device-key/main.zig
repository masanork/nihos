//! Standalone ESP32-P4 Tab5 P-256 device-key qualification probe.
//! Measures real silicon keygen/sign/verify/auth/record latencies, peak stack
//! high-water marks, and boot-state RNG/LP-timer observations (no SAR ADC noise).
const std = @import("std");
const timers = @import("timer_group");
const dk = @import("device_key");

pub const panic = std.debug.no_panic;

extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;
extern var __stack0_bottom: u8;
extern var __stack0_top: u8;

const rng_reg: usize = 0x501101a4;
const lp_timer_update: usize = 0x50112010;
const lp_timer_low: usize = 0x50112014;
const lp_snapshot_bit: u32 = 1 << 28;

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

export fn nih_devkey_exception(cause: u32, pc: u32, value: u32) callconv(.c) noreturn {
    print("\nNIHOS_DEVKEY_TRAP cause=");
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
    print("NIHOS_DEVKEY_OP op=");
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

var key_store: dk.KeyPair = .{};
var sig_store: [64]u8 = @splat(0);
var auth_sig_store: [64]u8 = @splat(0);
var rec_store: [dk.ascii_record_bytes]u8 = @splat(0);
var restored_store: dk.KeyPair = .{};
var body_hash_store: [32]u8 = @splat(0);
const test_msg = "nihos tab5 device key qualification message";
const test_body = "{\"device\":\"tab5\"}";

fn sampleRng(seed_out: *[32]u8, noise_out: *[32]u8) void {
    var rng_words: [32]u32 = @splat(0);
    var lp_words: [32]u32 = @splat(0);
    var nonzero: u32 = 0;
    var total_bits: u32 = 0;
    var rng_unique: u32 = 0;
    var lp_unique: u32 = 0;

    for (0..32) |i| {
        const c0 = readCycles();
        while (readCycles() -% c0 < 4096) {}
        const w = reg(rng_reg).*;
        reg(lp_timer_update).* = reg(lp_timer_update).* | lp_snapshot_bit;
        const lp = reg(lp_timer_low).*;
        rng_words[i] = w;
        lp_words[i] = lp;
        if (w != 0) nonzero += 1;
        total_bits += @popCount(w);

        var seen_r = false;
        var seen_l = false;
        for (0..i) |j| {
            if (rng_words[j] == w) seen_r = true;
            if (lp_words[j] == lp) seen_l = true;
        }
        if (!seen_r) rng_unique += 1;
        if (!seen_l) lp_unique += 1;
    }

    print("NIHOS_DEVKEY_RNG samples=32 nonzero=");
    printDec(nonzero);
    print(" unique=");
    printDec(rng_unique);
    print(" bits=");
    printDec(total_bits);
    print(" lp_unique=");
    printDec(lp_unique);
    print(" adc_noise=0\n");

    // Derive deterministic-safe fallback mixing if boot RNG is constant.
    var h = dk.Sha256.init(.{});
    h.update("NIHOS-DEVKEY-PROBE-SEED");
    for (rng_words, lp_words) |rw, lw| {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], rw, .little);
        std.mem.writeInt(u32, b[4..8], lw, .little);
        h.update(&b);
    }
    h.final(seed_out);

    var nh = dk.Sha256.init(.{});
    nh.update("NIHOS-DEVKEY-PROBE-NOISE");
    nh.update(seed_out);
    nh.final(noise_out);
}

noinline fn opKeygen(seed: *const [32]u8) bool {
    key_store = dk.KeyPair.generate(seed, 1) catch return false;
    return true;
}

noinline fn opSign(noise: *const [32]u8) bool {
    sig_store = key_store.sign(test_msg, noise.*) catch return false;
    return true;
}

noinline fn opVerify() bool {
    dk.verify(&key_store.public_sec1, test_msg, &sig_store) catch return false;
    var bad_sig = sig_store;
    bad_sig[63] ^= 1;
    if (dk.verify(&key_store.public_sec1, test_msg, &bad_sig)) |_| return false else |_| {}
    if (dk.verify(&key_store.public_sec1, "tampered", &sig_store)) |_| return false else |_| {}
    return true;
}

noinline fn opAuth(noise: *const [32]u8) bool {
    dk.Sha256.hash(test_body, &body_hash_store, .{});
    auth_sig_store = key_store.signAuthRequest("POST", "/v1/bookshelf/sync", 1_767_067_200, &body_hash_store, noise.*) catch return false;
    dk.verifyAuthRequest(&key_store.public_sec1, "POST", "/v1/bookshelf/sync", 1_767_067_200, &body_hash_store, &auth_sig_store) catch return false;
    if (dk.verifyAuthRequest(&key_store.public_sec1, "GET", "/v1/bookshelf/sync", 1_767_067_200, &body_hash_store, &auth_sig_store)) |_| return false else |_| {}
    return true;
}

noinline fn opRecord() bool {
    dk.encodeRecord(&key_store, &rec_store);
    restored_store = dk.decodeRecord(&rec_store) catch return false;
    const match = std.mem.eql(u8, &restored_store.key_id, &key_store.key_id) and
        std.mem.eql(u8, &restored_store.public_sec1, &key_store.public_sec1);
    var tampered = rec_store;
    const idx = dk.ascii_record_bytes - 2;
    tampered[idx] = if (tampered[idx] == '0') '1' else '0';
    if (dk.decodeRecord(&tampered)) |_| return false else |_| {}
    return match;
}

noinline fn opWipe() bool {
    key_store.wipe();
    restored_store.wipe();
    std.crypto.secureZero(u8, &rec_store);
    return std.mem.allEqual(u8, std.mem.asBytes(&key_store), 0) and
        std.mem.allEqual(u8, std.mem.asBytes(&restored_store), 0) and
        std.mem.allEqual(u8, &rec_store, 0);
}

export fn nih_devkey_main() callconv(.c) noreturn {
    // Disable watchdog and park CPU1.
    reg(0x50116018).* = 0x50d83aa1;
    reg(0x50116000).* &= ~@as(u32, 1 << 31);
    nih_rom_set_cpu1_entry(0);

    // Enable 1 MHz timer_group 0 channel 0 (matches probes/c6-sdio/main.zig).
    reg(0x500e601c).* |= 1 << 21;
    reg(0x500e60c4).* |= 1 << 6;
    reg(0x500e60c4).* &= ~@as(u32, 1 << 6);
    reg(0x500c2064).* = 0x50d83aa1;
    reg(0x500c2048).* = 0;
    reg(0x500c2064).* = 0;
    reg(0x500e6094).* = (reg(0x500e6094).* & ~@as(u32, 3 << 22)) | (1 << 24);
    const clock = timers.Timer.fromGroup(0x500c2000, 0).?;
    clock.channel.config = 40 << 13;
    if (!clock.configureOneShot(1_000_000)) {
        print("\nNIHOS_DEVKEY_FAIL timer\n");
        halt();
    }
    clock.start();

    // Measure actual CPU clock over 10 ms.
    const t_cal0 = clock.counter() orelse 0;
    const c_cal0 = readCycles();
    while ((clock.counter() orelse t_cal0) -% t_cal0 < 10_000) {}
    const c_cal1 = readCycles();
    const cal_cycles = c_cal1 -% c_cal0;
    const mhz: u32 = cal_cycles / 10_000;

    print("\nNIHOS_DEVKEY_BOOT mhz=");
    printDec(mhz);
    print(" cycles_10ms=");
    printHex(cal_cycles);
    print(" stack_total=");
    printDec(@intFromPtr(&__stack0_top) - @intFromPtr(&__stack0_bottom));
    print("\n");

    var seed: [32]u8 = @splat(0);
    var noise: [32]u8 = @splat(0);
    sampleRng(&seed, &noise);

    var all_ok = true;

    paintStack();
    var t0 = clock.counter() orelse 0;
    var c0 = readCycles();
    var ok = opKeygen(&seed);
    var dc = readCycles() -% c0;
    var dt = (clock.counter() orelse t0) -% t0;
    var stk = measureStack();
    printOp("keygen", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    paintStack();
    t0 = clock.counter() orelse 0;
    c0 = readCycles();
    ok = opSign(&noise);
    dc = readCycles() -% c0;
    dt = (clock.counter() orelse t0) -% t0;
    stk = measureStack();
    printOp("sign", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    paintStack();
    t0 = clock.counter() orelse 0;
    c0 = readCycles();
    ok = opVerify();
    dc = readCycles() -% c0;
    dt = (clock.counter() orelse t0) -% t0;
    stk = measureStack();
    printOp("verify_neg", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    paintStack();
    t0 = clock.counter() orelse 0;
    c0 = readCycles();
    ok = opAuth(&noise);
    dc = readCycles() -% c0;
    dt = (clock.counter() orelse t0) -% t0;
    stk = measureStack();
    printOp("auth_rt", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    paintStack();
    t0 = clock.counter() orelse 0;
    c0 = readCycles();
    ok = opRecord();
    dc = readCycles() -% c0;
    dt = (clock.counter() orelse t0) -% t0;
    stk = measureStack();
    printOp("record_rt", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    paintStack();
    t0 = clock.counter() orelse 0;
    c0 = readCycles();
    ok = opWipe();
    dc = readCycles() -% c0;
    dt = (clock.counter() orelse t0) -% t0;
    stk = measureStack();
    printOp("wipe", ok, dc, dt, stk, mhz);
    all_ok = all_ok and ok;

    std.crypto.secureZero(u8, &seed);
    std.crypto.secureZero(u8, &noise);

    print("NIHOS_DEVKEY_DONE pass=");
    printDec(@intFromBool(all_ok));
    print("\n");
    halt();
}
