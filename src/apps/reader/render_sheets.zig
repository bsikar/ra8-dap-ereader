//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Stage 4B secondary E-Reader sheets, drawers, and modals for `render.zig`:
//! TOC drawer, Annotations drawer, Reading Settings sheet (typography, frontlight,
//! margins, line spacing, E-Ink refresh mode, live preview), OPDS/LAN/KOSync
//! Sync modal, and KOSync Progress Conflict modal. Zero heap allocation.

const std = @import("std");
const os = @import("fw_os");
const canvas4 = @import("canvas4");
const controller_mod = @import("controller.zig");
const settings_mod = @import("settings.zig");
const render_mod = @import("render.zig");

const ReaderController = controller_mod.ReaderController;
const Painter = render_mod.Painter;
const ThemeMode = render_mod.ThemeMode;
const RenderStats = render_mod.RenderStats;

pub fn renderTocDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    if (ctrl.engine.book_open) {
        render_mod.drawReadingContents(&p, ctrl);
    }

    const w = p.width();
    const h = p.height();
    if (w < 64 or h < 96) return p.stats;

    const drawer_w: u16 = @intCast(@min(@max((@as(u32, w) * 3) / 5, 280), @as(u32, w)));
    const drawer_x: u16 = if (ctrl.engine.rtl_active) (w - drawer_w) else 0;
    const drawer = os.Rect.init(drawer_x, 0, drawer_w, h);

    // Subtle Bayer shadow strip along the exposed drawer edge.
    const sh_w: u16 = 14;
    if (!ctrl.engine.rtl_active and @as(u32, drawer_x) + @as(u32, drawer_w) + sh_w <= w) {
        const s0: u8 = if (mode == .dark) 24 else 168;
        const s1: u8 = if (mode == .dark) 0 else 255;
        p.drawGradientBand(os.Rect.init(drawer_x + drawer_w, 0, sh_w, h), s0, s1, false);
    } else if (ctrl.engine.rtl_active and drawer_x >= sh_w) {
        const s0: u8 = if (mode == .dark) 0 else 255;
        const s1: u8 = if (mode == .dark) 24 else 168;
        p.drawGradientBand(os.Rect.init(drawer_x - sh_w, 0, sh_w, h), s0, s1, false);
    }

    p.fillRect(drawer, p.palette.bg);
    p.strokeRect(drawer, 2, p.palette.border_strong);

    // Editorial header band (y = 0..59).
    p.fillRect(os.Rect.init(drawer.x + 2, 2, drawer.w -| 4, 57), p.palette.surface);
    p.drawIcon(.toc, drawer.x + 18, 16, 26, p.palette.fg, p.palette.surface);
    p.drawTextAligned(
        os.Rect.init(drawer.x + 54, 12, drawer.w -| 168, 36),
        "Contents",
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );
    var ch_cnt_buf: [24]u8 = undefined;
    const ch_cnt = std.fmt.bufPrint(&ch_cnt_buf, "{d} ch", .{ctrl.engine.toc_count}) catch "";
    if (drawer.w >= 240) {
        p.drawPillProp(drawer.x + drawer.w -| 104, 15, 86, 30, ch_cnt, false, 1);
    }
    p.drawHLine(drawer.x + 2, 59, drawer.w -| 4, p.palette.border_strong);

    // Chapter rows starting at exact y = 72, pitch = 54px (matches controller.zig).
    var y: u16 = 72;
    if (ctrl.engine.toc_count == 0) {
        p.drawTextAligned(
            os.Rect.init(drawer.x + 24, y + 12, drawer.w -| 48, 32),
            "No chapters available",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 2, .aa = true },
        );
    } else {
        for (ctrl.engine.toc[0..ctrl.engine.toc_count]) |entry| {
            if (@as(u32, y) + 54 > h -| 12) break;
            const active = entry.chapter_index == ctrl.engine.current_chapter;
            const row = os.Rect.init(drawer.x + 14, y, drawer.w -| 28, 48);
            const row_bg = if (active) p.palette.badge_bg else p.palette.bg;
            const text_color = if (active) p.palette.badge_fg else p.palette.fg;
            const page_color = if (active) p.palette.badge_fg else p.palette.fg_muted;

            if (active) {
                p.fillRoundedRect(row.x, row.y, row.w, row.h, 10, p.palette.badge_bg);
            } else {
                p.drawHLine(row.x + 8, row.y + row.h - 1, row.w -| 16, p.palette.border);
            }

            const indent: u16 = @min(@as(u16, entry.depth) * 20, row.w / 3);
            const tx: u16 = row.x + 14 + indent;
            const pg_col_w: u16 = 84;
            const title_w: u16 = row.w -| (indent + pg_col_w + 24);

            p.drawTextAligned(
                os.Rect.init(tx, row.y + 8, title_w, 32),
                entry.title(),
                .left,
                text_color,
                row_bg,
                .{ .scale = 2, .bold = active, .aa = true },
            );

            var pg_buf: [24]u8 = undefined;
            const pg_txt = std.fmt.bufPrint(&pg_buf, "p.{d}", .{@as(u64, entry.page_index) + 1}) catch "";
            p.drawTextAligned(
                os.Rect.init(row.x + row.w -| (pg_col_w + 10), row.y + 10, pg_col_w, 28),
                pg_txt,
                .right,
                page_color,
                row_bg,
                .{ .scale = 1, .bold = active, .aa = false },
            );
            y += 54;
        }
    }
    return p.stats;
}

