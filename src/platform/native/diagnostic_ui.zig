//! CPU0 live UI. All rendering/I2C is outside interrupts; ISR only rearms DMA.
const options = @import("native_options");
const pointer = @import("pointer_input");
extern fn nih_touch_available() callconv(.c) bool;
extern fn nih_touch_pop(*pointer.Event) callconv(.c) bool;
var touch_available = false;
var view_button: pointer.Button = .{};
var input_started: u64 = 0;
const console = @import("text_console");
const camera_preview = @import("camera_preview");
const camera_input = @import("camera_input");
const board = @import("tab5_display");
const boot = @import("boot_graphics");
const tasks = @import("native_tasks");
const i2c = @import("boot_i2c");
const Pins = @import("display_probe.zig").Pins;
const runtime = @import("display_runtime.zig");
const clock = @import("diagnostic_clock.zig");
const lp_core = @import("suspend").lp_core;
const suspend_support = @import("suspend");
pub const rust_session = @import("rust_session.zig");
const wasm_control = @import("wasm_ui_controller");
extern fn nih_wasm_ui_begin(*const fn ([*]const u8, u32) callconv(.c) i32) callconv(.c) i32;
extern fn nih_wasm_ui_poll(*i32) callconv(.c) bool;
extern fn nih_wasm_ui_cancel_open() callconv(.c) bool;
extern fn nih_wasm_ui_cancel() callconv(.c) i32;
extern fn nih_wasm_ui_input(u32) callconv(.c) i32;
extern fn nih_wasm_ui_active() callconv(.c) bool;
const WasmBackend = struct {
    pub fn beginAsync(callback: *const fn ([*]const u8, u32) callconv(.c) i32) i32 {
        return nih_wasm_ui_begin(callback);
    }
    pub fn pollAsync() ?i32 {
        var reply: i32 = 0;
        return if (nih_wasm_ui_poll(&reply)) reply else null;
    }
    pub fn cancelAsync() bool {
        return nih_wasm_ui_cancel_open();
    }
    pub fn cancel() i32 {
        return nih_wasm_ui_cancel();
    }
    pub fn input(byte: u32) i32 {
        return nih_wasm_ui_input(byte);
    }
    pub fn active() bool {
        return nih_wasm_ui_active();
    }
};
var wasm_ui: if (options.wasm_session_test) wasm_control.Controller(WasmBackend) else void = if (options.wasm_session_test) .{} else {};
var fixture_presenter: if (options.wasm_session_test) ?*const fn ([*]const u8, u32) callconv(.c) i32 else void = if (options.wasm_session_test) null else {};
var fixture_repaints: if (options.wasm_session_test) u32 else void = if (options.wasm_session_test) 0 else {};

pub fn wasmFixtureSetPresenter(callback: *const fn ([*]const u8, u32) callconv(.c) i32) void {
    if (comptime options.wasm_session_test) fixture_presenter = callback;
}
pub fn wasmFixtureRepaints() u32 {
    if (comptime !options.wasm_session_test) return 0;
    return fixture_repaints;
}
pub fn wasmFixtureClearDirty() void {
    if (comptime options.wasm_session_test) @atomicStore(u32, &dirty, 0, .release);
}
pub fn wasmFixtureDirty() bool {
    if (comptime !options.wasm_session_test) return false;
    return @atomicLoad(u32, &dirty, .acquire) != 0;
}
pub fn wasmFixtureCameraStart() bool {
    if (comptime !options.wasm_session_test) return false;
    return camera_live.start();
}
pub fn wasmFixtureCameraReset() void {
    if (comptime options.wasm_session_test) camera_live.end();
}
pub fn wasmFixtureCameraIdle() bool {
    if (comptime !options.wasm_session_test) return false;
    return camera_live.state == .idle;
}

pub fn wasmFixtureStart(camera_idle: bool, display_available: bool, callback: *const fn ([*]const u8, u32) callconv(.c) i32) i32 {
    if (comptime !options.wasm_session_test) return -5;
    return wasm_ui.start(camera_idle, display_available, callback);
}
pub fn wasmFixtureKey(key: wasm_control.Key) i32 {
    if (comptime !options.wasm_session_test) return -5;
    return wasm_ui.key(key);
}
pub fn wasmFixtureRoute(key: console.session.input.Key) i32 {
    const key_event: wasm_control.Key = switch (key) {
        .text => |byte| .{ .text = byte },
        .escape, .cancel, .eof => .escape,
        else => .other,
    };
    return wasmFixtureKey(key_event);
}
pub fn wasmFixtureService() wasm_control.Update {
    if (comptime !options.wasm_session_test) return .failed;
    return wasm_ui.service();
}
pub fn wasmFixtureServiceUi() wasm_control.Update {
    const update = wasmFixtureService();
    if (update == .started) {
        session.write(SerialSink{}, "Rust sample | 0/1: state | q or Esc: return.\r\n");
    } else if ((update == .stopped or update == .failed) and !wasmFixtureReserved()) {
        session_serial = .{};
        shown_session_view = null;
        if (renderer_ready) renderer.invalidate();
        @atomicStore(u32, &dirty, 1, .release);
        if (comptime options.wasm_session_test and !options.console_live) fixture_repaints += 1;
        session.write(SerialSink{}, if (update == .stopped) "Rust sample stopped.\r\n" else "Rust sample failed.\r\n");
        session.prompt(SerialSink{});
    }
    return update;
}
pub fn wasmFixtureReserved() bool {
    if (comptime !options.wasm_session_test) return false;
    return wasm_ui.reservesDisplay();
}
pub fn wasmFixturePhase() u32 {
    if (comptime !options.wasm_session_test) return 0;
    return switch (wasm_ui.phase) {
        .idle => 0,
        .opening => 1,
        .cancelling => 2,
        .active => 3,
    };
}
/// Compile the actual key dispatcher in the headless candidate without
/// touching the hardware-backed UI unless explicitly invoked.
pub fn wasmFixtureShellStart(log: anytype) bool {
    if (comptime !options.wasm_session_test) return false;
    session.* = .{};
    session.begin(SerialSink{});
    sessionKey(.escape, log);
    for ("rust-app") |byte| sessionKey(.{ .text = byte }, log);
    sessionKey(.enter, log);
    return wasmFixtureReserved();
}
pub fn wasmFixtureShellKey(key: console.session.input.Key, log: anytype) void {
    if (comptime options.wasm_session_test) sessionKey(key, log);
}
extern fn nih_rom_cache_writeback(u32, u32, u32) callconv(.c) i32;
extern fn nih_rom_cache_invalidate(u32, u32, u32) callconv(.c) i32;
extern fn nih_keyboard_pads_init() callconv(.c) void;
extern fn nih_display_backlight(bool) callconv(.c) void;
extern fn nih_diagnostic_serial_dropped() callconv(.c) u32;
extern fn nih_diagnostic_serial_read() callconv(.c) i32;
extern fn nih_rom_rx_one_char(*u8) callconv(.c) i32;
extern fn nih_rom_putc(u8) callconv(.c) i32;
fn fixtureSerialRead() i32 {
    var byte: u8 = 0;
    return if (nih_rom_rx_one_char(&byte) == 0) byte else -1;
}
fn setBacklight(enable: bool) void {
    if (comptime options.display_scanout) nih_display_backlight(enable);
}
fn diagnosticSerialRead() i32 {
    if (comptime options.wasm_interactive or !options.console_live) return fixtureSerialRead();
    return nih_diagnostic_serial_read();
}
extern fn nih_diagnostic_serial_write(u8) callconv(.c) void;
extern fn nih_rust_owner_render([*]u8, u32, [*]u8, u32, u32) callconv(.c) i32;
extern fn nih_rust_owner_input(u32) callconv(.c) i32;
var rust_selected: u32 = 0;
var rust_dirty = true;

