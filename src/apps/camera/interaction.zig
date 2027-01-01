//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap touch hit-testing, pinch-zoom preview hook, and
//! `fw_drv_camera` ISP/AE/JPEG contract adapter for the first-party rear Camera
//! app (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 + TPS61052).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cam_app = @import("app.zig");
const cam_layout = @import("layout.zig");
const cam_sensor = @import("sensor.zig");

pub const TouchKind = enum(u8) { tap, drag, swipe_left, swipe_right, pinch };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16 = 0,
    y: u16 = 0,
    scale_permille: u16 = 1000,
    timestamp_s: u64 = 0,
};

pub const HitResult = enum(u8) {
    none,
    hud_home,
    hud_preview_cycle,
    hud_ev_step,
    vf_ev_slider,
    vf_spec_cycle,
    viewfinder_af_roi,
    deck_gallery,
    deck_shutter,
    deck_flash,
    gallery_swipe,
    gallery_thumb,
    modal_cancel,
    modal_confirm_delete,
    pinch_zoom,
    filter_select,
    gallery_back,
    gallery_delete_btn,
    vf_zoom_cycle,
    vf_toggle_hist,
    vf_toggle_grid,
    vf_toggle_timer,
    vf_standby_wake,
    gallery_prev_btn,
    gallery_next_btn,
    gallery_strip_prev,
    gallery_strip_next,
    gallery_retry,
    gallery_tool_zoom,
    gallery_tool_rotate,
    gallery_tool_wb,
    gallery_tool_ocr,
    gallery_tool_rename,
    gallery_tool_note,
    gallery_pan,
    gallery_rename_key,
};

/// Digital pinch-zoom preview state (1.0x .. 4.0x in permille units).
pub const PreviewZoom = struct {
    pub const min_permille: u16 = 1000;
    pub const max_permille: u16 = 4000;

    zoom_permille: u16 = min_permille,

    pub fn applyPinch(self: *PreviewZoom, delta_scale_permille: u16) u16 {
        const scaled: u32 = (@as(u32, self.zoom_permille) * @max(delta_scale_permille, 100)) / 1000;
        self.zoom_permille = @intCast(std.math.clamp(scaled, min_permille, max_permille));
        return self.zoom_permille;
    }

    pub fn reset(self: *PreviewZoom) void {
        self.zoom_permille = min_permille;
    }

    /// Computes centered sensor crop rectangle for the active digital zoom level.
    pub fn cropRect(self: *const PreviewZoom, full_w: u16, full_h: u16) struct { x: u16, y: u16, w: u16, h: u16 } {
        const z: u32 = std.math.clamp(self.zoom_permille, min_permille, max_permille);
        const min_w: u32 = @min(full_w, 64);
        const min_h: u32 = @min(full_h, 64);
        const cw: u16 = @intCast(@min(@max((@as(u32, full_w) * 1000) / z, min_w), full_w));
        const ch: u16 = @intCast(@min(@max((@as(u32, full_h) * 1000) / z, min_h), full_h));
        const aligned_w: u16 = cw & ~@as(u16, 1);
        const aligned_h: u16 = ch & ~@as(u16, 1);
        return .{
            .x = (full_w -| aligned_w) / 2,
            .y = (full_h -| aligned_h) / 2,
            .w = aligned_w,
            .h = aligned_h,
        };
    }
};

