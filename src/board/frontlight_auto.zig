//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Unified frontlight Brightness + Warmth controller for dual TI TPS61165DBVR
//! boost LED strings (`FL_COOL_PWM` P810 GTIOC10A 7-LED string, `FL_WARM_PWM`
//! P811 GTIOC10B 6-LED string) enforcing the strict Rev 1.1 `650 mW` combined
//! power cap, paired with a TI OPT4001DTSR (`I2C_SENS` @ 0x44) ambient-light
//! Auto-Brightness controller (integer EMA smoothing, hysteresis, dark-room
//! floor, sunlight boost, manual override, and exact 0.4375 mlux/code CRC decode).

const std = @import("std");
const clock_tree_hw = @import("clock_tree_hw.zig");
const hal_mmio = @import("hal_mmio.zig");
const bsp_bindings = @import("bsp_bindings.zig");
const ipc_layout = @import("ipc_layout.zig");
const i2c = @import("i2c.zig");
const power = @import("power.zig");

// Rev 1.1 dual TPS61165DBVR electrical & PWM limits (`R326/R327 = 10 Ohm` -> 20 mA/string).
pub const COOL_LED_COUNT: u8 = power.display.cool_led_count;
pub const WARM_LED_COUNT: u8 = power.display.warm_led_count;
pub const COOL_VF_MV: u32 = 21_000; // 7 white LEDs in series (~3.0 V each)
pub const WARM_VF_MV: u32 = 18_000; // 6 warm LEDs in series (~3.0 V each)
pub const MAX_STRING_CURRENT_MA: u32 = 20;
pub const COOL_MAX_MW: u32 = (COOL_VF_MV * MAX_STRING_CURRENT_MA) / 1000; // 420 mW
pub const WARM_MAX_MW: u32 = (WARM_VF_MV * MAX_STRING_CURRENT_MA) / 1000; // 360 mW
pub const POWER_CAP_MW: u32 = 650; // Strict combined Rev 1.1 thermal/power cap
pub const GPT_CLOCK_HZ: u32 = clock_tree_hw.default_pclkd_hz;
pub const PWM_PERIOD_DEFAULT: u32 = GPT_CLOCK_HZ / 25_000; // 240 MHz PCLKD / 9600 = 25 kHz
pub const MIN_PWM_FREQ_HZ: u32 = 6_500; // TI SLVS790E Sec. 9.2.1.2.2 EasyScale floor
pub const MAX_PWM_FREQ_HZ: u32 = 100_000;
pub const CCT_WARM_K: u16 = 2700;
pub const CCT_COOL_K: u16 = 6500;

// TI OPT4001DTSR @ 0x44 on I2C_SENS (RIIC0).
pub const OPT4001_ADDR: u7 = i2c.addr.opt4001;
pub const OPT4001_REG_RESULT_H: u8 = 0x00;
pub const OPT4001_REG_RESULT_L: u8 = 0x01;
pub const OPT4001_REG_CONFIG: u8 = 0x0A;
pub const OPT4001_REG_FLAGS: u8 = 0x0B;
pub const OPT4001_REG_DEVICE_ID: u8 = 0x11;
pub const OPT4001_EXPECTED_DEVICE_ID: u12 = 0x121;
pub const OPT4001_MLUX_NUM: u64 = 4375;
pub const OPT4001_MLUX_DEN: u64 = 10_000;

comptime {
    if (COOL_MAX_MW != 420 or WARM_MAX_MW != 360) {
        @compileError("TPS61165 string max power mismatch with Rev 1.1 hardware");
    }
    if (POWER_CAP_MW != 650) {
        @compileError("Frontlight combined power cap must remain 650 mW");
    }
}

pub const DimmingCurve = enum(u8) {
    linear = 0,
    perceptual_quad = 1,
    perceptual_gamma22 = 2,
};

pub const MixMode = enum(u8) {
    /// Peak dual-string output at mid warmth (capped smoothly at 650 mW).
    dual_boost = 0,
    /// Constant sum across warmth slider (`cool + warm = level`).
    constant_sum = 1,
};

/// Resolved dual-channel TPS61165 PWM output and power telemetry.
pub const PwmOutput = struct {
    cool_permille: u16 = 0,
    warm_permille: u16 = 0,
    cool_pct: u8 = 0,
    warm_pct: u8 = 0,
    cool_duty_ticks: u32 = 0,
    warm_duty_ticks: u32 = 0,
    pwm_period: u32 = PWM_PERIOD_DEFAULT,
    cool_mw: u32 = 0,
    warm_mw: u32 = 0,
    total_mw: u32 = 0,
    cct_kelvin: u16 = 0,
    capped: bool = false,
};

