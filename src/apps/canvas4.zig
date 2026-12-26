//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared freestanding 4-bit grayscale E-Paper design system for `ra8-dap-ereader`:
//! - Full 95-glyph printable ASCII (`0x20..0x7E`) 5x9 bitmap font with true
//!   lowercase x-height and descenders (`g, j, p, q, y`) + UTF-8 punctuation folding
//! - Crisp monochrome e-paper UI primitives (rounded cards/pills, hairline/double
//!   rules, circles/rings, sliders with thumbs, tactile switches, progress bars,
//!   chevrons, and monochrome vector icons) generic over any 4-bpp Canvas
//! - Packed 4-bit grayscale `Canvas`, `Rect`/`clampRect`, and UTF-8 truncation helpers

const std = @import("std");

// 16-level E-Paper tonal hierarchy (0 = pure ink, 15 = pure paper white)
pub const BLACK: u4 = 0;
pub const INK: u4 = 0;
pub const INK_SOFT: u4 = 2;
pub const DARK_GRAY: u4 = 4;
pub const SLATE: u4 = 6;
pub const MID_GRAY: u4 = 8;
pub const SILVER: u4 = 11;
pub const LIGHT_GRAY: u4 = 12;
pub const PAPER_TINT: u4 = 13;
pub const PAPER_WARM: u4 = 14;
pub const WHITE: u4 = 15;

pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

pub const ChevronDir = enum(u8) { left, right, up, down };

