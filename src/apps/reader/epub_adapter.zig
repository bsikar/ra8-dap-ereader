//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming EPUB OPF/NCX/XHTML-to-lines reflow adapter.
//! Extracts spine & TOC metadata, decodes XML/HTML entities, preserves `<ruby>`
//! furigana annotations cleanly without mashing `<rt>`/`<rp>` into prose, performs
//! streaming word-wrap with JIS X 4051 CJK Kinsoku Shori & U+3000 indent handling,
//! supports Japanese vertical-rl (tategaki) column layout, and builds chapter-local
//! page indices with deterministic byte-offset bookmark mapping.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_mod = @import("settings.zig");
const opf_mod = @import("epub_opf.zig");
pub const cjk_wrap = @import("cjk_wrap.zig");
pub const ruby_spans = @import("ruby_spans.zig");
pub const vertical_text = @import("vertical_text.zig");
pub const epub_rich = @import("epub_rich.zig");

comptime {
    _ = cjk_wrap;
    _ = ruby_spans;
    _ = vertical_text;
    _ = epub_rich;
}

pub const ReaderSettings = settings_mod.ReaderSettings;

pub const max_manifest_items = opf_mod.max_manifest_items;
pub const max_spine_items = opf_mod.max_spine_items;
pub const max_toc_points = opf_mod.max_toc_points;
pub const max_chapter_pages: usize = 256;
pub const max_line_bytes = cjk_wrap.max_line_bytes;
pub const max_id_len = opf_mod.max_id_len;
pub const max_href_len = opf_mod.max_href_len;
pub const max_meta_len = opf_mod.max_meta_len;
pub const max_xml_nesting_depth = opf_mod.max_xml_nesting_depth;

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
pub const parseNcxWithSink = opf_mod.parseNcxWithSink;

pub const RubyRun = ruby_spans.RubyRun;
pub const RubySink = ruby_spans.RubySink;
pub const RubyOrientation = ruby_spans.RubyOrientation;
pub const RubyLayoutRect = ruby_spans.RubyLayoutRect;
pub const stripRubyToPlainText = ruby_spans.stripRubyToPlainText;
pub const extractRubyRunsFromXhtml = ruby_spans.extractRubyRunsFromXhtml;
pub const computeRubyRect = ruby_spans.computeRubyRect;

pub const JustifyMode = cjk_wrap.JustifyMode;
pub const JustifiedGlyphSlot = cjk_wrap.JustifiedGlyphSlot;
pub const chooseJustifyMode = cjk_wrap.chooseJustifyMode;
pub const computeCjkJustifiedPositions = cjk_wrap.computeCjkJustifiedPositions;

pub const WritingMode = vertical_text.WritingMode;
pub const WritingModeOverride = vertical_text.WritingModeOverride;
pub const VerticalGlyphAction = vertical_text.VerticalGlyphAction;
pub const VerticalCell = vertical_text.VerticalCell;
pub const VerticalColumn = vertical_text.VerticalColumn;
pub const VerticalReflowConfig = vertical_text.VerticalReflowConfig;
pub const VerticalColumnSink = vertical_text.VerticalColumnSink;
pub const VerticalPageIndex = vertical_text.VerticalPageIndex;
pub const detectWritingMode = vertical_text.detectWritingMode;
pub const verticalPunctuationForm = vertical_text.verticalPunctuationForm;
pub const streamVerticalReflowXhtml = vertical_text.streamVerticalReflowXhtml;
pub const indexVerticalChapterPages = vertical_text.indexVerticalChapterPages;
pub const extractVerticalPageColumns = vertical_text.extractVerticalPageColumns;

const isSelfClosingTag = opf_mod.isSelfClosingTag;
const isAsciiSpace = opf_mod.isAsciiSpace;

pub const ProseMetrics = cjk_wrap.ProseMetrics;
pub const bodyFontForFamily = cjk_wrap.bodyFontForFamily;
pub const bodyFontForSettings = cjk_wrap.bodyFontForSettings;
pub const monoCellWidth = cjk_wrap.monoCellWidth;
pub const measureProseText = cjk_wrap.measureProseText;
pub const proseMetrics = cjk_wrap.proseMetrics;
pub const proseMetricsEx = cjk_wrap.proseMetricsEx;

pub const ReflowConfig = cjk_wrap.ReflowConfig;

