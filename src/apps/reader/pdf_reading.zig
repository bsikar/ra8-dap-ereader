//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap smart reading modes and TOC helpers for PDF and DjVu pages:
//! - Explicit PDF encryption status reporting
//! - PDF TOC outline extraction (`fw_pdf.pages.extractOutlines`) and ReaderEngine wiring
//! - Auto-crop margin detection (`fw_pdf.PageLayoutScanner`)
//! - 2-column split reading order (`detectArticleColumns` + `readingViewports`)
//! - 4-quadrant and fit-width reading viewports
//! - Extracted text reflow renderer for e-ink surfaces

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");
const reader_mod = @import("reader.zig");

pub const EncryptionStatus = enum(u8) {
    none = 0,
    unlocked_empty_password = 1,
    password_required = 2,
    unlocked_user_password = 3,
    unsupported_encryption = 4,
};

pub const PageNavMode = enum(u8) {
    full_page = 0,
    fit_width = 1,
    fit_content = 2,
    article_2col = 3,
    quadrant_4 = 4,
    pdf_reflow = 5,
};

pub const max_pdf_toc_title: usize = 64;
pub const max_pdf_toc_entries: usize = 48;

pub const PdfTocEntry = struct {
    title_buf: [max_pdf_toc_title]u8 = @splat(0),
    title_len: u8 = 0,
    depth: u8 = 0,
    page_index: u32 = 0,

    pub fn title(self: *const PdfTocEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn init(label: []const u8, depth: u8, page_index: u32) PdfTocEntry {
        var out = PdfTocEntry{
            .depth = @min(depth, 3),
            .page_index = page_index,
        };
        out.title_len = ui_gfx.copyUtf8Trunc(&out.title_buf, label);
        return out;
    }
};

pub const NavStepResult = struct {
    page_index: u32 = 0,
    sub_viewport: u8 = 0,
    sub_viewport_count: u8 = 1,
    page_changed: bool = false,
    at_boundary: bool = false,
};

/// Normalized top-down viewport rectangle in `[0.0, 1.0] x [0.0, 1.0]`.
pub const NormalizedViewport = struct {
    x0: f32 = 0.0,
    y0: f32 = 0.0,
    x1: f32 = 1.0,
    y1: f32 = 1.0,

    pub fn isFull(self: NormalizedViewport) bool {
        return self.x0 <= 0.001 and self.y0 <= 0.001 and self.x1 >= 0.999 and self.y1 >= 0.999;
    }

    pub fn clamp(self: NormalizedViewport) NormalizedViewport {
        const x0 = std.math.clamp(self.x0, 0.0, 0.99);
        const y0 = std.math.clamp(self.y0, 0.0, 0.99);
        const x1 = std.math.clamp(self.x1, x0 + 0.01, 1.0);
        const y1 = std.math.clamp(self.y1, y0 + 0.01, 1.0);
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }
};

/// Cached result of `fw_pdf.PageLayoutScanner` for one `(generation, page_index)`.
pub const PageLayoutInfo = struct {
    valid: bool = false,
    generation: u32 = 0,
    page_index: u32 = 0,
    probe_w: u32 = 0,
    probe_h: u32 = 0,
    crop: fw_pdf.CropResult = .{},
    article: fw_pdf.ArticleLayout = .{},
};

pub const ReflowRenderResult = struct {
    rendered: bool = false,
    total_sub_pages: u8 = 1,
};

pub fn encryptionStatusText(status: EncryptionStatus) []const u8 {
    return switch (status) {
        .none => "Unencrypted PDF",
        .unlocked_empty_password => "Encrypted PDF (unlocked)",
        .password_required => "Password-protected PDF (unlock required)",
        .unlocked_user_password => "Encrypted PDF (authenticated)",
        .unsupported_encryption => "Unsupported PDF encryption (DRM)",
    };
}

/// Computes the active top-down normalized viewport for `mode` and `sub_idx`
/// and writes the total sub-viewport count for this page into `out_count`.
pub fn computeModeViewport(
    mode: PageNavMode,
    auto_crop: bool,
    layout: PageLayoutInfo,
    sub_idx: u8,
    vertical_panes: u8,
    out_count: *u8,
) NormalizedViewport {
    out_count.* = 1;
    const pw = @as(f32, @floatFromInt(@max(@as(u32, 1), layout.probe_w)));
    const ph = @as(f32, @floatFromInt(@max(@as(u32, 1), layout.probe_h)));

    const base_norm: NormalizedViewport = if (layout.valid and layout.crop.has_ink and (auto_crop or mode != .full_page)) blk: {
        const r = layout.crop.toNormalizedRect(layout.probe_w, layout.probe_h);
        break :blk (NormalizedViewport{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 }).clamp();
    } else .{};

    switch (mode) {
        .full_page => return if (auto_crop) base_norm else .{},
        .fit_content => return base_norm,
        .fit_width => {
            const panes: u8 = @max(@as(u8, 1), @min(vertical_panes, 4));
            out_count.* = panes;
            const idx: usize = @min(sub_idx, panes - 1);
            const h = base_norm.y1 - base_norm.y0;
            const step = h / @as(f32, @floatFromInt(panes));
            const overlap: f32 = if (panes > 1) step * 0.05 else 0.0;
            const y0 = if (idx == 0) base_norm.y0 else base_norm.y0 + step * @as(f32, @floatFromInt(idx)) - overlap;
            const y1 = if (idx + 1 == panes) base_norm.y1 else base_norm.y0 + step * @as(f32, @floatFromInt(idx + 1)) + overlap;
            return (NormalizedViewport{ .x0 = base_norm.x0, .y0 = y0, .x1 = base_norm.x1, .y1 = y1 }).clamp();
        },
        .article_2col => {
            const panes: u8 = @max(@as(u8, 1), @min(vertical_panes, 4));
            if (layout.valid and layout.crop.has_ink) {
                var rects: [8]fw_pdf.Rect = undefined;
                const views = layout.article.readingViewports(panes, &rects);
                if (views.len > 0) {
                    out_count.* = @intCast(views.len);
                    const sel = views[@min(@as(usize, sub_idx), views.len - 1)];
                    return (NormalizedViewport{
                        .x0 = sel.x0 / pw,
                        .y0 = sel.y0 / ph,
                        .x1 = sel.x1 / pw,
                        .y1 = sel.y1 / ph,
                    }).clamp();
                }
            }
            // Fallback geometric 2-column split (Left top->bot, then Right top->bot).
            const total: u8 = @min(@as(u8, 8), panes * 2);
            out_count.* = total;
            const idx = @min(sub_idx, total - 1);
            const col: u8 = idx / panes;
            const row: u8 = idx % panes;
            const mid_x = (base_norm.x0 + base_norm.x1) * 0.5;
            const h = base_norm.y1 - base_norm.y0;
            const step = h / @as(f32, @floatFromInt(panes));
            const x0 = if (col == 0) base_norm.x0 else mid_x;
            const x1 = if (col == 0) mid_x else base_norm.x1;
            const y0 = base_norm.y0 + step * @as(f32, @floatFromInt(row));
            const y1 = if (row + 1 == panes) base_norm.y1 else base_norm.y0 + step * @as(f32, @floatFromInt(row + 1));
            return (NormalizedViewport{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }).clamp();
        },
        .quadrant_4 => {
            out_count.* = 4;
            const q = @min(sub_idx, 3);
            const mid_x = (base_norm.x0 + base_norm.x1) * 0.5;
            const mid_y = (base_norm.y0 + base_norm.y1) * 0.5;
            const ov_x = (base_norm.x1 - base_norm.x0) * 0.03;
            const ov_y = (base_norm.y1 - base_norm.y0) * 0.03;
            return (switch (q) {
                0 => NormalizedViewport{ .x0 = base_norm.x0, .y0 = base_norm.y0, .x1 = mid_x + ov_x, .y1 = mid_y + ov_y },
                1 => NormalizedViewport{ .x0 = mid_x - ov_x, .y0 = base_norm.y0, .x1 = base_norm.x1, .y1 = mid_y + ov_y },
                2 => NormalizedViewport{ .x0 = base_norm.x0, .y0 = mid_y - ov_y, .x1 = mid_x + ov_x, .y1 = base_norm.y1 },
                else => NormalizedViewport{ .x0 = mid_x - ov_x, .y0 = mid_y - ov_y, .x1 = base_norm.x1, .y1 = base_norm.y1 },
            }).clamp();
        },
        .pdf_reflow => return .{},
    }
}

/// Maps a top-down normalized viewport into bottom-up PDF user-space `CropBox`.
pub fn applyNormalizedViewportToPdfBox(base_crop: fw_pdf.Rect, norm_in: NormalizedViewport) fw_pdf.Rect {
    const norm = norm_in.clamp();
    const b = base_crop.normalize();
    const bw = b.width();
    const bh = b.height();
    return .{
        .x0 = b.x0 + norm.x0 * bw,
        .y0 = b.y0 + (1.0 - norm.y1) * bh,
        .x1 = b.x0 + norm.x1 * bw,
        .y1 = b.y0 + (1.0 - norm.y0) * bh,
    };
}

pub fn stepSubViewportForward(current_page: u32, page_count: u32, sub_idx: u8, sub_count: u8) NavStepResult {
    const cnt = @max(@as(u8, 1), sub_count);
    if (sub_idx + 1 < cnt) {
        return .{
            .page_index = current_page,
            .sub_viewport = sub_idx + 1,
            .sub_viewport_count = cnt,
            .page_changed = false,
            .at_boundary = false,
        };
    }
    if (current_page + 1 < page_count) {
        return .{
            .page_index = current_page + 1,
            .sub_viewport = 0,
            .sub_viewport_count = cnt,
            .page_changed = true,
            .at_boundary = false,
        };
    }
    return .{
        .page_index = current_page,
        .sub_viewport = sub_idx,
        .sub_viewport_count = cnt,
        .page_changed = false,
        .at_boundary = true,
    };
}

pub fn stepSubViewportBackward(current_page: u32, sub_idx: u8, sub_count: u8) NavStepResult {
    const cnt = @max(@as(u8, 1), sub_count);
    if (sub_idx > 0) {
        return .{
            .page_index = current_page,
            .sub_viewport = sub_idx - 1,
            .sub_viewport_count = cnt,
            .page_changed = false,
            .at_boundary = false,
        };
    }
    if (current_page > 0) {
        return .{
            .page_index = current_page - 1,
            .sub_viewport = cnt - 1,
            .sub_viewport_count = cnt,
            .page_changed = true,
            .at_boundary = false,
        };
    }
    return .{
        .page_index = 0,
        .sub_viewport = 0,
        .sub_viewport_count = cnt,
        .page_changed = false,
        .at_boundary = true,
    };
}

fn fontLineStep(font: ui_gfx.FontId) u16 {
    return switch (font) {
        .sans_18 => 22,
        .serif_20 => 24,
        .sans_24, .serif_24 => 28,
        .serif_28 => 32,
        .sans_34_bold, .serif_34 => 38,
    };
}

/// Renders extracted PDF/DjVu reflow text into `rect` on `surf` with word-wrapping
/// and multi-screen pagination (`sub_page`). Returns `rendered = false` if `text` is blank.
pub noinline fn renderReflowTextToSurface(
    text: []const u8,
    sub_page: u8,
    font: ui_gfx.FontId,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
) ReflowRenderResult {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or rect.w < 16 or rect.h < 16) return .{};

    const pad: u16 = @min(@as(u16, 8), rect.w / 8);
    const max_w: u16 = rect.w -| (pad * 2);
    const line_step: u16 = fontLineStep(font);
    const lines_per_screen: usize = @max(@as(usize, 1), @as(usize, rect.h -| (pad * 2)) / line_step);

    // First pass: count wrapped lines so we know total sub-pages cleanly.
    var total_lines: usize = 0;
    {
        var it = WrapLineIter.init(trimmed, font, max_w);
        while (it.next() != null) total_lines += 1;
    }
    if (total_lines == 0) return .{};

    const total_pages_usize = (total_lines + lines_per_screen - 1) / lines_per_screen;
    const total_sub: u8 = @intCast(@min(total_pages_usize, 255));
    const cur_sub: usize = @min(sub_page, total_sub - 1);
    const start_line = cur_sub * lines_per_screen;
    const end_line = start_line + lines_per_screen;

    surf.fillRect(rect, ui_gfx.Color.white);

    var it = WrapLineIter.init(trimmed, font, max_w);
    var line_idx: usize = 0;
    var y: i32 = @as(i32, rect.y) + @as(i32, pad);
    const x: i32 = @as(i32, rect.x) + @as(i32, pad);
    while (it.next()) |line| {
        if (line_idx >= end_line) break;
        if (line_idx >= start_line) {
            if (line.len > 0) {
                ui_gfx.drawText(surf, font, x, y, line, ui_gfx.Color.black, ui_gfx.Color.white);
            }
            y += @as(i32, line_step);
        }
        line_idx += 1;
    }

    return .{ .rendered = true, .total_sub_pages = total_sub };
}

