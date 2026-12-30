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

    if (!lo.shadow.isEmpty()) {
        const s0: u8 = if (ctrl.engine.rtl_active) 255 else 168;
        const s1: u8 = if (ctrl.engine.rtl_active) 168 else 255;
        ui_gfx.drawGradientBand(ctx.surf, lo.shadow, s0, s1, false);
        ops += 1;
    }

    ctx.surf.fillRect(lo.drawer, ctx.theme.bg);
    ctx.surf.strokeRect(lo.drawer, 2, ctx.theme.border_strong);
    ops += 2;

    // Editorial header band + visible [X] Close button.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ui_gfx.drawIcon(ctx.surf, .toc, lo.drawer.x +| 18, 16, 26, ctx.theme.ink, ctx.theme.surface);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header_title, "Contents", .left, ctx.theme.ink, ctx.theme.surface);
    if (!lo.header_count.isEmpty()) {
        var ch_cnt_buf: [24]u8 = undefined;
        var cw = ui_gfx.fmt.SliceWriter.init(&ch_cnt_buf);
        cw.writeUint(ctrl.engine.toc_count);
        cw.writeSlice(" ch");
        ui_gfx.drawPill(ctx.surf, lo.header_count, ctx.font(.caption), cw.written(), false, ctx.theme.border_strong, ctx.theme.surface);
    }
    if (!lo.close_btn.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.close_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.bg);
    }
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ops += 5;

    const per = lo.rowsPerPage();
    const total_pages: usize = @max((ctrl.engine.toc_count + per - 1) / per, 1);
    const page: usize = @min(ctrl.toc_page, total_pages - 1);
    const start: usize = page * per;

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
        var slot: usize = 0;
        while (slot < per and start + slot < ctrl.engine.toc_count) : (slot += 1) {
            const entry = ctrl.engine.toc[start + slot];
            const row = lo.rowRect(slot) orelse break;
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
            var pw = ui_gfx.fmt.SliceWriter.init(&pg_buf);
            if (entry.page_index == 0 and entry.chapter_index > 0) {
                pw.writeSlice("Ch.");
                pw.writeUint(@as(u32, entry.chapter_index) + 1);
            } else {
                pw.writeSlice("p.");
                pw.writeUint(@as(u64, entry.page_index) + 1);
            }
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), page_r, pw.written(), .right, page_color, row_bg);
            ops += 3;
        }
    }
    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, page, total_pages);
    ops += render_mod.drawPaginationFooter(ctx, lo.footer, lo.prev_pill, lo.page_label, lo.next_pill, page, total_pages);
    return render_mod.finishStats(ctx, ops);
}

pub fn renderAnnotationsDrawerCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.AnnotationsLayout.compute(w, h);
    ctx.surf.fillRect(lo.hdr.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.hdr.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.hdr.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.hdr.title, "Annotations", .left, ctx.theme.ink, ctx.theme.surface);

    if (!lo.hdr.badge_pill.isEmpty()) {
        var cnt_buf: [40]u8 = undefined;
        var bw_w = ui_gfx.fmt.SliceWriter.init(&cnt_buf);
        bw_w.writeUint(ctrl.annotations.bookmark_count);
        bw_w.writeSlice(" BM  ");
        bw_w.writeUint(ctrl.annotations.highlight_count);
        bw_w.writeSlice(" HL");
        ui_gfx.drawPill(ctx.surf, lo.hdr.badge_pill, ctx.font(.caption), bw_w.written(), true, ctx.theme.accent, ctx.theme.accent_fg);
    }
    ops += 5;

    const bm_count = ctrl.annotations.bookmark_count;
    const total = bm_count + ctrl.annotations.highlight_count;
    const per = lo.rowsPerPage();
    const total_pages: usize = @max((total + per - 1) / per, 1);
    const page: usize = @min(ctrl.annotations_page, total_pages - 1);
    const start: usize = page * per;

    if (total == 0) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(lo.list_area.x +| 8, lo.list_area.y +| 24, lo.list_area.w -| 16, 32),
            "No bookmarks or highlights yet",
            .left,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 1;
    } else {
        var slot: usize = 0;
        while (slot < per and start + slot < total) : (slot += 1) {
            const row = lo.rowRect(slot) orelse break;
            const del_r = layout_mod.AnnotationsLayout.deletePillRect(row);
            const content_right = if (!del_r.isEmpty()) del_r.x -| 10 else row.right() -| 12;
            const item_idx = start + slot;

            if (item_idx < bm_count) {
                const bm = ctrl.annotations.bookmarks[item_idx];
                ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
                ui_gfx.drawIcon(ctx.surf, .bookmark, row.x +| 12, row.y +| 12, 22, ctx.theme.ink, ctx.theme.surface);
                var loc_buf: [32]u8 = undefined;
                var lw = ui_gfx.fmt.SliceWriter.init(&loc_buf);
                lw.writeSlice("Ch.");
                lw.writeUint(@as(u32, bm.chapter_index) + 1);
                lw.writeSlice(" p.");
                lw.writeUint(@as(u64, bm.page_index) + 1);
                const loc_w: u16 = @min(126, row.w / 3);
                ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 40, row.y +| 10, loc_w, 26), ctx.font(.caption), lw.written(), false, ctx.theme.border_strong, ctx.theme.bg);
                const lbl_x = row.x +| 14;
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.body),
                    Rect.init(lbl_x, row.y +| 44, content_right -| lbl_x, 28),
                    if (bm.label().len > 0) bm.label() else "Bookmark",
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
            } else {
                const hl = ctrl.annotations.highlights[item_idx - bm_count];
                ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
                ctx.surf.fillRect(Rect.init(row.x +| 4, row.y +| 8, 5, row.h -| 16), ctx.theme.accent);
                const badge_w: u16 = @min(88, row.w / 4);
                ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 16, row.y +| 8, badge_w, 24), ctx.font(.caption), hl.color.name(), true, ctx.theme.accent, ctx.theme.accent_fg);
                var loc_buf: [32]u8 = undefined;
                var lw = ui_gfx.fmt.SliceWriter.init(&loc_buf);
                lw.writeSlice("Ch.");
                lw.writeUint(@as(u32, hl.locator.chapter_index) + 1);
                lw.writeSlice(" p.");
                lw.writeUint(@as(u64, hl.locator.page_index) + 1);
                const q_x = row.x +| 24 +| badge_w;
                if (content_right > q_x + 12) {
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(q_x, row.y +| 10, content_right -| q_x, 22), lw.written(), .left, ctx.theme.muted, ctx.theme.surface);
                }
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.book_body),
                    Rect.init(row.x +| 16, row.y +| 36, content_right -| (row.x +| 16), 24),
                    hl.quote(),
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
                if (hl.note_len > 0) {
                    var note_buf: [128]u8 = undefined;
                    var nw = ui_gfx.fmt.SliceWriter.init(&note_buf);
                    nw.writeSlice("Note: ");
                    nw.writeSlice(hl.note());
                    ui_gfx.drawTextAligned(
                        ctx.surf,
                        ctx.font(.caption),
                        Rect.init(row.x +| 16, row.y +| 60, content_right -| (row.x +| 16), 18),
                        nw.written(),
                        .left,
                        ctx.theme.muted,
                        ctx.theme.surface,
                    );
                }
            }
            if (!del_r.isEmpty()) {
                ui_gfx.drawPill(ctx.surf, del_r, ctx.font(.caption), "Del", false, ctx.theme.border_strong, ctx.theme.bg);
            }
            ops += 5;
        }
    }
    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, page, total_pages);
    ops += render_mod.drawPaginationFooter(ctx, lo.footer, lo.prev_pill, lo.page_label, lo.next_pill, page, total_pages);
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
    const pill_font = if (w >= 720) ctx.font(.body) else ctx.font(.caption);

    // Header bar.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header_title, "Reading Settings", .left, ctx.theme.ink, ctx.theme.surface);
    ops += 4;

    // 3-Tab navigation bar (Typography | Layout | Display).
    ctx.surf.fillRect(lo.tab_bar, ctx.theme.bg);
    ctx.surf.hline(0, lo.tab_bar.bottom() -| 1, w, ctx.theme.border);
    const tabs = [_]layout_mod.SettingsTab{ .typography, .layout, .display };
    for (tabs, lo.tab_pills) |tab, r| {
        if (r.isEmpty()) continue;
        const active = ctrl.settings_tab == tab;
        ui_gfx.drawPill(ctx.surf, r, pill_font, tab.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 1;
    }

    ops += switch (ctrl.settings_tab) {
        .typography => renderSettingsTypographyTab(ctrl, ctx, lo, pill_font),
        .layout => renderSettingsLayoutTab(ctrl, ctx, lo, pill_font),
        .display => renderSettingsDisplayTab(ctrl, ctx, lo, pill_font),
    };
    return render_mod.finishStats(ctx, ops);
}

