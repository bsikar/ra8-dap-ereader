//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! On-page highlight band, margin note badge, multi-word selection handle,
//! PDF highlight overlay, and non-blocking status toast rendering (`RA8FW-2407`).
//! Adapts cleanly to both `epaper_light` and `epaper_dark` themes.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const annotations_mod = @import("annotations.zig");
const epub_mod = @import("epub_adapter.zig");
const text_sel_mod = @import("text_selection.zig");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const HighlightSpan = struct {
    byte_start: usize,
    byte_end: usize,
    color: annotations_mod.HighlightColor,
    has_note: bool,
};

/// Draws highlight bands and margin note badges for a single prose line BEFORE
/// the prose text is drawn on top, preserving razor-sharp glyph contrast.
pub noinline fn drawLineHighlights(
    ctx: RenderCtx,
    ctrl: anytype,
    hl_indices: []const usize,
    line_idx: usize,
    line_base_off: u32,
    txt: []const u8,
    lx: u16,
    y: u16,
    lh: u16,
    page_right: u16,
    font: ui_gfx.FontId,
    is_mono: bool,
    is_bold: bool,
) u32 {
    var ops: u32 = 0;
    if (txt.len == 0) return ops;
    const line_end_off = line_base_off + @as(u32, @intCast(txt.len));
    var drew_note_badge = false;

    // 1. Persisted highlights matching this line by byte offset OR quote substring.
    for (hl_indices) |hi| {
        if (hi >= ctrl.annotations.highlight_count) continue;
        const hl = &ctrl.annotations.highlights[hi];
        const span = matchHighlightOnLine(hl, line_base_off, line_end_off, txt) orelse continue;
        const pre_w = epub_mod.measureProseText(font, txt[0..span.byte_start], is_mono, is_bold);
        const span_w = epub_mod.measureProseText(font, txt[span.byte_start..span.byte_end], is_mono, is_bold);
        if (span_w == 0) continue;
        const band = Rect.init(lx +| pre_w, y, @min(span_w, page_right -| (lx +| pre_w)), lh);
        ops += drawHighlightBand(ctx, band, hl.color);
        if (hl.note_len > 0 and !drew_note_badge) {
            ops += drawMarginNoteBadge(ctx, page_right, y, lh);
            drew_note_badge = true;
        }
    }

    // 2. Active multi-word text selection band on this line.
    if (ctrl.text_sel.matchesPage(ctrl.engine.book_id, ctrl.engine.current_chapter, ctrl.engine.current_page)) {
        if (line_idx >= ctrl.text_sel.start_line and line_idx <= ctrl.text_sel.end_line) {
            const s: usize = if (line_idx == ctrl.text_sel.start_line) @min(@as(usize, ctrl.text_sel.start_byte), txt.len) else 0;
            const e: usize = if (line_idx == ctrl.text_sel.end_line) @min(@as(usize, ctrl.text_sel.end_byte), txt.len) else txt.len;
            if (e > s) {
                const pre_w = epub_mod.measureProseText(font, txt[0..s], is_mono, is_bold);
                const span_w = epub_mod.measureProseText(font, txt[s..e], is_mono, is_bold);
                if (span_w > 0) {
                    const band = Rect.init(lx +| pre_w, y, @min(span_w, page_right -| (lx +| pre_w)), lh);
                    ops += drawSelectionBand(ctx, band);
                }
            }
        }
    }
    return ops;
}

/// Draws visible start/end teardrop drag handles for an active multi-word selection.
pub fn drawSelectionHandles(ctx: RenderCtx, sel: *const text_sel_mod.TextSelection) u32 {
    if (!sel.active) return 0;
    var ops: u32 = 0;
    for ([_]Rect{ sel.start_handle, sel.end_handle }) |hr| {
        if (hr.isEmpty()) continue;
        const cl = hr.clamp(ctx.surf.width(), ctx.surf.height());
        if (cl.w < 6 or cl.h < 6) continue;
        const cx: i32 = @intCast(cl.x +| (cl.w / 2));
        const cy: i32 = @intCast(cl.y +| (cl.h / 2) +| 2);
        const rad: i32 = @intCast(@min(cl.w / 2, 7));
        ctx.surf.vline(@intCast(cx), cl.y, cl.h / 2, ctx.theme.accent);
        ui_gfx.fillCircleAA(ctx.surf, cx, cy, rad, ctx.theme.accent, ctx.theme.bg);
        ui_gfx.fillCircleAA(ctx.surf, cx, cy, @max(rad - 3, 2), ctx.theme.accent_fg, ctx.theme.accent);
        ops += 2;
    }
    return ops;
}