const WrapLineIter = struct {
    text: []const u8,
    pos: usize = 0,
    font: ui_gfx.FontId,
    max_w: u16,

    fn init(text: []const u8, font: ui_gfx.FontId, max_w: u16) WrapLineIter {
        return .{ .text = text, .font = font, .max_w = max_w };
    }

    fn next(self: *WrapLineIter) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        if (self.text[self.pos] == '\n') {
            self.pos += 1;
            return "";
        }
        while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == '\r')) {
            self.pos += 1;
        }
        if (self.pos >= self.text.len) return null;
        if (self.text[self.pos] == '\n') {
            self.pos += 1;
            return "";
        }

        const start = self.pos;
        var last_fit = start;
        var last_space: ?usize = null;
        var i = start;
        while (i < self.text.len) {
            const c = self.text[i];
            if (c == '\n') {
                const res = std.mem.trimEnd(u8, self.text[start..i], " \r");
                self.pos = i + 1;
                return res;
            }
            const seq = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const next_i = @min(i + seq, self.text.len);
            const cand = self.text[start..next_i];
            if (ui_gfx.measureText(self.font, cand) <= self.max_w or last_fit == start) {
                last_fit = next_i;
                if (c == ' ') last_space = i;
                i = next_i;
            } else {
                break;
            }
        }

        if (i >= self.text.len) {
            self.pos = self.text.len;
            return std.mem.trimEnd(u8, self.text[start..self.text.len], " \r");
        }
        if (last_space) |sp| {
            if (sp > start) {
                self.pos = sp + 1;
                return std.mem.trimEnd(u8, self.text[start..sp], " \r");
            }
        }
        self.pos = last_fit;
        return self.text[start..last_fit];
    }
};