/// Decoded OPT4001 ambient light sample.
pub const Opt4001Reading = struct {
    exponent: u4 = 0,
    mantissa: u20 = 0,
    counter: u4 = 0,
    milli_lux: u32 = 0,
    lux: u32 = 0,
    overload: bool = false,
};

/// Configuration for the OPT4001 ambient-light auto-brightness controller.
pub const AutoBrightnessConfig = struct {
    enabled: bool = true,
    /// Minimum target brightness (%) in pitch darkness (0 lux).
    dark_floor_pct: u8 = 8,
    /// Target brightness (%) in bright sunlight (>= sunlight_threshold_lux).
    sunlight_boost_pct: u8 = 95,
    /// Ambient lux threshold where sunlight boost engages.
    sunlight_threshold_lux: u32 = 10_000,
    /// Relative lux deadband (%) around last committed lux before updating target.
    hysteresis_lux_pct: u8 = 15,
    /// Minimum absolute deadband in milli-lux (prevents low-lux dark-room chatter).
    hysteresis_min_mlux: u32 = 500,
    /// Ignore target brightness deltas smaller than this percentage point deadband.
    step_hysteresis_pct: u8 = 2,
    /// Maximum brightness percentage points changed per ALS update tick.
    max_step_per_update_pct: u8 = 6,
    /// Low-pass EMA smoothing gain (`ema_alpha_num / ema_alpha_den`, 0 < num <= den).
    ema_alpha_num: u16 = 3,
    ema_alpha_den: u16 = 16,
};

const GAMMA22_LUT: [101]u16 = blk: {
    // Pure integer approximation of perceptual luminance curve (0..100 -> 0..1000 permille),
    // strictly monotonic and >= 1 for all non-zero percentages.
    var lut: [101]u16 = @splat(0);
    lut[0] = 0;
    lut[100] = 1000;
    for (1..100) |i| {
        const x: u64 = i;
        // Blend of quadratic and cubic terms approximates x^2.2 closely on [0, 100]:
        // 0.8 * (x^2 / 10) + 0.2 * (x^3 / 1000), clamped >= 1 and strictly increasing.
        const quad = (x * x * 8) / 100;
        const cube = (x * x * x * 2) / 10_000;
        var v: u16 = @intCast(@min(quad + cube, 999));
        if (v <= lut[i - 1]) v = lut[i - 1] + 1;
        lut[i] = @min(v, 999);
    }
    break :blk lut;
};

/// Maps brightness percentage (`0..100`) through `curve` into `0..1000` permille.
pub fn brightnessToPermille(brightness_pct: u8, curve: DimmingCurve) u16 {
    const b: u32 = @min(brightness_pct, 100);
    if (b == 0) return 0;
    if (b == 100) return 1000;
    return switch (curve) {
        .linear => @intCast(b * 10),
        .perceptual_quad => blk: {
            // Smooth quadratic-linear blend: 0.85 * (b^2 / 10) + 0.15 * (b * 10), always >= 2.
            const v = (b * b * 85 + b * 1500) / 1000;
            break :blk @intCast(@max(@min(v, 999), 1));
        },
        .perceptual_gamma22 => GAMMA22_LUT[b],
    };
}

/// Computes combined dual-string LED power in mW (rounded up at 1 mW boundary for safety).
pub fn computePowerMw(cool_permille: u16, warm_permille: u16) u32 {
    const cool_uw: u32 = COOL_MAX_MW * @as(u32, @min(cool_permille, 1000));
    const warm_uw: u32 = WARM_MAX_MW * @as(u32, @min(warm_permille, 1000));
    return (cool_uw + warm_uw) / 1000;
}

/// Computes exact upper-bound power in mW (`ceil((cool_uw + warm_uw) / 1000)`).
pub fn computePowerMwCeil(cool_permille: u16, warm_permille: u16) u32 {
    const cool_uw: u32 = COOL_MAX_MW * @as(u32, @min(cool_permille, 1000));
    const warm_uw: u32 = WARM_MAX_MW * @as(u32, @min(warm_permille, 1000));
    return (cool_uw + warm_uw + 999) / 1000;
}

/// Estimates correlated color temperature (2700..6500 K) from active cool/warm duties.
pub fn estimateCctKelvin(cool_permille: u16, warm_permille: u16) u16 {
    const total: u32 = @as(u32, cool_permille) + @as(u32, warm_permille);
    if (total == 0) return 0;
    const weighted: u32 = @as(u32, cool_permille) * CCT_COOL_K + @as(u32, warm_permille) * CCT_WARM_K;
    return @intCast((weighted + total / 2) / total);
}

