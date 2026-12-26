//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Full 1072x1448 16-gray `fw_os.Canvas` editorial renderer for all E-Reader views:
//! Kindle Oasis / Boox aesthetic with Stage 4A proportional 8x14 typography,
//! elevated book cover cards with Bayer tonal gradients, clean book reading
//! viewport (LTR/RTL, ornamental chapter headers, zoom minimap, floating icon HUD),
//! offline Ethos-U55 manga translate bubble overlay, and sheets/modals.
//! Zero heap allocation in production rendering.

const std = @import("std");
const os = @import("fw_os");
const canvas4 = @import("canvas4");
const controller_mod = @import("controller.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const annotations_mod = @import("annotations.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");
const settings_mod = @import("settings.zig");
const sheets_mod = @import("render_sheets.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;

pub const ThemeMode = enum(u8) {
    light = 0,
    dark = 1,
};

pub const Palette = struct {
    bg: os.Gray,
    surface: os.Gray,
    surface_alt: os.Gray,
    fg: os.Gray,
    fg_muted: os.Gray,
    border: os.Gray,
    border_strong: os.Gray,
    accent: os.Gray,
    badge_bg: os.Gray,
    badge_fg: os.Gray,

    pub fn forMode(mode: ThemeMode) Palette {
        return switch (mode) {
            .light => .{
                .bg = canvas4.WHITE,
                .surface = canvas4.PAPER_WARM,
                .surface_alt = canvas4.PAPER_TINT,
                .fg = canvas4.BLACK,
                .fg_muted = canvas4.SLATE,
                .border = canvas4.SILVER,
                .border_strong = canvas4.BLACK,
                .accent = canvas4.DARK_GRAY,
                .badge_bg = canvas4.BLACK,
                .badge_fg = canvas4.WHITE,
            },
            .dark => .{
                .bg = canvas4.BLACK,
                .surface = canvas4.INK_SOFT,
                .surface_alt = canvas4.DARK_GRAY,
                .fg = canvas4.WHITE,
                .fg_muted = canvas4.SILVER,
                .border = canvas4.MID_GRAY,
                .border_strong = canvas4.WHITE,
                .accent = canvas4.SILVER,
                .badge_bg = canvas4.WHITE,
                .badge_fg = canvas4.BLACK,
            },
        };
    }
};

pub const RenderStats = struct {
    draw_ops: u32 = 0,
    oob_draws: u32 = 0,
    theme: ThemeMode = .light,
};

pub const Painter = struct {
    canvas: *os.Canvas,
    palette: Palette,
    stats: RenderStats,

    pub fn init(canvas: *os.Canvas, mode: ThemeMode) Painter {
        return .{
            .canvas = canvas,
            .palette = Palette.forMode(mode),
            .stats = .{ .theme = mode },
        };
    }

    pub fn width(self: *const Painter) u16 {
        return self.canvas.width();
    }

    pub fn height(self: *const Painter) u16 {
        return self.canvas.height();
    }

    pub fn clear(self: *Painter) void {
        self.canvas.clear(self.palette.bg);
        self.stats.draw_ops += 1;
    }

    fn checkBounds(self: *Painter, r: os.Rect) bool {
        if (r.w == 0 or r.h == 0) return false;
        const x1: u32 = @as(u32, r.x) + @as(u32, r.w);
        const y1: u32 = @as(u32, r.y) + @as(u32, r.h);
        if (x1 > self.width() or y1 > self.height()) {
            self.stats.oob_draws += 1;
            return false;
        }
        return true;
    }

    pub fn fillRect(self: *Painter, r: os.Rect, color: os.Gray) void {
        if (!self.checkBounds(r)) return;
        self.canvas.fillRect(r, color);
        self.stats.draw_ops += 1;
    }

    pub fn strokeRect(self: *Painter, r: os.Rect, thickness: u16, color: os.Gray) void {
        if (!self.checkBounds(r)) return;
        self.canvas.strokeRect(r, thickness, color);
        self.stats.draw_ops += 1;
    }

    pub fn drawHLine(self: *Painter, x: u16, y: u16, len: u16, color: os.Gray) void {
        if (!self.checkBounds(os.Rect.init(x, y, len, 1))) return;
        self.canvas.drawHLine(x, y, len, color);
        self.stats.draw_ops += 1;
    }

    pub fn drawVLine(self: *Painter, x: u16, y: u16, len: u16, color: os.Gray) void {
        if (!self.checkBounds(os.Rect.init(x, y, 1, len))) return;
        self.canvas.drawVLine(x, y, len, color);
        self.stats.draw_ops += 1;
    }

    pub fn fillRoundedRect(self: *Painter, x: u16, y: u16, w: u16, h: u16, radius: u16, color: os.Gray) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w == 0 or rect.h == 0) return;
        canvas4.fillRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, radius, color);
        self.stats.draw_ops += 1;
    }

    pub fn strokeRoundedRect(self: *Painter, x: u16, y: u16, w: u16, h: u16, radius: u16, thickness: u16, color: os.Gray) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w == 0 or rect.h == 0) return;
        canvas4.strokeRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, radius, thickness, color);
        self.stats.draw_ops += 1;
    }

    pub fn drawCardElevated(self: *Painter, x: u16, y: u16, w: u16, h: u16, radius: u16, fill: os.Gray, border: os.Gray, elevation: u8) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 4 or rect.h < 4) return;
        canvas4.drawCardElevated(self.canvas, rect.x, rect.y, rect.w, rect.h, radius, fill, border, elevation);
        self.stats.draw_ops += 1;
    }

    pub fn drawGradientBand(self: *Painter, r: os.Rect, start_gray8: u8, end_gray8: u8, vertical: bool) void {
        const rect = clampRectTo(r, self.width(), self.height());
        if (rect.w == 0 or rect.h == 0) return;
        canvas4.drawGradientBand(self.canvas, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, start_gray8, end_gray8, vertical);
        self.stats.draw_ops += 1;
    }

    pub fn fillRectDither(self: *Painter, r: os.Rect, gray8: u8) void {
        const rect = clampRectTo(r, self.width(), self.height());
        if (rect.w == 0 or rect.h == 0) return;
        canvas4.fillRectDither(self.canvas, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, gray8);
        self.stats.draw_ops += 1;
    }

    pub fn drawRule(self: *Painter, x: u16, y: u16, w: u16, color: os.Gray, double_rule: bool) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, if (double_rule) 5 else 1), self.width(), self.height());
        if (rect.w == 0) return;
        canvas4.drawRule(self.canvas, rect.x, rect.y, rect.w, color, double_rule);
        self.stats.draw_ops += 1;
    }

    pub fn drawIcon(self: *Painter, kind: canvas4.IconKind, x: u16, y: u16, size: u16, fg: os.Gray, bg: os.Gray) void {
        if (size < 10 or x >= self.width() or y >= self.height()) return;
        if (@as(u32, x) + size > self.width() or @as(u32, y) + size > self.height()) return;
        canvas4.drawIcon(self.canvas, kind, x, y, size, fg, bg);
        self.stats.draw_ops += 1;
    }

    pub fn drawTextAligned(
        self: *Painter,
        r: os.Rect,
        text: []const u8,
        align_h: canvas4.TextAlign,
        color: os.Gray,
        bg: os.Gray,
        style: canvas4.FontStyle,
    ) void {
        if (text.len == 0) return;
        const rect = clampRectTo(r, self.width(), self.height());
        if (rect.w < 4 or rect.h < 8) return;
        canvas4.drawTextAligned(
            self.canvas,
            .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h },
            text,
            align_h,
            color,
            bg,
            style,
        );
        self.stats.draw_ops += 1;
    }

    pub fn drawTextWrapped(
        self: *Painter,
        r: os.Rect,
        text: []const u8,
        align_h: canvas4.TextAlign,
        color: os.Gray,
        bg: os.Gray,
        style: canvas4.FontStyle,
    ) u16 {
        if (text.len == 0) return 0;
        const rect = clampRectTo(r, self.width(), self.height());
        if (rect.w < 8 or rect.h < 14) return 0;
        const lines = canvas4.drawTextWrapped(
            self.canvas,
            .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h },
            text,
            align_h,
            color,
            bg,
            style,
        );
        if (lines > 0) self.stats.draw_ops += 1;
        return lines;
    }

    pub fn drawPillProp(self: *Painter, x: u16, y: u16, w: u16, h: u16, text: []const u8, filled: bool, scale: u8) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 8 or rect.h < 14) return;
        const bg = if (filled) self.palette.border_strong else self.palette.bg;
        const fg = if (filled) self.palette.bg else self.palette.border_strong;
        canvas4.fillRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, rect.h / 2, bg);
        if (!filled) {
            canvas4.strokeRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, rect.h / 2, 2, self.palette.border_strong);
        }
        const st = canvas4.FontStyle{ .scale = @max(scale, 1), .bold = filled, .aa = scale >= 2 };
        const inner = os.Rect.init(rect.x +| 6, rect.y, rect.w -| 12, rect.h);
        canvas4.drawTextAligned(self.canvas, .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = inner.h }, text, .center, fg, bg, st);
        self.stats.draw_ops += 1;
    }

    pub fn drawIconPill(
        self: *Painter,
        x: u16,
        y: u16,
        w: u16,
        h: u16,
        icon: canvas4.IconKind,
        text: []const u8,
        filled: bool,
        scale: u8,
    ) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 16 or rect.h < 16) return;
        const bg = if (filled) self.palette.border_strong else self.palette.bg;
        const fg = if (filled) self.palette.bg else self.palette.border_strong;
        canvas4.fillRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, rect.h / 2, bg);
        if (!filled) {
            canvas4.strokeRoundedRect(self.canvas, rect.x, rect.y, rect.w, rect.h, rect.h / 2, 2, self.palette.border_strong);
        }
        const st = canvas4.FontStyle{ .scale = @max(scale, 1), .bold = filled, .aa = scale >= 2 };
        const icon_sz: u16 = @min(@max(rect.h -| 18, 16), 24);
        const tw = canvas4.measureTextPx(text, st);
        const gap: u16 = 6;
        const show_icon = rect.w >= icon_sz + tw + gap + 14;
        if (show_icon) {
            const total_w = icon_sz + gap + tw;
            const sx = rect.x +| (rect.w -| total_w) / 2;
            const iy = rect.y +| (rect.h -| icon_sz) / 2;
            canvas4.drawIcon(self.canvas, icon, sx, iy, icon_sz, fg, bg);
            canvas4.drawTextAligned(
                self.canvas,
                .{ .x = sx +| icon_sz +| gap, .y = rect.y, .w = rect.w -| (icon_sz +| gap +| 6), .h = rect.h },
                text,
                .left,
                fg,
                bg,
                st,
            );
        } else {
            canvas4.drawTextAligned(
                self.canvas,
                .{ .x = rect.x +| 6, .y = rect.y, .w = rect.w -| 12, .h = rect.h },
                text,
                .center,
                fg,
                bg,
                st,
            );
        }
        self.stats.draw_ops += 1;
    }

    pub fn drawProgressBar(self: *Painter, x: u16, y: u16, w: u16, h: u16, permille: u16, rtl: bool) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 4 or rect.h < 4) return;
        canvas4.drawProgressBar(self.canvas, rect.x, rect.y, rect.w, rect.h, permille, self.palette.fg, self.palette.surface, self.palette.border, rtl);
        self.stats.draw_ops += 1;
    }
};

