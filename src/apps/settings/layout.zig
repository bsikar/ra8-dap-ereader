//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive layout engine for the System Settings app.
//! Computes named `ui_gfx.Rect` regions for both rendering (`render.zig`) and
//! touch hit-testing (`interaction.zig`) across `1072x1408` E-Ink and compact
//! (`480x800`) viewports.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const Rect = ui_gfx.Rect;

pub const menu_count: usize = 11;
pub const waveform_count: usize = 4;
pub const thermal_count: usize = 4;

pub const Layout = struct {
    viewport: Rect = .{},
    pad: u16 = 28,
    compact: bool = false,

    // Global Header
    header: Rect = .{},
    header_back: Rect = .{},
    header_home: Rect = .{},
    header_root_title: Rect = .{},
    header_sub_title: Rect = .{},

    // Root Menu
    menu_rows: [menu_count]Rect = @splat(.{}),
    root_summary_label: Rect = .{},
    root_summary_card: Rect = .{},
    root_summary_cells: [4]Rect = @splat(.{}),

    // Wi-Fi
    wifi_toggle_card: Rect = .{},
    wifi_toggle: Rect = .{},
    wifi_status_card: Rect = .{},
    wifi_section_label: Rect = .{},
    wifi_ap_list: Rect = .{},
    wifi_scrollbar: Rect = .{},
    wifi_prev_btn: Rect = .{},
    wifi_page_label: Rect = .{},
    wifi_next_btn: Rect = .{},

    // Bluetooth
    bt_toggle_card: Rect = .{},
    bt_toggle: Rect = .{},
    bt_section_label: Rect = .{},
    bt_dev_list: Rect = .{},
    bt_scrollbar: Rect = .{},
    bt_prev_btn: Rect = .{},
    bt_next_btn: Rect = .{},

    // Display & Frontlight
    disp_fl_card: Rect = .{},
    disp_warm_slider: Rect = .{},
    disp_warm_hit: Rect = .{},
    disp_cool_slider: Rect = .{},
    disp_cool_hit: Rect = .{},
    disp_refresh_row: Rect = .{},
    disp_refresh_pill: Rect = .{},
    disp_swatch_label: Rect = .{},
    disp_swatches: [waveform_count]Rect = @splat(.{}),
    disp_spec_card: Rect = .{},

    // Power & 2S Battery
    power_hero_card: Rect = .{},
    power_soc_bar: Rect = .{},
    power_limit_card: Rect = .{},
    power_limit_toggle: Rect = .{},
    power_telemetry_card: Rect = .{},
    power_amp_card: Rect = .{},

    // Storage
    storage_sd_card: Rect = .{},
    storage_eject_pill: Rect = .{},
    storage_sd_bar: Rect = .{},
    storage_clear_caches_btn: Rect = .{},
    storage_nor_card: Rect = .{},

    // Thermal
    thermal_banner: Rect = .{},
    thermal_cards: [thermal_count]Rect = @splat(.{}),

    // OTA
    ota_status_card: Rect = .{},
    ota_action_btn: Rect = .{},
    ota_safety_card: Rect = .{},

    // About
    about_plate_card: Rect = .{},
    about_fw_card: Rect = .{},
    about_controls_card: Rect = .{},
    about_notice_card: Rect = .{},

    // Factory Reset
    reset_desc: Rect = .{},
    reset_keep_sd_card: Rect = .{},
    reset_keep_sd_toggle: Rect = .{},
    reset_action_btn: Rect = .{},
    reset_modal: Rect = .{},
    reset_modal_cancel: Rect = .{},
    reset_modal_confirm: Rect = .{},

    pub fn compute(w: u16, h: u16) Layout {
        var lo = Layout{};
        if (w == 0 or h == 0) return lo;

        const root = Rect.init(0, 0, w, h);
        const compact = (w < 640 or h < 1000);
        const pad: u16 = if (w >= 640) 28 else 16;
        lo.viewport = root;
        lo.pad = pad;
        lo.compact = compact;

        // Global header (`y=0..68`, standardized back pill `x=pad, y=14, h=40`)
        const hdr_split = root.splitTop(68);
        lo.header = hdr_split.top;
        if (w >= 180 and h >= 68) {
            lo.header_back = Rect.init(pad, 14, 136, 40).clamp(w, h);
        }
        if (w >= 320 and h >= 68) {
            lo.header_home = Rect.init(w -| (pad +| 120), 14, 120, 40).clamp(w, h);
        }
        const root_title_x: u16 = pad +| 40;
        const root_title_end: u16 = if (!lo.header_home.isEmpty()) lo.header_home.x -| 12 else w -| pad;
        lo.header_root_title = Rect.init(root_title_x, 12, root_title_end -| root_title_x, 44).clamp(w, h);
        const sub_title_x: u16 = lo.header_back.right() +| 16;
        lo.header_sub_title = Rect.init(sub_title_x, 12, (w -| pad) -| sub_title_x, 44).clamp(w, h);

        // Root menu (exact `y = 84 + i * 96, h = 82` at `h >= 1140`; fluid 11-row stack on shorter viewports).
        // Rows 0..8 keep their legacy geometry; Apps (9) and Task Manager (10) are appended below.
        const body = hdr_split.rest;
        if (h >= 1140) {
            for (&lo.menu_rows, 0..) |*slot, i| {
                const y: u16 = @intCast(84 + i * 96);
                slot.* = Rect.init(pad, y, w -| (pad * 2), 82).clamp(w, h);
            }
        } else {
            const list_area = body.insetXY(pad, 10);
            for (&lo.menu_rows, 0..) |*slot, i| {
                slot.* = list_area.gridCell(1, menu_count, 0, @intCast(i), 0, 6).clamp(w, h);
            }
        }
        if (h >= 1330 and w >= 560) {
            lo.root_summary_label = Rect.init(pad +| 4, 1142, w -| (pad * 2 +| 8), 24).clamp(w, h);
            lo.root_summary_card = Rect.init(pad, 1172, w -| (pad * 2), 148).clamp(w, h);
            for (&lo.root_summary_cells, 0..) |*cell, idx| {
                cell.* = lo.root_summary_card.gridCell(4, 1, @intCast(idx), 0, 0, 0);
            }
        }

        const toggle_w: u16 = 96;
        const toggle_h: u16 = 44;
        const card_w: u16 = w -| (pad * 2);
        const toggle_x: u16 = if (w >= 640) w -| (pad +| toggle_w +| 16) else w -| (pad +| toggle_w +| 12);

        // Wi-Fi
        lo.wifi_toggle_card = Rect.init(pad, 82, card_w, 68).clamp(w, h);
        if (w >= 200 and h >= 140) lo.wifi_toggle = Rect.init(toggle_x, 94, toggle_w, toggle_h).clamp(w, h);
        lo.wifi_status_card = Rect.init(pad, 166, card_w, 56).clamp(w, h);
        if (h > 260) lo.wifi_section_label = Rect.init(pad, 238, card_w, 22).clamp(w, h);
        if (h > 360) {
            const pager_h: u16 = if (compact) 44 else 48;
            const pager_y: u16 = h -| (pager_h +| 16);
            const list_h: u16 = pager_y -| 278;
            const sb_w: u16 = if (card_w >= 260) 8 else 0;
            const sb_gap: u16 = if (sb_w > 0) 8 else 0;
            lo.wifi_ap_list = Rect.init(pad, 266, card_w -| (sb_w +| sb_gap), list_h).clamp(w, h);
            if (sb_w > 0 and list_h >= 72) {
                lo.wifi_scrollbar = Rect.init(pad +| card_w -| sb_w, 266, sb_w, list_h).clamp(w, h);
            }
            const btn_w: u16 = @min(@max(card_w / 4, 110), 180);
            if (card_w >= btn_w *| 2 +| 60) {
                lo.wifi_prev_btn = Rect.init(pad, pager_y, btn_w, pager_h).clamp(w, h);
                lo.wifi_next_btn = Rect.init(pad +| card_w -| btn_w, pager_y, btn_w, pager_h).clamp(w, h);
                lo.wifi_page_label = Rect.init(
                    lo.wifi_prev_btn.right() +| 8,
                    pager_y,
                    lo.wifi_next_btn.x -| (lo.wifi_prev_btn.right() +| 16),
                    pager_h,
                ).clamp(w, h);
            }
        } else if (h > 290) {
            lo.wifi_ap_list = Rect.init(pad, 266, card_w, h -| 282).clamp(w, h);
        }

        // Bluetooth
        lo.bt_toggle_card = Rect.init(pad, 82, card_w, 68).clamp(w, h);
        if (w >= 200 and h >= 140) lo.bt_toggle = Rect.init(toggle_x, 94, toggle_w, toggle_h).clamp(w, h);
        if (h > 190) lo.bt_section_label = Rect.init(pad, 166, card_w, 22).clamp(w, h);
        if (h > 216) {
            const sb_w: u16 = if (card_w >= 260) 8 else 0;
            const sb_gap: u16 = if (sb_w > 0) 8 else 0;
            lo.bt_dev_list = Rect.init(pad, 194, card_w -| (sb_w +| sb_gap), h -| 210).clamp(w, h);
            if (sb_w > 0 and lo.bt_dev_list.h >= 120) {
                lo.bt_scrollbar = Rect.init(pad +| card_w -| sb_w, 194, sb_w, @min(lo.bt_dev_list.h, 480)).clamp(w, h);
            }
            const bt_btn_w: u16 = @min(@max(card_w / 5, 88), 132);
            if (card_w >= bt_btn_w *| 2 +| 120 and !lo.bt_section_label.isEmpty()) {
                lo.bt_next_btn = Rect.init(pad +| card_w -| bt_btn_w, 158, bt_btn_w, 34).clamp(w, h);
                lo.bt_prev_btn = Rect.init(lo.bt_next_btn.x -| (bt_btn_w +| 8), 158, bt_btn_w, 34).clamp(w, h);
            }
        }

        // Display & Frontlight (consistent x=pad cards + preserved slider/swatch hitboxes)
        const s_pad: u16 = if (w >= 640) pad +| 16 else 20;
        lo.disp_fl_card = Rect.init(pad, 80, card_w, 198).clamp(w, h);
        lo.disp_warm_slider = Rect.init(s_pad, 136, w -| (s_pad * 2), 30).clamp(w, h);
        lo.disp_warm_hit = Rect.init(s_pad, 124, w -| (s_pad * 2), 52).clamp(w, h);
        lo.disp_cool_slider = Rect.init(s_pad, 236, w -| (s_pad * 2), 30).clamp(w, h);
        lo.disp_cool_hit = Rect.init(s_pad, 224, w -| (s_pad * 2), 52).clamp(w, h);

        lo.disp_refresh_row = Rect.init(pad, 292, card_w, 48).clamp(w, h);
        if (w > 420) {
            const pw: u16 = if (w >= 640) 360 else @min(184, w / 2 -| 16);
            const px: u16 = w -| (pad +| pw);
            lo.disp_refresh_pill = Rect.init(px, 292, pw, 48).clamp(w, h);
        }

        if (w >= 360 and h >= 680) {
            lo.disp_swatch_label = Rect.init(pad, 430, card_w, 20).clamp(w, h);
            if (w >= 640) {
                const sw_grid = Rect.init(pad, 456, card_w, 220).clamp(w, h);
                for (&lo.disp_swatches, 0..) |*sw, idx| {
                    sw.* = sw_grid.gridCell(4, 1, @intCast(idx), 0, 16, 0);
                }
            } else {
                const sw_h: u16 = @min(h -| 472, 316);
                const sw_grid = Rect.init(pad, 456, card_w, sw_h).clamp(w, h);
                for (&lo.disp_swatches, 0..) |*sw, idx| {
                    sw.* = sw_grid.gridCell(2, 2, @intCast(idx % 2), @intCast(idx / 2), 12, 12);
                }
            }
        }
        if (h >= 1050 and w > 240) {
            lo.disp_spec_card = Rect.init(pad, 704, card_w, @min(560, h -| 720)).clamp(w, h);
        }

        // Power & 2S Battery (preserves exact `hitToggle(304)` on 1072x1408)
        lo.power_hero_card = Rect.init(pad, 82, card_w, 202).clamp(w, h);
        lo.power_soc_bar = Rect.init(pad +| 20, 152, w -| ((pad +| 20) * 2), 24).clamp(w, h);
        lo.power_limit_card = Rect.init(pad, 292, card_w, 68).clamp(w, h);
        const pwr_toggle_x: u16 = if (w >= 640) (lo.power_limit_card.right() -| (20 +| toggle_w)) else toggle_x;
        if (w >= 200 and h >= 352) lo.power_limit_toggle = Rect.init(pwr_toggle_x, 304, toggle_w, toggle_h).clamp(w, h);
        if (w > 240 and h > 420) {
            const th: u16 = @min(596, h -| 400);
            lo.power_telemetry_card = Rect.init(pad, 384, card_w, th).clamp(w, h);
            if (th >= 560) {
                lo.power_amp_card = Rect.init(pad +| 24, 818, w -| ((pad +| 24) * 2), 142).clamp(w, h);
            }
        }

        // Storage (unified 26px capsule bar height + 7-category breakdown + Clear Caches button)
        const sd_target_h: u16 = if (compact) 384 else 432;
        lo.storage_sd_card = Rect.init(pad, 84, card_w, @min(sd_target_h, h -| 100)).clamp(w, h);
        if (lo.storage_sd_card.w > 320) {
            lo.storage_eject_pill = Rect.init(lo.storage_sd_card.right() -| 168, lo.storage_sd_card.y +| 12, 148, 44).clamp(w, h);
        }
        lo.storage_sd_bar = Rect.init(pad +| 20, 158, w -| ((pad +| 20) * 2), 26).clamp(w, h);
        const clear_h: u16 = if (compact) 46 else 52;
        const clear_y: u16 = lo.storage_sd_card.bottom() +| (if (compact) @as(u16, 14) else 16);
        if (card_w >= 140 and clear_y +| clear_h <= h) {
            const clear_w: u16 = if (compact) @min(@as(u16, 220), card_w) else @min(@as(u16, 280), card_w);
            lo.storage_clear_caches_btn = Rect.init(pad, clear_y, clear_w, clear_h).clamp(w, h);
        }
        const nor_y: u16 = (if (!lo.storage_clear_caches_btn.isEmpty()) lo.storage_clear_caches_btn.bottom() else lo.storage_sd_card.bottom()) +| 16;
        if (h > nor_y +| 64) {
            lo.storage_nor_card = Rect.init(pad, nor_y, card_w, @min(172, h -| (nor_y +| 16))).clamp(w, h);
        }

        // Thermal
        lo.thermal_banner = Rect.init(pad, 84, card_w, 92).clamp(w, h);
        if (h > 220) {
            const avail_t = h -| 216;
            const tc_u16: u16 = @intCast(thermal_count);
            const pitch: u16 = if (avail_t >= tc_u16 * 124) 124 else @max(avail_t / tc_u16, 40);
            const ch: u16 = pitch -| 14;
            for (&lo.thermal_cards, 0..) |*tc, idx| {
                const ty: u16 = 200 +| @as(u16, @intCast(idx)) *| pitch;
                if (ty +| ch <= h) tc.* = Rect.init(pad, ty, card_w, ch).clamp(w, h);
            }
        }

        // OTA (preserves exact action hitbox `y=224..292`, aligned to x=pad)
        lo.ota_status_card = Rect.init(pad, 84, card_w, 120).clamp(w, h);
        if (w > 80 and h >= 296) {
            lo.ota_action_btn = Rect.init(pad, 224, @min(320, card_w), 68).clamp(w, h);
        }
        if (w > 240 and h > 340) {
            lo.ota_safety_card = Rect.init(pad, 320, card_w, @min(212, h -| 336)).clamp(w, h);
        }

        // About (Hardware plate + Firmware/Uptime/RTC card + Controls & Chords Legend + optional Safe Mode notice)
        if (compact) {
            lo.about_plate_card = Rect.init(pad, 80, card_w, @min(122, h -| 96)).clamp(w, h);
            if (w > 240 and h > 260) {
                const fw_y: u16 = lo.about_plate_card.bottom() +| 12;
                lo.about_fw_card = Rect.init(pad, fw_y, card_w, @min(224, h -| (fw_y +| 16))).clamp(w, h);
                const ctrl_y: u16 = lo.about_fw_card.bottom() +| 12;
                if (h > ctrl_y +| 80) {
                    lo.about_controls_card = Rect.init(pad, ctrl_y, card_w, @min(334, h -| (ctrl_y +| 14))).clamp(w, h);
                }
            }
        } else {
            lo.about_plate_card = Rect.init(pad, 84, card_w, 152).clamp(w, h);
            if (w > 240 and h > 280) {
                lo.about_fw_card = Rect.init(pad, 252, card_w, @min(344, h -| 268)).clamp(w, h);
                const ctrl_y: u16 = lo.about_fw_card.bottom() +| 16;
                if (h > ctrl_y +| 120) {
                    lo.about_controls_card = Rect.init(pad, ctrl_y, card_w, @min(540, h -| (ctrl_y +| 16))).clamp(w, h);
                }
                const notice_y: u16 = lo.about_controls_card.bottom() +| 16;
                if (!lo.about_controls_card.isEmpty() and h >= notice_y +| 96) {
                    lo.about_notice_card = Rect.init(pad, notice_y, card_w, @min(128, h -| (notice_y +| 16))).clamp(w, h);
                }
            }
        }

        // Factory Reset (preserves exact `hitToggle(140)` + touch action & modal buttons)
        lo.reset_desc = Rect.init(pad +| 8, 88, w -| ((pad +| 8) * 2), 32).clamp(w, h);
        lo.reset_keep_sd_card = Rect.init(pad, 130, card_w, 66).clamp(w, h);
        if (w >= 200 and h >= 190) lo.reset_keep_sd_toggle = Rect.init(toggle_x, 140, toggle_w, toggle_h).clamp(w, h);
        if (w >= 240 and h >= 276) {
            lo.reset_action_btn = Rect.init(pad, 214, @min(360, card_w), 56).clamp(w, h);
        }
        if (w > 120 and h > 290) {
            const mw: u16 = @min(660, w -| 80);
            const mh: u16 = @min(264, h -| 296);
            const mx: u16 = (w -| mw) / 2;
            const my: u16 = @max((h -| mh) / 2, 286);
            lo.reset_modal = Rect.init(mx, my, mw, mh).clamp(w, h);
            if (lo.reset_modal.w >= 240 and lo.reset_modal.h >= 216) {
                const bpad: u16 = if (lo.reset_modal.w >= 480) 36 else 18;
                const bgap: u16 = 20;
                const bw: u16 = (lo.reset_modal.w -| (bpad * 2 +| bgap)) / 2;
                const by: u16 = lo.reset_modal.bottom() -| 68;
                lo.reset_modal_cancel = Rect.init(lo.reset_modal.x +| bpad, by, bw, 48).clamp(w, h);
                lo.reset_modal_confirm = Rect.init(lo.reset_modal.right() -| (bpad +| bw), by, bw, 48).clamp(w, h);
            }
        }

        return lo;
    }

    pub fn wifiVisibleRows(self: *const Layout) usize {
        if (self.wifi_ap_list.isEmpty() or self.wifi_ap_list.h < 72) return 0;
        return @as(usize, (self.wifi_ap_list.h - 72) / 82) + 1;
    }

    pub fn wifiApRow(self: *const Layout, idx: usize) Rect {
        if (self.wifi_ap_list.isEmpty()) return .{};
        const y: u16 = self.wifi_ap_list.y +| @as(u16, @intCast(@min(idx, 64))) *| 82;
        if (y +| 72 > self.wifi_ap_list.bottom()) return .{};
        return Rect.init(self.wifi_ap_list.x, y, self.wifi_ap_list.w, 72);
    }

    pub fn btDeviceRow(self: *const Layout, idx: usize) Rect {
        if (self.bt_dev_list.isEmpty()) return .{};
        const y: u16 = self.bt_dev_list.y +| @as(u16, @intCast(@min(idx, 64))) *| 82;
        if (y +| 72 > self.viewport.h) return .{};
        return Rect.init(self.bt_dev_list.x, y, self.bt_dev_list.w, 72);
    }
};