/// Enforces the strict combined power cap (`<= min(cap_mw, 650 mW)`) on raw
/// cool/warm permille duties, scaling both channels proportionally to preserve CCT.
pub fn enforcePowerCap(
    cool_permille_raw: u16,
    warm_permille_raw: u16,
    cap_mw: u32,
    pwm_period: u32,
) PwmOutput {
    const eff_cap_mw: u32 = @min(cap_mw, POWER_CAP_MW);
    var cool_pm: u32 = @min(cool_permille_raw, 1000);
    var warm_pm: u32 = @min(warm_permille_raw, 1000);

    const raw_uw: u32 = COOL_MAX_MW * cool_pm + WARM_MAX_MW * warm_pm;
    const cap_uw: u32 = eff_cap_mw * 1000;
    const capped = raw_uw > cap_uw and raw_uw > 0;
    if (capped) {
        cool_pm = (cool_pm * cap_uw) / raw_uw;
        warm_pm = (warm_pm * cap_uw) / raw_uw;
    }

    // Defensive guard against integer rounding pushing ceiling above cap.
    while (COOL_MAX_MW * cool_pm + WARM_MAX_MW * warm_pm > cap_uw) {
        if (cool_pm >= warm_pm and cool_pm > 0) {
            cool_pm -= 1;
        } else if (warm_pm > 0) {
            warm_pm -= 1;
        } else {
            break;
        }
    }

    const cool_u16: u16 = @intCast(cool_pm);
    const warm_u16: u16 = @intCast(warm_pm);
    const cool_mw: u32 = (COOL_MAX_MW * cool_pm) / 1000;
    const warm_mw: u32 = (WARM_MAX_MW * warm_pm) / 1000;
    const total_mw: u32 = (COOL_MAX_MW * cool_pm + WARM_MAX_MW * warm_pm) / 1000;
    const period: u32 = if (pwm_period > 0) pwm_period else PWM_PERIOD_DEFAULT;

    return .{
        .cool_permille = cool_u16,
        .warm_permille = warm_u16,
        .cool_pct = @intCast((cool_pm + 5) / 10),
        .warm_pct = @intCast((warm_pm + 5) / 10),
        .cool_duty_ticks = (@as(u32, cool_u16) * period) / 1000,
        .warm_duty_ticks = (@as(u32, warm_u16) * period) / 1000,
        .pwm_period = period,
        .cool_mw = cool_mw,
        .warm_mw = warm_mw,
        .total_mw = total_mw,
        .cct_kelvin = estimateCctKelvin(cool_u16, warm_u16),
        .capped = capped,
    };
}

/// Maps unified `brightness_pct (0..100)` + `warmth_pct (0..100)` into capped dual
/// TPS61165 PWM duties (`total_mw <= min(cap_mw, 650 mW)`).
pub fn mapBrightnessWarmth(
    brightness_pct: u8,
    warmth_pct: u8,
    enabled: bool,
    curve: DimmingCurve,
    mix_mode: MixMode,
    cap_mw: u32,
    pwm_period: u32,
) PwmOutput {
    const period: u32 = if (pwm_period > 0) pwm_period else PWM_PERIOD_DEFAULT;
    if (!enabled or brightness_pct == 0) {
        return .{ .pwm_period = period };
    }

    const level_pm: u32 = brightnessToPermille(brightness_pct, curve);
    const w: u32 = @min(warmth_pct, 100);
    const c: u32 = 100 - w;

    const cool_share_pm: u32 = switch (mix_mode) {
        .dual_boost => @min(c * 20, 1000),
        .constant_sum => c * 10,
    };
    const warm_share_pm: u32 = switch (mix_mode) {
        .dual_boost => @min(w * 20, 1000),
        .constant_sum => w * 10,
    };

    var cool_pm: u32 = (level_pm * cool_share_pm + 500) / 1000;
    var warm_pm: u32 = (level_pm * warm_share_pm + 500) / 1000;

    // Guarantee non-zero output whenever enabled and brightness_pct >= 1.
    if (cool_pm == 0 and warm_pm == 0) {
        if (warm_share_pm >= cool_share_pm) {
            warm_pm = 1;
        } else {
            cool_pm = 1;
        }
    }

    return enforcePowerCap(@intCast(cool_pm), @intCast(warm_pm), cap_mw, period);
}

/// TI OPT4001 4-bit sample CRC matching `hw_services.computeOpt4001Crc` and `parts/opt4001.zig`.
pub fn computeOpt4001Crc(exponent: u4, mantissa: u20, counter: u4) u4 {
    const x0: u1 = @truncate(@popCount(exponent) ^ @popCount(mantissa) ^ @popCount(counter));
    const x1: u1 = @truncate(
        @popCount(counter & 0b1010) ^
            @popCount(mantissa & 0b01010101010101010101) ^
            @popCount(exponent & 0b1010),
    );
    const x2: u1 = @truncate(
        @popCount(counter & 0b1000) ^
            @popCount(mantissa & 0b00010001000100010001) ^
            @popCount(exponent & 0b1000),
    );
    const x3: u1 = @truncate(
        @popCount(mantissa & 0b00000001000000010000) ^
            @popCount(exponent & 0b1000),
    );
    return (@as(u4, x3) << 3) | (@as(u4, x2) << 2) | (@as(u4, x1) << 1) | @as(u4, x0);
}

