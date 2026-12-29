//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding 4-bit antialiased RLE font renderer, UTF-8 decoder with real
//! Latin-1 Extended diacritic rendering, optional paged CJK/multilingual atlas
//! fallback, measurement, alignment, and word-wrapping engine for `ui_gfx`.

const std = @import("std");
const surface = @import("surface.zig");
const font_data = @import("font_data.zig");
const cjk_atlas = @import("cjk_atlas.zig");

pub const FontId = font_data.FontId;
pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;

pub const TextAlign = enum(u8) { left, center, right };

const fallback_qmark_idx: u8 = '?' - 0x20;

var attached_cjk_atlas: ?*cjk_atlas.CjkAtlas = null;

/// Attaches a caller-owned paged `CjkAtlas` for transparent fallback rendering
/// and measurement of Unicode codepoints `>= U+0100` outside the embedded pack.
pub fn attachCjkAtlas(atlas: *cjk_atlas.CjkAtlas) void {
    attached_cjk_atlas = atlas;
}

/// Detaches any active `CjkAtlas` so non-embedded codepoints fall back to `'?'`.
pub fn detachCjkAtlas() void {
    attached_cjk_atlas = null;
}

/// Returns the currently attached `CjkAtlas`, if any.
pub fn attachedCjkAtlas() ?*cjk_atlas.CjkAtlas {
    return attached_cjk_atlas;
}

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

/// Copies `src` into `dst`, truncating cleanly on a UTF-8 codepoint boundary.
/// Supports arbitrary buffer sizes without `u8` overflow.
pub fn copyUtf8TruncUsize(dst: []u8, src: []const u8) usize {
    const safe_n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return safe_n;
}

/// Copies `src` into `dst` (capped at 255 bytes) truncating cleanly on a UTF-8
/// codepoint boundary so callers with `u8` length fields never trap on overflow.
pub fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const max_len = @min(dst.len, std.math.maxInt(u8));
    return @intCast(copyUtf8TruncUsize(dst[0..max_len], src));
}

const Utf8CodepointIter = struct {
    text: []const u8,
    idx: usize = 0,

    fn next(self: *Utf8CodepointIter) ?u21 {
        if (self.idx >= self.text.len) return null;
        const b = self.text[self.idx];
        if (b < 0x80) {
            self.idx += 1;
            return if (b == '\n') '\n' else if (b >= 0x20 and b <= 0x7E) b else ' ';
        }
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch {
            self.idx += 1;
            return '?';
        };
        if (self.idx + seq_len > self.text.len) {
            self.idx = self.text.len;
            return '?';
        }
        const cp = std.unicode.utf8Decode(self.text[self.idx .. self.idx + seq_len]) catch {
            self.idx += 1;
            return '?';
        };
        self.idx += seq_len;
        if (cp == 0x00A0) return ' ';
        return cp;
    }
};

/// Returns the natural line height in pixels for `font`.
pub fn lineHeight(font: FontId) u16 {
    return font_data.faceHeader(font).line_height;
}

/// Returns the ascent (top-of-line to baseline) in pixels for `font`.
pub fn ascent(font: FontId) u16 {
    return font_data.faceHeader(font).ascent;
}

fn codepointAdvance(font: FontId, cp: u21) u8 {
    if (font_data.lookupEmbedded(cp)) |res| {
        return switch (res) {
            .direct => |idx| font_data.glyphMeta(font, idx).advance,
            .composite => |c| font_data.glyphMeta(font, c.base_idx).advance,
        };
    }
    if (cp >= 0x0100) {
        if (attached_cjk_atlas) |atlas| {
            if (atlas.lookup(@intCast(cp))) |g| return g.meta.advance;
        }
    }
    return font_data.glyphMeta(font, fallback_qmark_idx).advance;
}

/// Measures the exact horizontal advance width in pixels of UTF-8 `text` up to newline.
pub fn measureText(font: FontId, text: []const u8) u16 {
    var it = Utf8CodepointIter{ .text = text };
    var total: u32 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        total += codepointAdvance(font, cp);
    }
    return @intCast(@min(total, std.math.maxInt(u16)));
}