pub const IconKind = enum(u8) {
    book,
    music,
    camera,
    settings,
    wifi,
    bluetooth,
    display,
    battery,
    storage,
    thermal,
    ota,
    info,
    reset,
    play,
    pause,
    prev,
    next,
    warmth,
    cool,
    check,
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

/// Audited 5x9 monochrome e-paper font covering all 95 printable ASCII glyphs (`0x20..0x7E`).
/// Rows 0..6 = cap height (baseline at row 6); rows 2..6 = lowercase x-height;
/// rows 7..8 = true descenders (`g`, `j`, `p`, `q`, `y`, comma, semicolon).
pub fn glyph5x9(ch: u8) [9]u8 {
    return switch (ch) {
        ' ' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '!' => .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04, 0x00, 0x00 },
        '"' => .{ 0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '#' => .{ 0x0A, 0x1F, 0x0A, 0x0A, 0x1F, 0x0A, 0x00, 0x00, 0x00 },
        '$' => .{ 0x04, 0x0F, 0x14, 0x0E, 0x05, 0x1E, 0x04, 0x00, 0x00 },
        '%' => .{ 0x19, 0x1A, 0x04, 0x04, 0x0B, 0x13, 0x00, 0x00, 0x00 },
        '&' => .{ 0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D, 0x00, 0x00 },
        '\'' => .{ 0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '(' => .{ 0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02, 0x00, 0x00 },
        ')' => .{ 0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08, 0x00, 0x00 },
        '*' => .{ 0x00, 0x0A, 0x04, 0x1F, 0x04, 0x0A, 0x00, 0x00, 0x00 },
        '+' => .{ 0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00, 0x00, 0x00 },
        ',' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08, 0x00 },
        '-' => .{ 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '.' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C, 0x00, 0x00 },
        '/' => .{ 0x01, 0x01, 0x02, 0x04, 0x08, 0x10, 0x10, 0x00, 0x00 },
        '0' => .{ 0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E, 0x00, 0x00 },
        '1' => .{ 0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E, 0x00, 0x00 },
        '2' => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F, 0x00, 0x00 },
        '3' => .{ 0x0E, 0x11, 0x01, 0x06, 0x01, 0x11, 0x0E, 0x00, 0x00 },
        '4' => .{ 0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02, 0x00, 0x00 },
        '5' => .{ 0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E, 0x00, 0x00 },
        '6' => .{ 0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E, 0x00, 0x00 },
        '7' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08, 0x00, 0x00 },
        '8' => .{ 0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E, 0x00, 0x00 },
        '9' => .{ 0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C, 0x00, 0x00 },
        ':' => .{ 0x00, 0x00, 0x04, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00 },
        ';' => .{ 0x00, 0x00, 0x04, 0x00, 0x00, 0x04, 0x04, 0x08, 0x00 },
        '<' => .{ 0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02, 0x00, 0x00 },
        '=' => .{ 0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00, 0x00, 0x00 },
        '>' => .{ 0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08, 0x00, 0x00 },
        '?' => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04, 0x00, 0x00 },
        '@' => .{ 0x0E, 0x11, 0x17, 0x15, 0x17, 0x10, 0x0E, 0x00, 0x00 },
        'A' => .{ 0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'B' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E, 0x00, 0x00 },
        'C' => .{ 0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E, 0x00, 0x00 },
        'D' => .{ 0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C, 0x00, 0x00 },
        'E' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F, 0x00, 0x00 },
        'F' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10, 0x00, 0x00 },
        'G' => .{ 0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F, 0x00, 0x00 },
        'H' => .{ 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'I' => .{ 0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E, 0x00, 0x00 },
        'J' => .{ 0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C, 0x00, 0x00 },
        'K' => .{ 0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11, 0x00, 0x00 },
        'L' => .{ 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F, 0x00, 0x00 },
        'M' => .{ 0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'N' => .{ 0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'O' => .{ 0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E, 0x00, 0x00 },
        'P' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10, 0x00, 0x00 },
        'Q' => .{ 0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D, 0x00, 0x00 },
        'R' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11, 0x00, 0x00 },
        'S' => .{ 0x0E, 0x11, 0x10, 0x0E, 0x01, 0x11, 0x0E, 0x00, 0x00 },
        'T' => .{ 0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x00 },
        'U' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E, 0x00, 0x00 },
        'V' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04, 0x00, 0x00 },
        'W' => .{ 0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11, 0x00, 0x00 },
        'X' => .{ 0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11, 0x00, 0x00 },
        'Y' => .{ 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04, 0x00, 0x00 },
        'Z' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F, 0x00, 0x00 },
        '[' => .{ 0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E, 0x00, 0x00 },
        '\\' => .{ 0x10, 0x10, 0x08, 0x04, 0x02, 0x01, 0x01, 0x00, 0x00 },
        ']' => .{ 0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E, 0x00, 0x00 },
        '^' => .{ 0x04, 0x0A, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        '_' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F, 0x00 },
        '`' => .{ 0x08, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        // Lowercase a..z: crisp x-height in rows 2..6, ascenders in 0..6, descenders in 7..8
        'a' => .{ 0x00, 0x00, 0x0E, 0x01, 0x0F, 0x11, 0x0F, 0x00, 0x00 },
        'b' => .{ 0x10, 0x10, 0x1E, 0x11, 0x11, 0x11, 0x1E, 0x00, 0x00 },
        'c' => .{ 0x00, 0x00, 0x0E, 0x11, 0x10, 0x11, 0x0E, 0x00, 0x00 },
        'd' => .{ 0x01, 0x01, 0x0F, 0x11, 0x11, 0x11, 0x0F, 0x00, 0x00 },
        'e' => .{ 0x00, 0x00, 0x0E, 0x11, 0x1F, 0x10, 0x0E, 0x00, 0x00 },
        'f' => .{ 0x06, 0x08, 0x1E, 0x08, 0x08, 0x08, 0x08, 0x00, 0x00 },
        'g' => .{ 0x00, 0x00, 0x0F, 0x11, 0x11, 0x11, 0x0F, 0x01, 0x0E },
        'h' => .{ 0x10, 0x10, 0x1E, 0x11, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'i' => .{ 0x04, 0x00, 0x0C, 0x04, 0x04, 0x04, 0x0E, 0x00, 0x00 },
        'j' => .{ 0x02, 0x00, 0x06, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C },
        'k' => .{ 0x10, 0x10, 0x12, 0x14, 0x18, 0x14, 0x12, 0x00, 0x00 },
        'l' => .{ 0x0C, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E, 0x00, 0x00 },
        'm' => .{ 0x00, 0x00, 0x1A, 0x15, 0x15, 0x15, 0x15, 0x00, 0x00 },
        'n' => .{ 0x00, 0x00, 0x1E, 0x11, 0x11, 0x11, 0x11, 0x00, 0x00 },
        'o' => .{ 0x00, 0x00, 0x0E, 0x11, 0x11, 0x11, 0x0E, 0x00, 0x00 },
        'p' => .{ 0x00, 0x00, 0x1E, 0x11, 0x11, 0x11, 0x1E, 0x10, 0x10 },
        'q' => .{ 0x00, 0x00, 0x0F, 0x11, 0x11, 0x11, 0x0F, 0x01, 0x01 },
        'r' => .{ 0x00, 0x00, 0x16, 0x19, 0x10, 0x10, 0x10, 0x00, 0x00 },
        's' => .{ 0x00, 0x00, 0x0F, 0x10, 0x0E, 0x01, 0x1E, 0x00, 0x00 },
        't' => .{ 0x08, 0x08, 0x1E, 0x08, 0x08, 0x09, 0x06, 0x00, 0x00 },
        'u' => .{ 0x00, 0x00, 0x11, 0x11, 0x11, 0x13, 0x0D, 0x00, 0x00 },
        'v' => .{ 0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04, 0x00, 0x00 },
        'w' => .{ 0x00, 0x00, 0x11, 0x11, 0x15, 0x15, 0x0A, 0x00, 0x00 },
        'x' => .{ 0x00, 0x00, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x00, 0x00 },
        'y' => .{ 0x00, 0x00, 0x11, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C },
        'z' => .{ 0x00, 0x00, 0x1F, 0x02, 0x04, 0x08, 0x1F, 0x00, 0x00 },
        '{' => .{ 0x02, 0x04, 0x04, 0x08, 0x04, 0x04, 0x02, 0x00, 0x00 },
        '|' => .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x00 },
        '}' => .{ 0x08, 0x04, 0x04, 0x02, 0x04, 0x04, 0x08, 0x00, 0x00 },
        '~' => .{ 0x00, 0x08, 0x15, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00 },
        else => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04, 0x00, 0x00 },
    };
}