var journal = console.Journal(2048){};
pub var model = console.boot.Model{};
var dirty: u32 = 1;
var clock_ready = false;
var rendering = false;
var shown_details = false;
var shown_status: ?boot.Status = null;
var progress: u8 = 0;
var last_frame: u32 = 0;
var last_render: u64 = 0;
var last_input: u64 = 0;
var sequence: u32 = 0;
var settled_reported = false;
var serial = console.keys.Serial{};
const control = @import("device_control");
var device_commands: control.Parser = .{};
const storage_control = @import("storage_control");
var storage_commands: storage_control.Parser = .{};
extern fn nih_fs_command([*]const u8, u32) callconv(.c) void;
extern fn nih_device_request(u32) callconv(.c) bool;
extern fn nih_app_display_available() callconv(.c) bool;
var bus = i2c.Master(Pins){ .pins = .{ .clock = clock.timer() }, .data_pin = 0, .clock_pin = 1 };
var keyboard = console.keyboard.KeyboardIn(@TypeOf(bus), if (xy_workspace) ".flash.xytext" else ".text"){ .bus = &bus };
var hardware_ready = false;
var keyboard_probe_failed = false;
var keyboard_presence: console.scratch.soft_keyboard.PresenceTracker = .{};
var keyboard_next_probe: u64 = 0;
const keyboard_probe_interval_us: u64 = 500_000;
var revision: u32 = 0;
var shown_revision: u32 = 0;
const face: console.raster.Face = @fromBackingInt(options.console_font);
const geometry = console.raster.Layout(face);
const Text = console.Grid(geometry.columns, geometry.rows);
// The normal storage image maps an additional read-only Flash span before
// native startup. Keep larger font assets there when that span exists.
const font_section = if (xy_workspace and !options.normal_storage) ".flash.xyrodata" else if (options.normal_storage and (face == .jetbrains or face == .source_code)) ".flash.fs.console" else ".flash.rodata.display";
const Renderer = console.raster.Renderer(font_section, face);
// Unused tail of the existing private display reservation, not owner heaps.
const renderer: *Renderer = @ptrFromInt(board.framebuffer + board.frame_bytes);
const live_text: *Text = @ptrFromInt(board.framebuffer + board.frame_bytes + @sizeOf(Renderer));
const Session = console.session;
const xy_workspace = @hasDecl(options, "xy_workspace") and options.xy_workspace;
const xy_portrait = @hasDecl(options, "xy_portrait") and options.xy_portrait;
const xy_trace = @hasDecl(options, "xy_trace") and options.xy_trace;
var last_xy_trace_revision: u32 = 0;
var storage_provider: ?*const console.scratch.scheme.storage.Provider = null;
pub inline fn bindStorage(provider: *const console.scratch.scheme.storage.Provider) void {
    storage_provider = provider;
    if (session_active) scratch.storage_client.provider = provider.*;
}
var camera_provider: ?*const console.scratch.camera.Provider = null;
pub inline fn bindCamera(provider: *const console.scratch.camera.Provider) void {
    camera_provider = provider;
}
var card_provider: ?*const console.scratch.card.Provider = null;
pub inline fn bindCard(provider: *const console.scratch.card.Provider) void {
    card_provider = provider;
    if (session_active) scratch.card.provider = provider;
}
var xy_continuation_active: bool = false;
var xy_sliced_active: bool = false;
var xy_sliced_cancel_seen: bool = false;
var xy_sliced_collections: usize = 0;
var xy_input_bytes: u32 = 0;
var last_xy_input_bytes: u32 = 0;
var last_xy_idle_report: u64 = 0;
var logged_font_state: u8 = 0;
const session_offset = (@sizeOf(Renderer) + @sizeOf(Text) + @alignOf(Session.Model) - 1) & ~@as(usize, @alignOf(Session.Model) - 1);
const headless_wasm_session = options.wasm_session_test and !options.console_live;
var fixture_session: if (headless_wasm_session) Session.Model else void = if (headless_wasm_session) .{} else {};
const session: *Session.Model = if (headless_wasm_session) &fixture_session else @ptrFromInt(board.framebuffer + board.frame_bytes + session_offset);
// Bound once after the reusable PSRAM heap is ready; the lease is retained
// for the life of the foreground xy workspace.
// SAFETY: prepareXyWorkspace assigns scratch before session_active becomes true.
var scratch: *console.scratch.Model = undefined;
var scratch_lease: ?tasks.memory.reusable.Allocation = null;
/// CPU0-only borrow. The SSH owner must stop before this model is reset.
pub fn sshForegroundModel() ?*console.scratch.Model {
    if (comptime !xy_workspace) return null;
    if (!session_active or session_pending) return null;
    return scratch;
}
const scratch_bytes = (@sizeOf(console.scratch.Model) + 63) & ~@as(usize, 63);
const xy_eval_stack_bytes = if (@hasDecl(options, "sqld") and options.sqld) 0 else tasks.memory.stacks.evaluation_bytes;
pub fn xyEvaluationStack() ?[]u8 {
    const allocation = scratch_lease orelse return null;
    if (comptime xy_eval_stack_bytes == 0) return null;
    return allocation.bytes[scratch_bytes..][0..xy_eval_stack_bytes];
}
pub fn prepareXyWorkspace(log: anytype) linksection(".flash.xytext") bool {
    if (comptime !xy_workspace) return true;
    if (scratch_lease != null) return true;
    const font_bytes = @import("xy_render_runtime.zig").pagedFontBytes();
    const before = tasks.memory.reusable.localUsage() orelse return false;
    const allocation = tasks.memory.allocExternal(scratch_bytes + xy_eval_stack_bytes + font_bytes, 64) catch return false;
    const after = tasks.memory.reusable.localUsage() orelse {
        tasks.memory.freeExternal(allocation) catch return false;
        return false;
    };
    scratch = @ptrCast(@alignCast(allocation.bytes.ptr));
    scratch_lease = allocation;
    if (font_bytes != 0) @import("xy_render_runtime.zig").bindFontCache(allocation.bytes[scratch_bytes + xy_eval_stack_bytes ..][0..font_bytes]);
    const record = .{ .address = @as(u32, @intCast(@intFromPtr(allocation.bytes.ptr))), .bytes = @as(u32, @intCast(allocation.bytes.len)), .stack_bytes = @as(u32, @intCast(allocation.bytes.len - scratch_bytes - font_bytes)), .reserved = before.free - after.free, .free_after = after.free };
    log.record("NIHOS_NATIVE_XY_PSRAM", null, .{ "address", "bytes", "stack_bytes", "reserved", "free_after" }, &record);
    return true;
}
var camera_overlay: camera_preview.Overlay = .{};
var camera_live: camera_preview.Live = .{};
pub fn cameraLiveActive() bool {
    return camera_live.state == .running;
}
pub fn cameraAcceptFrame() bool {
    return camera_live.acceptFrame();
}
pub fn cameraLiveEnd() void {
    camera_live.end();
}
pub fn cameraLiveFailure() bool {
    if (camera_live.state == .idle) return false;
    camera_live.end();
    if (camera_overlay.state == .visible) {
        camera_input_sequence +%= 1;
        _ = camera_overlay.dismiss(camera_input_sequence);
        requestCameraRepaint();
    }
    session.write(SerialSink{}, "Camera preview stopped after a capture failure.\r\n");
    @atomicStore(u32, &dirty, 1, .release);
    return true;
}
var camera_input_sequence: u32 = 0;
var camera_preview_mismatches: u32 = 0xffffffff;
var session_active = false;
var session_pending = false;
var ime_reset_blocked = false;
pub fn setImeResetBlocked(blocked: bool) void {
    ime_reset_blocked = blocked;
}
var session_serial = Session.input.Serial{};
var session_hid = Session.input.Hid{};
var shown_session_revision: u32 = 0;
var shown_session_view: ?Session.View = null;
const SerialSink = struct {
    pub fn write(_: @This(), bytes: []const u8) void {
        if (comptime options.wasm_interactive_repeat) {
            for (bytes) |byte| _ = nih_rom_putc(byte);
        } else if (comptime options.wasm_session_test and !options.console_live) {
            return;
        } else {
            for (bytes) |byte| nih_diagnostic_serial_write(byte);
        }
    }
};
/// Single optional CPU0 service reservation after all console objects. The
/// full tail already belongs to the display lease, outside both owner heaps.
/// No object in this range is a scanout/DMA source.
pub fn serviceBacking(comptime bytes: usize) *align(64) [bytes]u8 {
    const used = session_offset + @sizeOf(Session.Model);
    const start = (board.framebuffer + board.frame_bytes + used + 63) & ~@as(usize, 63);
    comptime {
        if (start + bytes > board.framebuffer + board.reserve_bytes)
            @compileError("console and network state exceed the reserved display tail");
    }
    return @ptrFromInt(start);
}
var renderer_ready = false;
var max_scroll_us: u32 = 0;
var max_copy_us: u32 = 0;
var max_cache_us: u32 = 0;
var max_cache_chunk_us: u32 = 0;
var line_step_us: u32 = 0;
var cpu_mhz: u32 = 0;
comptime {
    if (session_offset + @sizeOf(Session.Model) > board.reserve_bytes - board.frame_bytes or @alignOf(Renderer) > 64)
        @compileError("console renderer exceeds private display tail");
    if (xy_workspace and @sizeOf(console.scratch.Model) > 2 * 1024 * 1024)
        @compileError("xy workspace exceeds external allocation limit");
}
fn palette() console.raster.Palette {
    return @fromBackingInt(@intCast(options.console_palette));
}