pub fn renderAnnotationsDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 80 or h < 120) return p.stats;

    // Header (y = 0..64): < Back pill at x = 16..144.
    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawIconPill(16, 12, 128, 40, .back, "Back", false, 2);
    p.drawTextAligned(
        os.Rect.init(160, 14, w -| 390, 36),
        "Annotations",
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );

    var cnt_buf: [40]u8 = undefined;
    const cnt_txt = std.fmt.bufPrint(&cnt_buf, "{d} BM  {d} HL", .{
        ctrl.annotations.bookmark_count,
        ctrl.annotations.highlight_count,
    }) catch "";
    if (w >= 380) {
        p.drawPillProp(w -| 212, 14, 196, 36, cnt_txt, true, 1);
    }

    var y: u16 = 82;
    p.drawTextAligned(
        os.Rect.init(24, y, w -| 48, 22),
        "BOOKMARKS",
        .left,
        p.palette.fg_muted,
        p.palette.bg,
        .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
    );
    y += 26;
    p.drawRule(24, y, w -| 48, p.palette.border, false);
    y += 12;

    if (ctrl.annotations.bookmark_count == 0) {
        p.drawTextAligned(
            os.Rect.init(28, y, w -| 56, 26),
            "No bookmarks yet. Long-press a page to bookmark.",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 1, .aa = false },
        );
        y += 32;
    } else {
        for (ctrl.annotations.bookmarks[0..ctrl.annotations.bookmark_count]) |bm| {
            if (@as(u32, y) + 52 > h / 2) break;
            const row = os.Rect.init(24, y, w -| 48, 46);
            p.drawCardElevated(row.x, row.y, row.w, row.h, 10, p.palette.surface, p.palette.border, 1);
            p.drawIcon(.bookmark, row.x + 12, row.y + 11, 24, p.palette.fg, p.palette.surface);
            var loc_buf: [32]u8 = undefined;
            const loc = std.fmt.bufPrint(&loc_buf, "Ch.{d} p.{d}", .{
                @as(u32, bm.chapter_index) + 1,
                @as(u64, bm.page_index) + 1,
            }) catch "";
            p.drawPillProp(row.x + 42, row.y + 9, 132, 28, loc, false, 1);
            p.drawTextAligned(
                os.Rect.init(row.x + 186, row.y + 9, row.w -| 198, 28),
                bm.label(),
                .left,
                p.palette.fg,
                p.palette.surface,
                .{ .scale = 2, .aa = true },
            );
            y += 54;
        }
    }

    y += 16;
    if (@as(u32, y) + 60 < h) {
        p.drawTextAligned(
            os.Rect.init(24, y, w -| 48, 22),
            "HIGHLIGHTS & NOTES",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
        );
        y += 26;
        p.drawRule(24, y, w -| 48, p.palette.border, false);
        y += 12;

        if (ctrl.annotations.highlight_count == 0) {
            p.drawTextAligned(
                os.Rect.init(28, y, w -| 56, 26),
                "No highlights saved for this book.",
                .left,
                p.palette.fg_muted,
                p.palette.bg,
                .{ .scale = 1, .aa = false },
            );
        } else {
            for (ctrl.annotations.highlights[0..ctrl.annotations.highlight_count]) |hl| {
                const row_h: u16 = if (hl.note_len > 0) 96 else 64;
                if (@as(u32, y) + @as(u32, row_h) > h -| 16) break;
                const card = os.Rect.init(24, y, w -| 48, row_h);
                p.drawCardElevated(card.x, card.y, card.w, card.h, 10, p.palette.surface, p.palette.border_strong, 1);
                // Left editorial accent bar.
                p.fillRect(os.Rect.init(card.x + 4, card.y + 8, 5, card.h -| 16), p.palette.border_strong);
                p.drawPillProp(card.x + 18, card.y + 10, 104, 26, hl.color.name(), true, 1);
                p.drawTextAligned(
                    os.Rect.init(card.x + 134, card.y + 8, card.w -| 148, 32),
                    hl.quote(),
                    .left,
                    p.palette.fg,
                    p.palette.surface,
                    .{ .scale = 2, .aa = true },
                );
                if (hl.note_len > 0) {
                    var note_buf: [128]u8 = undefined;
                    const note_line = std.fmt.bufPrint(&note_buf, "Note: {s}", .{hl.note()}) catch hl.note();
                    p.drawTextAligned(
                        os.Rect.init(card.x + 20, card.y + 52, card.w -| 36, 30),
                        note_line,
                        .left,
                        p.palette.fg_muted,
                        p.palette.surface,
                        .{ .scale = 2, .aa = true },
                    );
                }
                y += row_h + 12;
            }
        }
    }
    return p.stats;
}