/// Extracts PDF `/Outlines` from a resident `fw_pdf.Document` into `out_items`.
pub noinline fn extractResidentPdfToc(
    doc: *const fw_pdf.Document,
    out_items: []PdfTocEntry,
    scratch: []u8,
) usize {
    if (out_items.len == 0) return 0;
    var page_buf: [128]fw_pdf.PageInfo = undefined;
    const pages_slice = fw_pdf.pages.collectPages(doc, &page_buf, scratch) catch &[_]fw_pdf.PageInfo{};

    var raw_buf: [max_pdf_toc_entries]fw_pdf.OutlineItem = undefined;
    const cap = @min(out_items.len, raw_buf.len);
    const items = fw_pdf.pages.extractOutlines(doc, pages_slice, raw_buf[0..cap], scratch) catch return 0;
    var written: usize = 0;
    for (items) |it| {
        const lbl = it.title.slice();
        if (lbl.len == 0) continue;
        out_items[written] = PdfTocEntry.init(lbl, it.depth, it.page_index orelse 0);
        written += 1;
    }
    return written;
}

/// Wires extracted PDF/DjVu TOC entries directly into `ReaderEngine.addTocEntry`.
pub fn populateReaderToc(entries: []const PdfTocEntry, engine: *reader_mod.ReaderEngine) usize {
    var added: usize = 0;
    for (entries) |e| {
        engine.addTocEntry(e.title(), 0, e.page_index, e.depth) catch break;
        added += 1;
    }
    return added;
}

