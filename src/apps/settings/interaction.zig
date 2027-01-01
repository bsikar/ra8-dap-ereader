//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig zero-heap touch hit-testing driven strictly by `layout.Layout`,
//! plus `fw_drv_power` P3 power-budget/J201 runtime telemetry view and
//! `fw_drv_display` P4 VCOM/ghosting/wear diagnostics view.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const connectivity = @import("connectivity.zig");
const device = @import("device.zig");
const layout = @import("layout.zig");
const apps_manager = @import("apps_manager.zig");
const task_manager = @import("task_manager.zig");

pub const TouchKind = enum(u8) { tap, drag };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    header_home,
    menu_row,
    wifi_toggle,
    wifi_scan,
    wifi_connect,
    wifi_disconnect,
    wifi_forget,
    wifi_keyboard,
    wifi_page_prev,
    wifi_page_next,
    wifi_country_cycle,
    wifi_ap_row,
    bt_toggle,
    bt_scan,
    bt_disconnect,
    bt_unpair,
    bt_page_prev,
    bt_page_next,
    bt_device_row,
    bt_codec_pill,
    bt_ldac_bitrate_pill,
    display_warm_slider,
    display_cool_slider,
    display_refresh_pill,
    display_refresh_swatch,
    display_control_action,
    power_limit_80_toggle,
    storage_safe_eject,
    storage_remount,
    storage_usb_msc,
    storage_clear_caches,
    apps_action,
    task_manager_action,
    ota_action_button,
    ota_usb_dfu,
    root_quick_action,
    about_toggle_specs,
    factory_reset_keep_sd_toggle,
    factory_reset_action,
    factory_reset_cancel,
    factory_reset_confirm,
};

pub const bt_codecs = [_]connectivity.BtCodec{
    .sbc,
    .aac,
    .aptx,
    .aptx_hd,
    .aptx_adaptive,
    .aptx_lossless,
    .ldac,
};

pub fn wifiScanBtnRect(lo: *const layout.Layout) ui_gfx.Rect {
    const tc = lo.wifi_toggle_card;
    const tg = lo.wifi_toggle;
    if (tc.isEmpty() or tg.isEmpty() or tc.w < 320) return .{};
    const bw: u16 = if (lo.compact) 80 else 124;
    if (tg.x <= tc.x +| bw +| 112) return .{};
    return ui_gfx.Rect.init(tg.x -| (bw +| 16), tc.y +| 14, bw, 40).clamp(lo.viewport.w, lo.viewport.h);
}

pub fn wifiCountryBtnRect(lo: *const layout.Layout) ui_gfx.Rect {
    const scan_r = wifiScanBtnRect(lo);
    const tc = lo.wifi_toggle_card;
    if (scan_r.isEmpty() or tc.w < 460) return .{};
    const bw: u16 = if (lo.compact) 76 else 112;
    if (scan_r.x <= tc.x +| bw +| 148) return .{};
    return ui_gfx.Rect.init(scan_r.x -| (bw +| 10), scan_r.y, bw, scan_r.h).clamp(lo.viewport.w, lo.viewport.h);
}

pub fn btDeviceActionRect(rr: ui_gfx.Rect) ui_gfx.Rect {
    if (rr.isEmpty() or rr.w <= 340) return .{};
    return ui_gfx.Rect.init(rr.right() -| 152, rr.y +| (rr.h -| 40) / 2, 136, 40);
}

pub fn btDeviceUnpairRect(rr: ui_gfx.Rect) ui_gfx.Rect {
    const act = btDeviceActionRect(rr);
    if (act.isEmpty() or rr.w <= 440) return .{};
    const uw: u16 = if (rr.w >= 540) 104 else 82;
    const gap: u16 = 8;
    if (act.x <= rr.x +| 180 +| uw +| gap) return .{};
    return ui_gfx.Rect.init(act.x -| (uw +| gap), act.y, uw, act.h);
}

pub fn btLdacBitrateRect(lo: *const layout.Layout, device_count: usize) ui_gfx.Rect {
    const card = btCodecCardRect(lo, device_count);
    if (card.isEmpty() or card.w < 300) return .{};
    const bw: u16 = if (lo.compact) 112 else 156;
    return ui_gfx.Rect.init(card.right() -| (bw +| 16), card.y +| 8, bw, 32);
}

pub fn btVisibleRows(lo: *const layout.Layout, device_count: usize) usize {
    const codec_card = btCodecCardRect(lo, device_count);
    if (lo.bt_dev_list.isEmpty()) return 0;
    const limit_y: u16 = if (!codec_card.isEmpty()) codec_card.y -| 12 else lo.viewport.h;
    if (limit_y <= lo.bt_dev_list.y + 72) return 0;
    return @as(usize, (limit_y - lo.bt_dev_list.y - 72) / 82) + 1;
}

pub const DisplayControlsRects = struct {
    gc16_row: ui_gfx.Rect = .{},
    sleep_row: ui_gfx.Rect = .{},
    pills_row1: [4]ui_gfx.Rect = @splat(.{}), // Theme, Rotate, Rot Lock, Sleep Mode
    pills_row2: [4]ui_gfx.Rect = @splat(.{}), // FL On/Off, Auto-FL, VCOM+, Gamma
};

pub fn displayControlsRects(lo: *const layout.Layout) DisplayControlsRects {
    var out = DisplayControlsRects{};
    const sp = lo.disp_spec_card;
    if (sp.isEmpty() or sp.h < 280) return out;
    const inner = sp.insetXY(24, 20);
    out.gc16_row = ui_gfx.Rect.init(inner.x, inner.y +| 76, inner.w, 60);
    out.sleep_row = ui_gfx.Rect.init(inner.x, inner.y +| 146, inner.w, 60);
    if (sp.h >= 380) {
        const r1 = ui_gfx.Rect.init(inner.x, inner.y +| 222, inner.w, 52);
        for (0..4) |i| out.pills_row1[i] = r1.gridCell(4, 1, @intCast(i), 0, 10, 0);
    }
    if (sp.h >= 450) {
        const r2 = ui_gfx.Rect.init(inner.x, inner.y +| 286, inner.w, 52);
        for (0..4) |i| out.pills_row2[i] = r2.gridCell(4, 1, @intCast(i), 0, 10, 0);
    }
    return out;
}

