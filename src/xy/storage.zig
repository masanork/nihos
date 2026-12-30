//! Copy-only storage client. Providers carry the authenticated principal and
//! wait policy; Scheme supplies neither task identity nor SQLite/store pointers.
const std = @import("std");
const document = @import("document.zig");
pub const code_section = if (@import("builtin").os.tag == .freestanding) ".flash.xytext" else if (@import("builtin").object_format == .macho) "__TEXT,__text" else ".text";
pub const ruby_magic = "\x1eNIHOS-XY-RUBY-1\n";
pub const max_files = 16;
pub const max_name_bytes = 47;
pub const FileName = struct {
    bytes: [max_name_bytes]u8 = @splat(0),
    len: u8 = 0,
    pub inline fn slice(self: *const FileName) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const Error = error{ StorageUnavailable, StorageBusy, StorageDenied, StorageStale, StorageFull, StorageNotFound, StorageLimit, StorageOutcomeUnknown, StorageFailed };
pub const Operation = enum(u32) {
    query = 1,
    exec,
    sql_begin,
    sql_commit,
    sql_rollback,
    open,
    read,
    write,
    resize,
    remove,
    sync,
    rollback,
    snapshot,
    restore,
    release,
    collect,
    generation,
    list,
    close,
    stat,
    begin,
    lookup,
    check,
    space,
    verify,
};
pub const Request = struct {
    operation: Operation,
    handle: u32 = 0,
    offset: u32 = 0,
    count: u32 = 0,
    text: []const u8 = "",
    argument: []const u8 = "",
};
pub const Provider = struct {
    context: ?*anyopaque,
    call: *const fn (?*anyopaque, Request, []u8) Error![]const u8,
};
pub const Client = struct {
    provider: ?Provider = null,
    pub inline fn call(self: Client, request: Request, output: []u8) Error![]const u8 {
        const p = self.provider orelse return error.StorageUnavailable;
        return p.call(p.context, request, output);
    }
    pub noinline fn save(self: Client, name: []const u8, data: []const u8) linksection(code_section) Error!void {
        var output: [1024]u8 = undefined;
        _ = try self.call(.{ .operation = .begin }, &output);
        self.saveStaged(name, data, &output) catch |err| {
            _ = self.call(.{ .operation = .rollback }, &output) catch return error.StorageOutcomeUnknown;
            return err;
        };
    }
    fn saveStaged(self: Client, name: []const u8, data: []const u8, output: []u8) linksection(code_section) Error!void {
        const handle = decimalU32(try self.call(.{ .operation = .open, .offset = 1, .text = name }, output)) catch return error.StorageFailed;
        _ = try self.call(.{ .operation = .resize, .handle = handle, .offset = 0 }, output);
        var offset: usize = 0;
        while (offset < data.len) {
            const n = @min(data.len - offset, 256);
            _ = try self.call(.{ .operation = .write, .handle = handle, .offset = @intCast(offset), .text = data[offset..][0..n] }, output);
            offset += n;
        }
        _ = try self.call(.{ .operation = .sync }, output);
        _ = self.call(.{ .operation = .close, .handle = handle }, output) catch return error.StorageOutcomeUnknown;
    }
    pub noinline fn load(self: Client, name: []const u8, destination: []u8) linksection(code_section) Error![]const u8 {
        var output: [1024]u8 = undefined;
        const handle = decimalU32(try self.call(.{ .operation = .open, .text = name }, &output)) catch return error.StorageFailed;
        const result = self.loadOpened(handle, destination, &output) catch |err| {
            _ = self.call(.{ .operation = .close, .handle = handle }, &output) catch return error.StorageFailed;
            return err;
        };
        _ = try self.call(.{ .operation = .close, .handle = handle }, &output);
        return result;
    }
    fn loadOpened(self: Client, handle: u32, destination: []u8, output: []u8) linksection(code_section) Error![]const u8 {
        const size = decimalU32(try self.call(.{ .operation = .stat, .handle = handle }, output)) catch return error.StorageFailed;
        if (size > destination.len) return error.StorageLimit;
        var offset: usize = 0;
        while (offset < size) {
            const n = @min(size - offset, 64);
            const encoded = try self.call(.{ .operation = .read, .handle = handle, .offset = @intCast(offset), .count = @intCast(n) }, output);
            try copyDecimalBytes(encoded, destination[offset..][0..n]);
            offset += n;
        }
        if (!validUtf8(destination[0..size])) return error.StorageFailed;
        return destination[0..size];
    }
    pub inline fn list(self: Client, out: []FileName) Error!usize {
        var output: [1024]u8 = undefined;
        const encoded = try self.call(.{ .operation = .list }, &output);
        return parseFileList(encoded, out);
    }
    pub inline fn remove(self: Client, name: []const u8) Error!void {
        if (!validFileName(name)) return error.StorageFailed;
        var output: [1024]u8 = undefined;
        _ = try self.call(.{ .operation = .begin }, &output);
        self.removeStaged(name, &output) catch |err| {
            _ = self.call(.{ .operation = .rollback }, &output) catch return error.StorageOutcomeUnknown;
            return err;
        };
    }
    inline fn removeStaged(self: Client, name: []const u8, output: []u8) Error!void {
        const handle = decimalU32(try self.call(.{ .operation = .open, .offset = 0, .text = name }, output)) catch return error.StorageFailed;
        _ = try self.call(.{ .operation = .remove, .handle = handle }, output);
        _ = try self.call(.{ .operation = .sync }, output);
    }
};

pub inline fn validFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\') return false;
    }
    return validUtf8(name);
}

