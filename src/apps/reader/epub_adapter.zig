//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming EPUB OPF/NCX/XHTML-to-lines reflow adapter.
//! Extracts spine & TOC metadata, decodes XML/HTML entities, performs
//! streaming word-wrap across configurable typography settings without
//! buffering the entire book in RAM, and builds chapter-local page indices
//! with deterministic byte-offset bookmark mapping.

const std = @import("std");
const canvas4 = @import("canvas4");
const settings_mod = @import("settings.zig");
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

pub const ReflowConfig = struct {
    viewport_w: u16 = settings_mod.DISPLAY_WIDTH_PX,
    viewport_h: u16 = settings_mod.DISPLAY_HEIGHT_PX,
    margins: settings_mod.Margins = .{},
    font_size_pt: u8 = settings_mod.DEFAULT_FONT_SIZE_PT,
    line_spacing_pct: u16 = settings_mod.DEFAULT_LINE_SPACING_PCT,

    pub fn fromSettings(s: ReaderSettings, viewport_w: u16, viewport_h: u16) ReflowConfig {
        return .{
            .viewport_w = @max(viewport_w, 64),
            .viewport_h = @max(viewport_h, 64),
            .margins = s.margins.clamped(),
            .font_size_pt = std.math.clamp(s.font_size_pt, settings_mod.MIN_FONT_SIZE_PT, settings_mod.MAX_FONT_SIZE_PT),
            .line_spacing_pct = std.math.clamp(s.line_spacing_pct, settings_mod.MIN_LINE_SPACING_PCT, settings_mod.MAX_LINE_SPACING_PCT),
        };
    }

    pub fn charsPerLine(self: ReflowConfig) usize {
        const cw: u32 = self.margins.contentWidth(self.viewport_w);
        // Approximate average glyph advance in px: ~0.625 * font_size_pt * 2 (at 300 PPI).
        const char_px: u32 = @max((@as(u32, self.font_size_pt) * 5) / 4, 8);
        return std.math.clamp(@as(usize, @intCast(cw / char_px)), 12, MAX_LINE_BYTES);
    }

    pub fn linesPerPage(self: ReflowConfig) usize {
        const ch: u32 = self.margins.contentHeight(self.viewport_h);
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
    if (std.mem.eql(u8, body, "lsquo") or std.mem.eql(u8, body, "rsquo")) return writeSlice(out, "'");
    if (std.mem.eql(u8, body, "ldquo") or std.mem.eql(u8, body, "rdquo")) return writeSlice(out, "\"");
    if (std.mem.eql(u8, body, "mdash")) return writeSlice(out, "--");
    if (std.mem.eql(u8, body, "ndash")) return writeSlice(out, "-");
    if (std.mem.eql(u8, body, "hellip")) return writeSlice(out, "...");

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

/// Streams XHTML into word-wrapped lines without allocating or buffering full chapters.
pub fn streamReflowXhtml(xhtml: []const u8, cfg: ReflowConfig, sink: LineSink) u32 {
    const max_cols = @min(cfg.charsPerLine(), MAX_LINE_BYTES);
    var line = ReflowLine{};
    var word_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    var word_src_start: [MAX_LINE_BYTES]u32 = @splat(0);
    var word_src_end: [MAX_LINE_BYTES]u32 = @splat(0);
    var word_len: usize = 0;
    var word_start_byte: u32 = 0;
    var emitted: u32 = 0;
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
            } else if (skip_depth == 0 and isBlockBreakTag(tag)) {
                flushWord(&line, &word_buf, &word_src_start, &word_src_end, &word_len, word_start_byte, @intCast(i), max_cols, sink, &emitted);
                if (line.len > 0) {
                    line.is_paragraph_end = true;
                    line.end_byte = tag_end;
                    line.word_end_byte = @max(line.word_end_byte, tag_end);
                    sink.emit(&line);
                    emitted += 1;
                    line = .{};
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
            flushWord(&line, &word_buf, &word_src_start, &word_src_end, &word_len, word_start_byte, @intCast(i), max_cols, sink, &emitted);
            i += 1;
            continue;
        }
        if (b == 0xE3 and xhtml.len - i > 2 and xhtml[i + 1] == 0x80 and xhtml[i + 2] == 0x80) {
            flushWord(&line, &word_buf, &word_src_start, &word_src_end, &word_len, word_start_byte, @intCast(i), max_cols, sink, &emitted);
            i += 3;
            continue;
        }
        if (word_len == 0) word_start_byte = @intCast(i);

        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi_rel| {
                var dec_buf: [8]u8 = undefined;
                const dlen = decodeEntity(xhtml[i + 1 .. i + semi_rel], &dec_buf);
                if (dlen > 0) {
                    appendWordBytes(&line, &word_buf, &word_src_start, &word_src_end, &word_len, &word_start_byte, dec_buf[0..dlen], @intCast(i), @intCast(i + semi_rel + 1), max_cols, sink, &emitted);
                    i += semi_rel + 1;
                    continue;
                }
            }
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (seq_len == 1) {
            appendWordBytes(&line, &word_buf, &word_src_start, &word_src_end, &word_len, &word_start_byte, xhtml[i .. i + 1], @intCast(i), @intCast(i + 1), max_cols, sink, &emitted);
            i += 1;
        } else if (seq_len > 1 and seq_len <= xhtml.len - i and (std.unicode.utf8Decode(xhtml[i .. i + seq_len]) catch null) != null) {
            appendWordBytes(&line, &word_buf, &word_src_start, &word_src_end, &word_len, &word_start_byte, xhtml[i .. i + seq_len], @intCast(i), @intCast(i + seq_len), max_cols, sink, &emitted);
            i += seq_len;
        } else {
            appendWordBytes(&line, &word_buf, &word_src_start, &word_src_end, &word_len, &word_start_byte, "?", @intCast(i), @intCast(i + 1), max_cols, sink, &emitted);
            i += 1;
        }
    }

    flushWord(&line, &word_buf, &word_src_start, &word_src_end, &word_len, word_start_byte, @intCast(xhtml.len), max_cols, sink, &emitted);
    if (line.len > 0) {
        line.is_paragraph_end = true;
        line.end_byte = @intCast(xhtml.len);
        line.word_end_byte = @max(line.word_end_byte, line.end_byte);
        sink.emit(&line);
        emitted += 1;
    }
    return emitted;
}

/// Builds a compact chapter-local page index (`PageSpan` table) by streaming XHTML once.
pub fn indexChapterPages(xhtml: []const u8, spine_index: u16, cfg: ReflowConfig) ChapterPageIndex {
    const State = struct {
        index: ChapterPageIndex,
        lines_per_page: usize,
        lines_in_cur_page: usize = 0,

        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.index.total_lines += 1;
            const s_end = @max(line.end_byte, line.word_end_byte);
            if (self.lines_in_cur_page == 0) {
                if (self.index.page_count >= MAX_CHAPTER_PAGES) {
                    self.index.truncated = true;
                    return;
                }
                const s_start = if (line.split_line_offset > 0) line.split_root_byte else line.start_byte;
                self.index.pages[self.index.page_count] = .{
                    .start_byte = line.start_byte,
                    .end_byte = line.end_byte,
                    .line_count = 1,
                    .stream_start_byte = s_start,
                    .stream_end_byte = s_end,
                    .skip_lines = line.split_line_offset,
                };
                self.index.page_count += 1;
                self.lines_in_cur_page = 1;
            } else {
                const slot = &self.index.pages[self.index.page_count - 1];
                slot.end_byte = line.end_byte;
                slot.stream_end_byte = @max(slot.stream_end_byte, s_end);
                slot.line_count +|= 1;
                self.lines_in_cur_page += 1;
            }
            if (self.lines_in_cur_page >= self.lines_per_page) {
                self.lines_in_cur_page = 0;
            }
        }
    };

    var st = State{
        .index = .{ .spine_index = spine_index },
        .lines_per_page = cfg.linesPerPage(),
    };
    _ = streamReflowXhtml(xhtml, cfg, .{ .ctx = &st, .emit_fn = State.onLine });
    return st.index;
}