pub const ReflowLine = struct {
    buf: [max_line_bytes]u8 = @splat(0),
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
    style: epub_rich.InlineStyleFlags = .{},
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
    pages: [max_chapter_pages]PageSpan = @splat(.{}),
    page_count: usize = 0,
    total_pages: u32 = 0,
    total_lines: u32 = 0,
    truncated: bool = false,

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

pub const decodeEntity = opf_mod.decodeEntity;

const WrapState = struct {
    line: ReflowLine = .{},
    line_px: u16 = 0,
    word_buf: [max_line_bytes]u8 = @splat(0),
    word_src_start: [max_line_bytes]u32 = @splat(0),
    word_src_end: [max_line_bytes]u32 = @splat(0),
    word_len: usize = 0,
    word_start_byte: u32 = 0,
    word_last_cp: u21 = 0,
    pending_space: bool = false,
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
    active_style: epub_rich.InlineStyleFlags = .{},
    para_line_count: u16 = 0,
    sink: LineSink,
    ruby_sink: ?RubySink = null,
    pending_ruby: RubyRun = .{},
    has_pending_ruby: bool = false,
    ruby_base_word_off: u8 = 0,

    fn init(cfg: ReflowConfig, sink: LineSink, ruby_sink: ?RubySink) WrapState {
        const fid = cfg.font;
        const tw: u16 = if (fid != null) cfg.contentTextWidth() else 0;
        const ind: u16 = if (fid != null) @min(cfg.first_line_indent_px, tw / 3) else 0;
        return .{
            .max_cols = @min(cfg.charsPerLine(), max_line_bytes),
            .max_bytes = @min(@max(@as(usize, cfg.max_line_bytes), 12), max_line_bytes),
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
            .ruby_sink = ruby_sink,
        };
    }

    fn willIndentFirstToken(self: *const WrapState, token_text: []const u8) bool {
        if (self.line.len > 0) return self.line.is_indented;
        if (self.font == null or !self.next_line_indented or self.in_heading) return false;
        if (cjk_wrap.decodeFirstCodepoint(token_text)) |first_cp| {
            if (cjk_wrap.isNoWesternIndentLead(first_cp)) return false;
        }
        return true;
    }

    fn beginLine(
        self: *WrapState,
        start_byte: u32,
        split_root_byte: u32,
        split_line_offset: u16,
        split_root_indented: bool,
        split_root_after_heading: bool,
        line_indented: bool,
    ) void {
        self.line.start_byte = start_byte;
        self.line.split_root_byte = split_root_byte;
        self.line.split_line_offset = split_line_offset;
        self.line.is_indented = line_indented;
        self.line.is_heading = self.in_heading;
        self.line.after_heading_before = self.after_heading;
        self.line.split_root_indented = if (split_line_offset > 0) split_root_indented else self.line.is_indented;
        self.line.split_root_after_heading = if (split_line_offset > 0) split_root_after_heading else self.after_heading;
        self.line_px = 0;
        self.pending_space = false;
    }

    fn emitMidLine(self: *WrapState) void {
        self.sink.emit(&self.line);
        self.emitted += 1;
        self.para_line_count +|= 1;
        self.line = .{};
        self.line_px = 0;
        self.next_line_indented = false;
        self.pending_space = false;
    }

    pub fn emitBlockEnd(self: *WrapState, end_byte: u32) void {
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
        self.pending_space = false;
    }

    fn emitAttachedRuby(self: *WrapState, placed_at_line_byte: u8) void {
        if (!self.has_pending_ruby) return;
        if (self.ruby_sink) |rs| {
            if (self.pending_ruby.rt_len > 0 and self.pending_ruby.base_len > 0) {
                self.pending_ruby.line_index = @intCast(self.emitted);
                self.pending_ruby.line_byte_start = placed_at_line_byte +| self.ruby_base_word_off;
                self.pending_ruby.line_byte_len = self.pending_ruby.base_len;
                rs.emit(&self.pending_ruby);
            }
        }
        self.has_pending_ruby = false;
        self.pending_ruby = .{};
        self.ruby_base_word_off = 0;
    }

    pub fn appendWordBytes(self: *WrapState, bytes: []const u8, src_start: u32, src_end: u32, cp: u21) void {
        if (bytes.len > max_line_bytes -| self.word_len) {
            self.flushWord(src_start);
            self.word_start_byte = src_start;
        }
        const n = @min(bytes.len, max_line_bytes -| self.word_len);
        for (0..n) |k| {
            self.word_buf[self.word_len + k] = bytes[k];
            self.word_src_start[self.word_len + k] = src_start;
            self.word_src_end[self.word_len + k] = src_end;
        }
        self.word_len += n;
        self.word_last_cp = cp;
    }

    pub fn flushWord(self: *WrapState, word_end_byte: u32) void {
        if (self.word_len == 0) return;
        const orig_len = self.word_len;
        self.word_len = 0;
        self.word_last_cp = 0;

        var rem: []const u8 = self.word_buf[0..orig_len];
        var rem_start_slice: []const u32 = self.word_src_start[0..orig_len];
        var rem_end_slice: []const u32 = self.word_src_end[0..orig_len];

        var cur_word_start: u32 = self.word_start_byte;
        var split_root_byte: u32 = 0;
        var split_line_offset: u16 = 0;
        var split_root_indented: bool = false;
        var split_root_after_heading: bool = false;

        var clean_buf: [max_line_bytes]u8 = undefined;

        while (rem.len > 0) {
            const clean_len = stripSoftHyphens(rem, &clean_buf);
            if (clean_len == 0) break;

            const add_space = (self.line.len > 0 and self.pending_space);
            const sep: usize = if (add_space) 1 else 0;
            const limit_bytes: usize = if (self.font != null) self.max_bytes else self.max_cols;
            const avail_bytes: usize = limit_bytes -| (self.line.len + sep);

            const line_will_indent = self.willIndentFirstToken(clean_buf[0..clean_len]);
            const eff_max_px: u16 = if (self.font != null)
                @max(self.text_w_px -| (if (line_will_indent) self.indent_px else 0), 16)
            else
                0;
            const sep_px: u16 = if (add_space) self.space_px else 0;
            const avail_px: u16 = if (self.font != null) eff_max_px -| (self.line_px +| sep_px) else 0;
            const word_px: u16 = if (self.font) |fid| measureProseText(fid, clean_buf[0..clean_len], self.monospace, self.font_bold) else 0;

            const fits = if (self.font != null)
                (clean_len <= avail_bytes and word_px <= avail_px)
            else
                (clean_len <= avail_bytes);

            if (fits) {
                if (self.line.len == 0) {
                    self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading, line_will_indent);
                } else if (add_space) {
                    self.line.buf[self.line.len] = ' ';
                    self.line.len += 1;
                    self.line_px +|= self.space_px;
                }
                const placed_at: u8 = self.line.len;
                @memcpy(self.line.buf[self.line.len .. self.line.len + clean_len], clean_buf[0..clean_len]);
                self.line.len += @intCast(clean_len);
                self.line_px +|= word_px;
                self.line.end_byte = word_end_byte;
                self.line.word_end_byte = word_end_byte;
                self.pending_space = false;
                self.emitAttachedRuby(placed_at);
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
                    var plen = stripSoftHyphens(rem[0..brk.prefix_end], &clean_buf);
                    if (brk.append_hyphen and plen < clean_buf.len) {
                        clean_buf[plen] = '-';
                        plen += 1;
                    }
                    if (self.line.len == 0) {
                        self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading, line_will_indent);
                    } else if (add_space) {
                        self.line.buf[self.line.len] = ' ';
                        self.line.len += 1;
                    }
                    const copy_n = @min(plen, limit_bytes -| self.line.len);
                    @memcpy(self.line.buf[self.line.len .. self.line.len + copy_n], clean_buf[0..copy_n]);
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
            self.beginLine(cur_word_start, split_root_byte, split_line_offset, split_root_indented, split_root_after_heading, line_will_indent);
            @memcpy(self.line.buf[0..cut], clean_buf[0..cut]);
            self.line.len = @intCast(cut);
            self.line_px = if (self.font) |fid| measureProseText(fid, clean_buf[0..cut], self.monospace, self.font_bold) else 0;
            self.emitAttachedRuby(0);
            if (cut < clean_len) {
                const raw_cut = mapCleanCutToRaw(rem, cut);
                self.line.end_byte = rem_end_slice[raw_cut.last_kept_raw];
                self.line.word_end_byte = word_end_byte;
                self.emitMidLine();
                split_line_offset += 1;
                rem = rem[raw_cut.next_raw..];
                rem_start_slice = rem_start_slice[raw_cut.next_raw..];
                rem_end_slice = rem_end_slice[raw_cut.next_raw..];
                cur_word_start = if (rem_start_slice.len > 0) rem_start_slice[0] else word_end_byte;
            } else {
                self.line.end_byte = word_end_byte;
                self.line.word_end_byte = word_end_byte;
                break;
            }
        }
    }
};

