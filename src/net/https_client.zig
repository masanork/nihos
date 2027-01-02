//! Bounded HTTP/1.1 request framing with `NIHOS-AUTH-V1` header formatting
//! and strict response parsing. Pure Zig, allocation-free, freestanding RV32
//! compatible. Live TLS 1.3 transport over ESP32-C6 Network Split TCP is wired
//! separately once hardware RNG entropy qualification closes.
const std = @import("std");

pub const max_request_bytes: usize = 4096;
pub const max_header_bytes: usize = 2048;

const hex_digits = "0123456789abcdef";

pub const Error = error{
    HeaderInjection,
    InvalidMethod,
    InvalidPath,
    InvalidHost,
    BufferTooSmall,
    MalformedResponse,
    ConflictingContentLength,
    ResponseTooLarge,
    IncompleteHeaders,
};

pub const AuthHeader = struct {
    key_id_hex: [64]u8,
    timestamp_unix: u64,
    nonce_hex: [32]u8,
    sig_raw: [64]u8,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const RequestSpec = struct {
    method: []const u8,
    host: []const u8,
    path: []const u8,
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
    headers: []const Header = &.{},
    auth: ?AuthHeader = null,
};

pub const ParsedResponse = struct {
    status_code: u16,
    content_length: ?usize,
    chunked: bool,
    body_offset: usize,
};

fn hasCtlOrCrlf(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x20 or b == 0x7f) return true;
    }
    return false;
}

fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| {
        if (b <= 0x20 or b >= 0x7f or b == ':' or b == '/' or b == '\\') return false;
    }
    return true;
}

fn encodeHexLower(src: []const u8, dst: []u8) void {
    for (src, 0..) |b, i| {
        dst[i * 2] = hex_digits[b >> 4];
        dst[i * 2 + 1] = hex_digits[b & 0x0f];
    }
}

fn writeSlice(buf: []u8, pos: *usize, s: []const u8) Error!void {
    if (s.len > buf.len - pos.*) return error.BufferTooSmall;
    @memcpy(buf[pos.*..][0..s.len], s);
    pos.* += s.len;
}

fn writeDecimalU64(buf: []u8, pos: *usize, value: u64) Error!void {
    var tmp: [20]u8 = undefined;
    var v = value;
    var start: usize = tmp.len;
    while (true) {
        start -= 1;
        tmp[start] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    try writeSlice(buf, pos, tmp[start..]);
}

pub fn formatRequest(buf: []u8, spec: RequestSpec) Error![]const u8 {
    if (!isToken(spec.method)) return error.InvalidMethod;
    if (spec.host.len == 0 or hasCtlOrCrlf(spec.host) or std.mem.indexOfScalar(u8, spec.host, ' ') != null) {
        return error.InvalidHost;
    }
    if (spec.path.len == 0 or spec.path[0] != '/' or hasCtlOrCrlf(spec.path) or std.mem.indexOfScalar(u8, spec.path, ' ') != null) {
        return error.InvalidPath;
    }
    if (spec.content_type) |ct| {
        if (hasCtlOrCrlf(ct)) return error.HeaderInjection;
    }
    for (spec.headers) |h| {
        if (!isToken(h.name) or hasCtlOrCrlf(h.value)) return error.HeaderInjection;
    }

    var pos: usize = 0;
    try writeSlice(buf, &pos, spec.method);
    try writeSlice(buf, &pos, " ");
    try writeSlice(buf, &pos, spec.path);
    try writeSlice(buf, &pos, " HTTP/1.1\r\nHost: ");
    try writeSlice(buf, &pos, spec.host);
    try writeSlice(buf, &pos, "\r\nConnection: close\r\n");

    if (spec.content_type) |ct| {
        try writeSlice(buf, &pos, "Content-Type: ");
        try writeSlice(buf, &pos, ct);
        try writeSlice(buf, &pos, "\r\n");
    }
    if (spec.body.len > 0) {
        try writeSlice(buf, &pos, "Content-Length: ");
        try writeDecimalU64(buf, &pos, spec.body.len);
        try writeSlice(buf, &pos, "\r\n");
    }
    for (spec.headers) |h| {
        try writeSlice(buf, &pos, h.name);
        try writeSlice(buf, &pos, ": ");
        try writeSlice(buf, &pos, h.value);
        try writeSlice(buf, &pos, "\r\n");
    }
    if (spec.auth) |auth| {
        if (hasCtlOrCrlf(&auth.key_id_hex) or hasCtlOrCrlf(&auth.nonce_hex)) return error.HeaderInjection;
        try writeSlice(buf, &pos, "X-Nihos-Key-Id: ");
        try writeSlice(buf, &pos, &auth.key_id_hex);
        try writeSlice(buf, &pos, "\r\nX-Nihos-Timestamp: ");
        try writeDecimalU64(buf, &pos, auth.timestamp_unix);
        try writeSlice(buf, &pos, "\r\nX-Nihos-Nonce: ");
        try writeSlice(buf, &pos, &auth.nonce_hex);
        var sig_hex: [128]u8 = undefined;
        encodeHexLower(&auth.sig_raw, &sig_hex);
        try writeSlice(buf, &pos, "\r\nX-Nihos-Signature: ");
        try writeSlice(buf, &pos, &sig_hex);
        try writeSlice(buf, &pos, "\r\n");
    }
    try writeSlice(buf, &pos, "\r\n");
    try writeSlice(buf, &pos, spec.body);
    return buf[0..pos];
}

fn parseDecimalUsize(raw: []const u8) ?usize {
    if (raw.len == 0) return null;
    var val: usize = 0;
    for (raw) |b| {
        if (b < '0' or b > '9') return null;
        const next = std.math.mul(usize, val, 10) catch return null;
        val = std.math.add(usize, next, b - '0') catch return null;
    }
    return val;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub fn parseResponseHead(data: []const u8, max_body_bytes: usize) Error!ParsedResponse {
    const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
        if (data.len >= max_header_bytes) return error.MalformedResponse;
        return error.IncompleteHeaders;
    };
    if (header_end > max_header_bytes) return error.MalformedResponse;
    const head = data[0..header_end];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.MalformedResponse;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 ") and !std.mem.startsWith(u8, status_line, "HTTP/1.0 ")) {
        return error.MalformedResponse;
    }
    if (status_line.len < 12) return error.MalformedResponse;
    const code_str = status_line[9..12];
    const code_usize = parseDecimalUsize(code_str) orelse return error.MalformedResponse;
    if (code_usize < 100 or code_usize > 599) return error.MalformedResponse;
    if (status_line.len > 12 and status_line[12] != ' ') return error.MalformedResponse;

    var content_length: ?usize = null;
    var chunked = false;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedResponse;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const parsed = parseDecimalUsize(value) orelse return error.MalformedResponse;
            if (parsed > max_body_bytes) return error.ResponseTooLarge;
            if (content_length) |prev| {
                if (prev != parsed) return error.ConflictingContentLength;
            }
            content_length = parsed;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (containsIgnoreCase(value, "chunked")) chunked = true;
        }
    }

    return .{
        .status_code = @intCast(code_usize),
        .content_length = content_length,
        .chunked = chunked,
        .body_offset = header_end + 4,
    };
}

