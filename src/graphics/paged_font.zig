//! Storage-agnostic read-only paged font reader and `NIHFONT1` partition contract.
//! Keeps large variable CJK collections (e.g. BunsenMincho-VF.otc) on microSD
//! outside `sqld`'s MBR partition and serves `ttf.SliceReader` through a bounded
//! caller-owned page cache (allocated in PSRAM on Tab5, 0 B static SRAM).
const std = @import("std");
pub const ttf = @import("ttf.zig");

pub const partition_magic: *const [8]u8 = "NIHFONT1";
/// Distinct from `sqld`'s MBR type `0xda` and placed strictly above `sqld`'s LBA span.
pub const partition_type: u8 = 0xdb;
pub const min_partition_lba: u32 = 16384;
pub const format_version: u32 = 1;
pub const sector_bytes: usize = 512;
pub const max_faces: u16 = 8;

pub const Error = error{
    InvalidMagic,
    UnsupportedVersion,
    InvalidHeader,
    OutOfBounds,
};

pub const MbrPartition = struct {
    first_lba: u32,
    sector_count: u32,
};

/// Scan MBR entries 1..3 (never slot 0, which hosts `sqld` or boot data) for a
/// read-only `0xdb` font partition strictly disjoint from `sqld` (`2048..10240`).
pub fn parseMbrFontPartition(mbr: *const [sector_bytes]u8, card_sectors: u32) ?MbrPartition {
    if (mbr[510] != 0x55 or mbr[511] != 0xaa) return null;
    for (1..4) |idx| {
        const entry = mbr[446 + idx * 16 ..][0..16];
        if (entry[4] != partition_type) continue;
        const first_lba = std.mem.readInt(u32, entry[8..12], .little);
        const sector_count = std.mem.readInt(u32, entry[12..16], .little);
        if (first_lba < min_partition_lba or sector_count < 2) continue;
        if (first_lba > card_sectors or sector_count > card_sectors - first_lba) continue;
        return .{ .first_lba = first_lba, .sector_count = sector_count };
    }
    return null;
}

/// 512-byte sector-0 header stored at `partition.first_lba`.
/// Font payload byte 0 starts at `partition.first_lba + 1`.
pub const Header = struct {
    version: u32 = format_version,
    font_bytes: u64 = 0,
    crc32: u32 = 0,
    face_count: u16 = 1,
    flags: u16 = 0,
    name: [48]u8 = @splat(0),

    pub fn parse(sector: *const [sector_bytes]u8, partition_sectors: u32) Error!Header {
        if (!std.mem.eql(u8, sector[0..8], partition_magic)) return error.InvalidMagic;
        const version = std.mem.readInt(u32, sector[8..12], .little);
        if (version != format_version) return error.UnsupportedVersion;
        const font_bytes = std.mem.readInt(u64, sector[12..20], .little);
        const crc = std.mem.readInt(u32, sector[20..24], .little);
        const face_count = std.mem.readInt(u16, sector[24..26], .little);
        const flags = std.mem.readInt(u16, sector[26..28], .little);
        if (font_bytes == 0 or face_count == 0 or face_count > max_faces) return error.InvalidHeader;
        if (partition_sectors < 2) return error.OutOfBounds;
        const payload_bytes: u64 = @as(u64, partition_sectors - 1) * sector_bytes;
        if (font_bytes > payload_bytes) return error.OutOfBounds;
        var name: [48]u8 = @splat(0);
        @memcpy(&name, sector[28..76]);
        return .{
            .version = version,
            .font_bytes = font_bytes,
            .crc32 = crc,
            .face_count = face_count,
            .flags = flags,
            .name = name,
        };
    }

    pub fn encode(self: Header, out: *[sector_bytes]u8) void {
        @memset(out, 0);
        @memcpy(out[0..8], partition_magic);
        std.mem.writeInt(u32, out[8..12], self.version, .little);
        std.mem.writeInt(u64, out[12..20], self.font_bytes, .little);
        std.mem.writeInt(u32, out[20..24], self.crc32, .little);
        std.mem.writeInt(u16, out[24..26], self.face_count, .little);
        std.mem.writeInt(u16, out[26..28], self.flags, .little);
        @memcpy(out[28..76], &self.name);
    }

    pub fn nameSlice(self: *const Header) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.name, 0) orelse self.name.len;
        return self.name[0..end];
    }
};

