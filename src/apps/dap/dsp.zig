//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Audio DSP control state for the DAP app:
//! 10-band ISO EQ with presets and custom editor, Bauer/Meier crossfeed,
//! loudness normalization, and 0.5 dB precision volume control with
//! output-route safety capping.

const std = @import("std");
const board = @import("board");

pub const eq_band_count: usize = 10;
pub const eq_min_half_db: i8 = -24;
pub const eq_max_half_db: i8 = 24;

pub const eq_band_hz: [eq_band_count]u16 = .{
    31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000,
};

pub const EqPreset = enum(u8) {
    flat,
    reference,
    bass_boost,
    vocal,
    classical,
    jazz,
    rock,
    electronic,
    warm_tube,
    custom,

    pub fn label(self: EqPreset) []const u8 {
        return switch (self) {
            .flat => "Flat",
            .reference => "Reference",
            .bass_boost => "Bass Boost",
            .vocal => "Vocal",
            .classical => "Classical",
            .jazz => "Jazz",
            .rock => "Rock",
            .electronic => "Electronic",
            .warm_tube => "Warm Tube",
            .custom => "Custom",
        };
    }

    pub fn gainsHalfDb(self: EqPreset) [eq_band_count]i8 {
        return switch (self) {
            .flat => .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .reference => .{ 1, 1, 0, 0, 0, 0, 0, 1, 1, 0 },
            .bass_boost => .{ 8, 7, 5, 2, 0, 0, 0, 0, 1, 1 },
            .vocal => .{ -3, -2, 0, 2, 5, 6, 4, 2, 0, -2 },
            .classical => .{ 3, 2, 1, 0, 0, 0, 1, 2, 3, 4 },
            .jazz => .{ 3, 2, 1, 2, -1, -1, 0, 2, 3, 2 },
            .rock => .{ 5, 4, 2, 0, -2, -1, 2, 4, 5, 4 },
            .electronic => .{ 7, 6, 3, 0, -2, 0, 2, 4, 6, 5 },
            .warm_tube => .{ 4, 3, 2, 1, 0, 0, -1, -2, -3, -4 },
            .custom => .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        };
    }

    pub fn nextPreset(self: EqPreset) EqPreset {
        if (self == .custom) return .flat;
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 9));
    }
};

