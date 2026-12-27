//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding 4-bit antialiased RLE font renderer, UTF-8 punctuation/accent folder,
//! measurement, alignment, and word-wrapping engine for `ui_gfx`.

const std = @import("std");
const surface = @import("surface.zig");
const font_data = @import("font_data.zig");

pub const FontId = font_data.FontId;
pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;

pub const TextAlign = enum(u8) { left, center, right };

const MIDDLE_DOT_CODE: u8 = 0x7F;
const LSQUO_CODE: u8 = 0x80;
const RSQUO_CODE: u8 = 0x81;
const LDQUO_CODE: u8 = 0x82;
const RDQUO_CODE: u8 = 0x83;
const NDASH_CODE: u8 = 0x84;
const MDASH_CODE: u8 = 0x85;
const HELLIP_CODE: u8 = 0x86;
const MAX_GLYPH_CODE: u8 = HELLIP_CODE;
const LATIN1_FOLD: *const [64]u8 = "AAAAAA?CEEEEIIII?NOOOOO?OUUUUY??aaaaaa?ceeeeiiii?nooooo?ouuuuy?y";

/// Returns the longest prefix length `<= slice.len` that does not split a UTF-8 codepoint.
pub fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) : (cont += 1) end -= 1;
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    return if (expected <= slice.len - (end - 1)) slice.len else end - 1;
}

/// Copies `src` into `dst` truncating cleanly on a UTF-8 codepoint boundary.
pub fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const safe_n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return @intCast(safe_n);
}

const Utf8FoldIter = struct {
    text: []const u8,
    idx: usize = 0,

    fn next(self: *Utf8FoldIter) ?u8 {
        if (self.idx >= self.text.len) return null;
        const b = self.text[self.idx];
        if (b < 0x80) {
            self.idx += 1;
            return if (b == '\n') '\n' else if (b >= 0x20 and b <= 0x7E) b else ' ';
        }
        if ((b == 0xC2 or b == 0xC3) and self.idx + 1 < self.text.len) {
            const b1 = self.text[self.idx + 1];
            self.idx += 2;
            if (b == 0xC2) return if (b1 == 0xA0) ' ' else if (b1 == 0xB7) MIDDLE_DOT_CODE else if (b1 == 0xB0) '*' else '-';
            return if (b1 >= 0x80 and b1 <= 0xBF) LATIN1_FOLD[b1 - 0x80] else '?';
        }
        if (b == 0xE2 and self.idx + 2 < self.text.len and self.text[self.idx + 1] == 0x80) {
            const b2 = self.text[self.idx + 2];
            self.idx += 3;
            return switch (b2) {
                0x93 => NDASH_CODE,
                0x94 => MDASH_CODE,
                0x98 => LSQUO_CODE,
                0x99 => RSQUO_CODE,
                0x9C => LDQUO_CODE,
                0x9D => RDQUO_CODE,
                0xA2 => MIDDLE_DOT_CODE,
                0xA6 => HELLIP_CODE,
                else => ' ',
            };
        }
        self.idx += @min(std.unicode.utf8ByteSequenceLength(b) catch 1, self.text.len - self.idx);
        return '?';
    }
};

inline fn codeToGlyphIdx(ch: u8) u8 {
    return if (ch >= 0x20 and ch <= MAX_GLYPH_CODE) ch - 0x20 else '?' - 0x20;
}

/// Returns the natural line height in pixels for `font`.
pub fn lineHeight(font: FontId) u16 {
    return font_data.faceHeader(font).line_height;
}

/// Returns the ascent (top-of-line to baseline) in pixels for `font`.
pub fn ascent(font: FontId) u16 {
    return font_data.faceHeader(font).ascent;
}

/// Measures the exact horizontal advance width in pixels of UTF-8 `text` up to newline.
pub fn measureText(font: FontId, text: []const u8) u16 {
    var it = Utf8FoldIter{ .text = text };
    var total: u32 = 0;
    while (it.next()) |ch| {
        if (ch == '\n') break;
        total += font_data.glyphMeta(font, codeToGlyphIdx(ch)).advance;
    }
    return @intCast(@min(total, std.math.maxInt(u16)));
}

inline fn emitAlphaPixel(surf: *Surface, px: i32, py: i32, alpha4: u4, fg: Color, bg: Color) void {
    if (alpha4 == 0 or px < 0 or py < 0) return;
    if (px >= surf.width() or py >= surf.height()) return;
    const ux: u16 = @intCast(px);
    const uy: u16 = @intCast(py);
    if (alpha4 == 15) {
        surf.setPixelUncheckedDirty(ux, uy, fg);
    } else {
        // Map 4-bit alpha 1..14 to 1..15 coverage out of 16.
        const cov: u5 = @intCast(@as(u8, alpha4) + (if (alpha4 >= 8) @as(u8, 1) else 0));
        surf.blendPixelCov16(ux, uy, fg, bg, cov);
    }
}