pub fn storageUsbMscRect(lo: *const layout.Layout) ui_gfx.Rect {
    const cb = lo.storage_clear_caches_btn;
    if (cb.isEmpty() or lo.viewport.w < cb.right() +| 220) return .{};
    const bw: u16 = if (lo.compact) 168 else 236;
    return ui_gfx.Rect.init(lo.viewport.w -| (lo.pad +| bw), cb.y, bw, cb.h).clamp(lo.viewport.w, lo.viewport.h);
}

pub fn otaUsbDfuRect(lo: *const layout.Layout) ui_gfx.Rect {
    const ab = lo.ota_action_btn;
    if (ab.isEmpty() or lo.viewport.w < ab.right() +| 240) return .{};
    const bw: u16 = if (lo.compact) 160 else 240;
    return ui_gfx.Rect.init(lo.viewport.w -| (lo.pad +| bw), ab.y, bw, ab.h).clamp(lo.viewport.w, lo.viewport.h);
}

pub fn wifiApActionRect(rr: ui_gfx.Rect) ui_gfx.Rect {
    if (rr.isEmpty() or rr.w <= 340) return .{};
    return ui_gfx.Rect.init(rr.right() -| 152, rr.y +| (rr.h -| 34) / 2, 136, 34);
}

pub fn wifiApForgetRect(rr: ui_gfx.Rect) ui_gfx.Rect {
    const act = wifiApActionRect(rr);
    if (act.isEmpty() or rr.w <= 420) return .{};
    const fw: u16 = if (rr.w >= 540) 104 else 80;
    const gap: u16 = if (rr.w >= 540) 10 else 8;
    if (act.x <= rr.x +| 160 +| fw +| gap) return .{};
    return ui_gfx.Rect.init(act.x -| (fw +| gap), act.y, fw, act.h);
}

pub fn wifiKeyboardBounds(lo: *const layout.Layout) ui_gfx.Rect {
    return ui_gfx.keyboard.KeyboardState.defaultBoundsFor(lo.viewport.w, lo.viewport.h);
}

pub fn btScanBtnRect(lo: *const layout.Layout) ui_gfx.Rect {
    const tc = lo.bt_toggle_card;
    const tg = lo.bt_toggle;
    if (tc.isEmpty() or tg.isEmpty() or tc.w < 320) return .{};
    const bw: u16 = if (lo.compact) 80 else 124;
    if (tg.x <= tc.x +| bw +| 132) return .{};
    return ui_gfx.Rect.init(tg.x -| (bw +| 16), tc.y +| 14, bw, 40).clamp(lo.viewport.w, lo.viewport.h);
}

/// Flows the Bluetooth `AUDIO CODEC` card naturally 24px below the device list
/// (clamped cleanly inside the viewport so it never overlaps devices or overflows).
pub fn btCodecCardRect(lo: *const layout.Layout, device_count: usize) ui_gfx.Rect {
    if (lo.viewport.h < 320 or lo.viewport.w < 240) return .{};
    const ch: u16 = if (lo.compact) 96 else 108;
    const margin_bot: u16 = if (lo.compact) 16 else 24;
    const max_y: u16 = lo.viewport.h -| (ch +| margin_bot);
    if (max_y <= lo.bt_toggle_card.bottom() +| 24) return .{};
    const rows: usize = @max(device_count, 1);
    const list_top: u16 = if (!lo.bt_dev_list.isEmpty()) lo.bt_dev_list.y else lo.bt_toggle_card.bottom() +| 44;
    const rows_h: u16 = @as(u16, @intCast(@min(rows, @as(usize, 10)))) *| 82 -| 10;
    const natural_y: u16 = list_top +| rows_h +| 24;
    const y: u16 = @min(natural_y, max_y);
    return ui_gfx.Rect.init(lo.pad, y, lo.viewport.w -| (lo.pad *| 2), ch).clamp(lo.viewport.w, lo.viewport.h);
}

pub fn btCodecPillRect(lo: *const layout.Layout, device_count: usize, idx: usize) ui_gfx.Rect {
    if (idx >= bt_codecs.len) return .{};
    const card = btCodecCardRect(lo, device_count);
    if (card.isEmpty() or card.w < 160) return .{};
    const px: u16 = if (lo.compact) 10 else 16;
    const ph: u16 = if (lo.compact) 36 else 40;
    const gap: u16 = if (lo.compact) 6 else 12;
    const band = ui_gfx.Rect.init(card.x +| px, card.bottom() -| (ph +| 12), card.w -| (px *| 2), ph);
    return band.gridCell(bt_codecs.len, 1, @intCast(idx), 0, gap, 0);
}

const menu_sections = settings_app.menu_sections;

const waveform_prefs = [_]device.RefreshPreference{
    .quality_gc16,
    .balanced_gc4,
    .fast_du,
    .ultra_a2,
};