/// Pixel-accurate touch hit-tester powered strictly by `src/apps/camera/layout.zig`.
pub const TouchController = struct {
    pub fn handleTouch(
        app: *cam_app.CameraApp,
        zoom: *PreviewZoom,
        vw: u16,
        vh: u16,
        input: TouchInput,
    ) HitResult {
        if (vw == 0 or vh == 0) return .none;
        const theme: *const ui_gfx.Theme = &ui_gfx.Theme.epaper_light;
        const lo = cam_layout.Layout.compute(vw, vh, theme);
        return switch (app.screen) {
            .viewfinder => handleViewfinder(app, zoom, &lo, input),
            .gallery => handleGallery(app, &lo, input),
        };
    }

    fn handleViewfinder(
        app: *cam_app.CameraApp,
        zoom: *PreviewZoom,
        lo: *const cam_layout.Layout,
        input: TouchInput,
    ) HitResult {
        if (input.kind == .pinch) {
            const z = zoom.applyPinch(input.scale_permille);
            app.handleAction(.{ .set_zoom_permille = z });
            return .pinch_zoom;
        }
        const px: i32 = input.x;
        const py: i32 = input.y;

        // Interactive -2..+2 EV scale slider (accepts both tap and drag, before viewfinder AF ROI).
        if ((input.kind == .tap or input.kind == .drag) and !lo.vf_ev_scale.isEmpty() and lo.vf_ev_scale.contains(px, py)) {
            const rail = lo.vf_ev_scale.insetXY(10, 0).splitLeft(46).rest.splitRight(28).rest.insetXY(6, 0);
            if (rail.w > 0) {
                const rel: i32 = @intCast(std.math.clamp(px - @as(i32, rail.x), 0, @as(i32, rail.w)));
                const span: i32 = @as(i32, cam_sensor.ev_max_thirds) - cam_sensor.ev_min_thirds;
                const step: i32 = @divTrunc(rel * span + @as(i32, rail.w / 2), @as(i32, rail.w));
                app.handleAction(.{ .ev_set = @intCast(cam_sensor.ev_min_thirds + step) });
                return .vf_ev_slider;
            }
        }
        if (input.kind != .tap) return .none;

        // Top HUD bar: Home (left), Preview mode pill only (mid-left), EV cycle (right)
        if (lo.hud_home_hit.contains(px, py)) {
            app.handleAction(.exit_camera);
            return .hud_home;
        }
        if (lo.hud_ev_hit.contains(px, py)) {
            app.handleAction(.ev_cycle);
            return .hud_ev_step;
        }
        if (!lo.hud_preview_hit.isEmpty() and lo.hud_preview_hit.contains(px, py)) {
            app.handleAction(.cycle_preview_mode);
            return .hud_preview_cycle;
        }

        // Viewfinder interactive toggles: Histogram, Grid, Self-Timer, Zoom, Resolution
        if (!lo.vf_toggle_hist.isEmpty() and lo.vf_toggle_hist.contains(px, py)) {
            app.handleAction(.toggle_histogram);
            return .vf_toggle_hist;
        }
        if (!lo.vf_toggle_grid.isEmpty() and lo.vf_toggle_grid.contains(px, py)) {
            app.handleAction(.cycle_grid_mode);
            return .vf_toggle_grid;
        }
        if (!lo.vf_toggle_timer.isEmpty() and lo.vf_toggle_timer.contains(px, py)) {
            app.handleAction(.cycle_self_timer);
            return .vf_toggle_timer;
        }
        if (!lo.vf_zoom_pill.isEmpty() and lo.vf_zoom_pill.contains(px, py)) {
            app.handleAction(.cycle_zoom);
            zoom.zoom_permille = app.zoom_permille;
            return .vf_zoom_cycle;
        }
        if (!lo.vf_spec_badge.isEmpty() and lo.vf_spec_badge.contains(px, py)) {
            app.handleAction(.cycle_resolution);
            return .vf_spec_cycle;
        }

        // Standby / Cooldown Wake & Retry button
        if (!app.has_preview) {
            if ((!lo.vf_standby_wake_btn.isEmpty() and lo.vf_standby_wake_btn.contains(px, py)) or
                (app.burst_cooldown_active and lo.viewfinder.contains(px, py)))
            {
                app.handleAction(.wake_standby);
                return .vf_standby_wake;
            }
        }

        // Bottom control deck: Gallery (left), Flash (right, only when visible), Shutter (center)
        if (lo.deck_gallery_hit.contains(px, py)) {
            app.handleAction(.open_gallery);
            return .deck_gallery;
        }
        if (!lo.deck_flash_hit.isEmpty() and lo.deck_flash_hit.contains(px, py)) {
            app.handleAction(.cycle_flash_mode);
            return .deck_flash;
        }
        if (lo.deck_shutter_hit.contains(px, py)) {
            app.handleAction(.{ .shutter_press = input.timestamp_s });
            return .deck_shutter;
        }

        // Monochrome filter pill strip (STD, HI-CON, YELLOW, RED, DOC)
        if (lo.filter_bar.contains(px, py)) {
            const filters = [_]cam_sensor.MonoFilter{ .standard, .high_contrast, .yellow, .red, .document };
            for (lo.filter_pills, 0..) |pill_r, idx| {
                if (pill_r.contains(px, py)) {
                    app.handleAction(.{ .set_mono_filter = filters[idx] });
                    return .filter_select;
                }
            }
            return .none;
        }

        // Full-bleed viewfinder tap-to-focus ROI
        if (lo.viewfinder.contains(px, py)) {
            const x_pct: u8 = @intCast(@min((@as(u32, input.x - lo.viewfinder.x) * 100) / lo.viewfinder.w, 100));
            const y_pct: u8 = @intCast(@min((@as(u32, input.y - lo.viewfinder.y) * 100) / lo.viewfinder.h, 100));
            app.handleAction(.{ .tap_focus = .{ .x_pct = x_pct, .y_pct = y_pct } });
            return .viewfinder_af_roi;
        }
        return .none;
    }

    fn handleGallery(app: *cam_app.CameraApp, lo: *const cam_layout.Layout, input: TouchInput) HitResult {
        const px: i32 = input.x;
        const py: i32 = input.y;

        // Interactive rename keyboard modal intercepts all taps when open
        if (app.gal_rename_open) {
            if (input.kind != .tap) return .none;
            const kbd_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(lo.root.w, lo.root.h);
            if (!kbd_bounds.contains(px, py)) {
                app.handleAction(.gallery_cancel_rename);
                return .modal_cancel;
            }
            const kres = app.gal_rename_kbd.handleTouchAt(kbd_bounds, px, py);
            switch (kres) {
                .done => app.handleAction(.gallery_commit_rename),
                .cancelled => app.handleAction(.gallery_cancel_rename),
                .none => {},
                else => app.dirty_refresh = .fast_du,
            }
            return .gallery_rename_key;
        }

        // Two-step delete modal intercepts all taps when active; tapping outside backdrop cancels cleanly.
        if (app.gal.delete_confirm_pending) {
            if (input.kind != .tap) return .none;
            if (lo.gal_modal_cancel.contains(px, py)) {
                app.handleAction(.gallery_cancel_delete);
                return .modal_cancel;
            }
            if (lo.gal_modal_confirm.contains(px, py)) {
                app.handleAction(.gallery_confirm_delete);
                return .modal_confirm_delete;
            }
            if (!lo.gal_modal.contains(px, py)) {
                app.handleAction(.gallery_cancel_delete);
                return .modal_cancel;
            }
            return .none;
        }

        // Pinch-to-zoom in Gallery (1.0x..4.0x)
        if (input.kind == .pinch) {
            const cur: u32 = app.gal_zoom_permille;
            const next_z: u16 = @intCast(std.math.clamp((cur * @max(input.scale_permille, 100)) / 1000, 1000, 4000));
            app.handleAction(.{ .gallery_zoom_set = next_z });
            return .pinch_zoom;
        }

        // Drag-to-pan in Gallery when zoomed in
        if (input.kind == .drag and app.gal_zoom_permille > 1000 and lo.gal_photo_card.contains(px, py)) {
            const cx: i32 = @as(i32, lo.gal_photo_card.x) + @as(i32, lo.gal_photo_card.w / 2);
            const cy: i32 = @as(i32, lo.gal_photo_card.y) + @as(i32, lo.gal_photo_card.h / 2);
            const dx: i16 = @intCast(std.math.clamp(@divTrunc(px - cx, 8), -64, 64));
            const dy: i16 = @intCast(std.math.clamp(@divTrunc(py - cy, 8), -64, 64));
            app.handleAction(.{ .gallery_pan = .{ .dx = dx, .dy = dy } });
            return .gallery_pan;
        }

        if (input.kind == .swipe_left) {
            app.handleAction(.gallery_next);
            return .gallery_swipe;
        }
        if (input.kind == .swipe_right) {
            app.handleAction(.gallery_prev);
            return .gallery_swipe;
        }
        if (input.kind == .tap) {
            if (lo.gal_back_hit.contains(px, py)) {
                app.handleAction(.open_viewfinder);
                return .gallery_back;
            }
            if (lo.gal_delete_hit.contains(px, py) and app.gal.count > 0) {
                app.handleAction(.gallery_request_delete);
                return .gallery_delete_btn;
            }
            // Explicit Prev / Next photo buttons
            if (app.gal.totalCount() > 1 and !lo.gal_prev_btn.isEmpty() and lo.gal_prev_btn.contains(px, py)) {
                app.handleAction(.gallery_prev);
                return .gallery_prev_btn;
            }
            if (app.gal.totalCount() > 1 and !lo.gal_next_btn.isEmpty() and lo.gal_next_btn.contains(px, py)) {
                app.handleAction(.gallery_next);
                return .gallery_next_btn;
            }
            // Explicit Retry button when photo load failed
            if (app.gal.viewer_load_failed and !lo.gal_retry_btn.isEmpty() and lo.gal_retry_btn.contains(px, py)) {
                app.handleAction(.gallery_retry_load);
                return .gallery_retry;
            }
            // Gallery review tools bar: Zoom, Rotate, WB, OCR, Rename, Note
            if (app.gal.count > 0 and !lo.gal_toolbar.isEmpty() and lo.gal_toolbar.contains(px, py)) {
                const tool_hits = [_]HitResult{
                    .gallery_tool_zoom,
                    .gallery_tool_rotate,
                    .gallery_tool_wb,
                    .gallery_tool_ocr,
                    .gallery_tool_rename,
                    .gallery_tool_note,
                };
                for (lo.gal_tool_pills, 0..) |pr, idx| {
                    if (!pr.isEmpty() and pr.contains(px, py)) {
                        switch (idx) {
                            0 => app.handleAction(.gallery_zoom_cycle),
                            1 => app.handleAction(.gallery_rotate_90),
                            2 => app.handleAction(.gallery_toggle_whiteboard),
                            3 => app.handleAction(.gallery_run_ocr),
                            4 => app.handleAction(.gallery_open_rename),
                            5 => app.handleAction(.gallery_attach_note),
                            else => {},
                        }
                        return tool_hits[idx];
                    }
                }
            }
            // Sliding filmstrip arrows `<` / `>`
            if (app.gal.count > 0 and !lo.gal_strip_prev.isEmpty() and lo.gal_strip_prev.contains(px, py)) {
                app.handleAction(.gallery_strip_prev);
                return .gallery_strip_prev;
            }
            if (app.gal.count > 0 and !lo.gal_strip_next.isEmpty() and lo.gal_strip_next.contains(px, py)) {
                app.handleAction(.gallery_strip_next);
                return .gallery_strip_next;
            }
            // Sliding filmstrip thumbnails indexed relative to filmstrip_offset
            for (lo.gal_thumbs[0..lo.gal_thumb_count], 0..) |tr, idx| {
                const entry_idx = app.gal.filmstrip_offset + idx;
                if (entry_idx < app.gal.count and tr.contains(px, py)) {
                    app.handleAction(.{ .gallery_select = entry_idx });
                    return .gallery_thumb;
                }
            }
            // Main photo card: double-tap toggles 1x <-> 2x zoom; single tap reloads/selects
            if (app.gal.count > 0 and lo.gal_photo_card.contains(px, py)) {
                const dt = input.timestamp_s -| app.gal_last_tap_ms;
                const dx = if (input.x >= app.gal_last_tap_x) input.x - app.gal_last_tap_x else app.gal_last_tap_x - input.x;
                const dy = if (input.y >= app.gal_last_tap_y) input.y - app.gal_last_tap_y else app.gal_last_tap_y - input.y;
                const is_dbl = (app.gal_last_tap_ms != 0) and (dt <= 1) and (dx <= 48) and (dy <= 48);
                app.gal_last_tap_ms = if (input.timestamp_s == 0) 1 else input.timestamp_s;
                app.gal_last_tap_x = input.x;
                app.gal_last_tap_y = input.y;
                if (is_dbl) {
                    app.handleAction(.{ .gallery_zoom_set = if (app.gal_zoom_permille > 1000) 1000 else 2000 });
                    return .pinch_zoom;
                }
                app.handleAction(.{ .gallery_select = app.gal.selected_index });
                return .gallery_thumb;
            }
        }
        return .none;
    }
};

