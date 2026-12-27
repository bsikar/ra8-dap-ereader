//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic `ui_gfx.RenderCtx` editorial renderer for all E-Reader
//! views (Kindle Oasis / Boox aesthetic): real 4-bit AA Liberation Serif 26px prose,
//! single-source-of-truth `layout.zig` geometry, elevated hardcover book cards with
//! Bayer tonal gradients, floating 6-icon HUD, zoom minimap, manga translate overlay,
//! and semantic Light / Dark E-Paper themes. Zero `anytype`, zero raw `u4`, zero heap.

const std = @import("std");
const os = @import("fw_os");
const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const epub_mod = @import("epub_adapter.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");
const layout_mod = @import("layout.zig");
const sheets_mod = @import("render_sheets.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;
pub const RenderCtx = ui_gfx.RenderCtx;
pub const Rect = ui_gfx.Rect;

pub const ThemeMode = enum(u8) {
    light = 0,
    dark = 1,
};

pub const Palette = ui_gfx.Theme;

pub fn themeForMode(mode: ThemeMode) *const ui_gfx.Theme {
    return switch (mode) {
        .light => &ui_gfx.Theme.epaper_light,
        .dark => &ui_gfx.Theme.epaper_dark,
    };
}

pub const RenderStats = struct {
    draw_ops: u32 = 0,
    oob_draws: u32 = 0,
    theme: ThemeMode = .light,
};

pub fn finishStats(ctx: RenderCtx, draw_ops: u32) RenderStats {
    return .{
        .draw_ops = draw_ops,
        .oob_draws = ctx.surf.oob_writes,
        .theme = if (ctx.theme.is_dark) .dark else .light,
    };
}

/// Concrete `ui_gfx.RenderCtx` dispatcher across all 7 E-Reader screens.
pub fn renderScreenCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    return switch (ctrl.screen) {
        .library => renderLibraryCtx(ctrl, ctx, ""),
        .reading => renderReadingCtx(ctrl, ctx),
        .toc => sheets_mod.renderTocDrawerCtx(ctrl, ctx),
        .annotations => sheets_mod.renderAnnotationsDrawerCtx(ctrl, ctx),
        .sync => sheets_mod.renderSyncModalCtx(ctrl, ctx),
        .settings => sheets_mod.renderSettingsSheetCtx(ctrl, ctx),
        .kosync_conflict => sheets_mod.renderKosyncConflictModalCtx(ctrl, ctx),
    };
}

/// Backwards-compatible `fw_os.Canvas` adapter entrypoints.
pub fn renderScreen(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = renderScreenCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderLibrary(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode, search_query: []const u8) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = renderLibraryCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) }, search_query);
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderReading(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = renderReadingCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderTocDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = sheets_mod.renderTocDrawerCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderAnnotationsDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = sheets_mod.renderAnnotationsDrawerCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderSettingsSheet(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = sheets_mod.renderSettingsSheetCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderSyncModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = sheets_mod.renderSyncModalCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn renderKosyncConflictModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
    const st = sheets_mod.renderKosyncConflictModalCtx(ctrl, .{ .surf = &surf, .theme = themeForMode(mode) });
    surf.commitToFwOsCanvas(canvas);
    return st;
}

pub fn drawIconPill(
    ctx: RenderCtx,
    rect: Rect,
    icon: ui_gfx.IconKind,
    text: []const u8,
    filled: bool,
    font_id: ui_gfx.FontId,
) void {
    const cl = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (cl.w < 16 or cl.h < 16) return;
    const bg = if (filled) ctx.theme.accent else ctx.theme.bg;
    const fg = if (filled) ctx.theme.accent_fg else ctx.theme.border_strong;
    const rad = @min(ctx.theme.radius_pill, cl.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, cl, rad, bg);
    if (!filled) {
        ui_gfx.strokeRoundedRect(ctx.surf, cl, rad, 2, ctx.theme.border_strong);
    }

    const icon_sz: u16 = @min(@max(cl.h -| 18, 16), 24);
    const tw = ui_gfx.measureText(font_id, text);
    const gap: u16 = 6;
    if (cl.w >= icon_sz +| tw +| gap +| 14) {
        const total_w = icon_sz +| gap +| tw;
        const sx = cl.x +| (cl.w -| total_w) / 2;
        const iy = cl.y +| (cl.h -| icon_sz) / 2;
        ui_gfx.drawIcon(ctx.surf, icon, sx, iy, icon_sz, fg, bg);
        const tx = sx +| icon_sz +| gap;
        ui_gfx.drawTextAligned(ctx.surf, font_id, Rect.init(tx, cl.y, cl.right() -| tx -| 4, cl.h), text, .left, fg, bg);
    } else {
        ui_gfx.drawTextAligned(ctx.surf, font_id, cl.insetXY(6, 0), text, .center, fg, bg);
    }
}

pub fn renderLibraryCtx(ctrl: *const ReaderController, ctx: RenderCtx, search_query: []const u8) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 64 or h < 120) return finishStats(ctx, ops);

    const lo = layout_mod.LibraryLayout.compute(w, h);

    // Header + search bar row.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    ops += 2;

    if (!lo.search_box.isEmpty()) {
        if (search_query.len > 0) {
            const rad = @min(ctx.theme.radius_card, lo.search_box.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, lo.search_box, rad, ctx.theme.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, lo.search_box, rad, 2, ctx.theme.border_strong);

            const lx: i32 = @as(i32, lo.search_box.x) + 22;
            const ly: i32 = @as(i32, lo.search_box.y) + 19;
            ui_gfx.strokeCircleAA(ctx.surf, lx, ly, 7, 2, ctx.theme.muted, ctx.theme.bg);
            ui_gfx.drawLineAA(ctx.surf, lx + 5, ly + 5, lx + 10, ly + 10, 2, ctx.theme.muted, ctx.theme.bg);

            const tx = lo.search_box.x +| 40;
            if (lo.search_box.right() > tx + 8) {
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.body),
                    Rect.init(tx, lo.search_box.y +| 4, lo.search_box.right() -| tx -| 10, lo.search_box.h -| 8),
                    search_query,
                    .left,
                    ctx.theme.ink,
                    ctx.theme.bg,
                );
            }
            ops += 4;
        } else {
            ui_gfx.drawIcon(ctx.surf, .book, lo.search_box.x +| 4, lo.search_box.y +| 8, 26, ctx.theme.ink, ctx.theme.surface);
            const tx = lo.search_box.x +| 40;
            if (lo.search_box.right() > tx + 8) {
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.body),
                    Rect.init(tx, lo.search_box.y +| 4, lo.search_box.right() -| tx -| 10, lo.search_box.h -| 8),
                    "Library",
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
            }
            ops += 2;
        }
    }

    const view_label = if (ctrl.shelf.view_mode == .grid) "Grid" else "List";
    ui_gfx.drawPill(ctx.surf, lo.view_pill, ctx.font(.body), view_label, true, ctx.theme.accent, ctx.theme.accent_fg);
    ui_gfx.drawPill(ctx.surf, lo.sort_pill, ctx.font(.caption), sortLabel(ctrl.shelf.sort_key), false, ctx.theme.border_strong, ctx.theme.bg);
    ops += 2;

    // Collection tabs strip.
    ctx.surf.fillRect(lo.tabs_bar, ctx.theme.bg);
    ctx.surf.hline(0, lo.tabs_bar.bottom() -| 1, w, ctx.theme.border);
    const all_active = ctrl.shelf.filter == .all;
    ui_gfx.drawPill(ctx.surf, lo.all_tab, ctx.font(.caption), "All", all_active, if (all_active) ctx.theme.accent else ctx.theme.border_strong, if (all_active) ctx.theme.accent_fg else ctx.theme.bg);
    ops += 3;

    var tab_x: u16 = lo.all_tab.right() +| 10;
    for (ctrl.shelf.collections) |col| {
        if (!col.active) continue;
        const tab_r = lo.collectionTabRect(tab_x, col.name_len) orelse break;
        const active = switch (ctrl.shelf.filter) {
            .collection => |cid| cid == col.id,
            else => false,
        };
        ui_gfx.drawPill(ctx.surf, tab_r, ctx.font(.caption), col.name(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        tab_x = tab_r.right() +| 10;
        ops += 1;
    }

    // Book shelf cards (grid or list).
    var indices: [library_mod.MAX_BOOKS]usize = undefined;
    const total_visible = ctrl.shelf.queryShelf(search_query, &indices);
    const metrics = lo.shelfMetrics(&ctrl.shelf);
    const per_page: usize = @max(metrics.items_per_page, 1);
    const start = std.math.mul(usize, ctrl.shelf.page_index, per_page) catch total_visible;

    if (total_visible == 0) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(32, lo.content.y +| 48, w -| 64, 36),
            "No books found",
            .center,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 1;
    } else if (ctrl.shelf.view_mode == .grid) {
        ops += renderLibraryGrid(ctx, lo, ctrl, indices[0..total_visible], start, metrics);
    } else {
        ops += renderLibraryList(ctx, lo, ctrl, indices[0..total_visible], start, metrics);
    }

    if (ctrl.statusNotice().len > 0 and w > 64 and lo.footer.y > lo.content.y + 64) {
        const toast = Rect.init(24, lo.footer.y -| 56, w -| 48, 46);
        ui_gfx.drawCardElevated(ctx.surf, toast, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), toast.insetXY(16, 8), ctrl.statusNotice(), .center, ctx.theme.ink, ctx.theme.surface);
        ops += 2;
    }

    // Footer status strip.
    ctx.surf.hline(0, lo.footer.y, w, ctx.theme.border);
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
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, left_txt, .left, ctx.theme.muted, ctx.theme.bg);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, right_txt, .right, ctx.theme.muted, ctx.theme.bg);
    ops += 3;
    return finishStats(ctx, ops);
}