fn renderSettingsTypographyTab(
    ctrl: *const ReaderController,
    ctx: RenderCtx,
    lo: layout_mod.SettingsLayout,
    pill_font: ui_gfx.FontId,
) u32 {
    var ops: u32 = 0;
    const s = ctrl.settings;
    var val_buf: [96]u8 = undefined;

    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.typo_label, "FONT FAMILY", .left, ctx.theme.muted, ctx.theme.bg);
    const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
    for (fonts, lo.font_pills) |fam, r| {
        if (r.isEmpty()) continue;
        const active = s.font_family == fam;
        ui_gfx.drawPill(ctx.surf, r, pill_font, fam.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 1;
    }

    var sw = ui_gfx.fmt.SliceWriter.init(&val_buf);
    sw.writeUint(s.font_size_pt);
    sw.writeSlice(" pt");
    ops += drawStepperRow(ctx, lo.font_size_row, "Font Size", sw.written(), pill_font, s.font_size_pt <= settings_mod.step_font_size_min_pt, s.font_size_pt >= settings_mod.step_font_size_max_pt);

    if (!lo.bold_row.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.bold_row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.bold_label, "Bold Contrast", .left, ctx.theme.ink, ctx.theme.surface);
        if (!lo.bold_toggle.isEmpty()) {
            drawUniformToggle(ctx.surf, lo.bold_toggle.x, lo.bold_toggle.y, s.font_bold, ctx.theme.accent, ctx.theme.bg);
        }
        ops += 3;
    }

    // Compact live rendered 2-paragraph prose preview matching real indent, margins, and smart quotes.
    if (!lo.preview_card.isEmpty() and !lo.preview_body.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.preview_card, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border_strong, ctx.theme.card_elevation);
        var hw = ui_gfx.fmt.SliceWriter.init(&val_buf);
        hw.writeSlice(s.font_family.label());
        hw.writeByte(' ');
        hw.writeUint(s.font_size_pt);
        hw.writeSlice("pt \xC2\xB7 ");
        hw.writeUint(s.line_spacing_pct);
        hw.writeSlice("% \xC2\xB7 ");
        hw.writeSlice(s.text_align.label());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.preview_card.x +| 18, lo.preview_card.y +| 12, lo.preview_card.w -| 36, 22), hw.written(), .left, ctx.theme.muted, ctx.theme.bg);
        ui_gfx.drawRule(ctx.surf, lo.preview_card.x +| 18, lo.preview_card.y +| 38, lo.preview_card.w -| 36, ctx.theme.border, false);

        const body_font = epub_mod.bodyFontForSettings(s.font_family, s.font_size_pt, s.font_bold);
        const pad_x: u16 = @min(s.margins.left / 3, lo.preview_body.w / 5);
        const box = lo.preview_body.insetXY(pad_x, 0);
        const pm = epub_mod.proseMetricsEx(box.w, body_font, s.font_size_pt, s.line_spacing_pct, s.para_spacing_px);
        const is_mono = s.font_family == .monospace;
        const is_justified = s.isJustified();

        const sample_xhtml =
            "<p>&ldquo;What is the use of a book,&rdquo; thought Alice, &ldquo;without pictures or conversations?&rdquo; Crisp ink, balanced margins, and calm rhythm let every page breathe naturally.</p>" ++
            "<p>She paused&mdash;adjusting typeface, size, or spacing&mdash;and watched &lsquo;living prose&rsquo; reflow cleanly on E-Paper.</p>";
        const vp_w_for_box: u16 = if (box.w >= 576) box.w +| 64 else if (box.w >= 160) box.w +| 40 else box.w +| (box.w / 4);
        const preview_cfg = epub_mod.ReflowConfig{
            .viewport_w = vp_w_for_box,
            .viewport_h = box.h +| 96,
            .margins = .{ .top = 0, .bottom = 0, .left = 0, .right = 0 },
            .font_size_pt = s.font_size_pt,
            .line_spacing_pct = s.line_spacing_pct,
            .para_spacing_px = s.para_spacing_px,
            .font = body_font,
            .monospace = is_mono,
            .font_bold = s.font_bold,
            .first_line_indent_px = pm.indent_px,
            .heading_reserve_px = 0,
            .initial_indent = true,
        };
        const PreviewCollector = struct {
            lines: [14]epub_mod.ReflowLine = @splat(.{}),
            count: usize = 0,
            fn onLine(raw: *anyopaque, ln: *const epub_mod.ReflowLine) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (self.count < self.lines.len) {
                    self.lines[self.count] = ln.*;
                    self.count += 1;
                }
            }
        };
        var col = PreviewCollector{};
        _ = epub_mod.streamReflowXhtml(sample_xhtml, preview_cfg, .{ .ctx = &col, .emit_fn = PreviewCollector.onLine });

        var y: u16 = box.y;
        const lh = ui_gfx.lineHeight(body_font);
        const y_lim: u32 = @as(u32, box.y) + box.h;
        for (col.lines[0..col.count], 0..) |*ln, li| {
            if (@as(u32, y) + lh > y_lim) break;
            const txt = ln.text();
            const ind: u16 = if (ln.is_indented) pm.indent_px else 0;
            const lx: u16 = box.x +| ind;
            const lw: u16 = @max(box.w -| ind, 16);
            if (is_justified and !ln.is_paragraph_end) {
                render_mod.drawJustifiedLine(ctx.surf, body_font, lx, y, lw, txt, ctx.theme.ink, ctx.theme.bg, (li & 1) == 1, is_mono, s.font_bold);
            } else {
                render_mod.drawProseRun(ctx.surf, body_font, lx, y, txt, ctx.theme.ink, ctx.theme.bg, is_mono, s.font_bold);
            }
            y +|= pm.line_step;
            if (ln.is_paragraph_end) y +|= pm.para_gap;
            ops += 1;
        }
        ops += 3;
    }
    return ops;
}

