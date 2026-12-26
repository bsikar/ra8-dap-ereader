//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Stage 5B concrete `ui_gfx.RenderCtx` secondary sheets, drawers, and modals for
//! the E-Reader: TOC drawer, Annotations drawer, Reading Settings sheet (typography,
//! frontlight, margins, line spacing, E-Ink refresh mode, live serif preview),
//! OPDS/LAN/KOSync Sync modal, and KOSync Progress Conflict modal.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const epub_mod = @import("epub_adapter.zig");
const settings_mod = @import("settings.zig");
const layout_mod = @import("layout.zig");
const render_mod = @import("render.zig");

const ReaderController = controller_mod.ReaderController;
const RenderCtx = ui_gfx.RenderCtx;
const Rect = ui_gfx.Rect;
const RenderStats = render_mod.RenderStats;

pub fn renderTocDrawerCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    if (ctrl.engine.book_open) {
        ops += render_mod.drawReadingContentsCtx(ctrl, ctx);
    }

    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 64 or h < 96) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.TocLayout.compute(w, h, ctrl.engine.rtl_active);
    const dark = ctx.theme.is_dark;

    if (!lo.shadow.isEmpty()) {
        const s0: u8 = if (ctrl.engine.rtl_active) (if (dark) 0 else 255) else (if (dark) 24 else 168);
        const s1: u8 = if (ctrl.engine.rtl_active) (if (dark) 24 else 168) else (if (dark) 0 else 255);
        ui_gfx.drawGradientBand(ctx.surf, lo.shadow, s0, s1, false);
        ops += 1;
    }

    ctx.surf.fillRect(lo.drawer, ctx.theme.bg);
    ctx.surf.strokeRect(lo.drawer, 2, ctx.theme.border_strong);
    ops += 2;

    // Editorial header band.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ui_gfx.drawIcon(ctx.surf, .toc, lo.drawer.x +| 18, 16, 26, ctx.theme.ink, ctx.theme.surface);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header_title, "Contents", .left, ctx.theme.ink, ctx.theme.surface);
    if (!lo.header_count.isEmpty()) {
        var ch_cnt_buf: [24]u8 = undefined;
        const ch_cnt = std.fmt.bufPrint(&ch_cnt_buf, "{d} ch", .{ctrl.engine.toc_count}) catch "";
        ui_gfx.drawPill(ctx.surf, lo.header_count, ctx.font(.caption), ch_cnt, false, ctx.theme.border_strong, ctx.theme.surface);
    }
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ops += 4;

    if (ctrl.engine.toc_count == 0) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(lo.rows_area.x +| 10, lo.rows_area.y +| 12, lo.rows_area.w -| 20, 32),
            "No chapters available",
            .left,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 1;
    } else {
        for (ctrl.engine.toc[0..ctrl.engine.toc_count], 0..) |entry, idx| {
            const row = lo.rowRect(idx) orelse break;
            const active = entry.chapter_index == ctrl.engine.current_chapter;
            const row_bg = if (active) ctx.theme.accent else ctx.theme.bg;
            const text_color = if (active) ctx.theme.accent_fg else ctx.theme.ink;
            const page_color = if (active) ctx.theme.accent_fg else ctx.theme.muted;

            if (active) {
                ui_gfx.fillRoundedRect(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.accent);
            } else {
                ctx.surf.hline(row.x +| 8, row.bottom() -| 1, row.w -| 16, ctx.theme.border);
            }

            const indent: u16 = @min(@as(u16, entry.depth) * 20, row.w / 3);
            const pg_col_w: u16 = @min(84, row.w / 3);
            const title_r = Rect.init(row.x +| 14 +| indent, row.y +| 6, row.w -| (indent +| pg_col_w +| 24), row.h -| 12);
            const page_r = Rect.init(row.right() -| (pg_col_w +| 10), row.y +| 8, pg_col_w, row.h -| 16);

            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), title_r, entry.title(), .left, text_color, row_bg);
            var pg_buf: [24]u8 = undefined;
            const pg_txt = if (entry.page_index == 0 and entry.chapter_index > 0)
                std.fmt.bufPrint(&pg_buf, "Ch.{d}", .{@as(u32, entry.chapter_index) + 1}) catch ""
            else
                std.fmt.bufPrint(&pg_buf, "p.{d}", .{@as(u64, entry.page_index) + 1}) catch "";
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), page_r, pg_txt, .right, page_color, row_bg);
            ops += 3;
        }
    }
    return render_mod.finishStats(ctx, ops);
}

pub fn renderAnnotationsDrawerCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.DrawerHeaderLayout.compute(w, h);
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.title, "Annotations", .left, ctx.theme.ink, ctx.theme.surface);

    if (!lo.badge_pill.isEmpty()) {
        var cnt_buf: [40]u8 = undefined;
        const cnt_txt = std.fmt.bufPrint(&cnt_buf, "{d} BM  {d} HL", .{
            ctrl.annotations.bookmark_count,
            ctrl.annotations.highlight_count,
        }) catch "";
        ui_gfx.drawPill(ctx.surf, lo.badge_pill, ctx.font(.caption), cnt_txt, true, ctx.theme.accent, ctx.theme.accent_fg);
    }
    ops += 5;

    const bx = lo.body.x;
    const bw = lo.body.w;
    var y: u16 = lo.body.y;

    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(bx, y, bw, 22), "BOOKMARKS", .left, ctx.theme.muted, ctx.theme.bg);
    y +|= 26;
    ui_gfx.drawRule(ctx.surf, bx, y, bw, ctx.theme.border, false);
    y +|= 12;
    ops += 2;

    if (ctrl.annotations.bookmark_count == 0) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.caption),
            Rect.init(bx +| 4, y, bw -| 8, 26),
            "No bookmarks",
            .left,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        y +|= 32;
        ops += 1;
    } else {
        for (ctrl.annotations.bookmarks[0..ctrl.annotations.bookmark_count]) |bm| {
            if (@as(u32, y) + 52 > h / 2) break;
            const row = Rect.init(bx, y, bw, 46);
            ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
            ui_gfx.drawIcon(ctx.surf, .bookmark, row.x +| 12, row.y +| 11, 24, ctx.theme.ink, ctx.theme.surface);
            var loc_buf: [32]u8 = undefined;
            const loc = std.fmt.bufPrint(&loc_buf, "Ch.{d} p.{d}", .{
                @as(u32, bm.chapter_index) + 1,
                @as(u64, bm.page_index) + 1,
            }) catch "";
            const loc_w: u16 = @min(132, row.w / 3);
            ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 42, row.y +| 9, loc_w, 28), ctx.font(.caption), loc, false, ctx.theme.border_strong, ctx.theme.surface);
            ui_gfx.drawTextAligned(
                ctx.surf,
                ctx.font(.body),
                Rect.init(row.x +| 54 +| loc_w, row.y +| 8, row.w -| (66 +| loc_w), 30),
                bm.label(),
                .left,
                ctx.theme.ink,
                ctx.theme.surface,
            );
            y +|= 54;
            ops += 4;
        }
    }

    y +|= 16;
    if (@as(u32, y) + 60 < h) {
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(bx, y, bw, 22), "HIGHLIGHTS & NOTES", .left, ctx.theme.muted, ctx.theme.bg);
        y +|= 26;
        ui_gfx.drawRule(ctx.surf, bx, y, bw, ctx.theme.border, false);
        y +|= 12;
        ops += 2;

        if (ctrl.annotations.highlight_count == 0) {
            ui_gfx.drawTextAligned(
                ctx.surf,
                ctx.font(.caption),
                Rect.init(bx +| 4, y, bw -| 8, 26),
                "No highlights",
                .left,
                ctx.theme.muted,
                ctx.theme.bg,
            );
            ops += 1;
        } else {
            for (ctrl.annotations.highlights[0..ctrl.annotations.highlight_count]) |hl| {
                const row_h: u16 = if (hl.note_len > 0) 96 else 64;
                if (@as(u32, y) + row_h > h -| 16) break;
                const card = Rect.init(bx, y, bw, row_h);
                ui_gfx.drawCardElevated(ctx.surf, card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
                ctx.surf.fillRect(Rect.init(card.x +| 4, card.y +| 8, 5, card.h -| 16), ctx.theme.accent);
                const badge_w: u16 = @min(104, card.w / 3);
                ui_gfx.drawPill(ctx.surf, Rect.init(card.x +| 18, card.y +| 10, badge_w, 26), ctx.font(.caption), hl.color.name(), true, ctx.theme.accent, ctx.theme.accent_fg);
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.book_body),
                    Rect.init(card.x +| 30 +| badge_w, card.y +| 8, card.w -| (44 +| badge_w), 32),
                    hl.quote(),
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
                if (hl.note_len > 0) {
                    var note_buf: [128]u8 = undefined;
                    const note_line = std.fmt.bufPrint(&note_buf, "Note: {s}", .{hl.note()}) catch hl.note();
                    ui_gfx.drawTextAligned(
                        ctx.surf,
                        ctx.font(.body),
                        Rect.init(card.x +| 20, card.y +| 52, card.w -| 36, 30),
                        note_line,
                        .left,
                        ctx.theme.muted,
                        ctx.theme.surface,
                    );
                }
                y +|= row_h +| 12;
                ops += 4;
            }
        }
    }
    return render_mod.finishStats(ctx, ops);
}

