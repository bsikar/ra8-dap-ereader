//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap JIS X 4051 Kinsoku Shori (gyoto/gyomatsu line-break prohibition),
//! CJK codepoint classification, U+3000 ideographic indent rules, and CJK
//! inter-character justification helpers for `epub_adapter.zig` and `vertical_text.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const ideographic_space_cp: u21 = 0x3000;
pub const ideographic_space_utf8: []const u8 = "\xe3\x80\x80";

/// Returns true if `cp` is a CJK, Hiragana, Katakana, Hangul, CJK punctuation,
/// or fullwidth codepoint that permits line wrapping without ASCII spaces.
pub fn isCjkBreakable(cp: u21) bool {
    return (cp >= 0x3000 and cp <= 0x303F) or // CJK Symbols & Punctuation
        (cp >= 0x3040 and cp <= 0x309F) or // Hiragana
        (cp >= 0x30A0 and cp <= 0x30FF) or // Katakana
        (cp >= 0x3130 and cp <= 0x318F) or // Hangul Compat Jamo
        (cp >= 0x31F0 and cp <= 0x31FF) or // Katakana Phonetic Extensions
        (cp >= 0x3400 and cp <= 0x4DBF) or // CJK Ext A
        (cp >= 0x4E00 and cp <= 0x9FFF) or // CJK Unified Ideographs
        (cp >= 0xAC00 and cp <= 0xD7AF) or // Hangul Syllables
        (cp >= 0x1100 and cp <= 0x11FF) or // Hangul Jamo
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK Compat Ideographs
        (cp >= 0xFE10 and cp <= 0xFE4F) or // Vertical Forms & CJK Compat Forms
        (cp >= 0xFF00 and cp <= 0xFFEF); // Halfwidth / Fullwidth Forms
}

/// JIS X 4051 Gyoto Kinsoku: characters forbidden from appearing at the start of a line.
pub fn isGyotoKinsoku(cp: u21) bool {
    return switch (cp) {
        // Closing brackets / quotes (CJK, fullwidth, typographic, ASCII)
        0x3009,
        0x300B,
        0x300D,
        0x300F,
        0x3011,
        0x3015,
        0x3017,
        0x3019,
        0x301B,
        0xFF09,
        0xFF3D,
        0xFF5D,
        0x2019,
        0x201D,
        ')',
        ']',
        '}',
        // Sentence punctuation, middle dot, choonpu, iteration marks
        0x3001,
        0x3002,
        0xFF0C,
        0xFF0E,
        0xFF01,
        0xFF1F,
        0xFF1A,
        0xFF1B,
        0x30FB,
        0x30FC,
        0x3005,
        0x303B,
        0x309D,
        0x309E,
        0x30FD,
        0x30FE,
        0x301C,
        0xFF5E,
        '.',
        ',',
        '!',
        '?',
        ':',
        ';',
        // Small Hiragana (sutegana)
        0x3041,
        0x3043,
        0x3045,
        0x3047,
        0x3049,
        0x3063,
        0x3083,
        0x3085,
        0x3087,
        0x308E,
        0x3095,
        0x3096,
        // Small Katakana (sutegana)
        0x30A1,
        0x30A3,
        0x30A5,
        0x30A7,
        0x30A9,
        0x30C3,
        0x30E3,
        0x30E5,
        0x30E7,
        0x30EE,
        0x30F5,
        0x30F6,
        => true,
        else => (cp >= 0x31F0 and cp <= 0x31FF),
    };
}

/// JIS X 4051 Gyomatsu Kinsoku: characters forbidden from appearing at the end of a line.
pub fn isGyomatsuKinsoku(cp: u21) bool {
    return switch (cp) {
        0x3008,
        0x300A,
        0x300C,
        0x300E,
        0x3010,
        0x3014,
        0x3016,
        0x3018,
        0x301A,
        0xFF08,
        0xFF3B,
        0xFF5B,
        0x2018,
        0x201C,
        '(',
        '[',
        '{',
        => true,
        else => false,
    };
}