pub const ReadSectorFn = *const fn (ctx: *anyopaque, lba: u32, out: *[sector_bytes]u8) callconv(.c) bool;

/// Caller-owned clock-eviction page cache implementing `ttf.SliceReader`.
/// Always initialize via `initInPlace` so large PSRAM instances never copy on stack.
pub fn PagedReader(comptime page_bytes: usize, comptime cache_slots: usize) type {
    comptime {
        if (page_bytes < sector_bytes or page_bytes % sector_bytes != 0 or cache_slots < 2) {
            @compileError("PagedReader requires page_bytes multiple of 512 and >= 2 slots");
        }
    }
    const sectors_per_page: u32 = @intCast(page_bytes / sector_bytes);
    return struct {
        const Self = @This();
        pages: [cache_slots][page_bytes]u8,
        tags: [cache_slots]u32,
        valid: [cache_slots]bool,
        use_bits: [cache_slots]bool,
        clock_hand: usize,
        read_sector: ReadSectorFn,
        ctx: *anyopaque,
        base_lba: u32,
        sector_count: u32,
        byte_length: u64,
        hits: u64,
        misses: u64,
        sector_reads: u64,
        io_errors: u64,

        pub fn initInPlace(
            self: *Self,
            read_sector: ReadSectorFn,
            ctx: *anyopaque,
            base_lba: u32,
            sector_count: u32,
            byte_length: u64,
        ) void {
            @memset(&self.tags, 0);
            @memset(&self.valid, false);
            @memset(&self.use_bits, false);
            self.clock_hand = 0;
            self.read_sector = read_sector;
            self.ctx = ctx;
            self.base_lba = base_lba;
            self.sector_count = sector_count;
            self.byte_length = byte_length;
            self.hits = 0;
            self.misses = 0;
            self.sector_reads = 0;
            self.io_errors = 0;
        }

        pub inline fn resetTelemetry(self: *Self) void {
            self.hits = 0;
            self.misses = 0;
            self.sector_reads = 0;
            self.io_errors = 0;
        }

        fn findOrLoadPage(self: *Self, page_index: u32) ttf.Error!usize {
            for (0..cache_slots) |i| {
                if (self.valid[i] and self.tags[i] == page_index) {
                    self.use_bits[i] = true;
                    self.hits +%= 1;
                    return i;
                }
            }
            self.misses +%= 1;
            var slot = self.clock_hand;
            while (true) {
                if (!self.valid[slot] or !self.use_bits[slot]) break;
                self.use_bits[slot] = false;
                slot = (slot + 1) % cache_slots;
            }
            self.clock_hand = (slot + 1) % cache_slots;
            self.valid[slot] = false;

            const payload_sectors = if (self.sector_count > 1) self.sector_count - 1 else return error.OutOfBounds;
            const rel_start: u64 = @as(u64, page_index) * sectors_per_page;
            if (rel_start >= payload_sectors) return error.OutOfBounds;
            const payload_base = self.base_lba + 1;
            var s: u32 = 0;
            while (s < sectors_per_page) : (s += 1) {
                const rel = rel_start + s;
                const dst = self.pages[slot][@as(usize, s) * sector_bytes ..][0..sector_bytes];
                if (rel >= payload_sectors) {
                    @memset(dst, 0);
                    continue;
                }
                const lba = payload_base + @as(u32, @intCast(rel));
                self.sector_reads +%= 1;
                if (!self.read_sector(self.ctx, lba, dst)) {
                    self.io_errors +%= 1;
                    return error.InvalidFont;
                }
            }
            self.tags[slot] = page_index;
            self.valid[slot] = true;
            self.use_bits[slot] = true;
            return slot;
        }

        pub fn readBytes(self: *Self, offset: u32, out: []u8) ttf.Error![]const u8 {
            const start: u64 = offset;
            if (start > self.byte_length or out.len > self.byte_length - start) return error.OutOfBounds;
            if (out.len == 0) return out[0..0];

            // Fast path: entire request fits inside a single cached page.
            const first_page: u32 = @intCast(start / page_bytes);
            const first_off: usize = @intCast(start % page_bytes);
            if (first_off + out.len <= page_bytes) {
                const slot = try self.findOrLoadPage(first_page);
                return self.pages[slot][first_off..][0..out.len];
            }

            var written: usize = 0;
            while (written < out.len) {
                const cur = start + written;
                const page_index: u32 = @intCast(cur / page_bytes);
                const page_off: usize = @intCast(cur % page_bytes);
                const chunk = @min(out.len - written, page_bytes - page_off);
                const slot = try self.findOrLoadPage(page_index);
                @memcpy(out[written..][0..chunk], self.pages[slot][page_off..][0..chunk]);
                written += chunk;
            }
            return out;
        }

        fn readAdapter(ctx: *const anyopaque, offset: u32, out: []u8) ttf.Error![]const u8 {
            const self: *Self = @ptrCast(@alignCast(@constCast(ctx)));
            return self.readBytes(offset, out);
        }

        pub fn sliceReader(self: *Self) ttf.SliceReader {
            return .{ .context = @ptrCast(self), .readFn = readAdapter };
        }
    };
}

