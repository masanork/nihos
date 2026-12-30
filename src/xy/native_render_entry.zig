//! Separately linked foreground renderer: code and boot faces stay in mapped Flash.
const session = @import("render_session.zig");
const reading = @import("native_reading.zig");
const catalog = @import("catalog.zig");
const learning = @import("learning_session.zig");
const Workspace = struct { renderer: reading.Session, lessons: learning.Session };
comptime {
    if (@sizeOf(Workspace) > 2 * 1024 * 1024) @compileError("xy render and lesson workspace exceeds PSRAM budget");
}
extern var nih_xy_reading_start: u8;
extern var nih_xy_reading_end: u8;
fn readingPack() catalog.Error!catalog.Pack {
    if (@import("builtin").is_test) return error.InvalidPack;
    const start: [*]const u8 = @ptrCast(&nih_xy_reading_start);
    const length = @intFromPtr(&nih_xy_reading_end) - @intFromPtr(&nih_xy_reading_start);
    return catalog.Pack.init(start[0..length]);
}
const protocol = @import("render_protocol.zig");
const ttf = @import("viewport_layout").ttf;
const paged_font = @import("viewport_layout").paged_font;
pub const PagedFontCache = paged_font.PagedReader(4096, 64);
const mincho: []const u8 = @embedFile("fonts/mincho.ttf");
const gothic: []const u8 = @embedFile("fonts/gothic.ttf");
pub export fn nih_xy_render_bytes() callconv(.c) usize {
    return @sizeOf(Workspace);
}
pub export fn nih_xy_render_paged_font_bytes() callconv(.c) usize {
    return @sizeOf(PagedFontCache);
}
pub export fn nih_xy_render_attach_paged_font(
    workspace_bytes: [*]u8,
    cache_bytes: [*]u8,
    cache_length: usize,
    read_sector: paged_font.ReadSectorFn,
    ctx: *anyopaque,
    base_lba: u32,
    sector_count: u32,
    font_bytes: u64,
    face_count: u16,
) callconv(.c) bool {
    if (cache_length < @sizeOf(PagedFontCache) or @intFromPtr(cache_bytes) % @alignOf(PagedFontCache) != 0) return false;
    const owner: *Workspace = @ptrCast(@alignCast(workspace_bytes));
    const cache: *PagedFontCache = @ptrCast(@alignCast(cache_bytes));
    cache.initInPlace(read_sector, ctx, base_lba, sector_count, font_bytes);
    const reader = cache.sliceReader();
    const actual_count = ttf.Face.collectionCount(reader) catch return false;
    const count: usize = @min(2, @min(@as(usize, face_count), actual_count));
    if (count == 0) return false;
    var faces: [2]ttf.Face = undefined;
    for (0..count) |i| {
        faces[i] = ttf.Face.initFace(reader, @intCast(i)) catch return false;
    }
    owner.renderer.attachExternalMincho(faces[0..count]);
    return true;
}
pub export fn nih_xy_render_init(bytes: [*]u8, length: usize) callconv(.c) bool {
    if (length < @sizeOf(Workspace) or @intFromPtr(bytes) % @alignOf(Workspace) != 0) return false;
    const owner: *Workspace = @ptrCast(@alignCast(bytes));
    const instance = &owner.renderer;
    const pack = readingPack() catch return false;
    const mincho_font = pack.font(0) catch return false;
    const gothic_font = pack.font(1) catch return false;
    instance.initSlices(mincho_font, gothic_font) catch return false;
    owner.lessons.initInPlace();
    if (pack.learningBytes() catch return false) |data| owner.lessons.bind(data) catch return false;
    return true;
}
pub export fn nih_xy_render_learning(bytes: [*]u8) callconv(.c) *learning.Session {
    const owner: *Workspace = @ptrCast(@alignCast(bytes));
    return &owner.lessons;
}
pub export fn nih_xy_render(request: *const protocol.Request) callconv(.c) bool {
    const owner: *Workspace = @ptrCast(@alignCast(request.workspace));
    const instance = &owner.renderer;
    if (request.navigation) |nav| {
        const pack = readingPack() catch return false;
        (if (request.portrait != 0) reading.renderPortrait(instance, request, pack) else reading.render(instance, request, pack)) catch |err| {
            nav.error_code = @intFromError(err);
            return false;
        };
    } else if (request.portrait != 0) {
        instance.renderPortrait(request) catch return false;
    } else instance.render(request) catch return false;
    return true;
}