/// Streams XHTML into word-wrapped lines without allocating or buffering full chapters.
pub noinline fn streamReflowXhtml(xhtml: []const u8, cfg: ReflowConfig, sink: LineSink) u32 {
    return streamReflowXhtmlWithRuby(xhtml, cfg, sink, null);
}

/// Streams XHTML into word-wrapped lines with CJK Kinsoku Shori, U+3000 indent
/// preservation, and structured `<ruby>`/`<rt>` annotation emission via `ruby_sink`
/// (discarding `<rp>` and keeping `<rt>` out of body prose).
pub noinline fn streamReflowXhtmlWithRuby(
    xhtml: []const u8,
    cfg: ReflowConfig,
    sink: LineSink,
    ruby_sink: ?RubySink,
) u32 {
    var ws = WrapState.init(cfg, sink, ruby_sink);
    var skip_depth: usize = 0;
    var in_ruby = false;
    var in_rt = false;
    var in_rp = false;
    var ruby_open_byte: ?u32 = null;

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
                if (skip_depth < max_xml_nesting_depth) skip_depth += 1;
            } else if (isSkippedContainerClose(tag)) {
                if (skip_depth > 0) skip_depth -= 1;
            } else if (skip_depth == 0) {
                if (ruby_spans.isRubyOpen(tag) and !isSelfClosingTag(tag)) {
                    if (ws.word_len > 0 and cjk_wrap.isCjkBreakable(ws.word_last_cp)) {
                        ws.flushWord(@intCast(i));
                    }
                    in_ruby = true;
                    in_rt = false;
                    in_rp = false;
                    ruby_open_byte = @intCast(i);
                    ws.pending_ruby = .{ .src_start_byte = tag_end };
                    ws.has_pending_ruby = false;
                    ws.ruby_base_word_off = @intCast(@min(ws.word_len, max_line_bytes - 1));
                } else if (ruby_spans.isRubyClose(tag)) {
                    if (ws.has_pending_ruby) {
                        ws.pending_ruby.src_end_byte = tag_end;
                        ws.flushWord(tag_end);
                    }
                    in_ruby = false;
                    in_rt = false;
                    in_rp = false;
                    ruby_open_byte = null;
                } else if (ruby_spans.isRpOpen(tag) and !isSelfClosingTag(tag)) {
                    in_rp = true;
                } else if (ruby_spans.isRpClose(tag)) {
                    in_rp = false;
                } else if (ruby_spans.isRtOpen(tag) and !isSelfClosingTag(tag)) {
                    in_rt = true;
                    ws.pending_ruby.rt_len = 0;
                } else if (ruby_spans.isRtClose(tag)) {
                    in_rt = false;
                    if (ws.has_pending_ruby) {
                        ws.pending_ruby.src_end_byte = tag_end;
                        ws.flushWord(tag_end);
                    }
                    ws.pending_ruby = .{ .src_start_byte = tag_end };
                    ws.has_pending_ruby = false;
                    ws.ruby_base_word_off = @intCast(@min(ws.word_len, max_line_bytes - 1));
                } else if (isHeadingOpenTag(tag) and !isSelfClosingTag(tag)) {
                    ws.flushWord(@intCast(i));
                    ws.emitBlockEnd(tag_end);
                    ws.in_heading = true;
                } else if (isBlockBreakTag(tag)) {
                    ws.flushWord(@intCast(i));
                    ws.emitBlockEnd(tag_end);
                    if (isHeadingCloseTag(tag)) ws.in_heading = false;
                } else if (opf_mod.isInlineQuoteTag(tag)) |q_utf8| {
                    if (ws.word_len == 0) {
                        ws.word_start_byte = ruby_open_byte orelse @intCast(i);
                        ruby_open_byte = null;
                    }
                    const q_cp = cjk_wrap.decodeFirstCodepoint(q_utf8) orelse '"';
                    ws.appendWordBytes(q_utf8, @intCast(i), tag_end, q_cp);
                } else {
                    epub_rich.applyRichInlineTag(&ws, tag, @intCast(i), tag_end);
                }
            }
            i = tag_end;
            continue;
        }
        if (skip_depth > 0 or in_rp) {
            i += 1;
            continue;
        }
        if (in_rt) {
            var dec_buf: [8]u8 = undefined;
            if (b == '&') {
                if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi_rel| {
                    const dlen = decodeEntity(xhtml[i + 1 .. i + semi_rel], &dec_buf);
                    if (dlen > 0) {
                        appendRubyBytes(&ws.pending_ruby.rt_buf, &ws.pending_ruby.rt_len, dec_buf[0..dlen]);
                        i += semi_rel + 1;
                        continue;
                    }
                }
            }
            const seq_rt = @min(std.unicode.utf8ByteSequenceLength(b) catch 1, xhtml.len - i);
            appendRubyBytes(&ws.pending_ruby.rt_buf, &ws.pending_ruby.rt_len, xhtml[i .. i + seq_rt]);
            i += seq_rt;
            continue;
        }
        if (isAsciiSpace(b)) {
            if (ws.word_len > 0) ws.flushWord(@intCast(i));
            if (ws.line.len > 0) ws.pending_space = true;
            i += 1;
            continue;
        }

        // Decode entity or UTF-8 codepoint into chunk + codepoint.
        var dec_buf: [8]u8 = undefined;
        var chunk: []const u8 = undefined;
        var cp: u21 = '?';
        var next_i: usize = i + 1;

        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi_rel| {
                const dlen = decodeEntity(xhtml[i + 1 .. i + semi_rel], &dec_buf);
                if (dlen > 0) {
                    chunk = dec_buf[0..dlen];
                    cp = cjk_wrap.decodeFirstCodepoint(chunk) orelse '?';
                    next_i = i + semi_rel + 1;
                } else {
                    chunk = xhtml[i .. i + 1];
                    cp = b;
                }
            } else {
                chunk = xhtml[i .. i + 1];
                cp = b;
            }
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len == 1) {
                chunk = xhtml[i .. i + 1];
                cp = b;
                next_i = i + 1;
            } else if (seq_len > 1 and seq_len <= xhtml.len - i) {
                if (std.unicode.utf8Decode(xhtml[i .. i + seq_len])) |decoded_cp| {
                    chunk = xhtml[i .. i + seq_len];
                    cp = decoded_cp;
                    next_i = i + seq_len;
                } else |_| {
                    chunk = "?";
                    cp = '?';
                    next_i = i + 1;
                }
            } else {
                chunk = "?";
                cp = '?';
                next_i = i + 1;
            }
        }

        // Preserve U+3000 ideographic space indent and flush CJK at Kinsoku-safe boundaries
        // without setting `pending_space` (zero spurious ASCII spaces injected!).
        const protect_ruby_base = (in_ruby and ws.word_len < 18);
        if (ws.word_len > 0 and !protect_ruby_base and cjk_wrap.canBreakBetween(ws.word_last_cp, cp)) {
            ws.flushWord(@intCast(i));
        }

        if (ws.word_len == 0) {
            ws.word_start_byte = ruby_open_byte orelse @intCast(i);
            ruby_open_byte = null;
        }
        if (in_ruby) {
            if (!ws.has_pending_ruby) {
                ws.has_pending_ruby = true;
                ws.pending_ruby.src_start_byte = @intCast(i);
                ws.ruby_base_word_off = @intCast(@min(ws.word_len, max_line_bytes - 1));
            }
            appendRubyBytes(&ws.pending_ruby.base_buf, &ws.pending_ruby.base_len, chunk);
        }
        ws.appendWordBytes(chunk, @intCast(i), @intCast(next_i), cp);
        i = next_i;
    }

    ws.flushWord(@intCast(xhtml.len));
    ws.emitBlockEnd(@intCast(xhtml.len));
    return ws.emitted;
}