pub fn renderReadingCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    ctx.surf.clear(ctx.theme.bg);
    const ops = 1 + drawReadingContentsCtx(ctrl, ctx);
    return finishStats(ctx, ops);
}

pub fn drawReadingContentsCtx(ctrl: *const ReaderController, ctx: RenderCtx) u32 {
    var ops: u32 = 0;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return ops;

    const rtl = ctrl.engine.rtl_active;
    const lo = layout_mod.ReadingLayout.computeForSettings(w, h, ctrl.settings, rtl);

    // Calm editorial running header (shown only when status bar is enabled).
    if (ctrl.engine.book_open) {
        if (ctrl.settings.show_status_bar) {
            if (rtl and !lo.header_dir_pill.isEmpty()) {
                ui_gfx.drawPill(ctx.surf, lo.header_dir_pill, ctx.font(.caption), "RTL", false, ctx.theme.border_strong, ctx.theme.bg);
                ops += 1;
            }

            if (ctrl.shelf.findBook(ctrl.engine.book_id)) |book| {
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.caption),
                    lo.header_title,
                    book.title(),
                    if (rtl) .right else .left,
                    ctx.theme.muted,
                    ctx.theme.bg,
                );
                ops += 1;
            }
        }

        // Crisp vector bookmark ribbon when the active page is bookmarked.
        if (ctrl.annotations.isPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_page)) {
            ui_gfx.drawIcon(ctx.surf, .bookmark, lo.bookmark_icon.x, lo.bookmark_icon.y, lo.bookmark_icon.w, ctx.theme.accent, ctx.theme.bg);
            ops += 1;
        }
    }

    // Clean airy paper frame: real reflow prose or honest empty-page notice (zero fake bars/panels).
    if (!ctrl.engine.book_open) {
        ui_gfx.drawRule(ctx.surf, lo.page_rect.x, lo.page_rect.y, lo.page_rect.w, ctx.theme.border, false);
        ops += 1 + drawEmptyPageNotice(ctx, lo.page_rect, false, false, ctrl.statusNotice());
    } else if (ctrl.engine.mode == .paged_reflow) {
        ui_gfx.drawRule(ctx.surf, lo.page_rect.x, lo.page_rect.y, lo.page_rect.w, ctx.theme.border, false);
        ops += 1;
        if (ctrl.page_line_count > 0) {
            ops += drawReflowRealText(ctx, ctrl, lo.page_rect);
        } else {
            ops += drawEmptyPageNotice(ctx, lo.page_rect, true, false, ctrl.statusNotice());
        }
    } else {
        ctx.surf.strokeRect(lo.page_rect, 2, ctx.theme.border);
        ops += 1 + drawEmptyPageNotice(ctx, lo.page_rect, true, true, ctrl.statusNotice());
    }

    // Zoom minimap when zoomed in.
    if (ctrl.engine.zoom.isZoomed()) {
        ops += drawZoomMinimap(ctx, ctrl, lo.page_rect, rtl);
    }

    // Offline Ethos-U55 manga translation bubble overlay + peek popup.
    ops += drawTranslateOverlay(ctx, ctrl);

    // Footer progress strip (`Full`: bar + stats, `Compact`: slim page/pct, `Hidden`: full-bleed).
    const fstyle = ctrl.settings.effectiveFooterStyle();
    if (fstyle != .hidden and !lo.footer_left.isEmpty()) {
        if (!ctrl.engine.book_open) {
            if (fstyle == .full and !lo.footer_bar.isEmpty()) {
                ui_gfx.drawProgressBar(ctx.surf, lo.footer_bar, 0, ctx.theme.ink, ctx.theme.surface, ctx.theme.border, rtl);
                ops += 1;
            }
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, "--", .left, ctx.theme.muted, ctx.theme.bg);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, "--", .right, ctx.theme.muted, ctx.theme.bg);
            ops += 2;
        } else {
            if (fstyle == .full and !lo.footer_bar.isEmpty()) {
                ui_gfx.drawProgressBar(ctx.surf, lo.footer_bar, ctrl.engine.progressPermille(), ctx.theme.ink, ctx.theme.surface, ctx.theme.border, rtl);
                ops += 1;
            }
            var pg_buf: [48]u8 = undefined;
            var pct_buf: [16]u8 = undefined;
            const pg_txt = if (fstyle == .compact)
                std.fmt.bufPrint(&pg_buf, "p.{d}/{d}", .{ @as(u64, ctrl.engine.current_page) + 1, ctrl.engine.total_pages }) catch ""
            else if (ctrl.engine.total_chapters > 1)
                std.fmt.bufPrint(&pg_buf, "Ch. {d}/{d} \xC2\xB7 Page {d}/{d}", .{
                    @as(u32, ctrl.engine.current_chapter) + 1,
                    ctrl.engine.total_chapters,
                    @as(u64, ctrl.engine.current_page) + 1,
                    ctrl.engine.total_pages,
                }) catch ""
            else
                std.fmt.bufPrint(&pg_buf, "Page {d} of {d}", .{
                    @as(u64, ctrl.engine.current_page) + 1,
                    ctrl.engine.total_pages,
                }) catch "";
            const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{
                ctrl.engine.progressPermille() / 10,
            }) catch "";

            if (rtl) {
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, pct_txt, .left, ctx.theme.muted, ctx.theme.bg);
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, pg_txt, .right, ctx.theme.muted, ctx.theme.bg);
            } else {
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, pg_txt, .left, ctx.theme.muted, ctx.theme.bg);
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, pct_txt, .right, ctx.theme.muted, ctx.theme.bg);
            }
            if (fstyle == .full and !lo.footer_center.isEmpty() and ctrl.chapterHeading().len > 0) {
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_center, ctrl.chapterHeading(), .center, ctx.theme.muted, ctx.theme.bg);
            }
            ops += 3;
        }
    }

    // Floating top Reading HUD toolbar (exact 6 slots from layout.zig).
    if (ctrl.engine.hud_visible) {
        ctx.surf.fillRect(lo.hud_bar, ctx.theme.surface);
        ctx.surf.hline(0, lo.hud_bar.bottom() -| 1, w, ctx.theme.border_strong);
        if (!lo.hud_shadow.isEmpty()) {
            const sh0: u8 = if (ctx.theme.is_dark) 26 else 184;
            const sh1: u8 = if (ctx.theme.is_dark) 0 else 255;
            ui_gfx.drawGradientBand(ctx.surf, lo.hud_shadow, sh0, sh1, true);
        }
        const labels = [_][]const u8{ "Back", "TOC", "Notes", "Trans", "Sync", "Aa" };
        const icons = [_]ui_gfx.IconKind{ .back, .toc, .bookmark, .display, .wifi, .sliders };
        const hud_font = if (lo.hud_slots[0].w >= 130) ctx.font(.body) else ctx.font(.caption);
        for (labels, icons, 0..) |lbl, icon, zi| {
            const filled = (zi == 5) or (zi == 3 and ctrl.translate.enabled);
            drawIconPill(ctx, lo.hudPillRect(zi), icon, lbl, filled, hud_font);
        }
        ops += 9;
    }
    return ops;
}