pub inline fn parseFileList(encoded: []const u8, out: []FileName) Error!usize {
    if (encoded.len < 2 or encoded[0] != '(' or encoded[encoded.len - 1] != ')') return error.StorageFailed;
    var index: usize = 1;
    const end = encoded.len - 1;
    var count: usize = 0;
    while (index < end) {
        while (index < end and encoded[index] == ' ') : (index += 1) {}
        if (index >= end) break;
        if (encoded[index] != '"') return error.StorageFailed;
        if (count >= out.len) return error.StorageLimit;
        index += 1;
        var entry: FileName = .{};
        var closed = false;
        while (index < end) {
            const c = encoded[index];
            index += 1;
            if (c == '"') {
                closed = true;
                break;
            }
            const decoded: u8 = if (c == '\\') blk: {
                if (index >= end) return error.StorageFailed;
                const esc = encoded[index];
                index += 1;
                break :blk switch (esc) {
                    '\\' => '\\',
                    '"' => '"',
                    'n' => '\n',
                    't' => '\t',
                    else => return error.StorageFailed,
                };
            } else c;
            if (entry.len >= max_name_bytes) return error.StorageLimit;
            entry.bytes[entry.len] = decoded;
            entry.len += 1;
        }
        if (!closed or !validFileName(entry.slice())) return error.StorageFailed;
        out[count] = entry;
        count += 1;
    }
    return count;
}

/// Unsigned decimal only. The service prints canonical digits, and the std
/// formatter would otherwise be emitted into SRAM.
fn decimalU32(text: []const u8) linksection(code_section) error{StorageFailed}!u32 {
    if (text.len == 0 or text.len > 10) return error.StorageFailed;
    var n: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return error.StorageFailed;
        const digit: u32 = c - '0';
        if (n > (std.math.maxInt(u32) - digit) / 10) return error.StorageFailed;
        n = n * 10 + digit;
    }
    return n;
}

