//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Japanese EPUB3 vertical text layout engine (`writing-mode: vertical-rl`
//! / tategaki): CSS & OPF writing-mode detection, Unicode vertical punctuation
//! substitution (`U+FE10..FE48`), upper-right `maru`/`toten` placement, 90-degree
//! CW rotation for choonpu/sideways Latin, Tate-Chu-Yoko (`text-combine-upright`
//! for 2-digit numbers and `!?`/`!!`/`??`), JIS X 4051 Kinsoku Shori column breaks,
//! right-side `<ruby>` furigana attachment, and right-to-left column pagination.

const std = @import("std");
const opf_mod = @import("epub_opf.zig");
const cjk_wrap = @import("cjk_wrap.zig");
const ruby_spans = @import("ruby_spans.zig");

pub const max_vertical_cells_per_col: usize = 48;
pub const max_vertical_pages: usize = 256;

pub const WritingMode = enum(u8) {
    horizontal_tb,
    vertical_rl,
};

pub const WritingModeOverride = enum(u8) {
    auto,
    horizontal,
    vertical,
};

/// Detects whether an EPUB3 chapter should be laid out in Japanese vertical-rl
/// (tategaki) or horizontal-tb mode from user override, CSS `writing-mode`,
/// XHTML `<style>`/class hints (`vrtl`, `tategaki`), and OPF RTL + language.
pub fn detectWritingMode(
    xhtml: []const u8,
    extra_css: ?[]const u8,
    opf_rtl: bool,
    opf_lang: []const u8,
    user_override: WritingModeOverride,
) WritingMode {
    switch (user_override) {
        .horizontal => return .horizontal_tb,
        .vertical => return .vertical_rl,
        .auto => {},
    }

    if (extra_css) |css| {
        if (scanCssWritingMode(css)) |wm| return wm;
    }
    if (scanXhtmlWritingMode(xhtml)) |wm| return wm;

    if (opf_rtl and isCjkLangCode(opf_lang)) return .vertical_rl;
    return .horizontal_tb;
}

fn isCjkLangCode(lang: []const u8) bool {
    if (lang.len < 2) return false;
    const c0 = std.ascii.toLower(lang[0]);
    const c1 = std.ascii.toLower(lang[1]);
    return (c0 == 'j' and c1 == 'a') or (c0 == 'z' and c1 == 'h');
}

fn scanCssWritingMode(css: []const u8) ?WritingMode {
    if (containsAsciiIgnoreCase(css, "vertical-rl") or containsAsciiIgnoreCase(css, "tb-rl")) {
        return .vertical_rl;
    }
    if (containsAsciiIgnoreCase(css, "horizontal-tb")) {
        return .horizontal_tb;
    }
    return null;
}

fn scanXhtmlWritingMode(xhtml: []const u8) ?WritingMode {
    // Check <style> blocks and root/body class or inline style attributes.
    const scan_lim = @min(xhtml.len, 8192);
    const head = xhtml[0..scan_lim];
    if (scanCssWritingMode(head)) |wm| return wm;
    if (containsAsciiIgnoreCase(head, "class=\"vrtl\"") or
        containsAsciiIgnoreCase(head, "class='vrtl'") or
        containsAsciiIgnoreCase(head, " vrtl") or
        containsAsciiIgnoreCase(head, "vrtl ") or
        containsAsciiIgnoreCase(head, "tategaki"))
    {
        return .vertical_rl;
    }
    return null;
}

pub const VerticalGlyphAction = enum(u8) {
    upright,
    substitute,
    upper_right,
    rotate_90_cw,
    tate_chu_yoko,
};

pub const VerticalGlyphMapping = struct {
    codepoint: u21,
    action: VerticalGlyphAction,
};