pub fn drawProseRun(
    surf: *ui_gfx.Surface,
    font: ui_gfx.FontId,
    x: i32,
    y: i32,
    text: []const u8,
    fg: ui_gfx.Color,
    bg: ui_gfx.Color,
    is_mono: bool,
    is_bold: bool,
) void {
    if (is_mono) {
        const cell: i32 = @as(i32, epub_mod.monoCellWidth(font)) + @intFromBool(is_bold);
        var pen_x = x;
        var i: usize = 0;
        while (i < text.len) {
            const seq = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            const ch = text[i .. i + seq];
            const gw: i32 = ui_gfx.measureText(font, ch);
            const dx = pen_x + @divTrunc(@max(cell - gw, 0), 2);
            ui_gfx.drawText(surf, font, dx, y, ch, fg, bg);
            if (is_bold) ui_gfx.drawText(surf, font, dx + 1, y, ch, fg, bg);
            pen_x += cell;
            i += seq;
        }
        return;
    }
    ui_gfx.drawText(surf, font, x, y, text, fg, bg);
    if (is_bold) ui_gfx.drawText(surf, font, x + 1, y, text, fg, bg);
}

pub fn drawJustifiedLine(
    surf: *ui_gfx.Surface,
    font: ui_gfx.FontId,
    x: u16,
    y: u16,
    avail_w: u16,
    text: []const u8,
    fg: ui_gfx.Color,
    bg: ui_gfx.Color,
    flip_rem: bool,
    is_mono: bool,
    is_bold: bool,
) void {
    const nat_w = epub_mod.measureProseText(font, text, is_mono, is_bold);
    if (nat_w >= avail_w or @as(u32, nat_w) < (@as(u32, avail_w) * 72) / 100) {
        drawProseRun(surf, font, x, y, text, fg, bg, is_mono, is_bold);
        return;
    }
    var sp_count: usize = 0;
    for (text) |b| {
        if (b == ' ') sp_count += 1;
    }
    const slack: usize = avail_w - nat_w;
    if (sp_count < 2 or slack > sp_count * 12) {
        drawProseRun(surf, font, x, y, text, fg, bg, is_mono, is_bold);
        return;
    }
    const space_w: i32 = epub_mod.measureProseText(font, " ", is_mono, false);
    const base_extra: i32 = @intCast(slack / sp_count);
    const rem: usize = slack % sp_count;

    var pen_x: i32 = x;
    var gap_idx: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const w_start = i;
        while (i < text.len and text[i] != ' ') : (i += 1) {}
        if (i > w_start) {
            const word = text[w_start..i];
            drawProseRun(surf, font, pen_x, y, word, fg, bg, is_mono, is_bold);
            pen_x += epub_mod.measureProseText(font, word, is_mono, is_bold);
        }
        if (i < text.len and text[i] == ' ') {
            const extra_one: i32 = if (flip_rem)
                (if (gap_idx >= sp_count - rem) @as(i32, 1) else 0)
            else
                (if (gap_idx < rem) @as(i32, 1) else 0);
            pen_x += space_w + base_extra + extra_one;
            gap_idx += 1;
            i += 1;
        }
    }
}

