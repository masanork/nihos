//! Tab5 scenes and bounded page fitting over the shared text renderer.
const std = @import("std");
const layout = @import("viewport_layout");
const adapter = @import("render_adapter.zig");
const session_module = @import("render_session.zig");
const rotated = @import("rotated_surface");
const catalog = @import("catalog.zig");
const reader = @import("reader.zig");
const protocol = @import("render_protocol.zig");
pub const page_glyphs = 2048;
pub const Session = session_module.SizedSession(page_glyphs);

pub const Page = struct {
    text: []const u8,
    readings: [2048]u8,
    reading_len: usize = 0,
    spans: [128]protocol.RubySpan,
    count: usize = 0,
    codes: [64]layout.CodeSpan,
    code_count: usize = 0,
    book_prose: bool = false,
};

pub fn prepare(instance: *Session, pack: catalog.Pack, entry: catalog.Entry, offset: u32, config: protocol.Config, page: *Page, chapter: u32) !void {
    return prepareViewport(instance, pack, entry, offset, config, page, chapter, 1280, 648);
}
pub fn prepareViewport(instance: *Session, pack: catalog.Pack, entry: catalog.Entry, offset: u32, config: protocol.Config, page: *Page, chapter: u32, width: u16, content_height: u16) !void {
    if (content_height <= @as(u16, config.style.body_px) + 2 * @as(u16, config.appearance.status_padding)) return error.ViewportTooSmall;
    if (offset >= entry.text.len or !@import("document.zig").isClusterBoundary(entry.text, offset)) return error.Range;
    var end: usize = offset;
    var clusters: usize = 0;
    while (end < entry.text.len and clusters < page_glyphs) : (clusters += 1) {
        const next = try @import("document.zig").nextClusterEnd(entry.text, end);
        if (next - offset > 4096) break;
        end = next;
    }
    var ruby_count: usize = 0;
    var ruby_bytes: usize = 0;
    var at: usize = 0;
    while (at < entry.ruby.len) : (at += 16) {
        const a = catalog.read(entry.ruby, at);
        const b = catalog.read(entry.ruby, at + 4);
        if (a < offset or a >= end) continue;
        ruby_count += 1;
        const n = catalog.read(entry.ruby, at + 12);
        if (b > end or ruby_count > page.spans.len or n > page.readings.len - ruby_bytes) {
            end = a;
            break;
        }
        ruby_bytes += n;
    }
    instance.applyWeight(config.appearance.weight);
    var style = config.style;
    style.viewport_width_px = width;
    style.viewport_height_px = content_height - @as(u16, style.body_px) - 2 * @as(u16, config.appearance.status_padding);
    const fallback_faces = [_]layout.ttf.Face{ instance.faces[0], instance.faces[1 + @as(usize, style.style_id)] };
    const normal_family = (if (style.style_id == 0) instance.external_mincho else instance.external_gothic) orelse layout.ttf.Family{ .faces = &fallback_faces };
    const book_faces = [_]layout.ttf.Face{ instance.book_face, normal_family.faces[1] };
    const learning = if (try pack.learningBytes()) |bytes| try @import("learning_catalog.zig").Pack.init(bytes) else null;
    const styled = entry.book == 2 and learning != null and learning.?.style_count != 0;
    const family = layout.ttf.Family{ .faces = if (styled) &book_faces else normal_family.faces, .code_faces = normal_family.faces };
    if (styled) {
        style.style_id = 2 + style.style_id * 2;
        style.ruby_px = 0;
        style.line_gap_px = @min(style.line_gap_px, @max(2, style.body_px / 5));
    }
    while (end > offset) {
        if (styled) end = offset + reader.closeWord(entry.text[offset..], end - offset);
        // SAFETY: only the populated prefixes below are consumed; lengths start at zero.
        page.* = .{ .text = entry.text[offset..end], .readings = undefined, .spans = undefined, .codes = undefined, .book_prose = styled };
        at = 0;
        while (at < entry.ruby.len) : (at += 16) {
            const a = catalog.read(entry.ruby, at);
            const b = catalog.read(entry.ruby, at + 4);
            if (a < offset or b > end) continue;
            const text = try pack.slice(catalog.read(entry.ruby, at + 8), catalog.read(entry.ruby, at + 12));
            if (page.count == page.spans.len or text.len > page.readings.len - page.reading_len) return error.Capacity;
            @memcpy(page.readings[page.reading_len..][0..text.len], text);
            page.spans[page.count] = .{ .base_start = a - offset, .base_end = b - offset, .ruby_start = @intCast(page.reading_len), .ruby_end = @intCast(page.reading_len + text.len) };
            page.count += 1;
            page.reading_len += text.len;
        }
        try reader.validateBounded(4096, 2048, 128, page.text, page.readings[0..page.reading_len], page.spans[0..page.count]);
        var anns: [128]layout.ruby.Annotation = undefined;
        for (page.spans[0..page.count], 0..) |span, i| anns[i] = .{ .base = .{ .start = span.base_start, .end = span.base_end }, .ruby = .{ .start = span.ruby_start, .end = span.ruby_end } };
        if (styled) if (learning) |l| {
            while (try l.styleOnPage(chapter, offset, @intCast(end), @intCast(page.code_count))) |span| {
                if (page.code_count == page.codes.len) break;
                page.codes[page.code_count] = .{ .start = span.start, .end = span.end };
                page.code_count += 1;
            }
            if (try l.styleOnPage(chapter, offset, @intCast(end), @intCast(page.code_count)) != null) {
                end = offset + try reader.shorter(page.text, page.text.len, page.spans[0..page.count]);
                continue;
            }
        };
        const list = layout.layoutStyledParagraph(page_glyphs, 4096, 2048, session_module.Cache, &instance.cache, family, style, page.text, page.readings[0..page.reading_len], anns[0..page.count], &instance.scratch, &instance.placed, true, page.codes[0..page.code_count]) catch |err| switch (err) {
            error.BlockFull, error.Capacity, error.SpanTooWide => {
                end = offset + try reader.shorter(page.text, page.text.len, page.spans[0..page.count]);
                continue;
            },
            else => return err,
        };
        const fit = reader.visibleEnd(page.text.len, page.spans[0..page.count], list, style);
        if (fit == page.text.len) return;
        end = offset + fit;
    }
    return error.ViewportTooSmall;
}

inline fn labelWithFamily(instance: *Session, target: anytype, family: layout.ttf.Family, style_id: u4, x: i32, y: i32, text: []const u8, size: u8, color: u16) !void {
    var iterator = layout.ClusterIterator{ .text = text };
    var pen = x;
    while (try iterator.next()) |cl| {
        if (cl.base_cp == '\n') break;
        const glyph = try instance.cache.getOrRender(family, style_id, cl.base_cp, cl.ivs_cp, size, false, &instance.scratch);
        if (pen + @as(i32, size) > @as(i32, @intCast(target.width)) - 16) break;
        const mask = adapter.surface.Mask{ .bytes = glyph.alpha, .width = glyph.metrics.width, .height = glyph.metrics.height, .stride = glyph.metrics.width };
        const baseline = y + @divTrunc(@as(i32, size) * 880 + 512, 1024);
        _ = target.blit(mask, pen + glyph.metrics.left_px, baseline - glyph.metrics.top_px, color);
        pen += @divTrunc(glyph.metrics.x_advance_26_6 + 32, 64);
    }
}

fn label(instance: *Session, target: anytype, x: i32, y: i32, text: []const u8, size: u8, color: u16) !void {
    // Keep UI chrome on built-in Flash faces with a disjoint cache namespace (style_id=7)
    // so UI redraws never cause SD I/O or shadow variable BunsenMincho-VF glyphs (style_id=0).
    const family = layout.ttf.Family{ .faces = instance.faces[0..2] };
    return labelWithFamily(instance, target, family, 7, x, y, text, size, color);
}

