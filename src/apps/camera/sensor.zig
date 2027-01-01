//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Rear RPi Camera Module 3 (SC1223 / Sony IMX708 @ 0x1A + DW9807 VCM AF @ 0x0C)
//! hardware lifecycle, grayscale E-Ink viewfinder pipeline, autofocus, EV bias,
//! and TPS61052 (@ 0x33) flash/torch safety state machine.
//! Guarantees strict CAM_PWR_EN (+1V8_MIPI_HOST & CAM_3V3) rail sequencing and
//! safe rail shutdown on exit, suspend, or hardware fault.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const ev_min_thirds: i8 = -6; // -2.0 EV
pub const ev_max_thirds: i8 = 6; // +2.0 EV
pub const max_strobe_timeout_ms: u16 = 250;
pub const max_torch_current_ma: u16 = 150;
pub const max_strobe_current_ma: u16 = 300;
pub const default_strobe_current_ma: u16 = 250;
pub const af_timeout_ms: u16 = 1500;
pub const af_step_interval_ms: u16 = 120;
pub const af_sweep_dacs = [_]u10{ 128, 256, 384, 512, 640, 768, 896 };
pub const imx708_i2c_addr: u7 = 0x1A;
pub const dw9807_i2c_addr: u7 = 0x0C;
pub const tps61052_i2c_addr: u7 = 0x33;
pub const dw9807_max_dac: u10 = 1023;

/// Hardware mode passed to the TPS61052 flash/torch driver callback.
pub const FlashHwMode = enum(u8) {
    shutdown = 0,
    torch = 1,
    flash_strobe = 2,
};

/// Hardware callback driving `TPS61052 @ 0x33` and `FLASH_STROBE` (`P206`).
pub const FlashHardwareHook = struct {
    ctx: ?*anyopaque = null,
    set_flash_fn: *const fn (ctx: ?*anyopaque, mode: FlashHwMode, requested_ma: u16, strobe_high: bool) bool,
};

/// Hardware callback driving `DW9807 @ 0x0C` VCM actuator over `IIC1_CAM`.
pub const VcmHardwareHook = struct {
    ctx: ?*anyopaque = null,
    set_active_fn: ?*const fn (ctx: ?*anyopaque, active: bool) bool = null,
    set_dac_fn: *const fn (ctx: ?*anyopaque, dac_code: u10) bool,
};

/// Hardware callback pushing IMX708 EV bias (coarse exposure lines & analog gain) over `IIC1_CAM`.
pub const AeHardwareHook = struct {
    ctx: ?*anyopaque = null,
    apply_ev_fn: *const fn (ctx: ?*anyopaque, ev_thirds: i8, exposure_lines: u16, ana_gain_milli: u32) bool,
};

pub const SensorState = enum(u8) {
    off,
    powering_up,
    previewing,
    focusing,
    capturing,
    saving,
    shutting_down,
    fault,
};

pub const RailState = struct {
    cam_pwr_en: bool = false,
    cam_3v3_ldo: bool = false,
    mipi_1v8_host: bool = false,
    i2c_isolator_en: bool = false,
    sensor_streaming: bool = false,
    vcm_active: bool = false,

    pub fn isPowered(self: *const RailState) bool {
        return self.cam_pwr_en or self.cam_3v3_ldo or self.mipi_1v8_host or self.vcm_active;
    }

    pub fn isFullyActive(self: *const RailState) bool {
        return self.cam_pwr_en and self.cam_3v3_ldo and self.mipi_1v8_host and
            self.i2c_isolator_en and self.sensor_streaming and self.vcm_active;
    }
};

pub const PreviewMode = enum(u8) {
    du_4hz_dither,
    a2_8hz_fast,
    gc16_1hz_detail,

    pub fn label(self: PreviewMode) []const u8 {
        return switch (self) {
            .du_4hz_dither => "DU 4Hz Gray",
            .a2_8hz_fast => "A2 8Hz Fast",
            .gc16_1hz_detail => "GC16 1Hz Sharp",
        };
    }

    pub fn frameIntervalMs(self: PreviewMode) u32 {
        return switch (self) {
            .du_4hz_dither => 250,
            .a2_8hz_fast => 125,
            .gc16_1hz_detail => 1000,
        };
    }

    pub fn next(self: PreviewMode) PreviewMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 3));
    }
};

pub const CaptureResolution = enum(u8) {
    binned_1536x864,
    hd_2304x1296,
    full_4608x2592,

    pub fn width(self: CaptureResolution) u16 {
        return switch (self) {
            .binned_1536x864 => 1536,
            .hd_2304x1296 => 2304,
            .full_4608x2592 => 4608,
        };
    }

    pub fn height(self: CaptureResolution) u16 {
        return switch (self) {
            .binned_1536x864 => 864,
            .hd_2304x1296 => 1296,
            .full_4608x2592 => 2592,
        };
    }

    pub fn estimatedJpegKb(self: CaptureResolution) u32 {
        return switch (self) {
            .binned_1536x864 => 220,
            .hd_2304x1296 => 640,
            .full_4608x2592 => 2200,
        };
    }

    pub fn shortLabel(self: CaptureResolution) []const u8 {
        return switch (self) {
            .binned_1536x864 => "1.3 MP",
            .hd_2304x1296 => "3 MP",
            .full_4608x2592 => "12 MP",
        };
    }
};

