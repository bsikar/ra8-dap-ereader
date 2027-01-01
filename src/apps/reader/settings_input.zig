//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Settings sheet tap & frontlight slider drag handlers extracted from `controller.zig`.

const layout_mod = @import("layout.zig");
const settings_mod = @import("settings.zig");
const cbz_mod = @import("cbz_adapter.zig");

pub fn handleSettingsSliderDrag(ctrl: anytype, x: u16, y: u16) bool {
    if (ctrl.screen != .settings or ctrl.settings_tab != .display) return false;
    const w = @max(ctrl.engine.viewport_w, 1);
    const h = @max(ctrl.engine.viewport_h, 1);
    const lo = layout_mod.SettingsLayout.compute(w, h);
    return handleFrontlightSliders(ctrl, lo, x, y);
}

fn handleFrontlightSliders(ctrl: anytype, lo: layout_mod.SettingsLayout, x: u16, y: u16) bool {
    if (lo.bright_hit.contains(x, y) and lo.bright_hit.w > 0) {
        const pct: u8 = @intCast(@min((@as(u32, x - lo.bright_hit.x) * 100) / lo.bright_hit.w, 100));
        ctrl.settings.frontlight.setCustom(pct, ctrl.settings.frontlight.warmth_pct);
        ctrl.settings.markDirty();
        ctrl.frontlight_dirty = true;
        ctrl.settings_dirty = true;
        ctrl.markDirty(.du_fast);
        return true;
    }
    if (lo.warm_hit.contains(x, y) and lo.warm_hit.w > 0) {
        const pct: u8 = @intCast(@min((@as(u32, x - lo.warm_hit.x) * 100) / lo.warm_hit.w, 100));
        ctrl.settings.frontlight.setCustom(ctrl.settings.frontlight.brightness_pct, pct);
        ctrl.settings.markDirty();
        ctrl.frontlight_dirty = true;
        ctrl.settings_dirty = true;
        ctrl.markDirty(.du_fast);
        return true;
    }
    return false;
}

fn markFormattingChanged(ctrl: anytype) void {
    ctrl.settings.markDirty();
    ctrl.reflow_dirty = true;
    ctrl.settings_dirty = true;
    ctrl.markDirty(.gc16_full);
}

