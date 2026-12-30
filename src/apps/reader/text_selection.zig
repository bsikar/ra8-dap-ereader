//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap multi-word text range selection state and drag-handle geometry
//! for E-Reader prose pages (`RA8FW-2407`). Supports word-level start/end
//! selection across multiple words and lines, exact byte-offset calculation,
//! touch drag handles, and normalized PDF highlight bounds.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const epub_mod = @import("epub_adapter.zig");
const layout_mod = @import("layout.zig");
const annotations_mod = @import("annotations.zig");

const Rect = ui_gfx.Rect;

pub const DragHandle = enum(u8) {
    none = 0,
    start = 1,
    end = 2,
};

pub const WordPos = struct {
    line_idx: u16 = 0,
    byte_start: u16 = 0,
    byte_end: u16 = 0,
    page_offset_start: u32 = 0,
    page_offset_end: u32 = 0,
    rect: Rect = .{},
};

pub const TextSelection = struct {
    active: bool = false,
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    start_line: u16 = 0,
    start_byte: u16 = 0,
    end_line: u16 = 0,
    end_byte: u16 = 0,
    start_offset: u32 = 0,
    end_offset: u32 = 0,
    start_rect: Rect = .{},
    end_rect: Rect = .{},
    start_handle: Rect = .{},
    end_handle: Rect = .{},
    dragging: DragHandle = .none,
    quote_buf: [annotations_mod.max_quote_len]u8 = @splat(0),
    quote_len: u16 = 0,

    pub fn clear(self: *TextSelection) void {
        self.active = false;
        self.dragging = .none;
        self.quote_len = 0;
        self.start_rect = .{};
        self.end_rect = .{};
        self.start_handle = .{};
        self.end_handle = .{};
    }

    pub fn quote(self: *const TextSelection) []const u8 {
        return self.quote_buf[0..self.quote_len];
    }

    pub fn isMultiWord(self: *const TextSelection) bool {
        if (!self.active or self.quote_len == 0) return false;
        if (self.start_line != self.end_line) return true;
        return std.mem.indexOfScalar(u8, self.quote(), ' ') != null;
    }

    pub fn matchesPage(self: *const TextSelection, book_id: u32, chapter_index: u16, page_index: u32) bool {
        return self.active and self.book_id == book_id and self.chapter_index == chapter_index and self.page_index == page_index;
    }

    pub fn anchorRect(self: *const TextSelection) Rect {
        if (self.start_rect.isEmpty()) return self.end_rect;
        if (self.end_rect.isEmpty()) return self.start_rect;
        if (self.start_line == self.end_line) {
            const x0 = @min(self.start_rect.x, self.end_rect.x);
            const r1 = @max(self.start_rect.right(), self.end_rect.right());
            return Rect.init(x0, self.start_rect.y, r1 -| x0, @max(self.start_rect.h, self.end_rect.h));
        }
        return self.end_rect;
    }

    pub fn toLocator(self: *const TextSelection) annotations_mod.Locator {
        return .{
            .book_id = self.book_id,
            .chapter_index = self.chapter_index,
            .page_index = self.page_index,
            .start_offset = self.start_offset,
            .end_offset = self.end_offset,
        };
    }

    pub fn hitTestHandle(self: *const TextSelection, x: u16, y: u16) DragHandle {
        if (!self.active) return .none;
        if (!self.start_handle.isEmpty() and expandedRect(self.start_handle, 14).contains(x, y)) return .start;
        if (!self.end_handle.isEmpty() and expandedRect(self.end_handle, 14).contains(x, y)) return .end;
        return .none;
    }

    pub fn beginFromHit(self: *TextSelection, ctrl: anytype, hit: WordPos) void {
        self.active = true;
        self.book_id = ctrl.engine.book_id;
        self.chapter_index = ctrl.engine.current_chapter;
        self.page_index = ctrl.engine.current_page;
        self.start_line = hit.line_idx;
        self.start_byte = hit.byte_start;
        self.end_line = hit.line_idx;
        self.end_byte = hit.byte_end;
        self.start_offset = hit.page_offset_start;
        self.end_offset = hit.page_offset_end;
        self.start_rect = hit.rect;
        self.end_rect = hit.rect;
        self.dragging = .none;
        self.updateHandlesAndQuote(ctrl);
    }

    pub fn extendToHit(self: *TextSelection, ctrl: anytype, hit: WordPos, move_start: bool) void {
        if (!self.active) {
            self.beginFromHit(ctrl, hit);
            return;
        }
        if (move_start) {
            self.start_line = hit.line_idx;
            self.start_byte = hit.byte_start;
            self.start_offset = hit.page_offset_start;
            self.start_rect = hit.rect;
        } else {
            self.end_line = hit.line_idx;
            self.end_byte = hit.byte_end;
            self.end_offset = hit.page_offset_end;
            self.end_rect = hit.rect;
        }
        if (self.start_line > self.end_line or (self.start_line == self.end_line and self.start_byte > self.end_byte)) {
            std.mem.swap(u16, &self.start_line, &self.end_line);
            std.mem.swap(u16, &self.start_byte, &self.end_byte);
            std.mem.swap(u32, &self.start_offset, &self.end_offset);
            std.mem.swap(Rect, &self.start_rect, &self.end_rect);
            if (self.end_byte <= self.start_byte and self.start_line == self.end_line) {
                self.end_byte = hit.byte_end;
                self.end_offset = hit.page_offset_end;
            }
        }
        self.updateHandlesAndQuote(ctrl);
    }

    /// Expands the active selection forward by one word (crossing to the next line if needed).
    pub fn expandNextWord(self: *TextSelection, ctrl: anytype) bool {
        if (!self.active or ctrl.page_line_count == 0) return false;
        var li: usize = self.end_line;
        var pos: usize = self.end_byte;
        while (li < ctrl.page_line_count) : (li += 1) {
            const txt = ctrl.page_lines[li].text();
            while (pos < txt.len and txt[pos] == ' ') : (pos += 1) {}
            if (pos < txt.len) {
                const ws = pos;
                while (pos < txt.len and txt[pos] != ' ') : (pos += 1) {}
                const base_off = lineBaseOffset(ctrl, li);
                self.end_line = @intCast(li);
                self.end_byte = @intCast(pos);
                self.end_offset = base_off + @as(u32, @intCast(pos));
                if (computeWordRect(ctrl, li, ws, pos)) |r| self.end_rect = r;
                self.updateHandlesAndQuote(ctrl);
                return true;
            }
            pos = 0;
        }
        return false;
    }

    pub fn updateHandlesAndQuote(self: *TextSelection, ctrl: anytype) void {
        if (!self.start_rect.isEmpty()) {
            const hx = self.start_rect.x -| 10;
            const hy = self.start_rect.bottom();
            self.start_handle = Rect.init(hx, hy, 20, 22);
        }
        if (!self.end_rect.isEmpty()) {
            const hx = self.end_rect.right() -| 10;
            const hy = self.end_rect.bottom();
            self.end_handle = Rect.init(hx, hy, 20, 22);
        }
        self.extractQuote(ctrl);
    }

    fn extractQuote(self: *TextSelection, ctrl: anytype) void {
        var out_len: usize = 0;
        const max_li = @min(@as(usize, self.end_line) + 1, ctrl.page_line_count);
        var li: usize = self.start_line;
        while (li < max_li and out_len < self.quote_buf.len) : (li += 1) {
            const txt = ctrl.page_lines[li].text();
            if (txt.len == 0) continue;
            const s: usize = if (li == self.start_line) @min(@as(usize, self.start_byte), txt.len) else 0;
            const e: usize = if (li == self.end_line) @min(@as(usize, self.end_byte), txt.len) else txt.len;
            if (e <= s) continue;
            if (out_len > 0 and out_len < self.quote_buf.len) {
                self.quote_buf[out_len] = ' ';
                out_len += 1;
            }
            const seg = txt[s..e];
            const copy_n = @min(seg.len, self.quote_buf.len - out_len);
            @memcpy(self.quote_buf[out_len .. out_len + copy_n], seg[0..copy_n]);
            out_len += copy_n;
        }
        self.quote_len = @intCast(ui_gfx.utf8SafeLen(self.quote_buf[0..out_len]));
    }
};