/// Returns true if a paragraph starting with `cp` must NOT receive a Western
/// pixel first-line indent (e.g. U+3000 ideographic space or Japanese dialogue quotes).
pub fn isNoWesternIndentLead(cp: u21) bool {
    return switch (cp) {
        0x3000, 0x300C, 0x300E, 0xFF08, 0x3010, 0x3008, 0x300A, 0x3014 => true,
        else => false,
    };
}

/// JIS X 4051 inseparable pairs (e.g. double ellipsis U+2026+U+2026, double dash).
pub fn isInseparablePair(prev_cp: u21, next_cp: u21) bool {
    if (prev_cp != next_cp) return false;
    return prev_cp == 0x2026 or prev_cp == 0x2025 or prev_cp == 0x2014 or prev_cp == 0x2015;
}

/// Returns true iff a line break is permitted between `prev_cp` and `next_cp`
/// under JIS X 4051 Kinsoku Shori rules.
pub fn canBreakBetween(prev_cp: u21, next_cp: u21) bool {
    if (isInseparablePair(prev_cp, next_cp)) return false;
    if (isGyomatsuKinsoku(prev_cp)) return false;
    if (isGyotoKinsoku(next_cp)) return false;
    return isCjkBreakable(prev_cp) or isCjkBreakable(next_cp);
}

pub fn isIdeographicSpaceAt(s: []const u8, pos: usize) bool {
    return pos + 3 <= s.len and s[pos] == 0xE3 and s[pos + 1] == 0x80 and s[pos + 2] == 0x80;
}

pub fn decodeFirstCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const seq = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (seq > s.len) return null;
    return std.unicode.utf8Decode(s[0..seq]) catch null;
}

pub fn decodeLastCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    var p = s.len - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return decodeFirstCodepoint(s[p..]);
}

pub fn containsCjk(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + seq > text.len) break;
        if (std.unicode.utf8Decode(text[i .. i + seq])) |cp| {
            if (isCjkBreakable(cp)) return true;
        } else |_| {}
        i += seq;
    }
    return false;
}

pub const JustifyMode = enum(u8) {
    none,
    word_spaces,
    cjk_inter_char,
    hybrid,
};

pub const JustifiedGlyphSlot = struct {
    byte_start: u8 = 0,
    byte_len: u8 = 0,
    x_px: u16 = 0,
    width_px: u16 = 0,
};

/// Selects whether a justified line should stretch ASCII word spaces,
/// distribute inter-character CJK gaps, or use hybrid CJK + space expansion.
pub fn chooseJustifyMode(line: []const u8) JustifyMode {
    const has_cjk = containsCjk(line);
    const has_space = std.mem.indexOfScalar(u8, line, ' ') != null;
    if (has_cjk and has_space) return .hybrid;
    if (has_cjk) return .cjk_inter_char;
    if (has_space) return .word_spaces;
    return .none;
}