fn drawReflowRealText(ctx: RenderCtx, ctrl: *const ReaderController, page: Rect) u32 {
    var ops: u32 = 0;
    if (page.w < 64 or page.h < 80) return ops;

    const body_font = epub_mod.bodyFontForSettings(ctrl.settings.font_family, ctrl.settings.font_size_pt, ctrl.settings.font_bold);
    const head_font = ctx.font(.book_heading);
    const pm = epub_mod.proseMetricsEx(page.w, body_font, ctrl.settings.font_size_pt, ctrl.settings.line_spacing_pct, ctrl.settings.para_spacing_px);
    const is_mono = ctrl.settings.font_family == .monospace;
    const is_bold = ctrl.settings.font_bold;
    const is_justified = ctrl.settings.isJustified();
    const text_x: u16 = page.x +| pm.pad_x;
    const text_w: u16 = pm.text_w;
    var y: u16 = page.y +| 32;
    const y_limit: u32 = @as(u32, page.y) + page.h -| 16;

    // Editorial chapter heading (4-bit AA Liberation Sans 34 Bold) + ornamental rule + AA fleuron dot.
    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_font = if (text_w >= 360) head_font else ctx.font(.body);
        const h_lh = ui_gfx.lineHeight(h_font);
        const h_lines = ui_gfx.drawTextWrapped(
            ctx.surf,
            h_font,
            Rect.init(text_x, y, text_w, @min(@as(u16, @intCast(y_limit - y)), h_lh * 2 + 8)),
            ctrl.chapterHeading(),
            .left,
            ctx.theme.ink,
            ctx.theme.bg,
            4,
        );
        y +|= @max(h_lines, 1) *| (h_lh +| 4) +| 10;
        ops += 1;

        const orn_w: u16 = @min(text_w, 240);
        const mid_x: u16 = text_x +| orn_w / 2;
        if (orn_w >= 60 and @as(u32, y) + 12 < y_limit) {
            ui_gfx.drawRule(ctx.surf, text_x, y + 3, (orn_w / 2) -| 12, ctx.theme.border_strong, false);
            ui_gfx.drawRule(ctx.surf, mid_x +| 12, y + 3, (orn_w / 2) -| 12, ctx.theme.border_strong, false);
            ui_gfx.fillCircleAA(ctx.surf, @intCast(mid_x), @intCast(y + 3), 3, ctx.theme.accent, ctx.theme.bg);
            ops += 3;
        }
        y +|= 26;
    }

    // Real 4-bit AA book prose with live font, bold contrast, monospace, justification, and paragraph gap.
    var drawn_idx: usize = 0;
    for (ctrl.page_lines[0..ctrl.page_line_count], 0..) |*ln, li| {
        const txt = ln.text();
        if (txt.len == 0) continue;
        // Skip duplicate chapter subtitle at line 0 when already displayed in chapterHeading.
        if (li == 0 and ln.is_paragraph_end and ctrl.chapterHeading().len > 0 and std.mem.endsWith(u8, ctrl.chapterHeading(), txt)) {
            continue;
        }

        const f_eff = if (ln.is_heading) head_font else body_font;
        const lh_eff = ui_gfx.lineHeight(f_eff);
        const gap_eff: u16 = if (ln.is_heading) 4 else pm.line_gap;
        const step_eff: u16 = lh_eff +| gap_eff;
        if (@as(u32, y) + lh_eff > y_limit) break;

        const line_indent: u16 = if (ln.is_indented and !ln.is_heading) pm.indent_px else 0;
        const lx: u16 = text_x +| line_indent;
        const avail_w: u16 = @max(text_w -| line_indent, 16);
        const line_mono = is_mono and !ln.is_heading;
        const line_bold = is_bold and !ln.is_heading;

        if (epub_mod.measureProseText(f_eff, txt, line_mono, line_bold) <= avail_w) {
            if (is_justified and !ln.is_paragraph_end and !ln.is_heading) {
                drawJustifiedLine(ctx.surf, f_eff, lx, y, avail_w, txt, ctx.theme.ink, ctx.theme.bg, (drawn_idx & 1) == 1, line_mono, line_bold);
            } else {
                drawProseRun(ctx.surf, f_eff, lx, y, txt, ctx.theme.ink, ctx.theme.bg, line_mono, line_bold);
            }
            ops += 1;
            y +|= step_eff;
        } else {
            const avail_h: u16 = @intCast(@min(y_limit - y, std.math.maxInt(u16)));
            const drawn = ui_gfx.drawTextWrapped(
                ctx.surf,
                f_eff,
                Rect.init(lx, y, avail_w, avail_h),
                txt,
                .left,
                ctx.theme.ink,
                ctx.theme.bg,
                gap_eff,
            );
            if (drawn == 0) break;
            ops += 1;
            y +|= drawn *| step_eff;
        }
        drawn_idx += 1;
        if (ln.is_heading) y +|= 10;
        if (ln.is_paragraph_end) y +|= pm.para_gap;
    }
    return ops;
}

