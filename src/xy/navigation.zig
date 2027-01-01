//! Small device navigation state. The editor document is never a book buffer.
const std = @import("std");
const config = @import("view_config");
pub const Key = union(enum) { text: u8, enter, backspace, left, right, up, down, escape, cancel, eof, clear, undo, ime_toggle };
pub const section = config.section;
const theme_key linksection(config.data_section) = "theme".*;
const dark_name linksection(config.data_section) = "dark".*;
const light_name linksection(config.data_section) = "light".*;
pub const Screen = enum(u8) { document, home, chapters, reading, settings, credits, examples, exercise, card_view, certification, ssh, wifi, files, console };
pub const FileListState = enum(u8) { idle, ready, unavailable, failed };
pub const FileNotice = enum(u8) { none, saved, loaded, deleted, created, unavailable, full, not_found, invalid_name, busy, failed };
pub const FileEntry = struct {
    name: [47]u8 = @splat(0),
    name_len: u8 = 0,
    pub inline fn slice(self: *const FileEntry) []const u8 {
        return self.name[0..self.name_len];
    }
};
pub const WifiStatus = enum(u8) { unavailable, disconnected, connecting, connected, failed };
pub const WifiScanState = enum(u8) { idle, scanning, ready, failed };
pub const WifiScanEntry = struct {
    ssid: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    rssi: i8 = -127,
    open: bool = false,
    pub fn slice(self: *const WifiScanEntry) []const u8 {
        return self.ssid[0..self.ssid_len];
    }
};
pub const CalendarTime = struct { year: u16, month: u8, day: u8, hour: u8, minute: u8 };
pub inline fn utcToJst(year: u16, month: u8, day: u8, hour: u8, minute: u8) CalendarTime {
    var y = year;
    var m = month;
    var d = day;
    var h: u16 = @as(u16, hour) + 9;
    if (h >= 24) {
        h -= 24;
        d += 1;
        const is_leap = (y % 4 == 0 and y % 100 != 0) or (y % 400 == 0);
        const dim: u8 = switch (m) {
            1, 3, 5, 7, 8, 10, 12 => 31,
            4, 6, 9, 11 => 30,
            2 => if (is_leap) 29 else 28,
            else => 31,
        };
        if (d > dim) {
            d = 1;
            m += 1;
            if (m > 12) {
                m = 1;
                y += 1;
            }
        }
    }
    return .{ .year = y, .month = m, .day = d, .hour = @intCast(h), .minute = minute };
}
pub const SshFailure = enum(u8) { none, host_key_mismatch, connection_failed };
pub const SshProgress = enum(u8) { none, preparing, connecting, closing };
pub const PageLocation = struct { chapter: u16 = 0, offset: u32 = 0 };

pub const CardViewData = struct {
    valid: bool = false,
    name: [64]u8 = @splat(0),
    name_len: u8 = 0,
    address: [128]u8 = @splat(0),
    address_len: u8 = 0,
    birth: [16]u8 = @splat(0),
    birth_len: u8 = 0,
    gender: [8]u8 = @splat(0),
    gender_len: u8 = 0,
    has_photo: bool = false,

    pub fn nameSlice(self: *const CardViewData) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn addressSlice(self: *const CardViewData) []const u8 {
        return self.address[0..self.address_len];
    }
    pub fn birthSlice(self: *const CardViewData) []const u8 {
        return self.birth[0..self.birth_len];
    }
    pub fn genderSlice(self: *const CardViewData) []const u8 {
        return self.gender[0..self.gender_len];
    }
    pub fn clear(self: *CardViewData) void {
        @memset(&self.name, 0);
        @memset(&self.address, 0);
        @memset(&self.birth, 0);
        @memset(&self.gender, 0);
        self.name_len = 0;
        self.address_len = 0;
        self.birth_len = 0;
        self.gender_len = 0;
        self.valid = false;
        self.has_photo = false;
    }
};