pub fn renderScreen(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return switch (ctrl.screen) {
        .library => renderLibrary(ctrl, canvas, mode, ""),
        .reading => renderReading(ctrl, canvas, mode),
        .toc => renderTocDrawer(ctrl, canvas, mode),
        .annotations => renderAnnotationsDrawer(ctrl, canvas, mode),
        .sync => renderSyncModal(ctrl, canvas, mode),
        .settings => renderSettingsSheet(ctrl, canvas, mode),
        .kosync_conflict => renderKosyncConflictModal(ctrl, canvas, mode),
    };
}

pub fn renderTocDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return sheets_mod.renderTocDrawer(ctrl, canvas, mode);
}

pub fn renderAnnotationsDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return sheets_mod.renderAnnotationsDrawer(ctrl, canvas, mode);
}

pub fn renderSettingsSheet(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return sheets_mod.renderSettingsSheet(ctrl, canvas, mode);
}

pub fn renderSyncModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return sheets_mod.renderSyncModal(ctrl, canvas, mode);
}

pub fn renderKosyncConflictModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return sheets_mod.renderKosyncConflictModal(ctrl, canvas, mode);
}

pub fn renderLibrary(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode, search_query: []const u8) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 64 or h < 120) return p.stats;

    // Header + search bar row (y = 0..64; exact hitboxes for GRID/LIST and SORT pills).
    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);

    const search_w: u16 = w -| 280;
    if (search_w >= 88) {
        const srect = os.Rect.init(16, 11, search_w, 42);
        p.fillRoundedRect(srect.x, srect.y, srect.w, srect.h, 12, p.palette.bg);
        p.strokeRoundedRect(srect.x, srect.y, srect.w, srect.h, 12, 2, p.palette.border_strong);

        // Minimal AA magnifying-glass loupe icon inside the search bar.
        const lx: i32 = @as(i32, srect.x) + 22;
        const ly: i32 = @as(i32, srect.y) + 19;
        canvas4.strokeCircleAA(p.canvas, lx, ly, 7, 2, p.palette.fg_muted, p.palette.bg);
        canvas4.drawLineAA(p.canvas, lx + 5, ly + 5, lx + 10, ly + 10, 2, p.palette.fg_muted, p.palette.bg);

        const prompt = if (search_query.len > 0) search_query else "Search library...";
        const pcolor = if (search_query.len > 0) p.palette.fg else p.palette.fg_muted;
        p.drawTextAligned(
            os.Rect.init(srect.x + 40, srect.y + 4, srect.w -| 52, srect.h -| 8),
            prompt,
            .left,
            pcolor,
            p.palette.bg,
            .{ .scale = 2, .aa = true },
        );
    }

    const view_label = if (ctrl.shelf.view_mode == .grid) "Grid" else "List";
    p.drawPillProp(w -| 252, 12, 108, 40, view_label, true, 2);
    p.drawPillProp(w -| 132, 12, 116, 40, sortLabel(ctrl.shelf.sort_key), false, 2);

    // Collection tabs strip (y = 64..110; exact pill widths matching controller.zig).
    p.fillRect(os.Rect.init(0, 64, w, 46), p.palette.bg);
    p.drawHLine(0, 109, w, p.palette.border);
    var tab_x: u16 = 16;
    const all_active = ctrl.shelf.filter == .all;
    p.drawPillProp(tab_x, 71, 72, 32, "All", all_active, 2);
    tab_x += 82;

    for (ctrl.shelf.collections) |col| {
        if (!col.active) continue;
        const tab_w: u16 = @min(@as(u16, @intCast(col.name_len)) * 12 + 24, 180);
        if (@as(u32, tab_x) + @as(u32, tab_w) + 16 > w) break;
        const active = switch (ctrl.shelf.filter) {
            .collection => |cid| cid == col.id,
            else => false,
        };
        p.drawPillProp(tab_x, 71, tab_w, 32, col.name(), active, 1);
        tab_x += tab_w + 10;
    }

    // Book shelf cards (content_top = 118, footer_h = 40).
    const content_top: u16 = 118;
    const footer_h: u16 = 40;
    const avail_h: u16 = h -| (content_top + footer_h);
    var indices: [library_mod.MAX_BOOKS]usize = undefined;
    const total_visible = ctrl.shelf.queryShelf(search_query, &indices);
    const metrics = ctrl.shelf.layoutMetrics(w -| 24, avail_h);
    const per_page: usize = @max(metrics.items_per_page, 1);
    const start = std.math.mul(usize, ctrl.shelf.page_index, per_page) catch total_visible;

    if (total_visible == 0) {
        p.drawTextAligned(
            os.Rect.init(32, content_top + 48, w -| 64, 36),
            "No books match current filter",
            .center,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 2, .aa = true },
        );
    } else if (ctrl.shelf.view_mode == .grid) {
        renderLibraryGrid(&p, ctrl, indices[0..total_visible], start, content_top, metrics);
    } else {
        renderLibraryList(&p, ctrl, indices[0..total_visible], start, content_top, metrics);
    }

    // Footer status strip (y = h - 40..h).
    const fy = h -| footer_h;
    p.drawHLine(0, fy, w, p.palette.border);
    var left_buf: [32]u8 = undefined;
    var right_buf: [32]u8 = undefined;
    const total_pages: usize = @max((total_visible + per_page - 1) / per_page, 1);
    const left_txt = std.fmt.bufPrint(&left_buf, "{d} {s}", .{
        total_visible,
        if (total_visible == 1) "Book" else "Books",
    }) catch "";
    const right_txt = std.fmt.bufPrint(&right_buf, "Page {d} of {d}", .{
        ctrl.shelf.page_index +| 1,
        total_pages,
    }) catch "";
    p.drawTextAligned(os.Rect.init(24, fy + 8, (w -| 48) / 2, 26), left_txt, .left, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .bold = true, .aa = false });
    p.drawTextAligned(os.Rect.init(w / 2, fy + 8, (w -| 48) / 2, 26), right_txt, .right, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .aa = false });
    return p.stats;
}

