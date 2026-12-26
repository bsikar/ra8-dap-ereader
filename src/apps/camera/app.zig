//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party rear RPi Cam 3 (Sony IMX708 @ 0x1A + DW9807 VCM AF @ 0x0C +
//! TPS61052 @ 0x33) point-and-shoot Camera application controller combining
//! live grayscale E-Ink viewfinder, autofocus, EV/flash controls, SD capture
//! save, gallery browse/delete, and guaranteed safe rail shutdown on exit.

const std = @import("std");
const sensor = @import("sensor.zig");
const gallery = @import("gallery.zig");

pub const Screen = enum(u8) {
    viewfinder,
    gallery,
};

pub const StatusNotice = enum(u8) {
    none,
    saved_ok,
    sd_not_mounted,
    storage_full,
    gallery_full,
    flash_thermal_locked,
    camera_thermal_shutdown,
    photo_deleted,
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    ultra_a2,
    quality_gc16,
};

pub const Action = union(enum) {
    open_viewfinder,
    open_gallery,
    shutter_press: u64,
    tap_focus: struct { x_pct: u8, y_pct: u8 },
    af_complete: struct { locked: bool, score: u16, dac_code: u10 = 512 },
    ev_up,
    ev_down,
    cycle_flash_mode,
    cycle_preview_mode,
    set_mono_filter: sensor.MonoFilter,
    cycle_mono_filter,
    set_resolution: sensor.CaptureResolution,
    gallery_next,
    gallery_prev,
    gallery_request_delete,
    gallery_confirm_delete,
    gallery_cancel_delete,
    update_thermal: sensor.ThermalStatus,
    update_storage: gallery.StorageStatus,
    exit_camera,
};

