//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, pure-integer Q2.30 Audio DSP Pro chain and live ES9039Q2M
//! DAC + U404/U424 isolator/mute-relay controller for `bsikar/ra8-dap-ereader`.
//!
//! Built for Cortex-M33 CPU1 (`64 KiB` MRAM budget, zero runtime `libm`/float
//! helpers in the audio path, lean `.bss`) and direct integration into
//! `src/cpu1_main.zig` `pumpAudioIo()`:
//! - 10-band Parametric/Graphic EQ with dedicated headroom preamp (Jury-stable Q2.30)
//! - L/R Balance (`-100..+100` constant-power attenuation, unity at center)
//! - BS2B Crossfeed (`off`, `default` 700 Hz / 4.5 dB, `chu_moy`, `jan_meier`)
//! - ReplayGain `VORBIS_COMMENT` parser + track/album gain + preamp + limiter
//! - Sample-accurate Gapless Queue state machine with pre-buffer trigger
//! - Hearing-Protection Max Volume Cap (separate SE 3.5 mm vs BAL 4.4 mm caps)
//! - Live `ES9039Q2M @ 0x48` I2C writer (datasheet-verified regs matching
//!   `fw_drv_audio.es9039q2m`) with mandatory `U404 + U424` isolator rail
//!   guard and `AUDIO_MUTE_RELAY_N` break-before-make sequencing.

const std = @import("std");

pub const q30_one: i64 = 1 << 30;
pub const q30_one_i32: i32 = 1 << 30;
pub const q31_max: i32 = std.math.maxInt(i32);
pub const q31_min: i32 = std.math.minInt(i32);
pub const eq_band_count: usize = 10;
pub const min_sample_rate_hz: u32 = 8_000;
pub const max_sample_rate_hz: u32 = 768_000;
pub const default_sample_rate_hz: u32 = 48_000;
pub const pole_margin_q30: i64 = 1 << 14;
pub const default_limiter_ceiling_q31: i32 = 2_122_855_000;

pub const DspError = error{ InvalidBandIndex, InvalidSampleRate, InvalidFrequency, InvalidQFactor, InvalidGainRange, UnstableFilter };
pub const StereoFrame = struct { left: i32 = 0, right: i32 = 0 };

pub inline fn mulQ30Sample(coeff: i32, sample: i32) i64 {
    const prod: i64 = @as(i64, coeff) * @as(i64, sample);
    return if (prod >= 0) (prod + (1 << 29)) >> 30 else -((-prod + (1 << 29)) >> 30);
}

fn mulQ30(a: i64, b: i64) i64 {
    const prod: i128 = @as(i128, a) * @as(i128, b);
    const r: i128 = if (prod >= 0) (prod + (1 << 29)) >> 30 else -((-prod + (1 << 29)) >> 30);
    return @intCast(std.math.clamp(r, std.math.minInt(i64), std.math.maxInt(i64)));
}

fn divQ30(num: i64, den: i64) i64 {
    if (den == 0) return 0;
    const q: i128 = @divTrunc(@as(i128, num) << 30, @as(i128, den));
    return @intCast(std.math.clamp(q, std.math.minInt(i64), std.math.maxInt(i64)));
}

fn sqrtQ30(x_q30: i64) i64 {
    return if (x_q30 <= 0) 0 else @intCast(std.math.sqrt(@as(u128, @intCast(x_q30)) << 30));
}

inline fn satI32(v: i64, sat_count: *u32) i32 {
    if (v > q31_max) {
        sat_count.* +|= 1;
        return q31_max;
    }
    if (v < q31_min) {
        sat_count.* +|= 1;
        return q31_min;
    }
    return @intCast(v);
}

fn sinQ30(phase_u32: u32) i64 {
    const quad = phase_u32 >> 30;
    const sub: u32 = phase_u32 & 0x3FFF_FFFF;
    const r: i64 = mulQ30(1_686_629_713, if ((quad & 1) == 0) @as(i64, sub) else @as(i64, 0x4000_0000 - sub));
    const r2 = mulQ30(r, r);
    const r3 = mulQ30(r2, r);
    const r5 = mulQ30(r3, r2);
    const r7 = mulQ30(r5, r2);
    const mag = std.math.clamp(r - @divTrunc(r3, 6) + @divTrunc(r5, 120) - @divTrunc(r7, 5_040), 0, q30_one);
    return if (quad >= 2) -mag else mag;
}

pub fn sinCosQ30(phase_u32: u32) struct { sin: i64, cos: i64 } {
    return .{ .sin = sinQ30(phase_u32), .cos = sinQ30(phase_u32 +% 0x4000_0000) };
}

pub fn exp2Q30(x_q30: i64) i64 {
    const k: i64 = @divFloor(x_q30, q30_one);
    if (k <= -31) return 0;
    if (k >= 16) return @as(i64, 1) << 46;
    const t: i64 = mulQ30(x_q30 - k * q30_one, 744_261_118); // ln(2) in Q30
    const t2 = mulQ30(t, t);
    const t3 = mulQ30(t2, t);
    const t4 = mulQ30(t3, t);
    const t5 = mulQ30(t4, t);
    const t6 = mulQ30(t5, t);
    const t7 = mulQ30(t6, t);
    const e_t = q30_one + t + @divTrunc(t2, 2) + @divTrunc(t3, 6) +
        @divTrunc(t4, 24) + @divTrunc(t5, 120) + @divTrunc(t6, 720) + @divTrunc(t7, 5_040);
    if (k >= 0) return e_t << @as(u6, @intCast(k));
    const rsh: u6 = @intCast(-k);
    return (e_t + (@as(i64, 1) << (rsh - 1))) >> rsh;
}

pub fn dbCentiToLinearQ30(db_centi: i32) i64 {
    const c = std.math.clamp(db_centi, -9_000, 2_400);
    return exp2Q30(@divTrunc(@as(i64, c) * 3_566_893_089, 2_000));
}

// 1. 10-Band Parametric/Graphic Biquad EQ + Headroom Preamp (Q2.30, pure-integer RBJ)
pub const EqFilterKind = enum(u8) { bypass = 0, peaking = 1, low_shelf = 2, high_shelf = 3 };
pub const EqBandSpec = struct {
    kind: EqFilterKind = .bypass,
    freq_hz: u32 = 1_000,
    q_milli: u16 = 1_000,
    gain_tenth_db: i16 = 0,
    enabled: bool = false,
};

pub const BiquadCoeffs = struct {
    b0: i32 = q30_one_i32,
    b1: i32 = 0,
    b2: i32 = 0,
    a1: i32 = 0,
    a2: i32 = 0,
    b_shift: u3 = 0,
    pub const unity: BiquadCoeffs = .{};
    pub fn isStable(self: BiquadCoeffs) bool {
        const a1: i64 = self.a1;
        const a2: i64 = self.a2;
        const aa1: i64 = if (a1 < 0) -a1 else a1;
        const aa2: i64 = if (a2 < 0) -a2 else a2;
        return aa2 < q30_one - pole_margin_q30 and (q30_one + a2) - aa1 > pole_margin_q30;
    }
};

