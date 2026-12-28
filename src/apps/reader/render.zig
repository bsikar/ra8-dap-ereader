//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic `ui_gfx.RenderCtx` editorial renderer for all E-Reader
//! views (Kindle Oasis / Boox aesthetic): real 4-bit AA multi-size Liberation Serif prose,
//! single-source-of-truth `layout.zig` geometry, elevated hardcover book cards with
//! Bayer tonal gradients, folded dog-ear bookmark corner, floating 6-icon HUD, zoom
//! minimap, manga translate overlay, and semantic E-Paper theme tokens. Zero heap.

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
};

pub const Palette = ui_gfx.Theme;

pub fn themeForMode(_: ThemeMode) *const ui_gfx.Theme {
    return &ui_gfx.Theme.epaper_light;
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
        .theme = .light,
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

/// Standardized `< LABEL` back pill with centered chevron + text.
pub noinline fn drawBackPill(ctx: RenderCtx, rect: Rect, label: []const u8) void {
    if (@hasDecl(ui_gfx.chrome, "drawBackPill")) {
        ui_gfx.chrome.drawBackPill(ctx, rect, label);
    } else {
        drawIconPill(ctx, rect, .back, label, false, ctx.font(.caption));
    }
}

pub noinline fn drawIconPill(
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

pub noinline fn renderLibraryCtx(ctrl: *const ReaderController, ctx: RenderCtx, search_query: []const u8) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 64 or h < 120) return finishStats(ctx, ops);

    const lo = layout_mod.LibraryLayout.computeForShelf(w, h, ctrl.shelf.shouldShowFilterBar());

    // Header + < HOME pill + search/title row.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    drawBackPill(ctx, lo.home_pill, "Home");
    ops += 3;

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

    // Distinct icon-only Grid/List toggle button + `Sort: <Key> v` dropdown pill.
    drawViewModeButton(ctx, lo.view_pill, ctrl.shelf.view_mode);
    drawSortPillButton(ctx, lo.sort_pill, ctrl.shelf.sort_key);
    ops += 2;

    // Format & collection filter strip (hidden cleanly on 1-book shelves with no collections).
    if (!lo.tabs_bar.isEmpty()) {
        ctx.surf.fillRect(lo.tabs_bar, ctx.theme.bg);
        ctx.surf.hline(0, lo.tabs_bar.bottom() -| 1, w, ctx.theme.border);
        const all_active = ctrl.shelf.filter == .all;
        ui_gfx.drawPill(ctx.surf, lo.all_tab, ctx.font(.caption), "All", all_active, if (all_active) ctx.theme.accent else ctx.theme.border_strong, if (all_active) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 3;
        if (!lo.epub_tab.isEmpty()) {
            const ep_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .epub,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.epub_tab, ctx.font(.caption), "EPUB", ep_act, if (ep_act) ctx.theme.accent else ctx.theme.border_strong, if (ep_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.cbz_tab.isEmpty()) {
            const cbz_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .cbz,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.cbz_tab, ctx.font(.caption), "CBZ", cbz_act, if (cbz_act) ctx.theme.accent else ctx.theme.border_strong, if (cbz_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        var tab_x: u16 = (if (!lo.cbz_tab.isEmpty()) lo.cbz_tab.right() else lo.all_tab.right()) +| 10;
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
    }

    // Book shelf cards (grid or list).
    var indices: [library_mod.max_books]usize = undefined;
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
    var lw = ui_gfx.fmt.SliceWriter.init(&left_buf);
    lw.writeUint(total_visible);
    lw.writeSlice(if (total_visible == 1) " Book" else " Books");
    var rw = ui_gfx.fmt.SliceWriter.init(&right_buf);
    rw.writeSlice("Page ");
    rw.writeUint(ctrl.shelf.page_index +| 1);
    rw.writeSlice(" of ");
    rw.writeUint(total_pages);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, lw.written(), .left, ctx.theme.muted, ctx.theme.bg);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, rw.written(), .right, ctx.theme.muted, ctx.theme.bg);
    ops += 3;
    if (ctrl.book_sheet.visible) {
        ops += sheets_mod.drawBookActionSheetCtx(ctrl, ctx);
    }
    return finishStats(ctx, ops);
}

pub fn renderReadingCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    ctx.surf.clear(ctx.theme.bg);
    const ops = 1 + drawReadingContentsCtx(ctrl, ctx);
    return finishStats(ctx, ops);
}

pub noinline fn drawReadingContentsCtx(ctrl: *const ReaderController, ctx: RenderCtx) u32 {
    var ops: u32 = 0;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return ops;

    const rtl = ctrl.engine.rtl_active;
    const lo = layout_mod.ReadingLayout.computeForSettings(w, h, ctrl.settings, rtl);

    // Calm editorial running header (shown only when status bar is enabled).
    if (ctrl.engine.book_open) {
        if (ctrl.settings.show_status_bar) {
            // In image/CBZ manga mode, align the RTL pill and book title flush with the
            // page_rect manga frame (e.g. x=48..1024) instead of inset by prose pad_x.
            const flush_frame = ctrl.engine.mode != .paged_reflow;
            const dir_pill_r = if (flush_frame and rtl and !lo.header_dir_pill.isEmpty())
                Rect.init(lo.page_rect.x, lo.header_dir_pill.y, lo.header_dir_pill.w, lo.header_dir_pill.h).clamp(w, h)
            else
                lo.header_dir_pill;
            const title_r = if (flush_frame and !lo.header_title.isEmpty()) blk: {
                const tx: u16 = if (rtl and !dir_pill_r.isEmpty()) dir_pill_r.right() +| 14 else lo.page_rect.x;
                const tw: u16 = lo.page_rect.right() -| tx;
                break :blk Rect.init(tx, lo.header_title.y, tw, lo.header_title.h).clamp(w, h);
            } else lo.header_title;

            if (rtl and !dir_pill_r.isEmpty()) {
                ui_gfx.drawPill(ctx.surf, dir_pill_r, ctx.font(.caption), "RTL", false, ctx.theme.border_strong, ctx.theme.bg);
                ops += 1;
            }

            if (ctrl.shelf.findBook(ctrl.engine.book_id)) |book| {
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.caption),
                    title_r,
                    book.title(),
                    if (rtl) .right else .left,
                    ctx.theme.muted,
                    ctx.theme.bg,
                );
                ops += 1;
            }
        }

        // True folded dog-ear corner aligned flush with header rule when bookmarked.
        if (ctrl.annotations.isPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_page)) {
            ops += drawDogEarCorner(ctx, w, h, lo.page_rect.y);
        }
    }

    // Clean airy paper frame: real reflow prose or honest empty-page notice with recovery CTA.
    const rule_x: u16 = if (!lo.footer_left.isEmpty()) lo.footer_left.x else if (!lo.header_title.isEmpty()) lo.header_title.x else lo.page_rect.x;
    const rule_w: u16 = if (!lo.footer_bar.isEmpty()) lo.footer_bar.w else lo.page_rect.w -| ((rule_x -| lo.page_rect.x) * 2);
    if (!ctrl.engine.book_open) {
        drawBackPill(ctx, lo.empty_back_pill, "Library");
        ui_gfx.chrome.drawEmptyState(
            ctx,
            lo.page_rect,
            .book,
            if (ctrl.statusNotice().len > 0) ctrl.statusNotice() else "No book open",
            "Choose a book from your library to begin reading",
            "Open Library",
            lo.empty_open_lib_pill,
        );
        ops += 2;
    } else if (ctrl.engine.mode == .paged_reflow) {
        ui_gfx.drawRule(ctx.surf, rule_x, lo.page_rect.y, rule_w, ctx.theme.border, false);
        ops += 1;
        if (ctrl.page_line_count > 0) {
            ops += drawReflowRealText(ctx, ctrl, lo.page_rect);
        } else {
            ops += drawEmptyPageNotice(ctx, lo.page_rect, true, false, ctrl.statusNotice());
        }
    } else {
        ctx.surf.strokeRect(lo.page_rect, 2, ctx.theme.border);
        const drew_image = if (ctrl.image_page) |hk| hk.draw(ctx.surf, lo.page_rect.insetXY(2, 2)) else false;
        ops += 1 + if (drew_image) 1 else drawEmptyPageNotice(ctx, lo.page_rect, true, true, ctrl.statusNotice());
    }

    // Zoom minimap when zoomed in.
    if (ctrl.engine.zoom.isZoomed()) {
        ops += drawZoomMinimap(ctx, ctrl, lo.page_rect, rtl);
    }

    // Offline Ethos-U55 manga translation bubble overlay + peek popup.
    ops += drawTranslateOverlay(ctx, ctrl);

    // Footer progress strip (`Full`: 4px bar + stats, `Compact`: slim page/pct, `Hidden`: full-bleed).
    const fstyle = ctrl.settings.effectiveFooterStyle();
    if (ctrl.engine.book_open and fstyle != .hidden and !lo.footer_left.isEmpty()) {
        if (fstyle == .full and !lo.footer_bar.isEmpty()) {
            ui_gfx.drawProgressBar(ctx.surf, lo.footer_bar, ctrl.engine.progressPermille(), ctx.theme.ink, ctx.theme.surface, ctx.theme.border, rtl);
            ops += 1;
        }
        var pg_buf: [48]u8 = undefined;
        var pct_buf: [16]u8 = undefined;
        const pct_val = ctrl.engine.progressPermille() / 10;
        const pg_txt = formatFooterLeft(ctrl, fstyle, pct_val, &pg_buf);
        const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, pct_val);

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

    // Floating top Reading HUD toolbar (exact 6 slots from layout.zig).
    if (ctrl.engine.hud_visible) {
        ctx.surf.fillRect(lo.hud_bar, ctx.theme.surface);
        ctx.surf.hline(0, lo.hud_bar.bottom() -| 1, w, ctx.theme.border_strong);
        if (!lo.hud_shadow.isEmpty()) {
            ui_gfx.drawGradientBand(ctx.surf, lo.hud_shadow, 184, 255, true);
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
    if (nat_w >= avail_w or @as(u32, nat_w) < (@as(u32, avail_w) * 76) / 100) {
        drawProseRun(surf, font, x, y, text, fg, bg, is_mono, is_bold);
        return;
    }
    var sp_count: usize = 0;
    for (text) |b| {
        if (b == ' ') sp_count += 1;
    }
    const space_w: i32 = @max(epub_mod.measureProseText(font, " ", is_mono, false), 1);
    const slack: usize = avail_w - nat_w;
    // Cap justified inter-word spacing to <= 2.2x normal space (extra <= 1.2x), avoiding rivers.
    if (sp_count < 2 or slack * 10 > sp_count * @as(usize, @intCast(space_w)) * 12) {
        drawProseRun(surf, font, x, y, text, fg, bg, is_mono, is_bold);
        return;
    }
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

fn headingFontForSettings(ctx: RenderCtx, family: @import("settings.zig").FontFamily) ui_gfx.FontId {
    return switch (family) {
        .serif, .dyslexic, .cjk_mincho => .serif_34,
        .sans_serif, .monospace => ctx.font(.book_heading),
    };
}

noinline fn drawReflowRealText(ctx: RenderCtx, ctrl: *const ReaderController, page: Rect) u32 {
    var ops: u32 = 0;
    if (page.w < 64 or page.h < 80) return ops;

    const body_font = epub_mod.bodyFontForSettings(ctrl.settings.font_family, ctrl.settings.font_size_pt, ctrl.settings.font_bold);
    const serif_head = (ctrl.settings.font_family == .serif or ctrl.settings.font_family == .dyslexic or ctrl.settings.font_family == .cjk_mincho);
    const head_font = headingFontForSettings(ctx, ctrl.settings.font_family);
    const pm = epub_mod.proseMetricsEx(page.w, body_font, ctrl.settings.font_size_pt, ctrl.settings.line_spacing_pct, ctrl.settings.para_spacing_px);
    const is_mono = ctrl.settings.font_family == .monospace;
    const is_bold = ctrl.settings.font_bold;
    const is_justified = ctrl.settings.isJustified();
    const text_x: u16 = page.x +| pm.pad_x;
    const text_w: u16 = pm.text_w;
    var y: u16 = page.y +| 32;
    const y_limit: u32 = @as(u32, page.y) + page.h -| 16;

    // Editorial chapter heading (Serif Bold for Serif prose, Sans Bold for Sans) + heading-matched rule.
    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_font = if (text_w >= 360) head_font else ctx.font(.body);
        const h_lh = ui_gfx.lineHeight(h_font);
        const h_box = Rect.init(text_x, y, text_w, @min(@as(u16, @intCast(y_limit - y)), h_lh * 2 + 8));
        const h_lines = ui_gfx.drawTextWrapped(ctx.surf, h_font, h_box, ctrl.chapterHeading(), .left, ctx.theme.ink, ctx.theme.bg, 4);
        if (serif_head) _ = ui_gfx.drawTextWrapped(ctx.surf, h_font, Rect.init(h_box.x +| 1, h_box.y, h_box.w -| 1, h_box.h), ctrl.chapterHeading(), .left, ctx.theme.ink, ctx.theme.bg, 4);
        y +|= @max(h_lines, 1) *| (h_lh +| 4) +| 10;
        ops += 1;

        const measured_h = ui_gfx.measureText(h_font, ctrl.chapterHeading());
        const orn_w: u16 = @min(text_w, @max(measured_h, 120));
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
        const line_bold = if (ln.is_heading) serif_head else is_bold;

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
    const z_txt = ui_gfx.fmt.fmtPercent(&z_buf, ctrl.engine.zoom.scale_pct);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(box.x +| 8, box.bottom() -| 26, map_w -| 16, 22), z_txt, .center, ctx.theme.ink, ctx.theme.bg);
    return 4;
}

noinline fn drawTranslateOverlay(ctx: RenderCtx, ctrl: *const ReaderController) u32 {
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
                    var hw = ui_gfx.fmt.SliceWriter.init(&hdr_buf);
                    hw.writeSlice("ORIG [");
                    hw.writeSlice(ctrl.translate.source_lang.isoCode());
                    hw.writeByte(']');
                    const hdr = hw.written();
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

noinline fn renderLibraryGrid(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    const card_bg = ctx.theme.bg;
    const spine_col = ctx.theme.border_strong;
    const prog_track = ctx.theme.surface;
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
        const cover = Rect.init(card.x +| 18, card.y +| 14, card.w -| 36, cover_h);
        if (cover.w >= 36 and cover.h >= 48) {
            ui_gfx.drawGradientBand(ctx.surf, cover, 242, 208, true);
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
                ui_gfx.drawRule(ctx.surf, cov_tx, cover.bottom() -| 44, cov_tw, ctx.theme.border_strong, true);
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(cov_tx, cover.bottom() -| 32, cov_tw, 24), book.author(), .left, ctx.theme.muted, ctx.theme.surface_alt);
            }
            ops += 6;
        }

        const meta_y: u16 = cover.bottom() +| 10;
        const meta_w: u16 = card.w -| 36;
        if (@as(u32, meta_y) + 54 <= card.bottom()) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(card.x +| 18, meta_y, meta_w, 28), book.title(), .left, ctx.theme.ink, card_bg);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.x +| 18, meta_y +| 30, meta_w, 20), book.author(), .left, ctx.theme.muted, card_bg);
            ops += 2;
        }
        if (card.h >= 120) {
            ui_gfx.drawProgressBar(ctx.surf, Rect.init(card.x +| 18, card.bottom() -| 22, card.w -| 90, 8), book.progress_permille, ctx.theme.accent, prog_track, ctx.theme.border, false);
            var pct_buf: [12]u8 = undefined;
            const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, book.progressPercent());
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.right() -| 66, card.bottom() -| 28, 48, 20), pct_txt, .right, ctx.theme.ink, card_bg);
            ops += 2;
        }
    }
    return ops;
}