pub const min_content_scratch: usize = 16 * 1024;

pub const CarvedXref = struct {
    xref: []fw_pdf.XrefEntry,
    work: []u8,
    reserved_bytes: usize,
};

pub fn carveXrefAndWork(work_scratch: []u8, max_entries: usize) ?CarvedXref {
    const align_n: usize = @alignOf(fw_pdf.XrefEntry);
    const entry_sz: usize = @sizeOf(fw_pdf.XrefEntry);
    const base_addr: usize = @intFromPtr(work_scratch.ptr);
    const aligned_addr: usize = std.mem.alignForward(usize, base_addr, align_n);
    const pad: usize = aligned_addr - base_addr;
    if (pad >= work_scratch.len) return null;
    const avail: usize = work_scratch.len - pad;
    const max_possible: usize = avail / entry_sz;
    if (max_possible < 16) return null;
    const target_share: usize = if (avail >= 256 * 1024) avail / 2 else avail / 4;
    var count: usize = target_share / entry_sz;
    if (count < 16) count = 16;
    if (count > max_possible) count = max_possible;
    if (count > max_entries) count = max_entries;
    const xref_bytes = std.math.mul(usize, count, entry_sz) catch return null;
    const reserved = std.math.add(usize, pad, xref_bytes) catch return null;
    if (reserved >= work_scratch.len) return null;
    const xref_ptr: [*]fw_pdf.XrefEntry = @ptrFromInt(aligned_addr);
    return .{
        .xref = xref_ptr[0..count],
        .work = work_scratch[reserved..],
        .reserved_bytes = reserved,
    };
}

