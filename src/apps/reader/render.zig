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
const render_library_mod = @import("render_library.zig");
const hl_render = @import("highlight_render.zig");
const annotations_mod = @import("annotations.zig");
const translate_ui_mod = @import("translate_ui.zig");
const stats_mod = @import("stats.zig");

pub const renderLibraryCtx = render_library_mod.renderLibraryCtx;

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
        .theme = if (ctx.theme.isDark()) .dark else .light,
    };
}

/// Concrete `ui_gfx.RenderCtx` dispatcher across all E-Reader screens (plus active VirtualKeyboard).
pub fn renderScreenCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var st = switch (ctrl.screen) {
        .library => renderLibraryCtx(ctrl, ctx, ctrl.searchQuery()),
        .reading => renderReadingCtx(ctrl, ctx),
        .toc => sheets_mod.renderTocDrawerCtx(ctrl, ctx),
        .annotations => sheets_mod.renderAnnotationsDrawerCtx(ctrl, ctx),
        .sync => sheets_mod.renderSyncModalCtx(ctrl, ctx),
        .settings => sheets_mod.renderSettingsSheetCtx(ctrl, ctx),
        .kosync_conflict => sheets_mod.renderKosyncConflictModalCtx(ctrl, ctx),
        .search => sheets_mod.renderInBookSearchCtx(ctrl, ctx),
        .study_stats => blk_st: {
            ctx.surf.clear(ctx.theme.bg);
            var dummy = stats_mod.ReadingStats.init();
            const sp = ctrl.stats_ptr orelse &dummy;
            const ops_s = ctrl.study_ui.render(sp, ctrl.chapter_est_minutes_left, ctrl.est_minutes_left, ctrl.now_ts, ctx);
            break :blk_st finishStats(ctx, ops_s + 1);
        },
        .vocab_review => blk_vr: {
            ctx.surf.clear(ctx.theme.bg);
            var empty_vs = @import("vocab_builder.zig").VocabStore.init();
            const vp = ctrl.vocab_store_ptr orelse &empty_vs;
            const ops_v = ctrl.vocab_ui.render(vp, ctx);
            break :blk_vr finishStats(ctx, ops_v + 1);
        },
        .translate_langs => blk_tl: {
            ctx.surf.clear(ctx.theme.bg);
            const ops_t = translate_ui_mod.renderLangPickerModal(&ctrl.translate, ctx);
            break :blk_tl finishStats(ctx, ops_t + 1);
        },
    };
    if (ctrl.isKeyboardOpen()) {
        const kb_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(ctx.surf.width(), ctx.surf.height());
        ctrl.kb.draw(ctx, kb_bounds);
        st.draw_ops +|= 1;
        st.oob_draws = ctx.surf.oob_writes;
    }
    return st;
}

/// Crisp E-Ink vertical scrollbar indicator (`total_pages <= 1` draws nothing).
pub fn drawScrollbar(ctx: RenderCtx, track: Rect, page_index: usize, total_pages: usize) u32 {
    if (total_pages <= 1 or track.w < 3 or track.h < 20) return 0;
    const cl = track.clamp(ctx.surf.width(), ctx.surf.height());
    if (cl.w < 3 or cl.h < 20) return 0;
    const rad = @min(@as(u16, 3), cl.w / 2);
    ui_gfx.fillRoundedRect(ctx.surf, cl, rad, ctx.theme.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, cl, rad, 1, ctx.theme.border);
    const clamped_page = @min(page_index, total_pages - 1);
    const thumb_h: u16 = @min(cl.h, @max(@as(u16, @intCast(@as(u32, cl.h) / @as(u32, @intCast(total_pages)))), 22));
    const travel: u32 = cl.h -| thumb_h;
    const off: u16 = if (total_pages > 1) @intCast((travel * @as(u32, @intCast(clamped_page))) / @as(u32, @intCast(total_pages - 1))) else 0;
    const thumb = Rect.init(cl.x, cl.y +| off, cl.w, thumb_h);
    ui_gfx.fillRoundedRect(ctx.surf, thumb, rad, ctx.theme.accent);
    return 2;
}