inline fn emitAlphaPixel(surf: *Surface, px: i32, py: i32, alpha4: u4, fg: Color, bg: Color, overlay: bool) void {
    if (alpha4 == 0 or px < 0 or py < 0) return;
    if (px >= surf.width() or py >= surf.height()) return;
    const ux: u16 = @intCast(px);
    const uy: u16 = @intCast(py);
    if (alpha4 == 15) {
        surf.setPixelUncheckedDirty(ux, uy, fg);
    } else {
        // Map 4-bit alpha 1..14 to 1..15 coverage out of 16.
        const cov: u5 = @intCast(@as(u8, alpha4) + (if (alpha4 >= 8) @as(u8, 1) else 0));
        const dst_bg = if (overlay) surf.getPixel(ux, uy) else bg;
        surf.blendPixelCov16(ux, uy, fg, dst_bg, cov);
    }
}

fn blitRle4(
    surf: *Surface,
    rle: []const u8,
    width: u8,
    height: u8,
    gx0: i32,
    gy0: i32,
    fg: Color,
    bg: Color,
    overlay: bool,
) void {
    if (width == 0 or height == 0) return;
    const sw: i32 = surf.width();
    const sh: i32 = surf.height();
    if (gx0 >= sw or gy0 >= sh or gx0 + width <= 0 or gy0 + height <= 0) return;

    const total: usize = @as(usize, width) * height;
    const gw: usize = width;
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
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, 15, fg, bg, overlay);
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
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, a4, fg, bg, overlay);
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
                emitAlphaPixel(surf, gx0 + rx, gy0 + ry, a4, fg, bg, overlay);
            }
        }
    }

    const dx0: u16 = @intCast(@max(gx0, 0));
    const dy0: u16 = @intCast(@max(gy0, 0));
    const dx1: u16 = @intCast(@min(gx0 + width, sw));
    const dy1: u16 = @intCast(@min(gy0 + height, sh));
    if (dx1 > dx0 and dy1 > dy0) surf.markDirtyLocal(Rect.init(dx0, dy0, dx1 - dx0, dy1 - dy0));
}

fn drawDirectGlyph(surf: *Surface, font: FontId, pen_x: i32, top_y: i32, glyph_idx: u8, fg: Color, bg: Color) u8 {
    const meta = font_data.glyphMeta(font, glyph_idx);
    if (meta.width > 0 and meta.height > 0) {
        const rle = font_data.glyphRleBytes(font, meta);
        blitRle4(surf, rle, meta.width, meta.height, pen_x + meta.x_off, top_y + meta.y_off, fg, bg, false);
    }
    return meta.advance;
}

fn drawCodepoint(surf: *Surface, font: FontId, pen_x: i32, top_y: i32, cp: u21, fg: Color, bg: Color) u8 {
    if (font_data.lookupEmbedded(cp)) |res| {
        switch (res) {
            .direct => |idx| return drawDirectGlyph(surf, font, pen_x, top_y, idx, fg, bg),
            .composite => |c| {
                const adv = drawDirectGlyph(surf, font, pen_x, top_y, c.base_idx, fg, bg);
                const mark_meta = font_data.glyphMeta(font, c.mark_idx);
                if (mark_meta.width > 0 and mark_meta.height > 0) {
                    const m_off = font_data.compositeMarkOffset(font, c.comp_idx);
                    const rle = font_data.glyphRleBytes(font, mark_meta);
                    blitRle4(
                        surf,
                        rle,
                        mark_meta.width,
                        mark_meta.height,
                        pen_x + m_off.x_off,
                        top_y + m_off.y_off,
                        fg,
                        bg,
                        true,
                    );
                }
                return adv;
            },
        }
    }
    if (cp >= 0x0100) {
        if (attached_cjk_atlas) |atlas| {
            if (atlas.header()) |hdr| {
                if (atlas.lookup(@intCast(cp))) |g| {
                    if (g.meta.width > 0 and g.meta.height > 0) {
                        const baseline_shift: i32 = @as(i32, font_data.faceHeader(font).ascent) - @as(i32, hdr.ascent);
                        blitRle4(
                            surf,
                            g.rle_bytes,
                            g.meta.width,
                            g.meta.height,
                            pen_x + g.meta.x_off,
                            top_y + baseline_shift + g.meta.y_off,
                            fg,
                            bg,
                            false,
                        );
                    }
                    return g.meta.advance;
                }
            }
        }
    }
    return drawDirectGlyph(surf, font, pen_x, top_y, fallback_qmark_idx, fg, bg);
}