/// Single-source-of-truth touch hit-tester sharing `layout.Layout` with `render.zig`.
pub const TouchController = struct {
    pub fn handleTouch(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        return handleTouchInViewport(app, vw, 1408, input);
    }

    pub fn handleTouchInViewport(app: *settings_app.SettingsApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;
        app.nav_focus_visible = false;
        if (app.section == .apps) return handleApps(app, vw, vh, input);
        if (app.section == .task_manager) return handleTaskManager(app, vw, vh, input);
        const lo = layout.Layout.compute(vw, vh);
        if (app.section != .root_menu and input.kind == .tap and lo.header_back.contains(input.x, input.y)) {
            app.handleAction(.back);
            return .header_back;
        }
        if (app.section == .root_menu and input.kind == .tap and !lo.header_home.isEmpty() and lo.header_home.contains(input.x, input.y)) {
            return .header_home;
        }
        return switch (app.section) {
            .root_menu => handleRootMenu(app, &lo, input),
            .wifi => handleWifi(app, &lo, input),
            .bluetooth => handleBluetooth(app, &lo, input),
            .display => handleDisplay(app, &lo, input),
            .power => handlePower(app, &lo, input),
            .storage => handleStorage(app, &lo, input),
            .ota => handleOta(app, &lo, input),
            .about => handleAbout(app, &lo, input),
            .factory_reset => handleFactoryReset(app, &lo, input),
            else => .none,
        };
    }

    fn handleApps(app: *settings_app.SettingsApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const hit = apps_manager.handleTouch(&app.apps, vw, vh, input.x, input.y);
        if (hit == .none) return .none;
        if (hit == .header_back) {
            app.handleAction(.back);
            return .header_back;
        }
        app.dirty_refresh = if (app.apps.needs_gc16) .quality_gc16 else .fast_du;
        app.apps.needs_gc16 = false;
        return .apps_action;
    }

    fn handleTaskManager(app: *settings_app.SettingsApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        const tm_kind: task_manager.TouchKind = if (input.kind == .tap) .tap else .drag;
        const hit = task_manager.handleTouch(&app.tasks, vw, vh, .{ .kind = tm_kind, .x = input.x, .y = input.y });
        if (hit == .none) return .none;
        if (hit == .header_back) {
            app.tasks.back_requested = false;
            app.handleAction(.back);
            return .header_back;
        }
        if (hit == .charge_limit_toggle or hit == .profile_selected) {
            app.power.charge_limit_80_pct = app.tasks.power.charge_limit_80_pct;
        }
        app.dirty_refresh = if (hit == .tab_selected) .quality_gc16 else .fast_du;
        return .task_manager_action;
    }

    fn sliderPct(hit_rect: ui_gfx.Rect, track_rect: ui_gfx.Rect, x: u16, y: u16) ?u8 {
        if (track_rect.w == 0 or !hit_rect.contains(x, y)) return null;
        const rel: u32 = x -| track_rect.x;
        return @intCast(@min((rel * 100) / track_rect.w, 100));
    }

    fn handleRootMenu(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        for (lo.menu_rows, 0..) |row_r, row| {
            if (row_r.contains(input.x, input.y)) {
                app.menu_index = row;
                app.handleAction(.{ .open_section = menu_sections[row] });
                return .menu_row;
            }
        }
        if (!lo.root_summary_card.isEmpty()) {
            for (lo.root_summary_cells, 0..) |cell, idx| {
                if (cell.contains(input.x, input.y)) {
                    switch (idx) {
                        0 => app.handleAction(.clock_toggle_simple_mode),
                        1 => app.handleAction(.clock_cycle_tz),
                        2 => app.handleAction(.clock_toggle_temp_unit),
                        else => app.handleAction(.open_setup_wizard),
                    }
                    return .root_quick_action;
                }
            }
        }
        return .none;
    }

    fn handleWifi(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        // Handle on-screen passphrase keyboard before any other Wi-Fi hitboxes.
        if (app.wifi_kb_open) {
            const kb_bounds = wifiKeyboardBounds(lo);
            const res = app.wifi_kb.handleTouchAt(kb_bounds, input.x, input.y);
            switch (res) {
                .changed => {
                    app.wifi_kb_error = null;
                    app.dirty_refresh = .fast_du;
                    return .wifi_keyboard;
                },
                .done => {
                    const pass = app.wifi_kb.text();
                    if (pass.len < 8 or pass.len > 63) {
                        app.wifi_kb_error = "Passphrase must be 8-63 characters";
                        app.dirty_refresh = .fast_du;
                        return .wifi_keyboard;
                    }
                    _ = commitWifiPassphrase(app, pass);
                    app.closeWifiPassphraseKeyboard();
                    return .wifi_connect;
                },
                .cancelled => {
                    app.closeWifiPassphraseKeyboard();
                    return .wifi_keyboard;
                },
                .none => return .none,
            }
        }
        if (lo.wifi_toggle.contains(input.x, input.y)) {
            app.handleAction(.wifi_toggle);
            return .wifi_toggle;
        }
        if (app.wifi.enabled and wifiScanBtnRect(lo).contains(input.x, input.y)) {
            app.handleAction(.wifi_scan);
            return .wifi_scan;
        }
        if (wifiCountryBtnRect(lo).contains(input.x, input.y)) {
            app.handleAction(.wifi_cycle_country);
            return .wifi_country_cycle;
        }
        const vis_rows = lo.wifiVisibleRows();
        app.wifi.clampScrollOffset(vis_rows);
        if (vis_rows > 0 and app.wifi.ap_count > vis_rows) {
            if (!lo.wifi_prev_btn.isEmpty() and lo.wifi_prev_btn.contains(input.x, input.y)) {
                if (app.wifi.pagePrev(vis_rows)) {
                    app.dirty_refresh = .fast_du;
                    return .wifi_page_prev;
                }
                return .none;
            }
            if (!lo.wifi_next_btn.isEmpty() and lo.wifi_next_btn.contains(input.x, input.y)) {
                if (app.wifi.pageNext(vis_rows)) {
                    app.dirty_refresh = .fast_du;
                    return .wifi_page_next;
                }
                return .none;
            }
            if (!lo.wifi_scrollbar.isEmpty() and lo.wifi_scrollbar.contains(input.x, input.y)) {
                const max_off = app.wifi.ap_count - vis_rows;
                const rel: u32 = input.y -| lo.wifi_scrollbar.y;
                const h: u32 = @max(lo.wifi_scrollbar.h, 1);
                const step: u32 = (rel * @as(u32, @intCast(max_off + 1))) / h;
                const next_off: usize = @min(@as(usize, step), max_off);
                const prev_off = app.wifi.scroll_offset;
                app.wifi.scroll_offset = next_off;
                if (next_off != prev_off) {
                    app.dirty_refresh = .fast_du;
                    return if (next_off > prev_off) .wifi_page_next else .wifi_page_prev;
                }
                return .none;
            }
        }
        var vis: usize = 0;
        while (vis < vis_rows and app.wifi.scroll_offset + vis < app.wifi.ap_count) : (vis += 1) {
            const idx = app.wifi.scroll_offset + vis;
            const rr = lo.wifiApRow(vis);
            if (rr.isEmpty()) break;
            if (rr.contains(input.x, input.y)) {
                app.handleAction(.{ .wifi_select = idx });
                const ap = &app.wifi.aps[idx];
                const is_conn = app.wifi.state == .connected and std.mem.eql(u8, ap.ssid(), app.wifi.connectedSsid());
                if ((ap.saved or is_conn) and wifiApForgetRect(rr).contains(input.x, input.y)) {
                    app.handleAction(.wifi_forget_selected);
                    return .wifi_forget;
                }
                if (app.wifi.enabled and wifiApActionRect(rr).contains(input.x, input.y)) {
                    if (is_conn) {
                        app.handleAction(.wifi_disconnect);
                        return .wifi_disconnect;
                    }
                    if (ap.security != .open and (!ap.saved or app.wifi.state == .auth_failed)) {
                        app.openWifiPassphraseKeyboard();
                        return .wifi_keyboard;
                    }
                    app.handleAction(.wifi_connect_selected);
                    return .wifi_connect;
                }
                return .wifi_ap_row;
            }
        }
        return .none;
    }

    fn handleBluetooth(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (lo.bt_toggle.contains(input.x, input.y)) {
            app.handleAction(.bt_toggle);
            return .bt_toggle;
        }
        if (app.bt.enabled and btScanBtnRect(lo).contains(input.x, input.y)) {
            app.handleAction(.bt_scan);
            return .bt_scan;
        }
        if (app.bt.active_codec == .ldac and btLdacBitrateRect(lo, app.bt.device_count).contains(input.x, input.y)) {
            app.handleAction(.bt_cycle_ldac_bitrate);
            return .bt_ldac_bitrate_pill;
        }
        for (bt_codecs, 0..) |codec, c_idx| {
            if (btCodecPillRect(lo, app.bt.device_count, c_idx).contains(input.x, input.y)) {
                app.handleAction(.{ .bt_select_codec = codec });
                return .bt_codec_pill;
            }
        }
        const vis_rows = btVisibleRows(lo, app.bt.device_count);
        app.bt.clampScrollOffset(vis_rows);
        if (vis_rows > 0 and app.bt.device_count > vis_rows) {
            if (!lo.bt_prev_btn.isEmpty() and lo.bt_prev_btn.contains(input.x, input.y)) {
                if (app.bt.pagePrev(vis_rows)) {
                    app.dirty_refresh = .fast_du;
                    return .bt_page_prev;
                }
                return .none;
            }
            if (!lo.bt_next_btn.isEmpty() and lo.bt_next_btn.contains(input.x, input.y)) {
                if (app.bt.pageNext(vis_rows)) {
                    app.dirty_refresh = .fast_du;
                    return .bt_page_next;
                }
                return .none;
            }
        }
        const codec_card = btCodecCardRect(lo, app.bt.device_count);
        var vis: usize = 0;
        while (vis < vis_rows and app.bt.scroll_offset + vis < app.bt.device_count) : (vis += 1) {
            const idx = app.bt.scroll_offset + vis;
            const rr = lo.btDeviceRow(vis);
            if (rr.isEmpty()) break;
            if (!codec_card.isEmpty() and rr.bottom() +| 12 > codec_card.y) break;
            if (rr.contains(input.x, input.y)) {
                app.handleAction(.{ .bt_select = idx });
                const dev = &app.bt.devices[idx];
                if ((dev.state == .paired or dev.state == .connected) and btDeviceUnpairRect(rr).contains(input.x, input.y)) {
                    app.handleAction(.bt_unpair_selected);
                    return .bt_unpair;
                }
                if (dev.state == .connected) {
                    app.handleAction(.bt_disconnect);
                    return .bt_disconnect;
                }
                app.handleAction(.bt_pair_selected);
                return .bt_device_row;
            }
        }
        return .none;
    }

    fn handleDisplay(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (sliderPct(lo.disp_warm_hit, lo.disp_warm_slider, input.x, input.y)) |pct| {
            app.handleAction(.{ .display_set_warm = pct });
            return .display_warm_slider;
        }
        if (sliderPct(lo.disp_cool_hit, lo.disp_cool_slider, input.x, input.y)) |pct| {
            app.handleAction(.{ .display_set_cool = pct });
            return .display_cool_slider;
        }
        if (input.kind == .tap and lo.disp_refresh_pill.contains(input.x, input.y)) {
            app.handleAction(.display_cycle_refresh);
            return .display_refresh_pill;
        }
        if (input.kind == .tap) {
            for (lo.disp_swatches, 0..) |sw, idx| {
                if (sw.contains(input.x, input.y)) {
                    app.handleAction(.{ .display_set_refresh = waveform_prefs[idx] });
                    return .display_refresh_swatch;
                }
            }
            const dctrl = displayControlsRects(lo);
            const gc_s = ui_gfx.chrome.stepperRowRects(dctrl.gc16_row);
            if (gc_s.minus.contains(input.x, input.y)) {
                app.handleAction(.{ .display_step_gc16_cadence = -1 });
                return .display_control_action;
            }
            if (gc_s.plus.contains(input.x, input.y)) {
                app.handleAction(.{ .display_step_gc16_cadence = 1 });
                return .display_control_action;
            }
            const sl_s = ui_gfx.chrome.stepperRowRects(dctrl.sleep_row);
            if (sl_s.minus.contains(input.x, input.y)) {
                app.handleAction(.{ .display_step_sleep_timeout = -1 });
                return .display_control_action;
            }
            if (sl_s.plus.contains(input.x, input.y)) {
                app.handleAction(.{ .display_step_sleep_timeout = 1 });
                return .display_control_action;
            }
            if (dctrl.pills_row1[0].contains(input.x, input.y)) {
                app.handleAction(.display_cycle_theme);
                return .display_control_action;
            }
            if (dctrl.pills_row1[1].contains(input.x, input.y)) {
                app.handleAction(.display_rotate_cw);
                return .display_control_action;
            }
            if (dctrl.pills_row1[2].contains(input.x, input.y)) {
                app.handleAction(.display_toggle_rotation_lock);
                return .display_control_action;
            }
            if (dctrl.pills_row1[3].contains(input.x, input.y)) {
                app.handleAction(.display_cycle_sleep_mode);
                return .display_control_action;
            }
            if (dctrl.pills_row2[0].contains(input.x, input.y)) {
                app.handleAction(.display_toggle_frontlight);
                return .display_control_action;
            }
            if (dctrl.pills_row2[1].contains(input.x, input.y)) {
                app.handleAction(.display_toggle_auto_frontlight);
                return .display_control_action;
            }
            if (dctrl.pills_row2[2].contains(input.x, input.y)) {
                app.handleAction(.{ .display_step_vcom = 1 });
                return .display_control_action;
            }
            if (dctrl.pills_row2[3].contains(input.x, input.y)) {
                app.handleAction(.display_cycle_gamma);
                return .display_control_action;
            }
        }
        return .none;
    }

    fn handleStorage(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (!lo.storage_clear_caches_btn.isEmpty() and lo.storage_clear_caches_btn.contains(input.x, input.y)) {
            app.handleAction(.storage_clear_caches);
            return .storage_clear_caches;
        }
        if (storageUsbMscRect(lo).contains(input.x, input.y)) {
            app.handleAction(.storage_toggle_usb_msc);
            return .storage_usb_msc;
        }
        if (!lo.storage_eject_pill.isEmpty() and lo.storage_eject_pill.contains(input.x, input.y)) {
            if (app.storage.sd_mounted) {
                app.handleAction(.storage_safe_eject_sd);
                return .storage_safe_eject;
            } else if (app.storage.sd_present) {
                app.handleAction(.storage_remount_sd);
                return .storage_remount;
            }
        }
        return .none;
    }

    fn handleAbout(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (!lo.about_plate_card.isEmpty() and lo.about_plate_card.contains(input.x, input.y)) {
            app.handleAction(.about_toggle_hw_specs);
            return .about_toggle_specs;
        }
        return .none;
    }

    fn handlePower(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind == .tap and lo.power_limit_toggle.contains(input.x, input.y)) {
            app.handleAction(.power_toggle_charge_limit_80);
            return .power_limit_80_toggle;
        }
        return .none;
    }

    fn handleOta(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (otaUsbDfuRect(lo).contains(input.x, input.y)) {
            app.handleAction(.storage_enter_usb_dfu);
            return .ota_usb_dfu;
        }
        if (lo.ota_action_btn.contains(input.x, input.y)) {
            if (app.ota.state == .update_available) {
                app.handleAction(.ota_apply);
            } else if (app.ota.state == .ready_to_reboot) {
                app.handleAction(.ota_commit_reboot);
            } else {
                app.handleAction(.ota_check);
            }
            return .ota_action_button;
        }
        return .none;
    }

    fn handleFactoryReset(app: *settings_app.SettingsApp, lo: *const layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (lo.reset_keep_sd_toggle.contains(input.x, input.y)) {
            app.handleAction(.factory_reset_toggle_keep_sd);
            return .factory_reset_keep_sd_toggle;
        }
        const modal_open = app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation or app.reset.stage == .unavailable;
        if (modal_open) {
            if (!lo.reset_modal_cancel.isEmpty() and lo.reset_modal_cancel.contains(input.x, input.y)) {
                app.handleAction(.factory_reset_cancel);
                return .factory_reset_cancel;
            }
            if (!lo.reset_modal_confirm.isEmpty() and lo.reset_modal_confirm.contains(input.x, input.y)) {
                switch (app.reset.stage) {
                    .warning_prompt => app.handleAction(.factory_reset_advance),
                    .final_confirmation => app.handleAction(.factory_reset_confirm),
                    .unavailable => app.handleAction(.factory_reset_cancel),
                    else => {},
                }
                return .factory_reset_confirm;
            }
            return .none;
        }
        if (!lo.reset_action_btn.isEmpty() and lo.reset_action_btn.contains(input.x, input.y)) {
            app.handleAction(.factory_reset_begin);
            return .factory_reset_action;
        }
        return .none;
    }

    /// Commits a validated WPA2/WPA3 passphrase from `VirtualKeyboard` and initiates connection.
    pub fn commitWifiPassphrase(app: *settings_app.SettingsApp, passphrase: []const u8) bool {
        if (passphrase.len < 8 or passphrase.len > 63) return false;
        app.handleAction(.{ .wifi_join_selected = passphrase });
        return app.wifi.state == .connecting or app.wifi.state == .connected;
    }
};