pub const SplitWork = struct {
    content: []u8,
    work: []u8,
};

pub fn splitContentAndWork(explicit_content: []u8, rem_work: []u8) ?SplitWork {
    if (explicit_content.len >= 4096 and rem_work.len >= 4096) {
        return .{ .content = explicit_content, .work = rem_work };
    }
    if (rem_work.len < 4096) return null;
    const c_len = @min(rem_work.len / 2, @max(@min(min_content_scratch, rem_work.len / 2), rem_work.len / 3));
    return .{
        .content = rem_work[0..c_len],
        .work = rem_work[c_len..],
    };
}

pub const StreamWorkParts = struct {
    mini_pdf: []u8,
    mini_xref: []fw_pdf.XrefEntry,
    content: []u8,
    work: []u8,
};

pub fn partitionStreamWork(work_scratch: []u8, explicit_content: []u8) ?StreamWorkParts {
    if (work_scratch.len < 16 * 1024) return null;
    const mini_len = @min(work_scratch.len / 2, 512 * 1024);
    const mini_pdf = work_scratch[0..mini_len];
    const rem0 = work_scratch[mini_len..];

    const align_n: usize = @alignOf(fw_pdf.XrefEntry);
    const entry_sz: usize = @sizeOf(fw_pdf.XrefEntry);
    const addr: usize = @intFromPtr(rem0.ptr);
    const aligned: usize = std.mem.alignForward(usize, addr, align_n);
    const pad: usize = aligned - addr;
    if (pad >= rem0.len) return null;
    const avail: usize = rem0.len - pad;
    var xref_cnt: usize = avail / (4 * entry_sz);
    if (xref_cnt > 128) xref_cnt = 128;
    if (xref_cnt < 16) return null;
    const xref_bytes = std.math.mul(usize, xref_cnt, entry_sz) catch return null;
    const xref_ptr: [*]fw_pdf.XrefEntry = @ptrFromInt(aligned);
    const rem1 = rem0[pad + xref_bytes ..];
    const split = splitContentAndWork(explicit_content, rem1) orelse return null;
    return .{
        .mini_pdf = mini_pdf,
        .mini_xref = xref_ptr[0..xref_cnt],
        .content = split.content,
        .work = split.work,
    };
}