fn copyDecimalBytes(encoded: []const u8, destination: []u8) linksection(code_section) Error!void {
    if (encoded.len < 2 or encoded[0] != '(' or encoded[encoded.len - 1] != ')') return error.StorageFailed;
    var index: usize = 1;
    var copied: usize = 0;
    const end = encoded.len - 1;
    while (index < end) {
        if (encoded[index] == ' ') {
            index += 1;
            continue;
        }
        if (copied == destination.len) return error.StorageFailed;
        var n: u32 = 0;
        var digits: usize = 0;
        while (index < end and encoded[index] != ' ') {
            const c = encoded[index];
            if (c < '0' or c > '9' or digits == 3) return error.StorageFailed;
            n = n * 10 + (c - '0');
            if (n > 255) return error.StorageFailed;
            index += 1;
            digits += 1;
        }
        if (digits == 0) return error.StorageFailed;
        destination[copied] = @intCast(n);
        copied += 1;
    }
    if (copied != destination.len) return error.StorageStale;
}

pub fn validUtf8(bytes: []const u8) linksection(code_section) bool {
    var index: usize = 0;
    while (index < bytes.len) {
        const c = bytes[index];
        const width: usize = if (c < 0x80) 1 else if ((c & 0xE0) == 0xC0) 2 else if ((c & 0xF0) == 0xE0) 3 else if ((c & 0xF8) == 0xF0) 4 else return false;
        if (index + width > bytes.len) return false;
        var k: usize = 1;
        while (k < width) : (k += 1) if ((bytes[index + k] & 0xC0) != 0x80) return false;
        if (width == 1) {
            index += 1;
            continue;
        }
        const cp: u32 = switch (width) {
            2 => (@as(u32, c & 0x1F) << 6) | (bytes[index + 1] & 0x3F),
            3 => (@as(u32, c & 0x0F) << 12) | (@as(u32, bytes[index + 1] & 0x3F) << 6) | (bytes[index + 2] & 0x3F),
            else => (@as(u32, c & 0x07) << 18) | (@as(u32, bytes[index + 1] & 0x3F) << 12) | (@as(u32, bytes[index + 2] & 0x3F) << 6) | (bytes[index + 3] & 0x3F),
        };
        const min: u32 = switch (width) {
            2 => 0x80,
            3 => 0x800,
            else => 0x10000,
        };
        if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return false;
        index += width;
    }
    return true;
}

inline fn appendBytes(out: []u8, pos: *usize, bytes: []const u8) Error!void {
    if (bytes.len > out.len - pos.*) return error.StorageLimit;
    @memcpy(out[pos.*..][0..bytes.len], bytes);
    pos.* += bytes.len;
}

inline fn appendDecimalU32(out: []u8, pos: *usize, value: u32) Error!void {
    var digits: [10]u8 = undefined;
    var rest = value;
    var start: usize = digits.len;
    while (true) {
        start -= 1;
        digits[start] = @as(u8, @intCast(rest % 10)) + '0';
        rest /= 10;
        if (rest == 0) break;
    }
    try appendBytes(out, pos, digits[start..]);
}

inline fn parseDecimalField(data: []const u8, pos: *usize, delim: u8) Error!u32 {
    const start = pos.*;
    while (pos.* < data.len and data[pos.*] != delim) : (pos.* += 1) {}
    if (pos.* >= data.len or pos.* == start) return error.StorageFailed;
    const value = decimalU32(data[start..pos.*]) catch return error.StorageFailed;
    pos.* += 1;
    return value;
}

/// Encodes a Document for `buffer/save!`. Documents without ruby annotations
/// stay raw UTF-8 unless their body starts with `ruby_magic`.
pub inline fn encodeDocument(doc: anytype, out: []u8) Error![]const u8 {
    const body = doc.slice();
    if (doc.ruby_count == 0 and !std.mem.startsWith(u8, body, ruby_magic)) return body;
    var pos: usize = 0;
    try appendBytes(out, &pos, ruby_magic);
    for (doc.ruby_spans[0..doc.ruby_count]) |span| {
        const reading = doc.ruby_arena[span.ruby_start..span.ruby_end];
        try appendDecimalU32(out, &pos, span.base_start);
        try appendBytes(out, &pos, " ");
        try appendDecimalU32(out, &pos, span.base_end);
        try appendBytes(out, &pos, " ");
        try appendDecimalU32(out, &pos, @intCast(reading.len));
        try appendBytes(out, &pos, " ");
        try appendBytes(out, &pos, reading);
        try appendBytes(out, &pos, "\n");
    }
    try appendBytes(out, &pos, "\n");
    try appendBytes(out, &pos, body);
    return out[0..pos];
}