pub const AfState = enum(u8) {
    idle,
    scanning,
    locked,
    failed,
};

pub const AfRoi = struct {
    x_pct: u8 = 50,
    y_pct: u8 = 50,
};

/// Live IMX708 auto-exposure telemetry populated by the sensor driver.
/// All fields default to `null` until real AE registers are read.
pub const AeTelemetry = struct {
    exposure_us: ?u32 = null,
    iso: ?u16 = null,
    aperture_tenths: ?u8 = null,
};

pub const FlashMode = enum(u8) {
    off,
    auto,
    on_strobe,
    torch,

    pub fn label(self: FlashMode) []const u8 {
        return switch (self) {
            .off => "Flash Off",
            .auto => "Flash Auto",
            .on_strobe => "Flash On",
            .torch => "Torch",
        };
    }

    pub fn friendlyLabel(self: FlashMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .auto => "Auto",
            .on_strobe => "Flash",
            .torch => "Light",
        };
    }

    pub fn next(self: FlashMode) FlashMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const MonoFilter = enum(u8) {
    standard,
    high_contrast,
    yellow,
    red,
    document,

    pub fn label(self: MonoFilter) []const u8 {
        return switch (self) {
            .standard => "STD",
            .high_contrast => "HI-CON",
            .yellow => "YELLOW",
            .red => "RED",
            .document => "DOC",
        };
    }

    pub fn tooltip(self: MonoFilter) []const u8 {
        return switch (self) {
            .standard => "Natural monochrome",
            .high_contrast => "Deep shadows & crisp highlights",
            .yellow => "Yellow: Sky contrast",
            .red => "Red: Dramatic contrast",
            .document => "Doc/Whiteboard: Crisp text scan",
        };
    }

    pub fn next(self: MonoFilter) MonoFilter {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 5));
    }

    /// Maps an 8-bit grayscale sensor sample through a continuous monotonic
    /// monochrome optical/tonal filter curve and EV bias (zero spatial seams, zero float).
    pub fn mapLuma(self: MonoFilter, raw_luma: u8, ev_thirds: i8, is_sky_band: bool) u8 {
        _ = is_sky_band;
        const clamped_ev: i32 = std.math.clamp(@as(i32, ev_thirds), ev_min_thirds, ev_max_thirds);
        const base: i32 = std.math.clamp(@as(i32, raw_luma) + clamped_ev * 10, 0, 255);
        const v: i32 = switch (self) {
            .standard => 128 + @divTrunc((base - 128) * 108, 100),
            .high_contrast => 128 + @divTrunc((base - 128) * 148, 100),
            .yellow => blk: {
                // Smooth Leica #8 Yellow: gently deepens upper midtones, brightens highlights
                const sq: i32 = @divTrunc(base * base, 255);
                break :blk @divTrunc(base * 7 + sq * 3, 10) + 6;
            },
            .red => blk: {
                // Smooth Leica #25 Red (Ansel Adams dramatic monochrome):
                // darkens mid-high sky smoothly while keeping specular sun pure white
                const sq: i32 = @divTrunc(base * base, 255);
                const cu: i32 = @divTrunc(sq * base, 255);
                break :blk @divTrunc(base * 2 + sq * 5 + cu * 3, 10);
            },
            .document => blk: {
                // High-contrast Document / Whiteboard preset: crushes ink strokes to black
                // and lifts paper/whiteboard mid-highlights cleanly toward paper white.
                if (base <= 105) break :blk @divTrunc(base * 20, 105);
                if (base >= 165) break :blk 235 + @divTrunc((base - 165) * 20, 90);
                break :blk 20 + @divTrunc((base - 105) * 215, 60);
            },
        };
        return @intCast(std.math.clamp(v, 0, 255));
    }
};

pub const ThermalStatus = enum(u8) {
    normal,
    warm,
    hot,
    critical,

    pub fn allowsFlash(self: ThermalStatus) bool {
        return self == .normal;
    }

    pub fn allowsCamera(self: ThermalStatus) bool {
        return self != .critical;
    }
};

