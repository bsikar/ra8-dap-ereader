//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap bounded JSON request serializer and strict response parser for
//! `src/apps/reader/translate_bridge.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const overlay = @import("translate_overlay.zig");

pub const max_json_depth: usize = 8;

pub const BridgeError = error{
    BufferTooSmall,
    InvalidEndpoint,
    InvalidJson,
    MissingField,
    OutOfRange,
    NestingTooDeep,
};

pub const RequestOptions = struct {
    page_width: u16 = 0,
    page_height: u16 = 0,
    image_sha256_hex: []const u8 = "",
};

/// Builds a deterministic JSON translation request payload into `out`.
pub fn buildRequestJson(
    out: []u8,
    req: overlay.TranslateJobRequest,
    opts: RequestOptions,
) BridgeError![]const u8 {
    var pos: usize = 0;
    pos = try appendFmt(out, pos, "{{\"schema\":1,\"book_id\":{d},\"page_index\":{d},\"source_lang\":\"", .{
        req.book_id,
        req.page_index,
    });
    pos = try appendJsonEscaped(out, pos, req.source_lang.isoCode());
    pos = try appendLit(out, pos, "\",\"target_lang\":\"");
    pos = try appendJsonEscaped(out, pos, req.target_lang.isoCode());
    pos = try appendLit(out, pos, "\"");

    if (opts.page_width > 0 and opts.page_height > 0) {
        pos = try appendFmt(out, pos, ",\"page_w\":{d},\"page_h\":{d}", .{
            opts.page_width,
            opts.page_height,
        });
    }
    if (opts.image_sha256_hex.len > 0) {
        pos = try appendLit(out, pos, ",\"image_sha256\":\"");
        pos = try appendJsonEscaped(out, pos, opts.image_sha256_hex);
        pos = try appendLit(out, pos, "\"");
    }
    pos = try appendLit(out, pos, "}");
    return out[0..pos];
}

/// Strictly parses a bounded JSON translation response `{"bubbles":[...]}` into
/// `out_bubbles`. Rejects malformed JSON, missing required fields, or invalid
/// confidence scores (never fabricates translations or confidence values).
pub fn parseResponseJson(
    json: []const u8,
    out_bubbles: []overlay.TranslatedBubble,
) BridgeError!usize {
    var p = JsonParser{ .src = json };
    p.skipWs();
    try p.expectChar('{');
    p.skipWs();

    var found_bubbles = false;
    var count: usize = 0;
    var key_buf: [32]u8 = undefined;

    if (!p.consumeIf('}')) {
        while (true) {
            p.skipWs();
            const key = try p.parseString(&key_buf);
            p.skipWs();
            try p.expectChar(':');
            p.skipWs();

            if (std.mem.eql(u8, key, "bubbles")) {
                if (found_bubbles) return error.InvalidJson;
                found_bubbles = true;
                count = try p.parseBubblesArray(out_bubbles);
            } else {
                try p.skipValue(0);
            }

            p.skipWs();
            if (p.consumeIf(',')) continue;
            try p.expectChar('}');
            break;
        }
    }

    p.skipWs();
    if (p.pos != p.src.len) return error.InvalidJson;
    if (!found_bubbles) return error.MissingField;
    return count;
}

/// Validates that `endpoint` is an HTTP or HTTPS URL with non-empty host and no control chars.
pub fn isSafeHttpEndpoint(endpoint: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, endpoint, "https://"))
        endpoint["https://".len..]
    else if (std.mem.startsWith(u8, endpoint, "http://"))
        endpoint["http://".len..]
    else
        return false;

    if (rest.len == 0 or rest[0] == '/' or rest[0] == ':' or rest[0] == ' ') return false;
    for (endpoint) |c| {
        if (c <= 0x20 or c >= 0x7F) return false;
    }
    return true;
}

