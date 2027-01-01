//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware-facing device settings and telemetry models for the Settings app:
//! Display refresh/frontlight, 2S battery health & BQ25798/MAX17261/TPS25751S
//! power/PD status, SD/NOR storage usage, and TMP1075 thermal telemetry.
//! All live hardware telemetry fields default to `null` / absent until polled.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const RefreshPreference = enum(u8) {
    quality_gc16,
    balanced_gc4,
    fast_du,
    ultra_a2,

    pub fn label(self: RefreshPreference) []const u8 {
        return switch (self) {
            .quality_gc16 => "GC16 Crisp",
            .balanced_gc4 => "GC4 Balanced",
            .fast_du => "DU4 Fast",
            .ultra_a2 => "A2 Turbo",
        };
    }

    pub fn plainLabel(self: RefreshPreference) []const u8 {
        return switch (self) {
            .quality_gc16 => "Crisp",
            .balanced_gc4 => "Balanced",
            .fast_du => "Fast",
            .ultra_a2 => "Turbo",
        };
    }

    pub fn shortCode(self: RefreshPreference) []const u8 {
        return switch (self) {
            .quality_gc16 => "GC16",
            .balanced_gc4 => "GC4",
            .fast_du => "DU4",
            .ultra_a2 => "A2",
        };
    }

    pub fn subtitle(self: RefreshPreference) []const u8 {
        return switch (self) {
            .quality_gc16 => "16-Gray Books",
            .balanced_gc4 => "4-Gray Smooth",
            .fast_du => "Fast Text UI",
            .ultra_a2 => "8Hz Max Speed",
        };
    }

    pub fn next(self: RefreshPreference) RefreshPreference {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const SleepCoverMode = enum(u8) {
    auto = 0,
    book = 1,
    now_playing = 2,
    minimal = 3,

    pub fn label(self: SleepCoverMode) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .book => "Book Cover",
            .now_playing => "Now Playing",
            .minimal => "Minimal",
        };
    }

    pub fn next(self: SleepCoverMode) SleepCoverMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const AudioSafetySettings = struct {
    max_volume_lock_step: u8 = 199,
    quiet_mic_call_mode: bool = true,
    auto_switch_on_jack: bool = true,
    sleep_cover_mode: SleepCoverMode = .auto,
};

