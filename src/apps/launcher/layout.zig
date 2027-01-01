//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive layout engine for the Home Launcher.
//! Computes named `ui_gfx.Rect` regions for every visual element and touch
//! hitbox across both 1072x1408 E-Paper and compact 480x800 viewports.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const Rect = ui_gfx.Rect;

pub const Layout = struct {
    viewport: Rect,
    compact: bool,
    margin_x: u16,
    gap: u16,

    // 2x2 Featured Core App Cards (reader, dap, camera, settings)
    core_grid: Rect,
    core_cards: [4]Rect,

    // Subtle top-center QuickShade pull-down handle on Home
    home_pull_handle: Rect,

    // Middle Editorial Section: `.fwapp` 3-column strip + "Currently Reading" hero card
    mid_rule_y: u16,
    mid_header: Rect,
    mid_header_left: Rect,
    mid_header_right: Rect,
    fwapp_tiles: [3]Rect,
    hero_card_compact: Rect,

    hero_card: Rect,
    hero_cover: Rect,
    hero_body: Rect,
    hero_kicker: Rect,
    hero_title: Rect,
    hero_subtitle: Rect,
    hero_progress_row: Rect,
    hero_progress_bar: Rect,
    hero_progress_pct: Rect,
    hero_actions: Rect,
    hero_resume_pill: Rect,
    hero_badge_pill: Rect,

    // Appended 5th app tile (Files)
    files_card: Rect,

    // Recent Activity Feed
    recent_rule_y: u16,
    recent_header: Rect,
    recent_header_left: Rect,
    recent_header_right: Rect,
    recent_rows: [4]Rect,
    recent_empty: Rect,

    // Bottom "Now Playing" Mini-Bar + dedicated Pause/Play hitbox
    mini_bar: Rect,
    mini_bar_play_pause: Rect,

    // Pull-down Quick Controls Shade
    shade_panel: Rect,
    shade_shadow: Rect,
    shade_header_band: Rect,
    shade_title: Rect,
    shade_dismiss_hint: Rect,
    shade_eyebrow_left: Rect,
    shade_eyebrow_right: Rect,
    shade_divider_y: u16,
    shade_handle: Rect,

    shade_warm_row: Rect,
    shade_warm_icon: Rect,
    shade_warm_label: Rect,
    shade_warm_slider: Rect,
    shade_warm_pct: Rect,
    shade_warm_hit: Rect,

    shade_cool_row: Rect,
    shade_cool_icon: Rect,
    shade_cool_label: Rect,
    shade_cool_slider: Rect,
    shade_cool_pct: Rect,
    shade_cool_hit: Rect,

    shade_toggle_band: Rect,
    shade_toggles: [4]Rect,
    shade_preset_band: Rect,
    shade_presets: [4]Rect,
    shade_extra_band: Rect = .{},
    shade_extra_pills: [3]Rect = .{ .{}, .{}, .{} },
    shade_media_strip: Rect = .{},
    shade_media_title: Rect = .{},
    shade_media_prev: Rect = .{},
    shade_media_play: Rect = .{},
    shade_media_next: Rect = .{},
    shade_vol_down: Rect = .{},
    shade_vol_label: Rect = .{},
    shade_vol_up: Rect = .{},
    shade_vol_mute: Rect = .{},

    /// Computes layout using the default E-Paper screen padding (`Theme.epaper_light.pad_screen`).
    pub fn computeDefault(w: u16, h: u16) Layout {
        return compute(w, h, ui_gfx.Theme.epaper_light.pad_screen);
    }

    /// Computes all named widget & touch rects strictly inside `[0, w) x [0, h)`.
    pub fn compute(w: u16, h: u16, pad_screen: u16) Layout {
        const root = Rect.init(0, 0, w, h);
        const compact = (w < 640 or h < 1000);
        const margin_x: u16 = if (compact) @min(pad_screen, @min(@as(u16, 20), w / 12)) else @min(pad_screen, w / 12);
        const gap: u16 = if (compact) @min(margin_x, 12) else margin_x;

        // 1. Reserve bottom Now Playing mini-bar band cleanly via splitBottom
        const mini_h: u16 = if (compact) 52 else 64;
        const mini_pad_bot: u16 = if (compact) 12 else 24;
        const mini_reserve: u16 = if (h > 140) mini_h +| mini_pad_bot else 0;
        const bot_split = root.splitBottom(mini_reserve);
        const mini_bar: Rect = if (mini_reserve > 0)
            bot_split.bottom.splitTop(mini_h).top.insetXY(margin_x, 0)
        else
            .{};
        const pp_w: u16 = if (compact) 44 else 56;
        const mini_bar_play_pause: Rect = if (!mini_bar.isEmpty() and mini_bar.w >= pp_w +| 64)
            Rect.init(mini_bar.right() -| (pp_w +| 8), mini_bar.y +| 2, pp_w, mini_bar.h -| 4)
        else
            .{};
        const body = bot_split.rest;
        const hp_w: u16 = @min(if (compact) @as(u16, 56) else 72, w);
        const home_pull_handle: Rect = if (h > 40) Rect.init((w -| hp_w) / 2, if (compact) 4 else 10, hp_w, 5) else .{};

        // 2. 2x2 Core Featured App Cards (exact 1072x1408: y=32..500, card_w=494, card_h=220, gap=28)
        const top_pad: u16 = if (compact) 12 else 32;
        const card_h: u16 = if (compact) 112 else 220;
        const grid_h: u16 = card_h *| 2 +| gap;
        const s_top = body.splitTop(top_pad);
        const s_grid = s_top.rest.splitTop(grid_h);
        const core_grid = s_grid.top.insetXY(margin_x, 0);
        var core_cards: [4]Rect = .{ .{}, .{}, .{}, .{} };
        for (0..4) |i| {
            const col: u16 = @intCast(i % 2);
            const row: u16 = @intCast(i / 2);
            core_cards[i] = core_grid.gridCell(2, 2, col, row, gap, gap);
        }

        // 3. Middle Editorial Section (exact 1072x1408: mid_top=540, hero y=590..876, fwapp y=592..740)
        const mid_gap: u16 = if (compact) 12 else 40;
        const s_mid = s_grid.rest.splitTop(mid_gap);
        const mid_area = s_mid.rest;
        const mid_rule_y: u16 = mid_area.y;
        const mid_hdr_h: u16 = if (compact) 28 else 50;
        const s_mhdr = mid_area.splitTop(mid_hdr_h);
        const mid_header = s_mhdr.top.insetXY(margin_x, 0);
        const mid_hdr_content = mid_header.splitTop(if (compact) 4 else 12).rest;
        const mid_hdr_lr = mid_hdr_content.splitRight(mid_hdr_content.w / 3);
        const mid_header_left = mid_hdr_lr.rest;
        const mid_header_right = mid_hdr_lr.right;

        // 3a. Third-party `.fwapp` 3-column strip (compact height so Currently Reading fits underneath!)
        const fwapp_top_off: u16 = if (compact) 0 else 2;
        const fwapp_h: u16 = if (compact) 78 else 118;
        const fwapp_band = s_mhdr.rest.splitTop(fwapp_top_off).rest.splitTop(fwapp_h).top.insetXY(margin_x, 0);
        var fwapp_tiles: [3]Rect = .{ .{}, .{}, .{} };
        for (0..3) |slot| {
            fwapp_tiles[slot] = fwapp_band.gridCell(3, 1, @intCast(slot), 0, gap, 0);
        }

        // 3b. Editorial "Currently Reading" Hero Card (full when no .fwapp; compact below .fwapp strip when present)
        const hero_h: u16 = if (compact) 180 else 286;
        const s_hero = s_mhdr.rest.splitTop(hero_h);
        const hero_card = s_hero.top.insetXY(margin_x, 0);
        const hc_gap: u16 = if (compact) 6 else 12;
        const hc_y: u16 = fwapp_band.bottom() +| hc_gap;
        const hero_card_compact: Rect = if (hero_card.bottom() > hc_y +| 40)
            Rect.init(hero_card.x, hc_y, hero_card.w, hero_card.bottom() -| hc_y)
        else
            .{};
        const hero_pad_x: u16 = if (compact) 12 else 26;
        const hero_pad_y: u16 = if (compact) 12 else 24;
        const hero_inner = hero_card.insetXY(hero_pad_x, hero_pad_y);

        const cov_w_want: u16 = if (compact) 92 else 166;
        const cov_gap: u16 = if (compact) 12 else 32;
        const has_cover = hero_inner.w > cov_w_want +| cov_gap +| 96;
        const hero_cover: Rect = if (has_cover) hero_inner.splitLeft(cov_w_want).left else .{};
        const hero_body: Rect = if (has_cover) hero_inner.splitLeft(cov_w_want +| cov_gap).rest else hero_inner;

        // Vertical stack inside hero_body (strictly non-overlapping via splitTop)
        const hb1 = hero_body.splitTop(if (compact) 20 else 24);
        const hero_kicker = hb1.top;
        const hb2 = hb1.rest.splitTop(if (compact) 2 else 4).rest.splitTop(if (compact) 36 else 44);
        const hero_title = hb2.top;
        const hb3 = hb2.rest.splitTop(if (compact) 2 else 6).rest.splitTop(if (compact) 26 else 32);
        const hero_subtitle = hb3.top;
        const hb4 = hb3.rest.splitTop(if (compact) 8 else 16).rest.splitTop(if (compact) 24 else 32);
        const hero_progress_row = hb4.top;
        const pct_col_w: u16 = if (compact) 62 else 88;
        const pr_lr = hero_progress_row.splitRight(@min(pct_col_w, hero_progress_row.w / 3));
        const bar_max_w: u16 = if (compact) pr_lr.rest.w -| 10 else @min(pr_lr.rest.w -| 16, 580);
        const bar_h: u16 = if (compact) 10 else 12;
        const hero_progress_bar = Rect.init(
            pr_lr.rest.x,
            pr_lr.rest.y +| (pr_lr.rest.h -| bar_h) / 2,
            bar_max_w,
            @min(bar_h, pr_lr.rest.h),
        );
        const pct_gap: u16 = if (compact) 10 else 16;
        const hero_progress_pct = Rect.init(
            hero_progress_bar.right() +| pct_gap,
            hero_progress_row.y,
            hero_progress_row.right() -| (hero_progress_bar.right() +| pct_gap),
            hero_progress_row.h,
        );

        const hb5 = hb4.rest.splitTop(if (compact) 6 else 18).rest;
        const act_max_h: u16 = if (compact) 32 else 48;
        const act_h: u16 = @min(act_max_h, hb5.h);
        const hero_actions = hb5.splitTop(act_h).top;
        const resume_want: u16 = if (compact) 172 else 260;
        const resume_w: u16 = @min(hero_actions.w, resume_want);
        const act_s1 = hero_actions.splitLeft(resume_w);
        const hero_resume_pill = act_s1.left;
        const badge_gap: u16 = if (compact) 10 else 16;
        const badge_want: u16 = if (compact) 118 else 174;
        const hero_badge_pill: Rect = if (act_s1.rest.w >= badge_gap +| 84)
            act_s1.rest.splitLeft(badge_gap).rest.splitLeft(@min(badge_want, act_s1.rest.w -| badge_gap)).left
        else
            .{};

        // 3c. Appended Files tile (sits below hero/fwapp without shifting existing 1072x1408 rects)
        const files_gap: u16 = if (compact) 8 else 12;
        const files_h: u16 = if (compact) 40 else 56;
        const files_top: u16 = @max(hero_card.bottom(), fwapp_band.bottom()) +| files_gap;
        const files_card: Rect = if (files_top +| files_h <= body.bottom() and w > margin_x *| 2)
            Rect.init(margin_x, files_top, w -| (margin_x *| 2), files_h)
        else
            .{};

        // 4. Recent Activity Feed (exact 1072x1408: recent_y = h*68/100 = 957, rows at +56, pitch 72)
        const min_rec_gap: u16 = if (compact) 8 else 12;
        const min_recent_y: u16 = @max(@max(hero_card.bottom(), fwapp_band.bottom()), files_card.bottom()) +| min_rec_gap;
        const pct_recent_y: u16 = @intCast((@as(u32, h) * 68) / 100);
        const recent_y: u16 = if (compact) min_recent_y else @max(pct_recent_y, min_recent_y);
        const recent_rule_y: u16 = @min(recent_y, body.bottom());
        const recent_bot_gap: u16 = if (compact) 8 else 12;
        const recent_avail_h: u16 = body.bottom() -| recent_rule_y -| recent_bot_gap;
        const recent_area = Rect.init(margin_x, recent_rule_y, w -| (margin_x *| 2), recent_avail_h);

        const rec_hdr_h: u16 = if (compact) 26 else 56;
        const s_rhdr = recent_area.splitTop(rec_hdr_h);
        const recent_header = s_rhdr.top;
        const rec_hdr_body = recent_header.splitTop(if (compact) 4 else 14).rest;
        const rec_hdr_lr = rec_hdr_body.splitRight(rec_hdr_body.w / 3);
        const recent_header_left = rec_hdr_lr.rest;
        const recent_header_right = rec_hdr_lr.right;

        const row_h: u16 = if (compact) 40 else 62;
        const row_gap: u16 = if (compact) 6 else 10;
        var recent_rows: [4]Rect = .{ .{}, .{}, .{}, .{} };
        var row_cur = s_rhdr.rest;
        for (0..4) |i| {
            if (row_cur.h < row_h) break;
            const rs = row_cur.splitTop(row_h);
            recent_rows[i] = rs.top;
            row_cur = rs.rest.splitTop(row_gap).rest;
        }
        const empty_h: u16 = if (compact) 56 else 72;
        const recent_empty: Rect = if (s_rhdr.rest.h >= empty_h)
            s_rhdr.rest.splitTop(empty_h).top
        else
            .{};

        // 5. Pull-down Quick Controls Shade (clears core_cards[2..3].bottom() = 500; sliders x=148 y=148/220)
        const shade_max_h: u16 = if (compact) 456 else 588;
        const shade_h: u16 = @min(h, shade_max_h);
        const sh_split = root.splitTop(shade_h);
        const shade_panel = sh_split.top;
        const shade_shadow = sh_split.rest.splitTop(if (compact) 12 else 18).top;

        const hdr_max_h: u16 = if (compact) 56 else 76;
        const hdr_h: u16 = @min(shade_h, hdr_max_h);
        const shade_header_band = shade_panel.splitTop(hdr_h).top;
        const hdr_inner = shade_header_band.insetXY(margin_x, if (compact) 10 else 16);
        const hdr_lr = hdr_inner.splitRight(hdr_inner.w * 2 / 5);
        const shade_title = hdr_lr.rest;
        const shade_dismiss_hint = hdr_lr.right;

        const eye_y: u16 = if (compact) 64 else 94;
        const eye_band = Rect.init(margin_x, eye_y, w -| (margin_x *| 2), if (compact) 20 else 22).clamp(w, shade_h);
        const eye_lr = eye_band.splitRight(eye_band.w / 2);
        const shade_eyebrow_left = eye_lr.rest;
        const shade_eyebrow_right = eye_lr.right;

        const warm_y: u16 = if (compact) 94 else 148;
        const cool_y: u16 = if (compact) 148 else 220;
        const slider_h: u16 = 32;
        const warm_parts = computeShadeSliderParts(w, shade_h, margin_x, warm_y, slider_h, compact);
        const cool_parts = computeShadeSliderParts(w, shade_h, margin_x, cool_y, slider_h, compact);

        const div_y: u16 = if (compact) 204 else 284;
        const shade_divider_y: u16 = @min(div_y, shade_h);

        const tile_margin: u16 = margin_x;
        const tile_gap: u16 = if (compact) 10 else 20;
        const tile_y: u16 = if (compact) 220 else 316;
        const tile_h: u16 = 104;
        const shade_toggle_band = Rect.init(tile_margin, tile_y, w -| (tile_margin *| 2), tile_h).clamp(w, shade_h);
        var shade_toggles: [4]Rect = .{ .{}, .{}, .{}, .{} };
        for (0..4) |i| {
            shade_toggles[i] = shade_toggle_band.gridCell(4, 1, @intCast(i), 0, tile_gap, 0);
        }

        const preset_y: u16 = shade_toggle_band.bottom() +| (if (compact) @as(u16, 6) else 10);
        const preset_h: u16 = if (compact) 28 else 36;
        const shade_preset_band = Rect.init(tile_margin, preset_y, w -| (tile_margin *| 2), preset_h).clamp(w, shade_h);
        var shade_presets: [4]Rect = .{ .{}, .{}, .{}, .{} };
        for (0..4) |i| {
            shade_presets[i] = shade_preset_band.gridCell(4, 1, @intCast(i), 0, tile_gap, 0);
        }

        const extra_y: u16 = shade_preset_band.bottom() +| (if (compact) @as(u16, 6) else 8);
        const extra_h: u16 = if (compact) 28 else 36;
        const shade_extra_band = Rect.init(tile_margin, extra_y, w -| (tile_margin *| 2), extra_h).clamp(w, shade_h);
        var shade_extra_pills: [3]Rect = .{ .{}, .{}, .{} };
        for (0..3) |i| {
            shade_extra_pills[i] = shade_extra_band.gridCell(3, 1, @intCast(i), 0, tile_gap, 0);
        }

        const media_y: u16 = shade_extra_band.bottom() +| (if (compact) @as(u16, 6) else 10);
        const media_h: u16 = if (compact) 40 else 48;
        const shade_media_strip: Rect = if (media_y +| media_h +| 16 <= shade_h and w > tile_margin *| 2)
            Rect.init(tile_margin, media_y, w -| (tile_margin *| 2), media_h)
        else
            .{};
        var shade_media_title: Rect = .{};
        var shade_media_prev: Rect = .{};
        var shade_media_play: Rect = .{};
        var shade_media_next: Rect = .{};
        var shade_vol_down: Rect = .{};
        var shade_vol_label: Rect = .{};
        var shade_vol_up: Rect = .{};
        var shade_vol_mute: Rect = .{};
        if (!shade_media_strip.isEmpty()) {
            const inner = shade_media_strip.insetXY(if (compact) 6 else 10, if (compact) 5 else 7);
            const btn_w: u16 = if (compact) 38 else 58;
            const mute_w: u16 = if (compact) 52 else 78;
            const vlbl_w: u16 = if (compact) 54 else 82;
            const gap_m: u16 = if (compact) 4 else 8;
            var rem_m = inner;
            const s_mute = rem_m.splitRight(@min(mute_w, rem_m.w));
            shade_vol_mute = s_mute.right;
            rem_m = s_mute.rest.splitRight(@min(gap_m, s_mute.rest.w)).rest;
            const s_vup = rem_m.splitRight(@min(btn_w, rem_m.w));
            shade_vol_up = s_vup.right;
            rem_m = s_vup.rest.splitRight(@min(gap_m, s_vup.rest.w)).rest;
            const s_vlbl = rem_m.splitRight(@min(vlbl_w, rem_m.w));
            shade_vol_label = s_vlbl.right;
            rem_m = s_vlbl.rest.splitRight(@min(gap_m, s_vlbl.rest.w)).rest;
            const s_vdn = rem_m.splitRight(@min(btn_w, rem_m.w));
            shade_vol_down = s_vdn.right;
            rem_m = s_vdn.rest.splitRight(@min(gap_m * 2, s_vdn.rest.w)).rest;
            const s_nxt = rem_m.splitRight(@min(btn_w, rem_m.w));
            shade_media_next = s_nxt.right;
            rem_m = s_nxt.rest.splitRight(@min(gap_m, s_nxt.rest.w)).rest;
            const s_ply = rem_m.splitRight(@min(btn_w, rem_m.w));
            shade_media_play = s_ply.right;
            rem_m = s_ply.rest.splitRight(@min(gap_m, s_ply.rest.w)).rest;
            const s_prv = rem_m.splitRight(@min(btn_w, rem_m.w));
            shade_media_prev = s_prv.right;
            rem_m = s_prv.rest.splitRight(@min(gap_m, s_prv.rest.w)).rest;
            if (rem_m.w >= 40) shade_media_title = rem_m;
        }

        const handle_want: u16 = if (compact) 72 else 88;
        const handle_w: u16 = @min(handle_want, w);
        const handle_h: u16 = 6;
        const shade_handle: Rect = if (shade_h >= 24)
            Rect.init((w -| handle_w) / 2, shade_h -| 16, handle_w, handle_h)
        else
            .{};

        return .{
            .viewport = root,
            .compact = compact,
            .margin_x = margin_x,
            .gap = gap,
            .home_pull_handle = home_pull_handle,
            .core_grid = core_grid,
            .core_cards = core_cards,
            .mid_rule_y = mid_rule_y,
            .mid_header = mid_header,
            .mid_header_left = mid_header_left,
            .mid_header_right = mid_header_right,
            .fwapp_tiles = fwapp_tiles,
            .hero_card_compact = hero_card_compact,
            .hero_card = hero_card,
            .hero_cover = hero_cover,
            .hero_body = hero_body,
            .hero_kicker = hero_kicker,
            .hero_title = hero_title,
            .hero_subtitle = hero_subtitle,
            .hero_progress_row = hero_progress_row,
            .hero_progress_bar = hero_progress_bar,
            .hero_progress_pct = hero_progress_pct,
            .hero_actions = hero_actions,
            .hero_resume_pill = hero_resume_pill,
            .hero_badge_pill = hero_badge_pill,
            .files_card = files_card,
            .recent_rule_y = recent_rule_y,
            .recent_header = recent_header,
            .recent_header_left = recent_header_left,
            .recent_header_right = recent_header_right,
            .recent_rows = recent_rows,
            .recent_empty = recent_empty,
            .mini_bar = mini_bar,
            .mini_bar_play_pause = mini_bar_play_pause,
            .shade_panel = shade_panel,
            .shade_shadow = shade_shadow,
            .shade_header_band = shade_header_band,
            .shade_title = shade_title,
            .shade_dismiss_hint = shade_dismiss_hint,
            .shade_eyebrow_left = shade_eyebrow_left,
            .shade_eyebrow_right = shade_eyebrow_right,
            .shade_divider_y = shade_divider_y,
            .shade_handle = shade_handle,
            .shade_warm_row = warm_parts.row,
            .shade_warm_icon = warm_parts.icon,
            .shade_warm_label = warm_parts.label,
            .shade_warm_slider = warm_parts.slider,
            .shade_warm_pct = warm_parts.pct,
            .shade_warm_hit = warm_parts.hit,
            .shade_cool_row = cool_parts.row,
            .shade_cool_icon = cool_parts.icon,
            .shade_cool_label = cool_parts.label,
            .shade_cool_slider = cool_parts.slider,
            .shade_cool_pct = cool_parts.pct,
            .shade_cool_hit = cool_parts.hit,
            .shade_toggle_band = shade_toggle_band,
            .shade_toggles = shade_toggles,
            .shade_preset_band = shade_preset_band,
            .shade_presets = shade_presets,
            .shade_extra_band = shade_extra_band,
            .shade_extra_pills = shade_extra_pills,
            .shade_media_strip = shade_media_strip,
            .shade_media_title = shade_media_title,
            .shade_media_prev = shade_media_prev,
            .shade_media_play = shade_media_play,
            .shade_media_next = shade_media_next,
            .shade_vol_down = shade_vol_down,
            .shade_vol_label = shade_vol_label,
            .shade_vol_up = shade_vol_up,
            .shade_vol_mute = shade_vol_mute,
        };
    }
};