inline fn labelVariable(instance: *Session, target: anytype, x: i32, y: i32, text: []const u8, size: u8, color: u16) !void {
    const family = instance.external_mincho orelse layout.ttf.Family{ .faces = instance.faces[0..2] };
    return labelWithFamily(instance, target, family, 0, x, y, text, size, color);
}
// Form 7 mark, adapted from Shinichi Ohki's CC0 SVG:
// https://gist.github.com/Shinichi-Ohki/5425a47f67c3650a96ed51749012b6e0
const giteki_mask linksection(@import("view_config").data_section) = @embedFile("giteki-mask.bin").*;
fn certificationMark(target: anytype, x: i32, y: i32) void {
    for (0..96) |row| {
        var col: usize = 0;
        while (col < 96) {
            const start = col;
            while (col < 96 and (giteki_mask[row * 12 + col / 8] & (@as(u8, 0x80) >> @intCast(col % 8))) == 0) : (col += 1) {}
            const left = col;
            while (col < 96 and (giteki_mask[row * 12 + col / 8] & (@as(u8, 0x80) >> @intCast(col % 8))) != 0) : (col += 1) {}
            if (col > left) _ = target.fillRect(x + @as(i32, @intCast(left)), y + @as(i32, @intCast(row)), @intCast(col - left), 1, 0x2147);
            if (col == start) break;
        }
    }
}
fn certification(instance: *Session, target: anytype, x: i32) !void {
    try label(instance, target, x, 40, "認証情報", 32, 0x2147);
    certificationMark(target, x, 150);
    // Form 7 calls for R enclosed in a square alongside the mark and number.
    _ = target.fillRect(x + 120, 173, 42, 3, 0x2147);
    _ = target.fillRect(x + 120, 212, 42, 3, 0x2147);
    _ = target.fillRect(x + 120, 173, 3, 42, 0x2147);
    _ = target.fillRect(x + 159, 173, 3, 42, 0x2147);
    try label(instance, target, x + 128, 176, "R", 30, 0x2147);
    try label(instance, target, x + 178, 176, "219-259093", 32, 0x2147);
    try label(instance, target, x, 310, "タッチ / Enter で戻る", 24, 0x2147);
}
fn footer(instance: *Session, target: anytype, reading: bool, can_try: bool) !void {
    _ = target.fillRect(0, 648, 1280, 72, 0x2147);
    if (reading) {
        try label(instance, target, 24, 670, "ホーム", 24, 0xffff);
        try label(instance, target, 232, 670, "前へ", 24, 0xffff);
        try label(instance, target, 512, 670, "次へ", 24, 0xffff);
        if (can_try) try label(instance, target, 680, 670, "Try", 20, 0xffff);
        try label(instance, target, 792, 670, "目次", 24, 0xffff);
        try label(instance, target, 1060, 670, "設定", 24, 0xffff);
    } else try label(instance, target, 24, 670, "ホーム / Esc      前の一覧        次の一覧      矢印・Enter", 24, 0xffff);
}

/// The view contains public text or a length only; seed bytes never cross
/// into the renderer, glyph cache, framebuffer or render stack.
fn privateSetup(instance: *Session, target: anytype, view: *const protocol.PrivateInputView, x: i32) !void {
    const titles = [_][]const u8{ "1/5 IPv4 address", "2/5 Port (empty: 22)", "3/5 User", "4/5 Host fingerprint (SHA256:...)", "5/5 Ed25519 seed (hex)" };
    if (view.field >= titles.len or view.text_length > 64 or view.secret_length > 64 or view.invalid > 1) return error.Range;
    if ((view.field == 4 and view.text_length != 0) or (view.field != 4 and view.secret_length != 0)) return error.Range;
    try label(instance, target, x, 36, "SSH setup", 32, 0x2147);
    try label(instance, target, x, 105, titles[view.field], 24, 0x2147);
    const mask: [64]u8 = @splat('*');
    const text = if (view.field == 4) mask[0..view.secret_length] else view.text[0..view.text_length];
    const split = @min(text.len, 32);
    try label(instance, target, x, 160, text[0..split], 24, 0x2147);
    if (split < text.len) try label(instance, target, x, 200, text[split..], 24, 0x2147);
    try label(instance, target, x, 265, "Enter: next / confirm  Arrows: field  Esc: cancel", 20, 0x528a);
    if (view.invalid != 0) try label(instance, target, x, 305, "Invalid input; review fields", 20, 0xb104);
}

fn sshStatus(instance: *Session, target: anytype, nav: anytype, x: i32) !void {
    try label(instance, target, x, 48, "SSH", 36, 0x2147);
    switch (nav.ssh_failure) {
        .host_key_mismatch => {
            try label(instance, target, x, 150, "Host key mismatch; connection refused.", 24, 0xb104);
            try label(instance, target, x, 220, "Check the fingerprint before retrying.", 24, 0x528a);
        },
        .connection_failed => {
            try label(instance, target, x, 150, "SSH connection failed.", 28, 0xb104);
            try label(instance, target, x, 220, "Return home to retry.", 24, 0x528a);
        },
        .none => switch (nav.ssh_progress) {
            .preparing => try label(instance, target, x, 150, "Preparing secure connection...", 28, 0x2147),
            .connecting => try label(instance, target, x, 150, "Connecting...", 28, 0x2147),
            .closing => try label(instance, target, x, 150, "Closing connection...", 28, 0x2147),
            .none => {
                try label(instance, target, x, 150, "SSH 接続は準備中です。", 28, 0x2147);
                try label(instance, target, x, 220, "接続先と鍵の設定はまだ使えません。", 24, 0x528a);
            },
        },
    }
}

fn homeStatus(instance: *Session, target: anytype, nav: anytype, x: i32, y: i32, stacked: bool) !void {
    var wifi_buf: [64]u8 = undefined;
    const wifi_line = switch (nav.wifi_status) {
        .connected => if (nav.wifi_ssid_len > 0)
            try std.fmt.bufPrint(&wifi_buf, "Wi-Fi: {s}", .{nav.wifi_ssid[0..nav.wifi_ssid_len]})
        else
            "Wi-Fi: Connected",
        .connecting => "Wi-Fi: Connecting...",
        .failed => "Wi-Fi: Error",
        .disconnected => "Wi-Fi: Off",
        .unavailable => "Wi-Fi: N/A",
    };
    var clock_buf: [20]u8 = undefined;
    const clock_line: []const u8 = if (nav.rtc_valid) blk: {
        const jst = @import("navigation.zig").utcToJst(nav.rtc_year, nav.rtc_month, nav.rtc_day, nav.rtc_hour, nav.rtc_minute);
        clock_buf = .{
            '0' + @as(u8, @intCast((jst.year / 1000) % 10)),
            '0' + @as(u8, @intCast((jst.year / 100) % 10)),
            '0' + @as(u8, @intCast((jst.year / 10) % 10)),
            '0' + @as(u8, @intCast(jst.year % 10)),
            '-',
            '0' + @as(u8, @intCast((jst.month / 10) % 10)),
            '0' + @as(u8, @intCast(jst.month % 10)),
            '-',
            '0' + @as(u8, @intCast((jst.day / 10) % 10)),
            '0' + @as(u8, @intCast(jst.day % 10)),
            ' ',
            '0' + @as(u8, @intCast((jst.hour / 10) % 10)),
            '0' + @as(u8, @intCast(jst.hour % 10)),
            ':',
            '0' + @as(u8, @intCast((jst.minute / 10) % 10)),
            '0' + @as(u8, @intCast(jst.minute % 10)),
            ' ',
            'J',
            'S',
            'T',
        };
        break :blk &clock_buf;
    } else "";
    if (stacked) {
        try label(instance, target, x, y, wifi_line, 20, 0x528a);
        if (clock_line.len > 0) try label(instance, target, x, y + 28, clock_line, 20, 0x528a);
    } else {
        var combined: [104]u8 = undefined;
        const text = if (clock_line.len > 0)
            try std.fmt.bufPrint(&combined, "{s}   |   {s}", .{ wifi_line, clock_line })
        else
            wifi_line;
        try label(instance, target, x, y, text, 18, 0x528a);
    }
}

