//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap EPUB3 `<ruby>` / `<rb>` / `<rt>` / `<rp>` furigana annotation span
//! parser, layout geometry calculator (~0.45x font size above base in horizontal
//! mode or right of base in vertical-rl mode with Show/Hide toggle), and clean
//! base-text extractor for in-book kanji search.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const opf_mod = @import("epub_opf.zig");

pub const max_ruby_text_bytes: usize = 48;
pub const max_ruby_base_bytes: usize = 48;
pub const max_page_ruby_runs: usize = 64;

pub const RubyRun = struct {
    /// 0-based line (horizontal) or column (vertical-rl) index within the page/stream.
    line_index: u16 = 0,
    /// Byte offset of base text inside `ReflowLine.text()` (or cell index in vertical column).
    line_byte_start: u8 = 0,
    /// Byte length of base text inside `ReflowLine.text()` (or cell count in vertical column).
    line_byte_len: u8 = 0,
    /// Source XHTML byte offsets for deterministic bookmark/search alignment.
    src_start_byte: u32 = 0,
    src_end_byte: u32 = 0,
    base_buf: [max_ruby_base_bytes]u8 = @splat(0),
    base_len: u8 = 0,
    rt_buf: [max_ruby_text_bytes]u8 = @splat(0),
    rt_len: u8 = 0,

    pub fn baseText(self: *const RubyRun) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    pub fn rubyText(self: *const RubyRun) []const u8 {
        return self.rt_buf[0..self.rt_len];
    }
};

pub const RubySink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, run: *const RubyRun) void,

    pub fn emit(self: RubySink, run: *const RubyRun) void {
        self.emit_fn(self.ctx, run);
    }
};

pub const RubyOrientation = enum(u8) {
    horizontal_top,
    vertical_right,
};

pub const RubyLayoutRect = struct {
    x: i16 = 0,
    y: i16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    font_size_pt: u8 = 0,
    visible: bool = false,
};

/// Computes furigana font size (~0.45x base font size, clamped to 7..18 pt).
pub fn rubyFontSizePt(base_font_pt: u8) u8 {
    const scaled: u16 = (@as(u16, base_font_pt) * 45 + 50) / 100;
    return @intCast(std.math.clamp(scaled, 7, 18));
}

/// Computes pixel placement for a `RubyRun` annotation relative to its base
/// glyph box in horizontal (above) or vertical-rl (to the right) mode.
pub fn computeRubyRect(
    base_x: i16,
    base_y: i16,
    base_w: u16,
    base_h: u16,
    rt_extent_px: u16,
    base_font_pt: u8,
    orientation: RubyOrientation,
    show_furigana: bool,
) RubyLayoutRect {
    if (!show_furigana or rt_extent_px == 0) return .{ .visible = false };
    const rpt = rubyFontSizePt(base_font_pt);
    const r_thick: u16 = @max(@as(u16, rpt) + 2, 8);
    return switch (orientation) {
        .horizontal_top => .{
            .x = base_x + @divTrunc(@as(i16, @intCast(base_w)) - @as(i16, @intCast(rt_extent_px)), 2),
            .y = base_y - @as(i16, @intCast(r_thick)) - 1,
            .w = rt_extent_px,
            .h = r_thick,
            .font_size_pt = rpt,
            .visible = true,
        },
        .vertical_right => .{
            .x = base_x + @as(i16, @intCast(base_w)) + 2,
            .y = base_y + @divTrunc(@as(i16, @intCast(base_h)) - @as(i16, @intCast(rt_extent_px)), 2),
            .w = r_thick,
            .h = rt_extent_px,
            .font_size_pt = rpt,
            .visible = true,
        },
    };
}

pub fn isRubyOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<ruby");
}

pub fn isRubyClose(tag: []const u8) bool {
    return startsWithTag(tag, "</ruby");
}

pub fn isRtOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<rt");
}

pub fn isRtClose(tag: []const u8) bool {
    return startsWithTag(tag, "</rt");
}

pub fn isRpOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<rp");
}

pub fn isRpClose(tag: []const u8) bool {
    return startsWithTag(tag, "</rp");
}

pub fn isRbTag(tag: []const u8) bool {
    return startsWithTag(tag, "<rb") or startsWithTag(tag, "</rb");
}