/// Computes per-glyph X positions for a justified CJK or mixed CJK/Latin line
/// so the right edge lands flush on `target_w_px` without injecting ASCII spaces.
/// Expands gaps at CJK boundaries and ASCII spaces while keeping Latin words
/// intact and avoiding breaking tight Kinsoku punctuation where possible.
pub fn computeCjkJustifiedPositions(
    line: []const u8,
    font: ui_gfx.FontId,
    target_w_px: u16,
    monospace: bool,
    bold: bool,
    out_slots: []JustifiedGlyphSlot,
) usize {
    if (line.len == 0 or out_slots.len == 0) return 0;

    var cps: [128]u21 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    var total_w: u32 = 0;

    while (i < line.len and count < out_slots.len and count < cps.len) {
        const seq = @min(std.unicode.utf8ByteSequenceLength(line[i]) catch 1, line.len - i);
        const cp = std.unicode.utf8Decode(line[i .. i + seq]) catch @as(u21, '?');
        const gw: u16 = measureGlyph(font, line[i .. i + seq], monospace, bold);
        out_slots[count] = .{
            .byte_start = @intCast(i),
            .byte_len = @intCast(seq),
            .x_px = 0,
            .width_px = gw,
        };
        cps[count] = cp;
        total_w += gw;
        count += 1;
        i += seq;
    }

    if (count == 0) return 0;

    const extra: u32 = if (target_w_px > total_w) @as(u32, target_w_px) - total_w else 0;
    var expandable_gaps: u32 = 0;
    if (count > 1 and extra > 0) {
        for (0..count - 1) |g| {
            if (isExpandableGap(cps[g], cps[g + 1])) expandable_gaps += 1;
        }
    }

    // Fallback: if all gaps were non-expandable on a CJK line, expand all gaps.
    const expand_all = (expandable_gaps == 0 and count > 1 and extra > 0 and containsCjk(line));
    const denom: u32 = if (expand_all) @intCast(count - 1) else expandable_gaps;

    var cur_x: u32 = 0;
    var rem_acc: u32 = 0;
    for (0..count) |idx| {
        out_slots[idx].x_px = @intCast(@min(cur_x, std.math.maxInt(u16)));
        cur_x += out_slots[idx].width_px;
        if (idx + 1 < count and denom > 0) {
            if (expand_all or isExpandableGap(cps[idx], cps[idx + 1])) {
                const base_add = extra / denom;
                rem_acc += extra % denom;
                var add = base_add;
                if (rem_acc >= denom) {
                    add += 1;
                    rem_acc -= denom;
                }
                cur_x += add;
            }
        }
    }
    return count;
}

fn isExpandableGap(left_cp: u21, right_cp: u21) bool {
    if (left_cp == ' ' or right_cp == ' ') return true;
    if (isInseparablePair(left_cp, right_cp)) return false;
    if (isCjkBreakable(left_cp) or isCjkBreakable(right_cp)) return true;
    return false;
}

fn measureGlyph(font: ui_gfx.FontId, glyph: []const u8, monospace: bool, bold: bool) u16 {
    return measureProseText(font, glyph, monospace, bold);
}

const settings_mod = @import("settings.zig");
const layout_mod = @import("layout.zig");
pub const max_line_bytes: usize = 128;

pub const ProseMetrics = struct {
    pad_x: u16,
    text_w: u16,
    indent_px: u16,
    line_height: u16,
    line_step: u16,
    line_gap: u16,
    para_gap: u16,
};

pub fn bodyFontForFamily(family: settings_mod.FontFamily) ui_gfx.FontId {
    return switch (family) {
        .sans_serif, .monospace => .sans_24,
        .serif, .dyslexic, .cjk_mincho => .serif_24,
    };
}

/// Maps `font_size_pt` (8..48 pt) continuously to glyph pixel height (16..64 px).
pub fn prosePxHeight(font_size_pt: u8) u8 {
    const pt: u16 = std.math.clamp(font_size_pt, settings_mod.min_font_size_pt, settings_mod.max_font_size_pt);
    const px: u16 = (pt * 3 + 1) / 2;
    return @intCast(std.math.clamp(px, 16, 64));
}

pub fn bodyFontForSettings(family: settings_mod.FontFamily, font_size_pt: u8, font_bold: bool) ui_gfx.FontId {
    return switch (family) {
        .sans_serif, .monospace => if (font_size_pt <= 14) .sans_18 else if (font_size_pt >= 25 and font_bold) .sans_34_bold else .sans_24,
        .serif, .dyslexic, .cjk_mincho => if (font_size_pt <= 14) .serif_20 else if (font_size_pt <= 18) .serif_24 else if (font_size_pt <= 24) .serif_28 else .serif_34,
    };
}

pub fn proseMetrics(
    page_w: u16,
    font: ui_gfx.FontId,
    font_size_pt: u8,
    line_spacing_pct: u16,
) ProseMetrics {
    return proseMetricsEx(page_w, font, font_size_pt, line_spacing_pct, settings_mod.default_para_spacing_px);
}