/// Maps a Unicode codepoint to its vertical-rl presentation form (`U+FE10..FE48`),
/// upper-right placement (`maru`/`toten`/small kana), or 90-degree CW rotation
/// (`choonpu`, wave dash, sideways Latin).
pub fn verticalPunctuationForm(cp: u21) VerticalGlyphMapping {
    return switch (cp) {
        // Upper-right punctuation (ideographic comma/period & fullwidth comma/period)
        0x3001 => .{ .codepoint = 0xFE11, .action = .upper_right },
        0x3002 => .{ .codepoint = 0xFE12, .action = .upper_right },
        0xFF0C => .{ .codepoint = 0xFE10, .action = .upper_right },
        0xFF0E => .{ .codepoint = 0xFF0E, .action = .upper_right },

        // Vertical brackets & quotes (Unicode Vertical Forms / CJK Compat Forms)
        0x300C => .{ .codepoint = 0xFE41, .action = .substitute },
        0x300D => .{ .codepoint = 0xFE42, .action = .substitute },
        0x300E => .{ .codepoint = 0xFE43, .action = .substitute },
        0x300F => .{ .codepoint = 0xFE44, .action = .substitute },
        0xFF08 => .{ .codepoint = 0xFE35, .action = .substitute },
        0xFF09 => .{ .codepoint = 0xFE36, .action = .substitute },
        0x3010 => .{ .codepoint = 0xFE3B, .action = .substitute },
        0x3011 => .{ .codepoint = 0xFE3C, .action = .substitute },
        0x3008 => .{ .codepoint = 0xFE3F, .action = .substitute },
        0x3009 => .{ .codepoint = 0xFE40, .action = .substitute },
        0x300A => .{ .codepoint = 0xFE3D, .action = .substitute },
        0x300B => .{ .codepoint = 0xFE3E, .action = .substitute },
        0x3014 => .{ .codepoint = 0xFE39, .action = .substitute },
        0x3015 => .{ .codepoint = 0xFE3A, .action = .substitute },
        0xFF5B => .{ .codepoint = 0xFE37, .action = .substitute },
        0xFF5D => .{ .codepoint = 0xFE38, .action = .substitute },
        0xFF3B => .{ .codepoint = 0xFE47, .action = .substitute },
        0xFF3D => .{ .codepoint = 0xFE48, .action = .substitute },

        // Vertical ellipsis, dashes, colon/semicolon/exclamation/question
        0x2026 => .{ .codepoint = 0xFE19, .action = .substitute },
        0x2025 => .{ .codepoint = 0xFE30, .action = .substitute },
        0x2014, 0x2015 => .{ .codepoint = 0xFE31, .action = .substitute },
        0x2013 => .{ .codepoint = 0xFE32, .action = .substitute },
        0xFF1A => .{ .codepoint = 0xFE13, .action = .substitute },
        0xFF1B => .{ .codepoint = 0xFE14, .action = .substitute },
        0xFF01 => .{ .codepoint = 0xFE15, .action = .substitute },
        0xFF1F => .{ .codepoint = 0xFE16, .action = .substitute },

        // Choonpu (prolonged sound mark) & wave dash rotate 90 deg CW in vertical-rl
        0x30FC, 0x301C, 0xFF5E => .{ .codepoint = cp, .action = .rotate_90_cw },

        // Small kana (sutegana) align slightly upper-right in authentic tategaki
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
        => .{ .codepoint = cp, .action = .upper_right },

        else => if (cp < 0x80)
            .{ .codepoint = cp, .action = .rotate_90_cw }
        else
            .{ .codepoint = cp, .action = .upright },
    };
}

pub const VerticalCell = struct {
    buf: [8]u8 = @splat(0),
    len: u8 = 0,
    orig_cp: u21 = 0,
    mapped_cp: u21 = 0,
    action: VerticalGlyphAction = .upright,
    src_byte: u32 = 0,
    x: u16 = 0,
    y: u16 = 0,

    pub fn text(self: *const VerticalCell) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const VerticalColumn = struct {
    cells: [max_vertical_cells_per_col]VerticalCell = @splat(.{}),
    cell_count: u8 = 0,
    col_index: u16 = 0,
    col_x: u16 = 0,
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    is_paragraph_end: bool = false,
};

pub const VerticalReflowConfig = struct {
    viewport_w: u16 = 1072,
    viewport_h: u16 = 1448,
    pad_x: u16 = 48,
    pad_y: u16 = 64,
    em_px: u16 = 28,
    col_pitch_px: u16 = 44,
    font_size_pt: u8 = 16,
    show_furigana: bool = true,
    auto_tate_chu_yoko: bool = true,

    pub fn cellsPerColumn(self: VerticalReflowConfig) usize {
        const usable_h = self.viewport_h -| (self.pad_y * 2);
        const step = @max(self.em_px, 12);
        return std.math.clamp(@as(usize, usable_h / step), 4, max_vertical_cells_per_col);
    }

    pub fn columnsPerPage(self: VerticalReflowConfig) usize {
        const usable_w = self.viewport_w -| (self.pad_x * 2);
        const pitch = @max(self.col_pitch_px, 16);
        return @max(@as(usize, usable_w / pitch), 1);
    }

    /// Computes X coordinate of column `col_on_page` stepping RIGHT-TO-LEFT.
    pub fn columnX(self: VerticalReflowConfig, col_on_page: usize) u16 {
        const right_edge: u32 = self.viewport_w -| self.pad_x;
        const offset: u32 = @as(u32, @intCast(col_on_page)) * @as(u32, @max(self.col_pitch_px, 16)) + @as(u32, self.em_px);
        if (offset >= right_edge) return self.pad_x;
        return @intCast(right_edge - offset);
    }

    pub fn cellY(self: VerticalReflowConfig, row_idx: usize) u16 {
        return self.pad_y +| @as(u16, @intCast(row_idx)) *| @max(self.em_px, 12);
    }
};

pub const VerticalColumnSink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, col: *const VerticalColumn) void,

    pub fn emit(self: VerticalColumnSink, col: *const VerticalColumn) void {
        self.emit_fn(self.ctx, col);
    }
};