/// CPU0 foreground-stack caller must keep the terminal view immutable until return.
pub export fn nih_xy_render_terminal(request: *const protocol.Request, view: *const protocol.TerminalView) callconv(.c) bool {
    const term = @import("terminal_adapter");
    if (@intFromPtr(view.cells) % @alignOf(term.Cell) != 0) return false;
    const typed = term.TermView{ .cols = view.cols, .rows = view.rows, .cursor_col = view.cursor_col, .cursor_row = view.cursor_row, .cursor_visible = view.cursor_visible, .cells = @ptrCast(@alignCast(view.cells)) };
    const owner: *Workspace = @ptrCast(@alignCast(request.workspace));
    owner.renderer.renderTerminal(request, &typed) catch return false;
    return true;
}

test "inline IME renders without mutating document in horizontal and vertical views" {
    const std = @import("std");
    const config_module = @import("view_config");
    const instance = try std.testing.allocator.create(session.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const pixels = try std.testing.allocator.alloc(u8, 720 * 1280 * 2);
    defer std.testing.allocator.free(pixels);
    var config = config_module.Config{};
    const text = "日本語";
    const preedit = "▼漢字";
    const candidates = [_]protocol.ImeCandidate{
        .{ .text = "漢字", .length = "漢字".len },
        .{ .text = "幹事", .length = "幹事".len },
    };
    var request = protocol.Request{ .workspace = instance, .frame = pixels.ptr, .frame_length = pixels.len, .config = &config, .text = text.ptr, .text_length = text.len, .cursor = "日本".len, .status = "", .status_length = 0, .show_cursor = 1 };
    var touch_map = protocol.TouchMap{};
    for (0..2) |axis| {
        config.style.axis = @intCast(axis);
        request.preedit_length = 0;
        request.candidate_count = 0;
        request.touch_map = &touch_map;
        try instance.render(&request);
        try std.testing.expectEqual(@as(u8, 1), touch_map.valid);
        try std.testing.expect(touch_map.glyph_count >= 3);
        try std.testing.expectEqual(@as(u8, @intCast(axis)), touch_map.axis);
        const plain_hash = std.hash.Wyhash.hash(0, pixels);
        request.preedit = preedit;
        request.preedit_length = preedit.len;
        try instance.render(&request);
        const composed_hash = std.hash.Wyhash.hash(0, pixels);
        try std.testing.expect(plain_hash != composed_hash);
        request.candidates = &candidates;
        request.candidate_count = candidates.len;
        try instance.render(&request);
        try std.testing.expectEqual(@as(u8, candidates.len), touch_map.popup_count);
        try std.testing.expect(touch_map.popup_row_h == 28);
        const first_hash = std.hash.Wyhash.hash(0, pixels);
        try std.testing.expect(first_hash != composed_hash);
        request.candidate_selected = 1;
        try instance.render(&request);
        try std.testing.expect(first_hash != std.hash.Wyhash.hash(0, pixels));
        try std.testing.expectEqualStrings("日本語", text);
        request.candidate_selected = 0;
    }
}

test "boot faces render Japanese spaces missing glyphs and live view settings" {
    const std = @import("std");
    const config_module = @import("view_config");
    const instance = try std.testing.allocator.create(session.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const pixels = try std.testing.allocator.alloc(u8, 720 * 1280 * 2);
    defer std.testing.allocator.free(pixels);
    var config = config_module.Config{};
    const sample = "日本語 あいうえお ABC\n青空文庫 𠮷";
    var request = protocol.Request{ .workspace = instance, .frame = pixels.ptr, .frame_length = pixels.len, .config = &config, .text = sample.ptr, .text_length = sample.len, .cursor = sample.len, .status = "(view/set! #:size 36)", .status_length = "(view/set! #:size 36)".len, .show_cursor = 1 };
    for ([_]u8{ 8, 24, 36, 64, 96 }) |size| {
        for (0..2) |style| {
            config.style.style_id = @intCast(style);
            config.style.body_px = size;
            config.style.axis = @intCast(style);
            try instance.render(&request);
            try std.testing.expect(instance.cache.bitmap_misses > 0);
        }
    }
    const viewport = @import("viewport_layout");
    const adapter = @import("render_adapter.zig");
    var paragraph_glyphs: [8]viewport.PlacedGlyph = @splat(.{});
    const paragraph_view = viewport.ViewStyle{};
    const paragraphs = try viewport.layoutParagraph(8, 64, 1, session.Cache, &instance.cache, .{ .faces = instance.faces[0..1] }, paragraph_view, "A\n\n", "", &.{}, &instance.scratch, &paragraph_glyphs);
    const paragraph_caret = adapter.computeCursorRect(paragraph_view, paragraphs, 3);
    try std.testing.expectEqual(@as(i32, paragraph_view.margin_y_px) + paragraph_view.ruby_px + 2 * (@as(i32, paragraph_view.body_px) + paragraph_view.ruby_px + paragraph_view.line_gap_px), paragraph_caret.y_px);
    var long_text: [2048]u8 = @splat('A');
    for (&long_text, 0..) |*c, i| if (i % 32 == 31) {
        c.* = '\n';
    };
    request.text = &long_text;
    request.text_length = long_text.len;
    request.cursor = long_text.len;
    for (0..2) |axis| {
        config.style.axis = @intCast(axis);
        config.style.body_px = 96;
        try instance.render(&request);
    }
    const ruby_spans = [_]protocol.RubySpan{.{ .base_start = 2040, .base_end = 2043, .ruby_start = 0, .ruby_end = 1 }};
    request.ruby_text = "B";
    request.ruby_text_length = 1;
    request.ruby_spans = &ruby_spans;
    request.ruby_count = 1;
    config.style.body_px = 25;
    for (0..2) |axis| {
        config.style.axis = @intCast(axis);
        @memset(std.mem.asBytes(&instance.placed), 0);
        try instance.render(&request);
        var ruby_glyphs: usize = 0;
        for (instance.placed) |g| if (g.run == 1) {
            ruby_glyphs += 1;
        };
        try std.testing.expect(ruby_glyphs > 0);
    }
    request.ruby_count = 0;
    try config.set("foreground", .{ .number = 0x123456 });
    try config.set("background", .{ .number = 0xabcdef });
    request.text_length = 0;
    request.cursor = 0;
    try instance.render(&request);
    const expected = @import("render_adapter.zig").rgb565(0xab, 0xcd, 0xef);
    try std.testing.expectEqual(expected, std.mem.readInt(u16, pixels[0..2], .little));
}

test "native rotated scanout and desktop logical presentation match every pixel" {
    const std = @import("std");
    const instance = try std.testing.allocator.create(session.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const byte_count = 1280 * 720 * 2;
    const native = try std.testing.allocator.alloc(u8, byte_count + 16);
    defer std.testing.allocator.free(native);
    const logical = try std.testing.allocator.alloc(u8, byte_count + 16);
    defer std.testing.allocator.free(logical);
    @memset(native, 0xa5);
    @memset(logical, 0xa5);
    var config = @import("view_config").Config{};
    config.style.body_px = 25;
    config.style.ruby_px = 6;
    config.style.line_gap_px = 0;
    const text = "ASCII: 0123456789 ilMW () []\n日本語表示 あいうえお";
    const status = "xy / *scratch*  Source Code Pro";
    const ruby_spans = [_]protocol.RubySpan{.{ .base_start = 29, .base_end = 38, .ruby_start = 0, .ruby_end = "にほんご".len }};
    var request = protocol.Request{ .workspace = instance, .frame = native.ptr, .frame_length = byte_count, .config = &config, .text = text.ptr, .text_length = text.len, .cursor = text.len, .status = status.ptr, .status_length = status.len, .show_cursor = 1, .ruby_text = "にほんご", .ruby_text_length = "にほんご".len, .ruby_spans = &ruby_spans, .ruby_count = 1 };
    request.keyboard = 1;
    request.reserved_bottom_px = @import("soft_keyboard.zig").height;
    for (0..2) |axis| {
        config.style.axis = @intCast(axis);
        request.frame = native.ptr;
        try instance.render(&request);
        request.frame = logical.ptr;
        try instance.renderLogical(&request, 1280, 720, 2560);
        for (0..720) |y| for (0..1280) |x| {
            const physical = (1279 - x) * 1440 + y * 2;
            const desktop = y * 2560 + x * 2;
            try std.testing.expectEqualSlices(u8, native[physical..][0..2], logical[desktop..][0..2]);
        };
    }
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), native[byte_count..]);
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), logical[byte_count..]);
}