fn renderSettingsLayoutTab(
    ctrl: *const ReaderController,
    ctx: RenderCtx,
    lo: layout_mod.SettingsLayout,
    pill_font: ui_gfx.FontId,
) u32 {
    var ops: u32 = 0;
    const s = ctrl.settings;
    var val_buf: [80]u8 = undefined;

    if (!lo.margin_preset_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.margin_preset_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.margin_preset_card.x +| 14, lo.margin_preset_card.y +| 8, lo.margin_preset_card.w -| 28, 22), "MARGIN PRESETS", .left, ctx.theme.muted, ctx.theme.surface);
        const presets = [_]settings_mod.MarginPreset{ .narrow, .balanced, .wide };
        const matched = s.matchingMarginPreset();
        const wide_labels = lo.viewport.w >= 720;
        for (presets, lo.margin_preset_pills) |preset, r| {
            if (r.isEmpty()) continue;
            const active = matched != null and matched.? == preset;
            const lbl = if (wide_labels) preset.detailLabel() else preset.label();
            ui_gfx.drawPill(ctx.surf, r, pill_font, lbl, active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        ops += 2;
    }

    ops += drawStepperRow(ctx, lo.margin_h_row, "Left / Right Margin", fmtPx(&val_buf, s.margins.left), pill_font, s.margins.left <= settings_mod.step_margin_h_min_px, s.margins.left >= settings_mod.step_margin_h_max_px);
    ops += drawStepperRow(ctx, lo.margin_v_row, "Top / Bottom Margin", fmtPx(&val_buf, s.margins.top), pill_font, s.margins.top <= settings_mod.step_margin_v_min_px, s.margins.top >= settings_mod.step_margin_v_max_px);
    ops += drawStepperRow(ctx, lo.line_space_row, "Line Spacing", ui_gfx.fmt.fmtPercent(&val_buf, s.line_spacing_pct), pill_font, s.line_spacing_pct <= settings_mod.step_line_spacing_min_pct, s.line_spacing_pct >= settings_mod.step_line_spacing_max_pct);
    ops += drawStepperRow(ctx, lo.para_gap_row, "Paragraph Gap", fmtPx(&val_buf, s.para_spacing_px), pill_font, s.para_spacing_px <= settings_mod.min_para_spacing_px, s.para_spacing_px >= settings_mod.max_para_spacing_px);

    if (!lo.align_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.align_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.align_card.x +| 14, lo.align_card.y +| 10, lo.align_card.w -| 28, 22), "TEXT ALIGNMENT", .left, ctx.theme.muted, ctx.theme.surface);
        const aligns = [_]settings_mod.TextAlignment{ .justified, .left };
        for (aligns, lo.align_pills) |al, r| {
            if (r.isEmpty()) continue;
            const active = (al == .justified) == s.isJustified();
            ui_gfx.drawPill(ctx.surf, r, pill_font, al.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        ops += 2;
    }

    if (!lo.layout_info_card.isEmpty()) {
        const cfg = epub_mod.ReflowConfig.fromSettings(s, ctrl.engine.viewport_w, ctrl.engine.viewport_h);
        var cw = ui_gfx.fmt.SliceWriter.init(&val_buf);
        cw.writeSlice("Canvas: ");
        cw.writeUint(cfg.contentTextWidth());
        cw.writeSlice(" x ");
        cw.writeUint(cfg.effectiveContentHeight());
        cw.writeSlice(" px  \xC2\xB7  ~");
        cw.writeUint(cfg.linesPerPage());
        cw.writeSlice(" lines/page");
        drawSettingsRow(ctx, lo.layout_info_card, cw.written());
        ops += 2;
    }
    return ops;
}

