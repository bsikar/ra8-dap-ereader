//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming EPUB OPF/NCX/XHTML-to-lines reflow adapter.
//! Extracts spine & TOC metadata, decodes XML/HTML entities, performs
//! streaming word-wrap across configurable typography settings without
//! buffering the entire book in RAM, and builds chapter-local page indices
//! with deterministic byte-offset bookmark mapping.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_mod = @import("settings.zig");
const layout_mod = @import("layout.zig");
const opf_mod = @import("epub_opf.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;

pub const MAX_MANIFEST_ITEMS = opf_mod.MAX_MANIFEST_ITEMS;
pub const MAX_SPINE_ITEMS = opf_mod.MAX_SPINE_ITEMS;
pub const MAX_TOC_POINTS = opf_mod.MAX_TOC_POINTS;
pub const MAX_CHAPTER_PAGES: usize = 256;
pub const MAX_LINE_BYTES: usize = 128;
pub const MAX_ID_LEN = opf_mod.MAX_ID_LEN;
pub const MAX_HREF_LEN = opf_mod.MAX_HREF_LEN;
pub const MAX_META_LEN = opf_mod.MAX_META_LEN;
pub const MAX_XML_NESTING_DEPTH = opf_mod.MAX_XML_NESTING_DEPTH;

pub const EpubError = error{
    InvalidOpf,
    InvalidNcx,
    ManifestFull,
    SpineFull,
    PageIndexFull,
    PageOutOfRange,
    EmptyChapter,
    MalformedTag,
};

pub const ManifestItem = opf_mod.ManifestItem;
pub const SpineEntry = opf_mod.SpineEntry;
pub const OpfPackage = opf_mod.OpfPackage;
pub const TocNavPoint = opf_mod.TocNavPoint;
pub const OpfSummary = opf_mod.OpfSummary;
pub const ResolvedManifestItem = opf_mod.ResolvedManifestItem;
pub const parseOpfMetadata = opf_mod.parseOpfMetadata;
pub const findManifestItemInOpf = opf_mod.findManifestItemInOpf;
pub const resolveSpineHrefInOpf = opf_mod.resolveSpineHrefInOpf;
pub const parseOpfInto = opf_mod.parseOpfInto;
pub const parseOpf = opf_mod.parseOpf;
pub const parseNcx = opf_mod.parseNcx;

const isSelfClosingTag = opf_mod.isSelfClosingTag;
const isTagDelimiter = opf_mod.isTagDelimiter;
const isAsciiSpace = opf_mod.isAsciiSpace;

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

pub fn bodyFontForSettings(family: settings_mod.FontFamily, font_size_pt: u8, font_bold: bool) ui_gfx.FontId {
    _ = font_bold;
    return switch (family) {
        .sans_serif, .monospace => if (font_size_pt <= 14) .sans_18 else if (font_size_pt >= 25) .sans_34_bold else .sans_24,
        .serif, .dyslexic, .cjk_mincho => if (font_size_pt <= 14) .serif_20 else if (font_size_pt <= 18) .serif_24 else if (font_size_pt <= 24) .serif_28 else .serif_34,
    };
}

pub fn monoCellWidth(font: ui_gfx.FontId) u16 {
    return ui_gfx.measureText(font, "0") +| 2;
}

pub fn measureProseText(font: ui_gfx.FontId, text: []const u8, monospace: bool, bold: bool) u16 {
    if (monospace) {
        const cell: u32 = monoCellWidth(font) + @intFromBool(bold);
        var count: u32 = 0;
        var i: usize = 0;
        while (i < text.len and text[i] != '\n') {
            i += @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            count += 1;
        }
        return @intCast(@min(count * cell, std.math.maxInt(u16)));
    }
    const w = ui_gfx.measureText(font, text);
    return if (bold and w > 0) w +| 1 else w;
}

pub fn proseMetrics(
    page_w: u16,
    font: ui_gfx.FontId,
    font_size_pt: u8,
    line_spacing_pct: u16,
) ProseMetrics {
    return proseMetricsEx(page_w, font, font_size_pt, line_spacing_pct, settings_mod.DEFAULT_PARA_SPACING_PX);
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
    const base_lh: u16 = @max(ui_gfx.lineHeight(font), 12);
    const pt_delta: i16 = @as(i16, font_size_pt) - 16;
    const extra_pt_gap: u16 = if (pt_delta > 0) @intCast(@divTrunc(pt_delta * 3, 2)) else 0;
    const pct: u32 = std.math.clamp(
        line_spacing_pct,
        settings_mod.MIN_LINE_SPACING_PCT,
        settings_mod.MAX_LINE_SPACING_PCT,
    );
    const raw_step: u16 = @intCast((@as(u32, base_lh) * pct) / 100);
    const line_step: u16 = @max(raw_step +| extra_pt_gap, base_lh +| 4);
    const line_gap: u16 = line_step -| base_lh;
    const para_gap: u16 = std.math.clamp(para_spacing_px, settings_mod.MIN_PARA_SPACING_PX, settings_mod.MAX_PARA_SPACING_PX);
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
    viewport_w: u16 = settings_mod.DISPLAY_WIDTH_PX,
    viewport_h: u16 = settings_mod.DISPLAY_HEIGHT_PX,
    margins: settings_mod.Margins = .{},
    font_size_pt: u8 = settings_mod.DEFAULT_FONT_SIZE_PT,
    line_spacing_pct: u16 = settings_mod.DEFAULT_LINE_SPACING_PCT,
    para_spacing_px: u8 = settings_mod.DEFAULT_PARA_SPACING_PX,
    font: ?ui_gfx.FontId = null,
    monospace: bool = false,
    font_bold: bool = false,
    show_status_bar: bool = true,
    footer_style: settings_mod.FooterStyle = .full,
    max_line_bytes: u8 = MAX_LINE_BYTES,
    first_line_indent_px: u16 = 0,
    heading_reserve_px: u16 = 0,
    initial_indent: bool = false,
    initial_after_heading: bool = true,

    pub fn fromSettings(s: ReaderSettings, viewport_w: u16, viewport_h: u16) ReflowConfig {
        const vw = @max(viewport_w, 64);
        const vh = @max(viewport_h, 64);
        const m = s.margins.clamped();
        const pt = std.math.clamp(s.font_size_pt, settings_mod.MIN_FONT_SIZE_PT, settings_mod.MAX_FONT_SIZE_PT);
        const fid = bodyFontForSettings(s.font_family, pt, s.font_bold);
        const lsp = std.math.clamp(s.line_spacing_pct, settings_mod.MIN_LINE_SPACING_PCT, settings_mod.MAX_LINE_SPACING_PCT);
        const psp = std.math.clamp(s.para_spacing_px, settings_mod.MIN_PARA_SPACING_PX, settings_mod.MAX_PARA_SPACING_PX);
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
            .max_line_bytes = MAX_LINE_BYTES,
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
        return std.math.clamp(@as(usize, @intCast(cw / char_px)), 12, MAX_LINE_BYTES);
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

pub const ReflowLine = struct {
    buf: [MAX_LINE_BYTES]u8 = @splat(0),
    len: u8 = 0,
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    word_end_byte: u32 = 0,
    split_root_byte: u32 = 0,
    split_line_offset: u16 = 0,
    is_paragraph_end: bool = false,
    is_indented: bool = false,
    is_heading: bool = false,
    split_root_indented: bool = false,
    after_heading_before: bool = false,
    split_root_after_heading: bool = false,

    pub fn text(self: *const ReflowLine) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const PageSpan = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    line_count: u16 = 0,
    stream_start_byte: u32 = 0,
    stream_end_byte: u32 = 0,
    skip_lines: u16 = 0,
    indent_first_line: bool = false,
    after_heading: bool = false,
};

pub const ChapterLocation = struct {
    spine_index: u16 = 0,
    byte_offset: u32 = 0,
};

pub const ChapterPageIndex = struct {
    spine_index: u16 = 0,
    pages: [MAX_CHAPTER_PAGES]PageSpan = @splat(.{}),
    page_count: usize = 0,
    total_lines: u32 = 0,
    truncated: bool = false,

    /// Deterministically maps a bookmark byte offset to its reflowed page index.
    pub fn pageForByteOffset(self: *const ChapterPageIndex, byte_offset: u32) u32 {
        if (self.page_count == 0) return 0;
        for (0..self.page_count) |i| {
            const p = self.pages[i];
            if (byte_offset < p.end_byte or i + 1 == self.page_count) {
                return @intCast(i);
            }
        }
        return @intCast(self.page_count - 1);
    }

    pub fn locationForPage(self: *const ChapterPageIndex, page_index: u32) EpubError!ChapterLocation {
        if (page_index >= self.page_count) return error.PageOutOfRange;
        return .{
            .spine_index = self.spine_index,
            .byte_offset = self.pages[page_index].start_byte,
        };
    }
};

pub const LineSink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, line: *const ReflowLine) void,

    pub fn emit(self: LineSink, line: *const ReflowLine) void {
        self.emit_fn(self.ctx, line);
    }
};

pub fn decodeEntity(body: []const u8, out: []u8) usize {
    if (body.len == 0 or out.len == 0) return 0;
    if (std.mem.eql(u8, body, "amp")) return writeSlice(out, "&");
    if (std.mem.eql(u8, body, "lt")) return writeSlice(out, "<");
    if (std.mem.eql(u8, body, "gt")) return writeSlice(out, ">");
    if (std.mem.eql(u8, body, "quot")) return writeSlice(out, "\"");
    if (std.mem.eql(u8, body, "apos")) return writeSlice(out, "'");
    if (std.mem.eql(u8, body, "nbsp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "ensp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "emsp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "shy")) return writeSlice(out, "\xC2\xAD");
    if (std.mem.eql(u8, body, "lsquo")) return writeSlice(out, "\xE2\x80\x98");
    if (std.mem.eql(u8, body, "rsquo")) return writeSlice(out, "\xE2\x80\x99");
    if (std.mem.eql(u8, body, "ldquo")) return writeSlice(out, "\xE2\x80\x9C");
    if (std.mem.eql(u8, body, "rdquo")) return writeSlice(out, "\xE2\x80\x9D");
    if (std.mem.eql(u8, body, "mdash")) return writeSlice(out, "\xE2\x80\x94");
    if (std.mem.eql(u8, body, "ndash")) return writeSlice(out, "\xE2\x80\x93");
    if (std.mem.eql(u8, body, "hellip")) return writeSlice(out, "\xE2\x80\xA6");
    if (std.mem.eql(u8, body, "middot")) return writeSlice(out, "\xC2\xB7");

    if (body[0] == '#' and body.len >= 2) {
        const is_hex = (body[1] == 'x' or body[1] == 'X');
        const digits = if (is_hex) body[2..] else body[1..];
        if (digits.len == 0) return 0;
        for (digits) |ch| {
            const ok = if (is_hex) std.ascii.isHex(ch) else std.ascii.isDigit(ch);
            if (!ok) return 0;
        }
        const cp_opt: ?u21 = std.fmt.parseInt(u21, digits, if (is_hex) 16 else 10) catch null;
        if (cp_opt) |cp| {
            if (cp == 0 or cp == 0x7F or (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r')) return 0;
            if (!std.unicode.utf8ValidCodepoint(cp)) return 0;
            const needed = std.unicode.utf8CodepointSequenceLength(cp) catch return 0;
            if (needed > out.len) return 0;
            return std.unicode.utf8Encode(cp, out) catch 0;
        }
    }
    return 0;
}

const WrapState = struct {
    line: ReflowLine = .{},
    line_px: u16 = 0,
    word_buf: [MAX_LINE_BYTES]u8 = @splat(0),
    word_src_start: [MAX_LINE_BYTES]u32 = @splat(0),
    word_src_end: [MAX_LINE_BYTES]u32 = @splat(0),
    word_len: usize = 0,
    word_start_byte: u32 = 0,
    emitted: u32 = 0,
    max_cols: usize,
    max_bytes: usize,
    font: ?ui_gfx.FontId,
    monospace: bool,
    font_bold: bool,
    text_w_px: u16,
    indent_px: u16,
    space_px: u16,
    hyphen_px: u16,
    next_line_indented: bool,
    after_heading: bool,
    in_heading: bool = false,
    para_line_count: u16 = 0,
    sink: LineSink,

    fn init(cfg: ReflowConfig, sink: LineSink) WrapState {
        const fid = cfg.font;
        const tw: u16 = if (fid != null) cfg.contentTextWidth() else 0;
        const ind: u16 = if (fid != null) @min(cfg.first_line_indent_px, tw / 3) else 0;
        return .{
            .max_cols = @min(cfg.charsPerLine(), MAX_LINE_BYTES),
            .max_bytes = @min(@max(@as(usize, cfg.max_line_bytes), 12), MAX_LINE_BYTES),
            .font = fid,
            .monospace = cfg.monospace,
            .font_bold = cfg.font_bold,
            .text_w_px = tw,
            .indent_px = ind,
            .space_px = if (fid) |f| @max(measureProseText(f, " ", cfg.monospace, false), 1) else 0,
            .hyphen_px = if (fid) |f| @max(measureProseText(f, "-", cfg.monospace, cfg.font_bold), 1) else 0,
            .next_line_indented = (fid != null and ind > 0 and cfg.initial_indent),
            .after_heading = cfg.initial_after_heading,
            .sink = sink,
        };
    }

    fn beginLine(
        self: *WrapState,
        start_byte: u32,
        split_root_byte: u32,
        split_line_offset: u16,
        split_root_indented: bool,
        split_root_after_heading: bool,
    ) void {
        self.line.start_byte = start_byte;
        self.line.split_root_byte = split_root_byte;
        self.line.split_line_offset = split_line_offset;
        self.line.is_indented = (self.font != null and self.next_line_indented and !self.in_heading);
        self.line.is_heading = self.in_heading;
        self.line.after_heading_before = self.after_heading;
        self.line.split_root_indented = if (split_line_offset > 0) split_root_indented else self.line.is_indented;
        self.line.split_root_after_heading = if (split_line_offset > 0) split_root_after_heading else self.after_heading;
        self.line_px = 0;
    }

    fn emitMidLine(self: *WrapState) void {
        self.sink.emit(&self.line);
        self.emitted += 1;
        self.para_line_count +|= 1;
        self.line = .{};
        self.line_px = 0;
        self.next_line_indented = false;
    }

    fn emitBlockEnd(self: *WrapState, end_byte: u32) void {
        if (self.line.len == 0) return;
        const short_block = (self.para_line_count == 0 and self.line.len <= 48);
        const was_heading_or_title = self.in_heading or (self.after_heading and short_block);
        self.line.is_paragraph_end = true;
        self.line.end_byte = end_byte;
        self.line.word_end_byte = @max(self.line.word_end_byte, end_byte);
        self.sink.emit(&self.line);
        self.emitted += 1;
        self.line = .{};
        self.line_px = 0;
        self.para_line_count = 0;
        self.after_heading = was_heading_or_title;
        self.next_line_indented = (self.font != null and self.indent_px > 0 and !was_heading_or_title);
    }

    fn appendWordBytes(self: *WrapState, bytes: []const u8, src_start: u32, src_end: u32) void {
        if (bytes.len > MAX_LINE_BYTES -| self.word_len) {
            self.flushWord(src_start);
            self.word_start_byte = src_start;
        }
        const n = @min(bytes.len, MAX_LINE_BYTES -| self.word_len);
        for (0..n) |k| {
            self.word_buf[self.word_len + k] = bytes[k];
            self.word_src_start[self.word_len + k] = src_start;
            self.word_src_end[self.word_len + k] = src_end;
        }
        self.word_len += n;
    }

    fn flushWord(self: *WrapState, word_end_byte: u32) void {
        if (self.word_len == 0) return;
        const orig_len = self.word_len;
        var rem_buf: [MAX_LINE_BYTES]u8 = @splat(0);
        var rem_s: [MAX_LINE_BYTES]u32 = @splat(0);
        var rem_e: [MAX_LINE_BYTES]u32 = @splat(0);
        @memcpy(rem_buf[0..orig_len], self.word_buf[0..orig_len]);
        @memcpy(rem_s[0..orig_len], self.word_src_start[0..orig_len]);
        @memcpy(rem_e[0..orig_len], self.word_src_end[0..orig_len]);
        var rem: []const u8 = rem_buf[0..orig_len];
        var rem_start_slice: []const u32 = rem_s[0..orig_len];
        var rem_end_slice: []const u32 = rem_e[0..orig_len];
        self.word_len = 0;

        var cur_word_start: u32 = self.word_start_byte;
        var split_root_byte: u32 = 0;
        var split_line_offset: u16 = 0;
        var split_root_indented: bool = false;
        var split_root_after_heading: bool = false;

        var clean_buf: [MAX_LINE_BYTES]u8 = @splat(0);
        var clean_s: [MAX_LINE_BYTES]u32 = @splat(0);
        var clean_e: [MAX_LINE_BYTES]u32 = @splat(0);

        while (rem.len > 0) {
            const clean_len = stripSoftHyphensWithOffsets(
                rem,
                rem_start_slice,
                rem_end_slice,
                &clean_buf,
                &clean_s,
                &clean_e,
            );
            if (clean_len == 0) break;

            const sep: usize = if (self.line.len > 0) 1 else 0;
            const limit_bytes: usize = if (self.font != null) self.max_bytes else self.max_cols;
            const avail_bytes: usize = limit_bytes -| (self.line.len + sep);

            const line_will_indent = if (self.line.len > 0)
                self.line.is_indented
            else
                (self.font != null and self.next_line_indented and !self.in_heading);
            const eff_max_px: u16 = if (self.font != null)
                @max(self.text_w_px -| (if (line_will_indent) self.indent_px else 0), 16)
            else
                0;
            const sep_px: u16 = if (self.line.len > 0) self.space_px else 0;
            const avail_px: u16 = if (self.font != null) eff_max_px -| (self.line_px +| sep_px) else 0;
            const word_px: u16 = if (self.font) |fid| measureProseText(fid, clean_buf[0..clean_len], self.monospace, self.font_bold) else 0;

            const fits = if (self.font != null)
                (clean_len <= avail_bytes and word_px <= avail_px)
            else
                (clean_len <= avail_bytes);

            if (fits) {
                if (self.line.len == 0) {
                    self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading);
                } else {
                    self.line.buf[self.line.len] = ' ';
                    self.line.len += 1;
                    self.line_px +|= self.space_px;
                }
                @memcpy(self.line.buf[self.line.len .. self.line.len + clean_len], clean_buf[0..clean_len]);
                self.line.len += @intCast(clean_len);
                self.line_px +|= word_px;
                self.line.end_byte = word_end_byte;
                self.line.word_end_byte = word_end_byte;
                break;
            }

            if (avail_bytes >= 2) {
                const brk_opt: ?HyphenBreak = if (self.font) |fid|
                    findHyphenBreakPx(rem, avail_bytes, avail_px, fid, self.hyphen_px, self.monospace, self.font_bold)
                else
                    findHyphenBreak(rem, avail_bytes);
                if (brk_opt) |brk| {
                    if (split_line_offset == 0) {
                        split_root_byte = if (self.line.len > 0) self.line.start_byte else cur_word_start;
                        split_root_indented = if (self.line.len > 0) self.line.is_indented else line_will_indent;
                        split_root_after_heading = if (self.line.len > 0) self.line.after_heading_before else self.after_heading;
                    }
                    var part_buf: [MAX_LINE_BYTES]u8 = @splat(0);
                    var plen = stripSoftHyphens(rem[0..brk.prefix_end], &part_buf);
                    if (brk.append_hyphen and plen < part_buf.len) {
                        part_buf[plen] = '-';
                        plen += 1;
                    }
                    if (self.line.len == 0) {
                        self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading);
                    } else {
                        self.line.buf[self.line.len] = ' ';
                        self.line.len += 1;
                    }
                    const copy_n = @min(plen, limit_bytes -| self.line.len);
                    @memcpy(self.line.buf[self.line.len .. self.line.len + copy_n], part_buf[0..copy_n]);
                    self.line.len += @intCast(copy_n);
                    const next_start_byte: u32 = if (brk.next_start < rem_start_slice.len) rem_start_slice[brk.next_start] else word_end_byte;
                    self.line.end_byte = if (brk.append_hyphen) next_start_byte else rem_end_slice[brk.prefix_end - 1];
                    self.line.word_end_byte = word_end_byte;
                    self.emitMidLine();
                    split_line_offset += 1;
                    rem = rem[brk.next_start..];
                    rem_start_slice = rem_start_slice[brk.next_start..];
                    rem_end_slice = rem_end_slice[brk.next_start..];
                    cur_word_start = next_start_byte;
                    continue;
                }
            }

            if (self.line.len > 0) {
                self.emitMidLine();
                continue;
            }

            var cut: usize = if (self.font) |fid|
                fitPrefixPx(clean_buf[0..clean_len], limit_bytes, eff_max_px, fid, self.monospace, self.font_bold)
            else
                ui_gfx.utf8SafeLen(clean_buf[0..@min(clean_len, limit_bytes)]);
            if (cut == 0) {
                const seq = std.unicode.utf8ByteSequenceLength(clean_buf[0]) catch 1;
                cut = @min(seq, clean_len);
            }
            if (split_line_offset == 0) {
                split_root_byte = cur_word_start;
                split_root_indented = line_will_indent;
                split_root_after_heading = self.after_heading;
            }
            self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading);
            @memcpy(self.line.buf[0..cut], clean_buf[0..cut]);
            self.line.len = @intCast(cut);
            self.line_px = if (self.font) |fid| measureProseText(fid, clean_buf[0..cut], self.monospace, self.font_bold) else 0;
            self.line.end_byte = if (cut < clean_len) clean_e[cut - 1] else word_end_byte;
            self.line.word_end_byte = word_end_byte;
            if (cut < clean_len) {
                self.emitMidLine();
                split_line_offset += 1;
                const tail_len = clean_len - cut;
                @memcpy(rem_buf[0..tail_len], clean_buf[cut..clean_len]);
                @memcpy(rem_s[0..tail_len], clean_s[cut..clean_len]);
                @memcpy(rem_e[0..tail_len], clean_e[cut..clean_len]);
                rem = rem_buf[0..tail_len];
                rem_start_slice = rem_s[0..tail_len];
                rem_end_slice = rem_e[0..tail_len];
                cur_word_start = rem_s[0];
            } else {
                break;
            }
        }
    }
};

/// Streams XHTML into word-wrapped lines without allocating or buffering full chapters.
pub noinline fn streamReflowXhtml(xhtml: []const u8, cfg: ReflowConfig, sink: LineSink) u32 {
    var ws = WrapState.init(cfg, sink);
    var skip_depth: usize = 0;

    var i: usize = 0;
    while (i < xhtml.len) {
        const b = xhtml[i];
        if (b == '<') {
            if (std.mem.startsWith(u8, xhtml[i..], "<!--")) {
                const close_rel = std.mem.indexOf(u8, xhtml[i + 4 ..], "-->") orelse break;
                i = i + 4 + close_rel + 3;
                continue;
            }
            if (std.mem.startsWith(u8, xhtml[i..], "<![CDATA[")) {
                const close_rel = std.mem.indexOf(u8, xhtml[i + 9 ..], "]]>") orelse break;
                i = i + 9 + close_rel + 3;
                continue;
            }
            const gt_rel = std.mem.indexOfScalar(u8, xhtml[i..], '>') orelse break;
            const tag = xhtml[i .. i + gt_rel + 1];
            const tag_end: u32 = @intCast(i + gt_rel + 1);
            if (isSkippedContainerOpen(tag) and !isSelfClosingTag(tag)) {
                if (skip_depth < MAX_XML_NESTING_DEPTH) skip_depth += 1;
            } else if (isSkippedContainerClose(tag)) {
                if (skip_depth > 0) skip_depth -= 1;
            } else if (skip_depth == 0) {
                if (isHeadingOpenTag(tag) and !isSelfClosingTag(tag)) {
                    ws.flushWord(@intCast(i));
                    ws.emitBlockEnd(tag_end);
                    ws.in_heading = true;
                } else if (isBlockBreakTag(tag)) {
                    ws.flushWord(@intCast(i));
                    ws.emitBlockEnd(tag_end);
                    if (isHeadingCloseTag(tag)) ws.in_heading = false;
                }
            }
            i = tag_end;
            continue;
        }
        if (skip_depth > 0) {
            i += 1;
            continue;
        }
        if (isAsciiSpace(b)) {
            ws.flushWord(@intCast(i));
            i += 1;
            continue;
        }
        if (b == 0xE3 and xhtml.len - i > 2 and xhtml[i + 1] == 0x80 and xhtml[i + 2] == 0x80) {
            ws.flushWord(@intCast(i));
            i += 3;
            continue;
        }
        if (ws.word_len == 0) ws.word_start_byte = @intCast(i);

        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi_rel| {
                var dec_buf: [8]u8 = undefined;
                const dlen = decodeEntity(xhtml[i + 1 .. i + semi_rel], &dec_buf);
                if (dlen > 0) {
                    ws.appendWordBytes(dec_buf[0..dlen], @intCast(i), @intCast(i + semi_rel + 1));
                    i += semi_rel + 1;
                    continue;
                }
            }
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (seq_len == 1) {
            ws.appendWordBytes(xhtml[i .. i + 1], @intCast(i), @intCast(i + 1));
            i += 1;
        } else if (seq_len > 1 and seq_len <= xhtml.len - i and (std.unicode.utf8Decode(xhtml[i .. i + seq_len]) catch null) != null) {
            ws.appendWordBytes(xhtml[i .. i + seq_len], @intCast(i), @intCast(i + seq_len));
            i += seq_len;
        } else {
            ws.appendWordBytes("?", @intCast(i), @intCast(i + 1));
            i += 1;
        }
    }

    ws.flushWord(@intCast(xhtml.len));
    ws.emitBlockEnd(@intCast(xhtml.len));
    return ws.emitted;
}

/// Builds a compact chapter-local page index (`PageSpan` table) directly into `out` (zero stack copy).
pub noinline fn indexChapterPagesInto(xhtml: []const u8, spine_index: u16, cfg: ReflowConfig, out: *ChapterPageIndex) void {
    out.* = .{ .spine_index = spine_index };
    const State = struct {
        index: *ChapterPageIndex,
        proportional: bool,
        lines_per_page: usize,
        base_usable_h: u32,
        heading_reserve_px: u32,
        body_lh: u32,
        head_lh: u32,
        line_step: u32,
        para_gap: u32,
        lines_in_cur_page: usize = 0,
        cur_page_y: u32 = 0,

        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.index.total_lines += 1;
            const s_end = @max(line.end_byte, line.word_end_byte);

            if (self.proportional and self.lines_in_cur_page > 0) {
                const page_h: u32 = if (self.index.page_count == 1)
                    @max(self.base_usable_h -| self.heading_reserve_px, self.body_lh)
                else
                    self.base_usable_h;
                const req_h: u32 = if (line.is_heading) self.head_lh else self.body_lh;
                if (self.cur_page_y + req_h > page_h or self.lines_in_cur_page >= 40) {
                    self.lines_in_cur_page = 0;
                    self.cur_page_y = 0;
                }
            }

            if (self.lines_in_cur_page == 0) {
                if (self.index.page_count >= MAX_CHAPTER_PAGES) {
                    self.index.truncated = true;
                    return;
                }
                const s_start = if (line.split_line_offset > 0) line.split_root_byte else line.start_byte;
                const s_indent = if (line.split_line_offset > 0) line.split_root_indented else line.is_indented;
                const s_after_h = if (line.split_line_offset > 0) line.split_root_after_heading else line.after_heading_before;
                self.index.pages[self.index.page_count] = .{
                    .start_byte = line.start_byte,
                    .end_byte = line.end_byte,
                    .line_count = 1,
                    .stream_start_byte = s_start,
                    .stream_end_byte = s_end,
                    .skip_lines = line.split_line_offset,
                    .indent_first_line = s_indent,
                    .after_heading = s_after_h,
                };
                self.index.page_count += 1;
                self.lines_in_cur_page = 1;
                self.cur_page_y = 0;
            } else {
                const slot = &self.index.pages[self.index.page_count - 1];
                slot.end_byte = line.end_byte;
                slot.stream_end_byte = @max(slot.stream_end_byte, s_end);
                slot.line_count +|= 1;
                self.lines_in_cur_page += 1;
            }

            if (self.proportional) {
                const is_page0_title = (self.index.page_count == 1 and
                    self.lines_in_cur_page <= 2 and
                    line.is_paragraph_end and
                    (line.is_heading or (line.after_heading_before and line.len <= 48)));
                if (!is_page0_title) {
                    const step: u32 = if (line.is_heading) (self.head_lh + 14) else self.line_step;
                    self.cur_page_y += step;
                    if (line.is_paragraph_end) self.cur_page_y += self.para_gap;
                }
            } else if (self.lines_in_cur_page >= self.lines_per_page) {
                self.lines_in_cur_page = 0;
            }
        }
    };

    const ch: u32 = cfg.effectiveContentHeight();
    const pm = if (cfg.font) |fid|
        proseMetricsEx(cfg.margins.contentWidth(cfg.viewport_w), fid, cfg.font_size_pt, cfg.line_spacing_pct, cfg.para_spacing_px)
    else
        ProseMetrics{
            .pad_x = 0,
            .text_w = 0,
            .indent_px = 0,
            .line_height = 14,
            .line_step = 18,
            .line_gap = 4,
            .para_gap = 8,
        };

    var st = State{
        .index = out,
        .proportional = cfg.font != null,
        .lines_per_page = cfg.linesPerPage(),
        .base_usable_h = @max(ch -| 48, pm.line_height),
        .heading_reserve_px = cfg.heading_reserve_px,
        .body_lh = pm.line_height,
        .head_lh = ui_gfx.lineHeight(.sans_34_bold),
        .line_step = pm.line_step,
        .para_gap = pm.para_gap,
    };
    _ = streamReflowXhtml(xhtml, cfg, .{ .ctx = &st, .emit_fn = State.onLine });
}

pub fn indexChapterPages(xhtml: []const u8, spine_index: u16, cfg: ReflowConfig) ChapterPageIndex {
    var out: ChapterPageIndex = undefined;
    indexChapterPagesInto(xhtml, spine_index, cfg, &out);
    return out;
}

/// Streams a single reflowed page (`page_index`) directly into `sink` (zero caller line buffer).
pub noinline fn extractPageLinesWithSink(xhtml: []const u8, page_index_table: *const ChapterPageIndex, page_index: u32, cfg: ReflowConfig, max_lines: usize, sink: LineSink) EpubError!usize {
    if (page_index >= page_index_table.page_count) return error.PageOutOfRange;
    const span = page_index_table.pages[page_index];
    if (span.start_byte >= span.end_byte) return 0;
    const s_start: usize = @min(if (span.skip_lines > 0) span.stream_start_byte else span.start_byte, xhtml.len);
    const s_end: usize = @min(if (span.stream_end_byte >= span.end_byte) span.stream_end_byte else span.end_byte, xhtml.len);
    if (s_start >= s_end) return 0;
    const max_take: usize = if (span.line_count > 0) @min(max_lines, span.line_count) else max_lines;
    const Forwarder = struct {
        sink: LineSink,
        max_take: usize,
        skip_rem: u16,
        count: usize = 0,
        base_offset: u32,
        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.skip_rem > 0) {
                self.skip_rem -= 1;
                return;
            }
            if (self.count >= self.max_take) return;
            var copy = line.*;
            copy.start_byte +|= self.base_offset;
            copy.end_byte +|= self.base_offset;
            copy.word_end_byte +|= self.base_offset;
            copy.split_root_byte +|= self.base_offset;
            self.sink.emit(&copy);
            self.count += 1;
        }
    };
    var fwd = Forwarder{ .sink = sink, .max_take = max_take, .skip_rem = span.skip_lines, .base_offset = @intCast(s_start) };
    var page_cfg = cfg;
    page_cfg.initial_indent = span.indent_first_line;
    page_cfg.initial_after_heading = span.after_heading;
    _ = streamReflowXhtml(xhtml[s_start..s_end], page_cfg, .{ .ctx = &fwd, .emit_fn = Forwarder.onLine });
    return fwd.count;
}