/// Renders visible highlight bands and margin note badges on a PDF/fixed page.
pub fn drawPdfPageHighlights(ctx: RenderCtx, ctrl: anytype, page_rect: Rect) u32 {
    if (!ctrl.engine.book_open or page_rect.w < 40 or page_rect.h < 40) return 0;
    var hl_idxs: [annotations_mod.max_highlights]usize = undefined;
    const count = ctrl.annotations.highlightsOnChapterPage(
        ctrl.engine.book_id,
        ctrl.engine.current_chapter,
        ctrl.engine.current_page,
        &hl_idxs,
    );
    if (count == 0) return 0;

    var ops: u32 = 0;
    for (hl_idxs[0..count], 0..) |hi, slot| {
        const hl = &ctrl.annotations.highlights[hi];
        const loc = hl.locator;
        if (loc.hasPdfRect()) {
            const rx = page_rect.x +| @as(u16, @intCast((@as(u32, loc.pdf_x0) * page_rect.w) / 1000));
            const ry = page_rect.y +| @as(u16, @intCast((@as(u32, loc.pdf_y0) * page_rect.h) / 1000));
            const rw = @max(@as(u16, @intCast((@as(u32, loc.pdf_x1 -| loc.pdf_x0) * page_rect.w) / 1000)), 16);
            const rh = @max(@as(u16, @intCast((@as(u32, loc.pdf_y1 -| loc.pdf_y0) * page_rect.h) / 1000)), 14);
            const box = Rect.init(rx, ry, rw, rh).clamp(ctx.surf.width(), ctx.surf.height());
            if (!box.isEmpty()) {
                ctx.surf.strokeRect(box, 2, ctx.theme.accent);
                ctx.surf.hline(box.x, box.bottom() -| 1, box.w, ctx.theme.ink);
                ops += 2;
                if (hl.note_len > 0) ops += drawMarginNoteBadge(ctx, page_rect.right(), box.y, box.h);
            }
        } else if (hl.note_len > 0) {
            const badge_y = page_rect.y +| 20 +| @as(u16, @intCast(@min(slot, 12))) * 28;
            if (badge_y + 22 < page_rect.bottom()) {
                ops += drawMarginNoteBadge(ctx, page_rect.right(), badge_y, 22);
            }
        }
    }
    return ops;
}

/// Draws a crisp non-blocking status toast pill when `ctrl.statusNotice()` is set
/// (e.g., `"Annotations full (128 max)"`, `"Note saved"`, `"Exported /NOTES/..."`).
pub fn drawStatusToast(ctx: RenderCtx, notice: []const u8) u32 {
    if (notice.len == 0) return 0;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 160 or h < 160) return 0;
    const font = ctx.font(.caption);
    const tw = ui_gfx.measureText(font, notice);
    const pill_w: u16 = @min(@max(tw +| 36, 160), w -| 48);
    const pill_h: u16 = 38;
    const px: u16 = (w -| pill_w) / 2;
    const py: u16 = h -| (pill_h +| 62);
    const r = Rect.init(px, py, pill_w, pill_h).clamp(w, h);
    if (r.isEmpty()) return 0;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    ui_gfx.drawCardElevated(ctx.surf, r, rad, ctx.theme.accent, ctx.theme.border_strong, 2);
    ui_gfx.drawTextAligned(ctx.surf, font, r.insetXY(12, 4), notice, .center, ctx.theme.accent_fg, ctx.theme.accent);
    return 2;
}

/// Draws a distinct E-Ink highlight band for all 6 `HighlightColor` variants,
/// adapting cleanly to both light and dark themes.
pub fn drawHighlightBand(ctx: RenderCtx, raw_rect: Rect, color: annotations_mod.HighlightColor) u32 {
    const r = raw_rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 2 or r.h < 4) return 0;
    const dark = ctx.theme.isDark();

    if (color == .underline) {
        const uy = r.bottom() -| 2;
        ctx.surf.hline(r.x, uy, r.w, ctx.theme.ink);
        ctx.surf.hline(r.x, uy +| 1, r.w, ctx.theme.border_strong);
        return 2;
    }

    // Distinct 4-bit E-Ink grayscale tint per color with clean legibility under ink.
    const band_col: ui_gfx.Color = if (dark) switch (color) {
        .yellow => ui_gfx.Color.fromGray4(4),
        .green => ui_gfx.Color.fromGray4(3),
        .blue => ui_gfx.Color.fromGray4(5),
        .pink => ui_gfx.Color.fromGray4(4),
        .orange => ui_gfx.Color.fromGray4(5),
        .underline => ctx.theme.surface_alt,
    } else switch (color) {
        .yellow => ui_gfx.Color.fromGray4(13),
        .green => ui_gfx.Color.fromGray4(12),
        .blue => ui_gfx.Color.fromGray4(13),
        .pink => ui_gfx.Color.fromGray4(12),
        .orange => ui_gfx.Color.fromGray4(13),
        .underline => ctx.theme.surface_alt,
    };

    ctx.surf.fillRect(r, band_col);
    // Secondary E-Ink pattern cue so colors remain distinguishable in monochrome:
    switch (color) {
        .yellow => {
            ctx.surf.hline(r.x, r.bottom() -| 1, r.w, ctx.theme.border_strong);
        },
        .green => {
            var x: u16 = r.x;
            while (x + 2 < r.right()) : (x += 4) {
                ctx.surf.hline(x, r.bottom() -| 1, 2, ctx.theme.ink);
            }
        },
        .blue => {
            ctx.surf.hline(r.x, r.y, r.w, ctx.theme.border);
            ctx.surf.hline(r.x, r.bottom() -| 1, r.w, ctx.theme.ink);
        },
        .pink => {
            var x: u16 = r.x;
            while (x + 4 < r.right()) : (x += 6) {
                ctx.surf.hline(x, r.bottom() -| 1, 3, ctx.theme.border_strong);
            }
        },
        .orange => {
            ctx.surf.vline(r.x, r.y, r.h, ctx.theme.ink);
            ctx.surf.hline(r.x, r.bottom() -| 1, r.w, ctx.theme.border_strong);
        },
        .underline => {},
    }
    return 2;
}