pub const State = struct {
    screen: Screen = .document,
    home_selection: u8 = 0,
    book: u8 = 0,
    chapter: u16 = 0,
    chapter_count: [4]u16 = .{ 3, 13, 3, 32 },
    selected_chapter: u16 = 0,
    offset: u32 = 0,
    end: u32 = 0,
    text_length: u32 = 0,
    previous: [256]PageLocation = @splat(.{}),
    previous_count: u16 = 0,
    return_screen: Screen = .home,
    error_code: u32 = 0,
    ssh_failure: SshFailure = .none,
    ssh_progress: SshProgress = .none,
    wifi_status: WifiStatus = .unavailable,
    wifi_ip: u32 = 0,
    wifi_apply_failed: bool = false,
    wifi_ssid: [32]u8 = @splat(0),
    wifi_ssid_len: u8 = 0,
    wifi_saved: bool = false,
    wifi_target_ssid: [32]u8 = @splat(0),
    wifi_target_ssid_len: u8 = 0,
    wifi_scan_state: WifiScanState = .idle,
    wifi_scan_count: u8 = 0,
    wifi_scan_selected: u8 = 0,
    wifi_scan_aps: [8]WifiScanEntry = @splat(.{}),
    rtc_valid: bool = false,
    rtc_year: u16 = 0,
    rtc_month: u8 = 0,
    rtc_day: u8 = 0,
    rtc_hour: u8 = 0,
    rtc_minute: u8 = 0,
    doc_name: [47]u8 = @splat(0),
    doc_name_len: u8 = 0,
    doc_dirty: bool = false,
    file_list_state: FileListState = .idle,
    file_notice: FileNotice = .none,
    files: [16]FileEntry = @splat(.{}),
    file_count: u8 = 0,
    file_selected: u8 = 0,
    file_delete_confirm: bool = false,
    file_input_active: bool = false,
    file_input_invalid: bool = false,
    file_input: [47]u8 = @splat(0),
    file_input_len: u8 = 0,
    repl_scroll: u16 = 0,
    repl_running: bool = false,
    can_try: bool = false,
    card: CardViewData = .{},

    pub inline fn docNameSlice(self: *const State) []const u8 {
        return self.doc_name[0..self.doc_name_len];
    }
    pub inline fn fileInputSlice(self: *const State) []const u8 {
        return self.file_input[0..self.file_input_len];
    }

    pub fn home(self: *State) linksection(section) void {
        self.screen = .home;
    }
    pub fn open(self: *State, book: u8) linksection(section) void {
        self.book = book;
        self.chapter = 0;
        self.selected_chapter = 0;
        self.offset = 0;
        self.end = 0;
        self.previous_count = 0;
        self.can_try = false;
        self.screen = .reading;
    }
    pub fn selectChapter(self: *State) linksection(section) void {
        self.chapter = self.selected_chapter;
        self.offset = 0;
        self.end = 0;
        self.previous_count = 0;
        self.screen = .reading;
    }
    pub fn next(self: *State) linksection(section) void {
        if (self.end <= self.offset or self.end > self.text_length) return;
        const next_chapter = self.end == self.text_length;
        if (next_chapter and self.chapter + 1 >= self.chapter_count[self.book]) return;
        if (self.previous_count == self.previous.len) {
            for (1..self.previous.len) |i| self.previous[i - 1] = self.previous[i];
            self.previous_count -= 1;
        }
        self.previous[self.previous_count] = .{ .chapter = self.chapter, .offset = self.offset };
        self.previous_count += 1;
        if (next_chapter) {
            self.chapter += 1;
            self.selected_chapter = self.chapter;
            self.offset = 0;
        } else self.offset = self.end;
        self.end = 0; // Another Next needs a completed page in the new location.
    }
    pub fn back(self: *State) linksection(section) void {
        if (self.previous_count > 0) {
            self.previous_count -= 1;
            const location = self.previous[self.previous_count];
            self.chapter = location.chapter;
            self.selected_chapter = location.chapter;
            self.offset = location.offset;
            self.end = 0;
        } else if (self.chapter > 0) {
            self.selected_chapter = self.chapter - 1;
            self.selectChapter();
        }
    }
    pub fn handle(self: *State, key: Key, view: *config.Config) linksection(section) void {
        self.error_code = 0;
        if (key == .escape or key == .cancel) {
            if (self.screen == .certification or self.screen == .wifi) self.screen = .settings else if (self.screen == .credits) self.screen = .reading else self.home();
            return;
        }
        switch (self.screen) {
            .examples, .exercise => {},
            .document => {},
            .home => switch (key) {
                .up, .left => self.home_selection -|= 1,
                .down, .right => self.home_selection = @min(2, self.home_selection + 1),
                .enter => self.activateHome(),
                .text => |byte| switch (byte) {
                    'n', 'N' => self.screen = .document,
                    'f', 'F' => self.screen = .files,
                    'c', 'C' => self.screen = .console,
                    '1'...'4' => self.open(byte - '1'),
                    's', 'S' => {
                        self.return_screen = .home;
                        self.screen = .settings;
                    },
                    'r', 'R' => self.screen = .reading,
                    't', 'T' => self.screen = .ssh,
                    else => {},
                },
                else => {},
            },
            .files => if (!self.file_input_active) switch (key) {
                .up, .left => self.file_selected -|= 1,
                .down, .right => {
                    const total = self.file_count + State.built_in_books;
                    if (total > 0 and self.file_selected + 1 < total) self.file_selected += 1;
                },
                .enter => {
                    if (self.file_selected >= self.file_count and self.file_selected < self.file_count + State.built_in_books) {
                        self.open(self.file_selected - self.file_count);
                    }
                },
                .text => |byte| switch (byte) {
                    '1'...'4' => self.open(byte - '1'),
                    else => {},
                },
                else => {},
            },
            .chapters => switch (key) {
                .up, .left => self.selected_chapter -|= 1,
                .down, .right => self.selected_chapter = @min(self.chapter_count[self.book] - 1, self.selected_chapter + 1),
                .enter => self.selectChapter(),
                else => {},
            },
            .reading => switch (key) {
                .right, .down, .enter => self.next(),
                .left, .up, .backspace => self.back(),
                .text => |byte| switch (byte) {
                    ' ', 'n' => self.next(),
                    'p' => self.back(),
                    'c' => {
                        self.selected_chapter = self.chapter;
                        self.screen = .chapters;
                    },
                    's' => {
                        self.return_screen = .reading;
                        self.screen = .settings;
                    },
                    'i' => self.screen = .credits,
                    'e' => if (self.can_try) {
                        self.screen = .examples;
                    },
                    'h' => self.home(),
                    else => {},
                },
                else => {},
            },
            .settings => switch (key) {
                .enter => self.screen = self.return_screen,
                .left => view.style.axis = 0,
                .right => view.style.axis = 1,
                .up => view.style.body_px = @min(64, view.style.body_px + 4),
                .down => view.style.body_px = @max(16, view.style.body_px -| 4),
                .text => |byte| switch (byte) {
                    'g', 'G' => self.screen = .certification,
                    'w', 'W' => self.screen = .wifi,
                    'v' => view.style.axis = 1 - view.style.axis,
                    'f' => view.style.style_id = 1 - view.style.style_id,
                    '[' => view.appearance.weight = @max(300, view.appearance.weight -| 50),
                    ']' => view.appearance.weight = @min(700, view.appearance.weight + 50),
                    't' => {
                        view.set(&theme_key, .{ .symbol = if (view.appearance.background == 0xfaf6ee) &dark_name else &light_name }) catch {
                            self.error_code = 1;
                        };
                    },
                    '+' => view.style.body_px = @min(64, view.style.body_px + 4),
                    '-' => view.style.body_px = @max(16, view.style.body_px -| 4),
                    else => {},
                },
                else => {},
            },
            .certification => if (key == .enter) {
                self.screen = .settings;
            },
            .credits => if (key == .enter) {
                self.screen = .reading;
            },
            .card_view => switch (key) {
                .escape, .cancel => self.screen = self.return_screen,
                .enter => self.screen = .document,
                else => {},
            },
            .ssh, .wifi, .console => {},
        }
        view.style.ruby_px = @max(8, view.style.body_px / 2);
    }
    fn activateHome(self: *State) linksection(section) void {
        switch (self.home_selection) {
            0 => self.screen = .document,
            1 => self.screen = .files,
            2 => {
                self.return_screen = .home;
                self.screen = .settings;
            },
            else => {},
        }
    }
    /// Number of built-in read-only books listed inside the Files screen.
    pub const built_in_books: u8 = 4;
    /// 3-card Home and unified Files book geometry shared with renderers.
    pub const portrait_home_x: u32 = 36;
    pub const portrait_home_width: u32 = 648;
    pub const portrait_home_top: u32 = 170;
    pub const portrait_home_pitch: u32 = 180;
    pub const portrait_home_card_height: u32 = 152;
    pub const landscape_home_x: u32 = 48;
    pub const landscape_home_width: u32 = 572;
    pub const landscape_home_top: u32 = 176;
    pub const landscape_home_pitch: u32 = 154;
    pub const landscape_home_card_height: u32 = 136;
    pub const landscape_home_right_x: u32 = 656;
    pub const landscape_home_right_width: u32 = 576;
    pub const landscape_home_doc_y: u32 = 176;
    pub const landscape_home_doc_height: u32 = 220;
    pub const landscape_home_read_y: u32 = 414;
    pub const landscape_home_read_height: u32 = 96;
    pub const landscape_home_status_y: u32 = 528;
    pub const landscape_home_status_height: u32 = 92;
    pub const files_books_landscape_x: u32 = 812;
    pub const files_books_landscape_y: u32 = 258;
    pub const files_books_landscape_width: u32 = 420;
    pub const files_books_landscape_pitch: u32 = 68;
    pub const files_books_landscape_height: u32 = 60;
    pub const files_books_portrait_x: u32 = 36;
    pub const files_books_portrait_y: u32 = 774;
    pub const files_books_portrait_width: u32 = 648;
    pub const files_books_portrait_pitch: u32 = 88;
    pub const files_books_portrait_height: u32 = 80;
    pub const home_console_landscape_x: u32 = 920;
    pub const home_console_portrait_x: u32 = 400;

    pub const UiRect = struct {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        pub inline fn contains(self: UiRect, px: u32, py: u32) bool {
            return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
        }
    };

    // Shared Settings screen button geometry (1:1 between touch hit-testing and rendering).
    pub const settings_l_cert: UiRect = .{ .x = 48, .y = 84, .w = 572, .h = 64 };
    pub const settings_l_preview: UiRect = .{ .x = 656, .y = 84, .w = 576, .h = 64 };
    pub const settings_l_size_label: UiRect = .{ .x = 48, .y = 164, .w = 572, .h = 72 };
    pub const settings_l_size_minus: UiRect = .{ .x = 656, .y = 164, .w = 272, .h = 72 };
    pub const settings_l_size_plus: UiRect = .{ .x = 960, .y = 164, .w = 272, .h = 72 };
    pub const settings_l_axis: UiRect = .{ .x = 48, .y = 260, .w = 1184, .h = 72 };
    pub const settings_l_font: UiRect = .{ .x = 48, .y = 356, .w = 572, .h = 80 };
    pub const settings_l_weight_minus: UiRect = .{ .x = 656, .y = 356, .w = 200, .h = 80 };
    pub const settings_l_weight_value: UiRect = .{ .x = 868, .y = 356, .w = 152, .h = 80 };
    pub const settings_l_weight_plus: UiRect = .{ .x = 1032, .y = 356, .w = 200, .h = 80 };
    pub const settings_l_theme: UiRect = .{ .x = 48, .y = 456, .w = 1184, .h = 72 };
    pub const settings_l_return: UiRect = .{ .x = 48, .y = 552, .w = 572, .h = 72 };
    pub const settings_l_wifi: UiRect = .{ .x = 656, .y = 552, .w = 576, .h = 72 };

    pub const settings_p_cert: UiRect = .{ .x = 36, .y = 84, .w = 648, .h = 64 };
    pub const settings_p_size_label: UiRect = .{ .x = 36, .y = 164, .w = 324, .h = 72 };
    pub const settings_p_size_minus: UiRect = .{ .x = 376, .y = 164, .w = 146, .h = 72 };
    pub const settings_p_size_plus: UiRect = .{ .x = 538, .y = 164, .w = 146, .h = 72 };
    pub const settings_p_axis: UiRect = .{ .x = 36, .y = 260, .w = 648, .h = 72 };
    pub const settings_p_font: UiRect = .{ .x = 36, .y = 356, .w = 208, .h = 80 };
    pub const settings_p_weight_minus: UiRect = .{ .x = 260, .y = 356, .w = 136, .h = 80 };
    pub const settings_p_weight_value: UiRect = .{ .x = 408, .y = 356, .w = 128, .h = 80 };
    pub const settings_p_weight_plus: UiRect = .{ .x = 548, .y = 356, .w = 136, .h = 80 };
    pub const settings_p_theme: UiRect = .{ .x = 36, .y = 456, .w = 648, .h = 72 };
    pub const settings_p_return: UiRect = .{ .x = 36, .y = 552, .w = 648, .h = 72 };
    pub const settings_p_wifi: UiRect = .{ .x = 36, .y = 656, .w = 648, .h = 72 };
    pub const settings_p_preview: UiRect = .{ .x = 36, .y = 760, .w = 648, .h = 96 };

    /// Handles only the portrait Home screen until the other scenes are adapted.
    pub fn touchPortraitHome(self: *State, x: u32, y: u32) linksection(section) void {
        if (self.screen == .home and y >= 1208 and x >= home_console_portrait_x) {
            self.screen = .console;
            return;
        }
        if (self.screen != .home or x < portrait_home_x or x >= portrait_home_x + portrait_home_width or y < portrait_home_top) return;
        const offset = y - portrait_home_top;
        const index = offset / portrait_home_pitch;
        if (index >= 3 or offset % portrait_home_pitch >= portrait_home_card_height) return;
        self.home_selection = @intCast(index);
        self.activateHome();
    }
    /// Portrait controls use 720x1280 logical coordinates.
    pub fn touchPortrait(self: *State, x: u32, y: u32, view: *config.Config) linksection(section) void {
        if (x >= 720 or y >= 1280) return;
        if (self.screen == .home) return self.touchPortraitHome(x, y);
        if (y >= 1208) {
            const button = x / 120;
            if (button == 0) return self.home();
            if (self.screen == .chapters) {
                if (button <= 2) self.selected_chapter -|= 8 else self.selected_chapter = @min(self.chapter_count[self.book] - 1, self.selected_chapter + 8);
            } else if (self.screen == .reading) switch (button) {
                1 => self.back(),
                2 => self.next(),
                3 => if (self.can_try) {
                    self.screen = .examples;
                },
                4 => {
                    self.selected_chapter = self.chapter;
                    self.screen = .chapters;
                },
                5 => {
                    self.return_screen = .reading;
                    self.screen = .settings;
                },
                else => {},
            };
            return;
        }
        switch (self.screen) {
            .chapters => if (y >= 132 and y < 1012) {
                const offset = y - 132;
                if (offset % 110 >= 90) return;
                const selected: u16 = (self.selected_chapter / 8) * 8 + @as(u16, @intCast(offset / 110));
                if (selected < self.chapter_count[self.book]) {
                    self.selected_chapter = selected;
                    self.selectChapter();
                }
            },
            .reading => if (x < 360) self.back() else self.next(),
            .settings => {
                if (settings_p_cert.contains(x, y)) {
                    self.screen = .certification;
                } else if (settings_p_size_minus.contains(x, y)) {
                    self.handle(.{ .text = '-' }, view);
                } else if (settings_p_size_plus.contains(x, y)) {
                    self.handle(.{ .text = '+' }, view);
                } else if (settings_p_axis.contains(x, y)) {
                    self.handle(.{ .text = 'v' }, view);
                } else if (settings_p_font.contains(x, y)) {
                    self.handle(.{ .text = 'f' }, view);
                } else if (settings_p_weight_minus.contains(x, y)) {
                    self.handle(.{ .text = '[' }, view);
                } else if (settings_p_weight_plus.contains(x, y)) {
                    self.handle(.{ .text = ']' }, view);
                } else if (settings_p_theme.contains(x, y)) {
                    self.handle(.{ .text = 't' }, view);
                } else if (settings_p_return.contains(x, y)) {
                    self.screen = self.return_screen;
                } else if (settings_p_wifi.contains(x, y)) {
                    self.screen = .wifi;
                }
            },
            .files => if (!self.file_input_active and x >= files_books_portrait_x and x < files_books_portrait_x + files_books_portrait_width and y >= files_books_portrait_y) {
                const offset = y - files_books_portrait_y;
                const index = offset / files_books_portrait_pitch;
                if (index < built_in_books and offset % files_books_portrait_pitch < files_books_portrait_height) {
                    self.open(@intCast(index));
                }
            },
            .certification => self.screen = .settings,
            .credits => self.screen = .reading,
            .card_view => self.screen = self.return_screen,
            .document => self.home(),
            else => {},
        }
    }
    /// Validated logical landscape coordinates from the pointer service.
    pub fn touch(self: *State, x: u32, y: u32, view: *config.Config) linksection(section) void {
        if (x >= 1280 or y >= 720) return;
        if (y >= 648) {
            if (x < 200) self.home() else if (self.screen == .home and x >= home_console_landscape_x) {
                self.screen = .console;
            } else if (self.screen == .chapters) {
                if (x < 480) self.selected_chapter -|= 8 else if (x < 760) self.selected_chapter = @min(self.chapter_count[self.book] - 1, self.selected_chapter + 8);
            } else if (self.screen == .reading) {
                if (x < 480) {
                    self.back();
                } else if (self.can_try and x >= 680 and x < 760) {
                    self.screen = .examples;
                } else if (x < 760) {
                    self.next();
                } else if (x < 1030) {
                    self.selected_chapter = self.chapter;
                    self.screen = .chapters;
                } else {
                    self.return_screen = .reading;
                    self.screen = .settings;
                }
            }
            return;
        }
        switch (self.screen) {
            .home => {
                if (x >= landscape_home_x and x < landscape_home_x + landscape_home_width and y >= landscape_home_top) {
                    const offset = y - landscape_home_top;
                    const index = offset / landscape_home_pitch;
                    if (index < 3 and offset % landscape_home_pitch < landscape_home_card_height) {
                        self.home_selection = @intCast(index);
                        self.activateHome();
                    }
                } else if (x >= landscape_home_right_x and x < landscape_home_right_x + landscape_home_right_width) {
                    if (y >= landscape_home_doc_y and y < landscape_home_doc_y + landscape_home_doc_height) {
                        self.screen = .document;
                    } else if (y >= landscape_home_read_y and y < landscape_home_read_y + landscape_home_read_height) {
                        self.screen = .reading;
                    } else if (y >= landscape_home_status_y and y < landscape_home_status_y + landscape_home_status_height) {
                        self.return_screen = .home;
                        self.screen = if (self.wifi_status != .unavailable) .wifi else .settings;
                    }
                }
            },
            .files => if (!self.file_input_active and x >= files_books_landscape_x and x < files_books_landscape_x + files_books_landscape_width and y >= files_books_landscape_y) {
                const offset = y - files_books_landscape_y;
                const index = offset / files_books_landscape_pitch;
                if (index < built_in_books and offset % files_books_landscape_pitch < files_books_landscape_height) {
                    self.open(@intCast(index));
                }
            },
            .chapters => {
                if (y >= 132 and y < 612) {
                    const top = (self.selected_chapter / 8) * 8;
                    const selected: u16 = top + @as(u16, @intCast((y - 132) / 60));
                    if (selected < self.chapter_count[self.book]) {
                        self.selected_chapter = selected;
                        self.selectChapter();
                    }
                }
            },
            .reading => if (x < 640) self.back() else self.next(),
            .settings => {
                if (settings_l_cert.contains(x, y)) {
                    self.screen = .certification;
                } else if (settings_l_size_minus.contains(x, y)) {
                    self.handle(.{ .text = '-' }, view);
                } else if (settings_l_size_plus.contains(x, y)) {
                    self.handle(.{ .text = '+' }, view);
                } else if (settings_l_axis.contains(x, y)) {
                    self.handle(.{ .text = 'v' }, view);
                } else if (settings_l_font.contains(x, y)) {
                    self.handle(.{ .text = 'f' }, view);
                } else if (settings_l_weight_minus.contains(x, y)) {
                    self.handle(.{ .text = '[' }, view);
                } else if (settings_l_weight_plus.contains(x, y)) {
                    self.handle(.{ .text = ']' }, view);
                } else if (settings_l_theme.contains(x, y)) {
                    self.handle(.{ .text = 't' }, view);
                } else if (settings_l_return.contains(x, y)) {
                    self.screen = self.return_screen;
                } else if (settings_l_wifi.contains(x, y)) {
                    self.screen = .wifi;
                }
            },
            .certification => self.screen = .settings,
            .credits => self.screen = .reading,
            .card_view => self.screen = self.return_screen,
            .examples, .exercise, .ssh, .wifi, .console => {},
            .document => self.home(),
        }
    }
};