/// Renders a single reflowed page (`page_index`) directly into `out_lines`.
pub fn extractPageLines(xhtml: []const u8, page_index_table: *const ChapterPageIndex, page_index: u32, cfg: ReflowConfig, out_lines: []ReflowLine) EpubError!usize {
    const Col = struct {
        out: []ReflowLine,
        n: usize = 0,
        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.n < self.out.len) {
                self.out[self.n] = line.*;
                self.n += 1;
            }
        }
    };
    var col = Col{ .out = out_lines };
    return extractPageLinesWithSink(xhtml, page_index_table, page_index, cfg, out_lines.len, .{ .ctx = &col, .emit_fn = Col.onLine });
}

const HyphenBreak = struct {
    prefix_end: usize,
    next_start: usize,
    append_hyphen: bool,
};

fn stripSoftHyphens(src: []const u8, dst: []u8) usize {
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

fn stripSoftHyphensWithOffsets(
    src: []const u8,
    src_start: []const u32,
    src_end: []const u32,
    dst: []u8,
    dst_start: []u32,
    dst_end: []u32,
) usize {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == 0xC2 and src.len - i > 1 and src[i + 1] == 0xAD) {
            i += 2;
            continue;
        }
        dst[out_i] = src[i];
        dst_start[out_i] = src_start[i];
        dst_end[out_i] = src_end[i];
        out_i += 1;
        i += 1;
    }
    return out_i;
}