/// Draws single-line 4-bit antialiased text at `(x, y)` (top of line box).
pub fn drawText(surf: *Surface, font: FontId, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    var it = Utf8CodepointIter{ .text = text };
    var px: i32 = x;
    const sw: i32 = surf.width();
    while (it.next()) |cp| {
        if (cp == '\n' or px >= sw) break;
        px += drawCodepoint(surf, font, px, y, cp, fg, bg);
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
    var it = Utf8CodepointIter{ .text = text };
    var px: i32 = x;
    var used: u16 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        const adv: u16 = codepointAdvance(font, cp);
        if (used +| adv > limit) break;
        px += drawCodepoint(surf, font, px, y, cp, fg, bg);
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

/// Draws single-line AA text aligned inside `rect` (vertically centered with optical
/// ascent/descent compensation so ALL-CAPS pill labels sit dead-center, elided with ellipsis).
pub fn drawTextAligned(surf: *Surface, font: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    if (rect.isEmpty() or text.len == 0) return;
    const hdr = font_data.faceHeader(font);
    const lh = hdr.line_height;
    const descent: u16 = lh -| hdr.ascent;
    const ty: i32 = if (rect.h > lh) blk: {
        const slack = rect.h - lh;
        const opt_shift: u16 = @min((descent +| 2) / 3, (slack +| 1) / 2);
        break :blk @as(i32, rect.y) + @as(i32, slack / 2) + @as(i32, opt_shift);
    } else rect.y;
    drawTextClipped(surf, font, alignX(rect, measureText(font, text), align_h), ty, rect.w, text, fg, bg);
}

/// Word-wraps and draws AA text inside `rect`, eliding vertical overflow with ellipsis.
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
    s1.clear(Color.white);
    s2.clear(Color.white);
    drawText(&s1, .serif_24, 8, 12, sample, Color.black, Color.white);
    drawText(&s2, .serif_24, 8, 12, ascii_fallback, Color.black, Color.white);
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s1.oob_writes);
}

test "font renders real Western European Latin-1 diacritics and Euro without ASCII folding" {
    // Inverted !, guillemets, degree, inverted ?, Euro, and Latin-1 accented letters.
    const accented = "\xC2\xA1Caf\xC3\xA9 \xC2\xAB12\xC2\xB0C\xC2\xBB \xC2\xBF9\xE2\x82\xAC? \xC3\x80\xC3\x87\xC3\x91\xC3\x9F\xC3\xB1\xC3\xBC\xC3\xBF";
    const folded = "!Cafe <<12*C>> ?9E? ACN?nuy";

    var fb1: [(480 * 64) / 2]u8 = undefined;
    var fb2: [(480 * 64) / 2]u8 = undefined;
    var s1 = Surface.init(480, 64, &fb1, .gray4);
    var s2 = Surface.init(480, 64, &fb2, .gray4);
    s1.clear(Color.white);
    s2.clear(Color.white);

    drawText(&s1, .serif_24, 8, 12, accented, Color.black, Color.white);
    drawText(&s2, .serif_24, 8, 12, folded, Color.black, Color.white);
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s1.oob_writes);

    // Individual diacritic check: 'e' with acute (U+00E9) renders strictly more ink than 'e'.
    var fb_e: [(48 * 48) / 2]u8 = undefined;
    var fb_ea: [(48 * 48) / 2]u8 = undefined;
    var se = Surface.init(48, 48, &fb_e, .gray4);
    var sea = Surface.init(48, 48, &fb_ea, .gray4);
    se.clear(Color.white);
    sea.clear(Color.white);
    drawText(&se, .serif_28, 8, 8, "e", Color.black, Color.white);
    drawText(&sea, .serif_28, 8, 8, "\xC3\xA9", Color.black, Color.white);
    try std.testing.expect(se.crc32() != sea.crc32());

    // Sharp-s (U+00DF) and Euro (U+20AC) are distinct from '?'.
    var fb_q: [(48 * 48) / 2]u8 = undefined;
    var fb_ss: [(48 * 48) / 2]u8 = undefined;
    var fb_eu: [(48 * 48) / 2]u8 = undefined;
    var sq = Surface.init(48, 48, &fb_q, .gray4);
    var sss = Surface.init(48, 48, &fb_ss, .gray4);
    var seu = Surface.init(48, 48, &fb_eu, .gray4);
    sq.clear(Color.white);
    sss.clear(Color.white);
    seu.clear(Color.white);
    drawText(&sq, .sans_24, 8, 8, "?", Color.black, Color.white);
    drawText(&sss, .sans_24, 8, 8, "\xC3\x9F", Color.black, Color.white);
    drawText(&seu, .sans_24, 8, 8, "\xE2\x82\xAC", Color.black, Color.white);
    try std.testing.expect(sss.crc32() != sq.crc32());
    try std.testing.expect(seu.crc32() != sq.crc32());
}