pub fn proseMetricsEx(
    page_w: u16,
    font: ui_gfx.FontId,
    font_size_pt: u8,
    line_spacing_pct: u16,
    para_spacing_px: u8,
) ProseMetrics {
    const pad_x: u16 = if (page_w >= 640) 32 else @min(20, page_w / 10);
    const text_w: u16 = @max(page_w -| (pad_x * 2), 16);
    const indent_px: u16 = if (text_w >= 480) 36 else if (text_w >= 240) 20 else 0;
    const cont_px: u16 = prosePxHeight(font_size_pt);
    const base_lh: u16 = @max(@max(ui_gfx.lineHeight(font), cont_px), 12);
    const extra_pt_gap: u16 = 0;
    const pct: u32 = std.math.clamp(
        line_spacing_pct,
        settings_mod.min_line_spacing_pct,
        settings_mod.max_line_spacing_pct,
    );
    const raw_step: u16 = @intCast((@as(u32, base_lh) * pct) / 100);
    const line_step: u16 = @max(raw_step +| extra_pt_gap, base_lh +| 4);
    const line_gap: u16 = line_step -| base_lh;
    const raw_pg: u16 = std.math.clamp(para_spacing_px, settings_mod.min_para_spacing_px, settings_mod.max_para_spacing_px);
    const para_gap: u16 = if (indent_px > 0) (if (raw_pg == 0) 0 else std.math.clamp(raw_pg / 2, 4, 12)) else raw_pg;
    return .{
        .pad_x = pad_x,
        .text_w = text_w,
        .indent_px = indent_px,
        .line_height = base_lh,
        .line_step = line_step,
        .line_gap = line_gap,
        .para_gap = para_gap,
    };
}

pub const ReflowConfig = struct {
    viewport_w: u16 = settings_mod.display_width_px,
    viewport_h: u16 = settings_mod.display_height_px,
    margins: settings_mod.Margins = .{},
    font_size_pt: u8 = settings_mod.default_font_size_pt,
    line_spacing_pct: u16 = settings_mod.default_line_spacing_pct,
    para_spacing_px: u8 = settings_mod.default_para_spacing_px,
    font: ?ui_gfx.FontId = null,
    monospace: bool = false,
    font_bold: bool = false,
    show_status_bar: bool = true,
    footer_style: settings_mod.FooterStyle = .full,
    max_line_bytes: u8 = max_line_bytes,
    first_line_indent_px: u16 = 0,
    heading_reserve_px: u16 = 0,
    initial_indent: bool = false,
    initial_after_heading: bool = true,

    pub fn fromSettings(s: settings_mod.ReaderSettings, viewport_w: u16, viewport_h: u16) ReflowConfig {
        const vw = @max(viewport_w, 64);
        const vh = @max(viewport_h, 64);
        const m = s.margins.clamped();
        const pt = std.math.clamp(s.font_size_pt, settings_mod.min_font_size_pt, settings_mod.max_font_size_pt);
        const fid = bodyFontForSettings(s.font_family, pt, s.font_bold);
        const lsp = std.math.clamp(s.line_spacing_pct, settings_mod.min_line_spacing_pct, settings_mod.max_line_spacing_pct);
        const psp = std.math.clamp(s.para_spacing_px, settings_mod.min_para_spacing_px, settings_mod.max_para_spacing_px);
        const pm = proseMetricsEx(m.contentWidth(vw), fid, pt, lsp, psp);
        return .{
            .viewport_w = vw,
            .viewport_h = vh,
            .margins = m,
            .font_size_pt = pt,
            .line_spacing_pct = lsp,
            .para_spacing_px = psp,
            .font = fid,
            .monospace = s.font_family == .monospace,
            .font_bold = s.font_bold,
            .show_status_bar = s.show_status_bar,
            .footer_style = s.effectiveFooterStyle(),
            .max_line_bytes = max_line_bytes,
            .first_line_indent_px = pm.indent_px,
            .heading_reserve_px = 80,
            .initial_indent = false,
            .initial_after_heading = true,
        };
    }

    pub fn effectiveContentHeight(self: ReflowConfig) u16 {
        return layout_mod.ReadingLayout.computeWithChrome(
            self.viewport_w,
            self.viewport_h,
            self.margins,
            false,
            self.show_status_bar,
            self.footer_style,
        ).page_rect.h;
    }

    pub fn contentTextWidth(self: ReflowConfig) u16 {
        const cw = self.margins.contentWidth(self.viewport_w);
        if (self.font) |fid| {
            return proseMetricsEx(cw, fid, self.font_size_pt, self.line_spacing_pct, self.para_spacing_px).text_w;
        }
        return cw;
    }

    pub fn charsPerLine(self: ReflowConfig) usize {
        const cw: u32 = self.margins.contentWidth(self.viewport_w);
        const char_px: u32 = @max((@as(u32, self.font_size_pt) * 5) / 4, 8);
        return std.math.clamp(@as(usize, @intCast(cw / char_px)), 12, max_line_bytes);
    }

    pub fn linesPerPage(self: ReflowConfig) usize {
        const ch: u32 = self.effectiveContentHeight();
        if (self.font) |fid| {
            const pm = proseMetricsEx(
                self.margins.contentWidth(self.viewport_w),
                fid,
                self.font_size_pt,
                self.line_spacing_pct,
                self.para_spacing_px,
            );
            const usable_h: u32 = ch -| 48;
            return @max(@as(usize, @intCast(usable_h / @max(@as(u32, pm.line_step), 14))), 1);
        }
        const line_px: u32 = @max((@as(u32, self.font_size_pt) * 2 * @as(u32, self.line_spacing_pct)) / 100, 14);
        return @max(@as(usize, @intCast(ch / line_px)), 1);
    }
};