pub const FlashController = struct {
    mode: FlashMode = .off,
    torch_active: bool = false,
    strobe_active: bool = false,
    strobe_timeout_ms: u16 = 150,
    strobe_elapsed_ms: u16 = 0,
    torch_current_ma: u16 = 100,
    strobe_current_ma: u16 = default_strobe_current_ma,
    thermal_locked: bool = false,
    strobe_fire_count: u32 = 0,
    hw_hook: ?FlashHardwareHook = null,
    hw_apply_count: u32 = 0,
    last_hw_mode: FlashHwMode = .shutdown,
    last_hw_ma: u16 = 0,

    pub fn attachHardwareHook(self: *FlashController, hook: ?FlashHardwareHook) void {
        self.hw_hook = hook;
    }

    fn driveHardware(self: *FlashController, hw_mode: FlashHwMode, requested_ma: u16, strobe_high: bool) void {
        const clamped_ma: u16 = switch (hw_mode) {
            .shutdown => 0,
            .torch => @min(requested_ma, max_torch_current_ma),
            .flash_strobe => @min(requested_ma, max_strobe_current_ma),
        };
        self.last_hw_mode = hw_mode;
        self.last_hw_ma = clamped_ma;
        self.hw_apply_count +|= 1;
        if (self.hw_hook) |h| {
            _ = h.set_flash_fn(h.ctx, hw_mode, clamped_ma, hw_mode == .flash_strobe and strobe_high);
        }
    }

    pub fn setMode(self: *FlashController, next_mode: FlashMode, thermal: ThermalStatus) bool {
        if (next_mode != .off and !thermal.allowsFlash()) {
            self.quench();
            self.thermal_locked = true;
            return false;
        }
        self.thermal_locked = false;
        self.mode = next_mode;
        self.torch_active = (next_mode == .torch);
        if (next_mode != .torch) {
            self.strobe_active = false;
            self.strobe_elapsed_ms = 0;
            self.driveHardware(.shutdown, 0, false);
        } else {
            self.driveHardware(.torch, self.torch_current_ma, false);
        }
        return true;
    }

    pub fn setStrobeTimeoutMs(self: *FlashController, timeout_ms: u16) void {
        self.strobe_timeout_ms = @min(timeout_ms, max_strobe_timeout_ms);
    }

    pub fn setTorchCurrentMa(self: *FlashController, current_ma: u16) void {
        self.torch_current_ma = @min(current_ma, max_torch_current_ma);
        if (self.torch_active) {
            self.driveHardware(.torch, self.torch_current_ma, false);
        }
    }

    pub fn setStrobeCurrentMa(self: *FlashController, current_ma: u16) void {
        self.strobe_current_ma = @min(current_ma, max_strobe_current_ma);
    }

    pub fn triggerStrobe(self: *FlashController, low_light: bool, thermal: ThermalStatus) bool {
        if (!thermal.allowsFlash()) {
            self.quench();
            self.thermal_locked = true;
            return false;
        }
        const should_fire = switch (self.mode) {
            .on_strobe => true,
            .auto => low_light,
            .torch, .off => false,
        };
        if (!should_fire) return false;
        self.strobe_active = true;
        self.strobe_elapsed_ms = 0;
        self.strobe_fire_count +|= 1;
        self.driveHardware(.flash_strobe, self.strobe_current_ma, true);
        return true;
    }

    pub fn stopStrobe(self: *FlashController, thermal: ThermalStatus) void {
        const was_strobe = self.strobe_active;
        self.strobe_active = false;
        self.strobe_elapsed_ms = 0;
        if (was_strobe) {
            if (self.torch_active and thermal.allowsFlash()) {
                self.driveHardware(.torch, self.torch_current_ma, false);
            } else {
                self.driveHardware(.shutdown, 0, false);
            }
        }
    }

    pub fn tick(self: *FlashController, dt_ms: u32, thermal: ThermalStatus) void {
        if (!thermal.allowsFlash()) {
            if (self.torch_active or self.strobe_active or self.mode != .off) {
                self.quench();
                self.thermal_locked = true;
            }
            return;
        }
        self.thermal_locked = false;
        if (self.strobe_active) {
            const next_elapsed = @as(u64, self.strobe_elapsed_ms) + dt_ms;
            if (next_elapsed >= self.strobe_timeout_ms) {
                self.stopStrobe(thermal);
            } else {
                self.strobe_elapsed_ms = @intCast(next_elapsed);
            }
        }
    }

    pub fn quench(self: *FlashController) void {
        self.torch_active = false;
        self.strobe_active = false;
        self.strobe_elapsed_ms = 0;
        if (self.mode == .torch) {
            self.mode = .off;
        }
        self.driveHardware(.shutdown, 0, false);
    }
};

pub const RailSequenceLog = enum(u8) {
    cam_pwr_en_high,
    cam_3v3_stable,
    mipi_1v8_stable,
    i2c_isolator_ready,
    imx708_init_stream,
    dw9807_vcm_ready,
    flash_quench,
    imx708_standby,
    dw9807_powerdown,
    i2c_isolator_off,
    mipi_1v8_off,
    cam_3v3_off,
    cam_pwr_en_low,
};