fn findHyphenBreak(word: []const u8, avail: usize) ?HyphenBreak {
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

fn findHyphenBreakPx(word: []const u8, avail_bytes: usize, avail_px: u16, font: ui_gfx.FontId, hyphen_px: u16, monospace: bool, font_bold: bool) ?HyphenBreak {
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

fn fitPrefixPx(clean: []const u8, max_bytes: usize, max_px: u16, font: ui_gfx.FontId, monospace: bool, font_bold: bool) usize {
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

fn isSkippedContainerOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

fn isSkippedContainerClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
}

fn isHeadingOpenTag(tag: []const u8) bool {
    return startsWithTag(tag, "<h1") or startsWithTag(tag, "<h2") or startsWithTag(tag, "<h3");
}

fn isHeadingCloseTag(tag: []const u8) bool {
    return startsWithTag(tag, "</h1") or startsWithTag(tag, "</h2") or startsWithTag(tag, "</h3");
}

fn isBlockBreakTag(tag: []const u8) bool {
    return startsWithTag(tag, "</p") or startsWithTag(tag, "<p") or
        startsWithTag(tag, "<br") or startsWithTag(tag, "</div") or
        startsWithTag(tag, "</h1") or startsWithTag(tag, "</h2") or
        startsWithTag(tag, "</h3") or startsWithTag(tag, "</li");
}

fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or isTagDelimiter(tag[prefix.len]);
}

fn writeSlice(dst: []u8, s: []const u8) usize {
    const n = @min(dst.len, s.len);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

test "OPF and NCX extraction with entities and RTL spine progression" {
    const opf =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        \\  <metadata>
        \\    <dc:title>Dune &amp; Arrakis</dc:title>
        \\    <dc:creator>Frank Herbert</dc:creator>
        \\    <dc:language>en</dc:language>
        \\  </metadata>
        \\  <manifest>
        \\    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
        \\    <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
        \\    <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
        \\  </manifest>
        \\  <spine page-progression-direction="rtl">
        \\    <itemref idref="ch1"/>
        \\    <itemref idref="ch2"/>
        \\  </spine>
        \\</package>
    ;

    const pkg = try parseOpf(opf);
    try std.testing.expectEqualStrings("Dune & Arrakis", pkg.title());
    try std.testing.expectEqualStrings("Frank Herbert", pkg.author());
    try std.testing.expect(pkg.rtl_progression);
    try std.testing.expectEqual(@as(usize, 2), pkg.spine_count);
    try std.testing.expectEqualStrings("text/ch1.xhtml", pkg.spine[0].href());
    try std.testing.expectEqual(@as(?usize, 1), pkg.findSpineByHref("text/ch2.xhtml#sec3"));

    const ncx =
        \\<ncx><navMap>
        \\  <navPoint id="n1"><navLabel><text>Book I &mdash; Dune</text></navLabel><content src="text/ch1.xhtml#top"/>
        \\    <navPoint id="n1a"><navLabel><text>Chapter 1</text></navLabel><content src="text/ch1.xhtml#c1"/></navPoint>
        \\  </navPoint>
        \\  <navPoint id="n2"><navLabel><text>Book II</text></navLabel><content src="text/ch2.xhtml"/></navPoint>
        \\</navMap></ncx>
    ;

    var toc: [8]TocNavPoint = undefined;
    const n = try parseNcx(ncx, &toc);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u8, 0), toc[0].depth);
    try std.testing.expectEqualStrings("Book I \xE2\x80\x94 Dune", toc[0].label());
    try std.testing.expectEqual(@as(u8, 1), toc[1].depth);
    try std.testing.expectEqualStrings("text/ch1.xhtml", toc[1].src());
    try std.testing.expectEqual(@as(u8, 0), toc[2].depth);
}