/// Folds common UTF-8 editorial punctuation (smart quotes, em/en dashes, ellipsis,
/// nbsp, middle dot) into crisp ASCII bytes so EPUB prose never emits `?`.
fn foldUtf8ToAscii(text: []const u8, out: []u8) usize {
    var oi: usize = 0;
    var i: usize = 0;
    while (i < text.len and oi < out.len) {
        const b = text[i];
        if (b < 0x80) {
            out[oi] = if (b >= 0x20 and b <= 0x7E) b else ' ';
            oi += 1;
            i += 1;
            continue;
        }
        if (b == 0xC2 and i + 1 < text.len) {
            const b1 = text[i + 1];
            out[oi] = if (b1 == 0xA0) ' ' else if (b1 == 0xB7) '.' else '-';
            oi += 1;
            i += 2;
            continue;
        }
        if (b == 0xE2 and i + 2 < text.len and text[i + 1] == 0x80) {
            const b2 = text[i + 2];
            if (b2 == 0x98 or b2 == 0x99) {
                out[oi] = '\'';
                oi += 1;
            } else if (b2 == 0x9C or b2 == 0x9D) {
                out[oi] = '"';
                oi += 1;
            } else if (b2 == 0x94) {
                if (oi + 2 <= out.len) {
                    out[oi] = '-';
                    out[oi + 1] = '-';
                    oi += 2;
                }
            } else if (b2 == 0x93) {
                out[oi] = '-';
                oi += 1;
            } else if (b2 == 0xA6) {
                var k: usize = 0;
                while (k < 3 and oi < out.len) : (k += 1) {
                    out[oi] = '.';
                    oi += 1;
                }
            } else {
                out[oi] = ' ';
                oi += 1;
            }
            i += 3;
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(b) catch 1;
        out[oi] = '?';
        oi += 1;
        i += @min(seq, text.len - i);
    }
    return oi;
}

/// Computes rendered pixel width of `text` at `scale` (advance = `6 * scale` px).
pub fn textWidth(text: []const u8, scale: u8) u16 {
    var folded: [160]u8 = undefined;
    const n = foldUtf8ToAscii(text, &folded);
    if (n == 0) return 0;
    const s: u16 = @max(scale, 1);
    return @intCast(@min(n * @as(usize, 6 * s) - @as(usize, s), std.math.maxInt(u16)));
}

inline fn safeFillRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, color: u4) void {
    const cw = canvas.width();
    const ch = canvas.height();
    if (w == 0 or h == 0 or x >= cw or y >= ch) return;
    const rw = @min(w, cw - x);
    const rh = @min(h, ch - y);
    if (rw == 0 or rh == 0) return;
    canvas.fillRect(.{ .x = x, .y = y, .w = rw, .h = rh }, color);
}

fn drawGlyphOn(canvas: anytype, x: u16, y: u16, ch: u8, color: u4, scale: u8, bold: bool) void {
    const s: u16 = @max(scale, 1);
    const cw = canvas.width();
    const ch_px = canvas.height();
    if (ch == ' ' or x >= cw or y >= ch_px) return;
    const rows = glyph5x9(ch);
    const dot_w: u16 = if (bold) s +| 1 else s;
    for (rows, 0..) |bits, ry| {
        if (bits == 0) continue;
        const py: u16 = y +| @as(u16, @intCast(ry)) *| s;
        if (py >= ch_px) break;
        var rx: u16 = 0;
        while (rx < 5) : (rx += 1) {
            const shift: u3 = @intCast(4 - rx);
            if (((bits >> shift) & 1) != 0) {
                safeFillRect(canvas, x +| rx *| s, py, dot_w, s, color);
            }
        }
    }
}

/// Draws crisp regular-weight monochrome text onto any 4-bpp Canvas (`fw_os.Canvas` or `canvas4.Canvas`).
pub fn drawText(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
    drawTextEx(canvas, x, y, text, color, scale, false);
}

/// Draws crisp editorial faux-bold text (+1px weight) onto any 4-bpp Canvas.
pub fn drawTextBold(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
    drawTextEx(canvas, x, y, text, color, scale, true);
}

pub fn drawTextEx(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8, bold: bool) void {
    var folded: [160]u8 = undefined;
    const n = foldUtf8ToAscii(text, &folded);
    const s: u16 = @max(scale, 1);
    const adv: u16 = 6 * s;
    const cw = canvas.width();
    var gx: u16 = x;
    for (folded[0..n]) |ch| {
        if (gx >= cw) break;
        drawGlyphOn(canvas, gx, y, ch, color, scale, bold);
        gx = gx +| adv;
    }
}

/// Draws text clipped cleanly with `...` ellipsis inside `max_w` pixels.
pub fn drawTextFit(canvas: anytype, x: u16, y: u16, max_w: u16, text: []const u8, color: u4, scale: u8, bold: bool) void {
    const s: u16 = @max(scale, 1);
    const adv: u16 = 6 * s;
    if (max_w < adv or text.len == 0) return;
    var folded: [160]u8 = undefined;
    const n = foldUtf8ToAscii(text, &folded);
    const max_chars: usize = max_w / adv;
    if (n <= max_chars) {
        drawTextRaw(canvas, x, y, folded[0..n], color, scale, bold);
        return;
    }
    if (max_chars <= 3) {
        drawTextRaw(canvas, x, y, folded[0..max_chars], color, scale, bold);
        return;
    }
    const keep = max_chars - 3;
    var out: [160]u8 = undefined;
    @memcpy(out[0..keep], folded[0..keep]);
    out[keep] = '.';
    out[keep + 1] = '.';
    out[keep + 2] = '.';
    drawTextRaw(canvas, x, y, out[0 .. keep + 3], color, scale, bold);
}

