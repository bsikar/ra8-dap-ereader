//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware audio safety & thermal controllers:
//! - `AudioFaultRecovery`: U453/U454 2.50 A OC-latch discharge (`AUDIO_DESK_EN = 0`
//!   >= 25 ms via D416/C457) vs persistent U441/U442 DC-offset classification and
//!   `AUDIO_AUX_PG` short fault latching.
//! - `WetJackMonitor`: RA8P1 `ADC_B` (`0x4033_8000`) `AN003`/`AN007` moisture
//!   sampling (`500..2800 mV` wet window) inhibiting `K400/K401` and `AUDIO_DESK_EN`.
//! - `Bq25798ThermalThrottle`: Dynamic `ICHG` (`REG03..04`) thermal capping during
//!   Desktop-HV / `.warm_throttle` / `>= 50 C` and Quiet Mic / Call Mode.

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");

pub const FaultClass = enum(u8) {
    none = 0,
    recoverable_desktop_oc = 1,
    hard_dc_offset = 2,
    aux_pg_short = 3,
    wet_jack = 4,

    pub fn bannerText(self: FaultClass) []const u8 {
        return switch (self) {
            .none => "",
            .recoverable_desktop_oc => "Amp overcurrent tripped - switched to Portable. Tap Re-arm.",
            .hard_dc_offset => "DC offset fault detected - audio locked for safety.",
            .aux_pg_short => "Audio +/-5V rail fault - output locked for safety.",
            .wet_jack => "Moisture detected in headphone jack - audio muted.",
        };
    }

    pub fn isFatalLockout(self: FaultClass) bool {
        return self == .hard_dc_offset or self == .aux_pg_short;
    }
};

pub const RecoveryPhase = enum(u8) {
    idle = 0,
    discharging_oc_latch = 1,
    awaiting_user_rearm = 2,
    hard_locked_out = 3,
};

pub const AudioFaultRecovery = struct {
    pub const oc_discharge_hold_ms: u32 = 25;

    phase: RecoveryPhase = .idle,
    fault_class: FaultClass = .none,
    aux_pg_fault: bool = false,
    discharge_start_ms: u64 = 0,
    oc_trip_count: u32 = 0,
    dc_trip_count: u32 = 0,
    rearm_count: u32 = 0,

    pub fn init() AudioFaultRecovery {
        return .{};
    }

    pub fn recordAuxPgFault(self: *AudioFaultRecovery, mmio: hal_mmio.MmioBus) void {
        self.aux_pg_fault = true;
        self.fault_class = .aux_pg_short;
        self.phase = .hard_locked_out;
        gpio.writePinAtomic(mmio, gpio.audio.mute_relay_n, false);
        gpio.writePinAtomic(mmio, gpio.audio.desk_en, false);
        gpio.writePinAtomic(mmio, gpio.audio.aux_en, false);
        mmio.barrier();
    }

    /// Poll `AUDIO_FAULT_N` (`P008` / `IRQ12`) and step the OC-latch discharge FSM.
    pub fn poll(self: *AudioFaultRecovery, mmio: hal_mmio.MmioBus, now_ms: u64) bool {
        const fault_n_high = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.fault_n).readHigh();
        return self.step(mmio, !fault_n_high, now_ms);
    }

    pub fn step(self: *AudioFaultRecovery, mmio: hal_mmio.MmioBus, fault_asserted_low: bool, now_ms: u64) bool {
        if (self.aux_pg_fault) {
            self.phase = .hard_locked_out;
            self.fault_class = .aux_pg_short;
            return false;
        }
        switch (self.phase) {
            .idle => {
                if (!fault_asserted_low) return false;
                // Falling edge on AUDIO_FAULT_N: mute K400/K401 and drop AUDIO_DESK_EN = 0
                // for >= 25 ms so C457 discharges through D416 and clears U454B OC-latch.
                gpio.writePinAtomic(mmio, gpio.audio.mute_relay_n, false);
                gpio.writePinAtomic(mmio, gpio.audio.desk_en, false);
                mmio.barrier();
                self.discharge_start_ms = now_ms;
                self.phase = .discharging_oc_latch;
                return true;
            },
            .discharging_oc_latch => {
                if (now_ms -| self.discharge_start_ms < oc_discharge_hold_ms) return false;
                if (!fault_asserted_low) {
                    self.oc_trip_count +|= 1;
                    self.fault_class = .recoverable_desktop_oc;
                    self.phase = .awaiting_user_rearm;
                } else {
                    gpio.writePinAtomic(mmio, gpio.audio.mute_relay_n, false);
                    gpio.writePinAtomic(mmio, gpio.audio.desk_en, false);
                    gpio.writePinAtomic(mmio, gpio.audio.aux_en, false);
                    mmio.barrier();
                    self.dc_trip_count +|= 1;
                    self.fault_class = .hard_dc_offset;
                    self.phase = .hard_locked_out;
                }
                return true;
            },
            .awaiting_user_rearm => {
                if (fault_asserted_low) {
                    gpio.writePinAtomic(mmio, gpio.audio.mute_relay_n, false);
                    gpio.writePinAtomic(mmio, gpio.audio.aux_en, false);
                    mmio.barrier();
                    self.dc_trip_count +|= 1;
                    self.fault_class = .hard_dc_offset;
                    self.phase = .hard_locked_out;
                    return true;
                }
                return false;
            },
            .hard_locked_out => return false,
        }
    }

    pub fn allowDesktopHv(self: *const AudioFaultRecovery) bool {
        return self.phase == .idle and self.fault_class == .none and !self.aux_pg_fault;
    }

    pub fn allowPortableOutput(self: *const AudioFaultRecovery) bool {
        return self.phase != .hard_locked_out and self.phase != .discharging_oc_latch and !self.aux_pg_fault;
    }

    pub fn userRearm(self: *AudioFaultRecovery) bool {
        if (self.phase != .awaiting_user_rearm or self.fault_class != .recoverable_desktop_oc) return false;
        self.phase = .idle;
        self.fault_class = .none;
        self.rearm_count +|= 1;
        return true;
    }
};