pub const JpegCaptureMeta = struct {
    width: u16,
    height: u16,
    quality_pct: u8 = 88,
    ev_thirds: i8 = 0,
    exposure_lines: u16 = 400,
    ana_gain_milli: u32 = 1000,
    vcm_dac_code: u10 = 512,
    flash_fired: bool = false,
};

/// Typed ISP/AE/JPEG contract adapter for `fw_drv_camera.Imx708`.
pub fn IspAeAdapter(comptime CamDrv: type) type {
    return struct {
        /// Computes a monotonic `Imx708.AeUpdate` from scene luma (0..255) and EV bias thirds.
        pub fn computeAeUpdate(scene_luma: u8, ev_thirds: i8) CamDrv.imx708.AeUpdate {
            const base_lines: i32 = if (scene_luma < 40)
                1200
            else if (scene_luma < 100)
                600
            else
                250;
            // Each +1/3 EV increases exposure by ~26% (factor 5/4 approximation, zero float).
            var lines: i32 = base_lines;
            var steps = std.math.clamp(ev_thirds, cam_sensor.ev_min_thirds, cam_sensor.ev_max_thirds);
            while (steps > 0) : (steps -= 1) {
                lines = @divTrunc(lines * 5, 4);
            }
            while (steps < 0) : (steps += 1) {
                lines = @divTrunc(lines * 4, 5);
            }
            const clamped_lines: u16 = @intCast(std.math.clamp(lines, 16, 4096));
            const ana_gain_milli: u32 = if (scene_luma < 40) 4000 else if (scene_luma < 100) 2000 else 1000;
            return .{
                .exposure_lines = clamped_lines,
                .ana_gain_milli = ana_gain_milli,
            };
        }

        pub fn applyAeAndBuildMeta(
            app: *const cam_app.CameraApp,
            sensor: *CamDrv.Imx708,
            scene_luma: u8,
        ) !JpegCaptureMeta {
            const ae = computeAeUpdate(scene_luma, app.sensor_ctrl.ev_thirds);
            try sensor.applyAeUpdate(ae);
            return .{
                .width = app.sensor_ctrl.resolution.width(),
                .height = app.sensor_ctrl.resolution.height(),
                .ev_thirds = app.sensor_ctrl.ev_thirds,
                .exposure_lines = ae.exposure_lines,
                .ana_gain_milli = ae.ana_gain_milli,
                .vcm_dac_code = app.sensor_ctrl.vcm_dac_code,
                .flash_fired = app.sensor_ctrl.flash.strobe_active or app.sensor_ctrl.flash.torch_active,
            };
        }
    };
}

