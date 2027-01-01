//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig zero-heap touch hit-testing (top-edge QuickShade swipe, 2x2 core
//! cards, `.fwapp` strip, recent feed), Hall-effect sleep cover handler, and
//! 4-angle orientation rotation dispatcher matching `fw_drv_display.blit`.

const std = @import("std");
const launcher_app = @import("app.zig");
const layout = @import("layout.zig");
const oobe = @import("oobe.zig");

pub const TouchKind = enum(u8) { tap, drag, long_press, swipe_down, swipe_up };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const HitResult = enum(u8) {
    none,
    shade_opened,
    shade_closed,
    shade_warm_slider,
    shade_cool_slider,
    shade_toggle_tile,
    shade_preset_pill,
    shade_extra_pill,
    shade_clean_refresh_tile,
    shade_mic_mute_tile,
    shade_hold_lock_tile,
    shade_audio_prev,
    shade_audio_play_pause,
    shade_audio_next,
    shade_volume_down,
    shade_volume_up,
    shade_volume_mute,
    shade_tile_open_settings,
    core_card_launch,
    fwapp_tile_launch,
    recent_item_launch,
    hero_book_launch,
    now_playing_launch,
    now_playing_play_pause,
    quick_action_sleep,
    quick_action_oobe,
    oobe_handled,
};

/// Single-source-of-truth 3-button quick actions row displayed when Recent Activity is empty (`RA8FW-2647`/`2657`).
pub fn emptyQuickActionRects(lo: *const layout.Layout) [3]layout.Rect {
    if (lo.recent_empty.isEmpty()) return .{ .{}, .{}, .{} };
    const gap: u16 = if (lo.compact) 8 else 16;
    var out: [3]layout.Rect = .{ .{}, .{}, .{} };
    for (0..3) |i| {
        out[i] = lo.recent_empty.gridCell(3, 1, @intCast(i), 0, gap, 0);
    }
    return out;
}

/// Single-source-of-truth rect for the compact `x` dismiss pill in the QuickShade header.
pub fn shadeClosePillRect(lo: *const layout.Layout) layout.Rect {
    const slot = lo.shade_dismiss_hint;
    if (slot.isEmpty() or slot.w < 36 or slot.h < 24) return .{};
    const close_w: u16 = @min(slot.w, if (lo.compact) @as(u16, 36) else 44);
    return layout.Rect.init(slot.right() -| close_w, slot.y, close_w, slot.h);
}

/// Single-source-of-truth rect for the QuickShade Clean Refresh (GC16) tile
/// inside `lo.shade_dismiss_hint` (shared by `render.zig` and `TouchController`).
pub fn cleanRefreshTileRect(lo: *const layout.Layout) layout.Rect {
    const slot = lo.shade_dismiss_hint;
    if (slot.isEmpty() or slot.w < 64 or slot.h < 24) return .{};
    const close_r = shadeClosePillRect(lo);
    const gap: u16 = if (lo.compact) 6 else 10;
    const right_edge: u16 = if (!close_r.isEmpty() and close_r.x > slot.x +| gap +| 64)
        close_r.x -| gap
    else
        slot.right();
    const avail_w: u16 = right_edge -| slot.x;
    if (avail_w < 64) return .{};
    const tile_w: u16 = @min(avail_w, if (lo.compact) @as(u16, 136) else 212);
    return layout.Rect.init(right_edge -| tile_w, slot.y, tile_w, slot.h);
}

/// Single-source-of-truth rect for the 1-tap QuickShade `MIC MUTE` tile sitting
/// directly to the left of `cleanRefreshTileRect(lo)` inside `lo.shade_header_band`.
pub fn micMuteTileRect(lo: *const layout.Layout) layout.Rect {
    const cr = cleanRefreshTileRect(lo);
    if (cr.isEmpty() or lo.shade_title.isEmpty()) return .{};
    const gap: u16 = if (lo.compact) 6 else 10;
    const tile_w: u16 = if (lo.compact) 96 else 152;
    const min_title_w: u16 = if (lo.compact) 128 else 220;
    const left_bound = lo.shade_title.x +| min_title_w;
    if (cr.x <= left_bound +| gap +| tile_w) return .{};
    return layout.Rect.init(cr.x -| gap -| tile_w, cr.y, tile_w, cr.h);
}

