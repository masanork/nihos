//! RAM workspace over the shared xy Document and bounded Scheme runtime.
//! Normal boot uses render_session; render() retains a fixed-cell projection
//! for console fixtures. Storage uses copied provider requests; no shell access is exposed.
const std = @import("std");
pub const input = @import("../console/session_input.zig");
pub const scheme = @import("scheme_runtime.zig");
pub const document = @import("document.zig");
// Immutable presentation text follows the existing diagnostic font placement;
// host targets retain their ordinary read-only segment.
pub const help_text linksection(if (@import("builtin").os.tag == .freestanding) ".flash.rodata.display" else if (@import("builtin").object_format == .macho) "__TEXT,__const" else ".rodata") = "Type directly into *scratch*.\n\nArrows: move   Backspace: delete before\nCtrl-D: delete after   Ctrl-Z: undo\nEsc: minibuffer   Ctrl-C: cancel\n\nMinibuffer: Scheme expression or command\nCommands: files, save, new, repl, console, log, mem, tasks, ls, space, gen, undo, forget-undo\nJapanese input: Ctrl-Space / Ctrl-\\ / JP key toggles; Space converts; 1-8 picks\nStatus bar tap: Home | ファイル | 保存 | [かな]/[英]\nEval source: eval-buffer   Reset VM: reset-scheme\n\nSave: (buffer/save! \"name\")\nLoad: (buffer/load! \"name\")\nStorage must be available.\n\nEnter or Esc: return to *scratch*".*;
pub const Doc = document.Document(4096, 256, 2048, 1, 64);
pub const camera = @import("camera.zig");
pub const card = @import("card.zig");
pub const soft_keyboard = @import("soft_keyboard.zig");
pub const ime_omni = @import("ime_omni.zig");
pub const standard_ime = @import("standard_ime.zig");
const ime_dict = @import("dict.zig");
const default_ime_bytes linksection(scheme.data_section) = @embedFile("fixtures/jisyo_s_nfst.bin").*;
pub const system = @import("system_buffer.zig");
pub const navigation = @import("navigation.zig");
pub const Mode = enum { edit, command, help, system };
pub const Status = enum { none, buffer_full, undo_full, invalid_input, unknown_command, scheme_result, scheme_error, command_full, read_only, scheme_running, scheme_cancelling };

const default_commands linksection(scheme.data_section) = ("(command/register! \"log\" (lambda () (system/log))) " ++
    "(command/register! \"mem\" (lambda () (system/memory))) " ++
    "(command/register! \"tasks\" (lambda () (system/tasks))) " ++
    "(command/register! \"ls\" (lambda () (fs/list))) " ++
    "(command/register! \"space\" (lambda () (fs/space))) " ++
    "(command/register! \"gen\" (lambda () (fs/generation))) " ++
    "(command/register! \"undo\" (lambda () (buffer/undo!))) " ++
    "(command/register! \"forget-undo\" (lambda () (buffer/forget-undo!)))").*;

const status_0 linksection(scheme.data_section) = "Buffer full".*;

const status_1 linksection(scheme.data_section) = "Undo full: Esc, forget-undo releases history".*;

const status_2 linksection(scheme.data_section) = "Invalid input".*;

const status_3 linksection(scheme.data_section) = "Unknown command: Esc, help".*;

const status_4 linksection(scheme.data_section) = "Command too long; cancel or edit before evaluating".*;

const status_5 linksection(scheme.data_section) = "Read-only system buffer".*;
const status_6 linksection(scheme.data_section) = "Running Scheme (Ctrl-C to cancel)".*;
const status_7 linksection(scheme.data_section) = "Cancelling Scheme...".*;
const repl_prompt_prefix linksection(scheme.data_section) = "> ".*;
const repl_err_prefix linksection(scheme.data_section) = "! ".*;
const repl_newline linksection(scheme.data_section) = "\n".*;
const repl_help_text linksection(scheme.data_section) = "# Scheme式: (+ 1 2), (define x 10), (fs/list), (fs/space), (view/get 'size)\n# コマンド: help, ls, space, gen, mem, tasks, log, wifi, doc, save, clear, reset, home, edit, files\n".*;
const repl_reset_msg linksection(scheme.data_section) = "# Scheme VM をリセットしました\n".*;
const repl_cancelled_msg linksection(scheme.data_section) = "! Cancelled\n".*;
const repl_save_no_name_msg linksection(scheme.data_section) = "! 文書名が未設定です: (buffer/save! \"name\") または files で保存\n".*;
const repl_saved_msg linksection(scheme.data_section) = "# 保存しました\n".*;
const repl_save_err_msg linksection(scheme.data_section) = "! Storage error\n".*;
const repl_cmd_help linksection(scheme.data_section) = "help".*;
const repl_cmd_qmark linksection(scheme.data_section) = "?".*;
const repl_cmd_clear linksection(scheme.data_section) = "clear".*;
const repl_cmd_cls linksection(scheme.data_section) = "cls".*;
const repl_cmd_home linksection(scheme.data_section) = "home".*;
const repl_cmd_edit linksection(scheme.data_section) = "edit".*;
const repl_cmd_files linksection(scheme.data_section) = "files".*;
const repl_cmd_doc linksection(scheme.data_section) = "doc".*;
const repl_cmd_wifi linksection(scheme.data_section) = "wifi".*;
const repl_cmd_reset linksection(scheme.data_section) = "reset".*;
const repl_cmd_save linksection(scheme.data_section) = "save".*;
const repl_cmd_repl linksection(scheme.data_section) = "repl".*;
const repl_cmd_console linksection(scheme.data_section) = "console".*;
const repl_cmd_mem linksection(scheme.data_section) = "mem".*;
const repl_cmd_tasks linksection(scheme.data_section) = "tasks".*;
const repl_cmd_log linksection(scheme.data_section) = "log".*;
const repl_cmd_ls linksection(scheme.data_section) = "ls".*;
const repl_cmd_space linksection(scheme.data_section) = "space".*;
const repl_doc_prefix linksection(scheme.data_section) = "# doc: ".*;
const repl_doc_scratch linksection(scheme.data_section) = "*scratch*".*;
const repl_doc_open_paren linksection(scheme.data_section) = " (".*;
const repl_doc_bytes_suffix linksection(scheme.data_section) = " B)".*;
const repl_doc_dirty linksection(scheme.data_section) = " *".*;
const repl_wifi_prefix linksection(scheme.data_section) = "# wifi: ".*;
const repl_wifi_connected linksection(scheme.data_section) = "connected".*;
const repl_wifi_connecting linksection(scheme.data_section) = "connecting".*;
const repl_wifi_failed linksection(scheme.data_section) = "failed".*;
const repl_wifi_disconnected linksection(scheme.data_section) = "disconnected".*;
const repl_wifi_unavailable linksection(scheme.data_section) = "unavailable".*;
const repl_wifi_ip_prefix linksection(scheme.data_section) = " ip=".*;
const repl_wifi_dot linksection(scheme.data_section) = ".".*;
const repl_wifi_jst_prefix linksection(scheme.data_section) = " jst=".*;
const repl_wifi_space linksection(scheme.data_section) = " ".*;