fn renderSettingsDisplayTab(
    ctrl: *const ReaderController,
    ctx: RenderCtx,
    lo: layout_mod.SettingsLayout,
    pill_font: ui_gfx.FontId,
) u32 {
    var ops: u32 = 0;
    const s = ctrl.settings;
    var val_buf: [64]u8 = undefined;

    if (!lo.gc16_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.gc16_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.gc16_card.x +| 14, lo.gc16_card.y +| 10, lo.gc16_card.w -| 28, 22), "GC16 FULL REFRESH", .left, ctx.theme.muted, ctx.theme.surface);
        const active_idx = s.gc16PresetIndex();
        const gc_labels = [_][]const u8{ "Off", "3", "6", "12", "20" };
        for (gc_labels, lo.gc16_pills, 0..) |lbl, r, i| {
            if (r.isEmpty()) continue;
            const active = i == active_idx;
            ui_gfx.drawPill(ctx.surf, r, pill_font, lbl, active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        ops += 2;
    }

    if (!lo.footer_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.footer_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.footer_card.x +| 14, lo.footer_card.y +| 10, lo.footer_card.w -| 28, 22), "FOOTER", .left, ctx.theme.muted, ctx.theme.surface);
        const fstyles = [_]settings_mod.FooterStyle{ .full, .compact, .hidden };
        const active_fs = s.effectiveFooterStyle();
        for (fstyles, lo.footer_pills) |fs, r| {
            if (r.isEmpty()) continue;
            const active = fs == active_fs;
            ui_gfx.drawPill(ctx.surf, r, pill_font, fs.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        ops += 2;
    }

    if (!lo.status_bar_row.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.status_bar_row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.status_bar_label, "Status Bar", .left, ctx.theme.ink, ctx.theme.surface);
        const sb_labels = [_][]const u8{ "Show", "Hide" };
        for (sb_labels, lo.status_bar_pills, 0..) |lbl, r, i| {
            if (r.isEmpty()) continue;
            const active = (i == 0) == s.show_status_bar;
            ui_gfx.drawPill(ctx.surf, r, pill_font, lbl, active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        ops += 2;
    }

    if (!lo.tap_zone_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.tap_zone_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.tap_zone_card.x +| 14, lo.tap_zone_card.y +| 10, lo.tap_zone_card.w -| 28, 22), "TAP ZONES", .left, ctx.theme.muted, ctx.theme.surface);
        const zones = [_]settings_mod.TapZoneLayout{ .standard, .one_hand_left, .one_hand_right, .edges_only };
        const tz_font = if (lo.viewport.w >= 780) pill_font else ctx.font(.caption);
        for (zones, lo.tap_zone_pills) |z, r| {
            if (r.isEmpty()) continue;
            const active = s.tap_zone_layout == z;
            ui_gfx.drawPill(ctx.surf, r, tz_font, z.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.tap_zone_diagram.isEmpty()) {
            ops += drawTapZoneDiagram(ctx, lo.tap_zone_diagram, s.tap_zone_layout);
        }
        ops += 2;
    }

    if (!lo.rtl_row.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.rtl_row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.rtl_label, "RTL Reading", .left, ctx.theme.ink, ctx.theme.surface);
        if (!lo.rtl_toggle.isEmpty()) {
            drawUniformToggle(ctx.surf, lo.rtl_toggle.x, lo.rtl_toggle.y, s.rtl_default, ctx.theme.accent, ctx.theme.bg);
        }
        ops += 3;
    }

    if (!lo.frontlight_card.isEmpty() and !lo.bright_slider.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.frontlight_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.frontlight_card.x +| 14, lo.frontlight_card.y +| 10, lo.frontlight_card.w -| 28, 22), "FRONTLIGHT", .left, ctx.theme.muted, ctx.theme.surface);

        ui_gfx.drawIcon(ctx.surf, .sun, lo.frontlight_card.x +| 14, lo.bright_label.y +| 3, 20, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, pill_font, lo.bright_label, "Bright", .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawSlider(ctx.surf, lo.bright_slider, s.frontlight.brightness_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.track);
        const bp_txt = ui_gfx.fmt.fmtPercent(&val_buf, s.frontlight.brightness_pct);
        ui_gfx.drawTextAligned(ctx.surf, pill_font, lo.bright_val, bp_txt, .left, ctx.theme.ink, ctx.theme.surface);

        ui_gfx.drawIcon(ctx.surf, .warmth, lo.frontlight_card.x +| 14, lo.warm_label.y +| 3, 20, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, pill_font, lo.warm_label, "Warm", .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawSlider(ctx.surf, lo.warm_slider, s.frontlight.warmth_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.track);
        const wp_txt = ui_gfx.fmt.fmtPercent(&val_buf, s.frontlight.warmth_pct);
        ui_gfx.drawTextAligned(ctx.surf, pill_font, lo.warm_val, wp_txt, .left, ctx.theme.muted, ctx.theme.surface);
        ops += 10;
    }
    return ops;
}