/// Single-source-of-truth rect for the 1-tap QuickShade `HOLD LOCK` tile sitting
/// directly to the left of `micMuteTileRect(lo)` inside `lo.shade_header_band`.
pub fn holdLockTileRect(lo: *const layout.Layout) layout.Rect {
    const mm = micMuteTileRect(lo);
    const anchor = if (!mm.isEmpty()) mm else cleanRefreshTileRect(lo);
    if (anchor.isEmpty() or lo.shade_title.isEmpty()) return .{};
    const gap: u16 = if (lo.compact) 6 else 10;
    const tile_w: u16 = if (lo.compact) 74 else 148;
    const min_title_w: u16 = if (lo.compact) 104 else 210;
    const left_bound = lo.shade_title.x +| min_title_w;
    if (anchor.x <= left_bound +| gap +| tile_w) return .{};
    return layout.Rect.init(anchor.x -| gap -| tile_w, anchor.y, tile_w, anchor.h);
}

/// Pixel-accurate touch controller driven by single-source-of-truth `layout.zig`.
pub const TouchController = struct {
    /// Routes QuickShade overlay touch events without leaving the active app.
    /// Returns `.none` when QuickShade is closed and the touch is not a top-edge pull-down.
    pub fn handleOverlayTouch(app: *launcher_app.LauncherApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;
        const lo = layout.Layout.computeDefault(vw, vh);
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (!app.shade.open) {
            if (input.kind == .swipe_down and input.y < 140) {
                app.handleAction(.shade_open);
                return .shade_opened;
            }
            return .none;
        }

        if (input.kind == .swipe_up or (input.kind == .tap and input.y >= lo.shade_panel.bottom())) {
            app.handleAction(.shade_close);
            return .shade_closed;
        }
        if (input.kind == .long_press) {
            if (lo.shade_warm_row.contains(px, py) or lo.shade_warm_hit.contains(px, py) or
                lo.shade_cool_row.contains(px, py) or lo.shade_cool_hit.contains(px, py) or
                lo.shade_eyebrow_left.contains(px, py))
            {
                app.handleAction(.{ .open_settings_section = .frontlight });
                return .shade_tile_open_settings;
            }
            for (lo.shade_toggles, 0..) |tile_r, slot| {
                if (tile_r.contains(px, py)) {
                    const sec: launcher_app.SettingsSection = switch (slot) {
                        0 => .wifi,
                        1 => .bluetooth,
                        2 => .audio_route,
                        else => .frontlight,
                    };
                    app.handleAction(.{ .open_settings_section = sec });
                    return .shade_tile_open_settings;
                }
            }
            return .none;
        }
        const slider_px: i32 = @min(px, @as(i32, vw) - 1);
        if (lo.shade_warm_hit.contains(slider_px, py) and lo.shade_warm_slider.w > 0) {
            const dx: u32 = @min(@as(u32, input.x -| lo.shade_warm_slider.x), @as(u32, lo.shade_warm_slider.w));
            const pct: u8 = @intCast(@min((dx * 100) / lo.shade_warm_slider.w, 100));
            app.handleAction(.{ .shade_set_warm = pct });
            return .shade_warm_slider;
        }
        if (lo.shade_cool_hit.contains(slider_px, py) and lo.shade_cool_slider.w > 0) {
            const dx: u32 = @min(@as(u32, input.x -| lo.shade_cool_slider.x), @as(u32, lo.shade_cool_slider.w));
            const pct: u8 = @intCast(@min((dx * 100) / lo.shade_cool_slider.w, 100));
            app.handleAction(.{ .shade_set_cool = pct });
            return .shade_cool_slider;
        }
        if (input.kind == .tap) {
            if (shadeClosePillRect(&lo).contains(px, py)) {
                app.handleAction(.shade_close);
                return .shade_closed;
            }
            if (cleanRefreshTileRect(&lo).contains(px, py)) {
                app.handleAction(.shade_clean_refresh);
                return .shade_clean_refresh_tile;
            }
            if (micMuteTileRect(&lo).contains(px, py)) {
                app.handleAction(.shade_toggle_mic_mute);
                return .shade_mic_mute_tile;
            }
            if (holdLockTileRect(&lo).contains(px, py)) {
                app.handleAction(.shade_toggle_pocket_hold);
                return .shade_hold_lock_tile;
            }
            if (lo.shade_media_prev.contains(px, py)) {
                app.handleAction(.shade_audio_prev);
                return .shade_audio_prev;
            }
            if (lo.shade_media_play.contains(px, py)) {
                app.handleAction(.shade_audio_play_pause);
                return .shade_audio_play_pause;
            }
            if (lo.shade_media_next.contains(px, py)) {
                app.handleAction(.shade_audio_next);
                return .shade_audio_next;
            }
            if (lo.shade_vol_down.contains(px, py)) {
                app.handleAction(.shade_volume_down);
                return .shade_volume_down;
            }
            if (lo.shade_vol_up.contains(px, py)) {
                app.handleAction(.shade_volume_up);
                return .shade_volume_up;
            }
            if (lo.shade_vol_mute.contains(px, py)) {
                app.handleAction(.shade_toggle_mute);
                return .shade_volume_mute;
            }
            for (lo.shade_toggles, 0..) |tile_r, slot| {
                if (tile_r.contains(px, py)) {
                    switch (slot) {
                        0 => app.handleAction(.shade_toggle_wifi),
                        1 => app.handleAction(.shade_toggle_bt),
                        2 => app.handleAction(.shade_cycle_audio_route),
                        else => app.handleAction(.shade_cycle_refresh_mode),
                    }
                    return .shade_toggle_tile;
                }
            }
            const presets = [_]launcher_app.FrontlightPreset{
                .off,
                .night_warm,
                .reading_balanced,
                .daylight_cool,
            };
            for (lo.shade_presets, 0..) |pill_r, slot| {
                if (!pill_r.isEmpty() and pill_r.contains(px, py)) {
                    app.handleAction(.{ .shade_frontlight_preset = presets[slot] });
                    return .shade_preset_pill;
                }
            }
            for (lo.shade_extra_pills, 0..) |pill_r, slot| {
                if (!pill_r.isEmpty() and pill_r.contains(px, py)) {
                    switch (slot) {
                        0 => app.handleAction(.shade_toggle_airplane),
                        1 => app.handleAction(.shade_toggle_dark_mode),
                        else => app.handleAction(.shade_toggle_rotation_lock),
                    }
                    return .shade_extra_pill;
                }
            }
        }
        return .none;
    }

    pub fn handleTouch(app: *launcher_app.LauncherApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;
        app.nav_focus_visible = false;
        if (app.oobe.active) {
            if (input.kind != .tap) return .none;
            const res = oobe.handleTouch(&app.oobe, vw, vh, input.x, input.y);
            if (res == .none) return .none;
            app.shade.simple_mode = app.oobe.simple_mode;
            app.shade.volume_display_0_100 = app.oobe.volume_0_100;
            app.shade.dark_mode = app.oobe.theme_preset.isDark();
            const fl_presets = [_]launcher_app.FrontlightPreset{ .off, .night_warm, .reading_balanced, .daylight_cool };
            if (app.oobe.step == 1) {
                app.shade.applyFrontlightPreset(fl_presets[@min(app.oobe.frontlight_preset_idx, 3)]);
            }
            app.dirty_refresh = .quality_gc16;
            return .oobe_handled;
        }
        const lo = layout.Layout.computeDefault(vw, vh);
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (app.shade.open or (input.kind == .swipe_down and input.y < 140)) {
            return handleOverlayTouch(app, vw, vh, input);
        }

        if (input.kind != .tap) return .none;

        // Subtle top pull-down handle tap opens QuickShade
        if (!lo.home_pull_handle.isEmpty() and
            px >= @as(i32, lo.home_pull_handle.x) - 36 and
            px <= @as(i32, lo.home_pull_handle.right()) + 36 and
            py <= @as(i32, lo.home_pull_handle.bottom()) + 12)
        {
            app.handleAction(.shade_open);
            return .shade_opened;
        }

        // 2x2 Featured Core Cards (exact layout.zig rects incl. emu/e2e_boot.zig DAP tap)
        for (lo.core_cards, 0..) |card_r, i| {
            if (i >= app.reg.count) break;
            if (card_r.contains(px, py)) {
                app.handleAction(.{ .select_tile_index = i });
                app.handleAction(.launch_selected);
                return .core_card_launch;
            }
        }

        // Third-party .fwapp 3-column strip AND "Currently Reading" hero card (always visible!)
        if (app.reg.thirdPartyCount() > 0) {
            var slot_idx: usize = 0;
            for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
                if (entry.kind != .third_party_fwapp) continue;
                if (slot_idx >= lo.fwapp_tiles.len) break;
                if (lo.fwapp_tiles[slot_idx].contains(px, py)) {
                    app.handleAction(.{ .select_tile_index = idx });
                    app.handleAction(.launch_selected);
                    return .fwapp_tile_launch;
                }
                slot_idx += 1;
            }
            if (!lo.hero_card_compact.isEmpty() and lo.hero_card_compact.contains(px, py)) {
                app.handleAction(.{ .launch_app_id = "reader" });
                return .hero_book_launch;
            }
        } else if (lo.hero_card.contains(px, py)) {
            app.handleAction(.{ .launch_app_id = "reader" });
            return .hero_book_launch;
        }

        // Appended 5th Files tile (sits below hero/fwapp without shifting 2x2 cards)
        if (!lo.files_card.isEmpty() and lo.files_card.contains(px, py)) {
            if (app.reg.findIndex("files")) |fidx| {
                app.handleAction(.{ .select_tile_index = fidx });
                app.handleAction(.launch_selected);
                return .core_card_launch;
            }
        }

        // Bottom "Now Playing" mini-bar: dedicated Pause/Play hitbox on right, body launches DAP
        if (lo.mini_bar.contains(px, py)) {
            const has_track = app.live_audio.playing or app.live_audio.title().len > 0;
            if (has_track and !lo.mini_bar_play_pause.isEmpty() and lo.mini_bar_play_pause.contains(px, py)) {
                app.handleAction(.mini_bar_toggle_play_pause);
                return .now_playing_play_pause;
            }
            app.handleAction(.{ .launch_app_id = "dap" });
            return .now_playing_launch;
        }

        // Recent Activity rows (or Quick Actions bar when empty)
        if (app.recent_feed.count == 0) {
            const qbtns = emptyQuickActionRects(&lo);
            if (qbtns[0].contains(px, py)) {
                app.handleAction(.request_sleep);
                return .quick_action_sleep;
            }
            if (qbtns[1].contains(px, py)) {
                app.handleAction(.open_oobe);
                return .quick_action_oobe;
            }
            if (qbtns[2].contains(px, py)) {
                app.handleAction(.{ .launch_app_id = "settings" });
                return .core_card_launch;
            }
        } else {
            for (lo.recent_rows, 0..) |row_r, ridx| {
                if (ridx >= app.recent_feed.count) break;
                if (row_r.contains(px, py)) {
                    app.handleAction(.{ .launch_recent_index = ridx });
                    return .recent_item_launch;
                }
            }
        }

        return .none;
    }
};

