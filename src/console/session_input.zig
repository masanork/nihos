//! ASCII shell/menu input. Boot diagnostic keys keep their separate decoder.
const std = @import("std");
pub const ui_section = if (@import("builtin").os.tag == .freestanding) ".flash.rodata.display" else if (@import("builtin").object_format == .macho) "__TEXT,__const" else ".rodata";
const shifted_digits linksection(ui_section) = "!@#$%^&*()".*;
const plain_digits linksection(ui_section) = "1234567890".*;
pub const Key = union(enum) { text: u8, enter, backspace, left, right, up, down, escape, cancel, eof, clear, undo, ime_toggle };

/// C transports return -1 when empty, otherwise a byte. Validate the foreign
/// integer before crossing the byte boundary and preserve its high bit.
pub fn transportByte(value: i32) ?u8 {
    if (value < 0 or value > 255) return null;
    return @truncate(@as(u32, @bitCast(value)));
}

pub const Hid = struct {
    caps: bool = false,
    pub fn feed(self: *Hid, modifiers: u8, usage: u8) ?Key {
        if (modifiers & 0xcc != 0) return null; // Alt/GUI are not text.
        if (usage == 0x39) {
            self.caps = !self.caps;
            return null;
        }
        if (modifiers & 0x11 != 0) return switch (usage) {
            0x06 => .cancel,
            0x07 => .eof,
            0x0f => .clear,
            0x1d => .undo,
            0x2c, 0x31 => .ime_toggle,
            else => null,
        };
        const shift = modifiers & 0x22 != 0;
        if (usage >= 4 and usage <= 29) return .{ .text = (if (shift != self.caps) @as(u8, 'A') else @as(u8, 'a')) + usage - 4 };
        if (usage >= 30 and usage <= 39) return .{ .text = (if (shift) &shifted_digits else &plain_digits)[usage - 30] };
        return switch (usage) {
            0x28, 0x58 => .enter,
            0x29 => .escape,
            0x2a => .backspace,
            0x2c => .{ .text = ' ' },
            0x2d => .{ .text = if (shift) '_' else '-' },
            0x2e => .{ .text = if (shift) '+' else '=' },
            0x2f => .{ .text = if (shift) '{' else '[' },
            0x30 => .{ .text = if (shift) '}' else ']' },
            0x31 => .{ .text = if (shift) '|' else '\\' },
            0x33 => .{ .text = if (shift) ':' else ';' },
            0x34 => .{ .text = if (shift) '"' else '\'' },
            0x35 => .{ .text = if (shift) '~' else '`' },
            0x36 => .{ .text = if (shift) '<' else ',' },
            0x37 => .{ .text = if (shift) '>' else '.' },
            0x38 => .{ .text = if (shift) '?' else '/' },
            0x4f => .right,
            0x50 => .left,
            0x51 => .down,
            0x52 => .up,
            0x88, 0x90, 0x91 => .ime_toggle,
            else => null,
        };
    }
};

pub const Serial = struct {
    state: enum { idle, escape, sequence } = .idle,
    started: u64 = 0,
    count: u8 = 0,
    cr: bool = false,
    pub fn expire(self: *Serial, now: u64) ?Key {
        if (self.state == .escape and now - self.started >= 30_000) {
            self.state = .idle;
            return .escape;
        }
        if (self.state == .sequence and now - self.started >= 100_000) self.state = .idle;
        return null;
    }
    pub fn feed(self: *Serial, byte: u8, now: u64) ?Key {
        switch (self.state) {
            .idle => {},
            .escape => {
                if (byte == '[' or byte == 'O') {
                    self.state = .sequence;
                    self.count = 0;
                    return null;
                }
                // A malformed escape is discarded, never replayed as a command.
                self.state = .idle;
                return .escape;
            },
            .sequence => {
                self.count +|= 1;
                if (byte >= 0x40 and byte <= 0x7e) {
                    self.state = .idle;
                    if (self.count != 1) return null;
                    return switch (byte) {
                        'A' => .up,
                        'B' => .down,
                        'C' => .right,
                        'D' => .left,
                        else => null,
                    };
                }
                if (self.count >= 32) self.state = .idle;
                return null;
            },
        }
        const after_cr = self.cr;
        self.cr = byte == '\r';
        return switch (byte) {
            0x1b => blk: {
                self.state = .escape;
                self.started = now;
                break :blk null;
            },
            '\r' => .enter,
            '\n' => if (after_cr) null else .enter,
            8, 127 => .backspace,
            3 => .cancel,
            4 => .eof,
            12 => .clear,
            26 => .undo,
            0, 28 => .ime_toggle,
            32...126 => .{ .text = byte },
            else => null,
        };
    }
};

test "serial CRLF executes once and arrows are not Escape" {
    var serial = Serial{};
    try std.testing.expectEqual(Key.enter, serial.feed('\r', 0).?);
    try std.testing.expect(serial.feed('\n', 1) == null);
    for ("\x1b[") |byte| try std.testing.expect(serial.feed(byte, 2) == null);
    try std.testing.expectEqual(Key.down, serial.feed('B', 3).?);
    try std.testing.expect(serial.expire(100_000) == null);
    try std.testing.expect(serial.feed(27, 100_000) == null);
    try std.testing.expect(serial.expire(129_999) == null);
    try std.testing.expectEqual(Key.escape, serial.expire(130_000).?);
    for ("\x1b[200~") |byte| try std.testing.expect(serial.feed(byte, 140_000) == null);
}

test "foreign serial results preserve every byte and reject invalid integers" {
    for (0..256) |value| try std.testing.expectEqual(@as(u8, @intCast(value)), transportByte(@intCast(value)).?);
    for ([_]i32{ -2147483648, -257, -1, 256, 65535, 2147483647 }) |value| try std.testing.expect(transportByte(value) == null);
}

test "HID supports ASCII, Shift, Caps Lock and editing controls" {
    var hid = Hid{};
    try std.testing.expectEqual(@as(u8, 'a'), hid.feed(0, 4).?.text);
    try std.testing.expectEqual(@as(u8, 'A'), hid.feed(2, 4).?.text);
    try std.testing.expect(hid.feed(0, 0x39) == null);
    try std.testing.expectEqual(@as(u8, 'A'), hid.feed(0, 4).?.text);
    try std.testing.expectEqual(@as(u8, 'a'), hid.feed(0x20, 4).?.text);
    try std.testing.expectEqual(@as(u8, '!'), hid.feed(2, 30).?.text);
    try std.testing.expectEqual(Key.cancel, hid.feed(1, 6).?);
    try std.testing.expectEqual(Key.backspace, hid.feed(0, 0x2a).?);
    try std.testing.expectEqual(Key.ime_toggle, hid.feed(1, 0x2c).?);
    try std.testing.expectEqual(Key.ime_toggle, hid.feed(0x10, 0x31).?);
    try std.testing.expectEqual(Key.ime_toggle, hid.feed(0, 0x88).?);
    try std.testing.expectEqual(Key.ime_toggle, hid.feed(0, 0x90).?);
    try std.testing.expectEqual(Key.ime_toggle, hid.feed(0, 0x91).?);
    try std.testing.expect(hid.feed(4, 4) == null);
    var serial = Serial{};
    try std.testing.expectEqual(Key.ime_toggle, serial.feed(0, 0).?);
    try std.testing.expectEqual(Key.ime_toggle, serial.feed(28, 1).?);
}