test "portrait document and keyboard render into the unrotated panel" {
    const std = @import("std");
    const keyboard = @import("soft_keyboard.zig");
    const instance = try std.testing.allocator.create(session.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const size = 720 * 1280 * 2;
    const panel = try std.testing.allocator.alloc(u8, size + 16);
    defer std.testing.allocator.free(panel);
    const logical = try std.testing.allocator.alloc(u8, size + 16);
    defer std.testing.allocator.free(logical);
    @memset(panel, 0xa5);
    @memset(logical, 0xa5);
    var config = @import("view_config").Config{};
    const sample = "portrait keyboard / テスト";
    const status = "xy / RAM";
    var request = protocol.Request{ .workspace = instance, .frame = panel.ptr, .frame_length = size, .config = &config, .text = sample.ptr, .text_length = sample.len, .cursor = sample.len, .status = status.ptr, .status_length = status.len, .show_cursor = 1, .reserved_bottom_px = @intCast(keyboard.geometry(.portrait).keyboardHeight()), .keyboard = 1 };
    try instance.renderPortrait(&request);
    request.frame = logical.ptr;
    try instance.renderLogical(&request, 720, 1280, 1440);
    try std.testing.expectEqualSlices(u8, panel, logical);
    const g = keyboard.geometry(.portrait);
    const pos = (@as(usize, g.top()) + 10) * 1440 + 10 * 2;
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, panel[pos..][0..2], .little));
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), panel[size..]);
}