pub const CrossfeedMode = enum(u8) {
    off,
    subtle,
    medium,
    strong,

    pub fn label(self: CrossfeedMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .subtle => "Jan Meier (650Hz 9.5dB)",
            .medium => "Chu Moy (700Hz 6.0dB)",
            .strong => "BS2B Default (700Hz 4.5dB)",
        };
    }

    pub fn shortLabel(self: CrossfeedMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .subtle => "Meier 9.5dB",
            .medium => "Cmoy 6.0dB",
            .strong => "BS2B 4.5dB",
        };
    }

    pub fn next(self: CrossfeedMode) CrossfeedMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const LoudnessNorm = enum(u8) {
    off,
    replaygain_track,
    replaygain_album,
    ebu_r128,

    pub fn label(self: LoudnessNorm) []const u8 {
        return switch (self) {
            .off => "Off",
            .replaygain_track => "RG Track",
            .replaygain_album => "RG Album",
            .ebu_r128 => "EBU R128",
        };
    }

    pub fn next(self: LoudnessNorm) LoudnessNorm {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

/// 0.5 dB step volume controller matching ES9039Q2M attenuation scale.
/// Step 0 = -99.5 dB, Step 199 = 0.0 dB.
pub const VolumeControl = struct {
    pub const min_step: u8 = 0;
    pub const max_step: u8 = 199;
    pub const default_safe_step: u8 = 120;
    pub const safe_floor_step: u8 = 139; // -30.0 dB IEM hot-swap floor
    pub const se_route_cap_step: u8 = 155; // -22.0 dB SE safe cap
    pub const bal_route_cap_step: u8 = 175; // -12.0 dB BAL hearing-protection cap

    step: u8 = default_safe_step,
    muted: bool = false,
    limit_step: u8 = max_step,
    user_max_lock_step: u8 = max_step,

    pub fn init(initial_step: u8) VolumeControl {
        return .{ .step = @min(initial_step, max_step) };
    }

    pub fn effectiveLimit(self: *const VolumeControl) u8 {
        return @min(self.limit_step, self.user_max_lock_step);
    }

    pub fn setUserMaxLock(self: *VolumeControl, cap: u8) void {
        self.user_max_lock_step = @min(cap, max_step);
        const eff = self.effectiveLimit();
        if (self.step > eff) self.step = eff;
    }

    pub fn stepUp(self: *VolumeControl, half_db_steps: u8) void {
        self.muted = false;
        const next_val: u16 = @as(u16, self.step) + @as(u16, half_db_steps);
        self.step = @intCast(@min(next_val, self.effectiveLimit()));
    }

    pub fn stepDown(self: *VolumeControl, half_db_steps: u8) void {
        if (self.step <= half_db_steps) {
            self.step = min_step;
        } else {
            self.step -= half_db_steps;
        }
    }

    pub fn setStep(self: *VolumeControl, target: u8) void {
        self.step = @min(target, self.effectiveLimit());
    }

    pub fn setLimit(self: *VolumeControl, cap: u8) void {
        self.limit_step = @min(cap, max_step);
        if (self.step > self.limit_step) {
            self.step = self.limit_step;
        }
    }

    pub fn dropToSafeFloor(self: *VolumeControl) void {
        if (self.step > safe_floor_step) self.step = safe_floor_step;
    }

    pub fn syncRouteCap(self: *VolumeControl, is_se: bool, hearing_cap: bool, fixed_line_out: bool) void {
        const cap: u8 = if (fixed_line_out or !hearing_cap)
            max_step
        else if (is_se)
            se_route_cap_step
        else
            bal_route_cap_step;
        self.setLimit(cap);
    }

    pub fn toggleMute(self: *VolumeControl) void {
        self.muted = !self.muted;
    }

    /// Attenuation in 0.5 dB units (0 = 0.0 dB, 199 = -99.5 dB).
    pub fn attenuationHalfDb(self: *const VolumeControl) u8 {
        if (self.muted) return max_step;
        return max_step -| self.step;
    }

    /// Signed deci-dB representation (e.g. -395 means -39.5 dB).
    pub fn deciDb(self: *const VolumeControl) i16 {
        const atten: i16 = @intCast(self.attenuationHalfDb());
        return -atten * 5;
    }

    pub fn formatDb(self: *const VolumeControl, out: []u8) []const u8 {
        if (self.muted) {
            if (out.len < 4) return out[0..0];
            @memcpy(out[0..4], "MUTE");
            return out[0..4];
        }
        const atten = self.attenuationHalfDb();
        if (atten == 0) {
            if (out.len < 6) return out[0..0];
            @memcpy(out[0..6], "0.0 dB");
            return out[0..6];
        }
        const whole: u8 = atten / 2;
        const frac: u8 = if ((atten & 1) == 1) '5' else '0';
        const d_len: usize = if (whole >= 10) 2 else 1;
        const total: usize = 1 + d_len + 5;
        if (out.len < total) return out[0..0];
        var pos: usize = 0;
        out[pos] = '-';
        pos += 1;
        if (whole >= 10) {
            out[pos] = '0' + (whole / 10);
            pos += 1;
        }
        out[pos] = '0' + (whole % 10);
        pos += 1;
        out[pos] = '.';
        out[pos + 1] = frac;
        @memcpy(out[pos + 2 ..][0..3], " dB");
        return out[0..total];
    }
};

pub const DacFilterPreset = enum(u3) {
    minimum_phase = 0,
    linear_phase_fast_apodizing = 1,
    linear_phase_fast = 2,
    linear_phase_fast_low_ripple = 3,
    linear_phase_slow = 4,
    minimum_phase_fast = 5,
    minimum_phase_slow = 6,
    minimum_phase_slow_low_dispersion = 7,

    pub fn next(self: DacFilterPreset) DacFilterPreset {
        return @fromBackingInt(@intCast(@as(u3, @truncate((@as(u8, @backingInt(self)) + 1) % 8))));
    }

    pub fn label(self: DacFilterPreset) []const u8 {
        return switch (self) {
            .minimum_phase => "Minimum Phase",
            .linear_phase_fast_apodizing => "Linear Fast Apodizing",
            .linear_phase_fast => "Linear Fast",
            .linear_phase_fast_low_ripple => "Linear Low-Ripple",
            .linear_phase_slow => "Linear Slow",
            .minimum_phase_fast => "Min-Phase Fast",
            .minimum_phase_slow => "Min-Phase Slow",
            .minimum_phase_slow_low_dispersion => "Min-Phase Low-Disp",
        };
    }

    pub fn description(self: DacFilterPreset) []const u8 {
        return switch (self) {
            .minimum_phase => "Zero pre-ringing, punchy natural transients",
            .linear_phase_fast_apodizing => "Balanced reference, cleans mastering pre-echo",
            .linear_phase_fast => "Flattest frequency response to 20 kHz",
            .linear_phase_fast_low_ripple => "Ultra-low passband ripple, neutral studio",
            .linear_phase_slow => "Gentle treble roll-off, relaxed soundstage",
            .minimum_phase_fast => "Fast decay with crisp percussion attack",
            .minimum_phase_slow => "Smooth analog-like roll-off, zero pre-ring",
            .minimum_phase_slow_low_dispersion => "Low phase shift, open vocal imaging",
        };
    }

    /// Normalized filter magnitude attenuation curve across 10 frequency points (0.0..1.0 Fs).
    pub fn rolloffAtten(self: DacFilterPreset) [10]u16 {
        return switch (self) {
            .linear_phase_fast_apodizing => .{ 8, 8, 18, 52, 86, 94, 95, 95, 95, 95 },
            .linear_phase_fast => .{ 8, 8, 10, 26, 62, 88, 94, 95, 95, 95 },
            .linear_phase_fast_low_ripple => .{ 8, 8, 11, 30, 66, 89, 94, 95, 95, 95 },
            .linear_phase_slow => .{ 8, 14, 24, 38, 52, 66, 78, 88, 93, 95 },
            .minimum_phase => .{ 8, 8, 14, 38, 72, 89, 93, 95, 95, 95 },
            .minimum_phase_fast => .{ 8, 8, 12, 34, 68, 86, 92, 94, 95, 95 },
            .minimum_phase_slow => .{ 8, 16, 28, 42, 56, 69, 80, 89, 93, 95 },
            .minimum_phase_slow_low_dispersion => .{ 8, 12, 22, 36, 50, 64, 76, 86, 92, 95 },
        };
    }
};

pub const ThdCompState = struct {
    pub const max_coeff: i16 = board.audio_dsp_pro.ThdCompConfig.max_coeff;
    enabled: bool = false,
    c2_ch1: i16 = 0,
    c2_ch2: i16 = 0,
    c3_ch1: i16 = 0,
    c3_ch2: i16 = 0,

    pub fn toHardware(self: ThdCompState) board.audio_dsp_pro.ThdCompConfig {
        return .{
            .c2_ch1 = std.math.clamp(self.c2_ch1, -max_coeff, max_coeff),
            .c2_ch2 = std.math.clamp(self.c2_ch2, -max_coeff, max_coeff),
            .c3_ch1 = std.math.clamp(self.c3_ch1, -max_coeff, max_coeff),
            .c3_ch2 = std.math.clamp(self.c3_ch2, -max_coeff, max_coeff),
            .enabled = self.enabled,
        };
    }
};

pub const DspState = struct {
    pub const rg_min_half_db: i8 = -12; // -6.0 dB
    pub const rg_max_half_db: i8 = 12; // +6.0 dB

    eq_enabled: bool = true,
    peq_active: bool = false,
    peq_specs: [eq_band_count]board.audio_dsp_pro.EqBandSpec = board.audio_dsp_pro.ParametricEq.defaultSpecs(),
    preset: EqPreset = .flat,
    bands_half_db: [eq_band_count]i8 = @splat(0),
    selected_band: u8 = 0,
    crossfeed: CrossfeedMode = .off,
    loudness: LoudnessNorm = .off,
    replaygain_preamp_half_db: i8 = 0,
    replaygain_prevent_clipping: bool = true,
    active_replay_gain: board.audio_dsp_pro.ReplayGainTags = .{},
    dac_filter: DacFilterPreset = .linear_phase_fast_apodizing,
    thd_comp: ThdCompState = .{},
    preamp_half_db: i8 = 0,
    balance_half_db: i8 = 0, // -20..+20 (-10.0..+10.0 dB in 0.5 dB steps, RA8FW-2369)
    mono_downmix: bool = false,
    custom_saved_bands_half_db: [eq_band_count]i8 = @splat(0),
    has_saved_custom: bool = false,
    autoeq_name_buf: [32]u8 = @splat(0),
    autoeq_name_len: u8 = 0,
    volume: VolumeControl = .{},

    pub fn init() DspState {
        return .{};
    }

    pub fn applyPreset(self: *DspState, preset: EqPreset) void {
        self.preset = preset;
        if (preset != .custom) {
            self.peq_active = false;
            self.bands_half_db = preset.gainsHalfDb();
        }
        self.recomputePreamp();
    }

    pub fn setBandHalfDb(self: *DspState, band_idx: usize, half_db: i8) error{InvalidBand}!void {
        if (band_idx >= eq_band_count) return error.InvalidBand;
        self.bands_half_db[band_idx] = std.math.clamp(half_db, eq_min_half_db, eq_max_half_db);
        self.preset = .custom;
        self.recomputePreamp();
    }

    pub fn adjustSelectedBand(self: *DspState, delta_half_db: i8) void {
        const idx: usize = @min(self.selected_band, eq_band_count - 1);
        self.selected_band = @intCast(idx);
        const cur: i16 = self.bands_half_db[idx];
        const next_val: i16 = cur + delta_half_db;
        self.bands_half_db[idx] = @intCast(std.math.clamp(next_val, eq_min_half_db, eq_max_half_db));
        self.preset = .custom;
        self.recomputePreamp();
    }

    pub fn selectNextBand(self: *DspState) void {
        self.selected_band = @intCast((@as(usize, self.selected_band) + 1) % eq_band_count);
    }

    pub fn selectPrevBand(self: *DspState) void {
        self.selected_band = @intCast((@as(usize, self.selected_band) + eq_band_count - 1) % eq_band_count);
    }

    pub fn adjustBalanceHalfDb(self: *DspState, delta: i8) void {
        const next: i16 = @as(i16, self.balance_half_db) + delta;
        self.balance_half_db = @intCast(std.math.clamp(next, -20, 20));
    }

    pub fn resetBalance(self: *DspState) void {
        self.balance_half_db = 0;
    }

    pub fn toggleMonoDownmix(self: *DspState) void {
        self.mono_downmix = !self.mono_downmix;
    }

    pub fn resetFlat(self: *DspState) void {
        self.peq_active = false;
        self.peq_specs = board.audio_dsp_pro.ParametricEq.defaultSpecs();
        self.applyPreset(.flat);
    }

    pub fn saveCustomSlot(self: *DspState) void {
        self.custom_saved_bands_half_db = self.bands_half_db;
        self.has_saved_custom = true;
        self.preset = .custom;
    }

    pub fn adjustSelectedBandFreq(self: *DspState, up: bool) void {
        const idx: usize = @min(self.selected_band, eq_band_count - 1);
        self.peq_active = true;
        self.preset = .custom;
        const cur = self.peq_specs[idx].freq_hz;
        const step: u32 = if (cur < 100) 5 else if (cur < 1000) 25 else if (cur < 5000) 100 else 500;
        self.peq_specs[idx].freq_hz = if (up) @min(cur + step, 20_000) else @max(cur -| step, 20);
        self.peq_specs[idx].gain_tenth_db = @as(i16, self.bands_half_db[idx]) * 5;
        self.peq_specs[idx].enabled = true;
    }

    pub fn adjustSelectedBandQ(self: *DspState, up: bool) void {
        const idx: usize = @min(self.selected_band, eq_band_count - 1);
        self.peq_active = true;
        self.preset = .custom;
        const cur = self.peq_specs[idx].q_milli;
        self.peq_specs[idx].q_milli = if (up) @min(cur + 100, 12_000) else @max(cur -| 100, 200);
        self.peq_specs[idx].gain_tenth_db = @as(i16, self.bands_half_db[idx]) * 5;
        self.peq_specs[idx].enabled = true;
    }

    pub fn cycleSelectedBandKind(self: *DspState) void {
        const idx: usize = @min(self.selected_band, eq_band_count - 1);
        self.peq_active = true;
        self.preset = .custom;
        self.peq_specs[idx].kind = switch (self.peq_specs[idx].kind) {
            .peaking => .low_shelf,
            .low_shelf => .high_shelf,
            .high_shelf => .bypass,
            .bypass => .peaking,
        };
        self.peq_specs[idx].enabled = self.peq_specs[idx].kind != .bypass;
    }

    pub fn importAutoEqTxt(self: *DspState, name: []const u8, txt: []const u8) bool {
        const prof = board.autoeq_parser.parseParametricEqTxt(name, txt) orelse return false;
        self.peq_specs = prof.bands;
        self.peq_active = true;
        self.preset = .custom;
        self.eq_enabled = true;
        for (0..eq_band_count) |i| {
            const half_db: i16 = @divTrunc(prof.bands[i].gain_tenth_db, 5);
            self.bands_half_db[i] = @intCast(std.math.clamp(half_db, eq_min_half_db, eq_max_half_db));
        }
        self.preamp_half_db = @intCast(std.math.clamp(@divTrunc(prof.preamp_tenth_db, 5), -24, 0));
        const n = @min(prof.name().len, self.autoeq_name_buf.len);
        @memset(&self.autoeq_name_buf, 0);
        @memcpy(self.autoeq_name_buf[0..n], prof.name()[0..n]);
        self.autoeq_name_len = @intCast(n);
        return true;
    }

    pub fn toggleEq(self: *DspState) void {
        self.eq_enabled = !self.eq_enabled;
        self.recomputePreamp();
    }

    pub fn cycleCrossfeed(self: *DspState) void {
        self.crossfeed = self.crossfeed.next();
    }

    pub fn cycleLoudness(self: *DspState) void {
        self.loudness = self.loudness.next();
    }

    pub fn cycleDacFilter(self: *DspState) void {
        self.dac_filter = self.dac_filter.next();
    }

    pub fn setDacFilter(self: *DspState, preset: DacFilterPreset) void {
        self.dac_filter = preset;
    }

    pub fn setReplayGainPreampHalfDb(self: *DspState, half_db: i8) void {
        self.replaygain_preamp_half_db = std.math.clamp(half_db, rg_min_half_db, rg_max_half_db);
    }

    pub fn adjustReplayGainPreamp(self: *DspState, delta_half_db: i8) void {
        const next_val: i16 = @as(i16, self.replaygain_preamp_half_db) + delta_half_db;
        self.replaygain_preamp_half_db = @intCast(std.math.clamp(next_val, rg_min_half_db, rg_max_half_db));
    }

    pub fn toggleThdComp(self: *DspState) void {
        self.thd_comp.enabled = !self.thd_comp.enabled;
    }

    pub fn adjustThdC2(self: *DspState, delta: i16) void {
        const next_c1: i32 = @as(i32, self.thd_comp.c2_ch1) + delta;
        const clamped: i16 = @intCast(std.math.clamp(next_c1, -ThdCompState.max_coeff, ThdCompState.max_coeff));
        self.thd_comp.c2_ch1 = clamped;
        self.thd_comp.c2_ch2 = clamped;
        if (clamped != 0) self.thd_comp.enabled = true;
    }

    pub fn adjustThdC3(self: *DspState, delta: i16) void {
        const next_c1: i32 = @as(i32, self.thd_comp.c3_ch1) + delta;
        const clamped: i16 = @intCast(std.math.clamp(next_c1, -ThdCompState.max_coeff, ThdCompState.max_coeff));
        self.thd_comp.c3_ch1 = clamped;
        self.thd_comp.c3_ch2 = clamped;
        if (clamped != 0) self.thd_comp.enabled = true;
    }

    pub fn applyAutoEqProfile(self: *DspState, profile: board.audio_dsp_pro.AutoEqProfile) void {
        self.peq_specs = profile.bands;
        self.peq_active = profile.band_count > 0;
        self.preset = .custom;
        self.eq_enabled = true;
        for (0..eq_band_count) |i| {
            const half: i16 = @divTrunc(profile.bands[i].gain_tenth_db, 5);
            self.bands_half_db[i] = @intCast(std.math.clamp(half, eq_min_half_db, eq_max_half_db));
        }
        const pre_half: i16 = @divTrunc(profile.preamp_tenth_db, 5);
        self.preamp_half_db = @intCast(std.math.clamp(pre_half, -48, 0));
    }

    pub fn resetEqFlat(self: *DspState) void {
        self.applyPreset(.flat);
    }

    fn recomputePreamp(self: *DspState) void {
        if (!self.eq_enabled) {
            self.preamp_half_db = 0;
            return;
        }
        var max_boost: i8 = 0;
        for (self.bands_half_db) |g| {
            if (g > max_boost) max_boost = g;
        }
        self.preamp_half_db = -max_boost;
    }
};

test "10-band eq presets, custom clamping, preamp headroom, crossfeed, and 0.5 dB volume" {
    var dsp = DspState.init();
    dsp.applyPreset(.bass_boost);
    try std.testing.expectEqual(@as(i8, 8), dsp.bands_half_db[0]);
    try std.testing.expectEqual(@as(i8, -8), dsp.preamp_half_db);

    try dsp.setBandHalfDb(5, 40);
    try std.testing.expectEqual(EqPreset.custom, dsp.preset);
    try std.testing.expectEqual(eq_max_half_db, dsp.bands_half_db[5]);
    try std.testing.expectEqual(@as(i8, -24), dsp.preamp_half_db);
    try std.testing.expectError(error.InvalidBand, dsp.setBandHalfDb(10, 0));

    dsp.selectNextBand();
    try std.testing.expectEqual(@as(u8, 1), dsp.selected_band);
    dsp.adjustSelectedBand(-35);
    try std.testing.expectEqual(eq_min_half_db, dsp.bands_half_db[1]);

    dsp.toggleEq();
    try std.testing.expect(!dsp.eq_enabled);
    try std.testing.expectEqual(@as(i8, 0), dsp.preamp_half_db);

    dsp.cycleCrossfeed();
    try std.testing.expectEqual(CrossfeedMode.subtle, dsp.crossfeed);
    dsp.cycleLoudness();
    try std.testing.expectEqual(LoudnessNorm.replaygain_track, dsp.loudness);

    var buf: [16]u8 = undefined;
    dsp.volume.setStep(199);
    try std.testing.expectEqualStrings("0.0 dB", dsp.volume.formatDb(&buf));
    dsp.volume.stepDown(1);
    try std.testing.expectEqualStrings("-0.5 dB", dsp.volume.formatDb(&buf));
    try std.testing.expectEqual(@as(i16, -5), dsp.volume.deciDb());
    dsp.volume.setLimit(VolumeControl.se_route_cap_step);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, dsp.volume.step);
    dsp.volume.toggleMute();
    try std.testing.expectEqualStrings("MUTE", dsp.volume.formatDb(&buf));
    dsp.volume.stepUp(1);
    try std.testing.expect(!dsp.volume.muted);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, dsp.volume.step);
}

