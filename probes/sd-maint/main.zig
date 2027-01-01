//! Standalone USB-Serial/JTAG microSD maintenance probe for M5Stack Tab5.
//!
//! Safety invariants enforced on-device:
//! - WRITE_CHUNK (0x03) hard-refuses any LBA < 16384 or >= card sectors (MBR 0
//!   and NIHSQLD1 store 2048..10239 are unreachable through WRITE_CHUNK).
//! - WRITE_MBR (0x04) requires exact old-MBR CRC32 match, valid 0x55AA boot
//!   signature, and byte-identical NIHSQLD1 marker + MBR slot 0 preservation.
//! - Every payload is verified by IEEE CRC32 before writing a single sector.
const std = @import("std");
const timers = @import("timer_group");
const cpu_clock = @import("cpu_clock");
const sd = @import("sdmmc");

pub const panic = std.debug.no_panic;

extern fn nih_sdmmc_power_off() callconv(.c) void;
extern fn nih_sdmmc_power_on() callconv(.c) void;
extern fn nih_sdmmc_clock_init() callconv(.c) void;
extern fn nih_sdmmc_fourbit_pins() callconv(.c) void;
extern fn nih_rom_putc(u8) callconv(.c) i32;
extern fn nih_rom_set_cpu1_entry(u32) callconv(.c) void;
extern fn nih_rom_cache_writeback(u32, u32, u32) callconv(.c) i32;
extern fn nih_rom_cache_invalidate(u32, u32, u32) callconv(.c) i32;

const usb_ep1_reg: usize = 0x500d2000;
const usb_ep1_conf_reg: usize = 0x500d2004;
const usb_wr_done: u32 = 1 << 0;
const usb_in_free: u32 = 1 << 1;
const usb_out_avail: u32 = 1 << 2;

const req_magic = "NSDM";
const resp_magic = "NSDR";
const max_chunk_sectors: usize = 64;
const min_writable_lba: u32 = 16384;

const cmd_info: u8 = 0x01;
const cmd_read_sector: u8 = 0x02;
const cmd_write_chunk: u8 = 0x03;
const cmd_write_mbr: u8 = 0x04;
const cmd_verify_crc32: u8 = 0x05;

const status_ok: u8 = 0;
const status_io_error: u8 = 5;
const status_permission: u8 = 13;
const status_bad_cmd: u8 = 22;
const status_bad_crc: u8 = 84;

fn reg(address: usize) *volatile u32 {
    return @ptrFromInt(address);
}

fn barrier() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn printAscii(bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') _ = nih_rom_putc('\r');
        _ = nih_rom_putc(byte);
    }
}

fn printHex(value: u32) void {
    const digits = "0123456789abcdef";
    for (0..8) |i| _ = nih_rom_putc(digits[(value >> @as(u5, @intCast(28 - i * 4))) & 15]);
}

fn printDec(value: u64) void {
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "?";
    printAscii(text);
}

fn halt() noreturn {
    while (true) asm volatile ("wfi");
}

export fn nih_sd_maint_exception(cause: u32, pc: u32, value: u32) callconv(.c) noreturn {
    printAscii("NIHOS_SD_MAINT_TRAP cause=");
    printHex(cause);
    printAscii(" pc=");
    printHex(pc);
    printAscii(" value=");
    printHex(value);
    printAscii("\n");
    halt();
}

const ClockIO = struct {
    pub inline fn read(_: @This(), address: usize) u32 {
        return reg(address).*;
    }
    pub inline fn write(_: @This(), address: usize, value: u32) void {
        reg(address).* = value;
        barrier();
    }
};

var g_clock: timers.Timer = timers.Timer.fromGroup(0x500c2000, 0).?;
var dma_data: [512]u8 align(64) = @splat(0);
var dma_descriptor: [16]u32 align(64) = @splat(0);
var chunk_buf: [max_chunk_sectors * 512]u8 = @splat(0);
var sector_buf: [512]u8 = @splat(0);
var verify_buf: [512]u8 = @splat(0);