fn testInteractionSinkWrite(_: ?*anyopaque, req: @import("gallery.zig").CaptureRequest) @import("gallery.zig").CaptureError!u32 {
    return req.resolution.estimatedJpegKb();
}

const TestInteractionHooks = struct {
    load_calls: u32 = 0,
    delete_calls: u32 = 0,
    next_free_kb: u32 = 512_000,

    fn loadPhoto(raw: ?*anyopaque, _: []const u8, dst: []u8) anyerror!@import("gallery.zig").PhotoPixels {
        const self: *TestInteractionHooks = @ptrCast(@alignCast(raw orelse return error.IoFailed));
        self.load_calls += 1;
        const n: usize = 16 * 12;
        if (dst.len < n) return error.BufferTooSmall;
        @memset(dst[0..n], 0x80);
        return .{ .pixels = dst[0..n], .width = 16, .height = 12 };
    }

    fn deletePhoto(raw: ?*anyopaque, _: []const u8) anyerror!u32 {
        const self: *TestInteractionHooks = @ptrCast(@alignCast(raw orelse return error.IoFailed));
        self.delete_calls += 1;
        return self.next_free_kb;
    }
};

test "camera interaction maps tap-to-focus ROI, deck shutter/flash/gallery, pinch zoom, and delete modal" {
    var cam = cam_app.CameraApp.init();
    var zoom = PreviewZoom{};
    var hooks = TestInteractionHooks{};
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testInteractionSinkWrite });
    cam.attachPhotoLoader(.{ .ctx = @ptrCast(&hooks), .load_photo_fn = TestInteractionHooks.loadPhoto });
    cam.attachPhotoDelete(.{ .ctx = @ptrCast(&hooks), .delete_photo_fn = TestInteractionHooks.deletePhoto });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();

    // Tap center of viewfinder -> AF ROI ~50%, 50%
    try std.testing.expectEqual(HitResult.viewfinder_af_roi, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 670,
    }));
    try std.testing.expectEqual(cam_sensor.AfState.scanning, cam.sensor_ctrl.af_state);
    try std.testing.expect(cam.sensor_ctrl.af_roi.x_pct >= 45 and cam.sensor_ctrl.af_roi.x_pct <= 55);

    // Pinch 2.0x -> crop rectangle halves width & height cleanly.
    try std.testing.expectEqual(HitResult.pinch_zoom, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .pinch,
        .scale_permille = 2000,
    }));
    const crop = zoom.cropRect(2304, 1296);
    try std.testing.expectEqual(@as(u16, 1152), crop.w);
    try std.testing.expectEqual(@as(u16, 648), crop.h);

    // Deck shutter saves photo, deck gallery opens gallery, modal confirm deletes it.
    try std.testing.expectEqual(HitResult.deck_shutter, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 1340,
        .timestamp_s = 123,
    }));
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);

    // Filter pill strip tap selects monochrome filters cleanly.
    try std.testing.expectEqual(HitResult.filter_select, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 400,
        .y = 1235,
    }));
    try std.testing.expectEqual(cam_sensor.MonoFilter.high_contrast, cam.sensor_ctrl.mono_filter);
    try std.testing.expectEqual(HitResult.filter_select, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 800,
        .y = 1235,
    }));
    try std.testing.expectEqual(cam_sensor.MonoFilter.red, cam.sensor_ctrl.mono_filter);

    try std.testing.expectEqual(HitResult.deck_gallery, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 100,
        .y = 1340,
    }));
    try std.testing.expectEqual(cam_app.Screen.gallery, cam.screen);
    try std.testing.expect(hooks.load_calls >= 1);
    try std.testing.expect(cam.gal.viewerPixels() != null);

    // Tapping filmstrip thumbnail triggers PhotoLoaderHook for selected photo.
    const loads_before = hooks.load_calls;
    try std.testing.expectEqual(HitResult.gallery_thumb, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 100,
        .y = 1230,
    }));
    try std.testing.expectEqual(loads_before + 1, hooks.load_calls);

    // Gallery top-right DELETE button opens delete modal; top-left BACK returns to viewfinder.
    try std.testing.expectEqual(HitResult.gallery_delete_btn, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 960,
        .y = 32,
    }));
    try std.testing.expect(cam.gal.delete_confirm_pending);
    // Delete button at right side of centered 620x220 modal.
    try std.testing.expectEqual(HitResult.modal_confirm_delete, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 700,
        .y = 740,
    }));
    try std.testing.expectEqual(@as(u32, 1), hooks.delete_calls);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);
    try std.testing.expect(cam.gal.viewerPixels() == null);

    try std.testing.expectEqual(HitResult.gallery_back, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 80,
        .y = 32,
    }));
    try std.testing.expectEqual(cam_app.Screen.viewfinder, cam.screen);
}