pub fn monoCellWidth(font: ui_gfx.FontId) u16 {
    return ui_gfx.measureText(font, "0") +| 2;
}

pub fn isEastAsianWide(cp: u21) bool {
    return isCjkBreakable(cp) or (cp >= 0x20000 and cp <= 0x3FFFF);
}

pub fn measureProseText(font: ui_gfx.FontId, text: []const u8, monospace: bool, bold: bool) u16 {
    if (monospace) {
        const cell: u32 = monoCellWidth(font) + @intFromBool(bold);
        var cells: u32 = 0;
        var i: usize = 0;
        while (i < text.len and text[i] != '\n') {
            const seq = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            const cp = std.unicode.utf8Decode(text[i .. i + seq]) catch @as(u21, '?');
            cells += if (isEastAsianWide(cp)) 2 else 1;
            i += seq;
        }
        return @intCast(@min(cells * cell, std.math.maxInt(u16)));
    }
    const w = ui_gfx.measureText(font, text);
    return if (bold and w > 0) w +| 1 else w;
}

pub fn measureProseTextPx(px_h: u8, text: []const u8, monospace: bool, bold: bool) u16 {
    if (monospace) {
        const cell: u32 = @max(@as(u32, ui_gfx.measureTextPx(px_h, bold, "0")) + 2, 6);
        var cells: u32 = 0;
        var i: usize = 0;
        while (i < text.len and text[i] != '\n') {
            const seq = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            const cp = std.unicode.utf8Decode(text[i .. i + seq]) catch @as(u21, '?');
            cells += if (isEastAsianWide(cp)) 2 else 1;
            i += seq;
        }
        return @intCast(@min(cells * cell, std.math.maxInt(u16)));
    }
    return ui_gfx.measureTextPx(px_h, bold, text);
}

pub const HyphenBreak = struct {
    prefix_end: usize,
    next_start: usize,
    append_hyphen: bool,
};

pub fn stripSoftHyphens(src: []const u8, dst: []u8) usize {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == 0xC2 and src.len - i > 1 and src[i + 1] == 0xAD) {
            i += 2;
            continue;
        }
        dst[out_i] = src[i];
        out_i += 1;
        i += 1;
    }
    return out_i;
}