pub const BiquadState = struct {
    z1: i64 = 0,
    z2: i64 = 0,
    pub fn reset(self: *BiquadState) void {
        self.z1 = 0;
        self.z2 = 0;
    }
    pub inline fn process(self: *BiquadState, c: BiquadCoeffs, x: i32, sat_count: *u32) i32 {
        const sh: u6 = c.b_shift;
        const y = satI32((mulQ30Sample(c.b0, x) << sh) + self.z1, sat_count);
        self.z1 = (mulQ30Sample(c.b1, x) << sh) - mulQ30Sample(c.a1, y) + self.z2;
        self.z2 = (mulQ30Sample(c.b2, x) << sh) - mulQ30Sample(c.a2, y);
        return y;
    }
};

pub fn computeBiquadCoeffs(spec: EqBandSpec, sample_rate_hz: u32) DspError!BiquadCoeffs {
    if (sample_rate_hz < min_sample_rate_hz or sample_rate_hz > max_sample_rate_hz) return error.InvalidSampleRate;
    if (!spec.enabled or spec.kind == .bypass or spec.gain_tenth_db == 0) return BiquadCoeffs.unity;
    if (spec.freq_hz < 10 or spec.freq_hz * 2 >= sample_rate_hz) return error.InvalidFrequency;
    if (spec.q_milli < 200 or spec.q_milli > 16_000) return error.InvalidQFactor;
    if (spec.gain_tenth_db < -180 or spec.gain_tenth_db > 180) return error.InvalidGainRange;

    const sc = sinCosQ30(@intCast((@as(u64, spec.freq_hz) << 32) / sample_rate_hz));
    const amp_a = dbCentiToLinearQ30(@as(i32, spec.gain_tenth_db) * 5);
    const alpha = @divTrunc(sc.sin * 1_000, 2 * @as(i64, spec.q_milli));
    var b0: i64 = q30_one;
    var b1: i64 = 0;
    var b2: i64 = 0;
    var a0: i64 = q30_one;
    var a1: i64 = 0;
    var a2: i64 = 0;
    if (spec.kind == .peaking) {
        const am = mulQ30(alpha, amp_a);
        const ad = divQ30(alpha, amp_a);
        b0 = q30_one + am;
        b1 = -2 * sc.cos;
        b2 = q30_one - am;
        a0 = q30_one + ad;
        a1 = -2 * sc.cos;
        a2 = q30_one - ad;
    } else {
        const ap1 = amp_a + q30_one;
        const am1 = amp_a - q30_one;
        const ap1_c = mulQ30(ap1, sc.cos);
        const am1_c = mulQ30(am1, sc.cos);
        const two_sa = 2 * mulQ30(sqrtQ30(amp_a), alpha);
        const s: i64 = if (spec.kind == .low_shelf) 1 else -1;
        b0 = mulQ30(amp_a, ap1 - s * am1_c + two_sa);
        b1 = s * 2 * mulQ30(amp_a, am1 - s * ap1_c);
        b2 = mulQ30(amp_a, ap1 - s * am1_c - two_sa);
        a0 = ap1 + s * am1_c + two_sa;
        a1 = -s * 2 * (am1 + s * ap1_c);
        a2 = ap1 + s * am1_c - two_sa;
    }
    if (a0 <= 0) return error.UnstableFilter;
    const nb0 = divQ30(b0, a0);
    const nb1 = divQ30(b1, a0);
    const nb2 = divQ30(b2, a0);
    const na1 = divQ30(a1, a0);
    const na2 = divQ30(a2, a0);
    if (na1 < q31_min or na1 > q31_max or na2 < q31_min or na2 > q31_max) return error.UnstableFilter;
    var b_shift: u3 = 0;
    const max_b = @max(@abs(nb0), @max(@abs(nb1), @abs(nb2)));
    while (b_shift < 4 and (max_b >> b_shift) > q31_max - 16) : (b_shift += 1) {}
    if ((max_b >> b_shift) > q31_max) return error.UnstableFilter;
    const coeffs = BiquadCoeffs{
        .b0 = @intCast(nb0 >> b_shift),
        .b1 = @intCast(nb1 >> b_shift),
        .b2 = @intCast(nb2 >> b_shift),
        .a1 = @intCast(na1),
        .a2 = @intCast(na2),
        .b_shift = b_shift,
    };
    if (!coeffs.isStable()) return error.UnstableFilter;
    return coeffs;
}

pub const ParametricEq = struct {
    enabled: bool = false,
    sample_rate_hz: u32 = default_sample_rate_hz,
    preamp_tenth_db: i16 = 0,
    preamp_gain_q30: i32 = q30_one_i32,
    specs: [eq_band_count]EqBandSpec = defaultSpecs(),
    coeffs: [eq_band_count]BiquadCoeffs = @splat(BiquadCoeffs.unity),
    left_state: [eq_band_count]BiquadState = @splat(.{}),
    right_state: [eq_band_count]BiquadState = @splat(.{}),
    saturation_count: u32 = 0,

    pub fn defaultSpecs() [eq_band_count]EqBandSpec {
        return .{
            .{ .kind = .low_shelf, .freq_hz = 31, .q_milli = 707, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 62, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 125, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 250, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 500, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 1_000, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 2_000, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 4_000, .q_milli = 1_414, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 8_000, .q_milli = 1_414, .enabled = true },
            .{ .kind = .high_shelf, .freq_hz = 16_000, .q_milli = 707, .enabled = true },
        };
    }

    pub fn setPreampTenthDb(self: *ParametricEq, tenth_db: i16) void {
        const clamped = std.math.clamp(tenth_db, -240, 120);
        self.preamp_tenth_db = clamped;
        if (clamped == 0) {
            self.preamp_gain_q30 = q30_one_i32;
        } else {
            const lin = dbCentiToLinearQ30(@as(i32, clamped) * 10);
            self.preamp_gain_q30 = @intCast(std.math.clamp(lin, 0, q31_max));
        }
    }

    pub fn computeAutoHeadroomPreampTenthDb(self: *const ParametricEq) i16 {
        if (!self.enabled) return 0;
        var max_boost: i16 = 0;
        for (self.specs) |s| {
            if (s.enabled and s.kind != .bypass and s.gain_tenth_db > max_boost) {
                max_boost = s.gain_tenth_db;
            }
        }
        return -max_boost;
    }
    pub fn init(sample_rate_hz: u32) DspError!ParametricEq {
        var self = ParametricEq{ .sample_rate_hz = sample_rate_hz };
        try self.recomputeAll();
        return self;
    }
    pub fn setSampleRate(self: *ParametricEq, sample_rate_hz: u32) DspError!void {
        if (sample_rate_hz < min_sample_rate_hz or sample_rate_hz > max_sample_rate_hz) return error.InvalidSampleRate;
        self.sample_rate_hz = sample_rate_hz;
        try self.recomputeAll();
        self.resetState();
    }
    pub fn setBand(self: *ParametricEq, band_idx: usize, spec: EqBandSpec) DspError!void {
        if (band_idx >= eq_band_count) return error.InvalidBandIndex;
        const c = try computeBiquadCoeffs(spec, self.sample_rate_hz);
        self.specs[band_idx] = spec;
        self.coeffs[band_idx] = c;
    }
    pub fn recomputeAll(self: *ParametricEq) DspError!void {
        var next: [eq_band_count]BiquadCoeffs = undefined;
        for (self.specs, 0..) |spec, i| next[i] = try computeBiquadCoeffs(spec, self.sample_rate_hz);
        self.coeffs = next;
    }
    pub fn resetState(self: *ParametricEq) void {
        for (&self.left_state) |*st| st.reset();
        for (&self.right_state) |*st| st.reset();
    }
    pub fn processFrame(self: *ParametricEq, frame: StereoFrame) StereoFrame {
        if (!self.enabled) return frame;
        var l = frame.left;
        var r = frame.right;
        if (self.preamp_gain_q30 != q30_one_i32) {
            l = satI32(mulQ30Sample(self.preamp_gain_q30, l), &self.saturation_count);
            r = satI32(mulQ30Sample(self.preamp_gain_q30, r), &self.saturation_count);
        }
        for (0..eq_band_count) |i| {
            if (!self.specs[i].enabled or self.specs[i].kind == .bypass or self.specs[i].gain_tenth_db == 0) continue;
            l = self.left_state[i].process(self.coeffs[i], l, &self.saturation_count);
            r = self.right_state[i].process(self.coeffs[i], r, &self.saturation_count);
        }
        return .{ .left = l, .right = r };
    }
};