test "previous restores chapter boundaries and keeps earlier pages" {
    var state = State{};
    state.open(1);
    state.selectChapter();
    state.next(); // No completed frame must not skip an unread chapter.
    try std.testing.expectEqual(@as(u16, 0), state.chapter);
    state.text_length = 200;
    state.end = 100;
    state.next();
    state.end = 200;
    state.next();
    try std.testing.expectEqual(@as(u16, 1), state.chapter);
    state.back();
    try std.testing.expectEqual(@as(u16, 0), state.chapter);
    try std.testing.expectEqual(@as(u32, 100), state.offset);
    state.back();
    try std.testing.expectEqual(@as(u32, 0), state.offset);
}

test "device navigation preserves reading position through home and settings" {
    var state = State{};
    var view = config.Config{};
    state.home();
    state.handle(.{ .text = '2' }, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    state.end = 123;
    state.text_length = 999;
    state.handle(.right, &view);
    try std.testing.expectEqual(@as(u32, 123), state.offset);
    state.handle(.{ .text = 's' }, &view);
    state.handle(.{ .text = 'v' }, &view);
    state.handle(.enter, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u32, 123), state.offset);
    state.handle(.{ .text = 'c' }, &view);
    try std.testing.expectEqual(Screen.chapters, state.screen);
    state.handle(.enter, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u32, 0), state.offset);
    state.back();
    try std.testing.expectEqual(@as(u32, 0), state.offset);
    state.touch(200, 1000, &view); // left reading region
    state.home();
    state.touch(State.landscape_home_x + 10, State.landscape_home_top + State.landscape_home_pitch + 10, &view); // middle card: files
    try std.testing.expectEqual(Screen.files, state.screen);
    state.touch(State.files_books_landscape_x + 10, State.files_books_landscape_y + 10, &view); // first built-in book
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u8, 0), state.book);
}