fn drawTextRaw(canvas: anytype, x: u16, y: u16, ascii: []const u8, color: u4, scale: u8, bold: bool) void {
    const s: u16 = @max(scale, 1);
    const adv: u16 = 6 * s;
    const cw = canvas.width();
    var gx: u16 = x;
    for (ascii) |ch| {
        if (gx >= cw) break;
        drawGlyphOn(canvas, gx, y, ch, color, scale, bold);
        gx = gx +| adv;
    }
}

/// Draws centered text inside `r` (horizontally and vertically aligned to cap height `7*scale`).
pub fn drawTextCentered(canvas: anytype, r: Rect, text: []const u8, color: u4, scale: u8, bold: bool) void {
    const s: u16 = @max(scale, 1);
    const tw = textWidth(text, scale);
    const th: u16 = 7 * s;
    const tx: u16 = if (r.w > tw) r.x +| (r.w - tw) / 2 else r.x;
    const ty: u16 = if (r.h > th) r.y +| (r.h - th) / 2 else r.y;
    drawTextFit(canvas, tx, ty, r.w, text, color, scale, bold);
}

fn cornerInset(r: u16, dy: u16) u16 {
    if (r == 0 or dy >= r) return 0;
    const ri: i32 = @intCast(r);
    const dist: i32 = ri - 1 - @as(i32, @intCast(dy));
    const rem: i32 = ri * ri - dist * dist;
    if (rem <= 0) return r;
    const root: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(rem))));
    const inset: i32 = ri - root;
    return if (inset > 0) @intCast(inset) else 0;
}

/// Draws a filled rounded rectangle with smooth integer corner arcs.
pub fn fillRoundedRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, color: u4) void {
    if (w == 0 or h == 0) return;
    const r = @min(radius, @min(w / 2, h / 2));
    if (r <= 1) {
        safeFillRect(canvas, x, y, w, h, color);
        return;
    }
    var row: u16 = 0;
    while (row < r) : (row += 1) {
        const ins = cornerInset(r, row);
        const span = w -| (ins * 2);
        safeFillRect(canvas, x +| ins, y +| row, span, 1, color);
        safeFillRect(canvas, x +| ins, y +| (h - 1 - row), span, 1, color);
    }
    if (h > r * 2) {
        safeFillRect(canvas, x, y +| r, w, h - r * 2, color);
    }
}

/// Draws a stroked rounded rectangle border of `thickness` pixels.
pub fn strokeRoundedRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, thickness: u16, color: u4) void {
    if (w == 0 or h == 0) return;
    const t = @max(thickness, 1);
    const r = @min(radius, @min(w / 2, h / 2));
    if (r <= 1) {
        safeFillRect(canvas, x, y, w, @min(t, h), color);
        safeFillRect(canvas, x, (y +| h) -| t, w, @min(t, h), color);
        safeFillRect(canvas, x, y, @min(t, w), h, color);
        safeFillRect(canvas, (x +| w) -| t, y, @min(t, w), h, color);
        return;
    }
    var row: u16 = 0;
    while (row < h) : (row += 1) {
        const dy: u16 = if (row < r) row else if (row >= h - r) h - 1 - row else r;
        const ins = cornerInset(r, dy);
        if (row < t or row >= h -| t) {
            safeFillRect(canvas, x +| ins, y +| row, w -| (ins * 2), 1, color);
        } else {
            const inner_ins = if (dy >= t) cornerInset(r -| t, dy -| t) else r;
            const left_w = @max(t, (inner_ins +| t) -| ins);
            const max_side = w -| (ins * 2);
            const side_w = @min(left_w, max_side);
            safeFillRect(canvas, x +| ins, y +| row, side_w, 1, color);
            safeFillRect(canvas, (x +| w) -| (ins +| side_w), y +| row, side_w, 1, color);
        }
    }
}

/// Draws an editorial e-paper card with rounded corners and optional crisp ink offset shadow.
pub fn drawCard(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, fill: u4, border: u4, thickness: u16, shadow: bool) void {
    if (shadow) {
        fillRoundedRect(canvas, x +| 3, y +| 3, w, h, radius, SILVER);
    }
    fillRoundedRect(canvas, x, y, w, h, radius, fill);
    if (thickness > 0) {
        strokeRoundedRect(canvas, x, y, w, h, radius, thickness, border);
    }
}

/// Draws a rounded pill button/badge with centered text.
pub fn drawPill(canvas: anytype, x: u16, y: u16, w: u16, h: u16, text: []const u8, filled: bool, fg: u4, bg: u4, scale: u8) void {
    const r = h / 2;
    if (filled) {
        fillRoundedRect(canvas, x, y, w, h, r, fg);
        drawTextCentered(canvas, .{ .x = x, .y = y, .w = w, .h = h }, text, bg, scale, true);
    } else {
        fillRoundedRect(canvas, x, y, w, h, r, bg);
        strokeRoundedRect(canvas, x, y, w, h, r, 2, fg);
        drawTextCentered(canvas, .{ .x = x, .y = y, .w = w, .h = h }, text, fg, scale, false);
    }
}

/// Draws an editorial single hairline or double book rule.
pub fn drawRule(canvas: anytype, x: u16, y: u16, w: u16, color: u4, double_rule: bool) void {
    safeFillRect(canvas, x, y, w, 1, color);
    if (double_rule) {
        safeFillRect(canvas, x, y +| 4, w, 1, color);
    }
}