pub const VerticalPageSpan = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    col_count: u16 = 0,
};

pub const VerticalPageIndex = struct {
    pages: [max_vertical_pages]VerticalPageSpan = @splat(.{}),
    page_count: usize = 0,
    total_columns: u32 = 0,
    truncated: bool = false,

    pub fn pageForByteOffset(self: *const VerticalPageIndex, byte_offset: u32) u32 {
        if (self.page_count == 0) return 0;
        for (0..self.page_count) |i| {
            if (byte_offset < self.pages[i].end_byte or i + 1 == self.page_count) {
                return @intCast(i);
            }
        }
        return @intCast(self.page_count - 1);
    }
};

const VerticalState = struct {
    cfg: VerticalReflowConfig,
    max_cells: usize,
    cols_per_page: usize,
    col: VerticalColumn = .{},
    emitted_cols: u32 = 0,
    col_sink: VerticalColumnSink,
    ruby_sink: ?ruby_spans.RubySink,

    // Active ruby state for vertical right-side furigana capture.
    in_ruby: bool = false,
    in_rt: bool = false,
    in_rp: bool = false,
    ruby_base_col: u16 = 0,
    ruby_base_cell_start: u8 = 0,
    ruby_base_cell_count: u8 = 0,
    ruby_run: ruby_spans.RubyRun = .{},
    ruby_has_base: bool = false,

    fn init(cfg: VerticalReflowConfig, col_sink: VerticalColumnSink, ruby_sink: ?ruby_spans.RubySink) VerticalState {
        return .{
            .cfg = cfg,
            .max_cells = cfg.cellsPerColumn(),
            .cols_per_page = cfg.columnsPerPage(),
            .col_sink = col_sink,
            .ruby_sink = ruby_sink,
        };
    }

    fn flushColumn(self: *VerticalState, is_para_end: bool, end_byte: u32) void {
        if (self.col.cell_count == 0) return;
        const page_col = self.emitted_cols % @as(u32, @intCast(self.cols_per_page));
        self.col.col_index = @intCast(self.emitted_cols);
        self.col.col_x = self.cfg.columnX(page_col);
        self.col.is_paragraph_end = is_para_end;
        self.col.end_byte = end_byte;
        for (0..self.col.cell_count) |r| {
            self.col.cells[r].x = self.col.col_x;
            self.col.cells[r].y = self.cfg.cellY(r);
        }
        self.col_sink.emit(&self.col);
        self.emitted_cols += 1;
        self.col = .{};
    }

    fn pushCell(self: *VerticalState, cell: VerticalCell, end_byte: u32) void {
        // Apply JIS X 4051 Kinsoku Shori at column bottom:
        // 1. If column is full and new cell is gyoto-forbidden (e.g. maru, close bracket),
        //    push the previous cell down with it (oi-dashi) so the new column never starts with gyoto!
        // 2. If column is full and previous cell was gyomatsu-forbidden (e.g. open bracket),
        //    carry the previous cell to the top of the next column!
        if (self.col.cell_count >= self.max_cells) {
            const carry_prev = self.col.cell_count > 1 and
                (cjk_wrap.isGyotoKinsoku(cell.orig_cp) or
                    cjk_wrap.isGyomatsuKinsoku(self.col.cells[self.col.cell_count - 1].orig_cp) or
                    cjk_wrap.isInseparablePair(self.col.cells[self.col.cell_count - 1].orig_cp, cell.orig_cp));

            if (carry_prev) {
                const prev_cell = self.col.cells[self.col.cell_count - 1];
                self.col.cell_count -= 1;
                self.flushColumn(false, prev_cell.src_byte);
                self.col.start_byte = prev_cell.src_byte;
                self.col.cells[0] = prev_cell;
                self.col.cell_count = 1;
            } else {
                self.flushColumn(false, cell.src_byte);
            }
        }

        if (self.col.cell_count == 0) {
            self.col.start_byte = cell.src_byte;
        }
        const idx = self.col.cell_count;
        self.col.cells[idx] = cell;
        self.col.cell_count += 1;
        self.col.end_byte = end_byte;

        if (self.in_ruby and !self.in_rt and !self.in_rp) {
            if (!self.ruby_has_base) {
                self.ruby_has_base = true;
                self.ruby_base_col = @intCast(self.emitted_cols);
                self.ruby_base_cell_start = idx;
                self.ruby_base_cell_count = 0;
                self.ruby_run.src_start_byte = cell.src_byte;
            }
            self.ruby_base_cell_count +|= 1;
            appendFixed(&self.ruby_run.base_buf, &self.ruby_run.base_len, cell.text());
        }
    }

    fn emitPendingRuby(self: *VerticalState, end_byte: u32) void {
        if (self.ruby_has_base and self.ruby_run.rt_len > 0) {
            if (self.ruby_sink) |rsink| {
                self.ruby_run.line_index = self.ruby_base_col;
                self.ruby_run.line_byte_start = self.ruby_base_cell_start;
                self.ruby_run.line_byte_len = self.ruby_base_cell_count;
                self.ruby_run.src_end_byte = end_byte;
                rsink.emit(&self.ruby_run);
            }
        }
        self.ruby_run = .{};
        self.ruby_has_base = false;
        self.ruby_base_cell_count = 0;
    }
};