/// Real-time power budget, Rev 1.1 3.0A J201 cap status, and runtime view.
pub const PowerBudgetView = struct {
    load_total_mw: u32 = 0,
    battery_draw_mw: u32 = 0,
    estimated_current_ma: u32 = 0,
    j201_cap_ma: u16 = 3000,
    j201_violated: bool = false,
    reading_fl_off_min: u32 = 0,
    reading_fl_50_min: u32 = 0,
    portable_audio_min: u32 = 0,
};

/// Typed bridge pulling `fw_drv_power.power_budget` estimates into `PowerBudgetView`.
pub fn PowerBudgetBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn sample(
            breakdown: PowerDrv.power_budget.PowerBreakdown,
            runtime: PowerDrv.power_budget.RuntimeEstimate,
            j201: PowerDrv.power_budget.J201Report,
        ) PowerBudgetView {
            return .{
                .load_total_mw = breakdown.load_total_mw,
                .battery_draw_mw = breakdown.battery_draw_mw,
                .estimated_current_ma = j201.effective_discharge_ma,
                .j201_cap_ma = j201.cap_ma,
                .j201_violated = j201.cap_violated,
                .reading_fl_off_min = runtime.reading_fl_off_minutes,
                .reading_fl_50_min = runtime.reading_fl_50pct_minutes,
                .portable_audio_min = runtime.portable_playback_minutes,
            };
        }
    };
}