noinline fn renderLibraryList(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const row = lo.listRowRect(slot, metrics);
        if (row.w < 120 or row.h < 48) continue;

        ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 12), ctx.theme.surface, ctx.theme.border, 1);

        const thumb = Rect.init(row.x +| 12, row.y +| 10, 56, row.h -| 20);
        ui_gfx.drawGradientBand(ctx.surf, thumb, 238, 206, true);
        ctx.surf.strokeRect(thumb, 1, ctx.theme.border_strong);
        ctx.surf.fillRect(Rect.init(thumb.x +| 1, thumb.y +| 1, 7, thumb.h -| 2), ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(thumb.x +| 10, thumb.y, thumb.w -| 12, thumb.h), book.format.badge(), .center, ctx.theme.ink, ctx.theme.surface_alt);

        const text_w = row.w -| 286;
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(row.x +| 84, row.y +| 14, text_w, 32), book.title(), .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.x +| 84, row.y +| 52, text_w, 24), book.author(), .left, ctx.theme.muted, ctx.theme.surface);

        ui_gfx.drawProgressBar(ctx.surf, Rect.init(row.right() -| 184, row.y +| row.h / 2 -| 4, 102, 8), book.progress_permille, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
        var pct_buf: [12]u8 = undefined;
        const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, book.progressPercent());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.right() -| 76, row.y +| row.h / 2 -| 10, 44, 20), pct_txt, .right, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawChevron(ctx.surf, row.right() -| 24, row.y +| row.h / 2 -| 8, 16, .right, ctx.theme.muted, ctx.theme.surface);
        ops += 8;
    }
    return ops;
}