pub fn renderReading(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    drawReadingContents(&p, ctrl);
    return p.stats;
}

pub fn drawReadingContents(p: *Painter, ctrl: *const ReaderController) void {
    const w = p.width();
    const h = p.height();
    if (w < 80 or h < 120) return;

    const m = ctrl.settings.margins.clamped();
    const cw = m.contentWidth(w);
    const ch = m.contentHeight(h);
    const rtl = ctrl.engine.rtl_active;

    // Subtle editorial running header: book title + compact RTL/LTR pill.
    const header_y: u16 = @min(m.top / 3, 18);
    const dir_tag = if (rtl) "RTL" else "LTR";
    const badge_w: u16 = 60;
    const badge_x: u16 = if (rtl) m.left else (m.left + cw -| badge_w);
    p.drawPillProp(badge_x, header_y, badge_w, 24, dir_tag, false, 1);

    if (ctrl.shelf.findBook(ctrl.engine.book_id)) |book| {
        const title_x: u16 = if (rtl) m.left + badge_w + 14 else m.left;
        const title_w: u16 = cw -| (badge_w + 20);
        p.drawTextAligned(
            os.Rect.init(title_x, header_y, title_w, 24),
            book.title(),
            if (rtl) .right else .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 1, .tracking = 1, .aa = false },
        );
    }

    // Crisp vector bookmark ribbon when the active page is bookmarked.
    if (ctrl.annotations.isPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_page)) {
        const bm_x: u16 = if (rtl) m.left + 2 else (m.left + cw -| 28);
        p.drawIcon(.bookmark, bm_x, m.top, 28, p.palette.fg, p.palette.bg);
    }

    // Clean airy paper frame (subtle top/bottom editorial hairlines for reflow prose; crisp frame for manga).
    const page_rect = clampRectTo(os.Rect.init(m.left, m.top, cw, ch), w, h);
    if (ctrl.engine.mode == .paged_reflow) {
        p.drawRule(page_rect.x, page_rect.y, page_rect.w, p.palette.border, false);
        if (ctrl.page_line_count > 0) {
            drawReflowRealText(p, ctrl, page_rect);
        } else {
            drawReflowPlaceholderLines(p, page_rect, rtl);
        }
    } else {
        p.strokeRect(page_rect, 2, p.palette.border);
        drawMangaPanelFrames(p, page_rect, ctrl.engine.mode == .longstrip);
    }

    // Zoom minimap when zoomed in.
    if (ctrl.engine.zoom.isZoomed()) {
        drawZoomMinimap(p, ctrl, page_rect, rtl);
    }

    // Offline Ethos-U55 manga translation bubble overlay + peek popup.
    drawTranslateOverlay(p, ctrl);

    // Footer progress bar (y = h - 42, h = 8: test-locked at y = 1410 for RTL/LTR symmetry).
    if (ctrl.settings.show_progress_bar and h > 48) {
        const fy: u16 = h -| 42;
        p.drawProgressBar(m.left, fy, cw, 8, ctrl.engine.progressPermille(), rtl);

        var pg_buf: [32]u8 = undefined;
        var pct_buf: [16]u8 = undefined;
        const pg_txt = std.fmt.bufPrint(&pg_buf, "Page {d} of {d}", .{
            @as(u64, ctrl.engine.current_page) + 1,
            ctrl.engine.total_pages,
        }) catch "";
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{
            ctrl.engine.progressPermille() / 10,
        }) catch "";

        const label_y = fy + 12;
        if (rtl) {
            p.drawTextAligned(os.Rect.init(m.left, label_y, 84, 24), pct_txt, .left, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .bold = true, .aa = false });
            p.drawTextAligned(os.Rect.init(m.left + cw -| 180, label_y, 180, 24), pg_txt, .right, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .aa = false });
        } else {
            p.drawTextAligned(os.Rect.init(m.left, label_y, 180, 24), pg_txt, .left, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .aa = false });
            p.drawTextAligned(os.Rect.init(m.left + cw -| 84, label_y, 84, 24), pct_txt, .right, p.palette.fg_muted, p.palette.bg, .{ .scale = 1, .bold = true, .aa = false });
        }

        // Centered subtle chapter/mode caption when there is comfortable width.
        if (cw >= 460 and ctrl.chapterHeading().len > 0) {
            p.drawTextAligned(
                os.Rect.init(m.left + 190, label_y, cw -| 380, 24),
                ctrl.chapterHeading(),
                .center,
                p.palette.fg_muted,
                p.palette.bg,
                .{ .scale = 1, .aa = false },
            );
        }
    }

    // Floating top Reading HUD toolbar (y = 0..60; exact 6 equal-width slots matching controller.zig).
    if (ctrl.engine.hud_visible) {
        p.fillRect(os.Rect.init(0, 0, w, 60), p.palette.surface);
        p.drawHLine(0, 59, w, p.palette.border_strong);
        if (h > 66) {
            const sh0: u8 = if (p.stats.theme == .dark) 26 else 184;
            const sh1: u8 = if (p.stats.theme == .dark) 0 else 255;
            p.drawGradientBand(os.Rect.init(0, 60, w, 6), sh0, sh1, true);
        }

        const labels = [_][]const u8{ "Back", "TOC", "Notes", "Trans", "Sync", "Aa" };
        const icons = [_]canvas4.IconKind{ .back, .toc, .bookmark, .display, .wifi, .sliders };
        const zone_w: u16 = w / 6;
        for (labels, icons, 0..) |lbl, icon, zi| {
            const zx: u16 = @intCast(zi * @as(usize, zone_w));
            const filled = (zi == 5) or (zi == 3 and ctrl.translate.enabled);
            const hud_scale: u8 = if (zone_w >= 130) 2 else 1;
            p.drawIconPill(zx +| 8, 10, zone_w -| 16, 40, icon, lbl, filled, hud_scale);
        }
    }
}