pub const CoverAction = enum(u8) {
    none,
    enter_sleep,
    wake_resume,
};

/// Magnetic Hall-effect folio cover sleep/wake handler with debounce and
/// saved frontlight restoration.
pub const HallCoverController = struct {
    pub const debounce_ms: u32 = 120;

    cover_closed: bool = false,
    asleep: bool = false,
    saved_warm_pct: u8 = 30,
    saved_cool_pct: u8 = 30,
    last_transition_ms: u64 = 0,
    sleep_count: u32 = 0,
    wake_count: u32 = 0,

    pub fn onHallSensor(
        self: *HallCoverController,
        app: *launcher_app.LauncherApp,
        magnet_detected: bool,
        now_ms: u64,
    ) CoverAction {
        if (magnet_detected == self.cover_closed) return .none;
        if (now_ms < (self.last_transition_ms +| debounce_ms) and (self.sleep_count +| self.wake_count) > 0) {
            return .none;
        }
        self.cover_closed = magnet_detected;
        self.last_transition_ms = now_ms;

        if (magnet_detected) {
            self.saved_warm_pct = app.shade.frontlight_warm_pct;
            self.saved_cool_pct = app.shade.frontlight_cool_pct;
            app.handleAction(.{ .shade_set_warm = 0 });
            app.handleAction(.{ .shade_set_cool = 0 });
            app.handleAction(.shade_close);
            self.asleep = true;
            self.sleep_count +|= 1;
            return .enter_sleep;
        } else {
            app.handleAction(.{ .shade_set_warm = self.saved_warm_pct });
            app.handleAction(.{ .shade_set_cool = self.saved_cool_pct });
            app.dirty_refresh = .quality_gc16;
            self.asleep = false;
            self.wake_count +|= 1;
            return .wake_resume;
        }
    }
};