fn wifiScreen(instance: *Session, target: anytype, nav: anytype, view: ?*const protocol.PrivateInputView, x: i32) !void {
    try label(instance, target, x, 36, "Wi-Fi", 32, 0x2147);
    if (view) |form| {
        if (form.field > 1 or form.text_length > 32 or form.secret_length > 63 or form.invalid > 1) return error.Range;
        if ((form.field == 1 and form.text_length != 0) or (form.field == 0 and form.secret_length != 0)) return error.Range;
        if (form.field == 1 and nav.wifi_target_ssid_len > 0) {
            var ssid_buf: [48]u8 = undefined;
            const ssid_line = try std.fmt.bufPrint(&ssid_buf, "SSID: {s}", .{nav.wifi_target_ssid[0..nav.wifi_target_ssid_len]});
            try label(instance, target, x, 80, ssid_line, 22, 0x528a);
        }
        try label(instance, target, x, 112, if (form.field == 0) "1/2 SSID (ASCII)" else "2/2 Password (empty for open network)", 24, 0x2147);
        const mask: [63]u8 = @splat('*');
        const text = if (form.field == 1) mask[0..form.secret_length] else form.text[0..form.text_length];
        const split = @min(text.len, 32);
        try label(instance, target, x, 160, text[0..split], 24, 0x2147);
        if (split < text.len) try label(instance, target, x, 200, text[split..], 24, 0x2147);
        try label(instance, target, x, 265, "Enter: next / connect  Arrows: field  Esc: cancel", 20, 0x528a);
        if (form.invalid != 0) try label(instance, target, x, 305, "Invalid input; check SSID or password", 20, 0xb104);
    } else {
        var status_buf: [64]u8 = undefined;
        const status = switch (nav.wifi_status) {
            .unavailable => "Wi-Fi unavailable",
            .disconnected => if (nav.wifi_saved and nav.wifi_ssid_len > 0)
                try std.fmt.bufPrint(&status_buf, "Not connected (saved: {s})", .{nav.wifi_ssid[0..nav.wifi_ssid_len]})
            else
                "Not connected",
            .connecting => if (nav.wifi_ssid_len > 0)
                try std.fmt.bufPrint(&status_buf, "Connecting: {s}...", .{nav.wifi_ssid[0..nav.wifi_ssid_len]})
            else
                "Connecting...",
            .connected => if (nav.wifi_ssid_len > 0)
                try std.fmt.bufPrint(&status_buf, "Connected: {s}", .{nav.wifi_ssid[0..nav.wifi_ssid_len]})
            else
                "Connected",
            .failed => "Connection failed; check settings",
        };
        try label(instance, target, x, 92, status, 26, 0x2147);
        if (nav.wifi_ip != 0) {
            var buf: [64]u8 = undefined;
            const ip = nav.wifi_ip;
            const line = try std.fmt.bufPrint(&buf, "IPv4: {d}.{d}.{d}.{d}{s}", .{
                ip >> 24,
                (ip >> 16) & 255,
                (ip >> 8) & 255,
                ip & 255,
                if (nav.wifi_saved) "   (auto-connect saved)" else "",
            });
            try label(instance, target, x, 136, line, 22, 0x2147);
        } else if (nav.wifi_saved) {
            try label(instance, target, x, 136, "Saved in C6 Flash (auto-connect on reboot)", 20, 0x528a);
        }
        const portrait = target.width == 720;
        const width: i32 = @intCast(target.width);
        const quarter = @divTrunc(width, 4);
        if (nav.wifi_status != .unavailable) {
            const actions = [_][]const u8{ "S: scan", "C: connect", "D: disconn", "F: forget" };
            for (actions, 0..) |act, i| {
                const bx = @as(i32, @intCast(i)) * quarter + 8;
                _ = target.fillRect(bx, 215, @intCast(quarter - 16), 56, 0xffff);
                try label(instance, target, bx + 12, 231, act, if (portrait) 18 else 22, 0x2147);
            }
        }
        const list_header_y: i32 = 296;
        const row_top: i32 = if (portrait) 350 else 340;
        const row_height: i32 = if (portrait) 56 else 38;
        if (nav.wifi_scan_state == .scanning) {
            try label(instance, target, x, list_header_y, "Scanning nearby APs...", 22, 0x528a);
        } else if (nav.wifi_scan_state == .failed) {
            try label(instance, target, x, list_header_y, "Scan failed; press S to retry", 22, 0xb104);
        } else if (nav.wifi_scan_count > 0) {
            try label(instance, target, x, list_header_y, "Nearby APs (tap or 1-8 / Enter):", 20, 0x528a);
        } else {
            try label(instance, target, x, list_header_y, "Press S to scan nearby APs, or C to enter SSID.  Esc: back", 20, 0x528a);
        }
        for (nav.wifi_scan_aps[0..nav.wifi_scan_count], 0..) |ap, i| {
            const ry = row_top + @as(i32, @intCast(i)) * row_height;
            const selected = nav.wifi_scan_selected == i;
            _ = target.fillRect(x - 8, ry, @intCast(width - x * 2 + 16), @intCast(row_height - 4), if (selected) 0x2147 else 0xffff);
            var row_buf: [80]u8 = undefined;
            const row = try std.fmt.bufPrint(&row_buf, "{d}. {s}   [{s} / {d} dBm]", .{
                i + 1,
                ap.slice(),
                if (ap.open) "OPEN" else "WPA",
                ap.rssi,
            });
            try label(instance, target, x + 8, ry + (if (portrait) @as(i32, 16) else @as(i32, 7)), row, if (portrait) 20 else 20, if (selected) 0xffff else 0x2147);
        }
    }
}

inline fn filesScreen(instance: *Session, target: anytype, nav: anytype, doc_bytes: usize, ruby_count: usize, x: i32) !void {
    const N = @import("navigation.zig").State;
    const portrait = target.width == 720;
    const width: i32 = @intCast(target.width);
    try label(instance, target, x, 28, "ファイル", 32, 0x2147);

    var cur_buf: [96]u8 = undefined;
    const cur_name = if (nav.doc_name_len > 0) nav.docNameSlice() else "*scratch*";
    const cur_line = try std.fmt.bufPrint(&cur_buf, "現在: {s}{s} ({d} B){s}", .{
        cur_name,
        if (nav.doc_dirty) " *" else "",
        doc_bytes,
        if (ruby_count > 0) " [ruby]" else "",
    });
    try label(instance, target, x, 74, cur_line, 22, 0x2147);

    var notice_buf: [96]u8 = undefined;
    var notice_color: u16 = 0x528a;
    const notice_line: []const u8 = if (nav.file_delete_confirm and nav.file_selected < nav.file_count) blk: {
        notice_color = 0xb104;
        break :blk try std.fmt.bufPrint(&notice_buf, "もう一度 D / タップで削除: {s}  (Escで取消)", .{nav.files[nav.file_selected].slice()});
    } else switch (nav.file_notice) {
        .saved => "保存しました",
        .loaded => "開きました",
        .deleted => "削除しました",
        .created => "新規文書を作成しました",
        .unavailable => blk: {
            notice_color = 0xb104;
            break :blk "ストレージが利用できません";
        },
        .full => blk: {
            notice_color = 0xb104;
            break :blk "保存領域または件数上限 (16件) に達しました";
        },
        .not_found => blk: {
            notice_color = 0xb104;
            break :blk "ファイルが見つかりません";
        },
        .invalid_name => blk: {
            notice_color = 0xb104;
            break :blk "ファイル名が不正です";
        },
        .busy => blk: {
            notice_color = 0xb104;
            break :blk "ストレージ処理中です。再試行してください";
        },
        .failed => blk: {
            notice_color = 0xb104;
            break :blk "ストレージ操作に失敗しました";
        },
        .none => if (nav.file_list_state == .unavailable) blk: {
            notice_color = 0xb104;
            break :blk "ストレージが利用できません";
        } else if (nav.file_list_state == .failed) blk: {
            notice_color = 0xb104;
            break :blk "一覧取得に失敗しました (Rで再試行)";
        } else try std.fmt.bufPrint(&notice_buf, "{d}/16 保存文書  (R: 更新)", .{nav.file_count}),
    };
    try label(instance, target, x, 110, notice_line, 20, notice_color);

    if (nav.file_input_active) {
        try label(instance, target, x, 158, "保存するファイル名 (47バイト以内):", 22, 0x2147);
        _ = target.fillRect(x, 198, @intCast(width - x * 2), 54, 0xffff);
        var input_buf: [56]u8 = undefined;
        const input_line = try std.fmt.bufPrint(&input_buf, "{s}_", .{nav.fileInputSlice()});
        try label(instance, target, x + 12, 212, input_line, 24, 0x2147);
        try label(instance, target, x, 266, "Enter: 保存  Esc: 取消", 20, 0x528a);
        if (nav.file_input_invalid) {
            try label(instance, target, x, 300, "不正な名前です (/ \\ 不可、1〜47バイト)", 20, 0xb104);
        }
        return;
    }

    const actions = if (portrait)
        [_][]const u8{ "O:開く", "S:保存", "A:別名", "N:新規", "D:削除" }
    else
        [_][]const u8{ "O: 開く", "S: 保存", "A: 別名保存", "N: 新規", "D: 削除" };
    const slot_w = @divTrunc(width, 5);
    const delete_enabled = nav.file_selected < nav.file_count;
    for (actions, 0..) |act, i| {
        const bx = @as(i32, @intCast(i)) * slot_w + 6;
        const bw: u32 = @intCast(slot_w - 12);
        const del_warn = (i == 4 and nav.file_delete_confirm and delete_enabled);
        const fg: u16 = if (del_warn) 0xffff else if (i == 4 and !delete_enabled) 0x8410 else 0x2147;
        _ = target.fillRect(bx, 158, bw, 52, if (del_warn) 0xb104 else 0xffff);
        try label(instance, target, bx + 10, 173, act, if (portrait) 18 else 22, fg);
    }

    const book_labels = [_][]const u8{ "1  xyを使ってみる", "2  草枕 / 夏目漱石", "3  SICP / Scheme", "4  小さなOSを育てる" };
    const open_name = nav.docNameSlice();
    if (portrait) {
        try label(instance, target, 36, 226, "保存文書 (SD)", 20, 0x528a);
        if (nav.file_count == 0) {
            try label(instance, target, 36, 268, if (nav.file_list_state == .unavailable) "SDカード準備中、または未接続です" else "保存された文書はありません (A で別名保存)", 20, 0x528a);
        } else {
            for (nav.files[0..nav.file_count], 0..) |entry, i| {
                const selected = nav.file_selected == i;
                const is_open = open_name.len > 0 and std.mem.eql(u8, open_name, entry.slice());
                const rx: i32 = if (i < 8) 36 else 368;
                const ry: i32 = 260 + @as(i32, @intCast(i % 8)) * 56;
                _ = target.fillRect(rx, ry, 316, 50, if (selected) 0x2147 else 0xffff);
                var row_buf: [64]u8 = undefined;
                const row = try std.fmt.bufPrint(&row_buf, "{s}{s}", .{ entry.slice(), if (is_open) " [開]" else "" });
                try label(instance, target, rx + 10, ry + 14, row, 20, if (selected) 0xffff else 0x2147);
            }
        }
        try label(instance, target, 36, 736, "内蔵の本 (読取専用)", 20, 0x528a);
        for (book_labels, 0..) |title, b| {
            const selected = nav.file_selected == nav.file_count + b;
            const by: i32 = @intCast(N.files_books_portrait_y + @as(u32, @intCast(b)) * N.files_books_portrait_pitch);
            _ = target.fillRect(@intCast(N.files_books_portrait_x), by, N.files_books_portrait_width, N.files_books_portrait_height, if (selected) 0x2147 else 0xffff);
            try label(instance, target, @intCast(N.files_books_portrait_x + 18), by + 26, title, 24, if (selected) 0xffff else 0x2147);
        }
    } else {
        try label(instance, target, 48, 226, "保存文書 (SD)", 20, 0x528a);
        if (nav.file_count == 0) {
            try label(instance, target, 48, 268, if (nav.file_list_state == .unavailable) "SDカード準備中、または未接続です" else "保存された文書はありません (A で別名保存)", 20, 0x528a);
        } else {
            for (nav.files[0..nav.file_count], 0..) |entry, i| {
                const selected = nav.file_selected == i;
                const is_open = open_name.len > 0 and std.mem.eql(u8, open_name, entry.slice());
                const rx: i32 = if (i < 8) 48 else 424;
                const ry: i32 = 258 + @as(i32, @intCast(i % 8)) * 44;
                _ = target.fillRect(rx, ry, 364, 40, if (selected) 0x2147 else 0xffff);
                var row_buf: [64]u8 = undefined;
                const row = try std.fmt.bufPrint(&row_buf, "{s}{s}", .{ entry.slice(), if (is_open) " [開]" else "" });
                try label(instance, target, rx + 10, ry + 9, row, 20, if (selected) 0xffff else 0x2147);
            }
        }
        try label(instance, target, @intCast(N.files_books_landscape_x), 226, "内蔵の本 (読取専用)", 20, 0x528a);
        for (book_labels, 0..) |title, b| {
            const selected = nav.file_selected == nav.file_count + b;
            const by: i32 = @intCast(N.files_books_landscape_y + @as(u32, @intCast(b)) * N.files_books_landscape_pitch);
            _ = target.fillRect(@intCast(N.files_books_landscape_x), by, N.files_books_landscape_width, N.files_books_landscape_height, if (selected) 0x2147 else 0xffff);
            try label(instance, target, @intCast(N.files_books_landscape_x + 16), by + 18, title, 22, if (selected) 0xffff else 0x2147);
        }
    }
}