test "streaming XHTML reflow, entity decode, pagination, and deterministic bookmark mapping" {
    const xhtml =
        \\<html><head><title>Ignored Header</title><style>p{color:black}</style></head>
        \\<body>
        \\<h1>Chapter One</h1>
        \\<p>Fear is the mind-killer &amp; the little-death that brings total obliteration.</p>
        \\<p>I will face my fear &#x2014; I will permit it to pass over me and through me.</p>
        \\</body></html>
    ;

    // Compact viewport forces multiple pages for deterministic bookmark mapping check.
    const cfg_small = ReflowConfig{
        .viewport_w = 400,
        .viewport_h = 200,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 20,
        .line_spacing_pct = 140,
    };
    const idx_small = indexChapterPages(xhtml, 0, cfg_small);
    try std.testing.expect(idx_small.page_count >= 2);
    try std.testing.expect(idx_small.total_lines >= 4);

    // Extract page 0 lines and verify <head>/<style> were skipped and &amp; decoded.
    var lines: [16]ReflowLine = undefined;
    const lcount = try extractPageLines(xhtml, &idx_small, 0, cfg_small, &lines);
    try std.testing.expect(lcount >= 1);
    try std.testing.expectEqualStrings("Chapter One", lines[0].text());

    // Bookmark at page 1 start maps deterministically even after font size change!
    const loc = try idx_small.locationForPage(1);
    try std.testing.expectEqual(@as(u32, 1), idx_small.pageForByteOffset(loc.byte_offset));

    const cfg_large = ReflowConfig{
        .viewport_w = 400,
        .viewport_h = 200,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 12,
        .line_spacing_pct = 120,
    };
    const idx_large = indexChapterPages(xhtml, 0, cfg_large);
    try std.testing.expect(idx_large.page_count <= idx_small.page_count);
    const mapped_page = idx_large.pageForByteOffset(loc.byte_offset);
    try std.testing.expect(mapped_page < idx_large.page_count);
}

