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
const filter_isp = @import("filter_isp.zig");

pub const Screen = enum(u8) {
    viewfinder,
    gallery,
};

pub const StatusNotice = enum(u8) {
    none,
    saved_ok,
    sensor_unavailable,
    capture_unavailable,
    sd_not_mounted,
    storage_full,
    gallery_full,
    flash_thermal_locked,
    camera_thermal_shutdown,
    photo_deleted,
    delete_failed,
    photo_load_failed,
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
    ev_cycle,
    ev_set: i8,
    cycle_flash_mode,
    cycle_preview_mode,
    set_mono_filter: sensor.MonoFilter,
    cycle_mono_filter,
    set_resolution: sensor.CaptureResolution,
    cycle_resolution,
    gallery_next,
    gallery_prev,
    gallery_select: usize,
    gallery_request_delete,
    gallery_confirm_delete,
    gallery_cancel_delete,
    update_ae: sensor.AeTelemetry,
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

    pub fn attachPhotoLoader(self: *CameraApp, hook: ?gallery.PhotoLoaderHook) void {
        self.gal.attachPhotoLoader(hook);
    }

    pub fn attachPhotoDelete(self: *CameraApp, hook: ?gallery.PhotoDeleteHook) void {
        self.gal.attachPhotoDelete(hook);
    }

    pub fn attachViewerScratch(self: *CameraApp, scratch: ?[]u8) void {
        self.gal.attachViewerScratch(scratch);
    }

    pub fn attachFlashHook(self: *CameraApp, hook: ?sensor.FlashHardwareHook) void {
        self.sensor_ctrl.attachFlashHook(hook);
    }

    pub fn attachVcmHook(self: *CameraApp, hook: ?sensor.VcmHardwareHook) void {
        self.sensor_ctrl.attachVcmHook(hook);
    }

    pub fn attachAeHook(self: *CameraApp, hook: ?sensor.AeHardwareHook) void {
        self.sensor_ctrl.attachAeHook(hook);
    }

    pub fn previewMeanLuma(self: *const CameraApp) u8 {
        if (!self.has_preview) return 128;
        return filter_isp.computeMeanLuma(&self.preview_luma);
    }

    pub fn previewRoiContrast(self: *const CameraApp) u16 {
        if (!self.has_preview) return 0;
        return filter_isp.computeRoiContrastScore(&self.preview_luma, preview_w, preview_h, self.sensor_ctrl.af_roi);
    }

    fn loadSelectedGalleryPhoto(self: *CameraApp, report_errors: bool) void {
        if (self.gal.count == 0) {
            self.gal.clearViewer();
            return;
        }
        if (self.gal.photo_loader == null) return;
        if (self.gal.loadSelectedPhoto()) |_| {
            if (self.notice == .photo_load_failed or self.notice == .delete_failed or self.notice == .sd_not_mounted) {
                self.notice = .none;
            }
        } else |err| {
            if (!report_errors) return;
            switch (err) {
                error.SdNotMounted => self.notice = .sd_not_mounted,
                error.InvalidPhoto, error.LoadFailed => self.notice = .photo_load_failed,
                error.NoPhotoSelected, error.LoaderUnavailable => {},
            }
        }
    }

    pub fn onEnter(self: *CameraApp) void {
        self.active = true;
        self.exit_requested = false;
        self.screen = .viewfinder;
        self.sensor_ctrl.powerUp() catch |err| switch (err) {
            error.ThermalCritical => self.notice = .camera_thermal_shutdown,
            error.BackendUnavailable => {},
        };
        self.dirty_refresh = .quality_gc16;
    }

    /// Copies a live grayscale sensor preview frame into the bounded preview buffer.
    pub fn setPreviewFrame(self: *CameraApp, src: []const u8) void {
        const n = @min(src.len, self.preview_luma.len);
        @memcpy(self.preview_luma[0..n], src[0..n]);
        self.has_preview = (n == self.preview_luma.len);
        if (self.has_preview) {
            self.sensor_ctrl.low_light_detected = (self.previewMeanLuma() < 56);
            if (self.sensor_ctrl.state == .focusing) {
                self.sensor_ctrl.reportAfContrastSample(self.previewRoiContrast());
            }
        }
        self.dirty_refresh = .fast_du;
    }

    /// Clears live preview signal (e.g. when sensor streams stop or go standby).
    pub fn clearPreviewFrame(self: *CameraApp) void {
        self.has_preview = false;
        self.dirty_refresh = .fast_du;
    }

    /// Always cuts flash and powers down IMX708/DW9807 rails safely when backgrounded.
    pub fn onSuspend(self: *CameraApp) void {
        self.active = false;
        self.sensor_ctrl.safeShutdown();
    }

    pub fn onResume(self: *CameraApp) void {
        self.active = true;
        if (self.screen == .viewfinder) {
            self.sensor_ctrl.powerUp() catch |err| switch (err) {
                error.ThermalCritical => self.notice = .camera_thermal_shutdown,
                error.BackendUnavailable => {},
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
                if (self.notice == .photo_deleted or self.notice == .delete_failed or self.notice == .photo_load_failed) {
                    self.notice = .none;
                }
                self.sensor_ctrl.powerUp() catch |err| switch (err) {
                    error.ThermalCritical => self.notice = .camera_thermal_shutdown,
                    error.BackendUnavailable => {},
                };
                self.dirty_refresh = .quality_gc16;
            },
            .open_gallery => {
                // Power down sensor rails, stop streaming, and clear viewfinder toast immediately.
                self.sensor_ctrl.safeShutdown();
                self.has_preview = false;
                self.notice = .none;
                self.screen = .gallery;
                self.loadSelectedGalleryPhoto(true);
                self.dirty_refresh = .quality_gc16;
            },
            .shutter_press => |timestamp_s| {
                if (self.screen != .viewfinder) return;
                if (!self.sensor_ctrl.backend_attached) {
                    self.notice = .sensor_unavailable;
                    self.dirty_refresh = .fast_du;
                    return;
                }
                if (!self.sensor_ctrl.beginCapture()) {
                    if (!self.sensor_ctrl.thermal.allowsCamera()) {
                        self.notice = .camera_thermal_shutdown;
                    } else {
                        self.notice = .sensor_unavailable;
                    }
                    self.dirty_refresh = .fast_du;
                    return;
                }
                if (self.has_preview) {
                    self.sensor_ctrl.low_light_detected = (self.previewMeanLuma() < 56);
                }
                self.sensor_ctrl.applyEvToHardware(self.previewMeanLuma());
                const flash_used = self.sensor_ctrl.flash.strobe_active or self.sensor_ctrl.flash.torch_active;
                const saved = self.gal.saveCaptureWithFilter(
                    self.sensor_ctrl.resolution,
                    self.sensor_ctrl.ev_thirds,
                    self.sensor_ctrl.mono_filter,
                    flash_used,
                    timestamp_s,
                );
                self.sensor_ctrl.finishCaptureToPreview();
                if (saved) |entry| {
                    if (self.has_preview) {
                        var filtered_thumb: [preview_w * preview_h]u8 = undefined;
                        for (self.preview_luma, 0..) |px, idx| {
                            filtered_thumb[idx] = self.sensor_ctrl.mono_filter.mapLuma(px, self.sensor_ctrl.ev_thirds, false);
                        }
                        self.gal.cacheCapturedPreview(entry.id, &filtered_thumb, preview_w, preview_h);
                    }
                    self.notice = .saved_ok;
                } else |err| {
                    self.notice = switch (err) {
                        error.CaptureUnavailable => .capture_unavailable,
                        error.SdNotMounted => .sd_not_mounted,
                        error.StorageFull => .storage_full,
                        error.GalleryFull => .gallery_full,
                    };
                }
                self.dirty_refresh = .quality_gc16;
            },
            .tap_focus => |pt| {
                if (self.screen == .viewfinder) {
                    if (self.sensor_ctrl.triggerAutofocus(pt.x_pct, pt.y_pct)) {
                        self.dirty_refresh = .fast_du;
                    }
                }
            },
            .af_complete => |res| {
                self.sensor_ctrl.completeAutofocus(res.locked, res.score, res.dac_code);
                self.dirty_refresh = .fast_du;
            },
            .ev_up => {
                self.sensor_ctrl.adjustEvThirds(1);
                self.sensor_ctrl.applyEvToHardware(self.previewMeanLuma());
                self.dirty_refresh = .fast_du;
            },
            .ev_down => {
                self.sensor_ctrl.adjustEvThirds(-1);
                self.sensor_ctrl.applyEvToHardware(self.previewMeanLuma());
                self.dirty_refresh = .fast_du;
            },
            .ev_cycle => {
                self.sensor_ctrl.cycleEvThirds();
                self.sensor_ctrl.applyEvToHardware(self.previewMeanLuma());
                self.dirty_refresh = .fast_du;
            },
            .ev_set => |val| {
                self.sensor_ctrl.setEvThirds(val);
                self.sensor_ctrl.applyEvToHardware(self.previewMeanLuma());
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
            .cycle_resolution => {
                self.sensor_ctrl.resolution = switch (self.sensor_ctrl.resolution) {
                    .binned_1536x864 => .hd_2304x1296,
                    .hd_2304x1296 => .full_4608x2592,
                    .full_4608x2592 => .binned_1536x864,
                };
                self.dirty_refresh = .fast_du;
            },
            .gallery_next => {
                if (self.screen == .gallery) {
                    self.gal.nextPhoto();
                    self.loadSelectedGalleryPhoto(true);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_prev => {
                if (self.screen == .gallery) {
                    self.gal.prevPhoto();
                    self.loadSelectedGalleryPhoto(true);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_select => |idx| {
                if (self.screen == .gallery and self.gal.selectPhoto(idx)) {
                    self.loadSelectedGalleryPhoto(true);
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
                if (self.screen != .gallery) return;
                if (self.gal.confirmDeleteSelected()) |_| {
                    self.notice = .photo_deleted;
                    self.loadSelectedGalleryPhoto(false);
                    self.dirty_refresh = .quality_gc16;
                } else |err| {
                    switch (err) {
                        error.NotPending, error.NoPhotoSelected => {},
                        error.SdNotMounted => {
                            self.notice = .sd_not_mounted;
                            self.dirty_refresh = .fast_du;
                        },
                        error.DeleteUnavailable, error.DeleteFailed => {
                            self.notice = .delete_failed;
                            self.dirty_refresh = .fast_du;
                        },
                    }
                }
            },
            .gallery_cancel_delete => {
                self.gal.cancelDelete();
                self.dirty_refresh = .fast_du;
            },
            .update_ae => |ae| {
                self.sensor_ctrl.updateAe(ae);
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
                if (!st.sd_mounted) {
                    self.gal.clearViewer();
                }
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
        if (self.has_preview) {
            self.sensor_ctrl.low_light_detected = (self.previewMeanLuma() < 56);
            if (self.sensor_ctrl.state == .focusing) {
                self.sensor_ctrl.reportAfContrastSample(self.previewRoiContrast());
            }
        }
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

fn testCaptureWrite(_: ?*anyopaque, req: gallery.CaptureRequest) gallery.CaptureError!u32 {
    return req.resolution.estimatedJpegKb();
}

fn testDeletePhoto(_: ?*anyopaque, _: []const u8) anyerror!u32 {
    return 512_000;
}

fn testLoadPhoto(_: ?*anyopaque, _: []const u8, dst: []u8) anyerror!gallery.PhotoPixels {
    const px_len: usize = 16 * 12;
    if (dst.len < px_len) return error.BufferTooSmall;
    @memset(dst[0..px_len], 0x90);
    return .{ .pixels = dst[0..px_len], .width = 16, .height = 12 };
}

test "camera defaults honestly without attached hardware: no synthetic preview, no fake SD, shutter reports unavailable" {
    var cam = CameraApp.init();
    cam.onEnter();
    try std.testing.expect(!cam.has_preview);
    try std.testing.expect(!cam.sensor_ctrl.backend_attached);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expectEqual(sensor.SensorState.off, cam.sensor_ctrl.state);
    try std.testing.expect(!cam.gal.storage.sd_mounted);

    // Tap focus and shutter do not fabricate AF lock or fake SD captures when unattached.
    cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
    try std.testing.expectEqual(sensor.AfState.idle, cam.sensor_ctrl.af_state);
    cam.handleAction(.{ .shutter_press = 100 });
    try std.testing.expectEqual(StatusNotice.sensor_unavailable, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);

    // Even with backend attached and SD mounted, missing capture sink surfaces capture_unavailable.
    cam.sensor_ctrl.attachBackend(true);
    cam.onEnter();
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 100_000 } });
    cam.handleAction(.{ .shutter_press = 101 });
    try std.testing.expectEqual(StatusNotice.capture_unavailable, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);
}

test "camera end-to-end viewfinder, capture save, gallery browse/delete, and safe rail shutdown on exit" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testCaptureWrite });
    cam.attachPhotoLoader(.{ .load_photo_fn = testLoadPhoto });
    cam.attachPhotoDelete(.{ .delete_photo_fn = testDeletePhoto });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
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

    // Opening gallery safely powers down sensor rails, clears saved_ok toast, and loads real photo pixels.
    cam.handleAction(.open_gallery);
    try std.testing.expectEqual(Screen.gallery, cam.screen);
    try std.testing.expectEqual(StatusNotice.none, cam.notice);
    try std.testing.expect(!cam.has_preview);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expect(cam.gal.viewerPixels() != null);

    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.photo_deleted, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);
    try std.testing.expect(cam.gal.viewerPixels() == null);
    try std.testing.expectEqual(@as(u32, 512_000), cam.gal.storage.free_kb);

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

test "camera gallery delete surfaces honest errors when unhooked or SD detached" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testCaptureWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 100_000 } });
    cam.onEnter();
    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);

    // Unhooked delete surfaces delete_failed and preserves gallery entry.
    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.delete_failed, cam.notice);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);

    // Detached SD card surfaces sd_not_mounted even when hook is attached.
    cam.attachPhotoDelete(.{ .delete_photo_fn = testDeletePhoto });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = false, .free_kb = 0 } });
    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.sd_not_mounted, cam.notice);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
}

test "camera handles thermal critical shutdown, sd errors, preview refresh hints, and suspend/resume rails" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testCaptureWrite });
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