/// RA8P1 `ADC_B` (`0x4033_8000`) wet-jack moisture guard sampling `AN003`
/// (`JACK35_MOIST_ADC` P003) and `AN007` (`JACK44_MOIST_ADC` P007).
/// Per hardware spec, `500..2800 mV` indicates conductive moisture across the
/// TRRS/Pentaconn sense divider.
pub const WetJackMonitor = struct {
    pub const adc_b_base: usize = 0x4033_8000;
    pub const off_adclksr: usize = 0x0004;
    pub const off_adsger: usize = 0x0048;
    pub const off_adchcr0: usize = 0x0600;
    pub const off_addopcrc0: usize = 0x060C;
    pub const adchcr_stride: usize = 0x10;
    pub const off_adstr0: usize = 0x0C20;
    pub const off_adsr: usize = 0x0C80;
    pub const off_adscanendsr: usize = 0x0D50;
    pub const off_adscanendscr: usize = 0x0D54;
    pub const off_addr0: usize = 0x2000;
    pub const addr_stride: usize = 0x04;
    pub const ch_jack35: u8 = 3; // AN003 (P003)
    pub const ch_jack44: u8 = 7; // AN007 (P007)
    pub const sgsel_group0: u32 = 1; // ADCHCR.SGSEL is 1-based (1 = scan group 0)
    pub const group0_bit: u32 = 1 << 0;
    pub const adclksr_clksr: u32 = 1 << 0;
    pub const adsr_adact0: u32 = 1 << 0;
    pub const addopcrc_fmt_mask: u32 = 0x0003_0000 | 0x0010_0000;
    /// 12-bit conversion precision (`ADPRC = 2`) and unsigned output (`SIGNSEL = 1`).
    pub const addopcrc_12bit_unsigned: u32 = (2 << 16) | (1 << 20);
    pub const busy_wait_limit: u32 = 100_000;
    pub const vref_mv: u32 = 3300;
    pub const wet_min_mv: u16 = 500;
    pub const wet_max_mv: u16 = 2800;
    pub const debounce_samples: u8 = 2;

    jack35_mv: u16 = 0,
    jack44_mv: u16 = 0,
    jack35_wet: bool = false,
    jack44_wet: bool = false,
    wet35_streak: u8 = 0,
    wet44_streak: u8 = 0,
    dry35_streak: u8 = 0,
    dry44_streak: u8 = 0,
    inhibit_active: bool = false,

    pub fn init() WetJackMonitor {
        return .{};
    }

    pub fn raw12ToMv(raw12: u16) u16 {
        const clamped: u32 = @min(raw12, 4095);
        return @intCast((clamped * vref_mv) / 4095);
    }

    pub fn isMvWet(mv: u16) bool {
        return mv >= wet_min_mv and mv <= wet_max_mv;
    }

    pub fn evaluateMv(self: *WetJackMonitor, mv35: u16, mv44: u16) bool {
        self.jack35_mv = mv35;
        self.jack44_mv = mv44;
        if (isMvWet(mv35)) {
            self.wet35_streak +|= 1;
            self.dry35_streak = 0;
            if (self.wet35_streak >= debounce_samples) self.jack35_wet = true;
        } else {
            self.dry35_streak +|= 1;
            self.wet35_streak = 0;
            if (self.dry35_streak >= debounce_samples) self.jack35_wet = false;
        }
        if (isMvWet(mv44)) {
            self.wet44_streak +|= 1;
            self.dry44_streak = 0;
            if (self.wet44_streak >= debounce_samples) self.jack44_wet = true;
        } else {
            self.dry44_streak +|= 1;
            self.wet44_streak = 0;
            if (self.dry44_streak >= debounce_samples) self.jack44_wet = false;
        }
        self.inhibit_active = self.jack35_wet or self.jack44_wet;
        return self.inhibit_active;
    }

    pub fn adchcrAddr(ch: u8) usize {
        return adc_b_base + off_adchcr0 + @as(usize, ch) * adchcr_stride;
    }

    pub fn addopcrcAddr(ch: u8) usize {
        return adc_b_base + off_addopcrc0 + @as(usize, ch) * adchcr_stride;
    }

    pub fn resultAddr(ch: u8) usize {
        return adc_b_base + off_addr0 + @as(usize, ch) * addr_stride;
    }

    pub fn pollAndGuard(self: *WetJackMonitor, mmio: hal_mmio.MmioBus) bool {
        mmio.write32(adc_b_base + off_adsger, mmio.read32(adc_b_base + off_adsger) | group0_bit);
        mmio.write32(adchcrAddr(ch_jack35), (@as(u32, ch_jack35) << 8) | sgsel_group0);
        mmio.write32(adchcrAddr(ch_jack44), (@as(u32, ch_jack44) << 8) | sgsel_group0);
        mmio.write32(
            addopcrcAddr(ch_jack35),
            (mmio.read32(addopcrcAddr(ch_jack35)) & ~addopcrc_fmt_mask) | addopcrc_12bit_unsigned,
        );
        mmio.write32(
            addopcrcAddr(ch_jack44),
            (mmio.read32(addopcrcAddr(ch_jack44)) & ~addopcrc_fmt_mask) | addopcrc_12bit_unsigned,
        );
        mmio.write32(adc_b_base + off_adscanendscr, group0_bit);
        mmio.write32(adc_b_base + off_adstr0, group0_bit);
        mmio.barrier();

        if ((mmio.read32(adc_b_base + off_adclksr) & adclksr_clksr) != 0) {
            var wait_end: u32 = 0;
            while (wait_end < busy_wait_limit) : (wait_end += 1) {
                if ((mmio.read32(adc_b_base + off_adscanendsr) & group0_bit) != 0) {
                    mmio.write32(adc_b_base + off_adscanendscr, group0_bit);
                    break;
                }
            }
        }
        var wait_idle: u32 = 0;
        while (wait_idle < busy_wait_limit) : (wait_idle += 1) {
            if ((mmio.read32(adc_b_base + off_adsr) & adsr_adact0) == 0) break;
        }

        const raw35: u16 = @truncate(mmio.read32(resultAddr(ch_jack35)) & 0x0FFF);
        const raw44: u16 = @truncate(mmio.read32(resultAddr(ch_jack44)) & 0x0FFF);
        const wet = self.evaluateMv(raw12ToMv(raw35), raw12ToMv(raw44));
        if (wet) {
            gpio.writePinAtomic(mmio, gpio.audio.mute_relay_n, false);
            gpio.writePinAtomic(mmio, gpio.audio.desk_en, false);
            mmio.barrier();
        }
        return wet;
    }
};