/// Decodes a `buffer/load!` payload into `doc`, validating body and ruby spans
/// atomically before mutating `doc`.
pub inline fn decodeDocument(data: []const u8, doc: anytype) Error!void {
    if (!std.mem.startsWith(u8, data, ruby_magic)) {
        if (data.len > doc.bytes.len) return error.StorageLimit;
        if (!validUtf8(data)) return error.StorageFailed;
        doc.clear();
        doc.insertUtf8(data) catch return error.StorageFailed;
        return;
    }
    var pos: usize = ruby_magic.len;
    var span_count: usize = 0;
    var ruby_bytes: usize = 0;
    while (pos < data.len and data[pos] != '\n') {
        _ = try parseDecimalField(data, &pos, ' ');
        _ = try parseDecimalField(data, &pos, ' ');
        const rlen = try parseDecimalField(data, &pos, ' ');
        if (rlen == 0 or rlen > data.len - pos or pos + rlen >= data.len or data[pos + rlen] != '\n') return error.StorageFailed;
        if (!validUtf8(data[pos .. pos + rlen])) return error.StorageFailed;
        if (span_count >= doc.ruby_spans.len or rlen > doc.ruby_arena.len - ruby_bytes) return error.StorageLimit;
        pos += rlen + 1;
        span_count += 1;
        ruby_bytes += rlen;
    }
    if (pos >= data.len or data[pos] != '\n') return error.StorageFailed;
    const header_end = pos;
    const body = data[header_end + 1 ..];
    if (body.len > doc.bytes.len) return error.StorageLimit;
    if (!validUtf8(body)) return error.StorageFailed;

    var check_pos: usize = ruby_magic.len;
    while (check_pos < header_end) {
        const base_start = try parseDecimalField(data, &check_pos, ' ');
        const base_end = try parseDecimalField(data, &check_pos, ' ');
        const rlen = try parseDecimalField(data, &check_pos, ' ');
        if (base_start >= base_end or base_end > body.len) return error.StorageFailed;
        if (!document.isClusterBoundary(body, base_start) or !document.isClusterBoundary(body, base_end)) return error.StorageFailed;
        check_pos += rlen + 1;
    }

    doc.clear();
    doc.insertUtf8(body) catch return error.StorageFailed;
    var load_pos: usize = ruby_magic.len;
    while (load_pos < header_end) {
        const base_start = try parseDecimalField(data, &load_pos, ' ');
        const base_end = try parseDecimalField(data, &load_pos, ' ');
        const rlen = try parseDecimalField(data, &load_pos, ' ');
        const reading = data[load_pos .. load_pos + rlen];
        const r_start = doc.ruby_bytes_used;
        @memcpy(doc.ruby_arena[r_start .. r_start + reading.len], reading);
        doc.ruby_bytes_used += @intCast(reading.len);
        doc.ruby_spans[doc.ruby_count] = .{
            .base_start = base_start,
            .base_end = base_end,
            .ruby_start = r_start,
            .ruby_end = doc.ruby_bytes_used,
        };
        doc.ruby_count += 1;
        load_pos += rlen + 1;
    }
}

test "decimal storage replies round-trip without the std formatter" {
    const Fixed = struct {
        fn call(_: ?*anyopaque, request: Request, output: []u8) Error![]const u8 {
            switch (request.operation) {
                .open => return std.fmt.bufPrint(output, "7", .{}) catch return error.StorageFailed,
                .stat => return std.fmt.bufPrint(output, "5", .{}) catch return error.StorageFailed,
                .read => return std.fmt.bufPrint(output, "(104 101 108 108 111)", .{}) catch return error.StorageFailed,
                .close => return output[0..0],
                else => return error.StorageFailed,
            }
        }
    };
    const client = Client{ .provider = .{ .context = null, .call = Fixed.call } };
    var destination: [8]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try client.load("note", &destination));
    try std.testing.expectError(error.StorageFailed, decimalU32("+7"));
    try std.testing.expectError(error.StorageFailed, decimalU32("4294967296"));
    try std.testing.expect(!validUtf8(&.{ 0xC0, 0x80 }));
}