pub const RawCut = struct {
    last_kept_raw: usize,
    next_raw: usize,
};

pub fn mapCleanCutToRaw(rem: []const u8, cut: usize) RawCut {
    var kept: usize = 0;
    var i: usize = 0;
    var last_kept: usize = 0;
    while (i < rem.len and kept < cut) {
        if (rem[i] == 0xC2 and rem.len - i > 1 and rem[i + 1] == 0xAD) {
            i += 2;
            continue;
        }
        last_kept = i;
        kept += 1;
        i += 1;
    }
    while (i + 1 < rem.len and rem[i] == 0xC2 and rem[i + 1] == 0xAD) : (i += 2) {}
    return .{ .last_kept_raw = last_kept, .next_raw = i };
}

pub fn findHyphenBreak(word: []const u8, avail: usize) ?HyphenBreak {
    var best: ?HyphenBreak = null;
    var vis: usize = 0;
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] == 0xC2 and word.len - i > 1 and word[i + 1] == 0xAD) {
            if (vis > 0 and vis + 1 <= avail) {
                best = .{ .prefix_end = i, .next_start = i + 2, .append_hyphen = true };
            }
            i += 2;
            continue;
        }
        vis += 1;
        if (word[i] == '-' and vis > 1 and word.len - i > 1 and vis <= avail) {
            best = .{ .prefix_end = i + 1, .next_start = i + 1, .append_hyphen = false };
        }
        i += 1;
    }
    return best;
}

pub fn findHyphenBreakPx(word: []const u8, avail_bytes: usize, avail_px: u16, font: ui_gfx.FontId, hyphen_px: u16, monospace: bool, font_bold: bool) ?HyphenBreak {
    var best: ?HyphenBreak = null;
    var vis_bytes: usize = 0;
    var vis_px: u32 = 0;
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] == 0xC2 and word.len - i > 1 and word[i + 1] == 0xAD) {
            if (vis_bytes > 0 and vis_bytes + 1 <= avail_bytes and vis_px + hyphen_px <= avail_px) best = .{ .prefix_end = i, .next_start = i + 2, .append_hyphen = true };
            i += 2;
            continue;
        }
        const seq = @min(std.unicode.utf8ByteSequenceLength(word[i]) catch 1, word.len - i);
        vis_bytes += seq;
        vis_px += measureProseText(font, word[i .. i + seq], monospace, font_bold);
        if (vis_bytes > avail_bytes or vis_px > avail_px) break;
        if (word[i] == '-' and vis_bytes > 1 and word.len - i > 1) best = .{ .prefix_end = i + 1, .next_start = i + 1, .append_hyphen = false };
        i += seq;
    }
    return best;
}

pub fn fitPrefixPx(clean: []const u8, max_bytes: usize, max_px: u16, font: ui_gfx.FontId, monospace: bool, font_bold: bool) usize {
    const byte_cap = @min(clean.len, max_bytes);
    var cut: usize = 0;
    var px: u32 = 0;
    while (cut < byte_cap) {
        const seq = @min(std.unicode.utf8ByteSequenceLength(clean[cut]) catch 1, clean.len - cut);
        if (cut + seq > byte_cap) break;
        const ch_px: u32 = measureProseText(font, clean[cut .. cut + seq], monospace, font_bold);
        if (cut > 0 and px + ch_px > max_px) break;
        px += ch_px;
        cut += seq;
    }
    if (cut == 0 and clean.len > 0) {
        const seq = std.unicode.utf8ByteSequenceLength(clean[0]) catch 1;
        return @min(seq, clean.len);
    }
    return cut;
}

const opf_mod = @import("epub_opf.zig");

pub fn isSkippedContainerOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

pub fn isSkippedContainerClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
}

pub fn isHeadingOpenTag(tag: []const u8) bool {
    return startsWithTag(tag, "<h1") or startsWithTag(tag, "<h2") or startsWithTag(tag, "<h3");
}