test "font transparently falls back to attached CjkAtlas for >= U+0100 and reverts to '?' when detached" {
    detachCjkAtlas();
    defer detachCjkAtlas();

    // U+65E5 U+672C (Nihon) + U+3042 (Hiragana a)
    const jp = "\xE6\x97\xA5\xE6\x9C\xAC\xE3\x81\x82";
    const q3 = "???";

    // Without atlas mounted, measurement and pixels match '???'.
    try std.testing.expectEqual(measureText(.serif_24, q3), measureText(.serif_24, jp));
    var fb_no: [(160 * 48) / 2]u8 = undefined;
    var fb_q: [(160 * 48) / 2]u8 = undefined;
    var s_no = Surface.init(160, 48, &fb_no, .gray4);
    var s_q = Surface.init(160, 48, &fb_q, .gray4);
    s_no.clear(Color.white);
    s_q.clear(Color.white);
    drawText(&s_no, .serif_24, 6, 8, jp, Color.black, Color.white);
    drawText(&s_q, .serif_24, 6, 8, q3, Color.black, Color.white);
    try std.testing.expectEqual(s_q.crc32(), s_no.crc32());

    // Build compact UIGC v1 atlas containing U+3042, U+65E5, U+672C (sorted).
    var buf: [512]u8 = undefined;
    const cps = [_]u32{ 0x3042, 0x65E5, 0x672C };
    const rle = [_]u8{ 0x47, 0x40, 0x05, 0x40, 0x40, 0x05, 0x40, 0x47 }; // 8x4 = 32 px
    const idx_off: u32 = cjk_atlas.HEADER_SIZE;
    const blob_off: u32 = idx_off + @as(u32, @intCast(cps.len * cjk_atlas.INDEX_ENTRY_SIZE));
    const blob_size: u32 = @intCast(cps.len * rle.len);
    @memcpy(buf[0..4], &cjk_atlas.MAGIC);
    buf[4] = cjk_atlas.VERSION;
    buf[5] = 24;
    buf[6] = 20;
    buf[7] = 4;
    buf[8] = 24;
    buf[9] = 0;
    std.mem.writeInt(u16, buf[10..12], 0, .little);
    std.mem.writeInt(u32, buf[12..16], cps.len, .little);
    std.mem.writeInt(u32, buf[16..20], idx_off, .little);
    std.mem.writeInt(u32, buf[20..24], blob_off, .little);
    std.mem.writeInt(u32, buf[24..28], blob_size, .little);
    std.mem.writeInt(u32, buf[28..32], cjk_atlas.crc32Ieee(buf[0..28]), .little);
    for (cps, 0..) |cp, i| {
        const ioff = idx_off + i * cjk_atlas.INDEX_ENTRY_SIZE;
        const doff: u32 = @intCast(i * rle.len);
        std.mem.writeInt(u32, buf[ioff..][0..4], cp, .little);
        std.mem.writeInt(u32, buf[ioff + 4 ..][0..4], doff, .little);
        std.mem.writeInt(u16, buf[ioff + 8 ..][0..2], rle.len, .little);
        buf[ioff + 10] = 8;
        buf[ioff + 11] = 4;
        buf[ioff + 12] = 2;
        buf[ioff + 13] = 8;
        buf[ioff + 14] = 22;
        buf[ioff + 15] = 0;
        @memcpy(buf[blob_off + doff .. blob_off + doff + rle.len], &rle);
    }

    const reader = cjk_atlas.SliceReader.init(buf[0 .. blob_off + blob_size]);
    var atlas = cjk_atlas.CjkAtlas.init();
    try atlas.mount(reader.hook());
    attachCjkAtlas(&atlas);
    try std.testing.expect(attachedCjkAtlas() != null);

    // Measure uses atlas advances (3 * 22 = 66 px), draw produces distinct non-blank pixels.
    try std.testing.expectEqual(@as(u16, 66), measureText(.serif_24, jp));
    var fb_yes: [(160 * 48) / 2]u8 = undefined;
    var s_yes = Surface.init(160, 48, &fb_yes, .gray4);
    s_yes.clear(Color.white);
    const crc_blank = s_yes.crc32();
    drawText(&s_yes, .serif_24, 6, 8, jp, Color.black, Color.white);
    try std.testing.expect(s_yes.crc32() != crc_blank);
    try std.testing.expect(s_yes.crc32() != s_q.crc32());
    try std.testing.expectEqual(@as(u32, 0), s_yes.oob_writes);

    // Detach cleanly restores '?' fallback.
    detachCjkAtlas();
    try std.testing.expect(attachedCjkAtlas() == null);
    try std.testing.expectEqual(measureText(.serif_24, q3), measureText(.serif_24, jp));
}

