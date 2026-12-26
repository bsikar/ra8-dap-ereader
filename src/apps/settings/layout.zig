//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive layout engine for the System Settings app.
//! Computes named `ui_gfx.Rect` regions for both rendering (`render.zig`) and
//! touch hit-testing (`interaction.zig`) across `1072x1408` E-Ink and compact
//! (`480x800`) OLED viewports.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const Rect = ui_gfx.Rect;

pub const menu_count: usize = 9;
pub const waveform_count: usize = 4;
pub const thermal_count: usize = 4;

pub const Layout = struct {
    viewport: Rect = .{},
    pad: u16 = 24,
    compact: bool = false,

    // Global Header
    header: Rect = .{},
    header_back: Rect = .{},
    header_mode_pill: Rect = .{},
    header_sec_pill: Rect = .{},
    header_root_title: Rect = .{},
    header_sub_title: Rect = .{},

    // Root Menu
    menu_rows: [menu_count]Rect = @splat(.{}),
    root_summary_label: Rect = .{},
    root_summary_card: Rect = .{},
    root_summary_cells: [4]Rect = @splat(.{}),
    root_footer_rule_y: u16 = 0,
    root_footer_left: Rect = .{},
    root_footer_right: Rect = .{},

    // Wi-Fi
    wifi_toggle_card: Rect = .{},
    wifi_toggle: Rect = .{},
    wifi_status_card: Rect = .{},
    wifi_ap_list: Rect = .{},

    // Bluetooth
    bt_toggle_card: Rect = .{},
    bt_toggle: Rect = .{},
    bt_dev_list: Rect = .{},

    // Display & Frontlight
    disp_fl_card: Rect = .{},
    disp_warm_slider: Rect = .{},
    disp_warm_hit: Rect = .{},
    disp_cool_slider: Rect = .{},
    disp_cool_hit: Rect = .{},
    disp_refresh_row: Rect = .{},
    disp_refresh_pill: Rect = .{},
    disp_dark_row: Rect = .{},
    disp_dark_toggle: Rect = .{},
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
    storage_sd_bar: Rect = .{},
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

    // Factory Reset
    reset_desc: Rect = .{},
    reset_keep_sd_card: Rect = .{},
    reset_keep_sd_toggle: Rect = .{},
    reset_modal: Rect = .{},

    pub fn compute(w: u16, h: u16) Layout {
        var lo = Layout{};
        if (w == 0 or h == 0) return lo;

        const root = Rect.init(0, 0, w, h);
        const compact = (w < 640 or h < 1000);
        const pad: u16 = if (w >= 640) 24 else 16;
        lo.viewport = root;
        lo.pad = pad;
        lo.compact = compact;

        // Global header (`y=0..68`, exact back hitbox `x=16..152, y=12..56`)
        const hdr_split = root.splitTop(68);
        lo.header = hdr_split.top;
        if (w >= 168 and h >= 68) {
            lo.header_back = Rect.init(16, 12, 136, 44).clamp(w, h);
        }
        if (w >= 400 and h >= 68) {
            const mp_w: u16 = if (w >= 640) 184 else 148;
            lo.header_mode_pill = Rect.init(w -| (mp_w +| pad), 16, mp_w, 36).clamp(w, h);
        }
        if (w >= 640 and h >= 68) {
            lo.header_sec_pill = Rect.init(w -| 156, 18, 128, 32).clamp(w, h);
        }
        const root_title_r: u16 = if (!lo.header_mode_pill.isEmpty()) lo.header_mode_pill.x -| 12 else w -| pad;
        lo.header_root_title = Rect.init(66, 12, root_title_r -| 66, 44).clamp(w, h);
        const sub_title_r: u16 = if (!lo.header_sec_pill.isEmpty()) lo.header_sec_pill.x -| 12 else w -| pad;
        lo.header_sub_title = Rect.init(170, 12, sub_title_r -| 170, 44).clamp(w, h);

        // Root menu (exact `y = 84 + i * 96, h = 82` at `h >= 1000`; fluid 9-row stack on compact viewports)
        const body = hdr_split.rest;
        if (h >= 1000) {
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
        if (h >= 1160 and w >= 560) {
            lo.root_summary_label = Rect.init(pad +| 4, 968, w -| (pad * 2 +| 8), 24).clamp(w, h);
            lo.root_summary_card = Rect.init(pad, 998, w -| (pad * 2), 148).clamp(w, h);
            for (&lo.root_summary_cells, 0..) |*cell, idx| {
                cell.* = lo.root_summary_card.gridCell(4, 1, @intCast(idx), 0, 0, 0);
            }
            if (h >= 1260) {
                lo.root_footer_rule_y = 1178;
                const foot = Rect.init(pad +| 4, 1196, w -| (pad * 2 +| 8), 24).clamp(w, h);
                const split = foot.splitLeft(foot.w / 2);
                lo.root_footer_left = split.left;
                lo.root_footer_right = split.rest;
            }
        }

        const toggle_w: u16 = 96;
        const toggle_h: u16 = 44;
        const toggle_x: u16 = if (w >= 640) w -| 136 else w -| (pad +| toggle_w +| 12);
        const card_w: u16 = w -| (pad * 2);

        // Wi-Fi
        lo.wifi_toggle_card = Rect.init(pad, 82, card_w, 68).clamp(w, h);
        if (w >= 200 and h >= 140) lo.wifi_toggle = Rect.init(toggle_x, 94, toggle_w, toggle_h).clamp(w, h);
        lo.wifi_status_card = Rect.init(pad, 166, card_w, 56).clamp(w, h);
        if (h > 264) lo.wifi_ap_list = Rect.init(pad, 248, card_w, h -| 264).clamp(w, h);

        // Bluetooth
        lo.bt_toggle_card = Rect.init(pad, 82, card_w, 68).clamp(w, h);
        if (w >= 200 and h >= 140) lo.bt_toggle = Rect.init(toggle_x, 94, toggle_w, toggle_h).clamp(w, h);
        if (h > 192) lo.bt_dev_list = Rect.init(pad, 176, card_w, h -| 192).clamp(w, h);

        // Display & Frontlight (preserves exact `1072x1408` slider/pill/toggle/swatch hitboxes)
        const fl_pad: u16 = if (w >= 640) 16 else 12;
        const s_pad: u16 = if (w >= 640) 32 else 20;
        lo.disp_fl_card = Rect.init(fl_pad, 80, w -| (fl_pad * 2), 198).clamp(w, h);
        lo.disp_warm_slider = Rect.init(s_pad, 136, w -| (s_pad * 2), 30).clamp(w, h);
        lo.disp_warm_hit = Rect.init(s_pad, 124, w -| (s_pad * 2), 52).clamp(w, h);
        lo.disp_cool_slider = Rect.init(s_pad, 236, w -| (s_pad * 2), 30).clamp(w, h);
        lo.disp_cool_hit = Rect.init(s_pad, 224, w -| (s_pad * 2), 52).clamp(w, h);

        lo.disp_refresh_row = Rect.init(s_pad, 292, w -| (s_pad * 2), 48).clamp(w, h);
        if (w > 420) {
            const pw: u16 = if (w >= 640) 360 else @min(184, w / 2 -| 16);
            const px: u16 = if (w >= 640) w -| 392 else w -| (s_pad +| pw);
            lo.disp_refresh_pill = Rect.init(px, 292, pw, 48).clamp(w, h);
        }
        lo.disp_dark_row = Rect.init(s_pad, 364, w -| (s_pad * 2), 44).clamp(w, h);
        if (w >= 200 and h >= 412) lo.disp_dark_toggle = Rect.init(toggle_x, 364, toggle_w, toggle_h).clamp(w, h);

        if (w >= 360 and h >= 680) {
            lo.disp_swatch_label = Rect.init(s_pad, 430, w -| (s_pad * 2), 20).clamp(w, h);
            if (w >= 640) {
                const sw_grid = Rect.init(32, 456, w -| 64, 220).clamp(w, h);
                for (&lo.disp_swatches, 0..) |*sw, idx| {
                    sw.* = sw_grid.gridCell(4, 1, @intCast(idx), 0, 16, 0);
                }
            } else {
                const sw_h: u16 = @min(h -| 472, 316);
                const sw_grid = Rect.init(s_pad, 456, w -| (s_pad * 2), sw_h).clamp(w, h);
                for (&lo.disp_swatches, 0..) |*sw, idx| {
                    sw.* = sw_grid.gridCell(2, 2, @intCast(idx % 2), @intCast(idx / 2), 12, 12);
                }
            }
        }
        if (h >= 1050 and w > 240) {
            lo.disp_spec_card = Rect.init(32, 704, w -| 64, 336).clamp(w, h);
        }

        // Power & 2S Battery (preserves exact `hitToggle(304)` on 1072x1408)
        lo.power_hero_card = Rect.init(pad, 82, card_w, 194).clamp(w, h);
        lo.power_soc_bar = Rect.init(pad +| 20, 164, w -| ((pad +| 20) * 2), 28).clamp(w, h);
        lo.power_limit_card = Rect.init(pad, 292, card_w, 68).clamp(w, h);
        if (w >= 200 and h >= 352) lo.power_limit_toggle = Rect.init(toggle_x, 304, toggle_w, toggle_h).clamp(w, h);
        if (w > 240 and h > 420) {
            const th: u16 = @min(632, h -| 400);
            lo.power_telemetry_card = Rect.init(pad, 384, card_w, th).clamp(w, h);
            if (th >= 600) {
                lo.power_amp_card = Rect.init(pad +| 24, 838, w -| ((pad +| 24) * 2), 146).clamp(w, h);
            }
        }

        // Storage
        lo.storage_sd_card = Rect.init(pad, 84, card_w, @min(286, h -| 100)).clamp(w, h);
        lo.storage_sd_bar = Rect.init(pad +| 20, 158, w -| ((pad +| 20) * 2), 34).clamp(w, h);
        if (h > 410) {
            lo.storage_nor_card = Rect.init(pad, 394, card_w, @min(172, h -| 410)).clamp(w, h);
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

        // OTA (preserves exact action hitbox `x=32..352, y=224..292`)
        lo.ota_status_card = Rect.init(pad, 84, card_w, 120).clamp(w, h);
        if (w > 80 and h >= 296) {
            lo.ota_action_btn = Rect.init(32, 224, @min(320, w -| 64), 68).clamp(w, h);
        }
        if (w > 240 and h > 340) {
            lo.ota_safety_card = Rect.init(pad, 320, card_w, @min(212, h -| 336)).clamp(w, h);
        }

        // About
        lo.about_plate_card = Rect.init(pad, 84, card_w, 152).clamp(w, h);
        if (w > 240 and h > 280) {
            lo.about_fw_card = Rect.init(pad, 260, card_w, @min(296, h -| 276)).clamp(w, h);
        }

        // Factory Reset (preserves exact `hitToggle(140)`)
        lo.reset_desc = Rect.init(pad +| 8, 88, w -| ((pad +| 8) * 2), 32).clamp(w, h);
        lo.reset_keep_sd_card = Rect.init(pad, 130, card_w, 66).clamp(w, h);
        if (w >= 200 and h >= 190) lo.reset_keep_sd_toggle = Rect.init(toggle_x, 140, toggle_w, toggle_h).clamp(w, h);
        if (w > 120 and h > 260) {
            const mw: u16 = @min(660, w -| 80);
            const mh: u16 = @min(232, h -| 240);
            const mx: u16 = (w -| mw) / 2;
            const my: u16 = @max((h -| mh) / 2, 212);
            lo.reset_modal = Rect.init(mx, my, mw, mh).clamp(w, h);
        }

        return lo;
    }

    pub fn wifiApRow(self: *const Layout, idx: usize) Rect {
        if (self.wifi_ap_list.isEmpty()) return .{};
        const y: u16 = self.wifi_ap_list.y +| @as(u16, @intCast(@min(idx, 64))) *| 80;
        if (y +| 68 > self.viewport.h) return .{};
        return Rect.init(self.wifi_ap_list.x, y, self.wifi_ap_list.w, 68);
    }

    pub fn btDeviceRow(self: *const Layout, idx: usize) Rect {
        if (self.bt_dev_list.isEmpty()) return .{};
        const y: u16 = self.bt_dev_list.y +| @as(u16, @intCast(@min(idx, 64))) *| 84;
        if (y +| 74 > self.viewport.h) return .{};
        return Rect.init(self.bt_dev_list.x, y, self.bt_dev_list.w, 74);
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
            lo.disp_dark_row,
            lo.disp_spec_card,
        };
        for (disp_siblings) |r| try expectInside(bounds, r);
        try expectDisjointSlice(&disp_siblings);
        for (lo.disp_swatches) |sw| {
            try std.testing.expect(!sw.isEmpty());
            try expectInside(bounds, sw);
            try std.testing.expect(lo.disp_dark_row.intersect(sw).isEmpty());
            try std.testing.expect(lo.disp_spec_card.intersect(sw).isEmpty());
        }
        try expectDisjointSlice(&lo.disp_swatches);

        // Power siblings
        const pwr_siblings = [_]Rect{ lo.header, lo.power_hero_card, lo.power_limit_card, lo.power_telemetry_card };
        for (pwr_siblings) |r| try expectInside(bounds, r);
        try expectDisjointSlice(&pwr_siblings);
        try expectInside(lo.power_limit_card, lo.power_limit_toggle);

        // Storage, Thermal, OTA, About, Factory Reset siblings
        try expectDisjointSlice(&.{ lo.header, lo.storage_sd_card, lo.storage_nor_card });
        try expectDisjointSlice(&lo.thermal_cards);
        try expectDisjointSlice(&.{ lo.header, lo.ota_status_card, lo.ota_action_btn, lo.ota_safety_card });
        try expectDisjointSlice(&.{ lo.header, lo.about_plate_card, lo.about_fw_card });
        try expectDisjointSlice(&.{ lo.header, lo.reset_desc, lo.reset_keep_sd_card, lo.reset_modal });
    }
}