fn drawReflowRealText(p: *Painter, ctrl: *const ReaderController, page: os.Rect) void {
    if (page.w < 64 or page.h < 80) return;
    const pad_x: u16 = @min(32, page.w / 8);
    const text_w: u16 = page.w -| (pad_x * 2);
    var y: u16 = page.y + 34;
    const y_limit: u32 = @as(u32, page.y) + @as(u32, page.h) -| 16;

    // Editorial chapter heading with centered ornamental rule & AA fleuron dot.
    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_scale: u8 = if (text_w >= 480) 3 else 2;
        const h_lh: u16 = 16 * @as(u16, h_scale);
        const h_lines = p.drawTextWrapped(
            os.Rect.init(page.x + pad_x, y, text_w, @min(@as(u16, @intCast(y_limit - y)), h_lh * 2 + 8)),
            ctrl.chapterHeading(),
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = h_scale, .bold = true, .aa = true, .line_height = h_lh },
        );
        y +|= @max(h_lines, 1) *| h_lh +| 10;

        // Tapered ornamental chapter rule with centered diamond/dot.
        const orn_w: u16 = @min(text_w, 240);
        const orn_x: u16 = page.x + pad_x;
        const mid_x: u16 = orn_x + orn_w / 2;
        if (orn_w >= 60 and @as(u32, y) + 12 < y_limit) {
            p.drawRule(orn_x, y + 3, (orn_w / 2) -| 12, p.palette.border_strong, false);
            p.drawRule(mid_x + 12, y + 3, (orn_w / 2) -| 12, p.palette.border_strong, false);
            canvas4.fillCircleAA(p.canvas, @intCast(mid_x), @intCast(y + 3), 3, p.palette.fg, p.palette.bg);
            p.stats.draw_ops += 1;
        }
        y +|= 28;
    }

    const scale: u8 = if (ctrl.settings.font_size_pt >= 22) 3 else 2;
    const base_h: u16 = 14 * @as(u16, scale);
    const line_step: u16 = @max((base_h * ctrl.settings.line_spacing_pct) / 100, 16 * @as(u16, scale));
    const para_gap: u16 = @max(line_step / 3, 12);

    for (ctrl.page_lines[0..ctrl.page_line_count]) |*ln| {
        const s_eff: u8 = if (ln.is_heading) @min(scale + 1, 3) else scale;
        const lh_eff: u16 = if (ln.is_heading) 16 * @as(u16, s_eff) + 4 else line_step;
        const min_h: u16 = 14 * @as(u16, s_eff);
        if (@as(u32, y) + min_h > y_limit) break;

        const avail_h: u16 = @intCast(@min(y_limit - y, std.math.maxInt(u16)));
        const drawn = p.drawTextWrapped(
            os.Rect.init(page.x + pad_x, y, text_w, avail_h),
            ln.text(),
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = s_eff, .bold = ln.is_heading, .aa = true, .line_height = lh_eff },
        );
        if (drawn == 0) break;
        y +|= drawn *| lh_eff;
        if (ln.is_heading) y +|= 10;
        if (ln.is_paragraph_end) y +|= para_gap;
    }
}