/// Panel diagnostics view exposing VCOM calibration, ghosting grade, and refresh wear.
pub const DisplayDiagnosticsView = struct {
    optimal_vcom_mv: ?u16 = null,
    global_ghosting_score: u32 = 0,
    mean_tile_energy_x10: u16 = 0,
    tiles_needing_gc16: u16 = 0,
    health_grade_code: u8 = 0,
    total_refreshes: u64 = 0,
    fast_mode_ratio_permille: u16 = 0,
    wear_permille: u16 = 0,
};

/// Typed bridge pulling `fw_drv_display.diagnostics` into `DisplayDiagnosticsView`.
pub fn DisplayDiagnosticsBridge(comptime DispDrv: type) type {
    return struct {
        pub fn sample(
            ghost: DispDrv.diagnostics.GhostingTelemetry,
            wear: *const DispDrv.diagnostics.WearCounters,
            optimal_vcom_mv: ?u16,
            rated_refreshes: u32,
        ) DisplayDiagnosticsView {
            return .{
                .optimal_vcom_mv = optimal_vcom_mv,
                .global_ghosting_score = ghost.global_score,
                .mean_tile_energy_x10 = ghost.mean_tile_energy_x10,
                .tiles_needing_gc16 = ghost.tiles_needing_gc16,
                .health_grade_code = @backingInt(ghost.health),
                .total_refreshes = wear.totalRefreshes(),
                .fast_mode_ratio_permille = wear.fastModeRatioPermille(),
                .wear_permille = wear.wearPermille(rated_refreshes),
            };
        }
    };
}