pub fn isHeadingCloseTag(tag: []const u8) bool {
    return startsWithTag(tag, "</h1") or startsWithTag(tag, "</h2") or startsWithTag(tag, "</h3");
}

pub fn isBlockBreakTag(tag: []const u8) bool {
    return startsWithTag(tag, "</p") or startsWithTag(tag, "<p") or
        startsWithTag(tag, "<br") or startsWithTag(tag, "</div") or
        startsWithTag(tag, "</h1") or startsWithTag(tag, "</h2") or
        startsWithTag(tag, "</h3") or startsWithTag(tag, "</li");
}

pub fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or opf_mod.isTagDelimiter(tag[prefix.len]);
}

test "cjk_wrap JIS X 4051 gyoto, gyomatsu, inseparable pairs, and no-Western-indent rules" {
    // Gyoto-forbidden: maru (U+3002), toten (U+3001), close kagi (U+300D), small tsu (U+3063), choonpu (U+30FC).
    try std.testing.expect(isGyotoKinsoku(0x3002));
    try std.testing.expect(isGyotoKinsoku(0x3001));
    try std.testing.expect(isGyotoKinsoku(0x300D));
    try std.testing.expect(isGyotoKinsoku(0x3063));
    try std.testing.expect(isGyotoKinsoku(0x30FC));
    try std.testing.expect(!isGyotoKinsoku(0x65E5)); // kanji "nichi"

    // Gyomatsu-forbidden: open kagi (U+300C), double kagi (U+300E), fullwidth paren (U+FF08).
    try std.testing.expect(isGyomatsuKinsoku(0x300C));
    try std.testing.expect(isGyomatsuKinsoku(0x300E));
    try std.testing.expect(isGyomatsuKinsoku(0xFF08));
    try std.testing.expect(!isGyomatsuKinsoku(0x300D));

    // Breakability rules.
    try std.testing.expect(canBreakBetween(0x65E5, 0x672C)); // kanji-kanji OK
    try std.testing.expect(!canBreakBetween(0x65E5, 0x3002)); // before maru forbidden
    try std.testing.expect(!canBreakBetween(0x65E5, 0x300D)); // before closing bracket forbidden
    try std.testing.expect(!canBreakBetween(0x300C, 0x65E5)); // after opening bracket forbidden
    try std.testing.expect(!canBreakBetween(0x2026, 0x2026)); // double ellipsis inseparable
    try std.testing.expect(!canBreakBetween(0x2015, 0x2015)); // double dash inseparable

    // No Western indent on U+3000 or dialogue quotes.
    try std.testing.expect(isNoWesternIndentLead(0x3000));
    try std.testing.expect(isNoWesternIndentLead(0x300C));
    try std.testing.expect(isNoWesternIndentLead(0x300E));
    try std.testing.expect(!isNoWesternIndentLead(0x543E));
}

test "cjk_wrap inter-character justification flushes CJK line right edge without ASCII spaces" {
    const line = "\xe5\x90\xbe\xe8\xbc\xa9\xe3\x81\xaf\xe7\x8c\xab\xe3\x81\xa7\xe3\x81\x82\xe3\x82\x8b\xe3\x80\x82";
    try std.testing.expectEqual(JustifyMode.cjk_inter_char, chooseJustifyMode(line));

    var slots: [32]JustifiedGlyphSlot = undefined;
    const nat_w = ui_gfx.measureText(.serif_24, line);
    const target_w: u16 = nat_w + 42;
    const n = computeCjkJustifiedPositions(line, .serif_24, target_w, false, false, &slots);
    try std.testing.expectEqual(@as(usize, 8), n);
    try std.testing.expectEqual(@as(u16, 0), slots[0].x_px);
    // Monotonically increasing X positions.
    for (1..n) |i| {
        try std.testing.expect(slots[i].x_px > slots[i - 1].x_px);
    }
    // Right edge of final glyph lands flush on target_w!
    const last = slots[n - 1];
    try std.testing.expectEqual(target_w, last.x_px + last.width_px);
}