fn drawReflowPlaceholderLines(p: *Painter, page: os.Rect, rtl: bool) void {
    if (page.w < 48 or page.h < 64) return;
    var y: u16 = page.y + 36;
    var line_idx: u16 = 0;
    while (@as(u32, y) + 32 < @as(u32, page.y) + @as(u32, page.h) and line_idx < 18) : (line_idx += 1) {
        const shrink: u16 = if ((line_idx % 5) == 4) page.w / 3 else if ((line_idx % 5) == 2) page.w / 10 else 0;
        const lw: u16 = page.w -| (48 + shrink);
        const lx: u16 = if (rtl) (page.x + page.w -| 24 -| lw) else (page.x + 24);
        p.fillRoundedRect(lx, y, lw, 6, 3, p.palette.surface_alt);
        y += if ((line_idx % 5) == 4) 48 else 32;
    }
}

fn drawMangaPanelFrames(p: *Painter, page: os.Rect, is_longstrip: bool) void {
    if (page.w < 64 or page.h < 96) return;
    const pad: u16 = 14;
    const iw = page.w -| (pad * 2);
    const ih = page.h -| (pad * 2);
    const half_h = ih / 2;
    if (is_longstrip) {
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad, iw, half_h -| 8), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad + half_h + 4, iw, ih -| (half_h + 4)), 2, p.palette.border_strong);
    } else {
        const half_w = iw / 2;
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad, half_w -| 6, half_h -| 6), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad + half_w + 6, page.y + pad, iw -| (half_w + 6), half_h -| 6), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad + half_h + 6, iw, ih -| (half_h + 6)), 2, p.palette.border_strong);
    }
}

fn drawZoomMinimap(p: *Painter, ctrl: *const ReaderController, page: os.Rect, rtl: bool) void {
    const map_w: u16 = 132;
    const map_h: u16 = 168;
    if (page.w < map_w + 24 or page.h < map_h + 24) return;
    const mx: u16 = if (rtl) (page.x + 14) else (page.x + page.w -| (map_w + 14));
    const my: u16 = page.y + page.h -| (map_h + 14);
    const box = os.Rect.init(mx, my, map_w, map_h);

    p.drawCardElevated(box.x, box.y, box.w, box.h, 10, p.palette.bg, p.palette.border_strong, 2);

    const scale: u32 = @max(ctrl.engine.zoom.scale_pct, 100);
    const vw: u16 = @max(@as(u16, @intCast((@as(u32, map_w - 12) * 100) / scale)), 10);
    const vh: u16 = @max(@as(u16, @intCast((@as(u32, map_h - 32) * 100) / scale)), 10);
    const scaled_full_w: u64 = @max((@as(u64, ctrl.engine.viewport_w) * scale) / 100, 1);
    const scaled_full_h: u64 = @max((@as(u64, ctrl.engine.viewport_h) * scale) / 100, 1);
    const pan_x_u: u64 = @intCast(@max(ctrl.engine.zoom.pan_x, 0));
    const pan_y_u: u64 = @intCast(@max(ctrl.engine.zoom.pan_y, 0));
    const max_vx: u64 = @as(u64, (map_w - 12) -| vw);
    const max_vy: u64 = @as(u64, (map_h - 32) -| vh);
    const vx_off: u16 = @intCast(@min((pan_x_u * @as(u64, map_w - 12)) / scaled_full_w, max_vx));
    const vy_off: u16 = @intCast(@min((pan_y_u * @as(u64, map_h - 32)) / scaled_full_h, max_vy));

    p.fillRect(os.Rect.init(box.x + 6 + vx_off, box.y + 6 + vy_off, vw, vh), p.palette.surface);
    p.strokeRect(os.Rect.init(box.x + 6 + vx_off, box.y + 6 + vy_off, vw, vh), 2, p.palette.fg);

    var z_buf: [16]u8 = undefined;
    const z_txt = std.fmt.bufPrint(&z_buf, "{d}%", .{ctrl.engine.zoom.scale_pct}) catch "";
    p.drawTextAligned(
        os.Rect.init(box.x + 8, box.y + map_h -| 26, map_w -| 16, 22),
        z_txt,
        .center,
        p.palette.fg,
        p.palette.bg,
        .{ .scale = 1, .bold = true, .aa = false },
    );
}