pub fn renderSettingsSheetCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 120 or h < 200) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.SettingsLayout.compute(w, h);
    const s = ctrl.settings;
    var val_buf: [80]u8 = undefined;

    // Header bar.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header_title, "Reading Settings", .left, ctx.theme.ink, ctx.theme.surface);
    render_mod.drawIconPill(
        ctx,
        lo.theme_pill,
        if (ctx.theme.is_dark) .moon else .sun,
        if (ctx.theme.is_dark) "Dark" else "Light",
        true,
        ctx.font(.body),
    );
    ops += 5;

    // Section 1: Typography.
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.typo_label, "TYPOGRAPHY", .left, ctx.theme.muted, ctx.theme.bg);
    const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
    const pill_font = if (w >= 720) ctx.font(.body) else ctx.font(.caption);
    for (fonts, lo.font_pills) |fam, r| {
        if (r.isEmpty()) continue;
        const active = s.font_family == fam;
        ui_gfx.drawPill(ctx.surf, r, pill_font, fam.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 1;
    }

    const typo = std.fmt.bufPrint(&val_buf, "Size: {d} pt   Line: {d}%   Margin: {d} px", .{
        s.font_size_pt,
        s.line_spacing_pct,
        s.margins.left,
    }) catch "";
    drawSettingsRow(ctx, lo.typo_summary, typo);
    if (!lo.font_dec_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.font_dec_pill, ctx.font(.body), "A-", false, ctx.theme.border_strong, ctx.theme.bg);
    }
    if (!lo.font_inc_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.font_inc_pill, ctx.font(.body), "A+", true, ctx.theme.accent, ctx.theme.accent_fg);
    }
    ops += 4;

    // Section 2: Frontlight.
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.fl_label, "FRONTLIGHT", .left, ctx.theme.muted, ctx.theme.bg);
    const fl_label = std.fmt.bufPrint(&val_buf, "Preset: {s} ({d}% Bright, {d}% Warm)", .{
        s.frontlight.preset.label(),
        s.frontlight.brightness_pct,
        s.frontlight.warmth_pct,
    }) catch "";
    drawSettingsRow(ctx, lo.fl_summary, fl_label);
    ops += 2;

    if (!lo.bright_slider.isEmpty()) {
        ui_gfx.drawIcon(ctx.surf, .sun, lo.bright_label.x -| 28, lo.bright_label.y +| 3, 22, ctx.theme.ink, ctx.theme.bg);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.bright_label, "Brightness", .left, ctx.theme.ink, ctx.theme.bg);
        ui_gfx.drawSlider(ctx.surf, lo.bright_slider, s.frontlight.brightness_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.track);
        const bp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.brightness_pct}) catch "";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.bright_val, bp_txt, .left, ctx.theme.ink, ctx.theme.bg);

        ui_gfx.drawIcon(ctx.surf, .warmth, lo.warm_label.x -| 28, lo.warm_label.y +| 3, 22, ctx.theme.ink, ctx.theme.bg);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.warm_label, "Warmth", .left, ctx.theme.ink, ctx.theme.bg);
        ui_gfx.drawSlider(ctx.surf, lo.warm_slider, s.frontlight.warmth_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.track);
        const wp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.warmth_pct}) catch "";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.warm_val, wp_txt, .left, ctx.theme.muted, ctx.theme.bg);
        ops += 8;
    }

    // Section 3: Display & Direction.
    if (!lo.dir_row.isEmpty()) {
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.dir_label, "DISPLAY & DIRECTION", .left, ctx.theme.muted, ctx.theme.bg);
        ui_gfx.drawCardElevated(ctx.surf, lo.dir_row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
        const cad_txt = std.fmt.bufPrint(&val_buf, "Full refresh: {d} pg", .{s.gc16_cadence}) catch "";
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            lo.dir_cadence_hit.insetXY(14, 6),
            cad_txt,
            .left,
            ctx.theme.ink,
            ctx.theme.surface,
        );
        if (!lo.dir_toggle.isEmpty()) {
            const rtl_lbl = Rect.init(lo.dir_rtl_hit.x +| 6, lo.dir_rtl_hit.y +| 6, lo.dir_toggle.x -| lo.dir_rtl_hit.x -| 16, lo.dir_rtl_hit.h -| 12);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), rtl_lbl, "RTL Default", .right, ctx.theme.ink, ctx.theme.surface);
            ui_gfx.drawToggle(ctx.surf, lo.dir_toggle.x, lo.dir_toggle.y, s.rtl_default, ctx.theme.accent, ctx.theme.bg);
        }
        ops += 4;
    }

    // Section 4: Page Layout (Margins & Line Spacing).
    if (!lo.layout_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.layout_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.layout_card.x +| 16, lo.layout_card.y +| 12, lo.layout_card.w -| 32, 22), "PAGE LAYOUT", .left, ctx.theme.muted, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.margin_label, "Margins", .left, ctx.theme.ink, ctx.theme.surface);
        const m_idx: usize = if (s.margins.left <= 32) 0 else if (s.margins.left <= 64) 1 else 2;
        const m_labels = [_][]const u8{ "Compact", "Medium", "Wide" };
        for (m_labels, lo.margin_pills, 0..) |lbl, r, i| {
            if (r.isEmpty()) continue;
            const active = i == m_idx;
            ui_gfx.drawPill(ctx.surf, r, pill_font, lbl, active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        }

        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.spacing_label, "Line Space", .left, ctx.theme.ink, ctx.theme.surface);
        const ls_idx: usize = if (s.line_spacing_pct <= 122) 0 else if (s.line_spacing_pct <= 150) 1 else 2;
        const ls_labels = [_][]const u8{ "1.15x", "1.35x", "1.65x" };
        for (ls_labels, lo.spacing_pills, 0..) |lbl, r, i| {
            if (r.isEmpty()) continue;
            const active = i == ls_idx;
            ui_gfx.drawPill(ctx.surf, r, pill_font, lbl, active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        }
        ops += 10;
    }

    // Section 5: Refresh Mode.
    if (!lo.refresh_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.refresh_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.refresh_card.x +| 16, lo.refresh_card.y +| 10, lo.refresh_card.w -| 32, 22), "REFRESH MODE", .left, ctx.theme.muted, ctx.theme.surface);

        const active_rf: usize = if (!s.fast_du_turns or s.gc16_cadence <= 1) 0 else if (s.gc16_cadence <= 10) 1 else 2;
        const rf_titles = [_][]const u8{ "Crisp", "Balanced", "Fast" };
        const rf_subs = [_][]const u8{ "Full quality", "Every 6 pages", "Fast turns" };
        for (rf_titles, rf_subs, lo.refresh_cards, 0..) |ttl, sub, r, i| {
            if (r.isEmpty()) continue;
            const active = i == active_rf;
            const cfill = if (active) ctx.theme.accent else ctx.theme.bg;
            const cfg = if (active) ctx.theme.accent_fg else ctx.theme.ink;
            const csub = if (active) ctx.theme.accent_fg else ctx.theme.muted;
            ui_gfx.drawCardElevated(ctx.surf, r, @min(ctx.theme.radius_card, 10), cfill, ctx.theme.border_strong, if (active) ctx.theme.card_elevation else 0);
            const halves = r.insetXY(8, 6).splitTop((r.h -| 12) / 2);
            ui_gfx.drawTextAligned(ctx.surf, pill_font, halves.top, ttl, .center, cfg, cfill);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), halves.rest, sub, .center, csub, cfill);
        }
        ops += 5;
    }

    // Section 6: Live Typography Preview honoring active font family, size, spacing, and margins.
    if (!lo.preview_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.preview_card, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border, ctx.theme.card_elevation);
        const prev_hdr = std.fmt.bufPrint(&val_buf, "PREVIEW   {s}   {d} pt   {d}%", .{
            s.font_family.label(),
            s.font_size_pt,
            s.line_spacing_pct,
        }) catch "PREVIEW";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.preview_card.x +| 20, lo.preview_card.y +| 14, lo.preview_card.w -| 40, 22), prev_hdr, .left, ctx.theme.muted, ctx.theme.bg);
        ui_gfx.drawRule(ctx.surf, lo.preview_card.x +| 20, lo.preview_card.y +| 40, lo.preview_card.w -| 40, ctx.theme.border, false);

        const body_font = epub_mod.bodyFontForFamily(s.font_family);
        const pm = epub_mod.proseMetrics(lo.preview_body.w, body_font, s.font_size_pt, s.line_spacing_pct);
        const pad_x: u16 = @min(@max(s.margins.left / 2, 16), 60);
        const sample = "The quick brown fox jumps over the lazy dog. Reading typography adapts to your selected face, spacing, and margins.";
        _ = ui_gfx.drawTextWrapped(
            ctx.surf,
            body_font,
            lo.preview_body.insetXY(pad_x -| 20, 0),
            sample,
            .left,
            ctx.theme.ink,
            ctx.theme.bg,
            pm.line_gap,
        );
        ops += 4;
    }

    return render_mod.finishStats(ctx, ops);
}