/// Streams XHTML into right-to-left vertical columns (`VerticalColumn`) with
/// vertical punctuation substitution, tate-chu-yoko upright 2-digit numerals,
/// Kinsoku Shori column breaks, and right-side `<ruby>` furigana attachment.
pub noinline fn streamVerticalReflowXhtml(
    xhtml: []const u8,
    cfg: VerticalReflowConfig,
    col_sink: VerticalColumnSink,
    ruby_sink: ?ruby_spans.RubySink,
) u32 {
    var st = VerticalState.init(cfg, col_sink, ruby_sink);
    var skip_depth: usize = 0;
    var in_tcy_span = false;
    var tcy_buf: [8]u8 = @splat(0);
    var tcy_len: usize = 0;
    var tcy_start_byte: u32 = 0;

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
                if (isBlockBreakTag(tag)) {
                    st.flushColumn(true, tag_end);
                } else if (ruby_spans.isRubyOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                    st.in_ruby = true;
                    st.in_rt = false;
                    st.in_rp = false;
                    st.ruby_run = .{};
                    st.ruby_has_base = false;
                } else if (ruby_spans.isRubyClose(tag)) {
                    st.emitPendingRuby(tag_end);
                    st.in_ruby = false;
                    st.in_rt = false;
                    st.in_rp = false;
                } else if (ruby_spans.isRpOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                    st.in_rp = true;
                } else if (ruby_spans.isRpClose(tag)) {
                    st.in_rp = false;
                } else if (ruby_spans.isRtOpen(tag) and !opf_mod.isSelfClosingTag(tag)) {
                    st.in_rt = true;
                    st.ruby_run.rt_len = 0;
                } else if (ruby_spans.isRtClose(tag)) {
                    st.emitPendingRuby(tag_end);
                    st.in_rt = false;
                } else if (isTcyOpenTag(tag) and !opf_mod.isSelfClosingTag(tag)) {
                    in_tcy_span = true;
                    tcy_len = 0;
                    tcy_start_byte = @intCast(i);
                } else if (in_tcy_span and startsWithTag(tag, "</span")) {
                    if (tcy_len > 0) {
                        var cell = VerticalCell{
                            .action = .tate_chu_yoko,
                            .src_byte = tcy_start_byte,
                            .len = @intCast(tcy_len),
                        };
                        @memcpy(cell.buf[0..tcy_len], tcy_buf[0..tcy_len]);
                        st.pushCell(cell, tag_end);
                    }
                    in_tcy_span = false;
                    tcy_len = 0;
                }
            }
            i = tag_end;
            continue;
        }
        if (skip_depth > 0 or st.in_rp) {
            i += 1;
            continue;
        }
        // Collapse ASCII whitespace (keep U+3000 ideographic space!).
        if (opf_mod.isAsciiSpace(b)) {
            i += 1;
            continue;
        }

        // Capture explicit <span class="tcy">...</span> content into one combined upright cell.
        if (in_tcy_span) {
            if (tcy_len < tcy_buf.len) {
                tcy_buf[tcy_len] = b;
                tcy_len += 1;
            }
            i += 1;
            continue;
        }

        // Capture <rt> furigana text into structured RubyRun instead of column body cells.
        if (st.in_rt) {
            var dec_buf: [8]u8 = undefined;
            if (b == '&') {
                if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi| {
                    const dlen = opf_mod.decodeEntity(xhtml[i + 1 .. i + semi], &dec_buf);
                    if (dlen > 0) {
                        appendFixed(&st.ruby_run.rt_buf, &st.ruby_run.rt_len, dec_buf[0..dlen]);
                        i += semi + 1;
                        continue;
                    }
                }
            }
            const seq = @min(std.unicode.utf8ByteSequenceLength(b) catch 1, xhtml.len - i);
            appendFixed(&st.ruby_run.rt_buf, &st.ruby_run.rt_len, xhtml[i .. i + seq]);
            i += seq;
            continue;
        }

        // Automatic Tate-Chu-Yoko for standalone 2-digit numbers (e.g. "12") or "!!"/"!?"/"??".
        if (cfg.auto_tate_chu_yoko) {
            if (matchAutoTcy(xhtml, i)) |tcy_n| {
                var cell = VerticalCell{
                    .orig_cp = b,
                    .mapped_cp = b,
                    .action = .tate_chu_yoko,
                    .src_byte = @intCast(i),
                    .len = @intCast(tcy_n),
                };
                @memcpy(cell.buf[0..tcy_n], xhtml[i .. i + tcy_n]);
                st.pushCell(cell, @intCast(i + tcy_n));
                i += tcy_n;
                continue;
            }
        }

        // Decode entity or UTF-8 codepoint.
        var dec_buf: [8]u8 = undefined;
        var raw_cp: u21 = '?';
        var step: usize = 1;
        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi| {
                const dlen = opf_mod.decodeEntity(xhtml[i + 1 .. i + semi], &dec_buf);
                if (dlen > 0) {
                    raw_cp = std.unicode.utf8Decode(dec_buf[0..dlen]) catch '?';
                    step = semi + 1;
                }
            }
        } else {
            const seq = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (i + seq <= xhtml.len) {
                raw_cp = std.unicode.utf8Decode(xhtml[i .. i + seq]) catch '?';
                step = seq;
            }
        }

        const mapped = verticalPunctuationForm(raw_cp);
        var cell = VerticalCell{
            .orig_cp = raw_cp,
            .mapped_cp = mapped.codepoint,
            .action = mapped.action,
            .src_byte = @intCast(i),
        };
        const elen = std.unicode.utf8Encode(mapped.codepoint, &cell.buf) catch 1;
        cell.len = @intCast(elen);
        st.pushCell(cell, @intCast(i + step));
        i += step;
    }

    st.flushColumn(true, @intCast(xhtml.len));
    return st.emitted_cols;
}