/// True folded paper dog-ear corner aligned flush with header rule `rule_y` (zero dead outer box edges).
fn drawDogEarCorner(ctx: RenderCtx, w: u16, h: u16, rule_y: u16) u32 {
    const max_sz: u16 = @min(@as(u16, 56), @min(w / 8, h / 10));
    if (max_sz < 20) return 0;
    const sz: u16 = @min(@max(rule_y, @min(@as(u16, 32), max_sz)), max_sz);
    const x0: u16 = w -| sz;
    for (0..sz) |row_idx| {
        const row: u16 = @intCast(row_idx);
        if (row > 0) {
            ctx.surf.hline(x0, row, row, ctx.theme.bg);
            if (row >= 3) ctx.surf.hline(x0 +| (row - 3), row, 3, ctx.theme.surface);
        }
        const rem = sz -| row;
        if (rem > 0) {
            const shade: u8 = @intCast(84 + (@as(u32, row) * 44) / sz);
            ctx.surf.hline(x0 +| row, row, rem, ui_gfx.Color.fromGray8(shade));
        }
    }
    ui_gfx.drawLineAA(ctx.surf, x0, 0, @as(i32, w -| 1), @as(i32, sz -| 1), 2, ctx.theme.ink, ctx.theme.bg);
    return 2;
}

