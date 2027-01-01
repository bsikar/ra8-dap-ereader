//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive layout geometry for the DAP app.
//! Shared by both `render.zig` and `interaction.zig` using `ui_gfx.Rect`
//! combinators so rendered controls and touch hitboxes never drift.
//! Preserves exact frozen `1072x1344` E2E/unit-test hitboxes (incl. Library
//! Track 0 `x=20..w-20, y=128..216` for `emu/e2e_boot.zig`) and adapts cleanly
//! down to compact viewports (`480x760`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_dsp = @import("dsp.zig");
const Rect = ui_gfx.Rect;

pub const Layout = struct {
    viewport: Rect = .{},
    body: Rect = .{},
    compact: bool = false,

    // Global chrome
    header: Rect = .{},
    header_back_pill: Rect = .{},
    header_icon: Rect = .{},
    header_title: Rect = .{},
    header_route_pill: Rect = .{},
    header_vol_pill: Rect = .{},
    nav_bar: Rect = .{},
    nav_tabs: [5]Rect = @splat(.{}),

    // Screen 1: Library
    browse_tabs: [9]Rect = @splat(.{}),
    lib_search_btn: Rect = .{},
    browse_rule_y: u16 = 0,
    lib_list: Rect = .{},
    lib_row_h: u16 = 88,
    lib_row_gap: u16 = 10,
    lib_empty_card: Rect = .{},
    lib_pager_prev: Rect = .{},
    lib_pager_label: Rect = .{},
    lib_pager_next: Rect = .{},
    lib_scrollbar: Rect = .{},
    lib_az_rail: Rect = .{},
    lib_drill_bar: Rect = .{},
    lib_drill_back: Rect = .{},
    lib_drill_play_all: Rect = .{},

    // Screen 2: Now Playing
    np_art: Rect = .{},
    np_title: Rect = .{},
    np_subtitle: Rect = .{},
    np_badges: [3]Rect = @splat(.{}),
    np_scrubber: Rect = .{},
    np_scrubber_hit: Rect = .{},
    np_time_pos: Rect = .{},
    np_track_count: Rect = .{},
    np_time_dur: Rect = .{},
    np_shuffle: Rect = .{},
    np_prev: Rect = .{},
    np_play_pause: Rect = .{},
    np_next: Rect = .{},
    np_repeat: Rect = .{},
    np_vol_card: Rect = .{},
    np_vol_dial: Rect = .{},
    np_vol_bar: Rect = .{},
    np_vol_btns: [3]Rect = @splat(.{}),
    np_vol_fine_btns: [2]Rect = @splat(.{}),
    np_vol_path: Rect = .{},
    np_seek_back_15: Rect = .{},
    np_seek_fwd_15: Rect = .{},
    np_overflow_pill: Rect = .{},
    np_fav_btn: Rect = .{},
    np_ab_back15: Rect = .{},
    np_ab_fwd30: Rect = .{},
    np_ab_speed: Rect = .{},
    np_ab_bm: Rect = .{},

    // Screen 3: 10-Band Parametric EQ
    eq_pills: [4]Rect = @splat(.{}),
    eq_axis_col: Rect = .{},
    eq_chart: Rect = .{},
    eq_freq_labels: [dap_dsp.eq_band_count]Rect = @splat(.{}),
    eq_info_card: Rect = .{},
    eq_fine_btns: [3]Rect = @splat(.{}),
    eq_preset_hdr: Rect = .{},
    eq_presets: [9]Rect = @splat(.{}),
    eq_peq_btns: [5]Rect = @splat(.{}), // Freq-/+, Q-/+, Type, Reset, Save

    // Screen 4: Output & Amp Stage
    amp_route_hdr: Rect = .{},
    amp_routes: [4]Rect = @splat(.{}),
    amp_mode_hdr: Rect = .{},
    amp_lineout_pill: Rect = .{},
    amp_modes: [2]Rect = @splat(.{}),
    amp_lockout: Rect = .{},
    amp_dac_card: Rect = .{},
    amp_tel_card: Rect = .{},

    // Screen 5: Field Recorder
    rec_status_card: Rect = .{},
    rec_vu_card: Rect = .{},
    rec_btns: [3]Rect = @splat(.{}),
    rec_wave_card: Rect = .{},
    rec_cfg_card: Rect = .{},
    rec_gain_minus: Rect = .{},
    rec_gain_plus: Rect = .{},
    rec_hpf_toggle: Rect = .{},
    rec_clips_card: Rect = .{},
    rec_footer: Rect = .{},

    // Track Action Sheet & Track Info modal overlays
    track_sheet_card: Rect = .{},
    track_sheet_title: Rect = .{},
    track_sheet_subtitle: Rect = .{},
    track_sheet_btns: [4]Rect = @splat(.{}),
    track_sheet_cancel_rule_y: u16 = 0,
    track_sheet_cancel: Rect = .{},

    track_info_card: Rect = .{},
    track_info_title: Rect = .{},
    track_info_rows: [5]Rect = @splat(.{}),
    track_info_close: Rect = .{},
    safety_modal_card: Rect = .{},
    safety_modal_cancel: Rect = .{},
    safety_modal_confirm: Rect = .{},
    err_banner: Rect = .{},
    err_skip_btn: Rect = .{},
    err_dismiss_btn: Rect = .{},
    sheet_card: Rect = .{},
    sheet_title: Rect = .{},
    sheet_close_btn: Rect = .{},
    sheet_action_a: Rect = .{},
    sheet_action_b: Rect = .{},

    pub fn compute(w: u16, h: u16, has_lockout: bool) Layout {
        var lo: Layout = .{
            .viewport = Rect.init(0, 0, w, h),
            .compact = (w < 720 or h < 960),
        };
        if (w < 16 or h < 16) return lo;

        // Global Header + 5-Tab Bottom Navigation
        const hdr_h: u16 = if (lo.compact) @min(52, h / 6) else @min(64, h / 4);
        const nav_h: u16 = if (lo.compact) @min(60, h / 5) else @min(76, h / 4);
        const top_sp = lo.viewport.splitTop(hdr_h);
        lo.header = top_sp.top;
        const bot_sp = top_sp.rest.splitBottom(nav_h);
        lo.nav_bar = bot_sp.bottom;
        const body = bot_sp.rest;
        lo.body = body;

        computeHeader(&lo);
        for (0..5) |i| {
            lo.nav_tabs[i] = lo.nav_bar.gridCell(5, 1, @intCast(i), 0, 0, 0);
        }

        computeLibrary(&lo, body);
        computeNowPlaying(&lo, body);
        computeEq(&lo, body);
        computeOutputAmp(&lo, body, has_lockout);
        computeRecorder(&lo, body);
        computeTrackModals(&lo);
        computeErrorBanner(&lo);
        return lo;
    }

    /// Returns the visual card rect for Library track `row_idx` (empty if below list area).
    pub fn libraryRowCard(self: *const Layout, row_idx: usize) Rect {
        if (self.lib_list.isEmpty() or self.lib_row_h == 0) return .{};
        const ry_u32: u32 = @as(u32, self.lib_list.y) + @as(u32, @intCast(row_idx)) * self.lib_row_h;
        if (ry_u32 + self.lib_row_h > self.lib_list.bottom()) return .{};
        return Rect.init(self.lib_list.x, @intCast(ry_u32), self.lib_list.w, self.lib_row_h -| self.lib_row_gap);
    }

    /// Returns the full touch hit rect for Library track `row_idx`.
    pub fn libraryListFor(self: *const Layout, drilled: bool) Rect {
        if (!drilled or self.lib_drill_bar.isEmpty()) return self.lib_list;
        const dy = self.lib_drill_bar.h +| 8;
        if (self.lib_list.h <= dy) return .{};
        return Rect.init(self.lib_list.x, self.lib_list.y +| dy, self.lib_list.w, self.lib_list.h -| dy);
    }

    pub fn libraryRowCardFor(self: *const Layout, row_idx: usize, drilled: bool) Rect {
        const list = self.libraryListFor(drilled);
        if (list.isEmpty() or self.lib_row_h == 0) return .{};
        const y_off: u32 = @as(u32, @intCast(row_idx)) * self.lib_row_h;
        if (y_off + self.lib_row_h > list.h) return .{};
        const card_h = self.lib_row_h -| self.lib_row_gap;
        if (card_h < 24) return .{};
        return Rect.init(list.x, list.y +| @as(u16, @intCast(y_off)), list.w, card_h);
    }

    pub fn libraryRowHitFor(self: *const Layout, row_idx: usize, drilled: bool) Rect {
        const list = self.libraryListFor(drilled);
        if (list.isEmpty() or self.lib_row_h == 0) return .{};
        const y_off: u32 = @as(u32, @intCast(row_idx)) * self.lib_row_h;
        if (y_off + self.lib_row_h > list.h) return .{};
        return Rect.init(list.x, list.y +| @as(u16, @intCast(y_off)), list.w, self.lib_row_h);
    }

    fn computeErrorBanner(lo: *Layout) void {
        const w = lo.viewport.w;
        const h = lo.viewport.h;
        if (w < 240 or h < 240) return;
        const bh: u16 = if (lo.compact) 82 else 96;
        const pad: u16 = if (lo.compact) 12 else 24;
        const nav_top: u16 = if (!lo.nav_bar.isEmpty()) lo.nav_bar.y else h;
        if (nav_top <= bh + 12) return;
        lo.err_banner = Rect.init(pad, nav_top -| bh -| 10, w -| (pad * 2), bh);
        const btn_h: u16 = if (lo.compact) 34 else 40;
        const btn_y: u16 = lo.err_banner.y +| (lo.err_banner.h -| btn_h) / 2;
        const dis_w: u16 = if (lo.compact) 84 else 116;
        const skip_w: u16 = if (lo.compact) 96 else 132;
        lo.err_dismiss_btn = Rect.init(lo.err_banner.right() -| 12 -| dis_w, btn_y, dis_w, btn_h);
        lo.err_skip_btn = Rect.init(lo.err_dismiss_btn.x -| 10 -| skip_w, btn_y, skip_w, btn_h);
    }

    pub fn libraryRowHit(self: *const Layout, row_idx: usize) Rect {
        if (self.lib_list.isEmpty() or self.lib_row_h == 0) return .{};
        const ry_u32: u32 = @as(u32, self.lib_list.y) + @as(u32, @intCast(row_idx)) * self.lib_row_h;
        if (ry_u32 + self.lib_row_h > self.lib_list.bottom()) return .{};
        return Rect.init(self.lib_list.x, @intCast(ry_u32), self.lib_list.w, self.lib_row_h);
    }

    pub fn libraryRowsPerPage(self: *const Layout) usize {
        if (self.lib_list.isEmpty() or self.lib_row_h == 0) return 1;
        return @max(@as(usize, 1), @as(usize, self.lib_list.h / self.lib_row_h));
    }

    fn computeHeader(lo: *Layout) void {
        const w = lo.viewport.w;
        const hh = lo.header.h;
        const pad: u16 = 16;
        var rem = lo.header.insetXY(pad, 0);

        const pill_h: u16 = @min(if (lo.compact) @as(u16, 34) else 40, hh -| 8);
        const pill_y: u16 = (hh -| pill_h) / 2;

        if (w >= 320 and hh >= 44) {
            const back_w: u16 = if (lo.compact) 92 else 112;
            const sp_b = rem.splitLeft(back_w);
            lo.header_back_pill = Rect.init(sp_b.left.x, pill_y, sp_b.left.w, pill_h);
            rem = sp_b.rest.splitLeft(@min(12, sp_b.rest.w)).rest;
        }
        if (w > 220) {
            const vol_w: u16 = if (lo.compact) 118 else 180;
            const sp = rem.splitRight(vol_w);
            lo.header_vol_pill = Rect.init(sp.right.x, pill_y, sp.right.w, pill_h);
            rem = sp.rest.splitRight(@min(12, sp.rest.w)).rest;
        }
        if (w > 560) {
            const rt_w: u16 = 148;
            const sp = rem.splitRight(rt_w);
            lo.header_route_pill = Rect.init(sp.right.x, pill_y, sp.right.w, pill_h);
            rem = sp.rest.splitRight(@min(12, sp.rest.w)).rest;
        }
        if (w > 640 and rem.w >= 180) {
            const sr_w: u16 = 86;
            const sp = rem.splitRight(sr_w);
            lo.lib_search_btn = Rect.init(sp.right.x, pill_y, sp.right.w, pill_h);
            rem = sp.rest.splitRight(@min(10, sp.rest.w)).rest;
        }
        if (w >= 96 and rem.w >= 48) {
            const ic_sz: u16 = if (lo.compact) 22 else 28;
            const sp = rem.splitLeft(ic_sz);
            lo.header_icon = Rect.init(sp.left.x, (hh -| ic_sz) / 2, ic_sz, ic_sz);
            const t_rem = sp.rest.splitLeft(@min(10, sp.rest.w)).rest;
            lo.header_title = Rect.init(t_rem.x, 4, t_rem.w, hh -| 8);
        }
    }

    fn computeLibrary(lo: *Layout, body: Rect) void {
        const w = lo.viewport.w;
        const h = lo.viewport.h;
        if (!lo.compact) {
            // Frozen e2e_boot.zig / interaction.zig coordinates:
            // browse tabs inset 20px matching lib_list.x=20; track rows list_top=128, row_h=88
            const tab_strip = Rect.init(20, 66, w -| 40, 46);
            for (0..9) |i| {
                lo.browse_tabs[i] = tab_strip.gridCell(9, 1, @intCast(i), 0, 0, 0);
            }
            lo.browse_rule_y = 116;
            const list_top: u16 = 128;
            const pager_h: u16 = 48;
            const list_bottom: u16 = h -| 96;
            lo.lib_row_h = 88;
            lo.lib_row_gap = 10;
            if (list_bottom > list_top + pager_h + 88 and w > 40) {
                const list_h = list_bottom -| list_top -| (pager_h + 8);
                const az_w: u16 = if (w >= 640) 28 else 0;
                lo.lib_list = Rect.init(20, list_top, w -| 40 -| (if (az_w > 0) az_w + 6 else 0), list_h);
                if (az_w > 0) {
                    lo.lib_az_rail = Rect.init(w -| 16 -| az_w, list_top, az_w, list_h);
                }
                const drill_h: u16 = 46;
                lo.lib_drill_bar = Rect.init(20, list_top, lo.lib_list.w, drill_h);
                lo.lib_drill_back = Rect.init(20, list_top +| 4, 116, drill_h -| 8);
                lo.lib_drill_play_all = Rect.init(lo.lib_drill_bar.right() -| 144, list_top +| 4, 144, drill_h -| 8);
                const py = lo.lib_list.bottom() +| 8;
                const pw: u16 = 180;
                lo.lib_pager_prev = Rect.init(20, py, pw, pager_h);
                lo.lib_pager_next = Rect.init(w -| 20 -| pw, py, pw, pager_h);
                lo.lib_pager_label = Rect.init(20 +| pw +| 12, py, w -| 40 -| (pw * 2 +| 24), pager_h);
                lo.lib_scrollbar = Rect.init(w -| 12, list_top, 6, list_h);
            } else if (list_bottom > list_top and w > 40) {
                lo.lib_list = Rect.init(20, list_top, w -| 40, list_bottom -| list_top);
            }
            if (w > 120 and !lo.lib_list.isEmpty() and lo.lib_list.h >= 220) {
                const cw = @min(w -| 64, 540);
                const ch: u16 = 180;
                const cy: u16 = lo.lib_list.y +| (lo.lib_list.h -| ch) / 2;
                lo.lib_empty_card = Rect.init((w -| cw) / 2, cy, cw, ch);
            }
            return;
        }

        const sp_tabs = body.splitTop(@min(38, body.h));
        const tab_band = sp_tabs.top.insetXY(12, 0);
        for (0..9) |i| {
            lo.browse_tabs[i] = tab_band.gridCell(9, 1, @intCast(i), 0, 0, 0);
        }
        lo.browse_rule_y = sp_tabs.top.bottom() +| 3;
        const full_list = sp_tabs.rest.insetXY(12, 8);
        const list_area = if (full_list.h >= 160) blk: {
            const sp_pg = full_list.splitBottom(38);
            const pw: u16 = @min(110, sp_pg.bottom.w / 3);
            lo.lib_pager_prev = Rect.init(sp_pg.bottom.x, sp_pg.bottom.y, pw, sp_pg.bottom.h);
            lo.lib_pager_next = Rect.init(sp_pg.bottom.right() -| pw, sp_pg.bottom.y, pw, sp_pg.bottom.h);
            lo.lib_pager_label = Rect.init(sp_pg.bottom.x +| pw +| 6, sp_pg.bottom.y, sp_pg.bottom.w -| (pw * 2 +| 12), sp_pg.bottom.h);
            break :blk sp_pg.rest.splitBottom(6).rest;
        } else full_list;
        lo.lib_list = list_area;
        lo.lib_row_h = 68;
        lo.lib_row_gap = 8;
        if (list_area.h >= 120 and list_area.w >= 200) {
            const dh: u16 = 38;
            lo.lib_drill_bar = Rect.init(list_area.x, list_area.y, list_area.w, dh);
            lo.lib_drill_back = Rect.init(list_area.x, list_area.y +| 3, 84, dh -| 6);
            lo.lib_drill_play_all = Rect.init(list_area.right() -| 104, list_area.y +| 3, 104, dh -| 6);
        }
        if (list_area.w >= 120 and list_area.h >= 120) {
            const cw = @min(list_area.w -| 16, 360);
            const ch: u16 = 124;
            lo.lib_empty_card = Rect.init(list_area.x +| (list_area.w -| cw) / 2, list_area.y +| (list_area.h -| ch) / 2, cw, ch);
        }
    }

    fn computeNowPlaying(lo: *Layout, body: Rect) void {
        const w = lo.viewport.w;
        const h = lo.viewport.h;
        if (!lo.compact) {
            // Frozen interaction.zig / os_adapter.zig coordinates on 1072x1344
            const art_size: u16 = @min(440, w -| 80);
            const art_x: u16 = (w -| art_size) / 2;
            lo.np_art = Rect.init(art_x, 84, art_size, art_size);

            const info_y: u16 = lo.np_art.bottom() +| 20;
            const text_w: u16 = w -| 72;
            lo.np_title = Rect.init(36, info_y, text_w, 44);
            lo.np_subtitle = Rect.init(36, info_y +| 48, text_w, 32);

            const badge_y: u16 = info_y +| 92;
            if (w >= 720) {
                const bx: u16 = (w -| 564) / 2;
                lo.np_badges[0] = Rect.init(bx, badge_y, 340, 40);
                lo.np_badges[1] = Rect.init(bx +| 360, badge_y, 204, 40);
                if (bx +| 676 <= w -| 20) lo.np_fav_btn = Rect.init(bx +| 580, badge_y, 96, 40);
            } else {
                lo.np_badges[0] = Rect.init(36, badge_y, @min(text_w, 340), 38);
            }
            if (art_x >= 164) {
                lo.np_ab_back15 = Rect.init(36, lo.np_art.y +| 136, 112, 44);
                lo.np_ab_speed = Rect.init(36, lo.np_art.y +| 196, 112, 44);
                lo.np_ab_fwd30 = Rect.init(w -| 148, lo.np_art.y +| 136, 112, 44);
                lo.np_ab_bm = Rect.init(w -| 148, lo.np_art.y +| 196, 112, 44);
            }

            const bar_y: u16 = @min(92 +| art_size +| 28 +| 172, h -| 240);
            const bar_w: u16 = w -| 72;
            lo.np_scrubber = Rect.init(36, bar_y, bar_w, 26);
            lo.np_scrubber_hit = Rect.init(36, bar_y -| 16, bar_w, 52);

            lo.np_time_pos = Rect.init(36, bar_y +| 30, 140, 26);
            if (w > 400) lo.np_track_count = Rect.init(180, bar_y +| 34, w -| 360, 22);
            if (w > 200) lo.np_time_dur = Rect.init(w -| 176, bar_y +| 30, 140, 26);

            const ctrl_y: u16 = bar_y +| 68;
            const row_w: u16 = 664;
            const start_x: u16 = if (w > row_w) (w - row_w) / 2 else 36;
            if (w >= 960 and start_x >= 140) {
                lo.np_shuffle = Rect.init(start_x -| 116, ctrl_y +| 8, 84, 52);
                lo.np_repeat = Rect.init(start_x +| row_w +| 32, ctrl_y +| 8, 84, 52);
            }
            lo.np_prev = Rect.init(start_x, ctrl_y, 200, 68);
            lo.np_play_pause = Rect.init(start_x +| 232, ctrl_y, 200, 68);
            lo.np_next = Rect.init(start_x +| 464, ctrl_y, 200, 68);

            const vol_y: u16 = ctrl_y +| 106;
            const nav_y: u16 = lo.nav_bar.y;
            if (vol_y +| 240 < nav_y and w >= 720) {
                const vh_c: u16 = @min(328, nav_y -| vol_y -| 20);
                lo.np_vol_card = Rect.init(36, vol_y, w -| 72, vh_c);
                const sp = lo.np_vol_card.splitLeft(336);
                lo.np_vol_dial = sp.left;
                const r_pane = sp.rest.insetXY(0, 20).splitRight(32).rest;
                lo.np_vol_bar = Rect.init(r_pane.x, lo.np_vol_card.y +| 54, r_pane.w, 22);
                const btn_row = Rect.init(r_pane.x, lo.np_vol_card.y +| 112, r_pane.w, 52);
                for (0..3) |bi| {
                    lo.np_vol_btns[bi] = btn_row.gridCell(3, 1, @intCast(bi), 0, 16, 0);
                }
                if (vh_c >= 286) {
                    const fine_row = Rect.init(r_pane.x, lo.np_vol_card.y +| 172, r_pane.w, 34);
                    lo.np_vol_fine_btns[0] = fine_row.gridCell(2, 1, 0, 0, 16, 0);
                    lo.np_vol_fine_btns[1] = fine_row.gridCell(2, 1, 1, 0, 16, 0);
                    lo.np_vol_path = Rect.init(r_pane.x, lo.np_vol_card.y +| 214, r_pane.w, vh_c -| 222);
                } else if (vh_c >= 248) {
                    lo.np_vol_path = Rect.init(r_pane.x, lo.np_vol_card.y +| 184, r_pane.w, vh_c -| 196);
                }
            }
            return;
        }

        // Compact responsive Now Playing (e.g. 480x760)
        const inner = body.insetXY(16, 10);
        if (inner.w < 120 or inner.h < 220) return;

        const art_sz: u16 = @min(@min(inner.w -| 32, inner.h / 3), 210);
        const s0 = inner.splitTop(art_sz);
        lo.np_art = Rect.init(inner.x +| (inner.w -| art_sz) / 2, s0.top.y, art_sz, art_sz);

        var cur = s0.rest.splitTop(10).rest;
        const s_tit = cur.splitTop(34);
        lo.np_title = s_tit.top;
        cur = s_tit.rest.splitTop(4).rest;

        const s_sub = cur.splitTop(24);
        lo.np_subtitle = s_sub.top;
        cur = s_sub.rest.splitTop(8).rest;

        const s_bdg = cur.splitTop(28);
        const bw = @min(inner.w, 260);
        lo.np_badges[0] = Rect.init(inner.x +| (inner.w -| bw) / 2, s_bdg.top.y, bw, 28);
        cur = s_bdg.rest.splitTop(12).rest;

        const s_scr = cur.splitTop(24);
        lo.np_scrubber = s_scr.top;
        lo.np_scrubber_hit = Rect.init(s_scr.top.x, s_scr.top.y -| 8, s_scr.top.w, 40);
        cur = s_scr.rest.splitTop(2).rest;

        const s_tm = cur.splitTop(22);
        lo.np_time_pos = s_tm.top.gridCell(3, 1, 0, 0, 4, 0);
        lo.np_track_count = s_tm.top.gridCell(3, 1, 1, 0, 4, 0);
        lo.np_time_dur = s_tm.top.gridCell(3, 1, 2, 0, 4, 0);
        cur = s_tm.rest.splitTop(10).rest;

        const s_tr = cur.splitTop(56);
        lo.np_shuffle = s_tr.top.gridCell(5, 1, 0, 0, 6, 0);
        lo.np_prev = s_tr.top.gridCell(5, 1, 1, 0, 6, 0);
        lo.np_play_pause = s_tr.top.gridCell(5, 1, 2, 0, 6, 0);
        lo.np_next = s_tr.top.gridCell(5, 1, 3, 0, 6, 0);
        lo.np_repeat = s_tr.top.gridCell(5, 1, 4, 0, 6, 0);
        cur = s_tr.rest.splitTop(12).rest;

        if (cur.h >= 92) {
            lo.np_vol_card = Rect.init(cur.x, cur.y, cur.w, @min(cur.h, 118));
            const vin = lo.np_vol_card.insetXY(14, 12);
            const v_bar_sp = vin.splitTop(20);
            lo.np_vol_bar = v_bar_sp.top;
            const v_btn_sp = v_bar_sp.rest.splitTop(10).rest;
            if (v_btn_sp.h >= 36) {
                const brow = Rect.init(v_btn_sp.x, v_btn_sp.y, v_btn_sp.w, @min(v_btn_sp.h, 42));
                for (0..3) |bi| lo.np_vol_btns[bi] = brow.gridCell(3, 1, @intCast(bi), 0, 10, 0);
            }
        }
    }

    fn computeEq(lo: *Layout, body: Rect) void {
        const w = lo.viewport.w;
        const h = lo.viewport.h;
        if (!lo.compact) {
            // Frozen interaction.zig geometry on 1072x1344
            lo.eq_pills[0] = Rect.init(24, 76, 260, 42);
            if (w > 640) {
                lo.eq_pills[1] = Rect.init(298, 76, 256, 42);
                lo.eq_pills[2] = Rect.init(568, 76, 276, 42);
            }
            if (w > 220) {
                lo.eq_pills[3] = Rect.init(w -| 196, 76, 172, 42);
            }

            const chart_top: u16 = 148;
            const chart_h: u16 = @min(560, h -| 340);
            const margin_l: u16 = 92;
            const margin_r: u16 = 32;
            const usable_w: u16 = w -| (margin_l + margin_r);
            if (usable_w >= 40 and chart_h >= 40) {
                lo.eq_axis_col = Rect.init(8, chart_top, 76, chart_h);
                lo.eq_chart = Rect.init(margin_l, chart_top, usable_w, chart_h);
                const col_w = usable_w / @as(u16, dap_dsp.eq_band_count);
                for (0..dap_dsp.eq_band_count) |b| {
                    const lx = margin_l +| @as(u16, @intCast(b)) *| col_w +| 4;
                    lo.eq_freq_labels[b] = Rect.init(lx, chart_top +| chart_h +| 12, col_w -| 8, 28);
                }
            }

            const card_y: u16 = chart_top +| chart_h +| 56;
            const nav_y: u16 = lo.nav_bar.y;
            if (card_y +| 128 < nav_y and w > 320) {
                lo.eq_info_card = Rect.init(32, card_y, w -| 64, 124);
                if (w >= 860) {
                    const bx = w -| 396;
                    lo.eq_fine_btns[0] = Rect.init(bx, card_y +| 36, 108, 52);
                    lo.eq_fine_btns[1] = Rect.init(bx +| 120, card_y +| 36, 100, 52);
                    lo.eq_fine_btns[2] = Rect.init(bx +| 232, card_y +| 36, 108, 52);
                }

                // PEQ Freq / Q / Type / Reset Flat / Save Custom strip inside bottom of eq_info_card
                const peq_row = Rect.init(32, card_y +| 130, w -| 64, 34);
                for (0..5) |pi| lo.eq_peq_btns[pi] = peq_row.gridCell(5, 1, @intCast(pi), 0, 10, 0);

                const grid_y: u16 = card_y +| 172;
                if (grid_y +| 128 < nav_y and w >= 520) {
                    lo.eq_preset_hdr = Rect.init(36, grid_y, 240, 22);
                    const grid_area = Rect.init(32, grid_y +| 26, w -| 64, @min(nav_y -| (grid_y +| 34), 114));
                    for (0..9) |idx| {
                        lo.eq_presets[idx] = grid_area.gridCell(3, 3, @intCast(idx % 3), @intCast(idx / 3), 12, 8);
                    }
                }
            }
            return;
        }

        // Compact responsive EQ (480x760)
        const inner = body.insetXY(14, 10);
        if (inner.w < 120 or inner.h < 180) return;

        const sp_p1 = inner.splitTop(32);
        lo.eq_pills[0] = sp_p1.top.gridCell(2, 1, 0, 0, 8, 0);
        lo.eq_pills[3] = sp_p1.top.gridCell(2, 1, 1, 0, 8, 0);
        const sp_p = sp_p1.rest.splitTop(6).rest.splitTop(32);
        lo.eq_pills[1] = sp_p.top.gridCell(2, 1, 0, 0, 8, 0);
        lo.eq_pills[2] = sp_p.top.gridCell(2, 1, 1, 0, 8, 0);

        const after_p = sp_p.rest.splitTop(10).rest;
        const chart_h: u16 = @min(240, after_p.h / 2);
        const sp_ch = after_p.splitTop(chart_h);
        const axis_sp = sp_ch.top.splitLeft(54);
        lo.eq_axis_col = axis_sp.left;
        lo.eq_chart = axis_sp.rest.splitLeft(6).rest;

        const sp_lbl = sp_ch.rest.splitTop(6).rest.splitTop(22);
        if (lo.eq_chart.w >= 40) {
            const cw = lo.eq_chart.w / @as(u16, dap_dsp.eq_band_count);
            for (0..dap_dsp.eq_band_count) |b| {
                lo.eq_freq_labels[b] = Rect.init(lo.eq_chart.x +| @as(u16, @intCast(b)) *| cw +| 2, sp_lbl.top.y, cw -| 4, 22);
            }
        }

        var rem = sp_lbl.rest.splitTop(10).rest;
        if (rem.h >= 72) {
            const sp_ic = rem.splitTop(72);
            lo.eq_info_card = sp_ic.top;
            rem = sp_ic.rest.splitTop(10).rest;
        }
        if (rem.h >= 110) {
            const sp_ph = rem.splitTop(20);
            lo.eq_preset_hdr = sp_ph.top;
            const pgrid = sp_ph.rest.splitTop(6).rest;
            const gh = @min(pgrid.h, 88);
            const grect = Rect.init(pgrid.x, pgrid.y, pgrid.w, gh);
            for (0..8) |idx| {
                lo.eq_presets[idx] = grect.gridCell(4, 2, @intCast(idx % 4), @intCast(idx / 4), 8, 8);
            }
        }
    }

    fn computeOutputAmp(lo: *Layout, body: Rect, has_lockout: bool) void {
        const w = lo.viewport.w;
        if (!lo.compact) {
            // Frozen interaction.zig coordinates on 1072x1344
            const card_w: u16 = (w -| 100) / 2;
            if (card_w < 40) return;
            lo.amp_route_hdr = Rect.init(32, 84, w -| 64, 24);
            for (0..4) |idx| {
                const cx = 32 +| @as(u16, @intCast(idx % 2)) *| (card_w +| 36);
                const cy = 120 +| @as(u16, @intCast(idx / 2)) *| 124;
                lo.amp_routes[idx] = Rect.init(cx, cy, card_w, 100);
            }
            if (w >= 640) {
                lo.amp_mode_hdr = Rect.init(32, 382, w -| 312, 24);
                lo.amp_lineout_pill = Rect.init(w -| 264, 376, 232, 34);
            } else {
                lo.amp_mode_hdr = Rect.init(32, 382, w -| 64, 24);
            }
            for (0..2) |idx| {
                const cx = 32 +| @as(u16, @intCast(idx)) *| (card_w +| 36);
                lo.amp_modes[idx] = Rect.init(cx, 418, card_w, 108);
            }
            const tel_y: u16 = if (has_lockout) blk: {
                lo.amp_lockout = Rect.init(32, 546, w -| 64, 66);
                break :blk 628;
            } else 548;

            const nav_y: u16 = lo.nav_bar.y;
            if (tel_y +| 240 < nav_y and w > 320) {
                lo.amp_dac_card = Rect.init(32, tel_y, w -| 64, 236);
            }
            const bar_y: u16 = tel_y +| 254;
            if (bar_y +| 220 < nav_y and w > 320) {
                lo.amp_tel_card = Rect.init(32, bar_y, w -| 64, @min(276, nav_y -| bar_y -| 18));
            }
            return;
        }

        // Compact responsive Output & Amp (480x760)
        const inner = body.insetXY(14, 10);
        if (inner.w < 120 or inner.h < 240) return;

        const sp_rh = inner.splitTop(20);
        lo.amp_route_hdr = sp_rh.top;
        var cur = sp_rh.rest.splitTop(6).rest;

        const sp_rg = cur.splitTop(136);
        for (0..4) |idx| {
            lo.amp_routes[idx] = sp_rg.top.gridCell(2, 2, @intCast(idx % 2), @intCast(idx / 2), 10, 10);
        }
        cur = sp_rg.rest.splitTop(10).rest;

        const sp_mh = cur.splitTop(20);
        lo.amp_mode_hdr = sp_mh.top;
        cur = sp_mh.rest.splitTop(6).rest;

        const sp_mg = cur.splitTop(66);
        for (0..2) |idx| {
            lo.amp_modes[idx] = sp_mg.top.gridCell(2, 1, @intCast(idx), 0, 10, 0);
        }
        cur = sp_mg.rest.splitTop(10).rest;

        if (has_lockout and cur.h >= 46) {
            const sp_lk = cur.splitTop(42);
            lo.amp_lockout = sp_lk.top;
            cur = sp_lk.rest.splitTop(8).rest;
        }
        if (cur.h >= 140) {
            const dac_h: u16 = @min(140, cur.h / 2);
            const sp_dac = cur.splitTop(dac_h);
            lo.amp_dac_card = sp_dac.top;
            cur = sp_dac.rest.splitTop(8).rest;
        }
        if (cur.h >= 120) {
            lo.amp_tel_card = cur;
        }
    }

    fn computeRecorder(lo: *Layout, body: Rect) void {
        const pad_x: u16 = if (lo.compact) 14 else 32;
        const pad_y: u16 = if (lo.compact) 12 else 20;
        const inner = body.insetXY(pad_x, pad_y);
        if (inner.w < 80 or inner.h < 120) return;

        const st_h: u16 = if (lo.compact) 104 else 132;
        const sp_st = inner.splitTop(st_h);
        lo.rec_status_card = sp_st.top;

        var cur = sp_st.rest.splitTop(if (lo.compact) 12 else 20).rest;
        const vu_h: u16 = if (lo.compact) 130 else 168;
        if (cur.h >= vu_h) {
            const sp_vu = cur.splitTop(vu_h);
            lo.rec_vu_card = sp_vu.top;
            cur = sp_vu.rest.splitTop(if (lo.compact) 16 else 32).rest;
        }
        const btn_h: u16 = if (lo.compact) 52 else 68;
        if (cur.h >= btn_h and inner.w >= 260) {
            const sp_bt = cur.splitTop(btn_h);
            const gap: u16 = if (lo.compact) 10 else 20;
            for (0..3) |bi| lo.rec_btns[bi] = sp_bt.top.gridCell(3, 1, @intCast(bi), 0, gap, 0);
            cur = sp_bt.rest.splitTop(if (lo.compact) 12 else 20).rest;
        }

        // Rolling E-Ink level strip + Gain/HPF conditioning + Saved Clips panel
        const wave_h: u16 = if (lo.compact) 100 else 228;
        if (cur.h >= wave_h and inner.w >= 260) {
            const sp_w = cur.splitTop(wave_h);
            lo.rec_wave_card = sp_w.top;
            cur = sp_w.rest.splitTop(if (lo.compact) 12 else 20).rest;
        }
        const cfg_h: u16 = if (lo.compact) 84 else 156;
        if (cur.h >= cfg_h and inner.w >= 260) {
            const sp_c = cur.splitTop(cfg_h);
            lo.rec_cfg_card = sp_c.top;
            const c = lo.rec_cfg_card;
            const pad_c: u16 = if (lo.compact) 12 else 20;
            const row_y: u16 = c.y +| (if (lo.compact) @as(u16, 36) else 76);
            const row_h: u16 = if (lo.compact) 36 else 52;
            const half_w: u16 = (c.w -| pad_c * 3) / 2;
            if (half_w >= 88 and row_y +| row_h <= c.bottom()) {
                const bw: u16 = @min(if (lo.compact) @as(u16, 56) else 96, half_w / 3);
                lo.rec_gain_minus = Rect.init(c.x +| pad_c, row_y, bw, row_h);
                lo.rec_gain_plus = Rect.init(c.x +| pad_c +| half_w -| bw, row_y, bw, row_h);
                lo.rec_hpf_toggle = Rect.init(c.x +| pad_c * 2 +| half_w, row_y, half_w, row_h);
            }
            cur = sp_c.rest.splitTop(if (lo.compact) 12 else 20).rest;
        }
        if (cur.h >= 84 and inner.w >= 260) {
            lo.rec_clips_card = Rect.init(cur.x, cur.y, cur.w, @min(if (lo.compact) @as(u16, 120) else 276, cur.h));
        } else if (cur.h >= 24) {
            lo.rec_footer = Rect.init(cur.x, cur.y, cur.w, 26);
        }
    }

    fn computeTrackModals(lo: *Layout) void {
        const w = lo.viewport.w;
        const h = lo.viewport.h;
        if (w < 200 or h < 280) return;

        // Track Action Sheet: [Play Now, Play Next, Add to Queue, Track Info] + divider + Cancel
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const btn_h: u16 = if (lo.compact) 46 else 56;
        const gap: u16 = if (lo.compact) 8 else 10;
        const cancel_extra: u16 = if (lo.compact) 12 else 18;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        const hdr_h: u16 = if (lo.compact) 66 else 78;
        const mh: u16 = @min(hdr_h +| 5 * btn_h +| 4 * gap +| cancel_extra +| 28, h -| 36);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        lo.track_sheet_card = Rect.init(mx, my, mw, mh);
        lo.track_sheet_title = Rect.init(mx +| pad_x, my +| 14, mw -| pad_x * 2, 30);
        lo.track_sheet_subtitle = Rect.init(mx +| pad_x, my +| 44, mw -| pad_x * 2, 22);

        const list_top = my +| hdr_h;
        const avail_h = (my +| mh) -| list_top -| 16;
        const eff_h: u16 = @min(btn_h, (avail_h -| (4 * gap +| cancel_extra)) / 5);
        if (eff_h >= 24) {
            for (0..4) |i| {
                const by = list_top +| @as(u16, @intCast(i)) *| (eff_h +| gap);
                lo.track_sheet_btns[i] = Rect.init(mx +| pad_x, by, mw -| pad_x * 2, eff_h);
            }
            const last_bot = lo.track_sheet_btns[3].bottom();
            lo.track_sheet_cancel_rule_y = last_bot +| (gap +| cancel_extra) / 2;
            const cy = last_bot +| gap +| cancel_extra;
            lo.track_sheet_cancel = Rect.init(mx +| pad_x, cy, mw -| pad_x * 2, eff_h);
        }

        // Track Info modal card
        const iw: u16 = @min(@as(u16, 640), w -| 40);
        const ih: u16 = @min(if (lo.compact) @as(u16, 320) else 380, h -| 36);
        const ix: u16 = (w -| iw) / 2;
        const iy: u16 = (h -| ih) / 2;
        lo.track_info_card = Rect.init(ix, iy, iw, ih);
        const inner = lo.track_info_card.insetXY(pad_x, 20);
        const s_tit = inner.splitTop(36);
        lo.track_info_title = s_tit.top;
        const close_h: u16 = if (lo.compact) 44 else 52;
        const s_bot = s_tit.rest.splitBottom(close_h);
        lo.track_info_close = s_bot.bottom;
        const rows_area = s_bot.rest.insetXY(0, 10);
        const rgap: u16 = 6;
        const rh: u16 = (rows_area.h -| 4 * rgap) / 5;
        if (rh >= 20) {
            for (0..5) |i| {
                const ry = rows_area.y +| @as(u16, @intCast(i)) *| (rh +| rgap);
                lo.track_info_rows[i] = Rect.init(rows_area.x, ry, rows_area.w, rh);
            }
        }

        // Safety Confirmation Modal (Desktop-HV / Fixed Line-Out)
        const sw: u16 = @min(@as(u16, 600), w -| 40);
        const sh: u16 = @min(if (lo.compact) @as(u16, 250) else 290, h -| 40);
        const sx: u16 = (w -| sw) / 2;
        const sy: u16 = (h -| sh) / 2;
        lo.safety_modal_card = Rect.init(sx, sy, sw, sh);
        const sin = lo.safety_modal_card.insetXY(pad_x, 20);
        const btn_band = sin.splitBottom(if (lo.compact) 46 else 54).bottom;
        lo.safety_modal_cancel = btn_band.gridCell(2, 1, 0, 0, 14, 0);
        lo.safety_modal_confirm = btn_band.gridCell(2, 1, 1, 0, 14, 0);

        // Up-Next Queue / Playlist Editor / Bookmarks overlay sheet
        const qsw: u16 = @min(@as(u16, 760), w -| 32);
        const qsh: u16 = @min(if (lo.compact) @as(u16, 440) else 620, h -| 48);
        lo.sheet_card = Rect.init((w -| qsw) / 2, (h -| qsh) / 2, qsw, qsh);
        const qin = lo.sheet_card.insetXY(20, 16);
        lo.sheet_title = Rect.init(qin.x, qin.y, qin.w -| 110, 38);
        lo.sheet_close_btn = Rect.init(qin.right() -| 96, qin.y, 96, 38);
        const foot_y = qin.bottom() -| 44;
        const act_w: u16 = @min(180, (qin.w -| 16) / 2);
        lo.sheet_action_a = Rect.init(qin.x, foot_y, act_w, 42);
        lo.sheet_action_b = Rect.init(qin.right() -| act_w, foot_y, act_w, 42);
    }

    pub fn sheetRowRect(self: *const Layout, idx: usize) Rect {
        if (self.sheet_card.isEmpty()) return .{};
        const qin = self.sheet_card.insetXY(20, 16);
        const top = qin.y +| 52;
        const row_h: u16 = if (self.compact) 48 else 64;
        const y = top +| @as(u16, @intCast(idx)) * (row_h +| 8);
        if (y +| row_h +| 52 > qin.bottom()) return .{};
        return Rect.init(qin.x, y, qin.w, row_h);
    }

    pub fn sheetRowUpBtn(self: *const Layout, idx: usize) Rect {
        const r = self.sheetRowRect(idx);
        if (r.isEmpty() or r.w < 160) return .{};
        return Rect.init(r.right() -| 144, r.y +| 8, 40, r.h -| 16);
    }

    pub fn sheetRowDownBtn(self: *const Layout, idx: usize) Rect {
        const r = self.sheetRowRect(idx);
        if (r.isEmpty() or r.w < 160) return .{};
        return Rect.init(r.right() -| 98, r.y +| 8, 40, r.h -| 16);
    }

    pub fn sheetRowRemoveBtn(self: *const Layout, idx: usize) Rect {
        const r = self.sheetRowRect(idx);
        if (r.isEmpty() or r.w < 110) return .{};
        return Rect.init(r.right() -| 52, r.y +| 8, 42, r.h -| 16);
    }
};