fn drawGlyph(surf: *Surface, font: FontId, pen_x: i32, top_y: i32, ch: u8, fg: Color, bg: Color) u8 {
    const meta = font_data.glyphMeta(font, codeToGlyphIdx(ch));
    if (meta.width == 0 or meta.height == 0) return meta.advance;

    const gx0: i32 = pen_x + meta.x_off;
    const gy0: i32 = top_y + meta.y_off;
    const sw: i32 = surf.width();
    const sh: i32 = surf.height();
    if (gx0 >= sw or gy0 >= sh or gx0 + meta.width <= 0 or gy0 + meta.height <= 0) {
        return meta.advance;
    }

    const rle = font_data.glyphRleBytes(font, meta);
    const total: usize = @as(usize, meta.width) * meta.height;
    const gw: usize = meta.width;
    var pixel_i: usize = 0;
    var pos: usize = 0;

    while (pixel_i < total and pos < rle.len) {
        const b = rle[pos];
        pos += 1;
        const tag = b >> 6;
        if (tag == 0) {
            pixel_i += @as(usize, b & 0x3F) + 1;
        } else if (tag == 1) {
            const cnt: usize = @as(usize, b & 0x3F) + 1;
            var k: usize = 0;
            while (k < cnt and pixel_i < total) : ({
                k += 1;
                pixel_i += 1;
            }) {
                const rx: i32 = @intCast(pixel_i % gw);
                const ry: i32 = @intCast(pixel_i / gw);
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, 15, fg, bg);
            }
        } else if (tag == 3) {
            const cnt: usize = @as(usize, (b >> 4) & 0x03) + 1;
            const a4: u4 = @truncate(b & 0x0F);
            var k: usize = 0;
            while (k < cnt and pixel_i < total) : ({
                k += 1;
                pixel_i += 1;
            }) {
                const rx: i32 = @intCast(pixel_i % gw);
                const ry: i32 = @intCast(pixel_i / gw);
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, a4, fg, bg);
            }
        } else {
            const cnt: usize = @as(usize, b & 0x3F) + 1;
            var cur_byte: u8 = 0;
            var k: usize = 0;
            while (k < cnt and pixel_i < total) : ({
                k += 1;
                pixel_i += 1;
            }) {
                const a4: u4 = if ((k & 1) == 0) blk: {
                    if (pos >= rle.len) break :blk 0;
                    cur_byte = rle[pos];
                    pos += 1;
                    break :blk @truncate(cur_byte >> 4);
                } else @truncate(cur_byte & 0x0F);
                const rx: i32 = @intCast(pixel_i % gw);
                const ry: i32 = @intCast(pixel_i / gw);
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, a4, fg, bg);
            }
        }
    }

    const dx0: u16 = @intCast(@max(gx0, 0));
    const dy0: u16 = @intCast(@max(gy0, 0));
    const dx1: u16 = @intCast(@min(gx0 + meta.width, sw));
    const dy1: u16 = @intCast(@min(gy0 + meta.height, sh));
    if (dx1 > dx0 and dy1 > dy0) surf.markDirtyLocal(Rect.init(dx0, dy0, dx1 - dx0, dy1 - dy0));
    return meta.advance;
}

/// Draws single-line 4-bit antialiased text at `(x, y)` (top of line box).
pub fn drawText(surf: *Surface, font: FontId, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    var it = Utf8FoldIter{ .text = text };
    var px: i32 = x;
    const sw: i32 = surf.width();
    while (it.next()) |ch| {
        if (ch == '\n' or px >= sw) break;
        px += drawGlyph(surf, font, px, y, ch, fg, bg);
    }
}

fn drawTextClipped(surf: *Surface, font: FontId, x: i32, y: i32, max_w: u16, text: []const u8, fg: Color, bg: Color) void {
    if (max_w == 0 or text.len == 0) return;
    if (measureText(font, text) <= max_w) {
        drawText(surf, font, x, y, text, fg, bg);
        return;
    }
    const ell_w = measureText(font, "\xE2\x80\xA6");
    const limit: u16 = if (max_w > ell_w) max_w - ell_w else max_w;
    var it = Utf8FoldIter{ .text = text };
    var px: i32 = x;
    var used: u16 = 0;
    while (it.next()) |ch| {
        if (ch == '\n') break;
        const adv: u16 = font_data.glyphMeta(font, codeToGlyphIdx(ch)).advance;
        if (used +| adv > limit) break;
        px += drawGlyph(surf, font, px, y, ch, fg, bg);
        used = used +| adv;
    }
    if (max_w >= ell_w) drawText(surf, font, px, y, "\xE2\x80\xA6", fg, bg);
}