fn drawSelectionBand(ctx: RenderCtx, raw_rect: Rect) u32 {
    const r = raw_rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 2 or r.h < 4) return 0;
    const fill_c = if (ctx.theme.isDark()) ui_gfx.Color.fromGray4(5) else ui_gfx.Color.fromGray4(12);
    ctx.surf.fillRect(r, fill_c);
    ctx.surf.hline(r.x, r.bottom() -| 1, r.w, ctx.theme.accent);
    ctx.surf.hline(r.x, r.bottom() -| 2, r.w, ctx.theme.accent);
    return 2;
}

fn drawMarginNoteBadge(ctx: RenderCtx, page_right: u16, y: u16, lh: u16) u32 {
    const bw: u16 = 20;
    const bh: u16 = @min(@max(lh -| 2, 16), 22);
    const bx: u16 = @min(page_right -| (bw +| 4), ctx.surf.width() -| (bw +| 2));
    const by: u16 = y +| (lh -| bh) / 2;
    const r = Rect.init(bx, by, bw, bh).clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 12 or r.h < 12) return 0;
    ui_gfx.fillRoundedRect(ctx.surf, r, 4, ctx.theme.accent);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r, "N", .center, ctx.theme.accent_fg, ctx.theme.accent);
    return 2;
}

fn matchHighlightOnLine(
    hl: *const annotations_mod.Highlight,
    line_base_off: u32,
    line_end_off: u32,
    txt: []const u8,
) ?HighlightSpan {
    const loc = hl.locator;
    // 1. Exact byte-offset overlap on the page when recorded (`end_offset > start_offset`).
    if (loc.end_offset > loc.start_offset) {
        if (loc.end_offset > line_base_off and loc.start_offset < line_end_off) {
            const s: usize = @intCast(if (loc.start_offset > line_base_off) loc.start_offset - line_base_off else 0);
            const e: usize = @intCast(@min(loc.end_offset, line_end_off) - line_base_off);
            if (e > s and e <= txt.len) {
                return .{ .byte_start = s, .byte_end = e, .color = hl.color, .has_note = hl.note_len > 0 };
            }
        }
    }
    // 2. Quote substring match fallback (handles single-word or legacy offset=0 highlights).
    const q = hl.quote();
    if (q.len == 0) return null;
    if (findCaseInsensitive(txt, q)) |pos| {
        return .{ .byte_start = pos, .byte_end = pos + q.len, .color = hl.color, .has_note = hl.note_len > 0 };
    }
    // Multi-line quote: match first segment or prefix/suffix token present on this line.
    if (std.mem.indexOfScalar(u8, q, ' ')) |first_sp| {
        if (first_sp >= 3) {
            if (findCaseInsensitive(txt, q[0..first_sp])) |pos| {
                const end_p = @min(pos + q.len, txt.len);
                return .{ .byte_start = pos, .byte_end = end_p, .color = hl.color, .has_note = hl.note_len > 0 };
            }
        }
    }
    return null;
}

fn findCaseInsensitive(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

test "highlight_render draws visible bands in both light and dark themes with zero OOB" {
    var fb: [320 * 120]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(320, 120, &fb, .gray8);

    // Light theme highlight band changes white canvas pixels cleanly.
    const light_ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };
    _ = drawHighlightBand(light_ctx, Rect.init(20, 20, 120, 24), .yellow);
    _ = drawHighlightBand(light_ctx, Rect.init(20, 56, 120, 24), .underline);
    _ = drawStatusToast(light_ctx, "Annotations full (128 max)");
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expect(surf.getPixel(40, 30).toGray8() < 255);

    // Dark theme highlight band changes black canvas pixels cleanly.
    @memset(&fb, 0x00);
    const dark_ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_dark };
    _ = drawHighlightBand(dark_ctx, Rect.init(20, 20, 120, 24), .blue);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expect(surf.getPixel(40, 30).toGray8() > 0);
}