fn drawEmptyPageNotice(ctx: RenderCtx, page: Rect, book_open: bool, is_image_mode: bool, notice: []const u8) u32 {
    if (page.w < 48 or page.h < 48) return 0;
    const msg = if (notice.len > 0)
        notice
    else if (!book_open)
        "No book open"
    else if (is_image_mode)
        "Book file not loaded"
    else
        "No page content loaded";
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), page.insetXY(16, 16), msg, .center, ctx.theme.muted, ctx.theme.bg);
    return 1;
}

fn drawZoomMinimap(ctx: RenderCtx, ctrl: *const ReaderController, page: Rect, rtl: bool) u32 {
    const map_w: u16 = 132;
    const map_h: u16 = 168;
    if (page.w < map_w + 24 or page.h < map_h + 24) return 0;
    const mx: u16 = if (rtl) (page.x +| 14) else (page.right() -| (map_w +| 14));
    const my: u16 = page.bottom() -| (map_h +| 14);
    const box = Rect.init(mx, my, map_w, map_h);

    ui_gfx.drawCardElevated(ctx.surf, box, @min(ctx.theme.radius_card, 10), ctx.theme.bg, ctx.theme.border_strong, ctx.theme.card_elevation);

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

    const vp_r = Rect.init(box.x +| 6 +| vx_off, box.y +| 6 +| vy_off, vw, vh);
    ctx.surf.fillRect(vp_r, ctx.theme.surface);
    ctx.surf.strokeRect(vp_r, 2, ctx.theme.accent);

    var z_buf: [16]u8 = undefined;
    const z_txt = std.fmt.bufPrint(&z_buf, "{d}%", .{ctrl.engine.zoom.scale_pct}) catch "";
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(box.x +| 8, box.bottom() -| 26, map_w -| 16, 22), z_txt, .center, ctx.theme.ink, ctx.theme.bg);
    return 4;
}

fn drawTranslateOverlay(ctx: RenderCtx, ctrl: *const ReaderController) u32 {
    var ops: u32 = 0;
    if (!ctrl.translate.enabled) return ops;
    const w = ctx.surf.width();
    const h = ctx.surf.height();

    if (ctrl.translate.status == .ready) {
        for (ctrl.translate.bubbles[0..ctrl.translate.bubble_count]) |b| {
            const box = Rect.init(b.box.x, b.box.y, b.box.w, b.box.h).clamp(w, h);
            if (box.w < 24 or box.h < 24) continue;

            ui_gfx.drawCardElevated(ctx.surf, box, @min(ctx.theme.radius_card, 8), ctx.theme.bg, ctx.theme.border_strong, ctx.theme.card_elevation);
            _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.caption), Rect.init(box.x +| 8, box.y +| 6, box.w -| 16, box.h -| 28), b.translatedText(), .left, ctx.theme.ink, ctx.theme.bg, 2);
            ops += 2;

            if (ctrl.translate.show_confidence_badges and box.h >= 34) {
                const badge = b.badge();
                const filled = badge == .high;
                ui_gfx.drawPill(ctx.surf, Rect.init(box.x +| 6, box.bottom() -| 22, @min(box.w -| 12, 58), 18), ctx.font(.caption), badge.label(), filled, if (filled) ctx.theme.accent else ctx.theme.border_strong, if (filled) ctx.theme.accent_fg else ctx.theme.bg);
                ops += 1;
            }

            if (b.show_original) {
                const pop_w: u16 = @min(@max(box.w, 220), w -| 16);
                const pop_h: u16 = 60;
                const pop_x: u16 = @min(box.x, w -| pop_w);
                const pop_y: u16 = if (box.y >= pop_h + 8)
                    box.y - (pop_h + 6)
                else
                    @min(box.bottom() +| 6, h -| pop_h);
                const pop = Rect.init(pop_x, pop_y, pop_w, pop_h).clamp(w, h);
                if (pop.w >= 48 and pop.h >= 36) {
                    ui_gfx.drawCardElevated(ctx.surf, pop, @min(ctx.theme.radius_card, 8), ctx.theme.surface, ctx.theme.border_strong, ctx.theme.card_elevation);
                    var hdr_buf: [32]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "ORIG [{s}]", .{ctrl.translate.source_lang.isoCode()}) catch "ORIG";
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(pop.x +| 10, pop.y +| 4, pop.w -| 20, 18), hdr, .left, ctx.theme.muted, ctx.theme.surface);
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(pop.x +| 10, pop.y +| 24, pop.w -| 20, 30), b.sourceText(), .left, ctx.theme.ink, ctx.theme.surface);
                    ops += 3;
                }
            }
        }
        return ops;
    }

    if (w > 48 and h > 120) {
        const banner = Rect.init(24, 68, w -| 48, 46);
        ui_gfx.drawCardElevated(ctx.surf, banner, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, ctx.theme.card_elevation);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(banner.x +| 16, banner.y +| 8, banner.w -| 144, 30), ctrl.translate.statusMessage(), .left, ctx.theme.ink, ctx.theme.surface);
        ops += 2;
        if (ctrl.translate.status == .detecting_bubbles or ctrl.translate.status == .translating) {
            ui_gfx.drawProgressBar(ctx.surf, Rect.init(banner.right() -| 116, banner.y +| 17, 100, 12), @as(u16, ctrl.translate.progress_pct) * 10, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
            ops += 1;
        }
    }
    return ops;
}