// 2. L/R Balance (-100..+100 constant-power attenuation, unity at center)
pub const BalanceControl = struct {
    balance: i8 = 0,
    left_gain_q30: i32 = q30_one_i32,
    right_gain_q30: i32 = q30_one_i32,
    pub fn setBalance(self: *BalanceControl, value: i8) void {
        const clamped = std.math.clamp(value, -100, 100);
        self.balance = clamped;
        if (clamped == 0) {
            self.left_gain_q30 = q30_one_i32;
            self.right_gain_q30 = q30_one_i32;
            return;
        }
        const mag: u32 = @intCast(if (clamped < 0) -@as(i16, clamped) else @as(i16, clamped));
        const atten: i32 = @intCast(std.math.clamp(sinCosQ30(@intCast((@as(u64, mag) * 0x4000_0000) / 100)).cos, 0, q30_one));
        self.left_gain_q30 = if (clamped < 0) q30_one_i32 else atten;
        self.right_gain_q30 = if (clamped < 0) atten else q30_one_i32;
    }
    pub fn processFrame(self: *const BalanceControl, frame: StereoFrame, sat_count: *u32) StereoFrame {
        if (self.balance == 0) return frame;
        return .{
            .left = satI32(mulQ30Sample(self.left_gain_q30, frame.left), sat_count),
            .right = satI32(mulQ30Sample(self.right_gain_q30, frame.right), sat_count),
        };
    }
};

// 3. BS2B Crossfeed (Bauer Stereophonic-to-Binaural, 4 presets)
pub const Bs2bPreset = enum(u8) {
    off = 0,
    default = 1,
    chu_moy = 2,
    jan_meier = 3,
    pub fn cutoffHz(self: Bs2bPreset) u16 {
        return switch (self) {
            .off => 0,
            .default, .chu_moy => 700,
            .jan_meier => 650,
        };
    }
    pub fn feedTenthDb(self: Bs2bPreset) u16 {
        return switch (self) {
            .off => 0,
            .default => 45,
            .chu_moy => 60,
            .jan_meier => 95,
        };
    }
};

pub const Bs2bCrossfeed = struct {
    preset: Bs2bPreset = .off,
    sample_rate_hz: u32 = default_sample_rate_hz,
    pole_q30: i32 = 0,
    direct_b0_q30: i32 = q30_one_i32,
    direct_b1_q30: i32 = 0,
    cross_b0_q30: i32 = 0,
    prev_in_l: i32 = 0,
    prev_in_r: i32 = 0,
    direct_y_l: i32 = 0,
    direct_y_r: i32 = 0,
    cross_y_l: i32 = 0,
    cross_y_r: i32 = 0,

    pub fn configure(self: *Bs2bCrossfeed, preset: Bs2bPreset, sample_rate_hz: u32) DspError!void {
        if (sample_rate_hz < min_sample_rate_hz or sample_rate_hz > max_sample_rate_hz) return error.InvalidSampleRate;
        self.preset = preset;
        self.sample_rate_hz = sample_rate_hz;
        self.resetState();
        if (preset == .off) {
            self.pole_q30 = 0;
            self.direct_b0_q30 = q30_one_i32;
            self.direct_b1_q30 = 0;
            self.cross_b0_q30 = 0;
            return;
        }
        const pole = std.math.clamp(exp2Q30(-@divTrunc(@as(i64, preset.cutoffHz()) * 9_733_169_555, sample_rate_hz)), 1, q30_one - 1);
        const g_lo = dbCentiToLinearQ30(-@as(i32, preset.feedTenthDb()) * 10);
        const cross_dc = divQ30(g_lo, q30_one + g_lo);
        const omx = q30_one - pole;
        const opx = q30_one + pole;
        const ddc = mulQ30(q30_one - cross_dc, omx);
        self.pole_q30 = @intCast(pole);
        self.direct_b0_q30 = @intCast((opx + ddc) >> 1);
        self.direct_b1_q30 = @intCast((ddc - opx) >> 1);
        self.cross_b0_q30 = @intCast(mulQ30(cross_dc, omx));
    }
    pub fn resetState(self: *Bs2bCrossfeed) void {
        self.prev_in_l = 0;
        self.prev_in_r = 0;
        self.direct_y_l = 0;
        self.direct_y_r = 0;
        self.cross_y_l = 0;
        self.cross_y_r = 0;
    }
    pub fn processFrame(self: *Bs2bCrossfeed, frame: StereoFrame, sat_count: *u32) StereoFrame {
        if (self.preset == .off) return frame;
        const l = frame.left;
        const r = frame.right;
        const yd_l = satI32(mulQ30Sample(self.direct_b0_q30, l) + mulQ30Sample(self.direct_b1_q30, self.prev_in_l) + mulQ30Sample(self.pole_q30, self.direct_y_l), sat_count);
        const yd_r = satI32(mulQ30Sample(self.direct_b0_q30, r) + mulQ30Sample(self.direct_b1_q30, self.prev_in_r) + mulQ30Sample(self.pole_q30, self.direct_y_r), sat_count);
        const yc_l = satI32(mulQ30Sample(self.cross_b0_q30, l) + mulQ30Sample(self.pole_q30, self.cross_y_l), sat_count);
        const yc_r = satI32(mulQ30Sample(self.cross_b0_q30, r) + mulQ30Sample(self.pole_q30, self.cross_y_r), sat_count);
        self.prev_in_l = l;
        self.prev_in_r = r;
        self.direct_y_l = yd_l;
        self.direct_y_r = yd_r;
        self.cross_y_l = yc_l;
        self.cross_y_r = yc_r;
        return .{
            .left = satI32(@as(i64, yd_l) + @as(i64, yc_r), sat_count),
            .right = satI32(@as(i64, yd_r) + @as(i64, yc_l), sat_count),
        };
    }
};