pub const SensorController = struct {
    pub const max_log_entries: usize = 32;

    state: SensorState = .off,
    backend_attached: bool = false,
    rails: RailState = .{},
    preview_mode: PreviewMode = .du_4hz_dither,
    resolution: CaptureResolution = .hd_2304x1296,
    mono_filter: MonoFilter = .standard,
    af_state: AfState = .idle,
    af_roi: AfRoi = .{},
    vcm_dac_code: u10 = 512,
    af_score: u16 = 0,
    af_elapsed_ms: u16 = 0,
    af_step_elapsed_ms: u16 = 0,
    af_sweep_idx: u8 = 0,
    af_best_dac: u10 = 512,
    af_best_score: u16 = 0,
    af_saw_sample: bool = false,
    vcm_writes: u32 = 0,
    ev_thirds: i8 = 0,
    ae: AeTelemetry = .{},
    flash: FlashController = .{},
    vcm_hook: ?VcmHardwareHook = null,
    ae_hook: ?AeHardwareHook = null,
    thermal: ThermalStatus = .normal,
    low_light_detected: bool = false,
    preview_frames_rendered: u32 = 0,
    preview_accum_ms: u32 = 0,
    seq_log: [max_log_entries]RailSequenceLog = @splat(.cam_pwr_en_low),
    seq_log_len: usize = 0,

    pub fn init() SensorController {
        return .{};
    }

    pub fn attachBackend(self: *SensorController, attached: bool) void {
        self.backend_attached = attached;
        if (!attached) {
            self.safeShutdown();
            self.ae = .{};
        }
    }

    pub fn attachFlashHook(self: *SensorController, hook: ?FlashHardwareHook) void {
        self.flash.attachHardwareHook(hook);
    }

    pub fn attachVcmHook(self: *SensorController, hook: ?VcmHardwareHook) void {
        self.vcm_hook = hook;
    }

    pub fn attachAeHook(self: *SensorController, hook: ?AeHardwareHook) void {
        self.ae_hook = hook;
    }

    fn driveVcmActive(self: *SensorController, active: bool) void {
        if (self.vcm_hook) |h| {
            if (h.set_active_fn) |fn_ptr| {
                _ = fn_ptr(h.ctx, active);
            }
        }
    }

    fn driveVcmDac(self: *SensorController, code: u10) void {
        self.vcm_dac_code = code;
        self.vcm_writes +|= 1;
        if (self.vcm_hook) |h| {
            _ = h.set_dac_fn(h.ctx, code);
        }
    }

    pub fn applyEvToHardware(self: *SensorController, scene_luma: u8) void {
        if (!self.backend_attached or !self.rails.isFullyActive()) return;
        const params = @import("filter_isp.zig").computeEvAeParams(scene_luma, self.ev_thirds);
        if (self.ae_hook) |h| {
            _ = h.apply_ev_fn(h.ctx, self.ev_thirds, params.exposure_lines, params.ana_gain_milli);
        }
    }

    pub fn updateAe(self: *SensorController, ae: AeTelemetry) void {
        self.ae = ae;
    }

    pub fn powerUp(self: *SensorController) error{ ThermalCritical, BackendUnavailable }!void {
        if (!self.thermal.allowsCamera()) {
            self.safeShutdown();
            return error.ThermalCritical;
        }
        if (!self.backend_attached) {
            return error.BackendUnavailable;
        }
        if (self.state != .off and self.state != .fault) return;
        self.seq_log_len = 0;
        self.state = .powering_up;

        self.rails.cam_pwr_en = true;
        self.logStep(.cam_pwr_en_high);
        self.rails.cam_3v3_ldo = true;
        self.logStep(.cam_3v3_stable);
        self.rails.mipi_1v8_host = true;
        self.logStep(.mipi_1v8_stable);
        self.rails.i2c_isolator_en = true;
        self.logStep(.i2c_isolator_ready);
        self.rails.sensor_streaming = true;
        self.logStep(.imx708_init_stream);
        self.rails.vcm_active = true;
        self.logStep(.dw9807_vcm_ready);

        self.af_state = .idle;
        self.af_elapsed_ms = 0;
        self.af_step_elapsed_ms = 0;
        self.af_sweep_idx = 0;
        self.af_best_dac = 512;
        self.af_best_score = 0;
        self.af_saw_sample = false;
        self.driveVcmActive(true);
        self.driveVcmDac(512);
        self.preview_accum_ms = 0;
        self.state = .previewing;
        if (self.flash.torch_active and self.thermal.allowsFlash()) {
            self.flash.driveHardware(.torch, self.flash.torch_current_ma, false);
        }
    }

    /// Strict reverse-order shutdown: quenches TPS61052 flash first, puts
    /// IMX708 in standby, parks DW9807 VCM, isolates IIC1_CAM, and gates off
    /// +1V8_MIPI_HOST, CAM_3V3, and CAM_PWR_EN cleanly.
    pub fn safeShutdown(self: *SensorController) void {
        if (self.state == .off and !self.rails.isPowered() and !self.flash.torch_active and !self.flash.strobe_active) {
            return;
        }
        self.state = .shutting_down;
        self.flash.quench();
        self.logStep(.flash_quench);
        self.rails.sensor_streaming = false;
        self.logStep(.imx708_standby);
        self.rails.vcm_active = false;
        self.driveVcmDac(0);
        self.driveVcmActive(false);
        self.af_elapsed_ms = 0;
        self.af_step_elapsed_ms = 0;
        self.af_sweep_idx = 0;
        self.af_saw_sample = false;
        self.logStep(.dw9807_powerdown);
        self.rails.i2c_isolator_en = false;
        self.logStep(.i2c_isolator_off);
        self.rails.mipi_1v8_host = false;
        self.logStep(.mipi_1v8_off);
        self.rails.cam_3v3_ldo = false;
        self.logStep(.cam_3v3_off);
        self.rails.cam_pwr_en = false;
        self.logStep(.cam_pwr_en_low);

        self.af_state = .idle;
        self.state = .off;
    }

    pub fn triggerAutofocus(self: *SensorController, x_pct: u8, y_pct: u8) bool {
        if (!self.backend_attached) return false;
        if (self.state != .previewing and self.state != .focusing) return false;
        self.af_roi = .{
            .x_pct = std.math.clamp(x_pct, 10, 90),
            .y_pct = std.math.clamp(y_pct, 10, 90),
        };
        self.af_state = .scanning;
        self.af_score = 0;
        self.af_elapsed_ms = 0;
        self.af_step_elapsed_ms = 0;
        self.af_sweep_idx = 0;
        self.af_best_dac = af_sweep_dacs[0];
        self.af_best_score = 0;
        self.af_saw_sample = false;
        self.state = .focusing;
        self.driveVcmDac(af_sweep_dacs[0]);
        return true;
    }

    /// Feed a live ROI contrast sharpness sample for the current DW9807 VCM DAC step.
    pub fn reportAfContrastSample(self: *SensorController, sharpness_score: u16) void {
        if (!self.backend_attached or self.state != .focusing) return;
        if (!self.af_saw_sample or sharpness_score >= self.af_best_score) {
            self.af_best_score = sharpness_score;
            self.af_best_dac = self.vcm_dac_code;
        }
        self.af_saw_sample = true;
    }

    pub fn completeAutofocus(self: *SensorController, locked: bool, sharpness_score: u16, dac_code: u10) void {
        if (!self.backend_attached or self.state != .focusing) return;
        self.af_state = if (locked) .locked else .failed;
        self.af_score = sharpness_score;
        self.af_elapsed_ms = 0;
        self.af_step_elapsed_ms = 0;
        self.driveVcmDac(dac_code);
        self.state = .previewing;
    }

    pub fn adjustEvThirds(self: *SensorController, delta: i8) void {
        const next_val: i16 = @as(i16, self.ev_thirds) + delta;
        self.ev_thirds = @intCast(std.math.clamp(next_val, ev_min_thirds, ev_max_thirds));
    }

    pub fn setEvThirds(self: *SensorController, val: i8) void {
        self.ev_thirds = std.math.clamp(val, ev_min_thirds, ev_max_thirds);
    }

    pub fn cycleEvThirds(self: *SensorController) void {
        if (self.ev_thirds >= ev_max_thirds) {
            self.ev_thirds = ev_min_thirds;
        } else {
            self.ev_thirds += 1;
        }
    }

    pub fn formatEv(self: *const SensorController, out: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (self.ev_thirds == 0) {
            if (out.len < 6) return out[0..0];
            w.writeSlice("0.0 EV");
            return w.written();
        }
        const abs_thirds: u8 = @abs(self.ev_thirds);
        const whole = abs_thirds / 3;
        const frac: u8 = switch (abs_thirds % 3) {
            0 => 0,
            1 => 3,
            else => 7,
        };
        const whole_digits: usize = if (whole >= 100) 3 else if (whole >= 10) 2 else 1;
        if (out.len < 1 + whole_digits + 5) return out[0..0];
        w.writeByte(if (self.ev_thirds > 0) '+' else '-');
        w.writeUint(whole);
        w.writeByte('.');
        w.writeByte('0' + frac);
        w.writeSlice(" EV");
        return w.written();
    }

    /// Formats real live AE telemetry (exposure, optional aperture, ISO).
    /// Returns `"-- \xC2\xB7 --"` when no live IMX708 AE values have been reported.
    pub fn formatExposure(self: *const SensorController, out: []u8) []const u8 {
        var tmp: [48]u8 = undefined;
        var w = ui_gfx.fmt.SliceWriter.init(&tmp);
        if (self.ae.exposure_us) |us| {
            if (us == 0) {
                w.writeSlice("--");
            } else if (us >= 1_000_000) {
                const whole = us / 1_000_000;
                const tenths = (us % 1_000_000) / 100_000;
                w.writeUint(whole);
                if (tenths != 0) {
                    w.writeByte('.');
                    w.writeUint(tenths);
                }
                w.writeByte('s');
            } else {
                const denom = @max((@as(u64, 1_000_000) + us / 2) / us, 1);
                w.writeSlice("1/");
                w.writeUint(denom);
                w.writeByte('s');
            }
        } else {
            w.writeSlice("--");
        }

        if (self.ae.aperture_tenths) |ap| {
            w.writeSlice(" \xC2\xB7 f/");
            w.writeDeciUnsigned(ap);
        }

        w.writeSlice(" \xC2\xB7 ");
        if (self.ae.iso) |iso| {
            w.writeSlice("ISO ");
            w.writeUint(iso);
        } else {
            w.writeSlice("--");
        }
        const s = w.written();
        if (s.len > out.len) return out[0..0];
        @memcpy(out[0..s.len], s);
        return out[0..s.len];
    }

    pub fn beginCapture(self: *SensorController) bool {
        if (!self.backend_attached) return false;
        if (self.state != .previewing and self.state != .focusing) return false;
        if (!self.rails.isFullyActive()) return false;
        self.state = .capturing;
        _ = self.flash.triggerStrobe(self.low_light_detected, self.thermal);
        return true;
    }

    pub fn finishCaptureToPreview(self: *SensorController) void {
        self.flash.stopStrobe(self.thermal);
        if (self.rails.isFullyActive()) {
            self.state = .previewing;
        } else {
            self.safeShutdown();
        }
    }

    pub fn updateThermal(self: *SensorController, status: ThermalStatus) void {
        self.thermal = status;
        self.flash.tick(0, status);
        if (!status.allowsCamera()) {
            self.safeShutdown();
        }
    }

    pub fn tick(self: *SensorController, dt_ms: u32) bool {
        self.flash.tick(dt_ms, self.thermal);
        var af_settled = false;
        if (self.state == .focusing) {
            const step_dt: u16 = @intCast(@min(dt_ms, std.math.maxInt(u16)));
            self.af_elapsed_ms +|= step_dt;
            self.af_step_elapsed_ms +|= step_dt;

            while (self.af_step_elapsed_ms >= af_step_interval_ms and
                self.af_sweep_idx + 1 < af_sweep_dacs.len)
            {
                self.af_step_elapsed_ms -= af_step_interval_ms;
                self.af_sweep_idx += 1;
                self.driveVcmDac(af_sweep_dacs[self.af_sweep_idx]);
            }

            const sweep_done = (self.af_sweep_idx + 1 >= af_sweep_dacs.len) and
                (self.af_step_elapsed_ms >= af_step_interval_ms);
            if (sweep_done or self.af_elapsed_ms >= af_timeout_ms) {
                const locked = self.af_saw_sample and self.af_best_score > 0;
                const final_dac: u10 = if (self.af_saw_sample) self.af_best_dac else 512;
                self.completeAutofocus(locked, self.af_best_score, final_dac);
                af_settled = true;
            }
        }
        if (self.state != .previewing and self.state != .focusing) return af_settled;
        const accum: u64 = @as(u64, self.preview_accum_ms) + dt_ms;
        const interval: u64 = self.preview_mode.frameIntervalMs();
        if (accum >= interval) {
            self.preview_accum_ms = @intCast(accum % interval);
            self.preview_frames_rendered +|= 1;
            return true;
        }
        self.preview_accum_ms = @intCast(accum);
        return af_settled;
    }

    pub fn sequenceLog(self: *const SensorController) []const RailSequenceLog {
        return self.seq_log[0..self.seq_log_len];
    }

    fn logStep(self: *SensorController, step: RailSequenceLog) void {
        if (self.seq_log_len < max_log_entries) {
            self.seq_log[self.seq_log_len] = step;
            self.seq_log_len += 1;
        }
    }
};