test "settings interaction hits menu rows, toggles, display sliders, ota button, and wpa2 commit" {
    var s = settings_app.SettingsApp.init();

    // Tap menu row 0 -> Wi-Fi; toggle on; add AP; select row 0; commit WPA2 passphrase.
    try std.testing.expectEqual(HitResult.menu_row, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 200, .y = 110 }));
    try std.testing.expectEqual(settings_app.Section.wifi, s.section);
    try std.testing.expectEqual(HitResult.wifi_toggle, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 960, .y = 105 }));
    try std.testing.expect(s.wifi.enabled);
    try s.wifi.addScanResult("LabNet", -58, 1, .wpa3, false);
    try std.testing.expectEqual(HitResult.wifi_ap_row, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 200, .y = 290 }));
    try std.testing.expect(!TouchController.commitWifiPassphrase(&s, "short"));
    try std.testing.expect(TouchController.commitWifiPassphrase(&s, "secure-passphrase-123"));
    try std.testing.expectEqual(@import("connectivity.zig").WifiState.connecting, s.wifi.state);

    // Display sliders & waveform swatch cards.
    s.handleAction(.{ .open_section = .display });
    try std.testing.expectEqual(HitResult.display_warm_slider, TouchController.handleTouch(&s, 1072, .{ .kind = .drag, .x = 536, .y = 148 }));
    try std.testing.expect(s.display.frontlight_warm_pct >= 48 and s.display.frontlight_warm_pct <= 52);
    try std.testing.expectEqual(HitResult.display_refresh_swatch, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 640, .y = 560 }));
    try std.testing.expectEqual(device.RefreshPreference.fast_du, s.display.refresh_pref);
    try std.testing.expectEqual(HitResult.display_refresh_swatch, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 920, .y = 560 }));
    try std.testing.expectEqual(device.RefreshPreference.ultra_a2, s.display.refresh_pref);

    // Power 80% longevity charge limit toggle.
    s.handleAction(.{ .open_section = .power });
    try std.testing.expectEqual(HitResult.power_limit_80_toggle, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 960, .y = 320 }));
    try std.testing.expect(s.power.charge_limit_80_pct);

    // Root menu rows 9 (Apps) and 10 (Task Manager) open their sections and route touch + back.
    s.handleAction(.back);
    const full_lo = layout.Layout.compute(1072, 1408);
    try std.testing.expectEqual(HitResult.menu_row, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = 536,
        .y = full_lo.menu_rows[9].y + 20,
    }));
    try std.testing.expectEqual(settings_app.Section.apps, s.section);
    const apps_lo = apps_manager.Layout.compute(1072, 1408);
    try std.testing.expectEqual(HitResult.apps_action, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = apps_lo.tab_install_sd.x + 20,
        .y = apps_lo.tab_install_sd.y + 12,
    }));
    try std.testing.expectEqual(apps_manager.Tab.install_from_sd, s.apps.tab);
    try std.testing.expectEqual(HitResult.header_back, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 40, .y = 24 }));
    try std.testing.expectEqual(settings_app.Section.root_menu, s.section);

    try std.testing.expectEqual(HitResult.menu_row, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = 536,
        .y = full_lo.menu_rows[10].y + 20,
    }));
    try std.testing.expectEqual(settings_app.Section.task_manager, s.section);
    const tm_lo = task_manager.Layout.compute(1072, 1408);
    try std.testing.expectEqual(HitResult.task_manager_action, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = tm_lo.tab_rects[1].x + 20,
        .y = tm_lo.tab_rects[1].y + 12,
    }));
    try std.testing.expectEqual(task_manager.Tab.power_rails, s.tasks.active_tab);
    try std.testing.expectEqual(HitResult.header_back, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 40, .y = 24 }));
    try std.testing.expectEqual(settings_app.Section.root_menu, s.section);

    // Compact 480x800 viewport touch hit via single-source Layout.
    s.handleAction(.back);
    const compact_lo = layout.Layout.compute(480, 800);
    const disp_row = compact_lo.menu_rows[2];
    try std.testing.expectEqual(HitResult.menu_row, TouchController.handleTouchInViewport(&s, 480, 800, .{
        .kind = .tap,
        .x = disp_row.x + 20,
        .y = disp_row.y + 10,
    }));
    try std.testing.expectEqual(settings_app.Section.display, s.section);
    const sw1 = compact_lo.disp_swatches[1];
    try std.testing.expectEqual(HitResult.display_refresh_swatch, TouchController.handleTouchInViewport(&s, 480, 800, .{
        .kind = .tap,
        .x = sw1.x + 12,
        .y = sw1.y + 12,
    }));
    try std.testing.expectEqual(device.RefreshPreference.balanced_gc4, s.display.refresh_pref);
}