const dict_popup_mod = @import("dict_popup.zig");
pub const WordHit = dict_popup_mod.WordHit;
pub const hitTestProseWord = dict_popup_mod.hitTestProseWord;
pub const hitTestProseWordRect = dict_popup_mod.hitTestProseWordRect;

fn drawViewModeButton(ctx: RenderCtx, rect: Rect, mode: library_mod.ViewMode) void {
    if (rect.w < 24 or rect.h < 24) return;
    const rad = @min(ctx.theme.radius_card, rect.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, ctx.theme.border_strong);
    const cx = rect.x +| (rect.w / 2);
    const cy = rect.y +| (rect.h / 2);
    if (mode == .grid) {
        ctx.surf.fillRect(Rect.init(cx -| 8, cy -| 8, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx +| 2, cy -| 8, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 8, cy +| 2, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx +| 2, cy +| 2, 6, 6), ctx.theme.ink);
    } else {
        ctx.surf.fillRect(Rect.init(cx -| 9, cy -| 7, 18, 3), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 9, cy -| 1, 18, 3), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 9, cy +| 5, 18, 3), ctx.theme.ink);
    }
}

fn drawSortPillButton(ctx: RenderCtx, rect: Rect, key: library_mod.SortKey) void {
    if (rect.w < 32 or rect.h < 24) return;
    const rad = @min(ctx.theme.radius_pill, rect.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, ctx.theme.border_strong);
    var buf: [28]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&buf);
    sw.writeSlice("Sort: ");
    sw.writeSlice(sortLabel(key));
    const text_r = Rect.init(rect.x +| 12, rect.y +| 2, rect.w -| 34, rect.h -| 4);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), text_r, sw.written(), .left, ctx.theme.ink, ctx.theme.bg);
    ui_gfx.drawChevron(ctx.surf, rect.right() -| 22, rect.y +| (rect.h / 2) -| 6, 12, .down, ctx.theme.muted, ctx.theme.bg);
}