pub fn scanPdfDocBands(
    doc: *const fw_pdf.Document,
    page: fw_pdf.PageInfo,
    band_scratch: []u8,
    probe_w: u32,
    probe_h: u32,
    max_band_h: u32,
    content_buf: []u8,
    work_buf: []u8,
    scanner: *fw_pdf.PageLayoutScanner,
) bool {
    var band_y: u32 = 0;
    while (band_y < probe_h) {
        const cur_h: u32 = @min(max_band_h, probe_h - band_y);
        var canvas = fw_pdf.BandCanvas.init(band_scratch, probe_w, band_y, cur_h, probe_h) catch return false;
        fw_pdf.renderPageBand(doc, page, &canvas, content_buf, work_buf) catch return false;
        scanner.scanBand(canvas);
        band_y += cur_h;
    }
    return true;
}

pub fn scanDjvuDocBands(
    doc: *const fw_pdf.DjVuDocument,
    page_index: usize,
    band_scratch: []u8,
    probe_w: u32,
    probe_h: u32,
    max_band_h: u32,
    work_buf: []u8,
    scanner: *fw_pdf.PageLayoutScanner,
) bool {
    var band_y: u32 = 0;
    while (band_y < probe_h) {
        const cur_h: u32 = @min(max_band_h, probe_h - band_y);
        var canvas = fw_pdf.BandCanvas.init(band_scratch, probe_w, band_y, cur_h, probe_h) catch return false;
        doc.renderPageBand(page_index, &canvas, work_buf) catch return false;
        scanner.scanBand(canvas);
        band_y += cur_h;
    }
    return true;
}

pub fn blitBandCroppedToSurface(canvas: *const fw_pdf.BandCanvas, src_x0: u32, dst_y0: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
    const w: usize = @min(@as(usize, rect.w), @as(usize, canvas.width -| src_x0));
    const h: usize = @min(@as(usize, canvas.band_height), @as(usize, rect.h -| @as(u16, @intCast(@min(dst_y0, rect.h)))));
    if (w == 0 or h == 0) return;
    for (0..h) |dy| {
        const py: u16 = rect.y +| @as(u16, @intCast(dst_y0 + dy));
        const row = canvas.pixels[dy * canvas.width + src_x0 ..];
        for (0..w) |dx| {
            const px: u16 = rect.x +| @as(u16, @intCast(dx));
            const g4 = ui_gfx.bayerGray4(px, py, row[dx]);
            surf.setPixel(px, py, ui_gfx.Color.fromGray4(g4));
        }
    }
}