inline fn consoleScreen(instance: *Session, target: anytype, request: *const protocol.Request, nav: anytype, portrait: bool) !void {
    const docmod = @import("document.zig");
    const view_w: i32 = if (portrait) 720 else 1280;
    const view_h: i32 = if (portrait) 1280 else 720;
    _ = target.fillRect(0, 0, @intCast(view_w), 56, 0x2147);
    if (portrait) {
        try label(instance, target, 24, 16, "xy REPL", 24, 0xffff);
        const btns = [_]struct { x: i32, w: u32, text: []const u8 }{
            .{ .x = 360, .w = 84, .text = "▲" },
            .{ .x = 450, .w = 84, .text = "▼" },
            .{ .x = 540, .w = 84, .text = "Clr" },
            .{ .x = 630, .w = 82, .text = "Home" },
        };
        for (btns) |btn| {
            _ = target.fillRect(btn.x, 8, btn.w, 40, 0x31a9);
            try label(instance, target, btn.x + 12, 18, btn.text, 20, 0xffff);
        }
    } else {
        try label(instance, target, 24, 14, "xy コンソール / Scheme REPL", 24, 0xffff);
        const btns = [_]struct { x: i32, w: u32, text: []const u8 }{
            .{ .x = 840, .w = 104, .text = "▲ 履歴" },
            .{ .x = 950, .w = 104, .text = "▼ 履歴" },
            .{ .x = 1060, .w = 104, .text = "Clear" },
            .{ .x = 1170, .w = 100, .text = "Home" },
        };
        for (btns) |btn| {
            _ = target.fillRect(btn.x, 8, btn.w, 40, 0x31a9);
            try label(instance, target, btn.x + 12, 18, btn.text, 20, 0xffff);
        }
    }

    const chips = [_][]const u8{ "help", "ls", "space", "mem", "tasks", "log", "wifi", "doc" };
    if (portrait) {
        for (chips, 0..) |chip, i| {
            const row: i32 = @intCast(i / 4);
            const col: i32 = @intCast(i % 4);
            const cx: i32 = 24 + col * 168;
            const cy: i32 = 60 + row * 42;
            _ = target.fillRect(cx, cy, 160, 38, 0xffff);
            try label(instance, target, cx + 16, cy + 9, chip, 20, 0x2147);
        }
    } else {
        for (chips, 0..) |chip, i| {
            const cx: i32 = 24 + @as(i32, @intCast(i)) * 154;
            _ = target.fillRect(cx, 60, 146, 40, 0xffff);
            try label(instance, target, cx + 16, 70, chip, 20, 0x2147);
        }
    }

    const bottom_limit: i32 = if (request.keyboard != 0 and request.reserved_bottom_px > 0)
        view_h - @as(i32, request.reserved_bottom_px)
    else
        view_h - 72;
    const prompt_h: i32 = 44;
    const prompt_y: i32 = bottom_limit -| (prompt_h + 6);
    const transcript_y: i32 = if (portrait) 148 else 106;
    const transcript_h: i32 = prompt_y -| (transcript_y + 6);
    const card_w: u32 = @intCast(view_w - 48);
    if (transcript_h > 0) {
        _ = target.fillRect(24, transcript_y, card_w, @intCast(transcript_h), 0xffff);
    }

    const log_bytes = request.text[0..request.text_length];
    const Line = struct { start: usize, end: usize, color: u16 };
    var lines: [256]Line = undefined;
    var line_count: usize = 0;
    const max_cols: usize = if (portrait) 30 else 58;
    var pos: usize = 0;
    var cur_color: u16 = 0x18e3;
    var at_logical_start = true;
    while (pos < log_bytes.len and line_count < lines.len) {
        if (log_bytes[pos] == '\n') {
            pos += 1;
            at_logical_start = true;
            continue;
        }
        if (at_logical_start) {
            cur_color = if (pos + 2 <= log_bytes.len and log_bytes[pos] == '>' and log_bytes[pos + 1] == ' ')
                0x2147
            else if (pos + 2 <= log_bytes.len and log_bytes[pos] == '!' and log_bytes[pos + 1] == ' ')
                0xb104
            else if (pos + 2 <= log_bytes.len and log_bytes[pos] == '#' and log_bytes[pos + 1] == ' ')
                0x528a
            else
                0x18e3;
            at_logical_start = false;
        }
        const start = pos;
        var cols: usize = 0;
        while (pos < log_bytes.len and log_bytes[pos] != '\n' and cols < max_cols) {
            const next = docmod.nextClusterEnd(log_bytes, pos) catch pos + 1;
            const step = if (next > pos) next - pos else 1;
            cols += if (step > 1) 2 else 1;
            if (cols > max_cols and pos > start) break;
            pos += step;
        }
        if (pos == start and pos < log_bytes.len) pos += 1;
        lines[line_count] = .{ .start = start, .end = pos, .color = cur_color };
        line_count += 1;
        if (pos < log_bytes.len and log_bytes[pos] == '\n') {
            pos += 1;
            at_logical_start = true;
        }
    }

    const line_pitch: i32 = 26;
    const visible_lines: usize = if (transcript_h > 20) @intCast(@divTrunc(transcript_h - 16, line_pitch)) else 0;
    if (line_count == 0 and visible_lines >= 2) {
        try label(instance, target, 40, transcript_y + 18, "Scheme 式やコマンドを入力して Enter で実行します。", 20, 0x528a);
        try label(instance, target, 40, transcript_y + 48, "上のボタンまたは help / ls / mem / wifi を試してください。", 20, 0x528a);
    } else if (visible_lines > 0) {
        const max_scroll = line_count -| visible_lines;
        const clamped_scroll = @min(@as(usize, nav.repl_scroll), max_scroll);
        nav.repl_scroll = @intCast(clamped_scroll);
        const end_idx = line_count - clamped_scroll;
        const start_idx = end_idx -| visible_lines;
        var row_i: usize = 0;
        var idx = start_idx;
        while (idx < end_idx) : ({
            idx += 1;
            row_i += 1;
        }) {
            const entry = lines[idx];
            const ly = transcript_y + 10 + @as(i32, @intCast(row_i)) * line_pitch;
            if (ly + 22 > transcript_y + transcript_h) break;
            try label(instance, target, 38, ly, log_bytes[entry.start..entry.end], 20, entry.color);
        }
    }

    // Prompt input bar.
    _ = target.fillRect(24, prompt_y, card_w, @intCast(prompt_h), 0x2147);
    if (nav.repl_running) {
        try label(instance, target, 38, prompt_y + 11, "xy> [実行中... Ctrl-C で中断]", 20, 0xffff);
    } else {
        const raw_input = request.status[0..request.status_length];
        var pbuf: [264]u8 = undefined;
        @memcpy(pbuf[0..4], "xy> ");
        const max_input_chars: usize = if (portrait) 26 else 52;
        var tail_start: usize = 0;
        while (tail_start < raw_input.len) {
            var scan: usize = tail_start;
            var used_cols: usize = 0;
            while (scan < raw_input.len) {
                const next = docmod.nextClusterEnd(raw_input, scan) catch scan + 1;
                used_cols += if (next - scan > 1) 2 else 1;
                scan = next;
            }
            if (used_cols <= max_input_chars) break;
            tail_start = docmod.nextClusterEnd(raw_input, tail_start) catch tail_start + 1;
        }
        const tail = raw_input[tail_start..];
        const copy_len = @min(tail.len, pbuf.len - 5);
        @memcpy(pbuf[4..][0..copy_len], tail[0..copy_len]);
        pbuf[4 + copy_len] = '_';
        try label(instance, target, 38, prompt_y + 11, pbuf[0 .. 5 + copy_len], 20, 0xffff);
    }

    if (request.keyboard == 0) {
        _ = target.fillRect(0, view_h - 72, @intCast(view_w), 72, 0x2147);
        if (portrait) {
            try label(instance, target, 24, view_h - 48, "Home / Esc   ▲▼:履歴   上下タップ:スクロール", 18, 0xffff);
        } else {
            try label(instance, target, 24, view_h - 48, "Home / Esc   Enter:実行   ↑↓:履歴   Ctrl-L:消去   本文タップ:スクロール", 20, 0xffff);
        }
    }
}