pub const DisplaySettings = struct {
    pub const min_gc16_cadence: u8 = 1;
    pub const max_gc16_cadence: u8 = 30;
    pub const min_sleep_s: u16 = 30;
    pub const max_sleep_s: u16 = 3600;
    pub const sleep_presets_s = [_]u16{ 60, 180, 300, 600, 1800, 3600 };
    pub const min_vcom_mv: i16 = -2500;
    pub const max_vcom_mv: i16 = -500;

    refresh_pref: RefreshPreference = .quality_gc16,
    gc16_cadence_pages: u8 = 6,
    frontlight_warm_pct: u8 = 35,
    frontlight_cool_pct: u8 = 35,
    frontlight_enabled: bool = true,
    saved_warm_pct: u8 = 35,
    saved_cool_pct: u8 = 35,
    auto_frontlight: bool = false,
    sleep_timeout_s: u16 = 300,
    theme_preset: ui_gfx.ThemePreset = .epaper_light,
    rotation_deg: u16 = 0,
    rotation_locked: bool = false,
    sleep_mode: ui_gfx.sleep_screen.SleepMode = .book_cover,
    vcom_mv: i16 = -1500,
    gamma_idx: u8 = 1,
    owner_note_buf: [64]u8 = @splat(0),
    owner_note_len: u8 = 0,

    pub fn setWarmPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_warm_pct = @min(pct, 100);
        if (self.frontlight_warm_pct > 0) {
            self.frontlight_enabled = true;
            self.saved_warm_pct = self.frontlight_warm_pct;
        }
    }

    pub fn setCoolPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_cool_pct = @min(pct, 100);
        if (self.frontlight_cool_pct > 0) {
            self.frontlight_enabled = true;
            self.saved_cool_pct = self.frontlight_cool_pct;
        }
    }

    pub fn toggleFrontlight(self: *DisplaySettings) void {
        if (self.frontlight_enabled and (self.frontlight_warm_pct > 0 or self.frontlight_cool_pct > 0)) {
            self.saved_warm_pct = self.frontlight_warm_pct;
            self.saved_cool_pct = self.frontlight_cool_pct;
            self.frontlight_warm_pct = 0;
            self.frontlight_cool_pct = 0;
            self.frontlight_enabled = false;
        } else {
            self.frontlight_warm_pct = if (self.saved_warm_pct == 0 and self.saved_cool_pct == 0) 35 else self.saved_warm_pct;
            self.frontlight_cool_pct = if (self.saved_warm_pct == 0 and self.saved_cool_pct == 0) 35 else self.saved_cool_pct;
            self.frontlight_enabled = true;
        }
    }

    pub fn setGc16Cadence(self: *DisplaySettings, pages: u8) void {
        self.gc16_cadence_pages = std.math.clamp(pages, min_gc16_cadence, max_gc16_cadence);
    }

    pub fn stepGc16Cadence(self: *DisplaySettings, dir: i8) void {
        const next: i16 = @as(i16, self.gc16_cadence_pages) + (if (dir > 0) @as(i16, 1) else -1);
        self.gc16_cadence_pages = @intCast(std.math.clamp(next, min_gc16_cadence, max_gc16_cadence));
    }

    pub fn setSleepTimeout(self: *DisplaySettings, seconds: u16) void {
        self.sleep_timeout_s = std.math.clamp(seconds, min_sleep_s, max_sleep_s);
    }

    pub fn stepSleepTimeout(self: *DisplaySettings, dir: i8) void {
        var idx: usize = 0;
        for (sleep_presets_s, 0..) |p, i| {
            if (self.sleep_timeout_s >= p) idx = i;
        }
        if (dir > 0) {
            if (idx + 1 < sleep_presets_s.len) idx += 1;
        } else if (dir < 0) {
            if (idx > 0) idx -= 1;
        }
        self.sleep_timeout_s = sleep_presets_s[idx];
    }

    pub fn formatSleepTimeout(seconds: u16, out: []u8) []const u8 {
        if (seconds >= 3600) return "Never";
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (seconds >= 60 and (seconds % 60) == 0) {
            w.writeUint(seconds / 60);
            w.writeSlice(" min");
        } else {
            w.writeUint(seconds);
            w.writeSlice(" sec");
        }
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn cycleThemePreset(self: *DisplaySettings) void {
        self.theme_preset = self.theme_preset.next();
    }

    pub fn rotateCw(self: *DisplaySettings) void {
        self.rotation_deg = (self.rotation_deg + 90) % 360;
    }

    pub fn cycleSleepMode(self: *DisplaySettings) void {
        const next_int: u8 = (@backingInt(self.sleep_mode) + 1) % 4;
        self.sleep_mode = @fromBackingInt(@intCast(next_int));
    }

    pub fn sleepModeLabel(self: *const DisplaySettings) []const u8 {
        return switch (self.sleep_mode) {
            .book_cover => "Book Cover",
            .minimal_card => "Minimal Clock",
            .progress_focus => "Progress Ring",
            .custom_message => "Owner Note",
        };
    }

    pub fn stepVcomMv(self: *DisplaySettings, dir: i8) void {
        const delta: i16 = if (dir > 0) 50 else -50;
        self.vcom_mv = std.math.clamp(self.vcom_mv + delta, min_vcom_mv, max_vcom_mv);
    }

    pub fn cycleGamma(self: *DisplaySettings) void {
        self.gamma_idx = (self.gamma_idx + 1) % 3;
    }

    pub fn gammaLabel(self: *const DisplaySettings) []const u8 {
        return switch (self.gamma_idx) {
            0 => "Soft",
            1 => "Standard",
            else => "Crisp",
        };
    }

    pub fn ownerNote(self: *const DisplaySettings) []const u8 {
        return self.owner_note_buf[0..self.owner_note_len];
    }

    pub fn setOwnerNote(self: *DisplaySettings, note: []const u8) void {
        self.owner_note_len = ui_gfx.copyBounded(self.owner_note_buf.len, &self.owner_note_buf, note);
    }
};