fn writeTwoDigits(w: *ui_gfx.fmt.SliceWriter, val: u64) void {
    w.writeByte(@intCast('0' + (val / 10) % 10));
    w.writeByte(@intCast('0' + val % 10));
}

fn formatFooterLeft(ctrl: *const ReaderController, fstyle: @import("settings.zig").FooterStyle, pct_val: u32, buf: []u8) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    switch (ctrl.settings.footer_info_mode) {
        .page_count => {
            if (fstyle == .compact) {
                w.writeSlice("p.");
                w.writeUint(@as(u64, ctrl.engine.current_page) + 1);
                w.writeByte('/');
                w.writeUint(ctrl.engine.total_pages);
            } else if (ctrl.engine.total_chapters > 1) {
                w.writeSlice("Ch. ");
                w.writeUint(@as(u32, ctrl.engine.current_chapter) + 1);
                w.writeByte('/');
                w.writeUint(ctrl.engine.total_chapters);
                w.writeSlice(" \xC2\xB7 p. ");
                w.writeUint(@as(u64, ctrl.engine.current_page) + 1);
                w.writeByte('/');
                w.writeUint(ctrl.engine.total_pages);
            } else {
                w.writeSlice("Page ");
                w.writeUint(@as(u64, ctrl.engine.current_page) + 1);
                w.writeSlice(" of ");
                w.writeUint(ctrl.engine.total_pages);
            }
        },
        .percent => {
            w.writeUint(pct_val);
            w.writeSlice("% read");
        },
        .time_left => if (ctrl.est_minutes_left) |mins| {
            if (mins == 0) {
                w.writeSlice("<1 min left");
            } else {
                w.writeByte('~');
                w.writeUint(mins);
                w.writeSlice(" min left");
            }
        } else {
            w.writeSlice("~-- min left");
        },
        .clock_battery => {
            writeTwoDigits(&w, (ctrl.now_ts / 3600) % 24);
            w.writeByte(':');
            writeTwoDigits(&w, (ctrl.now_ts / 60) % 60);
            if (ctrl.battery_pct) |bp| {
                w.writeSlice(" \xC2\xB7 ");
                w.writeUint(@min(bp, 100));
                w.writeByte('%');
            }
        },
    }
    return w.written();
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

    const rd_lo = layout_mod.ReadingLayout.compute(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, ctrl.settings.margins, false);
    const bar_y: u16 = rd_lo.footer_bar.y + rd_lo.footer_bar.h / 2;
    const left_probe_x: u16 = rd_lo.footer_bar.x + 20;
    const right_probe_x: u16 = rd_lo.footer_bar.right() - 20;

    try std.testing.expectEqual(os.BLACK, c_ltr.getPixel(left_probe_x, bar_y));
    try std.testing.expect(c_ltr.getPixel(right_probe_x, bar_y) != os.BLACK);

    try std.testing.expectEqual(os.BLACK, c_rtl.getPixel(right_probe_x, bar_y));
    try std.testing.expect(c_rtl.getPixel(left_probe_x, bar_y) != os.BLACK);
    try std.testing.expect(std.hash.Crc32.hash(fb_ltr) != std.hash.Crc32.hash(fb_rtl));
}