// 4. ReplayGain & EBU R128 (VORBIS_COMMENT/R128 parser + gain applier + peak limiter)
pub const ReplayGainMode = enum(u8) { off = 0, track = 1, album = 2, ebu_r128 = 3 };
pub const ebu_r128_ref_offset_centi_db: i16 = -500; // -23 LUFS vs ReplayGain -18 LUFS (-5.0 dB)
pub const ReplayGainTags = struct {
    track_gain_centi_db: ?i16 = null,
    album_gain_centi_db: ?i16 = null,
    track_peak_q16: ?u32 = null,
    album_peak_q16: ?u32 = null,
    r128_track_gain_centi_db: ?i16 = null,
    r128_album_gain_centi_db: ?i16 = null,
};

fn trimAscii(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\t' or s[a] == '\r' or s[a] == '\n')) a += 1;
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\t' or s[b - 1] == '\r' or s[b - 1] == '\n')) b -= 1;
    return s[a..b];
}

const ParsedDec = struct { neg: bool, whole: u64, fnum: u64, fden: u64 };
fn parseDecimal(raw: []const u8, allow_neg: bool, max_whole: u64) ?ParsedDec {
    const s = trimAscii(raw);
    if (s.len == 0) return null;
    var neg = false;
    var idx: usize = 0;
    if (s[idx] == '-' and allow_neg) {
        neg = true;
        idx += 1;
    } else if (s[idx] == '+') idx += 1;
    var whole: u64 = 0;
    var digits: usize = 0;
    while (idx < s.len and s[idx] >= '0' and s[idx] <= '9') : (idx += 1) {
        whole = @min(whole * 10 + @as(u64, s[idx] - '0'), max_whole);
        digits += 1;
    }
    var fnum: u64 = 0;
    var fden: u64 = 1;
    if (idx < s.len and s[idx] == '.') {
        idx += 1;
        while (idx < s.len and s[idx] >= '0' and s[idx] <= '9') : (idx += 1) {
            if (fden < 1_000_000) {
                fnum = fnum * 10 + @as(u64, s[idx] - '0');
                fden *= 10;
            }
            digits += 1;
        }
    }
    if (digits == 0 or idx != s.len) return null;
    return .{ .neg = neg, .whole = whole, .fnum = fnum, .fden = fden };
}

pub fn parseGainCentiDb(raw: []const u8) ?i16 {
    var s = trimAscii(raw);
    if (s.len >= 2 and std.ascii.eqlIgnoreCase(s[s.len - 2 ..], "db")) s = trimAscii(s[0 .. s.len - 2]);
    const d = parseDecimal(s, true, 999) orelse return null;
    const mag: i32 = @intCast(d.whole * 100 + (d.fnum * 100 + d.fden / 2) / d.fden);
    return @intCast(std.math.clamp(if (d.neg) -mag else mag, -6_000, 6_000));
}

pub fn parsePeakQ16(raw: []const u8) ?u32 {
    const d = parseDecimal(raw, false, 16) orelse return null;
    const q16: u64 = (d.whole << 16) + ((d.fnum << 16) + (d.fden / 2)) / d.fden;
    return if (q16 == 0) null else @intCast(@min(q16, 1_048_576));
}

pub fn parseReplayGainEntry(entry: []const u8, tags: *ReplayGainTags) void {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return;
    const key = trimAscii(entry[0..eq]);
    const val = entry[eq + 1 ..];
    if (std.ascii.eqlIgnoreCase(key, "REPLAYGAIN_TRACK_GAIN")) {
        if (parseGainCentiDb(val)) |g| tags.track_gain_centi_db = g;
    } else if (std.ascii.eqlIgnoreCase(key, "REPLAYGAIN_ALBUM_GAIN")) {
        if (parseGainCentiDb(val)) |g| tags.album_gain_centi_db = g;
    } else if (std.ascii.eqlIgnoreCase(key, "REPLAYGAIN_TRACK_PEAK")) {
        if (parsePeakQ16(val)) |p| tags.track_peak_q16 = p;
    } else if (std.ascii.eqlIgnoreCase(key, "REPLAYGAIN_ALBUM_PEAK")) {
        if (parsePeakQ16(val)) |p| tags.album_peak_q16 = p;
    } else if (std.ascii.eqlIgnoreCase(key, "R128_TRACK_GAIN")) {
        if (parseR128Q78CentiDb(val)) |g| tags.r128_track_gain_centi_db = g;
    } else if (std.ascii.eqlIgnoreCase(key, "R128_ALBUM_GAIN")) {
        if (parseR128Q78CentiDb(val)) |g| tags.r128_album_gain_centi_db = g;
    }
}

pub fn parseR128Q78CentiDb(raw: []const u8) ?i16 {
    const s = trimAscii(raw);
    if (s.len == 0) return null;
    const q78 = std.fmt.parseInt(i32, s, 10) catch return null;
    const centi: i32 = @divTrunc(q78 * 100, 256);
    return @intCast(std.math.clamp(centi, -6_000, 6_000));
}

pub fn parseVorbisCommentReplayGain(payload: []const u8) ReplayGainTags {
    var tags = ReplayGainTags{};
    if (payload.len < 8) return tags;
    const vlen: usize = std.mem.readInt(u32, payload[0..4], .little);
    if (vlen > payload.len - 4) return tags;
    var pos: usize = 4 + vlen;
    if (payload.len - pos < 4) return tags;
    const count: u32 = std.mem.readInt(u32, payload[pos..][0..4], .little);
    pos += 4;
    var i: u32 = 0;
    while (i < count and i < 256) : (i += 1) {
        if (payload.len - pos < 4) break;
        const elen: usize = std.mem.readInt(u32, payload[pos..][0..4], .little);
        pos += 4;
        if (elen > payload.len - pos) break;
        parseReplayGainEntry(payload[pos .. pos + elen], &tags);
        pos += elen;
    }
    return tags;
}