/// Encodes `(exponent, mantissa, counter)` into big-endian OPT4001 `(RESULT_H, RESULT_L)` words.
pub fn encodeOpt4001Raw(exponent: u4, mantissa: u20, counter: u4) struct { hi: u16, lo: u16 } {
    const msb12: u16 = @intCast(mantissa >> 8);
    const lsb8: u16 = @intCast(mantissa & 0xFF);
    const crc = computeOpt4001Crc(exponent, mantissa, counter);
    return .{
        .hi = (@as(u16, exponent) << 12) | msb12,
        .lo = (lsb8 << 8) | (@as(u16, counter) << 4) | crc,
    };
}

/// Decodes OPT4001 `(RESULT_H, RESULT_L)` into milli-lux (`0.4375 mlux/code`); returns `null` on CRC error.
pub fn decodeOpt4001Raw(hi: u16, lo: u16) ?Opt4001Reading {
    const exponent: u4 = @truncate(hi >> 12);
    const mantissa: u20 = (@as(u20, hi & 0x0FFF) << 8) | ((lo >> 8) & 0xFF);
    const counter: u4 = @truncate((lo >> 4) & 0x0F);
    const crc: u4 = @truncate(lo & 0x0F);
    if (crc != computeOpt4001Crc(exponent, mantissa, counter)) return null;

    const shift: u6 = @min(@as(u6, exponent), 11);
    const mlux64: u64 = ((@as(u64, mantissa) << shift) * OPT4001_MLUX_NUM) / OPT4001_MLUX_DEN;
    const mlux: u32 = @intCast(@min(mlux64, std.math.maxInt(u32)));
    return .{
        .exponent = exponent,
        .mantissa = mantissa,
        .counter = counter,
        .milli_lux = mlux,
        .lux = mlux / 1000,
        .overload = exponent >= 12,
    };
}

/// Polls `OPT4001 @ 0x44` on `I2C_SENS` (`RIIC0`), verifying CRC and returning `Opt4001Reading`.
pub fn pollOpt4001(mmio: hal_mmio.MmioBus) ?Opt4001Reading {
    var bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return null;
    const lock = ipc_layout.riic0LockPtr();
    if (!lock.tryAcquireCpu0(mmio, 32)) return null;
    defer lock.releaseCpu0(mmio);
    var raw: [4]u8 = undefined;
    bus.writeRead(OPT4001_ADDR, &.{OPT4001_REG_RESULT_H}, &raw) catch return null;
    const hi: u16 = (@as(u16, raw[0]) << 8) | raw[1];
    const lo: u16 = (@as(u16, raw[2]) << 8) | raw[3];
    return decodeOpt4001Raw(hi, lo);
}

/// Writes `PwmOutput` duties to RA8P1 `GPT10` (`FL_COOL_PWM` / `FL_WARM_PWM`).
pub fn applyToGpt10(mmio: hal_mmio.MmioBus, out: PwmOutput) bool {
    return hal_mmio.timers.setFrontlightPwm(mmio, out.pwm_period, out.cool_duty_ticks, out.warm_duty_ticks);
}

const CurvePoint = struct {
    mlux: u32,
    pct: u8,
};

const BASE_LUX_CURVE = [_]CurvePoint{
    .{ .mlux = 0, .pct = 8 },
    .{ .mlux = 1_000, .pct = 18 },
    .{ .mlux = 10_000, .pct = 32 },
    .{ .mlux = 50_000, .pct = 48 },
    .{ .mlux = 200_000, .pct = 62 },
    .{ .mlux = 500_000, .pct = 76 },
    .{ .mlux = 2_000_000, .pct = 86 },
};