test "EPUB parser rejects malformed and truncated adversarial XML safely" {
    try std.testing.expectError(error.InvalidOpf, parseOpf("<notpackage/>"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><manifest><item id=\"a\" href=\"x.xhtml\""));
    try std.testing.expectError(error.InvalidOpf, parseOpf("<package><manifest></manifest><spine></spine></package>"));
    var toc: [4]TocNavPoint = undefined;
    try std.testing.expectError(error.InvalidNcx, parseNcx("<ncx></ncx>", &toc));
    try std.testing.expectError(error.MalformedTag, parseNcx("<ncx><navMap><navPoint id=\"1\"", &toc));

    var out: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), decodeEntity("bogus", &out));
    try std.testing.expectEqual(@as(usize, 0), decodeEntity("#x99999999", &out));
    try std.testing.expectEqual(@as(usize, 1), decodeEntity("#65", &out));
    try std.testing.expectEqual(@as(u8, 'A'), out[0]);
}

test "epub_adapter subtraction-safe EOF bounds for OPF tags, UTF-8, soft hyphens, and CJK spaces" {
    // Truncated <item and <itemref right at EOF must not read past xml.len.
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><item"));
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><itemref"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><manifest><item"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><spine><itemref"));

    // Truncated ideographic space (E3 80) and truncated 3-byte UTF-8 at EOF reflow safely.
    const trunc_xhtml = "<p>hello\xE3\x80</p><p>tail\xE2\x82";
    const idx = indexChapterPages(trunc_xhtml, 0, .{});
    try std.testing.expect(idx.page_count >= 1);

    // Trailing 0xC2 byte (half soft-hyphen) and trailing '-' do not read past slice end.
    var clean_buf: [16]u8 = undefined;
    const stripped = stripSoftHyphens("ab\xC2\xADcd\xC2", &clean_buf);
    try std.testing.expectEqualStrings("abcd\xC2", clean_buf[0..stripped]);
    try std.testing.expect(findHyphenBreak("word-", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2\xADcd", 3) != null);

    // utf8SafeLen handles truncated multi-byte sequences cleanly.
    try std.testing.expectEqual(@as(usize, 2), ui_gfx.utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), ui_gfx.utf8SafeLen("hi\xE2\x82\xAC"));
}

test "Audit #3: parseOpf resolves all spine chapters with 0 empty hrefs and opens last chapter across bundled corpus" {
    const zip_mod = @import("zip_reader.zig");
    const books = [_]struct { path: []const u8, min_spine: usize }{
        .{ .path = "content/library/Alice's Adventures in Wonderland - Lewis Carroll.epub", .min_spine = 12 },
        .{ .path = "content/library/Narrative of the Life of Frederick Douglass - Frederick Douglass.epub", .min_spine = 5 },
        .{ .path = "content/library/The Importance of Being Earnest - Oscar Wilde.epub", .min_spine = 3 },
        .{ .path = "content/library/stress_many_chapters.epub", .min_spine = 80 },
    };

    const scratch = try std.testing.allocator.alloc(u8, 512 * 1024);
    defer std.testing.allocator.free(scratch);
    const pkg = try std.testing.allocator.create(OpfPackage);
    defer std.testing.allocator.destroy(pkg);

    for (books) |tc| {
        const raw = try std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            tc.path,
            std.testing.allocator,
            .limited(16 * 1024 * 1024),
        );
        defer std.testing.allocator.free(raw);

        const archive = try zip_mod.ZipArchive.parse(raw);
        var cont_buf: [1024]u8 = undefined;
        const cont_xml = try archive.readEntryByName(raw, "META-INF/container.xml", &cont_buf);
        const opf_path = zip_mod.extractContainerRootfile(cont_xml) orelse return error.TestUnexpectedResult;
        const opf_xml = try archive.readEntryByName(raw, opf_path, scratch);

        try parseOpfInto(opf_xml, pkg);
        try std.testing.expect(!pkg.truncated);
        try std.testing.expectEqual(@as(usize, pkg.total_spine_count), pkg.spine_count);
        try std.testing.expect(pkg.spine_count >= tc.min_spine);

        // Zero empty hrefs across every spine entry.
        for (0..pkg.spine_count) |si| {
            try std.testing.expect(pkg.spine[si].href().len > 0);
        }

        // O(1)-RAM on-demand resolver agrees with last spine entry.
        const last_idx = pkg.spine_count - 1;
        const on_demand = (try resolveSpineHrefInOpf(opf_xml, last_idx)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(pkg.spine[last_idx].href(), on_demand);

        // Open and reflow the very last spine chapter from the ZIP archive.
        var ch_path_buf: [192]u8 = undefined;
        const last_ch_path = zip_mod.resolveOpfHref(opf_path, pkg.spine[last_idx].href(), &ch_path_buf) orelse return error.TestUnexpectedResult;
        const last_xhtml = try archive.readEntryByName(raw, last_ch_path, scratch);
        try std.testing.expect(last_xhtml.len > 0);
        const page_idx = indexChapterPages(last_xhtml, @intCast(last_idx), .{});
        try std.testing.expect(page_idx.total_lines >= 1);
    }

    // Sweep all 4 fixture EPUBs: 0 truncated spines, 0 dropped items, 0 empty hrefs.
    var lib_dir = try std.Io.Dir.cwd().openDir(std.testing.io, "content/library", .{ .iterate = true });
    defer lib_dir.close(std.testing.io);
    var it = lib_dir.iterate();
    var swept: usize = 0;
    while (try it.next(std.testing.io)) |dirent| {
        if (!std.mem.endsWith(u8, dirent.name, ".epub")) continue;
        const raw = try lib_dir.readFileAlloc(std.testing.io, dirent.name, std.testing.allocator, .limited(16 * 1024 * 1024));
        defer std.testing.allocator.free(raw);
        const archive = try zip_mod.ZipArchive.parse(raw);
        var cont_buf: [1024]u8 = undefined;
        const cont_xml = try archive.readEntryByName(raw, "META-INF/container.xml", &cont_buf);
        const opf_path = zip_mod.extractContainerRootfile(cont_xml) orelse return error.TestUnexpectedResult;
        const opf_xml = try archive.readEntryByName(raw, opf_path, scratch);
        try parseOpfInto(opf_xml, pkg);
        try std.testing.expect(!pkg.truncated);
        try std.testing.expectEqual(@as(usize, pkg.total_spine_count), pkg.spine_count);
        for (0..pkg.spine_count) |si| {
            try std.testing.expect(pkg.spine[si].href().len > 0);
        }
        swept += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), swept);
}