/// Zero-heap platform hook syncing Settings -> Display knobs to Reader, Compositor,
/// PowerGovernor, EPD driver, OrientationManager, and `DEVICE.JSN` persistence (`RA8FW-2390`/`2559`).
pub const DisplayControlHook = struct {
    ctx: ?*anyopaque = null,
    onDisplayChanged: ?*const fn (ctx: ?*anyopaque, disp: *const DisplaySettings) void = null,
};

pub const ChargeState = enum(u8) {
    discharging,
    trickle,
    fast_charge,
    taper,
    full,
    fault,

    pub fn label(self: ChargeState) []const u8 {
        return switch (self) {
            .discharging => "Discharging",
            .trickle => "Trickle",
            .fast_charge => "Fast Charge",
            .taper => "CV Taper",
            .full => "Full",
            .fault => "Charger Fault",
        };
    }

    pub fn isCharging(self: ChargeState) bool {
        return self == .trickle or self == .fast_charge or self == .taper;
    }
};

pub const PdVoltage = enum(u8) {
    none,
    v5,
    v9,
    v12,
    v15,
    v20,

    pub fn volts(self: PdVoltage) u8 {
        return switch (self) {
            .none => 0,
            .v5 => 5,
            .v9 => 9,
            .v12 => 12,
            .v15 => 15,
            .v20 => 20,
        };
    }

    pub fn fromMv(mv: u16) PdVoltage {
        if (mv >= 18_000) return .v20;
        if (mv >= 14_000) return .v15;
        if (mv >= 11_000) return .v12;
        if (mv >= 8_000) return .v9;
        if (mv >= 4_500) return .v5;
        return .none;
    }
};