pub const ScreenAngle = enum(u2) {
    deg0 = 0,
    deg90 = 1,
    deg180 = 2,
    deg270 = 3,

    pub fn nextCw(self: ScreenAngle) ScreenAngle {
        return @fromBackingInt(@intCast(@as(u2, @truncate((@as(u8, @backingInt(self)) + 1) % 4))));
    }
};

/// 4-angle orientation controller matching LIS2DTW12 gravity vectors and
/// `fw_drv_display.blit.Rotation`.
pub const OrientationController = struct {
    angle: ScreenAngle = .deg0,
    locked: bool = false,
    threshold_mg: i16 = 650,

    pub fn setLocked(self: *OrientationController, lock: bool) void {
        self.locked = lock;
    }

    pub fn rotateManualCw(self: *OrientationController) ScreenAngle {
        self.angle = self.angle.nextCw();
        return self.angle;
    }

    /// Classifies accelerometer X/Y milli-g gravity readings into 4 orientations.
    pub fn updateFromAccelMg(self: *OrientationController, ax_mg: i16, ay_mg: i16) bool {
        if (self.locked) return false;
        const abs_x: i32 = if (ax_mg < 0) -@as(i32, ax_mg) else ax_mg;
        const abs_y: i32 = if (ay_mg < 0) -@as(i32, ay_mg) else ay_mg;
        if (@max(abs_x, abs_y) < self.threshold_mg) return false;

        const next: ScreenAngle = if (abs_y >= abs_x)
            (if (ay_mg >= 0) .deg0 else .deg180)
        else
            (if (ax_mg >= 0) .deg90 else .deg270);

        if (next == self.angle) return false;
        self.angle = next;
        return true;
    }

    pub fn toDisplayRotation(self: *const OrientationController, comptime DispDrv: type) DispDrv.blit.Rotation {
        return switch (self.angle) {
            .deg0 => .deg0,
            .deg90 => .deg90,
            .deg180 => .deg180,
            .deg270 => .deg270,
        };
    }
};

