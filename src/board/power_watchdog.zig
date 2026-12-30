//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap 3-tier low-battery & pre-UVLO shutdown watchdog for the 2S LiPo pack
//! (MAX17261 + S-8252 6.0 V hardware UVLO protection):
//! - Tier 1 (`<= 15%` SoC): low-battery warning banner flag
//! - Tier 2 (`<= 8%` SoC or `<= 6500 mV`): force `.ultra_battery` + state checkpoint
//! - Tier 3 (`<= 3%` SoC or `<= 6250 mV`, confirmed): pause audio, flush state/SD via
//!   pre-shutdown callback, draw static low-battery EPD screen, drop EPD/audio rails,
//!   and assert active-LOW `POWER_KILL_N` cleanly before S-8252 kills power.

const std = @import("std");
const epd_port9_driver = @import("epd_port9_driver.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const power = @import("power.zig");
const power_modes = @import("power_modes.zig");

/// RA8P1 MSTPCR register addresses and peripheral module-stop bits (1 = stopped/gated).
pub const mstp_regs = struct {
    pub const mstpcrb_addr: usize = power_modes.mstp_base + 0x04;
    pub const mstpcrc_addr: usize = power_modes.mstp_base + 0x08;
    pub const mstpcre_addr: usize = power_modes.mstp_base + 0x10;

    pub const sci0_bit: u32 = @as(u32, 1) << 31; // ESP32-C6 service UART
    pub const sci5_bit: u32 = @as(u32, 1) << 26; // FSC-BT1058 BT UART
    pub const ceu_bit: u32 = @as(u32, 1) << 16; // Camera Capture Engine Unit
    pub const gpt10_bit: u32 = @as(u32, 1) << 21; // Frontlight Cool/Warm PWM
};

/// Peripheral clock-gating decisions for RA8P1 `MSTPCRB`, `MSTPCRC`, and `MSTPCRE`.
/// `true` indicates the peripheral module-stop bit should be asserted (clock gated OFF).
pub const MstpGateMask = struct {
    stop_sci0: bool = false,
    stop_sci5: bool = false,
    stop_ceu: bool = false,
    stop_gpt10: bool = false,

    /// Apply peripheral stop/run bits over `hal_mmio.MmioBus` without disturbing `MSTPCRA` SRAM0..3.
    pub fn applyToMmio(self: MstpGateMask, mmio: hal_mmio.MmioBus) void {
        updateMstpBit(mmio, mstp_regs.mstpcrb_addr, mstp_regs.sci0_bit, self.stop_sci0);
        updateMstpBit(mmio, mstp_regs.mstpcrb_addr, mstp_regs.sci5_bit, self.stop_sci5);
        updateMstpBit(mmio, mstp_regs.mstpcrc_addr, mstp_regs.ceu_bit, self.stop_ceu);
        updateMstpBit(mmio, mstp_regs.mstpcre_addr, mstp_regs.gpt10_bit, self.stop_gpt10);
        mmio.barrier();
    }
};

/// Encode a 2S target charge voltage (`6000..8400 mV`, 10 mV/LSB) into BQ25798 `VREG` (`0x01..0x02`).
pub fn encodeBq25798Vreg(mv: u16) [2]u8 {
    const code: u16 = std.math.clamp(mv, power.battery.min_cutoff_mv, power.battery.max_charge_mv) / 10;
    return .{ @truncate((code >> 8) & 0x07), @truncate(code & 0xFF) };
}

/// Decode BQ25798 `VREG` register bytes (`0x01..0x02`) back into millivolts (`6000..8400 mV`).
pub fn decodeBq25798Vreg(bytes: [2]u8) u16 {
    const code: u16 = (@as(u16, bytes[0] & 0x07) << 8) | @as(u16, bytes[1]);
    return std.math.clamp(code * 10, power.battery.min_cutoff_mv, power.battery.max_charge_mv);
}

pub const low_soc_pct: u8 = 15;
pub const critical_soc_pct: u8 = 8;
pub const uvlo_soc_pct: u8 = 3;
pub const critical_pack_mv: u16 = 6500;
pub const uvlo_pack_mv: u16 = 6250;
pub const uvlo_immediate_pack_mv: u16 = 6100;
pub const hysteresis_soc_pct: u8 = 2;
pub const uvlo_confirm_samples: u8 = 2;

pub const BatteryTier = enum(u8) {
    normal = 0,
    low_warning = 1,
    critical_saver = 2,
    uvlo_shutdown = 3,
};

/// Optional platform callbacks invoked before asserting `POWER_KILL_N`.
pub const PreShutdownHook = struct {
    ctx: ?*anyopaque = null,
    pauseAudioFn: ?*const fn (ctx: ?*anyopaque) void = null,
    flushStateFn: ?*const fn (ctx: ?*anyopaque) bool = null,
    drawLowBatteryFn: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const WatchdogDecision = struct {
    tier: BatteryTier = .normal,
    warn_banner: bool = false,
    force_ultra_battery: bool = false,
    checkpoint_state: bool = false,
    pre_shutdown_flush_needed: bool = false,
    assert_power_kill: bool = false,
};

pub fn readPortPin(mmio: hal_mmio.MmioBus, port: gpio.PortId) bool {
    const addr = hal_mmio.port_io.port0_base +
        @as(usize, port.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    return ((mmio.read32(addr) >> port.pin) & 1) != 0;
}

pub fn writePortPin(mmio: hal_mmio.MmioBus, port: gpio.PortId, high: bool) void {
    const bit: u32 = @as(u32, 1) << port.pin;
    mmio.write32(hal_mmio.port_io.pcntr3Addr(port.bank), if (high) bit else (bit << 16));
    const pcntr1 = hal_mmio.port_io.port0_base +
        @as(usize, port.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1);
    if ((cur & bit) == 0) {
        const podr_bit: u32 = bit << 16;
        const next = if (high) (cur | bit | podr_bit) else ((cur | bit) & ~podr_bit);
        mmio.write32(pcntr1, next);
    }
}

pub fn updateMstpBit(mmio: hal_mmio.MmioBus, reg_addr: usize, bit: u32, stop: bool) void {
    const cur = mmio.read32(reg_addr);
    const next = if (stop) (cur | bit) else (cur & ~bit);
    if (next != cur) {
        mmio.write32(reg_addr, next);
        _ = mmio.read32(reg_addr);
    }
}

/// Clamp live `GPT10` frontlight PWM compare registers (`GTCCRA`/`GTCCRB`) to `cap_permille`
/// (`0..1000` of `GTPR`) so `.ultra_battery` frontlight capping is enforced in hardware.
/// Returns `true` if either channel was clamped down.
pub fn enforceFrontlightCapMmio(mmio: hal_mmio.MmioBus, cap_permille: u16) bool {
    const base = hal_mmio.timers.gptBase(hal_mmio.timers.gpt_frontlight_channel) orelse return false;
    const t = hal_mmio.timers;
    const gtpr = mmio.read32(base + t.off_gtpr);
    if (gtpr == 0) return false;
    const max_ccr: u32 = @intCast((@as(u64, gtpr) * @min(cap_permille, 1000)) / 1000);
    const cool = mmio.read32(base + t.off_gtccra);
    const warm = mmio.read32(base + t.off_gtccrb);
    var clamped = false;
    if (cool > max_ccr or warm > max_ccr) {
        mmio.write32(base + t.off_gtwp, t.gtwp_unlock);
        if (cool > max_ccr) {
            mmio.write32(base + t.off_gtccra, max_ccr);
            clamped = true;
        }
        if (warm > max_ccr) {
            mmio.write32(base + t.off_gtccrb, max_ccr);
            clamped = true;
        }
        mmio.write32(base + t.off_gtwp, t.gtwp_lock);
        mmio.barrier();
    }
    return clamped;
}

/// Compute elapsed milliseconds between two 16-bit `AGT0` (32.768 kHz LOCO) down-counter reads.
pub fn elapsedMsFromAgt0(prev_cnt: u16, cur_cnt: u16, sub_ticks: *u32) u32 {
    const delta: u32 = if (prev_cnt >= cur_cnt)
        @as(u32, prev_cnt - cur_cnt)
    else
        (32_768 - @as(u32, cur_cnt)) + @as(u32, prev_cnt);
    sub_ticks.* +|= delta;
    const ms: u32 = (sub_ticks.* * 1000) / 32_768;
    if (ms > 0) {
        sub_ticks.* -|= (ms * 32_768) / 1000;
    }
    return ms;
}

/// Stateful 3-tier battery protection watchdog with hysteresis, NACK immunity,
/// and deterministic pre-UVLO state-flush sequencing.
pub const BatteryWatchdog = struct {
    tier: BatteryTier = .normal,
    uvlo_samples: u8 = 0,
    critical_checkpoint_done: bool = false,
    pre_shutdown_flush_requested: bool = false,
    pre_shutdown_flushed: bool = false,
    power_kill_asserted: bool = false,
    hook: PreShutdownHook = .{},

    pub fn attachHook(self: *BatteryWatchdog, hook: PreShutdownHook) void {
        self.hook = hook;
    }

    pub fn evaluate(
        self: *BatteryWatchdog,
        soc_pct: ?u8,
        pack_mv: ?u16,
        charging: bool,
    ) WatchdogDecision {
        if (charging) {
            self.tier = .normal;
            self.uvlo_samples = 0;
            self.critical_checkpoint_done = false;
            return .{ .tier = .normal };
        }
        // Transient I2C NACK (both readings null): hold prior tier, never trigger fake 0% UVLO.
        if (soc_pct == null and pack_mv == null) {
            return self.decisionForCurrentTier(false);
        }

        const immediate_uvlo = if (pack_mv) |mv| mv <= uvlo_immediate_pack_mv else false;
        const uvlo_cond = (if (soc_pct) |s| s <= uvlo_soc_pct else false) or
            (if (pack_mv) |mv| mv <= uvlo_pack_mv else false);
        if (uvlo_cond) {
            self.uvlo_samples +|= 1;
            if (immediate_uvlo or self.uvlo_samples >= uvlo_confirm_samples) {
                self.tier = .uvlo_shutdown;
                self.pre_shutdown_flush_requested = true;
                return self.decisionForCurrentTier(false);
            }
            // First sample below UVLO threshold escalates at least to critical saver.
            self.tier = .critical_saver;
            const need_ckpt = !self.critical_checkpoint_done;
            self.critical_checkpoint_done = true;
            return self.decisionForCurrentTier(need_ckpt);
        }
        self.uvlo_samples = 0;

        const crit_cond = (if (soc_pct) |s| s <= critical_soc_pct else false) or
            (if (pack_mv) |mv| mv <= critical_pack_mv else false);
        if (crit_cond) {
            self.tier = .critical_saver;
            const need_ckpt = !self.critical_checkpoint_done;
            self.critical_checkpoint_done = true;
            return self.decisionForCurrentTier(need_ckpt);
        }

        const low_exit_soc: u8 = if (self.tier == .low_warning or self.tier == .critical_saver)
            low_soc_pct + hysteresis_soc_pct
        else
            low_soc_pct;
        if (soc_pct) |s| {
            if (s <= low_exit_soc) {
                self.tier = .low_warning;
                return self.decisionForCurrentTier(false);
            }
        } else if (self.tier != .normal) {
            return self.decisionForCurrentTier(false);
        }

        self.tier = .normal;
        self.critical_checkpoint_done = false;
        return .{ .tier = .normal };
    }

    fn decisionForCurrentTier(self: *const BatteryWatchdog, need_ckpt: bool) WatchdogDecision {
        return switch (self.tier) {
            .normal => .{ .tier = .normal },
            .low_warning => .{ .tier = .low_warning, .warn_banner = true },
            .critical_saver => .{
                .tier = .critical_saver,
                .warn_banner = true,
                .force_ultra_battery = true,
                .checkpoint_state = need_ckpt,
            },
            .uvlo_shutdown => .{
                .tier = .uvlo_shutdown,
                .warn_banner = true,
                .force_ultra_battery = true,
                .checkpoint_state = true,
                .pre_shutdown_flush_needed = !self.pre_shutdown_flushed,
                .assert_power_kill = true,
            },
        };
    }

    /// Execute ordered pre-UVLO clean shutdown:
    /// 1. Pause audio & mute analog output relay
    /// 2. Flush persistent device/reader/SD state via callback
    /// 3. Draw static low-battery notice on EPD (while EPD rail is still up)
    /// 4. Power down EPD safely and assert active-LOW `POWER_KILL_N` (`P209`)
    pub fn executePreShutdown(self: *BatteryWatchdog, mmio: hal_mmio.MmioBus) bool {
        self.pre_shutdown_flush_requested = true;
        if (self.hook.pauseAudioFn) |f| f(self.hook.ctx);
        writePortPin(mmio, gpio.audio.mute_relay_n.port, false);
        writePortPin(mmio, gpio.audio.desk_en.port, false);
        writePortPin(mmio, gpio.audio.aux_en.port, false);
        mmio.barrier();

        if (!self.pre_shutdown_flushed) {
            if (self.hook.flushStateFn) |f| {
                self.pre_shutdown_flushed = f(self.hook.ctx);
            }
        }
        if (self.hook.drawLowBatteryFn) |f| f(self.hook.ctx);

        epd_port9_driver.preparePowerDown(mmio);
        // Active-LOW POWER_KILL_N (P207) cleanly releases the board power latch.
        writePortPin(mmio, gpio.power.kill_n.port, false);
        mmio.barrier();
        self.power_kill_asserted = true;
        return self.pre_shutdown_flushed;
    }
};

test "BatteryWatchdog enforces 3-tier thresholds, NACK immunity, charging reset, and pre-UVLO flush order" {
    const Trace = struct {
        port_out: [16]u32 = @splat(0xFFFF),
        order: [4]u8 = @splat(0),
        step: usize = 0,
        flush_calls: u32 = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn pauseAudio(raw: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            if (s.step < s.order.len) {
                s.order[s.step] = 1;
                s.step += 1;
            }
        }
        fn flushState(raw: ?*anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            s.flush_calls += 1;
            if (s.step < s.order.len) {
                s.order[s.step] = 2;
                s.step += 1;
            }
            return true;
        }
        fn drawLowBat(raw: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            if (s.step < s.order.len) {
                s.order[s.step] = 3;
                s.step += 1;
            }
        }
        fn pinHigh(self: *const @This(), sig: gpio.Signal) bool {
            return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0xFFFF;
        }
        fn w32(raw: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const rel = addr - hal_mmio.port_io.port0_base;
                const bank = rel / hal_mmio.port_io.port_stride;
                const off = rel % hal_mmio.port_io.port_stride;
                if (off == hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var tr: Trace = .{};
    var wd: BatteryWatchdog = .{};
    wd.attachHook(.{
        .ctx = &tr,
        .pauseAudioFn = Trace.pauseAudio,
        .flushStateFn = Trace.flushState,
        .drawLowBatteryFn = Trace.drawLowBat,
    });

    // Normal battery and transient NACK do not warn or trigger shutdown.
    const d_ok = wd.evaluate(50, 7600, false);
    try std.testing.expectEqual(BatteryTier.normal, d_ok.tier);
    const d_nack = wd.evaluate(null, null, false);
    try std.testing.expectEqual(BatteryTier.normal, d_nack.tier);

    // Tier 1: <= 15% warning banner.
    const d_low = wd.evaluate(15, 7100, false);
    try std.testing.expectEqual(BatteryTier.low_warning, d_low.tier);
    try std.testing.expect(d_low.warn_banner and !d_low.force_ultra_battery);

    // Tier 2: <= 8% forces ultra-battery and requests state checkpoint once.
    const d_crit1 = wd.evaluate(8, 6700, false);
    try std.testing.expectEqual(BatteryTier.critical_saver, d_crit1.tier);
    try std.testing.expect(d_crit1.force_ultra_battery and d_crit1.checkpoint_state);
    const d_crit2 = wd.evaluate(7, 6650, false);
    try std.testing.expect(!d_crit2.checkpoint_state);

    // Charging immediately clears low-battery tiers.
    const d_chg = wd.evaluate(3, 6200, true);
    try std.testing.expectEqual(BatteryTier.normal, d_chg.tier);

    // Tier 3: <= 3% or <= 6250 mV requires 2 consecutive samples before UVLO shutdown.
    const d_u1 = wd.evaluate(3, 6250, false);
    try std.testing.expectEqual(BatteryTier.critical_saver, d_u1.tier);
    try std.testing.expect(!d_u1.assert_power_kill);
    const d_u2 = wd.evaluate(3, 6240, false);
    try std.testing.expectEqual(BatteryTier.uvlo_shutdown, d_u2.tier);
    try std.testing.expect(d_u2.pre_shutdown_flush_needed and d_u2.assert_power_kill);

    // Pre-UVLO shutdown executes pause -> flush -> draw -> drop rails -> POWER_KILL_N=LOW.
    try std.testing.expect(wd.executePreShutdown(tr.bus()));
    try std.testing.expect(wd.pre_shutdown_flushed);
    try std.testing.expect(wd.power_kill_asserted);
    try std.testing.expectEqual(@as(u32, 1), tr.flush_calls);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, tr.order[0..3]);
    try std.testing.expect(!tr.pinHigh(gpio.power.kill_n));
    try std.testing.expect(!tr.pinHigh(gpio.audio.mute_relay_n));
}