pub const LearningSession = @import("learning_session.zig").Session;
/// CPU0-only terminal attachment. The producer keeps the cells and context
/// alive until detach; each snapshot is borrowed only for the current draw.
pub const TerminalPort = struct {
    pub const View = @import("render_protocol.zig").TerminalView;
    context: *anyopaque,
    snapshot: *const fn (*anyopaque, *View) bool,
    write: *const fn (*anyopaque, []const u8) bool,
    close: *const fn (*anyopaque) void,
};
/// Foreground-only private input sink. The owner must wipe its own state in
/// close and keep it alive until detach; input never enters document history.
pub const PrivateInputPort = struct {
    pub const View = @import("render_protocol.zig").PrivateInputView;
    context: *anyopaque,
    key: *const fn (*anyopaque, input.Key) bool,
    close: *const fn (*anyopaque) void,
    snapshot: *const fn (*anyopaque, *View) bool,
};
/// Optional externally owned IME worker. All callbacks run on the serialized
/// workspace owner. The port remains attached until its pending I/O drains.
pub const AsyncImePort = struct {
    context: *anyopaque,
    busy: *const fn (*anyopaque) bool,
    start: *const fn (*anyopaque, *Model) bool,
    cancel: *const fn (*anyopaque, *Model) void,
    poll: *const fn (*anyopaque, *Model, usize) bool,
};
const DeferredTouchKind = enum { down, move, up, cancel };
const FileAction = enum(u8) { none, list, load, save, remove };
pub const Model = struct {
    pub const TerminalPortType = TerminalPort;
    pub const PrivateInputPortType = PrivateInputPort;
    pub const PrivateInputKey = input.Key;
    camera: camera.Client,
    card: card.Client,
    storage_client: scheme.storage.Client,
    doc: Doc,
    nav: navigation.State,
    learning: ?*@import("learning_session.zig").Session,
    terminal: ?TerminalPort,
    private_input: ?PrivateInputPort,
    wifi: struct {
        ssid: [32]u8,
        password: [63]u8,
        ssid_len: u8,
        password_len: u8,
        field: u8,
        invalid: u8,
        pending: enum(u8) { none, connect, disconnect, forget, scan },
    },
    vm: scheme.Runtime,
    continuation: ScratchDispatch,
    continuation_authority: ScratchDispatchAuthority,
    reply: [128]u8,
    reply_length: usize,
    command_overflow: bool,
    snapshot: system.Snapshot,
    request: system.Request,
    mode: Mode,
    status: Status,
    revision: u32,
    command: [256]u8,
    command_length: usize,
    top_row: usize,
    serial: input.Serial,
    hid: input.Hid,
    deferred_serial: [512]u8,
    deferred_serial_delta: [512]u8,
    deferred_serial_first: u64,
    deferred_serial_last: u64,
    deferred_serial_count: u16,
    deferred: [64]input.Key,
    deferred_count: u8,
    deferred_touch: [8]struct { x: u32, y: u32, kind: DeferredTouchKind },
    deferred_touch_count: u8,
    deferred_overflow: bool,
    utf8: [4]u8,
    utf8_length: u3,
    utf8_needed: u3,
    /// Set by the session layer from the Tab5 keyboard probe (or a host
    /// that knows better). While true the soft keyboard stays hidden.
    physical_keyboard: bool,
    /// Dismissal is recorded against the input context that was active,
    /// so it expires by itself when the context changes.
    soft_keyboard_dismissed: bool,
    soft_keyboard_context: u8,
    soft_keyboard_state: soft_keyboard.State,
    portrait_touch: bool,
    /// Start point of the current touch, for edge-gesture recognition.
    touch_start_x: u32,
    touch_start_y: u32,
    touch_tracking: bool,
    touch_moved: bool,
    /// Composition state for the document screen. Starts in direct
    /// (ASCII) mode so existing editing is unchanged; the minibuffer
    /// command `ime` toggles Japanese input.
    ime: ime_omni.OmniIme,
    standard_input: standard_ime.State,
    skk_input: bool,
    /// Optional provider for the legacy SKK composition core.
    ime_provider: ?ime_omni.OmniProvider,
    async_ime: ?*const AsyncImePort,
    file_action: FileAction,
    file_arg: [scheme.storage.max_name_bytes]u8,
    file_arg_len: u8,
    saved_doc_revision: u32,
    touch_map: @import("render_protocol.zig").TouchMap,
    repl_log: [4096]u8,
    repl_len: u16,
    repl_input: [256]u8,
    repl_input_len: u16,
    repl_history: [16][128]u8,
    repl_history_lens: [16]u8,
    repl_history_count: u8,
    repl_history_cursor: u8,
    repl_awaiting_result: bool,
    repl_awaiting_system: bool,

    pub fn initInPlace(self: *Model) linksection(scheme.code_section) void {
        @memset(std.mem.asBytes(self), 0);
        self.ime = .{ .mode = .direct };
        self.nav.chapter_count = .{ 3, 13, 3, 32 };
        self.doc.revision = 1;
        self.saved_doc_revision = 1;
        self.doc.next_group_id = 1;
        self.revision = 1;
        self.resetScheme();
    }
    pub fn attachAsyncIme(self: *Model, port: *const AsyncImePort) linksection(scheme.code_section) bool {
        if (self.async_ime != null or port.busy(port.context)) return false;
        self.async_ime = port;
        return true;
    }
    pub fn detachAsyncIme(self: *Model) linksection(scheme.code_section) bool {
        const port = self.async_ime orelse return true;
        if (port.busy(port.context)) return false;
        self.async_ime = null;
        return true;
    }
    /// Called by the owning event loop; no I/O is performed by this method.
    pub fn pollAsyncIme(self: *Model, budget: usize) linksection(scheme.code_section) void {
        const port = self.async_ime orelse return;
        if (!port.busy(port.context)) return;
        if (port.poll(port.context, self, budget)) self.changed();
    }
    /// Caller retains the context and cell storage until detach; no screen is
    /// made available without an attached, explicitly started backend.
    pub fn attachTerminal(self: *Model, port: TerminalPort) linksection(scheme.code_section) bool {
        if (self.terminal != null or self.private_input != null or self.vm.running) return false;
        self.terminal = port;
        self.mode = .edit;
        self.status = .none;
        self.changed();
        return true;
    }
    pub fn detachTerminal(self: *Model) linksection(scheme.code_section) void {
        const port = self.terminal orelse return;
        self.terminal = null;
        port.close(port.context);
        self.changed();
    }
    pub fn terminalSnapshot(self: *const Model, out: *TerminalPort.View) linksection(scheme.code_section) bool {
        const port = self.terminal orelse return false;
        return port.snapshot(port.context, out);
    }
    /// The CPU0 session owner calls this after output or a visible state change.
    pub fn terminalChanged(self: *Model) linksection(scheme.code_section) void {
        if (self.terminal != null) self.changed();
    }
    /// Do not consume or replay input collected before entering private mode.
    pub fn attachPrivateInput(self: *Model, port: PrivateInputPort) linksection(scheme.code_section) bool {
        if ((self.nav.screen != .ssh and self.nav.screen != .wifi) or self.private_input != null or self.terminal != null or self.vm.running or self.deferred_count != 0 or self.deferred_serial_count != 0 or self.deferred_touch_count != 0 or self.deferred_overflow or self.utf8_length != 0 or self.serial.state != .idle) return false;
        std.crypto.secureZero(u8, std.mem.asBytes(&self.deferred));
        std.crypto.secureZero(u8, &self.deferred_serial);
        std.crypto.secureZero(u8, &self.deferred_serial_delta);
        std.crypto.secureZero(u8, &self.utf8);
        self.serial = .{};
        self.private_input = port;
        self.status = .none;
        self.changed();
        return true;
    }
    pub fn detachPrivateInput(self: *Model) linksection(scheme.code_section) void {
        const port = self.private_input orelse return;
        self.private_input = null;
        self.serial = .{};
        std.crypto.secureZero(u8, &self.utf8);
        self.utf8_length = 0;
        self.utf8_needed = 0;
        port.close(port.context);
        self.changed();
    }
    pub fn privateInputSnapshot(self: *const Model, out: *PrivateInputPort.View) linksection(scheme.code_section) bool {
        const port = self.private_input orelse return false;
        return port.snapshot(port.context, out);
    }
    fn wifiClose(ctx: *anyopaque) void {
        const self: *Model = @ptrCast(@alignCast(ctx));
        if (self.wifi.pending != .connect) std.crypto.secureZero(u8, std.mem.asBytes(&self.wifi));
        std.crypto.secureZero(u8, &self.nav.wifi_target_ssid);
        self.nav.wifi_target_ssid_len = 0;
    }
    fn wifiSnapshot(ctx: *anyopaque, out: *PrivateInputPort.View) bool {
        const self: *Model = @ptrCast(@alignCast(ctx));
        const ssid = self.wifi.ssid[0..self.wifi.ssid_len];
        out.* = .{ .field = self.wifi.field, .secret_length = if (self.wifi.field == 1) self.wifi.password_len else 0, .invalid = self.wifi.invalid, .text = if (self.wifi.field == 0) ssid.ptr else "", .text_length = if (self.wifi.field == 0) ssid.len else 0 };
        return true;
    }
    fn wifiKey(ctx: *anyopaque, key: input.Key) bool {
        const self: *Model = @ptrCast(@alignCast(ctx));
        self.wifi.invalid = 0;
        switch (key) {
            .text => |byte| {
                if (byte < 32 or byte > 126) {
                    self.wifi.invalid = 1;
                    return false;
                }
                if (self.wifi.field == 0) {
                    if (self.wifi.ssid_len == self.wifi.ssid.len) {
                        self.wifi.invalid = 1;
                        return false;
                    }
                    self.wifi.ssid[self.wifi.ssid_len] = byte;
                    self.wifi.ssid_len += 1;
                } else {
                    if (self.wifi.password_len == self.wifi.password.len) {
                        self.wifi.invalid = 1;
                        return false;
                    }
                    self.wifi.password[self.wifi.password_len] = byte;
                    self.wifi.password_len += 1;
                }
            },
            .backspace => if (self.wifi.field == 0) {
                if (self.wifi.ssid_len > 0) {
                    self.wifi.ssid_len -= 1;
                    self.wifi.ssid[self.wifi.ssid_len] = 0;
                }
            } else {
                if (self.wifi.password_len > 0) {
                    self.wifi.password_len -= 1;
                    self.wifi.password[self.wifi.password_len] = 0;
                }
            },
            .left, .up => self.wifi.field = 0,
            .right, .down => self.wifi.field = 1,
            .enter => if (self.wifi.field == 0) {
                if (self.wifi.ssid_len == 0) {
                    self.wifi.invalid = 1;
                    return false;
                }
                std.crypto.secureZero(u8, &self.nav.wifi_target_ssid);
                @memcpy(self.nav.wifi_target_ssid[0..self.wifi.ssid_len], self.wifi.ssid[0..self.wifi.ssid_len]);
                self.nav.wifi_target_ssid_len = self.wifi.ssid_len;
                self.wifi.field = 1;
            } else {
                if (self.wifi.ssid_len == 0) {
                    self.wifi.invalid = 1;
                    return false;
                }
                self.wifi.pending = .connect;
                self.detachPrivateInput();
            },
            .escape, .cancel => {
                self.detachPrivateInput();
                self.nav.screen = .settings;
            },
            else => return false,
        }
        return true;
    }
    fn beginWifiInput(self: *Model) bool {
        if (self.wifi.pending != .none) return false;
        std.crypto.secureZero(u8, std.mem.asBytes(&self.wifi));
        std.crypto.secureZero(u8, &self.nav.wifi_target_ssid);
        self.nav.wifi_target_ssid_len = 0;
        return self.attachPrivateInput(.{ .context = self, .key = wifiKey, .close = wifiClose, .snapshot = wifiSnapshot });
    }
    fn beginWifiInputWithSsid(self: *Model, ssid: []const u8) bool {
        if (self.wifi.pending != .none or ssid.len == 0 or ssid.len > self.wifi.ssid.len) return false;
        std.crypto.secureZero(u8, std.mem.asBytes(&self.wifi));
        std.crypto.secureZero(u8, &self.nav.wifi_target_ssid);
        @memcpy(self.wifi.ssid[0..ssid.len], ssid);
        self.wifi.ssid_len = @intCast(ssid.len);
        @memcpy(self.nav.wifi_target_ssid[0..ssid.len], ssid);
        self.nav.wifi_target_ssid_len = @intCast(ssid.len);
        self.wifi.field = 1;
        if (!self.attachPrivateInput(.{ .context = self, .key = wifiKey, .close = wifiClose, .snapshot = wifiSnapshot })) {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.wifi));
            std.crypto.secureZero(u8, &self.nav.wifi_target_ssid);
            self.nav.wifi_target_ssid_len = 0;
            return false;
        }
        return true;
    }
    pub fn wifiPending(self: *const Model) u8 {
        return @backingInt(self.wifi.pending);
    }
    pub fn wifiSsid(self: *const Model) []const u8 {
        return self.wifi.ssid[0..self.wifi.ssid_len];
    }
    pub fn wifiPassword(self: *const Model) []const u8 {
        return self.wifi.password[0..self.wifi.password_len];
    }
    pub fn wifiConsumed(self: *Model) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.wifi));
    }
    /// Called only by the serialized owner, which copies credentials before
    /// returning. Always erase the transient form, including on failure.
    pub fn applyWifi(self: *Model, comptime Backend: type) bool {
        const pending = self.wifi.pending;
        if (pending == .none) return true;
        defer self.wifiConsumed();
        switch (pending) {
            .none => {},
            .connect => Backend.configure(.{ .persist_network = .{ .ssid = self.wifiSsid(), .password = self.wifiPassword() } }) catch return false,
            .disconnect => Backend.configure(.disabled) catch return false,
            .forget => Backend.forget() catch return false,
            .scan => Backend.startScan() catch return false,
        }
        return true;
    }
    pub fn setWifiStatus(self: *Model, status: navigation.WifiStatus, ip: u32) void {
        if (self.nav.wifi_status == status and self.nav.wifi_ip == ip) return;
        self.nav.wifi_status = status;
        self.nav.wifi_ip = ip;
        self.changed();
    }
    pub inline fn setWifiDetails(self: *Model, ssid: []const u8, saved: bool) void {
        const len = @min(ssid.len, self.nav.wifi_ssid.len);
        const same = self.nav.wifi_saved == saved and self.nav.wifi_ssid_len == len and std.mem.eql(u8, self.nav.wifi_ssid[0..self.nav.wifi_ssid_len], ssid[0..len]);
        if (same) return;
        @memset(&self.nav.wifi_ssid, 0);
        @memcpy(self.nav.wifi_ssid[0..len], ssid[0..len]);
        self.nav.wifi_ssid_len = @intCast(len);
        self.nav.wifi_saved = saved;
        self.changed();
    }
    pub inline fn setWifiScan(self: *Model, state: navigation.WifiScanState, aps: anytype) void {
        var changed_any = self.nav.wifi_scan_state != state;
        const count: u8 = @intCast(@min(aps.len, self.nav.wifi_scan_aps.len));
        if (self.nav.wifi_scan_count != count) changed_any = true;
        for (0..count) |i| {
            const src = aps[i];
            const dst = &self.nav.wifi_scan_aps[i];
            if (dst.ssid_len != src.ssid_len or dst.rssi != src.rssi or dst.open != src.open or !std.mem.eql(u8, dst.ssid[0..dst.ssid_len], src.ssid[0..src.ssid_len])) {
                changed_any = true;
                break;
            }
        }
        if (!changed_any) return;
        self.nav.wifi_scan_state = state;
        self.nav.wifi_scan_count = count;
        if (count == 0) {
            self.nav.wifi_scan_selected = 0;
        } else if (self.nav.wifi_scan_selected >= count) {
            self.nav.wifi_scan_selected = count - 1;
        }
        for (0..count) |i| {
            self.nav.wifi_scan_aps[i] = .{
                .ssid = aps[i].ssid,
                .ssid_len = aps[i].ssid_len,
                .rssi = aps[i].rssi,
                .open = aps[i].open,
            };
        }
        self.changed();
    }
    pub inline fn setClock(self: *Model, valid: bool, year: u16, month: u8, day: u8, hour: u8, minute: u8) void {
        if (self.nav.rtc_valid == valid and self.nav.rtc_year == year and self.nav.rtc_month == month and self.nav.rtc_day == day and self.nav.rtc_hour == hour and self.nav.rtc_minute == minute) return;
        self.nav.rtc_valid = valid;
        self.nav.rtc_year = year;
        self.nav.rtc_month = month;
        self.nav.rtc_day = day;
        self.nav.rtc_hour = hour;
        self.nav.rtc_minute = minute;
        self.changed();
    }
    fn changed(self: *Model) void {
        self.nav.doc_dirty = (self.doc.revision != self.saved_doc_revision);
        self.revision +%= 1;
    }
    inline fn setDocName(self: *Model, name: []const u8) void {
        const len = @min(name.len, self.nav.doc_name.len);
        @memset(&self.nav.doc_name, 0);
        @memcpy(self.nav.doc_name[0..len], name[0..len]);
        self.nav.doc_name_len = @intCast(len);
        self.saved_doc_revision = self.doc.revision;
        self.nav.doc_dirty = false;
    }
    inline fn clearDocName(self: *Model) void {
        @memset(&self.nav.doc_name, 0);
        self.nav.doc_name_len = 0;
    }
    inline fn updateFileList(self: *Model, listed: []const scheme.storage.FileName, count: usize) void {
        const capped: u8 = @intCast(@min(count, self.nav.files.len));
        for (0..self.nav.files.len) |i| {
            if (i < capped) {
                self.nav.files[i] = .{ .name = listed[i].bytes, .name_len = listed[i].len };
            } else {
                self.nav.files[i] = .{};
            }
        }
        self.nav.file_count = capped;
        const total = capped + navigation.State.built_in_books;
        if (total == 0) {
            self.nav.file_selected = 0;
        } else if (self.nav.file_selected >= total) {
            self.nav.file_selected = total - 1;
        }
        self.nav.file_list_state = .ready;
    }
    inline fn mapStorageError(err: scheme.Error) navigation.FileNotice {
        return switch (err) {
            error.StorageUnavailable => .unavailable,
            error.StorageFull => .full,
            error.StorageNotFound => .not_found,
            error.StorageBusy => .busy,
            error.StorageLimit => .invalid_name,
            else => .failed,
        };
    }
    inline fn requestFileAction(self: *Model, action: FileAction, name: []const u8) void {
        if (self.vm.running or self.file_action != .none) return;
        const len = @min(name.len, self.file_arg.len);
        @memset(&self.file_arg, 0);
        @memcpy(self.file_arg[0..len], name[0..len]);
        self.file_arg_len = @intCast(len);
        self.file_action = action;
        self.evaluate("f", true);
    }
    inline fn runFileAction(self: *Model) void {
        const action = self.file_action;
        var name_buf: [scheme.storage.max_name_bytes]u8 = self.file_arg;
        const name = name_buf[0..self.file_arg_len];
        self.file_action = .none;
        self.file_arg_len = 0;
        self.vm.running = true;
        defer {
            self.vm.running = false;
            self.changed();
        }
        self.changed();
        var listed: [scheme.storage.max_files]scheme.storage.FileName = undefined;
        switch (action) {
            .none => {},
            .list => {
                if (self.storage_client.list(&listed)) |n| {
                    self.updateFileList(&listed, n);
                } else |err| {
                    self.nav.file_count = 0;
                    self.nav.file_selected = 0;
                    self.nav.file_list_state = if (err == error.StorageUnavailable) .unavailable else .failed;
                    self.nav.file_notice = mapStorageError(err);
                }
            },
            .load => {
                if (self.loadDocument(name)) |_| {
                    self.nav.file_notice = .loaded;
                    self.nav.file_delete_confirm = false;
                    self.nav.screen = .document;
                } else |err| {
                    self.nav.file_notice = mapStorageError(err);
                }
            },
            .save => {
                if (!scheme.storage.validFileName(name)) {
                    self.nav.file_notice = .invalid_name;
                    if (self.repl_awaiting_result) {
                        self.repl_awaiting_result = false;
                        self.replAppend(&repl_save_err_msg);
                    }
                    return;
                }
                if (self.saveDocument(name)) |_| {
                    self.nav.file_notice = .saved;
                    if (self.repl_awaiting_result) {
                        self.repl_awaiting_result = false;
                        self.replAppend(&repl_saved_msg);
                    }
                    if (self.storage_client.list(&listed)) |n| {
                        self.updateFileList(&listed, n);
                    } else |err| {
                        self.nav.file_list_state = if (err == error.StorageUnavailable) .unavailable else .failed;
                    }
                } else |err| {
                    self.nav.file_notice = mapStorageError(err);
                    if (self.repl_awaiting_result) {
                        self.repl_awaiting_result = false;
                        self.replAppend(&repl_save_err_msg);
                    }
                }
            },
            .remove => {
                if (self.storage_client.remove(name)) |_| {
                    if (std.mem.eql(u8, self.nav.docNameSlice(), name)) self.clearDocName();
                    self.nav.file_delete_confirm = false;
                    self.nav.file_notice = .deleted;
                    if (self.storage_client.list(&listed)) |n| {
                        self.updateFileList(&listed, n);
                    } else |err| {
                        self.nav.file_list_state = if (err == error.StorageUnavailable) .unavailable else .failed;
                    }
                } else |err| {
                    self.nav.file_delete_confirm = false;
                    self.nav.file_notice = mapStorageError(err);
                }
            },
        }
    }
    inline fn beginSaveAs(self: *Model) void {
        self.nav.file_delete_confirm = false;
        self.nav.file_input_invalid = false;
        @memset(&self.nav.file_input, 0);
        const cur = self.nav.docNameSlice();
        @memcpy(self.nav.file_input[0..cur.len], cur);
        self.nav.file_input_len = @intCast(cur.len);
        self.nav.file_input_active = true;
        self.changed();
    }
    inline fn newDocument(self: *Model) void {
        self.doc.clear();
        self.clearDocName();
        self.saved_doc_revision = self.doc.revision;
        self.top_row = 0;
        self.nav.file_delete_confirm = false;
        self.nav.file_input_active = false;
        self.nav.file_input_invalid = false;
        self.nav.file_notice = .created;
        self.nav.screen = .document;
        self.changed();
    }
    inline fn replAppend(self: *Model, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const cap = self.repl_log.len;
        if (bytes.len >= cap) {
            var start = bytes.len - cap;
            if (std.mem.indexOfScalar(u8, bytes[start..], '\n')) |nl| {
                start += nl + 1;
            } else {
                while (start < bytes.len and (bytes[start] & 0xc0) == 0x80) : (start += 1) {}
            }
            const keep = bytes[start..];
            @memcpy(self.repl_log[0..keep.len], keep);
            self.repl_len = @intCast(keep.len);
            return;
        }
        if (@as(usize, self.repl_len) + bytes.len > cap) {
            const need = @as(usize, self.repl_len) + bytes.len - cap;
            var drop = need;
            if (std.mem.indexOfScalar(u8, self.repl_log[need..self.repl_len], '\n')) |nl| {
                drop = need + nl + 1;
            } else {
                while (drop < self.repl_len and (self.repl_log[drop] & 0xc0) == 0x80) : (drop += 1) {}
            }
            const rem = @as(usize, self.repl_len) - drop;
            std.mem.copyForwards(u8, self.repl_log[0..rem], self.repl_log[drop..self.repl_len]);
            self.repl_len = @intCast(rem);
        }
        @memcpy(self.repl_log[self.repl_len..][0..bytes.len], bytes);
        self.repl_len += @intCast(bytes.len);
    }
    inline fn replAppendLine(self: *Model, prefix: []const u8, body: []const u8) void {
        self.replAppend(prefix);
        self.replAppend(body);
        if (body.len == 0 or body[body.len - 1] != '\n') self.replAppend(&repl_newline);
    }
    inline fn replPushHistory(self: *Model, line: []const u8) void {
        if (line.len == 0) return;
        const copy_len: usize = @min(line.len, self.repl_history[0].len);
        const clipped = line[0..copy_len];
        if (self.repl_history_count > 0) {
            const last_idx = self.repl_history_count - 1;
            const last_len = self.repl_history_lens[last_idx];
            if (std.mem.eql(u8, self.repl_history[last_idx][0..last_len], clipped)) {
                self.repl_history_cursor = self.repl_history_count;
                return;
            }
        }
        if (self.repl_history_count == self.repl_history.len) {
            for (1..self.repl_history.len) |i| {
                self.repl_history[i - 1] = self.repl_history[i];
                self.repl_history_lens[i - 1] = self.repl_history_lens[i];
            }
            self.repl_history_count -= 1;
        }
        const slot = self.repl_history_count;
        @memset(&self.repl_history[slot], 0);
        @memcpy(self.repl_history[slot][0..copy_len], clipped);
        self.repl_history_lens[slot] = @intCast(copy_len);
        self.repl_history_count += 1;
        self.repl_history_cursor = self.repl_history_count;
    }
    inline fn replLoadHistory(self: *Model, up: bool) void {
        if (self.repl_history_count == 0) return;
        if (up) {
            if (self.repl_history_cursor > 0) self.repl_history_cursor -= 1;
            const len = self.repl_history_lens[self.repl_history_cursor];
            @memcpy(self.repl_input[0..len], self.repl_history[self.repl_history_cursor][0..len]);
            self.repl_input_len = len;
        } else {
            if (self.repl_history_cursor + 1 < self.repl_history_count) {
                self.repl_history_cursor += 1;
                const len = self.repl_history_lens[self.repl_history_cursor];
                @memcpy(self.repl_input[0..len], self.repl_history[self.repl_history_cursor][0..len]);
                self.repl_input_len = len;
            } else {
                self.repl_history_cursor = self.repl_history_count;
                self.repl_input_len = 0;
            }
        }
    }
    inline fn replAppendInput(self: *Model, bytes: []const u8) void {
        if (@as(usize, self.repl_input_len) + bytes.len > self.repl_input.len) return;
        @memcpy(self.repl_input[self.repl_input_len..][0..bytes.len], bytes);
        self.repl_input_len += @intCast(bytes.len);
    }
    inline fn replAppendU32(self: *Model, value: u32) void {
        var buf: [10]u8 = undefined;
        var v = value;
        var i: usize = buf.len;
        while (true) {
            i -= 1;
            buf[i] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        self.replAppend(buf[i..]);
    }
    inline fn replFinish(self: *Model, is_error: bool) void {
        if (!self.repl_awaiting_result) return;
        self.repl_awaiting_result = false;
        if (!is_error and self.repl_awaiting_system) return;
        if (is_error) {
            self.replAppendLine(&repl_err_prefix, self.reply[0..self.reply_length]);
        } else {
            self.replAppendLine("", self.reply[0..self.reply_length]);
        }
    }
    pub inline fn finishSystemCapture(self: *Model) void {
        if (!self.repl_awaiting_system) return;
        self.repl_awaiting_system = false;
        self.repl_awaiting_result = false;
        const snap = self.snapshot.slice();
        var tail = snap;
        if (tail.len > 1536) {
            const cut = tail.len - 1536;
            if (std.mem.indexOfScalar(u8, tail[cut..], '\n')) |nl| {
                tail = tail[cut + nl + 1 ..];
            } else {
                tail = tail[cut..];
            }
        }
        if (tail.len > 0) {
            self.replAppend(tail);
            if (tail[tail.len - 1] != '\n') self.replAppend(&repl_newline);
        }
        self.changed();
    }
    inline fn replRunSource(self: *Model, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, &repl_wifi_space);
        if (trimmed.len == 0) return;
        self.replAppendLine(&repl_prompt_prefix, trimmed);
        self.replPushHistory(trimmed);
        self.nav.repl_scroll = 0;
        if (std.mem.eql(u8, trimmed, &repl_cmd_help) or std.mem.eql(u8, trimmed, &repl_cmd_qmark)) {
            self.replAppend(&repl_help_text);
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_clear) or std.mem.eql(u8, trimmed, &repl_cmd_cls)) {
            self.repl_len = 0;
            self.nav.repl_scroll = 0;
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_home)) {
            self.nav.home();
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_edit)) {
            self.nav.screen = .document;
            self.mode = .edit;
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_files)) {
            self.nav.screen = .files;
            self.nav.file_delete_confirm = false;
            self.nav.file_input_active = false;
            self.nav.file_input_invalid = false;
            self.nav.file_notice = .none;
            self.requestFileAction(.list, "");
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_doc)) {
            self.replAppend(&repl_doc_prefix);
            self.replAppend(if (self.nav.doc_name_len > 0) self.nav.docNameSlice() else &repl_doc_scratch);
            self.replAppend(&repl_doc_open_paren);
            self.replAppendU32(self.doc.len);
            self.replAppend(&repl_doc_bytes_suffix);
            if (self.nav.doc_dirty) self.replAppend(&repl_doc_dirty);
            self.replAppend(&repl_newline);
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_wifi)) {
            self.replAppend(&repl_wifi_prefix);
            const state_str: []const u8 = switch (self.nav.wifi_status) {
                .connected => &repl_wifi_connected,
                .connecting => &repl_wifi_connecting,
                .failed => &repl_wifi_failed,
                .disconnected => &repl_wifi_disconnected,
                .unavailable => &repl_wifi_unavailable,
            };
            self.replAppend(state_str);
            if (self.nav.wifi_ssid_len > 0) {
                self.replAppend(&repl_wifi_space);
                self.replAppend(self.nav.wifi_ssid[0..self.nav.wifi_ssid_len]);
            }
            if (self.nav.wifi_ip != 0) {
                self.replAppend(&repl_wifi_ip_prefix);
                self.replAppendU32(self.nav.wifi_ip >> 24);
                self.replAppend(&repl_wifi_dot);
                self.replAppendU32((self.nav.wifi_ip >> 16) & 255);
                self.replAppend(&repl_wifi_dot);
                self.replAppendU32((self.nav.wifi_ip >> 8) & 255);
                self.replAppend(&repl_wifi_dot);
                self.replAppendU32(self.nav.wifi_ip & 255);
            }
            if (self.nav.rtc_valid) {
                const jst = navigation.utcToJst(self.nav.rtc_year, self.nav.rtc_month, self.nav.rtc_day, self.nav.rtc_hour, self.nav.rtc_minute);
                self.replAppend(&repl_wifi_jst_prefix);
                const cbuf = [_]u8{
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
                };
                self.replAppend(&cbuf);
            }
            self.replAppend(&repl_newline);
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_reset)) {
            self.resetScheme();
            if (self.status == .scheme_error) {
                self.replAppendLine(&repl_err_prefix, self.reply[0..self.reply_length]);
            } else {
                self.replAppend(&repl_reset_msg);
            }
            return;
        }
        if (std.mem.eql(u8, trimmed, &repl_cmd_save)) {
            if (self.nav.doc_name_len > 0) {
                self.repl_awaiting_result = true;
                self.requestFileAction(.save, self.nav.docNameSlice());
            } else {
                self.replAppend(&repl_save_no_name_msg);
            }
            return;
        }
        const first = trimmed[0];
        const is_expr = first == '(' or first == '\'' or first == '`' or first == ',' or first == '"' or first == '#' or (first >= '0' and first <= '9') or (first == '-' and trimmed.len > 1 and trimmed[1] >= '0' and trimmed[1] <= '9');
        self.repl_awaiting_result = true;
        self.evaluate(trimmed, !is_expr);
    }
    /// Only a public failure category enters the render model; no peer data,
    /// credentials or raw backend error text are retained here.
    pub fn setSshFailure(self: *Model, failure: ?anyerror, failed_: bool) void {
        const next: navigation.SshFailure = if (!failed_) .none else if (failure) |err|
            (if (err == error.HostKeyMismatch) .host_key_mismatch else .connection_failed)
        else
            .connection_failed;
        if (self.nav.ssh_failure != next) {
            self.nav.ssh_failure = next;
            self.changed();
        }
    }
    /// Only a public phase is exposed to the renderer.
    pub fn setSshProgress(self: *Model, progress: anytype) void {
        const next: navigation.SshProgress = switch (progress) {
            .none => .none,
            .preparing => .preparing,
            .connecting => .connecting,
            .closing => .closing,
        };
        if (self.nav.ssh_progress != next) {
            self.nav.ssh_progress = next;
            self.changed();
        }
    }
    fn failed(self: *Model, err: document.Error) void {
        self.status = switch (err) {
            error.BufferFull => .buffer_full,
            error.UndoFull => .undo_full,
            else => .invalid_input,
        };
    }
    fn accept(self: *Model, result: anytype) void {
        _ = result catch |err| {
            self.failed(err);
            return;
        };
    }
    pub fn replayInput(self: *Model) linksection(scheme.code_section) void {
        if (self.vm.running) return;
        if (self.deferred_overflow) {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.deferred));
            std.crypto.secureZero(u8, &self.deferred_serial);
            std.crypto.secureZero(u8, &self.deferred_serial_delta);
            self.deferred_count = 0;
            self.deferred_serial_count = 0;
            self.deferred_touch_count = 0;
            self.deferred_overflow = false;
            self.serial = .{};
            self.utf8_length = 0;
            self.command_length = 0;
            self.touch_tracking = false;
            self.mode = .edit;
            self.status = .invalid_input;
            self.changed();
            return;
        }
        var replay_now = self.deferred_serial_first;
        while (self.deferred_serial_count != 0) {
            const byte = self.deferred_serial[0];
            replay_now +|= @as(u64, self.deferred_serial_delta[0]) * 250;
            self.deferred_serial_count -= 1;
            std.mem.copyForwards(u8, self.deferred_serial[0..self.deferred_serial_count], self.deferred_serial[1..][0..self.deferred_serial_count]);
            std.mem.copyForwards(u8, self.deferred_serial_delta[0..self.deferred_serial_count], self.deferred_serial_delta[1..][0..self.deferred_serial_count]);
            self.expireSerial(replay_now);
            self.feedSerial(byte, replay_now);
        }
        while (self.deferred_count != 0) {
            const key = self.deferred[0];
            self.deferred_count -= 1;
            std.mem.copyForwards(input.Key, self.deferred[0..self.deferred_count], self.deferred[1..][0..self.deferred_count]);
            self.handle(key);
        }
        std.crypto.secureZero(u8, std.mem.asBytes(&self.deferred));
        std.crypto.secureZero(u8, &self.deferred_serial);
        std.crypto.secureZero(u8, &self.deferred_serial_delta);
        while (self.deferred_touch_count != 0) {
            const event = self.deferred_touch[0];
            self.deferred_touch_count -= 1;
            std.mem.copyForwards(@TypeOf(event), self.deferred_touch[0..self.deferred_touch_count], self.deferred_touch[1..][0..self.deferred_touch_count]);
            switch (event.kind) {
                .down => self.touchDownNow(event.x, event.y),
                .move => self.touchMoveNow(event.x, event.y),
                .up => self.touchNow(event.x, event.y),
                .cancel => self.touch_tracking = false,
            }
        }
    }
    pub fn insert(self: *Model, text: []const u8) linksection(scheme.code_section) void {
        if (self.private_input != null) {
            self.status = .invalid_input;
            self.changed();
            return;
        }
        if (self.terminal) |port| {
            self.status = if (port.write(port.context, text)) .none else .buffer_full;
            self.changed();
            return;
        }
        if (self.nav.screen == .exercise) {
            if (self.learning) |l| l.insert(text) catch |err| l.notice(err);
            self.changed();
            return;
        }
        if (self.mode == .system or self.nav.screen != .document) {
            self.status = .read_only;
            self.changed();
            return;
        }
        self.status = .none;
        self.doc.insertUtf8(text) catch |err| self.failed(err);
        self.changed();
    }
    fn defaultImeQuery(_: *anyopaque, kind: ime_omni.PrefixKind, _: u8, key: []const u8, out: *ime_omni.CandidateList) linksection(scheme.code_section) void {
        if (kind != .kanji) return;
        const dict = ime_dict.NfstDict.init(&default_ime_bytes) catch return;
        var candidates: [16][]const u8 = undefined;
        const count = dict.lookup(key, &candidates);
        for (candidates[0..count]) |candidate| _ = out.append(candidate, "");
    }

    fn imeProvider(self: *Model) linksection(scheme.code_section) ime_omni.OmniProvider {
        if (self.ime_provider) |provider| return provider;
        return .{ .ctx = self, .queryFn = defaultImeQuery };
    }

    fn imeKey(self: *Model, byte: u8) linksection(scheme.code_section) void {
        self.ime.handleKey(&self.doc, self.imeProvider(), byte) catch |err| {
            self.status = if (err == error.BufferFull) .buffer_full else .invalid_input;
        };
    }

    inline fn toggleIme(self: *Model) void {
        if (self.ime.mode != .direct) {
            if (!self.skk_input and self.standard_input.active) {
                self.standard_input.commit(&self.doc) catch {
                    self.status = .buffer_full;
                };
            } else if (self.skk_input and self.ime.phase != .idle) {
                self.imeKey('\n');
            }
            self.ime.mode = .direct;
        } else {
            self.ime.mode = .hiragana;
        }
        self.changed();
    }
    inline fn selectStandardCandidate(self: *Model, page_index: usize, commit_on_same: bool) bool {
        if (self.skk_input or !self.standard_input.converting or self.standard_input.focus >= self.standard_input.engine.segment_count) return false;
        const seg = &self.standard_input.engine.segments[self.standard_input.focus];
        const first = (@as(usize, seg.selected) / 8) * 8;
        const target = first + page_index;
        if (target >= seg.cand_count) return false;
        const was_same = (seg.selected == target);
        self.standard_input.selectCandidate(&self.doc, target) catch {
            self.status = .buffer_full;
            return true;
        };
        if (self.standard_input.engine.segment_count == 1 or (commit_on_same and was_same)) {
            self.standard_input.commit(&self.doc) catch {
                self.status = .buffer_full;
            };
        }
        return true;
    }
    inline fn touchDocumentOffset(self: *const Model, x: u32, y: u32) u32 {
        const map = &self.touch_map;
        if (map.glyph_count == 0) return 0;
        const body = self.doc.slice();
        const tx: i32 = @intCast(x);
        const ty: i32 = @intCast(y);
        const last = map.glyphs[map.glyph_count - 1];
        const last_x: i32 = last.x;
        const last_y: i32 = last.y;
        const last_w: i32 = last.w;
        const last_h: i32 = last.h;
        if (map.axis == 0) {
            if ((ty >= last_y and ty < last_y + last_h and tx >= last_x + last_w) or ty >= last_y + last_h) {
                return @min(map.end_byte_offset, self.doc.len);
            }
        } else {
            if ((tx >= last_x and tx < last_x + last_w and ty >= last_y + last_h) or tx < last_x) {
                return @min(map.end_byte_offset, self.doc.len);
            }
        }
        var best_idx: usize = 0;
        var best_band: i32 = std.math.maxInt(i32);
        var best_along: i32 = std.math.maxInt(i32);
        for (map.glyphs[0..map.glyph_count], 0..) |g, i| {
            const gx: i32 = g.x;
            const gy: i32 = g.y;
            const gw: i32 = g.w;
            const gh: i32 = g.h;
            const band: i32 = if (map.axis == 0)
                (if (ty >= gy and ty < gy + gh) 0 else if (ty < gy) gy - ty else ty - (gy + gh - 1))
            else
                (if (tx >= gx and tx < gx + gw) 0 else if (tx < gx) gx - tx else tx - (gx + gw - 1));
            const along: i32 = if (map.axis == 0)
                (if (tx >= gx and tx < gx + gw) 0 else if (tx < gx) gx - tx else tx - (gx + gw - 1))
            else
                (if (ty >= gy and ty < gy + gh) 0 else if (ty < gy) gy - ty else ty - (gy + gh - 1));
            if (band < best_band or (band == best_band and along < best_along)) {
                best_band = band;
                best_along = along;
                best_idx = i;
            }
        }
        const best = map.glyphs[best_idx];
        var offset: u32 = @min(best.byte_offset, self.doc.len);
        const past_half = if (map.axis == 0)
            tx >= @as(i32, best.x) + @divTrunc(@as(i32, best.w), 2)
        else
            ty >= @as(i32, best.y) + @divTrunc(@as(i32, best.h), 2);
        if (past_half and offset < body.len) {
            const next = document.nextClusterEnd(body, offset) catch offset;
            offset = @min(@as(u32, @intCast(next)), self.doc.len);
        }
        if (offset > body.len or !document.isClusterBoundary(body, offset)) return self.doc.cursor;
        return offset;
    }

    /// Routes one key through the IME while the document is being edited.
    /// Text and Backspace always go through it (direct mode is a plain
    /// passthrough, kana modes convert); Enter, Escape and Cancel only
    /// while a composition is active, so they keep their workspace
    /// meaning otherwise. Cursor and editing keys first cancel any
    /// composition, then fall through to their normal handling.
    fn imeRoute(self: *Model, key: input.Key) linksection(scheme.code_section) bool {
        if (self.mode != .edit) return false;
        if (key == .ime_toggle) return false;
        if (!self.skk_input and self.ime.mode != .direct) {
            if (self.standard_input.converting and key == .text and key.text >= '1' and key.text <= '8') {
                if (self.selectStandardCandidate(key.text - '1', false)) return true;
            }
            if (self.async_ime) |port| {
                if (port.busy(port.context)) {
                    switch (key) {
                        .text => |byte| if (byte == ' ') return true else port.cancel(port.context, self),
                        .escape, .cancel => {
                            port.cancel(port.context, self);
                            return true;
                        },
                        else => port.cancel(port.context, self),
                    }
                }
                if (key == .text and key.text == ' ' and self.standard_input.active and !self.standard_input.converting) {
                    if (!port.start(port.context, self)) self.status = .invalid_input;
                    return true;
                }
            }
            const dict = ime_dict.NfstDict.init(&default_ime_bytes) catch return false;
            const active = self.standard_input.active;
            switch (key) {
                .text => |byte| self.standard_input.key(&self.doc, &dict, byte) catch {
                    self.status = .buffer_full;
                },
                .backspace => self.standard_input.key(&self.doc, &dict, 0x7f) catch {
                    self.status = .buffer_full;
                },
                .enter => {
                    if (!active) return false;
                    self.standard_input.commit(&self.doc) catch {
                        self.status = .buffer_full;
                    };
                },
                .escape, .cancel => {
                    if (!active) return false;
                    self.standard_input.cancel(&self.doc) catch {
                        self.status = .invalid_input;
                    };
                },
                .left, .right, .up, .down => {
                    if (!self.standard_input.converting) {
                        if (active) self.standard_input.commit(&self.doc) catch {
                            self.status = .buffer_full;
                            return true;
                        };
                        return false;
                    }
                    self.standard_input.move(&self.doc, if (key == .left or key == .up) -1 else 1, key == .up or key == .down) catch {
                        self.status = .buffer_full;
                    };
                },
                else => {
                    if (active) self.standard_input.commit(&self.doc) catch {
                        self.status = .buffer_full;
                        return true;
                    };
                    return false;
                },
            }
            return true;
        }
        const composing = self.ime.phase != .idle;
        switch (key) {
            .text => |byte| self.imeKey(byte),
            .backspace => self.imeKey(0x7f),
            .enter => {
                if (!composing) return false;
                self.imeKey('\n');
            },
            .escape, .cancel => {
                if (!composing) return false;
                self.imeKey(0x07);
            },
            else => {
                if (composing) self.imeKey(0x07);
                return false;
            },
        }
        return true;
    }

    pub fn handle(self: *Model, key: input.Key) linksection(scheme.code_section) void {
        if (self.private_input) |port| {
            if (self.vm.running or (self.nav.screen != .ssh and self.nav.screen != .wifi)) {
                self.detachPrivateInput();
                self.status = .invalid_input;
                return;
            }
            self.status = if (port.key(port.context, key)) .none else .invalid_input;
            self.changed();
            return;
        }
        if (self.continuation.current != 0 and key == .cancel) {
            self.continuation.cancel(.{ .authority = self.continuation.authority.?, .serial = self.continuation.current }) catch |err| {
                self.schemeError(if (err == error.StaleContinuation) error.Busy else @errorCast(err));
                self.changed();
            };
            return;
        }
        if (self.vm.running) {
            if (self.deferred_count == self.deferred.len) {
                self.deferred_overflow = true;
                return;
            }
            self.deferred[self.deferred_count] = key;
            self.deferred_count += 1;
            return;
        }
        if (self.nav.screen == .wifi) switch (key) {
            .text => |byte| switch (byte) {
                's', 'S' => {
                    if (self.nav.wifi_status == .unavailable) return;
                    self.nav.wifi_apply_failed = false;
                    if (self.wifi.pending == .none) {
                        self.wifi.pending = .scan;
                        self.nav.wifi_scan_state = .scanning;
                    }
                    self.changed();
                    return;
                },
                'c', 'C' => {
                    if (self.nav.wifi_status == .unavailable) return;
                    self.nav.wifi_apply_failed = false;
                    if (!self.beginWifiInput()) self.status = .invalid_input;
                    return;
                },
                'd', 'D' => {
                    if (self.nav.wifi_status == .unavailable) return;
                    self.nav.wifi_apply_failed = false;
                    if (self.wifi.pending == .none) self.wifi.pending = .disconnect;
                    self.changed();
                    return;
                },
                'f', 'F' => {
                    if (self.nav.wifi_status == .unavailable) return;
                    self.nav.wifi_apply_failed = false;
                    if (self.wifi.pending == .none) self.wifi.pending = .forget;
                    self.changed();
                    return;
                },
                '1'...'8' => {
                    if (self.nav.wifi_status == .unavailable) return;
                    const idx: u8 = byte - '1';
                    if (idx < self.nav.wifi_scan_count) {
                        self.nav.wifi_scan_selected = idx;
                        self.nav.wifi_apply_failed = false;
                        if (!self.beginWifiInputWithSsid(self.nav.wifi_scan_aps[idx].slice())) self.status = .invalid_input;
                        return;
                    }
                },
                else => {},
            },
            .up => {
                if (self.nav.wifi_scan_count > 0 and self.nav.wifi_scan_selected > 0) {
                    self.nav.wifi_scan_selected -= 1;
                    self.changed();
                }
                return;
            },
            .down => {
                if (self.nav.wifi_scan_count > 0 and self.nav.wifi_scan_selected + 1 < self.nav.wifi_scan_count) {
                    self.nav.wifi_scan_selected += 1;
                    self.changed();
                }
                return;
            },
            .enter => {
                if (self.nav.wifi_status != .unavailable and self.nav.wifi_scan_count > 0) {
                    self.nav.wifi_apply_failed = false;
                    if (!self.beginWifiInputWithSsid(self.nav.wifi_scan_aps[self.nav.wifi_scan_selected].slice())) self.status = .invalid_input;
                    return;
                }
            },
            else => {},
        };
        self.status = .none;
        self.changed();
        if (self.terminal) |port| {
            var one: [1]u8 = undefined;
            const bytes: []const u8 = switch (key) {
                .text => |byte| blk: {
                    one[0] = byte;
                    break :blk &one;
                },
                .enter => "\r",
                .backspace => "\x7f",
                .left => "\x1b[D",
                .right => "\x1b[C",
                .up => "\x1b[A",
                .down => "\x1b[B",
                .escape => "\x1b",
                .cancel => "\x03",
                .eof => "\x04",
                .clear => "\x0c",
                .undo => "\x1a",
                .ime_toggle => return,
            };
            if (!port.write(port.context, bytes)) self.status = .buffer_full;
            return;
        }
        if (self.nav.screen == .files) {
            if (self.nav.file_input_active) {
                switch (key) {
                    .escape, .cancel => {
                        self.nav.file_input_active = false;
                        self.nav.file_input_invalid = false;
                        self.changed();
                    },
                    .backspace => {
                        self.nav.file_input_len = @intCast(document.prevClusterStart(self.nav.fileInputSlice(), self.nav.file_input_len) catch 0);
                        self.nav.file_input_invalid = false;
                        self.changed();
                    },
                    .text => |byte| {
                        if (byte < 0x20 or byte >= 0x7f or byte == '/' or byte == '\\' or self.nav.file_input_len >= self.nav.file_input.len) {
                            self.nav.file_input_invalid = true;
                        } else {
                            self.nav.file_input[self.nav.file_input_len] = byte;
                            self.nav.file_input_len += 1;
                            self.nav.file_input_invalid = false;
                        }
                        self.changed();
                    },
                    .enter => {
                        const trimmed = std.mem.trim(u8, self.nav.fileInputSlice(), " ");
                        if (!scheme.storage.validFileName(trimmed)) {
                            self.nav.file_input_invalid = true;
                            self.changed();
                            return;
                        }
                        self.nav.file_input_active = false;
                        self.nav.file_input_invalid = false;
                        self.requestFileAction(.save, trimmed);
                    },
                    else => {},
                }
                return;
            }
            const is_delete = (key == .text and (key.text == 'd' or key.text == 'D'));
            switch (key) {
                .escape, .cancel => {
                    if (self.nav.file_delete_confirm) {
                        self.nav.file_delete_confirm = false;
                    } else {
                        self.nav.home();
                    }
                    self.changed();
                    return;
                },
                .up, .left => {
                    self.nav.file_delete_confirm = false;
                    self.nav.file_selected -|= 1;
                    self.changed();
                    return;
                },
                .down, .right => {
                    self.nav.file_delete_confirm = false;
                    const total = self.nav.file_count + navigation.State.built_in_books;
                    if (total > 0 and self.nav.file_selected + 1 < total) {
                        self.nav.file_selected += 1;
                    }
                    self.changed();
                    return;
                },
                .enter => {
                    self.nav.file_delete_confirm = false;
                    if (self.nav.file_selected < self.nav.file_count) {
                        self.requestFileAction(.load, self.nav.files[self.nav.file_selected].slice());
                    } else if (self.nav.file_selected < self.nav.file_count + navigation.State.built_in_books) {
                        self.nav.open(self.nav.file_selected - self.nav.file_count);
                        self.changed();
                    }
                    return;
                },
                .text => |byte| switch (byte) {
                    'o', 'O' => {
                        self.nav.file_delete_confirm = false;
                        if (self.nav.file_selected < self.nav.file_count) {
                            self.requestFileAction(.load, self.nav.files[self.nav.file_selected].slice());
                        } else if (self.nav.file_selected < self.nav.file_count + navigation.State.built_in_books) {
                            self.nav.open(self.nav.file_selected - self.nav.file_count);
                            self.changed();
                        }
                        return;
                    },
                    '1'...'4' => {
                        self.nav.file_delete_confirm = false;
                        self.nav.open(byte - '1');
                        self.changed();
                        return;
                    },
                    's', 'S' => {
                        self.nav.file_delete_confirm = false;
                        if (self.nav.doc_name_len > 0) {
                            self.requestFileAction(.save, self.nav.docNameSlice());
                        } else {
                            self.beginSaveAs();
                        }
                        return;
                    },
                    'a', 'A' => {
                        self.beginSaveAs();
                        return;
                    },
                    'n', 'N' => {
                        self.newDocument();
                        return;
                    },
                    'd', 'D' => {
                        if (self.nav.file_selected < self.nav.file_count) {
                            if (self.nav.file_delete_confirm) {
                                self.requestFileAction(.remove, self.nav.files[self.nav.file_selected].slice());
                            } else {
                                self.nav.file_delete_confirm = true;
                                self.changed();
                            }
                        }
                        return;
                    },
                    'r', 'R' => {
                        self.nav.file_delete_confirm = false;
                        self.nav.file_notice = .none;
                        self.requestFileAction(.list, "");
                        return;
                    },
                    else => {},
                },
                else => {},
            }
            if (!is_delete and self.nav.file_delete_confirm) {
                self.nav.file_delete_confirm = false;
                self.changed();
            }
            return;
        }
        if (self.nav.screen == .console) {
            switch (key) {
                .escape => {
                    self.nav.home();
                    self.changed();
                },
                .cancel => {
                    if (self.repl_input_len > 0) {
                        self.repl_input_len = 0;
                    } else {
                        self.nav.home();
                    }
                    self.changed();
                },
                .clear => {
                    self.repl_len = 0;
                    self.nav.repl_scroll = 0;
                    self.changed();
                },
                .backspace => {
                    self.repl_input_len = @intCast(document.prevClusterStart(self.repl_input[0..self.repl_input_len], self.repl_input_len) catch 0);
                    self.repl_history_cursor = self.repl_history_count;
                    self.changed();
                },
                .up => {
                    self.replLoadHistory(true);
                    self.changed();
                },
                .down => {
                    self.replLoadHistory(false);
                    self.changed();
                },
                .text => |byte| {
                    if (byte >= 0x20 and byte < 0x7f) {
                        self.replAppendInput(&.{byte});
                        self.repl_history_cursor = self.repl_history_count;
                        self.changed();
                    }
                },
                .enter => {
                    var cmd_buf: [256]u8 = undefined;
                    const cmd_len = self.repl_input_len;
                    @memcpy(cmd_buf[0..cmd_len], self.repl_input[0..cmd_len]);
                    self.repl_input_len = 0;
                    self.replRunSource(cmd_buf[0..cmd_len]);
                    self.changed();
                },
                else => {},
            }
            return;
        }
        if (self.nav.screen != .document) {
            if (self.nav.screen == .card_view and key == .enter) {
                var insert_buf: [256]u8 = undefined;
                const formatted = std.fmt.bufPrint(&insert_buf, "氏名: {s}\n住所: {s}\n生年月日: {s}\n", .{
                    self.nav.card.nameSlice(),
                    self.nav.card.addressSlice(),
                    self.nav.card.birthSlice(),
                }) catch "";
                self.nav.screen = .document;
                if (formatted.len > 0) self.insert(formatted);
                return;
            }
            const nav_key: navigation.Key = switch (key) {
                inline else => |value, tag| @unionInit(navigation.Key, @tagName(tag), value),
            };
            const prev_screen = self.nav.screen;
            if (self.nav.screen == .examples or self.nav.screen == .exercise) {
                if (self.learning) |l| l.handle(&self.nav, nav_key) else self.nav.screen = .reading;
            } else self.nav.handle(nav_key, &self.vm.view);
            if (prev_screen != .files and self.nav.screen == .files) {
                self.nav.file_delete_confirm = false;
                self.nav.file_input_active = false;
                self.nav.file_input_invalid = false;
                self.nav.file_notice = .none;
                self.requestFileAction(.list, "");
            }
            return;
        }
        if (self.imeRoute(key)) return;
        if (key == .cancel and self.mode == .edit) {
            self.nav.home();
            return;
        }
        if (self.mode == .help) {
            if (key == .escape or key == .cancel or key == .enter) self.mode = .edit;
            return;
        }
        if (self.mode == .system) {
            switch (key) {
                .escape, .cancel => {
                    self.mode = .edit;
                    self.request = .none;
                },
                .up => self.snapshot.scroll(false),
                .down => self.snapshot.scroll(true),
                .clear => self.openSystem(self.snapshot.kind),
                else => self.status = .read_only,
            }
            return;
        }
        if (self.mode == .command) {
            switch (key) {
                .escape, .cancel => self.mode = .edit,
                .backspace => {
                    self.command_length = document.prevClusterStart(self.command[0..self.command_length], self.command_length) catch 0;
                    self.command_overflow = false;
                },
                .text => |byte| self.appendCommand(&.{byte}),
                .enter => {
                    const text = std.mem.trim(u8, self.command[0..self.command_length], " ");
                    self.mode = .edit;
                    if (self.command_overflow) {
                        self.status = .command_full;
                        return;
                    }
                    if (std.mem.eql(u8, text, "home")) self.nav.home() else if (std.mem.eql(u8, text, "files")) {
                        self.nav.screen = .files;
                        self.nav.file_delete_confirm = false;
                        self.nav.file_input_active = false;
                        self.nav.file_input_invalid = false;
                        self.nav.file_notice = .none;
                        self.requestFileAction(.list, "");
                    } else if (std.mem.eql(u8, text, "save")) {
                        if (self.nav.doc_name_len > 0) {
                            self.requestFileAction(.save, self.nav.docNameSlice());
                        } else {
                            self.nav.screen = .files;
                            self.nav.file_notice = .none;
                            self.requestFileAction(.list, "");
                            self.beginSaveAs();
                        }
                    } else if (std.mem.eql(u8, text, &repl_cmd_repl) or std.mem.eql(u8, text, &repl_cmd_console)) {
                        self.nav.screen = .console;
                    } else if (std.mem.eql(u8, text, "new")) self.newDocument() else if (std.mem.eql(u8, text, "ime")) {
                        self.ime.mode = if (self.ime.mode == .direct) .hiragana else .direct;
                    } else if (std.mem.eql(u8, text, "help")) self.mode = .help else if (std.mem.eql(u8, text, "reset-scheme")) self.resetScheme() else if (std.mem.eql(u8, text, "eval-buffer")) self.evaluate(self.doc.slice(), false) else if (text.len != 0) self.evaluate(text, text[0] != '(' and text[0] != '\'' and text[0] != '`' and text[0] != ',');
                },
                else => {},
            }
            return;
        }
        switch (key) {
            .text => |byte| self.insert(&.{byte}),
            .enter => self.insert("\n"),
            .backspace => {
                self.accept(self.doc.deleteBackwardGrapheme());
            },
            .eof => {
                self.accept(self.doc.deleteForwardGrapheme());
            },
            .left => {
                self.accept(self.doc.moveGraphemes(-1));
            },
            .right => {
                self.accept(self.doc.moveGraphemes(1));
            },
            .up => {
                self.accept(self.doc.moveLines(-1));
            },
            .down => {
                self.accept(self.doc.moveLines(1));
            },
            .undo => {
                self.accept(self.doc.undo());
            },
            .ime_toggle => self.toggleIme(),
            .escape => {
                self.mode = .command;
                self.command_length = 0;
                self.command_overflow = false;
            },
            .cancel, .clear => {},
        }
    }
    fn appendCommand(self: *Model, bytes: []const u8) linksection(scheme.code_section) void {
        if (self.command_overflow or self.command_length + bytes.len > self.command.len) {
            self.command_overflow = true;
            self.status = .command_full;
            return;
        }
        @memcpy(self.command[self.command_length..][0..bytes.len], bytes);
        self.command_length += bytes.len;
    }
    /// The document and portrait learning exercise accept soft-key input.
    /// Zero indicates a screen with no soft-keyboard input context.
    fn softKeyboardContext(self: *const Model) u8 {
        if (self.private_input != null) return 6;
        if (self.terminal != null) return 5;
        if (self.nav.screen == .console) return 8;
        if (self.nav.screen == .files and self.nav.file_input_active) return 7;
        if (self.nav.screen == .exercise and self.portrait_touch and self.learning != null) {
            return if (self.learning.?.editing_notes) 4 else 3;
        }
        if (self.nav.screen != .document) return 0;
        return switch (self.mode) {
            .edit => 1,
            .command => 2,
            else => 0,
        };
    }

    pub fn setPhysicalKeyboard(self: *Model, present: bool) linksection(scheme.code_section) void {
        if (self.physical_keyboard == present) return;
        self.physical_keyboard = present;
        if (!present) self.soft_keyboard_dismissed = false;
        self.changed();
    }

    /// Defer an orientation switch until the active contact and VM work end.
    /// A reflow preserves the current reading offset but discards old page
    /// boundaries, which were fitted to the previous viewport.
    pub fn applyKeyboardPresence(self: *Model, present: bool) linksection(scheme.code_section) bool {
        const portrait = !present;
        if (self.physical_keyboard == present and self.portrait_touch == portrait) return true;
        if (self.touch_tracking or self.vm.running) return false;
        self.setPhysicalKeyboard(present);
        if (self.portrait_touch != portrait) {
            self.portrait_touch = portrait;
            self.nav.end = 0;
            self.nav.previous_count = 0;
            self.changed();
        }
        return true;
    }

    pub fn softKeyboardVisible(self: *const Model) bool {
        const context = self.softKeyboardContext();
        const dismissed = self.soft_keyboard_dismissed and self.soft_keyboard_context == context;
        return soft_keyboard.visible(self.physical_keyboard, context != 0, dismissed);
    }

    pub fn touchOrientation(self: *const Model) soft_keyboard.Orientation {
        return if (self.portrait_touch) .portrait else .landscape;
    }

    pub fn touchDown(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        if (self.vm.running) return self.deferTouch(x, y, .down);
        if (self.deferred_touch_count != 0 or self.deferred_overflow) self.replayInput();
        self.touchDownNow(x, y);
    }
    fn touchDownNow(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        self.touch_start_x = x;
        self.touch_start_y = y;
        self.touch_tracking = true;
        self.touch_moved = false;
    }

    /// A drag may be a show/hide gesture, but must not become a key or card tap
    /// if it leaves the contact tolerance and returns before release.
    pub fn touchMove(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        if (self.vm.running) return self.deferTouch(x, y, .move);
        if (self.deferred_touch_count != 0 or self.deferred_overflow) self.replayInput();
        self.touchMoveNow(x, y);
    }
    fn touchMoveNow(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        if (!self.touch_tracking) return;
        const dx = @max(x, self.touch_start_x) - @min(x, self.touch_start_x);
        const dy = @max(y, self.touch_start_y) - @min(y, self.touch_start_y);
        if (dx > 24 or dy > 24) self.touch_moved = true;
    }

    pub fn touchCancel(self: *Model) linksection(scheme.code_section) void {
        if (self.vm.running) return self.deferTouch(0, 0, .cancel);
        if (self.deferred_touch_count != 0 or self.deferred_overflow) self.replayInput();
        self.touch_tracking = false;
    }

    /// Applies a recognized edge gesture, returning true when it consumed
    /// the touch: flick up from the bottom edge summons the keyboard
    /// (clearing a dismissal), flick down across it dismisses it.
    fn touchGesture(self: *Model, x: u32, y: u32) bool {
        if (!self.touch_tracking) return false;
        self.touch_tracking = false;
        switch (soft_keyboard.edgeGestureIn(self.touch_start_x, self.touch_start_y, x, y, self.touchOrientation())) {
            .none => return false,
            .show => {
                if (self.physical_keyboard or self.softKeyboardContext() == 0) return false;
                self.soft_keyboard_dismissed = false;
                self.changed();
                return true;
            },
            .hide => {
                if (!self.softKeyboardVisible()) return false;
                self.soft_keyboard_dismissed = true;
                self.soft_keyboard_context = self.softKeyboardContext();
                self.changed();
                return true;
            },
        }
    }

    pub fn touch(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        if (self.vm.running) return self.deferTouch(x, y, .up);
        if (self.deferred_touch_count != 0 or self.deferred_overflow) self.replayInput();
        self.touchNow(x, y);
    }
    fn touchNow(self: *Model, x: u32, y: u32) linksection(scheme.code_section) void {
        const tracked = self.touch_tracking;
        const start_x = self.touch_start_x;
        const start_y = self.touch_start_y;
        if (self.touchGesture(x, y)) return;
        if (tracked) {
            const dx = @max(x, start_x) - @min(x, start_x);
            const dy = @max(y, start_y) - @min(y, start_y);
            if (self.touch_moved or dx > 24 or dy > 24) return;
        }
        if (self.softKeyboardVisible()) {
            if (tracked) {
                const start = soft_keyboard.keyAtIn(start_x, start_y, self.soft_keyboard_state, self.touchOrientation());
                const end = soft_keyboard.keyAtIn(x, y, self.soft_keyboard_state, self.touchOrientation());
                if (start != null or end != null or soft_keyboard.containsIn(start_x, start_y, self.touchOrientation())) {
                    if (start == null or end == null or !std.meta.eql(start.?, end.?)) return;
                }
            }
            if (soft_keyboard.keyAtIn(x, y, self.soft_keyboard_state, self.touchOrientation())) |action| {
                switch (action) {
                    .char => |byte| {
                        self.handle(.{ .text = byte });
                        if (!self.soft_keyboard_state.symbols) self.soft_keyboard_state.shift = false;
                    },
                    .shift => {
                        self.soft_keyboard_state.shift = !self.soft_keyboard_state.shift;
                        self.changed();
                    },
                    .symbols => {
                        self.soft_keyboard_state.symbols = !self.soft_keyboard_state.symbols;
                        self.soft_keyboard_state.shift = false;
                        self.changed();
                    },
                    .ime_toggle => self.handle(.ime_toggle),
                    .left => self.handle(.left),
                    .right => self.handle(.right),
                    .enter => self.handle(.enter),
                    .backspace => self.handle(.backspace),
                    .escape => self.handle(.escape),
                    .dismiss => {
                        self.soft_keyboard_dismissed = true;
                        self.soft_keyboard_context = self.softKeyboardContext();
                        self.changed();
                    },
                }
                return;
            }
            if (soft_keyboard.containsIn(x, y, self.touchOrientation())) return; // Gaps between keys.
        }
        if (self.terminal != null) return;
        if (self.nav.screen == .document) {
            if (self.mode == .help or self.mode == .system) {
                self.mode = .edit;
                self.request = .none;
                self.changed();
                return;
            }
            if (self.mode == .command) {
                self.mode = .edit;
                self.changed();
                return;
            }
            if (self.mode == .edit) {
                // 1. IME candidate popup row tap.
                if (self.touch_map.valid != 0 and self.touch_map.popup_count > 0) {
                    const px: i32 = self.touch_map.popup_x;
                    const py: i32 = self.touch_map.popup_y;
                    const pw: i32 = self.touch_map.popup_w;
                    const rh: i32 = self.touch_map.popup_row_h;
                    const ph: i32 = rh * @as(i32, self.touch_map.popup_count);
                    const tx: i32 = @intCast(x);
                    const ty: i32 = @intCast(y);
                    if (rh > 0 and tx >= px and tx < px + pw and ty >= py and ty < py + ph) {
                        const row: usize = @intCast(@divTrunc(ty - py, rh));
                        if (!self.skk_input and self.standard_input.converting) {
                            _ = self.selectStandardCandidate(row, true);
                        } else if (self.skk_input and self.ime.phase == .selecting and row < self.ime.candidates.count) {
                            self.ime.selected_index = @intCast(row);
                            self.imeKey('\n');
                        }
                        self.changed();
                        return;
                    }
                }
                // 2. Editor status bar 4-zone tap: Home | ファイル | 保存 | [かな]/[英].
                const width: u32 = if (self.portrait_touch) 720 else 1280;
                const height: u32 = if (self.portrait_touch) 1280 else 720;
                const kb_top: u32 = if (self.softKeyboardVisible()) soft_keyboard.geometry(self.touchOrientation()).top() else height;
                const status_top: u32 = if (self.touch_map.valid != 0 and self.touch_map.status_y > 8) self.touch_map.status_y - 8 else (kb_top -| 48);
                if (y >= status_top and y < kb_top) {
                    const slot = @min(@as(u32, 3), (x * 4) / width);
                    switch (slot) {
                        0 => {
                            self.nav.home();
                            self.changed();
                        },
                        1 => {
                            self.nav.screen = .files;
                            self.nav.file_delete_confirm = false;
                            self.nav.file_input_active = false;
                            self.nav.file_input_invalid = false;
                            self.nav.file_notice = .none;
                            self.requestFileAction(.list, "");
                        },
                        2 => {
                            if (self.nav.doc_name_len > 0) {
                                self.requestFileAction(.save, self.nav.docNameSlice());
                            } else {
                                self.nav.screen = .files;
                                self.nav.file_notice = .none;
                                self.requestFileAction(.list, "");
                                self.beginSaveAs();
                            }
                        },
                        3 => self.toggleIme(),
                    }
                    return;
                }
                // 3. Document body tap: commit active composition or move caret to tapped cluster.
                if (y < status_top) {
                    if ((!self.skk_input and self.standard_input.active) or (self.skk_input and self.ime.phase != .idle)) {
                        if (!self.skk_input) {
                            self.standard_input.commit(&self.doc) catch {
                                self.status = .buffer_full;
                            };
                        } else {
                            self.imeKey('\n');
                        }
                        self.changed();
                        return;
                    }
                    if (self.touch_map.valid != 0) {
                        const offset = self.touchDocumentOffset(x, y);
                        if (offset != self.doc.cursor) {
                            self.doc.cursor = offset;
                            self.changed();
                        }
                    }
                    return;
                }
            }
            return;
        }
        if (self.nav.screen == .console) {
            const view_h: u32 = if (self.portrait_touch) 1280 else 720;
            if (y < 56) {
                if (self.portrait_touch) {
                    if (x >= 630) {
                        self.nav.home();
                    } else if (x >= 540) {
                        self.repl_len = 0;
                        self.nav.repl_scroll = 0;
                    } else if (x >= 450) {
                        self.replLoadHistory(false);
                    } else if (x >= 360) {
                        self.replLoadHistory(true);
                    }
                } else {
                    if (x >= 1170) {
                        self.nav.home();
                    } else if (x >= 1060) {
                        self.repl_len = 0;
                        self.nav.repl_scroll = 0;
                    } else if (x >= 950) {
                        self.replLoadHistory(false);
                    } else if (x >= 840) {
                        self.replLoadHistory(true);
                    }
                }
                self.changed();
                return;
            }
            const chip_slot: ?usize = if (self.portrait_touch) blk: {
                if (x < 24 or x >= 696) break :blk null;
                const col: usize = @min(3, (x - 24) / 168);
                if (y >= 60 and y < 100) break :blk col;
                if (y >= 102 and y < 142) break :blk 4 + col;
                break :blk null;
            } else blk: {
                if (y >= 60 and y < 102 and x >= 24 and x < 1256) break :blk @min(7, (x - 24) / 154);
                break :blk null;
            };
            if (chip_slot) |slot| {
                const chip_cmd: []const u8 = switch (slot) {
                    0 => &repl_cmd_help,
                    1 => &repl_cmd_ls,
                    2 => &repl_cmd_space,
                    3 => &repl_cmd_mem,
                    4 => &repl_cmd_tasks,
                    5 => &repl_cmd_log,
                    6 => &repl_cmd_wifi,
                    else => &repl_cmd_doc,
                };
                self.replRunSource(chip_cmd);
                self.changed();
                return;
            }
            const bottom_limit: u32 = if (self.softKeyboardVisible()) view_h - soft_keyboard.geometry(self.touchOrientation()).keyboardHeight() else view_h - 72;
            const prompt_y: u32 = bottom_limit -| 50;
            const transcript_top: u32 = if (self.portrait_touch) 148 else 106;
            if (y >= transcript_top and y < prompt_y) {
                const mid = transcript_top + (prompt_y - transcript_top) / 2;
                if (y < mid) {
                    self.nav.repl_scroll +|= 3;
                } else {
                    self.nav.repl_scroll -|= 3;
                }
                self.changed();
                return;
            }
            if (!self.softKeyboardVisible() and y >= bottom_limit) {
                if (x < (if (self.portrait_touch) @as(u32, 120) else 200)) {
                    self.nav.home();
                    self.changed();
                }
            }
            return;
        }
        if (self.nav.screen == .wifi and self.private_input == null) {
            if (y >= 215 and y < 275) {
                const width: u32 = if (self.portrait_touch) 720 else 1280;
                const quarter = width / 4;
                const ch: u8 = if (x < quarter) 's' else if (x < quarter * 2) 'c' else if (x < quarter * 3) 'd' else 'f';
                self.handle(.{ .text = ch });
                return;
            }
            if (self.nav.wifi_scan_count > 0 and self.nav.wifi_status != .unavailable) {
                const row_top: u32 = if (self.portrait_touch) 350 else 340;
                const row_height: u32 = if (self.portrait_touch) 56 else 38;
                if (y >= row_top and y < row_top + @as(u32, self.nav.wifi_scan_count) * row_height) {
                    const idx: u8 = @intCast((y - row_top) / row_height);
                    self.nav.wifi_scan_selected = idx;
                    self.nav.wifi_apply_failed = false;
                    if (!self.beginWifiInputWithSsid(self.nav.wifi_scan_aps[idx].slice())) self.status = .invalid_input;
                    return;
                }
            }
        }
        if (self.nav.screen == .files and !self.nav.file_input_active) {
            if (y >= 158 and y < 214) {
                const width: u32 = if (self.portrait_touch) 720 else 1280;
                const slot = @min(@as(u32, 4), (x * 5) / width);
                const keys = [5]u8{ 'o', 's', 'a', 'n', 'd' };
                self.handle(.{ .text = keys[slot] });
                return;
            }
            const idx_opt: ?u8 = if (self.portrait_touch) blk: {
                if (x < 36 or x >= 684 or y < 260 or y >= 708) break :blk null;
                const row = (y - 260) / 56;
                if (row >= 8) break :blk null;
                const col: u8 = if (x < 352) 0 else if (x >= 368) 1 else break :blk null;
                break :blk col * 8 + @as(u8, @intCast(row));
            } else blk: {
                if (x < 48 or x >= 788 or y < 258 or y >= 610) break :blk null;
                const row = (y - 258) / 44;
                if (row >= 8) break :blk null;
                const col: u8 = if (x < 412) 0 else if (x >= 424) 1 else break :blk null;
                break :blk col * 8 + @as(u8, @intCast(row));
            };
            if (idx_opt) |idx| {
                if (idx < self.nav.file_count) {
                    if (idx == self.nav.file_selected and !self.nav.file_delete_confirm) {
                        self.handle(.enter);
                    } else {
                        self.nav.file_selected = idx;
                        self.nav.file_delete_confirm = false;
                        self.changed();
                    }
                    return;
                }
            }
        }
        const prev_screen = self.nav.screen;
        if (self.nav.screen == .examples or self.nav.screen == .exercise) {
            if (self.learning) |l| {
                if (self.portrait_touch) l.touchPortrait(&self.nav, x, y, self.softKeyboardVisible()) else l.touch(&self.nav, x, y);
            }
        } else if (self.portrait_touch) {
            self.nav.touchPortrait(x, y, &self.vm.view);
        } else self.nav.touch(x, y, &self.vm.view);
        if (prev_screen != .files and self.nav.screen == .files) {
            self.nav.file_delete_confirm = false;
            self.nav.file_input_active = false;
            self.nav.file_input_invalid = false;
            self.nav.file_notice = .none;
            self.requestFileAction(.list, "");
        } else if (prev_screen == .files and self.nav.screen != .files) {
            self.nav.file_input_active = false;
            self.nav.file_input_invalid = false;
            self.nav.file_delete_confirm = false;
        }
        if (self.private_input != null and self.nav.screen != .ssh and self.nav.screen != .wifi) self.detachPrivateInput();
        self.changed();
    }
    fn deferTouch(self: *Model, x: u32, y: u32, kind: DeferredTouchKind) linksection(scheme.code_section) void {
        if (self.deferred_touch_count == self.deferred_touch.len) {
            self.deferred_overflow = true;
            return;
        }
        self.deferred_touch[self.deferred_touch_count] = .{ .x = x, .y = y, .kind = kind };
        self.deferred_touch_count += 1;
    }
    pub fn hasContinuation(self: *const Model) bool {
        return self.continuation.current != 0;
    }
    pub fn continuationTick(self: *Model) linksection(scheme.code_section) void {
        if (!self.hasContinuation()) return;
        _ = self.continuation.poll(.{ .authority = self.continuation.authority.?, .serial = self.continuation.current }, 16) catch |err| {
            if (err == error.StaleContinuation) {
                self.schemeError(error.Busy);
                self.changed();
            }
        };
    }
    pub fn resetScheme(self: *Model) linksection(scheme.code_section) void {
        // A suspended evaluator owns the heap, including any partially
        // completed collection. Do not discard it through an external reset.
        if (self.vm.running) {
            self.schemeError(error.Busy);
            self.changed();
            return;
        }
        self.vm.initInPlace();
        const result = self.vm.evaluate(&default_commands, self, &self.reply) catch |err| {
            self.schemeError(err);
            return;
        };
        self.reply_length = result.len;
    }
    fn schemeError(self: *Model, err: scheme.Error) linksection(scheme.code_section) void {
        const text = scheme.message(err);
        @memcpy(self.reply[0..text.len], text);
        self.reply_length = text.len;
        self.status = if (err == error.UnknownCommand) .unknown_command else .scheme_error;
        self.replFinish(true);
    }
    pub fn evaluationStackUnavailable(self: *Model) linksection(scheme.code_section) void {
        const text = "Evaluation stack unavailable";
        @memcpy(self.reply[0..text.len], text);
        self.reply_length = text.len;
        self.status = .scheme_error;
        self.changed();
    }
    pub fn evaluate(self: *Model, source: []const u8, named: bool) linksection(scheme.code_section) void {
        if (comptime @import("builtin").os.tag == .freestanding) return nih_xy_evaluate(self, source.ptr, source.len, named);
        self.evaluateOnStack(source, named);
    }
    extern fn nih_xy_evaluate(*Model, [*]const u8, usize, bool) void;
    pub fn evaluateOnStack(self: *Model, source: []const u8, named: bool) linksection(scheme.code_section) void {
        if (comptime @import("builtin").os.tag == .freestanding) {
            if (!named) {
                const selected = self.continuation.start(&self.continuation_authority, self, source) catch |err| {
                    self.schemeError(if (err == error.StaleContinuation) error.Busy else @errorCast(err));
                    self.changed();
                    return;
                };
                switch (selected) {
                    .pending => return,
                    .fallback => {},
                }
            }
        }
        self.evaluateOnStackSync(source, named);
    }
    pub fn evaluateOnStackSync(self: *Model, source: []const u8, named: bool) linksection(scheme.code_section) void {
        if (self.file_action != .none) {
            self.runFileAction();
            return;
        }
        // A storage wait may present the initial revision before the reply arrives.
        defer self.changed();
        _ = self.doc.beginUndoGroup();
        defer self.doc.endUndoGroup();
        self.changed();
        const result: scheme.Error![]const u8 = if (named) blk: {
            if (self.repl_awaiting_result) {
                const r = self.vm.runCommand(source, self, &self.reply);
                break :blk r catch |err| if (err == error.UnknownCommand)
                    self.vm.evaluate(source, self, &self.reply)
                else
                    err;
            }
            break :blk self.vm.runCommand(source, self, &self.reply);
        } else self.vm.evaluate(source, self, &self.reply);
        const reply = result catch |err| {
            self.schemeError(err);
            return;
        };
        self.reply_length = reply.len;
        self.status = .scheme_result;
        self.replFinish(false);
    }
    pub fn cameraCapture(self: *Model) linksection(scheme.code_section) scheme.Error!i32 {
        return self.camera.capture();
    }
    pub fn storageCall(self: *Model, request: scheme.storage.Request, output: []u8) linksection(scheme.code_section) scheme.Error![]const u8 {
        return self.storage_client.call(request, output);
    }
    pub fn saveDocument(self: *Model, name: []const u8) linksection(scheme.code_section) scheme.Error!void {
        if (self.mode == .system) return error.EditorFailure;
        const payload = try scheme.storage.encodeDocument(&self.doc, &self.snapshot.bytes);
        try self.storage_client.save(name, payload);
        self.setDocName(name);
    }
    pub fn documentText(self: *Model) linksection(scheme.code_section) []const u8 {
        return self.doc.slice();
    }
    pub fn loadDocument(self: *Model, name: []const u8) linksection(scheme.code_section) scheme.Error!void {
        if (self.mode == .system) return error.EditorFailure;
        // This foreground-only buffer is already reserved for system snapshots.
        const text = try self.storage_client.load(name, &self.snapshot.bytes);
        try scheme.storage.decodeDocument(text, &self.doc);
        self.top_row = 0;
        self.setDocName(name);
    }
    pub fn cameraInfo(self: *Model, camera_handle: i32) linksection(scheme.code_section) scheme.Error!camera.Info {
        return self.camera.info(camera_handle);
    }
    pub fn cameraRead(self: *Model, camera_handle: i32, offset: u32, output: []u8) linksection(scheme.code_section) scheme.Error!void {
        return self.camera.read(camera_handle, offset, output);
    }
    pub fn cardRead(self: *Model) linksection(scheme.code_section) scheme.Error!i32 {
        return self.card.readInputSupport();
    }
    pub fn cardInfo(self: *Model, card_handle: i32) linksection(scheme.code_section) scheme.Error!card.Info {
        return self.card.info(card_handle);
    }
    pub fn cardDismiss(self: *Model, card_handle: i32) linksection(scheme.code_section) scheme.Error!void {
        try self.card.dismiss(card_handle);
        if (self.nav.screen == .card_view) {
            self.nav.card.clear();
            self.nav.screen = .document;
            self.changed();
        }
    }
    pub fn showCardView(self: *Model, card_handle: i32) linksection(scheme.code_section) scheme.Error!void {
        const info = try self.card.info(card_handle);
        self.nav.card.clear();
        self.nav.card.valid = true;
        const nlen = @min(info.name.len, self.nav.card.name.len);
        @memcpy(self.nav.card.name[0..nlen], info.name[0..nlen]);
        self.nav.card.name_len = @intCast(nlen);

        const alen = @min(info.address.len, self.nav.card.address.len);
        @memcpy(self.nav.card.address[0..alen], info.address[0..alen]);
        self.nav.card.address_len = @intCast(alen);

        const blen = @min(info.birth.len, self.nav.card.birth.len);
        @memcpy(self.nav.card.birth[0..blen], info.birth[0..blen]);
        self.nav.card.birth_len = @intCast(blen);

        const glen = @min(info.gender.len, self.nav.card.gender.len);
        @memcpy(self.nav.card.gender[0..glen], info.gender[0..glen]);
        self.nav.card.gender_len = @intCast(glen);

        self.nav.card.has_photo = info.photo_bytes > 0;
        self.nav.return_screen = if (self.nav.screen == .card_view) .document else self.nav.screen;
        self.nav.screen = .card_view;
        self.changed();
    }
    pub fn schemeCall(self: *Model, op: scheme.EditorOp, text: []const u8, number: i32) linksection(scheme.code_section) scheme.Error!void {
        if ((self.mode == .system or self.nav.screen != .document) and (op == .insert or op == .move or op == .undo or op == .forget)) return error.EditorFailure;
        switch (op) {
            .insert => self.doc.insertUtf8(text) catch return error.EditorFailure,
            .move => {
                _ = self.doc.moveGraphemes(number) catch return error.EditorFailure;
            },
            .undo => {
                _ = self.doc.undo() catch return error.EditorFailure;
            },
            .forget => self.doc.forgetUndoHistory(),
            .log => self.openSystem(.log),
            .memory => self.openSystem(.memory),
            .tasks => self.openSystem(.tasks),
        }
    }
    fn openSystem(self: *Model, kind: system.Kind) linksection(scheme.code_section) void {
        self.snapshot.begin(kind);
        self.request = switch (kind) {
            .log => .log,
            .memory => .memory,
            .tasks => .tasks,
        };
        if (self.nav.screen == .console) {
            self.repl_awaiting_system = true;
        } else {
            self.mode = .system;
        }
    }
    pub fn takeSystemRequest(self: *Model) system.Request {
        const request = self.request;
        self.request = .none;
        return request;
    }
    pub fn feedHid(self: *Model, modifiers: u8, usage: u8) linksection(scheme.code_section) void {
        if (self.hid.feed(modifiers, usage)) |key| self.handle(key);
    }
    pub fn feedSerial(self: *Model, byte: u8, now: u64) linksection(scheme.code_section) void {
        if (self.private_input != null) {
            if (self.vm.running or (self.nav.screen != .ssh and self.nav.screen != .wifi)) {
                self.detachPrivateInput();
                self.status = .invalid_input;
            } else if (byte >= 128) {
                self.status = .invalid_input;
                self.changed();
            } else if (self.serial.feed(byte, now)) |key| self.handle(key);
            return;
        }
        if (self.continuation.current != 0 and byte == 3) {
            self.continuation.cancel(.{ .authority = self.continuation.authority.?, .serial = self.continuation.current }) catch |err| {
                self.schemeError(if (err == error.StaleContinuation) error.Busy else @errorCast(err));
                self.changed();
            };
            return;
        }
        if (self.vm.running) {
            if (self.deferred_serial_count == self.deferred_serial.len) {
                self.deferred_overflow = true;
                return;
            }
            if (self.deferred_serial_count == 0) {
                self.deferred_serial_first = now;
                self.deferred_serial_last = now;
            }
            self.deferred_serial_delta[self.deferred_serial_count] = @intCast(@min((now -| self.deferred_serial_last) / 250, 255));
            self.deferred_serial_last = now;
            self.deferred_serial[self.deferred_serial_count] = byte;
            self.deferred_serial_count += 1;
            return;
        }
        if (self.utf8_length != 0 or byte >= 128) {
            if (self.utf8_length == 0) {
                self.serial.cr = false;
                const count = std.unicode.utf8ByteSequenceLength(byte) catch {
                    self.status = .invalid_input;
                    self.changed();
                    return;
                };
                self.utf8_needed = @intCast(count);
            } else if (byte & 0xc0 != 0x80) {
                self.utf8_length = 0;
                self.status = .invalid_input;
                self.changed();
                if (byte < 128) {
                    if (self.serial.feed(byte, now)) |key| self.handle(key);
                    self.status = .invalid_input;
                }
                return;
            }
            self.utf8[self.utf8_length] = byte;
            self.utf8_length += 1;
            if (self.utf8_length == self.utf8_needed) {
                const text = self.utf8[0..self.utf8_length];
                if (!std.unicode.utf8ValidateSlice(text)) {
                    self.status = .invalid_input;
                    self.changed();
                } else if (self.nav.screen == .files and self.nav.file_input_active) {
                    if (self.nav.file_input_len + text.len <= self.nav.file_input.len) {
                        @memcpy(self.nav.file_input[self.nav.file_input_len..][0..text.len], text);
                        self.nav.file_input_len += @intCast(text.len);
                        self.nav.file_input_invalid = false;
                    } else {
                        self.nav.file_input_invalid = true;
                    }
                    self.changed();
                } else if (self.nav.screen == .console) {
                    self.replAppendInput(text);
                    self.repl_history_cursor = self.repl_history_count;
                    self.changed();
                } else if (self.mode == .edit) self.insert(text) else if (self.mode == .command) {
                    self.appendCommand(text);
                    self.changed();
                } else {
                    self.status = .invalid_input;
                    self.changed();
                }
                self.utf8_length = 0;
            }
            return;
        }
        if (self.serial.feed(byte, now)) |key| self.handle(key);
    }
    pub fn expireSerial(self: *Model, now: u64) linksection(scheme.code_section) void {
        if (self.vm.running) return;
        if (self.serial.expire(now)) |key| self.handle(key);
    }
    fn advance(text: []const u8, offset: usize, columns: usize, row: *usize, column: *usize) usize {
        const end = document.nextClusterEnd(text, offset) catch text.len;
        if (text[offset] == '\n') {
            row.* += 1;
            column.* = 0;
        } else {
            column.* += 1;
            if (column.* == columns) {
                row.* += 1;
                column.* = 0;
            }
        }
        return end;
    }
    pub fn statusText(self: *const Model) linksection(scheme.code_section) []const u8 {
        return switch (self.status) {
            .none => "",
            .buffer_full => &status_0,
            .undo_full => &status_1,
            .invalid_input => &status_2,
            .unknown_command => &status_3,
            .scheme_result, .scheme_error => "",
            .command_full => &status_4,
            .read_only => &status_5,
            .scheme_running => &status_6,
            .scheme_cancelling => &status_7,
        };
    }
    pub inline fn render(self: *Model, grid: anytype) void {
        if (self.mode == .system) {
            self.snapshot.render(grid);
            return;
        }
        const Grid = @TypeOf(grid.*);
        const columns = Grid.width;
        const body_rows = Grid.height - 2;
        @memset(&grid.cells, ' ');
        grid.x = 0;
        grid.y = 0;
        grid.wrap_pending = false;
        grid.scrolls = 0;
        _ = grid.setScrollTop(1);
        if (self.mode == .help) {
            grid.write("xy / *help*\n");
        } else if (self.nav.doc_name_len > 0) {
            grid.write("xy / ");
            grid.write(self.nav.docNameSlice());
            if (self.nav.doc_dirty) grid.write(" *");
            grid.write("\n");
        } else {
            grid.write("xy / *scratch* [RAM]\n");
        }
        if (self.mode == .help) {
            grid.write(&help_text);
            return;
        }
        const text = self.doc.slice();
        var row: usize = 0;
        var col: usize = 0;
        var offset: usize = 0;
        while (offset < self.doc.cursor) offset = advance(text, offset, columns, &row, &col);
        const cursor_row = row;
        const cursor_col = col;
        if (cursor_row < self.top_row) self.top_row = cursor_row;
        if (cursor_row >= self.top_row + body_rows) self.top_row = cursor_row - body_rows + 1;
        row = 0;
        col = 0;
        offset = 0;
        while (offset < text.len and row < self.top_row + body_rows) {
            if (row >= self.top_row and text[offset] != '\n') grid.cells[(row - self.top_row + 1) * columns + col] = if (text[offset] >= 32 and text[offset] < 127) text[offset] else '?';
            offset = advance(text, offset, columns, &row, &col);
        }
        grid.cells[(cursor_row - self.top_row + 1) * columns + cursor_col] = '|';
        grid.x = 0;
        grid.y = Grid.height - 1;
        grid.wrap_pending = false;
        if (self.mode == .command) {
            grid.write(": ");
            var start = self.command_length -| (columns - 3);
            while (start < self.command_length and !document.isClusterBoundary(self.command[0..self.command_length], start)) start += 1;
            var index = start;
            while (index < self.command_length) {
                grid.write(&.{if (self.command[index] < 128) self.command[index] else @as(u8, '?')});
                index = document.nextClusterEnd(self.command[0..self.command_length], index) catch self.command_length;
            }
        } else if (self.status == .scheme_result or self.status == .scheme_error) {
            grid.write(if (self.status == .scheme_error) "Scheme error: " else "Scheme: ");
            var index: usize = 0;
            var available = columns - grid.x - 1;
            while (index < self.reply_length and available > 0) : (available -= 1) {
                grid.write(&.{if (self.reply[index] >= 32 and self.reply[index] < 127) self.reply[index] else @as(u8, '?')});
                index = document.nextClusterEnd(self.reply[0..self.reply_length], index) catch self.reply_length;
            }
        } else grid.write(self.statusText());
    }
};

