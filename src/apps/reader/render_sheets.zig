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

    // Editorial header band.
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
        var bw_w = ui_gfx.fmt.SliceWriter.init(&cnt_buf);
        bw_w.writeUint(ctrl.annotations.bookmark_count);
        bw_w.writeSlice(" BM  ");
        bw_w.writeUint(ctrl.annotations.highlight_count);
        bw_w.writeSlice(" HL");
        ui_gfx.drawPill(ctx.surf, lo.badge_pill, ctx.font(.caption), bw_w.written(), true, ctx.theme.accent, ctx.theme.accent_fg);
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
            var lw = ui_gfx.fmt.SliceWriter.init(&loc_buf);
            lw.writeSlice("Ch.");
            lw.writeUint(@as(u32, bm.chapter_index) + 1);
            lw.writeSlice(" p.");
            lw.writeUint(@as(u64, bm.page_index) + 1);
            const loc_w: u16 = @min(132, row.w / 3);
            ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 42, row.y +| 9, loc_w, 28), ctx.font(.caption), lw.written(), false, ctx.theme.border_strong, ctx.theme.surface);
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
                    var nw = ui_gfx.fmt.SliceWriter.init(&note_buf);
                    nw.writeSlice("Note: ");
                    nw.writeSlice(hl.note());
                    const note_line = nw.written();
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
    ops += drawStepperRow(ctx, lo.font_size_row, "Font Size", sw.written(), pill_font, s.font_size_pt <= settings_mod.STEP_FONT_SIZE_MIN_PT, s.font_size_pt >= settings_mod.STEP_FONT_SIZE_MAX_PT);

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

    ops += drawStepperRow(ctx, lo.margin_h_row, "Left / Right Margin", fmtPx(&val_buf, s.margins.left), pill_font, s.margins.left <= settings_mod.STEP_MARGIN_H_MIN_PX, s.margins.left >= settings_mod.STEP_MARGIN_H_MAX_PX);
    ops += drawStepperRow(ctx, lo.margin_v_row, "Top / Bottom Margin", fmtPx(&val_buf, s.margins.top), pill_font, s.margins.top <= settings_mod.STEP_MARGIN_V_MIN_PX, s.margins.top >= settings_mod.STEP_MARGIN_V_MAX_PX);
    ops += drawStepperRow(ctx, lo.line_space_row, "Line Spacing", ui_gfx.fmt.fmtPercent(&val_buf, s.line_spacing_pct), pill_font, s.line_spacing_pct <= settings_mod.STEP_LINE_SPACING_MIN_PCT, s.line_spacing_pct >= settings_mod.STEP_LINE_SPACING_MAX_PCT);
    ops += drawStepperRow(ctx, lo.para_gap_row, "Paragraph Gap", fmtPx(&val_buf, s.para_spacing_px), pill_font, s.para_spacing_px <= settings_mod.MIN_PARA_SPACING_PX, s.para_spacing_px >= settings_mod.MAX_PARA_SPACING_PX);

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
    const lan_txt = if (lan_active) blk: {
        var lw = ui_gfx.fmt.SliceWriter.init(&buf);
        lw.writeSlice("LAN Drop: ");
        lw.writeSlice(@tagName(ctrl.sync.lan_drop.status));
        lw.writeSlice("   Port ");
        lw.writeUint(ctrl.sync.lan_drop.port);
        lw.writeSlice("   PIN ");
        lw.writeUint(ctrl.sync.lan_drop.pin_code);
        break :blk lw.written();
    } else "LAN Drop: Not configured";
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
    var uw = ui_gfx.fmt.SliceWriter.init(&buf);
    uw.writeSlice("USB: ");
    uw.writeSlice(usb_label);
    if (ctrl.sync.kosync.dirty_count > 0) {
        uw.writeSlice("   Sync Queued: ");
        uw.writeUint(ctrl.sync.kosync.dirty_count);
    } else {
        uw.writeSlice("   Sync: Not configured");
    }
    const usb_txt = uw.written();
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

    if (!ctrl.book_sheet.showing_info) {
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