test "render Light mode viewport-cropped canvas safety and dog-ear bookmark corner" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb_plain = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_plain);
    const fb_bm = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_bm);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Daylight Read", .format = .epub, .total_pages = 40 });
    try ctrl.openBookById(1);
    ctrl.translate.enabled = true;
    ctrl.translate.status = .fallback_no_npu;
    _ = ctrl.translate.requestPage(1, 0);

    const vp = os.Rect.init(0, os.STATUS_BAR_HEIGHT, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT - os.STATUS_BAR_HEIGHT - os.MINI_PLAYER_HEIGHT);

    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb_plain,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dl,
    };
    const st_l = renderReading(&ctrl, &cl, .light);
    try std.testing.expectEqual(@as(u32, 0), st_l.oob_draws);
    try std.testing.expectEqual(os.WHITE, cl.getPixel(4, 4));

    // Bookmark current page -> folded dog-ear corner renders in top-right with distinct pixels.
    _ = try ctrl.toggleCurrentPageBookmark("Dog-Ear");
    var db = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cb = os.Canvas{
        .pixels = fb_bm,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &db,
    };
    const st_b = renderReading(&ctrl, &cb, .light);
    try std.testing.expectEqual(@as(u32, 0), st_b.oob_draws);
    try std.testing.expect(std.hash.Crc32.hash(fb_plain) != std.hash.Crc32.hash(fb_bm));
}

test "Stage 5B rendering: gray4 epaper_light across full and compact 480x800 viewports" {
    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "The Importance of Being Earnest", .author = "Oscar Wilde", .format = .epub, .total_pages = 120 });
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("Act I");
    ctrl.appendPageTextLine("Morning-room in Algernon's flat in Half-Moon Street.", true, false);
    try ctrl.engine.addTocEntry("Act I", 0, 0, 0);
    ctrl.engine.hud_visible = true;

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict };
    const g4_bytes = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(g4_bytes);
    for (screens) |scr| {
        ctrl.screen = scr;
        var surf = ui_gfx.Surface.init(480, 800, g4_bytes, .gray4);
        const st = renderScreenCtx(&ctrl, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(st.draw_ops > 5);
        try std.testing.expect(surf.has_dirty);
    }
}

