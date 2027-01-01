//! Dual TI TPS61165DBVR virtual frontlight boost LED driver model
//! (`FL_COOL_PWM` P810 GTIOC10A 7-LED string, `FL_WARM_PWM` P811 GTIOC10B
//! 6-LED string, powered from 2S `VSYS`).
//!
//! Models per-string boost output voltage/current (`R326`/`R327` = 10 Ohm ->
//! 20 mA max per string), combined LED power cap enforcement (`<= 650 mW`),
//! zero-flicker PWM frequency window (`6.5..100 kHz` per TI SLVS790E Sec.
//! 9.2.1.2.2 EasyScale floor), live `GPT10` PWM register synchronization
//! (`syncFromPwm`), and correlated color temperature estimation (2700..6500 K).
const std = @import("std");

pub const cool_vf_mv: u32 = 21_000; // 7 white LEDs in series (~3.0 V each)
pub const warm_vf_mv: u32 = 18_000; // 6 warm LEDs in series (~3.0 V each)
pub const max_string_current_ma: u32 = 20; // R326/R327 = 10 Ohm (200 mV / 10 Ohm)
pub const default_power_cap_mw: u32 = 650;
pub const min_pwm_freq_hz: u32 = 6_500; // TI SLVS790E Sec. 9.2.1.2.2 EasyScale floor
pub const max_pwm_freq_hz: u32 = 100_000;
pub const default_gpt_pclk_hz: u32 = 240_000_000;

pub const Telemetry = struct {
    cool_permille: u16,
    warm_permille: u16,
    pwm_freq_hz: u32,
    pwm_running: bool,
    cool_ma: u16,
    warm_ma: u16,
    total_power_mw: u32,
    cct_kelvin: u16,
    flicker_freq_fault: bool,
    power_cap_fault: bool,
};

pub const Tps61165Dual = struct {
    cool_permille: u16 = 0,
    warm_permille: u16 = 0,
    pwm_freq_hz: u32 = 25_000,
    pwm_running: bool = false,
    power_cap_mw: u32 = default_power_cap_mw,
    flicker_freq_fault: bool = false,
    power_cap_fault: bool = false,

    pub fn setPwm(self: *Tps61165Dual, cool_permille: u16, warm_permille: u16, freq_hz: u32) void {
        self.cool_permille = @min(cool_permille, 1000);
        self.warm_permille = @min(warm_permille, 1000);
        self.pwm_freq_hz = freq_hz;
        self.pwm_running = self.enabled();
        self.evaluateFaults();
    }

    /// Synchronize dual boost channels directly from live RA8P1 `GPT10` PWM
    /// hardware state (`host.readPwm(10)` in `parts/board.zig` `tick()`).
    pub fn syncFromPwm(
        self: *Tps61165Dual,
        running: bool,
        period: u32,
        cool_permille: u16,
        warm_permille: u16,
        pclk_hz: u32,
    ) void {
        self.pwm_running = running and period > 0;
        if (!running or period == 0) {
            self.cool_permille = 0;
            self.warm_permille = 0;
            self.pwm_freq_hz = if (period > 0) pclk_hz / period else 0;
            self.evaluateFaults();
            return;
        }
        const freq_hz: u32 = pclk_hz / period;
        self.cool_permille = @min(cool_permille, 1000);
        self.warm_permille = @min(warm_permille, 1000);
        self.pwm_freq_hz = freq_hz;
        self.evaluateFaults();
    }

    pub fn enabled(self: *const Tps61165Dual) bool {
        return self.cool_permille > 0 or self.warm_permille > 0;
    }

    pub fn coolCurrentMa(self: *const Tps61165Dual) u16 {
        return @intCast((@as(u32, self.cool_permille) * max_string_current_ma) / 1000);
    }

    pub fn warmCurrentMa(self: *const Tps61165Dual) u16 {
        return @intCast((@as(u32, self.warm_permille) * max_string_current_ma) / 1000);
    }

    pub fn totalPowerMw(self: *const Tps61165Dual) u32 {
        const cool_mw = (cool_vf_mv * @as(u32, self.cool_permille) * max_string_current_ma) / 1_000_000;
        const warm_mw = (warm_vf_mv * @as(u32, self.warm_permille) * max_string_current_ma) / 1_000_000;
        return cool_mw + warm_mw;
    }

    pub fn cctKelvin(self: *const Tps61165Dual) u16 {
        const sum: u32 = @as(u32, self.cool_permille) + @as(u32, self.warm_permille);
        if (sum == 0) return 0;
        return @intCast(2700 + (@as(u32, self.cool_permille) * 3800) / sum);
    }

    pub fn clearFaults(self: *Tps61165Dual) void {
        self.flicker_freq_fault = false;
        self.power_cap_fault = false;
    }

    fn evaluateFaults(self: *Tps61165Dual) void {
        if (self.enabled() and (self.pwm_freq_hz < min_pwm_freq_hz or self.pwm_freq_hz > max_pwm_freq_hz)) {
            self.flicker_freq_fault = true;
        }
        if (self.totalPowerMw() > self.power_cap_mw) {
            self.power_cap_fault = true;
        }
    }

    pub fn telemetry(self: *const Tps61165Dual) Telemetry {
        return .{
            .cool_permille = self.cool_permille,
            .warm_permille = self.warm_permille,
            .pwm_freq_hz = self.pwm_freq_hz,
            .pwm_running = self.pwm_running,
            .cool_ma = self.coolCurrentMa(),
            .warm_ma = self.warmCurrentMa(),
            .total_power_mw = self.totalPowerMw(),
            .cct_kelvin = self.cctKelvin(),
            .flicker_freq_fault = self.flicker_freq_fault,
            .power_cap_fault = self.power_cap_fault,
        };
    }
};