pub fn blitBandToSurface(canvas: *const fw_pdf.BandCanvas, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + rect.x;
        const gy_base: usize = @as(usize, surf.clip.y) + rect.y;
        const max_w: usize = if (gx0 < surf.fb_w and rect.x < surf.clip.w)
            @min(@as(usize, canvas.width), @min(surf.fb_w - gx0, @as(usize, surf.clip.w) - rect.x))
        else
            0;
        if (max_w == 0) return;

        var ly: u32 = 0;
        var drew_h: u16 = 0;
        while (ly < canvas.band_height) : (ly += 1) {
            const py = canvas.band_y + ly;
            if (py >= canvas.page_height) break;
            const dst_y: u32 = @as(u32, rect.y) + py;
            if (dst_y >= surf.clip.h) break;
            const gy: usize = gy_base + py;
            if (gy >= surf.fb_h) break;

            const src_row = canvas.pixels[@as(usize, ly) * @as(usize, canvas.width) ..][0..max_w];
            const dst_row = fb[gy * surf.stride_bytes ..];
            var lx: usize = 0;

            if ((gx0 & 1) == 0) {
                var bi: usize = gx0 >> 1;
                while (lx + 1 < max_w) : (lx += 2) {
                    dst_row[bi] = (src_row[lx] & 0xF0) | (src_row[lx + 1] >> 4);
                    bi += 1;
                }
                if (lx < max_w) {
                    dst_row[bi] = (dst_row[bi] & 0x0F) | (src_row[lx] & 0xF0);
                }
            } else {
                const g0: u8 = src_row[0] >> 4;
                dst_row[gx0 >> 1] = (dst_row[gx0 >> 1] & 0xF0) | g0;
                lx = 1;
                var bi: usize = (gx0 + 1) >> 1;
                while (lx + 1 < max_w) : (lx += 2) {
                    dst_row[bi] = (src_row[lx] & 0xF0) | (src_row[lx + 1] >> 4);
                    bi += 1;
                }
                if (lx < max_w) {
                    dst_row[bi] = (dst_row[bi] & 0x0F) | (src_row[lx] & 0xF0);
                }
            }
            drew_h += 1;
        }
        if (drew_h > 0) {
            surf.markDirtyLocal(.{
                .x = rect.x,
                .y = rect.y + @as(u16, @intCast(canvas.band_y)),
                .w = @intCast(max_w),
                .h = drew_h,
            });
        }
        return;
    }

    var ly: u32 = 0;
    while (ly < canvas.band_height) : (ly += 1) {
        const py = canvas.band_y + ly;
        if (py >= canvas.page_height) break;
        const dst_y: u32 = @as(u32, rect.y) + py;
        if (dst_y >= surf.clip.h) break;
        const row = canvas.pixels[@as(usize, ly) * @as(usize, canvas.width) ..][0..canvas.width];
        var lx: u32 = 0;
        while (lx < canvas.width) : (lx += 1) {
            const dst_x: u32 = @as(u32, rect.x) + lx;
            if (dst_x >= surf.clip.w) break;
            const g4: u4 = @intCast(row[lx] >> 4);
            surf.setPixel(@intCast(dst_x), @intCast(dst_y), ui_gfx.Color.fromGray4(g4));
        }
    }
}