const JsonParser = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *JsonParser) void {
        while (self.pos < self.src.len) : (self.pos += 1) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r', '\n' => {},
                else => break,
            }
        }
    }

    fn peek(self: *const JsonParser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn consumeIf(self: *JsonParser, ch: u8) bool {
        if (self.pos < self.src.len and self.src[self.pos] == ch) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn expectChar(self: *JsonParser, ch: u8) BridgeError!void {
        if (!self.consumeIf(ch)) return error.InvalidJson;
    }

    fn parseBubblesArray(self: *JsonParser, out: []overlay.TranslatedBubble) BridgeError!usize {
        try self.expectChar('[');
        self.skipWs();
        var count: usize = 0;
        const limit = @min(out.len, overlay.max_bubbles);

        if (self.consumeIf(']')) return 0;

        while (true) {
            self.skipWs();
            const bubble = try self.parseBubbleObj(@intCast(count + 1));
            if (count < limit) {
                out[count] = bubble;
                count += 1;
            }
            self.skipWs();
            if (self.consumeIf(',')) continue;
            try self.expectChar(']');
            break;
        }
        return count;
    }

    fn parseBubbleObj(self: *JsonParser, default_id: u16) BridgeError!overlay.TranslatedBubble {
        try self.expectChar('{');
        self.skipWs();

        var id: u16 = default_id;
        var x: ?u16 = null;
        var y: ?u16 = null;
        var w: ?u16 = null;
        var h: ?u16 = null;
        var conf: ?u8 = null;
        var vertical: bool = true;
        var is_sfx: bool = false;

        var src_buf: [overlay.max_source_text_len]u8 = @splat(0);
        var src_len: ?usize = null;
        var tr_buf: [overlay.max_translated_text_len]u8 = @splat(0);
        var tr_len: ?usize = null;
        var key_buf: [32]u8 = undefined;

        if (!self.consumeIf('}')) {
            while (true) {
                self.skipWs();
                const key = try self.parseString(&key_buf);
                self.skipWs();
                try self.expectChar(':');
                self.skipWs();

                if (std.mem.eql(u8, key, "id")) {
                    const v = try self.parseU64();
                    if (v > std.math.maxInt(u16)) return error.OutOfRange;
                    id = @intCast(v);
                } else if (std.mem.eql(u8, key, "x")) {
                    x = try self.parseU16();
                } else if (std.mem.eql(u8, key, "y")) {
                    y = try self.parseU16();
                } else if (std.mem.eql(u8, key, "w")) {
                    w = try self.parseU16();
                } else if (std.mem.eql(u8, key, "h")) {
                    h = try self.parseU16();
                } else if (std.mem.eql(u8, key, "confidence")) {
                    const v = try self.parseU64();
                    if (v > 100) return error.OutOfRange;
                    conf = @intCast(v);
                } else if (std.mem.eql(u8, key, "vertical")) {
                    vertical = try self.parseBool();
                } else if (std.mem.eql(u8, key, "sfx")) {
                    is_sfx = try self.parseBool();
                } else if (std.mem.eql(u8, key, "source")) {
                    const s = try self.parseStringTrunc(&src_buf);
                    src_len = s.len;
                } else if (std.mem.eql(u8, key, "translated")) {
                    const t = try self.parseStringTrunc(&tr_buf);
                    tr_len = t.len;
                } else {
                    try self.skipValue(1);
                }

                self.skipWs();
                if (self.consumeIf(',')) continue;
                try self.expectChar('}');
                break;
            }
        }

        const rx = x orelse return error.MissingField;
        const ry = y orelse return error.MissingField;
        const rw = w orelse return error.MissingField;
        const rh = h orelse return error.MissingField;
        const rc = conf orelse return error.MissingField;
        const sl = src_len orelse return error.MissingField;
        const tl = tr_len orelse return error.MissingField;
        if (rw == 0 or rh == 0 or tl == 0) return error.OutOfRange;

        var b = overlay.TranslateOverlay.makeBubble(
            id,
            .{ .x = rx, .y = ry, .w = rw, .h = rh },
            src_buf[0..sl],
            tr_buf[0..tl],
            rc,
            vertical,
        );
        b.is_sfx = is_sfx;
        return b;
    }

    fn parseU16(self: *JsonParser) BridgeError!u16 {
        const v = try self.parseU64();
        if (v > std.math.maxInt(u16)) return error.OutOfRange;
        return @intCast(v);
    }

    fn parseU64(self: *JsonParser) BridgeError!u64 {
        const start = self.pos;
        if (start >= self.src.len or !std.ascii.isDigit(self.src[start])) return error.InvalidJson;
        if (self.src[start] == '0' and start + 1 < self.src.len and std.ascii.isDigit(self.src[start + 1])) {
            return error.InvalidJson;
        }
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        return std.fmt.parseInt(u64, self.src[start..self.pos], 10) catch return error.OutOfRange;
    }

    fn parseBool(self: *JsonParser) BridgeError!bool {
        if (std.mem.startsWith(u8, self.src[self.pos..], "true")) {
            self.pos += 4;
            return true;
        }
        if (std.mem.startsWith(u8, self.src[self.pos..], "false")) {
            self.pos += 5;
            return false;
        }
        return error.InvalidJson;
    }

    fn parseString(self: *JsonParser, dst: []u8) BridgeError![]const u8 {
        return self.parseStringInner(dst, false);
    }

    fn parseStringTrunc(self: *JsonParser, dst: []u8) BridgeError![]const u8 {
        return self.parseStringInner(dst, true);
    }

    fn parseStringInner(self: *JsonParser, dst: []u8, allow_trunc: bool) BridgeError![]const u8 {
        try self.expectChar('"');
        var out_len: usize = 0;

        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '"') {
                const safe_len = ui_gfx.utf8SafeLen(dst[0..out_len]);
                return dst[0..safe_len];
            }
            if (c < 0x20) return error.InvalidJson;
            if (c != '\\') {
                if (out_len < dst.len) {
                    dst[out_len] = c;
                    out_len += 1;
                } else if (!allow_trunc) {
                    return error.BufferTooSmall;
                }
                continue;
            }
            if (self.pos >= self.src.len) return error.InvalidJson;
            const esc = self.src[self.pos];
            self.pos += 1;
            if (esc == 'u') {
                const cp = try self.parseUnicodeEscape();
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch return error.InvalidJson;
                if (out_len + elen <= dst.len) {
                    @memcpy(dst[out_len .. out_len + elen], enc[0..elen]);
                    out_len += elen;
                } else if (!allow_trunc) {
                    return error.BufferTooSmall;
                }
                continue;
            }
            const decoded: u8 = switch (esc) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 0x08,
                'f' => 0x0C,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.InvalidJson,
            };
            if (out_len < dst.len) {
                dst[out_len] = decoded;
                out_len += 1;
            } else if (!allow_trunc) {
                return error.BufferTooSmall;
            }
        }
        return error.InvalidJson;
    }

    fn parseUnicodeEscape(self: *JsonParser) BridgeError!u21 {
        if (self.pos + 4 > self.src.len) return error.InvalidJson;
        const unit = std.fmt.parseInt(u16, self.src[self.pos .. self.pos + 4], 16) catch return error.InvalidJson;
        self.pos += 4;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (self.pos + 6 > self.src.len or self.src[self.pos] != '\\' or self.src[self.pos + 1] != 'u') {
                return error.InvalidJson;
            }
            const low = std.fmt.parseInt(u16, self.src[self.pos + 2 .. self.pos + 6], 16) catch return error.InvalidJson;
            if (low < 0xDC00 or low > 0xDFFF) return error.InvalidJson;
            self.pos += 6;
            const hi_part: u21 = @as(u21, unit - 0xD800) << 10;
            const lo_part: u21 = @as(u21, low - 0xDC00);
            return 0x10000 + hi_part + lo_part;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) return error.InvalidJson;
        return @intCast(unit);
    }

    fn skipValue(self: *JsonParser, depth: usize) BridgeError!void {
        if (depth >= max_json_depth) return error.NestingTooDeep;
        self.skipWs();
        const ch = self.peek() orelse return error.InvalidJson;
        switch (ch) {
            '"' => {
                var scratch: [16]u8 = undefined;
                _ = try self.parseStringTrunc(&scratch);
            },
            '{' => {
                self.pos += 1;
                self.skipWs();
                if (self.consumeIf('}')) return;
                var scratch: [16]u8 = undefined;
                while (true) {
                    self.skipWs();
                    _ = try self.parseStringTrunc(&scratch);
                    self.skipWs();
                    try self.expectChar(':');
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.consumeIf(',')) continue;
                    try self.expectChar('}');
                    return;
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWs();
                if (self.consumeIf(']')) return;
                while (true) {
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.consumeIf(',')) continue;
                    try self.expectChar(']');
                    return;
                }
            },
            't' => _ = try self.parseBool(),
            'f' => _ = try self.parseBool(),
            'n' => {
                if (!std.mem.startsWith(u8, self.src[self.pos..], "null")) return error.InvalidJson;
                self.pos += 4;
            },
            '-', '0'...'9' => try self.skipNumber(),
            else => return error.InvalidJson,
        }
    }

    fn skipNumber(self: *JsonParser) BridgeError!void {
        if (self.consumeIf('-')) {}
        if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        if (self.consumeIf('.')) {
            if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        }
        if (self.consumeIf('e') or self.consumeIf('E')) {
            _ = self.consumeIf('+') or self.consumeIf('-');
            if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        }
    }
};