test "portrait home cards select document, files, and settings and gaps do nothing" {
    const expected = [_]Screen{ .document, .files, .settings };
    for (expected, 0..) |screen, i| {
        var state = State{};
        state.home();
        state.touchPortraitHome(State.portrait_home_x + 5, State.portrait_home_top + @as(u32, @intCast(i)) * State.portrait_home_pitch + 10);
        try std.testing.expectEqual(@as(u8, @intCast(i)), state.home_selection);
        try std.testing.expectEqual(screen, state.screen);
    }
    var state = State{};
    state.home();
    state.touchPortraitHome(State.portrait_home_x, State.portrait_home_top + State.portrait_home_card_height);
    state.touchPortraitHome(State.portrait_home_x + 5, State.portrait_home_top + 3 * State.portrait_home_pitch + 10);
    state.touchPortraitHome(0, State.portrait_home_top);
    try std.testing.expectEqual(Screen.home, state.screen);
}

test "SSH is hidden from home UI while keeping keyboard shortcut" {
    var view: config.Config = .{};
    var state: State = .{};
    state.home();
    state.home_selection = 2;
    state.handle(.down, &view);
    try std.testing.expectEqual(@as(u8, 2), state.home_selection);
    state.handle(.{ .text = 't' }, &view);
    try std.testing.expectEqual(Screen.ssh, state.screen);
    state.handle(.escape, &view);
    try std.testing.expectEqual(Screen.home, state.screen);
}