fn expectNoOverlapsAndInBounds(bounds: Rect, rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        try std.testing.expect(a.x >= bounds.x and a.y >= bounds.y);
        try std.testing.expect(a.right() <= bounds.right() and a.bottom() <= bounds.bottom());
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}

test "dap layout 1072x1344 and 480x760 have zero sibling overlaps, zero OOB, and exact frozen hitboxes" {
    const cases = [_]struct { w: u16, h: u16, lockout: bool }{
        .{ .w = 1072, .h = 1344, .lockout = false },
        .{ .w = 1072, .h = 1344, .lockout = true },
        .{ .w = 480, .h = 760, .lockout = false },
        .{ .w = 480, .h = 760, .lockout = true },
    };

    for (cases) |tc| {
        const lo = Layout.compute(tc.w, tc.h, tc.lockout);
        const vp = lo.viewport;

        // Global chrome + 5 nav tabs
        try expectNoOverlapsAndInBounds(vp, &.{ lo.header, lo.nav_bar });
        try expectNoOverlapsAndInBounds(lo.header, &.{ lo.header_back_pill, lo.header_icon, lo.header_title, lo.header_route_pill, lo.header_vol_pill });
        try expectNoOverlapsAndInBounds(lo.nav_bar, &lo.nav_tabs);

        // Library
        try expectNoOverlapsAndInBounds(vp, &.{ lo.header, lo.browse_tabs[0], lo.browse_tabs[1], lo.browse_tabs[2], lo.browse_tabs[3], lo.browse_tabs[4], lo.browse_tabs[5], lo.browse_tabs[6], lo.lib_list, lo.nav_bar });
        try expectNoOverlapsAndInBounds(lo.lib_list, &.{ lo.libraryRowCard(0), lo.libraryRowCard(1), lo.libraryRowCard(2) });

        // Now Playing
        try expectNoOverlapsAndInBounds(vp, &.{
            lo.header,       lo.np_art,         lo.np_title,     lo.np_subtitle,
            lo.np_badges[0], lo.np_badges[1],   lo.np_badges[2], lo.np_scrubber,
            lo.np_time_pos,  lo.np_track_count, lo.np_time_dur,  lo.np_shuffle,
            lo.np_prev,      lo.np_play_pause,  lo.np_next,      lo.np_repeat,
            lo.np_vol_card,  lo.nav_bar,
        });
        if (!lo.np_vol_card.isEmpty()) {
            try expectNoOverlapsAndInBounds(lo.np_vol_card, &.{ lo.np_vol_dial, lo.np_vol_bar, lo.np_vol_btns[0], lo.np_vol_btns[1], lo.np_vol_btns[2], lo.np_vol_path });
        }

        // EQ Editor
        try expectNoOverlapsAndInBounds(vp, &.{
            lo.header,            lo.eq_pills[0],   lo.eq_pills[1],   lo.eq_pills[2],
            lo.eq_pills[3],       lo.eq_axis_col,   lo.eq_chart,      lo.eq_freq_labels[0],
            lo.eq_freq_labels[9], lo.eq_info_card,  lo.eq_preset_hdr, lo.eq_presets[0],
            lo.eq_presets[3],     lo.eq_presets[4], lo.eq_presets[7], lo.nav_bar,
        });
        try expectNoOverlapsAndInBounds(vp, &lo.eq_freq_labels);
        try expectNoOverlapsAndInBounds(vp, &lo.eq_presets);
        if (!lo.eq_info_card.isEmpty()) {
            try expectNoOverlapsAndInBounds(lo.eq_info_card, &lo.eq_fine_btns);
        }

        // Output & Amp
        try expectNoOverlapsAndInBounds(vp, &.{
            lo.header,        lo.amp_route_hdr, lo.amp_routes[0], lo.amp_routes[1],
            lo.amp_routes[2], lo.amp_routes[3], lo.amp_mode_hdr,  lo.amp_modes[0],
            lo.amp_modes[1],  lo.amp_lockout,   lo.amp_dac_card,  lo.amp_tel_card,
            lo.nav_bar,
        });

        // Recorder
        try expectNoOverlapsAndInBounds(vp, &.{
            lo.header,         lo.rec_status_card, lo.rec_vu_card,   lo.rec_btns[0],
            lo.rec_btns[1],    lo.rec_btns[2],     lo.rec_wave_card, lo.rec_cfg_card,
            lo.rec_clips_card, lo.rec_footer,      lo.nav_bar,
        });
        if (!lo.rec_cfg_card.isEmpty()) {
            try expectNoOverlapsAndInBounds(lo.rec_cfg_card, &.{ lo.rec_gain_minus, lo.rec_gain_plus, lo.rec_hpf_toggle });
        }

        // Track Action Sheet & Track Info modal overlays
        try expectNoOverlapsAndInBounds(vp, &.{lo.track_sheet_card});
        try expectNoOverlapsAndInBounds(lo.track_sheet_card, &.{
            lo.track_sheet_title,   lo.track_sheet_subtitle, lo.track_sheet_btns[0],
            lo.track_sheet_btns[1], lo.track_sheet_btns[2],  lo.track_sheet_btns[3],
            lo.track_sheet_cancel,
        });
        try expectNoOverlapsAndInBounds(vp, &.{lo.track_info_card});
        try expectNoOverlapsAndInBounds(lo.track_info_card, &.{
            lo.track_info_title,   lo.track_info_rows[0], lo.track_info_rows[1],
            lo.track_info_rows[2], lo.track_info_rows[3], lo.track_info_rows[4],
            lo.track_info_close,
        });
    }

    // Verify exact frozen 1072x1344 E2E & unit-test hitboxes
    const e2e = Layout.compute(1072, 1344, false);
    try std.testing.expect(e2e.libraryRowHit(0).contains(300, 170)); // emu/e2e_boot.zig Track 0
    try std.testing.expect(e2e.libraryRowHit(0).contains(200, 150));
    try std.testing.expect(e2e.browse_tabs[2].contains(360, 85));
    try std.testing.expect(e2e.np_scrubber_hit.contains(536, 740));
    try std.testing.expect(e2e.np_play_pause.contains(536, 824));
    try std.testing.expect(e2e.eq_chart.contains(120, 180));
    try std.testing.expect(e2e.amp_routes[1].contains(700, 160));
    try std.testing.expect(e2e.nav_tabs[2].contains(500, 1310));
    try std.testing.expect(e2e.nav_tabs[3].contains(720, 1310));

    // Degenerate viewports never panic
    for ([_][2]u16{ .{ 0, 0 }, .{ 16, 16 }, .{ 64, 64 }, .{ 200, 200 } }) |dim| {
        _ = Layout.compute(dim[0], dim[1], true);
    }
}