pub fn handleSettingsTap(ctrl: anytype, x: u16, y: u16) bool {
    const w = @max(ctrl.engine.viewport_w, 1);
    const h = @max(ctrl.engine.viewport_h, 1);
    const lo = layout_mod.SettingsLayout.compute(w, h);

    if (lo.header.contains(x, y)) {
        if (lo.back_pill.contains(x, y)) {
            ctrl.screen = if (ctrl.engine.book_open) .reading else .library;
            ctrl.markDirty(.gc16_full);
            return true;
        }
        return false;
    }

    const tabs = [_]layout_mod.SettingsTab{ .typography, .layout, .display, .page_image };
    if (hitPill(&lo.tab_pills, x, y)) |idx| {
        ctrl.settings_tab = tabs[idx];
        ctrl.markDirty(.gc16_full);
        return true;
    }

    switch (ctrl.settings_tab) {
        .typography => {
            const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
            if (hitPill(&lo.font_pills, x, y)) |idx| {
                ctrl.settings.font_family = fonts[idx];
                markFormattingChanged(ctrl);
                return true;
            }
            const fdir: i8 = if (lo.font_size_row.dec_pill.contains(x, y)) -1 else if (lo.font_size_row.inc_pill.contains(x, y)) 1 else 0;
            if (fdir != 0) {
                ctrl.settings.stepFontSizePreset(fdir);
                markFormattingChanged(ctrl);
                return true;
            }
            if (lo.bold_row.contains(x, y)) {
                ctrl.settings.font_bold = !ctrl.settings.font_bold;
                markFormattingChanged(ctrl);
                return true;
            }
        },
        .layout => {
            const margin_presets = [_]settings_mod.MarginPreset{ .narrow, .balanced, .wide };
            if (hitPill(&lo.margin_preset_pills, x, y)) |idx| {
                ctrl.settings.applyMarginPreset(margin_presets[idx]);
                markFormattingChanged(ctrl);
                return true;
            }
            const step_rows = [_]layout_mod.StepperRow{ lo.margin_h_row, lo.margin_v_row, lo.line_space_row, lo.para_gap_row };
            for (step_rows, 0..) |sr, kind| {
                const dir: i8 = if (sr.dec_pill.contains(x, y)) -1 else if (sr.inc_pill.contains(x, y)) 1 else 0;
                if (dir == 0) continue;
                switch (kind) {
                    0 => ctrl.settings.stepMarginH(dir),
                    1 => ctrl.settings.stepMarginV(dir),
                    2 => ctrl.settings.stepLineSpacingPreset(dir),
                    else => ctrl.settings.stepParaSpacing(dir),
                }
                markFormattingChanged(ctrl);
                return true;
            }
            const aligns = [_]settings_mod.TextAlignment{ .justified, .left };
            if (hitPill(&lo.align_pills, x, y)) |idx| {
                ctrl.settings.setTextAlign(aligns[idx]);
                markFormattingChanged(ctrl);
                return true;
            }
        },
        .display => {
            const dlo = layout_mod.DisplayExtrasLayout.compute(w, h, lo.gc16_card, lo.footer_card, lo.dark_mode_row);
            if (!dlo.refresh_now_btn.isEmpty() and dlo.refresh_now_btn.contains(x, y)) {
                ctrl.manual_refresh_requested = true;
                ctrl.engine.pages_since_gc16 = 0;
                ctrl.setStatusNotice("Clean screen refresh triggered");
                ctrl.markDirty(.gc16_full);
                return true;
            }
            const waves = [_]settings_mod.RefreshWaveform{ .crisp, .balanced, .fast, .turbo };
            if (hitPill(&dlo.waveform_pills, x, y)) |widx| {
                ctrl.settings.refresh_waveform = waves[widx];
                ctrl.settings.fast_du_turns = (waves[widx] != .crisp);
                ctrl.settings.a2_for_scroll = (waves[widx] == .fast or waves[widx] == .turbo);
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.du_fast);
                return true;
            }
            const finfos = [_]settings_mod.FooterInfoMode{ .page_count, .percent, .time_left, .clock_battery };
            if (hitPill(&dlo.footer_info_pills, x, y)) |fidx| {
                ctrl.settings.footer_info_mode = finfos[fidx];
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.du_fast);
                return true;
            }
            if (!dlo.stats_btn.isEmpty() and dlo.stats_btn.contains(x, y)) {
                ctrl.navigate(.study_stats);
                return true;
            }
            if (!dlo.orient_btn.isEmpty() and dlo.orient_btn.contains(x, y)) {
                ctrl.settings.orientation_lock = ctrl.settings.orientation_lock.next();
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.du_fast);
                return true;
            }
            if (hitPill(&lo.gc16_pills, x, y)) |idx| {
                ctrl.settings.setGc16CadencePreset(idx);
                ctrl.cadence_dirty = true;
                ctrl.settings_dirty = true;
                ctrl.markDirty(.gc16_full);
                return true;
            }
            const fstyles = [_]settings_mod.FooterStyle{ .full, .compact, .hidden };
            if (hitPill(&lo.footer_pills, x, y)) |idx| {
                ctrl.settings.setFooterStyle(fstyles[idx]);
                markFormattingChanged(ctrl);
                return true;
            }
            if (hitPill(&lo.status_bar_pills, x, y)) |idx| {
                ctrl.settings.show_status_bar = (idx == 0);
                markFormattingChanged(ctrl);
                return true;
            }
            if (!lo.dark_mode_row.isEmpty() and lo.dark_mode_row.contains(x, y)) {
                _ = ctrl.settings.toggleDarkMode();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.gc16_full);
                return true;
            }
            const zones = [_]settings_mod.TapZoneLayout{ .standard, .one_hand_left, .one_hand_right, .edges_only };
            if (hitPill(&lo.tap_zone_pills, x, y)) |idx| {
                ctrl.settings.tap_zone_layout = zones[idx];
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.gc16_full);
                return true;
            }
            if (lo.rtl_row.contains(x, y)) {
                ctrl.settings.rtl_default = !ctrl.settings.rtl_default;
                if (ctrl.engine.book_open and ctrl.engine.mode != .longstrip) {
                    ctrl.engine.setRtl(ctrl.settings.rtl_default);
                }
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.gc16_full);
                return true;
            }
            if (handleFrontlightSliders(ctrl, lo, x, y)) return true;
            if (!lo.manga_card.isEmpty() and lo.manga_card.contains(x, y)) {
                if (lo.longstrip_row.contains(x, y)) {
                    const enable = ctrl.engine.mode != .longstrip;
                    ctrl.engine.setLongstrip(enable);
                    ctrl.longstrip_toggle_pending = enable;
                    ctrl.settings_dirty = true;
                    ctrl.markDirty(.gc16_full);
                    return true;
                }
                const sp_modes = [_]cbz_mod.SpreadMode{ .single, .dual_auto, .dual_forced };
                if (hitPill(&lo.spread_pills, x, y)) |idx| {
                    ctrl.cbz_spread_mode = sp_modes[idx];
                    ctrl.cbz_spread_user_set = true;
                    ctrl.cbz_layout_dirty = true;
                    ctrl.settings_dirty = true;
                    ctrl.markDirty(.gc16_full);
                    return true;
                }
                const wd_modes = [_]cbz_mod.WideSpreadMode{ .fit_letterbox, .split_rtl_half, .rotate_90 };
                if (hitPill(&lo.wide_pills, x, y)) |idx| {
                    ctrl.cbz_wide_mode = wd_modes[idx];
                    ctrl.cbz_layout_dirty = true;
                    ctrl.settings_dirty = true;
                    ctrl.markDirty(.gc16_full);
                    return true;
                }
                if (lo.cover_row.contains(x, y)) {
                    ctrl.cbz_cover_single = !ctrl.cbz_cover_single;
                    ctrl.cbz_layout_dirty = true;
                    ctrl.settings_dirty = true;
                    ctrl.markDirty(.gc16_full);
                    return true;
                }
            }
        },
        .page_image => {
            const plo = layout_mod.PageImageSettingsLayout.compute(w, h, lo.tab_bar.bottom() +| 12);
            if (plo.crop_row.contains(x, y)) {
                ctrl.settings.auto_crop_margins = !ctrl.settings.auto_crop_margins;
                ctrl.cbz_layout_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
            if (hitPill(&plo.preset_pills, x, y)) |pidx| {
                ctrl.settings.image_enhance_preset = @intCast(pidx);
                ctrl.cbz_layout_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
            if (hitPill(&plo.dither_pills, x, y)) |didx| {
                ctrl.settings.image_dither_mode = @intCast(didx);
                ctrl.cbz_layout_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
            if (plo.twocol_row.contains(x, y)) {
                ctrl.settings.two_column_pdf = !ctrl.settings.two_column_pdf;
                markFormattingChanged(ctrl);
                return true;
            }
            if (plo.guided_row.contains(x, y)) {
                ctrl.settings.guided_panel_view = !ctrl.settings.guided_panel_view;
                markFormattingChanged(ctrl);
                return true;
            }
            if (plo.lock_zoom_row.contains(x, y)) {
                ctrl.settings.lock_zoom_across_pages = !ctrl.settings.lock_zoom_across_pages;
                ctrl.settings.markDirty();
                ctrl.settings_dirty = true;
                ctrl.markDirty(.du_fast);
                return true;
            }
            if (plo.longstrip_row.contains(x, y)) {
                const next_ls = ctrl.engine.mode != .longstrip;
                ctrl.engine.setLongstrip(next_ls);
                ctrl.longstrip_toggle_pending = next_ls;
                ctrl.cbz_layout_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
            if (plo.rtl_row.contains(x, y)) {
                const next_rtl = !ctrl.engine.rtl_active;
                ctrl.engine.setRtl(next_rtl);
                if (ctrl.shelf.findBookMut(ctrl.engine.book_id)) |b| b.rtl_override = next_rtl;
                ctrl.rtl_sync_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
            const sps = [_]cbz_mod.SpreadMode{ .single, .dual_auto, .dual_forced };
            if (hitPill(&plo.spread_pills, x, y)) |sidx| {
                ctrl.cbz_spread_mode = sps[sidx];
                ctrl.cbz_spread_user_set = true;
                ctrl.cbz_layout_dirty = true;
                markFormattingChanged(ctrl);
                return true;
            }
        },
    }
    return false;
}

fn hitPill(rects: []const layout_mod.Rect, x: u16, y: u16) ?usize {
    for (rects, 0..) |r, idx| {
        if (r.contains(x, y)) return idx;
    }
    return null;
}