pub fn renderSettingsSheet(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 120 or h < 200) return p.stats;

    // Header (y = 0..64): < Back (x=16..144) & Light/Dark pill (x=w-152..w-16).
    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawIconPill(16, 12, 128, 40, .back, "Back", false, 2);
    p.drawTextAligned(
        os.Rect.init(160, 14, w -| 332, 36),
        "Reading Settings",
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );
    p.drawIconPill(
        w -| 152,
        12,
        136,
        40,
        if (mode == .dark) .moon else .sun,
        if (mode == .dark) "Dark" else "Light",
        true,
        2,
    );

    const s = ctrl.settings;
    const row_w: u16 = w -| 48;
    var val_buf: [80]u8 = undefined;

    // --- Section 1: Typography (y = 84..220; exact hitboxes preserved) ---
    p.drawTextAligned(
        os.Rect.init(24, 84, row_w, 22),
        "TYPOGRAPHY",
        .left,
        p.palette.fg_muted,
        p.palette.bg,
        .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
    );
    const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
    var fx: u16 = 24;
    for (fonts) |fam| {
        const fw: u16 = 176;
        if (@as(u32, fx) + @as(u32, fw) > w -| 16) break;
        p.drawPillProp(fx, 114, fw, 40, fam.label(), s.font_family == fam, 2);
        fx += fw + 12;
    }

    // Typography summary + A- (w-196..w-116) & A+ (w-108..w-24) at y = 172..218.
    const typo = std.fmt.bufPrint(&val_buf, "Size: {d} pt   Line: {d}%   Margin: {d} px", .{
        s.font_size_pt,
        s.line_spacing_pct,
        s.margins.left,
    }) catch "";
    drawSettingsRow(&p, 24, 172, row_w -| 180, typo);
    if (w > 220) {
        p.drawPillProp(w - 196, 176, 80, 38, "A-", false, 2);
        p.drawPillProp(w - 108, 176, 84, 38, "A+", true, 2);
    }

    // --- Section 2: Dual Cool / Warm Frontlight (y = 238..398; exact slider hitboxes) ---
    p.drawTextAligned(
        os.Rect.init(24, 238, row_w, 22),
        "DUAL COOL / WARM FRONTLIGHT",
        .left,
        p.palette.fg_muted,
        p.palette.bg,
        .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
    );
    const fl_label = std.fmt.bufPrint(&val_buf, "Preset: {s} ({d}% Bright, {d}% Warm)", .{
        s.frontlight.preset.label(),
        s.frontlight.brightness_pct,
        s.frontlight.warmth_pct,
    }) catch "";
    drawSettingsRow(&p, 24, 264, row_w, fl_label);

    const bar_w: u16 = row_w -| 268;
    if (bar_w >= 40) {
        // Brightness slider (hit y = 316..352, x = 200..200+bar_w).
        p.drawIcon(.sun, 24, 322, 22, p.palette.fg, p.palette.bg);
        p.drawTextAligned(
            os.Rect.init(52, 320, 140, 28),
            "Brightness",
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = 2, .bold = true, .aa = true },
        );
        canvas4.drawSlider(p.canvas, 200, 320, bar_w, 28, s.frontlight.brightness_pct, p.palette.fg, p.palette.bg, p.palette.surface);
        p.stats.draw_ops += 1;
        const bp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.brightness_pct}) catch "";
        p.drawTextAligned(
            os.Rect.init(200 +| bar_w +| 14, 320, 76, 28),
            bp_txt,
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = 2, .bold = true, .aa = true },
        );

        // Warmth slider (hit y = 352..388, x = 200..200+bar_w).
        p.drawIcon(.warmth, 24, 358, 22, p.palette.fg, p.palette.bg);
        p.drawTextAligned(
            os.Rect.init(52, 356, 140, 28),
            "Warmth",
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = 2, .bold = true, .aa = true },
        );
        canvas4.drawSlider(p.canvas, 200, 356, bar_w, 28, s.frontlight.warmth_pct, p.palette.fg, p.palette.bg, p.palette.surface);
        p.stats.draw_ops += 1;
        const wp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.warmth_pct}) catch "";
        p.drawTextAligned(
            os.Rect.init(200 +| bar_w +| 14, 356, 76, 28),
            wp_txt,
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = 2, .aa = true },
        );
    }

    // --- Section 3: Display & Direction (y = 410..486; right half toggles rtl_default) ---
    if (@as(u32, 486) <= h) {
        p.drawTextAligned(
            os.Rect.init(24, 410, row_w, 22),
            "DISPLAY & READING DIRECTION",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
        );
        const dir_row = os.Rect.init(24, 440, row_w, 46);
        p.drawCardElevated(dir_row.x, dir_row.y, dir_row.w, dir_row.h, 10, p.palette.surface, p.palette.border, 1);
        const cad_txt = std.fmt.bufPrint(&val_buf, "GC16 Cadence: Every {d} pg", .{s.gc16_cadence}) catch "";
        p.drawTextAligned(
            os.Rect.init(dir_row.x + 16, dir_row.y + 8, dir_row.w / 2 -| 24, 30),
            cad_txt,
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .aa = true },
        );
        if (dir_row.w >= 340) {
            p.drawTextAligned(
                os.Rect.init(dir_row.x + dir_row.w / 2 + 8, dir_row.y + 8, dir_row.w / 2 -| 124, 30),
                "RTL Default",
                .right,
                p.palette.fg,
                p.palette.surface,
                .{ .scale = 2, .aa = true },
            );
            canvas4.drawToggle(p.canvas, dir_row.x + dir_row.w -| 106, dir_row.y + 1, s.rtl_default, p.palette.fg, p.palette.bg);
            p.stats.draw_ops += 1;
        }
    }

    // --- Section 4 (Stage 4B): Page Layout - Margins & Line Spacing (y = 510..672) ---
    if (@as(u32, 676) <= h and w >= 420) {
        p.drawCardElevated(24, 510, row_w, 162, 12, p.palette.surface, p.palette.border, 1);
        p.drawTextAligned(
            os.Rect.init(40, 522, row_w -| 32, 22),
            "PAGE LAYOUT",
            .left,
            p.palette.fg_muted,
            p.palette.surface,
            .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
        );

        const ctrl_x: u16 = 240;
        const ctrl_w: u16 = (w -| 40) -| ctrl_x;
        const pill_gap: u16 = 12;
        const pill_w: u16 = (ctrl_w -| (pill_gap * 2)) / 3;

        // Margins pills (y = 554..596): Compact (24) / Medium (48) / Wide (80).
        p.drawTextAligned(
            os.Rect.init(40, 560, 188, 30),
            "Margins",
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .bold = true, .aa = true },
        );
        const m_idx: usize = if (s.margins.left <= 32) 0 else if (s.margins.left <= 64) 1 else 2;
        const m_labels = [_][]const u8{ "Compact", "Medium", "Wide" };
        for (m_labels, 0..) |lbl, i| {
            const px = ctrl_x +| @as(u16, @intCast(i)) *| (pill_w +| pill_gap);
            p.drawPillProp(px, 554, pill_w, 42, lbl, i == m_idx, 2);
        }

        // Line Spacing pills (y = 612..654): Tight (115%) / Normal (135%) / Airy (165%).
        p.drawTextAligned(
            os.Rect.init(40, 618, 188, 30),
            "Line Space",
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .bold = true, .aa = true },
        );
        const ls_idx: usize = if (s.line_spacing_pct <= 122) 0 else if (s.line_spacing_pct <= 150) 1 else 2;
        const ls_labels = [_][]const u8{ "1.15x", "1.35x", "1.65x" };
        for (ls_labels, 0..) |lbl, i| {
            const px = ctrl_x +| @as(u16, @intCast(i)) *| (pill_w +| pill_gap);
            p.drawPillProp(px, 612, pill_w, 42, lbl, i == ls_idx, 2);
        }
    }

    // --- Section 5 (Stage 4B): E-Ink Refresh Mode (y = 696..840) ---
    if (@as(u32, 844) <= h and w >= 420) {
        p.drawCardElevated(24, 696, row_w, 144, 12, p.palette.surface, p.palette.border, 1);
        p.drawTextAligned(
            os.Rect.init(40, 708, row_w -| 32, 22),
            "E-INK REFRESH MODE",
            .left,
            p.palette.fg_muted,
            p.palette.surface,
            .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
        );

        const active_rf: usize = if (!s.fast_du_turns or s.gc16_cadence <= 1)
            0
        else if (s.gc16_cadence <= 10)
            1
        else
            2;
        const rf_titles = [_][]const u8{ "GC16 Crisp", "DU Balanced", "A2 Turbo" };
        const rf_subs = [_][]const u8{ "Full quality", "Every 6 pages", "Fast turns" };
        const rf_gap: u16 = 14;
        const rf_w: u16 = (row_w -| 32 -| (rf_gap * 2)) / 3;
        for (rf_titles, rf_subs, 0..) |ttl, sub, i| {
            const rx = 40 +| @as(u16, @intCast(i)) *| (rf_w +| rf_gap);
            const active = i == active_rf;
            const cfill = if (active) p.palette.badge_bg else p.palette.bg;
            const cfg = if (active) p.palette.badge_fg else p.palette.fg;
            const csub = if (active) p.palette.badge_fg else p.palette.fg_muted;
            p.drawCardElevated(rx, 740, rf_w, 82, 10, cfill, p.palette.border_strong, if (active) 2 else 0);
            p.drawTextAligned(
                os.Rect.init(rx + 10, 750, rf_w -| 20, 30),
                ttl,
                .center,
                cfg,
                cfill,
                .{ .scale = 2, .bold = true, .aa = true },
            );
            p.drawTextAligned(
                os.Rect.init(rx + 10, 784, rf_w -| 20, 24),
                sub,
                .center,
                csub,
                cfill,
                .{ .scale = 1, .aa = false },
            );
        }
    }

    // --- Section 6 (Stage 4B): Live Editorial Typography Preview (y = 864..1084) ---
    if (@as(u32, 1090) <= h and w >= 420) {
        p.drawCardElevated(24, 864, row_w, 216, 14, p.palette.bg, p.palette.border, 2);
        p.drawTextAligned(
            os.Rect.init(44, 878, row_w -| 40, 22),
            "LIVE PAGE PREVIEW",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
        );
        p.drawRule(44, 904, row_w -| 40, p.palette.border, false);

        const prev_scale: u8 = if (s.font_size_pt >= 22) 3 else 2;
        const prev_lh: u16 = @max((@as(u16, 14 * prev_scale) * s.line_spacing_pct) / 100, 16 * prev_scale);
        const prev_pad: u16 = @min(@max(s.margins.left / 2, 16), 60);
        const sample = "The truth is rarely pure and never simple. Modern life would be very tedious if it were either.";
        _ = p.drawTextWrapped(
            os.Rect.init(24 + prev_pad, 920, row_w -| (prev_pad * 2), 144),
            sample,
            .left,
            p.palette.fg,
            p.palette.bg,
            .{ .scale = prev_scale, .aa = true, .line_height = prev_lh },
        );
    }

    return p.stats;
}