test "portrait home paints the same cards that touch navigation selects" {
    const std = @import("std");
    const navmod = @import("navigation.zig");
    const instance = try std.testing.allocator.create(reading.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const pixels = try std.testing.allocator.alloc(u8, 720 * 1280 * 2 + 16);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0xa5);
    var nav = navmod.State{};
    nav.home();
    var config = @import("view_config").Config{};
    var request = protocol.Request{ .workspace = instance, .navigation = &nav, .frame = pixels.ptr, .frame_length = pixels.len - 16, .config = &config, .text = "", .text_length = 0, .cursor = 0, .status = "", .status_length = 0, .show_cursor = 0, .portrait = 1 };
    try reading.renderPortraitHome(instance, &request);
    const N = navmod.State;
    const y = N.portrait_home_top + N.portrait_home_pitch + 5;
    const x = N.portrait_home_x + 5;
    const index = @as(usize, y) * 1440 + @as(usize, x) * 2;
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, pixels[index..][0..2], .little));
    nav.touchPortraitHome(x, y);
    try std.testing.expectEqual(navmod.Screen.files, nav.screen);
    try std.testing.expectError(error.UnsupportedOrientation, reading.renderPortraitHome(instance, &request));
    nav.touchPortrait(N.files_books_portrait_x + 5, N.files_books_portrait_y + 5, &config);
    try std.testing.expectEqual(navmod.Screen.reading, nav.screen);
    try std.testing.expectEqual(@as(u8, 0), nav.book);
    nav.home();
    try reading.renderPortraitHome(instance, &request);
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), pixels[pixels.len - 16 ..]);
}