/// Strips XHTML markup, `<head>`/`<style>`/`<script>`, `<rp>...</rp>`, and
/// `<rt>...</rt>` furigana from `xhtml`, emitting clean base kanji prose into
/// `out_buf` (suitable for in-book search without mashed inline furigana).
pub fn stripRubyToPlainText(xhtml: []const u8, out_buf: []u8) usize {
    var out_i: usize = 0;
    var skip_depth: usize = 0;
    var i: usize = 0;

    while (i < xhtml.len and out_i < out_buf.len) {
        const b = xhtml[i];
        if (b == '<') {
            if (std.mem.startsWith(u8, xhtml[i..], "<!--")) {
                const rel = std.mem.indexOf(u8, xhtml[i + 4 ..], "-->") orelse break;
                i = i + 4 + rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, xhtml[i..], '>') orelse break;
            const tag = xhtml[i .. i + gt + 1];
            if ((isExcludedOpen(tag)) and !opf_mod.isSelfClosingTag(tag)) {
                skip_depth +|= 1;
            } else if (isExcludedClose(tag)) {
                if (skip_depth > 0) skip_depth -= 1;
            }
            i += gt + 1;
            continue;
        }
        if (skip_depth > 0) {
            i += 1;
            continue;
        }
        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi| {
                var dec_buf: [8]u8 = undefined;
                const dlen = opf_mod.decodeEntity(xhtml[i + 1 .. i + semi], &dec_buf);
                if (dlen > 0) {
                    const take = @min(dlen, out_buf.len - out_i);
                    @memcpy(out_buf[out_i .. out_i + take], dec_buf[0..take]);
                    out_i += take;
                    i += semi + 1;
                    continue;
                }
            }
        }
        out_buf[out_i] = b;
        out_i += 1;
        i += 1;
    }
    return ui_gfx.utf8SafeLen(out_buf[0..out_i]);
}

/// Extracts all structured `<ruby>` -> `<rt>` annotation spans from `xhtml`
/// (discarding `<rp>` fallbacks and decoding XML/HTML entities inside `<rt>`).
/// Supports single-pair, multi-pair, explicit `<rb>` markup, and group ruby.
pub fn extractRubyRunsFromXhtml(xhtml: []const u8, out_runs: []RubyRun) usize {
    var count: usize = 0;
    var in_ruby = false;
    var in_rt = false;
    var in_rp = false;
    var skip_depth: usize = 0;

    var cur = RubyRun{};
    var has_base = false;

    var i: usize = 0;
    while (i < xhtml.len) {
        const b = xhtml[i];
        if (b == '<') {
            if (std.mem.startsWith(u8, xhtml[i..], "<!--")) {
                const rel = std.mem.indexOf(u8, xhtml[i + 4 ..], "-->") orelse break;
                i = i + 4 + rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, xhtml[i..], '>') orelse break;
            const tag = xhtml[i .. i + gt + 1];
            const tag_end: u32 = @intCast(i + gt + 1);

            if ((startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script")) and !opf_mod.isSelfClosingTag(tag)) {
                skip_depth +|= 1;
            } else if (startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script")) {
                if (skip_depth > 0) skip_depth -= 1;
            } else if (skip_depth == 0) {
                if (isRubyOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                    in_ruby = true;
                    in_rt = false;
                    in_rp = false;
                    cur = .{ .src_start_byte = tag_end };
                    has_base = false;
                } else if (isRubyClose(tag)) {
                    if (in_ruby and has_base and cur.rt_len > 0 and count < out_runs.len) {
                        cur.src_end_byte = tag_end;
                        out_runs[count] = cur;
                        count += 1;
                    }
                    in_ruby = false;
                    in_rt = false;
                    in_rp = false;
                    cur = .{};
                    has_base = false;
                } else if (in_ruby) {
                    if (isRpOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                        in_rp = true;
                    } else if (isRpClose(tag)) {
                        in_rp = false;
                    } else if (isRtOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                        in_rt = true;
                        cur.rt_len = 0;
                    } else if (isRtClose(tag)) {
                        if (in_rt and has_base and cur.rt_len > 0 and count < out_runs.len) {
                            cur.src_end_byte = tag_end;
                            out_runs[count] = cur;
                            count += 1;
                        }
                        in_rt = false;
                        // Reset for next base/rt pair inside the same <ruby> block.
                        cur = .{ .src_start_byte = tag_end };
                        has_base = false;
                    }
                }
            }
            i = tag_end;
            continue;
        }
        if (skip_depth > 0 or !in_ruby or in_rp) {
            i += 1;
            continue;
        }

        var dec_buf: [8]u8 = undefined;
        var chunk: []const u8 = undefined;
        var step: usize = 1;
        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi| {
                const dlen = opf_mod.decodeEntity(xhtml[i + 1 .. i + semi], &dec_buf);
                if (dlen > 0) {
                    chunk = dec_buf[0..dlen];
                    step = semi + 1;
                } else {
                    chunk = xhtml[i .. i + 1];
                }
            } else {
                chunk = xhtml[i .. i + 1];
            }
        } else {
            const seq = std.unicode.utf8ByteSequenceLength(b) catch 1;
            step = @min(seq, xhtml.len - i);
            chunk = xhtml[i .. i + step];
        }

        if (in_rt) {
            appendUtf8(&cur.rt_buf, &cur.rt_len, chunk);
        } else {
            if (!has_base and !opf_mod.isAsciiSpace(chunk[0])) {
                cur.src_start_byte = @intCast(i);
                has_base = true;
            }
            if (has_base) {
                appendUtf8(&cur.base_buf, &cur.base_len, chunk);
            }
        }
        i += step;
    }
    return count;
}