test "Wi-Fi private input masks and clears credentials on submission and cancel" {
    const Backend = struct {
        const Join = union(enum) { disabled, persist_network: struct { ssid: []const u8, password: []const u8 } };
        var called = false;
        var rejected = false;
        var disconnected = false;
        var forgotten = false;
        var scanned = false;
        fn configure(join: Join) error{Rejected}!void {
            called = true;
            if (rejected) return error.Rejected;
            if (join == .disabled) {
                disconnected = true;
                return;
            }
            if (join != .persist_network or !std.mem.eql(u8, join.persist_network.ssid, "My AP") or !std.mem.eql(u8, join.persist_network.password, "secret123")) return error.Rejected;
        }
        fn forget() error{Rejected}!void {
            called = true;
            forgotten = true;
        }
        fn startScan() error{Rejected}!void {
            called = true;
            scanned = true;
        }
    };
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .wifi;
    model.handle(.{ .text = 'c' });
    try std.testing.expect(model.private_input == null);
    model.setWifiStatus(.disconnected, 0);
    model.nav.screen = .settings;
    model.handle(.{ .text = 'w' });
    try std.testing.expectEqual(navigation.Screen.wifi, model.nav.screen);
    model.handle(.{ .text = 'c' });
    try std.testing.expect(model.private_input != null);
    model.handle(.enter);
    try std.testing.expectEqual(@as(u8, 0), model.wifi.field);
    try std.testing.expectEqual(@as(u8, 1), model.wifi.invalid);
    for ("My AP") |c| model.handle(.{ .text = c });
    model.handle(.enter);
    for ("secret123") |c| model.handle(.{ .text = c });
    var view: PrivateInputPort.View = undefined;
    try std.testing.expect(model.privateInputSnapshot(&view));
    try std.testing.expectEqual(@as(usize, 0), view.text_length);
    try std.testing.expectEqual(@as(u8, 9), view.secret_length);
    try std.testing.expectEqual(@as(u32, 0), model.doc.len);
    try std.testing.expectEqual(@as(u8, 0), model.deferred_count);
    model.handle(.enter);
    try std.testing.expect(model.private_input == null);
    try std.testing.expectEqual(@as(u8, 1), model.wifiPending());
    try std.testing.expectEqualStrings("My AP", model.wifiSsid());
    try std.testing.expectEqualStrings("secret123", model.wifiPassword());
    Backend.called = false;
    try std.testing.expect(model.applyWifi(Backend));
    try std.testing.expect(Backend.called);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&model.wifi), 0));
    model.handle(.{ .text = 'c' });
    model.handle(.{ .text = 'x' });
    model.handle(.enter);
    model.handle(.{ .text = 'p' });
    model.handle(.escape);
    try std.testing.expectEqual(navigation.Screen.settings, model.nav.screen);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&model.wifi), 0));
    model.nav.screen = .wifi;
    model.handle(.{ .text = 'c' });
    model.handle(.{ .text = 'x' });
    model.handle(.enter);
    model.handle(.{ .text = 'p' });
    model.handle(.enter);
    Backend.rejected = true;
    try std.testing.expect(!model.applyWifi(Backend));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&model.wifi), 0));
    Backend.rejected = false;
    Backend.disconnected = false;
    model.handle(.{ .text = 'd' });
    try std.testing.expect(model.applyWifi(Backend));
    try std.testing.expect(Backend.disconnected);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&model.wifi), 0));

    // Forget and scan dispatch cleanly.
    Backend.forgotten = false;
    model.handle(.{ .text = 'f' });
    try std.testing.expect(model.applyWifi(Backend));
    try std.testing.expect(Backend.forgotten);
    Backend.scanned = false;
    model.handle(.{ .text = 's' });
    try std.testing.expectEqual(navigation.WifiScanState.scanning, model.nav.wifi_scan_state);
    try std.testing.expect(model.applyWifi(Backend));
    try std.testing.expect(Backend.scanned);

    // Selecting a scanned AP jumps directly to field=1 with public target SSID.
    var aps = [_]navigation.WifiScanEntry{ .{}, .{} };
    @memcpy(aps[0].ssid[0..5], "My AP");
    aps[0].ssid_len = 5;
    aps[0].rssi = -48;
    @memcpy(aps[1].ssid[0..6], "CafeAP");
    aps[1].ssid_len = 6;
    aps[1].rssi = -70;
    aps[1].open = true;
    model.setWifiScan(.ready, aps[0..]);
    try std.testing.expectEqual(@as(u8, 2), model.nav.wifi_scan_count);
    model.handle(.{ .text = '1' });
    try std.testing.expect(model.private_input != null);
    try std.testing.expectEqual(@as(u8, 1), model.wifi.field);
    try std.testing.expectEqualStrings("My AP", model.nav.wifi_target_ssid[0..model.nav.wifi_target_ssid_len]);
    try std.testing.expect(model.privateInputSnapshot(&view));
    try std.testing.expectEqual(@as(usize, 0), view.text_length);
    model.handle(.escape);
    try std.testing.expectEqual(@as(u8, 0), model.nav.wifi_target_ssid_len);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&model.wifi), 0));

    // Arrow + Enter selection and touch selection work cleanly.
    model.nav.screen = .wifi;
    model.handle(.down);
    try std.testing.expectEqual(@as(u8, 1), model.nav.wifi_scan_selected);
    model.handle(.enter);
    try std.testing.expectEqualStrings("CafeAP", model.nav.wifi_target_ssid[0..model.nav.wifi_target_ssid_len]);
    model.handle(.escape);
    model.nav.screen = .wifi;
    model.portrait_touch = false;
    model.touchNow(100, 345);
    try std.testing.expectEqual(@as(u8, 0), model.nav.wifi_scan_selected);
    try std.testing.expectEqualStrings("My AP", model.nav.wifi_target_ssid[0..model.nav.wifi_target_ssid_len]);
    model.handle(.escape);
}

