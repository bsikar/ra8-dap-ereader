//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-`std.fmt`, zero-heap freestanding formatting helpers for `ui_gfx`.
//! Avoids heavy `std.fmt.bufPrint` monomorphizations in `.ReleaseSmall` builds.

const std = @import("std");
const font = @import("font.zig");

/// Bounded cursor writer over a caller-provided byte slice (never panics or allocates).
pub const SliceWriter = struct {
    buf: []u8,
    len: usize = 0,
    overflowed: bool = false,

    pub inline fn init(buf: []u8) SliceWriter {
        return .{ .buf = buf, .len = 0, .overflowed = false };
    }

    pub inline fn remaining(self: *const SliceWriter) usize {
        return self.buf.len - self.len;
    }

    pub noinline fn writeByte(self: *SliceWriter, b: u8) void {
        if (self.len < self.buf.len) {
            self.buf[self.len] = b;
            self.len += 1;
        } else {
            self.overflowed = true;
        }
    }

    pub noinline fn writeSlice(self: *SliceWriter, s: []const u8) void {
        const rem = self.remaining();
        if (s.len > rem) self.overflowed = true;
        const n = @min(s.len, rem);
        if (n > 0) {
            @memcpy(self.buf[self.len..][0..n], s[0..n]);
            self.len += n;
        }
    }

    pub noinline fn writeUint(self: *SliceWriter, val: u64) void {
        var tmp: [20]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        if (v == 0) {
            self.writeByte('0');
            return;
        }
        while (v > 0) : (v /= 10) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
        }
        self.writeSlice(tmp[i..]);
    }

    pub noinline fn writeUintPad(self: *SliceWriter, val: u64, min_width: usize, pad_ch: u8) void {
        var tmp: [20]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        if (v == 0) {
            i -= 1;
            tmp[i] = '0';
        } else {
            while (v > 0) : (v /= 10) {
                i -= 1;
                tmp[i] = @intCast('0' + (v % 10));
            }
        }
        const digits = tmp.len - i;
        if (digits < min_width) {
            for (0..min_width - digits) |_| {
                self.writeByte(pad_ch);
            }
        }
        self.writeSlice(tmp[i..]);
    }

    pub noinline fn writeInt(self: *SliceWriter, val: i64) void {
        if (val < 0) self.writeByte('-');
        self.writeUint(@abs(val));
    }

    pub noinline fn writeDeciUnsigned(self: *SliceWriter, abs_tenths: u64) void {
        self.writeUint(abs_tenths / 10);
        self.writeByte('.');
        self.writeByte(@intCast('0' + (abs_tenths % 10)));
    }

    pub noinline fn writeSignedDeci(self: *SliceWriter, tenths: i64, plus_sign: bool) void {
        if (tenths < 0) {
            self.writeByte('-');
        } else if (plus_sign and tenths > 0) {
            self.writeByte('+');
        }
        self.writeDeciUnsigned(@abs(tenths));
    }

    pub noinline fn writeMmSs(self: *SliceWriter, total_s: u64) void {
        self.writeUint(total_s / 60);
        self.writeByte(':');
        self.writeUintPad(total_s % 60, 2, '0');
    }

    pub noinline fn writeDotSep(self: *SliceWriter) void {
        self.writeSlice(" \xC2\xB7 ");
    }

    pub noinline fn writeHexByteLower(self: *SliceWriter, b: u8) void {
        const hex = "0123456789abcdef";
        self.writeByte(hex[b >> 4]);
        self.writeByte(hex[b & 0x0F]);
    }

    pub noinline fn writeJsonEscaped(self: *SliceWriter, s: []const u8) void {
        for (s) |ch| {
            switch (ch) {
                '"' => self.writeSlice("\\\""),
                '\\' => self.writeSlice("\\\\"),
                '\n' => self.writeSlice("\\n"),
                '\r' => self.writeSlice("\\r"),
                '\t' => self.writeSlice("\\t"),
                0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                    self.writeSlice("\\u00");
                    self.writeHexByteLower(ch);
                },
                else => self.writeByte(ch),
            }
        }
    }

    pub inline fn written(self: *const SliceWriter) []u8 {
        return self.buf[0..self.len];
    }

    pub fn writtenStrict(self: *const SliceWriter) error{BufferTooSmall}![]u8 {
        if (self.overflowed) return error.BufferTooSmall;
        return self.buf[0..self.len];
    }
};