pub fn lineBaseOffset(ctrl: anytype, target_line: usize) u32 {
    var acc: u32 = 0;
    const lim = @min(target_line, ctrl.page_line_count);
    for (0..lim) |i| {
        acc +|= @as(u32, ctrl.page_lines[i].len) + 1;
    }
    return acc;
}

/// Hit-tests `(tap_x, tap_y)` against rendered prose lines and returns the exact
/// word position (`line_idx`, `byte_start`, `byte_end`, page byte offsets, and `Rect`).
pub noinline fn hitTestProseWordPos(ctrl: anytype, tap_x: u16, tap_y: u16) ?WordPos {
    if (!ctrl.engine.book_open or ctrl.engine.mode != .paged_reflow or ctrl.page_line_count == 0) return null;
    const w = @max(ctrl.engine.viewport_w, 1);
    const h = @max(ctrl.engine.viewport_h, 1);
    const lo = layout_mod.ReadingLayout.computeForSettings(w, h, ctrl.settings, ctrl.engine.rtl_active);
    const page = lo.page_rect;
    if (!page.contains(tap_x, tap_y) or page.w < 64 or page.h < 80) return null;

    const body_font = epub_mod.bodyFontForSettings(ctrl.settings.font_family, ctrl.settings.font_size_pt, ctrl.settings.font_bold);
    const serif_head = (ctrl.settings.font_family == .serif or ctrl.settings.font_family == .dyslexic or ctrl.settings.font_family == .cjk_mincho);
    const head_font: ui_gfx.FontId = if (serif_head) .serif_34 else ui_gfx.Theme.epaper_light.font(.book_heading);
    const pm = epub_mod.proseMetricsEx(page.w, body_font, ctrl.settings.font_size_pt, ctrl.settings.line_spacing_pct, ctrl.settings.para_spacing_px);
    const is_mono = ctrl.settings.font_family == .monospace;
    const is_bold = ctrl.settings.font_bold;
    const is_justified = ctrl.settings.isJustified();
    const text_x: u16 = page.x +| pm.pad_x;
    const text_w: u16 = pm.text_w;
    var y: u16 = page.y +| 32;
    const y_limit: u32 = @as(u32, page.y) + page.h -| 16;

    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_font = if (text_w >= 360) head_font else ui_gfx.Theme.epaper_light.font(.body);
        const h_lh = ui_gfx.lineHeight(h_font);
        const h_lines: u16 = if (ui_gfx.measureText(h_font, ctrl.chapterHeading()) > text_w) 2 else 1;
        y +|= h_lines *| (h_lh +| 4) +| 36;
    }

    var acc_off: u32 = 0;
    for (ctrl.page_lines[0..ctrl.page_line_count], 0..) |*ln, li| {
        const txt = ln.text();
        defer acc_off +|= @as(u32, ln.len) + 1;
        if (txt.len == 0) continue;
        if (li == 0 and ln.is_paragraph_end and ctrl.chapterHeading().len > 0 and std.mem.endsWith(u8, ctrl.chapterHeading(), txt)) continue;
        const f_eff = if (ln.is_heading) head_font else body_font;
        const lh_eff = ui_gfx.lineHeight(f_eff);
        const step_eff: u16 = lh_eff +| (if (ln.is_heading) @as(u16, 4) else pm.line_gap);
        if (@as(u32, y) + lh_eff > y_limit) break;

        const row_bot: u16 = y +| step_eff +| (if (ln.is_paragraph_end) pm.para_gap else 0);
        if (tap_y >= y and tap_y < row_bot) {
            const line_indent: u16 = if (ln.is_indented and !ln.is_heading) pm.indent_px else 0;
            const lx: u16 = text_x +| line_indent;
            const avail_w: u16 = @max(text_w -| line_indent, 16);
            const line_mono = is_mono and !ln.is_heading;
            const line_bold = if (ln.is_heading) serif_head else is_bold;
            const sp_w: u16 = @max(epub_mod.measureProseText(f_eff, " ", line_mono, false), 1);
            var extra_sp: u16 = 0;
            if (is_justified and !ln.is_paragraph_end and !ln.is_heading) {
                const nat_w = epub_mod.measureProseText(f_eff, txt, line_mono, line_bold);
                var sp_cnt: usize = 0;
                for (txt) |b| {
                    if (b == ' ') sp_cnt += 1;
                }
                if (nat_w < avail_w and @as(u32, nat_w) >= (@as(u32, avail_w) * 76) / 100 and sp_cnt >= 2) {
                    const slack: usize = avail_w - nat_w;
                    if (slack * 10 <= sp_cnt * @as(usize, sp_w) * 12) extra_sp = @intCast(slack / sp_cnt);
                }
            }
            var pen: u16 = lx;
            var best: ?WordPos = null;
            var best_dist: u32 = std.math.maxInt(u32);
            var i: usize = 0;
            while (i < txt.len) {
                while (i < txt.len and txt[i] == ' ') : (i += 1) pen +|= sp_w +| extra_sp;
                const ws = i;
                while (i < txt.len and txt[i] != ' ') : (i += 1) {}
                if (i == ws) break;
                const word = txt[ws..i];
                const ww = epub_mod.measureProseText(f_eff, word, line_mono, line_bold);
                const dist: u32 = if (tap_x < pen) pen - tap_x else if (tap_x > pen +| ww) tap_x - (pen +| ww) else 0;
                if (dist < best_dist) {
                    best_dist = dist;
                    best = .{
                        .line_idx = @intCast(li),
                        .byte_start = @intCast(ws),
                        .byte_end = @intCast(i),
                        .page_offset_start = acc_off + @as(u32, @intCast(ws)),
                        .page_offset_end = acc_off + @as(u32, @intCast(i)),
                        .rect = Rect.init(pen, y, ww, lh_eff),
                    };
                }
                pen +|= ww;
            }
            return best;
        }
        y = row_bot +| (if (ln.is_heading) @as(u16, 10) else 0);
    }
    return null;
}