test "private input bypasses editor and deferred queues and clears on detach" {
    const Sink = struct {
        bytes: [16]u8 = @splat(0),
        length: usize = 0,
        closed: bool = false,
        fn key(ctx: *anyopaque, value: input.Key) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (value != .text or self.length == self.bytes.len) return false;
            self.bytes[self.length] = value.text;
            self.length += 1;
            return true;
        }
        fn close(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.crypto.secureZero(u8, &self.bytes);
            self.length = 0;
            self.closed = true;
        }
        fn snapshot(_: *anyopaque, _: *PrivateInputPort.View) bool {
            return false;
        }
    };
    // SAFETY: initInPlace initializes all model state.
    var model: Model = undefined;
    model.initInPlace();
    var sink: Sink = .{};
    const port = PrivateInputPort{ .context = &sink, .key = Sink.key, .close = Sink.close, .snapshot = Sink.snapshot };
    try std.testing.expect(!model.attachPrivateInput(port));
    model.nav.screen = .ssh;
    model.vm.running = true;
    try std.testing.expect(!model.attachPrivateInput(port));
    model.vm.running = false;
    model.deferred_touch_count = 1;
    try std.testing.expect(!model.attachPrivateInput(port));
    model.deferred_touch_count = 0;
    try std.testing.expect(model.attachPrivateInput(port));
    model.feedSerial('a', 0);
    model.feedHid(0, 5); // b
    model.handle(.{ .text = 'c' });
    try std.testing.expectEqualStrings("abc", sink.bytes[0..sink.length]);
    model.insert("not-private");
    model.feedSerial(0xc3, 0);
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqual(@as(u16, 0), model.deferred_serial_count);
    try std.testing.expectEqual(@as(u8, 0), model.deferred_count);
    model.vm.running = true;
    model.feedSerial('x', 1);
    try std.testing.expect(sink.closed and model.private_input == null);
    try std.testing.expectEqual(@as(u16, 0), model.deferred_serial_count);
    for (sink.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    model.vm.running = false;
    sink.closed = false;
    model.setPhysicalKeyboard(true);
    try std.testing.expect(model.attachPrivateInput(port));
    model.feedSerial('s', 2);
    model.touch(10, 670);
    try std.testing.expectEqual(navigation.Screen.home, model.nav.screen);
    try std.testing.expect(sink.closed and model.private_input == null);
    for (sink.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "replayed and overflowed deferred input is erased" {
    // SAFETY: initInPlace initializes all model state.
    var model: Model = undefined;
    model.initInPlace();
    model.vm.running = true;
    model.feedSerial('a', 1);
    model.handle(.{ .text = 'b' });
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("ab", model.doc.slice());
    for (model.deferred_serial) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (std.mem.asBytes(&model.deferred)) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    model.vm.running = true;
    for (0..model.deferred_serial.len + 1) |_| model.feedSerial('x', 2);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqual(Status.invalid_input, model.status);
    for (model.deferred_serial) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (model.deferred_serial_delta) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "scratch editing uses shared Document cursor deletion and undo" {
    // SAFETY: all fields are initialized in place before use.
    var model: Model = undefined;
    model.initInPlace();
    for ("ab\r\ncd") |byte| model.feedSerial(byte, 0);
    try std.testing.expectEqualStrings("ab\ncd", model.doc.slice());
    model.feedHid(0, 0x50);
    model.handle(.{ .text = 'X' });
    try std.testing.expectEqualStrings("ab\ncXd", model.doc.slice());
    model.feedHid(1, 0x1d);
    try std.testing.expectEqualStrings("ab\ncd", model.doc.slice());
    model.handle(.up);
    try std.testing.expectEqual(@as(u32, 1), model.doc.cursor);
    model.handle(.eof);
    try std.testing.expectEqualStrings("a\ncd", model.doc.slice());
}

test "UTF8 serial input preserves IVS and combining clusters and colon text" {
    // SAFETY: all fields are initialized in place before use.
    var model: Model = undefined;
    model.initInPlace();
    for ("葛\u{e0100}か\u{3099}") |byte| model.feedSerial(byte, 0);
    model.handle(.backspace);
    try std.testing.expectEqualStrings("葛\u{e0100}", model.doc.slice());
    model.handle(.left);
    try std.testing.expectEqual(@as(u32, 0), model.doc.cursor);
    for (":storage\r\n") |byte| model.feedSerial(byte, 0);
    try std.testing.expectEqualStrings(":storage\n葛\u{e0100}", model.doc.slice());
    model.feedSerial(0xf0, 0);
    model.feedSerial('x', 0);
    try std.testing.expectEqual(Status.invalid_input, model.status);
    try std.testing.expect(std.unicode.utf8ValidateSlice(model.doc.slice()));
}

test "unavailable evaluation stack preserves the document and permits recovery" {
    var model: Model = undefined;
    model.initInPlace();
    model.insert("notes");
    model.evaluationStackUnavailable();
    try std.testing.expectEqual(Status.scheme_error, model.status);
    try std.testing.expectEqualStrings("Evaluation stack unavailable", model.reply[0..model.reply_length]);
    try std.testing.expectEqualStrings("notes", model.doc.slice());
    model.evaluateOnStack("(+ 20 22)", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqualStrings("42", model.reply[0..model.reply_length]);
}

test "help and Scheme evaluation preserve scratch text" {
    // SAFETY: all fields are initialized in place before use.
    var model: Model = undefined;
    model.initInPlace();
    model.insert("notes");
    model.feedSerial(0x1b, 0);
    model.expireSerial(31_000);
    for ("help\r") |byte| model.feedSerial(byte, 32_000);
    try std.testing.expectEqual(Mode.help, model.mode);
    model.handle(.escape);
    model.handle(.escape);
    for ("(+ 1 2)\r") |byte| model.feedSerial(byte, 40_000);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqualStrings("3", model.reply[0..model.reply_length]);
    try std.testing.expectEqualStrings("notes", model.doc.slice());
}

test "bounded undo exhaustion and explicit discard retain document identity" {
    // SAFETY: all fields are initialized in place before use.
    var model: Model = undefined;
    model.initInPlace();
    for (0..256) |_| model.insert("x");
    model.insert("y");
    try std.testing.expectEqual(Status.undo_full, model.status);
    try std.testing.expectEqual(@as(u32, 256), model.doc.len);
    const revision = model.doc.revision;
    const cursor = model.doc.cursor;
    model.handle(.escape);
    for ("forget-undo\r") |byte| model.feedSerial(byte, 0);
    try std.testing.expectEqual(revision, model.doc.revision);
    try std.testing.expectEqual(cursor, model.doc.cursor);
    model.insert("y");
    model.handle(.undo);
    try std.testing.expectEqual(@as(u32, 256), model.doc.len);
}

test "viewport follows cursor and presentation never modifies UTF8 source" {
    // SAFETY: all fields are initialized in place before use.
    var model: Model = undefined;
    model.initInPlace();
    for (0..30) |_| model.insert("line\n");
    model.insert("日本");
    var grid = @import("../console/ascii.zig").Grid(24, 8){};
    model.render(&grid);
    try std.testing.expect(std.mem.startsWith(u8, &grid.cells, "xy / *scratch* [RAM]"));
    try std.testing.expect(model.top_row > 0);
    try std.testing.expect(std.mem.indexOf(u8, &grid.cells, "??|") != null);
    try std.testing.expect(std.mem.endsWith(u8, model.doc.slice(), "日本"));
    model.doc.cursor = 0;
    model.render(&grid);
    try std.testing.expectEqual(@as(usize, 0), model.top_row);
    try std.testing.expectEqual(@as(u8, '|'), grid.cells[24]);
}

test "read only system buffers preserve scratch cursor revision and undo" {
    // SAFETY: initialized before use.
    var model: Model = undefined;
    model.initInPlace();
    model.insert("葛\u{e0100} draft");
    model.handle(.left);
    const cursor = model.doc.cursor;
    const revision = model.doc.revision;
    const undo_count = model.doc.undo_count;
    for ([_][]const u8{ "log", "mem", "tasks" }, [_]system.Request{ .log, .memory, .tasks }) |command, expected| {
        model.handle(.escape);
        for (command) |byte| model.handle(.{ .text = byte });
        model.handle(.enter);
        try std.testing.expectEqual(Mode.system, model.mode);
        try std.testing.expectEqual(expected, model.takeSystemRequest());
        try std.testing.expectEqual(system.Request.none, model.takeSystemRequest());
        model.snapshot.write("captured observation\n");
        for ([_]input.Key{ .{ .text = 'X' }, .enter, .backspace, .eof, .undo, .left, .right, .up, .down }) |key| model.handle(key);
        model.insert("blocked");
        for ("日本") |byte| model.feedSerial(byte, 0);
        try std.testing.expectEqualStrings("葛\u{e0100} draft", model.doc.slice());
        try std.testing.expectEqual(cursor, model.doc.cursor);
        try std.testing.expectEqual(revision, model.doc.revision);
        try std.testing.expectEqual(undo_count, model.doc.undo_count);
        model.handle(.clear);
        try std.testing.expectEqual(expected, model.takeSystemRequest());
        model.handle(.escape);
        try std.testing.expectEqual(Mode.edit, model.mode);
    }
    model.handle(.undo);
    try std.testing.expectEqualStrings("", model.doc.slice());
}

fn enterCommand(model: *Model, source: []const u8) void {
    model.handle(.escape);
    for (source) |byte| model.feedSerial(byte, 0);
    model.handle(.enter);
}
test "minibuffer routes quasiquote and unquote syntax to Scheme" {
    var model: Model = undefined; // SAFETY: initialized before use.
    model.initInPlace();
    enterCommand(&model, "`(a ,(+ 1 2))");
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqualStrings("(a 3)", model.reply[0..model.reply_length]);
    enterCommand(&model, ",x");
    try std.testing.expectEqual(Status.scheme_error, model.status);
    enterCommand(&model, "(+ 20 22)");
    try std.testing.expectEqualStrings("42", model.reply[0..model.reply_length]);
}
test "minibuffer registers programmable commands with grouped undo and UTF8 names" {
    // SAFETY: initialized before use.
    var model: Model = undefined;
    model.initInPlace();
    model.insert("notes:");
    enterCommand(&model, "(define (挨拶) (buffer/insert! \"葛\u{e0100}\") (buffer/insert! \"!\"))");
    try std.testing.expectEqual(Status.scheme_result, model.status);
    enterCommand(&model, "挨拶");
    try std.testing.expectEqualStrings("notes:葛\u{e0100}!", model.doc.slice());
    model.handle(.undo);
    try std.testing.expectEqualStrings("notes:", model.doc.slice());
    enterCommand(&model, "(buffer/move-graphemes! -2147483648)");
    try std.testing.expectEqual(@as(u32, 0), model.doc.cursor);
    enterCommand(&model, "(buffer/move-graphemes! 2147483647)");
    enterCommand(&model, "(command/register! \"log\" (lambda () (buffer/insert! \"custom\")))");
    enterCommand(&model, "log");
    try std.testing.expectEqual(Mode.edit, model.mode);
    try std.testing.expectEqualStrings("notes:custom", model.doc.slice());
    enterCommand(&model, "reset-scheme");
    enterCommand(&model, "log");
    try std.testing.expectEqual(Mode.system, model.mode);
    model.handle(.escape);
    try std.testing.expectEqualStrings("notes:custom", model.doc.slice());
}
test "eval buffer parses before self-edit and truncated commands never execute" {
    // SAFETY: initialized before use.
    var model: Model = undefined;
    model.initInPlace();
    const source = "(buffer/insert! \"X\") (buffer/insert! \"Y\")";
    model.insert(source);
    enterCommand(&model, "eval-buffer");
    try std.testing.expectEqualStrings(source ++ "XY", model.doc.slice());
    model.handle(.undo);
    try std.testing.expectEqualStrings(source, model.doc.slice());
    enterCommand(&model, "(buffer/insert! \"bad\") (");
    try std.testing.expectEqual(Status.scheme_error, model.status);
    try std.testing.expectEqualStrings(source, model.doc.slice());
    model.handle(.escape);
    for ("(buffer/insert! \"bad\")") |byte| model.feedSerial(byte, 0);
    for (0..256) |_| model.feedSerial(' ', 0);
    model.handle(.enter);
    try std.testing.expectEqual(Status.command_full, model.status);
    try std.testing.expectEqualStrings(source, model.doc.slice());
    enterCommand(&model, "(+ 20 22)");
    try std.testing.expectEqualStrings("42", model.reply[0..model.reply_length]);
    model.handle(.escape);
    for ("葛\u{e0100}") |byte| model.feedSerial(byte, 0);
    model.handle(.backspace);
    try std.testing.expectEqual(@as(usize, 0), model.command_length);
}

test "camera handle reads are bounded copies and do not edit the document" {
    const Fake = struct {
        var state: camera.State = .pending;
        var issued = false;
        const payload = [_]u8{ 0xff, 0xd8, 0, 0x80, 0xff, 0xd9 };
        fn capture() camera.Error!i32 {
            if (issued) return error.CameraBusy;
            issued = true;
            return 7;
        }
        fn info(camera_handle: i32) camera.Error!camera.Info {
            if (!issued or camera_handle != 7) return error.InvalidCameraHandle;
            return .{ .state = state, .bytes = if (state == .ready) payload.len else 0 };
        }
        fn read(_: i32, offset: u32, output: []u8) camera.Error!void {
            @memcpy(output, payload[offset..][0..output.len]);
        }
    };
    Fake.state = .pending;
    Fake.issued = false;
    const provider = camera.Provider{ .capture = Fake.capture, .info = Fake.info, .read = Fake.read };
    // SAFETY: initialization fills all metadata and VM cells before use.
    var model: Model = undefined;
    model.initInPlace();
    model.insert("notes");
    model.evaluate("(camera/capture!)", false);
    try std.testing.expectEqual(Status.scheme_error, model.status);
    try std.testing.expectEqualStrings("Camera unavailable", model.reply[0..model.reply_length]);
    model.camera.provider = &provider;
    var output: [128]u8 = @splat(0);
    try std.testing.expectEqualStrings("7", try model.vm.evaluate("(define image (camera/capture!)) image", &model, &output));
    try std.testing.expectEqualStrings("(pending 1280 720 0)", try model.vm.evaluate("(camera/info image)", &model, &output));
    try std.testing.expectError(error.CameraBusy, model.vm.evaluate("(camera/capture!)", &model, &output));
    try std.testing.expectError(error.CameraBusy, model.vm.evaluate("(camera/read image 0 1)", &model, &output));
    try std.testing.expectError(error.InvalidCameraHandle, model.vm.evaluate("(camera/info 8)", &model, &output));
    Fake.state = .ready;
    try std.testing.expectEqualStrings("(ready 1280 720 6)", try model.vm.evaluate("(camera/info image)", &model, &output));
    try std.testing.expectEqualStrings("\"ffd80080ffd9\"", try model.vm.evaluate("(camera/read image 0 6)", &model, &output));
    try std.testing.expectEqualStrings("\"\"", try model.vm.evaluate("(camera/read image 6 0)", &model, &output));
    for ([_][]const u8{ "(camera/read image -1 1)", "(camera/read image 0 -1)", "(camera/read image 0 33)", "(camera/read image 6 1)", "(camera/read image 2147483647 1)" }) |source| {
        try std.testing.expectError(error.InvalidCameraRange, model.vm.evaluate(source, &model, &output));
    }
    try std.testing.expectError(error.InvalidCameraHandle, model.vm.evaluate("(camera/read 0 0 1)", &model, &output));
    try std.testing.expectError(error.Arity, model.vm.evaluate("(camera/capture! 1)", &model, &output));
    try std.testing.expectError(error.Type, model.vm.evaluate("(camera/read image \"0\" 1)", &model, &output));
    // View configuration and camera access share the rebased builtin table.
    try std.testing.expectEqualStrings("2", try model.vm.evaluate("(view/set! #:size 36 #:foreground #x234567)", &model, &output));
    try std.testing.expectEqualStrings("\"ffd8\"", try model.vm.evaluate("(camera/read image 0 2)", &model, &output));
    try std.testing.expectEqualStrings("36", try model.vm.evaluate("(view/get #:size)", &model, &output));
    model.resetScheme();
    try std.testing.expectEqualStrings("\"ffd8\"", try model.vm.evaluate("(camera/read 7 0 2)", &model, &output));
    Fake.state = .failed;
    try std.testing.expectError(error.CameraFailed, model.vm.evaluate("(camera/read 7 0 1)", &model, &output));
    try std.testing.expectEqualStrings("notes", model.doc.slice());
}

test "learning input owns separate draft and notes without changing editor undo or settings" {
    const l = try std.testing.allocator.create(LearningSession);
    defer std.testing.allocator.destroy(l);
    l.initInPlace();
    l.active_slot = 0;
    l.slots[0].used = true;
    l.slots[0].code.revision = 1;
    l.slots[0].code.next_group_id = 1;
    l.slots[0].notes.revision = 1;
    l.slots[0].notes.next_group_id = 1;
    var model: Model = undefined;
    model.initInPlace();
    model.learning = l;
    model.insert("ordinary document");
    model.vm.view.style.axis = 1;
    model.nav.screen = .exercise;
    model.handle(.{ .text = 'A' });
    model.handle(.enter);
    for ("日本語") |b| model.feedSerial(b, 0);
    try std.testing.expectEqualStrings("A\n日本語", l.slots[0].code.slice());
    model.handle(.backspace);
    try std.testing.expectEqualStrings("A\n日本", l.slots[0].code.slice());
    model.handle(.undo);
    try std.testing.expectEqualStrings("A\n日本語", l.slots[0].code.slice());
    model.touch(1100, 680);
    for ("メモ") |b| model.feedSerial(b, 0);
    try std.testing.expectEqualStrings("メモ", l.slots[0].notes.slice());
    model.handle(.escape);
    try std.testing.expectEqual(navigation.Screen.reading, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 1), model.vm.view.style.axis);
    try std.testing.expectEqualStrings("ordinary document", model.doc.slice());
    try std.testing.expect(try model.doc.undo());
    try std.testing.expectEqualStrings("", model.doc.slice());
}

// A provider may pump native UI while an evaluation awaits SD completion.
test "storage wait defers UTF8 and rejects an overflowing command as a whole" {
    var model: Model = undefined;
    model.initInPlace();
    model.insert("before");
    model.vm.running = true;
    for ("日本語") |byte| model.feedSerial(byte, 0);
    model.handle(.backspace);
    try std.testing.expectEqualStrings("before", model.doc.slice());
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("before日本", model.doc.slice());
    model.vm.running = true;
    for (0..1100) |_| model.feedSerial('x', 0);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("before日本", model.doc.slice());
    try std.testing.expectEqual(Status.invalid_input, model.status);
}

test "evaluation defers touch gestures and taps until the VM is idle" {
    var model: Model = undefined;
    model.initInPlace();
    model.vm.running = true;
    tapSoftKey(&model, 'x');
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqual(@as(u8, 1), model.deferred_touch_count);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("x", model.doc.slice());
    // A gesture may start before the VM becomes idle and end afterwards.
    tapSoftKey(&model, soft_keyboard.label_dismiss);
    model.vm.running = true;
    model.touchDown(640, soft_keyboard.space_height - 4);
    model.vm.running = false;
    model.touch(640, soft_keyboard.space_height - 160);
    try std.testing.expect(model.softKeyboardVisible());
    try std.testing.expectEqual(@as(u8, 0), model.deferred_touch_count);
    try std.testing.expect(!model.touch_tracking);
    // The reverse boundary keeps the pre-existing touch start until replay.
    tapSoftKey(&model, soft_keyboard.label_dismiss);
    model.touchDown(640, soft_keyboard.space_height - 4);
    model.vm.running = true;
    model.touch(640, soft_keyboard.space_height - 160);
    try std.testing.expect(!model.softKeyboardVisible());
    model.vm.running = false;
    model.replayInput();
    try std.testing.expect(model.softKeyboardVisible());
    try std.testing.expect(!model.touch_tracking);
}

test "deferred touch overflow drops the whole pending input batch" {
    var model: Model = undefined;
    model.initInPlace();
    model.vm.running = true;
    for (0..9) |_| tapSoftKey(&model, 'x');
    model.feedSerial('y', 0);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqual(Status.invalid_input, model.status);
    try std.testing.expectEqual(@as(u8, 0), model.deferred_touch_count);
    try std.testing.expect(!model.touch_tracking);
}

test "deferred touch preserves drag and cancel across evaluation" {
    var model: Model = undefined;
    model.initInPlace();
    var rects: [soft_keyboard.max_keys]soft_keyboard.KeyRect = undefined;
    var x: u32 = 0;
    var y: u32 = 0;
    for (soft_keyboard.layout(&rects)) |rect| {
        if (rect.label == 'x') {
            x = rect.x + rect.w / 2;
            y = rect.y + rect.h / 2;
            break;
        }
    }
    try std.testing.expect(x != 0 and y != 0);
    model.vm.running = true;
    model.touchDown(x, y);
    model.touchMove(x + 50, y);
    model.touchMove(x, y);
    model.touch(x, y);
    try std.testing.expectEqualStrings("", model.doc.slice());
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expect(!model.touch_tracking);
    model.vm.running = true;
    model.touchDown(x, y);
    model.touchCancel();
    model.vm.running = false;
    model.replayInput();
    try std.testing.expect(!model.touch_tracking);
    try std.testing.expectEqualStrings("", model.doc.slice());
}

test "evaluation publishes a fresh revision after a provider pumps the pending UI" {
    const Provider = struct {
        model: *Model,
        observed: u32 = 0,
        fn call(context: ?*anyopaque, _: scheme.storage.Request, output: []u8) scheme.storage.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (!self.model.vm.running) return error.StorageFailed;
            self.observed = self.model.revision;
            @memcpy(output[0..2], "#t");
            return output[0..2];
        }
    };
    var model: Model = undefined;
    model.initInPlace();
    var provider = Provider{ .model = &model };
    model.storage_client.provider = .{ .context = &provider, .call = Provider.call };
    model.evaluate("(sql/check)", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expect(model.revision > provider.observed);
}

test "storage wait preserves the delayed ESC that opens a queued Scheme command" {
    var model: Model = undefined;
    model.initInPlace();
    model.vm.running = true;
    model.feedSerial(0x1b, 1_000_000);
    for ("(+ 1 2)\r") |byte| model.feedSerial(byte, 1_100_000);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqualStrings("3", model.reply[0..model.reply_length]);
    try std.testing.expectEqualStrings("", model.doc.slice());
}

fn tapSoftKey(model: *Model, label: u8) void {
    var rects: [soft_keyboard.max_keys]soft_keyboard.KeyRect = undefined;
    for (soft_keyboard.layout(&rects)) |rect| {
        if (rect.label == label) {
            model.touch(rect.x + rect.w / 2, rect.y + rect.h / 2);
            return;
        }
    }
    unreachable;
}

test "soft keyboard types, edits and runs a minibuffer command without a physical keyboard" {
    var model: Model = undefined;
    model.initInPlace();
    try std.testing.expect(model.softKeyboardVisible());
    tapSoftKey(&model, 'h');
    tapSoftKey(&model, 'i');
    try std.testing.expectEqualStrings("hi", model.doc.slice());
    tapSoftKey(&model, soft_keyboard.label_backspace);
    try std.testing.expectEqualStrings("h", model.doc.slice());
    tapSoftKey(&model, soft_keyboard.label_enter);
    try std.testing.expectEqualStrings("h\n", model.doc.slice());
    // Escape from the keyboard opens the minibuffer; typing there is a
    // command context, so the keyboard stays available.
    tapSoftKey(&model, soft_keyboard.label_escape);
    try std.testing.expectEqual(Mode.command, model.mode);
    try std.testing.expect(model.softKeyboardVisible());
    tapSoftKey(&model, 'h');
    tapSoftKey(&model, 'e');
    tapSoftKey(&model, 'l');
    tapSoftKey(&model, 'p');
    tapSoftKey(&model, soft_keyboard.label_enter);
    try std.testing.expectEqual(Mode.help, model.mode);
}

test "a physical keyboard hides the soft keyboard and touches fall through" {
    var model: Model = undefined;
    model.initInPlace();
    model.setPhysicalKeyboard(true);
    try std.testing.expect(!model.softKeyboardVisible());
    // With no keyboard on screen, tapping the document body types nothing and
    // stays in the editor; tapping the status-bar Home slot returns home.
    tapSoftKey(&model, 'x');
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);
    model.touchDown(50, soft_keyboard.space_height - 20);
    model.touch(50, soft_keyboard.space_height - 20);
    try std.testing.expectEqual(navigation.Screen.home, model.nav.screen);

    var detached: Model = undefined;
    detached.initInPlace();
    detached.setPhysicalKeyboard(true);
    detached.setPhysicalKeyboard(false);
    try std.testing.expect(detached.softKeyboardVisible());
    tapSoftKey(&detached, 'x');
    try std.testing.expectEqualStrings("x", detached.doc.slice());
}

test "dismissing the soft keyboard lasts only for the current input context" {
    var model: Model = undefined;
    model.initInPlace();
    tapSoftKey(&model, soft_keyboard.label_dismiss);
    try std.testing.expect(!model.softKeyboardVisible());
    // Moving to the minibuffer is a new context: the keyboard returns.
    model.handle(.escape);
    try std.testing.expectEqual(Mode.command, model.mode);
    try std.testing.expect(model.softKeyboardVisible());
}

test "bottom-edge flicks summon and dismiss the soft keyboard" {
    var model: Model = undefined;
    model.initInPlace();
    // Dismiss, then flick up from the bottom edge: the keyboard returns
    // without waiting for a context change.
    tapSoftKey(&model, soft_keyboard.label_dismiss);
    try std.testing.expect(!model.softKeyboardVisible());
    model.touchDown(640, soft_keyboard.space_height - 4);
    model.touch(640, soft_keyboard.space_height - 160);
    try std.testing.expect(model.softKeyboardVisible());
    // A flick down across the keyboard dismisses it again.
    model.touchDown(640, soft_keyboard.top + 30);
    model.touch(640, soft_keyboard.top + 190);
    try std.testing.expect(!model.softKeyboardVisible());
    try std.testing.expectEqualStrings("", model.doc.slice());
    // A short drag is not a gesture: the tap underneath still applies.
    model.touchDown(640, soft_keyboard.space_height - 4);
    model.touch(640, soft_keyboard.space_height - 30);
    try std.testing.expect(!model.softKeyboardVisible());
}

var test_mock_card = card.MockStore{};
fn testCardReadInputSupport() card.Error!i32 {
    test_mock_card.set("日本 太郎", "東京都千代田区霞が関1-1", "19850101", "1");
    return 1;
}
fn testCardInfoLookup(card_handle: i32) card.Error!card.Info {
    if (card_handle != 1 or !test_mock_card.active) return error.InvalidCardHandle;
    return .{
        .state = .ready,
        .name = test_mock_card.name_buf[0..test_mock_card.name_len],
        .address = test_mock_card.addr_buf[0..test_mock_card.addr_len],
        .birth = test_mock_card.birth_buf[0..test_mock_card.birth_len],
        .gender = test_mock_card.gender_buf[0..test_mock_card.gender_len],
        .photo_width = test_mock_card.photo_width,
        .photo_height = test_mock_card.photo_height,
        .photo_bytes = test_mock_card.photo_bytes,
    };
}
fn testCardDismissSession(card_handle: i32) card.Error!void {
    if (card_handle != 1) return error.InvalidCardHandle;
    test_mock_card.dismiss();
}
fn testCardReadPhotoSession(card_handle: i32, offset: u32, output: []u8) card.Error!void {
    _ = card_handle;
    _ = offset;
    _ = output;
}

const test_card_provider = card.Provider{
    .read_input_support = testCardReadInputSupport,
    .info = testCardInfoLookup,
    .dismiss = testCardDismissSession,
    .read_photo = testCardReadPhotoSession,
};

test "scheme can read card, inspect info, show declarative card view, and insert into document" {
    var model: Model = undefined;
    model.initInPlace();
    model.card = .{ .provider = &test_card_provider };

    // 1. (card/read!) -> handle=1
    model.evaluate("(define h (card/read!))", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);

    // 2. (card/info h) -> association list
    model.evaluate("(card/info h)", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);

    // 3. (view/card! h) -> card_view screen
    model.evaluate("(view/card! h)", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqual(navigation.Screen.card_view, model.nav.screen);
    try std.testing.expect(model.nav.card.valid);
    try std.testing.expectEqualStrings("日本 太郎", model.nav.card.nameSlice());
    try std.testing.expectEqualStrings("東京都千代田区霞が関1-1", model.nav.card.addressSlice());

    // 4. Press Enter in card_view -> formatted string inserted into document and return to document
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);
    try std.testing.expectEqualStrings("氏名: 日本 太郎\n住所: 東京都千代田区霞が関1-1\n生年月日: 19850101\n", model.doc.slice());

    // 5. (card/dismiss! h) -> clears mock store
    model.evaluate("(card/dismiss! h)", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expect(!test_mock_card.active);
}

test "soft keyboard enters shifted text, symbols and moves the caret" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .document;
    tapSoftKey(&model, soft_keyboard.label_shift);
    tapSoftKey(&model, 'q');
    try std.testing.expectEqualStrings("Q", model.doc.slice());
    tapSoftKey(&model, soft_keyboard.label_symbols);
    // Hit a symbol key using the same active layout used by the renderer.
    var keys: [soft_keyboard.max_keys]soft_keyboard.KeyRect = undefined;
    for (soft_keyboard.layoutState(&keys, model.soft_keyboard_state)) |key| {
        if (key.label == '(') {
            model.touch(key.x + key.w / 2, key.y + key.h / 2);
            break;
        }
    }
    try std.testing.expectEqualStrings("Q(", model.doc.slice());
    tapSoftKey(&model, soft_keyboard.label_left);
    tapSoftKey(&model, soft_keyboard.label_backspace);
    try std.testing.expectEqualStrings("(", model.doc.slice());
}

test "soft keyboard ignores a drag across different keys" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .document;
    model.touchDown(10, soft_keyboard.top + 10);
    model.touch(150, soft_keyboard.top + 10);
    try std.testing.expectEqualStrings("", model.doc.slice());
    model.touchDown(10, soft_keyboard.top + 10);
    model.touch(10, soft_keyboard.top + 10);
    try std.testing.expectEqualStrings("q", model.doc.slice());
}

test "portrait keyboard touches type and dismiss in document mode" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .document;
    model.portrait_touch = true;
    var keys: [soft_keyboard.max_keys]soft_keyboard.KeyRect = undefined;
    for (soft_keyboard.layoutIn(&keys, model.soft_keyboard_state, .portrait)) |key| {
        if (key.label == 'q') {
            model.touchDown(key.x + key.w / 2, key.y + key.h / 2);
            model.touch(key.x + key.w / 2, key.y + key.h / 2);
            break;
        }
    }
    try std.testing.expectEqualStrings("q", model.doc.slice());
    const g = soft_keyboard.geometry(.portrait);
    model.touchDown(g.width / 2, g.top() + 10);
    model.touch(g.width / 2, g.top() + 110);
    try std.testing.expect(!model.softKeyboardVisible());
    model.touchDown(g.width / 2, g.height - 4);
    model.touch(g.width / 2, g.height - 110);
    try std.testing.expect(model.softKeyboardVisible());
}