fn drawTapZoneDiagram(ctx: RenderCtx, rect: Rect, layout: settings_mod.TapZoneLayout) u32 {
    if (rect.w < 120 or rect.h < 36) return 0;
    const rad: u16 = 6;
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 1, ctx.theme.border_strong);

    const top_h: u16 = @min(@max(rect.h / 4, 14), 20);
    const top_bar = Rect.init(rect.x +| 2, rect.y +| 2, rect.w -| 4, top_h);
    ctx.surf.fillRect(top_bar, ctx.theme.surface);
    ctx.surf.hline(rect.x +| 1, top_bar.bottom(), rect.w -| 2, ctx.theme.border);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), top_bar, "MENU", .center, ctx.theme.muted, ctx.theme.surface);

    const body_y = top_bar.bottom() +| 1;
    const body_h = rect.bottom() -| (body_y +| 2);
    const body_w = rect.w -| 4;
    if (body_h < 14 or body_w < 90) return 2;

    const ZoneSpec = struct { pct: u16, label: []const u8, filled: bool, shaded: bool };
    const specs: [3]ZoneSpec = switch (layout) {
        .standard => .{
            .{ .pct = 30, .label = "PREV", .filled = false, .shaded = false },
            .{ .pct = 40, .label = "MENU", .filled = false, .shaded = true },
            .{ .pct = 30, .label = "NEXT", .filled = true, .shaded = false },
        },
        .left_handed => .{
            .{ .pct = 45, .label = "NEXT", .filled = true, .shaded = false },
            .{ .pct = 30, .label = "PREV", .filled = false, .shaded = false },
            .{ .pct = 25, .label = "MENU", .filled = false, .shaded = true },
        },
        .one_hand_right => .{
            .{ .pct = 25, .label = "MENU", .filled = false, .shaded = true },
            .{ .pct = 30, .label = "PREV", .filled = false, .shaded = false },
            .{ .pct = 45, .label = "NEXT", .filled = true, .shaded = false },
        },
        .edges_only => .{
            .{ .pct = 20, .label = "PREV", .filled = false, .shaded = false },
            .{ .pct = 60, .label = "MENU", .filled = false, .shaded = true },
            .{ .pct = 20, .label = "NEXT", .filled = true, .shaded = false },
        },
    };

    var zx: u16 = rect.x +| 2;
    const right_lim: u16 = rect.x +| 2 +| body_w;
    for (specs, 0..) |sp, idx| {
        const zw: u16 = if (idx == 2) right_lim -| zx else @intCast((@as(u32, body_w) * sp.pct) / 100);
        const zr = Rect.init(zx, body_y, zw, body_h);
        const bg = if (sp.filled) ctx.theme.accent else if (sp.shaded) ctx.theme.surface else ctx.theme.bg;
        const fg = if (sp.filled) ctx.theme.accent_fg else if (sp.shaded) ctx.theme.muted else ctx.theme.ink;
        ctx.surf.fillRect(zr, bg);
        if (idx > 0) ctx.surf.vline(zx, body_y, body_h, ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), zr, sp.label, .center, fg, bg);
        zx +|= zw;
    }
    return 5;
}

fn fmtPx(buf: []u8, val: u64) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    w.writeUint(val);
    w.writeSlice(" px");
    return w.written();
}

/// Uniform toggle switch with identical 15px knob radius in both ON and OFF states.
fn drawUniformToggle(surf: *ui_gfx.Surface, x: u16, y: u16, on: bool, fg: ui_gfx.Color, bg: ui_gfx.Color) void {
    const r = Rect.init(x, y, 96, 44);
    if (on) {
        ui_gfx.fillRoundedRect(surf, r, 22, fg);
    } else {
        ui_gfx.fillRoundedRect(surf, r, 22, bg);
        ui_gfx.strokeRoundedRect(surf, r, 22, 2, fg);
    }
    ui_gfx.fillCircleAA(surf, @as(i32, x) + (if (on) @as(i32, 72) else 24), @as(i32, y) + 22, 15, if (on) bg else fg, if (on) fg else bg);
}

fn drawStepperBtn(ctx: RenderCtx, rect: Rect, symbol: []const u8, disabled: bool) void {
    if (rect.isEmpty()) return;
    const rad = @min(ctx.theme.radius_pill, rect.h / 2);
    const border_col = if (disabled) ctx.theme.border else ctx.theme.border_strong;
    const txt_col = if (disabled) ctx.theme.muted else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, border_col);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), rect, symbol, .center, txt_col, ctx.theme.bg);
}