test "imx708+dw9807 power sequencing, safe rail shutdown order, af, ev, and tps61052 flash thermal lockout" {
    var sensor = SensorController.init();
    // Unattached backend honestly refuses powerUp, AF, capture, and reports placeholder AE.
    try std.testing.expectError(error.BackendUnavailable, sensor.powerUp());
    try std.testing.expect(!sensor.triggerAutofocus(50, 50));
    try std.testing.expect(!sensor.beginCapture());
    var ae_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("-- \xC2\xB7 --", sensor.formatExposure(&ae_buf));

    sensor.attachBackend(true);
    try sensor.powerUp();
    try std.testing.expectEqual(SensorState.previewing, sensor.state);
    try std.testing.expect(sensor.rails.isFullyActive());
    try std.testing.expectEqualSlices(RailSequenceLog, &.{
        .cam_pwr_en_high,
        .cam_3v3_stable,
        .mipi_1v8_stable,
        .i2c_isolator_ready,
        .imx708_init_stream,
        .dw9807_vcm_ready,
    }, sensor.sequenceLog());

    // Real AE telemetry formats honestly once populated.
    sensor.updateAe(.{ .exposure_us = 4000, .iso = 400, .aperture_tenths = 20 });
    try std.testing.expectEqualStrings("1/250s \xC2\xB7 f/2.0 \xC2\xB7 ISO 400", sensor.formatExposure(&ae_buf));

    // Grayscale viewfinder cadence tick.
    try std.testing.expect(!sensor.tick(100));
    try std.testing.expect(sensor.tick(150));
    try std.testing.expectEqual(@as(u32, 1), sensor.preview_frames_rendered);

    // DW9807 VCM autofocus trigger and lock.
    try std.testing.expect(sensor.triggerAutofocus(35, 65));
    try std.testing.expectEqual(SensorState.focusing, sensor.state);
    sensor.completeAutofocus(true, 812, 640);
    try std.testing.expectEqual(AfState.locked, sensor.af_state);
    try std.testing.expectEqual(@as(u10, 640), sensor.vcm_dac_code);
    try std.testing.expectEqual(SensorState.previewing, sensor.state);

    // EV bias clamp and formatting.
    var ev_buf: [16]u8 = undefined;
    sensor.adjustEvThirds(10);
    try std.testing.expectEqual(ev_max_thirds, sensor.ev_thirds);
    try std.testing.expectEqualStrings("+2.0 EV", sensor.formatEv(&ev_buf));
    sensor.adjustEvThirds(-7);
    try std.testing.expectEqualStrings("-0.3 EV", sensor.formatEv(&ev_buf));

    // TPS61052 strobe timeout clamp and thermal lockout.
    sensor.flash.setStrobeTimeoutMs(999);
    try std.testing.expectEqual(max_strobe_timeout_ms, sensor.flash.strobe_timeout_ms);
    try std.testing.expect(sensor.flash.setMode(.on_strobe, .normal));
    try std.testing.expect(sensor.beginCapture());
    try std.testing.expect(sensor.flash.strobe_active);
    _ = sensor.tick(max_strobe_timeout_ms);
    try std.testing.expect(!sensor.flash.strobe_active);
    sensor.finishCaptureToPreview();

    try std.testing.expect(sensor.flash.setMode(.torch, .normal));
    try std.testing.expect(sensor.flash.torch_active);
    sensor.updateThermal(.hot);
    try std.testing.expect(!sensor.flash.torch_active);
    try std.testing.expect(sensor.flash.thermal_locked);

    // Safe rail shutdown quenches flash and turns off rails in reverse order.
    sensor.seq_log_len = 0;
    sensor.safeShutdown();
    try std.testing.expectEqual(SensorState.off, sensor.state);
    try std.testing.expect(!sensor.rails.isPowered());
    try std.testing.expectEqual(@as(u10, 0), sensor.vcm_dac_code);
    try std.testing.expectEqualSlices(RailSequenceLog, &.{
        .flash_quench,
        .imx708_standby,
        .dw9807_powerdown,
        .i2c_isolator_off,
        .mipi_1v8_off,
        .cam_3v3_off,
        .cam_pwr_en_low,
    }, sensor.sequenceLog());
}

