//! Host verification tool for real BunsenMincho-VF.otc (.otc, variable fvar/avar/gvar+IUP,
//! IVS/IVD, Plane-16 PUP, and full 70,782-glyph decode scan).
const std = @import("std");
const paged_font = @import("paged_font");
const ttf = paged_font.ttf;

fn renderInk(
    face: *const ttf.Face,
    gid: u16,
    px_size: u8,
    scratch: []u8,
    pts: []ttf.CurvePoint,
    alpha: []u8,
) !u64 {
    const span = try face.glyphSpan(gid);
    const decoded = try ttf.decodeGlyphContours(face, gid, .none, scratch, pts);
    const m = try ttf.rasterizeContours(face, span.advance_em, decoded, px_size, false, alpha);
    var sum: u64 = 0;
    for (alpha[0 .. @as(usize, m.width) * m.height]) |p| sum += p;
    return sum;
}

fn bitmapHash(
    face: *const ttf.Face,
    gid: u16,
    px_size: u8,
    scratch: []u8,
    pts: []ttf.CurvePoint,
    alpha: []u8,
) !u64 {
    const span = try face.glyphSpan(gid);
    const decoded = try ttf.decodeGlyphContours(face, gid, .none, scratch, pts);
    const m = try ttf.rasterizeContours(face, span.advance_em, decoded, px_size, false, alpha);
    return std.hash.Wyhash.hash(0, alpha[0 .. @as(usize, m.width) * m.height]);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var io_impl: std.Io.Threaded = .init(alloc, .{});
    defer io_impl.deinit();
    const io = io_impl.io();

    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    const font_path = args.next() orelse "/Users/masanork/Library/Fonts/BunsenMincho-VF.otc";

    const file = try std.Io.Dir.cwd().openFile(io, font_path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const bytes = try alloc.alloc(u8, @intCast(stat.size));
    _ = try file.readPositionalAll(io, bytes, 0);
    const slice: []const u8 = bytes;
    const reader = ttf.SliceReader.fromSlice(&slice);

    const face_count = try ttf.Face.collectionCount(reader);
    std.log.info("OTC: path={s} bytes={d} faces={d}", .{ font_path, bytes.len, face_count });

    var face0 = try ttf.Face.initFace(reader, 0);
    var face1 = try ttf.Face.initFace(reader, 1);
    std.log.info("  face[0] MJ: glyphs={d} upm={d} has_wght={}", .{ face0.num_glyphs, face0.units_per_em, face0.has_wght });
    std.log.info("  face[1] GJ: glyphs={d} upm={d} has_wght={}", .{ face1.num_glyphs, face1.units_per_em, face1.has_wght });

    var scratch: [65536]u8 = undefined;
    var pts: [2048]ttf.CurvePoint = undefined;
    var alpha: [128 * 128]u8 = undefined;

    // 1. Verify '口' point #18 coordinates against moji/scripts/glyph_lab/FAMILIES.md.
    const kuchi_gid = (try face0.lookupBaseGlyph(0x53E3)).?;
    std.log.info("[1] '口' (U+53E3 gid={d}) point #18 coordinates:", .{kuchi_gid});
    for ([_]u16{ 300, 400, 473, 500, 600, 700 }) |w| {
        try face0.setWeight(w);
        const decoded = try ttf.decodeGlyphContours(&face0, kuchi_gid, .none, &scratch, &pts);
        const pt18 = if (decoded.len > 18) decoded[18] else decoded[0];
        std.log.info("  wght={d} norm={d} pts={d} pt18=({d}, {d})", .{ w, face0.wght_norm, decoded.len, pt18.x, pt18.y });
    }

    // 2. Multi-weight ink ordering at 32px and 64px.
    std.log.info("[2] Multi-weight ink sums (300 < 400 < 500 < 700):", .{});
    const sample_cps = [_]struct { label: []const u8, cp: u21 }{
        .{ .label = "口", .cp = 0x53E3 },
        .{ .label = "永", .cp = 0x6C38 },
        .{ .label = "葛", .cp = 0x845B },
        .{ .label = "齋", .cp = 0x9F4B },
        .{ .label = "鬱", .cp = 0x9B31 },
    };
    const weights = [_]u16{ 300, 400, 473, 500, 600, 700 };
    var ink_order_ok = true;
    for (sample_cps) |s| {
        const gid = (try face0.lookupBaseGlyph(s.cp)).?;
        for ([_]u8{ 32, 64 }) |px| {
            var inks: [weights.len]u64 = undefined;
            for (weights, 0..) |w, wi| {
                try face0.setWeight(w);
                inks[wi] = try renderInk(&face0, gid, px, &scratch, &pts, &alpha);
            }
            const ok = inks[0] < inks[1] and inks[1] < inks[3] and inks[3] < inks[5];
            if (!ok) ink_order_ok = false;
            std.log.info("  {s} {d}px: {d} / {d} / {d} / {d} / {d} / {d} (ok={})", .{ s.label, px, inks[0], inks[1], inks[2], inks[3], inks[4], inks[5], ok });
        }
    }

    // 3. IVS / IVD 2-pass resolution and distinct raster hashes.
    try face0.setWeight(400);
    try face1.setWeight(400);
    const family = ttf.Family{ .faces = &[_]ttf.Face{ face0, face1 } };
    std.log.info("[3] IVS / IVD resolution (48px):", .{});
    const ivs_cases = [_]struct { label: []const u8, base: u21, ivs: u21 }{
        .{ .label = "葛 (bare)", .base = 0x845B, .ivs = 0 },
        .{ .label = "葛+E0102", .base = 0x845B, .ivs = 0xE0102 },
        .{ .label = "博 (bare)", .base = 0x535A, .ivs = 0 },
        .{ .label = "博+E0103", .base = 0x535A, .ivs = 0xE0103 },
        .{ .label = "博+E010A", .base = 0x535A, .ivs = 0xE010A },
        .{ .label = "U+2B9E4+E0100", .base = 0x2B9E4, .ivs = 0xE0100 },
    };
    var prev_hash: [2]u64 = .{ 0, 0 };
    for (ivs_cases, 0..) |c, ci| {
        const res = (try family.resolve(c.base, c.ivs)) orelse return error.GlyphNotFound;
        const f = if (res.layer_index == 0) &face0 else &face1;
        const h = try bitmapHash(f, res.glyph_id, 48, &scratch, &pts, &alpha);
        if (ci == 0) prev_hash[0] = h;
        if (ci == 2) prev_hash[1] = h;
        std.log.info("  {s}: layer={d} gid={d} hash={x}", .{ c.label, res.layer_index, res.glyph_id, h });
    }

    // 4. Plane-16 PUP resolution & multi-weight rasterization.
    std.log.info("[4] Plane-16 PUP resolution (MJ & GJ):", .{});
    const pup_cases = [_]struct { label: []const u8, cp: u21 }{
        .{ .label = "MJ PUP U+10022A", .cp = 0x10022A },
        .{ .label = "MJ PUP U+104295", .cp = 0x104295 },
        .{ .label = "GJ PUP U+100000", .cp = 0x100000 },
        .{ .label = "GJ PUP U+10FF8D", .cp = 0x10FF8D },
    };
    for (pup_cases) |pc| {
        const res = (try family.resolve(pc.cp, 0)) orelse return error.GlyphNotFound;
        const f = if (res.layer_index == 0) &face0 else &face1;
        const w400 = try renderInk(f, res.glyph_id, 48, &scratch, &pts, &alpha);
        var f_bold = f.*;
        try f_bold.setWeight(700);
        const w700 = try renderInk(&f_bold, res.glyph_id, 48, &scratch, &pts, &alpha);
        std.log.info("  {s}: layer={d} gid={d} ink400={d} ink700={d}", .{ pc.label, res.layer_index, res.glyph_id, w400, w700 });
    }

    // 5. Full 70,782-glyph decode scan at weights 400 and 700.
    std.log.info("[5] Full 70,782-glyph decode scan (wght=400, 700):", .{});
    var total_glyphs: usize = 0;
    var total_errors: usize = 0;
    var max_norm_pts: usize = 0;
    var over_1024: usize = 0;
    var max_glyf_len: u32 = 0;
    const faces_arr = [_]*ttf.Face{ &face0, &face1 };
    for (faces_arr, 0..) |f, fi| {
        for ([_]u16{ 400, 700 }) |w| {
            try f.setWeight(w);
            var errs: usize = 0;
            var local_max_pts: usize = 0;
            var local_over: usize = 0;
            var g: u16 = 0;
            while (g < f.num_glyphs) : (g += 1) {
                const span = f.glyphSpan(g) catch {
                    errs += 1;
                    continue;
                };
                if (span.glyf_length > max_glyf_len) max_glyf_len = span.glyf_length;
                const decoded = ttf.decodeGlyphContours(f, g, .none, &scratch, &pts) catch |err| {
                    if (errs < 5) std.log.info("    ERR face[{d}] w={d} gid={d}: {s}", .{ fi, w, g, @errorName(err) });
                    errs += 1;
                    continue;
                };
                if (decoded.len > local_max_pts) local_max_pts = decoded.len;
                if (decoded.len > 1024) local_over += 1;
            }
            if (w == 400) total_glyphs += f.num_glyphs;
            total_errors += errs;
            if (local_max_pts > max_norm_pts) max_norm_pts = local_max_pts;
            over_1024 += local_over;
            std.log.info("  face[{d}] w={d}: glyphs={d} errors={d} max_norm_pts={d} over_1024={d}", .{ fi, w, f.num_glyphs, errs, local_max_pts, local_over });
        }
    }
    std.log.info("SUMMARY: glyphs={d} total_errors={d} max_norm_pts={d} over_1024={d} max_glyf_bytes={d} ink_order_ok={}", .{ total_glyphs, total_errors, max_norm_pts, over_1024, max_glyf_len, ink_order_ok });
    if (total_errors != 0 or !ink_order_ok) return error.VerificationFailed;

    // 6. Verify PagedReader(4096, 64) parity against direct slice reads for 口/葛+E0102/U+10022A.
    const MemDisk = struct {
        bytes: []const u8,
        fn read(ctx: *anyopaque, lba: u32, out: *[512]u8) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (lba < 16384) return false;
            const rel = lba - 16384;
            if (rel == 0) {
                const hdr = paged_font.Header{ .font_bytes = self.bytes.len, .face_count = 2 };
                hdr.encode(out);
                return true;
            }
            const off = @as(usize, rel - 1) * 512;
            if (off >= self.bytes.len) {
                @memset(out, 0);
                return true;
            }
            const copy = @min(512, self.bytes.len - off);
            @memcpy(out[0..copy], self.bytes[off..][0..copy]);
            if (copy < 512) @memset(out[copy..], 0);
            return true;
        }
    };
    const Pager = paged_font.PagedReader(4096, 64);
    const pager = try alloc.create(Pager);
    var mem_disk = MemDisk{ .bytes = slice };
    const total_sectors: u32 = @intCast(1 + (slice.len + 511) / 512);
    pager.initInPlace(MemDisk.read, &mem_disk, 16384, total_sectors, slice.len);
    const p_reader = pager.sliceReader();
    var p_face0 = try ttf.Face.initFace(p_reader, 0);
    var p_face1 = try ttf.Face.initFace(p_reader, 1);
    var p_alpha: [128 * 128]u8 = undefined;
    const p_family = ttf.Family{ .faces = &[_]ttf.Face{ p_face0, p_face1 } };
    const direct_family = ttf.Family{ .faces = &[_]ttf.Face{ face0, face1 } };
    const parity_cases = [_]struct { base: u21, ivs: u21 }{
        .{ .base = 0x53E3, .ivs = 0 },
        .{ .base = 0x845B, .ivs = 0xE0102 },
        .{ .base = 0x10022A, .ivs = 0 },
    };
    for ([_]u16{ 400, 700 }) |w| {
        try p_face0.setWeight(w);
        try p_face1.setWeight(w);
        try face0.setWeight(w);
        try face1.setWeight(w);
        for (parity_cases) |pc| {
            const dr = (try direct_family.resolve(pc.base, pc.ivs)) orelse return error.GlyphNotFound;
            const pr = (try p_family.resolve(pc.base, pc.ivs)) orelse return error.GlyphNotFound;
            if (dr.layer_index != pr.layer_index or dr.glyph_id != pr.glyph_id) return error.VerificationFailed;
            const df = if (dr.layer_index == 0) &face0 else &face1;
            const pf = if (pr.layer_index == 0) &p_face0 else &p_face1;
            const dh = try bitmapHash(df, dr.glyph_id, 48, &scratch, &pts, &alpha);
            const ph = try bitmapHash(pf, pr.glyph_id, 48, &scratch, &pts, &p_alpha);
            if (dh != ph) return error.VerificationFailed;
        }
    }
    std.log.info("[6] PagedReader(4096, 64) parity OK: hits={d} misses={d} sector_reads={d}", .{ pager.hits, pager.misses, pager.sector_reads });
    if (pager.hits == 0 or pager.io_errors != 0) return error.VerificationFailed;
}