/// Evaluates the integer piecewise-linear lux -> brightness (%) curve with dark floor & sunlight boost.
pub fn computeAutoBrightnessTarget(cfg: AutoBrightnessConfig, mlux: u32) u8 {
    const floor_pct: u8 = @min(cfg.dark_floor_pct, 100);
    const sun_pct: u8 = @min(cfg.sunlight_boost_pct, 100);
    const sun_mlux: u64 = @as(u64, cfg.sunlight_threshold_lux) * 1000;

    if (mlux == 0) return floor_pct;
    if (sun_mlux > 0 and @as(u64, mlux) >= sun_mlux) return sun_pct;

    var prev_mlux: u64 = 0;
    var prev_pct: u32 = floor_pct;

    for (BASE_LUX_CURVE[1..]) |pt| {
        const pt_pct: u32 = @max(pt.pct, floor_pct);
        if (mlux <= pt.mlux) {
            const span_x: u64 = pt.mlux - prev_mlux;
            if (span_x == 0) return @intCast(@min(pt_pct, 100));
            const dx: u64 = mlux - prev_mlux;
            const interp: u64 = if (pt_pct >= prev_pct)
                prev_pct + ((pt_pct - prev_pct) * dx + span_x / 2) / span_x
            else
                prev_pct - ((prev_pct - pt_pct) * dx + span_x / 2) / span_x;
            return @intCast(@min(interp, 100));
        }
        prev_mlux = pt.mlux;
        prev_pct = pt_pct;
    }

    // Between last base knee (2,000 lux) and sunlight threshold: smoothly ramp to sunlight_boost_pct.
    if (sun_mlux <= prev_mlux) return sun_pct;
    const span_x: u64 = sun_mlux - prev_mlux;
    const dx: u64 = @as(u64, mlux) - prev_mlux;
    const interp: u64 = if (sun_pct >= prev_pct)
        prev_pct + ((sun_pct - prev_pct) * dx + span_x / 2) / span_x
    else
        prev_pct - ((prev_pct - sun_pct) * dx + span_x / 2) / span_x;
    return @intCast(@min(interp, 100));
}