/// Dynamic `BQ25798` `ICHG` (`REG03..04`) thermal & Quiet Mic / Call Mode throttling.
pub const Bq25798ThermalThrottle = struct {
    pub const bq25798_addr: u7 = 0x6B;
    pub const reg_ichg_hi: u8 = 0x03;
    pub const reg_chg_ctrl0: u8 = 0x0F;
    pub const reg_chg_ctrl3: u8 = 0x12;

    pub const normal_ichg_ma: u16 = 2000;
    pub const desktop_hv_cap_ma: u16 = 500;
    pub const warm_throttle_cap_ma: u16 = 200;
    pub const quiet_mic_trickle_ma: u16 = 500;

    pub const PolicyInput = struct {
        desktop_hv_active: bool = false,
        board_temp_dc: i16 = 250,
        battery_temp_dc: i16 = 250,
        soc_pct: u8 = 50,
        mic_or_call_active: bool = false,
        quiet_mic_mode: bool = true,
    };

    pub const PolicyDecision = struct {
        ichg_ma: u16 = normal_ichg_ma,
        charge_disabled: bool = false,
        forced_pwm: bool = false,
        reason: Reason = .normal,

        pub const Reason = enum(u8) {
            normal = 0,
            desktop_hv_cap = 1,
            warm_throttle = 2,
            hot_cutoff = 3,
            quiet_mic_pause = 4,
            quiet_mic_pwm_trickle = 5,
        };
    };

    last_decision: PolicyDecision = .{},
    writes_applied: u32 = 0,

    pub fn init() Bq25798ThermalThrottle {
        return .{};
    }

    pub fn evaluate(in: PolicyInput) PolicyDecision {
        if (in.board_temp_dc >= 500 or in.battery_temp_dc >= 450) {
            return .{ .ichg_ma = 0, .charge_disabled = true, .forced_pwm = false, .reason = .hot_cutoff };
        }
        if (in.quiet_mic_mode and in.mic_or_call_active) {
            if (in.soc_pct > 25) {
                return .{ .ichg_ma = 0, .charge_disabled = true, .forced_pwm = true, .reason = .quiet_mic_pause };
            }
            return .{ .ichg_ma = quiet_mic_trickle_ma, .charge_disabled = false, .forced_pwm = true, .reason = .quiet_mic_pwm_trickle };
        }
        if (in.board_temp_dc >= 450) {
            if (in.soc_pct > 30) {
                return .{ .ichg_ma = 0, .charge_disabled = true, .forced_pwm = false, .reason = .warm_throttle };
            }
            return .{ .ichg_ma = warm_throttle_cap_ma, .charge_disabled = false, .forced_pwm = false, .reason = .warm_throttle };
        }
        if (in.desktop_hv_active) {
            return .{ .ichg_ma = desktop_hv_cap_ma, .charge_disabled = false, .forced_pwm = false, .reason = .desktop_hv_cap };
        }
        return .{ .ichg_ma = normal_ichg_ma, .charge_disabled = false, .forced_pwm = false, .reason = .normal };
    }

    pub fn encodeIchg(ma: u16) [2]u8 {
        const clamped = std.math.clamp(ma, 50, 5000);
        const steps: u16 = clamped / 10;
        return .{ @truncate(steps >> 8), @truncate(steps & 0xFF) };
    }

    pub fn apply(self: *Bq25798ThermalThrottle, mmio: hal_mmio.MmioBus, in: PolicyInput) PolicyDecision {
        const dec = evaluate(in);
        if (std.meta.eql(dec, self.last_decision) and self.writes_applied > 0) return dec;

        gpio.writePinAtomic(mmio, gpio.power.chg_ce_n, dec.charge_disabled);
        mmio.barrier();

        if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |pwr_init| {
            var pwr = pwr_init;
            const ichg_bytes = encodeIchg(if (dec.ichg_ma == 0) 50 else dec.ichg_ma);
            const ichg_payload = [_]u8{ reg_ichg_hi, ichg_bytes[0], ichg_bytes[1] };
            pwr.write(bq25798_addr, &ichg_payload) catch {};
            const ctrl0: u8 = if (dec.charge_disabled) 0x82 else 0xA2;
            pwr.write(bq25798_addr, &.{ reg_chg_ctrl0, ctrl0 }) catch {};
            const ctrl3: u8 = if (dec.forced_pwm) 0x10 else 0x00;
            pwr.write(bq25798_addr, &.{ reg_chg_ctrl3, ctrl3 }) catch {};
            _ = i2c.addr.tps25751_port_a;
        }

        self.last_decision = dec;
        self.writes_applied +|= 1;
        return dec;
    }
};