test "Audit #6: hyphenated and soft-hyphenated words straddling page boundaries never duplicate" {
    // 1 line per page forces every line wrap onto a fresh page boundary!
    const cfg = ReflowConfig{
        .viewport_w = 290,
        .viewport_h = 80,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 12,
        .line_spacing_pct = 200,
    };
    try std.testing.expectEqual(@as(usize, 1), cfg.linesPerPage());

    // Case 1: Explicit ASCII hyphenated word straddling Page 0 -> Page 1.
    const ascii_xhtml = "<p>alpha beta gamma-delta epsilon</p>";
    const idx1 = indexChapterPages(ascii_xhtml, 0, cfg);
    try std.testing.expect(idx1.page_count >= 2);
    var p0_lines: [4]ReflowLine = undefined;
    var p1_lines: [4]ReflowLine = undefined;
    const n0 = try extractPageLines(ascii_xhtml, &idx1, 0, cfg, &p0_lines);
    const n1 = try extractPageLines(ascii_xhtml, &idx1, 1, cfg, &p1_lines);
    try std.testing.expectEqual(@as(usize, 1), n0);
    try std.testing.expectEqual(@as(usize, 1), n1);
    try std.testing.expect(std.mem.endsWith(u8, p0_lines[0].text(), "gamma-"));
    try std.testing.expect(std.mem.startsWith(u8, p1_lines[0].text(), "delta"));
    try std.testing.expect(std.mem.indexOf(u8, p0_lines[0].text(), "delta") == null);
    try std.testing.expect(std.mem.indexOf(u8, p1_lines[0].text(), "gamma") == null);

    // Case 2: Soft-hyphen (&shy;) word straddling Page 0 -> Page 1.
    const shy_xhtml = "<p>alpha beta gamma&shy;delta epsilon</p>";
    const idx2 = indexChapterPages(shy_xhtml, 0, cfg);
    try std.testing.expect(idx2.page_count >= 2);
    const s0 = try extractPageLines(shy_xhtml, &idx2, 0, cfg, &p0_lines);
    const s1 = try extractPageLines(shy_xhtml, &idx2, 1, cfg, &p1_lines);
    try std.testing.expectEqual(@as(usize, 1), s0);
    try std.testing.expectEqual(@as(usize, 1), s1);
    try std.testing.expect(std.mem.endsWith(u8, p0_lines[0].text(), "gamma-"));
    try std.testing.expect(std.mem.startsWith(u8, p1_lines[0].text(), "delta"));
    try std.testing.expect(std.mem.indexOf(u8, p0_lines[0].text(), "delta") == null);
    try std.testing.expect(std.mem.indexOf(u8, p1_lines[0].text(), "gamma") == null);

    // Case 3: Unbreakable word longer than max_cols straddling Page 0 -> Page 1.
    const long_xhtml = "<p>abcdefghijklmnopqrstuvwxyz012345</p>";
    const idx3 = indexChapterPages(long_xhtml, 0, cfg);
    try std.testing.expect(idx3.page_count >= 2);
    const c0 = try extractPageLines(long_xhtml, &idx3, 0, cfg, &p0_lines);
    const c1 = try extractPageLines(long_xhtml, &idx3, 1, cfg, &p1_lines);
    try std.testing.expectEqual(@as(usize, 1), c0);
    try std.testing.expectEqual(@as(usize, 1), c1);
    var reassembled: [64]u8 = undefined;
    var rlen: usize = 0;
    for (0..idx3.page_count) |pi| {
        var pl: [2]ReflowLine = undefined;
        const cnt = try extractPageLines(long_xhtml, &idx3, @intCast(pi), cfg, &pl);
        for (0..cnt) |li| {
            const t = pl[li].text();
            @memcpy(reassembled[rlen .. rlen + t.len], t);
            rlen += t.len;
        }
    }
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz012345", reassembled[0..rlen]);
}