fn renderLibraryGrid(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    const dark = ctx.theme.is_dark;
    const card_bg = if (dark) ctx.theme.surface else ctx.theme.bg;
    const spine_col = if (dark) ctx.theme.border else ctx.theme.border_strong;
    const prog_track = if (dark) ctx.theme.bg else ctx.theme.surface;
    const cols: usize = @max(metrics.columns, 1);
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const card = lo.gridCardRect(slot % cols, slot / cols, metrics);
        if (card.w < 48 or card.h < 64) continue;

        ui_gfx.drawCardElevated(ctx.surf, card, ctx.theme.radius_card, card_bg, ctx.theme.border, ctx.theme.card_elevation);
        ops += 1;

        // Sculpted clothbound hardcover jacket with Bayer linen gradient & spine crease.
        const cover_h: u16 = (card.h * 68) / 100;
        const cover = Rect.init(card.x +| 12, card.y +| 12, card.w -| 24, cover_h);
        if (cover.w >= 36 and cover.h >= 48) {
            ui_gfx.drawGradientBand(ctx.surf, cover, if (dark) 52 else 242, if (dark) 26 else 208, true);
            ctx.surf.strokeRect(cover, 2, ctx.theme.border_strong);

            const spine_w: u16 = @min(14, cover.w / 6);
            ctx.surf.fillRect(Rect.init(cover.x +| 2, cover.y +| 2, spine_w, cover.h -| 4), spine_col);
            if (cover.w > spine_w + 6) {
                ctx.surf.vline(cover.x +| spine_w +| 5, cover.y +| 4, cover.h -| 8, ctx.theme.border);
            }

            const cov_tx: u16 = cover.x +| spine_w +| 14;
            const cov_tw: u16 = cover.w -| (spine_w +| 24);
            ui_gfx.drawPill(ctx.surf, Rect.init(cov_tx, cover.y +| 12, @min(cov_tw, 78), 24), ctx.font(.caption), book.format.badge(), true, ctx.theme.accent, ctx.theme.accent_fg);
            if (book.progress_permille > 0 and cover.w >= 140) {
                ui_gfx.drawIcon(ctx.surf, .bookmark, cover.right() -| 30, cover.y +| 8, 22, ctx.theme.ink, ctx.theme.surface_alt);
            }

            if (cover.h >= 120 and cov_tw >= 64) {
                const title_box_h: u16 = cover.h -| 96;
                _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.book_body), Rect.init(cov_tx, cover.y +| 48, cov_tw, title_box_h), book.title(), .left, ctx.theme.ink, ctx.theme.surface_alt, 2);
                ui_gfx.drawRule(ctx.surf, cov_tx, cover.bottom() -| 44, @min(cov_tw, 112), ctx.theme.border_strong, true);
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(cov_tx, cover.bottom() -| 32, cov_tw, 24), book.author(), .left, ctx.theme.muted, ctx.theme.surface_alt);
            }
            ops += 6;
        }

        const meta_y: u16 = cover.bottom() +| 10;
        const meta_w: u16 = card.w -| 24;
        if (@as(u32, meta_y) + 54 <= card.bottom()) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(card.x +| 12, meta_y, meta_w, 28), book.title(), .left, ctx.theme.ink, card_bg);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.x +| 12, meta_y +| 30, meta_w, 20), book.author(), .left, ctx.theme.muted, card_bg);
            ops += 2;
        }
        if (card.h >= 120) {
            ui_gfx.drawProgressBar(ctx.surf, Rect.init(card.x +| 12, card.bottom() -| 22, card.w -| 78, 8), book.progress_permille, ctx.theme.accent, prog_track, ctx.theme.border, false);
            var pct_buf: [12]u8 = undefined;
            const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.right() -| 60, card.bottom() -| 28, 48, 20), pct_txt, .right, ctx.theme.ink, card_bg);
            ops += 2;
        }
    }
    return ops;
}

fn renderLibraryList(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    const dark = ctx.theme.is_dark;
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const row = lo.listRowRect(slot, metrics);
        if (row.w < 120 or row.h < 48) continue;

        ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 12), ctx.theme.surface, ctx.theme.border, 1);

        const thumb = Rect.init(row.x +| 12, row.y +| 10, 56, row.h -| 20);
        ui_gfx.drawGradientBand(ctx.surf, thumb, if (dark) 54 else 238, if (dark) 26 else 206, true);
        ctx.surf.strokeRect(thumb, 1, ctx.theme.border_strong);
        ctx.surf.fillRect(Rect.init(thumb.x +| 1, thumb.y +| 1, 7, thumb.h -| 2), if (dark) ctx.theme.border else ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(thumb.x +| 10, thumb.y, thumb.w -| 12, thumb.h), book.format.badge(), .center, ctx.theme.ink, ctx.theme.surface_alt);

        const text_w = row.w -| 286;
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(row.x +| 84, row.y +| 14, text_w, 32), book.title(), .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.x +| 84, row.y +| 52, text_w, 24), book.author(), .left, ctx.theme.muted, ctx.theme.surface);

        ui_gfx.drawProgressBar(ctx.surf, Rect.init(row.right() -| 184, row.y +| row.h / 2 -| 4, 102, 8), book.progress_permille, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
        var pct_buf: [12]u8 = undefined;
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.right() -| 76, row.y +| row.h / 2 -| 10, 44, 20), pct_txt, .right, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawChevron(ctx.surf, row.right() -| 24, row.y +| row.h / 2 -| 8, 16, .right, ctx.theme.muted, ctx.theme.surface);
        ops += 8;
    }
    return ops;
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

        var non_white: usize = 0;
        for (fb1) |byte| {
            if (byte != 0xFF) non_white += 1;
        }
        try std.testing.expect(non_white > 100);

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
    _ = try ctrl.engine.jumpToPage(24, false, ctrl.settings);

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

    try std.testing.expectEqual(os.WHITE, cl.getPixel(4, 4));
    try std.testing.expectEqual(os.BLACK, cd.getPixel(4, 4));
    try std.testing.expect(std.hash.Crc32.hash(fb_light) != std.hash.Crc32.hash(fb_dark));
}