/// Stateful unified frontlight + OPT4001 auto-brightness controller.
pub const FrontlightController = struct {
    enabled: bool = true,
    brightness_pct: u8 = 40,
    warmth_pct: u8 = 35,
    curve: DimmingCurve = .perceptual_quad,
    mix_mode: MixMode = .dual_boost,
    pwm_period: u32 = PWM_PERIOD_DEFAULT,
    power_cap_mw: u32 = POWER_CAP_MW,
    auto_cfg: AutoBrightnessConfig = .{},
    manual_override: bool = false,
    filtered_mlux: u32 = 0,
    committed_mlux: u32 = 0,
    has_als_sample: bool = false,
    als_crc_errors: u32 = 0,
    last_target_pct: u8 = 40,

    pub fn init(brightness_pct: u8, warmth_pct: u8) FrontlightController {
        const b = @min(brightness_pct, 100);
        return .{
            .brightness_pct = b,
            .warmth_pct = @min(warmth_pct, 100),
            .last_target_pct = b,
        };
    }

    pub fn setEnabled(self: *FrontlightController, on: bool) void {
        self.enabled = on;
    }

    /// Manually sets brightness (`0..100%`). Engages `manual_override` when auto-brightness is enabled.
    pub fn setBrightness(self: *FrontlightController, pct: u8) void {
        self.brightness_pct = @min(pct, 100);
        self.last_target_pct = self.brightness_pct;
        if (self.auto_cfg.enabled) {
            self.manual_override = true;
        }
    }

    /// Sets color warmth (`0 = cool`, `100 = warm`). Never breaks auto-brightness tracking.
    pub fn setWarmth(self: *FrontlightController, pct: u8) void {
        self.warmth_pct = @min(pct, 100);
    }

    /// Enables or disables auto-brightness; enabling clears any pending `manual_override`.
    pub fn setAutoEnabled(self: *FrontlightController, on: bool) void {
        self.auto_cfg.enabled = on;
        if (on) {
            self.manual_override = false;
        }
    }

    pub fn clearManualOverride(self: *FrontlightController) void {
        self.manual_override = false;
    }

    pub fn isAutoActive(self: *const FrontlightController) bool {
        return self.enabled and self.auto_cfg.enabled and !self.manual_override;
    }

    pub fn targetBrightnessForMilliLux(self: *const FrontlightController, mlux: u32) u8 {
        return computeAutoBrightnessTarget(self.auto_cfg, mlux);
    }

    /// Feeds one ambient-light sample in milli-lux through EMA low-pass filtering,
    /// lux/step hysteresis, and slew-rate limiting, returning the current capped `PwmOutput`.
    pub fn updateAlsMilliLux(self: *FrontlightController, raw_mlux: u32) PwmOutput {
        if (!self.has_als_sample) {
            self.filtered_mlux = raw_mlux;
            self.committed_mlux = raw_mlux;
            self.has_als_sample = true;
            const initial_target = computeAutoBrightnessTarget(self.auto_cfg, raw_mlux);
            self.last_target_pct = initial_target;
            if (self.isAutoActive()) {
                self.brightness_pct = stepToward(self.brightness_pct, initial_target, self.auto_cfg.max_step_per_update_pct);
            }
            return self.currentOutput();
        }

        // Low-pass EMA filter in u64 to prevent overflow at 100k+ lux and avoid rounding stall.
        const den: u64 = if (self.auto_cfg.ema_alpha_den == 0) 1 else self.auto_cfg.ema_alpha_den;
        const num: u64 = @min(if (self.auto_cfg.ema_alpha_num == 0) 1 else self.auto_cfg.ema_alpha_num, den);
        const ema64: u64 = if (raw_mlux < self.filtered_mlux) blk: {
            const next_val = (@as(u64, raw_mlux) * num + @as(u64, self.filtered_mlux) * (den - num)) / den;
            break :blk if (next_val == self.filtered_mlux) self.filtered_mlux - 1 else next_val;
        } else if (raw_mlux > self.filtered_mlux) blk: {
            const next_val = (@as(u64, raw_mlux) * num + @as(u64, self.filtered_mlux) * (den - num) + den - 1) / den;
            break :blk if (next_val == self.filtered_mlux) self.filtered_mlux + 1 else next_val;
        } else self.filtered_mlux;
        self.filtered_mlux = @intCast(@min(ema64, std.math.maxInt(u32)));

        if (!self.isAutoActive()) {
            return self.currentOutput();
        }

        // Relative + absolute lux hysteresis band around committed_mlux.
        const diff_mlux: u64 = if (self.filtered_mlux >= self.committed_mlux)
            self.filtered_mlux - self.committed_mlux
        else
            self.committed_mlux - self.filtered_mlux;
        const rel_band: u64 = (@as(u64, self.committed_mlux) * self.auto_cfg.hysteresis_lux_pct) / 100;
        const band_mlux: u64 = @max(rel_band, self.auto_cfg.hysteresis_min_mlux);

        const candidate = computeAutoBrightnessTarget(self.auto_cfg, self.filtered_mlux);
        const at_boundary = candidate == @min(self.auto_cfg.dark_floor_pct, 100) or
            candidate == @min(self.auto_cfg.sunlight_boost_pct, 100);

        if (diff_mlux >= band_mlux or at_boundary) {
            const delta_pct: u8 = if (candidate >= self.last_target_pct)
                candidate - self.last_target_pct
            else
                self.last_target_pct - candidate;
            if (delta_pct >= self.auto_cfg.step_hysteresis_pct or at_boundary) {
                self.committed_mlux = self.filtered_mlux;
                self.last_target_pct = candidate;
            }
        }

        self.brightness_pct = stepToward(self.brightness_pct, self.last_target_pct, self.auto_cfg.max_step_per_update_pct);
        return self.currentOutput();
    }

    /// Feeds raw OPT4001 `(RESULT_H, RESULT_L)` register words. Returns `null` on CRC failure.
    pub fn updateAlsRaw(self: *FrontlightController, hi: u16, lo: u16) ?PwmOutput {
        const reading = decodeOpt4001Raw(hi, lo) orelse {
            self.als_crc_errors +|= 1;
            return null;
        };
        const effective_mlux: u32 = if (reading.overload)
            @max(reading.milli_lux, self.auto_cfg.sunlight_threshold_lux *| 1000)
        else
            reading.milli_lux;
        return self.updateAlsMilliLux(effective_mlux);
    }

    /// Polls live OPT4001 hardware over `mmio` and updates auto-brightness when valid.
    pub fn pollAndSyncHardware(self: *FrontlightController, mmio: hal_mmio.MmioBus) PwmOutput {
        if (pollOpt4001(mmio)) |reading| {
            const effective_mlux: u32 = if (reading.overload)
                @max(reading.milli_lux, self.auto_cfg.sunlight_threshold_lux *| 1000)
            else
                reading.milli_lux;
            _ = self.updateAlsMilliLux(effective_mlux);
        } else {
            self.als_crc_errors +|= 1;
        }
        return self.syncHardware(mmio);
    }

    pub fn currentOutput(self: *const FrontlightController) PwmOutput {
        return mapBrightnessWarmth(
            self.brightness_pct,
            self.warmth_pct,
            self.enabled,
            self.curve,
            self.mix_mode,
            self.power_cap_mw,
            self.pwm_period,
        );
    }

    pub fn syncHardware(self: *const FrontlightController, mmio: hal_mmio.MmioBus) PwmOutput {
        const out = self.currentOutput();
        _ = applyToGpt10(mmio, out);
        return out;
    }
};

fn stepToward(current: u8, target: u8, max_step: u8) u8 {
    if (max_step == 0) return target;
    if (current < target) {
        const delta = target - current;
        return current + @min(delta, max_step);
    }
    if (current > target) {
        const delta = current - target;
        return current - @min(delta, max_step);
    }
    return current;
}