test "camera interaction fault injection: zero zoom_permille, tiny frames, maxInt(u16) touch, and extreme EV AE bounds" {
    // Corrupt zero zoom_permille must not divide by zero, and crop never exceeds full_w/full_h.
    const bad_zoom = PreviewZoom{ .zoom_permille = 0 };
    const c_zero = bad_zoom.cropRect(0, 0);
    try std.testing.expectEqual(@as(u16, 0), c_zero.w);
    try std.testing.expectEqual(@as(u16, 0), c_zero.h);

    const c_small = bad_zoom.cropRect(33, 19);
    try std.testing.expect(c_small.w <= 33 and (c_small.w & 1) == 0);
    try std.testing.expect(c_small.h <= 19 and (c_small.h & 1) == 0);

    // Extreme OOB touch coordinates must not panic on u16 addition.
    var cam = cam_app.CameraApp.init();
    var zoom = PreviewZoom{};
    cam.onEnter();
    _ = TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{ .kind = .tap, .x = std.math.maxInt(u16), .y = std.math.maxInt(u16) });
    _ = TouchController.handleTouch(&cam, &zoom, 0, 0, .{ .kind = .tap, .x = 10, .y = 10 });

    // Extreme EV thirds (+127 / -128) clamp cleanly without i32 overflow in IspAeAdapter.
    const FakeDrv = struct {
        pub const imx708 = struct {
            pub const AeUpdate = struct { exposure_lines: u16, ana_gain_milli: u32 };
        };
    };
    const Ae = IspAeAdapter(FakeDrv);
    const ae_hi = Ae.computeAeUpdate(10, std.math.maxInt(i8));
    const ae_lo = Ae.computeAeUpdate(250, std.math.minInt(i8));
    try std.testing.expect(ae_hi.exposure_lines <= 4096 and ae_hi.exposure_lines >= 16);
    try std.testing.expect(ae_lo.exposure_lines <= 4096 and ae_lo.exposure_lines >= 16);
    try std.testing.expect(ae_hi.exposure_lines > ae_lo.exposure_lines);
}