pub const CameraApp = struct {
    pub const app_id: []const u8 = "camera";
    pub const app_title: []const u8 = "Camera";
    pub const preview_w: u16 = 160;
    pub const preview_h: u16 = 120;

    screen: Screen = .viewfinder,
    sensor_ctrl: sensor.SensorController = sensor.SensorController.init(),
    gal: gallery.Gallery = gallery.Gallery.init(),
    notice: StatusNotice = .none,
    dirty_refresh: RefreshHint = .quality_gc16,
    exit_requested: bool = false,
    active: bool = false,
    preview_luma: [preview_w * preview_h]u8 = @splat(0),
    has_preview: bool = false,

    pub fn init() CameraApp {
        return .{};
    }

    pub fn onEnter(self: *CameraApp) void {
        self.active = true;
        self.exit_requested = false;
        self.screen = .viewfinder;
        self.sensor_ctrl.powerUp() catch {
            self.notice = .camera_thermal_shutdown;
        };
        if (!self.has_preview) {
            self.synthesizePreviewFrame();
        }
        self.dirty_refresh = .quality_gc16;
    }

    /// Copies a live grayscale sensor preview frame into the bounded preview buffer.
    pub fn setPreviewFrame(self: *CameraApp, src: []const u8) void {
        const n = @min(src.len, self.preview_luma.len);
        @memcpy(self.preview_luma[0..n], src[0..n]);
        self.has_preview = (n == self.preview_luma.len);
        self.dirty_refresh = .fast_du;
    }

    /// Synthesizes a smooth Leica-monochrome alpine + sunlit pavilion preview scene
    /// (atmospheric sky gradient, aspect-compensated circular sun with soft halation,
    /// sub-pixel anti-aliased multi-layer ridges, architectural subject, and calm water).
    pub fn synthesizePreviewFrame(self: *CameraApp) void {
        const w: usize = preview_w;
        const h: usize = preview_h;
        for (0..h) |y| {
            const y16: i32 = @as(i32, @intCast(y)) * 16;
            const yi: i32 = @intCast(y);
            for (0..w) |x| {
                const xi: i32 = @intCast(x);

                // Sub-pixel (1/16 px) smooth alpine silhouettes (zero sawtooth or stairsteps)
                const far16 = ridgeFar16(xi);
                const mid16 = ridgeMid16(xi);
                const mid_slope16 = ridgeMid16(@min(xi + 2, @as(i32, @intCast(w - 1)))) -
                    ridgeMid16(@max(xi - 2, 0));
                const shore16: i32 = 84 * 16 + smoothPeak16(xi, 54, 72, 48);

                // 1. Luminous atmospheric sky layer (deeper zenith -> bright horizon)
                var sky_luma: i32 = 152 + @divTrunc(yi * 82, @max(@divTrunc(far16, 16), 24));
                const cloud_dy = yi - 17;
                if (cloud_dy > -9 and cloud_dy < 9) {
                    const cw = smoothPeak16(xi, 46, 52, 192);
                    sky_luma += @divTrunc(cw * (9 - @as(i32, @intCast(@abs(cloud_dy)))), 144);
                }
                // Aspect-compensated smooth circular sun disc + soft atmospheric halation
                // (160x120 -> 1072x1132 has y/x ~ 1.40, centered at x=96 clear of top-right histogram)
                const dx10: i32 = (xi - 96) * 10;
                const dy10: i32 = (yi - 22) * 14;
                const dist: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(dx10 * dx10 + dy10 * dy10))));
                if (dist <= 50) {
                    sky_luma = 254;
                } else if (dist < 84) {
                    const t = dist - 50;
                    const limb = 254 - @divTrunc(t * 36, 34);
                    sky_luma = @max(sky_luma, limb);
                } else if (dist < 340) {
                    const falloff = 340 - dist;
                    sky_luma += @divTrunc(falloff * falloff, 3000);
                }
                sky_luma = std.math.clamp(sky_luma, 0, 255);

                // 2. Distant misty mountain layer (atmospheric haze lightening toward valley)
                const far_depth = @max(y16 - far16, 0);
                const far_span = @max(mid16 - far16, 16);
                const far_luma: i32 = std.math.clamp(124 + @divTrunc(far_depth * 52, far_span), 0, 255);

                // 3. Midground alpine slope with smooth continuous directional sunlight shading
                const mid_depth = @max(y16 - mid16, 0);
                const mid_span = @max(shore16 - mid16, 16);
                const slope_shade: i32 = std.math.clamp(@divTrunc(mid_slope16 * 5, 4), -28, 28);
                const mid_luma: i32 = std.math.clamp(72 + @divTrunc(mid_depth * 34, mid_span) + slope_shade, 0, 255);

                // 4. Calm reflective lake foreground with soft solar shimmer column
                const dy_w = @max(y16 - shore16, 0);
                const w_span = @max(@as(i32, @intCast(h)) * 16 - shore16, 16);
                var lake_luma: i32 = 166 - @divTrunc(dy_w * 78, w_span);
                const sun_dx: i32 = @intCast(@abs(xi - 96));
                const refl_w = 10 + @divTrunc(dy_w, 32);
                if (sun_dx < refl_w) {
                    const num = refl_w - sun_dx;
                    const shimmer = @divTrunc(num * num * 48, @max(refl_w * refl_w, 1));
                    lake_luma += shimmer;
                }
                if (dy_w < 64) {
                    lake_luma -= @divTrunc((64 - dy_w) * 32, 64);
                }
                lake_luma = std.math.clamp(lake_luma, 0, 255);

                // Sub-pixel anti-aliased layer compositing (24 sub-pixel = 1.5 src px smooth AA edge)
                var luma: i32 = sky_luma;
                luma = blendLayer(luma, far_luma, y16 - far16, 24);
                luma = blendLayer(luma, mid_luma, y16 - mid16, 24);
                luma = blendLayer(luma, lake_luma, y16 - shore16, 20);

                // Sunlit minimalist lakeside architectural pavilion (lower-left golden third, AF target)
                if (xi >= 36 and xi <= 78 and yi >= 66 and yi <= 86) {
                    if (yi <= 68) {
                        // Cantilevered dark architectural roof slab
                        luma = 30;
                    } else if (xi < 60) {
                        // Bright sunlit concrete facade
                        luma = 224 - @divTrunc(yi - 68, 2);
                    } else {
                        // Shaded concrete return wall
                        luma = 106 - @divTrunc(yi - 68, 2);
                    }
                    if (xi == 36 or xi == 78 or xi == 60 or yi == 86) luma = 36;
                    // Wide horizontal modernist gallery windows (high-contrast AF target)
                    if (yi >= 73 and yi <= 80) {
                        if ((xi >= 41 and xi <= 55) or (xi >= 64 and xi <= 74)) luma = 28;
                    }
                } else if (xi >= 36 and xi <= 78 and yi > 86 and yi <= 102) {
                    // Soft inverted reflection of pavilion on calm water
                    const refl_tone: i32 = if (xi < 60) 174 else 92;
                    const fade = yi - 86;
                    luma = @divTrunc(refl_tone * (16 - fade) + luma * fade, 16);
                }

                self.preview_luma[y * w + x] = @intCast(std.math.clamp(luma, 0, 255));
            }
        }
        self.has_preview = true;
    }

    fn blendLayer(below: i32, above: i32, delta16: i32, feather16: i32) i32 {
        if (delta16 <= -feather16) return below;
        if (delta16 >= feather16) return above;
        const alpha: i32 = delta16 + feather16;
        const span: i32 = feather16 * 2;
        return @divTrunc(below * (span - alpha) + above * alpha, span);
    }

    fn ridgeFar16(x: i32) i32 {
        const p1 = smoothPeak16(x, 30, 52, 240);
        const p2 = smoothPeak16(x, 96, 62, 336);
        const p3 = smoothPeak16(x, 150, 48, 208);
        return std.math.clamp(58 * 16 - @max(@max(p1, p2), p3), 30 * 16, 60 * 16);
    }

    fn ridgeMid16(x: i32) i32 {
        const p1 = smoothPeak16(x, 14, 48, 224);
        const p2 = smoothPeak16(x, 76, 60, 272);
        const p3 = smoothPeak16(x, 136, 56, 256);
        return std.math.clamp(73 * 16 - @max(@max(p1, p2), p3), 48 * 16, 75 * 16);
    }

    fn smoothPeak16(x: i32, center: i32, half_width: i32, height16: i32) i32 {
        const d: i32 = @intCast(@abs(x - center));
        if (d >= half_width or half_width <= 0) return 0;
        const num: i64 = @as(i64, half_width) * half_width - @as(i64, d) * d;
        const den: i64 = @as(i64, half_width) * half_width;
        const q: i64 = @divTrunc(num * 256, den);
        return @intCast(@divTrunc(@as(i64, height16) * q * q, 65536));
    }

    /// Always cuts flash and powers down IMX708/DW9807 rails safely when backgrounded.
    pub fn onSuspend(self: *CameraApp) void {
        self.active = false;
        self.sensor_ctrl.safeShutdown();
    }

    pub fn onResume(self: *CameraApp) void {
        self.active = true;
        if (self.screen == .viewfinder) {
            self.sensor_ctrl.powerUp() catch {
                self.notice = .camera_thermal_shutdown;
            };
        }
        self.dirty_refresh = .quality_gc16;
    }

    pub fn deinit(self: *CameraApp) void {
        self.sensor_ctrl.safeShutdown();
        self.active = false;
    }

    pub fn handleAction(self: *CameraApp, action: Action) void {
        switch (action) {
            .open_viewfinder => {
                self.screen = .viewfinder;
                self.gal.cancelDelete();
                self.sensor_ctrl.powerUp() catch {
                    self.notice = .camera_thermal_shutdown;
                };
                self.dirty_refresh = .quality_gc16;
            },
            .open_gallery => {
                // Power down sensor rails while browsing saved photos to save power & heat.
                self.sensor_ctrl.safeShutdown();
                self.screen = .gallery;
                self.dirty_refresh = .quality_gc16;
            },
            .shutter_press => |timestamp_s| {
                if (self.screen != .viewfinder) return;
                if (!self.sensor_ctrl.beginCapture()) {
                    if (!self.sensor_ctrl.thermal.allowsCamera()) {
                        self.notice = .camera_thermal_shutdown;
                    }
                    return;
                }
                const flash_used = self.sensor_ctrl.flash.strobe_active or self.sensor_ctrl.flash.torch_active;
                const saved = self.gal.saveCapture(
                    self.sensor_ctrl.resolution,
                    self.sensor_ctrl.ev_thirds,
                    flash_used,
                    timestamp_s,
                );
                self.sensor_ctrl.finishCaptureToPreview();
                if (saved) |_| {
                    self.notice = .saved_ok;
                } else |err| {
                    self.notice = switch (err) {
                        error.SdNotMounted => .sd_not_mounted,
                        error.StorageFull => .storage_full,
                        error.GalleryFull => .gallery_full,
                    };
                }
                self.dirty_refresh = .quality_gc16;
            },
            .tap_focus => |pt| {
                if (self.screen == .viewfinder) {
                    _ = self.sensor_ctrl.triggerAutofocus(pt.x_pct, pt.y_pct);
                    self.dirty_refresh = .fast_du;
                }
            },
            .af_complete => |res| {
                self.sensor_ctrl.completeAutofocus(res.locked, res.score, res.dac_code);
                self.dirty_refresh = .fast_du;
            },
            .ev_up => {
                self.sensor_ctrl.adjustEvThirds(1);
                self.dirty_refresh = .fast_du;
            },
            .ev_down => {
                self.sensor_ctrl.adjustEvThirds(-1);
                self.dirty_refresh = .fast_du;
            },
            .cycle_flash_mode => {
                const candidate = self.sensor_ctrl.flash.mode.next();
                if (!self.sensor_ctrl.flash.setMode(candidate, self.sensor_ctrl.thermal)) {
                    self.notice = .flash_thermal_locked;
                } else {
                    self.notice = .none;
                }
                self.dirty_refresh = .fast_du;
            },
            .cycle_preview_mode => {
                self.sensor_ctrl.preview_mode = self.sensor_ctrl.preview_mode.next();
                self.dirty_refresh = .fast_du;
            },
            .set_mono_filter => |flt| {
                self.sensor_ctrl.mono_filter = flt;
                self.dirty_refresh = .fast_du;
            },
            .cycle_mono_filter => {
                self.sensor_ctrl.mono_filter = self.sensor_ctrl.mono_filter.next();
                self.dirty_refresh = .fast_du;
            },
            .set_resolution => |res| {
                self.sensor_ctrl.resolution = res;
                self.dirty_refresh = .fast_du;
            },
            .gallery_next => {
                if (self.screen == .gallery) {
                    self.gal.nextPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_prev => {
                if (self.screen == .gallery) {
                    self.gal.prevPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_request_delete => {
                if (self.screen == .gallery) {
                    _ = self.gal.requestDeleteSelected();
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_confirm_delete => {
                if (self.screen == .gallery and self.gal.confirmDeleteSelected()) {
                    self.notice = .photo_deleted;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_cancel_delete => {
                self.gal.cancelDelete();
                self.dirty_refresh = .fast_du;
            },
            .update_thermal => |status| {
                self.sensor_ctrl.updateThermal(status);
                if (!status.allowsCamera()) {
                    self.notice = .camera_thermal_shutdown;
                } else if (!status.allowsFlash() and self.sensor_ctrl.flash.thermal_locked) {
                    self.notice = .flash_thermal_locked;
                }
                self.dirty_refresh = .fast_du;
            },
            .update_storage => |st| {
                self.gal.storage = st;
            },
            .exit_camera => {
                self.sensor_ctrl.safeShutdown();
                self.exit_requested = true;
                self.active = false;
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    pub fn tick(self: *CameraApp, dt_ms: u32) void {
        if (!self.active or self.screen != .viewfinder) return;
        if (self.sensor_ctrl.tick(dt_ms)) {
            self.dirty_refresh = switch (self.sensor_ctrl.preview_mode) {
                .a2_8hz_fast => .ultra_a2,
                .du_4hz_dither => .fast_du,
                .gc16_1hz_detail => .quality_gc16,
            };
        }
    }

    pub fn consumeRefreshHint(self: *CameraApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
};

test "camera end-to-end viewfinder, capture save, gallery browse/delete, and safe rail shutdown on exit" {
    var cam = CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 900 } });
    cam.handleAction(.ev_up);
    cam.handleAction(.cycle_flash_mode); // auto
    cam.handleAction(.cycle_flash_mode); // on_strobe
    cam.handleAction(.{ .shutter_press = 1_700_000_000 });
    try std.testing.expectEqual(StatusNotice.saved_ok, cam.notice);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
    const saved_photo = cam.gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expect(saved_photo.flash_fired);

    // Opening gallery safely powers down sensor rails.
    cam.handleAction(.open_gallery);
    try std.testing.expectEqual(Screen.gallery, cam.screen);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());

    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.photo_deleted, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);

    // Return to viewfinder, then exit -- rails and torch must be cleanly off.
    cam.handleAction(.open_viewfinder);
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    cam.handleAction(.cycle_flash_mode); // torch
    try std.testing.expect(cam.sensor_ctrl.flash.torch_active);
    cam.handleAction(.exit_camera);
    try std.testing.expect(cam.exit_requested);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expect(!cam.sensor_ctrl.flash.torch_active);
    try std.testing.expectEqual(sensor.SensorState.off, cam.sensor_ctrl.state);
}

test "camera handles thermal critical shutdown, sd errors, preview refresh hints, and suspend/resume rails" {
    var cam = CameraApp.init();
    cam.onEnter();
    cam.handleAction(.cycle_preview_mode); // a2_8hz_fast
    _ = cam.consumeRefreshHint();
    cam.tick(125);
    try std.testing.expectEqual(RefreshHint.ultra_a2, cam.consumeRefreshHint());

    // SD unmounted error surfaces cleanly and returns sensor to preview.
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = false, .free_kb = 0 } });
    cam.handleAction(.{ .shutter_press = 10 });
    try std.testing.expectEqual(StatusNotice.sd_not_mounted, cam.notice);
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    // Suspend powers down rails, resume powers back up cleanly.
    cam.onSuspend();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());

    // Thermal critical immediately shuts down rails and blocks new powerUp.
    cam.handleAction(.{ .update_thermal = .critical });
    try std.testing.expectEqual(StatusNotice.camera_thermal_shutdown, cam.notice);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
}
