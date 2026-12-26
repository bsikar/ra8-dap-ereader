//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared freestanding 4-bit grayscale canvas, compact 5x7 ASCII bitmap font,
//! rectangle clamping, and UTF-8 safe truncation helpers for `ra8-dap-ereader`
//! first-party applications.

const std = @import("std");

pub const BLACK: u4 = 0;
pub const DARK_GRAY: u4 = 4;
pub const MID_GRAY: u4 = 8;
pub const LIGHT_GRAY: u4 = 12;
pub const WHITE: u4 = 15;

pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

/// Clamps a rectangle into `[0, max_w) x [0, max_h)` without integer overflow.
pub fn clampRect(r: Rect, max_w: u16, max_h: u16) Rect {
    if (r.x >= max_w or r.y >= max_h) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{
        .x = r.x,
        .y = r.y,
        .w = @min(r.w, max_w - r.x),
        .h = @min(r.h, max_h - r.y),
    };
}

/// Returns the longest prefix length `<= slice.len` that does not split a
/// multi-byte UTF-8 codepoint.
pub fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) {
        end -= 1;
        cont += 1;
    }
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    if (expected <= slice.len - (end - 1)) return slice.len;
    return end - 1;
}

/// Copies `src` into `dst` truncating cleanly on a UTF-8 codepoint boundary.
pub fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const max_n = @min(dst.len, src.len);
    const safe_n = utf8SafeLen(src[0..max_n]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return @intCast(safe_n);
}

/// Compact 5x7 monochrome glyph bitmaps for printable ASCII `0x20..0x7E`.
/// Each byte encodes a 5-pixel row in bits 4..0 (MSB on the left).
pub fn glyph5x7(ch: u8) [7]u8 {
    const c = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    return switch (c) {
        ' ' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '!' => .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04 },
        '"' => .{ 0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '#' => .{ 0x0A, 0x1F, 0x0A, 0x0A, 0x1F, 0x0A, 0x00 },
        '%' => .{ 0x19, 0x1A, 0x04, 0x0B, 0x13, 0x00, 0x00 },
        '&' => .{ 0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D },
        '\'' => .{ 0x04, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '(' => .{ 0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02 },
        ')' => .{ 0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08 },
        '*' => .{ 0x00, 0x0A, 0x04, 0x1F, 0x04, 0x0A, 0x00 },
        '+' => .{ 0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00 },
        ',' => .{ 0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08 },
        '-' => .{ 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00 },
        '.' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C },
        '/' => .{ 0x01, 0x02, 0x04, 0x04, 0x08, 0x10, 0x00 },
        '0' => .{ 0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E },
        '1' => .{ 0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E },
        '2' => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F },
        '3' => .{ 0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E },
        '4' => .{ 0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02 },
        '5' => .{ 0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E },
        '6' => .{ 0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E },
        '7' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08 },
        '8' => .{ 0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E },
        '9' => .{ 0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C },
        ':' => .{ 0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00 },
        ';' => .{ 0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x04, 0x08 },
        '<' => .{ 0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02 },
        '=' => .{ 0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00 },
        '>' => .{ 0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08 },
        '?' => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04 },
        'A' => .{ 0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 },
        'B' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E },
        'C' => .{ 0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E },
        'D' => .{ 0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C },
        'E' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F },
        'F' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10 },
        'G' => .{ 0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F },
        'H' => .{ 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 },
        'I' => .{ 0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E },
        'J' => .{ 0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C },
        'K' => .{ 0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11 },
        'L' => .{ 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F },
        'M' => .{ 0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11 },
        'N' => .{ 0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11 },
        'O' => .{ 0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E },
        'P' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10 },
        'Q' => .{ 0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D },
        'R' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11 },
        'S' => .{ 0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E },
        'T' => .{ 0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 },
        'U' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E },
        'V' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04 },
        'W' => .{ 0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11 },
        'X' => .{ 0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11 },
        'Y' => .{ 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04 },
        'Z' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F },
        '[' => .{ 0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E },
        ']' => .{ 0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E },
        '_' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F },
        '|' => .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 },
        else => .{ 0x1F, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1F },
    };
}