const TestMmio = struct {
    addrs: [64]usize = @splat(0),
    vals: [64]u32 = @splat(0),
    count: usize = 0,
    fn r32(ctx: *anyopaque, addr: usize) u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        for (self.addrs[0..self.count], 0..) |a, i| if (a == addr) return self.vals[i];
        return 0;
    }
    fn w32(ctx: *anyopaque, addr: usize, val: u32) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        for (self.addrs[0..self.count], 0..) |a, i| {
            if (a == addr) {
                self.vals[i] = val;
                return;
            }
        }
        if (self.count < self.addrs.len) {
            self.addrs[self.count] = addr;
            self.vals[self.count] = val;
            self.count += 1;
        }
    }
    fn r16(ctx: *anyopaque, addr: usize) u16 {
        return @truncate(r32(ctx, addr));
    }
    fn w16(ctx: *anyopaque, addr: usize, val: u16) void {
        w32(ctx, addr, val);
    }
    fn r8(ctx: *anyopaque, addr: usize) u8 {
        return @truncate(r32(ctx, addr));
    }
    fn w8(ctx: *anyopaque, addr: usize, val: u8) void {
        w32(ctx, addr, val);
    }
    fn bar(_: *anyopaque) void {}
    fn bus(self: *@This()) hal_mmio.MmioBus {
        return .{ .ptr = @ptrCast(self), .read32Fn = r32, .write32Fn = w32, .read16Fn = r16, .write16Fn = w16, .read8Fn = r8, .write8Fn = w8, .barrierFn = bar };
    }
};