test "document ruby envelope preserves plain text, ruby spans, and atomicity" {
    const Doc = document.Document(256, 8, 256, 4, 64);
    var doc = Doc{};
    var scratch: [512]u8 = undefined;

    // Plain document stays raw UTF-8 without header overhead.
    try doc.insertUtf8("日本語の本文");
    const plain = try encodeDocument(&doc, &scratch);
    try std.testing.expectEqualStrings("日本語の本文", plain);

    // Ruby-annotated document encodes as valid UTF-8 and round-trips both text and spans.
    try doc.addRuby(0, 9, "にほんご");
    try doc.addRuby(12, 18, "ほんぶん");
    const encoded = try encodeDocument(&doc, &scratch);
    try std.testing.expect(validUtf8(encoded));
    try std.testing.expect(std.mem.startsWith(u8, encoded, ruby_magic));

    var loaded = Doc{};
    try decodeDocument(encoded, &loaded);
    try std.testing.expectEqualStrings("日本語の本文", loaded.slice());
    try std.testing.expectEqual(@as(u32, 2), loaded.ruby_count);
    try std.testing.expectEqual(@as(u32, 0), loaded.ruby_spans[0].base_start);
    try std.testing.expectEqual(@as(u32, 9), loaded.ruby_spans[0].base_end);
    try std.testing.expectEqualStrings("にほんご", loaded.ruby_arena[loaded.ruby_spans[0].ruby_start..loaded.ruby_spans[0].ruby_end]);
    try std.testing.expectEqual(@as(u32, 12), loaded.ruby_spans[1].base_start);
    try std.testing.expectEqual(@as(u32, 18), loaded.ruby_spans[1].base_end);
    try std.testing.expectEqualStrings("ほんぶん", loaded.ruby_arena[loaded.ruby_spans[1].ruby_start..loaded.ruby_spans[1].ruby_end]);

    // Pathological plain text starting with ruby_magic round-trips losslessly.
    var magic_doc = Doc{};
    var scratch2: [512]u8 = undefined;
    try magic_doc.insertUtf8(ruby_magic ++ "literal");
    const escaped = try encodeDocument(&magic_doc, &scratch2);
    var magic_loaded = Doc{};
    try decodeDocument(escaped, &magic_loaded);
    try std.testing.expectEqualStrings(ruby_magic ++ "literal", magic_loaded.slice());
    try std.testing.expectEqual(@as(u32, 0), magic_loaded.ruby_count);

    // Corrupt or unaligned ruby metadata fails atomically without altering existing doc.
    try std.testing.expectError(error.StorageFailed, decodeDocument(ruby_magic ++ "1 3 3 あ\n\n日本語", &loaded));
    try std.testing.expectError(error.StorageFailed, decodeDocument(ruby_magic ++ "0 99 3 あ\n\n日本語", &loaded));
    try std.testing.expectEqualStrings("日本語の本文", loaded.slice());
    try std.testing.expectEqual(@as(u32, 2), loaded.ruby_count);

    // Oversized span count returns error.StorageLimit without mutating smaller target doc.
    const SmallDoc = document.Document(256, 8, 256, 1, 64);
    var small = SmallDoc{};
    try small.insertUtf8("keep");
    try std.testing.expectError(error.StorageLimit, decodeDocument(encoded, &small));
    try std.testing.expectEqualStrings("keep", small.slice());
}