test "NIHFONT1 header encode/parse and validation" {
    var sector: [sector_bytes]u8 = @splat(0);
    var name: [48]u8 = @splat(0);
    @memcpy(name[0..15], "BunsenMincho-VF");
    const hdr = Header{
        .version = 1,
        .font_bytes = 72_383_240,
        .crc32 = 0x1234abcd,
        .face_count = 2,
        .flags = 1,
        .name = name,
    };
    hdr.encode(&sector);
    const parsed = try Header.parse(&sector, 200_000);
    try std.testing.expectEqual(@as(u64, 72_383_240), parsed.font_bytes);
    try std.testing.expectEqual(@as(u32, 0x1234abcd), parsed.crc32);
    try std.testing.expectEqual(@as(u16, 2), parsed.face_count);
    try std.testing.expectEqualStrings("BunsenMincho-VF", parsed.nameSlice());

    // Reject bad magic, bad version, oversized payload, zero faces.
    var bad = sector;
    bad[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, Header.parse(&bad, 200_000));
    bad = sector;
    std.mem.writeInt(u32, bad[8..12], 2, .little);
    try std.testing.expectError(error.UnsupportedVersion, Header.parse(&bad, 200_000));
    try std.testing.expectError(error.OutOfBounds, Header.parse(&sector, 100));
    bad = sector;
    std.mem.writeInt(u16, bad[24..26], 0, .little);
    try std.testing.expectError(error.InvalidHeader, Header.parse(&bad, 200_000));
}

test "MBR font partition rejects slot 0 and sqld overlap" {
    var mbr: [sector_bytes]u8 = @splat(0);
    mbr[510] = 0x55;
    mbr[511] = 0xaa;
    // Slot 0 with 0xdb must be ignored.
    mbr[446 + 4] = partition_type;
    std.mem.writeInt(u32, mbr[446 + 8 ..][0..4], 20000, .little);
    std.mem.writeInt(u32, mbr[446 + 12 ..][0..4], 100, .little);
    try std.testing.expect(parseMbrFontPartition(&mbr, 100_000) == null);

    // Slot 1 overlapping sqld (< 16384) must be rejected.
    const e1 = mbr[446 + 16 ..][0..16];
    e1[4] = partition_type;
    std.mem.writeInt(u32, e1[8..12], 10240, .little);
    std.mem.writeInt(u32, e1[12..16], 100, .little);
    try std.testing.expect(parseMbrFontPartition(&mbr, 100_000) == null);

    // Valid slot 1 at >= 16384.
    std.mem.writeInt(u32, e1[8..12], 16384, .little);
    std.mem.writeInt(u32, e1[12..16], 4096, .little);
    const p = parseMbrFontPartition(&mbr, 100_000).?;
    try std.testing.expectEqual(@as(u32, 16384), p.first_lba);
    try std.testing.expectEqual(@as(u32, 4096), p.sector_count);

    // Out-of-bounds card size rejected.
    try std.testing.expect(parseMbrFontPartition(&mbr, 20000) == null);
    mbr[511] = 0x00;
    try std.testing.expect(parseMbrFontPartition(&mbr, 100_000) == null);
}