test "settings interaction hits Wi-Fi scan/connect/disconnect, BT scan/disconnect/codec pills, and factory reset" {
    var s = settings_app.SettingsApp.init();
    const lo = layout.Layout.compute(1072, 1408);

    // Verify Wi-Fi and BT interactive button rects are disjoint from toggles and each other.
    const w_scan = wifiScanBtnRect(&lo);
    try std.testing.expect(!w_scan.isEmpty());
    try std.testing.expect(w_scan.intersect(lo.wifi_toggle).isEmpty());

    const b_scan = btScanBtnRect(&lo);
    const b_card = btCodecCardRect(&lo, 2);
    try std.testing.expect(!b_scan.isEmpty() and !b_card.isEmpty());
    try std.testing.expect(b_scan.intersect(lo.bt_toggle).isEmpty());
    try std.testing.expect(b_card.y == lo.btDeviceRow(1).bottom() + 24);
    for (0..bt_codecs.len) |i| {
        const pi = btCodecPillRect(&lo, 2, i);
        try std.testing.expect(!pi.isEmpty());
        for (i + 1..bt_codecs.len) |j| {
            try std.testing.expect(pi.intersect(btCodecPillRect(&lo, 2, j)).isEmpty());
        }
    }

    // Wi-Fi touch flow: toggle -> SCAN -> AP action pill CONNECT -> row-level AP action pill DISCONNECT.
    s.handleAction(.{ .open_section = .wifi });
    s.handleAction(.wifi_toggle);
    try std.testing.expectEqual(HitResult.wifi_scan, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = w_scan.x + 20,
        .y = w_scan.y + 16,
    }));
    try std.testing.expectEqual(connectivity.WifiState.scanning, s.wifi.state);
    try s.wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);

    const ap0_act = wifiApActionRect(lo.wifiApRow(0));
    try std.testing.expectEqual(HitResult.wifi_connect, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = ap0_act.x + 20,
        .y = ap0_act.y + 12,
    }));
    try std.testing.expectEqual(connectivity.WifiState.connecting, s.wifi.state);
    s.wifi.onConnected("192.0.2.50");
    try std.testing.expectEqual(HitResult.wifi_disconnect, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = ap0_act.x + 20,
        .y = ap0_act.y + 12,
    }));
    try std.testing.expectEqual(connectivity.WifiState.disconnected, s.wifi.state);

    // BT touch flow: toggle -> SCAN -> Codec pill -> device connect -> row-level DISCONNECT.
    s.handleAction(.{ .open_section = .bluetooth });
    s.handleAction(.bt_toggle);
    try std.testing.expectEqual(HitResult.bt_scan, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = b_scan.x + 20,
        .y = b_scan.y + 16,
    }));
    try std.testing.expect(s.bt.discovering);

    const aptx_pill = btCodecPillRect(&lo, 0, 2);
    try std.testing.expectEqual(HitResult.bt_codec_pill, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = aptx_pill.x + 12,
        .y = aptx_pill.y + 12,
    }));
    try std.testing.expectEqual(connectivity.BtCodec.aptx, s.bt.active_codec);

    try s.bt.addDeviceWithAddr(1, "020000001001", "Focal Bathys", .ldac, .paired, -60);
    const dev0 = lo.btDeviceRow(0);
    try std.testing.expectEqual(HitResult.bt_device_row, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = dev0.x + 40,
        .y = dev0.y + 20,
    }));
    try std.testing.expect(s.bt.completePairAndConnect(1, .ldac, 85));
    try std.testing.expectEqual(HitResult.bt_disconnect, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = dev0.x + 40,
        .y = dev0.y + 20,
    }));
    try std.testing.expect(s.bt.connectedDevice() == null);

    // Factory Reset full touch flow: BEGIN -> CONTINUE -> CANCEL.
    s.handleAction(.{ .open_section = .factory_reset });
    const lo_r = layout.Layout.compute(1072, 1408);
    try std.testing.expectEqual(HitResult.factory_reset_action, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo_r.reset_action_btn.x + 20,
        .y = lo_r.reset_action_btn.y + 12,
    }));
    const ResetSt = @TypeOf(s.reset.stage);
    try std.testing.expectEqual(ResetSt.warning_prompt, s.reset.stage);
    try std.testing.expectEqual(HitResult.factory_reset_confirm, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo_r.reset_modal_confirm.x + 20,
        .y = lo_r.reset_modal_confirm.y + 12,
    }));
    try std.testing.expectEqual(ResetSt.final_confirmation, s.reset.stage);
    try std.testing.expectEqual(HitResult.factory_reset_cancel, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo_r.reset_modal_cancel.x + 20,
        .y = lo_r.reset_modal_cancel.y + 12,
    }));
    try std.testing.expectEqual(ResetSt.idle, s.reset.stage);
}