fn appendRubyBytes(buf: []u8, len: *u8, chunk: []const u8) void {
    const cur: usize = len.*;
    if (cur + chunk.len > buf.len) return;
    @memcpy(buf[cur .. cur + chunk.len], chunk);
    len.* = @intCast(cur + chunk.len);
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
                self.index.total_pages += 1;
                if (self.index.page_count >= max_chapter_pages) {
                    self.index.truncated = true;
                    self.lines_in_cur_page = 1;
                    self.cur_page_y = 0;
                } else {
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
                }
            } else {
                if (!self.index.truncated and self.index.page_count > 0) {
                    const slot = &self.index.pages[self.index.page_count - 1];
                    slot.end_byte = line.end_byte;
                    slot.stream_end_byte = @max(slot.stream_end_byte, s_end);
                    slot.line_count +|= 1;
                }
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
    return extractPageWithSinks(xhtml, page_index_table, page_index, cfg, max_lines, sink, null);
}

fn extractPageWithSinks(
    xhtml: []const u8,
    page_index_table: *const ChapterPageIndex,
    page_index: u32,
    cfg: ReflowConfig,
    max_lines: usize,
    sink: LineSink,
    ruby_sink: ?RubySink,
) EpubError!usize {
    const effective_total: u32 = @max(page_index_table.total_pages, @as(u32, @intCast(page_index_table.page_count)));
    if (page_index >= effective_total) return error.PageOutOfRange;
    if (page_index >= max_chapter_pages) {
        return extractWindowedPageWithSinks(xhtml, page_index, cfg, max_lines, sink, ruby_sink);
    }
    const span = page_index_table.pages[page_index];
    if (span.start_byte >= span.end_byte) return 0;
    const s_start: usize = @min(if (span.skip_lines > 0) span.stream_start_byte else span.start_byte, xhtml.len);
    const s_end: usize = @min(if (span.stream_end_byte >= span.end_byte) span.stream_end_byte else span.end_byte, xhtml.len);
    if (s_start >= s_end) return 0;
    const max_take: usize = if (span.line_count > 0) @min(max_lines, span.line_count) else max_lines;
    const Forwarder = struct {
        sink: LineSink,
        ruby_sink: ?RubySink,
        max_take: usize,
        skip_rem: u16,
        skipped: u16 = 0,
        count: usize = 0,
        base_offset: u32,
        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.skip_rem > 0) {
                self.skip_rem -= 1;
                self.skipped += 1;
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
        fn onRuby(ctx: *anyopaque, run: *const RubyRun) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const rs = self.ruby_sink orelse return;
            if (run.line_index < self.skipped) return;
            const rel_line = run.line_index - self.skipped;
            if (rel_line >= self.max_take) return;
            var copy = run.*;
            copy.line_index = rel_line;
            copy.src_start_byte +|= self.base_offset;
            copy.src_end_byte +|= self.base_offset;
            rs.emit(&copy);
        }
    };
    var fwd = Forwarder{ .sink = sink, .ruby_sink = ruby_sink, .max_take = max_take, .skip_rem = span.skip_lines, .base_offset = @intCast(s_start) };
    var page_cfg = cfg;
    page_cfg.initial_indent = span.indent_first_line;
    page_cfg.initial_after_heading = span.after_heading;
    const r_opt: ?RubySink = if (ruby_sink != null) .{ .ctx = &fwd, .emit_fn = Forwarder.onRuby } else null;
    _ = streamReflowXhtmlWithRuby(xhtml[s_start..s_end], page_cfg, .{ .ctx = &fwd, .emit_fn = Forwarder.onLine }, r_opt);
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