test "file name validation and list parsing handle ASCII, UTF-8, escapes, and errors" {
    try std.testing.expect(validFileName("draft.txt"));
    try std.testing.expect(validFileName("メモ.txt"));
    try std.testing.expect(validFileName("my \"note\""));
    try std.testing.expect(!validFileName(""));
    try std.testing.expect(!validFileName("."));
    try std.testing.expect(!validFileName(".."));
    try std.testing.expect(!validFileName("a/b"));
    try std.testing.expect(!validFileName("a\\b"));
    try std.testing.expect(!validFileName("bad\nname"));
    try std.testing.expect(!validFileName("bad\x7fname"));
    const long_name: [48]u8 = @splat('a');
    try std.testing.expect(!validFileName(&long_name));
    try std.testing.expect(!validFileName(&.{ 0xC0, 0x80 }));

    var entries: [max_files]FileName = @splat(.{});
    try std.testing.expectEqual(@as(usize, 0), try parseFileList("()", &entries));
    const count = try parseFileList("(\"draft.txt\" \"メモ.txt\" \"a \\\"b\\\" c\")", &entries);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("draft.txt", entries[0].slice());
    try std.testing.expectEqualStrings("メモ.txt", entries[1].slice());
    try std.testing.expectEqualStrings("a \"b\" c", entries[2].slice());

    try std.testing.expectError(error.StorageFailed, parseFileList("(\"a\\\\b\")", &entries));

    try std.testing.expectError(error.StorageFailed, parseFileList("not-a-list", &entries));
    try std.testing.expectError(error.StorageFailed, parseFileList("(\"unterminated)", &entries));
    try std.testing.expectError(error.StorageFailed, parseFileList("(\"bad\\x\")", &entries));
    try std.testing.expectError(error.StorageFailed, parseFileList("(\"../evil\")", &entries));
    try std.testing.expectError(error.StorageFailed, parseFileList("(foo)", &entries));

    var tiny: [1]FileName = @splat(.{});
    try std.testing.expectError(error.StorageLimit, parseFileList("(\"a\" \"b\")", &tiny));
    const too_long = "(\"" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\")";
    try std.testing.expectError(error.StorageLimit, parseFileList(too_long, &entries));
}

test "client list and remove follow sqld transactional sequence without closing removed handle" {
    const Fake = struct {
        ops: [8]Operation = @splat(.query),
        count: usize = 0,
        fail_remove: bool = false,
        fn call(ctx: ?*anyopaque, request: Request, output: []u8) Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count < self.ops.len) {
                self.ops[self.count] = request.operation;
                self.count += 1;
            }
            return switch (request.operation) {
                .list => std.fmt.bufPrint(output, "(\"a.txt\" \"b.txt\")", .{}) catch return error.StorageFailed,
                .begin, .rollback, .sync => output[0..0],
                .open => blk: {
                    if (request.offset != 0 or !std.mem.eql(u8, request.text, "a.txt")) return error.StorageFailed;
                    break :blk std.fmt.bufPrint(output, "4", .{}) catch return error.StorageFailed;
                },
                .remove => blk: {
                    if (request.handle != 4) return error.StorageFailed;
                    if (self.fail_remove) return error.StorageBusy;
                    break :blk output[0..0];
                },
                .close => return error.StorageStale,
                else => return error.StorageFailed,
            };
        }
    };
    var fake = Fake{};
    const client = Client{ .provider = .{ .context = &fake, .call = Fake.call } };
    var entries: [4]FileName = @splat(.{});
    try std.testing.expectEqual(@as(usize, 2), try client.list(&entries));
    try std.testing.expectEqualStrings("a.txt", entries[0].slice());
    try std.testing.expectEqualStrings("b.txt", entries[1].slice());

    fake.count = 0;
    try client.remove("a.txt");
    try std.testing.expectEqualSlices(Operation, &.{ .begin, .open, .remove, .sync }, fake.ops[0..fake.count]);

    fake.count = 0;
    fake.fail_remove = true;
    try std.testing.expectError(error.StorageBusy, client.remove("a.txt"));
    try std.testing.expectEqualSlices(Operation, &.{ .begin, .open, .remove, .rollback }, fake.ops[0..fake.count]);

    try std.testing.expectError(error.StorageFailed, client.remove("../bad"));
}