pub const PowerStatus = struct {
    // 2S LiPo pack bounds (BQ25798 + MAX17261)
    pub const min_2s_mv: u16 = 6000;
    pub const max_2s_mv: u16 = 8400;

    soc_pct: ?u8 = null,
    pack_mv: ?u16 = null,
    cell_delta_mv: ?u16 = null,
    current_ma: ?i16 = null,
    health_pct: ?u8 = null,
    cycle_count: ?u16 = null,
    time_to_empty_min: ?u16 = null,
    time_to_full_min: ?u16 = null,
    charge_state: ?ChargeState = null,
    charge_limit_80_pct: bool = false,
    pd_voltage: PdVoltage = .none,
    pd_mv: ?u16 = null,
    pd_watts: ?u16 = null,
    desktop_amp_capable: bool = false,
    usb_vbus_present: bool = false,
    battery_bypass_active: bool = false,

    pub fn packPowerMw(self: *const PowerStatus) ?i32 {
        const mv = self.pack_mv orelse return null;
        const ma = self.current_ma orelse return null;
        return @divTrunc(@as(i32, mv) * @as(i32, ma), 1000);
    }

    /// Formats battery power directionally (`"+3.20 W chg"` / `"1.85 W draw"` / `"0.00 W idle"`).
    pub fn formatDirectionalPower(mw_opt: ?i32, out: []u8) []const u8 {
        const mw = mw_opt orelse return "-- W";
        var w = ui_gfx.fmt.SliceWriter.init(out);
        const abs_mw: u32 = @abs(mw);
        if (mw > 25) w.writeByte('+');
        const whole_w = abs_mw / 1000;
        const centi_w = (abs_mw % 1000 + 5) / 10;
        w.writeUint(whole_w);
        w.writeByte('.');
        w.writeUintPad(@min(centi_w, 99), 2, '0');
        w.writeSlice(if (mw > 25) " W chg" else if (mw < -25) " W draw" else " W idle");
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn isCharging(self: *const PowerStatus) bool {
        return if (self.charge_state) |cs| cs.isCharging() else false;
    }

    pub fn pdVolts(self: *const PowerStatus) ?u8 {
        if (self.pd_mv) |mv| return @intCast(mv / 1000);
        if (self.pd_voltage != .none) return self.pd_voltage.volts();
        if (self.pd_watts != null) return 0;
        return null;
    }

    pub fn isLowBatteryWarning(self: *const PowerStatus) bool {
        if (self.isCharging()) return false;
        const soc = self.soc_pct orelse return false;
        return soc <= 15;
    }

    pub fn isCriticalBattery(self: *const PowerStatus) bool {
        if (self.isCharging()) return false;
        const soc = self.soc_pct orelse return false;
        return soc <= 8;
    }

    /// Fail-closed OTA battery guard: requires known SoC >= 20% or active charging (and no charger fault).
    pub fn allowsOtaUpdate(self: *const PowerStatus) bool {
        if (self.charge_state) |cs| {
            if (cs == .fault) return false;
            if (cs.isCharging()) return true;
        }
        const soc = self.soc_pct orelse return false;
        return soc >= 20;
    }

    pub fn syncChargeLimitFromGovernor(self: *PowerStatus, enabled: bool) void {
        self.charge_limit_80_pct = enabled;
    }

    pub fn updateTelemetry(self: *PowerStatus, incoming: PowerStatus) void {
        const keep_limit = self.charge_limit_80_pct;
        self.* = incoming;
        self.charge_limit_80_pct = keep_limit;
        if (self.soc_pct) |v| self.soc_pct = @min(v, 100);
        if (self.health_pct) |v| self.health_pct = @min(v, 100);
        if (self.pd_mv) |mv| {
            if (self.pd_voltage == .none) self.pd_voltage = PdVoltage.fromMv(mv);
        } else if (self.pd_voltage != .none) {
            self.pd_mv = @as(u16, self.pd_voltage.volts()) * 1000;
        }
        // RA8FW-2321: Honor thermal/wet Desktop-HV lockouts computed by main.zig without overriding.
        self.desktop_amp_capable = incoming.desktop_amp_capable;
    }
};

/// Optional callback hook wired by platform/storage services for 1-tap cache cleanup.
pub const ClearCachesHook = struct {
    ctx: ?*anyopaque = null,
    clearCaches: ?*const fn (ctx: ?*anyopaque) bool = null,
};

/// Zero-heap platform hook for microSD eject, remount, USB MSC drive mode, and format (`RA8FW-2392`/`2387`).
pub const StorageControlHook = struct {
    ctx: ?*anyopaque = null,
    ejectSd: ?*const fn (ctx: ?*anyopaque) bool = null,
    remountSd: ?*const fn (ctx: ?*anyopaque) bool = null,
    toggleUsbMsc: ?*const fn (ctx: ?*anyopaque, enable: bool) bool = null,
    enterUsbDfu: ?*const fn (ctx: ?*anyopaque) bool = null,
};

/// Zero-heap platform hook for real RTC wall-clock, SNTP sync, and OOBE relaunch (`RA8FW-2383`/`2539`).
pub const ClockControlHook = struct {
    ctx: ?*anyopaque = null,
    onClockUpdated: ?*const fn (ctx: ?*anyopaque, clock: *const ClockInfo) void = null,
    requestSntpSync: ?*const fn (ctx: ?*anyopaque) bool = null,
    openSetupWizard: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// Human-readable RTC clock & timezone telemetry (`year == null` until RTC is synced/set).
pub const ClockInfo = struct {
    pub const tz_presets_min = [_]i16{ -480, -420, -360, -300, 0, 60, 120, 330, 480, 540 };

    year: ?u16 = null,
    month: u8 = 1,
    day: u8 = 1,
    hour: u8 = 0,
    minute: u8 = 0,
    tz_offset_min: i16 = 0,
    tz_label_buf: [16]u8 = @splat(0),
    tz_label_len: u8 = 0,
    rtc_synced: bool = false,
    clock_24h: bool = true,
    temp_fahrenheit: bool = false,
    simple_mode: bool = true,
    volume_0_100: bool = true,
    pin_enabled: bool = false,
    pin_code: [4]u8 = .{ '0', '0', '0', '0' },

    pub fn formatTimeShort(self: *const ClockInfo, out: []u8) []const u8 {
        if (self.year == null) return "--:--";
        var w = ui_gfx.fmt.SliceWriter.init(out);
        const h24 = @min(self.hour, 23);
        const min = @min(self.minute, 59);
        if (self.clock_24h) {
            w.writeUintPad(h24, 2, '0');
            w.writeByte(':');
            w.writeUintPad(min, 2, '0');
        } else {
            const h12: u8 = if (h24 % 12 == 0) 12 else h24 % 12;
            w.writeUint(h12);
            w.writeByte(':');
            w.writeUintPad(min, 2, '0');
            w.writeSlice(if (h24 >= 12) " PM" else " AM");
        }
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn stepHour(self: *ClockInfo, delta: i8) void {
        if (self.year == null) {
            self.year = 2027;
            self.month = 1;
            self.day = 1;
        }
        const cur: i16 = @intCast(@min(self.hour, 23));
        self.hour = @intCast(@mod(cur + delta, 24));
        self.rtc_synced = true;
    }

    pub fn stepMinute(self: *ClockInfo, delta: i8) void {
        if (self.year == null) {
            self.year = 2027;
            self.month = 1;
            self.day = 1;
        }
        const cur: i16 = @intCast(@min(self.minute, 59));
        self.minute = @intCast(@mod(cur + delta, 60));
        self.rtc_synced = true;
    }

    pub fn cycleTzPreset(self: *ClockInfo, dir: i8) void {
        var idx: usize = 4; // UTC default
        for (tz_presets_min, 0..) |p, i| {
            if (p == self.tz_offset_min) {
                idx = i;
                break;
            }
        }
        if (dir >= 0) {
            idx = (idx + 1) % tz_presets_min.len;
        } else {
            idx = (idx + tz_presets_min.len - 1) % tz_presets_min.len;
        }
        self.tz_offset_min = tz_presets_min[idx];
        self.tz_label_len = 0;
    }

    pub fn setTzLabel(self: *ClockInfo, label: []const u8) void {
        self.tz_label_len = ui_gfx.copyBounded(self.tz_label_buf.len, &self.tz_label_buf, label);
    }

    pub fn formatTimezone(self: *const ClockInfo, out: []u8) []const u8 {
        if (self.tz_label_len > 0) {
            var w = ui_gfx.fmt.SliceWriter.init(out);
            w.writeSlice(self.tz_label_buf[0..self.tz_label_len]);
            return if (w.overflowed) out[0..0] else w.written();
        }
        var w = ui_gfx.fmt.SliceWriter.init(out);
        w.writeSlice("UTC");
        if (self.tz_offset_min != 0) {
            w.writeByte(if (self.tz_offset_min > 0) '+' else '-');
            const abs_min: u16 = @min(@abs(self.tz_offset_min), 14 * 60);
            w.writeUintPad(abs_min / 60, 2, '0');
            w.writeByte(':');
            w.writeUintPad(abs_min % 60, 2, '0');
        }
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn formatDateTime(self: *const ClockInfo, out: []u8) []const u8 {
        var tz_buf: [20]u8 = undefined;
        const tz = self.formatTimezone(&tz_buf);
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (self.year) |yr| {
            w.writeUintPad(yr, 4, '0');
            w.writeByte('-');
            w.writeUintPad(std.math.clamp(self.month, 1, 12), 2, '0');
            w.writeByte('-');
            w.writeUintPad(std.math.clamp(self.day, 1, 31), 2, '0');
            w.writeByte(' ');
            w.writeUintPad(@min(self.hour, 23), 2, '0');
            w.writeByte(':');
            w.writeUintPad(@min(self.minute, 59), 2, '0');
            if (tz.len > 0) {
                w.writeByte(' ');
                w.writeSlice(tz);
            }
        } else {
            w.writeSlice("RTC not set");
            if (tz.len > 0) {
                w.writeSlice(" (");
                w.writeSlice(tz);
                w.writeByte(')');
            }
        }
        return if (w.overflowed) out[0..0] else w.written();
    }
};

/// Safe Mode / hardware fault banner state (inactive by default so normal UI stays uncluttered).
pub const SystemNotice = struct {
    safe_mode: bool = false,
    fault_count: u16 = 0,
    reason_buf: [64]u8 = @splat(0),
    reason_len: u8 = 0,

    pub fn isActive(self: *const SystemNotice) bool {
        return self.safe_mode or self.fault_count > 0 or self.reason_len > 0;
    }

    pub fn reason(self: *const SystemNotice) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }

    pub fn setReason(self: *SystemNotice, msg: []const u8) void {
        self.reason_len = ui_gfx.copyBounded(self.reason_buf.len, &self.reason_buf, msg);
    }

    pub fn clear(self: *SystemNotice) void {
        self.safe_mode = false;
        self.fault_count = 0;
        self.reason_len = 0;
    }
};

pub const StorageInfo = struct {
    sd_present: bool = false,
    sd_mounted: bool = false,
    stats_valid: bool = false,
    sd_total_mib: u32 = 0,
    sd_books_mib: u32 = 0,
    sd_audio_mib: u32 = 0,
    sd_photos_mib: u32 = 0,
    sd_apps_mib: u32 = 0,
    sd_caches_mib: u32 = 0,
    sd_other_mib: u32 = 0,
    nor_total_mib: ?u32 = null,
    nor_used_mib: ?u32 = null,
    usb_msc_active: bool = false,

    pub fn sdUsedMib(self: *const StorageInfo) u32 {
        if (!self.stats_valid or !self.sd_mounted) return 0;
        const sum = @as(u64, self.sd_books_mib) + self.sd_audio_mib +
            self.sd_photos_mib + self.sd_apps_mib + self.sd_caches_mib + self.sd_other_mib;
        return @intCast(@min(sum, self.sd_total_mib));
    }

    pub fn sdFreeMib(self: *const StorageInfo) u32 {
        if (!self.stats_valid or !self.sd_mounted) return 0;
        const used = self.sdUsedMib();
        return self.sd_total_mib - used;
    }

    pub fn norFreeMib(self: *const StorageInfo) ?u32 {
        const total = self.nor_total_mib orelse return null;
        const used = self.nor_used_mib orelse return null;
        return total - @min(used, total);
    }

    pub fn clearCaches(self: *StorageInfo) u32 {
        const freed = self.sd_caches_mib;
        self.sd_caches_mib = 0;
        return freed;
    }

    /// Formats a size in MiB into human-readable MB or GB (`512 -> "512 MB"`, `2048 -> "2.0 GB"`).
    pub fn formatSizeMib(mib: u32, out: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (mib >= 1024) {
            const tenths: u64 = (@as(u64, mib) * 10 + 512) / 1024;
            w.writeDeciUnsigned(tenths);
            w.writeSlice(" GB");
        } else {
            w.writeUint(mib);
            w.writeSlice(" MB");
        }
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn safeEjectSd(self: *StorageInfo) bool {
        if (!self.sd_mounted) return false;
        self.sd_mounted = false;
        return true;
    }

    pub fn remountSd(self: *StorageInfo) bool {
        if (!self.sd_present or self.sd_mounted) return false;
        self.sd_mounted = true;
        return true;
    }
};

pub const ThermalTier = enum(u8) {
    normal,
    warm_throttle,
    hot_disable_desktop_amp,
    critical_shutdown,

    pub fn label(self: ThermalTier) []const u8 {
        return switch (self) {
            .normal => "Normal",
            .warm_throttle => "Warm (Throttled)",
            .hot_disable_desktop_amp => "Hot (Desktop Amp Locked)",
            .critical_shutdown => "Critical (Shutdown Pending)",
        };
    }
};

pub const ThermalTelemetry = struct {
    board_temp_dc: ?i16 = null,
    amp_temp_dc: ?i16 = null,
    epd_pmic_temp_dc: ?i16 = null,
    battery_temp_dc: ?i16 = null,
    tier: ?ThermalTier = null,

    pub fn anyValid(self: *const ThermalTelemetry) bool {
        return self.board_temp_dc != null or
            self.amp_temp_dc != null or
            self.epd_pmic_temp_dc != null or
            self.battery_temp_dc != null;
    }

    pub fn peakTempDc(self: *const ThermalTelemetry) ?i16 {
        const vals = [_]?i16{
            self.board_temp_dc,
            self.amp_temp_dc,
            self.epd_pmic_temp_dc,
            self.battery_temp_dc,
        };
        var best: ?i16 = null;
        for (vals) |v_opt| {
            if (v_opt) |v| {
                best = if (best) |cur| @max(cur, v) else v;
            }
        }
        return best;
    }

    pub fn formatTempC(temp_dc: i16, out: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        w.writeSignedDeci(temp_dc, false);
        w.writeSlice(" C");
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn formatOptTempC(temp_dc: ?i16, out: []u8) []const u8 {
        return if (temp_dc) |v| formatTempC(v, out) else "--.- C";
    }

    pub fn formatTempF(temp_dc: i16, out: []u8) []const u8 {
        // F_tenths = (C_tenths * 9) / 5 + 320
        const f_dc: i32 = @divTrunc(@as(i32, temp_dc) * 9, 5) + 320;
        const clamped: i16 = @intCast(std.math.clamp(f_dc, std.math.minInt(i16), std.math.maxInt(i16)));
        var w = ui_gfx.fmt.SliceWriter.init(out);
        w.writeSignedDeci(clamped, false);
        w.writeSlice(" F");
        return if (w.overflowed) out[0..0] else w.written();
    }

    pub fn formatOptTemp(temp_dc: ?i16, fahrenheit: bool, out: []u8) []const u8 {
        if (!fahrenheit) return formatOptTempC(temp_dc, out);
        return if (temp_dc) |v| formatTempF(v, out) else "--.- F";
    }
};

test "honest defaults: unpolled power, storage, and thermal telemetry start null/absent" {
    const pwr = PowerStatus{};
    try std.testing.expectEqual(@as(?u8, null), pwr.soc_pct);
    try std.testing.expectEqual(@as(?u16, null), pwr.pack_mv);
    try std.testing.expectEqual(@as(?u16, null), pwr.cell_delta_mv);
    try std.testing.expectEqual(@as(?i16, null), pwr.current_ma);
    try std.testing.expectEqual(@as(?u8, null), pwr.health_pct);
    try std.testing.expectEqual(@as(?u16, null), pwr.cycle_count);
    try std.testing.expectEqual(@as(?u16, null), pwr.time_to_empty_min);
    try std.testing.expectEqual(@as(?ChargeState, null), pwr.charge_state);
    try std.testing.expect(!pwr.allowsOtaUpdate());
    try std.testing.expect(!pwr.desktop_amp_capable);

    const st = StorageInfo{};
    try std.testing.expect(!st.sd_present);
    try std.testing.expect(!st.sd_mounted);
    try std.testing.expect(!st.stats_valid);
    try std.testing.expectEqual(@as(u32, 0), st.sdUsedMib());
    try std.testing.expectEqual(@as(u32, 0), st.sdFreeMib());
    try std.testing.expectEqual(@as(?u32, null), st.norFreeMib());

    const th = ThermalTelemetry{};
    try std.testing.expect(!th.anyValid());
    try std.testing.expectEqual(@as(?i16, null), th.peakTempDc());
    var tbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("--.- C", ThermalTelemetry.formatOptTempC(th.peakTempDc(), &tbuf));
}

test "display, 2S power/PD health, SD/NOR storage math, and thermal formatting" {
    var disp = DisplaySettings{};
    disp.setWarmPct(150);
    try std.testing.expectEqual(@as(u8, 100), disp.frontlight_warm_pct);
    disp.setGc16Cadence(0);
    try std.testing.expectEqual(DisplaySettings.min_gc16_cadence, disp.gc16_cadence_pages);

    var pwr = PowerStatus{};
    pwr.charge_limit_80_pct = true;
    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7100,
        .charge_state = .discharging,
        .pd_voltage = .none,
        .pd_watts = 0,
    });
    try std.testing.expect(pwr.charge_limit_80_pct);
    try std.testing.expect(pwr.isLowBatteryWarning());
    try std.testing.expect(!pwr.allowsOtaUpdate());
    try std.testing.expect(!pwr.desktop_amp_capable);

    // RA8FW-2321: 30W/15V with thermal/wet lockout (desktop_amp_capable=false) must NOT be overridden to true.
    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7400,
        .charge_state = .fast_charge,
        .pd_mv = 15_000,
        .pd_watts = 30,
        .desktop_amp_capable = false,
    });
    try std.testing.expect(!pwr.desktop_amp_capable);

    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7400,
        .charge_state = .fast_charge,
        .pd_mv = 15_000,
        .pd_watts = 30,
        .desktop_amp_capable = true,
    });
    try std.testing.expect(pwr.allowsOtaUpdate());
    try std.testing.expect(pwr.desktop_amp_capable);
    try std.testing.expectEqual(PdVoltage.v15, pwr.pd_voltage);

    var st = StorageInfo{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 122_880,
        .sd_books_mib = 4_200,
        .sd_audio_mib = 42_500,
        .sd_photos_mib = 640,
        .sd_apps_mib = 128,
        .sd_other_mib = 512,
        .nor_total_mib = 64,
        .nor_used_mib = 22,
    };
    try std.testing.expectEqual(@as(u32, 47_980), st.sdUsedMib());
    try std.testing.expectEqual(@as(u32, 74_900), st.sdFreeMib());
    try std.testing.expectEqual(@as(?u32, 42), st.norFreeMib());
    try std.testing.expect(st.safeEjectSd());
    try std.testing.expectEqual(@as(u32, 0), st.sdFreeMib());

    const th = ThermalTelemetry{ .amp_temp_dc = 582, .battery_temp_dc = 260, .tier = .normal };
    try std.testing.expect(th.anyValid());
    var tbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("58.2 C", ThermalTelemetry.formatOptTempC(th.peakTempDc(), &tbuf));
}