/// Extracts all structured `<ruby>` furigana spans for `page_index` aligned to reflowed line indices.
pub fn extractPageRubyRuns(
    xhtml: []const u8,
    page_index_table: *const ChapterPageIndex,
    page_index: u32,
    cfg: ReflowConfig,
    out_runs: []RubyRun,
) EpubError!usize {
    const Col = struct {
        out: []RubyRun,
        n: usize = 0,
        fn noopLine(_: *anyopaque, _: *const ReflowLine) void {}
        fn onRuby(ctx: *anyopaque, run: *const RubyRun) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.n < self.out.len) {
                self.out[self.n] = run.*;
                self.n += 1;
            }
        }
    };
    var col = Col{ .out = out_runs };
    _ = try extractPageWithSinks(
        xhtml,
        page_index_table,
        page_index,
        cfg,
        64,
        .{ .ctx = &col, .emit_fn = Col.noopLine },
        .{ .ctx = &col, .emit_fn = Col.onRuby },
    );
    return col.n;
}

fn extractWindowedPageWithSinks(xhtml: []const u8, target_page: u32, cfg: ReflowConfig, max_lines: usize, sink: LineSink, ruby_sink: ?RubySink) EpubError!usize {
    const WinCtx = struct {
        target_page: u32,
        lines_per_page: usize,
        cur_page: u32 = 0,
        lines_in_cur: usize = 0,
        emitted: usize = 0,
        max_lines: usize,
        sink: LineSink,
        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.lines_in_cur >= self.lines_per_page) {
                self.cur_page += 1;
                self.lines_in_cur = 0;
            }
            if (self.cur_page == self.target_page and self.emitted < self.max_lines) {
                self.sink.emit(line);
                self.emitted += 1;
            }
            self.lines_in_cur += 1;
        }
    };
    var wctx = WinCtx{ .target_page = target_page, .lines_per_page = @max(cfg.linesPerPage(), 1), .max_lines = max_lines, .sink = sink };
    _ = streamReflowXhtmlWithRuby(xhtml, cfg, .{ .ctx = &wctx, .emit_fn = WinCtx.onLine }, ruby_sink);
    return wctx.emitted;
}