test "portrait home touch opens document and preserves portrait key input" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.home();
    model.portrait_touch = true;
    model.touchDown(navigation.State.portrait_home_x + 10, navigation.State.portrait_home_top + 10);
    model.touch(navigation.State.portrait_home_x + 10, navigation.State.portrait_home_top + 10);
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);
    const g = soft_keyboard.geometry(.portrait);
    model.touchDown(10, g.top() + 10);
    model.touch(10, g.top() + 10);
    try std.testing.expectEqualStrings("q", model.doc.slice());
}

test "portrait exercise routes soft keys to lesson code and keeps toolbar reachable" {
    var model: Model = undefined;
    model.initInPlace();
    const lesson = try std.testing.allocator.create(LearningSession);
    defer std.testing.allocator.destroy(lesson);
    lesson.initInPlace();
    lesson.active_slot = 0;
    lesson.slots[0].used = true;
    lesson.slots[0].code.revision = 1;
    lesson.slots[0].code.next_group_id = 1;
    lesson.slots[0].notes.revision = 1;
    lesson.slots[0].notes.next_group_id = 1;
    model.learning = lesson;
    model.nav.screen = .exercise;
    model.portrait_touch = true;
    try std.testing.expect(model.softKeyboardVisible());
    const g = soft_keyboard.geometry(.portrait);
    model.touchDown(10, g.top() + 10);
    model.touch(10, g.top() + 10);
    try std.testing.expectEqualStrings("q", lesson.slots[0].code.slice());
    // The portrait toolbar sits immediately above the keyboard; Notes switches
    // the active input context without touching or running code.
    model.touchDown(650, 910);
    model.touch(650, 910);
    try std.testing.expect(lesson.editing_notes);
    model.touchDown(10, g.top() + 10);
    model.touch(10, g.top() + 10);
    try std.testing.expectEqualStrings("q", lesson.slots[0].notes.slice());
    try std.testing.expectEqualStrings("q", lesson.slots[0].code.slice());
}