test "launcher interaction handles swipe quick shade, 2x2 core cards, fwapp strip, hall cover, and 4-angle rotation" {
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.0.0",
        .signature_verified = true,
    } });

    // Top-edge swipe opens shade, slider drag sets warm light, tap below closes shade.
    try std.testing.expectEqual(HitResult.shade_opened, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .swipe_down,
        .x = 500,
        .y = 40,
    }));
    try std.testing.expect(home.shade.open);
    try std.testing.expectEqual(HitResult.shade_warm_slider, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .drag,
        .x = 550,
        .y = 160,
    }));
    try std.testing.expect(home.shade.frontlight_warm_pct >= 48 and home.shade.frontlight_warm_pct <= 52);
    try std.testing.expectEqual(HitResult.shade_closed, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 500,
        .y = 600,
    }));
    try std.testing.expect(!home.shade.open);

    // Tap core card 1 (Music/DAP top-right) and .fwapp strip tile 0.
    try std.testing.expectEqual(HitResult.core_card_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 700,
        .y = 120,
    }));
    const dap_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dap", dap_intent);

    try std.testing.expectEqual(HitResult.fwapp_tile_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 120,
        .y = 640,
    }));
    const notes_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("notes.fwapp", notes_intent);

    // Hall cover closes -> sleeps & saves frontlight; opens -> wakes & restores frontlight.
    var hall = HallCoverController{};
    const saved_w = home.shade.frontlight_warm_pct;
    try std.testing.expectEqual(CoverAction.enter_sleep, hall.onHallSensor(&home, true, 1000));
    try std.testing.expectEqual(@as(u8, 0), home.shade.frontlight_warm_pct);
    // Debounce suppresses rapid bounce < 120ms.
    try std.testing.expectEqual(CoverAction.none, hall.onHallSensor(&home, false, 1050));
    try std.testing.expectEqual(CoverAction.wake_resume, hall.onHallSensor(&home, false, 1200));
    try std.testing.expectEqual(saved_w, home.shade.frontlight_warm_pct);

    // 4-angle orientation classifier & rotation lock.
    var orient = OrientationController{};
    try std.testing.expect(orient.updateFromAccelMg(980, 100));
    try std.testing.expectEqual(ScreenAngle.deg90, orient.angle);
    try std.testing.expect(orient.updateFromAccelMg(0, -980));
    try std.testing.expectEqual(ScreenAngle.deg180, orient.angle);
    orient.setLocked(true);
    try std.testing.expect(!orient.updateFromAccelMg(-980, 0));
    try std.testing.expectEqual(ScreenAngle.deg180, orient.angle);
}