/// Paginates vertical-rl columns into right-to-left pages with deterministic byte-offset spans.
pub fn indexVerticalChapterPages(xhtml: []const u8, cfg: VerticalReflowConfig) VerticalPageIndex {
    var out = VerticalPageIndex{};
    const State = struct {
        index: *VerticalPageIndex,
        cols_per_page: usize,
        cols_in_cur: usize = 0,

        fn onCol(ctx: *anyopaque, col: *const VerticalColumn) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.index.total_columns += 1;
            if (self.cols_in_cur == 0) {
                if (self.index.page_count >= max_vertical_pages) {
                    self.index.truncated = true;
                    return;
                }
                self.index.pages[self.index.page_count] = .{
                    .start_byte = col.start_byte,
                    .end_byte = col.end_byte,
                    .col_count = 1,
                };
                self.index.page_count += 1;
                self.cols_in_cur = 1;
            } else {
                const slot = &self.index.pages[self.index.page_count - 1];
                slot.end_byte = col.end_byte;
                slot.col_count +|= 1;
                self.cols_in_cur += 1;
            }
            if (self.cols_in_cur >= self.cols_per_page) {
                self.cols_in_cur = 0;
            }
        }
    };
    var st = State{ .index = &out, .cols_per_page = cfg.columnsPerPage() };
    _ = streamVerticalReflowXhtml(xhtml, cfg, .{ .ctx = &st, .emit_fn = State.onCol }, null);
    return out;
}