/// Draws a filled or outlined circle using horizontal scanlines (zero holes, zero OOB).
pub fn drawCircle(canvas: anytype, cx: i32, cy: i32, r: i32, color: u4, filled: bool) void {
    if (r <= 0) return;
    const r2 = r * r;
    const cw: i32 = @intCast(canvas.width());
    const ch: i32 = @intCast(canvas.height());
    var dy: i32 = -r;
    while (dy <= r) : (dy += 1) {
        const py = cy + dy;
        if (py < 0 or py >= ch) continue;
        const rem = r2 - dy * dy;
        if (rem < 0) continue;
        const dx: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(rem))));
        if (filled) {
            const x0 = @max(cx - dx, 0);
            const x1 = @min(cx + dx, cw - 1);
            if (x1 >= x0) {
                safeFillRect(canvas, @intCast(x0), @intCast(py), @intCast(x1 - x0 + 1), 1, color);
            }
        } else {
            const lx = cx - dx;
            const rx = cx + dx;
            if (lx >= 0 and lx < cw) safeFillRect(canvas, @intCast(lx), @intCast(py), 1, 1, color);
            if (rx >= 0 and rx < cw) safeFillRect(canvas, @intCast(rx), @intCast(py), 1, 1, color);
        }
    }
}

/// Draws a crisp concentric circular ring of `thickness` pixels.
pub fn drawRing(canvas: anytype, cx: i32, cy: i32, r: i32, thickness: i32, color: u4) void {
    if (r <= 0 or thickness <= 0) return;
    const r_out2 = r * r;
    const r_in = @max(r - thickness, 0);
    const r_in2 = r_in * r_in;
    const cw: i32 = @intCast(canvas.width());
    const ch: i32 = @intCast(canvas.height());
    var dy: i32 = -r;
    while (dy <= r) : (dy += 1) {
        const py = cy + dy;
        if (py < 0 or py >= ch) continue;
        const rem_out = r_out2 - dy * dy;
        if (rem_out < 0) continue;
        const dx_out: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(rem_out))));
        const rem_in = r_in2 - dy * dy;
        if (rem_in <= 0) {
            const x0 = @max(cx - dx_out, 0);
            const x1 = @min(cx + dx_out, cw - 1);
            if (x1 >= x0) safeFillRect(canvas, @intCast(x0), @intCast(py), @intCast(x1 - x0 + 1), 1, color);
        } else {
            const dx_in: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(rem_in))));
            const l0 = @max(cx - dx_out, 0);
            const l1 = @min(cx - dx_in, cw - 1);
            if (l1 >= l0) safeFillRect(canvas, @intCast(l0), @intCast(py), @intCast(l1 - l0 + 1), 1, color);
            const r0 = @max(cx + dx_in, 0);
            const r1 = @min(cx + dx_out, cw - 1);
            if (r1 >= r0) safeFillRect(canvas, @intCast(r0), @intCast(py), @intCast(r1 - r0 + 1), 1, color);
        }
    }
}

/// Draws a smooth pill-ended progress bar supporting LTR and RTL fill direction.
pub fn drawProgressBar(canvas: anytype, x: u16, y: u16, w: u16, h: u16, permille: u16, fg: u4, track_bg: u4, border: u4, rtl: bool) void {
    const r = h / 2;
    fillRoundedRect(canvas, x, y, w, h, r, track_bg);
    strokeRoundedRect(canvas, x, y, w, h, r, 1, border);
    const pm = @min(permille, 1000);
    const inner_w = w -| 2;
    const fill_w: u16 = @intCast((@as(u32, inner_w) * pm) / 1000);
    if (fill_w > 0) {
        const fx = if (rtl) (x +| 1 +| (inner_w -| fill_w)) else (x +| 1);
        fillRoundedRect(canvas, fx, y +| 1, fill_w, h -| 2, (h -| 2) / 2, fg);
    }
}

/// Draws a tactile e-paper slider track with filled range and crisp circular thumb knob.
pub fn drawSlider(canvas: anytype, x: u16, y: u16, w: u16, h: u16, pct: u8, fg: u4, bg: u4, track: u4) void {
    const clamped: u32 = @min(pct, 100);
    const track_h: u16 = @max(@min(h / 3, 10), 6);
    const track_y: u16 = y +| (h -| track_h) / 2;
    fillRoundedRect(canvas, x, track_y, w, track_h, track_h / 2, track);
    strokeRoundedRect(canvas, x, track_y, w, track_h, track_h / 2, 1, fg);
    const fill_w: u16 = @intCast((clamped * w) / 100);
    if (fill_w > 0) {
        fillRoundedRect(canvas, x, track_y, fill_w, track_h, track_h / 2, fg);
    }
    const knob_r: i32 = @max(@as(i32, @intCast(h / 2)) - 1, 10);
    const cx: i32 = @as(i32, @intCast(x)) + @as(i32, @intCast(fill_w));
    const cy: i32 = @as(i32, @intCast(y)) + @as(i32, @intCast(h / 2));
    drawCircle(canvas, cx, cy, knob_r, bg, true);
    drawRing(canvas, cx, cy, knob_r, 3, fg);
    drawCircle(canvas, cx, cy, @max(@divTrunc(knob_r, 3), 3), fg, true);
}