pub fn computeWordRect(ctrl: anytype, target_li: usize, byte_start: usize, byte_end: usize) ?Rect {
    if (!ctrl.engine.book_open or target_li >= ctrl.page_line_count) return null;
    const w = @max(ctrl.engine.viewport_w, 1);
    const h = @max(ctrl.engine.viewport_h, 1);
    const lo = layout_mod.ReadingLayout.computeForSettings(w, h, ctrl.settings, ctrl.engine.rtl_active);
    const page = lo.page_rect;
    if (page.w < 64 or page.h < 80) return null;
    const body_font = epub_mod.bodyFontForSettings(ctrl.settings.font_family, ctrl.settings.font_size_pt, ctrl.settings.font_bold);
    const serif_head = (ctrl.settings.font_family == .serif or ctrl.settings.font_family == .dyslexic or ctrl.settings.font_family == .cjk_mincho);
    const head_font: ui_gfx.FontId = if (serif_head) .serif_34 else ui_gfx.Theme.epaper_light.font(.book_heading);
    const pm = epub_mod.proseMetricsEx(page.w, body_font, ctrl.settings.font_size_pt, ctrl.settings.line_spacing_pct, ctrl.settings.para_spacing_px);
    const is_mono = ctrl.settings.font_family == .monospace;
    const is_bold = ctrl.settings.font_bold;
    const text_x: u16 = page.x +| pm.pad_x;
    const text_w: u16 = pm.text_w;
    var y: u16 = page.y +| 32;
    const y_limit: u32 = @as(u32, page.y) + page.h -| 16;

    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_font = if (text_w >= 360) head_font else ui_gfx.Theme.epaper_light.font(.body);
        const h_lh = ui_gfx.lineHeight(h_font);
        const h_lines: u16 = if (ui_gfx.measureText(h_font, ctrl.chapterHeading()) > text_w) 2 else 1;
        y +|= h_lines *| (h_lh +| 4) +| 36;
    }

    for (ctrl.page_lines[0..ctrl.page_line_count], 0..) |*ln, li| {
        const txt = ln.text();
        if (txt.len == 0) continue;
        if (li == 0 and ln.is_paragraph_end and ctrl.chapterHeading().len > 0 and std.mem.endsWith(u8, ctrl.chapterHeading(), txt)) continue;
        const f_eff = if (ln.is_heading) head_font else body_font;
        const lh_eff = ui_gfx.lineHeight(f_eff);
        const step_eff: u16 = lh_eff +| (if (ln.is_heading) @as(u16, 4) else pm.line_gap);
        if (@as(u32, y) + lh_eff > y_limit) break;

        if (li == target_li) {
            const line_indent: u16 = if (ln.is_indented and !ln.is_heading) pm.indent_px else 0;
            const lx: u16 = text_x +| line_indent;
            const line_mono = is_mono and !ln.is_heading;
            const line_bold = if (ln.is_heading) serif_head else is_bold;
            const s = @min(byte_start, txt.len);
            const e = @min(@max(byte_end, s), txt.len);
            const pre_w = epub_mod.measureProseText(f_eff, txt[0..s], line_mono, line_bold);
            const span_w = epub_mod.measureProseText(f_eff, txt[s..e], line_mono, line_bold);
            return Rect.init(lx +| pre_w, y, @max(span_w, 8), lh_eff);
        }
        y +|= step_eff +| (if (ln.is_heading) @as(u16, 10) else 0) +| (if (ln.is_paragraph_end) pm.para_gap else 0);
    }
    return null;
}