test "hall cover controller handles u64 timestamp saturation and extreme bounce storms" {
    var home = launcher_app.LauncherApp.init();
    var hall = HallCoverController{};
    hall.sleep_count = std.math.maxInt(u32);
    hall.wake_count = std.math.maxInt(u32);

    const near_max = std.math.maxInt(u64) - 20;
    try std.testing.expectEqual(CoverAction.enter_sleep, hall.onHallSensor(&home, true, near_max));
    try std.testing.expectEqual(std.math.maxInt(u32), hall.sleep_count);
    // Still inside debounce window even at maxInt(u64) without overflow.
    try std.testing.expectEqual(CoverAction.none, hall.onHallSensor(&home, false, std.math.maxInt(u64) - 1));
    try std.testing.expect(hall.asleep);
}

test "launcher touch preserves e2e_boot DAP center, launches hero book card, and handles now-playing bar" {
    var home = launcher_app.LauncherApp.init();

    // Exact emu/e2e_boot.zig screen tap (797, 182) -> viewport (797, 142) launches DAP.
    try std.testing.expectEqual(HitResult.core_card_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 797,
        .y = 142,
    }));
    const e2e_dap = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dap", e2e_dap);

    // Tapping Currently Reading hero card (when no .fwapp apps exist) launches reader.
    try std.testing.expectEqual(HitResult.hero_book_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 340,
        .y = 810,
    }));
    const hero_reader = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("reader", hero_reader);

    // Tapping appended Files tile launches Files app.
    try std.testing.expectEqual(HitResult.core_card_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 916,
    }));
    const files_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("files", files_intent);

    // Tapping bottom Now Playing mini-bar launches DAP.
    try std.testing.expectEqual(HitResult.now_playing_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 1352,
    }));
    const bar_dap = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dap", bar_dap);

    // QuickShade Clean Refresh tile + header close pill + long-press on Wi-Fi, Bluetooth, Audio Route, and Frontlight.
    const lo = layout.Layout.computeDefault(1072, 1408);
    home.handleAction(.shade_open);
    const cr = cleanRefreshTileRect(&lo);
    const cp = shadeClosePillRect(&lo);
    try std.testing.expect(!cp.isEmpty() and cr.intersect(cp).isEmpty());
    try std.testing.expectEqual(HitResult.shade_clean_refresh_tile, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = cr.x + cr.w / 2,
        .y = cr.y + cr.h / 2,
    }));
    try std.testing.expect(home.shade.consumeManualRefresh());
    try std.testing.expectEqual(HitResult.shade_closed, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = cp.x + cp.w / 2,
        .y = cp.y + cp.h / 2,
    }));
    try std.testing.expect(!home.shade.open);

    const lp_cases = [_]struct { r: layout.Rect, expected: launcher_app.SettingsSection }{
        .{ .r = lo.shade_toggles[0], .expected = .wifi },
        .{ .r = lo.shade_toggles[1], .expected = .bluetooth },
        .{ .r = lo.shade_toggles[2], .expected = .audio_route },
        .{ .r = lo.shade_toggles[3], .expected = .frontlight },
        .{ .r = lo.shade_warm_row, .expected = .frontlight },
    };
    for (lp_cases) |tc| {
        home.handleAction(.shade_open);
        try std.testing.expectEqual(HitResult.shade_tile_open_settings, TouchController.handleTouch(&home, 1072, 1408, .{
            .kind = .long_press,
            .x = tc.r.x + tc.r.w / 2,
            .y = tc.r.y + tc.r.h / 2,
        }));
        try std.testing.expect(!home.shade.open);
        try std.testing.expectEqual(@as(?launcher_app.SettingsSection, tc.expected), home.consumePendingSettingsSection());
    }
}