test "Stage 6 proportional serif_24 reflow: Alice Ch1 column fill, zero clipping, and compact viewport safety" {
    const zip_mod = @import("zip_reader.zig");
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/Alice's Adventures in Wonderland - Lewis Carroll.epub",
        std.testing.allocator,
        .limited(16 * 1024 * 1024),
    );
    defer std.testing.allocator.free(raw);

    const archive = try zip_mod.ZipArchive.parse(raw);
    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);
    const ch1 = try archive.readEntryByName(raw, "epub/text/chapter-1.xhtml", scratch);

    const cfg = ReflowConfig.fromSettings(ReaderSettings.defaults(), 1072, 1448);
    try std.testing.expectEqual(@as(?ui_gfx.FontId, .serif_24), cfg.font);
    const text_w = cfg.contentTextWidth();
    try std.testing.expectEqual(@as(u16, 912), text_w);

    const idx = indexChapterPages(ch1, 0, cfg);
    try std.testing.expect(idx.page_count >= 4);

    var p0: [42]ReflowLine = undefined;
    const n0 = try extractPageLines(ch1, &idx, 0, cfg, &p0);
    try std.testing.expect(n0 >= 20 and n0 <= 38);

    var fill_sum: u64 = 0;
    var body_non_last: u64 = 0;
    var indented_count: usize = 0;
    for (p0[0..n0]) |*ln| {
        const eff_w: u16 = text_w -| (if (ln.is_indented) cfg.first_line_indent_px else 0);
        const wpx = ui_gfx.measureText(.serif_24, ln.text());
        try std.testing.expect(wpx <= eff_w);
        try std.testing.expect(std.unicode.utf8ValidateSlice(ln.text()));
        if (ln.is_indented) indented_count += 1;
        if (!ln.is_paragraph_end and !ln.is_heading) {
            fill_sum += (@as(u64, wpx) * 1000) / @as(u64, eff_w);
            body_non_last += 1;
        }
    }
    try std.testing.expect(body_non_last >= 12);
    try std.testing.expect(indented_count >= 2);
    const avg_fill_pm = fill_sum / body_non_last;
    try std.testing.expect(avg_fill_pm >= 920);

    // Compact 480x800 reflow stays strictly in-bounds with valid UTF-8.
    const cfg_cmp = ReflowConfig.fromSettings(ReaderSettings.defaults(), 480, 800);
    const idx_cmp = indexChapterPages(ch1, 0, cfg_cmp);
    try std.testing.expect(idx_cmp.page_count >= 10);
    var po: [42]ReflowLine = undefined;
    const no = try extractPageLines(ch1, &idx_cmp, 0, cfg_cmp, &po);
    try std.testing.expect(no >= 8);
    const cmp_w = cfg_cmp.contentTextWidth();
    for (po[0..no]) |*ln| {
        const eff_w: u16 = cmp_w -| (if (ln.is_indented) cfg_cmp.first_line_indent_px else 0);
        try std.testing.expect(ui_gfx.measureText(.serif_24, ln.text()) <= eff_w);
        try std.testing.expect(std.unicode.utf8ValidateSlice(ln.text()));
    }
}

test "Audit #6 (Stage 6 proportional serif_24): hyphen, soft-hyphen, and overlong splits never duplicate" {
    // 1 line per page with serif_24 proportional measurement (~232px column).
    const cfg = ReflowConfig{
        .viewport_w = 272,
        .viewport_h = 100,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 16,
        .line_spacing_pct = 135,
        .font = .serif_24,
        .first_line_indent_px = 0,
        .heading_reserve_px = 0,
    };

    var p0: [4]ReflowLine = undefined;
    var p1: [4]ReflowLine = undefined;

    // 1. ASCII hyphenated word straddling Page 0 -> Page 1.
    const ascii_xhtml = "<p>alpha beta gamma-delta epsilon</p>";
    const idx1 = indexChapterPages(ascii_xhtml, 0, cfg);
    try std.testing.expect(idx1.page_count >= 2);
    const n0 = try extractPageLines(ascii_xhtml, &idx1, 0, cfg, &p0);
    const n1 = try extractPageLines(ascii_xhtml, &idx1, 1, cfg, &p1);
    try std.testing.expectEqual(@as(usize, 1), n0);
    try std.testing.expectEqual(@as(usize, 1), n1);
    try std.testing.expect(std.mem.endsWith(u8, p0[0].text(), "gamma-"));
    try std.testing.expect(std.mem.startsWith(u8, p1[0].text(), "delta"));
    try std.testing.expect(std.mem.indexOf(u8, p0[0].text(), "delta") == null);
    try std.testing.expect(std.mem.indexOf(u8, p1[0].text(), "gamma") == null);

    // 2. Soft-hyphen (&shy;) word straddling Page 0 -> Page 1.
    const shy_xhtml = "<p>alpha beta gamma&shy;delta epsilon</p>";
    const idx2 = indexChapterPages(shy_xhtml, 0, cfg);
    try std.testing.expect(idx2.page_count >= 2);
    const s0 = try extractPageLines(shy_xhtml, &idx2, 0, cfg, &p0);
    const s1 = try extractPageLines(shy_xhtml, &idx2, 1, cfg, &p1);
    try std.testing.expectEqual(@as(usize, 1), s0);
    try std.testing.expectEqual(@as(usize, 1), s1);
    try std.testing.expect(std.mem.endsWith(u8, p0[0].text(), "gamma-"));
    try std.testing.expect(std.mem.startsWith(u8, p1[0].text(), "delta"));
    try std.testing.expect(std.mem.indexOf(u8, p0[0].text(), "delta") == null);
    try std.testing.expect(std.mem.indexOf(u8, p1[0].text(), "gamma") == null);

    // 3. Unbreakable long word straddling multiple pages reassembles losslessly.
    const long_xhtml = "<p>abcdefghijklmnopqrstuvwxyz0123456789</p>";
    const idx3 = indexChapterPages(long_xhtml, 0, cfg);
    try std.testing.expect(idx3.page_count >= 2);
    var reassembled: [64]u8 = undefined;
    var rlen: usize = 0;
    for (0..idx3.page_count) |pi| {
        var pl: [2]ReflowLine = undefined;
        const cnt = try extractPageLines(long_xhtml, &idx3, @intCast(pi), cfg, &pl);
        for (0..cnt) |li| {
            const t = pl[li].text();
            try std.testing.expect(ui_gfx.measureText(.serif_24, t) <= cfg.contentTextWidth());
            @memcpy(reassembled[rlen .. rlen + t.len], t);
            rlen += t.len;
        }
    }
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz0123456789", reassembled[0..rlen]);
}

