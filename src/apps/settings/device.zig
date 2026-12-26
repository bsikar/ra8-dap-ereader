//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware-facing device settings and telemetry models for the Settings app:
//! Display refresh/frontlight, 2S battery health & BQ25798/MAX17261/TPS25751S
//! power/PD status, SD/NOR storage usage, and TMP1075 thermal telemetry.
//! All live hardware telemetry fields default to `null` / absent until polled.

const std = @import("std");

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

pub const DisplaySettings = struct {
    pub const min_gc16_cadence: u8 = 1;
    pub const max_gc16_cadence: u8 = 30;
    pub const min_sleep_s: u16 = 30;
    pub const max_sleep_s: u16 = 3600;

    refresh_pref: RefreshPreference = .quality_gc16,
    gc16_cadence_pages: u8 = 6,
    frontlight_warm_pct: u8 = 35,
    frontlight_cool_pct: u8 = 35,
    dark_mode: bool = false,
    sleep_timeout_s: u16 = 300,

    pub fn setWarmPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_warm_pct = @min(pct, 100);
    }

    pub fn setCoolPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_cool_pct = @min(pct, 100);
    }

    pub fn setGc16Cadence(self: *DisplaySettings, pages: u8) void {
        self.gc16_cadence_pages = std.math.clamp(pages, min_gc16_cadence, max_gc16_cadence);
    }

    pub fn setSleepTimeout(self: *DisplaySettings, seconds: u16) void {
        self.sleep_timeout_s = std.math.clamp(seconds, min_sleep_s, max_sleep_s);
    }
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
    charge_state: ?ChargeState = null,
    charge_limit_80_pct: bool = false,
    pd_voltage: PdVoltage = .none,
    pd_mv: ?u16 = null,
    pd_watts: ?u16 = null,
    desktop_amp_capable: bool = false,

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
        const watts = self.pd_watts orelse 0;
        const mv = self.pd_mv orelse (@as(u16, self.pd_voltage.volts()) * 1000);
        self.desktop_amp_capable = incoming.desktop_amp_capable or (watts >= 20 and mv >= 9000);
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
    sd_other_mib: u32 = 0,
    nor_total_mib: ?u32 = null,
    nor_used_mib: ?u32 = null,

    pub fn sdUsedMib(self: *const StorageInfo) u32 {
        if (!self.stats_valid or !self.sd_mounted) return 0;
        const sum = @as(u64, self.sd_books_mib) + self.sd_audio_mib +
            self.sd_photos_mib + self.sd_apps_mib + self.sd_other_mib;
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

    pub fn safeEjectSd(self: *StorageInfo) bool {
        if (!self.sd_mounted) return false;
        self.sd_mounted = false;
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
        const neg = temp_dc < 0;
        const abs_dc: u16 = @abs(temp_dc);
        const whole = abs_dc / 10;
        const frac = abs_dc % 10;
        if (neg) {
            return std.fmt.bufPrint(out, "-{d}.{d} C", .{ whole, frac }) catch out[0..0];
        }
        return std.fmt.bufPrint(out, "{d}.{d} C", .{ whole, frac }) catch out[0..0];
    }

    pub fn formatOptTempC(temp_dc: ?i16, out: []u8) []const u8 {
        return if (temp_dc) |v| formatTempC(v, out) else "--.- C";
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

    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7400,
        .charge_state = .fast_charge,
        .pd_mv = 15_000,
        .pd_watts = 30,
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