test "Stage 6 justified editorial typography, paragraph indent, and hitTestProseWord" {
    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Alice's Adventures in Wonderland", .author = "Lewis Carroll", .format = .epub, .total_pages = 40 });
    try ctrl.openBookById(1);
    ctrl.setChapterHeading("I: Down the Rabbit-Hole");
    ctrl.appendPageTextLineIndented("Down the Rabbit-Hole", true, false, false);
    ctrl.appendPageTextLineIndented("Alice was beginning to get very tired of sitting by her sister on the bank, and of having", false, false, false);
    ctrl.appendPageTextLineIndented("\xE2\x80\x9CSolitude,\xE2\x80\x9D she whispered\xE2\x80\x94nothing to do.", true, false, false);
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

    // Hit-test prose word on line 1 ("Alice") and line 2 (smart-quoted "Solitude").
    var word_buf: [48]u8 = undefined;
    const w0 = hitTestProseWord(&ctrl, 96, 175, &word_buf);
    try std.testing.expect(w0 != null);
    try std.testing.expectEqualStrings("Alice", w0.?);
    const w1 = hitTestProseWord(&ctrl, 96, 212, &word_buf);
    try std.testing.expect(w1 != null);
    try std.testing.expectEqualStrings("Solitude", w1.?);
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

test "3-tab Reading Settings light contrast, footer tap cycle modes, Book Action Sheet, and Dict Action Bar" {
    const w: u16 = 480;
    const h: u16 = 800;
    const fb_len: usize = ui_gfx.Surface.bytesPerRow(w, .gray4) * h;
    const fb_l = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_l);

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

        var light_bg: usize = 0;
        var dark_ink: usize = 0;
        for (0..h) |y_idx| {
            const y: u16 = @intCast(y_idx);
            for (0..w) |x_idx| {
                const x: u16 = @intCast(x_idx);
                const gl = sl.getPixel(x, y).toGray4();
                if (gl >= 12) light_bg += 1;
                if (gl <= 5) dark_ink += 1;
            }
        }
        const total_px: usize = @as(usize, w) * @as(usize, h);
        try std.testing.expect(light_bg * 2 > total_px and dark_ink > 2000);
    }
    try std.testing.expect(tab_crcs[0] != tab_crcs[1] and tab_crcs[1] != tab_crcs[2] and tab_crcs[0] != tab_crcs[2]);

    // Verify all 4 footer info modes render distinctly in Reading view.
    ctrl.screen = .reading;
    ctrl.est_minutes_left = 18;
    ctrl.battery_pct = 82;
    ctrl.now_ts = 14 * 3600 + 35 * 60;
    var f_crcs: [4]u32 = undefined;
    for (0..4) |mi| {
        var sf = ui_gfx.Surface.init(w, h, fb_l, .gray4);
        const stf = renderScreenCtx(&ctrl, .{ .surf = &sf, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), stf.oob_draws);
        f_crcs[mi] = sf.crc32();
        _ = ctrl.settings.cycleFooterInfoMode();
    }
    try std.testing.expect(f_crcs[0] != f_crcs[1] and f_crcs[1] != f_crcs[2] and f_crcs[2] != f_crcs[3]);

    // Verify Book Action Sheet + Info view and Dict Action Bar render with 0 OOB.
    ctrl.screen = .library;
    try std.testing.expect(ctrl.openBookActionSheet(1));
    var s_bas = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    const st_bas = renderScreenCtx(&ctrl, .{ .surf = &s_bas, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), st_bas.oob_draws);
    const crc_bas = s_bas.crc32();
    ctrl.book_sheet.showing_info = true;
    var s_info = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_info, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(crc_bas != s_info.crc32());
    try std.testing.expectEqual(@as(u32, 0), s_info.oob_writes);
    const d_ops = sheets_mod.drawDictActionBarCtx(Rect.init(32, 180, 400, 180), .{ .surf = &s_info, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(d_ops >= 4);
    try std.testing.expectEqual(@as(u32, 0), s_info.oob_writes);
}