test "Stage 5B rendering: gray4 epaper_light/dark across full and compact 480x800 viewports" {
    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "The Importance of Being Earnest", .author = "Oscar Wilde", .format = .epub, .total_pages = 120 });
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("Act I");
    ctrl.appendPageTextLine("Morning-room in Algernon's flat in Half-Moon Street.", true, false);
    try ctrl.engine.addTocEntry("Act I", 0, 0, 0);
    ctrl.engine.hud_visible = true;

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict };

    // 1. Gray4 E-Paper Light & Dark at 480x800.
    const g4_bytes = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(g4_bytes);
    for ([_]*const ui_gfx.Theme{ &ui_gfx.Theme.epaper_light, &ui_gfx.Theme.epaper_dark }) |th| {
        for (screens) |scr| {
            ctrl.screen = scr;
            var surf = ui_gfx.Surface.init(480, 800, g4_bytes, .gray4);
            const st = renderScreenCtx(&ctrl, .{ .surf = &surf, .theme = th });
            try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
            try std.testing.expect(st.draw_ops > 5);
        }
    }

    // 2. Compact 480x800 gray4 E-Paper dark theme.
    const cmp_bytes = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(cmp_bytes);
    for (screens) |scr| {
        ctrl.screen = scr;
        var surf = ui_gfx.Surface.init(480, 800, cmp_bytes, .gray4);
        const st = renderScreenCtx(&ctrl, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_dark });
        try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(st.draw_ops > 5);
        try std.testing.expect(surf.has_dirty);
    }
}

test "Stage 6 justified editorial typography, paragraph indent, and duplicate subtitle suppression" {
    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Alice's Adventures in Wonderland", .author = "Lewis Carroll", .format = .epub, .total_pages = 40 });
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("I: Down the Rabbit-Hole");
    ctrl.appendPageTextLineIndented("Down the Rabbit-Hole", true, false, false);
    ctrl.appendPageTextLineIndented("Alice was beginning to get very tired of sitting by her sister on the bank, and of having", false, false, false);
    ctrl.appendPageTextLineIndented("nothing to do.", true, false, false);
    ctrl.appendPageTextLineIndented("So she was considering in her own mind whether the pleasure of making a daisy-chain", false, false, true);

    const fb_len: usize = ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1448;
    const fb_just = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_just);
    const fb_rag = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_rag);

    ctrl.settings.justify_text = true;
    var s_just = ui_gfx.Surface.init(1072, 1448, fb_just, .gray4);
    const st_j = renderReadingCtx(&ctrl, .{ .surf = &s_just, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), st_j.oob_draws);
    try std.testing.expectEqual(@as(u32, 0), s_just.oob_writes);

    ctrl.settings.justify_text = false;
    var s_rag = ui_gfx.Surface.init(1072, 1448, fb_rag, .gray4);
    const st_r = renderReadingCtx(&ctrl, .{ .surf = &s_rag, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), st_r.oob_draws);
    try std.testing.expect(s_just.crc32() != s_rag.crc32());

    // Dark mode parity with zero OOB.
    ctrl.settings.justify_text = true;
    var s_dark = ui_gfx.Surface.init(1072, 1448, fb_just, .gray4);
    const st_d = renderReadingCtx(&ctrl, .{ .surf = &s_dark, .theme = &ui_gfx.Theme.epaper_dark });
    try std.testing.expectEqual(@as(u32, 0), st_d.oob_draws);
    try std.testing.expectEqual(@as(u32, 0), s_dark.oob_writes);
}

test "honest empty reading state and live settings preview font family switch" {
    const fb_len: usize = ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1448;
    const fb = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb);

    // 1. Reading view with !book_open renders honest empty state with zero OOB.
    var ctrl = ReaderController.init();
    ctrl.screen = .reading;
    var s_empty = ui_gfx.Surface.init(1072, 1448, fb, .gray4);
    const st_empty = renderScreenCtx(&ctrl, .{ .surf = &s_empty, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), st_empty.oob_draws);
    try std.testing.expectEqual(@as(u32, 0), s_empty.oob_writes);

    // 2. Settings preview card responds to font_family changes (.serif vs .sans_serif).
    ctrl.screen = .settings;
    ctrl.settings.font_family = .serif;
    var s_serif = ui_gfx.Surface.init(1072, 1448, fb, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_serif, .theme = &ui_gfx.Theme.epaper_light });
    const crc_serif = s_serif.crc32();

    ctrl.settings.font_family = .sans_serif;
    var s_sans = ui_gfx.Surface.init(1072, 1448, fb, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_sans, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(crc_serif != s_sans.crc32());
    try std.testing.expectEqual(@as(u32, 0), s_sans.oob_writes);

    // 3. Sync screen with stopped LAN drop / disconnected USB renders cleanly.
    ctrl.screen = .sync;
    var s_sync = ui_gfx.Surface.init(1072, 1448, fb, .gray4);
    const st_sync = renderScreenCtx(&ctrl, .{ .surf = &s_sync, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), st_sync.oob_draws);
    try std.testing.expectEqual(@as(u32, 0), s_sync.oob_writes);
}

test "epaper_dark contrast audit across Library, Reading, and all Sheets (no dark-on-dark or white overrides)" {
    const w: u16 = 480;
    const h: u16 = 800;
    const fb_len: usize = ui_gfx.Surface.bytesPerRow(w, .gray4) * h;
    const fb_dark = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_dark);
    const fb_light = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_light);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{
        .id = 1,
        .title = "The Importance of Being Earnest",
        .author = "Oscar Wilde",
        .path = "/BOOKS/EARNEST.EPUB",
        .format = .epub,
        .total_pages = 80,
    });
    _ = try ctrl.shelf.updateProgress(1, 20, 80, 1000);
    ctrl.setStatusNotice("No book loader attached");
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("Act I");
    ctrl.appendPageTextLine("Morning-room in Algernon's flat in Half-Moon Street.", true, false);
    try ctrl.engine.addTocEntry("Act I", 0, 0, 0);
    _ = try ctrl.annotations.addBookmark(1, 0, 20, "Opening", 1000);
    ctrl.engine.hud_visible = true;
    ctrl.sync.kosync.policy = .ask_user;
    _ = ctrl.sync.kosync.reconcile(
        sync_mod.ProgressSnapshot.make(1, "h1", 20, 250, 1000, "ereader"),
        sync_mod.ProgressSnapshot.make(1, "h1", 40, 500, 1050, "tablet"),
    );

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict };
    for (screens) |scr| {
        ctrl.screen = scr;
        if (scr == .library) ctrl.setStatusNotice("No book loader attached");
        var sd = ui_gfx.Surface.init(w, h, fb_dark, .gray4);
        const st_d = renderScreenCtx(&ctrl, .{ .surf = &sd, .theme = &ui_gfx.Theme.epaper_dark });
        try std.testing.expectEqual(@as(u32, 0), st_d.oob_draws);
        try std.testing.expectEqual(ThemeMode.dark, st_d.theme);

        var sl = ui_gfx.Surface.init(w, h, fb_light, .gray4);
        const st_l = renderScreenCtx(&ctrl, .{ .surf = &sl, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), st_l.oob_draws);
        try std.testing.expect(sd.crc32() != sl.crc32());

        // Count dark background pixels (gray4 <= 3) vs bright foreground ink pixels (gray4 >= 10).
        var dark_bg_px: usize = 0;
        var bright_ink_px: usize = 0;
        var y: u16 = 0;
        while (y < h) : (y += 1) {
            var x: u16 = 0;
            while (x < w) : (x += 1) {
                const g4 = sd.getPixel(x, y).toGray4();
                if (g4 <= 3) dark_bg_px += 1;
                if (g4 >= 10) bright_ink_px += 1;
            }
        }
        const total_px: usize = @as(usize, w) * @as(usize, h);
        // Dark theme must keep majority dark canvas (no hardcoded white fills overriding theme)
        // and render visible bright ink/borders (no dark-on-dark loss of contrast).
        try std.testing.expect(dark_bg_px * 2 > total_px);
        try std.testing.expect(bright_ink_px > 2000);
    }

    // Also verify Library List view in epaper_dark.
    ctrl.screen = .library;
    ctrl.shelf.setViewMode(.list);
    var sd_list = ui_gfx.Surface.init(w, h, fb_dark, .gray4);
    const st_list = renderScreenCtx(&ctrl, .{ .surf = &sd_list, .theme = &ui_gfx.Theme.epaper_dark });
    try std.testing.expectEqual(@as(u32, 0), st_list.oob_draws);
}