fn drawTranslateOverlay(p: *Painter, ctrl: *const ReaderController) void {
    if (!ctrl.translate.enabled) return;
    const w = p.width();
    const h = p.height();

    if (ctrl.translate.status == .ready) {
        for (ctrl.translate.bubbles[0..ctrl.translate.bubble_count]) |b| {
            const box = clampRectTo(os.Rect.init(b.box.x, b.box.y, b.box.w, b.box.h), w, h);
            if (box.w < 24 or box.h < 24) continue;

            p.drawCardElevated(box.x, box.y, box.w, box.h, 8, p.palette.bg, p.palette.border_strong, 2);
            _ = p.drawTextWrapped(
                os.Rect.init(box.x + 8, box.y + 6, box.w -| 16, box.h -| 28),
                b.translatedText(),
                .left,
                p.palette.fg,
                p.palette.bg,
                .{ .scale = 1, .aa = false },
            );

            if (ctrl.translate.show_confidence_badges and box.h >= 34) {
                const badge = b.badge();
                p.drawPillProp(box.x + 6, box.y + box.h -| 22, @min(box.w -| 12, 58), 18, badge.label(), badge == .high, 1);
            }

            // Original-text peek popup when user tapped this bubble.
            if (b.show_original) {
                const pop_w: u16 = @min(@max(box.w, 220), w -| 16);
                const pop_h: u16 = 60;
                const pop_x: u16 = @min(box.x, w -| pop_w);
                const pop_y: u16 = if (box.y >= pop_h + 8)
                    box.y - (pop_h + 6)
                else
                    @min(box.y +| box.h +| 6, h -| pop_h);
                const pop = clampRectTo(os.Rect.init(pop_x, pop_y, pop_w, pop_h), w, h);
                if (pop.w >= 48 and pop.h >= 36) {
                    p.drawCardElevated(pop.x, pop.y, pop.w, pop.h, 8, p.palette.surface, p.palette.border_strong, 2);
                    var hdr_buf: [32]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "ORIG [{s}]", .{ctrl.translate.source_lang.isoCode()}) catch "ORIG";
                    p.drawTextAligned(os.Rect.init(pop.x + 10, pop.y + 6, pop.w -| 20, 16), hdr, .left, p.palette.fg_muted, p.palette.surface, .{ .scale = 1, .bold = true, .aa = false });
                    p.drawTextAligned(os.Rect.init(pop.x + 10, pop.y + 24, pop.w -| 20, 28), b.sourceText(), .left, p.palette.fg, p.palette.surface, .{ .scale = 2, .aa = true });
                }
            }
        }
        return;
    }

    // Fallback or active progress banner.
    if (w > 48 and h > 120) {
        const banner = os.Rect.init(24, 68, w -| 48, 46);
        p.drawCardElevated(banner.x, banner.y, banner.w, banner.h, 10, p.palette.surface, p.palette.border_strong, 2);
        p.drawTextAligned(
            os.Rect.init(banner.x + 16, banner.y + 8, banner.w -| 144, 30),
            ctrl.translate.statusMessage(),
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .aa = true },
        );
        if (ctrl.translate.status == .detecting_bubbles or ctrl.translate.status == .translating) {
            p.drawProgressBar(banner.x + banner.w -| 116, banner.y + 17, 100, 12, @as(u16, ctrl.translate.progress_pct) * 10, false);
        }
    }
}

fn renderLibraryGrid(
    p: *Painter,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    top: u16,
    metrics: library_mod.LayoutMetrics,
) void {
    const dark = p.stats.theme == .dark;
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const col: u32 = @intCast(slot % @max(metrics.columns, 1));
        const row: u32 = @intCast(slot / @max(metrics.columns, 1));
        const cx_u32: u32 = 12 + col * @as(u32, metrics.cell_width_px) + 10;
        const cy_u32: u32 = @as(u32, top) + row * @as(u32, metrics.cell_height_px) + 8;
        if (cx_u32 >= p.width() or cy_u32 >= p.height() -| 42) continue;
        const cx: u16 = @intCast(cx_u32);
        const cy: u16 = @intCast(cy_u32);
        const cw: u16 = metrics.cell_width_px -| 20;
        const ch: u16 = metrics.cell_height_px -| 16;
        const card = clampRectTo(os.Rect.init(cx, cy, cw, ch), p.width(), p.height() -| 42);
        if (card.w < 48 or card.h < 64) continue;

        p.drawCardElevated(card.x, card.y, card.w, card.h, 12, p.palette.bg, p.palette.border, 2);

        // Sculpted clothbound hardcover jacket with Bayer linen gradient & spine crease.
        const cover_h: u16 = (card.h * 68) / 100;
        const cover = os.Rect.init(card.x + 12, card.y + 12, card.w -| 24, cover_h);
        if (cover.w >= 36 and cover.h >= 48) {
            const g_top: u8 = if (dark) 52 else 242;
            const g_bot: u8 = if (dark) 26 else 208;
            p.drawGradientBand(cover, g_top, g_bot, true);
            p.strokeRect(cover, 2, p.palette.border_strong);

            // Cloth spine + subtle binding crease.
            const spine_w: u16 = @min(14, cover.w / 6);
            p.fillRect(os.Rect.init(cover.x + 2, cover.y + 2, spine_w, cover.h -| 4), p.palette.border_strong);
            if (cover.w > spine_w + 6) {
                p.drawVLine(cover.x + spine_w + 5, cover.y + 4, cover.h -| 8, p.palette.border);
            }

            // Format pill + optional reading ribbon.
            const cov_tx: u16 = cover.x + spine_w + 14;
            const cov_tw: u16 = cover.w -| (spine_w + 24);
            p.drawPillProp(cov_tx, cover.y + 12, @min(cov_tw, 78), 24, book.format.badge(), true, 1);
            if (book.progress_permille > 0 and cover.w >= 140) {
                p.drawIcon(.bookmark, cover.x + cover.w -| 30, cover.y + 8, 22, p.palette.fg, p.palette.surface_alt);
            }

            // Editorial wrapped title plate + double rule + author on cover.
            if (cover.h >= 120 and cov_tw >= 64) {
                const title_box_h: u16 = cover.h -| 96;
                _ = p.drawTextWrapped(
                    os.Rect.init(cov_tx, cover.y + 48, cov_tw, title_box_h),
                    book.title(),
                    .left,
                    p.palette.fg,
                    p.palette.surface_alt,
                    .{ .scale = 2, .bold = true, .aa = true, .line_height = 30 },
                );
                p.drawRule(cov_tx, cover.y + cover.h -| 44, @min(cov_tw, 112), p.palette.border_strong, true);
                p.drawTextAligned(
                    os.Rect.init(cov_tx, cover.y + cover.h -| 32, cov_tw, 24),
                    book.author(),
                    .left,
                    p.palette.fg_muted,
                    p.palette.surface_alt,
                    .{ .scale = 1, .bold = true, .aa = false },
                );
            }
        }

        // Metadata + sleek reading progress footer inside card.
        const meta_y: u16 = cover.y + cover.h + 10;
        const meta_w: u16 = card.w -| 24;
        if (@as(u32, meta_y) + 54 <= @as(u32, card.y) + card.h) {
            p.drawTextAligned(
                os.Rect.init(card.x + 12, meta_y, meta_w, 28),
                book.title(),
                .left,
                p.palette.fg,
                p.palette.bg,
                .{ .scale = 2, .bold = true, .aa = true },
            );
            p.drawTextAligned(
                os.Rect.init(card.x + 12, meta_y + 30, meta_w, 20),
                book.author(),
                .left,
                p.palette.fg_muted,
                p.palette.bg,
                .{ .scale = 1, .aa = false },
            );
        }
        if (card.h >= 120) {
            p.drawProgressBar(card.x + 12, card.y + card.h -| 22, card.w -| 78, 8, book.progress_permille, false);
            var pct_buf: [12]u8 = undefined;
            const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
            p.drawTextAligned(
                os.Rect.init(card.x + card.w -| 60, card.y + card.h -| 28, 48, 20),
                pct_txt,
                .right,
                p.palette.fg,
                p.palette.bg,
                .{ .scale = 1, .bold = true, .aa = false },
            );
        }
    }
}