test "KOReader live reflow matrix: margins, line spacing, para gap, font size, family, and chrome" {
    var xhtml_buf: [32768]u8 = undefined;
    var pos: usize = 0;
    const h = "<html><body>";
    @memcpy(xhtml_buf[pos .. pos + h.len], h);
    pos += h.len;
    for (0..40) |_| {
        const p = "<p>Precise typographic rhythm across margins, line height, paragraph spacing, and typeface selection gives E-Paper genuine book craft. Readers notice immediately when long paragraphs breathe across balanced columns without crowding the page edges, turning every chapter into a calm, effortless reading experience from opening sentence to final page. When margins narrow or widen dynamically, every line break recalculates live to preserve comfortable measure and steady eye tracking across hundreds of pages.</p>";
        @memcpy(xhtml_buf[pos .. pos + p.len], p);
        pos += p.len;
    }
    const t = "</body></html>";
    @memcpy(xhtml_buf[pos .. pos + t.len], t);
    pos += t.len;
    const xhtml = xhtml_buf[0..pos];

    const base_s = ReaderSettings.defaults();
    const base_cfg = ReflowConfig.fromSettings(base_s, 1072, 1448);
    const base_idx = indexChapterPages(xhtml, 0, base_cfg);

    // 1. Wider H-Margin narrows wrap width and increases total lines & page count.
    var wide_h = base_s;
    wide_h.margins.left = 112;
    wide_h.margins.right = 112;
    const wide_h_cfg = ReflowConfig.fromSettings(wide_h, 1072, 1448);
    const wide_h_idx = indexChapterPages(xhtml, 0, wide_h_cfg);
    try std.testing.expect(wide_h_cfg.contentTextWidth() < base_cfg.contentTextWidth());
    try std.testing.expect(wide_h_idx.total_lines > base_idx.total_lines);
    try std.testing.expect(wide_h_idx.page_count > base_idx.page_count);

    // 2. Larger V-Margin shrinks effective height and increases page count.
    var tall_v = base_s;
    tall_v.margins.top = 112;
    tall_v.margins.bottom = 112;
    const tall_v_cfg = ReflowConfig.fromSettings(tall_v, 1072, 1448);
    const tall_v_idx = indexChapterPages(xhtml, 0, tall_v_cfg);
    try std.testing.expect(tall_v_cfg.effectiveContentHeight() < base_cfg.effectiveContentHeight());
    try std.testing.expect(tall_v_idx.page_count > base_idx.page_count);

    // 3. Larger Line Spacing increases page count.
    var loose_ls = base_s;
    loose_ls.line_spacing_pct = 200;
    const loose_ls_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(loose_ls, 1072, 1448));
    try std.testing.expect(loose_ls_idx.page_count > base_idx.page_count);

    // 4. Larger Paragraph Spacing (24 vs 0) increases page count.
    var tight_p = base_s;
    tight_p.para_spacing_px = 0;
    var wide_p = base_s;
    wide_p.para_spacing_px = 24;
    const tight_p_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(tight_p, 1072, 1448));
    const wide_p_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(wide_p, 1072, 1448));
    try std.testing.expect(wide_p_idx.page_count > tight_p_idx.page_count);

    // 5. Font Size tiers (12 pt vs 16 pt vs 28 pt) change wrap line counts and page counts monotonically.
    var small_pt = base_s;
    small_pt.font_size_pt = 12;
    var big_pt = base_s;
    big_pt.font_size_pt = 28;
    const small_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(small_pt, 1072, 1448));
    const big_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(big_pt, 1072, 1448));
    try std.testing.expect(small_idx.total_lines < base_idx.total_lines);
    try std.testing.expect(big_idx.total_lines > base_idx.total_lines);
    try std.testing.expect(small_idx.page_count < base_idx.page_count);
    try std.testing.expect(big_idx.page_count > base_idx.page_count);

    // 6. Monospace font changes total line count vs Serif.
    var mono_s = base_s;
    mono_s.font_family = .monospace;
    const mono_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(mono_s, 1072, 1448));
    try std.testing.expect(mono_idx.total_lines != base_idx.total_lines);

    // 7. Full-bleed hidden chrome expands effective reading height over full chrome.
    var full_bleed = base_s;
    full_bleed.setFooterStyle(.hidden);
    full_bleed.show_status_bar = false;
    try std.testing.expect(ReflowConfig.fromSettings(full_bleed, 1072, 1448).effectiveContentHeight() > base_cfg.effectiveContentHeight());
}

test "4-tier real serif mapping across 12..36 pt and typographic entity decoding" {
    try std.testing.expectEqual(ui_gfx.FontId.serif_20, bodyFontForSettings(.serif, 12, false));
    try std.testing.expectEqual(ui_gfx.FontId.serif_20, bodyFontForSettings(.serif, 14, true));
    try std.testing.expectEqual(ui_gfx.FontId.serif_24, bodyFontForSettings(.serif, 16, false));
    try std.testing.expectEqual(ui_gfx.FontId.serif_24, bodyFontForSettings(.serif, 18, true));
    try std.testing.expectEqual(ui_gfx.FontId.serif_28, bodyFontForSettings(.serif, 20, false));
    try std.testing.expectEqual(ui_gfx.FontId.serif_28, bodyFontForSettings(.serif, 24, true));
    try std.testing.expectEqual(ui_gfx.FontId.serif_34, bodyFontForSettings(.serif, 26, false));
    try std.testing.expectEqual(ui_gfx.FontId.serif_34, bodyFontForSettings(.serif, 36, true));
    // Sans stays sans across all sizes.
    try std.testing.expectEqual(ui_gfx.FontId.sans_18, bodyFontForSettings(.sans_serif, 12, false));
    try std.testing.expectEqual(ui_gfx.FontId.sans_24, bodyFontForSettings(.sans_serif, 18, false));
    try std.testing.expectEqual(ui_gfx.FontId.sans_34_bold, bodyFontForSettings(.sans_serif, 28, false));

    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\xE2\x80\x9C", out[0..decodeEntity("ldquo", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\x9D", out[0..decodeEntity("rdquo", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\x98", out[0..decodeEntity("lsquo", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\x99", out[0..decodeEntity("rsquo", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\x94", out[0..decodeEntity("mdash", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\x93", out[0..decodeEntity("ndash", &out)]);
    try std.testing.expectEqualStrings("\xE2\x80\xA6", out[0..decodeEntity("hellip", &out)]);
    try std.testing.expectEqualStrings("\xC2\xB7", out[0..decodeEntity("middot", &out)]);
}