inline fn alignX(r: Rect, content_w: u16, align_h: TextAlign) i32 {
    const cw = @min(content_w, r.w);
    return switch (align_h) {
        .left => r.x,
        .center => r.x +| (r.w -| cw) / 2,
        .right => r.x +| (r.w -| cw),
    };
}

/// Draws single-line AA text aligned inside `rect` (vertically centered, elided with `...`).
pub fn drawTextAligned(surf: *Surface, font: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    if (rect.isEmpty() or text.len == 0) return;
    const lh = lineHeight(font);
    const ty: i32 = if (rect.h > lh) @as(i32, rect.y) + @as(i32, (rect.h - lh) / 2) else rect.y;
    drawTextClipped(surf, font, alignX(rect, measureText(font, text), align_h), ty, rect.w, text, fg, bg);
}

/// Word-wraps and draws AA text inside `rect`, eliding vertical overflow with `...`.
/// Returns the number of lines rendered.
pub fn drawTextWrapped(surf: *Surface, font: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color, line_gap: u16) u16 {
    const lh = lineHeight(font);
    const step = lh +| line_gap;
    if (rect.w == 0 or rect.h < lh or text.len == 0) return 0;

    var cur_y: u16 = rect.y;
    var lines: u16 = 0;
    var pos: usize = 0;
    while (pos < text.len and cur_y +| lh <= rect.y +| rect.h) {
        if (lines > 0) while (pos < text.len and text[pos] == ' ') : (pos += 1) {};
        if (pos >= text.len) break;
        if (text[pos] == '\n') {
            pos += 1;
            cur_y = cur_y +| step;
            lines += 1;
            continue;
        }
        const start = pos;
        var last_sp = start;
        var scan = start;
        var fit = start;
        while (scan < text.len and text[scan] != '\n') {
            const nxt = @min(scan + (std.unicode.utf8ByteSequenceLength(text[scan]) catch 1), text.len);
            if (measureText(font, text[start..nxt]) > rect.w) break;
            fit = nxt;
            if (text[scan] == ' ') last_sp = scan;
            scan = nxt;
        }
        var end = if (scan < text.len and text[scan] != '\n' and last_sp > start) last_sp else @max(fit, @min(start + (std.unicode.utf8ByteSequenceLength(text[start]) catch 1), text.len));
        const next_pos = if (scan < text.len and text[scan] == '\n') scan + 1 else if (scan < text.len and last_sp > start) last_sp + 1 else end;
        while (end > start and text[end - 1] == ' ') : (end -= 1) {}
        var rem = next_pos;
        while (rem < text.len and (text[rem] == ' ' or text[rem] == '\n')) : (rem += 1) {}
        if (cur_y +| step +| lh > rect.y +| rect.h and rem < text.len) {
            drawTextClipped(surf, font, rect.x, cur_y, rect.w, text[start..text.len], fg, bg);
            return lines + 1;
        }
        const slice = text[start..end];
        drawText(surf, font, alignX(rect, measureText(font, slice), align_h), cur_y, slice, fg, bg);
        lines += 1;
        cur_y = cur_y +| step;
        pos = next_pos;
    }
    return lines;
}

test "font decodes and renders baked UTF-8 typographic punctuation across all 4 serif sizes" {
    const sample = "\xE2\x80\x9CWait\xE2\x80\x94don\xE2\x80\x99t go\xE2\x80\xA6\xE2\x80\x9D \xE2\x80\x98a\xE2\x80\x93b\xE2\x80\x99 \xC2\xB7 end";
    const ascii_fallback = "\"Wait--don't go...\" 'a-b' . end";
    const serifs = [_]FontId{ .serif_20, .serif_24, .serif_28, .serif_34 };

    var prev_w: u16 = 0;
    for (serifs) |fid| {
        const w = measureText(fid, sample);
        try std.testing.expect(w > prev_w);
        prev_w = w;

        // Real em-dash is strictly wider than ASCII hyphen and renders distinct pixels.
        try std.testing.expect(measureText(fid, "\xE2\x80\x94") > measureText(fid, "-"));
        try std.testing.expect(measureText(fid, "\xE2\x80\x93") > measureText(fid, "-"));
    }

    var fb1: [(360 * 64) / 2]u8 = undefined;
    var fb2: [(360 * 64) / 2]u8 = undefined;
    var s1 = Surface.init(360, 64, &fb1, .gray4);
    var s2 = Surface.init(360, 64, &fb2, .gray4);
    s1.clear(Color.WHITE);
    s2.clear(Color.WHITE);
    drawText(&s1, .serif_24, 8, 12, sample, Color.BLACK, Color.WHITE);
    drawText(&s2, .serif_24, 8, 12, ascii_fallback, Color.BLACK, Color.WHITE);
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s1.oob_writes);
}