test "3-tab Reading Settings epaper_light/epaper_dark contrast, live preview, and reading chrome modes" {
    const w: u16 = 480;
    const h: u16 = 800;
    const fb_len: usize = ui_gfx.Surface.bytesPerRow(w, .gray4) * h;
    const fb_l = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_l);
    const fb_d = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_d);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Dune", .author = "Frank Herbert", .format = .epub, .total_pages = 50 });
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("Book I");
    ctrl.appendPageTextLineIndented("A beginning is the time for taking the most delicate care that the balances are correct.", false, false, false);
    ctrl.appendPageTextLineIndented("This every sister of the Bene Gesserit knows.", true, false, false);
    ctrl.screen = .settings;

    const tabs = [_]layout_mod.SettingsTab{ .typography, .layout, .display };
    var tab_crcs: [3]u32 = undefined;
    for (tabs, 0..) |tab, ti| {
        ctrl.settings_tab = tab;
        var sl = ui_gfx.Surface.init(w, h, fb_l, .gray4);
        const st_l = renderScreenCtx(&ctrl, .{ .surf = &sl, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), st_l.oob_draws);
        try std.testing.expectEqual(@as(u32, 0), sl.oob_writes);
        tab_crcs[ti] = sl.crc32();

        var sd = ui_gfx.Surface.init(w, h, fb_d, .gray4);
        const st_d = renderScreenCtx(&ctrl, .{ .surf = &sd, .theme = &ui_gfx.Theme.epaper_dark });
        try std.testing.expectEqual(@as(u32, 0), st_d.oob_draws);
        try std.testing.expectEqual(@as(u32, 0), sd.oob_writes);
        try std.testing.expect(sd.crc32() != sl.crc32());

        // Verify dark contrast (majority dark bg + crisp bright ink) and light contrast.
        var dark_bg: usize = 0;
        var bright_ink: usize = 0;
        var light_bg: usize = 0;
        var dark_ink: usize = 0;
        var y: u16 = 0;
        while (y < h) : (y += 1) {
            var x: u16 = 0;
            while (x < w) : (x += 1) {
                const gd = sd.getPixel(x, y).toGray4();
                if (gd <= 3) dark_bg += 1;
                if (gd >= 10) bright_ink += 1;
                const gl = sl.getPixel(x, y).toGray4();
                if (gl >= 12) light_bg += 1;
                if (gl <= 5) dark_ink += 1;
            }
        }
        const total_px: usize = @as(usize, w) * @as(usize, h);
        try std.testing.expect(dark_bg * 2 > total_px and bright_ink > 2000);
        try std.testing.expect(light_bg * 2 > total_px and dark_ink > 2000);
    }
    try std.testing.expect(tab_crcs[0] != tab_crcs[1] and tab_crcs[1] != tab_crcs[2] and tab_crcs[0] != tab_crcs[2]);

    // Verify Typography preview card responds to Bold Contrast and Text Alignment.
    ctrl.settings_tab = .typography;
    ctrl.settings.font_bold = false;
    var s0 = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s0, .theme = &ui_gfx.Theme.epaper_light });
    const crc_norm = s0.crc32();

    ctrl.settings.font_bold = true;
    var s1 = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s1, .theme = &ui_gfx.Theme.epaper_light });
    const crc_bold = s1.crc32();
    try std.testing.expect(crc_bold != crc_norm);

    ctrl.settings.setTextAlign(.left);
    var s2 = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s2, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(s2.crc32() != crc_bold);

    // Verify Reading footer styles (Full vs Compact vs Hidden) and Status Bar (Show vs Hide) render distinctly.
    ctrl.screen = .reading;
    ctrl.settings.show_status_bar = true;
    ctrl.settings.setFooterStyle(.full);
    var r_full = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &r_full, .theme = &ui_gfx.Theme.epaper_light });
    const crc_full = r_full.crc32();

    ctrl.settings.setFooterStyle(.compact);
    var r_cmp = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &r_cmp, .theme = &ui_gfx.Theme.epaper_light });
    const crc_cmp = r_cmp.crc32();

    ctrl.settings.setFooterStyle(.hidden);
    ctrl.settings.show_status_bar = false;
    var r_hid = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &r_hid, .theme = &ui_gfx.Theme.epaper_light });
    const crc_hid = r_hid.crc32();

    try std.testing.expect(crc_full != crc_cmp and crc_cmp != crc_hid and crc_full != crc_hid);
    try std.testing.expectEqual(@as(u32, 0), r_hid.oob_writes);
}