test "camera sensor fault injection: thermal critical powerUp, huge dt_ms wrap, minInt EV, and invalid states" {
    var cam = SensorController.init();
    // Invalid state actions while powered off are rejected cleanly.
    try std.testing.expect(!cam.triggerAutofocus(0, 255));
    try std.testing.expect(!cam.beginCapture());
    cam.completeAutofocus(true, 900, 700);
    try std.testing.expectEqual(SensorState.off, cam.state);

    // Thermal critical refuses powerUp and keeps rails unpowered.
    cam.updateThermal(.critical);
    try std.testing.expectError(error.ThermalCritical, cam.powerUp());
    try std.testing.expect(!cam.rails.isPowered());

    // Normal powerUp + extreme dt_ms must not overflow preview or strobe timers.
    cam.attachBackend(true);
    cam.updateThermal(.normal);
    try cam.powerUp();
    cam.preview_accum_ms = 100;
    cam.preview_frames_rendered = std.math.maxInt(u32);
    try std.testing.expect(cam.tick(std.math.maxInt(u32)));
    try std.testing.expectEqual(std.math.maxInt(u32), cam.preview_frames_rendered);

    try std.testing.expect(cam.flash.setMode(.on_strobe, .normal));
    cam.flash.strobe_fire_count = std.math.maxInt(u32);
    try std.testing.expect(cam.beginCapture());
    try std.testing.expectEqual(std.math.maxInt(u32), cam.flash.strobe_fire_count);
    cam.flash.strobe_elapsed_ms = 50;
    _ = cam.tick(std.math.maxInt(u32));
    try std.testing.expect(!cam.flash.strobe_active);

    // Dropped rail before finishCaptureToPreview forces safeShutdown.
    cam.rails.cam_3v3_ldo = false;
    cam.finishCaptureToPreview();
    try std.testing.expectEqual(SensorState.off, cam.state);
    try std.testing.expect(!cam.rails.isPowered());

    // Corrupt minInt(i8) ev_thirds formats safely without signed negation overflow.
    cam.ev_thirds = std.math.minInt(i8);
    var buf: [16]u8 = undefined;
    try std.testing.expect(cam.formatEv(&buf).len > 0);
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), cam.formatEv(&tiny).len);
}