/// Draws a tactile pill toggle switch (`96x44` standard hitbox).
pub fn drawToggle(canvas: anytype, x: u16, y: u16, on: bool, fg: u4, bg: u4) void {
    const w: u16 = 96;
    const h: u16 = 44;
    const r: u16 = 22;
    if (on) {
        fillRoundedRect(canvas, x, y, w, h, r, fg);
        drawCircle(canvas, @as(i32, @intCast(x)) + 72, @as(i32, @intCast(y)) + 22, 15, bg, true);
    } else {
        fillRoundedRect(canvas, x, y, w, h, r, bg);
        strokeRoundedRect(canvas, x, y, w, h, r, 2, fg);
        drawCircle(canvas, @as(i32, @intCast(x)) + 24, @as(i32, @intCast(y)) + 22, 14, fg, true);
    }
}

/// Draws a crisp geometric chevron (`<`, `>`, `^`, `v`).
pub fn drawChevron(canvas: anytype, x: u16, y: u16, size: u16, dir: ChevronDir, color: u4) void {
    const half: u16 = @max(size / 2, 4);
    var i: u16 = 0;
    while (i <= half) : (i += 1) {
        switch (dir) {
            .right => {
                safeFillRect(canvas, x +| i, y +| i, 3, 2, color);
                safeFillRect(canvas, x +| i, y +| (half * 2 -| i), 3, 2, color);
            },
            .left => {
                safeFillRect(canvas, x +| (half -| i), y +| i, 3, 2, color);
                safeFillRect(canvas, x +| (half -| i), y +| (half * 2 -| i), 3, 2, color);
            },
            .down => {
                safeFillRect(canvas, x +| i, y +| i, 2, 3, color);
                safeFillRect(canvas, x +| (half * 2 -| i), y +| i, 2, 3, color);
            },
            .up => {
                safeFillRect(canvas, x +| i, y +| (half -| i), 2, 3, color);
                safeFillRect(canvas, x +| (half * 2 -| i), y +| (half -| i), 2, 3, color);
            },
        }
    }
}