/// Renders a single reflowed page (`page_index`) directly into `out_lines` by streaming
/// only that page's byte span (zero full-chapter line buffering, zero split-word duplication).
pub fn extractPageLines(
    xhtml: []const u8,
    page_index_table: *const ChapterPageIndex,
    page_index: u32,
    cfg: ReflowConfig,
    out_lines: []ReflowLine,
) EpubError!usize {
    if (page_index >= page_index_table.page_count) return error.PageOutOfRange;
    const span = page_index_table.pages[page_index];
    if (span.start_byte >= span.end_byte) return 0;
    const s_start: usize = @min(if (span.skip_lines > 0) span.stream_start_byte else span.start_byte, xhtml.len);
    const s_end: usize = @min(if (span.stream_end_byte >= span.end_byte) span.stream_end_byte else span.end_byte, xhtml.len);
    if (s_start >= s_end) return 0;

    const max_take: usize = if (span.line_count > 0) @min(out_lines.len, span.line_count) else out_lines.len;
    const Collector = struct {
        out: []ReflowLine,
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
            self.out[self.count] = copy;
            self.count += 1;
        }
    };

    var col = Collector{
        .out = out_lines,
        .max_take = max_take,
        .skip_rem = span.skip_lines,
        .base_offset = @intCast(s_start),
    };
    _ = streamReflowXhtml(xhtml[s_start..s_end], cfg, .{ .ctx = &col, .emit_fn = Collector.onLine });
    return col.count;
}