const SliderParts = struct {
    row: Rect,
    icon: Rect,
    label: Rect,
    slider: Rect,
    pct: Rect,
    hit: Rect,
};

fn computeShadeSliderParts(w: u16, shade_h: u16, margin_x: u16, y: u16, h: u16, compact: bool) SliderParts {
    const row = Rect.init(margin_x, y, w -| (margin_x *| 2), h).clamp(w, shade_h);
    if (row.isEmpty()) {
        return .{ .row = .{}, .icon = .{}, .label = .{}, .slider = .{}, .pct = .{}, .hit = .{} };
    }
    if (!compact) {
        // Preserves exact 1072x1408 QuickShade slider geometry: x=148, w=w-268, hit y=y-12..y+44
        const icon = Rect.init(margin_x, y +| 2, 28, 28).clamp(w, shade_h);
        const label = Rect.init(margin_x +| 36, y, 76, h).clamp(w, shade_h);
        const sw: u16 = w -| 268;
        const slider = Rect.init(148, y, sw, h).clamp(w, shade_h);
        const pct = if (w > 116) Rect.init(w -| 108, y, 80, h).clamp(w, shade_h) else Rect{};
        const hit_y: u16 = y -| 12;
        const hit_end: u16 = @min(y +| 45, shade_h);
        const hit = if (sw > 0 and w > 148 and hit_end > hit_y)
            Rect.init(148, hit_y, w -| 148, hit_end -| hit_y)
        else
            Rect{};
        return .{ .row = row, .icon = icon, .label = label, .slider = slider, .pct = pct, .hit = hit };
    }

    // Compact viewport slider row built strictly with splitLeft/splitRight combinators
    const s1 = row.splitLeft(24);
    const icon = Rect.init(s1.left.x, s1.left.y +| (s1.left.h -| 24) / 2, s1.left.w, @min(24, s1.left.h));
    const s2 = s1.rest.splitLeft(6).rest.splitLeft(64);
    const label = s2.left;
    const s3 = s2.rest.splitLeft(8).rest;
    const s4 = s3.splitRight(54);
    const pct = s4.right;
    const slider = s4.rest.splitRight(8).rest;
    const hit_y: u16 = y -| 8;
    const hit_end: u16 = @min(y +| h +| 8, shade_h);
    const hit = if (!slider.isEmpty() and hit_end > hit_y)
        Rect.init(slider.x, hit_y, slider.w +| 8 +| pct.w, hit_end -| hit_y)
    else
        Rect{};
    return .{ .row = row, .icon = icon, .label = label, .slider = slider, .pct = pct, .hit = hit };
}