/// Portrait navigation renders into the panel's native surface.
pub inline fn renderPortrait(instance: *Session, request: *const protocol.Request, pack: catalog.Pack) !void {
    const nav = request.navigation orelse return error.Range;
    instance.applyWeight(request.config.appearance.weight);
    if (nav.screen == .home) return renderPortraitHome(instance, request);
    const target = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
    nav.chapter_count = try pack.counts();
    _ = target.fillRect(0, 0, 720, 1280, 0xf7bd);
    switch (nav.screen) {
        .console => {
            try consoleScreen(instance, target, request, nav, true);
            if (request.keyboard != 0) try instance.renderKeyboard(request, target);
            return;
        },
        .files => try filesScreen(instance, target, nav, request.text_length, request.ruby_count, 36),
        .wifi => try wifiScreen(instance, target, nav, request.private_input, 36),
        .ssh => {
            if (request.private_input) |view| try privateSetup(instance, target, view, 36) else try sshStatus(instance, target, nav, 36);
        },
        .examples, .exercise => {
            const lessons = request.learning orelse return error.Range;
            return @import("learning_view.zig").renderPortrait(instance, request, lessons, nav.screen == .examples);
        },
        .settings => {
            const N = @import("navigation.zig").State;
            const cfg = request.config.*;
            const has_sd_font = instance.external_mincho != null;
            try label(instance, target, 36, 28, "設定", 32, 0x2147);
            try label(instance, target, 140, 36, if (has_sd_font) "SD: BunsenMincho-VF" else "内蔵フォント", 20, if (has_sd_font) 0x31a9 else 0x528a);

            // Row 0: Certification.
            _ = target.fillRect(@intCast(N.settings_p_cert.x), @intCast(N.settings_p_cert.y), N.settings_p_cert.w, N.settings_p_cert.h, 0xffff);
            try label(instance, target, @intCast(N.settings_p_cert.x + 28), @intCast(N.settings_p_cert.y + 18), "認証情報 / g", 24, 0x2147);

            // Row 1: Body font size.
            const size_min = cfg.style.body_px <= 16;
            const size_max = cfg.style.body_px >= 64;
            _ = target.fillRect(@intCast(N.settings_p_size_label.x), @intCast(N.settings_p_size_label.y), N.settings_p_size_label.w, N.settings_p_size_label.h, 0xffff);
            var number: [48]u8 = undefined;
            const line = try std.fmt.bufPrint(&number, "文字サイズ {d}px", .{cfg.style.body_px});
            try label(instance, target, @intCast(N.settings_p_size_label.x + 24), @intCast(N.settings_p_size_label.y + 22), line, 24, 0x2147);
            _ = target.fillRect(@intCast(N.settings_p_size_minus.x), @intCast(N.settings_p_size_minus.y), N.settings_p_size_minus.w, N.settings_p_size_minus.h, if (size_min) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_p_size_minus.x + 40), @intCast(N.settings_p_size_minus.y + 22), "- 小", 24, if (size_min) 0x528a else 0xffff);
            _ = target.fillRect(@intCast(N.settings_p_size_plus.x), @intCast(N.settings_p_size_plus.y), N.settings_p_size_plus.w, N.settings_p_size_plus.h, if (size_max) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_p_size_plus.x + 40), @intCast(N.settings_p_size_plus.y + 22), "+ 大", 24, if (size_max) 0x528a else 0xffff);

            // Row 2: Writing axis.
            _ = target.fillRect(@intCast(N.settings_p_axis.x), @intCast(N.settings_p_axis.y), N.settings_p_axis.w, N.settings_p_axis.h, 0xffff);
            try label(instance, target, @intCast(N.settings_p_axis.x + 28), @intCast(N.settings_p_axis.y + 24), if (cfg.style.axis == 0) "横書き / 縦書きへ" else "縦書き / 横書きへ", 26, 0x2147);

            // Row 3: Font family & Weight (- / value / +).
            const w_min = cfg.appearance.weight <= 300;
            const w_max = cfg.appearance.weight >= 700;
            _ = target.fillRect(@intCast(N.settings_p_font.x), @intCast(N.settings_p_font.y), N.settings_p_font.w, N.settings_p_font.h, 0xffff);
            try label(instance, target, @intCast(N.settings_p_font.x + 24), @intCast(N.settings_p_font.y + 26), if (cfg.style.style_id == 0) "明朝 / f" else "ゴシック", 26, 0x2147);
            _ = target.fillRect(@intCast(N.settings_p_weight_minus.x), @intCast(N.settings_p_weight_minus.y), N.settings_p_weight_minus.w, N.settings_p_weight_minus.h, if (w_min) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_p_weight_minus.x + 34), @intCast(N.settings_p_weight_minus.y + 26), "- 細", 26, if (w_min) 0x528a else 0xffff);
            _ = target.fillRect(@intCast(N.settings_p_weight_value.x), @intCast(N.settings_p_weight_value.y), N.settings_p_weight_value.w, N.settings_p_weight_value.h, 0xffff);
            var weight_buf: [24]u8 = undefined;
            const weight_line = try std.fmt.bufPrint(&weight_buf, "W{d}", .{cfg.appearance.weight});
            try label(instance, target, @intCast(N.settings_p_weight_value.x + 26), @intCast(N.settings_p_weight_value.y + 26), weight_line, 26, 0x2147);
            _ = target.fillRect(@intCast(N.settings_p_weight_plus.x), @intCast(N.settings_p_weight_plus.y), N.settings_p_weight_plus.w, N.settings_p_weight_plus.h, if (w_max) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_p_weight_plus.x + 34), @intCast(N.settings_p_weight_plus.y + 26), "+ 太", 26, if (w_max) 0x528a else 0xffff);

            // Row 4: Theme.
            _ = target.fillRect(@intCast(N.settings_p_theme.x), @intCast(N.settings_p_theme.y), N.settings_p_theme.w, N.settings_p_theme.h, 0xffff);
            try label(instance, target, @intCast(N.settings_p_theme.x + 28), @intCast(N.settings_p_theme.y + 22), "明るい紙面 / 暗い紙面", 26, 0x2147);

            // Row 5: Return.
            _ = target.fillRect(@intCast(N.settings_p_return.x), @intCast(N.settings_p_return.y), N.settings_p_return.w, N.settings_p_return.h, 0x2147);
            try label(instance, target, @intCast(N.settings_p_return.x + 28), @intCast(N.settings_p_return.y + 22), "設定を反映して戻る", 26, 0xffff);

            // Row 6: Wi-Fi.
            _ = target.fillRect(@intCast(N.settings_p_wifi.x), @intCast(N.settings_p_wifi.y), N.settings_p_wifi.w, N.settings_p_wifi.h, 0x31a9);
            try label(instance, target, @intCast(N.settings_p_wifi.x + 28), @intCast(N.settings_p_wifi.y + 22), "Wi-Fi 設定 / w", 26, 0xffff);

            // Row 7: Live weight preview.
            _ = target.fillRect(@intCast(N.settings_p_preview.x), @intCast(N.settings_p_preview.y), N.settings_p_preview.w, N.settings_p_preview.h, 0xffff);
            try label(instance, target, @intCast(N.settings_p_preview.x + 24), @intCast(N.settings_p_preview.y + 12), "太さプレビュー", 18, 0x528a);
            try labelVariable(instance, target, @intCast(N.settings_p_preview.x + 24), @intCast(N.settings_p_preview.y + 40), "智に働けば角が立つ", 36, 0x2147);
        },
        .certification => try certification(instance, target, 36),
        .chapters => {
            const titles = [_][]const u8{ "xyを使ってみる", "草枕 / 夏目漱石", "SICP / Scheme", "小さなOSを育てる" };
            try label(instance, target, 36, 32, titles[nav.book], 32, 0x2147);
            try label(instance, target, 36, 88, "目次 / 読みたい章を選んでください", 24, 0x528a);
            const top = (nav.selected_chapter / 8) * 8;
            var i: u16 = top;
            while (i < @min(top + 8, nav.chapter_count[nav.book])) : (i += 1) {
                const entry = try pack.chapter(nav.book, i);
                const y: i32 = 132 + @as(i32, i - top) * 110;
                if (i == nav.selected_chapter) _ = target.fillRect(24, y, 672, 90, 0x2147);
                try label(instance, target, 36, y + 30, entry.title, 24, if (i == nav.selected_chapter) 0xffff else 0x2147);
            }
        },
        .reading => {
            const entry = try pack.chapter(nav.book, nav.chapter);
            nav.text_length = @intCast(entry.text.len);
            // SAFETY: prepareViewport initializes all fields and used prefixes before access.
            var page: Page = undefined;
            try prepareViewport(instance, pack, entry, nav.offset, request.config.*, &page, nav.chapter, 720, 1208);
            var status: [256]u8 = undefined;
            const percent = @as(u64, nav.offset) * 100 / @max(1, entry.text.len);
            const line = try std.fmt.bufPrint(&status, "{s} / {d}%", .{ entry.title, percent });
            var req = request.*;
            req.navigation = null;
            req.reserved_bottom_px = 72;
            req.keyboard = 0;
            req.text = page.text.ptr;
            req.text_length = page.text.len;
            req.cursor = 0;
            req.show_cursor = 0;
            req.page_mode = 1;
            req.book_prose = @intFromBool(page.book_prose);
            req.code_spans = &page.codes;
            req.code_count = page.code_count;
            req.status = line.ptr;
            req.status_length = line.len;
            req.ruby_text = &page.readings;
            req.ruby_text_length = page.reading_len;
            req.ruby_spans = &page.spans;
            req.ruby_count = page.count;
            try instance.renderPortrait(&req);
            nav.end = nav.offset + @as(u32, @intCast(page.text.len));
            if (request.learning) |l| {
                if (nav.book == 2) {
                    try l.setPage(nav.chapter, nav.offset, nav.end);
                    nav.can_try = (try l.count()) > 0;
                } else {
                    l.page_valid = false;
                    nav.can_try = false;
                }
            } else nav.can_try = nav.book == 2 and page.code_count > 0;
        },
        .card_view => {
            _ = target.fillRect(24, 24, 672, 1060, 0xffff);
            _ = target.fillRect(24, 24, 672, 8, 0x2147);
            try label(instance, target, 48, 56, "マイナンバーカード 券面情報", 28, 0x2147);
            const data = &nav.card;
            if (data.valid) {
                try label(instance, target, 48, 140, "氏名", 20, 0x528a);
                try label(instance, target, 48, 178, if (data.name_len > 0) data.nameSlice() else "—", 30, 0x2147);
                try label(instance, target, 48, 260, "生年月日 / 性別", 20, 0x528a);
                var info: [48]u8 = undefined;
                const gender = if (std.mem.eql(u8, data.genderSlice(), "1")) "男" else if (std.mem.eql(u8, data.genderSlice(), "2")) "女" else data.genderSlice();
                const text = if (data.birth_len > 0) std.fmt.bufPrint(&info, "{s} / {s}", .{ data.birthSlice(), gender }) catch data.birthSlice() else "—";
                try label(instance, target, 48, 298, text, 26, 0x2147);
                try label(instance, target, 48, 390, "住所", 20, 0x528a);
                try label(instance, target, 48, 428, if (data.address_len > 0) data.addressSlice() else "—", 24, 0x2147);
            } else try label(instance, target, 48, 160, "カードデータがありません", 24, 0x528a);
            try label(instance, target, 48, 1060, "タップ / Esc: 戻る", 22, 0x528a);
        },
        .credits => {
            const entry = try pack.chapter(nav.book, nav.chapter);
            var req = request.*;
            req.navigation = null;
            req.keyboard = 0;
            req.reserved_bottom_px = 0;
            req.text = entry.credits.ptr;
            req.text_length = @min(4096, entry.credits.len);
            req.cursor = 0;
            req.show_cursor = 0;
            req.page_mode = 0;
            return instance.renderPortrait(&req);
        },
        else => return error.UnsupportedOrientation,
    }
    _ = target.fillRect(0, 1208, 720, 72, 0x2147);
    if (nav.screen == .reading) {
        for ([_]struct { x: i32, text: []const u8 }{ .{ .x = 8, .text = "Home" }, .{ .x = 128, .text = "前" }, .{ .x = 248, .text = "次" }, .{ .x = 368, .text = if (nav.can_try) "Try" else "" }, .{ .x = 488, .text = "目次" }, .{ .x = 608, .text = "設定" } }) |button| try label(instance, target, button.x, 1232, button.text, 20, 0xffff);
    } else if (nav.screen == .chapters) {
        try label(instance, target, 8, 1232, "Home", 20, 0xffff);
        try label(instance, target, 128, 1232, "前の一覧", 20, 0xffff);
        try label(instance, target, 368, 1232, "次の一覧", 20, 0xffff);
    } else try label(instance, target, 8, 1232, "Home", 20, 0xffff);
    if (((nav.screen == .ssh or nav.screen == .wifi) and request.private_input != null) or (nav.screen == .files and nav.file_input_active)) try instance.renderKeyboard(request, target);
}