const HyphenBreak = cjk_wrap.HyphenBreak;
const stripSoftHyphens = cjk_wrap.stripSoftHyphens;
const mapCleanCutToRaw = cjk_wrap.mapCleanCutToRaw;
const findHyphenBreak = cjk_wrap.findHyphenBreak;
const findHyphenBreakPx = cjk_wrap.findHyphenBreakPx;
const fitPrefixPx = cjk_wrap.fitPrefixPx;
const isSkippedContainerOpen = cjk_wrap.isSkippedContainerOpen;
const isSkippedContainerClose = cjk_wrap.isSkippedContainerClose;
const isHeadingOpenTag = cjk_wrap.isHeadingOpenTag;
const isHeadingCloseTag = cjk_wrap.isHeadingCloseTag;
const isBlockBreakTag = cjk_wrap.isBlockBreakTag;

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

    var lines: [16]ReflowLine = undefined;
    const lcount = try extractPageLines(xhtml, &idx_small, 0, cfg_small, &lines);
    try std.testing.expect(lcount >= 1);
    try std.testing.expectEqualStrings("Chapter One", lines[0].text());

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
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><item"));
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><itemref"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><manifest><item"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><spine><itemref"));

    const trunc_xhtml = "<p>hello\xE3\x80</p><p>tail\xE2\x82";
    const idx = indexChapterPages(trunc_xhtml, 0, .{});
    try std.testing.expect(idx.page_count >= 1);

    var clean_buf: [16]u8 = undefined;
    const stripped = stripSoftHyphens("ab\xC2\xADcd\xC2", &clean_buf);
    try std.testing.expectEqualStrings("abcd\xC2", clean_buf[0..stripped]);
    try std.testing.expect(findHyphenBreak("word-", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2\xADcd", 3) != null);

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

        for (0..pkg.spine_count) |si| {
            try std.testing.expect(pkg.spine[si].href().len > 0);
        }

        const last_idx = pkg.spine_count - 1;
        const on_demand = (try resolveSpineHrefInOpf(opf_xml, last_idx)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(pkg.spine[last_idx].href(), on_demand);

        var ch_path_buf: [192]u8 = undefined;
        const last_ch_path = zip_mod.resolveOpfHref(opf_path, pkg.spine[last_idx].href(), &ch_path_buf) orelse return error.TestUnexpectedResult;
        const last_xhtml = try archive.readEntryByName(raw, last_ch_path, scratch);
        try std.testing.expect(last_xhtml.len > 0);
        const page_idx = indexChapterPages(last_xhtml, @intCast(last_idx), .{});
        try std.testing.expect(page_idx.total_lines >= 1);
    }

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
    const cfg = ReflowConfig{
        .viewport_w = 290,
        .viewport_h = 80,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 12,
        .line_spacing_pct = 200,
    };
    try std.testing.expectEqual(@as(usize, 1), cfg.linesPerPage());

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
    for (0..50) |_| {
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

    var wide_h = base_s;
    wide_h.margins.left = 112;
    wide_h.margins.right = 112;
    const wide_h_cfg = ReflowConfig.fromSettings(wide_h, 1072, 1448);
    const wide_h_idx = indexChapterPages(xhtml, 0, wide_h_cfg);
    try std.testing.expect(wide_h_cfg.contentTextWidth() < base_cfg.contentTextWidth());
    try std.testing.expect(wide_h_idx.total_lines > base_idx.total_lines);
    try std.testing.expect(wide_h_idx.page_count > base_idx.page_count);

    var tall_v = base_s;
    tall_v.margins.top = 112;
    tall_v.margins.bottom = 112;
    const tall_v_cfg = ReflowConfig.fromSettings(tall_v, 1072, 1448);
    const tall_v_idx = indexChapterPages(xhtml, 0, tall_v_cfg);
    try std.testing.expect(tall_v_cfg.effectiveContentHeight() < base_cfg.effectiveContentHeight());
    try std.testing.expect(tall_v_idx.page_count > base_idx.page_count);

    var loose_ls = base_s;
    loose_ls.line_spacing_pct = 200;
    const loose_ls_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(loose_ls, 1072, 1448));
    try std.testing.expect(loose_ls_idx.page_count > base_idx.page_count);

    var tight_p = base_s;
    tight_p.para_spacing_px = 0;
    var wide_p = base_s;
    wide_p.para_spacing_px = 24;
    const tight_p_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(tight_p, 1072, 1448));
    const wide_p_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(wide_p, 1072, 1448));
    try std.testing.expect(wide_p_idx.page_count > tight_p_idx.page_count);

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

    var mono_s = base_s;
    mono_s.font_family = .monospace;
    const mono_idx = indexChapterPages(xhtml, 0, ReflowConfig.fromSettings(mono_s, 1072, 1448));
    try std.testing.expect(mono_idx.total_lines != base_idx.total_lines);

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
    try std.testing.expectEqual(ui_gfx.FontId.sans_18, bodyFontForSettings(.sans_serif, 12, false));
    try std.testing.expectEqual(ui_gfx.FontId.sans_24, bodyFontForSettings(.sans_serif, 18, false));
    try std.testing.expectEqual(ui_gfx.FontId.sans_24, bodyFontForSettings(.sans_serif, 28, false));
    try std.testing.expectEqual(ui_gfx.FontId.sans_34_bold, bodyFontForSettings(.sans_serif, 28, true));
    try std.testing.expectEqual(@as(u8, 42), cjk_wrap.prosePxHeight(28));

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