test "dap dsp fault injection: volume underflow/limit, invalid band, preset wrap, and tiny format buffer" {
    // Corrupt out-of-range volume step must not underflow attenuationHalfDb.
    var vol = VolumeControl{ .step = 250 };
    try std.testing.expectEqual(@as(u8, 0), vol.attenuationHalfDb());
    try std.testing.expectEqual(@as(i16, 0), vol.deciDb());
    vol.setLimit(VolumeControl.se_route_cap_step);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, vol.step);
    vol.stepUp(255);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, vol.step);
    vol.stepDown(255);
    try std.testing.expectEqual(VolumeControl.min_step, vol.step);
    var tiny_buf: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), vol.formatDb(&tiny_buf).len);

    // Out-of-range band index rejected on setBandHalfDb and clamped on adjustSelectedBand.
    var dsp = DspState.init();
    try std.testing.expectError(error.InvalidBand, dsp.setBandHalfDb(eq_band_count, 4));
    dsp.selected_band = 255;
    dsp.adjustSelectedBand(std.math.maxInt(i8));
    try std.testing.expectEqual(@as(u8, eq_band_count - 1), dsp.selected_band);
    try std.testing.expectEqual(eq_max_half_db, dsp.bands_half_db[eq_band_count - 1]);
    try std.testing.expectEqual(@as(i8, -eq_max_half_db), dsp.preamp_half_db);
    dsp.adjustSelectedBand(std.math.minInt(i8));
    try std.testing.expectEqual(eq_min_half_db, dsp.bands_half_db[eq_band_count - 1]);

    // Cycling from custom preset wraps cleanly to flat.
    try std.testing.expectEqual(EqPreset.flat, EqPreset.custom.nextPreset());
    dsp.toggleEq();
    try std.testing.expectEqual(@as(i8, 0), dsp.preamp_half_db);
}