fn renderLibraryList(
    p: *Painter,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    top: u16,
    metrics: library_mod.LayoutMetrics,
) void {
    const dark = p.stats.theme == .dark;
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const ry_u32: u32 = @as(u32, top) + @as(u32, @intCast(slot)) * @as(u32, metrics.cell_height_px) + 6;
        if (ry_u32 >= p.height() -| 42) break;
        const ry: u16 = @intCast(ry_u32);
        const row = clampRectTo(os.Rect.init(18, ry, p.width() -| 36, metrics.cell_height_px -| 12), p.width(), p.height() -| 42);
        if (row.w < 120 or row.h < 48) continue;

        p.drawCardElevated(row.x, row.y, row.w, row.h, 12, p.palette.surface, p.palette.border, 1);

        // Mini clothbound cover thumbnail.
        const thumb = os.Rect.init(row.x + 12, row.y + 10, 56, row.h -| 20);
        p.drawGradientBand(thumb, if (dark) 54 else 238, if (dark) 26 else 206, true);
        p.strokeRect(thumb, 1, p.palette.border_strong);
        p.fillRect(os.Rect.init(thumb.x + 1, thumb.y + 1, 7, thumb.h -| 2), p.palette.border_strong);
        p.drawTextAligned(
            os.Rect.init(thumb.x + 10, thumb.y, thumb.w -| 12, thumb.h),
            book.format.badge(),
            .center,
            p.palette.fg,
            p.palette.surface_alt,
            .{ .scale = 1, .bold = true, .aa = false },
        );

        p.drawTextAligned(
            os.Rect.init(row.x + 84, row.y + 14, row.w -| 286, 32),
            book.title(),
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .bold = true, .aa = true },
        );
        p.drawTextAligned(
            os.Rect.init(row.x + 84, row.y + 52, row.w -| 286, 24),
            book.author(),
            .left,
            p.palette.fg_muted,
            p.palette.surface,
            .{ .scale = 2, .aa = true },
        );

        p.drawProgressBar(row.x + row.w -| 184, row.y + row.h / 2 -| 4, 102, 8, book.progress_permille, false);
        var pct_buf: [12]u8 = undefined;
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
        p.drawTextAligned(
            os.Rect.init(row.x + row.w -| 76, row.y + row.h / 2 -| 10, 44, 20),
            pct_txt,
            .right,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 1, .bold = true, .aa = false },
        );
        canvas4.drawChevron(p.canvas, row.x + row.w -| 24, row.y + row.h / 2 -| 8, 16, .right, p.palette.fg_muted);
        p.stats.draw_ops += 1;
    }
}

fn clampRectTo(r: os.Rect, max_w: u16, max_h: u16) os.Rect {
    const c = canvas4.clampRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, max_w, max_h);
    return os.Rect.init(c.x, c.y, c.w, c.h);
}

fn sortLabel(key: library_mod.SortKey) []const u8 {
    return switch (key) {
        .recent => "Recent",
        .title_asc => "Title A-Z",
        .title_desc => "Title Z-A",
        .author_asc => "Author",
        .progress_desc => "Progress",
        .added_desc => "Newest",
        .size_desc => "Size",
    };
}