test "PagedReader serves cached, cross-page, and TTF reads and fails on I/O fault" {
    const mincho_bytes = @embedFile("../xy/fonts/mincho.ttf");
    const payload_sectors = (mincho_bytes.len + sector_bytes - 1) / sector_bytes;
    const total_sectors = 1 + payload_sectors;

    const FakeDisk = struct {
        data: []const u8,
        fail_lba: ?u32 = null,
        base_lba: u32 = 16384,

        fn read(ctx: *anyopaque, lba: u32, out: *[sector_bytes]u8) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_lba != null and self.fail_lba.? == lba) return false;
            if (lba < self.base_lba) return false;
            const rel = lba - self.base_lba;
            if (rel == 0) {
                var name: [48]u8 = @splat(0);
                @memcpy(name[0..6], "mincho");
                const hdr = Header{ .font_bytes = self.data.len, .face_count = 1, .name = name };
                hdr.encode(out);
                return true;
            }
            const off = @as(usize, rel - 1) * sector_bytes;
            if (off >= self.data.len) {
                @memset(out, 0);
                return true;
            }
            const copy = @min(sector_bytes, self.data.len - off);
            @memcpy(out[0..copy], self.data[off..][0..copy]);
            if (copy < sector_bytes) @memset(out[copy..], 0);
            return true;
        }
    };

    var disk = FakeDisk{ .data = mincho_bytes };
    const Reader = PagedReader(4096, 4);
    const reader_state = try std.testing.allocator.create(Reader);
    defer std.testing.allocator.destroy(reader_state);
    reader_state.initInPlace(FakeDisk.read, &disk, disk.base_lba, @intCast(total_sectors), mincho_bytes.len);

    // Cross-page read matches source exactly.
    var cross: [512]u8 = undefined;
    const cross_off: u32 = 4096 - 100;
    const got = try reader_state.readBytes(cross_off, &cross);
    try std.testing.expectEqualSlices(u8, mincho_bytes[cross_off..][0..512], got);

    // Repeated read hits cache.
    const hits_before = reader_state.hits;
    var hit_buf: [64]u8 = undefined;
    const got_hit = try reader_state.readBytes(4096, &hit_buf);
    try std.testing.expectEqualSlices(u8, mincho_bytes[4096..][0..64], got_hit);
    try std.testing.expect(reader_state.hits > hits_before);

    // Real TTF face init & lookup over paged reader.
    const paged_face = try ttf.Face.initFace(reader_state.sliceReader(), 0);
    const slice_view: []const u8 = mincho_bytes;
    const direct_face = try ttf.Face.initFace(ttf.SliceReader.fromSlice(&slice_view), 0);
    try std.testing.expectEqual(direct_face.num_glyphs, paged_face.num_glyphs);
    try std.testing.expectEqual(direct_face.units_per_em, paged_face.units_per_em);
    try std.testing.expectEqual(try direct_face.lookupBaseGlyph(0x65E5), try paged_face.lookupBaseGlyph(0x65E5));

    // Bounds & I/O fault rejection.
    try std.testing.expectError(error.OutOfBounds, reader_state.readBytes(@intCast(mincho_bytes.len), &hit_buf));
    reader_state.initInPlace(FakeDisk.read, &disk, disk.base_lba, @intCast(total_sectors), mincho_bytes.len);
    disk.fail_lba = disk.base_lba + 1;
    try std.testing.expectError(error.InvalidFont, reader_state.readBytes(0, &hit_buf));
    try std.testing.expect(reader_state.io_errors == 1);
}