fn appendWordBytes(
    line: *ReflowLine,
    word_buf: *[MAX_LINE_BYTES]u8,
    word_src_start: *[MAX_LINE_BYTES]u32,
    word_src_end: *[MAX_LINE_BYTES]u32,
    word_len: *usize,
    word_start_byte: *u32,
    bytes: []const u8,
    src_start: u32,
    src_end: u32,
    max_cols: usize,
    sink: LineSink,
    emitted: *u32,
) void {
    if (bytes.len > MAX_LINE_BYTES -| word_len.*) {
        flushWord(line, word_buf, word_src_start, word_src_end, word_len, word_start_byte.*, src_start, max_cols, sink, emitted);
        word_start_byte.* = src_start;
    }
    const n = @min(bytes.len, MAX_LINE_BYTES -| word_len.*);
    for (0..n) |k| {
        word_buf[word_len.* + k] = bytes[k];
        word_src_start[word_len.* + k] = src_start;
        word_src_end[word_len.* + k] = src_end;
    }
    word_len.* += n;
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

fn flushWord(
    line: *ReflowLine,
    word_buf: *[MAX_LINE_BYTES]u8,
    word_src_start: *[MAX_LINE_BYTES]u32,
    word_src_end: *[MAX_LINE_BYTES]u32,
    word_len: *usize,
    word_start_byte: u32,
    word_end_byte: u32,
    max_cols: usize,
    sink: LineSink,
    emitted: *u32,
) void {
    if (word_len.* == 0) return;
    const orig_len = word_len.*;
    var rem_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    var rem_s: [MAX_LINE_BYTES]u32 = @splat(0);
    var rem_e: [MAX_LINE_BYTES]u32 = @splat(0);
    @memcpy(rem_buf[0..orig_len], word_buf[0..orig_len]);
    @memcpy(rem_s[0..orig_len], word_src_start[0..orig_len]);
    @memcpy(rem_e[0..orig_len], word_src_end[0..orig_len]);
    var rem: []const u8 = rem_buf[0..orig_len];
    var rem_start_slice: []const u32 = rem_s[0..orig_len];
    var rem_end_slice: []const u32 = rem_e[0..orig_len];
    word_len.* = 0;

    var cur_word_start: u32 = word_start_byte;
    var split_root_byte: u32 = 0;
    var split_line_offset: u16 = 0;

    var clean_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    var clean_s: [MAX_LINE_BYTES]u32 = @splat(0);
    var clean_e: [MAX_LINE_BYTES]u32 = @splat(0);
    while (rem.len > 0) {
        const clean_len = stripSoftHyphensWithOffsets(rem, rem_start_slice, rem_end_slice, &clean_buf, &clean_s, &clean_e);
        if (clean_len == 0) break;

        const sep: usize = if (line.len > 0) 1 else 0;
        const avail: usize = max_cols -| (line.len + sep);

        if (clean_len <= avail) {
            if (line.len == 0) {
                line.start_byte = cur_word_start;
                line.split_root_byte = split_root_byte;
                line.split_line_offset = split_line_offset;
            } else {
                line.buf[line.len] = ' ';
                line.len += 1;
            }
            @memcpy(line.buf[line.len .. line.len + clean_len], clean_buf[0..clean_len]);
            line.len += @intCast(clean_len);
            line.end_byte = word_end_byte;
            line.word_end_byte = word_end_byte;
            break;
        }

        if (avail >= 2) {
            if (findHyphenBreak(rem, avail)) |brk| {
                if (split_line_offset == 0) {
                    split_root_byte = if (line.len > 0) line.start_byte else cur_word_start;
                }
                var part_buf: [MAX_LINE_BYTES]u8 = @splat(0);
                var plen = stripSoftHyphens(rem[0..brk.prefix_end], &part_buf);
                if (brk.append_hyphen and plen < part_buf.len) {
                    part_buf[plen] = '-';
                    plen += 1;
                }
                if (line.len == 0) {
                    line.start_byte = cur_word_start;
                    line.split_root_byte = split_root_byte;
                    line.split_line_offset = split_line_offset;
                } else {
                    line.buf[line.len] = ' ';
                    line.len += 1;
                }
                const copy_n = @min(plen, max_cols -| line.len);
                @memcpy(line.buf[line.len .. line.len + copy_n], part_buf[0..copy_n]);
                line.len += @intCast(copy_n);
                const next_start_byte: u32 = if (brk.next_start < rem_start_slice.len) rem_start_slice[brk.next_start] else word_end_byte;
                line.end_byte = if (brk.append_hyphen) next_start_byte else rem_end_slice[brk.prefix_end - 1];
                line.word_end_byte = word_end_byte;
                sink.emit(line);
                emitted.* += 1;
                line.* = .{};
                split_line_offset += 1;
                rem = rem[brk.next_start..];
                rem_start_slice = rem_start_slice[brk.next_start..];
                rem_end_slice = rem_end_slice[brk.next_start..];
                cur_word_start = next_start_byte;
                continue;
            }
        }

        if (line.len > 0) {
            sink.emit(line);
            emitted.* += 1;
            line.* = .{};
            continue;
        }

        var cut = canvas4.utf8SafeLen(clean_buf[0..@min(clean_len, max_cols)]);
        if (cut == 0) {
            const seq = std.unicode.utf8ByteSequenceLength(clean_buf[0]) catch 1;
            cut = @min(seq, clean_len);
        }
        if (split_line_offset == 0) split_root_byte = cur_word_start;
        line.start_byte = cur_word_start;
        line.split_root_byte = split_root_byte;
        line.split_line_offset = split_line_offset;
        @memcpy(line.buf[0..cut], clean_buf[0..cut]);
        line.len = @intCast(cut);
        line.end_byte = if (cut < clean_len) clean_e[cut - 1] else word_end_byte;
        line.word_end_byte = word_end_byte;
        if (cut < clean_len) {
            sink.emit(line);
            emitted.* += 1;
            line.* = .{};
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

fn isSkippedContainerOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

fn isSkippedContainerClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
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
    try std.testing.expectEqualStrings("Book I -- Dune", toc[0].label());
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
    try std.testing.expectEqual(@as(usize, 2), canvas4.utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), canvas4.utf8SafeLen("hi\xE2\x82\xAC"));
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