pub fn renderSyncModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 120 or h < 200) return p.stats;

    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawIconPill(16, 12, 128, 40, .back, "Back", false, 2);
    p.drawIcon(.wifi, 158, 18, 26, p.palette.fg, p.palette.surface);
    p.drawTextAligned(
        os.Rect.init(194, 14, w -| 214, 36),
        "OPDS / LAN Drop / KOSync / USB",
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );

    var y: u16 = 82;
    const card_w: u16 = w -| 48;
    var buf: [96]u8 = undefined;

    // LAN Drop card.
    const lan_box = os.Rect.init(24, y, card_w, 92);
    p.drawCardElevated(lan_box.x, lan_box.y, lan_box.w, lan_box.h, 12, p.palette.surface, p.palette.border_strong, 1);
    const lan_txt = std.fmt.bufPrint(&buf, "LAN Drop: {s}   Port {d}   PIN {d}", .{
        @tagName(ctrl.sync.lan_drop.status),
        ctrl.sync.lan_drop.port,
        ctrl.sync.lan_drop.pin_code,
    }) catch "";
    p.drawTextAligned(
        os.Rect.init(lan_box.x + 18, lan_box.y + 14, lan_box.w -| 36, 30),
        lan_txt,
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );
    const lan_pct: u16 = @as(u16, ctrl.sync.lan_drop.active_transfer.progressPercent()) * 10;
    p.drawProgressBar(lan_box.x + 18, lan_box.y + 56, lan_box.w -| 36, 14, lan_pct, false);
    y += 108;

    // USB-MSC & KOSync status card.
    const usb_box = os.Rect.init(24, y, card_w, 64);
    p.drawCardElevated(usb_box.x, usb_box.y, usb_box.w, usb_box.h, 12, p.palette.surface, p.palette.border, 1);
    const usb_txt = std.fmt.bufPrint(&buf, "USB-MSC: {s}   KOSync Queued: {d}", .{
        @tagName(ctrl.sync.usb_msc.state),
        ctrl.sync.kosync.dirty_count,
    }) catch "";
    p.drawTextAligned(
        os.Rect.init(usb_box.x + 18, usb_box.y + 16, usb_box.w -| 36, 30),
        usb_txt,
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .aa = true },
    );
    y += 84;

    // OPDS 1.2 feed entries.
    const feed_hdr = if (ctrl.sync.opds.feedTitle().len > 0) ctrl.sync.opds.feedTitle() else "OPDS 1.2 CATALOG";
    p.drawTextAligned(
        os.Rect.init(24, y, card_w, 24),
        feed_hdr,
        .left,
        p.palette.fg_muted,
        p.palette.bg,
        .{ .scale = 1, .bold = true, .tracking = 1, .aa = false },
    );
    y += 28;
    p.drawRule(24, y, card_w, p.palette.border, false);
    y += 12;

    if (ctrl.sync.opds.entry_count == 0) {
        p.drawTextAligned(
            os.Rect.init(28, y, card_w -| 8, 28),
            "No OPDS entries loaded.",
            .left,
            p.palette.fg_muted,
            p.palette.bg,
            .{ .scale = 2, .aa = true },
        );
    } else {
        for (ctrl.sync.opds.entries[0..ctrl.sync.opds.entry_count]) |entry| {
            if (@as(u32, y) + 68 > h -| 16) break;
            const row = os.Rect.init(24, y, card_w, 60);
            p.drawCardElevated(row.x, row.y, row.w, row.h, 10, p.palette.surface, p.palette.border, 1);
            const tag = if (entry.kind == .acquisition) "BOOK" else "DIR";
            p.drawPillProp(row.x + 12, row.y + 14, 76, 32, tag, entry.kind == .acquisition, 1);
            p.drawTextAligned(
                os.Rect.init(row.x + 102, row.y + 8, row.w -| 226, 26),
                entry.title(),
                .left,
                p.palette.fg,
                p.palette.surface,
                .{ .scale = 2, .bold = true, .aa = true },
            );
            p.drawTextAligned(
                os.Rect.init(row.x + 102, row.y + 36, row.w -| 226, 18),
                entry.author(),
                .left,
                p.palette.fg_muted,
                p.palette.surface,
                .{ .scale = 1, .aa = false },
            );
            if (entry.download_state == .downloading) {
                p.drawProgressBar(row.x + row.w -| 112, row.y + 22, 96, 14, @as(u16, entry.download_pct) * 10, false);
            }
            y += 68;
        }
    }
    return p.stats;
}