fn expectContained(parent: Rect, child: Rect) !void {
    if (child.isEmpty()) return;
    try std.testing.expect(child.x >= parent.x);
    try std.testing.expect(child.y >= parent.y);
    try std.testing.expect(child.right() <= parent.right());
    try std.testing.expect(child.bottom() <= parent.bottom());
}

fn expectPairwiseDisjoint(rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}

test "launcher Layout.compute(1072, 1408) preserves frozen hitboxes with zero overlaps and zero OOB" {
    const lo = Layout.computeDefault(1072, 1408);
    try std.testing.expect(!lo.compact);

    // Frozen 2x2 core cards & emu/e2e_boot.zig DAP tap (797, 142).
    try std.testing.expectEqual(Rect.init(28, 32, 494, 220), lo.core_cards[0]);
    try std.testing.expectEqual(Rect.init(550, 32, 494, 220), lo.core_cards[1]);
    try std.testing.expectEqual(Rect.init(28, 280, 494, 220), lo.core_cards[2]);
    try std.testing.expectEqual(Rect.init(550, 280, 494, 220), lo.core_cards[3]);
    try std.testing.expect(lo.core_cards[1].contains(797, 142));
    try std.testing.expect(lo.core_cards[1].contains(700, 120));

    // Frozen .fwapp strip & QuickShade slider/toggle hitboxes.
    try std.testing.expect(lo.fwapp_tiles[0].contains(120, 640));
    try std.testing.expectEqual(Rect.init(148, 148, 804, 32), lo.shade_warm_slider);
    try std.testing.expectEqual(Rect.init(148, 220, 804, 32), lo.shade_cool_slider);
    try std.testing.expect(lo.shade_warm_hit.contains(550, 160));
    try std.testing.expect(lo.shade_cool_hit.contains(751, 232));
    try std.testing.expect(lo.shade_toggles[0].contains(100, 360));
    try std.testing.expect(lo.shade_toggles[1].contains(350, 360));
    try std.testing.expect(!lo.shade_panel.contains(500, 600));

    // Appended Files tile sits below hero/fwapp without moving any frozen card.
    try std.testing.expectEqual(Rect.init(28, 888, 1016, 56), lo.files_card);

    // Home screen siblings: 0 overlaps, 0 OOB.
    const home_siblings = [_]Rect{
        lo.core_cards[0],  lo.core_cards[1],  lo.core_cards[2],  lo.core_cards[3],
        lo.mid_header,     lo.hero_card,      lo.files_card,     lo.recent_header,
        lo.recent_rows[0], lo.recent_rows[1], lo.recent_rows[2], lo.recent_rows[3],
        lo.mini_bar,
    };
    for (home_siblings) |r| try expectContained(lo.viewport, r);
    try expectPairwiseDisjoint(&home_siblings);

    const fwapp_siblings = [_]Rect{
        lo.core_cards[0], lo.core_cards[1],  lo.core_cards[2],  lo.core_cards[3],
        lo.mid_header,    lo.fwapp_tiles[0], lo.fwapp_tiles[1], lo.fwapp_tiles[2],
        lo.files_card,    lo.recent_header,  lo.recent_rows[0], lo.mini_bar,
    };
    for (fwapp_siblings) |r| try expectContained(lo.viewport, r);
    try expectPairwiseDisjoint(&fwapp_siblings);

    // Hero internals: 0 overlaps, 0 OOB.
    try expectPairwiseDisjoint(&.{ lo.hero_cover, lo.hero_body });
    try expectPairwiseDisjoint(&.{ lo.hero_kicker, lo.hero_title, lo.hero_subtitle, lo.hero_progress_row, lo.hero_actions });
    try expectPairwiseDisjoint(&.{ lo.hero_progress_bar, lo.hero_progress_pct });
    try expectPairwiseDisjoint(&.{ lo.hero_resume_pill, lo.hero_badge_pill });

    // QuickShade internals: 0 overlaps, 0 OOB.
    const shade_siblings = [_]Rect{
        lo.shade_header_band, lo.shade_eyebrow_left, lo.shade_eyebrow_right,
        lo.shade_warm_row,    lo.shade_cool_row,     lo.shade_toggles[0],
        lo.shade_toggles[1],  lo.shade_toggles[2],   lo.shade_toggles[3],
        lo.shade_handle,
    };
    for (shade_siblings) |r| try expectContained(lo.shade_panel, r);
    try expectPairwiseDisjoint(&shade_siblings);
    try expectPairwiseDisjoint(&.{ lo.shade_warm_icon, lo.shade_warm_label, lo.shade_warm_slider, lo.shade_warm_pct });
    try expectPairwiseDisjoint(&.{ lo.shade_cool_icon, lo.shade_cool_label, lo.shade_cool_slider, lo.shade_cool_pct });
}