test "AudioFaultRecovery distinguishes recoverable 25ms OC-latch from persistent DC-offset" {
    var regs = TestMmio{};
    const mmio = regs.bus();
    var rec = AudioFaultRecovery.init();

    try std.testing.expect(rec.step(mmio, true, 100));
    try std.testing.expectEqual(RecoveryPhase.discharging_oc_latch, rec.phase);
    try std.testing.expect(!rec.step(mmio, false, 120));
    try std.testing.expect(rec.step(mmio, false, 125));
    try std.testing.expectEqual(FaultClass.recoverable_desktop_oc, rec.fault_class);
    try std.testing.expect(!rec.allowDesktopHv());
    try std.testing.expect(rec.allowPortableOutput());
    try std.testing.expect(rec.userRearm());
    try std.testing.expect(rec.allowDesktopHv());

    try std.testing.expect(rec.step(mmio, true, 200));
    try std.testing.expect(rec.step(mmio, true, 230));
    try std.testing.expectEqual(FaultClass.hard_dc_offset, rec.fault_class);
    try std.testing.expectEqual(RecoveryPhase.hard_locked_out, rec.phase);
    try std.testing.expect(!rec.allowPortableOutput());
    try std.testing.expect(!rec.userRearm());
}

test "WetJackMonitor debounces 500..2800 mV moisture window on AN003/AN007" {
    var mon = WetJackMonitor.init();
    try std.testing.expect(!mon.evaluateMv(1200, 0));
    try std.testing.expect(mon.evaluateMv(1200, 0));
    try std.testing.expect(mon.jack35_wet);
    try std.testing.expect(!mon.jack44_wet);
    try std.testing.expect(mon.inhibit_active);

    try std.testing.expect(mon.evaluateMv(100, 3200));
    try std.testing.expect(!mon.evaluateMv(100, 3200));
    try std.testing.expect(!mon.inhibit_active);
}