fn expectInside(outer: Rect, inner: Rect) !void {
    if (inner.isEmpty()) return;
    try std.testing.expect(inner.x >= outer.x);
    try std.testing.expect(inner.y >= outer.y);
    try std.testing.expect(inner.right() <= outer.right());
    try std.testing.expect(inner.bottom() <= outer.bottom());
}

fn expectDisjointSlice(rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}

test "settings Layout.compute(1072, 1408) and (480, 800) have zero sibling overlaps and zero OOB" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };
    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h);
        const bounds = Rect.init(0, 0, vp.w, vp.h);
        if (vp.h == 1408) {
            // Consistent x=28 card margin while preserving exact row Y coordinates for emu E2E taps.
            try std.testing.expectEqual(Rect.init(28, 468, 1016, 82), lo.menu_rows[4]);
            try std.testing.expectEqual(Rect.init(28, 1044, 1016, 82), lo.menu_rows[10]);
        }
        // Header & root menu rows
        try expectInside(bounds, lo.header);
        try expectInside(lo.header, lo.header_back);
        for (lo.menu_rows) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(bounds, r);
            try std.testing.expect(lo.header.intersect(r).isEmpty());
        }
        try expectDisjointSlice(&lo.menu_rows);
        if (!lo.root_summary_card.isEmpty()) {
            try expectInside(bounds, lo.root_summary_card);
            try std.testing.expect(lo.menu_rows[menu_count - 1].intersect(lo.root_summary_card).isEmpty());
            try expectDisjointSlice(&lo.root_summary_cells);
        }

        // Display siblings
        const disp_siblings = [_]Rect{
            lo.header,
            lo.disp_fl_card,
            lo.disp_refresh_row,
            lo.disp_spec_card,
        };
        for (disp_siblings) |r| try expectInside(bounds, r);
        try expectDisjointSlice(&disp_siblings);
        for (lo.disp_swatches) |sw| {
            try std.testing.expect(!sw.isEmpty());
            try expectInside(bounds, sw);
            try std.testing.expect(lo.disp_refresh_row.intersect(sw).isEmpty());
            try std.testing.expect(lo.disp_spec_card.intersect(sw).isEmpty());
        }
        try expectDisjointSlice(&lo.disp_swatches);

        // Power siblings
        const pwr_siblings = [_]Rect{ lo.header, lo.power_hero_card, lo.power_limit_card, lo.power_telemetry_card };
        for (pwr_siblings) |r| try expectInside(bounds, r);
        try expectDisjointSlice(&pwr_siblings);
        try expectInside(lo.power_limit_card, lo.power_limit_toggle);

        // Wi-Fi pagination & scrollbar siblings
        try std.testing.expect(lo.wifiVisibleRows() >= 5);
        try expectDisjointSlice(&.{
            lo.header,
            lo.wifi_toggle_card,
            lo.wifi_status_card,
            lo.wifi_ap_list,
            lo.wifi_scrollbar,
            lo.wifi_prev_btn,
            lo.wifi_page_label,
            lo.wifi_next_btn,
        });

        // Storage, Thermal, OTA, About, Factory Reset siblings
        try expectDisjointSlice(&.{ lo.header, lo.storage_sd_card, lo.storage_clear_caches_btn, lo.storage_nor_card });
        try expectDisjointSlice(&lo.thermal_cards);
        try expectDisjointSlice(&.{ lo.header, lo.ota_status_card, lo.ota_action_btn, lo.ota_safety_card });
        try expectDisjointSlice(&.{ lo.header, lo.about_plate_card, lo.about_fw_card, lo.about_controls_card, lo.about_notice_card });
        try expectDisjointSlice(&.{ lo.header, lo.reset_desc, lo.reset_keep_sd_card, lo.reset_modal });
    }
}