/// Packed 4-bit grayscale framebuffer canvas (`2 pixels/byte`, high nibble = even X).
pub const Canvas = struct {
    w: u16,
    h: u16,
    pixels: []u8,
    oob_writes: u32 = 0,

    pub fn init(w: u16, h: u16, pixels: []u8) Canvas {
        return .{ .w = w, .h = h, .pixels = pixels };
    }

    pub fn width(self: *const Canvas) u16 {
        return self.w;
    }

    pub fn height(self: *const Canvas) u16 {
        return self.h;
    }

    pub fn clear(self: *Canvas, color: u4) void {
        @memset(self.pixels, (@as(u8, color) << 4) | color);
    }

    pub fn setPixel(self: *Canvas, x: u16, y: u16, color: u4) void {
        if (x >= self.w or y >= self.h) {
            self.oob_writes += 1;
            return;
        }
        const idx: usize = (@as(usize, y) * self.w + x) / 2;
        if (idx >= self.pixels.len) {
            self.oob_writes += 1;
            return;
        }
        if ((x & 1) == 0) {
            self.pixels[idx] = (self.pixels[idx] & 0x0F) | (@as(u8, color) << 4);
        } else {
            self.pixels[idx] = (self.pixels[idx] & 0xF0) | color;
        }
    }

    pub fn getPixel(self: *const Canvas, x: u16, y: u16) u4 {
        if (x >= self.w or y >= self.h) return WHITE;
        const idx: usize = (@as(usize, y) * self.w + x) / 2;
        if (idx >= self.pixels.len) return WHITE;
        return if ((x & 1) == 0) @truncate(self.pixels[idx] >> 4) else @truncate(self.pixels[idx] & 0x0F);
    }

    pub fn fillRect(self: *Canvas, r: Rect, color: u4) void {
        const clipped = clampRect(r, self.w, self.h);
        var y: u32 = clipped.y;
        const y1: u32 = @as(u32, clipped.y) + clipped.h;
        const x1: u32 = @as(u32, clipped.x) + clipped.w;
        while (y < y1) : (y += 1) {
            var x: u32 = clipped.x;
            while (x < x1) : (x += 1) {
                self.setPixel(@intCast(x), @intCast(y), color);
            }
        }
    }

    pub fn strokeRect(self: *Canvas, r: Rect, thickness: u16, color: u4) void {
        const t = @max(thickness, 1);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = (r.y +| r.h) -| t, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
        self.fillRect(.{ .x = (r.x +| r.w) -| t, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
    }

    pub fn drawHLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
        self.fillRect(.{ .x = x, .y = y, .w = len, .h = 1 }, color);
    }

    pub fn drawVLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
        self.fillRect(.{ .x = x, .y = y, .w = 1, .h = len }, color);
    }

    pub fn drawText(self: *Canvas, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
        const s: u16 = @max(scale, 1);
        for (text, 0..) |ch, i| {
            const gx: u16 = x +| @as(u16, @intCast(@min(i, std.math.maxInt(u16)))) *| (6 * s);
            if (gx >= self.w) break;
            if (ch == ' ') continue;
            const rows = glyph5x7(ch);
            for (rows, 0..) |bits, ry| {
                if (bits == 0) continue;
                const py: u16 = y +| @as(u16, @intCast(ry)) *| s;
                if (py >= self.h) break;
                var rx: u16 = 0;
                while (rx < 5) : (rx += 1) {
                    const shift: u3 = @intCast(4 - rx);
                    if (((bits >> shift) & 1) != 0) {
                        self.fillRect(.{ .x = gx +| rx *| s, .y = py, .w = s, .h = s }, color);
                    }
                }
            }
        }
    }

    pub fn blitGray8(self: *Canvas, dst: Rect, src: []const u8, src_stride: u16) void {
        var dy: u16 = 0;
        while (dy < dst.h) : (dy += 1) {
            const off: usize = @as(usize, dy) * @as(usize, src_stride);
            var dx: u16 = 0;
            while (dx < dst.w) : (dx += 1) {
                if (off + dx >= src.len) break;
                self.setPixel(dst.x +| dx, dst.y +| dy, @truncate(src[off + dx] >> 4));
            }
        }
    }

    pub fn crc32(self: *const Canvas) u32 {
        return std.hash.Crc32.hash(self.pixels);
    }
};

test "canvas4 draw primitives, 5x7 font, blitGray8, clampRect, and utf8SafeLen" {
    var fb: [(64 * 32) / 2]u8 = undefined;
    var canvas = Canvas.init(64, 32, &fb);
    canvas.clear(WHITE);
    const crc_clear = canvas.crc32();

    canvas.strokeRect(.{ .x = 2, .y = 2, .w = 60, .h = 28 }, 1, BLACK);
    canvas.drawText(6, 6, "RA8-DAP", BLACK, 1);
    const crc_text = canvas.crc32();
    try std.testing.expect(crc_clear != crc_text);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expectEqual(BLACK, canvas.getPixel(2, 2));

    var gray8: [16]u8 = .{ 0x00, 0x40, 0x80, 0xC0, 0xF0, 0x20, 0x60, 0xA0, 0xE0, 0x10, 0x50, 0x90, 0xD0, 0x30, 0x70, 0xB0 };
    canvas.blitGray8(.{ .x = 8, .y = 18, .w = 4, .h = 4 }, &gray8, 4);
    try std.testing.expectEqual(@as(u4, 0), canvas.getPixel(8, 18));
    try std.testing.expectEqual(@as(u4, 4), canvas.getPixel(9, 18));
    try std.testing.expectEqual(@as(u4, 8), canvas.getPixel(10, 18));
    try std.testing.expectEqual(@as(u4, 12), canvas.getPixel(11, 18));

    const cl = clampRect(.{ .x = 60, .y = 30, .w = 20, .h = 20 }, 64, 32);
    try std.testing.expectEqual(@as(u16, 4), cl.w);
    try std.testing.expectEqual(@as(u16, 2), cl.h);
    const oob_cl = clampRect(.{ .x = 70, .y = 0, .w = 10, .h = 10 }, 64, 32);
    try std.testing.expectEqual(@as(u16, 0), oob_cl.w);

    try std.testing.expectEqual(@as(usize, 0), utf8SafeLen(""));
    try std.testing.expectEqual(@as(usize, 2), utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), utf8SafeLen("hi\xE2\x82\xAC"));
    try std.testing.expectEqual(@as(usize, 1), utf8SafeLen("a\xC3"));
    try std.testing.expectEqual(@as(usize, 3), utf8SafeLen("a\xC3\xA9"));

    var out: [4]u8 = undefined;
    const n = copyUtf8Trunc(&out, "hi\xE2\x82\xAC");
    try std.testing.expectEqualStrings("hi", out[0..n]);
}