test "a drag out and back cannot type but a bottom-edge flick still works" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .document;
    model.portrait_touch = true;
    const g = soft_keyboard.geometry(.portrait);
    model.touchDown(10, g.top() + 10);
    model.touchMove(200, g.top() + 10);
    model.touchMove(10, g.top() + 10);
    model.touch(10, g.top() + 10);
    try std.testing.expectEqualStrings("", model.doc.slice());
    model.touchDown(360, g.top() + 10);
    model.touchMove(360, g.top() + 110);
    model.touch(360, g.top() + 110);
    try std.testing.expect(!model.softKeyboardVisible());
}

const ImeMock = struct {
    learned: bool = false,
    fn query(_: *anyopaque, kind: ime_omni.PrefixKind, _: u8, key: []const u8, out: *ime_omni.CandidateList) void {
        if (kind == .kanji and std.mem.eql(u8, key, "かんじ")) _ = out.append("漢字", "");
    }
    fn learn(ctx: *anyopaque, _: []const u8, _: []const u8) void {
        const self: *ImeMock = @ptrCast(@alignCast(ctx));
        self.learned = true;
    }
};

fn typeKeys(model: *Model, keys: []const u8) void {
    for (keys) |byte| model.handle(.{ .text = byte });
}

fn runMinibuffer(model: *Model, command_text: []const u8) void {
    model.handle(.escape);
    typeKeys(model, command_text);
    model.handle(.enter);
}