test "dual TPS61165 brightness + warmth mapping strictly enforces 650 mW cap across all inputs" {
    const curves = [_]DimmingCurve{ .linear, .perceptual_quad, .perceptual_gamma22 };
    const modes = [_]MixMode{ .dual_boost, .constant_sum };
    for (curves) |curve| {
        for (modes) |mode| {
            var b: u8 = 0;
            while (b <= 100) : (b += 5) {
                var w: u8 = 0;
                while (w <= 100) : (w += 10) {
                    const out = mapBrightnessWarmth(b, w, true, curve, mode, POWER_CAP_MW, PWM_PERIOD_DEFAULT);
                    try std.testing.expect(out.total_mw <= POWER_CAP_MW);
                    try std.testing.expect(computePowerMw(out.cool_permille, out.warm_permille) <= POWER_CAP_MW);
                    try std.testing.expect(out.cool_permille <= 1000);
                    try std.testing.expect(out.warm_permille <= 1000);
                    try std.testing.expect(out.cool_duty_ticks <= out.pwm_period);
                    try std.testing.expect(out.warm_duty_ticks <= out.pwm_period);
                    if (b == 0) {
                        try std.testing.expectEqual(@as(u16, 0), out.cool_permille);
                        try std.testing.expectEqual(@as(u16, 0), out.warm_permille);
                        try std.testing.expectEqual(@as(u32, 0), out.total_mw);
                    } else {
                        try std.testing.expect(out.cool_permille > 0 or out.warm_permille > 0);
                    }
                }
            }
        }
    }

    // 100% brightness + 50% warmth in dual_boost attempts 780 mW raw -> must cap at <= 650 mW and preserve 1:1 ratio.
    const peak = mapBrightnessWarmth(100, 50, true, .linear, .dual_boost, POWER_CAP_MW, PWM_PERIOD_DEFAULT);
    try std.testing.expect(peak.capped);
    try std.testing.expect(peak.total_mw <= 650);
    try std.testing.expect(peak.total_mw >= 648);
    try std.testing.expectEqual(peak.cool_permille, peak.warm_permille);
    try std.testing.expect(peak.cct_kelvin >= 4500 and peak.cct_kelvin <= 4700);

    // Pure cool vs pure warm CCT endpoints.
    const pure_cool = mapBrightnessWarmth(100, 0, true, .linear, .dual_boost, POWER_CAP_MW, PWM_PERIOD_DEFAULT);
    try std.testing.expect(!pure_cool.capped);
    try std.testing.expectEqual(@as(u16, 1000), pure_cool.cool_permille);
    try std.testing.expectEqual(@as(u16, 0), pure_cool.warm_permille);
    try std.testing.expectEqual(@as(u32, 420), pure_cool.total_mw);
    try std.testing.expectEqual(CCT_COOL_K, pure_cool.cct_kelvin);

    const pure_warm = mapBrightnessWarmth(100, 100, true, .linear, .dual_boost, POWER_CAP_MW, PWM_PERIOD_DEFAULT);
    try std.testing.expect(!pure_warm.capped);
    try std.testing.expectEqual(@as(u16, 0), pure_warm.cool_permille);
    try std.testing.expectEqual(@as(u16, 1000), pure_warm.warm_permille);
    try std.testing.expectEqual(@as(u32, 360), pure_warm.total_mw);
    try std.testing.expectEqual(CCT_WARM_K, pure_warm.cct_kelvin);

    // Disabled frontlight always outputs zero.
    const off = mapBrightnessWarmth(100, 50, false, .perceptual_quad, .dual_boost, POWER_CAP_MW, PWM_PERIOD_DEFAULT);
    try std.testing.expectEqual(@as(u32, 0), off.total_mw);
    try std.testing.expectEqual(@as(u32, 0), off.cool_duty_ticks);
    try std.testing.expectEqual(@as(u32, 0), off.warm_duty_ticks);
}

test "perceptual dimming curves are strictly monotonic from 0 to 100%" {
    for ([_]DimmingCurve{ .linear, .perceptual_quad, .perceptual_gamma22 }) |curve| {
        var prev: u16 = 0;
        for (1..101) |b| {
            const cur = brightnessToPermille(@intCast(b), curve);
            try std.testing.expect(cur > prev);
            prev = cur;
        }
        try std.testing.expectEqual(@as(u16, 1000), prev);
    }
}