/// Parses an unsigned base-10 or base-16 integer with overflow checking (zero `std.fmt` monomorphization).
pub noinline fn parseUint(s: []const u8, base: u8) ?u64 {
    if (s.len == 0 or (base != 10 and base != 16)) return null;
    var acc: u64 = 0;
    for (s) |ch| {
        const d: u8 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (base == 16 and ch >= 'a' and ch <= 'f')
            ch - 'a' + 10
        else if (base == 16 and ch >= 'A' and ch <= 'F')
            ch - 'A' + 10
        else
            return null;
        acc = std.math.mul(u64, acc, base) catch return null;
        acc = std.math.add(u64, acc, d) catch return null;
    }
    return acc;
}

/// Formats an unsigned integer in base 10 into `buf`.
pub fn fmtUint(buf: []u8, val: u64) []u8 {
    var w = SliceWriter.init(buf);
    w.writeUint(val);
    return w.written();
}

/// Formats a signed integer in base 10 into `buf`.
pub fn fmtInt(buf: []u8, val: i64) []u8 {
    var w = SliceWriter.init(buf);
    w.writeInt(val);
    return w.written();
}

/// Formats fixed-point tenths (`345 -> "34.5"`, `-5 -> "-0.5"`).
pub fn fmtDeci(buf: []u8, tenths: i64) []u8 {
    var w = SliceWriter.init(buf);
    if (tenths < 0) w.writeByte('-');
    w.writeDeciUnsigned(@abs(tenths));
    return w.written();
}

/// Formats signed decibels in tenths (`35 -> "+3.5 dB"`, `0 -> "0.0 dB"`, `-125 -> "-12.5 dB"`).
pub fn fmtDbTenths(buf: []u8, tenths_db: i32) []u8 {
    var w = SliceWriter.init(buf);
    if (tenths_db > 0) {
        w.writeByte('+');
    } else if (tenths_db < 0) {
        w.writeByte('-');
    }
    w.writeDeciUnsigned(@abs(tenths_db));
    w.writeSlice(" dB");
    return w.written();
}

/// Formats a percentage value (`85 -> "85%"`).
pub fn fmtPercent(buf: []u8, pct: u32) []u8 {
    var w = SliceWriter.init(buf);
    w.writeUint(pct);
    w.writeByte('%');
    return w.written();
}

/// Formats a byte count using IEC binary units (`"512 B"`, `"142 KiB"`, `"18.4 MiB"`, `"2.5 GiB"`).
pub fn fmtSizeBytes(buf: []u8, bytes: u64) []u8 {
    const kib_bytes: u64 = 1024;
    const mib_bytes: u64 = 1024 * 1024;
    const gib_bytes: u64 = 1024 * 1024 * 1024;

    var w = SliceWriter.init(buf);
    if (bytes < kib_bytes) {
        w.writeUint(bytes);
        w.writeSlice(" B");
        return w.written();
    }
    if (bytes < mib_bytes) {
        const kib = (bytes + (kib_bytes / 2)) / kib_bytes;
        if (kib < 1024) {
            w.writeUint(kib);
            w.writeSlice(" KiB");
            return w.written();
        }
        w.writeSlice("1.0 MiB");
        return w.written();
    }
    if (bytes < gib_bytes) {
        const whole = bytes / mib_bytes;
        const rem = bytes % mib_bytes;
        const tenths = whole * 10 + (rem * 10 + (mib_bytes / 2)) / mib_bytes;
        if (tenths < 10240) {
            w.writeDeciUnsigned(tenths);
            w.writeSlice(" MiB");
            return w.written();
        }
        w.writeSlice("1.0 GiB");
        return w.written();
    }
    const whole_g = bytes / gib_bytes;
    const rem_g = bytes % gib_bytes;
    const frac_g = (rem_g * 10 + (gib_bytes / 2)) / gib_bytes;
    const tenths_g = whole_g *| 10 +| frac_g;
    w.writeDeciUnsigned(tenths_g);
    w.writeSlice(" GiB");
    return w.written();
}

/// Formats a ratio (`4, 12 -> "4/12"`).
pub fn fmtRatio(buf: []u8, num: u64, den: u64) []u8 {
    var w = SliceWriter.init(buf);
    w.writeUint(num);
    w.writeByte('/');
    w.writeUint(den);
    return w.written();
}