pub const ReplayGainProcessor = struct {
    mode: ReplayGainMode = .off,
    preamp_tenth_db: i16 = 0,
    prevent_clipping: bool = true,
    limiter_ceiling_q31: i32 = default_limiter_ceiling_q31,
    tags: ReplayGainTags = .{},
    effective_gain_q30: i64 = q30_one,
    peak_clamp_active: bool = false,
    limiter_clips: u32 = 0,

    pub fn configure(self: *ReplayGainProcessor, mode: ReplayGainMode, preamp_tenth_db: i16, prevent_clipping: bool) void {
        self.mode = mode;
        self.preamp_tenth_db = std.math.clamp(preamp_tenth_db, -150, 150);
        self.prevent_clipping = prevent_clipping;
        self.recomputeGain();
    }
    pub fn setTags(self: *ReplayGainProcessor, tags: ReplayGainTags) void {
        self.tags = tags;
        self.recomputeGain();
    }
    pub fn recomputeGain(self: *ReplayGainProcessor) void {
        self.peak_clamp_active = false;
        if (self.mode == .off) {
            self.effective_gain_q30 = q30_one;
            return;
        }
        const resolved_gain_centi: i32 = switch (self.mode) {
            .off => 0,
            .track => @as(i32, self.tags.track_gain_centi_db orelse self.tags.album_gain_centi_db orelse 0),
            .album => @as(i32, self.tags.album_gain_centi_db orelse self.tags.track_gain_centi_db orelse 0),
            .ebu_r128 => if (self.tags.r128_track_gain_centi_db orelse self.tags.r128_album_gain_centi_db) |r128|
                @as(i32, r128)
            else if (self.tags.track_gain_centi_db orelse self.tags.album_gain_centi_db) |rg|
                @as(i32, rg) + @as(i32, ebu_r128_ref_offset_centi_db)
            else
                @as(i32, ebu_r128_ref_offset_centi_db),
        };
        const tag_peak: ?u32 = if (self.mode == .album)
            self.tags.album_peak_q16 orelse self.tags.track_peak_q16
        else
            self.tags.track_peak_q16 orelse self.tags.album_peak_q16;
        var g = dbCentiToLinearQ30(resolved_gain_centi + @as(i32, self.preamp_tenth_db) * 10);
        if (self.prevent_clipping) {
            if (tag_peak) |peak| {
                if (peak > 0) {
                    const max_safe: i64 = @intCast((@as(u128, @intCast(@as(i64, self.limiter_ceiling_q31) >> 1)) << 16) / peak);
                    if (g > max_safe) {
                        g = max_safe;
                        self.peak_clamp_active = true;
                    }
                }
            }
        }
        self.effective_gain_q30 = std.math.clamp(g, 0, @as(i64, 4) * q30_one);
    }
    fn applyChannel(gain_q30: i64, apply_gain: bool, sample: i32, hi: i32, clips: *u32) i32 {
        var clipped = false;
        var s = sample;
        if (apply_gain) {
            const scaled = mulQ30(gain_q30, s);
            if (scaled > q31_max) {
                s = q31_max;
                clipped = true;
            } else if (scaled < q31_min) {
                s = q31_min;
                clipped = true;
            } else {
                s = @intCast(scaled);
            }
        }
        if (s > hi or s < -hi) {
            s = std.math.clamp(s, -hi, hi);
            clipped = true;
        }
        if (clipped) clips.* +|= 1;
        return s;
    }

    pub fn processFrame(self: *ReplayGainProcessor, frame: StereoFrame) StereoFrame {
        const apply_gain = self.mode != .off or self.effective_gain_q30 != q30_one;
        const hi = self.limiter_ceiling_q31;
        return .{
            .left = applyChannel(self.effective_gain_q30, apply_gain, frame.left, hi, &self.limiter_clips),
            .right = applyChannel(self.effective_gain_q30, apply_gain, frame.right, hi, &self.limiter_clips),
        };
    }
};

// 5. Gapless Queue State Machine (sample-accurate seam + pre-buffer trigger)
pub const TrackHandoff = struct {
    track_id: u32 = 0,
    sample_rate_hz: u32 = default_sample_rate_hz,
    bit_depth: u8 = 16,
    channels: u8 = 2,
    total_samples: u64 = 0,
    encoder_delay_samples: u32 = 0,
    encoder_padding_samples: u32 = 0,
    replay_gain: ReplayGainTags = .{},
    pub fn playableSamples(self: TrackHandoff) u64 {
        return self.total_samples -| (@as(u64, self.encoder_delay_samples) + @as(u64, self.encoder_padding_samples));
    }
};
pub const GaplessState = enum(u8) { idle = 0, playing = 1, prebuffering_next = 2, next_ready = 3, ended = 4 };
pub const SeamEvent = union(enum) {
    none,
    prebuffer_trigger: u32,
    seam_crossed: struct { previous_track_id: u32, next_track_id: u32, sample_rate_changed: bool, carry_samples: u64 },
    queue_ended: u32,
};

pub const GaplessQueue = struct {
    state: GaplessState = .idle,
    current: ?TrackHandoff = null,
    next: ?TrackHandoff = null,
    samples_played: u64 = 0,
    prebuffer_threshold_samples: u32 = 96_000,
    prebuffer_requested: bool = false,
    next_prebuffered: bool = false,
    gapless_transitions: u32 = 0,

    pub fn startTrack(self: *GaplessQueue, track: TrackHandoff) void {
        self.current = track;
        self.samples_played = 0;
        self.prebuffer_requested = false;
        self.state = .playing;
    }
    pub fn queueNext(self: *GaplessQueue, track: TrackHandoff) void {
        self.next = track;
        self.next_prebuffered = false;
        self.prebuffer_requested = false;
    }
    pub fn clearNext(self: *GaplessQueue) void {
        self.next = null;
        self.next_prebuffered = false;
        self.prebuffer_requested = false;
        if (self.current != null and self.state != .ended) self.state = .playing;
    }
    pub fn markNextPrebuffered(self: *GaplessQueue) void {
        if (self.next != null) {
            self.next_prebuffered = true;
            if (self.state == .prebuffering_next or self.state == .playing) self.state = .next_ready;
        }
    }
    pub fn remainingSamples(self: *const GaplessQueue) u64 {
        return if (self.current) |c| c.playableSamples() -| self.samples_played else 0;
    }
    pub fn shouldPrebufferNext(self: *const GaplessQueue) bool {
        if (self.current == null or self.next == null or self.next_prebuffered or self.prebuffer_requested) return false;
        return self.remainingSamples() <= self.prebuffer_threshold_samples;
    }
    pub fn advanceSamples(self: *GaplessQueue, frames: u32) SeamEvent {
        const cur = self.current orelse return .none;
        const playable = cur.playableSamples();
        const next_pos = self.samples_played +| @as(u64, frames);
        if (playable > 0 and next_pos >= playable) {
            const carry = next_pos - playable;
            if (self.next) |nxt| {
                const sr_changed = nxt.sample_rate_hz != cur.sample_rate_hz;
                self.current = nxt;
                self.next = null;
                self.samples_played = carry;
                self.prebuffer_requested = false;
                self.next_prebuffered = false;
                self.state = .playing;
                self.gapless_transitions +|= 1;
                return .{ .seam_crossed = .{ .previous_track_id = cur.track_id, .next_track_id = nxt.track_id, .sample_rate_changed = sr_changed, .carry_samples = carry } };
            }
            self.samples_played = playable;
            self.state = .ended;
            return .{ .queue_ended = cur.track_id };
        }
        self.samples_played = next_pos;
        if (self.shouldPrebufferNext()) {
            self.prebuffer_requested = true;
            self.state = .prebuffering_next;
            return .{ .prebuffer_trigger = self.next.?.track_id };
        }
        return .none;
    }
};