/// Draws crisp monochrome geometric vector icons scaled cleanly to `size` x `size`.
pub fn drawIcon(canvas: anytype, kind: IconKind, x: u16, y: u16, size: u16, fg: u4, bg: u4) void {
    if (size < 12) return;
    const cx: i32 = @as(i32, @intCast(x)) + @as(i32, @intCast(size / 2));
    const cy: i32 = @as(i32, @intCast(y)) + @as(i32, @intCast(size / 2));
    const s = size;
    switch (kind) {
        .book => {
            strokeRoundedRect(canvas, x +| s / 10, y +| s / 6, s -| s / 5, s * 2 / 3, 4, 2, fg);
            safeFillRect(canvas, x +| s / 2 -| 1, y +| s / 6, 2, s * 2 / 3, fg);
            safeFillRect(canvas, x +| s / 5, y +| s / 3, s / 5, 2, fg);
            safeFillRect(canvas, x +| s / 5, y +| s / 2, s / 5, 2, fg);
            safeFillRect(canvas, x +| s * 3 / 5, y +| s / 3, s / 5, 2, fg);
            safeFillRect(canvas, x +| s * 3 / 5, y +| s / 2, s / 5, 2, fg);
        },
        .music => {
            const nr: i32 = @max(@as(i32, @intCast(s / 8)), 4);
            drawCircle(canvas, @as(i32, @intCast(x)) + @as(i32, @intCast(s * 3 / 10)), @as(i32, @intCast(y)) + @as(i32, @intCast(s * 7 / 10)), nr, fg, true);
            drawCircle(canvas, @as(i32, @intCast(x)) + @as(i32, @intCast(s * 7 / 10)), @as(i32, @intCast(y)) + @as(i32, @intCast(s * 6 / 10)), nr, fg, true);
            safeFillRect(canvas, x +| s * 3 / 10 +| @as(u16, @intCast(nr)) -| 3, y +| s / 5, 3, s / 2, fg);
            safeFillRect(canvas, x +| s * 7 / 10 +| @as(u16, @intCast(nr)) -| 3, y +| s / 7, 3, s / 2, fg);
            safeFillRect(canvas, x +| s * 3 / 10 +| @as(u16, @intCast(nr)) -| 3, y +| s / 7, s * 2 / 5 +| 3, 6, fg);
        },
        .camera => {
            fillRoundedRect(canvas, x +| s / 4, y +| s / 6, s / 3, s / 7, 3, fg);
            strokeRoundedRect(canvas, x +| s / 10, y +| s * 3 / 10, s * 4 / 5, s * 5 / 9, 6, 3, fg);
            drawRing(canvas, cx, cy + @as(i32, @intCast(s / 14)), @intCast(s / 5), 3, fg);
            drawCircle(canvas, cx, cy + @as(i32, @intCast(s / 14)), @max(@as(i32, @intCast(s / 12)), 2), fg, true);
        },
        .settings => {
            const ro: i32 = @intCast(s / 3);
            const ri: i32 = @max(@as(i32, @intCast(s / 7)), 3);
            drawRing(canvas, cx, cy, ro, @max(@as(i32, @intCast(s / 9)), 3), fg);
            drawCircle(canvas, cx, cy, ri, fg, false);
            const tw: u16 = @max(s / 8, 4);
            safeFillRect(canvas, x +| s / 2 -| tw / 2, y +| s / 12, tw, s / 6, fg);
            safeFillRect(canvas, x +| s / 2 -| tw / 2, y +| s * 3 / 4, tw, s / 6, fg);
            safeFillRect(canvas, x +| s / 12, y +| s / 2 -| tw / 2, s / 6, tw, fg);
            safeFillRect(canvas, x +| s * 3 / 4, y +| s / 2 -| tw / 2, s / 6, tw, fg);
        },
        .wifi => {
            drawRing(canvas, cx, cy + @as(i32, @intCast(s / 5)), @intCast(s * 2 / 5), 3, fg);
            safeFillRect(canvas, x, y +| s * 5 / 9, s, s / 2, bg);
            drawRing(canvas, cx, cy + @as(i32, @intCast(s / 5)), @intCast(s / 4), 3, fg);
            safeFillRect(canvas, x, y +| s * 2 / 3, s, s / 3, bg);
            drawCircle(canvas, cx, cy + @as(i32, @intCast(s / 4)), @max(@as(i32, @intCast(s / 10)), 3), fg, true);
        },
        .bluetooth => {
            safeFillRect(canvas, x +| s / 2 -| 1, y +| s / 7, 3, s * 5 / 7, fg);
            drawChevron(canvas, x +| s / 2, y +| s / 5, s / 3, .right, fg);
            drawChevron(canvas, x +| s / 2, y +| s / 2, s / 3, .right, fg);
        },
        .display, .warmth => {
            drawCircle(canvas, cx, cy, @max(@as(i32, @intCast(s / 5)), 4), fg, kind == .warmth);
            if (kind == .display) drawRing(canvas, cx, cy, @max(@as(i32, @intCast(s / 5)), 4), 2, fg);
            safeFillRect(canvas, x +| s / 2 -| 1, y +| 2, 2, s / 6, fg);
            safeFillRect(canvas, x +| s / 2 -| 1, y +| s -| s / 6 -| 2, 2, s / 6, fg);
            safeFillRect(canvas, x +| 2, y +| s / 2 -| 1, s / 6, 2, fg);
            safeFillRect(canvas, x +| s -| s / 6 -| 2, y +| s / 2 -| 1, s / 6, 2, fg);
        },
        .cool => {
            drawCircle(canvas, cx, cy, @max(@as(i32, @intCast(s / 3)), 6), fg, true);
            drawCircle(canvas, cx + @as(i32, @intCast(s / 6)), cy - @as(i32, @intCast(s / 10)), @max(@as(i32, @intCast(s / 4)), 5), bg, true);
        },
        .battery => {
            strokeRoundedRect(canvas, x +| 2, y +| s / 4, s * 3 / 4, s / 2, 4, 2, fg);
            safeFillRect(canvas, x +| 2 +| s * 3 / 4, y +| s * 3 / 8, s / 8, s / 4, fg);
            safeFillRect(canvas, x +| 6, y +| s / 4 +| 4, s / 2, s / 2 -| 8, fg);
        },
        .storage => {
            strokeRoundedRect(canvas, x +| s / 5, y +| s / 8, s * 3 / 5, s * 3 / 4, 3, 2, fg);
            safeFillRect(canvas, x +| s / 3, y +| s / 4, 2, s / 5, fg);
            safeFillRect(canvas, x +| s / 2, y +| s / 4, 2, s / 5, fg);
            safeFillRect(canvas, x +| s * 2 / 3, y +| s / 4, 2, s / 5, fg);
        },
        .thermal => {
            drawCircle(canvas, cx, @as(i32, @intCast(y)) + @as(i32, @intCast(s * 3 / 4)), @max(@as(i32, @intCast(s / 6)), 4), fg, true);
            strokeRoundedRect(canvas, x +| s / 2 -| 4, y +| s / 8, 8, s * 5 / 8, 4, 2, fg);
            safeFillRect(canvas, x +| s / 2 -| 2, y +| s / 3, 4, s * 3 / 8, fg);
        },
        .ota => {
            safeFillRect(canvas, x +| s / 2 -| 2, y +| s / 6, 4, s / 2, fg);
            drawChevron(canvas, x +| s / 4, y +| s / 2, s / 2, .down, fg);
            safeFillRect(canvas, x +| s / 5, y +| s * 5 / 6, s * 3 / 5, 3, fg);
        },
        .info => {
            drawRing(canvas, cx, cy, @intCast(s * 2 / 5), 2, fg);
            safeFillRect(canvas, x +| s / 2 -| 2, y +| s / 4, 4, 4, fg);
            safeFillRect(canvas, x +| s / 2 -| 2, y +| s * 3 / 7, 4, s / 3, fg);
        },
        .reset => {
            drawRing(canvas, cx, cy, @intCast(s / 3), 3, fg);
            safeFillRect(canvas, x +| s / 2, y +| s / 8, s / 3, s / 4, bg);
            drawChevron(canvas, x +| s / 2, y +| s / 7, s / 4, .right, fg);
        },
        .play => {
            const h_tri: u16 = s * 2 / 3;
            const top_y: u16 = y +| (s -| h_tri) / 2;
            var r_row: u16 = 0;
            while (r_row < h_tri) : (r_row += 1) {
                const dist = if (r_row < h_tri / 2) r_row else (h_tri - 1 - r_row);
                safeFillRect(canvas, x +| s / 4, top_y +| r_row, @max(dist * 2 + 2, 2), 1, fg);
            }
        },
        .pause => {
            const bw: u16 = @max(s / 5, 4);
            const bh: u16 = s * 2 / 3;
            const py: u16 = y +| (s -| bh) / 2;
            fillRoundedRect(canvas, x +| s / 4, py, bw, bh, 2, fg);
            fillRoundedRect(canvas, x +| s -| s / 4 -| bw, py, bw, bh, 2, fg);
        },
        .prev => {
            const bh: u16 = s * 3 / 5;
            const py: u16 = y +| (s -| bh) / 2;
            safeFillRect(canvas, x +| s / 5, py, 4, bh, fg);
            var r_row: u16 = 0;
            while (r_row < bh) : (r_row += 1) {
                const dist = if (r_row < bh / 2) r_row else (bh - 1 - r_row);
                const w_tri: u16 = @max(dist + 2, 2);
                safeFillRect(canvas, x +| s * 4 / 5 -| w_tri, py +| r_row, w_tri, 1, fg);
            }
        },
        .next => {
            const bh: u16 = s * 3 / 5;
            const py: u16 = y +| (s -| bh) / 2;
            safeFillRect(canvas, x +| s * 4 / 5 -| 4, py, 4, bh, fg);
            var r_row: u16 = 0;
            while (r_row < bh) : (r_row += 1) {
                const dist = if (r_row < bh / 2) r_row else (bh - 1 - r_row);
                safeFillRect(canvas, x +| s / 5, py +| r_row, @max(dist + 2, 2), 1, fg);
            }
        },
        .check => {
            var k: u16 = 0;
            while (k < s / 4) : (k += 1) {
                safeFillRect(canvas, x +| s / 5 +| k, y +| s / 2 +| k, 3, 3, fg);
            }
            var m: u16 = 0;
            while (m < s / 2) : (m += 1) {
                safeFillRect(canvas, x +| s * 9 / 20 +| m, y +| s * 3 / 4 -| m, 3, 3, fg);
            }
        },
    }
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
        drawTextEx(self, x, y, text, color, scale, false);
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

test "canvas4 audited 5x9 font descenders (g, j, p, q, y) and uppercase P vs lowercase p" {
    // Lowercase 'p', 'g', 'q', 'y' must sit at x-height (rows 0..1 empty) and descend into rows 7..8.
    for ([_]u8{ 'p', 'g', 'q', 'y' }) |ch| {
        const g = glyph5x9(ch);
        try std.testing.expectEqual(@as(u8, 0), g[0]);
        try std.testing.expectEqual(@as(u8, 0), g[1]);
        try std.testing.expect(g[7] != 0 or g[8] != 0);
    }
    // Lowercase 'j' has dot at row 0, blank row 1, and descender in rows 7..8.
    const gj = glyph5x9('j');
    try std.testing.expect(gj[0] != 0);
    try std.testing.expectEqual(@as(u8, 0), gj[1]);
    try std.testing.expect(gj[7] != 0 and gj[8] != 0);

    // Uppercase 'P' sits in cap height (rows 0..6) with zero descender in rows 7..8.
    const gP = glyph5x9('P');
    try std.testing.expect(gP[0] != 0);
    try std.testing.expectEqual(@as(u8, 0), gP[7]);
    try std.testing.expectEqual(@as(u8, 0), gP[8]);
    try std.testing.expect(!std.mem.eql(u8, &gP, &glyph5x9('p')));

    // Every printable non-space ASCII character renders at least 1 ink pixel.
    var ch: u8 = 0x21;
    while (ch <= 0x7E) : (ch += 1) {
        const g = glyph5x9(ch);
        var sum: u16 = 0;
        for (g) |row| sum += row;
        try std.testing.expect(sum > 0);
    }
}

test "canvas4 primitives, rounded cards, icons, sliders, toggles, clampRect, and utf8SafeLen" {
    var fb: [(160 * 120) / 2]u8 = undefined;
    var canvas = Canvas.init(160, 120, &fb);
    canvas.clear(WHITE);
    const crc_clear = canvas.crc32();

    drawCard(&canvas, 8, 8, 144, 104, 12, PAPER_WARM, BLACK, 2, true);
    drawTextBold(&canvas, 16, 16, "peeped upon", BLACK, 2);
    drawPill(&canvas, 16, 44, 80, 24, "SYNC", true, BLACK, WHITE, 1);
    drawSlider(&canvas, 16, 76, 120, 24, 60, BLACK, WHITE, PAPER_TINT);
    drawIcon(&canvas, .book, 112, 40, 28, BLACK, PAPER_WARM);
    try std.testing.expect(crc_clear != canvas.crc32());
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    var gray8: [16]u8 = .{ 0x00, 0x40, 0x80, 0xC0, 0xF0, 0x20, 0x60, 0xA0, 0xE0, 0x10, 0x50, 0x90, 0xD0, 0x30, 0x70, 0xB0 };
    canvas.blitGray8(.{ .x = 8, .y = 18, .w = 4, .h = 4 }, &gray8, 4);
    try std.testing.expectEqual(@as(u4, 0), canvas.getPixel(8, 18));
    try std.testing.expectEqual(@as(u4, 4), canvas.getPixel(9, 18));

    const cl = clampRect(.{ .x = 60, .y = 30, .w = 20, .h = 20 }, 64, 32);
    try std.testing.expectEqual(@as(u16, 4), cl.w);
    try std.testing.expectEqual(@as(u16, 2), cl.h);
    try std.testing.expectEqual(@as(usize, 2), utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), utf8SafeLen("hi\xE2\x82\xAC"));
}