/// Portrait Home uses the panel's physical coordinates and shared card geometry.
/// Other navigation scenes remain landscape until explicitly adapted.
pub fn renderPortraitHome(instance: *Session, request: *const protocol.Request) !void {
    const nav = request.navigation orelse return error.Range;
    if (nav.screen != .home) return error.UnsupportedOrientation;
    const target = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
    const N = @import("navigation.zig").State;
    _ = target.fillRect(0, 0, 720, 1280, 0xf7bd);
    try label(instance, target, 36, 36, "xy", 48, 0x2147);
    try label(instance, target, 155, 54, "読む。書く。試す。", 28, 0x2147);
    try label(instance, target, 36, 112, "本を選んで、考えを広げる。", 24, 0x528a);
    try homeStatus(instance, target, nav, 36, 142, false);
    const doc_hint = if (nav.doc_name_len > 0) nav.docNameSlice() else "*scratch*";
    const titles = [_][]const u8{ "n  文書を書く・再開", "f  ファイルを開く", "s  設定" };
    const hints = [_][]const u8{ doc_hint, "保存文書・内蔵の本（草枕 / SICP ほか）", "表示・Wi-Fi・認証情報" };
    for (titles, 0..) |title, i| {
        const y: u32 = N.portrait_home_top + @as(u32, @intCast(i)) * N.portrait_home_pitch;
        const selected = nav.home_selection == i;
        _ = target.fillRect(@intCast(N.portrait_home_x), @intCast(y), N.portrait_home_width, N.portrait_home_card_height, if (selected) 0x2147 else 0xffff);
        try label(instance, target, @intCast(N.portrait_home_x + 28), @intCast(y + 40), title, 32, if (selected) 0xffff else 0x2147);
        try label(instance, target, @intCast(N.portrait_home_x + 28), @intCast(y + 92), hints[i], 20, if (selected) 0xdf1a else 0x528a);
    }
    _ = target.fillRect(0, 1208, 720, 72, 0x2147);
    try label(instance, target, 24, 1232, "タッチ / 矢印・Enter", 20, 0xffff);
    _ = target.fillRect(@intCast(N.home_console_portrait_x), 1216, 296, 56, 0x31a9);
    try label(instance, target, @intCast(N.home_console_portrait_x + 20), 1234, "c  コンソール (REPL)", 20, 0xffff);
}