test "Bq25798ThermalThrottle enforces Desktop-HV, warm, hot, and Quiet Mic rules" {
    const hv = Bq25798ThermalThrottle.evaluate(.{ .desktop_hv_active = true, .board_temp_dc = 380, .soc_pct = 60 });
    try std.testing.expectEqual(@as(u16, 500), hv.ichg_ma);
    try std.testing.expect(!hv.charge_disabled);

    const warm_hi = Bq25798ThermalThrottle.evaluate(.{ .desktop_hv_active = true, .board_temp_dc = 460, .soc_pct = 50 });
    try std.testing.expect(warm_hi.charge_disabled);

    const warm_lo = Bq25798ThermalThrottle.evaluate(.{ .desktop_hv_active = true, .board_temp_dc = 460, .soc_pct = 20 });
    try std.testing.expectEqual(@as(u16, 200), warm_lo.ichg_ma);
    try std.testing.expect(!warm_lo.charge_disabled);

    const hot = Bq25798ThermalThrottle.evaluate(.{ .board_temp_dc = 500, .soc_pct = 10 });
    try std.testing.expect(hot.charge_disabled);
    try std.testing.expectEqual(@as(u16, 0), hot.ichg_ma);

    const quiet_pause = Bq25798ThermalThrottle.evaluate(.{ .mic_or_call_active = true, .quiet_mic_mode = true, .soc_pct = 40 });
    try std.testing.expect(quiet_pause.charge_disabled);
    try std.testing.expect(quiet_pause.forced_pwm);

    const quiet_low = Bq25798ThermalThrottle.evaluate(.{ .mic_or_call_active = true, .quiet_mic_mode = true, .soc_pct = 20 });
    try std.testing.expect(!quiet_low.charge_disabled);
    try std.testing.expectEqual(@as(u16, 500), quiet_low.ichg_ma);
    try std.testing.expect(quiet_low.forced_pwm);

    const enc = Bq25798ThermalThrottle.encodeIchg(500);
    try std.testing.expectEqual(@as(u8, 0x00), enc[0]);
    try std.testing.expectEqual(@as(u8, 0x32), enc[1]);
}

test "WetJackMonitor.pollAndGuard uses RA8P1 32-bit ADC_B registers at 0x4033_8000" {
    var regs = TestMmio{};
    const mmio = regs.bus();
    var mon = WetJackMonitor.init();

    try std.testing.expectEqual(@as(usize, 0x4033_8000), WetJackMonitor.adc_b_base);
    try std.testing.expectEqual(@as(usize, 0x4033_8630), WetJackMonitor.adchcrAddr(WetJackMonitor.ch_jack35));
    try std.testing.expectEqual(@as(usize, 0x4033_8670), WetJackMonitor.adchcrAddr(WetJackMonitor.ch_jack44));
    try std.testing.expectEqual(@as(usize, 0x4033_A00C), WetJackMonitor.resultAddr(WetJackMonitor.ch_jack35));
    try std.testing.expectEqual(@as(usize, 0x4033_A01C), WetJackMonitor.resultAddr(WetJackMonitor.ch_jack44));

    // Seed AN003 = ~1650 mV (raw 2048 -> wet) and AN007 = 0 mV (dry).
    mmio.write32(WetJackMonitor.resultAddr(WetJackMonitor.ch_jack35), 2048);
    mmio.write32(WetJackMonitor.resultAddr(WetJackMonitor.ch_jack44), 0);

    try std.testing.expect(!mon.pollAndGuard(mmio)); // 1st sample debouncing
    try std.testing.expect(mon.pollAndGuard(mmio)); // 2nd consecutive wet sample trips inhibit
    try std.testing.expect(mon.jack35_wet);
    try std.testing.expect(!mon.jack44_wet);
    try std.testing.expectEqual(@as(u32, 0x0301), mmio.read32(WetJackMonitor.adchcrAddr(WetJackMonitor.ch_jack35)));
    try std.testing.expectEqual(@as(u32, 0x0701), mmio.read32(WetJackMonitor.adchcrAddr(WetJackMonitor.ch_jack44)));
    try std.testing.expectEqual(WetJackMonitor.group0_bit, mmio.read32(WetJackMonitor.adc_b_base + WetJackMonitor.off_adstr0));
}