/// Shared `< Prev` / `Page X / Y` / `Next >` pagination footer strip.
pub fn drawPaginationFooter(
    ctx: RenderCtx,
    footer: Rect,
    prev_r: Rect,
    label_r: Rect,
    next_r: Rect,
    page_index: usize,
    total_pages: usize,
) u32 {
    if (footer.isEmpty()) return 0;
    ctx.surf.fillRect(footer, ctx.theme.surface);
    ctx.surf.hline(footer.x, footer.y, footer.w, ctx.theme.border_strong);
    const clamped_pages: usize = @max(total_pages, 1);
    const cur_page: usize = @min(page_index, clamped_pages - 1);
    const has_prev = cur_page > 0;
    const has_next = cur_page + 1 < clamped_pages;
    if (!prev_r.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, prev_r, ctx.font(.caption), "< Prev", false, if (has_prev) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
    }
    if (!next_r.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, next_r, ctx.font(.caption), "Next >", false, if (has_next) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
    }
    if (!label_r.isEmpty()) {
        var pg_buf: [28]u8 = undefined;
        var pw = ui_gfx.fmt.SliceWriter.init(&pg_buf);
        pw.writeSlice("Page ");
        pw.writeUint(cur_page + 1);
        pw.writeSlice(" / ");
        pw.writeUint(clamped_pages);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), label_r, pw.written(), .center, ctx.theme.muted, ctx.theme.surface);
    }
    return 4;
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

        // True folded dog-ear corner aligned flush with header rule when bookmarked on (chapter, page).
        if (ctrl.annotations.isChapterPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_chapter, ctrl.engine.current_page)) {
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
    } else if (ctrl.engine.mode == .longstrip) {
        // Full-bleed vertical webtoon canvas: 0 px horizontal margins and zero frame border.
        const top_y: u16 = if (ctrl.settings.show_status_bar) lo.page_rect.y else 0;
        const bot_y: u16 = if (ctrl.settings.effectiveFooterStyle() == .hidden) h else lo.page_rect.bottom();
        const strip_rect = Rect.init(0, top_y, w, bot_y -| top_y).clamp(w, h);
        const drew_image = if (ctrl.image_page) |hk| hk.draw(ctx.surf, strip_rect) else false;
        ops += if (drew_image) 1 else drawEmptyPageNotice(ctx, lo.page_rect, true, true, ctrl.statusNotice());
    } else {
        ctx.surf.strokeRect(lo.page_rect, 2, ctx.theme.border);
        const drew_image = if (ctrl.image_page) |hk| hk.draw(ctx.surf, lo.page_rect.insetXY(2, 2)) else false;
        ops += 1 + if (drew_image) 1 else drawEmptyPageNotice(ctx, lo.page_rect, true, true, ctrl.statusNotice());
        if (drew_image and ctrl.engine.format == .pdf) {
            ops += hl_render.drawPdfPageHighlights(ctx, ctrl, lo.page_rect.insetXY(2, 2));
        }
    }

    // Zoom minimap when zoomed in.
    if (ctrl.engine.zoom.isZoomed()) {
        ops += drawZoomMinimap(ctx, ctrl, lo.page_rect, rtl);
    }

    // Floating Zoom [-] / 100% / [+] control bar when zoomed or HUD open on fixed/image pages.
    if (ctrl.showZoomControls() and !lo.zoom_bar.isEmpty()) {
        ops += drawZoomControlBar(ctx, ctrl, lo);
    }

    // Offline Ethos-U55 manga translation bubble overlay + peek popup.
    ops += drawTranslateOverlay(ctx, ctrl);

    // Footer progress strip (`Full`: 4px bar + stats, `Compact`: slim page/pct, `Hidden`: full-bleed).
    const fstyle = ctrl.settings.effectiveFooterStyle();
    if (ctrl.engine.book_open and fstyle != .hidden and !lo.footer_left.isEmpty()) {
        if (fstyle == .full and !lo.footer_bar.isEmpty()) {
            ui_gfx.drawProgressBar(ctx.surf, lo.footer_bar, ctrl.engine.wholeBookProgressPermille(), ctx.theme.ink, ctx.theme.surface, ctx.theme.border, rtl);
            ops += 1;
        }
        var pg_buf: [48]u8 = undefined;
        var pct_buf: [16]u8 = undefined;
        const pct_val = ctrl.engine.wholeBookProgressPermille() / 10;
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

    // Floating top Reading HUD toolbar (exact 7 slots from layout.zig).
    if (ctrl.engine.hud_visible) {
        ctx.surf.fillRect(lo.hud_bar, ctx.theme.surface);
        ctx.surf.hline(0, lo.hud_bar.bottom() -| 1, w, ctx.theme.border_strong);
        if (!lo.hud_shadow.isEmpty()) {
            const sh0: u8 = if (ctx.theme.isDark()) 64 else 184;
            const sh1: u8 = if (ctx.theme.isDark()) 0 else 255;
            ui_gfx.drawGradientBand(ctx.surf, lo.hud_shadow, sh0, sh1, true);
        }
        const labels = [_][]const u8{ "Back", "TOC", "Find", "Notes", "Translate", "Sync", "Aa" };
        const icons = [_]ui_gfx.IconKind{ .back, .toc, .info, .bookmark, .display, .wifi, .sliders };
        const hud_font = if (lo.hud_slots[0].w >= 130) ctx.font(.body) else ctx.font(.caption);
        for (labels, icons, 0..) |lbl, icon, zi| {
            const pill_r = lo.hudPillRect(zi);
            if (zi == 2) {
                drawSearchHudPill(ctx, pill_r, lbl, hud_font);
            } else if (zi == 4) {
                const filled = ctrl.translate.enabled;
                const rad = @min(ctx.theme.radius_pill, pill_r.h / 2);
                const bg = if (filled) ctx.theme.accent else ctx.theme.bg;
                const fg = if (filled) ctx.theme.accent_fg else ctx.theme.border_strong;
                ui_gfx.fillRoundedRect(ctx.surf, pill_r, rad, bg);
                ui_gfx.strokeRoundedRect(ctx.surf, pill_r, rad, 2, if (filled) ctx.theme.accent else ctx.theme.border_strong);
                translate_ui_mod.drawTranslateGlyphIcon(ctx.surf, pill_r.x +| 8, pill_r.y +| (pill_r.h -| 20) / 2, 20, fg, bg);
                ui_gfx.drawTextAligned(ctx.surf, hud_font, Rect.init(pill_r.x +| 32, pill_r.y, pill_r.w -| 36, pill_r.h), lbl, .left, fg, bg);
            } else {
                const filled = (zi == 6);
                drawIconPill(ctx, pill_r, icon, lbl, filled, hud_font);
            }
        }
        ops += drawReadingQuickStrip(ctx, ctrl, w, h, lo);
        ops += 10;
    }
    ops += drawReadingFloatingPills(ctx, ctrl, w, h, lo);
    if (ctrl.engine.book_open and ctrl.statusNotice().len > 0) {
        ops += hl_render.drawStatusToast(ctx, ctrl.statusNotice());
    }
    return ops;
}