test "render all 1072x1448 views with zero OOB draws, non-empty pixels, and deterministic CRC-32" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb1 = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb1);
    const fb2 = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb2);

    var ctrl = ReaderController.init();
    const scifi = try ctrl.shelf.createCollection("Sci-Fi");
    _ = try ctrl.shelf.addBook(.{
        .id = 1,
        .title = "Dune Messiah: An Extremely Long Collector Edition Title For Truncation Testing",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 250,
    });
    _ = try ctrl.shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .format = .manga,
        .total_pages = 360,
    });
    try ctrl.shelf.assignToCollection(1, scifi, true);
    _ = try ctrl.shelf.updateProgress(1, 124, 250, 1000);
    _ = try ctrl.annotations.addBookmark(1, 2, 124, "Desert storm", 1010);
    _ = try ctrl.annotations.addHighlight(
        .{ .book_id = 1, .chapter_index = 2, .page_index = 124 },
        .yellow,
        "Arrakis teaches the attitude of the knife.",
        "Key quote",
        1020,
    );
    try ctrl.sync.opds.addCatalog("Demo", "https://opds.example.com/root.xml", false);
    _ = try ctrl.sync.opds.parseAtomFeed(
        "<feed><title>Catalog</title><entry><title>Foundation</title><author><name>Asimov</name></author><link rel=\"http://opds-spec.org/acquisition\" href=\"/f.epub\"/></entry></feed>",
    );
    ctrl.sync.lan_drop.start(8080, 424242);

    try ctrl.openBookById(1);
    try ctrl.engine.addTocEntry("Prologue", 0, 0, 0);
    try ctrl.engine.addTocEntry("Chapter 1", 1, 20, 1);
    ctrl.engine.hud_visible = true;
    ctrl.engine.zoom.setScale(200, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT);

    // Prepare translate bubbles + original peek popup.
    ctrl.translate.enabled = true;
    ctrl.translate.status = .ready;
    ctrl.translate.bubbles[0] = translate_mod.TranslateOverlay.makeBubble(
        1,
        .{ .x = 180, .y = 300, .w = 260, .h = 120 },
        "Nani?!",
        "What?!",
        91,
        true,
    );
    ctrl.translate.bubbles[0].show_original = true;
    ctrl.translate.bubble_count = 1;

    // Prepare KOSync pending conflict.
    ctrl.sync.kosync.policy = .ask_user;
    _ = ctrl.sync.kosync.reconcile(
        sync_mod.ProgressSnapshot.make(1, "h1", 124, 500, 1000, "ereader"),
        sync_mod.ProgressSnapshot.make(1, "h1", 180, 720, 1050, "tablet"),
    );

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict };
    for (screens) |scr| {
        ctrl.screen = scr;
        var d1 = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
        var c1 = os.Canvas{
            .pixels = fb1,
            .fb_width = os.DISPLAY_WIDTH,
            .fb_height = os.DISPLAY_HEIGHT,
            .format = .gray4_packed,
            .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
            .dirty = &d1,
        };
        const st1 = renderScreen(&ctrl, &c1, .light);
        try std.testing.expectEqual(@as(u32, 0), st1.oob_draws);
        try std.testing.expect(st1.draw_ops > 5);

        // Verify non-empty (not solid white 0xFF).
        var non_white: usize = 0;
        for (fb1) |byte| {
            if (byte != 0xFF) non_white += 1;
        }
        try std.testing.expect(non_white > 100);

        // Determinism: second render produces identical CRC-32.
        var d2 = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
        var c2 = os.Canvas{
            .pixels = fb2,
            .fb_width = os.DISPLAY_WIDTH,
            .fb_height = os.DISPLAY_HEIGHT,
            .format = .gray4_packed,
            .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
            .dirty = &d2,
        };
        const st2 = renderScreen(&ctrl, &c2, .light);
        try std.testing.expectEqual(@as(u32, 0), st2.oob_draws);
        try std.testing.expectEqual(std.hash.Crc32.hash(fb1), std.hash.Crc32.hash(fb2));
    }

    // List view mode also renders cleanly with zero OOB.
    ctrl.shelf.setViewMode(.list);
    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb1,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dl,
    };
    const st_list = renderLibrary(&ctrl, &cl, .light, "dune");
    try std.testing.expectEqual(@as(u32, 0), st_list.oob_draws);
    try std.testing.expect(st_list.draw_ops > 8);
}

test "render RTL vs LTR progress bar and header badge symmetry" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb_ltr = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_ltr);
    const fb_rtl = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_rtl);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Book", .format = .epub, .total_pages = 100 });
    try ctrl.openBookById(1);
    _ = try ctrl.engine.jumpToPage(24, false, ctrl.settings); // 25% progress

    // LTR render
    ctrl.engine.setRtl(false);
    var d_ltr = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var c_ltr = os.Canvas{
        .pixels = fb_ltr,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &d_ltr,
    };
    const s_ltr = renderReading(&ctrl, &c_ltr, .light);
    try std.testing.expectEqual(@as(u32, 0), s_ltr.oob_draws);

    // RTL render
    ctrl.engine.setRtl(true);
    var d_rtl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var c_rtl = os.Canvas{
        .pixels = fb_rtl,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &d_rtl,
    };
    const s_rtl = renderReading(&ctrl, &c_rtl, .light);
    try std.testing.expectEqual(@as(u32, 0), s_rtl.oob_draws);

    // Footer bar at y = 1448 - 42 + 4 = 1410:
    // At 25% progress, LTR fills left side (x = m.left + 20) black while right side (x = m.left + cw - 20) stays light.
    // In RTL, the exact mirror occurs!
    const m = ctrl.settings.margins.clamped();
    const cw = m.contentWidth(os.DISPLAY_WIDTH);
    const bar_y: u16 = os.DISPLAY_HEIGHT - 42 + 4;
    const left_probe_x: u16 = m.left + 20;
    const right_probe_x: u16 = m.left + cw - 20;

    try std.testing.expectEqual(os.BLACK, c_ltr.getPixel(left_probe_x, bar_y));
    try std.testing.expect(c_ltr.getPixel(right_probe_x, bar_y) != os.BLACK);

    try std.testing.expectEqual(os.BLACK, c_rtl.getPixel(right_probe_x, bar_y));
    try std.testing.expect(c_rtl.getPixel(left_probe_x, bar_y) != os.BLACK);
    try std.testing.expect(std.hash.Crc32.hash(fb_ltr) != std.hash.Crc32.hash(fb_rtl));
}

test "render Light and Dark mode inversion and viewport-cropped canvas safety" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb_light = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_light);
    const fb_dark = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_dark);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Night Read", .format = .epub, .total_pages = 40 });
    try ctrl.openBookById(1);
    ctrl.translate.enabled = true;
    ctrl.translate.status = .fallback_no_npu;
    _ = ctrl.translate.requestPage(1, 0);

    // Cropped viewport simulating status bar (40px) + mini-player bar (64px) active.
    const vp = os.Rect.init(0, os.STATUS_BAR_HEIGHT, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT - os.STATUS_BAR_HEIGHT - os.MINI_PLAYER_HEIGHT);

    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb_light,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dl,
    };
    const st_l = renderReading(&ctrl, &cl, .light);
    try std.testing.expectEqual(@as(u32, 0), st_l.oob_draws);

    var dd = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cd = os.Canvas{
        .pixels = fb_dark,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dd,
    };
    const st_d = renderReading(&ctrl, &cd, .dark);
    try std.testing.expectEqual(@as(u32, 0), st_d.oob_draws);

    // Background corner pixel flips cleanly from WHITE (15) to BLACK (0).
    try std.testing.expectEqual(os.WHITE, cl.getPixel(4, 4));
    try std.testing.expectEqual(os.BLACK, cd.getPixel(4, 4));
    try std.testing.expect(std.hash.Crc32.hash(fb_light) != std.hash.Crc32.hash(fb_dark));
}