test "portrait card scene renders synthetic data and returns on touch" {
    const std = @import("std");
    const navmod = @import("navigation.zig");
    const instance = try std.testing.allocator.create(reading.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    var raw: [100]u8 = @splat(0);
    @memcpy(raw[0..8], "XYREAD01");
    for ([_]struct { at: usize, value: u32 }{ .{ .at = 8, .value = 1 }, .{ .at = 12, .value = raw.len }, .{ .at = 16, .value = 1 }, .{ .at = 20, .value = 64 } }) |item| std.mem.writeInt(u32, raw[item.at..][0..4], item.value, .little);
    const pack = try catalog.Pack.init(&raw);
    const pixels = try std.testing.allocator.alloc(u8, 720 * 1280 * 2 + 16);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0xa5);
    var nav = navmod.State{};
    nav.screen = .card_view;
    nav.return_screen = .home;
    nav.card.valid = true;
    @memcpy(nav.card.name[0..4], "Test");
    nav.card.name_len = 4;
    var config = @import("view_config").Config{};
    const request = protocol.Request{ .workspace = instance, .navigation = &nav, .frame = pixels.ptr, .frame_length = pixels.len - 16, .config = &config, .text = "", .text_length = 0, .cursor = 0, .status = "", .status_length = 0, .show_cursor = 0, .portrait = 1 };
    try reading.renderPortrait(instance, &request, pack);
    const index = 50 * 1440 + 30 * 2;
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, pixels[index..][0..2], .little));
    nav.touchPortrait(100, 400, &config);
    try std.testing.expectEqual(navmod.Screen.home, nav.screen);
    nav.screen = .ssh;
    try reading.renderPortrait(instance, &request, pack);
    try reading.render(instance, &request, pack);
    nav.ssh_failure = .host_key_mismatch;
    try reading.renderPortrait(instance, &request, pack);
    try reading.render(instance, &request, pack);
    nav.ssh_failure = .connection_failed;
    try reading.renderPortrait(instance, &request, pack);
    try reading.render(instance, &request, pack);
    nav.ssh_failure = .none;
    for ([_]navmod.SshProgress{ .preparing, .connecting, .closing }) |progress| {
        nav.ssh_progress = progress;
        try reading.renderPortrait(instance, &request, pack);
        try reading.render(instance, &request, pack);
    }
    var private_view = protocol.PrivateInputView{ .field = 4, .secret_length = 3, .invalid = 1, .text = "", .text_length = 0 };
    var private_request = request;
    private_request.private_input = &private_view;
    private_request.keyboard = 1;
    try reading.renderPortrait(instance, &private_request, pack);
    try reading.render(instance, &private_request, pack);
    private_view.text = "S";
    private_view.text_length = 1;
    try std.testing.expectError(error.Range, reading.renderPortrait(instance, &private_request, pack));
    try std.testing.expectError(error.Range, reading.render(instance, &private_request, pack));
    nav.screen = .wifi;
    private_view = .{ .field = 1, .secret_length = 8, .invalid = 0, .text = "", .text_length = 0 };
    try reading.renderPortrait(instance, &private_request, pack);
    try reading.render(instance, &private_request, pack);
    private_view.text = "x";
    private_view.text_length = 1;
    try std.testing.expectError(error.Range, reading.renderPortrait(instance, &private_request, pack));
    try std.testing.expectError(error.Range, reading.render(instance, &private_request, pack));
    nav.screen = .files;
    nav.file_list_state = .ready;
    nav.file_count = 2;
    @memcpy(nav.files[0].name[0..8], "note.txt");
    nav.files[0].name_len = 8;
    @memcpy(nav.files[1].name[0..10], "メモ.txt");
    nav.files[1].name_len = 10;
    @memcpy(nav.doc_name[0..8], "note.txt");
    nav.doc_name_len = 8;
    nav.doc_dirty = true;
    try reading.renderPortrait(instance, &request, pack);
    try reading.render(instance, &request, pack);
    nav.file_input_active = true;
    @memcpy(nav.file_input[0..8], "note.txt");
    nav.file_input_len = 8;
    var files_kb_req = request;
    files_kb_req.keyboard = 1;
    try reading.renderPortrait(instance, &files_kb_req, pack);
    try reading.render(instance, &files_kb_req, pack);
    nav.home();
    nav.wifi_status = .connected;
    nav.wifi_ip = 0xc0a80122;
    nav.file_input_active = false;
    const preview_body = "一行目の日本語テキスト\n二行目のメモ";
    var home_req = request;
    home_req.text = preview_body.ptr;
    home_req.text_length = preview_body.len;
    try reading.render(instance, &home_req, pack);
    nav.screen = .console;
    const repl_log = "> (+ 20 22)\n42\n! Error\n# help\n";
    const repl_in = "(ls)";
    var repl_req = request;
    repl_req.text = repl_log.ptr;
    repl_req.text_length = repl_log.len;
    repl_req.status = repl_in.ptr;
    repl_req.status_length = repl_in.len;
    repl_req.keyboard = 1;
    repl_req.reserved_bottom_px = @intCast(@import("soft_keyboard.zig").height);
    try reading.render(instance, &repl_req, pack);
    repl_req.reserved_bottom_px = @intCast(@import("soft_keyboard.zig").geometry(.portrait).keyboardHeight());
    try reading.renderPortrait(instance, &repl_req, pack);
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), pixels[pixels.len - 16 ..]);
}