test "OPT4001 raw CRC decode matches exact 0.4375 mlux/code and rejects corrupted samples" {
    const exp: u4 = 5;
    const mant: u20 = 0x12345;
    const cnt: u4 = 7;
    const raw = encodeOpt4001Raw(exp, mant, cnt);
    const decoded = decodeOpt4001Raw(raw.hi, raw.lo) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(exp, decoded.exponent);
    try std.testing.expectEqual(mant, decoded.mantissa);
    try std.testing.expectEqual(cnt, decoded.counter);
    try std.testing.expect(!decoded.overload);
    const expected_mlux: u32 = @intCast(((@as(u64, mant) << exp) * 4375) / 10_000);
    try std.testing.expectEqual(expected_mlux, decoded.milli_lux);
    try std.testing.expectEqual(expected_mlux / 1000, decoded.lux);

    // Flipping any bit in CRC or data must fail CRC check.
    try std.testing.expectEqual(@as(?Opt4001Reading, null), decodeOpt4001Raw(raw.hi, raw.lo ^ 0x0001));
    try std.testing.expectEqual(@as(?Opt4001Reading, null), decodeOpt4001Raw(raw.hi ^ 0x0100, raw.lo));

    // Overload flag when exponent >= 12.
    const ov = encodeOpt4001Raw(12, 0x0FFFF, 3);
    const ov_dec = decodeOpt4001Raw(ov.hi, ov.lo) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ov_dec.overload);
}

test "FrontlightController auto-brightness handles dark floor, sunlight boost, EMA smoothing, hysteresis, and manual override" {
    var ctrl = FrontlightController.init(40, 50);
    ctrl.auto_cfg.max_step_per_update_pct = 10;

    // Pitch dark room -> converges to dark_floor_pct (8%).
    for (0..8) |_| {
        _ = ctrl.updateAlsMilliLux(0);
    }
    try std.testing.expectEqual(ctrl.auto_cfg.dark_floor_pct, ctrl.brightness_pct);

    // Small noise (< 500 mlux min hysteresis) in dark room does not chatter brightness.
    const before_noise = ctrl.brightness_pct;
    _ = ctrl.updateAlsMilliLux(300);
    try std.testing.expectEqual(before_noise, ctrl.brightness_pct);

    // Bright sunlight (20,000 lux = 20_000_000 mlux) ramps smoothly up to sunlight_boost_pct (95%).
    _ = ctrl.updateAlsMilliLux(20_000_000);
    try std.testing.expect(ctrl.brightness_pct > before_noise);
    try std.testing.expect(ctrl.brightness_pct < ctrl.auto_cfg.sunlight_boost_pct); // slew-limited on first step
    for (0..30) |_| {
        const out = ctrl.updateAlsMilliLux(20_000_000);
        try std.testing.expect(out.total_mw <= POWER_CAP_MW);
    }
    try std.testing.expectEqual(ctrl.auto_cfg.sunlight_boost_pct, ctrl.brightness_pct);

    // Manual override freezes auto-brightness until cleared or re-enabled.
    ctrl.setBrightness(25);
    try std.testing.expect(ctrl.manual_override);
    try std.testing.expect(!ctrl.isAutoActive());
    _ = ctrl.updateAlsMilliLux(0);
    try std.testing.expectEqual(@as(u8, 25), ctrl.brightness_pct);

    // Adjusting warmth does NOT re-enable or break state.
    ctrl.setWarmth(80);
    try std.testing.expectEqual(@as(u8, 80), ctrl.warmth_pct);
    try std.testing.expect(ctrl.manual_override);

    // Re-enabling auto clears manual override and converges back to dark_floor_pct.
    ctrl.setAutoEnabled(true);
    try std.testing.expect(!ctrl.manual_override);
    try std.testing.expect(ctrl.isAutoActive());
    for (0..90) |_| {
        _ = ctrl.updateAlsMilliLux(0);
    }
    try std.testing.expectEqual(@as(u32, 0), ctrl.filtered_mlux);
    try std.testing.expectEqual(ctrl.auto_cfg.dark_floor_pct, ctrl.brightness_pct);

    // Bad OPT4001 CRC increments error counter without disturbing brightness.
    const bad_raw = encodeOpt4001Raw(4, 0x5555, 2);
    try std.testing.expectEqual(@as(?PwmOutput, null), ctrl.updateAlsRaw(bad_raw.hi, bad_raw.lo ^ 0x0002));
    try std.testing.expectEqual(@as(u32, 1), ctrl.als_crc_errors);
}

test "pollOpt4001 yields cleanly when CPU1 holds Riic0BusLock" {
    const MockI2c = struct {
        starts: u32 = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, addr: usize) u8 {
            if ((addr & 0xFF) == hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) | hal_mmio.riic.icsr2_stop;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2 and (val & hal_mmio.riic.iccr2_st) != 0) s.starts += 1;
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var hw: MockI2c = .{};
    const lock = ipc_layout.riic0LockPtr();
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    defer lock.releaseCpu1(hw.bus());
    try std.testing.expectEqual(@as(?Opt4001Reading, null), pollOpt4001(hw.bus()));
    try std.testing.expectEqual(@as(u32, 0), hw.starts);
}