test "device boundary hardening: charger fault blocks OTA and formatTempC handles minInt(i16)" {
    const fault_pwr = PowerStatus{
        .soc_pct = 95,
        .charge_state = .fault,
    };
    try std.testing.expect(!fault_pwr.allowsOtaUpdate());

    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("-3276.8 C", ThermalTelemetry.formatTempC(std.math.minInt(i16), &buf));
    try std.testing.expectEqualStrings("3276.7 C", ThermalTelemetry.formatTempC(std.math.maxInt(i16), &buf));
    try std.testing.expectEqualStrings("-0.5 C", ThermalTelemetry.formatTempC(-5, &buf));
    try std.testing.expectEqualStrings("", ThermalTelemetry.formatTempC(std.math.minInt(i16), buf[0..3]));
}

test "storage caches, readable GB/MB formatting, RTC clock/timezone, and system notice" {
    var st = StorageInfo{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 65_536,
        .sd_books_mib = 1_536,
        .sd_audio_mib = 10_240,
        .sd_photos_mib = 512,
        .sd_apps_mib = 128,
        .sd_caches_mib = 384,
        .sd_other_mib = 200,
    };
    try std.testing.expectEqual(@as(u32, 13_000), st.sdUsedMib());
    try std.testing.expectEqual(@as(u32, 52_536), st.sdFreeMib());
    const freed = st.clearCaches();
    try std.testing.expectEqual(@as(u32, 384), freed);
    try std.testing.expectEqual(@as(u32, 0), st.sd_caches_mib);
    try std.testing.expectEqual(@as(u32, 12_616), st.sdUsedMib());

    var sbuf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0 MB", StorageInfo.formatSizeMib(0, &sbuf));
    try std.testing.expectEqualStrings("512 MB", StorageInfo.formatSizeMib(512, &sbuf));
    try std.testing.expectEqualStrings("1.0 GB", StorageInfo.formatSizeMib(1024, &sbuf));
    try std.testing.expectEqualStrings("1.5 GB", StorageInfo.formatSizeMib(1536, &sbuf));
    try std.testing.expectEqualStrings("120.0 GB", StorageInfo.formatSizeMib(122_880, &sbuf));

    var clk = ClockInfo{};
    var cbuf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("RTC not set (UTC)", clk.formatDateTime(&cbuf));
    clk = .{ .year = 2026, .month = 12, .day = 30, .hour = 9, .minute = 5, .tz_offset_min = -480, .rtc_synced = true };
    try std.testing.expectEqualStrings("2026-12-30 09:05 UTC-08:00", clk.formatDateTime(&cbuf));
    clk.setTzLabel("PST");
    try std.testing.expectEqualStrings("2026-12-30 09:05 PST", clk.formatDateTime(&cbuf));

    var notice = SystemNotice{};
    try std.testing.expect(!notice.isActive());
    notice.safe_mode = true;
    notice.setReason("Watchdog reset recovered");
    try std.testing.expect(notice.isActive());
    try std.testing.expectEqualStrings("Watchdog reset recovered", notice.reason());
    notice.clear();
    try std.testing.expect(!notice.isActive());
}