/// Symmetric stepper row: both `(-)` and `(+)` are outlined and dim only at min/max bounds.
fn drawStepperRow(ctx: RenderCtx, row: layout_mod.StepperRow, title: []const u8, val_txt: []const u8, font_id: ui_gfx.FontId, at_min: bool, at_max: bool) u32 {
    if (row.card.isEmpty()) return 0;
    ui_gfx.drawCardElevated(ctx.surf, row.card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
    ui_gfx.drawTextAligned(ctx.surf, font_id, row.label, title, .left, ctx.theme.ink, ctx.theme.surface);
    drawStepperBtn(ctx, row.dec_pill, "-", at_min);
    ui_gfx.drawTextAligned(ctx.surf, font_id, row.value, val_txt, .center, ctx.theme.ink, ctx.theme.surface);
    drawStepperBtn(ctx, row.inc_pill, "+", at_max);
    return 5;
}

pub fn renderSyncModalCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 120 or h < 200) return render_mod.finishStats(ctx, ops);

    const lan_active = ctrl.sync.lan_drop.status != .stopped;
    const lo = layout_mod.SyncLayout.compute(w, h, lan_active);
    ctx.surf.fillRect(lo.hdr.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.hdr.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.hdr.back_pill, .back, "Back", false, ctx.font(.body));
    const icon_x = lo.hdr.back_pill.right() +| 14;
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

    var buf: [96]u8 = undefined;

    // LAN Drop card + Start/Stop interactive action button.
    if (!lo.lan_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.lan_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border_strong, 1);
        const lan_txt = if (lan_active) blk: {
            var lw = ui_gfx.fmt.SliceWriter.init(&buf);
            lw.writeSlice("LAN Drop: ");
            lw.writeSlice(@tagName(ctrl.sync.lan_drop.status));
            lw.writeSlice("  Port ");
            lw.writeUint(ctrl.sync.lan_drop.port);
            lw.writeSlice("  PIN ");
            lw.writeUint(ctrl.sync.lan_drop.pin_code);
            break :blk lw.written();
        } else "LAN Drop: Stopped";
        const text_right = if (!lo.lan_btn.isEmpty()) lo.lan_btn.x -| 10 else lo.lan_card.right() -| 18;
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(lo.lan_card.x +| 16, lo.lan_card.y +| 16, text_right -| (lo.lan_card.x +| 16), 30),
            lan_txt,
            .left,
            if (lan_active) ctx.theme.ink else ctx.theme.muted,
            ctx.theme.surface,
        );
        if (!lo.lan_btn.isEmpty()) {
            const btn_lbl = if (lan_active) (if (lo.lan_btn.w >= 148) "Stop LAN Drop" else "Stop") else (if (lo.lan_btn.w >= 148) "Start LAN Drop" else "Start");
            ui_gfx.drawPill(ctx.surf, lo.lan_btn, ctx.font(.caption), btn_lbl, lan_active, if (lan_active) ctx.theme.accent else ctx.theme.border_strong, if (lan_active) ctx.theme.accent_fg else ctx.theme.bg);
        }
        if (lan_active) {
            const lan_pct: u16 = @as(u16, ctrl.sync.lan_drop.active_transfer.progressPercent()) * 10;
            ui_gfx.drawProgressBar(ctx.surf, Rect.init(lo.lan_card.x +| 16, lo.lan_card.bottom() -| 28, lo.lan_card.w -| 32, 12), lan_pct, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
            ops += 1;
        }
        ops += 3;
    }

    // USB-MSC & KOSync status card + Sync Now / Rescan Library buttons.
    if (!lo.usb_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.usb_card, ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border, 1);
        const usb_label = switch (ctrl.sync.usb_msc.state) {
            .disconnected => "Not connected",
            .host_mounted_locked => "Mounted by host",
            .unmounted_needs_rescan => "Rescan pending",
            .scanning => "Scanning",
            .ready => "Ready",
        };
        var uw = ui_gfx.fmt.SliceWriter.init(&buf);
        uw.writeSlice("USB: ");
        uw.writeSlice(usb_label);
        if (ctrl.sync.kosync.dirty_count > 0) {
            uw.writeSlice("   Queued: ");
            uw.writeUint(ctrl.sync.kosync.dirty_count);
        } else {
            uw.writeSlice("   KOSync: Ready");
        }
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.usb_card.x +| 16, lo.usb_card.y +| 14, lo.usb_card.w -| 32, 30), uw.written(), .left, ctx.theme.ink, ctx.theme.surface);
        if (!lo.kosync_btn.isEmpty()) {
            const klbl = if (lo.kosync_btn.w >= 170) "Sync Now (KOSync)" else "Sync Now";
            ui_gfx.drawPill(ctx.surf, lo.kosync_btn, ctx.font(.caption), klbl, true, ctx.theme.accent, ctx.theme.accent_fg);
        }
        if (!lo.rescan_btn.isEmpty()) {
            const rlbl = if (lo.rescan_btn.w >= 148) "Rescan Library" else "Rescan";
            ui_gfx.drawPill(ctx.surf, lo.rescan_btn, ctx.font(.caption), rlbl, false, ctx.theme.border_strong, ctx.theme.bg);
        }
        ops += 4;
    }

    // OPDS 1.2 feed header + Refresh OPDS button + entries.
    if (!lo.opds_header.isEmpty()) {
        const feed_hdr = if (ctrl.sync.opds.feedTitle().len > 0) ctrl.sync.opds.feedTitle() else "OPDS CATALOG";
        const hdr_right = if (!lo.opds_refresh_btn.isEmpty()) lo.opds_refresh_btn.x -| 10 else lo.opds_header.right();
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.opds_header.x, lo.opds_header.y +| 8, hdr_right -| lo.opds_header.x, 24), feed_hdr, .left, ctx.theme.muted, ctx.theme.bg);
        if (!lo.opds_refresh_btn.isEmpty()) {
            ui_gfx.drawPill(ctx.surf, lo.opds_refresh_btn, ctx.font(.caption), "Refresh OPDS", false, ctx.theme.border_strong, ctx.theme.bg);
        }
        ui_gfx.drawRule(ctx.surf, lo.opds_header.x, lo.opds_header.bottom() +| 4, lo.opds_header.w, ctx.theme.border, false);
        ops += 3;
    }

    if (!lo.opds_list.isEmpty()) {
        var y: u16 = lo.opds_list.y;
        const bx = lo.opds_list.x;
        const card_w = lo.opds_list.w;
        const y_lim: u32 = @as(u32, lo.opds_list.y) + lo.opds_list.h;
        if (ctrl.sync.opds.entry_count == 0) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(bx +| 4, y, card_w -| 8, 28), "No catalog entries", .left, ctx.theme.muted, ctx.theme.bg);
            ops += 1;
        } else {
            for (ctrl.sync.opds.entries[0..ctrl.sync.opds.entry_count]) |entry| {
                if (@as(u32, y) + 64 > y_lim) break;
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
    }

    if (ctrl.statusNotice().len > 0 and w > 64 and h > 160) {
        const toast = Rect.init(24, h -| 60, w -| 48, 44);
        ui_gfx.drawCardElevated(ctx.surf, toast, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), toast.insetXY(14, 6), ctrl.statusNotice(), .center, ctx.theme.ink, ctx.theme.surface);
        ops += 2;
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
        var lw = ui_gfx.fmt.SliceWriter.init(&buf);
        lw.writeSlice("Local: p.");
        lw.writeUint(@as(u64, conf.local.page_index) + 1);
        lw.writeSlice(" (");
        lw.writeUint(conf.local.progress_permille / 10);
        lw.writeSlice("%) - ");
        lw.writeSlice(conf.local.deviceName());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.local_card.insetXY(14, 12), lw.written(), .left, ctx.theme.ink, ctx.theme.surface);

        ui_gfx.drawCardElevated(ctx.surf, lo.remote_card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 0);
        var rw = ui_gfx.fmt.SliceWriter.init(&buf);
        rw.writeSlice("Remote: p.");
        rw.writeUint(@as(u64, conf.remote.page_index) + 1);
        rw.writeSlice(" (");
        rw.writeUint(conf.remote.progress_permille / 10);
        rw.writeSlice("%) - ");
        rw.writeSlice(conf.remote.deviceName());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.remote_card.insetXY(14, 12), rw.written(), .left, ctx.theme.ink, ctx.theme.surface);
        ops += 4;
    }

    const btn_font = if (lo.keep_local_pill.w >= 170) ctx.font(.body) else ctx.font(.caption);
    var kl_buf: [32]u8 = undefined;
    var klw = ui_gfx.fmt.SliceWriter.init(&kl_buf);
    klw.writeSlice(if (lo.keep_local_pill.w >= 180) "Keep Local (p." else "Local p.");
    klw.writeUint(@as(u64, conf.local.page_index) + 1);
    if (lo.keep_local_pill.w >= 180) klw.writeByte(')');

    var ur_buf: [32]u8 = undefined;
    var urw = ui_gfx.fmt.SliceWriter.init(&ur_buf);
    urw.writeSlice(if (lo.use_remote_pill.w >= 180) "Use Remote (p." else "Remote p.");
    urw.writeUint(@as(u64, conf.remote.page_index) + 1);
    if (lo.use_remote_pill.w >= 180) urw.writeByte(')');

    ui_gfx.drawPill(ctx.surf, lo.keep_local_pill, btn_font, klw.written(), false, ctx.theme.border_strong, ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, lo.cancel_pill, btn_font, "Cancel", false, ctx.theme.border_strong, ctx.theme.surface);
    ui_gfx.drawPill(ctx.surf, lo.use_remote_pill, btn_font, urw.written(), true, ctx.theme.accent, ctx.theme.accent_fg);
    ops += 3;
    return render_mod.finishStats(ctx, ops);
}

