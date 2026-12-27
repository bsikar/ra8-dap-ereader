//! ADI LTC2954ITS8-1 virtual pushbutton on/off controller (`POWER_BUTTON_N`
//! P303 / IRQ29-DS, `POWER_KILL_N` P207 open-drain).
//!
//! Models INT# glitch debounce (`ONT` floating -> 32 ms), short vs long press
//! injection with timed INT# auto-release after `duration_ms` in `tick()`,
//! 512 ms KILL# boot-blanking hold timer, `C288 = 1 uF` hardware `PDT`
//! forced-shutdown timer (`~6.48 s` on `U232:7`), soft-shutdown handshake,
//! and irreversible emergency `KILL# = LOW` latch until power cycle.
const std = @import("std");

pub const default_debounce_ns: u64 = 32_000_000;
pub const default_long_press_ns: u64 = 1_500_000_000;
/// `C288 = 1 uF` on `U232:7` (`PDT`): `t_PDT = C_PDT / 1.56e-4 + 1 ms ~= 6.48 s`
/// hardware forced shutdown when PB# is held continuously without FW pulling KILL# low.
pub const default_pdt_forced_off_ns: u64 = 6_480_000_000;
pub const default_boot_hold_window_ns: u64 = 512_000_000;

pub const PressKind = enum(u8) {
    none = 0,
    short_press = 1,
    long_press = 2,
};

pub const PowerState = enum(u8) {
    boot_blanking = 0,
    running = 1,
    soft_shutdown_pending = 2,
    powered_off_clean = 3,
    emergency_kill_latched = 4,
    pdt_forced_off = 5,

    pub fn label(self: PowerState) []const u8 {
        return switch (self) {
            .boot_blanking => "boot_blanking",
            .running => "running",
            .soft_shutdown_pending => "soft_shutdown_pending",
            .powered_off_clean => "powered_off_clean",
            .emergency_kill_latched => "emergency_kill_latched",
            .pdt_forced_off => "pdt_forced_off",
        };
    }
};

pub const Telemetry = struct {
    state: PowerState,
    main_pwr_en: bool,
    int_n_pin: bool,
    kill_n_held: bool,
    last_press: PressKind,
    short_press_count: u32,
    long_press_count: u32,
    glitch_rejected_count: u32,
    pdt_forced_off_count: u32,
    pdt_forced_off_triggered: bool,
    emergency_kill_latched: bool,
    boot_hold_expired: bool,
};