fn delayUs(us: u32) void {
    const start = g_clock.counter() orelse return;
    for (0..200_000_000) |_| {
        const now = g_clock.counter() orelse return;
        if (now >= start and now - start >= us) return;
    }
}

const Bus = struct {
    pub const experimental_sd_write = true;

    pub fn read(_: Bus, offset: usize) u32 {
        return @as(*volatile u32, @ptrFromInt(sd.base + offset)).*;
    }
    pub fn write(_: Bus, offset: usize, value: u32) void {
        @as(*volatile u32, @ptrFromInt(sd.base + offset)).* = value;
        barrier();
    }
    pub fn delay(_: Bus, microseconds: u32) void {
        delayUs(microseconds);
    }
    pub fn fourBitPins(_: Bus) void {
        nih_sdmmc_fourbit_pins();
    }
    pub fn prepareDma(_: Bus, length: u32) ?u32 {
        if (length != 8 and length != 512) return null;
        @memset(&dma_data, 0);
        dma_descriptor = @splat(0);
        dma_descriptor[0] = (1 << 31) | (1 << 4) | (1 << 3) | (1 << 2);
        dma_descriptor[1] = length;
        dma_descriptor[2] = @intFromPtr(&dma_data);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return null;
        barrier();
        return @intFromPtr(&dma_descriptor);
    }
    pub fn finishDma(_: Bus, destination: *[512]u8, length: u32) bool {
        if (length != 8 and length != 512) return false;
        barrier();
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        if (@as(*volatile u32, &dma_descriptor[0]).* & ((1 << 31) | (1 << 30)) != 0) return false;
        for (destination[0..length], 0..) |*byte, i| byte.* = @as(*volatile u8, &dma_data[i]).*;
        return true;
    }
    pub fn prepareWriteDma(_: Bus, source: *const [512]u8) ?u32 {
        @memcpy(&dma_data, source);
        dma_descriptor = @splat(0);
        dma_descriptor[0] = (1 << 31) | (1 << 4) | (1 << 3) | (1 << 2);
        dma_descriptor[1] = 512;
        dma_descriptor[2] = @intFromPtr(&dma_data);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return null;
        barrier();
        return @intFromPtr(&dma_descriptor);
    }
    pub fn finishWriteDma(_: Bus) bool {
        barrier();
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        return @as(*volatile u32, &dma_descriptor[0]).* & ((1 << 31) | (1 << 30)) == 0;
    }
    pub fn releaseDma(_: Bus) bool {
        barrier();
        if (nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_data), 512) != 0 or
            nih_rom_cache_invalidate(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        dma_descriptor = @splat(0);
        if (nih_rom_cache_writeback(1 << 4, @intFromPtr(&dma_descriptor), 64) != 0) return false;
        barrier();
        return true;
    }
};

var ctrl: sd.Controller(Bus) = .{ .io = .{} };

fn usbReadExact(dst: []u8) void {
    var i: usize = 0;
    while (i < dst.len) {
        if ((reg(usb_ep1_conf_reg).* & usb_out_avail) != 0) {
            dst[i] = @truncate(reg(usb_ep1_reg).*);
            i += 1;
        }
    }
}

fn usbWriteAll(src: []const u8) void {
    var i: usize = 0;
    while (i < src.len) {
        if ((reg(usb_ep1_conf_reg).* & usb_in_free) != 0) {
            reg(usb_ep1_reg).* = src[i];
            i += 1;
        }
    }
}

fn usbFlush() void {
    reg(usb_ep1_conf_reg).* = usb_wr_done;
    barrier();
}

fn sendResponse(status: u8, val0: u32, val1: u32, payload: []const u8) void {
    var hdr: [20]u8 = undefined;
    @memcpy(hdr[0..4], resp_magic);
    hdr[4] = status;
    hdr[5] = 0;
    hdr[6] = 0;
    hdr[7] = 0;
    std.mem.writeInt(u32, hdr[8..12], val0, .little);
    std.mem.writeInt(u32, hdr[12..16], val1, .little);
    std.mem.writeInt(u32, hdr[16..20], @intCast(payload.len), .little);
    const crc = if (payload.len == 0) 0 else std.hash.Crc32.hash(payload);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc, .little);
    usbWriteAll(&hdr);
    if (payload.len > 0) usbWriteAll(payload);
    usbWriteAll(&crc_bytes);
    usbFlush();
}

