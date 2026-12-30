//! Shared TrueType viewport session. Caller owns memory and font readers.
const std = @import("std");
const layout = @import("viewport_layout");
const adapter = @import("render_adapter.zig");
const rotated = @import("rotated_surface");
pub const protocol = @import("render_protocol.zig");
const document = @import("document.zig");
const keyboard = @import("soft_keyboard.zig");
pub const Cache = layout.ttf.TwoTierCache(24, 1024, 48, 128 * 128);
pub const Session = SizedSession(256);

pub fn SizedSession(comptime page_capacity: usize) type {
    return struct {
        cache: Cache,
        faces: [3]layout.ttf.Face,
        book_face: layout.ttf.Face,
        scratch: [32768]u8,
        placed: [page_capacity]layout.PlacedGlyph,
        status_placed: [128]layout.PlacedGlyph,
        composed_text: [4224]u8,
        composed_spans: [64]protocol.RubySpan,
        // Hosts can supply paged complete fonts; embedded targets use ROM faces.
        external_mincho: ?layout.ttf.Family,
        external_gothic: ?layout.ttf.Family,
        external_mincho_faces: [3]layout.ttf.Face,
        external_mincho_count: u8,
        active_weight: u16,
        owned_font_slices: [2][]const u8,
        frames: u32,
        glyphs: u32,
        placed_count: u32,

        pub fn init(self: *@This(), mincho: layout.ttf.SliceReader, gothic: layout.ttf.SliceReader) !void {
            // Cache payload is inaccessible until a slot's valid bit is set.
            @memset(std.mem.asBytes(self), 0);
            self.active_weight = 400;
            self.faces[0] = try layout.code_font.face();
            self.book_face = try layout.book_font.face();
            self.faces[1] = try layout.ttf.Face.init(mincho);
            self.faces[2] = try layout.ttf.Face.init(gothic);
        }
        /// SliceReader stores a pointer to a slice descriptor, not its payload.
        /// Keep those descriptors in this stable owner, never on a caller stack.
        pub fn initSlices(self: *@This(), mincho: []const u8, gothic: []const u8) !void {
            @memset(std.mem.asBytes(self), 0);
            self.active_weight = 400;
            self.owned_font_slices = .{ mincho, gothic };
            self.faces[0] = try layout.code_font.face();
            self.book_face = try layout.book_font.face();
            self.faces[1] = try layout.ttf.Face.init(layout.ttf.SliceReader.fromSlice(&self.owned_font_slices[0]));
            self.faces[2] = try layout.ttf.Face.init(layout.ttf.SliceReader.fromSlice(&self.owned_font_slices[1]));
        }
        /// Attach 1 or 2 external variable Mincho faces (e.g. Bunsen MJ/GJ on SD)
        /// behind the embedded monospace face.
        pub fn attachExternalMincho(self: *@This(), faces: []const layout.ttf.Face) void {
            if (faces.len == 0 or faces.len > 2) return;
            self.external_mincho_faces[0] = self.faces[0];
            for (faces, 0..) |f, i| {
                self.external_mincho_faces[1 + i] = f;
                if (self.external_mincho_faces[1 + i].has_wght) {
                    self.external_mincho_faces[1 + i].setWeight(self.active_weight) catch {
                        self.external_mincho_faces[1 + i].wght_norm = 0;
                    };
                }
            }
            self.external_mincho_count = @intCast(1 + faces.len);
            self.external_mincho = .{ .faces = self.external_mincho_faces[0..self.external_mincho_count] };
            @memset(std.mem.asBytes(&self.cache), 0);
        }
        pub inline fn applyWeight(self: *@This(), weight: u16) void {
            const w: u16 = if (weight < 300) 300 else if (weight > 700) 700 else weight;
            if (w == self.active_weight) return;
            var ok = true;
            for (self.external_mincho_faces[0..self.external_mincho_count]) |*face| {
                if (face.has_wght) face.setWeight(w) catch {
                    ok = false;
                };
            }
            for (self.faces[1..3]) |*face| {
                if (face.has_wght) face.setWeight(w) catch {
                    ok = false;
                };
            }
            if (ok) {
                @memset(std.mem.asBytes(&self.cache), 0);
                self.active_weight = w;
            }
        }
        pub fn render(self: *@This(), request: *const protocol.Request) !void {
            const physical = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
            const target = rotated.Rotated.init(physical);
            try self.renderInto(request, target);
            try self.renderKeyboard(request, target);
        }
        /// Paint a borrowed terminal view synchronously into the same target as
        /// the document renderer. The caller keeps cells immutable until return.
        pub fn renderTerminal(self: *@This(), request: *const protocol.Request, view: anytype) !void {
            const physical = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
            if (request.portrait != 0) {
                try self.paintTerminal(request, view, physical);
                try self.renderKeyboard(request, physical);
            } else {
                const target = rotated.Rotated.init(physical);
                try self.paintTerminal(request, view, target);
                try self.renderKeyboard(request, target);
            }
        }
        fn paintTerminal(self: *@This(), request: *const protocol.Request, view: anytype, target: anytype) !void {
            if (view.cols == 0 or view.rows == 0 or view.cols > 80 or view.rows > 24) return error.Geometry;
            const width: u32 = @intCast(target.width);
            const height: u32 = @intCast(target.height);
            const keyboard_top = height -| request.reserved_bottom_px;
            const status_height: u32 = if (request.status_length == 0) 0 else 20;
            const usable = keyboard_top -| status_height;
            const cell_w = width / view.cols;
            const cell_h = @min(usable / view.rows, cell_w * 2);
            if (cell_w < 8 or cell_h < 8) return error.Geometry;
            const px_size: u8 = @intCast(@min(32, @min((cell_w * 5) / 3, cell_h)));
            _ = target.fillRect(0, 0, width, height, 0);
            // Paint all backgrounds first so adjacent glyphs never erase each other.
            for (0..view.rows) |row| for (0..view.cols) |col| {
                const cell = view.cells[row * view.cols + col];
                _ = target.fillRect(@intCast(col * cell_w), @intCast(row * cell_h), cell_w, cell_h, cell.bg_rgb565);
            };
            const family = layout.ttf.Family{ .faces = self.faces[0..2] };
            for (0..view.rows) |row| for (0..view.cols) |col| {
                const cell = view.cells[row * view.cols + col];
                if (cell.codepoint == 0 or cell.codepoint == ' ') continue;
                const cp: u21 = @intCast(if (cell.codepoint > 0x10ffff or (cell.codepoint >= 0xd800 and cell.codepoint <= 0xdfff)) 0xfffd else cell.codepoint);
                const glyph = try self.cache.getOrRender(family, 0, cp, 0, px_size, false, &self.scratch);
                if (glyph.metrics.width == 0 or glyph.metrics.height == 0) continue;
                const x0: i32 = @intCast(col * cell_w);
                const y0: i32 = @intCast(row * cell_h);
                const gx = x0 + glyph.metrics.left_px;
                const gy = y0 + @as(i32, px_size) - glyph.metrics.top_px;
                const left = @max(x0, gx);
                const top = @max(y0, gy);
                const right = @min(x0 + @as(i32, @intCast(cell_w)), gx + @as(i32, glyph.metrics.width));
                const bottom = @min(y0 + @as(i32, @intCast(cell_h)), gy + @as(i32, glyph.metrics.height));
                if (left >= right or top >= bottom) continue;
                const clipped_w: usize = @intCast(right - left);
                const clipped_h: usize = @intCast(bottom - top);
                const source_x: usize = @intCast(left - gx);
                const source_y: usize = @intCast(top - gy);
                const source_stride: usize = glyph.metrics.width;
                if (clipped_w * clipped_h > self.scratch.len) return error.Geometry;
                for (0..clipped_h) |y| {
                    const from = (source_y + y) * source_stride + source_x;
                    @memcpy(self.scratch[y * clipped_w ..][0..clipped_w], glyph.alpha[from..][0..clipped_w]);
                }
                const mask = adapter.surface.Mask{ .bytes = self.scratch[0 .. clipped_w * clipped_h], .width = clipped_w, .height = clipped_h, .stride = clipped_w };
                _ = target.blit(mask, left, top, cell.fg_rgb565);
            };
            for (0..view.rows) |row| for (0..view.cols) |col| {
                const cell = view.cells[row * view.cols + col];
                if (cell.flags & 2 != 0) _ = target.fillRect(@intCast(col * cell_w), @intCast((row + 1) * cell_h - 2), cell_w, 1, cell.fg_rgb565);
            };
            if (view.cursor_visible and view.cursor_col < view.cols and view.cursor_row < view.rows) {
                const cell = view.cells[@as(usize, view.cursor_row) * view.cols + view.cursor_col];
                _ = target.fillRect(@intCast(@as(usize, view.cursor_col) * cell_w), @intCast((@as(usize, view.cursor_row) + 1) * cell_h - 2), cell_w, 2, cell.fg_rgb565);
            }
            if (status_height != 0) {
                _ = target.fillRect(0, @intCast(usable), width, status_height, 0x2104);
                var pen: i32 = 4;
                for (request.status[0..@min(request.status_length, 384)]) |byte| {
                    if (byte < 32 or byte >= 127) continue;
                    const glyph = try self.cache.getOrRender(family, 0, byte, 0, 16, false, &self.scratch);
                    if (pen + 16 > @as(i32, @intCast(width))) break;
                    const mask = adapter.surface.Mask{ .bytes = glyph.alpha, .width = glyph.metrics.width, .height = glyph.metrics.height, .stride = glyph.metrics.width };
                    _ = target.blit(mask, pen + glyph.metrics.left_px, @as(i32, @intCast(usable)) + 16 - glyph.metrics.top_px, 0xffff);
                    pen += @divTrunc(glyph.metrics.x_advance_26_6 + 32, 64);
                }
            }
        }
        /// Portrait document rendering into the panel's unrotated 720x1280 surface.
        pub fn renderPortrait(self: *@This(), request: *const protocol.Request) !void {
            const target = adapter.surface.Surface.init(request.frame[0..request.frame_length], 720, 1280, 1440) orelse return error.Geometry;
            try self.renderInto(request, target);
            try self.renderKeyboard(request, target);
        }
        pub fn renderLogical(self: *@This(), request: *const protocol.Request, width: u32, height: u32, stride: u32) !void {
            const target = adapter.surface.Surface.init(request.frame[0..request.frame_length], width, height, stride) orelse return error.Geometry;
            try self.renderInto(request, target);
            try self.renderKeyboard(request, target);
        }
        pub fn renderKeyboard(self: *@This(), request: *const protocol.Request, target: anytype) !void {
            if (request.keyboard == 0) return;
            const state = keyboard.State{ .symbols = request.keyboard >= 3, .shift = request.keyboard == 2 or request.keyboard == 4 };
            const orientation: keyboard.Orientation = if (target.width == 720 and target.height == 1280) .portrait else .landscape;
            const geometry = keyboard.geometry(orientation);
            _ = target.fillRect(0, @intCast(geometry.top()), geometry.width, geometry.keyboardHeight(), 0xce79);
            var rects: [keyboard.max_keys]keyboard.KeyRect = undefined;
            const family = layout.ttf.Family{ .faces = self.faces[0..1] };
            for (keyboard.layoutIn(&rects, state, orientation)) |rect| {
                const special = rect.label < 32 or rect.label == ' ';
                const active = (rect.label == keyboard.label_shift and state.shift) or (rect.label == keyboard.label_ime and request.ime_active != 0);
                _ = target.fillRect(@intCast(rect.x + 3), @intCast(rect.y + 3), rect.w - 6, rect.h - 6, if (active) 0x8d1f else if (special) 0xa534 else 0xffff);
                var one = [1]u8{rect.label};
                const text: []const u8 = switch (rect.label) {
                    keyboard.label_backspace => "Bksp",
                    keyboard.label_enter => "Enter",
                    keyboard.label_escape => "Esc",
                    keyboard.label_dismiss => "Hide",
                    keyboard.label_shift => "Shift",
                    keyboard.label_symbols => if (state.symbols) "ABC" else "123",
                    keyboard.label_ime => if (request.ime_active != 0) "JP" else "EN",
                    keyboard.label_left => "<",
                    keyboard.label_right => ">",
                    keyboard.label_space => "Space",
                    else => &one,
                };
                const size: u8 = if (text.len > 1) 20 else 28;
                var width: i32 = 0;
                for (text) |c| {
                    const glyph = try self.cache.getOrRender(family, 0, c, 0, size, false, &self.scratch);
                    width += @divTrunc(glyph.metrics.x_advance_26_6 + 32, 64);
                }
                var pen: i32 = @as(i32, @intCast(rect.x)) + @divTrunc(@as(i32, @intCast(rect.w)) - width, 2);
                const baseline: i32 = @as(i32, @intCast(rect.y)) + @divTrunc(@as(i32, @intCast(rect.h)) - size, 2) + @divTrunc(@as(i32, size) * 880 + 512, 1024);
                for (text) |c| {
                    const glyph = try self.cache.getOrRender(family, 0, c, 0, size, false, &self.scratch);
                    const mask = adapter.surface.Mask{ .bytes = glyph.alpha, .width = glyph.metrics.width, .height = glyph.metrics.height, .stride = glyph.metrics.width };
                    _ = target.blit(mask, pen + glyph.metrics.left_px, baseline - glyph.metrics.top_px, 0x18e3);
                    pen += @divTrunc(glyph.metrics.x_advance_26_6 + 32, 64);
                }
            }
        }
        /// Bounded UI text has no editor caret window or status row. Share the
        /// font family/cache/shaper/compositor while retaining every label glyph.
        pub fn renderLabel(self: *@This(), request: *const protocol.Request, width: u32, height: u32, stride: u32, centered: bool) !void {
            if (request.text_length > 128) return error.Capacity;
            const target = adapter.surface.Surface.init(request.frame[0..request.frame_length], width, height, stride) orelse return error.Geometry;
            var style = request.config.style;
            style.viewport_width_px = @intCast(width);
            style.viewport_height_px = @intCast(height);
            style.ruby_px = 0;
            style.ruby_gap_px = 0;
            style.margin_x_px = 0;
            const faces = [_]layout.ttf.Face{ self.faces[0], self.faces[@as(usize, style.style_id) + 1] };
            self.applyWeight(request.config.appearance.weight);
            const family = (if (style.style_id == 0) self.external_mincho else self.external_gothic) orelse layout.ttf.Family{ .faces = &faces };
            const list = try layout.layoutParagraph(page_capacity, 4096, 1024, Cache, &self.cache, family, style, request.text[0..request.text_length], "", &.{}, &self.scratch, &self.placed);
            if (centered) {
                var right: i32 = 0;
                for (list) |g| right = @max(right, g.cell_x_px + @as(i32, g.advance_px));
                const dx = @divTrunc(@as(i32, @intCast(width)) - right, 2);
                if (dx > 0) for (list) |*g| {
                    g.cell_x_px += dx;
                    g.bitmap_x_px += dx;
                };
            }
            const stats = try adapter.paintSurfaceRgb565(Cache, target, &self.cache, family, style, adapter.ThemePalette.fromAppearance(request.config.appearance), list, null, request.config.appearance.linear_blend, &self.scratch);
            self.glyphs = @intCast(stats.glyphs_blitted);
            self.frames +%= 1;
        }
        fn renderInto(self: *@This(), request: *const protocol.Request, target: anytype) !void {
            if (request.page_mode == 0) {
                if (request.touch_map) |map| {
                    map.valid = 0;
                    map.popup_count = 0;
                    map.glyph_count = 0;
                }
            }
            const screen_width: u16 = @intCast(target.width);
            if (request.reserved_bottom_px >= target.height) return error.Geometry;
            const screen_height: u16 = @intCast(target.height - request.reserved_bottom_px);
            const config = request.config.*;
            self.applyWeight(config.appearance.weight);
            var style = config.style;
            style.viewport_width_px = screen_width;
            const status_height = @as(u16, style.body_px) + 2 * @as(u16, config.appearance.status_padding);
            if (status_height >= screen_height) return error.Geometry;
            style.viewport_height_px = screen_height - status_height;
            if (@as(u32, style.margin_x_px) * 2 + style.body_px >= screen_width or
                @as(u32, style.margin_y_px) * 2 + style.body_px >= style.viewport_height_px) return error.ViewportTooSmall;
            const family_faces = [_]layout.ttf.Face{ self.faces[0], self.faces[@as(usize, style.style_id) + 1] };
            var family = (if (style.style_id == 0) self.external_mincho else self.external_gothic) orelse layout.ttf.Family{ .faces = &family_faces };
            const book_faces = [_]layout.ttf.Face{ self.book_face, family_faces[1] };
            if (request.book_prose != 0) {
                family = .{ .faces = &book_faces, .code_faces = family.faces };
                style.style_id = 2 + style.style_id * 2;
                style.ruby_px = 0;
                style.line_gap_px = @min(style.line_gap_px, @max(2, style.body_px / 5));
            }
            if (request.code_count > 64) return error.Capacity;
            const code_spans = if (request.code_spans) |p| p[0..request.code_count] else if (request.code_count == 0) &.{} else return error.Range;
            const source = request.text[0..request.text_length];
            if (source.len > 4096 or request.preedit_length > 128) return error.Capacity;
            if (!std.unicode.utf8ValidateSlice(source) or request.cursor > source.len or !document.isClusterBoundary(source, request.cursor)) return error.InvalidUtf8;
            if (request.ruby_text_length > (if (request.page_mode != 0) @as(usize, 2048) else 1024) or request.ruby_count > (if (request.page_mode != 0) @as(usize, 128) else 64)) return error.Capacity;
            const readings = request.ruby_text[0..request.ruby_text_length];
            const source_spans = if (request.ruby_spans) |ptr| ptr[0..request.ruby_count] else if (request.ruby_count == 0) &.{} else return error.Range;
            var text = source;
            var spans = source_spans;
            var render_cursor = request.cursor;
            const preedit_len = if (request.page_mode == 0) request.preedit_length else 0;
            if (preedit_len != 0) {
                const preedit = request.preedit[0..preedit_len];
                if (!std.unicode.utf8ValidateSlice(preedit)) return error.InvalidUtf8;
                @memcpy(self.composed_text[0..request.cursor], source[0..request.cursor]);
                @memcpy(self.composed_text[request.cursor..][0..preedit_len], preedit);
                @memcpy(self.composed_text[request.cursor + preedit_len ..][0 .. source.len - request.cursor], source[request.cursor..]);
                text = self.composed_text[0 .. source.len + preedit_len];
                render_cursor += preedit_len;
                var count: usize = 0;
                for (source_spans) |span| {
                    // Hide a ruby annotation intersected by the insertion point
                    // while composing; never mutate the document annotation.
                    if (span.base_start < request.cursor and span.base_end > request.cursor) continue;
                    var adjusted = span;
                    if (span.base_start >= request.cursor) {
                        adjusted.base_start += @intCast(preedit_len);
                        adjusted.base_end += @intCast(preedit_len);
                    }
                    self.composed_spans[count] = adjusted;
                    count += 1;
                }
                spans = self.composed_spans[0..count];
            }
            for (spans) |span| {
                if (span.base_start >= span.base_end or span.base_end > text.len or span.ruby_start >= span.ruby_end or span.ruby_end > readings.len) return error.Range;
                if (!document.isClusterBoundary(text, span.base_start) or !document.isClusterBoundary(text, span.base_end)) return error.InvalidUtf8;
            }
            var visible_readings: [1024]u8 = undefined;
            var annotations: [128]layout.ruby.Annotation = undefined;
            // Size the bounded window to the current typography, then halve it if
            // paragraph breaks consume more lines than the conservative cell budget.
            const inline_px: usize = if (style.axis == 0) @as(usize, screen_width) - 2 * @as(usize, style.margin_x_px) else @as(usize, style.viewport_height_px) - 2 * @as(usize, style.margin_y_px);
            const cross_px: usize = if (style.axis == 0) @as(usize, style.viewport_height_px) - 2 * @as(usize, style.margin_y_px) else @as(usize, screen_width) - 2 * @as(usize, style.margin_x_px);
            const cells = @max(1, inline_px / style.body_px);
            const lines = @max(1, cross_px / (@as(usize, style.body_px) + style.ruby_px + style.line_gap_px));
            const budget: usize = @min(240, cells * lines);
            var before: usize = @min(160, budget * 2 / 3);
            var after: usize = budget - before;
            // Scan once; repeated prevClusterStart scans would make long buffers
            // quadratic. The ring retains every possible start in the bounded window.
            var boundaries: [241]u16 = @splat(0);
            var scanned: usize = 0;
            var total: usize = 0;
            while (scanned < render_cursor) {
                scanned = try document.nextClusterEnd(text, scanned);
                total += 1;
                boundaries[total % boundaries.len] = @intCast(scanned);
            }
            var cursor: u32 = 0;
            var window_start: usize = 0;
            var window_end: usize = text.len;
            var list: []layout.PlacedGlyph = self.placed[0..0];
            if (request.page_mode != 0) {
                for (spans, 0..) |span, i| annotations[i] = .{
                    .base = .{ .start = span.base_start, .end = span.base_end },
                    .ruby = .{ .start = span.ruby_start, .end = span.ruby_end },
                };
                if (text.len > 0) list = try layout.layoutStyledParagraph(page_capacity, 4096, 2048, Cache, &self.cache, family, style, text, readings, annotations[0..spans.len], &self.scratch, &self.placed, true, code_spans);
            } else while (true) {
                const used_before: usize = @min(before, total);
                var start: usize = boundaries[(total - used_before) % boundaries.len];
                var end = render_cursor;
                var used_after: usize = 0;
                while (end != text.len and used_after < after + before - used_before) : (used_after += 1) end = try document.nextClusterEnd(text, end);
                const remaining = before + after - used_before - used_after;
                const take_before: usize = @min(total, used_before + remaining);
                start = boundaries[(total - take_before) % boundaries.len];
                cursor = @intCast(render_cursor - start);
                if (start == end) {
                    if (text.len != 0) return error.Capacity;
                    break;
                }
                // Keep a group reading with its complete base when a viewport edge
                // crosses an annotation. Closure also handles overlapping groups;
                // the layout layer still validates their semantic compatibility.
                var extended = true;
                while (extended) {
                    extended = false;
                    for (spans) |span| {
                        if (span.base_start < end and span.base_end > start) {
                            const next_start = @min(start, span.base_start);
                            const next_end = @max(end, span.base_end);
                            extended = extended or next_start != start or next_end != end;
                            start = next_start;
                            end = next_end;
                        }
                    }
                }
                cursor = @intCast(render_cursor - start);
                var reading_bytes: usize = 0;
                var annotation_count: usize = 0;
                for (spans) |span| {
                    if (span.base_start < start or span.base_end > end) continue;
                    const reading = readings[span.ruby_start..span.ruby_end];
                    if (reading.len > visible_readings.len - reading_bytes) return error.Capacity;
                    @memcpy(visible_readings[reading_bytes..][0..reading.len], reading);
                    annotations[annotation_count] = .{
                        .base = .{ .start = @intCast(span.base_start - start), .end = @intCast(span.base_end - start) },
                        .ruby = .{ .start = @intCast(reading_bytes), .end = @intCast(reading_bytes + reading.len) },
                    };
                    annotation_count += 1;
                    reading_bytes += reading.len;
                }
                list = layout.layoutParagraph(256, 4224, 1024, Cache, &self.cache, family, style, text[start..end], visible_readings[0..reading_bytes], annotations[0..annotation_count], &self.scratch, &self.placed) catch |err| switch (err) {
                    error.BlockFull, error.Capacity => {
                        before /= 2;
                        after /= 2;
                        continue;
                    },
                    else => return err,
                };
                window_start = start;
                window_end = end;
                break;
            }
            // Follow the caret in either writing direction after wrapping.
            const caret = adapter.computeCursorRect(style, list, cursor);
            const dx = if (style.axis != 0 and caret.x_px < style.margin_x_px) @as(i32, style.margin_x_px) - caret.x_px else 0;
            const bottom: i32 = @as(i32, style.viewport_height_px) - @as(i32, style.margin_y_px);
            const dy = if (style.axis == 0 and caret.y_px + style.body_px > bottom) bottom - caret.y_px - style.body_px else 0;
            for (list) |*g| {
                g.cell_x_px += dx;
                g.bitmap_x_px += dx;
                g.cell_y_px += dy;
                g.bitmap_y_px += dy;
            }
            const theme = adapter.ThemePalette.fromAppearance(config.appearance);
            self.placed_count = @intCast(list.len);
            const stats = try adapter.paintSurfaceRgb565(Cache, target, &self.cache, family, style, theme, list, if (request.show_cursor != 0) cursor else null, config.appearance.linear_blend, &self.scratch);
            self.glyphs = @intCast(stats.glyphs_blitted);
            if (preedit_len != 0 and request.candidate_count != 0) {
                if (request.candidate_count > 8 or request.candidate_selected >= request.candidate_count) return error.Range;
                const candidates = if (request.candidates) |p| p[0..request.candidate_count] else return error.Range;
                const row_height: i32 = 28;
                const popup_width: i32 = @min(@as(i32, screen_width), 280);
                const popup_height: i32 = row_height * @as(i32, request.candidate_count);
                const available_height: i32 = style.viewport_height_px;
                if (popup_height <= available_height and popup_width >= 32) {
                    const caret_x = caret.x_px + dx;
                    const caret_y = caret.y_px + dy;
                    const px = std.math.clamp(caret_x, 0, @as(i32, screen_width) - popup_width);
                    const below = caret_y + @as(i32, style.body_px) + 2;
                    const py = if (below + popup_height <= available_height) below else @max(0, caret_y - popup_height);
                    _ = target.fillRect(px, py, @intCast(popup_width), @intCast(popup_height), theme.minibuf_bg_rgb565);
                    if (request.page_mode == 0) {
                        if (request.touch_map) |map| {
                            map.popup_x = @intCast(std.math.clamp(px, -32768, 32767));
                            map.popup_y = @intCast(std.math.clamp(py, -32768, 32767));
                            map.popup_w = @intCast(popup_width);
                            map.popup_row_h = @intCast(row_height);
                            map.popup_count = request.candidate_count;
                        }
                    }
                    var popup_style = style;
                    popup_style.axis = 0;
                    popup_style.body_px = 20;
                    popup_style.ruby_px = 0;
                    popup_style.line_gap_px = 0;
                    popup_style.margin_x_px = 8;
                    popup_style.margin_y_px = 3;
                    popup_style.viewport_width_px = @intCast(popup_width);
                    popup_style.viewport_height_px = @intCast(row_height);
                    for (candidates, 0..) |candidate, index| {
                        const y = py + @as(i32, @intCast(index)) * row_height;
                        if (index == request.candidate_selected) {
                            _ = target.fillRect(px, y, 6, @intCast(row_height), theme.cursor_rgb565);
                            _ = target.fillRect(px, y + row_height - 2, @intCast(popup_width), 2, theme.cursor_rgb565);
                        }
                        var numbered: [128]u8 = undefined;
                        const prefix = [3]u8{ '1' + @as(u8, @intCast(index)), '.', ' ' };
                        const raw = candidate.text[0..candidate.length];
                        const copy_len = @min(raw.len, numbered.len - prefix.len);
                        @memcpy(numbered[0..3], &prefix);
                        @memcpy(numbered[3..][0..copy_len], raw[0..copy_len]);
                        const label_bytes = numbered[0 .. 3 + copy_len];
                        var end: usize = 0;
                        var clusters: usize = 0;
                        while (end < label_bytes.len and clusters < 13) : (clusters += 1) end = try document.nextClusterEnd(label_bytes, end);
                        const row = try layout.layoutParagraph(128, 512, 1, Cache, &self.cache, family, popup_style, label_bytes[0..end], "", &.{}, &self.scratch, &self.status_placed);
                        for (row) |g| {
                            if (g.cell_y_px > popup_style.margin_y_px) break;
                            const glyph = try self.cache.getOrRender(family, @intCast(g.style_id), @intCast(g.base_cp), @intCast(g.ivs_cp), g.px_size, false, &self.scratch);
                            const mask = adapter.surface.Mask{ .bytes = glyph.alpha, .width = glyph.metrics.width, .height = glyph.metrics.height, .stride = glyph.metrics.width };
                            _ = target.blit(mask, px + g.bitmap_x_px, y + g.bitmap_y_px, theme.minibuf_fg_rgb565);
                        }
                    }
                }
            }
            if (request.page_mode == 0) {
                if (request.touch_map) |map| {
                    map.axis = style.axis;
                    map.status_y = screen_height - status_height;
                    map.status_h = status_height;
                    map.end_byte_offset = @intCast(window_end);
                    var count: usize = 0;
                    if (preedit_len == 0) {
                        for (list) |g| {
                            if (g.run != 0) continue;
                            if (count >= map.glyphs.len) break;
                            const adv: u16 = if (g.advance_px != 0) g.advance_px else g.px_size;
                            map.glyphs[count] = .{
                                .x = @intCast(std.math.clamp(g.cell_x_px, -32768, 32767)),
                                .y = @intCast(std.math.clamp(g.cell_y_px, -32768, 32767)),
                                .w = if (style.axis == 0) adv else style.body_px,
                                .h = if (style.axis != 0) adv else style.body_px,
                                .byte_offset = @intCast(window_start + g.cluster_byte_offset),
                            };
                            count += 1;
                        }
                    }
                    map.glyph_count = @intCast(count);
                    map.valid = 1;
                }
            }
            _ = target.fillRect(0, screen_height - status_height, screen_width, status_height, theme.minibuf_bg_rgb565);
            // Use the same TrueType shaper for the command/result line.
            var status_style = style;
            status_style.axis = 0;
            status_style.ruby_px = 0;
            status_style.margin_x_px = config.appearance.status_padding;
            status_style.margin_y_px = config.appearance.status_padding;
            status_style.viewport_height_px = screen_height;
            const full_line = request.status[0..request.status_length];
            var line_end: usize = 0;
            var line_count: usize = 0;
            while (line_end < full_line.len and line_count < 120) : (line_count += 1) line_end = try document.nextClusterEnd(full_line, line_end);
            const line = full_line[0..line_end];
            const status_list = try layout.layoutParagraph(128, 512, 1, Cache, &self.cache, family, status_style, if (line.len == 0) " " else line, "", &.{}, &self.scratch, &self.status_placed);
            for (status_list) |g| {
                if (g.cell_y_px > status_style.margin_y_px) break;
                const glyph = try self.cache.getOrRender(family, @intCast(g.style_id), @intCast(g.base_cp), @intCast(g.ivs_cp), g.px_size, false, &self.scratch);
                const mask = adapter.surface.Mask{ .bytes = glyph.alpha, .width = glyph.metrics.width, .height = glyph.metrics.height, .stride = glyph.metrics.width };
                const y = g.bitmap_y_px + @as(i32, screen_height) - @as(i32, status_height);
                _ = if (config.appearance.linear_blend) target.blitLinear(mask, g.bitmap_x_px, y, theme.minibuf_fg_rgb565) else target.blit(mask, g.bitmap_x_px, y, theme.minibuf_fg_rgb565);
            }
            self.frames +%= 1;
        }
    };
}