pub const Ltc2954 = struct {
    state: PowerState = .boot_blanking,
    boot_start_ns: u64 = 0,
    last_tick_ns: u64 = 0,
    boot_hold_window_ns: u64 = default_boot_hold_window_ns,
    debounce_ns: u64 = default_debounce_ns,
    long_press_ns: u64 = default_long_press_ns,
    pdt_forced_off_ns: u64 = default_pdt_forced_off_ns,

    kill_n_high: bool = false,
    kill_ever_held: bool = false,
    int_n_pin: bool = true,
    int_release_at_ns: ?u64 = null,
    pdt_shutdown_at_ns: ?u64 = null,
    last_press: PressKind = .none,
    short_press_count: u32 = 0,
    long_press_count: u32 = 0,
    glitch_rejected_count: u32 = 0,
    pdt_forced_off_count: u32 = 0,
    pdt_forced_off_triggered: bool = false,
    boot_hold_expired: bool = false,

    pub fn mainPwrEn(self: *const Ltc2954) bool {
        return switch (self.state) {
            .boot_blanking, .running, .soft_shutdown_pending => true,
            .powered_off_clean, .emergency_kill_latched, .pdt_forced_off => false,
        };
    }

    pub fn isEmergencyLatched(self: *const Ltc2954) bool {
        return self.state == .emergency_kill_latched or self.boot_hold_expired;
    }

    /// Emulator knob: inject a pushbutton press of `duration_ms`.
    /// Pulses shorter than `debounce_ns` are rejected as contact bounce.
    /// Asserts active-low `INT#` (`POWER_BUTTON_N`) and schedules automatic
    /// release at `last_tick_ns + duration_ms` in `tick()`. Holds >= `pdt_forced_off_ns`
    /// (`C288 = 1 uF`, ~6.48 s) arm the hardware `PDT` forced-shutdown timer.
    pub fn injectPress(self: *Ltc2954, duration_ms: u32) PressKind {
        const dur_ns: u64 = @as(u64, duration_ms) * 1_000_000;
        if (dur_ns < self.debounce_ns) {
            self.glitch_rejected_count +|= 1;
            return .none;
        }
        if (self.state == .powered_off_clean or
            self.state == .emergency_kill_latched or
            self.state == .pdt_forced_off)
        {
            self.powerCycle(self.last_tick_ns);
            return .short_press;
        }
        self.int_n_pin = false; // assert active-low INT#
        self.int_release_at_ns = self.last_tick_ns +| dur_ns;
        self.pdt_shutdown_at_ns = if (dur_ns >= self.pdt_forced_off_ns)
            self.last_tick_ns +| self.pdt_forced_off_ns
        else
            null;
        if (dur_ns >= self.long_press_ns) {
            self.last_press = .long_press;
            self.long_press_count +|= 1;
            if (self.state == .running or self.state == .boot_blanking) {
                self.state = .soft_shutdown_pending;
            }
            return .long_press;
        }
        self.last_press = .short_press;
        self.short_press_count +|= 1;
        return .short_press;
    }

    pub fn releaseInt(self: *Ltc2954) void {
        self.int_n_pin = true;
        self.int_release_at_ns = null;
        self.pdt_shutdown_at_ns = null;
    }

    /// Update firmware-driven open-drain `POWER_KILL_N` (`P207`).
    pub fn setKillPin(self: *Ltc2954, high: bool) void {
        if (self.state == .emergency_kill_latched or
            self.state == .powered_off_clean or
            self.state == .pdt_forced_off)
        {
            self.kill_n_high = high;
            return;
        }
        self.kill_n_high = high;
        if (high) {
            self.kill_ever_held = true;
            if (self.state == .boot_blanking) {
                self.state = .running;
            }
        } else if (self.kill_ever_held) {
            if (self.state == .soft_shutdown_pending) {
                self.state = .powered_off_clean;
                self.int_n_pin = true;
                self.int_release_at_ns = null;
                self.pdt_shutdown_at_ns = null;
            } else {
                self.state = .emergency_kill_latched;
                self.int_n_pin = true;
                self.int_release_at_ns = null;
                self.pdt_shutdown_at_ns = null;
            }
        }
    }

    /// Advance virtual clock: auto-releases timed `INT#` presses after
    /// `duration_ms`, enforces the `C288=1 uF` ~6.48 s `PDT` forced-shutdown
    /// timer, and enforces the 512 ms KILL# boot-blanking timer.
    pub fn tick(self: *Ltc2954, now_ns: u64) void {
        self.last_tick_ns = now_ns;
        if (self.pdt_shutdown_at_ns) |pdt_ns| {
            if (now_ns >= pdt_ns and self.mainPwrEn()) {
                self.state = .pdt_forced_off;
                self.pdt_forced_off_triggered = true;
                self.pdt_forced_off_count +|= 1;
                self.pdt_shutdown_at_ns = null;
                self.int_n_pin = true;
                self.int_release_at_ns = null;
                return;
            }
        }
        if (self.int_release_at_ns) |release_ns| {
            if (now_ns >= release_ns) {
                self.int_n_pin = true;
                self.int_release_at_ns = null;
                self.pdt_shutdown_at_ns = null;
            }
        }
        if (self.state == .boot_blanking and !self.kill_n_high) {
            if ((now_ns -| self.boot_start_ns) >= self.boot_hold_window_ns) {
                self.boot_hold_expired = true;
                self.state = .emergency_kill_latched;
                self.int_n_pin = true;
                self.int_release_at_ns = null;
                self.pdt_shutdown_at_ns = null;
            }
        }
    }

    /// Full power cycle (clears irreversible emergency KILL# / PDT shutdown state).
    pub fn powerCycle(self: *Ltc2954, now_ns: u64) void {
        self.state = .boot_blanking;
        self.boot_start_ns = now_ns;
        self.last_tick_ns = now_ns;
        self.kill_n_high = false;
        self.kill_ever_held = false;
        self.int_n_pin = true;
        self.int_release_at_ns = null;
        self.pdt_shutdown_at_ns = null;
        self.pdt_forced_off_triggered = false;
        self.boot_hold_expired = false;
    }

    pub fn telemetry(self: *const Ltc2954) Telemetry {
        return .{
            .state = self.state,
            .main_pwr_en = self.mainPwrEn(),
            .int_n_pin = self.int_n_pin,
            .kill_n_held = self.kill_n_high,
            .last_press = self.last_press,
            .short_press_count = self.short_press_count,
            .long_press_count = self.long_press_count,
            .glitch_rejected_count = self.glitch_rejected_count,
            .pdt_forced_off_count = self.pdt_forced_off_count,
            .pdt_forced_off_triggered = self.pdt_forced_off_triggered,
            .emergency_kill_latched = self.isEmergencyLatched(),
            .boot_hold_expired = self.boot_hold_expired,
        };
    }
};