test "RA8FW-2441: bounded DW9807 AF sweep completes cleanly without freezing preview and TPS61052 flash hook fires" {
    const HwMock = struct {
        flash_calls: u32 = 0,
        last_flash_mode: FlashHwMode = .shutdown,
        last_flash_ma: u16 = 0,
        last_strobe: bool = false,
        vcm_calls: u32 = 0,
        vcm_active_calls: u32 = 0,
        last_vcm_dac: u10 = 0,

        fn onFlash(raw: ?*anyopaque, mode: FlashHwMode, ma: u16, strobe: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return false));
            self.flash_calls += 1;
            self.last_flash_mode = mode;
            self.last_flash_ma = ma;
            self.last_strobe = strobe;
            return true;
        }

        fn onVcmActive(raw: ?*anyopaque, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return false));
            self.vcm_active_calls += 1;
            return true;
        }

        fn onVcmDac(raw: ?*anyopaque, dac: u10) bool {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return false));
            self.vcm_calls += 1;
            self.last_vcm_dac = dac;
            return true;
        }
    };

    var mock = HwMock{};
    var sc = SensorController.init();
    sc.attachBackend(true);
    sc.attachFlashHook(.{ .ctx = @ptrCast(&mock), .set_flash_fn = HwMock.onFlash });
    sc.attachVcmHook(.{ .ctx = @ptrCast(&mock), .set_active_fn = HwMock.onVcmActive, .set_dac_fn = HwMock.onVcmDac });
    try sc.powerUp();
    try std.testing.expectEqual(@as(u32, 1), mock.vcm_active_calls);
    try std.testing.expectEqual(@as(u10, 512), mock.last_vcm_dac);

    try std.testing.expect(sc.flash.setMode(.torch, .normal));
    try std.testing.expectEqual(FlashHwMode.torch, mock.last_flash_mode);
    try std.testing.expect(mock.last_flash_ma > 0 and mock.last_flash_ma <= 200);
    try std.testing.expect(!mock.last_strobe);

    try std.testing.expect(sc.flash.setMode(.on_strobe, .normal));
    try std.testing.expectEqual(FlashHwMode.shutdown, mock.last_flash_mode);

    try std.testing.expect(sc.beginCapture());
    try std.testing.expectEqual(FlashHwMode.flash_strobe, mock.last_flash_mode);
    try std.testing.expect(mock.last_flash_ma > 0 and mock.last_flash_ma <= 300);
    try std.testing.expect(mock.last_strobe);
    sc.finishCaptureToPreview();
    try std.testing.expectEqual(FlashHwMode.shutdown, mock.last_flash_mode);
    try std.testing.expect(!mock.last_strobe);

    const frames_before = sc.preview_frames_rendered;
    try std.testing.expect(sc.triggerAutofocus(40, 60));
    try std.testing.expectEqual(SensorState.focusing, sc.state);
    try std.testing.expectEqual(af_sweep_dacs[0], mock.last_vcm_dac);

    var elapsed: u32 = 0;
    while (sc.state == .focusing and elapsed < 2000) : (elapsed += 120) {
        const score: u16 = if (sc.vcm_dac_code == 640) 980 else 200;
        sc.reportAfContrastSample(score);
        _ = sc.tick(120);
    }
    try std.testing.expectEqual(SensorState.previewing, sc.state);
    try std.testing.expectEqual(AfState.locked, sc.af_state);
    try std.testing.expectEqual(@as(u10, 640), sc.vcm_dac_code);
    try std.testing.expectEqual(@as(u10, 640), mock.last_vcm_dac);
    try std.testing.expect(sc.preview_frames_rendered > frames_before);
    try std.testing.expect(elapsed <= af_timeout_ms);

    try std.testing.expect(sc.triggerAutofocus(50, 50));
    try std.testing.expect(sc.tick(af_timeout_ms));
    try std.testing.expectEqual(SensorState.previewing, sc.state);
    try std.testing.expectEqual(AfState.failed, sc.af_state);
}

test "RA8FW-2444/2597: Document/Whiteboard preset, filter tooltips, and friendly flash labels" {
    try std.testing.expectEqualStrings("DOC", MonoFilter.document.label());
    try std.testing.expect(MonoFilter.yellow.tooltip().len > 0);
    try std.testing.expect(MonoFilter.red.tooltip().len > 0);
    try std.testing.expect(MonoFilter.document.tooltip().len > 0);
    // Document preset pushes dark ink near 0 and paper near 255.
    try std.testing.expect(MonoFilter.document.mapLuma(80, 0, false) < 25);
    try std.testing.expect(MonoFilter.document.mapLuma(180, 0, false) > 235);
    try std.testing.expectEqual(MonoFilter.document, MonoFilter.red.next());
    try std.testing.expectEqual(MonoFilter.standard, MonoFilter.document.next());
    try std.testing.expectEqualStrings("Flash", FlashMode.on_strobe.friendlyLabel());
    try std.testing.expectEqualStrings("Light", FlashMode.torch.friendlyLabel());
    try std.testing.expectEqualStrings("3 MP", CaptureResolution.hd_2304x1296.shortLabel());
}