test "launcher interaction supports frontlight presets, stacked Currently Reading with fwapps, mini-bar pause hitbox, and system overlay" {
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "chess.fwapp",
        .title = "Chess",
        .version = "1.0.0",
        .signature_verified = true,
    } });

    // Even with a .fwapp installed, Currently Reading compact hero card remains tappable.
    const lo = layout.Layout.computeDefault(1072, 1408);
    try std.testing.expect(!lo.hero_card_compact.isEmpty());
    try std.testing.expectEqual(HitResult.hero_book_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = lo.hero_card_compact.x + lo.hero_card_compact.w / 2,
        .y = lo.hero_card_compact.y + lo.hero_card_compact.h / 2,
    }));
    try std.testing.expectEqualStrings("reader", home.consumeLaunchIntent().?);

    // Mini-bar Pause/Play hitbox toggles playback without launching DAP!
    const HookCtx = struct { toggles: u32 = 0 };
    var hctx = HookCtx{};
    home.attachAudioPlayPauseHook(.{
        .ctx = &hctx,
        .toggle_play_pause_fn = struct {
            fn f(raw: ?*anyopaque) void {
                const c: *HookCtx = @ptrCast(@alignCast(raw.?));
                c.toggles += 1;
            }
        }.f,
    });
    home.syncAudioStatus(.{ .playing = true, .title = "Kind of Blue", .artist = "Miles Davis" });
    try std.testing.expectEqual(HitResult.now_playing_play_pause, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = lo.mini_bar_play_pause.x + lo.mini_bar_play_pause.w / 2,
        .y = lo.mini_bar_play_pause.y + lo.mini_bar_play_pause.h / 2,
    }));
    try std.testing.expect(!home.live_audio.playing);
    try std.testing.expectEqual(@as(u32, 1), hctx.toggles);
    try std.testing.expect(home.consumeLaunchIntent() == null);

    // Tapping again resumes playback from paused state.
    try std.testing.expectEqual(HitResult.now_playing_play_pause, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = lo.mini_bar_play_pause.x + lo.mini_bar_play_pause.w / 2,
        .y = lo.mini_bar_play_pause.y + lo.mini_bar_play_pause.h / 2,
    }));
    try std.testing.expect(home.live_audio.playing);

    // QuickShade overlay routing + 4 frontlight preset pills (Off, Night, Reading, Daylight).
    try std.testing.expectEqual(HitResult.none, TouchController.handleOverlayTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 500,
        .y = 500,
    }));
    try std.testing.expectEqual(HitResult.shade_opened, TouchController.handleOverlayTouch(&home, 1072, 1408, .{
        .kind = .swipe_down,
        .x = 500,
        .y = 30,
    }));
    try std.testing.expect(home.shade.open);
    // Tap "Night" preset (index 1 -> warm 45, cool 5)
    const night_r = lo.shade_presets[1];
    try std.testing.expectEqual(HitResult.shade_preset_pill, TouchController.handleOverlayTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = night_r.x + night_r.w / 2,
        .y = night_r.y + night_r.h / 2,
    }));
    try std.testing.expectEqual(@as(u8, 45), home.shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 5), home.shade.frontlight_cool_pct);
    // Tap "Off" preset (index 0 -> 0, 0)
    const off_r = lo.shade_presets[0];
    try std.testing.expectEqual(HitResult.shade_preset_pill, TouchController.handleOverlayTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = off_r.x + off_r.w / 2,
        .y = off_r.y + off_r.h / 2,
    }));
    try std.testing.expectEqual(@as(u8, 0), home.shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 0), home.shade.frontlight_cool_pct);
}