/// Converts a viewport-space highlight rectangle on a PDF page into normalized
/// permille (`0..1000`) coordinates relative to `page_rect`.
pub fn normalizePdfRect(page_rect: Rect, sel_rect: Rect) struct { x0: u16, y0: u16, x1: u16, y1: u16 } {
    if (page_rect.w == 0 or page_rect.h == 0 or sel_rect.isEmpty()) {
        return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    }
    const cl = sel_rect.intersect(page_rect);
    if (cl.isEmpty()) return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    const x0: u16 = @intCast((@as(u32, cl.x - page_rect.x) * 1000) / page_rect.w);
    const y0: u16 = @intCast((@as(u32, cl.y - page_rect.y) * 1000) / page_rect.h);
    const x1: u16 = @intCast(@min(((@as(u32, cl.right() - page_rect.x)) * 1000) / page_rect.w, 1000));
    const y1: u16 = @intCast(@min(((@as(u32, cl.bottom() - page_rect.y)) * 1000) / page_rect.h, 1000));
    return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
}

fn expandedRect(r: Rect, pad: u16) Rect {
    return Rect.init(r.x -| pad, r.y -| pad, r.w +| (pad * 2), r.h +| (pad * 2));
}

test "TextSelection multi-word span, line crossing, offsets, and PDF normalized rects" {
    const controller_mod = @import("controller.zig");
    var ctrl = controller_mod.ReaderController.init();
    ctrl.setViewport(1072, 1448);
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Selection Book", .format = .epub, .total_pages = 5 });
    try ctrl.openBookById(1);
    ctrl.appendPageTextLine("The quick brown fox jumps over", false, false);
    ctrl.appendPageTextLine("the lazy sleeping hound tonight.", true, false);

    // Hit line 0 first word and expand across multiple words into line 1.
    const r0 = computeWordRect(&ctrl, 0, 4, 9).?;
    const hit0 = hitTestProseWordPos(&ctrl, r0.x + 2, r0.y + 4).?;
    try std.testing.expectEqual(@as(u16, 0), hit0.line_idx);

    var sel = TextSelection{};
    sel.beginFromHit(&ctrl, hit0);
    try std.testing.expect(sel.active);
    try std.testing.expectEqualStrings("quick", sel.quote());
    try std.testing.expect(sel.end_offset > sel.start_offset);

    try std.testing.expect(sel.expandNextWord(&ctrl));
    try std.testing.expectEqualStrings("quick brown", sel.quote());

    // Extend across line boundary to line 1 word "lazy".
    const r1 = computeWordRect(&ctrl, 1, 4, 8).?;
    const hit1 = hitTestProseWordPos(&ctrl, r1.x + 2, r1.y + 4).?;
    sel.extendToHit(&ctrl, hit1, false);
    try std.testing.expect(std.mem.indexOf(u8, sel.quote(), "quick brown fox") != null);
    try std.testing.expect(std.mem.indexOf(u8, sel.quote(), "lazy") != null);
    try std.testing.expect(sel.end_offset > sel.start_offset);

    // Normalized PDF rect conversion.
    const norm = normalizePdfRect(Rect.init(100, 200, 800, 1000), Rect.init(300, 450, 200, 50));
    try std.testing.expectEqual(@as(u16, 250), norm.x0);
    try std.testing.expectEqual(@as(u16, 250), norm.y0);
    try std.testing.expectEqual(@as(u16, 500), norm.x1);
    try std.testing.expectEqual(@as(u16, 300), norm.y1);
}