fn appendUtf8(buf: []u8, len: *u8, chunk: []const u8) void {
    const cur: usize = len.*;
    if (cur + chunk.len > buf.len) return;
    @memcpy(buf[cur .. cur + chunk.len], chunk);
    len.* = @intCast(cur + chunk.len);
}

fn isExcludedOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or
        startsWithTag(tag, "<script") or isRtOpen(tag) or isRpOpen(tag);
}

fn isExcludedClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or
        startsWithTag(tag, "</script") or isRtClose(tag) or isRpClose(tag);
}

fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or opf_mod.isTagDelimiter(tag[prefix.len]);
}

test "ruby_spans strips <rt>/<rp> for clean kanji search and extracts structured RubyRun spans" {
    // <ruby>nuku<rt>nu</rt></ruby>ita -> clean base "nuku-ita" (E6 8A 9C E3 81 84 E3 81 9F)
    const xhtml1 =
        "<p><ruby>\xe6\x8a\x9c<rp>(</rp><rt>\xe3\x81\xac</rt><rp>)</rp></ruby>\xe3\x81\x84\xe3\x81\x9f</p>";
    var plain: [128]u8 = undefined;
    const plen = stripRubyToPlainText(xhtml1, &plain);
    try std.testing.expectEqualStrings("\xe6\x8a\x9c\xe3\x81\x84\xe3\x81\x9f", plain[0..plen]);
    // Search for base kanji+okurigana succeeds; mashed inline furigana is absent!
    try std.testing.expect(std.mem.indexOf(u8, plain[0..plen], "\xe6\x8a\x9c\xe3\x81\x84\xe3\x81\x9f") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain[0..plen], "\xe3\x81\xac") == null);

    var runs: [8]RubyRun = undefined;
    const n1 = extractRubyRunsFromXhtml(xhtml1, &runs);
    try std.testing.expectEqual(@as(usize, 1), n1);
    try std.testing.expectEqualStrings("\xe6\x8a\x9c", runs[0].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\xac", runs[0].rubyText());

    // Multi-pair ruby + entity decoding in <rt>.
    const xhtml2 =
        "<ruby><rb>\xe6\xbc\xa2</rb><rp>(</rp><rt>\xe3\x81\x8b\xe3\x82\x93</rt><rp>)</rp>" ++
        "<rb>\xe5\xad\x97</rb><rp>(</rp><rt>&#x3058;</rt><rp>)</rp></ruby>";
    const n2 = extractRubyRunsFromXhtml(xhtml2, &runs);
    try std.testing.expectEqual(@as(usize, 2), n2);
    try std.testing.expectEqualStrings("\xe6\xbc\xa2", runs[0].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\x8b\xe3\x82\x93", runs[0].rubyText());
    try std.testing.expectEqualStrings("\xe5\xad\x97", runs[1].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\x98", runs[1].rubyText());

    // Layout geometry: 0.45x font size, horizontal above vs vertical right vs hidden toggle.
    try std.testing.expectEqual(@as(u8, 11), rubyFontSizePt(24));
    const h_rect = computeRubyRect(100, 200, 48, 28, 30, 24, .horizontal_top, true);
    try std.testing.expect(h_rect.visible);
    try std.testing.expect(h_rect.y < 200);
    try std.testing.expectEqual(@as(i16, 109), h_rect.x);

    const v_rect = computeRubyRect(800, 120, 28, 56, 36, 24, .vertical_right, true);
    try std.testing.expect(v_rect.visible);
    try std.testing.expectEqual(@as(i16, 830), v_rect.x);
    try std.testing.expectEqual(@as(i16, 130), v_rect.y);

    const hidden = computeRubyRect(100, 200, 48, 28, 30, 24, .horizontal_top, false);
    try std.testing.expect(!hidden.visible);
}