test "epub_adapter preserves dialogue quotation marks (curly, entities, numeric, straight, <q>)" {
    const xhtml =
        "<p>&ldquo;Oh dear!&rdquo; &#8216;I shall be late!&#8217; &#x201C;Hello&#x201D; &quot;Straight&quot; <q>Quoted</q></p>";
    const cfg = ReflowConfig{ .viewport_w = 800, .viewport_h = 600, .font = .serif_24 };
    var idx = ChapterPageIndex{};
    indexChapterPagesInto(xhtml, 0, cfg, &idx);
    try std.testing.expect(idx.page_count >= 1);
    var lines: [16]ReflowLine = undefined;
    const n = try extractPageLines(xhtml, &idx, 0, cfg, &lines);
    try std.testing.expect(n >= 1);
    var joined: [512]u8 = undefined;
    var pos: usize = 0;
    for (lines[0..n]) |*ln| {
        const t = ln.text();
        @memcpy(joined[pos .. pos + t.len], t);
        pos += t.len;
        joined[pos] = ' ';
        pos += 1;
    }
    const all = joined[0..pos];
    try std.testing.expect(std.mem.indexOf(u8, all, "\xE2\x80\x9COh dear!\xE2\x80\x9D") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\xE2\x80\x98I shall be late!\xE2\x80\x99") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\xE2\x80\x9CHello\xE2\x80\x9D") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"Straight\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\xE2\x80\x9CQuoted\xE2\x80\x9D") != null);
}