test "terminal renderer preserves cell colors and cursor on both orientations" {
    const std = @import("std");
    const term = @import("terminal_adapter");
    const instance = try std.testing.allocator.create(session.Session);
    defer std.testing.allocator.destroy(instance);
    try instance.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    const pixels = try std.testing.allocator.alloc(u8, 720 * 1280 * 2);
    defer std.testing.allocator.free(pixels);
    var cells: [80 * 24]term.Cell = @splat(.{ .codepoint = ' ', .fg_rgb565 = 0xffff, .bg_rgb565 = 0 });
    cells[0] = .{ .codepoint = ' ', .fg_rgb565 = 0x07e0, .bg_rgb565 = 0xf800 };
    cells[1] = .{ .codepoint = 'A', .fg_rgb565 = 0xffff, .bg_rgb565 = 0x001f };
    cells[2] = .{ .codepoint = 'W', .fg_rgb565 = 0xffff, .bg_rgb565 = 0xf800 };
    cells[3] = .{ .codepoint = ' ', .fg_rgb565 = 0x07e0, .bg_rgb565 = 0x001f, .flags = 2 };
    var view = term.TermView{ .cols = 80, .rows = 24, .cursor_col = 0, .cursor_row = 0, .cells = &cells };
    var config = @import("view_config").Config{};
    var req = protocol.Request{ .workspace = instance, .frame = pixels.ptr, .frame_length = pixels.len, .config = &config, .text = "", .text_length = 0, .cursor = 0, .status = "", .status_length = 0, .show_cursor = 0, .portrait = 1 };
    try instance.renderTerminal(&req, &view);
    // Portrait cells are 9x18; the final two rows carry the cursor.
    try std.testing.expectEqual(@as(u16, 0xf800), std.mem.readInt(u16, pixels[(10 * 720 + 4) * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x07e0), std.mem.readInt(u16, pixels[(17 * 720 + 4) * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x001f), std.mem.readInt(u16, pixels[(16 * 720 + 17) * 2 ..][0..2], .little));
    for (0..16) |y| for (27..36) |x| {
        try std.testing.expectEqual(@as(u16, 0x001f), std.mem.readInt(u16, pixels[(y * 720 + x) * 2 ..][0..2], .little));
    };
    try std.testing.expectEqual(@as(u16, 0x07e0), std.mem.readInt(u16, pixels[(16 * 720 + 30) * 2 ..][0..2], .little));
    req.status = "SSH / Buffer full";
    req.status_length = "SSH / Buffer full".len;
    try instance.renderTerminal(&req, &view);
    try std.testing.expectEqual(@as(u16, 0x2104), std.mem.readInt(u16, pixels[(1279 * 720 + 719) * 2 ..][0..2], .little));
    req.status_length = 0;
    req.portrait = 0;
    try instance.renderTerminal(&req, &view);
    // Landscape is rotated onto the physical portrait framebuffer.
    try std.testing.expectEqual(@as(u16, 0xf800), std.mem.readInt(u16, pixels[((1279 - 4) * 720 + 10) * 2 ..][0..2], .little));
    view.cols = 81;
    try std.testing.expectError(error.Geometry, instance.renderTerminal(&req, &view));
    view.cols = 80;
    cells[2].codepoint = 0x1fffff; // Malformed remote Unicode is replaced.
    try instance.renderTerminal(&req, &view);
    const owner = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(owner);
    try owner.renderer.init(ttf.SliceReader.fromSlice(&mincho), ttf.SliceReader.fromSlice(&gothic));
    req.workspace = owner;
    var borrowed = protocol.TerminalView{ .cols = view.cols, .rows = view.rows, .cursor_col = view.cursor_col, .cursor_row = view.cursor_row, .cursor_visible = view.cursor_visible, .cells = @ptrCast(view.cells) };
    try std.testing.expect(nih_xy_render_terminal(&req, &borrowed));
    borrowed.cells = @ptrFromInt(@intFromPtr(borrowed.cells) + 1);
    try std.testing.expect(!nih_xy_render_terminal(&req, &borrowed));
}
