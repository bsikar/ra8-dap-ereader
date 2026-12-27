//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, pure-integer Q2.30 Audiophile DSP Pro chain and live ES9039Q2M
//! DAC + U404/U424 isolator/mute-relay controller for `bsikar/ra8-dap-ereader`.
//!
//! Built for Cortex-M33 CPU1 (`64 KiB` MRAM budget, zero runtime `libm`/float
//! helpers in the audio path, lean `.bss`) and direct integration into
//! `src/cpu1_main.zig` `pumpAudioIo()`:
//! - 5-band Parametric EQ (peaking, low-shelf, high-shelf, Jury-stable Q2.30)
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
pub const eq_band_count: usize = 5;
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

// 1. 5-Band Parametric Biquad EQ (Q2.30, pure-integer RBJ synthesis)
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
    specs: [eq_band_count]EqBandSpec = defaultSpecs(),
    coeffs: [eq_band_count]BiquadCoeffs = @splat(BiquadCoeffs.unity),
    left_state: [eq_band_count]BiquadState = @splat(.{}),
    right_state: [eq_band_count]BiquadState = @splat(.{}),
    saturation_count: u32 = 0,

    pub fn defaultSpecs() [eq_band_count]EqBandSpec {
        return .{
            .{ .kind = .low_shelf, .freq_hz = 80, .q_milli = 707, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 320, .q_milli = 1_000, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 1_000, .q_milli = 1_000, .enabled = true },
            .{ .kind = .peaking, .freq_hz = 3_500, .q_milli = 1_000, .enabled = true },
            .{ .kind = .high_shelf, .freq_hz = 10_000, .q_milli = 707, .enabled = true },
        };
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

// 4. ReplayGain (VORBIS_COMMENT parser + gain applier + peak limiter)
pub const ReplayGainMode = enum(u8) { off = 0, track = 1, album = 2 };
pub const ReplayGainTags = struct {
    track_gain_centi_db: ?i16 = null,
    album_gain_centi_db: ?i16 = null,
    track_peak_q16: ?u32 = null,
    album_peak_q16: ?u32 = null,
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
    }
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
        const tag_gain: ?i16 = if (self.mode == .track) self.tags.track_gain_centi_db orelse self.tags.album_gain_centi_db else self.tags.album_gain_centi_db orelse self.tags.track_gain_centi_db;
        const tag_peak: ?u32 = if (self.mode == .track) self.tags.track_peak_q16 orelse self.tags.album_peak_q16 else self.tags.album_peak_q16 orelse self.tags.track_peak_q16;
        var g = dbCentiToLinearQ30(@as(i32, tag_gain orelse 0) + @as(i32, self.preamp_tenth_db) * 10);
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
    pub fn processFrame(self: *ReplayGainProcessor, frame: StereoFrame) StereoFrame {
        var f = frame;
        if (self.mode != .off or self.effective_gain_q30 != q30_one) {
            f.left = satI32(mulQ30(self.effective_gain_q30, f.left), &self.limiter_clips);
            f.right = satI32(mulQ30(self.effective_gain_q30, f.right), &self.limiter_clips);
        }
        const hi = self.limiter_ceiling_q31;
        if (f.left > hi or f.left < -hi) {
            f.left = std.math.clamp(f.left, -hi, hi);
            self.limiter_clips +|= 1;
        }
        if (f.right > hi or f.right < -hi) {
            f.right = std.math.clamp(f.right, -hi, hi);
            self.limiter_clips +|= 1;
        }
        return f;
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

// 6. Combined Zero-Heap CPU1 DSP Pro Chain
pub const DspProChain = struct {
    eq: ParametricEq = .{},
    balance: BalanceControl = .{},
    crossfeed: Bs2bCrossfeed = .{},
    replay_gain: ReplayGainProcessor = .{},
    fade_gain_q30: i32 = q30_one_i32,
    bypass_all: bool = false,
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
};

// 7. Hearing-Protection Cap + ES9039Q2M @ 0x48 + U404/U424 Mute/Relay Guard
pub const OutputRouteKind = enum(u8) { se_3_5mm = 0, bal_4_4mm = 1 };
pub const CapResult = struct { effective_step: u8, atten_half_db: u8, was_capped: bool };

pub const HearingProtectionCap = struct {
    pub const max_step: u8 = 199;
    pub const default_se_safe_cap: u8 = 155;
    pub const default_bal_safe_cap: u8 = 175;
    safe_cap_enabled: bool = true,
    se_max_step: u8 = default_se_safe_cap,
    bal_max_step: u8 = default_bal_safe_cap,
    user_max_step: u8 = max_step,
    pub fn setUserCap(self: *HearingProtectionCap, step: u8) void {
        self.user_max_step = @min(step, max_step);
    }
    pub fn setRouteCaps(self: *HearingProtectionCap, se_step: u8, bal_step: u8) void {
        self.se_max_step = @min(se_step, max_step);
        self.bal_max_step = @min(bal_step, max_step);
    }
    pub fn activeLimit(self: *const HearingProtectionCap, route: OutputRouteKind) u8 {
        var lim = @min(self.user_max_step, max_step);
        if (self.safe_cap_enabled) lim = @min(lim, if (route == .se_3_5mm) self.se_max_step else self.bal_max_step);
        return lim;
    }
    pub fn enforceStep(self: *const HearingProtectionCap, requested_step: u8, route: OutputRouteKind) CapResult {
        const req = @min(requested_step, max_step);
        const lim = self.activeLimit(route);
        const eff = @min(req, lim);
        return .{ .effective_step = eff, .atten_half_db = max_step - eff, .was_capped = req > lim };
    }
};

/// Datasheet-verified ES9039Q2M registers matching `fw_drv_audio.es9039q2m`.
pub const es9039_reg = struct {
    pub const default_i2c_addr: u7 = 0x48;
    pub const alt_i2c_addr: u7 = 0x49;
    pub const expected_chip_id: u8 = 0x39;
    pub const system_config: u8 = 0x00;
    pub const sys_mode_config: u8 = 0x01;
    pub const clock_config: u8 = 0x04;
    pub const dac_clock_div: u8 = 0x05;
    pub const input_selection: u8 = 0x1D;
    pub const data_path_config: u8 = 0x39;
    pub const volume_ch1: u8 = 0x4A;
    pub const volume_ch2: u8 = 0x4B;
    pub const vol_up_rate: u8 = 0x4E;
    pub const vol_down_rate: u8 = 0x4F;
    pub const dac_mute: u8 = 0x56;
    pub const filter_shape: u8 = 0x58;
    pub const thd_c2_ch1_lsb: u8 = 0x5B;
    pub const thd_c2_ch2_lsb: u8 = 0x5D;
    pub const thd_c3_ch1_lsb: u8 = 0x5F;
    pub const thd_c3_ch2_lsb: u8 = 0x61;
    pub const thd_bypass: u8 = 0x63;
    pub const status_read: u8 = 0xE0;
    pub const chip_id_read: u8 = 0xE1;
    pub const sys_dac_enable_bit: u8 = 0x02;
    pub const sys_auto_clk_gear_bit: u8 = 0x01;
    pub const mode_sync_bit: u8 = 0x01;
    pub const mode_dsd_bit: u8 = 0x02;
    pub const mode_dop_bit: u8 = 0x04;
    pub const mode_mclk_en_bit: u8 = 0x80;
    pub const mute_both_mask: u8 = 0x03;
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
};
pub const DacInputMode = enum(u3) { i2s_pcm = 0, lj_pcm = 1, rj_pcm = 2, dop = 3, dsd_native = 4 };
pub const DacBitDepth = enum(u2) { bits_16 = 0, bits_24 = 1, bits_32 = 2 };
pub const DacSampleRate = enum(u8) {
    pcm_44k1,
    pcm_48k,
    pcm_88k2,
    pcm_96k,
    pcm_176k4,
    pcm_192k,
    pcm_352k8,
    pcm_384k,
    pcm_705k6,
    pcm_768k,
    dsd64,
    dsd128,
    dsd256,
    dsd512,
    pub fn isDsd(self: DacSampleRate) bool {
        return @backingInt(self) >= @backingInt(DacSampleRate.dsd64);
    }
    pub fn is44k1Family(self: DacSampleRate) bool {
        return self.isDsd() or switch (self) {
            .pcm_44k1, .pcm_88k2, .pcm_176k4, .pcm_352k8, .pcm_705k6 => true,
            else => false,
        };
    }
};
pub const ThdCompConfig = struct {
    pub const max_coeff: i16 = 4_096;
    c2_ch1: i16 = 0,
    c2_ch2: i16 = 0,
    c3_ch1: i16 = 0,
    c3_ch2: i16 = 0,
    enabled: bool = false,
};
pub const DacError = error{ I2cNack, I2cBusError, IsolatorRailsOff, InvalidFormat, HighVoltageLockoutOnSe, ThdCoeffOutOfRange, UnexpectedChipId, ReadUnavailable };
pub const I2cWriteFn = *const fn (ctx: ?*anyopaque, addr: u7, reg: u8, value: u8) DacError!void;
pub const I2cReadFn = *const fn (ctx: ?*anyopaque, addr: u7, reg: u8) DacError!u8;

/// Guard callbacks for `U404` (`AUDIO_DIG_EN`) + `U424` (`AUDIO_AUX_EN`) PCA9306
/// isolators and `AUDIO_MUTE_RELAY_N` / `AUDIO_DESK_EN` / `AUDIO_OUT_SEL` relays.
pub const RelayGuardOps = struct {
    ctx: ?*anyopaque = null,
    isolatorRailsReady: *const fn (ctx: ?*anyopaque) bool,
    setMuteRelay: *const fn (ctx: ?*anyopaque, muted: bool) void,
    setDesktopHvEnable: *const fn (ctx: ?*anyopaque, enabled: bool) void,
    setOutputRoutePin: *const fn (ctx: ?*anyopaque, route: OutputRouteKind) void,
    delayMs: *const fn (ctx: ?*anyopaque, ms: u32) void,
};

pub const Es9039Controller = struct {
    i2c_addr: u7 = es9039_reg.default_i2c_addr,
    i2c_ctx: ?*anyopaque = null,
    i2c_write: I2cWriteFn,
    i2c_read: ?I2cReadFn = null,
    guard: RelayGuardOps,
    hearing_cap: HearingProtectionCap = .{},
    mute_settle_ms: u32 = 15,
    post_switch_settle_ms: u32 = 10,
    muted: bool = true,
    route: OutputRouteKind = .se_3_5mm,
    desktop_hv_enabled: bool = false,
    vol_left_step: u8 = 120,
    vol_right_step: u8 = 120,
    filter: DacFilterPreset = .linear_phase_fast_apodizing,
    input_mode: DacInputMode = .i2s_pcm,
    sample_rate: DacSampleRate = .pcm_48k,
    bit_depth: DacBitDepth = .bits_32,
    thd: ThdCompConfig = .{},

    fn ensureIsolatorsReady(self: *const Es9039Controller) DacError!void {
        if (!self.guard.isolatorRailsReady(self.guard.ctx)) return error.IsolatorRailsOff;
    }
    fn writeReg(self: *const Es9039Controller, reg: u8, val: u8) DacError!void {
        try self.ensureIsolatorsReady();
        try self.i2c_write(self.i2c_ctx, self.i2c_addr, reg, val);
    }
    fn writeReg16Le(self: *const Es9039Controller, lsb_reg: u8, val: i16) DacError!void {
        const raw: u16 = @bitCast(val);
        try self.writeReg(lsb_reg, @truncate(raw));
        try self.writeReg(lsb_reg + 1, @truncate(raw >> 8));
    }
    fn beginGuardedSwitch(self: *Es9039Controller) DacError!bool {
        try self.ensureIsolatorsReady();
        const was_muted = self.muted;
        if (!was_muted) {
            self.guard.setMuteRelay(self.guard.ctx, true);
            try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
            self.guard.delayMs(self.guard.ctx, self.mute_settle_ms);
        }
        return was_muted;
    }
    fn endGuardedSwitch(self: *Es9039Controller, was_muted: bool) DacError!void {
        if (!was_muted) {
            self.guard.delayMs(self.guard.ctx, self.post_switch_settle_ms);
            try self.writeReg(es9039_reg.dac_mute, 0x00);
            self.guard.setMuteRelay(self.guard.ctx, false);
        }
    }
    pub fn verifyChipId(self: *const Es9039Controller) DacError!u8 {
        try self.ensureIsolatorsReady();
        const read_fn = self.i2c_read orelse return error.ReadUnavailable;
        const id = try read_fn(self.i2c_ctx, self.i2c_addr, es9039_reg.chip_id_read);
        return if (id == es9039_reg.expected_chip_id) id else error.UnexpectedChipId;
    }
    pub fn initSafeMuted(self: *Es9039Controller) DacError!void {
        self.guard.setMuteRelay(self.guard.ctx, true);
        self.guard.setDesktopHvEnable(self.guard.ctx, false);
        self.desktop_hv_enabled = false;
        try self.ensureIsolatorsReady();
        try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        self.muted = true;
        _ = try self.setVolumeLR(self.vol_left_step, self.vol_right_step);
        try self.writeReg(es9039_reg.vol_up_rate, 0x04);
        try self.writeReg(es9039_reg.vol_down_rate, 0x04);
        try self.writeReg(es9039_reg.filter_shape, @backingInt(self.filter));
        try self.writeReg(es9039_reg.system_config, es9039_reg.sys_dac_enable_bit | es9039_reg.sys_auto_clk_gear_bit);
    }
    pub fn setVolumeLR(self: *Es9039Controller, left_step: u8, right_step: u8) DacError!struct { left: CapResult, right: CapResult } {
        const cl = self.hearing_cap.enforceStep(left_step, self.route);
        const cr = self.hearing_cap.enforceStep(right_step, self.route);
        try self.writeReg(es9039_reg.volume_ch1, cl.atten_half_db);
        try self.writeReg(es9039_reg.volume_ch2, cr.atten_half_db);
        self.vol_left_step = cl.effective_step;
        self.vol_right_step = cr.effective_step;
        return .{ .left = cl, .right = cr };
    }
    pub fn setMute(self: *Es9039Controller, mute: bool) DacError!void {
        if (mute) {
            self.guard.setMuteRelay(self.guard.ctx, true);
            try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        } else {
            try self.writeReg(es9039_reg.dac_mute, 0x00);
            self.guard.delayMs(self.guard.ctx, self.post_switch_settle_ms);
            self.guard.setMuteRelay(self.guard.ctx, false);
        }
        self.muted = mute;
    }
    pub fn setFilterGuarded(self: *Es9039Controller, preset: DacFilterPreset) DacError!void {
        const was_muted = try self.beginGuardedSwitch();
        try self.writeReg(es9039_reg.filter_shape, @backingInt(preset));
        self.filter = preset;
        try self.endGuardedSwitch(was_muted);
    }
    pub fn setFormatGuarded(self: *Es9039Controller, mode: DacInputMode, rate: DacSampleRate, depth: DacBitDepth) DacError!void {
        switch (mode) {
            .i2s_pcm, .lj_pcm, .rj_pcm => if (rate.isDsd()) return error.InvalidFormat,
            .dop => if (!rate.isDsd() or rate == .dsd512 or depth == .bits_16) return error.InvalidFormat,
            .dsd_native => if (!rate.isDsd()) return error.InvalidFormat,
        }
        const was_muted = try self.beginGuardedSwitch();
        const gear: u8 = switch (rate) {
            .pcm_44k1, .pcm_48k => 2,
            .pcm_88k2, .pcm_96k, .pcm_176k4, .pcm_192k => 1,
            else => 0,
        };
        const div_val: u8 = switch (rate) {
            .pcm_705k6, .pcm_768k, .dsd512 => 0x00,
            .pcm_352k8, .pcm_384k, .dsd256 => 0x01,
            .pcm_176k4, .pcm_192k, .dsd128 => 0x03,
            else => 0x07,
        };
        const mode_bit: u8 = if (mode == .dsd_native) es9039_reg.mode_dsd_bit else if (mode == .dop) es9039_reg.mode_dop_bit else 0;
        const path_val: u8 = if (mode == .dsd_native) 0x02 else if (mode == .dop) 0x01 else 0x00;
        try self.writeReg(es9039_reg.clock_config, gear << 2);
        try self.writeReg(es9039_reg.dac_clock_div, div_val);
        try self.writeReg(es9039_reg.input_selection, (@as(u8, @backingInt(mode)) << 4) | (@as(u8, @backingInt(depth)) << 2));
        try self.writeReg(es9039_reg.sys_mode_config, es9039_reg.mode_mclk_en_bit | es9039_reg.mode_sync_bit | mode_bit);
        try self.writeReg(es9039_reg.data_path_config, path_val);
        self.input_mode = mode;
        self.sample_rate = rate;
        self.bit_depth = depth;
        try self.endGuardedSwitch(was_muted);
    }
    pub fn setThdCompGuarded(self: *Es9039Controller, cfg: ThdCompConfig) DacError!void {
        for ([_]i16{ cfg.c2_ch1, cfg.c2_ch2, cfg.c3_ch1, cfg.c3_ch2 }) |c| {
            if (c < -ThdCompConfig.max_coeff or c > ThdCompConfig.max_coeff) return error.ThdCoeffOutOfRange;
        }
        const was_muted = try self.beginGuardedSwitch();
        try self.writeReg16Le(es9039_reg.thd_c2_ch1_lsb, cfg.c2_ch1);
        try self.writeReg16Le(es9039_reg.thd_c2_ch2_lsb, cfg.c2_ch2);
        try self.writeReg16Le(es9039_reg.thd_c3_ch1_lsb, cfg.c3_ch1);
        try self.writeReg16Le(es9039_reg.thd_c3_ch2_lsb, cfg.c3_ch2);
        try self.writeReg(es9039_reg.thd_bypass, if (cfg.enabled) 0x00 else 0x01);
        self.thd = cfg;
        try self.endGuardedSwitch(was_muted);
    }
    pub fn switchOutputRouteGuarded(self: *Es9039Controller, target_route: OutputRouteKind, want_desktop_hv: bool) DacError!void {
        if (target_route == .se_3_5mm and want_desktop_hv) return error.HighVoltageLockoutOnSe;
        try self.ensureIsolatorsReady();
        const was_muted = self.muted;
        self.guard.setMuteRelay(self.guard.ctx, true);
        try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        self.guard.setDesktopHvEnable(self.guard.ctx, false);
        self.desktop_hv_enabled = false;
        self.guard.delayMs(self.guard.ctx, self.mute_settle_ms);
        self.guard.setOutputRoutePin(self.guard.ctx, target_route);
        self.route = target_route;
        _ = try self.setVolumeLR(self.vol_left_step, self.vol_right_step);
        if (want_desktop_hv) {
            self.guard.setDesktopHvEnable(self.guard.ctx, true);
            self.desktop_hv_enabled = true;
        }
        try self.endGuardedSwitch(was_muted);
    }
};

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

test "ES9039Q2M controller enforces U404/U424 rail guard, hearing cap, and mute-first relay sequence" {
    const EventKind = enum { mute_relay, desk_hv, out_route, delay, i2c_write };
    const LogEntry = struct { kind: EventKind, a: u32 = 0, b: u32 = 0 };
    const MockHw = struct {
        rails_ready: bool = false,
        log: [64]LogEntry = undefined,
        len: usize = 0,

        fn push(self: *@This(), e: LogEntry) void {
            if (self.len < self.log.len) {
                self.log[self.len] = e;
                self.len += 1;
            }
        }
        fn railsReady(ctx: ?*anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx.?))).rails_ready;
        }
        fn setMuteRelay(ctx: ?*anyopaque, m: bool) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .mute_relay, .a = @intFromBool(m) });
        }
        fn setDesktopHv(ctx: ?*anyopaque, en: bool) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .desk_hv, .a = @intFromBool(en) });
        }
        fn setRoute(ctx: ?*anyopaque, r: OutputRouteKind) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .out_route, .a = @backingInt(r) });
        }
        fn delayMs(ctx: ?*anyopaque, ms: u32) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .delay, .a = ms });
        }
        fn i2cWrite(ctx: ?*anyopaque, addr: u7, reg: u8, val: u8) DacError!void {
            if (addr != es9039_reg.default_i2c_addr) return error.I2cNack;
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .i2c_write, .a = reg, .b = val });
        }
        fn i2cRead(_: ?*anyopaque, addr: u7, reg: u8) DacError!u8 {
            if (addr != es9039_reg.default_i2c_addr) return error.I2cNack;
            return if (reg == es9039_reg.chip_id_read) es9039_reg.expected_chip_id else 0;
        }
    };

    var hw = MockHw{};
    var dac = Es9039Controller{
        .i2c_ctx = &hw,
        .i2c_write = MockHw.i2cWrite,
        .i2c_read = MockHw.i2cRead,
        .guard = .{
            .ctx = &hw,
            .isolatorRailsReady = MockHw.railsReady,
            .setMuteRelay = MockHw.setMuteRelay,
            .setDesktopHvEnable = MockHw.setDesktopHv,
            .setOutputRoutePin = MockHw.setRoute,
            .delayMs = MockHw.delayMs,
        },
    };

    try std.testing.expectError(DacError.IsolatorRailsOff, dac.verifyChipId());
    try std.testing.expectError(DacError.IsolatorRailsOff, dac.setFilterGuarded(.minimum_phase));

    hw.rails_ready = true;
    var dac_no_read = dac;
    dac_no_read.i2c_read = null;
    try std.testing.expectError(DacError.ReadUnavailable, dac_no_read.verifyChipId());
    try std.testing.expectEqual(es9039_reg.expected_chip_id, try dac.verifyChipId());
    try dac.initSafeMuted();
    try std.testing.expect(dac.muted);

    const cap_res = try dac.setVolumeLR(190, 190);
    try std.testing.expect(cap_res.left.was_capped);
    try std.testing.expectEqual(@as(u8, HearingProtectionCap.default_se_safe_cap), cap_res.left.effective_step);
    try std.testing.expectEqual(@as(u8, 44), cap_res.left.atten_half_db);

    try dac.setMute(false);
    hw.len = 0;
    try dac.setFilterGuarded(.linear_phase_slow);
    try std.testing.expectEqual(@as(usize, 7), hw.len);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 1 }, hw.log[0]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x03 }, hw.log[1]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 15 }, hw.log[2]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.filter_shape, .b = 4 }, hw.log[3]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 10 }, hw.log[4]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x00 }, hw.log[5]);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 0 }, hw.log[6]);

    try std.testing.expectError(DacError.HighVoltageLockoutOnSe, dac.switchOutputRouteGuarded(.se_3_5mm, true));

    hw.len = 0;
    try dac.switchOutputRouteGuarded(.bal_4_4mm, true);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 1 }, hw.log[0]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x03 }, hw.log[1]);
    try std.testing.expectEqual(LogEntry{ .kind = .desk_hv, .a = 0 }, hw.log[2]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 15 }, hw.log[3]);
    try std.testing.expectEqual(LogEntry{ .kind = .out_route, .a = 1 }, hw.log[4]);
    try std.testing.expect(dac.desktop_hv_enabled);

    try std.testing.expectError(DacError.InvalidFormat, dac.setFormatGuarded(.i2s_pcm, .dsd64, .bits_24));
    try std.testing.expectError(DacError.InvalidFormat, dac.setFormatGuarded(.dop, .dsd128, .bits_16));
    try dac.setFormatGuarded(.dsd_native, .dsd256, .bits_32);
    try std.testing.expectEqual(DacSampleRate.dsd256, dac.sample_rate);

    try std.testing.expectError(DacError.ThdCoeffOutOfRange, dac.setThdCompGuarded(.{ .c2_ch1 = 5_000, .enabled = true }));
    try dac.setThdCompGuarded(.{ .c2_ch1 = -120, .c2_ch2 = 120, .c3_ch1 = 45, .c3_ch2 = -45, .enabled = true });
    try std.testing.expect(dac.thd.enabled);

    var chain = try DspProChain.init(48_000);
    chain.fade_gain_q30 = q30_one_i32 >> 1;
    const faded = chain.processPair(1_000_000, -1_000_000);
    try std.testing.expectEqual(@as(i32, 500_000), faded[0]);
    try std.testing.expectEqual(@as(i32, -500_000), faded[1]);
    try std.testing.expect(@sizeOf(DspProChain) <= 512);
}