test "launcher Layout.compute(480, 800) compact viewport has valid non-overlapping rects and zero OOB" {
    const lo = Layout.compute(480, 800, ui_gfx.Theme.epaper_light.pad_screen);
    try std.testing.expect(lo.compact);

    const home_siblings = [_]Rect{
        lo.core_cards[0],  lo.core_cards[1],  lo.core_cards[2],  lo.core_cards[3],
        lo.mid_header,     lo.hero_card,      lo.files_card,     lo.recent_header,
        lo.recent_rows[0], lo.recent_rows[1], lo.recent_rows[2], lo.recent_rows[3],
        lo.mini_bar,
    };
    for (home_siblings) |r| {
        try std.testing.expect(!r.isEmpty());
        try expectContained(lo.viewport, r);
    }
    try expectPairwiseDisjoint(&home_siblings);
    try expectPairwiseDisjoint(&.{ lo.hero_cover, lo.hero_body });
    try expectPairwiseDisjoint(&.{ lo.hero_kicker, lo.hero_title, lo.hero_subtitle, lo.hero_progress_row, lo.hero_actions });
    try expectPairwiseDisjoint(&.{ lo.hero_progress_bar, lo.hero_progress_pct });
    try expectPairwiseDisjoint(&.{ lo.hero_resume_pill, lo.hero_badge_pill });

    const shade_siblings = [_]Rect{
        lo.shade_header_band, lo.shade_eyebrow_left, lo.shade_eyebrow_right,
        lo.shade_warm_row,    lo.shade_cool_row,     lo.shade_toggles[0],
        lo.shade_toggles[1],  lo.shade_toggles[2],   lo.shade_toggles[3],
        lo.shade_handle,
    };
    for (shade_siblings) |r| {
        try std.testing.expect(!r.isEmpty());
        try expectContained(lo.shade_panel, r);
    }
    try expectPairwiseDisjoint(&shade_siblings);
    try expectPairwiseDisjoint(&.{ lo.shade_warm_icon, lo.shade_warm_label, lo.shade_warm_slider, lo.shade_warm_pct });
    try expectPairwiseDisjoint(&.{ lo.shade_cool_icon, lo.shade_cool_label, lo.shade_cool_slider, lo.shade_cool_pct });
}