fn appendLit(out: []u8, pos: usize, lit: []const u8) BridgeError!usize {
    if (pos + lit.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + lit.len], lit);
    return pos + lit.len;
}

fn appendFmt(out: []u8, pos: usize, comptime fmt: []const u8, args: anytype) BridgeError!usize {
    const s = std.fmt.bufPrint(out[pos..], fmt, args) catch return error.BufferTooSmall;
    return pos + s.len;
}

fn appendJsonEscaped(out: []u8, start_pos: usize, text: []const u8) BridgeError!usize {
    var pos = start_pos;
    for (text) |c| {
        switch (c) {
            '"' => pos = try appendLit(out, pos, "\\\""),
            '\\' => pos = try appendLit(out, pos, "\\\\"),
            '\n' => pos = try appendLit(out, pos, "\\n"),
            '\r' => pos = try appendLit(out, pos, "\\r"),
            '\t' => pos = try appendLit(out, pos, "\\t"),
            else => {
                if (c < 0x20) {
                    pos = try appendFmt(out, pos, "\\u00{x:0>2}", .{c});
                } else {
                    if (pos >= out.len) return error.BufferTooSmall;
                    out[pos] = c;
                    pos += 1;
                }
            },
        }
    }
    return pos;
}

test "translate_json preserves long 384B CJK source and 512B English strings" {
    var long_src: [360]u8 = undefined;
    var i: usize = 0;
    while (i < long_src.len) : (i += 3) {
        long_src[i + 0] = 0xEA;
        long_src[i + 1] = 0xB0;
        long_src[i + 2] = 0x80;
    }
    const long_dst: [480]u8 = @splat('A');

    var json_buf: [1400]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &json_buf,
        "{{\"bubbles\":[{{\"x\":10,\"y\":20,\"w\":200,\"h\":140,\"source\":\"{s}\",\"translated\":\"{s}\",\"confidence\":90,\"sfx\":true}}]}}",
        .{ long_src, long_dst },
    );

    var out: [2]overlay.TranslatedBubble = @splat(.{});
    try std.testing.expectEqual(@as(usize, 1), try parseResponseJson(json, &out));
    try std.testing.expectEqual(@as(usize, 360), out[0].sourceText().len);
    try std.testing.expectEqual(@as(usize, 480), out[0].translatedText().len);
    try std.testing.expect(out[0].is_sfx);
}