fn checkCardReady() bool {
    const r = ctrl.command(13, ctrl.rca) catch return false;
    return (r[0] & 0xfdff_e008 == 0) and (r[0] & 0x100 != 0) and ((r[0] >> 9) & 15 == 4);
}

fn handleRequest(cmd: u8, count: u16, arg0: u32, arg1: u32, cid_crc: u32) void {
    const total_sectors: u32 = @intCast(@min(ctrl.sectors, 0xffff_ffff));
    switch (cmd) {
        cmd_info => {
            var req_crc: [4]u8 = undefined;
            usbReadExact(&req_crc);
            ctrl.readSector(0, &sector_buf) catch {
                sendResponse(status_io_error, cid_crc, total_sectors, &.{});
                return;
            };
            sendResponse(status_ok, cid_crc, total_sectors, &sector_buf);
        },
        cmd_read_sector => {
            var req_crc: [4]u8 = undefined;
            usbReadExact(&req_crc);
            if (arg0 >= total_sectors) {
                sendResponse(status_permission, 0, 0, &.{});
                return;
            }
            ctrl.readSector(arg0, &sector_buf) catch {
                sendResponse(status_io_error, 0, 0, &.{});
                return;
            };
            sendResponse(status_ok, arg0, 0, &sector_buf);
        },
        cmd_write_chunk => {
            if (count == 0 or count > max_chunk_sectors) {
                sendResponse(status_permission, 0, 0, &.{});
                return;
            }
            const payload_len: usize = @as(usize, count) * 512;
            const payload = chunk_buf[0..payload_len];
            usbReadExact(payload);
            var crc_bytes: [4]u8 = undefined;
            usbReadExact(&crc_bytes);
            const expected_crc = std.mem.readInt(u32, &crc_bytes, .little);
            if (arg0 < min_writable_lba or arg0 > total_sectors or @as(u32, count) > total_sectors - arg0) {
                sendResponse(status_permission, arg0, count, &.{});
                return;
            }
            if (std.hash.Crc32.hash(payload) != expected_crc) {
                sendResponse(status_bad_crc, expected_crc, 0, &.{});
                return;
            }
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const sec_ptr: *const [512]u8 = payload[@as(usize, i) * 512 ..][0..512];
                ctrl.writeSectorControlled(arg0 + i, sec_ptr, sd.Proceed{}) catch {
                    sendResponse(status_io_error, arg0 + i, i, &.{});
                    return;
                };
            }
            if (!checkCardReady()) {
                sendResponse(status_io_error, arg0, count, &.{});
                return;
            }
            sendResponse(status_ok, count, expected_crc, &.{});
        },
        cmd_write_mbr => {
            if (count != 1) {
                sendResponse(status_permission, 0, 0, &.{});
                return;
            }
            var new_mbr: [512]u8 = undefined;
            usbReadExact(&new_mbr);
            var crc_bytes: [4]u8 = undefined;
            usbReadExact(&crc_bytes);
            const expected_new_crc = std.mem.readInt(u32, &crc_bytes, .little);
            if (std.hash.Crc32.hash(&new_mbr) != expected_new_crc) {
                sendResponse(status_bad_crc, expected_new_crc, 0, &.{});
                return;
            }
            if (new_mbr[510] != 0x55 or new_mbr[511] != 0xaa) {
                sendResponse(status_permission, 1, 0, &.{});
                return;
            }
            ctrl.readSector(0, &sector_buf) catch {
                sendResponse(status_io_error, 2, 0, &.{});
                return;
            };
            if (std.hash.Crc32.hash(&sector_buf) != arg0) {
                sendResponse(status_permission, 3, std.hash.Crc32.hash(&sector_buf), &.{});
                return;
            }
            // Refuse to alter NIHSQLD1 marker or MBR slot 0 when present.
            if (std.mem.eql(u8, sector_buf[400..408], "NIHSQLD1")) {
                if (!std.mem.eql(u8, new_mbr[400..408], "NIHSQLD1") or
                    !std.mem.eql(u8, new_mbr[446..462], sector_buf[446..462]))
                {
                    sendResponse(status_permission, 4, 0, &.{});
                    return;
                }
            }
            ctrl.writeSectorControlled(0, &new_mbr, sd.Proceed{}) catch {
                sendResponse(status_io_error, 5, 0, &.{});
                return;
            };
            if (!checkCardReady()) {
                sendResponse(status_io_error, 6, 0, &.{});
                return;
            }
            ctrl.readSector(0, &verify_buf) catch {
                sendResponse(status_io_error, 7, 0, &.{});
                return;
            };
            const actual_crc = std.hash.Crc32.hash(&verify_buf);
            if (actual_crc != expected_new_crc) {
                sendResponse(status_bad_crc, expected_new_crc, actual_crc, &.{});
                return;
            }
            sendResponse(status_ok, actual_crc, 0, &.{});
        },
        cmd_verify_crc32 => {
            var req_crc: [4]u8 = undefined;
            usbReadExact(&req_crc);
            const byte_len = arg1;
            const sectors_needed: u32 = if (byte_len == 0) 0 else (byte_len - 1) / 512 + 1;
            if (arg0 > total_sectors or sectors_needed > total_sectors - arg0) {
                sendResponse(status_permission, 0, 0, &.{});
                return;
            }
            var hasher = std.hash.Crc32.init();
            var remaining = byte_len;
            var lba = arg0;
            while (remaining > 0) : (lba += 1) {
                ctrl.readSector(lba, &verify_buf) catch {
                    sendResponse(status_io_error, lba, remaining, &.{});
                    return;
                };
                const take = @min(remaining, 512);
                hasher.update(verify_buf[0..take]);
                remaining -= take;
            }
            sendResponse(status_ok, hasher.final(), byte_len, &.{});
        },
        else => {
            sendResponse(status_bad_cmd, cmd, 0, &.{});
        },
    }
}