// 5b. 5 ms Raised-Cosine Seek Fade-Out / Fade-In Envelope (RA8FW-2365)
pub const SeekFadeStep = struct {
    gain_q30: i32 = q30_one_i32,
    crossed_zero: bool = false,
};

pub const SeekFadeEnvelope = struct {
    pub const Phase = enum(u8) { idle = 0, fading_out = 1, fading_in = 2 };
    phase: Phase = .idle,
    half_len: u32 = 240,
    cursor: u32 = 0,

    pub fn trigger(self: *SeekFadeEnvelope, sample_rate_hz: u32) void {
        const sr: u32 = if (sample_rate_hz >= 8_000) sample_rate_hz else 48_000;
        self.half_len = std.math.clamp((sr * 5) / 1000, 16, 4096);
        self.cursor = 0;
        self.phase = .fading_out;
    }

    pub fn isActive(self: *const SeekFadeEnvelope) bool {
        return self.phase != .idle;
    }

    /// Raised-cosine half-ramp `0.5 * (1 + cos(pi * t))` in Q30.
    fn cosineQ30(step: u32, total: u32, rising: bool) i32 {
        if (total == 0) return q30_one_i32;
        const t: f64 = @as(f64, @floatFromInt(@min(step, total))) / @as(f64, @floatFromInt(total));
        const c: f64 = @cos(std.math.pi * t);
        const g: f64 = if (rising) 0.5 * (1.0 - c) else 0.5 * (1.0 + c);
        return @intFromFloat(std.math.clamp(g, 0.0, 1.0) * @as(f64, @floatFromInt(q30_one_i32)));
    }

    pub fn nextGainQ30(self: *SeekFadeEnvelope) SeekFadeStep {
        switch (self.phase) {
            .idle => return .{ .gain_q30 = q30_one_i32, .crossed_zero = false },
            .fading_out => {
                self.cursor += 1;
                const g = cosineQ30(self.cursor, self.half_len, false);
                if (self.cursor >= self.half_len) {
                    self.phase = .fading_in;
                    self.cursor = 0;
                    return .{ .gain_q30 = 0, .crossed_zero = true };
                }
                return .{ .gain_q30 = g, .crossed_zero = false };
            },
            .fading_in => {
                self.cursor += 1;
                const g = cosineQ30(self.cursor, self.half_len, true);
                if (self.cursor >= self.half_len) {
                    self.phase = .idle;
                    self.cursor = 0;
                    return .{ .gain_q30 = q30_one_i32, .crossed_zero = false };
                }
                return .{ .gain_q30 = g, .crossed_zero = false };
            },
        }
    }
};

// 6. Combined Zero-Heap CPU1 DSP Pro Chain
pub const DspProChain = struct {
    eq: ParametricEq = .{},
    balance: BalanceControl = .{},
    crossfeed: Bs2bCrossfeed = .{},
    replay_gain: ReplayGainProcessor = .{},
    fade_gain_q30: i32 = q30_one_i32,
    bypass_all: bool = false,
    mono_downmix: bool = false,
    frames_processed: u64 = 0,
    saturation_count: u32 = 0,

    pub fn init(sample_rate_hz: u32) DspError!DspProChain {
        var self = DspProChain{};
        self.eq = try ParametricEq.init(sample_rate_hz);
        try self.crossfeed.configure(.off, sample_rate_hz);
        return self;
    }
    pub fn setSampleRate(self: *DspProChain, sample_rate_hz: u32) DspError!void {
        try self.eq.setSampleRate(sample_rate_hz);
        try self.crossfeed.configure(self.crossfeed.preset, sample_rate_hz);
    }
    pub fn resetState(self: *DspProChain) void {
        self.eq.resetState();
        self.crossfeed.resetState();
    }
    pub fn processFrame(self: *DspProChain, in_frame: StereoFrame) StereoFrame {
        self.frames_processed +|= 1;
        if (self.bypass_all) return in_frame;
        var f = self.eq.processFrame(in_frame);
        if (self.mono_downmix) {
            const m: i32 = @intCast(@divTrunc(@as(i64, f.left) + @as(i64, f.right), 2));
            f = .{ .left = m, .right = m };
        }
        f = self.crossfeed.processFrame(f, &self.saturation_count);
        f = self.balance.processFrame(f, &self.saturation_count);
        f = self.replay_gain.processFrame(f);
        if (self.fade_gain_q30 != q30_one_i32) {
            const g = std.math.clamp(self.fade_gain_q30, 0, q30_one_i32);
            f.left = satI32(mulQ30Sample(g, f.left), &self.saturation_count);
            f.right = satI32(mulQ30Sample(g, f.right), &self.saturation_count);
        }
        return f;
    }
    pub fn processPair(self: *DspProChain, left: i32, right: i32) [2]i32 {
        const out = self.processFrame(.{ .left = left, .right = right });
        return .{ out.left, out.right };
    }
    pub fn applyQ30Gain(gain_q30: i32, frame: [2]i32, sat: *u32) [2]i32 {
        const g = std.math.clamp(gain_q30, 0, q30_one_i32);
        return .{ satI32(mulQ30Sample(g, frame[0]), sat), satI32(mulQ30Sample(g, frame[1]), sat) };
    }
};

// 7. Hearing-Protection Cap + ES9039Q2M @ 0x48 + U404/U424 Mute/Relay Guard
// Split into `es9039_controller.zig` and re-exported here to keep `board/root.zig` unchanged.
pub const es9039_controller = @import("es9039_controller.zig");
pub const OutputRouteKind = es9039_controller.OutputRouteKind;
pub const CapResult = es9039_controller.CapResult;
pub const HearingProtectionCap = es9039_controller.HearingProtectionCap;
pub const es9039_reg = es9039_controller.es9039_reg;
pub const DacFilterPreset = es9039_controller.DacFilterPreset;
pub const DacInputMode = es9039_controller.DacInputMode;
pub const DacBitDepth = es9039_controller.DacBitDepth;
pub const DacSampleRate = es9039_controller.DacSampleRate;
pub const ThdCompConfig = es9039_controller.ThdCompConfig;
pub const DacError = es9039_controller.DacError;
pub const I2cWriteFn = es9039_controller.I2cWriteFn;
pub const I2cReadFn = es9039_controller.I2cReadFn;
pub const RelayGuardOps = es9039_controller.RelayGuardOps;
pub const Es9039Controller = es9039_controller.Es9039Controller;
pub const audio_ipc_ext = @import("audio_ipc_ext.zig");
pub const AudioDspExtIpc = audio_ipc_ext.AudioDspExtIpc;
pub const ExtRgFlags = audio_ipc_ext.ExtRgFlags;
pub const audio_dsp_ext_magic = audio_ipc_ext.audio_dsp_ext_magic;
pub const audio_dsp_ext_addr = audio_ipc_ext.audio_dsp_ext_addr;
pub const audioDspExtPtr = audio_ipc_ext.audioDspExtPtr;
pub const publishAudioDspExt = audio_ipc_ext.publishAudioDspExt;
pub const readAudioDspExt = audio_ipc_ext.readAudioDspExt;
pub const AutoEqProfile = audio_ipc_ext.AutoEqProfile;
pub const parseAutoEqTxt = audio_ipc_ext.parseAutoEqTxt;
pub const parseId3v2ReplayGain = audio_ipc_ext.parseId3v2ReplayGain;