fn drawSearchHudPill(ctx: RenderCtx, rect: Rect, label: []const u8, font_id: ui_gfx.FontId) void {
    const cl = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (cl.w < 16 or cl.h < 16) return;
    const rad = @min(ctx.theme.radius_pill, cl.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, cl, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, cl, rad, 2, ctx.theme.border_strong);
    const tw = ui_gfx.measureText(font_id, label);
    if (cl.w >= tw +| 30) {
        const total_w: u16 = 16 +| 6 +| tw;
        const sx: u16 = cl.x +| (cl.w -| total_w) / 2;
        const cy: i32 = @as(i32, cl.y) + @as(i32, cl.h / 2) - 1;
        const cx: i32 = @as(i32, sx) + 6;
        ui_gfx.strokeCircleAA(ctx.surf, cx, cy, 5, 2, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawLineAA(ctx.surf, cx + 4, cy + 4, cx + 8, cy + 8, 2, ctx.theme.border_strong, ctx.theme.bg);
        const tx = sx +| 20;
        ui_gfx.drawTextAligned(ctx.surf, font_id, Rect.init(tx, cl.y, cl.right() -| tx -| 4, cl.h), label, .left, ctx.theme.border_strong, ctx.theme.bg);
    } else {
        ui_gfx.drawTextAligned(ctx.surf, font_id, cl.insetXY(4, 0), label, .center, ctx.theme.border_strong, ctx.theme.bg);
    }
}

fn drawZoomControlBar(ctx: RenderCtx, ctrl: *const ReaderController, lo: layout_mod.ReadingLayout) u32 {
    if (lo.zoom_bar.isEmpty()) return 0;
    const rad = @min(ctx.theme.radius_pill, lo.zoom_bar.h / 2);
    ui_gfx.drawCardElevated(ctx.surf, lo.zoom_bar, rad, ctx.theme.bg, ctx.theme.border_strong, 2);
    const at_min = ctrl.engine.zoom.scale_pct <= reader_mod.min_zoom_pct;
    const at_max = ctrl.engine.zoom.scale_pct >= reader_mod.max_zoom_pct;
    if (!lo.zoom_out_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.zoom_out_pill, ctx.font(.body), "-", false, if (at_min) ctx.theme.border else ctx.theme.border_strong, ctx.theme.bg);
    }
    if (!lo.zoom_reset_pill.isEmpty()) {
        var zbuf: [16]u8 = undefined;
        const ztxt = ui_gfx.fmt.fmtPercent(&zbuf, ctrl.engine.zoom.scale_pct);
        const zoomed = ctrl.engine.zoom.isZoomed();
        ui_gfx.drawPill(ctx.surf, lo.zoom_reset_pill, ctx.font(.caption), ztxt, zoomed, if (zoomed) ctx.theme.accent else ctx.theme.border_strong, if (zoomed) ctx.theme.accent_fg else ctx.theme.bg);
    }
    if (!lo.zoom_in_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.zoom_in_pill, ctx.font(.body), "+", false, if (at_max) ctx.theme.border else ctx.theme.border_strong, ctx.theme.bg);
    }
    return 4;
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
    const px_h: u8 = @intCast(std.math.clamp(ui_gfx.lineHeight(font), 12, 64));
    ui_gfx.drawTextFamilyPx(surf, ui_gfx.activeFamily(), px_h, is_bold, x, y, text, fg, bg);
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

    const fam_id = ui_gfx.FontFamilyId.fromSettingsOrdinal(@backingInt(ctrl.settings.font_family));
    const prev_fam = ui_gfx.activeFamily();
    ui_gfx.setActiveFamily(fam_id);
    defer ui_gfx.setActiveFamily(prev_fam);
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

        const orn_w: u16 = @min(text_w, @max((text_w * 3) / 5, 160));
        const orn_x: u16 = text_x +| (text_w -| orn_w) / 2;
        const mid_x: u16 = orn_x +| orn_w / 2;
        if (orn_w >= 60 and @as(u32, y) + 12 < y_limit) {
            ui_gfx.drawRule(ctx.surf, orn_x, y + 3, (orn_w / 2) -| 12, ctx.theme.border_strong, false);
            ui_gfx.drawRule(ctx.surf, mid_x +| 12, y + 3, (orn_w / 2) -| 12, ctx.theme.border_strong, false);
            ui_gfx.fillCircleAA(ctx.surf, @intCast(mid_x), @intCast(y + 3), 3, ctx.theme.accent, ctx.theme.bg);
            ops += 3;
        }
        y +|= 26;
    }

    // Query chapter/page highlights once so visible highlight bands & note badges draw cleanly under prose.
    var hl_idxs: [annotations_mod.max_highlights]usize = undefined;
    const hl_count = ctrl.annotations.highlightsOnChapterPage(
        ctrl.engine.book_id,
        ctrl.engine.current_chapter,
        ctrl.engine.current_page,
        &hl_idxs,
    );
    const hl_slice = hl_idxs[0..hl_count];

    // Real 4-bit AA book prose with live highlight bands, bold contrast, monospace, justification, and paragraph gap.
    var drawn_idx: usize = 0;
    var acc_off: u32 = 0;
    for (ctrl.page_lines[0..ctrl.page_line_count], 0..) |*ln, li| {
        const txt = ln.text();
        const line_base = acc_off;
        acc_off +|= @as(u32, ln.len) + 1;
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

        if (hl_count > 0 or ctrl.text_sel.active) {
            ops += hl_render.drawLineHighlights(
                ctx,
                ctrl,
                hl_slice,
                li,
                line_base,
                txt,
                lx,
                y,
                lh_eff,
                page.right(),
                f_eff,
                line_mono,
                line_bold,
            );
        }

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
    if (ctrl.text_sel.matchesPage(ctrl.engine.book_id, ctrl.engine.current_chapter, ctrl.engine.current_page)) {
        ops += hl_render.drawSelectionHandles(ctx, &ctrl.text_sel);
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
    const scaled_full_w: u64 = @max((@as(u64, @max(page.w, 1)) * scale) / 100, 1);
    const scaled_full_h: u64 = @max((@as(u64, @max(page.h, 1)) * scale) / 100, 1);
    // Miniature page thumbnail guides inside minimap frame.
    var gy: u16 = box.y +| 14;
    while (gy + 8 < box.bottom() -| 30) : (gy += 14) {
        ctx.surf.hline(box.x +| 10, gy, map_w -| 20, ctx.theme.border);
    }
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
            translate_ui_mod.drawBubblePeekCue(ctx.surf, box, ctx.theme.ink, ctx.theme.surface);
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
            const shade: u8 = if (ctx.theme.isDark())
                @intCast(170 -| (@as(u32, row) * 44) / sz)
            else
                @intCast(84 + (@as(u32, row) * 44) / sz);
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

fn drawReadingQuickStrip(ctx: RenderCtx, ctrl: *const ReaderController, w: u16, h: u16, lo: layout_mod.ReadingLayout) u32 {
    var ops: u32 = 0;
    const qlo = layout_mod.ReadingQuickStripLayout.compute(w, h, lo.page_rect, lo.hud_bar, ctrl.engine.rtl_active, ctrl.engine.isFixedLayout());
    ctx.surf.fillRect(qlo.bar, ctx.theme.surface);
    const bm_on = ctrl.annotations.isChapterPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_chapter, ctrl.engine.current_page);
    ui_gfx.drawPill(ctx.surf, qlo.bookmark_pill, ctx.font(.caption), if (bm_on) "Bookmarked" else "Bookmark", bm_on, if (bm_on) ctx.theme.accent else ctx.theme.border_strong, if (bm_on) ctx.theme.accent_fg else ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, qlo.refresh_pill, ctx.font(.caption), "Refresh", false, ctx.theme.border_strong, ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, qlo.stats_pill, ctx.font(.caption), "Stats", false, ctx.theme.border_strong, ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, qlo.pin_pill, ctx.font(.caption), "Pin", false, ctx.theme.border_strong, ctx.theme.bg);
    ops += 5;
    if (ctrl.engine.isFixedLayout()) {
        ui_gfx.drawPill(ctx.surf, qlo.loupe_pill, ctx.font(.caption), "Loupe", false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, qlo.crop_pill, ctx.font(.caption), "Crop", ctrl.settings.auto_crop_margins, if (ctrl.settings.auto_crop_margins) ctx.theme.accent else ctx.theme.border_strong, if (ctrl.settings.auto_crop_margins) ctx.theme.accent_fg else ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, qlo.twocol_pill, ctx.font(.caption), "2-Col", ctrl.settings.two_column_pdf, if (ctrl.settings.two_column_pdf) ctx.theme.accent else ctx.theme.border_strong, if (ctrl.settings.two_column_pdf) ctx.theme.accent_fg else ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, qlo.rotate_pill, ctx.font(.caption), ctrl.settings.orientation_lock.label(), false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, qlo.lock_zoom_pill, ctx.font(.caption), "LockZ", ctrl.settings.lock_zoom_across_pages, if (ctrl.settings.lock_zoom_across_pages) ctx.theme.accent else ctx.theme.border_strong, if (ctrl.settings.lock_zoom_across_pages) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 5;
    }
    return ops;
}

fn drawReadingFloatingPills(ctx: RenderCtx, ctrl: *const ReaderController, w: u16, h: u16, lo: layout_mod.ReadingLayout) u32 {
    var ops: u32 = 0;
    const qlo = layout_mod.ReadingQuickStripLayout.compute(w, h, lo.page_rect, lo.hud_bar, ctrl.engine.rtl_active, ctrl.engine.isFixedLayout());
    if (ctrl.engine.canJumpBack()) {
        if (ctrl.engine.peekJumpBack()) |prev| {
            var jbuf: [32]u8 = undefined;
            var jw = ui_gfx.fmt.SliceWriter.init(&jbuf);
            jw.writeSlice("<- Ch.");
            jw.writeUint(prev.chapter_index + 1);
            jw.writeSlice(" p.");
            jw.writeUint(prev.page_index + 1);
            ui_gfx.drawPill(ctx.surf, qlo.jump_back_pill, ctx.font(.caption), jw.written(), false, ctx.theme.accent, ctx.theme.surface);
            ops += 1;
        }
    }
    if (ctrl.next_volume_prompt_id) |nid| {
        ui_gfx.drawCardElevated(ctx.surf, qlo.next_vol_banner, 10, ctx.theme.surface, ctx.theme.accent, 2);
        const ntitle = if (ctrl.shelf.findBook(nid)) |nb| nb.title() else "Next Volume";
        var vbuf: [64]u8 = undefined;
        var vw = ui_gfx.fmt.SliceWriter.init(&vbuf);
        vw.writeSlice("Next: ");
        vw.writeSlice(ntitle[0..@min(ntitle.len, 48)]);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(qlo.next_vol_banner.x +| 14, qlo.next_vol_banner.y +| 10, qlo.next_vol_open_btn.x -| (qlo.next_vol_banner.x +| 20), 36), vw.written(), .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, qlo.next_vol_open_btn, ctx.font(.caption), "Open Next", true, ctx.theme.accent, ctx.theme.accent_fg);
        ui_gfx.drawPill(ctx.surf, qlo.next_vol_dismiss_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.bg);
        ops += 4;
    }
    if (ctrl.translate.enabled and ctrl.translate.status != .ready and ctrl.translate.status != .disabled and ctrl.translate.status != .idle) {
        const rlo = translate_ui_mod.RetryBannerLayout.compute(w, h, ctrl.engine.hud_visible);
        ui_gfx.drawCardElevated(ctx.surf, rlo.banner, 8, ctx.theme.surface, ctx.theme.border_strong, 2);
        const msg = translate_ui_mod.humanizeStatusMessage(ctrl.translate.status, ctrl.translate.statusMessage());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(rlo.banner.x +| 12, rlo.banner.y +| 8, rlo.retry_btn.x -| (rlo.banner.x +| 18), 36), msg, .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, rlo.retry_btn, ctx.font(.caption), "Retry", true, ctx.theme.accent, ctx.theme.accent_fg);
        ui_gfx.drawPill(ctx.surf, rlo.lang_btn, ctx.font(.caption), "Languages", false, ctx.theme.border_strong, ctx.theme.bg);
        ops += 4;
    }
    return ops;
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

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict, .search };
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

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict, .search };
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

    // Verify Book Delete confirmation, VirtualKeyboard overlay, Zoom control bar, and Search screen render with 0 OOB.
    ctrl.book_sheet.showing_info = false;
    ctrl.book_sheet.confirming_delete = true;
    var s_del = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_del, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), s_del.oob_writes);
    ctrl.closeBookActionSheet();

    ctrl.openKeyboard(.library_search, "Dune", 64, "Search title or author...");
    var s_kb = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_kb, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), s_kb.oob_writes);
    ctrl.closeKeyboard();

    ctrl.screen = .reading;
    ctrl.engine.zoom.setScale(200, w, h);
    var s_zm = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_zm, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), s_zm.oob_writes);

    ctrl.screen = .search;
    var s_srch = ui_gfx.Surface.init(w, h, fb_l, .gray4);
    _ = renderScreenCtx(&ctrl, .{ .surf = &s_srch, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), s_srch.oob_writes);
}