test "TPS61165Dual computes string power/CCT and flags flicker frequency and power-cap violations" {
    var fl = Tps61165Dual{};
    fl.setPwm(500, 500, 25_000);
    try std.testing.expect(!fl.flicker_freq_fault);
    try std.testing.expect(!fl.power_cap_fault);
    try std.testing.expectEqual(@as(u16, 4600), fl.cctKelvin());

    // Driving both strings at 100% exceeds 650 mW combined power cap (420 + 360 = 780 mW)
    fl.setPwm(1000, 1000, 25_000);
    try std.testing.expect(fl.power_cap_fault);
    try std.testing.expectEqual(@as(u16, 20), fl.coolCurrentMa());
    try std.testing.expectEqual(@as(u16, 20), fl.warmCurrentMa());
    try std.testing.expectEqual(@as(u32, 780), fl.totalPowerMw());
    try std.testing.expect(fl.totalPowerMw() > default_power_cap_mw);

    // Sub-6.5kHz PWM triggers EasyScale/flicker fault; 6.5kHz is accepted cleanly.
    fl.clearFaults();
    fl.setPwm(300, 300, 6_000);
    try std.testing.expect(fl.flicker_freq_fault);
    fl.clearFaults();
    fl.setPwm(300, 300, 6_500);
    try std.testing.expect(!fl.flicker_freq_fault);
}

test "TPS61165Dual syncFromPwm derives live GPT10 frequency, duty clamping, stop behavior, and faults" {
    var fl = Tps61165Dual{};

    // GPT10 @ 240 MHz PCLKD, period = 9600 -> 25 kHz, 600 permille cool / 400 warm.
    fl.syncFromPwm(true, 9_600, 600, 400, default_gpt_pclk_hz);
    try std.testing.expect(fl.pwm_running);
    try std.testing.expectEqual(@as(u32, 25_000), fl.pwm_freq_hz);
    try std.testing.expectEqual(@as(u16, 600), fl.cool_permille);
    try std.testing.expectEqual(@as(u16, 400), fl.warm_permille);
    try std.testing.expect(!fl.flicker_freq_fault);
    try std.testing.expect(!fl.power_cap_fault);

    // Stopping GPT10 turns both LED strings off cleanly without tripping flicker fault.
    fl.syncFromPwm(false, 0, 800, 800, default_gpt_pclk_hz);
    try std.testing.expect(!fl.pwm_running);
    try std.testing.expect(!fl.enabled());
    try std.testing.expectEqual(@as(u16, 0), fl.cool_permille);
    try std.testing.expectEqual(@as(u16, 0), fl.warm_permille);
    try std.testing.expectEqual(@as(u32, 0), fl.pwm_freq_hz);
    try std.testing.expect(!fl.flicker_freq_fault);

    // Out-of-window GPT10 period (240 MHz / 240_000 = 1 kHz < 6.5 kHz) flags flicker fault.
    fl.syncFromPwm(true, 240_000, 250, 0, default_gpt_pclk_hz);
    try std.testing.expectEqual(@as(u32, 1_000), fl.pwm_freq_hz);
    try std.testing.expect(fl.flicker_freq_fault);

    // Over-1000 permille inputs clamp cleanly and still evaluate power cap.
    fl.clearFaults();
    fl.syncFromPwm(true, 9_600, 1500, 1500, default_gpt_pclk_hz);
    try std.testing.expectEqual(@as(u16, 1000), fl.cool_permille);
    try std.testing.expectEqual(@as(u16, 1000), fl.warm_permille);
    try std.testing.expect(fl.power_cap_fault);
}