/// Joins a directory path and child entry name with a single `/` separator.
pub fn joinPath(buf: []u8, dir: []const u8, name: []const u8) []u8 {
    var d = dir;
    while (d.len > 1 and d[d.len - 1] == '/') : (d = d[0 .. d.len - 1]) {}
    var n = name;
    while (n.len > 0 and n[0] == '/') : (n = n[1..]) {}

    var w = SliceWriter.init(buf);
    if (d.len == 0) {
        w.writeSlice(n);
        return w.written();
    }
    w.writeSlice(d);
    if (n.len > 0) {
        if (d[d.len - 1] != '/') w.writeByte('/');
        w.writeSlice(n);
    }
    return w.written();
}

/// Copies `src` into `dst`, truncating to `@min(dst.len, src.len)`.
pub fn copyTrunc(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

/// Zeroes `dst`, then copies `src` into `dst`, truncating to `@min(dst.len, src.len)`.
pub fn copyTruncZero(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    @memset(dst, 0);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

/// Copies `src` into fixed-capacity buffer `dst`, truncating to `@min(src.len, N)`.
pub fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n: usize = @min(src.len, N);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

/// Copies `src` into fixed-capacity buffer `dst`, truncating on a UTF-8 codepoint boundary.
pub fn copyUtf8Bounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n: usize = font.utf8SafeLen(src[0..@min(src.len, N)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

/// Appends a JSON `\u00XX` hex escape sequence for byte `ch` into `out` at `pos`.
pub fn appendHexEscape(out: []u8, pos: usize, ch: u8) error{BufferTooSmall}!usize {
    const hex = "0123456789abcdef";
    const esc = [_]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0xF] };
    if (pos > out.len or esc.len > out.len - pos) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + esc.len], &esc);
    return pos + esc.len;
}

/// Copies `text` into `buf`, truncating with `"..."` when `text.len` exceeds `max_chars` (or `buf.len`).
/// Preserves UTF-8 codepoint boundaries cleanly.
pub fn truncateEllipsis(buf: []u8, text: []const u8, max_chars: usize) []u8 {
    const limit = @min(buf.len, max_chars);
    if (limit == 0) return buf[0..0];
    if (text.len <= limit) {
        @memcpy(buf[0..text.len], text);
        return buf[0..text.len];
    }
    if (limit <= 3) {
        const safe = font.utf8SafeLen(text[0..limit]);
        @memcpy(buf[0..safe], text[0..safe]);
        return buf[0..safe];
    }
    const prefix_len = font.utf8SafeLen(text[0 .. limit - 3]);
    @memcpy(buf[0..prefix_len], text[0..prefix_len]);
    @memcpy(buf[prefix_len..][0..3], "...");
    return buf[0 .. prefix_len + 3];
}

test "fmtUint and fmtInt cover zero, extremes, and short buffers" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", fmtUint(&buf, 0));
    try std.testing.expectEqualStrings("42", fmtUint(&buf, 42));
    try std.testing.expectEqualStrings("18446744073709551615", fmtUint(&buf, std.math.maxInt(u64)));

    try std.testing.expectEqualStrings("0", fmtInt(&buf, 0));
    try std.testing.expectEqualStrings("-1", fmtInt(&buf, -1));
    try std.testing.expectEqualStrings("9223372036854775807", fmtInt(&buf, std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("-9223372036854775808", fmtInt(&buf, std.math.minInt(i64)));

    var tiny: [2]u8 = undefined;
    try std.testing.expectEqualStrings("12", fmtUint(&tiny, 12345));
    try std.testing.expectEqualStrings("", fmtUint(buf[0..0], 99));
}

test "fmtDeci, fmtDbTenths, fmtPercent, and fmtRatio format cleanly" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("34.5", fmtDeci(&buf, 345));
    try std.testing.expectEqualStrings("0.0", fmtDeci(&buf, 0));
    try std.testing.expectEqualStrings("0.5", fmtDeci(&buf, 5));
    try std.testing.expectEqualStrings("-0.5", fmtDeci(&buf, -5));
    try std.testing.expectEqualStrings("-12.3", fmtDeci(&buf, -123));

    try std.testing.expectEqualStrings("0.0 dB", fmtDbTenths(&buf, 0));
    try std.testing.expectEqualStrings("+3.5 dB", fmtDbTenths(&buf, 35));
    try std.testing.expectEqualStrings("-12.5 dB", fmtDbTenths(&buf, -125));
    try std.testing.expectEqualStrings("-0.5 dB", fmtDbTenths(&buf, -5));

    try std.testing.expectEqualStrings("0%", fmtPercent(&buf, 0));
    try std.testing.expectEqualStrings("85%", fmtPercent(&buf, 85));
    try std.testing.expectEqualStrings("150%", fmtPercent(&buf, 150));

    try std.testing.expectEqualStrings("4/12", fmtRatio(&buf, 4, 12));
    try std.testing.expectEqualStrings("0/96", fmtRatio(&buf, 0, 96));
}