test "RA8FW-2597/2598/2650/2445: zoom pill, toggles, standby wake, backdrop modal dismiss, sliding strip & retry" {
    var cam = cam_app.CameraApp.init();
    var zoom = PreviewZoom{};
    var hooks = TestInteractionHooks{};
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testInteractionSinkWrite });
    cam.attachPhotoLoader(.{ .ctx = @ptrCast(&hooks), .load_photo_fn = TestInteractionHooks.loadPhoto });
    cam.attachPhotoDelete(.{ .ctx = @ptrCast(&hooks), .delete_photo_fn = TestInteractionHooks.deletePhoto });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();

    const lo = cam_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);

    // Tapping read-only exposure telemetry must NOT cycle preview mode (RA8FW-2597).
    const pm_before = cam.sensor_ctrl.preview_mode;
    try std.testing.expectEqual(HitResult.none, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.hud_exposure.x + 20,
        .y = lo.hud_exposure.y + 20,
    }));
    try std.testing.expectEqual(pm_before, cam.sensor_ctrl.preview_mode);

    // Tapping interactive preview pill DOES cycle preview mode.
    try std.testing.expectEqual(HitResult.hud_preview_cycle, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.hud_preview_pill.x + 20,
        .y = lo.hud_preview_pill.y + 20,
    }));
    try std.testing.expect(cam.sensor_ctrl.preview_mode != pm_before);

    // Zoom pill cycles 1x -> 2x -> 4x and syncs PreviewZoom + CameraApp.zoom_permille.
    try std.testing.expectEqual(HitResult.vf_zoom_cycle, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.vf_zoom_pill.x + 20,
        .y = lo.vf_zoom_pill.y + 12,
    }));
    try std.testing.expectEqual(@as(u16, 2000), cam.zoom_permille);
    try std.testing.expectEqual(@as(u16, 2000), zoom.zoom_permille);

    // Histogram, Grid, Self-Timer toggles work via touch.
    try std.testing.expectEqual(HitResult.vf_toggle_hist, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.vf_toggle_hist.x + 12,
        .y = lo.vf_toggle_hist.y + 12,
    }));
    try std.testing.expect(!cam.show_histogram);
    try std.testing.expectEqual(HitResult.vf_toggle_grid, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.vf_toggle_grid.x + 12,
        .y = lo.vf_toggle_grid.y + 12,
    }));
    try std.testing.expectEqual(cam_app.GridMode.document_frame, cam.grid_mode);
    try std.testing.expectEqual(HitResult.vf_toggle_timer, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.vf_toggle_timer.x + 12,
        .y = lo.vf_toggle_timer.y + 12,
    }));
    try std.testing.expectEqual(cam_app.SelfTimerMode.sec_3, cam.self_timer);
    cam.self_timer = .off;

    // Standby Wake/Retry button resumes from burst cooldown.
    cam.handleAction(.{ .burst_cooldown = 4000 });
    try std.testing.expectEqual(HitResult.vf_standby_wake, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.vf_standby_wake_btn.x + 20,
        .y = lo.vf_standby_wake_btn.y + 12,
    }));
    try std.testing.expect(!cam.burst_cooldown_active);

    // Save 8 photos, open gallery, verify sliding filmstrip arrows, Prev/Next, pinch, and backdrop modal dismiss.
    for (0..8) |i| cam.handleAction(.{ .shutter_press = 100 + i });
    cam.handleAction(.open_gallery);
    try std.testing.expectEqual(@as(usize, 2), cam.gal.filmstrip_offset);

    try std.testing.expectEqual(HitResult.gallery_strip_prev, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.gal_strip_prev.x + 10,
        .y = lo.gal_strip_prev.y + 20,
    }));
    try std.testing.expectEqual(@as(usize, 1), cam.gal.filmstrip_offset);

    try std.testing.expectEqual(HitResult.pinch_zoom, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .pinch,
        .scale_permille = 2000,
    }));
    try std.testing.expectEqual(@as(u16, 2000), cam.gal_zoom_permille);

    // Delete modal backdrop tap dismisses modal cleanly.
    cam.handleAction(.gallery_request_delete);
    try std.testing.expect(cam.gal.delete_confirm_pending);
    try std.testing.expectEqual(HitResult.modal_cancel, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 10,
        .y = 10,
    }));
    try std.testing.expect(!cam.gal.delete_confirm_pending);

    // Explicit Retry button triggers reload on viewer_load_failed.
    cam.gal.viewer_load_failed = true;
    try std.testing.expectEqual(HitResult.gallery_retry, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = lo.gal_retry_btn.x + 20,
        .y = lo.gal_retry_btn.y + 12,
    }));
    try std.testing.expect(!cam.gal.viewer_load_failed);
}