pub fn renderSyncModalCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 120 or h < 200) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.DrawerHeaderLayout.compute(w, h);
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.back_pill, .back, "Back", false, ctx.font(.body));
    const icon_x = lo.back_pill.right() +| 14;
    ui_gfx.drawIcon(ctx.surf, .wifi, icon_x, 18, 26, ctx.theme.ink, ctx.theme.surface);
    ui_gfx.drawTextAligned(
        ctx.surf,
        ctx.font(.body),
        Rect.init(icon_x +| 36, 14, w -| (icon_x +| 52), 36),
        "Sync & Transfer",
        .left,
        ctx.theme.ink,
        ctx.theme.surface,
    );
    ops += 5;

    var y: u16 = lo.body.y;
    const bx = lo.body.x;
    const card_w = lo.body.w;
    var buf: [96]u8 = undefined;

    // LAN Drop card (honest "Not configured" when stopped; real port/PIN only when active).
    const lan_active = ctrl.sync.lan_drop.status != .stopped;
    const lan_h: u16 = if (lan_active) 92 else 64;
    const lan_box = Rect.init(bx, y, card_w, lan_h);
    ui_gfx.drawCardElevated(ctx.surf, lan_box, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border_strong, 1);
    const lan_txt = if (lan_active)
        std.fmt.bufPrint(&buf, "LAN Drop: {s}   Port {d}   PIN {d}", .{
            @tagName(ctrl.sync.lan_drop.status),
            ctrl.sync.lan_drop.port,
            ctrl.sync.lan_drop.pin_code,
        }) catch ""
    else
        "LAN Drop: Not configured";
    ui_gfx.drawTextAligned(
        ctx.surf,
        ctx.font(.body),
        Rect.init(lan_box.x +| 18, lan_box.y +| (if (lan_active) @as(u16, 12) else @as(u16, 16)), lan_box.w -| 36, 30),
        lan_txt,
        .left,
        if (lan_active) ctx.theme.ink else ctx.theme.muted,
        ctx.theme.surface,
    );
    if (lan_active) {
        const lan_pct: u16 = @as(u16, ctrl.sync.lan_drop.active_transfer.progressPercent()) * 10;
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(lan_box.x +| 18, lan_box.y +| 56, lan_box.w -| 36, 14), lan_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
        ops += 1;
    }
    y +|= lan_h +| 16;
    ops += 2;

    // USB-MSC & KOSync status card (honest disconnected state).
    const usb_box = Rect.init(bx, y, card_w, 64);
    ui_gfx.drawCardElevated(ctx.surf, usb_box, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
    const usb_label = switch (ctrl.sync.usb_msc.state) {
        .disconnected => "Not connected",
        .host_mounted_locked => "Mounted by host",
        .unmounted_needs_rescan => "Rescan pending",
        .scanning => "Scanning",
        .ready => "Ready",
    };
    const usb_txt = if (ctrl.sync.kosync.dirty_count > 0)
        std.fmt.bufPrint(&buf, "USB: {s}   Sync Queued: {d}", .{
            usb_label,
            ctrl.sync.kosync.dirty_count,
        }) catch ""
    else
        std.fmt.bufPrint(&buf, "USB: {s}   Sync: Not configured", .{usb_label}) catch "";
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(usb_box.x +| 18, usb_box.y +| 16, usb_box.w -| 36, 30), usb_txt, .left, ctx.theme.ink, ctx.theme.surface);
    y +|= 84;
    ops += 2;

    // OPDS 1.2 feed entries.
    const feed_hdr = if (ctrl.sync.opds.feedTitle().len > 0) ctrl.sync.opds.feedTitle() else "CATALOG";
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(bx, y, card_w, 24), feed_hdr, .left, ctx.theme.muted, ctx.theme.bg);
    y +|= 28;
    ui_gfx.drawRule(ctx.surf, bx, y, card_w, ctx.theme.border, false);
    y +|= 12;
    ops += 2;

    if (ctrl.sync.opds.entry_count == 0) {
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(bx +| 4, y, card_w -| 8, 28), "No catalog entries", .left, ctx.theme.muted, ctx.theme.bg);
        ops += 1;
    } else {
        for (ctrl.sync.opds.entries[0..ctrl.sync.opds.entry_count]) |entry| {
            if (@as(u32, y) + 68 > h -| 16) break;
            const row = Rect.init(bx, y, card_w, 60);
            ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
            const is_acq = entry.kind == .acquisition;
            ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 12, row.y +| 14, 76, 32), ctx.font(.caption), if (is_acq) "BOOK" else "DIR", is_acq, if (is_acq) ctx.theme.accent else ctx.theme.border_strong, if (is_acq) ctx.theme.accent_fg else ctx.theme.surface);
            const prog_reserve: u16 = if (entry.download_state == .downloading) 124 else 16;
            const text_w = row.w -| (102 +| prog_reserve);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(row.x +| 102, row.y +| 6, text_w, 28), entry.title(), .left, ctx.theme.ink, ctx.theme.surface);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.x +| 102, row.y +| 36, text_w, 20), entry.author(), .left, ctx.theme.muted, ctx.theme.surface);
            if (entry.download_state == .downloading) {
                ui_gfx.drawProgressBar(ctx.surf, Rect.init(row.right() -| 112, row.y +| 22, 96, 14), @as(u16, entry.download_pct) * 10, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
            }
            y +|= 68;
            ops += 4;
        }
    }
    return render_mod.finishStats(ctx, ops);
}