test "fmtSizeBytes handles B, KiB, MiB, GiB, and rounding boundaries" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", fmtSizeBytes(&buf, 0));
    try std.testing.expectEqualStrings("512 B", fmtSizeBytes(&buf, 512));
    try std.testing.expectEqualStrings("1023 B", fmtSizeBytes(&buf, 1023));
    try std.testing.expectEqualStrings("1 KiB", fmtSizeBytes(&buf, 1024));
    try std.testing.expectEqualStrings("142 KiB", fmtSizeBytes(&buf, 142 * 1024));
    // Boundary near 1 MiB promotes cleanly rather than printing "1024 KiB".
    try std.testing.expectEqualStrings("1.0 MiB", fmtSizeBytes(&buf, 1024 * 1024 - 1));
    try std.testing.expectEqualStrings("18.4 MiB", fmtSizeBytes(&buf, 19_293_798));
    // Boundary near 1 GiB promotes cleanly rather than printing "1024.0 MiB".
    try std.testing.expectEqualStrings("1.0 GiB", fmtSizeBytes(&buf, 1024 * 1024 * 1024 - 1));
    try std.testing.expectEqualStrings("2.5 GiB", fmtSizeBytes(&buf, 2_684_354_560));
}

test "joinPath and truncateEllipsis handle slashes, limits, and UTF-8" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/BOOKS", joinPath(&buf, "/", "BOOKS"));
    try std.testing.expectEqualStrings("/BOOKS/alice.epub", joinPath(&buf, "/BOOKS", "alice.epub"));
    try std.testing.expectEqualStrings("/BOOKS/alice.epub", joinPath(&buf, "/BOOKS/", "/alice.epub"));
    try std.testing.expectEqualStrings("/BOOKS", joinPath(&buf, "/BOOKS/", ""));
    try std.testing.expectEqualStrings("/", joinPath(&buf, "/", ""));
    try std.testing.expectEqualStrings("notes.txt", joinPath(&buf, "", "notes.txt"));

    try std.testing.expectEqualStrings("short", truncateEllipsis(&buf, "short", 10));
    try std.testing.expectEqualStrings("hello...", truncateEllipsis(&buf, "hello world!", 8));
    try std.testing.expectEqualStrings("hel", truncateEllipsis(&buf, "hello", 3));
    try std.testing.expectEqualStrings("", truncateEllipsis(&buf, "hello", 0));
    // UTF-8 safe truncation does not split 3-byte euro sign (0xE2 0x82 0xAC).
    try std.testing.expectEqualStrings("ab...", truncateEllipsis(&buf, "ab\xE2\x82\xACdef", 7));
}

test "SliceWriter padding, mm:ss, json escaping, parseUint, and strict overflow detection" {
    var buf: [64]u8 = undefined;
    var w = SliceWriter.init(&buf);
    w.writeUintPad(7, 4, '0');
    w.writeDotSep();
    w.writeMmSs(125);
    w.writeByte(' ');
    w.writeSignedDeci(35, true);
    try std.testing.expectEqualStrings("0007 \xC2\xB7 2:05 +3.5", try w.writtenStrict());

    var jbuf: [32]u8 = undefined;
    var jw = SliceWriter.init(&jbuf);
    jw.writeJsonEscaped("a\"b\x07\n");
    try std.testing.expectEqualStrings("a\\\"b\\u0007\\n", try jw.writtenStrict());

    var tiny: [3]u8 = undefined;
    var tw = SliceWriter.init(&tiny);
    tw.writeSlice("abcd");
    try std.testing.expectError(error.BufferTooSmall, tw.writtenStrict());

    try std.testing.expectEqual(@as(?u64, 42), parseUint("42", 10));
    try std.testing.expectEqual(@as(?u64, 0xCAFE), parseUint("CaFe", 16));
    try std.testing.expectEqual(@as(?u64, null), parseUint("", 10));
    try std.testing.expectEqual(@as(?u64, null), parseUint("12z", 10));
}