test "LTC2954 debounces INT#, auto-releases INT# after duration_ms, and completes soft-shutdown" {
    var pwr = Ltc2954{};
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    pwr.setKillPin(true);
    try std.testing.expectEqual(PowerState.running, pwr.state);
    pwr.tick(500_000_000);

    // 10 ms glitch rejected
    try std.testing.expectEqual(PressKind.none, pwr.injectPress(10));
    try std.testing.expectEqual(@as(u32, 1), pwr.glitch_rejected_count);

    // 120 ms short press asserts INT# at t=500ms, stays low at 600ms, auto-releases at 620ms
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(120));
    try std.testing.expect(!pwr.int_n_pin);
    pwr.tick(600_000_000);
    try std.testing.expect(!pwr.int_n_pin);
    pwr.tick(620_000_000);
    try std.testing.expect(pwr.int_n_pin);
    try std.testing.expectEqual(@as(?u64, null), pwr.int_release_at_ns);
    try std.testing.expectEqual(PowerState.running, pwr.state);

    // Long press enters soft_shutdown_pending; dropping KILL# shuts down cleanly
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    try std.testing.expectEqual(PowerState.soft_shutdown_pending, pwr.state);
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.powered_off_clean, pwr.state);
    try std.testing.expect(!pwr.mainPwrEn());

    // Power cycle -> running -> unrequested KILL# LOW latches emergency shutdown
    pwr.powerCycle(1_000_000_000);
    pwr.setKillPin(true);
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.emergency_kill_latched, pwr.state);
    try std.testing.expect(pwr.isEmergencyLatched());
}

test "LTC2954 wake press anchors boot-hold timer to last_tick_ns and saturates counters" {
    var pwr = Ltc2954{};
    pwr.setKillPin(true);
    pwr.tick(1_000_000_000);

    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.powered_off_clean, pwr.state);

    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(100));
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    pwr.tick(1_200_000_000);
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    try std.testing.expect(!pwr.boot_hold_expired);

    pwr.tick(1_512_000_000);
    try std.testing.expectEqual(PowerState.emergency_kill_latched, pwr.state);
    try std.testing.expect(pwr.boot_hold_expired);

    pwr.powerCycle(2_000_000_000);
    pwr.setKillPin(true);
    pwr.glitch_rejected_count = std.math.maxInt(u32);
    pwr.short_press_count = std.math.maxInt(u32);
    pwr.long_press_count = std.math.maxInt(u32);
    try std.testing.expectEqual(PressKind.none, pwr.injectPress(5));
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(100));
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.glitch_rejected_count);
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.short_press_count);
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.long_press_count);
}

test "LTC2954 C288=1uF PDT timer forces hardware shutdown after ~6.48s hold even with KILL# high" {
    var pwr = Ltc2954{};
    pwr.setKillPin(true);
    pwr.tick(1_000_000_000);

    // 7.0 s hold arms hardware PDT timer (t_PDT = 6.48 s).
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(7000));
    try std.testing.expectEqual(PowerState.soft_shutdown_pending, pwr.state);
    try std.testing.expect(pwr.mainPwrEn());

    // Just before 6.48 s elapsed: still powered while firmware hasn't dropped KILL#.
    pwr.tick(7_479_999_999);
    try std.testing.expect(pwr.mainPwrEn());
    try std.testing.expect(!pwr.pdt_forced_off_triggered);

    // At 6.48 s elapsed: hardware PDT forces MAIN_PWR_EN low unconditionally.
    pwr.tick(7_480_000_000);
    try std.testing.expectEqual(PowerState.pdt_forced_off, pwr.state);
    try std.testing.expect(!pwr.mainPwrEn());
    try std.testing.expect(pwr.pdt_forced_off_triggered);
    try std.testing.expectEqual(@as(u32, 1), pwr.pdt_forced_off_count);

    // Subsequent pushbutton press wakes cleanly into boot_blanking.
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(100));
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    try std.testing.expect(pwr.mainPwrEn());
    try std.testing.expect(!pwr.pdt_forced_off_triggered);
}