test "settings interaction drives Wi-Fi passphrase keyboard, Forget button, Wi-Fi pagination, and Storage Clear Caches" {
    const MockWifi = struct {
        joins: u32 = 0,
        leaves: u32 = 0,
        pass_buf: [64]u8 = @splat(0),
        pass_len: usize = 0,
        fn join(raw: ?*anyopaque, _: []const u8, pass: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.joins += 1;
            const n = @min(pass.len, self.pass_buf.len);
            @memcpy(self.pass_buf[0..n], pass[0..n]);
            self.pass_len = n;
            return true;
        }
        fn leave(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.leaves += 1;
            return true;
        }
    };
    var mw = MockWifi{};
    var s = settings_app.SettingsApp.init();
    s.attachRadioControlHook(.{ .ctx = &mw, .joinWifi = MockWifi.join, .leaveWifi = MockWifi.leave });
    s.openSection(.wifi);
    s.handleAction(.wifi_toggle);
    try s.wifi.addScanResult("SecuredLab", -52, 6, .wpa3, false);
    try s.wifi.addScanResult("OpenGuest", -64, 1, .open, false);

    const lo = layout.Layout.compute(1072, 1408);
    // Tapping Connect on unsaved WPA3 AP opens the masked VirtualKeyboard instead of sending "".
    const ap0_act = wifiApActionRect(lo.wifiApRow(0));
    try std.testing.expectEqual(HitResult.wifi_keyboard, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = ap0_act.x + 12,
        .y = ap0_act.y + 12,
    }));
    try std.testing.expect(s.wifi_kb_open);
    try std.testing.expect(s.wifi_kb.masked);
    try std.testing.expectEqual(@as(u32, 0), mw.joins);

    // Background taps outside the keyboard tray are blocked while keyboard is open.
    try std.testing.expectEqual(HitResult.none, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo.wifi_toggle.x + 10,
        .y = lo.wifi_toggle.y + 10,
    }));
    try std.testing.expect(s.wifi.enabled);

    // Type an 8-char passphrase via on-screen keyboard and tap DONE.
    const kb_bounds = wifiKeyboardBounds(&lo);
    const kb_lo = s.wifi_kb.computeLayoutFor(kb_bounds);
    const target_pass = "abcdefgh";
    for (target_pass) |ch| {
        var key_rect: ui_gfx.Rect = .{};
        for (kb_lo.keys) |slot| {
            if (ui_gfx.keyboard.KeyboardState.keyChar(.lower, slot)) |c| {
                if (c == ch) {
                    key_rect = slot.rect;
                    break;
                }
            }
        }
        try std.testing.expect(!key_rect.isEmpty());
        try std.testing.expectEqual(HitResult.wifi_keyboard, TouchController.handleTouch(&s, 1072, .{
            .kind = .tap,
            .x = key_rect.x + key_rect.w / 2,
            .y = key_rect.y + key_rect.h / 2,
        }));
    }
    try std.testing.expectEqualStrings(target_pass, s.wifi_kb.text());

    var done_rect: ui_gfx.Rect = .{};
    for (kb_lo.keys) |slot| {
        if (slot.kind == .done) done_rect = slot.rect;
    }
    try std.testing.expectEqual(HitResult.wifi_connect, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = done_rect.x + done_rect.w / 2,
        .y = done_rect.y + done_rect.h / 2,
    }));
    try std.testing.expect(!s.wifi_kb_open);
    try std.testing.expectEqual(@as(u32, 1), mw.joins);
    try std.testing.expectEqualStrings(target_pass, mw.pass_buf[0..mw.pass_len]);
    s.wifi.onConnected("192.0.2.88");
    try std.testing.expect(s.wifi.aps[0].saved);

    // Tapping Forget on connected/saved AP disconnects and forgets it.
    const ap0_forget = wifiApForgetRect(lo.wifiApRow(0));
    try std.testing.expect(!ap0_forget.isEmpty());
    try std.testing.expect(ap0_forget.intersect(ap0_act).isEmpty());
    try std.testing.expectEqual(HitResult.wifi_forget, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = ap0_forget.x + 12,
        .y = ap0_forget.y + 12,
    }));
    try std.testing.expect(!s.wifi.aps[0].saved);
    try std.testing.expectEqual(connectivity.WifiState.disconnected, s.wifi.state);
    try std.testing.expectEqual(@as(u32, 1), mw.leaves);

    // Tapping Cancel on the keyboard dismisses cleanly without connecting.
    try std.testing.expectEqual(HitResult.wifi_keyboard, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = ap0_act.x + 12,
        .y = ap0_act.y + 12,
    }));
    try std.testing.expect(s.wifi_kb_open);
    var cancel_rect: ui_gfx.Rect = .{};
    for (kb_lo.keys) |slot| {
        if (slot.kind == .cancel) cancel_rect = slot.rect;
    }
    try std.testing.expectEqual(HitResult.wifi_keyboard, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = cancel_rect.x + cancel_rect.w / 2,
        .y = cancel_rect.y + cancel_rect.h / 2,
    }));
    try std.testing.expect(!s.wifi_kb_open);
    try std.testing.expectEqual(@as(u32, 1), mw.joins);

    // Wi-Fi pagination reaches APs beyond visible rows on 1072x1408 (16 APs > 13 visible).
    for (2..connectivity.max_wifi_aps) |_| {
        try s.wifi.addScanResult("PagedAP", -68, 11, .open, false);
    }
    try std.testing.expectEqual(HitResult.wifi_page_next, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo.wifi_next_btn.x + 20,
        .y = lo.wifi_next_btn.y + 16,
    }));
    try std.testing.expect(s.wifi.scroll_offset > 0);
    try std.testing.expectEqual(HitResult.wifi_page_prev, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo.wifi_prev_btn.x + 20,
        .y = lo.wifi_prev_btn.y + 16,
    }));
    try std.testing.expectEqual(@as(usize, 0), s.wifi.scroll_offset);

    // Storage Clear Caches 1-tap button updates cache counter and status message.
    s.openSection(.storage);
    s.storage = .{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 65_536,
        .sd_books_mib = 2_048,
        .sd_caches_mib = 512,
    };
    try std.testing.expectEqual(HitResult.storage_clear_caches, TouchController.handleTouch(&s, 1072, .{
        .kind = .tap,
        .x = lo.storage_clear_caches_btn.x + 20,
        .y = lo.storage_clear_caches_btn.y + 16,
    }));
    try std.testing.expectEqual(@as(u32, 0), s.storage.sd_caches_mib);
    try std.testing.expectEqualStrings("Cleared 512 MB of caches", s.storageStatusMessage());
}