test "QuickShade 1-tap MIC MUTE tile toggles shade.mic_muted cleanly without overlapping frozen tiles" {
    var app = launcher_app.LauncherApp.init();
    app.handleAction(.shade_open);
    const lo = layout.Layout.computeDefault(1072, 1408);
    const mr = micMuteTileRect(&lo);
    try std.testing.expect(!mr.isEmpty());
    try std.testing.expect(mr.intersect(cleanRefreshTileRect(&lo)).isEmpty());
    try std.testing.expect(mr.intersect(shadeClosePillRect(&lo)).isEmpty());

    const hit = TouchController.handleOverlayTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = mr.x + mr.w / 2,
        .y = mr.y + mr.h / 2,
    });
    try std.testing.expectEqual(HitResult.shade_mic_mute_tile, hit);
    try std.testing.expect(app.shade.mic_muted);
}

test "QuickShade overlay touch triggers Hold Lock and inline media/volume controls without closing app" {
    var app = launcher_app.LauncherApp.init();
    app.handleAction(.shade_open);
    const lo = layout.Layout.computeDefault(1072, 1408);
    const hr = holdLockTileRect(&lo);
    try std.testing.expect(!hr.isEmpty());
    try std.testing.expectEqual(HitResult.shade_hold_lock_tile, TouchController.handleOverlayTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = hr.x + hr.w / 2,
        .y = hr.y + hr.h / 2,
    }));
    try std.testing.expect(app.shade.pocket_hold_enabled);
    try std.testing.expectEqual(@as(?bool, true), app.shade.consumePendingPocketHold());

    try std.testing.expectEqual(HitResult.shade_audio_play_pause, TouchController.handleOverlayTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.shade_media_play.x + lo.shade_media_play.w / 2,
        .y = lo.shade_media_play.y + lo.shade_media_play.h / 2,
    }));
    try std.testing.expect(app.live_audio.playing);
    try std.testing.expectEqual(launcher_app.ShadeAudioCmd.toggle_play_pause, app.shade.consumePendingAudioCmd());

    const vol0 = app.live_audio.volume_half_db;
    try std.testing.expectEqual(HitResult.shade_volume_up, TouchController.handleOverlayTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.shade_vol_up.x + lo.shade_vol_up.w / 2,
        .y = lo.shade_vol_up.y + lo.shade_vol_up.h / 2,
    }));
    try std.testing.expectEqual(vol0 + 2, app.live_audio.volume_half_db);
    try std.testing.expectEqual(launcher_app.ShadeAudioCmd.volume_up, app.shade.consumePendingAudioCmd());
}