/// Extracts all vertical-rl columns for `page_index` (stepping right-to-left).
pub fn extractVerticalPageColumns(
    xhtml: []const u8,
    idx: *const VerticalPageIndex,
    page_index: u32,
    cfg: VerticalReflowConfig,
    out_cols: []VerticalColumn,
    ruby_sink: ?ruby_spans.RubySink,
) usize {
    if (page_index >= idx.page_count or out_cols.len == 0) return 0;
    const span = idx.pages[page_index];
    const s_start: usize = @min(span.start_byte, xhtml.len);
    const s_end: usize = @min(span.end_byte, xhtml.len);
    if (s_start >= s_end) return 0;

    const Col = struct {
        out: []VerticalColumn,
        max_take: usize,
        n: usize = 0,
        fn onCol(ctx: *anyopaque, col: *const VerticalColumn) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.n < self.max_take and self.n < self.out.len) {
                self.out[self.n] = col.*;
                self.n += 1;
            }
        }
    };
    var col = Col{ .out = out_cols, .max_take = span.col_count };
    _ = streamVerticalReflowXhtml(xhtml[s_start..s_end], cfg, .{ .ctx = &col, .emit_fn = Col.onCol }, ruby_sink);
    return col.n;
}

fn matchAutoTcy(s: []const u8, i: usize) ?usize {
    if (i + 2 > s.len) return null;
    const prev_alnum = i > 0 and std.ascii.isAlphanumeric(s[i - 1]);
    if (prev_alnum) return null;
    // Exactly 2 ASCII digits (3+ digits stay rotated sideways).
    if (std.ascii.isDigit(s[i]) and std.ascii.isDigit(s[i + 1])) {
        const next_alnum = (i + 2 < s.len) and std.ascii.isAlphanumeric(s[i + 2]);
        if (!next_alnum) return 2;
    }
    // Paired exclamation/question marks: "!!", "!?", "?!", "??"
    if ((s[i] == '!' or s[i] == '?') and (s[i + 1] == '!' or s[i + 1] == '?')) {
        const next_q = (i + 2 < s.len) and (s[i + 2] == '!' or s[i + 2] == '?');
        if (!next_q) return 2;
    }
    return null;
}