pub fn renderKosyncConflictModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    if (ctrl.engine.book_open) {
        render_mod.drawReadingContents(&p, ctrl);
    }

    const w = p.width();
    const h = p.height();
    if (w < 96 or h < 180) return p.stats;

    const mw: u16 = @min(w -| 64, 860);
    const mh: u16 = @min(h -| 140, 420);
    const mx: u16 = (w -| mw) / 2;
    const my: u16 = (h -| mh) / 2;
    const box = os.Rect.init(mx, my, mw, mh);

    p.drawCardElevated(box.x, box.y, box.w, box.h, 16, p.palette.bg, p.palette.border_strong, 3);
    p.fillRoundedRect(box.x + 2, box.y + 2, box.w -| 4, 56, 14, p.palette.surface);
    p.drawHLine(box.x + 2, box.y + 58, box.w -| 4, p.palette.border_strong);
    p.drawTextAligned(
        os.Rect.init(box.x + 24, box.y + 12, box.w -| 48, 34),
        "KOSync Progress Conflict",
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .bold = true, .aa = true },
    );

    const conf = ctrl.sync.kosync.pending_conflict;
    var buf: [96]u8 = undefined;

    // Local vs Remote comparison rows.
    const row_w = box.w -| 48;
    if (box.h >= 240) {
        p.drawCardElevated(box.x + 24, box.y + 80, row_w, 58, 10, p.palette.surface, p.palette.border, 0);
        const loc_line = std.fmt.bufPrint(&buf, "Local: p.{d} ({d}%) - {s}", .{
            @as(u64, conf.local.page_index) + 1,
            conf.local.progress_permille / 10,
            conf.local.deviceName(),
        }) catch "";
        p.drawTextAligned(
            os.Rect.init(box.x + 38, box.y + 92, row_w -| 28, 32),
            loc_line,
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .aa = true },
        );

        p.drawCardElevated(box.x + 24, box.y + 154, row_w, 58, 10, p.palette.surface, p.palette.border_strong, 0);
        const rem_line = std.fmt.bufPrint(&buf, "Remote: p.{d} ({d}%) - {s}", .{
            @as(u64, conf.remote.page_index) + 1,
            conf.remote.progress_permille / 10,
            conf.remote.deviceName(),
        }) catch "";
        p.drawTextAligned(
            os.Rect.init(box.x + 38, box.y + 166, row_w -| 28, 32),
            rem_line,
            .left,
            p.palette.fg,
            p.palette.surface,
            .{ .scale = 2, .bold = true, .aa = true },
        );
    }

    // Bottom split action pills (x < w/2 = Keep Local, x >= w/2 = Use Remote).
    const btn_w: u16 = (box.w -| 72) / 2;
    const btn_y: u16 = box.y + box.h -| 76;
    p.drawPillProp(box.x + 24, btn_y, btn_w, 52, "Keep Local", false, 2);
    p.drawPillProp(box.x + 48 + btn_w, btn_y, btn_w, 52, "Use Remote", true, 2);
    return p.stats;
}

fn drawSettingsRow(p: *Painter, x: u16, y: u16, w: u16, text: []const u8) void {
    const row = os.Rect.init(x, y, w, 46);
    p.drawCardElevated(row.x, row.y, row.w, row.h, 10, p.palette.surface, p.palette.border, 1);
    p.drawTextAligned(
        os.Rect.init(row.x + 16, row.y + 8, row.w -| 32, 30),
        text,
        .left,
        p.palette.fg,
        p.palette.surface,
        .{ .scale = 2, .aa = true },
    );
}