fn mask() u32 {
    return asm volatile ("csrrci %[previous], mstatus, 8"
        : [previous] "=r" (-> u32),
        :
        : .{ .memory = true });
}
fn restore(previous: u32) void {
    if (previous & 8 != 0) asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
}
pub noinline fn append(message: []const u8) void {
    if (!options.console) return;
    const hart = asm volatile ("csrr %[hart], mhartid"
        : [hart] "=r" (-> u32),
    );
    if (hart != 0) return;
    const previous = if (options.console_live) 0 else mask();
    journal.append(message);
    if (renderer_ready and !session_active) live_text.write(message);
    @atomicStore(u32, &dirty, 1, .release);
    if (!options.console_live) restore(previous);
}
pub fn initializeClock() bool {
    if (!options.console_live and options.boot_test == 0) return true;
    clock_ready = clock.initialize();
    return clock_ready;
}
pub fn begin(stage: console.boot.Stage) bool {
    if (!options.console) return true;
    const result = model.begin(stage);
    if (result) revision +%= 1;
    return result;
}
pub fn complete(stage: console.boot.Stage) bool {
    if (!options.console) return true;
    const result = model.complete(stage);
    if (result) revision +%= 1;
    return result;
}
pub fn unavailable(stage: console.boot.Stage) void {
    if (options.console) _ = model.unavailable(stage);
}
pub fn abandonCameraPreview() void {
    camera_overlay.abandon();
}
pub fn failed() void {
    abandonCameraPreview();
    if (options.console) {
        model.fail(1);
        session_pending = false;
        if (session_active) {
            if (comptime xy_workspace) {
                if (scratch.nav.screen == .wifi) scratch.detachPrivateInput();
                scratch.wifiConsumed();
            }
            // Rebuild the diagnostic grid from its own journal on failure.
            session_active = false;
            renderer_ready = false;
        }
    }
}
fn frame() []u8 {
    const data: [*]u8 = @ptrFromInt(board.framebuffer);
    return data[0..board.frame_bytes];
}
fn present() bool {
    // ROM cache commands share hardware state with the descriptor writeback
    // in the DMA ISR. Never let that ISR nest a command inside ours. Bound
    // each IRQ-off region instead of masking across the whole framebuffer.
    var offset: u32 = 0;
    while (offset < board.frame_bytes) {
        const length: u32 = @min(1024, board.frame_bytes - offset);
        const previous = mask();
        const result = nih_rom_cache_writeback((1 << 4) | (1 << 5), board.framebuffer + offset, length);
        restore(previous);
        if (result != 0) return false;
        if (previous & 8 == 0) runtime.onInterrupt(); // fatal-path manual owner
        offset += length;
    }
    return tasks.memory.stacks.bootGuardsIntact(0);
}
fn presentDamage() bool {
    const damage = renderer.takeDamage();
    if (damage.empty()) return true;
    if (damage.left == 0 and damage.top == 0 and damage.right == 1280 and damage.bottom == 720) return present();
    if (damage.bottom - damage.top >= 256) {
        const start = ((1280 - damage.right) * 1440 + damage.top * 2) & ~@as(usize, 63);
        const end = ((1279 - damage.left) * 1440 + damage.bottom * 2 + 63) & ~@as(usize, 63);
        return flushSpan(start, end);
    }
    // Rotation maps each logical rectangle to contiguous physical row spans.
    // Expand to cache lines without escaping the reserved framebuffer.
    for (1280 - damage.right..1280 - damage.left) |y| {
        const offset: usize = (y * 1440 + damage.top * 2) & ~@as(usize, 63);
        const end = (y * 1440 + damage.bottom * 2 + 63) & ~@as(usize, 63);
        if (!flushSpan(offset, end)) return false;
    }
    return tasks.memory.stacks.bootGuardsIntact(0);
}
fn flushSpan(start: usize, end: usize) bool {
    var offset = start;
    while (offset < end) {
        const length = @min(16384, end - offset);
        const previous = mask();
        const before = clock.timer().counter() orelse {
            restore(previous);
            return false;
        };
        const result = nih_rom_cache_writeback((1 << 4) | (1 << 5), board.framebuffer + @as(u32, @intCast(offset)), @intCast(length));
        const after = clock.timer().counter() orelse {
            restore(previous);
            return false;
        };
        restore(previous);
        max_cache_chunk_us = @max(max_cache_chunk_us, @as(u32, @intCast(@min(after - before, 0xffff_ffff))));
        if (result != 0) return false;
        if (previous & 8 == 0) runtime.onInterrupt();
        offset += length;
    }
    return tasks.memory.stacks.bootGuardsIntact(0);
}
fn invalidateCameraSpan(start: usize, end: usize) bool {
    var offset = start;
    while (offset < end) {
        const length = @min(16384, end - offset);
        const previous = mask();
        const result = nih_rom_cache_invalidate((1 << 4) | (1 << 5), board.framebuffer + @as(u32, @intCast(offset)), @intCast(length));
        restore(previous);
        if (result != 0) return false;
        if (previous & 8 == 0) runtime.onInterrupt();
        offset += length;
    }
    return true;
}
const fixture_pixels: [camera_preview.height][camera_preview.width]u8 = pixels: {
    @setEvalBranchQuota(20_000);
    var result: [camera_preview.height][camera_preview.width]u8 = undefined;
    for (&result, 0..) |*row, y| for (row, 0..) |*value, x| {
        value.* = @intCast((x * 3 + y * 5) % 256);
    };
    break :pixels result;
};
pub fn cameraPreviewMismatchCount() u32 {
    return camera_preview_mismatches;
}
/// Diagnostic still-image overlay for a ready session. The caller supplies a
/// stable sampled copy, not a DMA buffer; hardware capture is not wired here.
pub fn showCameraPreview(pixels: *const [camera_preview.height][camera_preview.width]u8, tone: bool) bool {
    if (options.wasm_session_test and wasmFixtureReserved()) return false;
    if (options.rust_session and rust_session.active()) return false;
    const refresh = cameraLiveActive() and camera_overlay.state == .visible;
    if (!options.console_live or !session_active or !runtime.active() or rendering or (!camera_overlay.canShow() and !refresh) or runtime.snapshot().fault != 0) return false;
    if (refresh) _ = camera_overlay.beginRefresh();
    rendering = true;
    defer rendering = false;
    camera_preview_mismatches = 0xffffffff;
    var completed = false;
    defer if (!completed) {
        camera_overlay.failed();
        shown_session_view = null;
        if (renderer_ready) renderer.invalidate();
        @atomicStore(u32, &dirty, 1, .release);
    };
    if (!camera_preview.paint(frame(), pixels, tone)) return false;
    const low_row = 1279 - (camera_preview.display_left + camera_preview.display_width - 1);
    const high_row = 1279 - camera_preview.display_left;
    const start = (low_row * 1440 + camera_preview.display_top * 2) & ~@as(usize, 63);
    const end = (high_row * 1440 + (camera_preview.display_top + camera_preview.display_height) * 2 + 63) & ~@as(usize, 63);
    if (!flushSpan(start, end) or !invalidateCameraSpan(start, end)) return false;
    camera_preview_mismatches = camera_preview.mismatches(frame(), pixels, tone) orelse return false;
    if (camera_preview_mismatches != 0) return false;
    camera_overlay.shown();
    completed = true;
    return true;
}
fn requestCameraRepaint() void {
    camera_live.stop();
    shown_session_view = null;
    if (renderer_ready) renderer.invalidate();
    @atomicStore(u32, &dirty, 1, .release);
}