test "IME defaults to direct ASCII and the ime command toggles SKK kana input" {
    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    try std.testing.expectEqual(ime_omni.InputMode.direct, model.ime.mode);
    typeKeys(&model, "abc");
    try std.testing.expectEqualStrings("abc", model.doc.slice());
    runMinibuffer(&model, "ime");
    try std.testing.expectEqual(ime_omni.InputMode.hiragana, model.ime.mode);
    try std.testing.expectEqual(Mode.edit, model.mode);
    typeKeys(&model, "kanji");
    try std.testing.expectEqualStrings("abcかんじ", model.doc.slice());
    // SKK's own `l` returns to direct input without the minibuffer.
    typeKeys(&model, "l");
    try std.testing.expectEqual(ime_omni.InputMode.direct, model.ime.mode);
    typeKeys(&model, "z");
    try std.testing.expectEqualStrings("abcかんじz", model.doc.slice());
}

test "ordinary IME composes lowercase, converts, cycles and commits" {
    var model: Model = undefined;
    model.initInPlace();
    runMinibuffer(&model, "ime");
    typeKeys(&model, "kanji");
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqualStrings("かんじ", model.doc.preedit.slice());
    typeKeys(&model, " ");
    try std.testing.expectEqualStrings("漢字", model.doc.preedit.slice());
    typeKeys(&model, " ");
    try std.testing.expectEqualStrings("幹事", model.doc.preedit.slice());
    model.handle(.up);
    model.handle(.enter);
    try std.testing.expectEqualStrings("漢字", model.doc.slice());
    typeKeys(&model, "iku ");
    var tries: usize = 0;
    while (!std.mem.eql(u8, model.doc.preedit.slice(), "行く") and tries < 32) : (tries += 1) typeKeys(&model, " ");
    try std.testing.expectEqualStrings("行く", model.doc.preedit.slice());
    model.handle(.enter);
    try std.testing.expectEqualStrings("漢字行く", model.doc.slice());
}

test "ordinary IME converts a sentence and cancels safely" {
    var model: Model = undefined;
    model.initInPlace();
    runMinibuffer(&model, "ime");
    typeKeys(&model, "kyouhaiitenkidesune ");
    try std.testing.expectEqualStrings("今日はいい天気ですね", model.doc.preedit.slice());
    try std.testing.expect(model.standard_input.engine.segment_count >= 2);
    model.handle(.right);
    try std.testing.expectEqual(@as(u8, 1), model.standard_input.focus);
    model.handle(.escape);
    try std.testing.expectEqualStrings("きょうはいいてんきですね", model.doc.preedit.slice());
    model.handle(.escape);
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqualStrings("", model.doc.preedit.slice());
    typeKeys(&model, "nk");
    model.handle(.enter);
    try std.testing.expectEqualStrings("んk", model.doc.slice());
}

test "SKK conversion runs through the workspace provider and learns the commit" {
    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    var mock = ImeMock{};
    model.ime_provider = .{ .ctx = &mock, .queryFn = ImeMock.query, .learnFn = ImeMock.learn };
    runMinibuffer(&model, "ime");
    typeKeys(&model, "Kanji"); // Uppercase starts the ▽ reading.
    try std.testing.expectEqual(ime_omni.OmniPhase.reading, model.ime.phase);
    try std.testing.expectEqualStrings("", model.doc.slice());
    typeKeys(&model, " ");
    try std.testing.expectEqual(ime_omni.OmniPhase.selecting, model.ime.phase);
    model.handle(.enter); // Commits the selected candidate, not a newline.
    try std.testing.expectEqualStrings("漢字", model.doc.slice());
    try std.testing.expectEqual(ime_omni.OmniPhase.idle, model.ime.phase);
    try std.testing.expect(mock.learned);
}

test "built-in dictionary converts and cycles candidates in the workspace" {
    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    runMinibuffer(&model, "ime");
    typeKeys(&model, "Kanji ");
    try std.testing.expectEqualStrings("▼漢字", model.doc.preedit.slice());
    typeKeys(&model, " ");
    try std.testing.expectEqualStrings("▼幹事", model.doc.preedit.slice());
    typeKeys(&model, "x");
    model.handle(.enter);
    try std.testing.expectEqualStrings("漢字", model.doc.slice());
    typeKeys(&model, "IKu");
    try std.testing.expectEqualStrings("▼行く", model.doc.preedit.slice());
    model.handle(.enter);
    try std.testing.expectEqualStrings("漢字行く", model.doc.slice());
}

test "Escape cancels a composition instead of opening the minibuffer" {
    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    runMinibuffer(&model, "ime");
    typeKeys(&model, "Ka");
    try std.testing.expectEqual(ime_omni.OmniPhase.reading, model.ime.phase);
    model.handle(.escape);
    try std.testing.expectEqual(Mode.edit, model.mode);
    try std.testing.expectEqual(ime_omni.OmniPhase.idle, model.ime.phase);
    try std.testing.expectEqualStrings("", model.doc.slice());
    // With nothing composing, Escape opens the minibuffer as before.
    model.handle(.escape);
    try std.testing.expectEqual(Mode.command, model.mode);
}

test "SKK conversion powered by NfstDict seamlessly converts and commits" {
    const dict = @import("dict.zig");
    const nfst_bytes = @embedFile("fixtures/mini_nfst.bin");
    const nfst = try dict.NfstDict.init(nfst_bytes);

    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    model.ime_provider = nfst.omniProvider();

    runMinibuffer(&model, "ime");
    typeKeys(&model, "IKu"); // SKK okuri-ari: reading "い", okuri "く" (key "いk") -> auto-triggers conversion to "▼行く"
    try std.testing.expectEqual(ime_omni.OmniPhase.selecting, model.ime.phase);
    try std.testing.expectEqualStrings("▼行く", model.doc.preedit.slice());

    model.handle(.enter); // Commits "行く"
    try std.testing.expectEqual(ime_omni.OmniPhase.idle, model.ime.phase);
    try std.testing.expectEqualStrings("行く", model.doc.slice());
}

test "soft keyboard drives SKK composition and commits a candidate" {
    var model: Model = undefined;
    model.initInPlace();
    model.skk_input = true;
    model.nav.screen = .document;
    var mock = ImeMock{};
    model.ime_provider = .{ .ctx = &mock, .queryFn = ImeMock.query, .learnFn = ImeMock.learn };
    runMinibuffer(&model, "ime");
    tapSoftKey(&model, soft_keyboard.label_shift);
    for ("kanji") |key| tapSoftKey(&model, key);
    try std.testing.expectEqual(ime_omni.OmniPhase.reading, model.ime.phase);
    tapSoftKey(&model, soft_keyboard.label_space);
    try std.testing.expectEqual(ime_omni.OmniPhase.selecting, model.ime.phase);
    tapSoftKey(&model, soft_keyboard.label_enter);
    try std.testing.expectEqualStrings("漢字", model.doc.slice());
    try std.testing.expect(mock.learned);
}

test "keyboard orientation switch waits for release and preserves the reading location" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .reading;
    model.nav.offset = 123;
    model.nav.end = 456;
    model.nav.previous_count = 1;
    model.portrait_touch = true;
    model.touchDown(100, 100);
    try std.testing.expect(!model.applyKeyboardPresence(true));
    try std.testing.expect(model.portrait_touch);
    model.touchCancel();
    const rev = model.revision;
    try std.testing.expect(model.applyKeyboardPresence(true));
    try std.testing.expect(!model.portrait_touch and model.physical_keyboard);
    try std.testing.expectEqual(@as(u32, 123), model.nav.offset);
    try std.testing.expectEqual(@as(u32, 0), model.nav.end);
    try std.testing.expectEqual(@as(u16, 0), model.nav.previous_count);
    try std.testing.expect(model.revision != rev);
    try std.testing.expect(model.applyKeyboardPresence(false));
    try std.testing.expect(model.portrait_touch and !model.physical_keyboard);
}

test "running evaluator defers editing and cancel until replay" {
    var model: Model = undefined;
    model.initInPlace();
    model.vm.running = true;
    model.handle(.{ .text = 'x' });
    model.handle(.cancel);
    try std.testing.expect(model.vm.running);
    try std.testing.expectEqualStrings("", model.doc.slice());
    try std.testing.expectEqual(@as(u8, 2), model.deferred_count);
    model.replayInput();
    try std.testing.expectEqual(@as(u8, 2), model.deferred_count);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqual(@as(u8, 0), model.deferred_count);
    try std.testing.expectEqualStrings("x", model.doc.slice());
}

// Ticketed dispatcher for a scratch evaluation. The authority must outlive
// all queued tickets issued from it.
const ScratchDispatchAuthority = struct {
    serial: u64 = 0,
    fn issue(self: *@This()) linksection(scheme.code_section) scheme.Error!u64 {
        if (self.serial == std.math.maxInt(u64)) return error.Overflow;
        self.serial += 1;
        return self.serial;
    }
};
const ScratchDispatch = struct {
    const Error = scheme.Error || error{StaleContinuation};
    const Ticket = struct { authority: *const ScratchDispatchAuthority, serial: u64 };
    const Begin = union(enum) { pending: Ticket, fallback };
    lease: scheme.SlicedContinuation = .{},
    authority: ?*const ScratchDispatchAuthority = null,
    model: ?*Model = null,
    current: u64 = 0,
    output: [128]u8 = @splat(0),

    fn start(self: *@This(), authority: *ScratchDispatchAuthority, model: *Model, source: []const u8) linksection(scheme.code_section) Error!Begin {
        if (self.current != 0 or model.vm.running) return error.Busy;
        const issued = try authority.issue();
        if (!try self.lease.begin(&model.vm, source)) {
            if (comptime @import("builtin").os.tag != .freestanding) model.evaluateOnStack(source, false);
            return .fallback;
        }
        self.current = issued;
        self.authority = authority;
        self.model = model;
        model.reply_length = 0;
        model.status = .scheme_running;
        model.changed();
        return .{ .pending = .{ .authority = authority, .serial = issued } };
    }
    fn authorized(self: *const @This(), ticket: Ticket) linksection(scheme.code_section) bool {
        return self.current != 0 and self.authority == ticket.authority and self.current == ticket.serial;
    }
    fn cancel(self: *@This(), ticket: Ticket) linksection(scheme.code_section) Error!void {
        if (!self.authorized(ticket)) return error.StaleContinuation;
        const model = self.model.?;
        self.lease.cancel();
        if (self.lease.cancel_pending) {
            model.status = .scheme_cancelling;
            model.changed();
            return;
        }
        self.current = 0;
        self.authority = null;
        self.model = null;
        model.reply_length = 0;
        model.status = .none;
        if (model.repl_awaiting_result) {
            model.repl_awaiting_result = false;
            model.replAppend(&repl_cancelled_msg);
        }
        model.changed();
    }
    fn poll(self: *@This(), ticket: Ticket, quantum: usize) linksection(scheme.code_section) Error!bool {
        if (!self.authorized(ticket)) return error.StaleContinuation;
        const model = self.model.?;
        const result = self.lease.poll(model, quantum, 64, &self.output) catch |err| {
            self.current = 0;
            self.authority = null;
            self.model = null;
            model.schemeError(err);
            model.changed();
            return err;
        };
        if (result == null and self.lease.lease.owner == null) {
            self.current = 0;
            self.authority = null;
            self.model = null;
            model.reply_length = 0;
            model.status = .none;
            if (model.repl_awaiting_result) {
                model.repl_awaiting_result = false;
                model.replAppend(&repl_cancelled_msg);
            }
            model.changed();
            return true;
        }
        if (result) |value| {
            @memcpy(model.reply[0..value.len], value);
            model.reply_length = value.len;
            model.status = .scheme_result;
            model.replFinish(false);
            model.changed();
            self.current = 0;
            self.authority = null;
            self.model = null;
            return true;
        }
        return false;
    }
    fn key(self: *@This(), model: *Model, value: input.Key) linksection(scheme.code_section) Error!void {
        if (self.current != 0 and self.model == model and value == .cancel) {
            return self.cancel(.{ .authority = self.authority.?, .serial = self.current });
        }
        model.handle(value);
    }
    fn serial(self: *@This(), model: *Model, byte: u8, now: u64) linksection(scheme.code_section) Error!void {
        if (self.current != 0 and self.model == model and byte == 3) {
            return self.cancel(.{ .authority = self.authority.?, .serial = self.current });
        }
        model.feedSerial(byte, now);
    }
    fn hid(self: *@This(), model: *Model, modifiers: u8, usage: u8) linksection(scheme.code_section) Error!void {
        if (model.hid.feed(modifiers, usage)) |value| try self.key(model, value);
    }
};

test "scratch continuation dispatcher prioritizes cancel without weakening synchronous deferral" {
    var model: Model = undefined;
    model.initInPlace();
    var authority = ScratchDispatchAuthority{};
    var dispatch = ScratchDispatch{};
    model.evaluateOnStack("(define (count n) (if (= n 0) 0 (+ 1 (count (- n 1)))))", false);
    try std.testing.expectEqual(Status.scheme_result, model.status);
    const first = (try dispatch.start(&authority, &model, "(count 60)")).pending;
    try std.testing.expect(!try dispatch.poll(first, 7));
    try dispatch.key(&model, .{ .text = 'x' });
    try std.testing.expectEqual(@as(u8, 1), model.deferred_count);
    try std.testing.expectEqualStrings("", model.doc.slice());
    try dispatch.serial(&model, 3, 1000);
    try std.testing.expect(!model.vm.running and dispatch.current == 0);
    try std.testing.expectError(error.StaleContinuation, dispatch.poll(first, 7));
    model.replayInput();
    try std.testing.expectEqualStrings("x", model.doc.slice());
    const second = (try dispatch.start(&authority, &model, "(count 60)")).pending;
    try std.testing.expectError(error.StaleContinuation, dispatch.cancel(first));
    try std.testing.expect(!try dispatch.poll(second, 7));
    try dispatch.hid(&model, 1, 6); // Ctrl-C
    try std.testing.expect(!model.vm.running and dispatch.current == 0);
    const third = (try dispatch.start(&authority, &model, "(count 5)")).pending;
    while (!try dispatch.poll(third, 7)) {}
    try std.testing.expectEqual(Status.scheme_result, model.status);
    try std.testing.expectEqualStrings("5", model.reply[0..model.reply_length]);
    try std.testing.expectError(error.StaleContinuation, dispatch.poll(second, 7));
    try std.testing.expectEqualStrings("5", model.reply[0..model.reply_length]);
    const failing = (try dispatch.start(&authority, &model, "(car 5)")).pending;
    try std.testing.expectError(error.Type, dispatch.poll(failing, 100));
    try std.testing.expectEqual(Status.scheme_error, model.status);
    try std.testing.expectEqualStrings(scheme.message(error.Type), model.reply[0..model.reply_length]);
    try std.testing.expectError(error.StaleContinuation, dispatch.poll(failing, 7));
    try std.testing.expectEqualStrings(scheme.message(error.Type), model.reply[0..model.reply_length]);
    model.evaluateOnStack("(define marker 0)", false);
    try std.testing.expect((try dispatch.start(&authority, &model, "(begin (set! marker (+ marker 1)) marker)")) == .fallback);
    try std.testing.expectEqualStrings("1", model.reply[0..model.reply_length]);
    model.evaluateOnStack("marker", false);
    try std.testing.expectEqualStrings("1", model.reply[0..model.reply_length]);
    // Existing synchronous waits keep their deferral policy, including Ctrl-C.
    model.vm.running = true;
    try dispatch.serial(&model, 3, 2000);
    try dispatch.hid(&model, 1, 6);
    try std.testing.expect(model.vm.running);
    try std.testing.expectEqual(@as(u16, 1), model.deferred_serial_count);
    try std.testing.expectEqual(@as(u8, 1), model.deferred_count);
    model.vm.running = false;
    model.replayInput();
    try std.testing.expectEqual(@as(u16, 0), model.deferred_serial_count);
    try std.testing.expectEqual(@as(u8, 0), model.deferred_count);
    std.debug.print("SCRATCH_DISPATCH serial=cancel hid=cancel synchronous=deferred stale=reject\n", .{});
}