pub fn renderInBookSearchCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.InBookSearchLayout.compute(w, h, ctrl.isKeyboardOpen());
    ctx.surf.fillRect(lo.hdr.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.hdr.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.hdr.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.hdr.title, "Find in Book", .left, ctx.theme.ink, ctx.theme.surface);

    const hit_count: usize = if (ctrl.book_search) |bs| bs.hit_count else 0;
    if (!lo.hdr.badge_pill.isEmpty()) {
        var hbuf: [32]u8 = undefined;
        var hw = ui_gfx.fmt.SliceWriter.init(&hbuf);
        hw.writeUint(hit_count);
        hw.writeSlice(if (hit_count == 1) " hit" else " hits");
        ui_gfx.drawPill(ctx.surf, lo.hdr.badge_pill, ctx.font(.caption), hw.written(), hit_count > 0, if (hit_count > 0) ctx.theme.accent else ctx.theme.border_strong, if (hit_count > 0) ctx.theme.accent_fg else ctx.theme.surface);
    }
    ops += 5;

    // Query box + Prev / Next match pills.
    if (!lo.query_box.isEmpty()) {
        const rad = @min(ctx.theme.radius_card, lo.query_box.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, lo.query_box, rad, ctx.theme.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.query_box, rad, 2, ctx.theme.border_strong);
        const q = ctrl.inBookQuery();
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            lo.query_box.insetXY(14, 6),
            if (q.len > 0) q else "Tap to search in chapter...",
            .left,
            if (q.len > 0) ctx.theme.ink else ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 2;
    }
    if (!lo.prev_match_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.prev_match_pill, ctx.font(.caption), "< Prev", false, if (hit_count > 0) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
        ops += 1;
    }
    if (!lo.next_match_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.next_match_pill, ctx.font(.caption), "Next >", false, if (hit_count > 0) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
        ops += 1;
    }

    const per = lo.rowsPerPage();
    const total_pages: usize = @max((hit_count + per - 1) / per, 1);
    const page: usize = @min(ctrl.search_page, total_pages - 1);
    const start: usize = page * per;

    if (hit_count == 0) {
        const empty_msg = if (ctrl.inBookQuery().len == 0) "Type a word to search the active chapter" else "No matches found in active chapter";
        if (lo.list_area.h >= 32) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.list_area.x +| 8, lo.list_area.y +| 16, lo.list_area.w -| 16, 32), empty_msg, .left, ctx.theme.muted, ctx.theme.bg);
            ops += 1;
        }
    } else if (ctrl.book_search) |bs| {
        var slot: usize = 0;
        while (slot < per and start + slot < bs.hit_count) : (slot += 1) {
            const row = lo.rowRect(slot) orelse break;
            const hit = &bs.hits[start + slot];
            const active = (start + slot == bs.active_hit);
            ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, if (active) ctx.theme.accent else ctx.theme.border, 1);
            var pbuf: [24]u8 = undefined;
            var pw = ui_gfx.fmt.SliceWriter.init(&pbuf);
            pw.writeSlice("p.");
            pw.writeUint(@as(u64, hit.page_index) + 1);
            const pg_w: u16 = @min(72, row.w / 4);
            ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 10, row.y +| 16, pg_w, 30), ctx.font(.caption), pw.written(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            const sx = row.x +| pg_w +| 20;
            if (row.right() > sx + 12) {
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(sx, row.y +| 12, row.right() -| (sx +| 10), row.h -| 24), hit.snippet(), .left, ctx.theme.ink, ctx.theme.surface);
            }
            ops += 3;
        }
    }

    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, page, total_pages);
    if (!lo.footer.isEmpty()) {
        ops += render_mod.drawPaginationFooter(ctx, lo.footer, lo.prev_page_pill, lo.page_label, lo.next_page_pill, page, total_pages);
    }
    return render_mod.finishStats(ctx, ops);
}