/// Find the first matching response header value (case-insensitive name) in a
/// previously parsed HTTP/1.1 response head.
pub fn findHeader(raw_response: []const u8, parsed: ParsedResponse, target_name: []const u8) ?[]const u8 {
    if (parsed.body_offset < 4 or parsed.body_offset > raw_response.len) return null;
    const head = raw_response[0 .. parsed.body_offset - 4];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next() orelse return null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        if (std.ascii.eqlIgnoreCase(name, target_name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

test "formatRequest builds bounded HTTP/1.1 + NIHOS-AUTH-V1 and blocks injection" {
    var buf: [1024]u8 = undefined;
    var auth = AuthHeader{
        .key_id_hex = @splat('a'),
        .timestamp_unix = 1798600000,
        .nonce_hex = @splat('b'),
        .sig_raw = @splat(0x5a),
    };
    const req = try formatRequest(&buf, .{
        .method = "POST",
        .host = "sync.nihos.example",
        .path = "/v1/sync",
        .content_type = "application/json",
        .body = "{\"ok\":true}",
        .auth = auth,
    });
    try std.testing.expect(std.mem.indexOf(u8, req, "POST /v1/sync HTTP/1.1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "Content-Length: 11\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "X-Nihos-Timestamp: 1798600000\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "X-Nihos-Signature: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, req, "\r\n\r\n{\"ok\":true}"));

    // Reject CRLF header injection, invalid path, and bad method.
    try std.testing.expectError(error.HeaderInjection, formatRequest(&buf, .{
        .method = "GET",
        .host = "sync.nihos.example",
        .path = "/v1/sync",
        .headers = &.{.{ .name = "X-Test", .value = "ok\r\nEvil: 1" }},
    }));
    try std.testing.expectError(error.InvalidHost, formatRequest(&buf, .{
        .method = "GET",
        .host = "sync.nihos.example\r\nX: 1",
        .path = "/v1/sync",
    }));
    try std.testing.expectError(error.InvalidPath, formatRequest(&buf, .{
        .method = "GET",
        .host = "sync.nihos.example",
        .path = "no-slash",
    }));
    auth.nonce_hex[0] = '\n';
    try std.testing.expectError(error.HeaderInjection, formatRequest(&buf, .{
        .method = "GET",
        .host = "sync.nihos.example",
        .path = "/v1/sync",
        .auth = auth,
    }));
}

test "parseResponseHead validates status, content-length, conflicts, and limits" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    const parsed = try parseResponseHead(ok, 1024);
    try std.testing.expectEqual(@as(u16, 200), parsed.status_code);
    try std.testing.expectEqual(@as(?usize, 5), parsed.content_length);
    try std.testing.expectEqualStrings("hello", ok[parsed.body_offset..]);

    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n";
    const p2 = try parseResponseHead(chunked, 1024);
    try std.testing.expect(p2.chunked);

    try std.testing.expectError(error.IncompleteHeaders, parseResponseHead("HTTP/1.1 200 OK\r\n", 1024));
    try std.testing.expectError(error.ResponseTooLarge, parseResponseHead("HTTP/1.1 200 OK\r\nContent-Length: 2048\r\n\r\n", 1024));
    try std.testing.expectError(error.ConflictingContentLength, parseResponseHead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n", 1024));
    try std.testing.expectError(error.MalformedResponse, parseResponseHead("NOTHTTP 200 OK\r\n\r\n", 1024));
}