test "PageLayoutScanner + computeModeViewport detects auto-crop, 2-column reading order, and 4-quadrant splits" {
    // Synthesize a 120x100 grayscale page with wide margins (20px) and two columns separated by a gutter at x=60.
    var pixels: [120 * 100]u8 = @splat(255);
    var y: usize = 20;
    while (y < 80) : (y += 1) {
        // Left column: x in [20..52)
        for (20..52) |x| pixels[y * 120 + x] = 0;
        // Right column: x in [68..100)
        for (68..100) |x| pixels[y * 120 + x] = 0;
    }

    var scanner = fw_pdf.PageLayoutScanner.init(120, 100, 240);
    var band_y: u32 = 0;
    while (band_y < 100) : (band_y += 20) {
        const canvas = try fw_pdf.BandCanvas.init(pixels[band_y * 120 ..][0 .. 20 * 120], 120, band_y, 20, 100);
        scanner.scanBand(canvas);
    }

    const layout = PageLayoutInfo{
        .valid = true,
        .generation = 1,
        .page_index = 0,
        .probe_w = 120,
        .probe_h = 100,
        .crop = scanner.computeCrop(2),
        .article = scanner.detectArticleColumns(2),
    };
    try std.testing.expect(layout.crop.has_ink);
    try std.testing.expect(layout.article.is_two_column);
    try std.testing.expect(layout.article.gutter_x >= 52 and layout.article.gutter_x <= 68);

    // Auto-crop removes the outer white margins.
    var cnt: u8 = 0;
    const cropped = computeModeViewport(.fit_content, true, layout, 0, 2, &cnt);
    try std.testing.expectEqual(@as(u8, 1), cnt);
    try std.testing.expect(cropped.x0 > 0.10 and cropped.x1 < 0.90);
    try std.testing.expect(cropped.y0 > 0.10 and cropped.y1 < 0.90);

    // 2-column reading order: 4 panes (Left Top, Left Bottom, Right Top, Right Bottom).
    const v0 = computeModeViewport(.article_2col, false, layout, 0, 2, &cnt);
    try std.testing.expectEqual(@as(u8, 4), cnt);
    const v1 = computeModeViewport(.article_2col, false, layout, 1, 2, &cnt);
    const v2 = computeModeViewport(.article_2col, false, layout, 2, 2, &cnt);
    const v3 = computeModeViewport(.article_2col, false, layout, 3, 2, &cnt);
    // v0 is Left Top, v1 is Left Bottom, v2 is Right Top, v3 is Right Bottom.
    try std.testing.expect(v0.x1 <= 0.56 and v0.y1 <= v1.y1 and v0.y0 < v1.y0);
    try std.testing.expect(v2.x0 >= 0.44 and v2.y0 < v3.y0);

    // Stepping forward traverses sub-viewports 0->1->2->3 before advancing to page 1.
    const s1 = stepSubViewportForward(0, 5, 0, 4);
    try std.testing.expect(!s1.page_changed and s1.sub_viewport == 1);
    const s4 = stepSubViewportForward(0, 5, 3, 4);
    try std.testing.expect(s4.page_changed and s4.page_index == 1 and s4.sub_viewport == 0);

    // 4-quadrant split returns 4 quadrants TL -> TR -> BL -> BR.
    const q0 = computeModeViewport(.quadrant_4, false, layout, 0, 2, &cnt);
    try std.testing.expectEqual(@as(u8, 4), cnt);
    const q3 = computeModeViewport(.quadrant_4, false, layout, 3, 2, &cnt);
    try std.testing.expect(q0.x0 < q3.x0 and q0.y0 < q3.y0);

    // Verify PDF bottom-up Y mapping for top-half viewport.
    const pdf_box = applyNormalizedViewportToPdfBox(.{ .x0 = 0, .y0 = 0, .x1 = 600, .y1 = 800 }, .{ .x0 = 0, .y0 = 0, .x1 = 0.5, .y1 = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), pdf_box.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 300), pdf_box.x1, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), pdf_box.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 800), pdf_box.y1, 0.5);
}

test "renderReflowTextToSurface wraps text onto surface and paginates multi-screen reflow" {
    var fb: [128 * 64]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(128, 128, &fb, .gray4);
    const text = "Chapter One\n\nThis is a reflowable paragraph extracted from an academic PDF document for e-ink reading across multiple screens.";

    const r0 = renderReflowTextToSurface(text, 0, .sans_18, &surf, surf.bounds());
    try std.testing.expect(r0.rendered);
    try std.testing.expect(r0.total_sub_pages >= 2);
    // Ink pixels must have been drawn onto the white surface.
    var dark: usize = 0;
    for (fb) |b| {
        if (b != 0xFF) dark += 1;
    }
    try std.testing.expect(dark > 10);

    var fb2: [128 * 64]u8 = @splat(0xFF);
    var surf2 = ui_gfx.Surface.init(128, 128, &fb2, .gray4);
    const r1 = renderReflowTextToSurface(text, 1, .sans_18, &surf2, surf2.bounds());
    try std.testing.expect(r1.rendered);
    try std.testing.expect(!std.mem.eql(u8, &fb, &fb2));
}