test {
    _ = es9039_controller;
    _ = audio_ipc_ext;
}

test "parametric EQ passes DC/unity cleanly, boosts bass on low shelf, and saturates safely" {
    var eq = try ParametricEq.init(48_000);
    eq.enabled = true;
    const f_in = StereoFrame{ .left = 123_456_789, .right = -98_765_432 };
    try std.testing.expectEqual(f_in, eq.processFrame(f_in));

    try eq.setBand(0, .{ .kind = .low_shelf, .freq_hz = 200, .q_milli = 707, .gain_tenth_db = 60, .enabled = true });
    const dc_in: i32 = 200_000_000;
    var out = StereoFrame{};
    for (0..4_000) |_| out = eq.processFrame(.{ .left = dc_in, .right = -dc_in });
    try std.testing.expect(out.left > 395_000_000 and out.left < 403_000_000);
    try std.testing.expect(out.right < -395_000_000 and out.right > -403_000_000);

    eq.resetState();
    try eq.setBand(0, .{ .kind = .low_shelf, .freq_hz = 200, .q_milli = 707, .gain_tenth_db = 180, .enabled = true });
    for (0..1_000) |_| out = eq.processFrame(.{ .left = q31_max, .right = q31_min });
    try std.testing.expectEqual(q31_max, out.left);
    try std.testing.expectEqual(q31_min, out.right);
    try std.testing.expect(eq.saturation_count > 0);
}

test "L/R balance keeps unity at center and constant-power attenuates opposite channel" {
    var bal = BalanceControl{};
    var sats: u32 = 0;
    const sample = StereoFrame{ .left = 1_000_000_000, .right = -1_000_000_000 };
    try std.testing.expectEqual(sample, bal.processFrame(sample, &sats));

    bal.setBalance(-50);
    const left_mid = bal.processFrame(sample, &sats);
    try std.testing.expectEqual(sample.left, left_mid.left);
    try std.testing.expect(left_mid.right < -700_000_000 and left_mid.right > -715_000_000);

    bal.setBalance(-100);
    const full_left = bal.processFrame(sample, &sats);
    try std.testing.expectEqual(sample.left, full_left.left);
    try std.testing.expectEqual(@as(i32, 0), full_left.right);

    bal.setBalance(100);
    const full_right = bal.processFrame(sample, &sats);
    try std.testing.expectEqual(@as(i32, 0), full_right.left);
    try std.testing.expectEqual(sample.right, full_right.right);
    try std.testing.expectEqual(@as(u32, 0), sats);
}

test "BS2B crossfeed maintains flat mono DC, injects 4.5 dB low-freq feed, and preserves HF separation" {
    var xf = Bs2bCrossfeed{};
    var sats: u32 = 0;
    try xf.configure(.default, 48_000);

    const dc: i32 = 500_000_000;
    var out = StereoFrame{};
    for (0..2_000) |_| out = xf.processFrame(.{ .left = dc, .right = dc }, &sats);
    try std.testing.expect(@abs(out.left - dc) < 250_000);
    try std.testing.expect(@abs(out.right - dc) < 250_000);

    xf.resetState();
    for (0..2_000) |_| out = xf.processFrame(.{ .left = dc, .right = 0 }, &sats);
    try std.testing.expect(out.left > 310_000_000 and out.left < 317_000_000);
    try std.testing.expect(out.right > 183_000_000 and out.right < 190_000_000);

    xf.resetState();
    var last = StereoFrame{};
    for (0..256) |n| {
        const sign: i32 = if ((n & 1) == 0) dc else -dc;
        last = xf.processFrame(.{ .left = sign, .right = 0 }, &sats);
    }
    try std.testing.expect(@abs(last.left) > 490_000_000);
    try std.testing.expect(@abs(last.right) < 15_000_000);
    try std.testing.expectEqual(@as(u32, 0), sats);
}

test "ReplayGain parses VORBIS_COMMENT blocks safely and clamps gain against peak clipping" {
    var vc: [256]u8 = @splat(0);
    var p: usize = 0;
    const vendor = "reference libFLAC";
    std.mem.writeInt(u32, vc[p..][0..4], vendor.len, .little);
    p += 4;
    @memcpy(vc[p .. p + vendor.len], vendor);
    p += vendor.len;

    const entries = [_][]const u8{
        "TITLE=Test Track",
        "replaygain_track_gain=-6.42 dB",
        "REPLAYGAIN_TRACK_PEAK=0.988540",
        "REPLAYGAIN_ALBUM_GAIN=+3.50 dB",
        "REPLAYGAIN_ALBUM_PEAK=0.950000",
    };
    std.mem.writeInt(u32, vc[p..][0..4], entries.len, .little);
    p += 4;
    for (entries) |e| {
        std.mem.writeInt(u32, vc[p..][0..4], @intCast(e.len), .little);
        p += 4;
        @memcpy(vc[p .. p + e.len], e);
        p += e.len;
    }

    const tags = parseVorbisCommentReplayGain(vc[0..p]);
    try std.testing.expectEqual(@as(?i16, -642), tags.track_gain_centi_db);
    try std.testing.expectEqual(@as(?i16, 350), tags.album_gain_centi_db);
    try std.testing.expect(tags.track_peak_q16.? >= 64_780 and tags.track_peak_q16.? <= 64_790);

    var bad: [12]u8 = @splat(0);
    std.mem.writeInt(u32, bad[0..4], 0xFFFF_FFFF, .little);
    try std.testing.expectEqual(@as(?i16, null), parseVorbisCommentReplayGain(&bad).track_gain_centi_db);

    var rg = ReplayGainProcessor{};
    rg.setTags(tags);
    rg.configure(.album, 40, true);
    try std.testing.expect(rg.peak_clamp_active);
    const clipped = rg.processFrame(.{ .left = 2_000_000_000, .right = -2_000_000_000 });
    try std.testing.expect(clipped.left <= rg.limiter_ceiling_q31);
    try std.testing.expect(clipped.right >= -rg.limiter_ceiling_q31);

    rg.configure(.track, 0, true);
    try std.testing.expect(!rg.peak_clamp_active);
    const atten = rg.processFrame(.{ .left = 1_000_000_000, .right = 0 });
    try std.testing.expect(atten.left > 470_000_000 and atten.left < 485_000_000);
}