test "landscape home right-column cards open document, reading, and wifi or settings" {
    var view: config.Config = .{};
    var state: State = .{};
    state.home();
    state.touch(State.landscape_home_right_x + 20, State.landscape_home_doc_y + 20, &view);
    try std.testing.expectEqual(Screen.document, state.screen);
    state.home();
    state.touch(State.landscape_home_right_x + 20, State.landscape_home_read_y + 20, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    state.home();
    state.wifi_status = .unavailable;
    state.touch(State.landscape_home_right_x + 20, State.landscape_home_status_y + 20, &view);
    try std.testing.expectEqual(Screen.settings, state.screen);
    state.home();
    state.wifi_status = .connected;
    state.touch(State.landscape_home_right_x + 20, State.landscape_home_status_y + 20, &view);
    try std.testing.expectEqual(Screen.wifi, state.screen);
}

test "certification screen opens from settings and returns" {
    var state = State{};
    var view = config.Config{};
    state.home();
    state.handle(.{ .text = 's' }, &view);
    state.handle(.{ .text = 'g' }, &view);
    try std.testing.expectEqual(Screen.certification, state.screen);
    state.handle(.escape, &view);
    try std.testing.expectEqual(Screen.settings, state.screen);
    state.touchPortrait(100, 100, &view);
    try std.testing.expectEqual(Screen.certification, state.screen);
    state.handle(.enter, &view);
    state.touch(100, 100, &view);
    try std.testing.expectEqual(Screen.certification, state.screen);
}

test "Wi-Fi settings is reachable and returns to settings" {
    var state = State{};
    var view = config.Config{};
    state.screen = .settings;
    state.handle(.{ .text = 'w' }, &view);
    try std.testing.expectEqual(Screen.wifi, state.screen);
    state.handle(.escape, &view);
    try std.testing.expectEqual(Screen.settings, state.screen);
    state.touch(800, 600, &view);
    try std.testing.expectEqual(Screen.wifi, state.screen);
    state.screen = .settings;
    state.touchPortrait(100, 700, &view);
    try std.testing.expectEqual(Screen.wifi, state.screen);
}

test "font weight adjusts in steps and clamps between 300 and 700" {
    var state = State{};
    var view = config.Config{};
    state.screen = .settings;
    try std.testing.expectEqual(@as(u16, 400), view.appearance.weight);
    state.handle(.{ .text = '[' }, &view);
    try std.testing.expectEqual(@as(u16, 350), view.appearance.weight);
    state.handle(.{ .text = '[' }, &view);
    state.handle(.{ .text = '[' }, &view);
    try std.testing.expectEqual(@as(u16, 300), view.appearance.weight);
    // Landscape exact button hit-tests.
    state.touch(State.settings_l_weight_value.x + 10, State.settings_l_weight_value.y + 10, &view); // readout is no-op
    try std.testing.expectEqual(@as(u16, 300), view.appearance.weight);
    state.touch(State.settings_l_weight_plus.x + 10, State.settings_l_weight_plus.y + 10, &view); // +50
    try std.testing.expectEqual(@as(u16, 350), view.appearance.weight);
    for (0..10) |_| state.handle(.{ .text = ']' }, &view);
    try std.testing.expectEqual(@as(u16, 700), view.appearance.weight);
    state.touch(State.settings_l_weight_minus.x + 10, State.settings_l_weight_minus.y + 10, &view); // -50
    try std.testing.expectEqual(@as(u16, 650), view.appearance.weight);
    state.touch(State.settings_l_font.x + 10, State.settings_l_font.y + 10, &view); // toggles font family
    try std.testing.expectEqual(@as(u8, 1), view.style.style_id);
    // Gap between font button and weight minus is a no-op.
    state.touch(State.settings_l_font.x + State.settings_l_font.w + 4, State.settings_l_font.y + 10, &view);
    try std.testing.expectEqual(@as(u8, 1), view.style.style_id);
    try std.testing.expectEqual(@as(u16, 650), view.appearance.weight);
    // Portrait exact button hit-tests.
    state.touchPortrait(State.settings_p_weight_value.x + 10, State.settings_p_weight_value.y + 10, &view); // readout is no-op
    try std.testing.expectEqual(@as(u16, 650), view.appearance.weight);
    state.touchPortrait(State.settings_p_weight_minus.x + 10, State.settings_p_weight_minus.y + 10, &view); // -50
    try std.testing.expectEqual(@as(u16, 600), view.appearance.weight);
    state.touchPortrait(State.settings_p_weight_plus.x + 10, State.settings_p_weight_plus.y + 10, &view); // +50
    try std.testing.expectEqual(@as(u16, 650), view.appearance.weight);
    state.touchPortrait(State.settings_p_font.x + 10, State.settings_p_font.y + 10, &view); // toggles back to mincho
    try std.testing.expectEqual(@as(u8, 0), view.style.style_id);
    // Size, axis, and theme buttons in both orientations.
    const start_px = view.style.body_px;
    state.touch(State.settings_l_size_plus.x + 10, State.settings_l_size_plus.y + 10, &view);
    try std.testing.expectEqual(start_px + 4, view.style.body_px);
    state.touchPortrait(State.settings_p_size_minus.x + 10, State.settings_p_size_minus.y + 10, &view);
    try std.testing.expectEqual(start_px, view.style.body_px);
    const start_axis = view.style.axis;
    state.touch(State.settings_l_axis.x + 10, State.settings_l_axis.y + 10, &view);
    try std.testing.expectEqual(1 - start_axis, view.style.axis);
    state.touchPortrait(State.settings_p_axis.x + 10, State.settings_p_axis.y + 10, &view);
    try std.testing.expectEqual(start_axis, view.style.axis);
    const start_bg = view.appearance.background;
    state.touch(State.settings_l_theme.x + 10, State.settings_l_theme.y + 10, &view);
    try std.testing.expect(view.appearance.background != start_bg);
    state.touchPortrait(State.settings_p_theme.x + 10, State.settings_p_theme.y + 10, &view);
    try std.testing.expectEqual(start_bg, view.appearance.background);
}

test "utcToJst handles day, month, year, and leap-year rollovers" {
    try std.testing.expectEqual(CalendarTime{ .year = 2026, .month = 12, .day = 30, .hour = 18, .minute = 5 }, utcToJst(2026, 12, 30, 9, 5));
    try std.testing.expectEqual(CalendarTime{ .year = 2027, .month = 1, .day = 1, .hour = 2, .minute = 30 }, utcToJst(2026, 12, 31, 17, 30));
    try std.testing.expectEqual(CalendarTime{ .year = 2024, .month = 2, .day = 29, .hour = 1, .minute = 0 }, utcToJst(2024, 2, 28, 16, 0));
    try std.testing.expectEqual(CalendarTime{ .year = 2025, .month = 3, .day = 1, .hour = 1, .minute = 0 }, utcToJst(2025, 2, 28, 16, 0));
    try std.testing.expectEqual(CalendarTime{ .year = 2026, .month = 5, .day = 1, .hour = 0, .minute = 59 }, utcToJst(2026, 4, 30, 15, 59));
}

test "files screen and built-in books are reachable from home by touch and keyboard" {
    var view: config.Config = .{};
    var state: State = .{};
    state.home();
    state.touchPortraitHome(State.portrait_home_x + 10, State.portrait_home_top + State.portrait_home_pitch + 10);
    try std.testing.expectEqual(Screen.files, state.screen);
    state.touchPortrait(State.files_books_portrait_x + 10, State.files_books_portrait_y + State.files_books_portrait_pitch + 10, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u8, 1), state.book);
    state.home();
    state.touch(State.landscape_home_x + 10, State.landscape_home_top + State.landscape_home_pitch + 10, &view);
    try std.testing.expectEqual(Screen.files, state.screen);
    state.handle(.{ .text = '3' }, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u8, 2), state.book);
    state.home();
    state.handle(.{ .text = 'f' }, &view);
    try std.testing.expectEqual(Screen.files, state.screen);
    state.handle(.down, &view);
    state.handle(.enter, &view);
    try std.testing.expectEqual(Screen.reading, state.screen);
    try std.testing.expectEqual(@as(u8, 1), state.book);
    state.home();
    state.home_selection = 0;
    state.handle(.down, &view);
    state.handle(.enter, &view);
    try std.testing.expectEqual(Screen.files, state.screen);
    // Footer home button returns home.
    state.touch(10, 670, &view);
    try std.testing.expectEqual(Screen.home, state.screen);
}

test "console REPL is reachable from home by key and footer touch" {
    var view: config.Config = .{};
    var state: State = .{};
    state.home();
    state.handle(.{ .text = 'c' }, &view);
    try std.testing.expectEqual(Screen.console, state.screen);
    state.handle(.escape, &view);
    try std.testing.expectEqual(Screen.home, state.screen);
    state.touch(960, 680, &view);
    try std.testing.expectEqual(Screen.console, state.screen);
    state.home();
    state.touchPortraitHome(450, 1240);
    try std.testing.expectEqual(Screen.console, state.screen);
    state.handle(.escape, &view);
    try std.testing.expectEqual(Screen.home, state.screen);
}