pub fn renderKosyncConflictModalCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    if (ctrl.engine.book_open) {
        ops += render_mod.drawReadingContentsCtx(ctrl, ctx);
    }

    const lo = layout_mod.ConflictLayout.compute(ctx.surf.width(), ctx.surf.height());
    if (lo.modal.isEmpty()) return render_mod.finishStats(ctx, ops);

    ui_gfx.drawCardElevated(ctx.surf, lo.modal, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border_strong, 3);
    ui_gfx.fillRoundedRect(ctx.surf, lo.header, @min(ctx.theme.radius_card, 14), ctx.theme.surface);
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header.insetXY(22, 10), "Reading Progress Conflict", .left, ctx.theme.ink, ctx.theme.surface);
    ops += 4;

    const conf = ctrl.sync.kosync.pending_conflict;
    var buf: [96]u8 = undefined;

    if (!lo.local_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.local_card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 0);
        const loc_line = std.fmt.bufPrint(&buf, "Local: p.{d} ({d}%) - {s}", .{
            @as(u64, conf.local.page_index) + 1,
            conf.local.progress_permille / 10,
            conf.local.deviceName(),
        }) catch "";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.local_card.insetXY(14, 12), loc_line, .left, ctx.theme.ink, ctx.theme.surface);

        ui_gfx.drawCardElevated(ctx.surf, lo.remote_card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 0);
        const rem_line = std.fmt.bufPrint(&buf, "Remote: p.{d} ({d}%) - {s}", .{
            @as(u64, conf.remote.page_index) + 1,
            conf.remote.progress_permille / 10,
            conf.remote.deviceName(),
        }) catch "";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.remote_card.insetXY(14, 12), rem_line, .left, ctx.theme.ink, ctx.theme.surface);
        ops += 4;
    }

    ui_gfx.drawPill(ctx.surf, lo.keep_local_pill, ctx.font(.body), "Keep Local", false, ctx.theme.border_strong, ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, lo.use_remote_pill, ctx.font(.body), "Use Remote", true, ctx.theme.accent, ctx.theme.accent_fg);
    ops += 2;
    return render_mod.finishStats(ctx, ops);
}

fn drawSettingsRow(ctx: RenderCtx, rect: Rect, text: []const u8) void {
    if (rect.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, rect, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), rect.insetXY(16, 8), text, .left, ctx.theme.ink, ctx.theme.surface);
}