fn isTcyOpenTag(tag: []const u8) bool {
    if (!startsWithTag(tag, "<span")) return false;
    return containsAsciiIgnoreCase(tag, "tcy") or
        containsAsciiIgnoreCase(tag, "text-combine-upright") or
        containsAsciiIgnoreCase(tag, "text-combine");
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
    return tag.len == prefix.len or opf_mod.isTagDelimiter(tag[prefix.len]);
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

fn appendFixed(buf: []u8, len: *u8, chunk: []const u8) void {
    const cur: usize = len.*;
    if (cur + chunk.len > buf.len) return;
    @memcpy(buf[cur .. cur + chunk.len], chunk);
    len.* = @intCast(cur + chunk.len);
}

test "vertical_text detects CSS writing-mode: vertical-rl, class=vrtl, OPF RTL+ja, and override" {
    const v_xhtml = "<html class=\"vrtl\"><head><style>body{writing-mode: vertical-rl;}</style></head><body><p>test</p></body></html>";
    try std.testing.expectEqual(WritingMode.vertical_rl, detectWritingMode(v_xhtml, null, false, "en", .auto));
    try std.testing.expectEqual(WritingMode.horizontal_tb, detectWritingMode(v_xhtml, null, false, "ja", .horizontal));

    const plain_xhtml = "<html><body><p>test</p></body></html>";
    try std.testing.expectEqual(WritingMode.vertical_rl, detectWritingMode(plain_xhtml, null, true, "ja", .auto));
    try std.testing.expectEqual(WritingMode.horizontal_tb, detectWritingMode(plain_xhtml, null, false, "en", .auto));
    try std.testing.expectEqual(WritingMode.vertical_rl, detectWritingMode(plain_xhtml, "html { -epub-writing-mode: vertical-rl; }", false, "ja", .auto));
}

test "vertical_text substitutes vertical punctuation, upper-right maru/toten, tate-chu-yoko, RTL columns, and ruby" {
    // Check vertical form mappings.
    const kagi_open = verticalPunctuationForm(0x300C);
    try std.testing.expectEqual(@as(u21, 0xFE41), kagi_open.codepoint);
    try std.testing.expectEqual(VerticalGlyphAction.substitute, kagi_open.action);

    const maru = verticalPunctuationForm(0x3002);
    try std.testing.expectEqual(@as(u21, 0xFE12), maru.codepoint);
    try std.testing.expectEqual(VerticalGlyphAction.upper_right, maru.action);

    const choonpu = verticalPunctuationForm(0x30FC);
    try std.testing.expectEqual(VerticalGlyphAction.rotate_90_cw, choonpu.action);

    // Full light novel snippet: U+3000 indent + <ruby> + 2-digit TCY "12" + 4-digit "2026" + kagi + maru.
    const xhtml =
        "<p>\xe3\x80\x80\xe3\x80\x8c<ruby>\xe6\x8a\x9c<rp>(</rp><rt>\xe3\x81\xac</rt><rp>)</rp></ruby>\xe3\x81\x84\xe3\x81\x9f12\xe5\x9b\x9e\xe3\x80\x8d\xe3\x80\x82</p>" ++
        "<p>\xe6\xac\xa1\xe3\x81\xae\xe8\xa1\x8c2026</p>";

    const cfg = VerticalReflowConfig{
        .viewport_w = 800,
        .viewport_h = 400,
        .pad_x = 40,
        .pad_y = 40,
        .em_px = 32,
        .col_pitch_px = 48,
    };
    const idx = indexVerticalChapterPages(xhtml, cfg);
    try std.testing.expect(idx.page_count >= 1);
    try std.testing.expect(idx.total_columns >= 2);

    var cols: [8]VerticalColumn = undefined;
    var rubies: [8]ruby_spans.RubyRun = undefined;
    const RubyCol = struct {
        out: []ruby_spans.RubyRun,
        n: usize = 0,
        fn onRuby(ctx: *anyopaque, r: *const ruby_spans.RubyRun) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.n < self.out.len) {
                self.out[self.n] = r.*;
                self.n += 1;
            }
        }
    };
    var rcol = RubyCol{ .out = &rubies };
    const ncols = extractVerticalPageColumns(xhtml, &idx, 0, cfg, &cols, .{ .ctx = &rcol, .emit_fn = RubyCol.onRuby });
    try std.testing.expect(ncols >= 2);

    // Column 0 is to the RIGHT of Column 1 (right-to-left column stepping!).
    try std.testing.expect(cols[0].col_x > cols[1].col_x);
    // Cells in Column 0 flow top-to-bottom.
    try std.testing.expect(cols[0].cells[1].y > cols[0].cells[0].y);
    // Cell 0 is preserved U+3000 indent; Cell 1 is vertical opening bracket U+FE41.
    try std.testing.expectEqual(@as(u21, 0x3000), cols[0].cells[0].orig_cp);
    try std.testing.expectEqual(@as(u21, 0xFE41), cols[0].cells[1].mapped_cp);

    // Verify "12" became a single upright tate-chu-yoko cell, while "2026" stayed rotated sideways!
    var found_tcy12 = false;
    for (0..cols[0].cell_count) |ci| {
        const c = cols[0].cells[ci];
        if (c.action == .tate_chu_yoko and std.mem.eql(u8, c.text(), "12")) found_tcy12 = true;
    }
    try std.testing.expect(found_tcy12);

    var found_rot2 = false;
    for (0..cols[1].cell_count) |ci| {
        const c = cols[1].cells[ci];
        if (c.action == .rotate_90_cw and std.mem.eql(u8, c.text(), "2")) found_rot2 = true;
    }
    try std.testing.expect(found_rot2);

    // Ruby annotation captured cleanly on the side without mashing into body cells!
    try std.testing.expectEqual(@as(usize, 1), rcol.n);
    try std.testing.expectEqualStrings("\xe6\x8a\x9c", rubies[0].baseText());
    try std.testing.expectEqualStrings("\xe3\x81\xac", rubies[0].rubyText());
}