test "RA8FW-2431 epub_adapter strips <rp>/<rt> from body prose and emits aligned RubyRun annotations" {
    const xhtml =
        "<p><ruby>\xe6\x8a\x9c<rp>(</rp><rt>\xe3\x81\xac</rt><rp>)</rp></ruby>\xe3\x81\x84\xe3\x81\x9f" ++
        "<ruby>\xe4\xbb\x8a\xe6\x97\xa5<rt>\xe3\x81\x8d\xe3\x82\x87\xe3\x81\x86</rt></ruby></p>";
    const cfg = ReflowConfig{ .viewport_w = 800, .viewport_h = 600, .font = .serif_24 };
    const idx = indexChapterPages(xhtml, 0, cfg);
    try std.testing.expectEqual(@as(usize, 1), idx.page_count);

    var lines: [8]ReflowLine = undefined;
    const nl = try extractPageLines(xhtml, &idx, 0, cfg, &lines);
    try std.testing.expectEqual(@as(usize, 1), nl);
    // Body prose is clean base kanji+okurigana with zero mashed furigana or <rp> parens!
    try std.testing.expectEqualStrings("\xe6\x8a\x9c\xe3\x81\x84\xe3\x81\x9f\xe4\xbb\x8a\xe6\x97\xa5", lines[0].text());

    var rubies: [8]RubyRun = undefined;
    const nr = try extractPageRubyRuns(xhtml, &idx, 0, cfg, &rubies);
    try std.testing.expectEqual(@as(usize, 2), nr);
    try std.testing.expectEqual(@as(u16, 0), rubies[0].line_index);
    try std.testing.expectEqualStrings("\xe6\x8a\x9c", rubies[0].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\xac", rubies[0].rubyText());
    try std.testing.expectEqualStrings(
        rubies[0].baseText(),
        lines[0].text()[rubies[0].line_byte_start .. rubies[0].line_byte_start + rubies[0].line_byte_len],
    );
    try std.testing.expectEqualStrings("\xe4\xbb\x8a\xe6\x97\xa5", rubies[1].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\x8d\xe3\x82\x87\xe3\x81\x86", rubies[1].rubyText());
    try std.testing.expectEqualStrings(
        rubies[1].baseText(),
        lines[0].text()[rubies[1].line_byte_start .. rubies[1].line_byte_start + rubies[1].line_byte_len],
    );
}

test "RA8FW-2432 epub_adapter CJK reflow: zero spurious ASCII spaces, U+3000 indent preserved, Kinsoku Shori enforced" {
    // Long continuous Japanese prose (>60 chars, >180 bytes) with U+3000 indent,
    // dialogue opening bracket, and Kinsoku punctuation (maru, toten, close kagi, small tsu).
    const sentence = "\xe5\x90\xbe\xe8\xbc\xa9\xe3\x81\xaf\xe7\x8c\xab\xe3\x81\xa7\xe3\x81\x82\xe3\x82\x8b\xe3\x80\x82\xe5\x90\x8d\xe5\x89\x8d\xe3\x81\xaf\xe3\x81\xbe\xe3\x81\xa0\xe7\x84\xa1\xe3\x81\x84\xe3\x80\x82";
    const xhtml =
        "<p>\xe3\x80\x80" ++ sentence ++ sentence ++ sentence ++ sentence ++ "</p>" ++
        "<p>\xe3\x80\x8c\xe3\x81\xa3\xe3\x81\xa6\xe8\xa8\x80\xe3\x81\xa3\xe3\x81\x9f\xe3\x80\x8d</p>";

    const cfg = ReflowConfig{
        .viewport_w = 340,
        .viewport_h = 800,
        .margins = .{ .top = 16, .bottom = 16, .left = 16, .right = 16 },
        .font = .serif_24,
        .first_line_indent_px = 36,
        .initial_indent = true,
    };

    const idx = indexChapterPages(xhtml, 0, cfg);
    try std.testing.expect(idx.page_count >= 1);
    var lines: [32]ReflowLine = undefined;
    const n = try extractPageLines(xhtml, &idx, 0, cfg, &lines);
    try std.testing.expect(n >= 4);

    // 1. Leading U+3000 ideographic space preserved AND Western first-line indent disabled!
    try std.testing.expect(std.mem.startsWith(u8, lines[0].text(), "\xe3\x80\x80"));
    try std.testing.expect(!lines[0].is_indented);

    // 2. Dialogue paragraph starting with open kagi disables Western first-line indent!
    try std.testing.expect(std.mem.startsWith(u8, lines[n - 1].text(), "\xe3\x80\x8c"));
    try std.testing.expect(!lines[n - 1].is_indented);

    // 3. ZERO spurious ASCII spaces injected anywhere in continuous CJK prose!
    // 4. ZERO Kinsoku violations: no line starts with gyoto-forbidden punct/small-kana,
    //    and no non-final line ends with gyomatsu-forbidden opening bracket!
    for (lines[0..n]) |*ln| {
        const txt = ln.text();
        try std.testing.expect(std.unicode.utf8ValidateSlice(txt));
        try std.testing.expect(std.mem.indexOfScalar(u8, txt, ' ') == null);
        if (cjk_wrap.decodeFirstCodepoint(txt)) |first_cp| {
            try std.testing.expect(!cjk_wrap.isGyotoKinsoku(first_cp));
        }
        if (!ln.is_paragraph_end) {
            if (cjk_wrap.decodeLastCodepoint(txt)) |last_cp| {
                try std.testing.expect(!cjk_wrap.isGyomatsuKinsoku(last_cp));
            }
        }
    }
}

test "RA8FW-2403: streamReflowXhtml preserves sup/sub notation, table cells, inline images, and style flags" {
    const xhtml = "<html><body><p>Formula 10<sup>-3</sup> and H<sub>2</sub>O with <b>bold</b> and <i>italic</i> <img src=\"fig1.png\"/></p><table><tr><td>A</td><td>B</td></tr></table></body></html>";
    const Col = struct {
        buf: [512]u8 = @splat(0),
        len: usize = 0,
        saw_bold: bool = false,
        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (line.style.bold) self.saw_bold = true;
            const t = line.text();
            const take = @min(t.len, self.buf.len - self.len);
            @memcpy(self.buf[self.len .. self.len + take], t[0..take]);
            self.len += take;
            if (self.len < self.buf.len) {
                self.buf[self.len] = '\n';
                self.len += 1;
            }
        }
    };
    var col = Col{};
    _ = streamReflowXhtml(xhtml, .{}, .{ .ctx = &col, .emit_fn = Col.onLine });
    const out = col.buf[0..col.len];
    try std.testing.expect(std.mem.indexOf(u8, out, "10^-3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "H_2O") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[Image]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "A | B") != null);
}