pub inline fn render(instance: *Session, request: *const protocol.Request, pack: catalog.Pack) !void {
    const nav = request.navigation orelse return error.Range;
    instance.applyWeight(request.config.appearance.weight);
    const physical = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
    const target = rotated.Rotated.init(physical);
    nav.chapter_count = try pack.counts();
    const book_titles = [_][]const u8{ "xyを使ってみる", "草枕 / 夏目漱石", "SICP / Scheme", "小さなOSを育てる" };
    const config = request.config.*;
    _ = target.fillRect(0, 0, 1280, 720, 0xf7bd);
    switch (nav.screen) {
        .console => {
            try consoleScreen(instance, target, request, nav, false);
            if (request.keyboard != 0) try instance.renderKeyboard(request, target);
        },
        .files => {
            try filesScreen(instance, target, nav, request.text_length, request.ruby_count, 48);
            try footer(instance, target, false, false);
            if (nav.file_input_active) try instance.renderKeyboard(request, target);
        },
        .wifi => {
            try wifiScreen(instance, target, nav, request.private_input, 48);
            try footer(instance, target, false, false);
            if (request.private_input != null) try instance.renderKeyboard(request, target);
        },
        .ssh => {
            if (request.private_input) |view| try privateSetup(instance, target, view, 48) else try sshStatus(instance, target, nav, 48);
            try footer(instance, target, false, false);
            if (request.private_input != null) try instance.renderKeyboard(request, target);
        },
        .examples, .exercise => {
            const l = request.learning orelse return error.Range;
            try @import("learning_view.zig").render(instance, request, l, nav.screen == .examples, false);
        },
        .home => {
            const N = @import("navigation.zig").State;
            const docmod = @import("document.zig");
            try label(instance, target, 48, 36, "xy", 48, 0x2147);
            try label(instance, target, 180, 54, "読む。書く。試す。", 32, 0x2147);
            try homeStatus(instance, target, nav, 760, 44, true);
            try label(instance, target, 48, 114, "本は「ファイルを開く」から読めます。", 22, 0x528a);
            const doc_hint = if (nav.doc_name_len > 0) nav.docNameSlice() else "*scratch*";
            const titles = [_][]const u8{ "n  文書を書く・再開", "f  ファイルを開く", "s  設定" };
            const hints = [_][]const u8{ doc_hint, "保存文書・内蔵の本", "表示・Wi-Fi・認証情報" };
            for (titles, 0..) |title, i| {
                const y: i32 = @intCast(N.landscape_home_top + @as(u32, @intCast(i)) * N.landscape_home_pitch);
                const selected = nav.home_selection == i;
                _ = target.fillRect(@intCast(N.landscape_home_x), y, N.landscape_home_width, N.landscape_home_card_height, if (selected) 0x2147 else 0xffff);
                try label(instance, target, @intCast(N.landscape_home_x + 28), y + 32, title, 30, if (selected) 0xffff else 0x2147);
                try label(instance, target, @intCast(N.landscape_home_x + 28), y + 84, hints[i], 20, if (selected) 0xdf1a else 0x528a);
            }

            // Right column card 0: live document preview (tap opens editor).
            const rx: i32 = @intCast(N.landscape_home_right_x);
            const rw: u32 = N.landscape_home_right_width;
            _ = target.fillRect(rx, @intCast(N.landscape_home_doc_y), rw, N.landscape_home_doc_height, 0xffff);
            try label(instance, target, rx + 24, @intCast(N.landscape_home_doc_y + 16), "現在の文書", 18, 0x528a);
            var doc_title_buf: [96]u8 = undefined;
            const doc_title = try std.fmt.bufPrint(&doc_title_buf, "{s}{s}  ({d} B){s}", .{
                doc_hint,
                if (nav.doc_dirty) " *" else "",
                request.text_length,
                if (request.ruby_count > 0) " [ruby]" else "",
            });
            try label(instance, target, rx + 24, @intCast(N.landscape_home_doc_y + 40), doc_title, 24, 0x2147);
            _ = target.fillRect(rx + 24, @intCast(N.landscape_home_doc_y + 76), rw - 48, 2, 0xdf1a);
            if (request.text_length == 0) {
                try label(instance, target, rx + 24, @intCast(N.landscape_home_doc_y + 92), "まだ本文はありません。タップして書き始められます。", 20, 0x528a);
            } else {
                const body = request.text[0..request.text_length];
                var pos: usize = 0;
                var line_idx: usize = 0;
                while (pos < body.len and line_idx < 4) : (line_idx += 1) {
                    const start = pos;
                    var clusters: usize = 0;
                    while (pos < body.len and body[pos] != '\n' and clusters < 22) : (clusters += 1) {
                        const next = docmod.nextClusterEnd(body, pos) catch break;
                        if (next <= pos) break;
                        pos = next;
                    }
                    const line_slice = body[start..pos];
                    if (line_slice.len > 0) {
                        try label(instance, target, rx + 24, @intCast(N.landscape_home_doc_y + 90 + @as(u32, @intCast(line_idx)) * 30), line_slice, 20, 0x2147);
                    }
                    if (pos < body.len and body[pos] == '\n') {
                        pos += 1;
                    } else {
                        while (pos < body.len and body[pos] != '\n') : (pos += 1) {}
                        if (pos < body.len and body[pos] == '\n') pos += 1;
                    }
                }
            }

            // Right column card 1: resume reading (tap opens reader).
            _ = target.fillRect(rx, @intCast(N.landscape_home_read_y), rw, N.landscape_home_read_height, 0xffff);
            try label(instance, target, rx + 24, @intCast(N.landscape_home_read_y + 14), "読書を再開  /  r", 18, 0x528a);
            const book_label = if (nav.book < book_titles.len) book_titles[nav.book] else book_titles[0];
            const chapter_title = if (nav.book < 4 and nav.chapter < nav.chapter_count[nav.book])
                if (pack.chapter(nav.book, nav.chapter)) |ch| ch.title else |_| ""
            else
                "";
            var read_buf: [128]u8 = undefined;
            const read_line = if (nav.text_length > 0 and chapter_title.len > 0) blk: {
                const pct = @as(u64, nav.offset) * 100 / nav.text_length;
                break :blk try std.fmt.bufPrint(&read_buf, "{s} / {s} ({d}%)", .{ book_label, chapter_title, pct });
            } else if (nav.text_length > 0) blk: {
                const pct = @as(u64, nav.offset) * 100 / nav.text_length;
                break :blk try std.fmt.bufPrint(&read_buf, "{s} ({d}%)", .{ book_label, pct });
            } else if (chapter_title.len > 0)
                try std.fmt.bufPrint(&read_buf, "{s} / {s}", .{ book_label, chapter_title })
            else
                book_label;
            try label(instance, target, rx + 24, @intCast(N.landscape_home_read_y + 44), read_line, 22, 0x2147);

            // Right column card 2: network and display status (tap opens Wi-Fi or Settings).
            _ = target.fillRect(rx, @intCast(N.landscape_home_status_y), rw, N.landscape_home_status_height, 0xffff);
            try label(instance, target, rx + 24, @intCast(N.landscape_home_status_y + 14), "ネットワーク・表示", 18, 0x528a);
            var net_buf: [40]u8 = undefined;
            const net_line: []const u8 = if (nav.wifi_ip != 0)
                try std.fmt.bufPrint(&net_buf, "{d}.{d}.{d}.{d}", .{
                    nav.wifi_ip >> 24,
                    (nav.wifi_ip >> 16) & 255,
                    (nav.wifi_ip >> 8) & 255,
                    nav.wifi_ip & 255,
                })
            else switch (nav.wifi_status) {
                .connected => "Wi-Fi 接続中",
                .connecting => "Wi-Fi 接続試行中",
                .failed => "Wi-Fi エラー",
                .disconnected => "Wi-Fi 未接続",
                .unavailable => "Wi-Fi 利用不可",
            };
            var status_buf: [112]u8 = undefined;
            const status_line = try std.fmt.bufPrint(&status_buf, "{s}  |  {d}px {s} {s}", .{
                net_line,
                config.style.body_px,
                if (config.style.style_id == 0) "明朝" else "ゴシック",
                if (config.style.axis == 0) "横書き" else "縦書き",
            });
            try label(instance, target, rx + 24, @intCast(N.landscape_home_status_y + 44), status_line, 22, 0x2147);

            _ = target.fillRect(0, 648, 1280, 72, 0x2147);
            try label(instance, target, 48, 670, "矢印・Enter / タップで選択", 22, 0xffff);
            _ = target.fillRect(@intCast(N.home_console_landscape_x), 656, 328, 56, 0x31a9);
            try label(instance, target, @intCast(N.home_console_landscape_x + 22), 672, "c  コンソール (REPL)", 22, 0xffff);
        },
        .chapters => {
            try label(instance, target, 48, 32, book_titles[nav.book], 32, 0x2147);
            try label(instance, target, 48, 88, "目次 / 読みたい章を選んでください", 24, 0x528a);
            const top = (nav.selected_chapter / 8) * 8;
            var i: u16 = top;
            while (i < @min(top + 8, nav.chapter_count[nav.book])) : (i += 1) {
                const e = try pack.chapter(nav.book, i);
                const y: i32 = 132 + @as(i32, i - top) * 60;
                if (i == nav.selected_chapter) _ = target.fillRect(32, y, 1216, 54, 0x2147);
                try label(instance, target, 48, y + 12, e.title, 24, if (i == nav.selected_chapter) 0xffff else 0x2147);
            }
            try footer(instance, target, false, false);
        },
        .settings => {
            const N = @import("navigation.zig").State;
            const has_sd_font = instance.external_mincho != null;
            try label(instance, target, 48, 28, "設定", 36, 0x2147);
            try label(instance, target, 656, 38, if (has_sd_font) "SD: BunsenMincho-VF (太さ可変)" else "内蔵フォント (太さ固定)", 20, if (has_sd_font) 0x31a9 else 0x528a);

            // Row 0: Certification + Live weight preview.
            _ = target.fillRect(@intCast(N.settings_l_cert.x), @intCast(N.settings_l_cert.y), N.settings_l_cert.w, N.settings_l_cert.h, 0xffff);
            try label(instance, target, @intCast(N.settings_l_cert.x + 28), @intCast(N.settings_l_cert.y + 18), "認証情報 / g", 24, 0x2147);
            _ = target.fillRect(@intCast(N.settings_l_preview.x), @intCast(N.settings_l_preview.y), N.settings_l_preview.w, N.settings_l_preview.h, 0xffff);
            try labelVariable(instance, target, @intCast(N.settings_l_preview.x + 24), @intCast(N.settings_l_preview.y + 12), "智に働けば角が立つ  明朝体", 36, 0x2147);

            // Row 1: Body font size.
            const size_min = config.style.body_px <= 16;
            const size_max = config.style.body_px >= 64;
            _ = target.fillRect(@intCast(N.settings_l_size_label.x), @intCast(N.settings_l_size_label.y), N.settings_l_size_label.w, N.settings_l_size_label.h, 0xffff);
            var number: [48]u8 = undefined;
            const line = try std.fmt.bufPrint(&number, "文字サイズ: {d} px", .{config.style.body_px});
            try label(instance, target, @intCast(N.settings_l_size_label.x + 28), @intCast(N.settings_l_size_label.y + 20), line, 28, 0x2147);
            _ = target.fillRect(@intCast(N.settings_l_size_minus.x), @intCast(N.settings_l_size_minus.y), N.settings_l_size_minus.w, N.settings_l_size_minus.h, if (size_min) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_l_size_minus.x + 72), @intCast(N.settings_l_size_minus.y + 20), "- 小さく", 28, if (size_min) 0x528a else 0xffff);
            _ = target.fillRect(@intCast(N.settings_l_size_plus.x), @intCast(N.settings_l_size_plus.y), N.settings_l_size_plus.w, N.settings_l_size_plus.h, if (size_max) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_l_size_plus.x + 72), @intCast(N.settings_l_size_plus.y + 20), "+ 大きく", 28, if (size_max) 0x528a else 0xffff);

            // Row 2: Writing axis.
            _ = target.fillRect(@intCast(N.settings_l_axis.x), @intCast(N.settings_l_axis.y), N.settings_l_axis.w, N.settings_l_axis.h, 0xffff);
            try label(instance, target, @intCast(N.settings_l_axis.x + 28), @intCast(N.settings_l_axis.y + 20), if (config.style.axis == 0) "横書き  /  v で縦書きへ" else "縦書き  /  v で横書きへ", 28, 0x2147);

            // Row 3: Font family & Weight (- / value / +).
            const w_min = config.appearance.weight <= 300;
            const w_max = config.appearance.weight >= 700;
            _ = target.fillRect(@intCast(N.settings_l_font.x), @intCast(N.settings_l_font.y), N.settings_l_font.w, N.settings_l_font.h, 0xffff);
            try label(instance, target, @intCast(N.settings_l_font.x + 28), @intCast(N.settings_l_font.y + 24), if (config.style.style_id == 0) "書体: 明朝 (f)" else "書体: ゴシック (f)", 28, 0x2147);
            _ = target.fillRect(@intCast(N.settings_l_weight_minus.x), @intCast(N.settings_l_weight_minus.y), N.settings_l_weight_minus.w, N.settings_l_weight_minus.h, if (w_min) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_l_weight_minus.x + 42), @intCast(N.settings_l_weight_minus.y + 24), "- 細く [", 26, if (w_min) 0x528a else 0xffff);
            _ = target.fillRect(@intCast(N.settings_l_weight_value.x), @intCast(N.settings_l_weight_value.y), N.settings_l_weight_value.w, N.settings_l_weight_value.h, 0xffff);
            var weight_buf: [24]u8 = undefined;
            const weight_line = try std.fmt.bufPrint(&weight_buf, "W{d}", .{config.appearance.weight});
            try label(instance, target, @intCast(N.settings_l_weight_value.x + 36), @intCast(N.settings_l_weight_value.y + 24), weight_line, 28, 0x2147);
            _ = target.fillRect(@intCast(N.settings_l_weight_plus.x), @intCast(N.settings_l_weight_plus.y), N.settings_l_weight_plus.w, N.settings_l_weight_plus.h, if (w_max) 0xdf1a else 0x2147);
            try label(instance, target, @intCast(N.settings_l_weight_plus.x + 42), @intCast(N.settings_l_weight_plus.y + 24), "+ 太く ]", 26, if (w_max) 0x528a else 0xffff);

            // Row 4: Theme.
            _ = target.fillRect(@intCast(N.settings_l_theme.x), @intCast(N.settings_l_theme.y), N.settings_l_theme.w, N.settings_l_theme.h, 0xffff);
            try label(instance, target, @intCast(N.settings_l_theme.x + 28), @intCast(N.settings_l_theme.y + 20), "明るい紙面・暗い紙面 / t", 28, 0x2147);

            // Row 5: Return + Wi-Fi.
            _ = target.fillRect(@intCast(N.settings_l_return.x), @intCast(N.settings_l_return.y), N.settings_l_return.w, N.settings_l_return.h, 0x2147);
            try label(instance, target, @intCast(N.settings_l_return.x + 28), @intCast(N.settings_l_return.y + 22), "設定を反映して戻る / Enter", 26, 0xffff);
            _ = target.fillRect(@intCast(N.settings_l_wifi.x), @intCast(N.settings_l_wifi.y), N.settings_l_wifi.w, N.settings_l_wifi.h, 0x31a9);
            try label(instance, target, @intCast(N.settings_l_wifi.x + 28), @intCast(N.settings_l_wifi.y + 22), "Wi-Fi 設定 / w", 26, 0xffff);
            try footer(instance, target, false, false);
        },
        .certification => {
            try certification(instance, target, 48);
            try footer(instance, target, false, false);
        },
        .reading => {
            const e = try pack.chapter(nav.book, nav.chapter);
            nav.text_length = @intCast(e.text.len);
            // SAFETY: prepare fills every field and all published prefixes before use.
            var page: Page = undefined;
            try prepare(instance, pack, e, nav.offset, config, &page, nav.chapter);
            var status: [256]u8 = undefined;
            const percent = @as(u64, nav.offset) * 100 / @max(1, e.text.len);
            const line = try std.fmt.bufPrint(&status, "{s} / {d}%  [h:Home c:Contents s:Settings i:Source]", .{ e.title, percent });
            var read_request = request.*;
            read_request.navigation = null;
            read_request.reserved_bottom_px = 72;
            read_request.text = page.text.ptr;
            read_request.text_length = page.text.len;
            read_request.cursor = 0;
            read_request.show_cursor = 0;
            read_request.page_mode = 1;
            read_request.book_prose = @intFromBool(page.book_prose);
            read_request.code_spans = &page.codes;
            read_request.code_count = page.code_count;
            read_request.status = line.ptr;
            read_request.status_length = line.len;
            read_request.ruby_text = &page.readings;
            read_request.ruby_text_length = page.reading_len;
            read_request.ruby_spans = &page.spans;
            read_request.ruby_count = page.count;
            try instance.render(&read_request);
            nav.end = nav.offset + @as(u32, @intCast(page.text.len));
            var can_try = false;
            if (request.learning) |l| {
                if (nav.book == 2) {
                    try l.setPage(nav.chapter, nav.offset, nav.end);
                    can_try = (try l.count()) > 0;
                } else l.page_valid = false;
            } else if (nav.book == 2 and page.code_count > 0) {
                can_try = true;
            }
            nav.can_try = can_try;
            try footer(instance, target, true, can_try);
        },
        .credits => {
            const e = try pack.chapter(nav.book, nav.chapter);
            var read_request = request.*;
            read_request.navigation = null;
            read_request.text = e.credits.ptr;
            read_request.text_length = @min(4096, e.credits.len);
            read_request.cursor = 0;
            read_request.show_cursor = 0;
            read_request.page_mode = 0;
            try instance.render(&read_request);
        },
        .card_view => {
            _ = target.fillRect(0, 0, 1280, 720, 0xf7bd);
            _ = target.fillRect(48, 28, 1184, 600, 0xffff);
            _ = target.fillRect(48, 28, 1184, 8, 0x2147);

            try label(instance, target, 72, 56, "マイナンバーカード 券面情報", 32, 0x2147);
            try label(instance, target, 72, 98, "券面事項入力補助APより取得（暗証番号照会済み）", 18, 0x528a);

            const card_data = &nav.card;
            if (card_data.valid) {
                try label(instance, target, 72, 140, "氏名", 18, 0x528a);
                const name = if (card_data.name_len > 0) card_data.nameSlice() else "—";
                try label(instance, target, 72, 172, name, 32, 0x2147);

                try label(instance, target, 72, 230, "生年月日 / 性別", 18, 0x528a);
                var bg_buf: [48]u8 = undefined;
                const gender_str = if (std.mem.eql(u8, card_data.genderSlice(), "1")) "男" else if (std.mem.eql(u8, card_data.genderSlice(), "2")) "女" else card_data.genderSlice();
                const bg_text = if (card_data.birth_len > 0)
                    std.fmt.bufPrint(&bg_buf, "{s}  /  {s}", .{ card_data.birthSlice(), gender_str }) catch card_data.birthSlice()
                else
                    "—";
                try label(instance, target, 72, 260, bg_text, 26, 0x2147);

                try label(instance, target, 72, 315, "住所", 18, 0x528a);
                const addr = if (card_data.address_len > 0) card_data.addressSlice() else "—";
                if (addr.len > 48) {
                    const split_idx = @min(addr.len, 48);
                    const line1 = addr[0..split_idx];
                    const line2 = addr[split_idx..];
                    try label(instance, target, 72, 345, line1, 24, 0x2147);
                    try label(instance, target, 72, 380, line2, 24, 0x2147);
                } else {
                    try label(instance, target, 72, 345, addr, 24, 0x2147);
                }

                _ = target.fillRect(896, 136, 200, 264, 0xef5d);
                _ = target.fillRect(900, 140, 192, 256, 0xdf1a);
                try label(instance, target, 960, 260, "顔写真", 24, 0x528a);
            } else {
                try label(instance, target, 72, 160, "カードデータがありません", 24, 0x528a);
            }

            _ = target.fillRect(0, 648, 1280, 72, 0x2147);
            try label(instance, target, 48, 672, "Esc / タップ: 戻る        Enter: 本文に挿入        s: 保存", 24, 0xffff);
        },
        .document => return error.Range,
    }
}