fn drawSettingsRow(ctx: RenderCtx, rect: Rect, text: []const u8) void {
    if (rect.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, rect, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), rect.insetXY(16, 8), text, .left, ctx.theme.ink, ctx.theme.surface);
}

pub fn drawBookActionSheetCtx(ctrl: *const ReaderController, ctx: RenderCtx) u32 {
    if (!ctrl.book_sheet.visible) return 0;
    const book = ctrl.shelf.findBook(ctrl.book_sheet.book_id) orelse return 0;
    const lo = layout_mod.BookActionSheetLayout.compute(ctx.surf.width(), ctx.surf.height(), ctrl.book_sheet.showing_info);
    if (lo.sheet.isEmpty()) return 0;

    var ops: u32 = 0;
    ui_gfx.drawCardElevated(ctx.surf, lo.sheet, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border_strong, 3);
    ui_gfx.fillRoundedRect(ctx.surf, lo.header, @min(ctx.theme.radius_card, 12), ctx.theme.surface);
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.title, book.title(), .left, ctx.theme.ink, ctx.theme.surface);
    var sub_buf: [96]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&sub_buf);
    sw.writeSlice(book.author());
    sw.writeSlice(" \xC2\xB7 ");
    sw.writeSlice(book.format.badge());
    sw.writeSlice(" \xC2\xB7 ");
    sw.writeUint(book.progressPercent());
    sw.writeByte('%');
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.subtitle, sw.written(), .left, ctx.theme.muted, ctx.theme.surface);
    ops += 5;

    if (ctrl.book_sheet.confirming_delete) {
        var msg_buf: [160]u8 = undefined;
        var mw = ui_gfx.fmt.SliceWriter.init(&msg_buf);
        mw.writeSlice("Delete '");
        mw.writeSlice(book.title());
        mw.writeSlice("'?\nThis removes the book from your library.");
        _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), lo.info_body, mw.written(), .left, ctx.theme.ink, ctx.theme.bg, 6);
        ui_gfx.drawPill(ctx.surf, lo.confirm_cancel_pill, ctx.font(.body), "Cancel", false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, lo.confirm_delete_pill, ctx.font(.body), "Confirm Delete", true, ctx.theme.accent, ctx.theme.accent_fg);
        ops += 3;
    } else if (!ctrl.book_sheet.showing_info) {
        const is_bm = ctrl.annotations.isPageBookmarked(book.id, book.current_page);
        const labels = [_][]const u8{
            "Open",
            if (is_bm) "Remove Bookmark" else "Bookmark",
            "Info",
            "Delete",
        };
        for (labels, lo.action_pills, 0..) |lbl, r, idx| {
            if (r.isEmpty()) continue;
            const filled = (idx == 0);
            ui_gfx.drawPill(ctx.surf, r, ctx.font(.body), lbl, filled, if (filled) ctx.theme.accent else ctx.theme.border_strong, if (filled) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
    } else {
        var info_buf: [192]u8 = undefined;
        const size_kb = (book.file_size_bytes +| 1023) / 1024;
        const path_str = if (book.path_len > 0) book.path() else "Local";
        var iw = ui_gfx.fmt.SliceWriter.init(&info_buf);
        iw.writeSlice("Format: ");
        iw.writeSlice(book.format.badge());
        iw.writeSlice("\nPages: ");
        iw.writeUint(book.total_pages);
        iw.writeSlice(" (at p.");
        iw.writeUint(@as(u64, book.current_page) + 1);
        iw.writeSlice(")\nProgress: ");
        iw.writeUint(book.progressPercent());
        iw.writeSlice("%\nSize: ");
        iw.writeUint(size_kb);
        iw.writeSlice(" KiB\nPath: ");
        iw.writeSlice(path_str);
        _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), lo.info_body, iw.written(), .left, ctx.theme.ink, ctx.theme.bg, 6);
        ui_gfx.drawPill(ctx.surf, lo.close_pill, ctx.font(.body), "Close", true, ctx.theme.accent, ctx.theme.accent_fg);
        ops += 2;
    }
    return ops;
}

pub fn drawDictActionBarCtx(popup_bounds: Rect, ctx: RenderCtx) u32 {
    const lo = layout_mod.DictActionBarLayout.compute(popup_bounds, ctx.surf.width(), ctx.surf.height());
    if (lo.bar.isEmpty()) return 0;
    ctx.surf.hline(lo.bar.x, lo.bar.y, lo.bar.w, ctx.theme.border);
    const labels = [_][]const u8{ "Highlight", "Note", "Close" };
    for (labels, lo.pills, 0..) |lbl, r, idx| {
        if (r.isEmpty()) continue;
        const filled = (idx == 0);
        ui_gfx.drawPill(ctx.surf, r, ctx.font(.caption), lbl, filled, if (filled) ctx.theme.accent else ctx.theme.border_strong, if (filled) ctx.theme.accent_fg else ctx.theme.bg);
    }
    return 4;
}
