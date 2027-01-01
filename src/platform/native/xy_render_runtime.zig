//! CPU0-only foreground render owner. One retained PSRAM lease and guarded stack.
const std = @import("std");
const console = @import("text_console");
const tasks = @import("native_tasks");
const options = @import("native_options");
const experimental_tcp = @hasDecl(options, "experimental_tcp") and options.experimental_tcp;
const normal_storage = @hasDecl(options, "normal_storage") and options.normal_storage;
const memory = tasks.memory;
const protocol = console.xy_render_protocol;
pub const section = console.scratch.scheme.code_section;
const stack_bytes = memory.stacks.foreground_bytes;
const frame_bytes = 1280 * 720 * 2;
var lease: ?memory.reusable.Allocation = null;
pub var font_probe_state: u8 = 0; // 0: pending, 1: attached, 2: absent/disabled
pub var font_probe_rc: i32 = 0;
var workspace_bytes: usize = 0;
var font_cache_ptr: ?[*]u8 = null;
var font_cache_bytes: usize = 0;
pub inline fn pagedFontBytes() usize {
    return if (comptime normal_storage) std.mem.alignForward(usize, nih_xy_render_paged_font_bytes(), 64) else 0;
}
pub inline fn bindFontCache(cache: []u8) void {
    font_cache_ptr = cache.ptr;
    font_cache_bytes = cache.len;
}
pub var frames: u32 = 0;
pub var stack_used: u32 = 0;
pub var failed: u32 = 0;
pub var published_bytes: u32 = 0;
pub var backing_payload: u32 = 0;
pub var backing_reserved: u32 = 0;
extern fn nih_xy_render_learning(bytes: [*]u8) callconv(.c) *console.scratch.LearningSession;
extern fn nih_native_task_failed() callconv(.c) noreturn;
extern fn nih_xy_render_bytes() callconv(.c) usize;
extern fn nih_xy_render_init([*]u8, usize) callconv(.c) bool;
extern fn nih_xy_render_paged_font_bytes() callconv(.c) usize;
extern fn nih_xy_render_attach_paged_font([*]u8, [*]u8, usize, *const fn (*anyopaque, u32, *[512]u8) callconv(.c) bool, *anyopaque, u32, u32, u64, u16) callconv(.c) bool;
extern fn nih_normal_font_info(*u32, *u32, *u64, *u16) callconv(.c) i32;
extern fn nih_normal_font_read(u32, *[512]u8) callconv(.c) i32;
extern fn nih_xy_render_call(*const protocol.Request, usize, u32) callconv(.c) bool;
fn readFontSector(_: *anyopaque, lba: u32, out: *[512]u8) callconv(.c) bool {
    if (comptime normal_storage) {
        return nih_normal_font_read(lba, out) == 0;
    } else {
        return false;
    }
}
pub noinline fn probePagedFont() linksection(section) bool {
    if (comptime !normal_storage) {
        return false;
    } else {
        if (font_probe_state != 0) return false;
        const alloc = lease orelse return false;
        const cache_ptr = font_cache_ptr orelse return false;
        if (font_cache_bytes == 0) return false;
        var first: u32 = 0;
        var sectors: u32 = 0;
        var font_bytes: u64 = 0;
        var face_count: u16 = 0;
        const rc = nih_normal_font_info(&first, &sectors, &font_bytes, &face_count);
        if (rc == -19 or rc == -5 or rc == -13) return false; // SD card not identified yet; retry later.
        if (rc != 0) {
            font_probe_rc = rc;
            font_probe_state = 2; // No valid NIHFONT1 partition; keep built-in Flash faces.
            return false;
        }
        if (!nih_xy_render_attach_paged_font(alloc.bytes.ptr, cache_ptr, font_cache_bytes, readFontSector, @ptrCast(&font_probe_state), first, sectors, font_bytes, face_count)) {
            font_probe_rc = -1;
            font_probe_state = 2;
            return false;
        }
        font_probe_rc = 0;
        font_probe_state = 1;
        return true;
    }
}
extern fn nih_xy_render_terminal_call(*const protocol.Request, *const protocol.TerminalView, usize, u32) callconv(.c) bool;
const label_0 linksection(console.scratch.scheme.data_section) = ": ".*;
const label_1 linksection(console.scratch.scheme.data_section) = "Scheme error: ".*;
const label_2 linksection(console.scratch.scheme.data_section) = "Scheme: ".*;
const label_3 linksection(console.scratch.scheme.data_section) = "xy / *help*".*;
const label_4 linksection(console.scratch.scheme.data_section) = "xy / *scratch* [RAM]".*;
const label_5 linksection(console.scratch.scheme.data_section) = "xy / system [read-only]".*;
const label_6 linksection(console.scratch.scheme.data_section) = "SSH / ".*;
const label_7 linksection(console.scratch.scheme.data_section) = "xy / ".*;
const label_8 linksection(console.scratch.scheme.data_section) = "xy / [saved]".*;
const label_9 linksection(console.scratch.scheme.data_section) = "Home | ファイル | 保存 | [かな]  ".*;
const label_10 linksection(console.scratch.scheme.data_section) = "Home | ファイル | 保存 | [英]  ".*;
const label_11 linksection(console.scratch.scheme.data_section) = "*scratch*".*;
pub noinline fn draw(model: *console.scratch.Model, frame: []u8) linksection(section) bool {
    if (frame.len != frame_bytes) return false;
    if (lease == null) {
        workspace_bytes = std.mem.alignForward(usize, nih_xy_render_bytes(), 64);
        if (workspace_bytes > 2 * 1024 * 1024) return false;
        const before = memory.reusable.localUsage() orelse return false;
        const allocation = memory.allocExternal(workspace_bytes + stack_bytes + frame_bytes, 64) catch return false;
        const after = memory.reusable.localUsage() orelse return false;
        backing_payload = @intCast(allocation.bytes.len);
        backing_reserved = before.free - after.free;
        if (!nih_xy_render_init(allocation.bytes.ptr, workspace_bytes)) {
            memory.freeExternal(allocation) catch return false;
            return false;
        }
        lease = allocation;
        @memset(allocation.bytes[workspace_bytes..][0..stack_bytes], 0xa5);
    }
    const bytes = lease.?.bytes;
    _ = probePagedFont();
    model.learning = nih_xy_render_learning(bytes.ptr);
    const stack = bytes[workspace_bytes..][0..stack_bytes];
    const completed = bytes[workspace_bytes + stack_bytes ..][0..frame_bytes];
    var status: [384]u8 = @splat(0);
    var length: usize = 0;
    const terminal_mode = experimental_tcp and model.terminal != null;
    const edit_bar = !terminal_mode and model.mode == .edit and model.nav.screen == .document and model.status != .scheme_error and model.status != .scheme_result;
    if (edit_bar) {
        const bar_prefix = if (model.ime.mode != .direct) &label_9 else &label_10;
        @memcpy(status[0..bar_prefix.len], bar_prefix);
        length = bar_prefix.len;
        const name = if (model.nav.doc_name_len > 0) model.nav.docNameSlice() else &label_11;
        const name_copy = @min(name.len, status.len - length);
        @memcpy(status[length..][0..name_copy], name[0..name_copy]);
        length += name_copy;
        if (model.nav.doc_dirty and status.len - length >= 2) {
            @memcpy(status[length..][0..2], " *");
            length += 2;
        }
        const extra = model.statusText();
        if (extra.len > 0 and status.len - length > 1) {
            const copy_len = @min(extra.len, status.len - length - 1);
            status[length] = ' ';
            length += 1;
            @memcpy(status[length..][0..copy_len], extra[0..copy_len]);
            length += copy_len;
        }
    } else if (!terminal_mode and model.mode == .edit and model.status != .scheme_error and model.status != .scheme_result and model.nav.doc_name_len > 0) {
        const doc_name = model.nav.docNameSlice();
        var ascii = true;
        for (doc_name) |b| if (b < 32 or b >= 127) {
            ascii = false;
            break;
        };
        if (ascii) {
            @memcpy(status[0..label_7.len], &label_7);
            length = label_7.len;
            @memcpy(status[length..][0..doc_name.len], doc_name);
            length += doc_name.len;
        } else {
            @memcpy(status[0..label_8.len], &label_8);
            length = label_8.len;
        }
        if (model.nav.doc_dirty) {
            @memcpy(status[length..][0..2], " *");
            length += 2;
        }
        const extra = model.statusText();
        if (extra.len > 0) {
            const avail = status.len - length - 1;
            const copy_len = @min(extra.len, avail);
            status[length] = ' ';
            length += 1;
            @memcpy(status[length..][0..copy_len], extra[0..copy_len]);
            length += copy_len;
        }
    } else {
        const prefix = if (terminal_mode) &label_6 else if (model.mode == .system) &label_5 else if (model.mode == .help) &label_3 else if (model.mode == .command) &label_0 else if (model.status == .scheme_error) &label_1 else if (model.status == .scheme_result) &label_2 else &label_4;
        @memcpy(status[0..prefix.len], prefix);
        length = prefix.len;
        const reply = if (terminal_mode) model.statusText() else if (model.mode == .system) "" else if (model.mode == .command) model.command[0..model.command_length] else if (model.status == .scheme_error or model.status == .scheme_result) model.reply[0..model.reply_length] else model.statusText();
        @memcpy(status[length..][0..reply.len], reply);
        length += reply.len;
    }
    var text: []const u8 = if (model.mode == .help) &console.scratch.help_text else if (model.mode == .system) model.snapshot.slice() else model.doc.slice();
    if (model.mode == .system) {
        var row: usize = 0;
        var offset: usize = 0;
        while (offset < text.len and row < model.snapshot.top_row) : (offset += 1) if (text[offset] == '\n') {
            row += 1;
        };
        text = text[offset..];
    }
    const console_mode = !terminal_mode and model.nav.screen == .console;
    if (console_mode) model.nav.repl_running = model.hasContinuation() or model.vm.running;
    const annotated = !console_mode and model.mode != .help and model.mode != .system;
    var request = protocol.Request{ .learning = model.learning, .navigation = if (model.nav.screen != .document) &model.nav else null, .workspace = bytes.ptr, .frame = completed.ptr, .frame_length = completed.len, .config = &model.vm.view, .text = if (console_mode) &model.repl_log else text.ptr, .text_length = if (console_mode) model.repl_len else text.len, .cursor = if (console_mode or model.mode == .help or model.mode == .system) 0 else model.doc.cursor, .status = if (console_mode) &model.repl_input else &status, .status_length = if (console_mode) model.repl_input_len else length, .show_cursor = if (!console_mode and (model.mode == .edit or model.mode == .command)) 1 else 0, .reserved_bottom_px = if (model.softKeyboardVisible()) @intCast(console.scratch.soft_keyboard.geometry(model.touchOrientation()).keyboardHeight()) else 0, .portrait = @intFromBool(model.portrait_touch), .keyboard = if (!model.softKeyboardVisible()) 0 else if (model.soft_keyboard_state.symbols) (if (model.soft_keyboard_state.shift) 4 else 3) else if (model.soft_keyboard_state.shift) 2 else 1, .ruby_text = &model.doc.ruby_arena, .ruby_text_length = if (annotated) model.doc.ruby_bytes_used else 0, .ruby_spans = &model.doc.ruby_spans, .ruby_count = if (annotated) model.doc.ruby_count else 0, .ime_active = @intFromBool(model.ime.mode != .direct), .touch_map = if (model.nav.screen == .document and model.mode == .edit) &model.touch_map else null };
    var candidates: [8]protocol.ImeCandidate = undefined;
    if (!terminal_mode and model.mode == .edit and model.doc.preedit.len != 0) {
        const preedit = model.doc.preedit.slice();
        request.preedit = preedit.ptr;
        request.preedit_length = preedit.len;
        if (!model.skk_input and model.standard_input.converting) {
            const state = &model.standard_input;
            const segment = &state.engine.segments[state.focus];
            const first = (@as(usize, segment.selected) / 8) * 8;
            const count = @min(@as(usize, segment.cand_count) - first, candidates.len);
            for (0..count) |i| {
                const candidate = state.engine.candidateText(state.focus, first + i);
                candidates[i] = .{ .text = candidate.ptr, .length = candidate.len };
            }
            request.candidates = &candidates;
            request.candidate_count = @intCast(count);
            request.candidate_selected = @intCast(@as(usize, segment.selected) - first);
        } else if (model.skk_input and model.ime.phase == .selecting) {
            for (model.ime.candidates.items[0..model.ime.candidates.count], 0..) |candidate, i| {
                candidates[i] = .{ .text = candidate.insert_text.ptr, .length = candidate.insert_text.len };
            }
            request.candidates = &candidates;
            request.candidate_count = model.ime.candidates.count;
            request.candidate_selected = model.ime.selected_index;
        }
    }
    // The snapshot only borrows public text and a secret length, never seed bytes.
    // SAFETY: the producer remains stable for this foreground draw.
    var private_view: protocol.PrivateInputView = undefined;
    if (model.private_input != null) {
        if (!model.privateInputSnapshot(&private_view)) return false;
        request.private_input = &private_view;
    }
    // SAFETY: a successful snapshot initializes this descriptor, and the
    // CPU0-owned producer keeps its cells stable until the draw returns.
    var terminal_view: protocol.TerminalView = undefined;
    const terminal_active = if (terminal_mode) blk: {
        if (!model.terminalSnapshot(&terminal_view)) return false;
        break :blk true;
    } else false;
    const previous = asm volatile ("csrrci %[v], mstatus, 8"
        : [v] "=r" (-> u32),
        :
        : .{ .memory = true });
    if (!memory.stacks.beginForeground(stack)) {
        if (previous & 8 != 0) asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
        return false;
    }
    const original = tasks.beginForegroundStack(@intCast(@intFromPtr(stack.ptr) + 256), @intCast(@intFromPtr(stack.ptr) + stack.len)) orelse {
        memory.stacks.endForeground();
        if (previous & 8 != 0) asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
        return false;
    };
    const ok = if (terminal_active)
        nih_xy_render_terminal_call(&request, &terminal_view, @intFromPtr(stack.ptr) + stack.len, previous & 8)
    else
        nih_xy_render_call(&request, @intFromPtr(stack.ptr) + stack.len, previous & 8);
    // The bridge returned on the boot SP with MIE clear. Restore the scheduler
    // image before another timer can capture that original stack.
    if (!tasks.endForegroundStack(original)) nih_native_task_failed();
    memory.stacks.endForeground();
    if (previous & 8 != 0) asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
    var first: usize = 0;
    while (first < stack.len and stack[first] == 0xa5) : (first += 1) {}
    stack_used = @max(stack_used, @as(u32, @intCast(stack.len - first)));
    if (!ok or first < 256 or !memory.stacks.bootGuardsIntact(0)) {
        failed +%= 1;
        return false;
    }
    const publication = console.xy_presentation.publish(completed, frame) catch return false;
    published_bytes = @intCast(publication.bytes);
    frames +%= 1;
    return true;
}
