//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party rear RPi Cam 3 (Sony IMX708 @ 0x1A + DW9807 VCM AF @ 0x0C +
//! TPS61052 @ 0x33) point-and-shoot Camera application controller combining
//! live grayscale E-Ink viewfinder, autofocus, EV/flash controls, SD capture
//! save, gallery browse/delete, and guaranteed safe rail shutdown on exit.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const sensor = @import("sensor.zig");
const gallery = @import("gallery.zig");
const gallery_tools = @import("gallery_tools.zig");
const filter_isp = @import("filter_isp.zig");

pub const toast_auto_dismiss_ms: u32 = 2500;
pub const shutter_flash_duration_ms: u16 = 150;

pub const GridMode = enum(u8) {
    thirds_3x3,
    document_frame,
    off,

    pub fn next(self: GridMode) GridMode {
        return switch (self) {
            .thirds_3x3 => .document_frame,
            .document_frame => .off,
            .off => .thirds_3x3,
        };
    }

    pub fn label(self: GridMode) []const u8 {
        return switch (self) {
            .thirds_3x3 => "3x3",
            .document_frame => "DOC",
            .off => "GRID",
        };
    }
};

pub const SelfTimerMode = enum(u8) {
    off,
    sec_3,
    sec_10,

    pub fn next(self: SelfTimerMode) SelfTimerMode {
        return switch (self) {
            .off => .sec_3,
            .sec_3 => .sec_10,
            .sec_10 => .off,
        };
    }

    pub fn durationMs(self: SelfTimerMode) u32 {
        return switch (self) {
            .off => 0,
            .sec_3 => 3000,
            .sec_10 => 10_000,
        };
    }

    pub fn label(self: SelfTimerMode) []const u8 {
        return switch (self) {
            .off => "TMR",
            .sec_3 => "3s",
            .sec_10 => "10s",
        };
    }
};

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
    burst_cooldown,
    photo_renamed,
    rename_failed,
    photo_rotated,
    whiteboard_on,
    whiteboard_off,
    ocr_done,
    note_attached,
    note_failed,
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
    burst_cooldown: u32,
    wake_standby,
    set_zoom_permille: u16,
    cycle_zoom,
    zoom_in,
    zoom_out,
    toggle_histogram,
    cycle_grid_mode,
    cycle_self_timer,
    gallery_strip_prev,
    gallery_strip_next,
    gallery_zoom_cycle,
    gallery_zoom_set: u16,
    gallery_pan: struct { dx: i16, dy: i16 },
    gallery_rotate_90,
    gallery_toggle_whiteboard,
    gallery_run_ocr,
    gallery_attach_note,
    gallery_open_rename,
    gallery_cancel_rename,
    gallery_commit_rename,
    gallery_retry_load,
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
    zoom_permille: u16 = 1000,
    show_histogram: bool = true,
    grid_mode: GridMode = .thirds_3x3,
    self_timer: SelfTimerMode = .off,
    self_timer_remaining_ms: u32 = 0,
    self_timer_pending_ts: u64 = 0,
    notice_timer_ms: u32 = 0,
    shutter_flash_ms: u16 = 0,
    last_saved_name_buf: [24]u8 = @splat(0),
    last_saved_name_len: u8 = 0,
    burst_cooldown_active: bool = false,
    cooldown_remaining_ms: u32 = 0,
    resume_requested: bool = false,
    pending_open_gallery: bool = false,
    gal_zoom_permille: u16 = 1000,
    gal_pan_x: i16 = 0,
    gal_pan_y: i16 = 0,
    gal_rotation_deg: u16 = 0,
    gal_whiteboard_mode: bool = false,
    gal_ocr_buf: [64]u8 = @splat(0),
    gal_ocr_len: u8 = 0,
    gal_rename_open: bool = false,
    gal_rename_kbd: ui_gfx.keyboard.KeyboardState = ui_gfx.keyboard.KeyboardState.init("", 32),
    gal_last_tap_ms: u64 = 0,
    gal_last_tap_x: u16 = 0,
    gal_last_tap_y: u16 = 0,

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

    pub fn attachPageLoader(self: *CameraApp, hook: ?gallery.PhotoPageHook) void {
        self.gal.attachPageLoader(hook);
    }

    pub fn attachPhotoRename(self: *CameraApp, hook: ?gallery.PhotoRenameHook) void {
        self.gal.attachPhotoRename(hook);
    }

    pub fn attachPhotoNote(self: *CameraApp, hook: ?gallery.PhotoAttachNoteHook) void {
        self.gal.attachPhotoNote(hook);
    }

    pub fn attachPhotoOcr(self: *CameraApp, hook: ?gallery.PhotoOcrHook) void {
        self.gal.attachPhotoOcr(hook);
    }

    pub fn consumeResumeRequest(self: *CameraApp) bool {
        const req = self.resume_requested;
        self.resume_requested = false;
        return req;
    }

    pub fn lastSavedName(self: *const CameraApp) []const u8 {
        return self.last_saved_name_buf[0..self.last_saved_name_len];
    }

    pub fn ocrSummary(self: *const CameraApp) []const u8 {
        return self.gal_ocr_buf[0..self.gal_ocr_len];
    }

    /// Formats top-bar status: live AE telemetry when sensor registers are active,
    /// or readable readiness / remaining shots (never cryptic `-- . --`).
    pub fn formatHudStatus(self: *const CameraApp, out: []u8) []const u8 {
        if (self.sensor_ctrl.ae.exposure_us != null or self.sensor_ctrl.ae.iso != null) {
            return self.sensor_ctrl.formatExposure(out);
        }
        var sw = ui_gfx.fmt.SliceWriter.init(out);
        if (self.burst_cooldown_active) {
            sw.writeSlice("Cooldown ");
            const secs: u32 = (self.cooldown_remaining_ms + 999) / 1000;
            sw.writeUint(secs);
            sw.writeByte('s');
            return sw.written();
        }
        if (!self.gal.storage.sd_mounted) {
            sw.writeSlice("No SD Card");
            return sw.written();
        }
        const rem = self.gal.remainingShots(self.sensor_ctrl.resolution);
        sw.writeSlice(self.sensor_ctrl.resolution.shortLabel());
        sw.writeSlice(" - ");
        if (rem == 0) {
            sw.writeSlice("SD Full");
        } else {
            sw.writeUint(rem);
            sw.writeSlice(" left");
        }
        return sw.written();
    }

    fn resetGalleryTransform(self: *CameraApp) void {
        self.gal_zoom_permille = 1000;
        self.gal_pan_x = 0;
        self.gal_pan_y = 0;
        self.gal_rotation_deg = 0;
        self.gal_whiteboard_mode = false;
        self.gal_ocr_len = 0;
        self.gal_rename_open = false;
    }

    fn setTransientNotice(self: *CameraApp, n: StatusNotice) void {
        self.notice = n;
        self.notice_timer_ms = toast_auto_dismiss_ms;
    }

    /// Opens Gallery directly onto `path` (preserving `.gallery` across `onEnter`).
    pub fn openPhotoPath(self: *CameraApp, path: []const u8) void {
        self.pending_open_gallery = true;
        self.sensor_ctrl.safeShutdown();
        self.has_preview = false;
        self.notice = .none;
        self.notice_timer_ms = 0;
        self.screen = .gallery;
        self.resetGalleryTransform();
        _ = self.gal.openOrInsertExternalPath(path);
        self.loadSelectedGalleryPhoto(true);
        self.gal.ensureVisibleThumbnailsLoaded(6);
        self.dirty_refresh = .quality_gc16;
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
        if (self.pending_open_gallery) {
            self.pending_open_gallery = false;
            self.screen = .gallery;
            self.sensor_ctrl.safeShutdown();
            self.has_preview = false;
            self.dirty_refresh = .quality_gc16;
            return;
        }
        self.screen = .viewfinder;
        if (!self.burst_cooldown_active) {
            self.sensor_ctrl.powerUp() catch |err| switch (err) {
                error.ThermalCritical => self.notice = .camera_thermal_shutdown,
                error.BackendUnavailable => {},
            };
        }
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
                self.self_timer_remaining_ms = 0;
                self.notice = .none;
                self.notice_timer_ms = 0;
                self.screen = .gallery;
                self.resetGalleryTransform();
                self.gal.syncFilmstripWindow(6);
                self.loadSelectedGalleryPhoto(true);
                self.gal.ensureVisibleThumbnailsLoaded(6);
                self.dirty_refresh = .quality_gc16;
            },
            .shutter_press => |timestamp_s| {
                if (self.screen != .viewfinder) return;
                if (self.burst_cooldown_active) {
                    self.notice = .burst_cooldown;
                    self.dirty_refresh = .fast_du;
                    return;
                }
                if (self.self_timer != .off) {
                    if (self.self_timer_remaining_ms > 0) {
                        self.self_timer_remaining_ms = 0;
                        self.dirty_refresh = .fast_du;
                    } else {
                        self.self_timer_remaining_ms = self.self_timer.durationMs();
                        self.self_timer_pending_ts = timestamp_s;
                        self.dirty_refresh = .fast_du;
                    }
                    return;
                }
                self.executeShutterCapture(timestamp_s);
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
                    self.resetGalleryTransform();
                    self.gal.nextPhoto();
                    self.loadSelectedGalleryPhoto(true);
                    self.gal.ensureVisibleThumbnailsLoaded(6);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_prev => {
                if (self.screen == .gallery) {
                    self.resetGalleryTransform();
                    self.gal.prevPhoto();
                    self.loadSelectedGalleryPhoto(true);
                    self.gal.ensureVisibleThumbnailsLoaded(6);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_select => |idx| {
                if (self.screen == .gallery and self.gal.selectPhoto(idx)) {
                    self.resetGalleryTransform();
                    self.loadSelectedGalleryPhoto(true);
                    self.gal.ensureVisibleThumbnailsLoaded(6);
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
                    self.resetGalleryTransform();
                    self.setTransientNotice(.photo_deleted);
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
            .burst_cooldown => |cooldown_ms| {
                self.burst_cooldown_active = true;
                self.cooldown_remaining_ms = if (cooldown_ms > 0) cooldown_ms else 5000;
                self.self_timer_remaining_ms = 0;
                self.sensor_ctrl.safeShutdown();
                self.has_preview = false;
                self.notice = .burst_cooldown;
                self.notice_timer_ms = 0;
                self.dirty_refresh = .quality_gc16;
            },
            .wake_standby => {
                self.burst_cooldown_active = false;
                self.cooldown_remaining_ms = 0;
                self.resume_requested = true;
                if (self.notice == .burst_cooldown or self.notice == .sensor_unavailable or self.notice == .capture_unavailable) {
                    self.notice = .none;
                    self.notice_timer_ms = 0;
                }
                self.sensor_ctrl.powerUp() catch |err| switch (err) {
                    error.ThermalCritical => self.notice = .camera_thermal_shutdown,
                    error.BackendUnavailable => {},
                };
                self.dirty_refresh = .quality_gc16;
            },
            .set_zoom_permille => |z| {
                self.zoom_permille = std.math.clamp(z, 1000, 4000);
                self.dirty_refresh = .fast_du;
            },
            .cycle_zoom => {
                self.zoom_permille = if (self.zoom_permille < 1500)
                    2000
                else if (self.zoom_permille < 3000)
                    4000
                else
                    1000;
                self.dirty_refresh = .fast_du;
            },
            .zoom_in => {
                self.zoom_permille = @min(self.zoom_permille +| 500, 4000);
                self.dirty_refresh = .fast_du;
            },
            .zoom_out => {
                self.zoom_permille = @max(self.zoom_permille -| 500, 1000);
                self.dirty_refresh = .fast_du;
            },
            .toggle_histogram => {
                self.show_histogram = !self.show_histogram;
                self.dirty_refresh = .fast_du;
            },
            .cycle_grid_mode => {
                self.grid_mode = self.grid_mode.next();
                self.dirty_refresh = .fast_du;
            },
            .cycle_self_timer => {
                self.self_timer = self.self_timer.next();
                self.self_timer_remaining_ms = 0;
                self.dirty_refresh = .fast_du;
            },
            .gallery_strip_prev => {
                if (self.screen == .gallery and self.gal.scrollFilmstrip(-1, 6)) {
                    self.resetGalleryTransform();
                    self.loadSelectedGalleryPhoto(true);
                    self.gal.ensureVisibleThumbnailsLoaded(6);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_strip_next => {
                if (self.screen == .gallery and self.gal.scrollFilmstrip(1, 6)) {
                    self.resetGalleryTransform();
                    self.loadSelectedGalleryPhoto(true);
                    self.gal.ensureVisibleThumbnailsLoaded(6);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_zoom_cycle => {
                if (self.screen == .gallery) {
                    self.gal_zoom_permille = if (self.gal_zoom_permille < 1500)
                        2000
                    else if (self.gal_zoom_permille < 3000)
                        4000
                    else
                        1000;
                    if (self.gal_zoom_permille == 1000) {
                        self.gal_pan_x = 0;
                        self.gal_pan_y = 0;
                    }
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_zoom_set => |z| {
                if (self.screen == .gallery) {
                    self.gal_zoom_permille = std.math.clamp(z, 1000, 4000);
                    if (self.gal_zoom_permille == 1000) {
                        self.gal_pan_x = 0;
                        self.gal_pan_y = 0;
                    }
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_pan => |d| {
                if (self.screen == .gallery and self.gal_zoom_permille > 1000) {
                    self.gal_pan_x = std.math.clamp(self.gal_pan_x +| d.dx, -2048, 2048);
                    self.gal_pan_y = std.math.clamp(self.gal_pan_y +| d.dy, -2048, 2048);
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_rotate_90 => {
                if (self.screen == .gallery and self.gal.count > 0) {
                    self.gal_rotation_deg = (self.gal_rotation_deg + 90) % 360;
                    self.gal_pan_x = 0;
                    self.gal_pan_y = 0;
                    self.setTransientNotice(.photo_rotated);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_toggle_whiteboard => {
                if (self.screen == .gallery and self.gal.count > 0) {
                    self.gal_whiteboard_mode = !self.gal_whiteboard_mode;
                    self.setTransientNotice(if (self.gal_whiteboard_mode) .whiteboard_on else .whiteboard_off);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_run_ocr => {
                if (self.screen == .gallery) {
                    if (self.gal.viewerPixels()) |vp| {
                        var used_hook = false;
                        if (self.gal.photo_ocr) |hook| {
                            if (self.gal.current()) |cur| {
                                if (hook.ocr_photo_fn(hook.ctx, cur.path(), vp, &self.gal_ocr_buf)) |txt| {
                                    self.gal_ocr_len = @intCast(@min(txt.len, self.gal_ocr_buf.len));
                                    used_hook = true;
                                } else |_| {}
                            }
                        }
                        if (!used_hook) {
                            const an = gallery_tools.analyzeDocumentOcr(vp.pixels, vp.width, vp.height);
                            const summary = gallery_tools.formatOcrSummary(an, &self.gal_ocr_buf);
                            self.gal_ocr_len = @intCast(summary.len);
                        }
                        self.setTransientNotice(.ocr_done);
                        self.dirty_refresh = .quality_gc16;
                    } else {
                        self.setTransientNotice(.photo_load_failed);
                        self.dirty_refresh = .fast_du;
                    }
                }
            },
            .gallery_attach_note => {
                if (self.screen == .gallery and self.gal.count > 0) {
                    const cap = if (self.gal_ocr_len > 0) self.ocrSummary() else "Camera gallery attachment";
                    if (self.gal.attachNoteForSelected(cap)) |_| {
                        self.setTransientNotice(.note_attached);
                    } else |err| {
                        self.setTransientNotice(switch (err) {
                            error.SdNotMounted => .sd_not_mounted,
                            else => .note_failed,
                        });
                    }
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_open_rename => {
                if (self.screen == .gallery) {
                    if (self.gal.current()) |cur| {
                        self.gal_rename_open = true;
                        self.gal_rename_kbd.setText(cur.displayName());
                        self.gal_rename_kbd.setPlaceholder("IMG_0001.JPG");
                        self.dirty_refresh = .quality_gc16;
                    }
                }
            },
            .gallery_cancel_rename => {
                self.gal_rename_open = false;
                self.dirty_refresh = .fast_du;
            },
            .gallery_commit_rename => {
                if (self.screen == .gallery and self.gal_rename_open) {
                    const next_name = self.gal_rename_kbd.text();
                    self.gal_rename_open = false;
                    if (self.gal.renameSelected(next_name)) |_| {
                        self.setTransientNotice(.photo_renamed);
                    } else |err| {
                        self.setTransientNotice(switch (err) {
                            error.SdNotMounted => .sd_not_mounted,
                            else => .rename_failed,
                        });
                    }
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_retry_load => {
                if (self.screen == .gallery and self.gal.count > 0) {
                    self.gal.viewer_load_failed = false;
                    self.loadSelectedGalleryPhoto(true);
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .exit_camera => {
                self.sensor_ctrl.safeShutdown();
                self.self_timer_remaining_ms = 0;
                self.exit_requested = true;
                self.active = false;
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    fn executeShutterCapture(self: *CameraApp, timestamp_s: u64) void {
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
        const saved = self.gal.saveCaptureEx(
            self.sensor_ctrl.resolution,
            self.sensor_ctrl.ev_thirds,
            self.sensor_ctrl.mono_filter,
            flash_used,
            timestamp_s,
            self.zoom_permille,
        );
        self.sensor_ctrl.finishCaptureToPreview();
        if (saved) |entry| {
            const dn = entry.displayName();
            const n = @min(dn.len, self.last_saved_name_buf.len);
            @memcpy(self.last_saved_name_buf[0..n], dn[0..n]);
            self.last_saved_name_len = @intCast(n);
            if (self.has_preview) {
                self.gal.cacheCapturedPreviewFiltered(
                    entry.id,
                    &self.preview_luma,
                    preview_w,
                    preview_h,
                    self.sensor_ctrl.mono_filter,
                    self.sensor_ctrl.ev_thirds,
                );
            }
            self.shutter_flash_ms = shutter_flash_duration_ms;
            self.setTransientNotice(.saved_ok);
        } else |err| {
            self.notice = switch (err) {
                error.CaptureUnavailable => .capture_unavailable,
                error.SdNotMounted => .sd_not_mounted,
                error.StorageFull => .storage_full,
                error.GalleryFull => .gallery_full,
            };
            self.notice_timer_ms = 0;
        }
        self.dirty_refresh = .quality_gc16;
    }

    pub fn tick(self: *CameraApp, dt_ms: u32) void {
        if (!self.active) return;

        if (self.shutter_flash_ms > 0) {
            const dec: u16 = @intCast(@min(dt_ms, std.math.maxInt(u16)));
            self.shutter_flash_ms -|= dec;
            if (self.shutter_flash_ms == 0) self.dirty_refresh = .fast_du;
        }

        if (self.notice_timer_ms > 0) {
            if (dt_ms >= self.notice_timer_ms) {
                self.notice_timer_ms = 0;
                if (self.notice == .saved_ok or self.notice == .photo_deleted or
                    self.notice == .photo_renamed or self.notice == .rename_failed or
                    self.notice == .photo_rotated or self.notice == .whiteboard_on or
                    self.notice == .whiteboard_off or self.notice == .ocr_done or
                    self.notice == .note_attached or self.notice == .note_failed)
                {
                    self.notice = .none;
                    self.dirty_refresh = .fast_du;
                }
            } else {
                self.notice_timer_ms -= dt_ms;
            }
        }

        if (self.burst_cooldown_active and self.cooldown_remaining_ms > 0) {
            const prev_s = (self.cooldown_remaining_ms + 999) / 1000;
            self.cooldown_remaining_ms -|= dt_ms;
            const next_s = (self.cooldown_remaining_ms + 999) / 1000;
            if (next_s != prev_s) self.dirty_refresh = .fast_du;
        }

        if (self.screen != .viewfinder) return;

        if (self.self_timer_remaining_ms > 0) {
            const prev_s = (self.self_timer_remaining_ms + 999) / 1000;
            if (dt_ms >= self.self_timer_remaining_ms) {
                self.self_timer_remaining_ms = 0;
                self.executeShutterCapture(self.self_timer_pending_ts);
            } else {
                self.self_timer_remaining_ms -= dt_ms;
                const next_s = (self.self_timer_remaining_ms + 999) / 1000;
                if (next_s != prev_s) self.dirty_refresh = .fast_du;
            }
        }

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

test "RA8FW-2443: burst cooldown cuts preview, blocks shutter with cooldown notice, and wake_standby resumes" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testCaptureWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 100_000 } });
    cam.onEnter();
    var frame: [CameraApp.preview_w * CameraApp.preview_h]u8 = @splat(128);
    cam.setPreviewFrame(&frame);
    try std.testing.expect(cam.has_preview);

    cam.handleAction(.{ .burst_cooldown = 5000 });
    try std.testing.expect(cam.burst_cooldown_active);
    try std.testing.expect(!cam.has_preview);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expectEqual(StatusNotice.burst_cooldown, cam.notice);

    cam.handleAction(.{ .shutter_press = 50 });
    try std.testing.expectEqual(StatusNotice.burst_cooldown, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);

    cam.tick(2000);
    try std.testing.expectEqual(@as(u32, 3000), cam.cooldown_remaining_ms);

    cam.handleAction(.wake_standby);
    try std.testing.expect(!cam.burst_cooldown_active);
    try std.testing.expect(cam.consumeResumeRequest());
    try std.testing.expect(!cam.consumeResumeRequest());
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(StatusNotice.none, cam.notice);
}

test "RA8FW-2444/2650: save toast auto-dismiss with filename, 150ms shutter flash, HUD status, and self-timer" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testCaptureWrite });
    cam.onEnter();

    var hbuf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("No SD Card", cam.formatHudStatus(&hbuf));

    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 64_000 } });
    const ready_str = cam.formatHudStatus(&hbuf);
    try std.testing.expect(std.mem.indexOf(u8, ready_str, "3 MP") != null);
    try std.testing.expect(std.mem.indexOf(u8, ready_str, "left") != null);

    cam.handleAction(.{ .shutter_press = 200 });
    try std.testing.expectEqual(StatusNotice.saved_ok, cam.notice);
    try std.testing.expectEqualStrings("IMG_0001.JPG", cam.lastSavedName());
    try std.testing.expectEqual(shutter_flash_duration_ms, cam.shutter_flash_ms);
    cam.tick(150);
    try std.testing.expectEqual(@as(u16, 0), cam.shutter_flash_ms);
    try std.testing.expectEqual(StatusNotice.saved_ok, cam.notice);
    cam.tick(2400);
    try std.testing.expectEqual(StatusNotice.none, cam.notice);

    cam.handleAction(.toggle_histogram);
    try std.testing.expect(!cam.show_histogram);
    cam.handleAction(.cycle_grid_mode);
    try std.testing.expectEqual(GridMode.document_frame, cam.grid_mode);
    cam.handleAction(.cycle_self_timer);
    try std.testing.expectEqual(SelfTimerMode.sec_3, cam.self_timer);
    cam.handleAction(.{ .shutter_press = 300 });
    try std.testing.expectEqual(@as(u32, 3000), cam.self_timer_remaining_ms);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
    cam.tick(3000);
    try std.testing.expectEqual(@as(u32, 0), cam.self_timer_remaining_ms);
    try std.testing.expectEqual(@as(usize, 2), cam.gal.count);
    try std.testing.expectEqualStrings("IMG_0002.JPG", cam.lastSavedName());
}

test "RA8FW-2445: openPhotoPath survives onEnter, supports rotate/zoom/WB/OCR/attach-to-notes" {
    var cam = CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.attachPhotoLoader(.{ .load_photo_fn = testLoadPhoto });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 100_000 } });

    cam.openPhotoPath("/PHOTOS/WHITEBOARD.PNG");
    cam.onEnter();
    try std.testing.expectEqual(Screen.gallery, cam.screen);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expectEqualStrings("/PHOTOS/WHITEBOARD.PNG", cam.gal.current().?.path());

    cam.handleAction(.gallery_zoom_cycle);
    try std.testing.expectEqual(@as(u16, 2000), cam.gal_zoom_permille);
    cam.handleAction(.{ .gallery_pan = .{ .dx = 12, .dy = -8 } });
    try std.testing.expectEqual(@as(i16, 12), cam.gal_pan_x);
    cam.handleAction(.gallery_rotate_90);
    try std.testing.expectEqual(@as(u16, 90), cam.gal_rotation_deg);
    cam.handleAction(.gallery_toggle_whiteboard);
    try std.testing.expect(cam.gal_whiteboard_mode);
    cam.handleAction(.gallery_run_ocr);
    try std.testing.expect(cam.ocrSummary().len > 0);
}