fn status() boot.Status {
    if (model.failure_latched) return .failed;
    const stage = model.active orelse model.last_complete orelse return .display;
    return switch (stage) {
        .crt, .memory => .memory,
        .storage => .storage,
        .display_prepare, .display_scanout => .display,
        .cores => .cores,
        .input => .input,
        .console => .ready,
    };
}
noinline fn drawDetails() linksection(if (@hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else ".text") bool {
    if (!renderer_ready) {
        // Avoid a multi-kilobyte default-value constant in scarce SRAM.
        @memset(@import("std").mem.asBytes(renderer), 0);
        @memset(@import("std").mem.asBytes(live_text), 0);
        console.snapshot.fill(live_text, &model, journal.spans(), journal.dropped);
        renderer_ready = true;
    }
    if (!shown_details) renderer.invalidate();
    // A real stage transition must publish its header before entering work.
    if (renderer.moving() and !renderer.finish(frame(), 1440, palette())) return false;
    const previous = if (options.console_live) 0 else mask();
    console.snapshot.refreshHeader(live_text, &model, journal.dropped);
    if (!options.console_live) restore(previous);
    if (!renderer.submit(frame(), 1440, live_text, palette())) return false;
    if (!paintTouchControl()) return false;
    if (options.devices and touch_available) {
        const box = pointer.view_button;
        renderer.damage.include(box.x, box.y, box.x + box.width, box.y + box.height);
    }
    return presentDamage();
}
pub noinline fn snapshot() bool {
    if (!options.console) return true;
    if (!model.begin(.console) or !model.complete(.console)) return false;
    return drawDetails();
}
pub noinline fn report(log: anytype) void {
    if (!options.console) return;
    const values: extern struct { status: u32, columns: u32, rows: u32, log_bytes: u32, dropped_low: u32, input: u32 } = .{
        .status = 1,
        .columns = geometry.columns,
        .rows = geometry.rows,
        .log_bytes = @intCast(journal.length),
        .dropped_low = @truncate(journal.dropped),
        .input = @intFromBool(model.input_available),
    };
    log.record("NIHOS_NATIVE_CONSOLE", null, .{ "status", "columns", "rows", "log_bytes", "dropped_low", "input" }, &values);
    const selected = console.raster.colors(@fromBackingInt(@intCast(options.console_palette)));
    const style: extern struct { cell_width: u32, cell_height: u32, palette: u32, foreground: u32, accent: u32, background: u32, font: u32 } = .{
        .cell_width = geometry.cell_width,
        .cell_height = geometry.cell_height,
        .palette = options.console_palette,
        .foreground = selected.foreground,
        .accent = selected.accent,
        .background = selected.background,
        .font = options.console_font,
    };
    log.record("NIHOS_NATIVE_CONSOLE_STYLE", null, .{ "cell_width", "cell_height", "palette", "foreground", "accent", "background", "font" }, &style);
}
// Keyboard setup runs after Flash mapping and display startup. Keep its
// foreground-only code with xy or the normal camera/device orchestration.
pub noinline fn input(log: anytype) linksection(if (xy_workspace) ".flash.xytext" else if (options.rust_session and @hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else if (options.camera_id) ".flash.text.devices" else if (@hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else ".text") void {
    model.input_sources = console.keys.capability(.serial); // Independent of USB-A host.
    model.input_available = true;
    input_started = clock.timer().counter() orelse 0;
    var error_code: u32 = 0;
    if (options.keyboard_i2c) {
        nih_keyboard_pads_init();
        hardware_ready = keyboard.begin() catch blk: {
            keyboard_probe_failed = true;
            error_code = 1;
            break :blk false;
        };
        if (hardware_ready) model.input_sources |= console.keys.capability(.tab5_keyboard);
    }
    if (xy_workspace) {
        keyboard_presence = .{ .stable = console.scratch.soft_keyboard.probeFromResult(options.keyboard_i2c, hardware_ready, keyboard.report.status, keyboard_probe_failed) };
        keyboard_next_probe = input_started +| keyboard_probe_interval_us;
    }
    const values: extern struct { status: u32, firmware: u32, mode: u32, transactions: u32, error_code: u32, sources: u32 } = .{
        .status = if (hardware_ready) 1 else 2,
        .firmware = keyboard.report.firmware,
        .mode = keyboard.report.mode,
        .transactions = bus.transactions,
        .error_code = error_code,
        .sources = model.input_sources,
    };
    log.record("NIHOS_NATIVE_KEYBOARD", null, .{ "status", "firmware", "mode", "transactions", "error_code", "sources" }, &values);
}
// Input dispatch is called by foreground polling, with the Flash mapping active.
noinline fn action(value: console.keys.Action, source: console.keys.Source, modifiers: u8, usage: u8, log: anytype) linksection(if (options.rust_session) ".flash.text.rust_app" else if (options.devices) ".flash.text.devices" else ".text") void {
    const key: console.boot.Key = switch (value) {
        .logs => .escape,
        .splash => .splash,
        .pause => .break_boot,
        .resume_boot => .resume_boot,
    };
    const accepted = model.onKey(key);
    if (accepted) revision +%= 1;
    sequence +%= 1;
    const values: extern struct { sequence: u32, source: u32, action: u32, modifiers: u32, usage: u32, accepted: u32, view: u32, stage: u32, frames: u32 } = .{ .sequence = sequence, .source = @as(u32, @backingInt(source)), .action = @as(u32, @backingInt(value)), .modifiers = @as(u32, modifiers), .usage = @as(u32, usage), .accepted = @as(u32, @intFromBool(accepted)), .view = @as(u32, @intFromBool(model.details)), .stage = if (model.active) |stage| @as(u32, @backingInt(stage)) + 1 else 0, .frames = runtime.snapshot().frames };
    log.record("NIHOS_NATIVE_DIAGNOSTIC_KEY", null, .{ "sequence", "source", "action", "modifiers", "usage", "accepted", "view", "stage", "frames" }, &values);
    @atomicStore(u32, &dirty, 1, .release);
}
noinline fn poll(now: u64, log: anytype) linksection(if (options.camera_id) ".flash.text.devices" else if (@hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else ".text") void {
    if (now - last_input < 10_000 or !model.input_available) return;
    last_input = now;
    if (options.devices) {
        const available = nih_touch_available();
        if (available != touch_available) {
            touch_available = available;
            view_button = .{};
            if (available) model.input_sources |= console.keys.capability(.touch) else model.input_sources &= ~console.keys.capability(.touch);
            revision +%= 1;
            if (renderer_ready) renderer.invalidate();
            const box = pointer.view_button;
            const input_status: extern struct { available: u32, sources: u32, x: u32, y: u32, width: u32, height: u32 } = .{ .available = @intFromBool(available), .sources = model.input_sources, .x = box.x, .y = box.y, .width = box.width, .height = box.height };
            log.record("NIHOS_NATIVE_TOUCH_UI", null, .{ "available", "sources", "x", "y", "width", "height" }, &input_status);
        }
        for (0..8) |_| {
            var event: pointer.Event = .{ .kind = .cancel };
            if (!nih_touch_pop(&event)) break;
            if ((options.rust_session and rust_session.active()) or (options.wasm_session_test and wasmFixtureReserved())) continue;
            if (!available or model.failure_latched or event.at < input_started) continue;
            if (xy_workspace and session_active) {
                if (event.kind == .cancel) {
                    scratch.touchCancel();
                    continue;
                }
                if (event.kind == .down or event.kind == .move or event.kind == .up) {
                    const point = if (scratch.portrait_touch) pointer.portraitFromLandscape(event.x, event.y) orelse continue else pointer.Point{ .x = event.x, .y = event.y };
                    if (event.kind == .down) scratch.touchDown(point.x, point.y) else if (event.kind == .move) scratch.touchMove(point.x, point.y) else {
                        scratch.touch(point.x, point.y);
                        scratch.revision +%= 1;
                    }
                    continue;
                }
            }
            if (view_button.observe(event, pointer.view_button)) {
                if (xy_workspace and session_active) {
                    sessionKey(.escape, log);
                    continue;
                }
                if (camera_overlay.state == .visible) {
                    camera_input_sequence +%= 1;
                    _ = camera_overlay.dismiss(camera_input_sequence);
                    requestCameraRepaint();
                } else if (camera_overlay.state == .idle) {
                    if (camera_live.state != .idle) sessionKey(.escape, log) else action(if (model.details) .splash else .logs, .touch, 0, 1, log);
                }
            }
        }
    }
    for (0..16) |_| {
        const raw_byte = diagnosticSerialRead();
        const byte = Session.input.transportByte(raw_byte) orelse break;
        if ((options.rust_session and rust_session.active()) or (options.wasm_session_test and wasmFixtureReserved())) {
            if (session_serial.feed(byte, now)) |key| sessionKey(key, log);
            continue;
        }
        if (options.rust_display and (byte == '0' or byte == '1')) {
            const selection = nih_rust_owner_input(byte);
            if (selection < 0) continue;
            rust_selected = @intCast(selection);
            rust_dirty = true;
            const event: extern struct { selected: u32 } = .{ .selected = rust_selected };
            log.record("NIHOS_RUST_APP_INPUT", null, .{"selected"}, &event);
            continue;
        }
        if (xy_workspace and session_active) {
            if (xy_trace) xy_input_bytes +%= 1;
            scratch.feedSerial(byte, now);
            captureXySystem();
            @atomicStore(u32, &dirty, 1, .release);
            continue;
        }
        var consumed = false;
        if (@hasDecl(options, "normal_storage") and options.normal_storage) {
            var command: ?storage_control.Command = null;
            consumed = storage_commands.feed(@intCast(byte), &command);
            if (command) |value| nih_fs_command(value.path.ptr, @intCast(value.path.len));
        }
        if (options.devices) {
            var command: ?control.Command = null;
            if (device_commands.feed(@intCast(byte), &command)) {
                if (command) |value| _ = nih_device_request(@backingInt(value));
                consumed = true;
            }
        }
        if (consumed) continue;
        if (session_active) {
            if (session_serial.feed(@intCast(byte), now)) |key| sessionKey(key, log);
        } else if (!options.wasm_interactive) {
            if (serial.feed(@intCast(byte), now)) |value| action(value, .serial, 0, @intCast(byte), log);
        }
    }
    if (session_active) {
        if (xy_workspace) scratch.expireSerial(now) else if (session_serial.expire(now)) |key| sessionKey(key, log);
    } else if (!options.wasm_interactive) {
        if (serial.expire(now)) |value| action(value, .serial, 0, 0x1b, log);
    }
    if (xy_workspace and session_active and options.keyboard_i2c) {
        serviceXyKeyboard(now, log);
    } else if (hardware_ready) {
        var events: [4]console.keyboard.Event = undefined;
        const count = keyboard.poll(&events) catch blk: {
            hardware_ready = false;
            model.input_sources &= ~console.keys.capability(.tab5_keyboard);
            break :blk 0;
        };
        for (events[0..count]) |event| {
            if (session_active) {
                if (session_hid.feed(event.modifiers, event.usage)) |key| sessionKey(key, log);
            } else if (!options.wasm_interactive) {
                if (console.keys.hid(event.modifiers, event.usage)) |value| action(value, .tab5_keyboard, event.modifiers, event.usage, log);
            }
        }
    }
}

// Retry only in foreground, and wait for confirmed observations before
// changing the xy viewport. Non-NACK bus faults preserve the previous view.
noinline fn serviceXyKeyboard(now: u64, log: anytype) linksection(if (xy_workspace) ".flash.xytext" else ".text") void {
    if (hardware_ready) {
        var events: [4]console.keyboard.Event = undefined;
        const count = keyboard.poll(&events) catch |err| blk: {
            hardware_ready = false;
            keyboard_probe_failed = err != error.AddressNack;
            model.input_sources &= ~console.keys.capability(.tab5_keyboard);
            session_hid = .{};
            keyboard_presence.observe(if (err == error.AddressNack) .absent else .unknown);
            keyboard_next_probe = now +| keyboard_probe_interval_us;
            break :blk 0;
        };
        for (events[0..count]) |event| if (session_hid.feed(event.modifiers, event.usage)) |key| sessionKey(key, log);
    }
    if (now >= keyboard_next_probe) {
        keyboard_next_probe = now +| keyboard_probe_interval_us;
        if (!hardware_ready) {
            keyboard_probe_failed = false;
            hardware_ready = keyboard.begin() catch blk: {
                keyboard_probe_failed = true;
                break :blk false;
            };
            if (hardware_ready) model.input_sources |= console.keys.capability(.tab5_keyboard);
        }
        const observed = console.scratch.soft_keyboard.probeFromResult(true, hardware_ready, keyboard.report.status, keyboard_probe_failed);
        keyboard_presence.observe(observed);
    }
    if (keyboard_presence.stable == .unknown or camera_overlay.state != .idle or cameraLiveActive() or (options.rust_session and rust_session.active()) or (options.wasm_session_test and wasmFixtureReserved())) return;
    const attached = keyboard_presence.stable == .present;
    const changed = scratch.physical_keyboard != attached or scratch.portrait_touch == attached;
    if (!changed or !scratch.applyKeyboardPresence(attached)) return;
    const event: extern struct { present: u32, portrait: u32 } = .{ .present = @intFromBool(attached), .portrait = @intFromBool(scratch.portrait_touch) };
    log.record("NIHOS_NATIVE_KEYBOARD_CHANGE", null, .{ "present", "portrait" }, &event);
    @atomicStore(u32, &dirty, 1, .release);
}

// Emulator-only transport substitution: retain the normal serial decoder and
// dispatcher while there is no emulated scanout or USB Serial/JTAG UI owner.
pub fn wasmInteractiveBegin(log: anytype) void {
    if (comptime !options.wasm_interactive) return;
    model.input_available = true;
    last_input = 0;
    beginSession(log);
}
pub fn wasmInteractivePoll(log: anytype) void {
    if (comptime !options.wasm_interactive) return;
    const now = clock.timer().counter() orelse return;
    poll(now, log);
    if (wasmFixtureReserved()) _ = wasmFixtureServiceUi();
}

inline fn foregroundCore() bool {
    const hart = asm volatile ("csrr %[hart], mhartid"
        : [hart] "=r" (-> u32),
    );
    return hart == 0;
}
pub fn startSession(log: anytype) bool {
    if (!foregroundCore()) return false;
    if (!options.console_live or model.failure_latched) return false;
    // Do not replace a workspace while its evaluator or collector owns it.
    if (comptime xy_workspace) {
        if (session_active and scratch.vm.running) return false;
    }
    // Finish the existing milestone-driven splash before handing over input.
    session_pending = true;
    model.details = false;
    revision +%= 1;
    return service(log);
}
// Foreground console handoff, with Flash available throughout.
noinline fn beginSession(log: anytype) linksection(if (xy_workspace) ".flash.xytext" else if (options.rust_session) ".flash.text.rust_app" else ".text") void {
    if (ime_reset_blocked) return;
    @memset(@import("std").mem.asBytes(session), 0);
    if (comptime xy_workspace) {
        scratch.initInPlace();
        const keyboard_probe = console.scratch.soft_keyboard.probeFromResult(options.keyboard_i2c, hardware_ready, keyboard.report.status, keyboard_probe_failed);
        scratch.portrait_touch = console.scratch.soft_keyboard.startupOrientation(keyboard_probe, xy_portrait) == .portrait;
        scratch.setPhysicalKeyboard(hardware_ready);
        scratch.nav.home();
        scratch.vm.view.style.body_px = 32;
        scratch.vm.view.style.ruby_px = 16;
        scratch.camera.provider = camera_provider;
        scratch.card.provider = card_provider;
        scratch.storage_client.provider = if (storage_provider) |p| p.* else null;
        (SerialSink{}).write("\r\nxy / *scratch* [RAM]\r\n");
    } else session.begin(SerialSink{});
    // Do not let a boot-time partial serial escape leak into the shell.
    session_serial = .{};
    session_hid = .{};
    session_active = true;
    session_pending = false;
    if (comptime xy_workspace) {
        const values: extern struct { document_bytes: u32, undo_ops: u32, workspace_bytes: u32, persistent: u32, unicode_raster: u32, portrait: u32, keyboard_probe: u32 } = .{ .document_bytes = 4096, .undo_ops = 256, .workspace_bytes = @sizeOf(console.scratch.Model), .persistent = 0, .unicode_raster = 1, .portrait = @intFromBool(scratch.portrait_touch), .keyboard_probe = @backingInt(console.scratch.soft_keyboard.probeFromResult(options.keyboard_i2c, hardware_ready, keyboard.report.status, keyboard_probe_failed)) };
        log.record("NIHOS_NATIVE_XY_READY", null, .{ "document_bytes", "undo_ops", "workspace_bytes", "persistent", "unicode_raster", "portrait", "keyboard_probe" }, &values);
    } else {
        const values: extern struct { view: u32, line_bytes: u32, history_bytes: u32 } = .{ .view = @as(u32, @backingInt(session.view)), .line_bytes = @as(u32, session.line.len), .history_bytes = @as(u32, session.output.bytes.len) };
        log.record("NIHOS_NATIVE_SESSION_READY", null, .{ "view", "line_bytes", "history_bytes" }, &values);
    }
    @atomicStore(u32, &dirty, 1, .release);
}
noinline fn sessionKey(key: Session.input.Key, log: anytype) linksection(if (options.rust_session) ".flash.text.rust_app" else if (options.camera_id) ".flash.text.devices" else if (@hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else ".text") void {
    if (options.wasm_session_test and wasmFixtureReserved()) {
        const reply = wasmFixtureRoute(key);
        if (!wasmFixtureReserved()) {
            session_serial = .{};
            shown_session_view = null;
            if (renderer_ready) renderer.invalidate();
            @atomicStore(u32, &dirty, 1, .release);
            if (comptime options.wasm_session_test and !options.console_live) fixture_repaints += 1;
            session.write(SerialSink{}, if (reply == 0) "Rust sample stopped.\r\n" else "Rust sample failed.\r\n");
            session.prompt(SerialSink{});
        }
        return;
    }
    if (options.rust_session and rust_session.active()) {
        const result = switch (key) {
            .text => |byte| rust_session.input(byte),
            .escape, .cancel, .eof => rust_session.cancel(),
            else => return,
        };
        const event = .{ .status = @as(u32, @bitCast(result)), .frames = rust_session.frames(), .active = @as(u32, @intFromBool(rust_session.active())) };
        log.record("NIHOS_NATIVE_APP_INPUT", null, .{ "status", "frames", "active" }, &event);
        if (!rust_session.active()) {
            session_serial = .{};
            shown_session_view = null;
            renderer.invalidate();
            @atomicStore(u32, &dirty, 1, .release);
            session.write(SerialSink{}, if (result == 0) "Rust sample stopped.\r\n" else "Rust sample failed.\r\n");
            session.prompt(SerialSink{});
        }
        return;
    }
    if (xy_workspace) {
        scratch.handle(key);
        captureXySystem();
        @atomicStore(u32, &dirty, 1, .release);
        return;
    }
    const before = session.view;
    if (camera_live.state == .draining and camera_overlay.state == .idle) return;
    if (cameraLiveActive() and camera_overlay.state == .idle) {
        camera_live.stop();
        session.write(SerialSink{}, "Camera preview stopped.\r\n");
        @atomicStore(u32, &dirty, 1, .release);
        return;
    }
    if (options.camera_ui_fixture and key == .clear and camera_overlay.canShow()) {
        const ok = showCameraPreview(&fixture_pixels, true);
        const values: extern struct { ok: u32, view: u32, line_bytes: u32, selected: u32, mismatches: u32, frames: u32 } = .{ .ok = @intFromBool(ok), .view = @backingInt(session.view), .line_bytes = @intCast(session.length), .selected = @intCast(session.selected), .mismatches = camera_preview_mismatches, .frames = runtime.snapshot().frames };
        log.record("NIHOS_NATIVE_CAMERA_UI_FIXTURE", null, .{ "ok", "view", "line_bytes", "selected", "mismatches", "frames" }, &values);
        return;
    }
    camera_input_sequence +%= 1;
    const routed = camera_input.route(&camera_overlay, camera_input_sequence, session, key, SerialSink{});
    if (routed.disposition != .forwarded) {
        if (routed.disposition == .dismissed) requestCameraRepaint();
        return;
    }
    if (routed.command) |command| {
        switch (command) {
            .rust_app => {
                if (options.wasm_session_test) {
                    const accepted = !rendering and camera_overlay.canShow() and camera_live.state == .idle and nih_app_display_available();
                    const reply = wasmFixtureStart(accepted, accepted, &presentApp);
                    session.write(SerialSink{}, if (reply == 0) "Starting Rust sample; q or Esc cancels.\r\n" else "Rust sample unavailable.\r\n");
                } else if (options.rust_session) {
                    const accepted = !rendering and camera_overlay.canShow() and camera_live.state == .idle and nih_app_display_available();
                    const result = if (accepted) rust_session.start(&presentApp) else -3;
                    if (result != 0 and renderer_ready) renderer.invalidate();
                    const app_report = .{ .status = @as(u32, @bitCast(result)), .frames = rust_session.frames() };
                    log.record("NIHOS_NATIVE_APP_START", null, .{ "status", "frames" }, &app_report);
                    session.write(SerialSink{}, if (result == 0) "Rust sample | 0/1: state | q or Esc: return\r\n" else "Rust sample unavailable.\r\n");
                } else session.write(SerialSink{}, "Rust sample unavailable.\r\n");
            },
            .camera, .camera_live => {
                const accepted = options.camera_id and camera_live.state == .idle and nih_device_request(if (command == .camera_live and !options.camera_diagnostics) 30 else 26);
                if (accepted and command == .camera_live) _ = camera_live.start();
                session.write(SerialSink{}, if (!accepted) "Camera unavailable or busy.\r\n" else if (command == .camera_live) "Camera preview: press a key to stop.\r\n" else "Taking a camera snapshot. Press a key to close after it appears.\r\n");
            },
            .mem => {
                session.write(SerialSink{}, "CPU0 owner only (bytes; excludes stacks/display):\r\n");
                if (tasks.memory.localUsage()) |usage| sessionUsage("SRAM boot arena", usage.capacity, usage.free) else session.write(SerialSink{}, "SRAM boot arena unavailable\r\n");
                if (tasks.memory.reusable.localUsage()) |usage| sessionUsage("PSRAM reusable heap", usage.capacity, usage.free) else session.write(SerialSink{}, "PSRAM reusable heap unavailable\r\n");
            },
            .tasks => {
                session.write(SerialSink{}, "Published runtime counters (per-field snapshots):\r\n");
                for (0..2) |index| {
                    const observed = tasks.report(@intCast(index));
                    session.write(SerialSink{}, "hart ");
                    session.number(SerialSink{}, @intCast(index));
                    session.write(SerialSink{}, " ticks=");
                    session.number(SerialSink{}, observed.ticks);
                    session.write(SerialSink{}, " switches=");
                    session.number(SerialSink{}, observed.switches);
                    session.write(SerialSink{}, " calls=");
                    session.number(SerialSink{}, observed.calls);
                    session.write(SerialSink{}, "\r\n");
                }
                session.write(SerialSink{}, "Normal boot runs bootstrap/idle; no user apps yet.\r\n");
            },
            .@"suspend" => {
                session.write(SerialSink{}, "Entering standby (display off, LP core active)... Press any key/touch to resume.\r\n");
                setBacklight(false);

                // Save sealed Suspend-to-RAM snapshot into LP SRAM
                var snap = suspend_support.SuspendSnapshot{
                    .hart_id = 0,
                    .mstatus = asm volatile ("csrr %[val], mstatus"
                        : [val] "=r" (-> u32),
                    ),
                    .sp = asm volatile ("mv %[val], sp"
                        : [val] "=r" (-> u32),
                    ),
                    .ra = asm volatile ("mv %[val], ra"
                        : [val] "=r" (-> u32),
                    ),
                };
                snap.seal();
                _ = suspend_support.saveSnapshot(suspend_support.lp_snapshot_address, snap);

                _ = lp_core.boot(lp_core.NativeMmio{}, &lp_core.default_standby_stub);
                while (true) {
                    asm volatile ("wfi" ::: .{ .memory = true });
                    const byte = diagnosticSerialRead();
                    if (byte >= 0) break;
                    if (nih_touch_available()) {
                        var ev: pointer.Event = .{ .kind = .cancel };
                        if (nih_touch_pop(&ev)) break;
                    }
                    if (options.keyboard_i2c and (model.input_sources & console.keys.capability(.tab5_keyboard) != 0)) {
                        // SAFETY: Destination buffer populated by keyboard.poll
                        var events: [4]console.keyboard.Event = undefined;
                        if (keyboard.poll(&events)) |count| {
                            if (count > 0) break;
                        } else |_| {}
                    }
                }
                const lp_stat = lp_core.status(lp_core.NativeMmio{});
                const verified = if (suspend_support.loadSnapshot(suspend_support.lp_snapshot_address)) |s| s.isValid() else false;
                setBacklight(true);
                session.write(SerialSink{}, "Resumed from standby. LP heartbeat: ");
                session.number(SerialSink{}, lp_stat.heartbeat);
                session.write(SerialSink{}, if (verified) " (state retained)\r\n" else " (state invalid)\r\n");
                _ = drawSession();
            },
            else => unreachable,
        }
    }
    if (session.view != before) {
        if (session.view == .logs) {
            for (journal.spans()) |part| (SerialSink{}).write(part);
            (SerialSink{}).write("\r\nEsc: launcher\r\n");
        }
        const values = .{ .from = @as(u32, @backingInt(before)), .to = @as(u32, @backingInt(session.view)) };
        log.record("NIHOS_NATIVE_SESSION_VIEW", null, .{ "from", "to" }, &values);
    }
    session.finishInput(key, before, SerialSink{});
    @atomicStore(u32, &dirty, 1, .release);
}
noinline fn sessionUsage(label: []const u8, capacity: u32, free: u32) linksection(if (options.rust_session) ".flash.text.rust_app" else ".text") void {
    session.write(SerialSink{}, label);
    session.write(SerialSink{}, " capacity=");
    session.number(SerialSink{}, capacity);
    session.write(SerialSink{}, " free=");
    session.number(SerialSink{}, free);
    session.write(SerialSink{}, " used=");
    session.number(SerialSink{}, capacity - free);
    session.write(SerialSink{}, "\r\n");
}
const xy_memory_header linksection(".flash.rodata.display") = "CPU0 owner only (bytes; excludes stacks/display):\n".*;
const xy_tasks_header linksection(".flash.rodata.display") = "Published runtime counters (per-field snapshots):\n".*;
const xy_tasks_footer linksection(".flash.rodata.display") = "Bootstrap/idle counters; not an application task list.\n".*;
// One bounded capture on explicit open/refresh. Published task fields are not
// an atomic scheduler dump; owner-local heaps do not include stacks/display.
noinline fn captureXySystem() linksection(if (xy_workspace) ".flash.xytext" else if (options.camera_id) ".flash.text.devices" else ".text") void {
    if (scratch.vm.running) return;
    scratch.replayInput();
    switch (scratch.takeSystemRequest()) {
        .none => return,
        .log => {
            scratch.snapshot.dropped = journal.dropped;
            for (journal.spans()) |part| scratch.snapshot.write(part);
        },
        .memory => {
            scratch.snapshot.write(&xy_memory_header);
            scratch.snapshot.usage("SRAM boot arena", tasks.memory.localUsage());
            scratch.snapshot.usage("PSRAM reusable heap", tasks.memory.reusable.localUsage());
        },
        .tasks => {
            scratch.snapshot.write(&xy_tasks_header);
            for (0..2) |index| scratch.snapshot.counters(@intCast(index), tasks.report(@intCast(index)));
            scratch.snapshot.write(&xy_tasks_footer);
        },
    }
    scratch.finishSystemCapture();
}
noinline fn traceScratch(log: anytype) linksection(".flash.xytext") void {
    if (scratch.vm.running) return;
    if (!xy_trace or (scratch.revision == last_xy_trace_revision and xy_input_bytes == last_xy_input_bytes)) return;
    last_xy_trace_revision = scratch.revision;
    last_xy_input_bytes = xy_input_bytes;
    var fnv: u32 = 0x811c9dc5;
    for (scratch.doc.slice()) |byte| fnv = (fnv ^ byte) *% 0x01000193;
    var buffer_hash: u32 = 0x811c9dc5;
    if (scratch.mode == .system) for (scratch.snapshot.slice()) |byte| {
        buffer_hash = (buffer_hash ^ byte) *% 0x01000193;
    };
    const values: extern struct { revision: u32, bytes: u32, cursor: u32, fnv: u32, mode: u32, frames: u32, input_bytes: u32, pending_utf8: u32, status: u32, buffer_kind: u32, buffer_bytes: u32, buffer_hash: u32, tx_dropped: u32 } = .{ .revision = scratch.revision, .bytes = scratch.doc.len, .cursor = scratch.doc.cursor, .fnv = fnv, .mode = @backingInt(scratch.mode), .frames = runtime.snapshot().frames, .input_bytes = xy_input_bytes, .pending_utf8 = scratch.utf8_length, .status = @backingInt(scratch.status), .buffer_kind = if (scratch.mode == .system) @as(u32, @backingInt(scratch.snapshot.kind)) + 1 else 0, .buffer_bytes = if (scratch.mode == .system) @intCast(scratch.snapshot.length) else 0, .buffer_hash = buffer_hash, .tx_dropped = nih_diagnostic_serial_dropped() };
    log.record("NIHOS_NATIVE_XY_STATE", null, .{ "revision", "bytes", "cursor", "fnv", "mode", "frames", "input_bytes", "pending_utf8", "status", "buffer_kind", "buffer_bytes", "buffer_hash", "tx_dropped" }, &values);
    if (scratch.status == .scheme_result or scratch.status == .scheme_error) {
        (SerialSink{}).write("\nNIHOS_NATIVE_XY_REPLY data=");
        const digits = "0123456789abcdef";
        for (scratch.reply[0..scratch.reply_length]) |b| (SerialSink{}).write(&.{ digits[b >> 4], digits[b & 15] });
        (SerialSink{}).write("\n");
    }
    const graphics = @import("xy_render_runtime.zig");
    const render_values: extern struct { frames: u32, stack_used: u32, failed: u32, font: u32, size: u32, axis: u32, foreground: u32, background: u32 } = .{ .frames = graphics.frames, .stack_used = graphics.stack_used, .failed = graphics.failed, .font = scratch.vm.view.style.style_id, .size = scratch.vm.view.style.body_px, .axis = scratch.vm.view.style.axis, .foreground = scratch.vm.view.appearance.foreground, .background = scratch.vm.view.appearance.background };
    log.record("NIHOS_NATIVE_XY_RENDER", null, .{ "frames", "stack_used", "failed", "font", "size", "axis", "foreground", "background" }, &render_values);
    const nav = &scratch.nav;
    const reading_values: extern struct { screen: u32, book: u32, chapter: u32, offset: u32, end: u32, total: u32, error_code: u32 } = .{ .screen = @backingInt(nav.screen), .book = nav.book, .chapter = nav.chapter, .offset = nav.offset, .end = nav.end, .total = nav.text_length, .error_code = nav.error_code };
    log.record("NIHOS_NATIVE_XY_READER", null, .{ "screen", "book", "chapter", "offset", "end", "total", "error_code" }, &reading_values);
}
noinline fn traceIdle(log: anytype, now: u64, scanout: u32, dma_error: u32) linksection(".flash.xytext") void {
    if (now - last_xy_idle_report < 1_000_000) return;
    last_xy_idle_report = now;
    const graphics = @import("xy_render_runtime.zig");
    const values: extern struct { render_frames: u32, scanout_frames: u32, published_bytes: u32, backing_payload: u32, backing_reserved: u32, dma_error: u32 } = .{ .render_frames = graphics.frames, .scanout_frames = scanout, .published_bytes = graphics.published_bytes, .backing_payload = graphics.backing_payload, .backing_reserved = graphics.backing_reserved, .dma_error = dma_error };
    log.record("NIHOS_NATIVE_XY_IDLE", null, .{ "render_frames", "scanout_frames", "published_bytes", "backing_payload", "backing_reserved", "dma_error" }, &values);
}
noinline fn drawSession() linksection(if (xy_workspace) ".flash.xytext" else if (options.camera_id) ".flash.text.devices" else if (options.rust_session) ".flash.text.rust_app" else ".text") bool {
    if (!renderer_ready) {
        @memset(@import("std").mem.asBytes(renderer), 0);
        renderer_ready = true;
    }
    if (renderer.moving() and !renderer.finish(frame(), 1440, palette())) return false;
    if (shown_session_view != session.view) renderer.invalidate();
    if (xy_workspace) {
        const graphics = @import("xy_render_runtime.zig");
        if (!graphics.draw(scratch, frame())) return false;
        if (graphics.published_bytes != 0 and !present()) return false;
        shown_session_view = session.view;
        shown_session_revision = scratch.revision;
        return true;
    }
    if (session.view == .logs) {
        console.snapshot.fill(live_text, &model, journal.spans(), journal.dropped);
        // The boot snapshot's controls no longer apply after session handoff.
        @memset(live_text.cells[5 * geometry.columns .. 6 * geometry.columns], ' ');
        const hint = "Esc: launcher | Ctrl-C: return";
        @memcpy(live_text.cells[5 * geometry.columns ..][0..hint.len], hint);
    } else session.render(live_text);
    if (!renderer.submit(frame(), 1440, live_text, palette()) or !presentDamage()) return false;
    shown_session_view = session.view;
    shown_session_revision = if (xy_workspace) scratch.revision else session.revision;
    return true;
}
// Milestone drawing runs only after display/Flash startup, never in an IRQ.
noinline fn updateSplash(selected: boot.Status, milestone: bool, controls: bool) linksection(if (xy_workspace) ".flash.xytext" else if (options.camera_id) ".flash.text.devices" else ".text") bool {
    const painted = if (milestone)
        boot.updateLandscapePlacedRgb565Le(".flash.rodata.boot_graphics", frame(), 720, 1280, 1440, progress, selected)
    else
        boot.recolorLandscapePlacedRgb565Le(".flash.rodata.boot_graphics", frame(), 720, 1280, 1440, progress, selected);
    if (!painted) return false;
    if (controls and !paintTouchControl()) return false;
    inline for (boot.landscape_damage, 0..) |box, index| {
        if (index != 2 or milestone) {
            for (1280 - box.x - box.width..1280 - box.x) |y| {
                const start = (y * 1440 + box.y * 2) & ~@as(usize, 63);
                const end = (y * 1440 + (box.y + box.height) * 2 + 63) & ~@as(usize, 63);
                if (!flushSpan(start, end)) return false;
            }
        }
    }
    if (controls and options.devices and touch_available and model.input_available and !model.failure_latched) {
        const box = pointer.view_button;
        for (1280 - box.x - box.width..1280 - box.x) |y| {
            const start = (y * 1440 + box.y * 2) & ~@as(usize, 63);
            const end = (y * 1440 + (box.y + box.height) * 2 + 63) & ~@as(usize, 63);
            if (!flushSpan(start, end)) return false;
        }
    }
    return true;
}
pub noinline fn service(log: anytype) linksection(if (@hasDecl(options, "sqld") and options.sqld) ".flash.sqldtext" else if (xy_workspace) ".flash.xytext" else ".text") bool {
    if (!foregroundCore()) return false;
    // Headless repeat uses this same foreground entry and dispatcher; only its
    // UART and presenter are substituted, and no scanout is implied.
    if (options.wasm_interactive_repeat) {
        if (session_active) wasmInteractivePoll(log);
        return true;
    }
    if (!options.console_live or !runtime.active()) return true;
    if (!clock_ready or rendering) return false;
    const observed = runtime.snapshot();
    if (observed.fault != 0) return false;
    const now = clock.timer().counter() orelse return false;
    poll(now, log);
    if (comptime xy_workspace) {
        if (session_active and scratch.hasContinuation()) {
            if (!xy_continuation_active) {
                const event: extern struct { state: u32 } = .{ .state = 1 };
                if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_CONT_STATE", null, .{"state"}, &event);
                xy_continuation_active = true;
                xy_sliced_active = false;
                xy_sliced_cancel_seen = false;
                xy_sliced_collections = 0;
            }
            nih_xy_resume(scratch);
            const gc = &scratch.continuation.lease;
            if (gc.cursor != null and !xy_sliced_active) {
                const event: extern struct { state: u32 } = .{ .state = 1 };
                if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_GC_STATE", null, .{"state"}, &event);
                xy_sliced_active = true;
            }
            if (gc.cancel_pending and !xy_sliced_cancel_seen) {
                const event: extern struct { state: u32 } = .{ .state = 2 };
                if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_GC_STATE", null, .{"state"}, &event);
                xy_sliced_cancel_seen = true;
            }
            if (gc.collections != xy_sliced_collections) {
                xy_sliced_collections = gc.collections;
                const event: extern struct { count: u32 } = .{ .count = @intCast(gc.collections) };
                if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_GC_DONE", null, .{"count"}, &event);
                xy_sliced_active = false;
            }

            if (!scratch.vm.running) {
                const event: extern struct { state: u32 } = .{ .state = 2 };
                if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_CONT_STATE", null, .{"state"}, &event);
                xy_continuation_active = false;
                scratch.replayInput();
            }
        } else if (xy_continuation_active) {
            const event: extern struct { state: u32 } = .{ .state = 3 };
            if (comptime xy_trace) log.record("NIHOS_NATIVE_XY_CONT_STATE", null, .{"state"}, &event);
            xy_continuation_active = false;
            scratch.replayInput();
        }
    }
    if (options.wasm_session_test and wasmFixtureReserved()) {
        _ = wasmFixtureServiceUi();
        if (wasmFixtureReserved()) return true;
    }
    if (options.rust_session and rust_session.active()) return true;
    // Input may dismiss an overlay while the next frame is already in DMA.
    // Drain it before a full shell repaint competes for PSRAM/cache bandwidth.
    if (!camera_live.canRepaint()) return true;
    if (camera_overlay.state == .visible) return true;
    if (options.rust_display) {
        if (!rust_dirty) return true;
        rendering = true;
        defer rendering = false;
        const rust_scratch = serviceBacking(160 * 80 * 2);
        if (nih_rust_owner_render(frame().ptr, board.frame_bytes, rust_scratch, rust_scratch.len, rust_selected) != 0) return false;
        // Logical rectangle (16,16)..(176,96) maps to physical rows 1104..1264.
        for (1104..1264) |y| {
            const start = (y * 1440 + 16 * 2) & ~@as(usize, 63);
            const end = (y * 1440 + 96 * 2 + 63) & ~@as(usize, 63);
            if (!flushSpan(start, end)) return false;
        }
        rust_dirty = false;
        const result: extern struct { selected: u32, frames: u32 } = .{ .selected = rust_selected, .frames = observed.frames };
        log.record("NIHOS_RUST_APP_PRESENT", null, .{ "selected", "frames" }, &result);
        return true;
    }
    const next_status = status();
    const forced = shown_status != next_status or shown_details != model.details or revision != shown_revision or camera_overlay.state == .repaint_pending or camera_overlay.state == .recovery_pending;
    const new_frame = observed.frames != last_frame;
    if (!new_frame and !forced) return true;
    last_frame = observed.frames;
    const changed = @atomicRmw(u32, &dirty, .Xchg, 0, .acquire) != 0;
    if (session_active) {
        const font_attached = if (comptime xy_workspace) blk: {
            const graphics = @import("xy_render_runtime.zig");
            const attached = graphics.probePagedFont();
            if (graphics.font_probe_state != logged_font_state) {
                logged_font_state = graphics.font_probe_state;
                const font_values: extern struct { state: u32, rc: u32 } = .{ .state = graphics.font_probe_state, .rc = @bitCast(graphics.font_probe_rc) };
                log.record("NIHOS_NATIVE_FONT", null, .{ "state", "rc" }, &font_values);
            }
            break :blk attached;
        } else false;
        const repaint = if (xy_workspace) font_attached or console.xy_presentation.needed(.{
            .content = shown_session_revision != scratch.revision,
            .view = shown_session_view != session.view,
            .overwritten = camera_overlay.state == .repaint_pending or camera_overlay.state == .recovery_pending,
            .background = changed,
        }) else changed or shown_session_view != session.view or shown_session_revision != session.revision or renderer.moving();
        if (comptime xy_trace) traceIdle(log, now, observed.frames, observed.dma_error);
        if (repaint) {
            rendering = true;
            defer rendering = false;
            if (!drawSession()) return false;
            if (comptime xy_trace) traceScratch(log);
            if (camera_overlay.repainted()) |result| {
                const values: extern struct { kind: u32, sequence: u32, view: u32, line_bytes: u32, selected: u32, frames: u32 } = .{ .kind = switch (result) {
                    .dismissal => 1,
                    .recovery => 2,
                }, .sequence = switch (result) {
                    .dismissal => |seq| seq,
                    .recovery => 0,
                }, .view = @backingInt(session.view), .line_bytes = @intCast(session.length), .selected = @intCast(session.selected), .frames = runtime.snapshot().frames };
                log.record("NIHOS_NATIVE_CAMERA_UI_REPAINT", null, .{ "kind", "sequence", "view", "line_bytes", "selected", "frames" }, &values);
            }
            return true;
        }
        // Serial/no-op/read-only input still needs a state receipt, not a repaint.
        if (comptime xy_trace) traceScratch(log);
        return true;
    }
    const selected = status();
    const target = model.dyeTarget();
    const old_progress = progress;
    if (new_frame and progress < target) progress = @intCast(@min(@as(u16, progress) + 3, target));
    const full = forced;
    rendering = true;
    defer rendering = false;
    if (model.details) {
        if (renderer_ready and renderer.moving() and new_frame) {
            const started = clock.timer().counter() orelse return false;
            const cycles = asm volatile ("csrr %[value], mcycle"
                : [value] "=r" (-> u32),
            );
            if (!renderer.step(frame(), 1440, palette())) return false;
            const copied = clock.timer().counter() orelse return false;
            if (!presentDamage()) return false;
            const ended = clock.timer().counter() orelse return false;
            const cycles_end = asm volatile ("csrr %[value], mcycle"
                : [value] "=r" (-> u32),
            );
            cpu_mhz = (cycles_end -% cycles) / @max(@as(u32, @intCast(@min(ended - started, 0xffff_ffff))), 1);
            max_copy_us = @max(max_copy_us, @as(u32, @intCast(@min(copied - started, 0xffff_ffff))));
            max_cache_us = @max(max_cache_us, @as(u32, @intCast(@min(ended - copied, 0xffff_ffff))));
            max_scroll_us = @max(max_scroll_us, @as(u32, @intCast(@min(ended - started, 0xffff_ffff))));
            if (renderer.distance <= geometry.cell_height * 2) line_step_us = @max(line_step_us, @as(u32, @intCast(@min(ended - started, 0xffff_ffff))));
        }
        if (full or (changed and (!renderer_ready or !renderer.moving()) and now - last_render >= 33_333)) {
            if (!drawDetails()) return false;
            last_render = now;
        } else if (changed) @atomicStore(u32, &dirty, 1, .release);
    } else if (full and shown_details) {
        // Returning from diagnostics overwrote the whole splash.
        if (!boot.paintLandscapePlacedRgb565Le(".flash.rodata.boot_graphics", frame(), 720, 1280, 1440, progress, selected) or !paintTouchControl() or !present()) return false;
    } else if (full or progress != old_progress) {
        // A revision alone must not erase the same status label. Flush only
        // modified regions rather than all 1.8 MiB on every dye step.
        if (!updateSplash(selected, shown_status != selected, full)) return false;
    }
    shown_revision = revision;
    shown_status = selected;
    shown_details = model.details;
    if (!settled_reported and !model.details and progress == 255 and target == 255) {
        settled_reported = true;
        const values: extern struct { frames: u32, progress: u32, target: u32 } = .{ .frames = runtime.snapshot().frames, .progress = progress, .target = target };
        log.record("NIHOS_NATIVE_UI_SETTLED", null, .{ "frames", "progress", "target" }, &values);
    }
    if (session_pending and progress == 255) {
        if (ime_reset_blocked) return true;
        if (model.details) {
            // A late boot-time Esc may have selected logs. Publish the final
            // splash/settled record before the next frame hands over the UI.
            model.details = false;
            revision +%= 1;
            return true;
        }
        beginSession(log);
        return drawSession();
    }
    return true;
}

fn presentApp(bytes: [*]const u8, len: u32) linksection(".flash.text.rust_app") callconv(.c) i32 {
    if (comptime options.wasm_session_test and !options.console_live) {
        return (fixture_presenter orelse return -5)(bytes, len);
    }
    if (rendering or camera_overlay.state == .visible) return -3;
    rendering = true;
    defer rendering = false;
    if (!@import("app_presenter").copy(frame(), bytes[0..len])) return -1;
    for (1104..1264) |y| {
        const start = (y * 1440 + 16 * 2) & ~@as(usize, 63);
        const end = (y * 1440 + 96 * 2 + 63) & ~@as(usize, 63);
        if (!flushSpan(start, end)) return -4;
    }
    return 0;
}
pub noinline fn checkpoint(log: anytype) bool {
    if (!options.console_live) return true;
    if (!model.atSafeCheckpoint()) return true;
    const entered: extern struct { frames: u32, last_stage: u32 } = .{ .frames = runtime.snapshot().frames, .last_stage = if (model.last_complete) |stage| @as(u32, @backingInt(stage)) + 1 else 0 };
    log.record("NIHOS_NATIVE_UI_PAUSE", null, .{ "frames", "last_stage" }, &entered);
    while (model.atSafeCheckpoint()) {
        if (!service(log)) return false;
        asm volatile ("wfi" ::: .{ .memory = true });
    }
    const resumed: extern struct { frames: u32 } = .{ .frames = runtime.snapshot().frames };
    log.record("NIHOS_NATIVE_UI_RESUME", null, .{"frames"}, &resumed);
    return true;
}
/// Direct fatal path: no allocation, scheduler, key requirement or IRQ dependence.
pub noinline fn failureFrame() bool {
    if (!options.console_live or !clock_ready or !runtime.active() or rendering or runtime.snapshot().fault != 0) return false;
    failed();
    if (renderer_ready) renderer.invalidate();
    rendering = true;
    defer rendering = false;
    return drawDetails();
}
pub noinline fn liveReport(log: anytype, comptime ready: bool) linksection(if (options.devices) ".flash.text.devices" else ".text") void {
    const values: extern struct { frames: u32, clock_hz: u32, sources: u32, view: u32, progress: u32, target: u32 } = .{ .frames = runtime.snapshot().frames, .clock_hz = @as(u32, 1_000_000), .sources = @as(u32, model.input_sources), .view = @as(u32, @intFromBool(model.details)), .progress = @as(u32, progress), .target = @as(u32, model.dyeTarget()) };
    if (ready) {
        if (renderer_ready) {
            const stats: extern struct { full: u32, partial: u32, scrolls: u32, steps: u32, max_step_us: u32, copy_us: u32, cache_us: u32, cache_chunk_us: u32, line_step_us: u32, cpu_mhz: u32 } = .{ .full = renderer.full_paints, .partial = renderer.partial_updates, .scrolls = renderer.scrolls, .steps = renderer.steps, .max_step_us = max_scroll_us, .copy_us = max_copy_us, .cache_us = max_cache_us, .cache_chunk_us = max_cache_chunk_us, .line_step_us = line_step_us, .cpu_mhz = cpu_mhz };
            log.record("NIHOS_NATIVE_CONSOLE_RENDER", null, .{ "full", "partial", "scrolls", "steps", "max_step_us", "copy_us", "cache_us", "cache_chunk_us", "line_step_us", "cpu_mhz" }, &stats);
        }
        const io: extern struct { tx_dropped: u32 } = .{ .tx_dropped = nih_diagnostic_serial_dropped() };
        log.record("NIHOS_NATIVE_UI_IO", null, .{"tx_dropped"}, &io);
    }
    log.record(if (ready) "NIHOS_NATIVE_UI_READY" else "NIHOS_NATIVE_UI_START", null, .{ "frames", "clock_hz", "sources", "view", "progress", "target" }, &values);
}

pub fn timer() @import("timer_group").Timer {
    return clock.timer();
}

// Foreground only, after the same Flash/display startup as updateSplash.
noinline fn paintTouchControl() linksection(if (xy_workspace) ".flash.xytext" else if (options.camera_id) ".flash.text.devices" else ".text") bool {
    if (!options.devices or !touch_available or !model.input_available or model.failure_latched) return true;
    const box = pointer.view_button;
    return console.raster.paintControl(".flash.rodata.display", frame(), 1440, .{ .left = box.x, .top = box.y, .right = box.x + box.width, .bottom = box.y + box.height }, if (model.details) "SPLASH" else "LOGS", palette());
}

extern fn nih_xy_resume(*console.scratch.Model) callconv(.c) void;