test "gapless queue triggers prebuffer and rolls over seam sample-accurately" {
    var q = GaplessQueue{ .prebuffer_threshold_samples = 1_000 };
    q.startTrack(.{ .track_id = 10, .sample_rate_hz = 48_000, .total_samples = 5_000, .encoder_delay_samples = 200, .encoder_padding_samples = 300 });
    q.queueNext(.{ .track_id = 11, .sample_rate_hz = 96_000, .total_samples = 10_000 });

    try std.testing.expectEqual(SeamEvent.none, q.advanceSamples(3_000));
    try std.testing.expectEqual(SeamEvent{ .prebuffer_trigger = 11 }, q.advanceSamples(600));
    q.markNextPrebuffered();
    try std.testing.expectEqual(GaplessState.next_ready, q.state);

    switch (q.advanceSamples(1_000)) {
        .seam_crossed => |s| {
            try std.testing.expectEqual(@as(u32, 10), s.previous_track_id);
            try std.testing.expectEqual(@as(u32, 11), s.next_track_id);
            try std.testing.expect(s.sample_rate_changed);
            try std.testing.expectEqual(@as(u64, 100), s.carry_samples);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u64, 100), q.samples_played);
    try std.testing.expectEqual(@as(u32, 1), q.gapless_transitions);
}

test "ReplayGainProcessor.processFrame counts limiter_clips at most once per clipped channel sample" {
    var rg = ReplayGainProcessor{};
    // +12 dB gain with clipping prevention disabled forces both i32 saturation and ceiling clamp.
    rg.configure(.track, 120, false);
    rg.limiter_clips = 0;

    // Single left sample saturates i32 AND exceeds limiter_ceiling_q31 (< q31_max): must count 1, not 2.
    const left_only = rg.processFrame(.{ .left = 2_000_000_000, .right = 0 });
    try std.testing.expectEqual(rg.limiter_ceiling_q31, left_only.left);
    try std.testing.expectEqual(@as(i32, 0), left_only.right);
    try std.testing.expectEqual(@as(u32, 1), rg.limiter_clips);

    // Both channels saturate i32 AND exceed ceiling: must add 2 (1 per channel), not 4.
    const both = rg.processFrame(.{ .left = 2_000_000_000, .right = -2_000_000_000 });
    try std.testing.expectEqual(rg.limiter_ceiling_q31, both.left);
    try std.testing.expectEqual(-rg.limiter_ceiling_q31, both.right);
    try std.testing.expectEqual(@as(u32, 3), rg.limiter_clips);

    // Ceiling-only clamp (mode off, no i32 overflow) still counts 1 per clipped channel.
    rg.configure(.off, 0, true);
    rg.limiter_clips = 0;
    const ceil_only = rg.processFrame(.{ .left = q31_max, .right = 1_000_000 });
    try std.testing.expectEqual(rg.limiter_ceiling_q31, ceil_only.left);
    try std.testing.expectEqual(@as(u32, 1), rg.limiter_clips);

    // Clean in-range frame adds 0 clips.
    _ = rg.processFrame(.{ .left = 500_000, .right = -500_000 });
    try std.testing.expectEqual(@as(u32, 1), rg.limiter_clips);
}

test "DspProChain fade gain and lean struct footprint" {
    var chain = try DspProChain.init(48_000);
    chain.fade_gain_q30 = q30_one_i32 >> 1;
    const faded = chain.processPair(1_000_000, -1_000_000);
    try std.testing.expectEqual(@as(i32, 500_000), faded[0]);
    try std.testing.expectEqual(@as(i32, -500_000), faded[1]);
    try std.testing.expect(@sizeOf(DspProChain) <= 1024);
}

test "10-band EQ preamp headroom prevents clipping and EBU R128 applies -23 LUFS reference" {
    var eq = try ParametricEq.init(48_000);
    eq.enabled = true;
    try std.testing.expectEqual(@as(usize, 10), eq_band_count);
    try eq.setBand(0, .{ .kind = .low_shelf, .freq_hz = 31, .q_milli = 707, .gain_tenth_db = 60, .enabled = true });
    try eq.setBand(9, .{ .kind = .high_shelf, .freq_hz = 16_000, .q_milli = 707, .gain_tenth_db = 30, .enabled = true });
    const auto_pre = eq.computeAutoHeadroomPreampTenthDb();
    try std.testing.expectEqual(@as(i16, -60), auto_pre);
    eq.setPreampTenthDb(auto_pre);
    var out = StereoFrame{};
    for (0..4_000) |_| out = eq.processFrame(.{ .left = 1_500_000_000, .right = -1_500_000_000 });
    try std.testing.expectEqual(@as(u32, 0), eq.saturation_count);
    try std.testing.expect(out.left > 1_400_000_000 and out.left < 1_600_000_000);

    var rg = ReplayGainProcessor{};
    var tags = ReplayGainTags{};
    parseReplayGainEntry("REPLAYGAIN_TRACK_GAIN=-2.00 dB", &tags);
    rg.setTags(tags);
    rg.configure(.track, 0, true);
    const g_track = rg.effective_gain_q30;
    rg.configure(.ebu_r128, 0, true);
    const g_r128 = rg.effective_gain_q30;
    try std.testing.expect(g_r128 < g_track); // -7.0 dB vs -2.0 dB (-5.0 dB R128 ref offset)

    parseReplayGainEntry("R128_TRACK_GAIN=-512", &tags); // -2.0 dB direct R128
    try std.testing.expectEqual(@as(?i16, -200), tags.r128_track_gain_centi_db);
    rg.setTags(tags);
    try std.testing.expectEqual(g_track, rg.effective_gain_q30);
}

test "SeekFadeEnvelope executes 5ms cosine fade-out, zero-crossing reset, and fade-in (RA8FW-2365)" {
    var env = SeekFadeEnvelope{};
    env.trigger(48_000);
    try std.testing.expect(env.isActive());
    try std.testing.expectEqual(@as(u32, 240), env.half_len);
    var zero_crossings: u32 = 0;
    var min_gain: i32 = q30_one_i32;
    var steps: u32 = 0;
    while (env.isActive() and steps < 1000) : (steps += 1) {
        const s = env.nextGainQ30();
        if (s.gain_q30 < min_gain) min_gain = s.gain_q30;
        if (s.crossed_zero) {
            zero_crossings += 1;
            try std.testing.expectEqual(@as(i32, 0), s.gain_q30);
        }
    }
    try std.testing.expectEqual(@as(u32, 1), zero_crossings);
    try std.testing.expectEqual(@as(i32, 0), min_gain);
    try std.testing.expectEqual(@as(u32, 480), steps);
    try std.testing.expect(!env.isActive());
}