fn initCard() !u32 {
    nih_sdmmc_power_off();
    delayUs(20_000);
    nih_sdmmc_power_on();
    delayUs(20_000);
    nih_sdmmc_clock_init();
    try ctrl.prepare();
    try ctrl.identify();
    try ctrl.switchFourBit();
    try ctrl.switch20MHz();
    return sd.crc32(std.mem.asBytes(&ctrl.cid));
}

export fn nih_sd_maint_main() callconv(.c) noreturn {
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

    _ = cpu_clock.initialize(ClockIO{}, 100_000) catch |err| {
        printAscii("NIHOS_SD_MAINT_CLOCK_NOTE err=");
        printAscii(@errorName(err));
        printAscii("\n");
    };

    const cid_crc = initCard() catch |err| {
        printAscii("NIHOS_SD_MAINT_FAIL err=");
        printAscii(@errorName(err));
        printAscii("\n");
        usbFlush();
        halt();
    };
    printAscii("NIHOS_SD_MAINT_READY cid_crc=");
    printHex(cid_crc);
    printAscii(" sectors=");
    printDec(ctrl.sectors);
    printAscii("\n");
    usbFlush();

    var hdr: [16]u8 = undefined;
    while (true) {
        // Resync on exact "NSDM" request magic.
        var matched: usize = 0;
        while (matched < 4) {
            var b: [1]u8 = undefined;
            usbReadExact(&b);
            if (b[0] == req_magic[matched]) {
                matched += 1;
            } else if (b[0] == req_magic[0]) {
                matched = 1;
            } else {
                matched = 0;
            }
        }
        @memcpy(hdr[0..4], req_magic);
        usbReadExact(hdr[4..16]);
        const cmd = hdr[4];
        const count = std.mem.readInt(u16, hdr[6..8], .little);
        const arg0 = std.mem.readInt(u32, hdr[8..12], .little);
        const arg1 = std.mem.readInt(u32, hdr[12..16], .little);
        handleRequest(cmd, count, arg0, arg1, cid_crc);
    }
}