test "copyUtf8Trunc handles >255-byte buffers without u8 overflow and respects UTF-8 boundaries" {
    var src: [320]u8 = @splat('a');
    var dst: [320]u8 = @splat(0);

    // Empty inputs and short ASCII copy.
    try std.testing.expectEqual(@as(u8, 0), copyUtf8Trunc(dst[0..0], src[0..10]));
    try std.testing.expectEqual(@as(u8, 0), copyUtf8Trunc(&dst, ""));
    try std.testing.expectEqual(@as(u8, 5), copyUtf8Trunc(dst[0..5], "hello world"));
    try std.testing.expectEqualStrings("hello", dst[0..5]);

    // >255-byte buffer caps at 255 instead of trapping on @intCast(u8).
    try std.testing.expectEqual(@as(u8, 255), copyUtf8Trunc(&dst, &src));
    try std.testing.expectEqualStrings(src[0..255], dst[0..255]);

    // Full-width copyUtf8TruncUsize preserves >255 bytes cleanly.
    try std.testing.expectEqual(@as(usize, 320), copyUtf8TruncUsize(&dst, &src));
    try std.testing.expectEqualStrings(&src, &dst);

    // 2-byte UTF-8 sequence (U+00E9) straddling byte 255 truncates to 254.
    @memset(&src, 'b');
    src[254] = 0xC3;
    src[255] = 0xA9;
    try std.testing.expectEqual(@as(u8, 254), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..254]));
    try std.testing.expectEqual(@as(usize, 320), copyUtf8TruncUsize(&dst, &src));

    // 3-byte UTF-8 sequence (U+20AC) straddling byte 255 truncates to 253.
    @memset(&src, 'c');
    src[253] = 0xE2;
    src[254] = 0x82;
    src[255] = 0xAC;
    try std.testing.expectEqual(@as(u8, 253), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..253]));

    // 4-byte UTF-8 sequence (U+1F600) straddling byte 255 truncates to 252.
    @memset(&src, 'd');
    src[252] = 0xF0;
    src[253] = 0x9F;
    src[254] = 0x98;
    src[255] = 0x80;
    try std.testing.expectEqual(@as(u8, 252), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..252]));

    // Exact multi-byte completion ending at byte 255 keeps all 255 bytes.
    @memset(&src, 'e');
    src[252] = 0xE2;
    src[253] = 0x82;
    src[254] = 0xAC;
    try std.testing.expectEqual(@as(u8, 255), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..255]));
}