test "sliced scratch cancellation drains before releasing ticket" {
    var model: Model = undefined;
    model.initInPlace();
    var authority = ScratchDispatchAuthority{};
    var dispatch = ScratchDispatch{};
    var input_buf: [256]u8 = undefined;
    var f = std.Io.Writer.fixed(&input_buf);
    try f.writeAll("(define retained '( ");
    for (0..50) |_| try f.writeAll("0 ");
    try f.writeAll("))");
    model.evaluateOnStack(f.buffered(), false);
    for (0..6) |_| model.evaluateOnStack("(set! retained (append retained retained))", false);
    model.evaluateOnStack("(define (churn n acc) (if (= n 0) acc (churn (- n 1) (cons n acc)))) (define (nth xs n) (if (= n 0) (car xs) (nth (cdr xs) (- n 1))))", false);
    const ticket = (try dispatch.start(&authority, &model, "(nth (churn 180 '()) 20)")).pending;
    var polls: usize = 0;
    while (dispatch.lease.cursor == null and polls < 10000) : (polls += 1) _ = try dispatch.poll(ticket, 16);
    try std.testing.expect(dispatch.lease.cursor != null);
    try std.testing.expectEqualStrings("Running Scheme (Ctrl-C to cancel)", model.statusText());
    _ = try dispatch.poll(ticket, 16); // Collector is now partially progressed.
    model.resetScheme();
    try std.testing.expect(model.vm.running and dispatch.lease.cursor != null);
    try std.testing.expectEqualStrings(scheme.message(error.Busy), model.reply[0..model.reply_length]);
    try dispatch.key(&model, .{ .text = 'x' });
    try dispatch.serial(&model, 3, 1000);
    try std.testing.expect(dispatch.current != 0 and model.vm.running and dispatch.lease.cancel_pending);
    try std.testing.expectEqualStrings("Cancelling Scheme...", model.statusText());
    try std.testing.expectError(error.Busy, dispatch.start(&authority, &model, "42"));
    while (dispatch.current != 0 and polls < 20000) : (polls += 1) _ = try dispatch.poll(ticket, 16);
    try std.testing.expect(dispatch.current == 0 and !model.vm.running);
    try std.testing.expectError(error.StaleContinuation, dispatch.poll(ticket, 16));
    model.replayInput();
    try std.testing.expectEqualStrings("x", model.doc.slice());
    model.evaluateOnStack("(length retained)", false);
    try std.testing.expectEqualStrings("3200", model.reply[0..model.reply_length]);
    model.evaluateOnStack("(+ 20 22)", false);
    try std.testing.expectEqualStrings("42", model.reply[0..model.reply_length]);
    const normal = (try dispatch.start(&authority, &model, "(nth (churn 180 '()) 20)")).pending;
    polls = 0;
    while (dispatch.current != 0 and polls < 20000) : (polls += 1) _ = try dispatch.poll(normal, 16);
    try std.testing.expect(dispatch.current == 0);
    try std.testing.expectEqualStrings("21", model.reply[0..model.reply_length]);
    std.debug.print("SLICED_SCRATCH polls={d} replay=x retained=3200 recovery=42\n", .{polls});
}

test "file manager UI lists, saves, loads with ruby, creates new, confirms delete, and handles errors" {
    const MemStore = struct {
        const Slot = struct { used: bool = false, name: [47]u8 = @splat(0), name_len: usize = 0, data: [512]u8 = @splat(0), data_len: usize = 0 };
        slots: [16]Slot = @splat(.{}),
        active_slot: usize = 0,
        active_handle: u32 = 0,
        unavailable: bool = false,
        fn find(self: *@This(), name: []const u8) ?usize {
            for (&self.slots, 0..) |*s, i| {
                if (s.used and std.mem.eql(u8, s.name[0..s.name_len], name)) return i;
            }
            return null;
        }
        fn call(ctx: ?*anyopaque, request: scheme.storage.Request, output: []u8) scheme.storage.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.unavailable) return error.StorageUnavailable;
            switch (request.operation) {
                .begin, .sync, .rollback => return output[0..0],
                .close => {
                    self.active_handle = 0;
                    return output[0..0];
                },
                .list => {
                    var pos: usize = 0;
                    output[pos] = '(';
                    pos += 1;
                    var count: usize = 0;
                    for (&self.slots) |*s| {
                        if (!s.used) continue;
                        if (count > 0) {
                            output[pos] = ' ';
                            pos += 1;
                        }
                        output[pos] = '"';
                        pos += 1;
                        @memcpy(output[pos..][0..s.name_len], s.name[0..s.name_len]);
                        pos += s.name_len;
                        output[pos] = '"';
                        pos += 1;
                        count += 1;
                    }
                    output[pos] = ')';
                    pos += 1;
                    return output[0..pos];
                },
                .open => {
                    var idx = self.find(request.text);
                    if (idx == null) {
                        if (request.offset == 0) return error.StorageNotFound;
                        for (&self.slots, 0..) |*s, i| {
                            if (!s.used) {
                                s.* = .{ .used = true, .name_len = request.text.len };
                                @memcpy(s.name[0..request.text.len], request.text);
                                idx = i;
                                break;
                            }
                        }
                    }
                    const found = idx orelse return error.StorageFull;
                    self.active_slot = found;
                    self.active_handle = 10 + @as(u32, @intCast(found));
                    return std.fmt.bufPrint(output, "{d}", .{self.active_handle}) catch return error.StorageFailed;
                },
                .resize => {
                    self.slots[self.active_slot].data_len = request.offset;
                    return output[0..0];
                },
                .write => {
                    const s = &self.slots[self.active_slot];
                    @memcpy(s.data[request.offset..][0..request.text.len], request.text);
                    s.data_len = @max(s.data_len, request.offset + request.text.len);
                    return output[0..0];
                },
                .stat => {
                    const s = &self.slots[self.active_slot];
                    return std.fmt.bufPrint(output, "{d}", .{s.data_len}) catch return error.StorageFailed;
                },
                .read => {
                    const s = &self.slots[self.active_slot];
                    const end = @min(s.data_len, request.offset + request.count);
                    var pos: usize = 0;
                    output[pos] = '(';
                    pos += 1;
                    var i: usize = request.offset;
                    while (i < end) : (i += 1) {
                        if (i > request.offset) {
                            output[pos] = ' ';
                            pos += 1;
                        }
                        const printed = std.fmt.bufPrint(output[pos..], "{d}", .{s.data[i]}) catch return error.StorageLimit;
                        pos += printed.len;
                    }
                    output[pos] = ')';
                    pos += 1;
                    return output[0..pos];
                },
                .remove => {
                    self.slots[self.active_slot] = .{};
                    self.active_handle = 0;
                    return output[0..0];
                },
                else => return error.StorageFailed,
            }
        }
    };

    var store = MemStore{};
    var model: Model = undefined;
    model.initInPlace();
    model.storage_client.provider = .{ .context = &store, .call = MemStore.call };

    // Insert Japanese text with ruby annotation and verify dirty state.
    model.insert("漢字");
    try model.doc.addRuby(0, 6, "かんじ");
    try std.testing.expect(model.nav.doc_dirty);

    // Minibuffer `files` opens file manager and lists (empty).
    model.handle(.escape);
    for ("files") |c| model.handle(.{ .text = c });
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.files, model.nav.screen);
    try std.testing.expectEqual(navigation.FileListState.ready, model.nav.file_list_state);
    try std.testing.expectEqual(@as(u8, 0), model.nav.file_count);

    // Save As validation rejects bad names and accepts valid name.
    model.handle(.{ .text = 'a' });
    try std.testing.expect(model.nav.file_input_active);
    model.handle(.{ .text = '/' });
    try std.testing.expect(model.nav.file_input_invalid);
    model.handle(.enter);
    try std.testing.expect(model.nav.file_input_active);
    for ("note.txt") |c| model.handle(.{ .text = c });
    model.handle(.enter);
    try std.testing.expect(!model.nav.file_input_active);
    try std.testing.expectEqual(navigation.FileNotice.saved, model.nav.file_notice);
    try std.testing.expectEqualStrings("note.txt", model.nav.docNameSlice());
    try std.testing.expect(!model.nav.doc_dirty);
    try std.testing.expectEqual(@as(u8, 1), model.nav.file_count);
    try std.testing.expectEqualStrings("note.txt", model.nav.files[0].slice());

    // Edit and save back to current filename via 's'.
    model.nav.screen = .document;
    model.insert("!");
    try std.testing.expect(model.nav.doc_dirty);
    model.handle(.escape);
    for ("save") |c| model.handle(.{ .text = c });
    model.handle(.enter);
    try std.testing.expect(!model.nav.doc_dirty);

    // New document clears buffer and filename.
    model.handle(.escape);
    for ("new") |c| model.handle(.{ .text = c });
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);
    try std.testing.expectEqual(@as(usize, 0), model.doc.slice().len);
    try std.testing.expectEqual(@as(u8, 0), model.nav.doc_name_len);

    // Enter files from home, open via touch double-tap (select then open) preserving ruby.
    model.nav.home();
    model.handle(.{ .text = 'f' });
    try std.testing.expectEqual(navigation.Screen.files, model.nav.screen);
    model.portrait_touch = false;
    model.touchNow(100, 270); // Row 0 already selected -> opens it.
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);
    try std.testing.expectEqualStrings("漢字!", model.doc.slice());
    try std.testing.expectEqual(@as(u32, 1), model.doc.ruby_count);
    try std.testing.expectEqualStrings("かんじ", model.doc.ruby_arena[model.doc.ruby_spans[0].ruby_start..model.doc.ruby_spans[0].ruby_end]);
    try std.testing.expectEqualStrings("note.txt", model.nav.docNameSlice());
    try std.testing.expect(!model.nav.doc_dirty);

    // Built-in books inside files screen: cannot be deleted, open via Enter / shortcut / touch.
    model.nav.home();
    model.handle(.{ .text = 'f' });
    model.handle(.down); // file_count=1 -> index 1 is built-in book 0
    model.handle(.{ .text = 'd' });
    try std.testing.expect(!model.nav.file_delete_confirm);
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.reading, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 0), model.nav.book);
    model.nav.home();
    model.handle(.{ .text = 'f' });
    model.handle(.{ .text = '2' });
    try std.testing.expectEqual(navigation.Screen.reading, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 1), model.nav.book);
    model.nav.home();
    model.handle(.{ .text = 'f' });
    model.portrait_touch = false;
    model.touchNow(navigation.State.files_books_landscape_x + 10, navigation.State.files_books_landscape_y + 10);
    try std.testing.expectEqual(navigation.Screen.reading, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 0), model.nav.book);
    model.nav.home();
    model.handle(.{ .text = 'f' });
    model.portrait_touch = true;
    model.touchNow(navigation.State.files_books_portrait_x + 10, navigation.State.files_books_portrait_y + navigation.State.files_books_portrait_pitch + 10);
    try std.testing.expectEqual(navigation.Screen.reading, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 1), model.nav.book);

    // 2-step delete: first D sets confirm, Escape cancels; D then D removes and clears doc_name.
    model.nav.home();
    model.handle(.{ .text = 'f' });
    model.nav.file_selected = 0;
    model.handle(.{ .text = 'd' });
    try std.testing.expect(model.nav.file_delete_confirm);
    model.handle(.escape);
    try std.testing.expect(!model.nav.file_delete_confirm);
    try std.testing.expectEqual(navigation.Screen.files, model.nav.screen);
    model.handle(.{ .text = 'd' });
    model.handle(.{ .text = 'd' });
    try std.testing.expectEqual(navigation.FileNotice.deleted, model.nav.file_notice);
    try std.testing.expectEqual(@as(u8, 0), model.nav.file_count);
    try std.testing.expectEqual(@as(u8, 0), model.nav.doc_name_len);

    // Action bar touch in portrait dispatches 'n' (new).
    model.portrait_touch = true;
    model.touchNow(500, 180); // Slot 3 of 5 = 'n'
    try std.testing.expectEqual(navigation.Screen.document, model.nav.screen);

    // Unavailable storage surfaces clean error state.
    store.unavailable = true;
    model.nav.home();
    model.handle(.{ .text = 'f' });
    try std.testing.expectEqual(navigation.FileListState.unavailable, model.nav.file_list_state);
    try std.testing.expectEqual(navigation.FileNotice.unavailable, model.nav.file_notice);
}

test "one-action IME toggle, numbered candidate selection, touch caret, and status bar touch" {
    var model: Model = undefined;
    model.initInPlace();
    model.nav.screen = .document;
    model.portrait_touch = false;
    try std.testing.expectEqual(ime_omni.InputMode.direct, model.ime.mode);

    // HID Ctrl+Space / Ctrl+\ / JIS Kana toggle IME ON and OFF.
    model.feedHid(1, 0x2c); // Ctrl+Space
    try std.testing.expectEqual(ime_omni.InputMode.hiragana, model.ime.mode);
    typeKeys(&model, "kanji ");
    try std.testing.expect(model.standard_input.converting);
    try std.testing.expect(model.standard_input.engine.segments[0].cand_count >= 2);

    // Pressing '2' selects the 2nd candidate and commits single-segment conversion.
    model.handle(.{ .text = '2' });
    try std.testing.expect(!model.standard_input.active);
    try std.testing.expect(model.doc.slice().len > 0);

    // Toggling IME OFF commits any pending preedit instead of discarding it.
    typeKeys(&model, "ai");
    try std.testing.expect(model.standard_input.active);
    model.feedSerial(28, 0); // Ctrl+\
    try std.testing.expectEqual(ime_omni.InputMode.direct, model.ime.mode);
    try std.testing.expect(!model.standard_input.active);
    try std.testing.expect(std.mem.endsWith(u8, model.doc.slice(), "あい"));

    // Soft keyboard JP/EN key toggles IME ON (portrait mode without physical keyboard).
    model.portrait_touch = true;
    const g = soft_keyboard.geometry(.portrait);
    model.touchNow((g.width / 10) * 3 + 10, g.top() + 3 * g.row_height + 10);
    try std.testing.expectEqual(ime_omni.InputMode.hiragana, model.ime.mode);

    // Status bar 4-zone touch: slot 3 toggles IME, slot 1 opens files, slot 0 returns home.
    model.touch_map.valid = 1;
    model.touch_map.status_y = @intCast(g.top() - 40);
    model.touch_map.status_h = 40;
    model.touchNow(650, g.top() - 20); // Slot 3: IME toggle
    try std.testing.expectEqual(ime_omni.InputMode.direct, model.ime.mode);
    model.touchNow(250, g.top() - 20); // Slot 1: Files
    try std.testing.expectEqual(navigation.Screen.files, model.nav.screen);
    model.nav.screen = .document;
    model.touchNow(40, g.top() - 20); // Slot 0: Home
    try std.testing.expectEqual(navigation.Screen.home, model.nav.screen);

    // Touch caret placement in horizontal and vertical modes.
    model.nav.screen = .document;
    model.doc.clear();
    model.insert("ab\ncd");
    model.touch_map.axis = 0;
    model.touch_map.status_y = 600;
    model.touch_map.glyph_count = 4;
    model.touch_map.end_byte_offset = 5;
    model.touch_map.glyphs[0] = .{ .x = 16, .y = 16, .w = 20, .h = 32, .byte_offset = 0 }; // 'a'
    model.touch_map.glyphs[1] = .{ .x = 36, .y = 16, .w = 20, .h = 32, .byte_offset = 1 }; // 'b'
    model.touch_map.glyphs[2] = .{ .x = 16, .y = 56, .w = 20, .h = 32, .byte_offset = 3 }; // 'c'
    model.touch_map.glyphs[3] = .{ .x = 36, .y = 56, .w = 20, .h = 32, .byte_offset = 4 }; // 'd'
    model.touchNow(20, 65); // Left half of 'c' -> byte 3
    try std.testing.expectEqual(@as(u32, 3), model.doc.cursor);
    model.touchNow(50, 20); // Right half of 'b' -> byte 2
    try std.testing.expectEqual(@as(u32, 2), model.doc.cursor);
    model.touchNow(200, 200); // Past end -> end_byte_offset (5)
    try std.testing.expectEqual(@as(u32, 5), model.doc.cursor);

    // Vertical touch caret placement.
    model.touch_map.axis = 1;
    model.touch_map.glyph_count = 2;
    model.touch_map.glyphs[0] = .{ .x = 400, .y = 16, .w = 32, .h = 20, .byte_offset = 0 }; // 'a'
    model.touch_map.glyphs[1] = .{ .x = 400, .y = 36, .w = 32, .h = 20, .byte_offset = 1 }; // 'b'
    model.touchNow(410, 40); // Top half of 'b' -> byte 1
    try std.testing.expectEqual(@as(u32, 1), model.doc.cursor);
    model.touchNow(410, 52); // Bottom half of 'b' -> byte 2
    try std.testing.expectEqual(@as(u32, 2), model.doc.cursor);

    // Candidate popup touch selects candidate row.
    model.toggleIme();
    typeKeys(&model, "kanji ");
    model.touch_map.popup_x = 100;
    model.touch_map.popup_y = 100;
    model.touch_map.popup_w = 280;
    model.touch_map.popup_row_h = 28;
    model.touch_map.popup_count = 2;
    model.touchNow(150, 140); // Row 1 (2nd candidate)
    try std.testing.expect(!model.standard_input.active);
    try std.testing.expect(model.doc.slice().len > 5);
}

test "console REPL evaluates Scheme, navigates history, runs quick commands, and captures system snapshots" {
    const FakeStorage = struct {
        fn call(_: ?*anyopaque, request: scheme.storage.Request, output: []u8) scheme.storage.Error![]const u8 {
            const reply: []const u8 = switch (request.operation) {
                .list => "(\"note.txt\")",
                .space => "(4194304 3145728 2097152 16384)",
                .generation => "42",
                else => "#t",
            };
            @memcpy(output[0..reply.len], reply);
            return output[0..reply.len];
        }
    };
    var fake_ctx: u8 = 0;
    var model: Model = undefined;
    model.initInPlace();
    model.storage_client = .{ .provider = .{ .context = &fake_ctx, .call = FakeStorage.call } };
    model.insert("draft body");
    model.nav.home();

    // Open console from Home with 'c' and check soft keyboard context.
    model.handle(.{ .text = 'c' });
    try std.testing.expectEqual(navigation.Screen.console, model.nav.screen);
    try std.testing.expectEqual(@as(u8, 8), model.softKeyboardContext());
    try std.testing.expect(model.softKeyboardVisible());

    // Evaluate Scheme expression.
    for ("(+ 20 22)") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "> (+ 20 22)\n42\n") != null);

    // Define and read bare variable name (fallback from runCommand UnknownCommand).
    for ("(define ans 7)") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    for ("ans") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "> ans\n7\n") != null);

    // Registered storage command aliases.
    for ("ls") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "(\"note.txt\")\n") != null);
    for ("space") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "(4194304 3145728 2097152 16384)\n") != null);
    for ("gen") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "> gen\n42\n") != null);

    // Syntax error is prefixed with "! ".
    for ("(+ 1") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "\n! ") != null);

    // History Up/Down recalls prior lines in order.
    model.handle(.up);
    try std.testing.expectEqualStrings("(+ 1", model.repl_input[0..model.repl_input_len]);
    model.handle(.up);
    try std.testing.expectEqualStrings("gen", model.repl_input[0..model.repl_input_len]);
    model.handle(.down);
    try std.testing.expectEqualStrings("(+ 1", model.repl_input[0..model.repl_input_len]);
    model.handle(.down);
    try std.testing.expectEqual(@as(u16, 0), model.repl_input_len);

    // Built-in doc and wifi status commands.
    for ("doc") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "# doc: *scratch* (10 B) *\n") != null);
    model.setWifiStatus(.connected, 0xc0a8010a);
    model.setWifiDetails("HomeAP", true);
    model.setClock(true, 2026, 12, 30, 3, 45);
    for ("wifi") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "# wifi: connected HomeAP ip=192.168.1.10 jst=2026-12-30 12:45\n") != null);

    // System snapshot capture stays inside console without switching mode to .system.
    for ("mem") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expectEqual(Mode.edit, model.mode);
    try std.testing.expectEqual(navigation.Screen.console, model.nav.screen);
    try std.testing.expectEqual(system.Request.memory, model.takeSystemRequest());
    model.snapshot.write("SRAM free=49984\n");
    model.finishSystemCapture();
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "SRAM free=49984\n") != null);
    try std.testing.expectEqualStrings("draft body", model.doc.slice());

    // Landscape touch chips, scroll tap, and header buttons.
    model.setPhysicalKeyboard(true);
    model.portrait_touch = false;
    model.touchNow(40, 80); // Chip 0: help
    try std.testing.expect(std.mem.indexOf(u8, model.repl_log[0..model.repl_len], "# Scheme式:") != null);
    model.touchNow(500, 150); // Upper transcript: scroll up
    try std.testing.expectEqual(@as(u16, 3), model.nav.repl_scroll);
    model.touchNow(500, 500); // Lower transcript: scroll down
    try std.testing.expectEqual(@as(u16, 0), model.nav.repl_scroll);
    model.touchNow(1100, 28); // Clear button
    try std.testing.expectEqual(@as(u16, 0), model.repl_len);
    model.touchNow(1200, 28); // Home button
    try std.testing.expectEqual(navigation.Screen.home, model.nav.screen);

    // Open console from document minibuffer with "repl" and "console".
    model.nav.screen = .document;
    model.handle(.escape);
    for ("repl") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.console, model.nav.screen);
    model.handle(.escape);
    try std.testing.expectEqual(navigation.Screen.home, model.nav.screen);
    model.nav.screen = .document;
    model.handle(.escape);
    for ("console") |b| model.handle(.{ .text = b });
    model.handle(.enter);
    try std.testing.expectEqual(navigation.Screen.console, model.nav.screen);
}
