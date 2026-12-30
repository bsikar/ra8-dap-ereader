//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding live hardware telemetry poller over RA8P1 `RIIC2` (`I2C_PWR`)
//! and GPIO fault pins (`P805` `AUDIO_THERM_ALERT_N`, `P006` `WET_PORT_FAULT_N`,
//! `PC12` `WET_PORT_B_FAULT_N`).
//!
//! Never fabricates default sensor values: every reading is optional (`?T = null`)
//! until an actual I2C transfer succeeds with valid data.

const std = @import("std");
const builtin = @import("builtin");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");

pub const unknown_temp_dc: i16 = std.math.minInt(i16);
pub const unknown_u8: u8 = 0xFF;

pub const ChargePhase = enum(u8) {
    not_charging = 0,
    trickle = 1,
    precharge = 2,
    fast_charge = 3,
    taper = 4,
    topoff = 6,
    charge_done = 7,
    fault = 0xFE,
};

pub const HardwareTelemetry = struct {
    // TMP1075 @ 0x49 (RIIC2) + P805 AUDIO_THERM_ALERT_N
    amp_temp_dc: ?i16 = null,
    therm_alert_active: bool = false,

    // MAX17261 @ 0x36 (RIIC2, 2S fuel gauge)
    soc_pct: ?u8 = null,
    pack_mv: ?u16 = null,
    current_ma: ?i16 = null,
    avg_current_ma: ?i16 = null,
    battery_temp_dc: ?i16 = null,
    health_pct: ?u8 = null,
    tte_min: ?u16 = null,
    ttf_min: ?u16 = null,
    cycle_count: ?u16 = null,

    // TPS25751S @ 0x20 Port A & 0x21 Port B (RIIC2, USB-C PD) + wet-port GPIOs (P006 / PC12)
    pd_polled: bool = false,
    pd_connected: bool = false,
    pd_b_polled: bool = false,
    pd_b_connected: bool = false,
    pd_wet_port_a: bool = false,
    pd_wet_port_b: bool = false,
    pd_wet_fault: bool = false,
    pd_mv: ?u16 = null,
    pd_ma: ?u16 = null,
    pd_watts: ?u16 = null,
    pd_desktop_ready: bool = false,

    // BQ25798 @ 0x6B via TPS25751S 0x20 I2Cr 4CC proxy
    charge_phase: ?ChargePhase = null,
    charger_fault_bits: ?u8 = null,

    // TPS651851 @ 0x68 (RIIC2 / I2C_PWR, when PERIPH_5V_EN & EPD_WAKEUP high)
    epd_pmic_temp_dc: ?i16 = null,

    pub fn validMask(self: *const HardwareTelemetry) u8 {
        var mask: u8 = 0;
        if (self.amp_temp_dc != null) mask |= 0x01;
        if (self.soc_pct != null or self.pack_mv != null) mask |= 0x02;
        if (self.pd_polled) mask |= 0x04;
        if (self.charge_phase != null) mask |= 0x08;
        if (self.epd_pmic_temp_dc != null) mask |= 0x10;
        return mask;
    }

    pub fn isCharging(self: *const HardwareTelemetry) bool {
        const ph = self.charge_phase orelse return false;
        return ph == .trickle or ph == .precharge or ph == .fast_charge or ph == .taper or ph == .topoff;
    }

    /// Return Time-To-Full (`ttf_min`) while actively charging, else Time-To-Empty (`tte_min`).
    pub fn effectiveEtaMin(self: *const HardwareTelemetry) ?u16 {
        if (self.isCharging()) return self.ttf_min;
        return self.tte_min;
    }

    pub fn peakTempDc(self: *const HardwareTelemetry) ?i16 {
        var best: ?i16 = null;
        for ([_]?i16{ self.amp_temp_dc, self.battery_temp_dc, self.epd_pmic_temp_dc }) |cand| {
            if (cand) |v| {
                best = if (best) |cur| @max(cur, v) else v;
            }
        }
        return best;
    }

    pub fn writeToIpcBridge(self: *const HardwareTelemetry, mmio: hal_mmio.MmioBus, seq: u32) void {
        const base = ipc_layout.mailbox_header.base + ipc_layout.telemetry_bridge_offset;
        const raw_even: u32 = seq *% 2;
        const even_seq: u32 = if (raw_even == 0) 2 else raw_even;
        const odd_seq: u32 = even_seq -% 1;
        const bridge: ipc_layout.TelemetryIpcBridge = .{
            .magic = ipc_layout.mailbox_magic,
            .seq = even_seq,
            .soc_pct = self.soc_pct orelse unknown_u8,
            .pd_desktop_capable = if (self.pd_desktop_ready) 1 else 0,
            .therm_alert_active = if (self.therm_alert_active) 1 else 0,
            .charge_phase = if (self.charge_phase) |p| @backingInt(p) else unknown_u8,
            .amp_temp_dc = self.amp_temp_dc orelse unknown_temp_dc,
            .battery_temp_dc = self.battery_temp_dc orelse unknown_temp_dc,
            .epd_pmic_temp_dc = self.epd_pmic_temp_dc orelse unknown_temp_dc,
            .pack_mv = self.pack_mv orelse 0,
            .current_ma = self.current_ma orelse 0,
            .pd_mv = self.pd_mv orelse 0,
            .pd_watts = self.pd_watts orelse 0,
            .health_pct = self.health_pct orelse unknown_u8,
            .valid_mask = self.validMask(),
        };
        const words: *const [8]u32 = @ptrCast(&bridge);
        // Even/odd seqlock write protocol:
        // 1. Mark update in progress with odd sequence number + barrier.
        mmio.write32(base + 4, odd_seq);
        mmio.barrier();
        // 2. Write magic (word 0) and payload words 2..7 + barrier.
        mmio.write32(base + 0, words[0]);
        for (words[2..], 2..) |w, idx| {
            mmio.write32(base + idx * 4, w);
        }
        mmio.barrier();
        // 3. Commit coherent snapshot with even sequence number + barrier.
        mmio.write32(base + 4, even_seq);
        mmio.barrier();
    }
};

/// Lock-free seqlock snapshot read of CPU0's `TelemetryIpcBridge` (`0x2218_0040`).
/// Returns `null` if uninitialized (`seq == 0`), magic mismatches, write is active
/// (`seq` odd), or the sequence number changed mid-read (torn read).
pub fn tryReadTelemetrySnapshot(
    tel_ptr: *const volatile ipc_layout.TelemetryIpcBridge,
) ?ipc_layout.TelemetryIpcBridge {
    const raw_words: *const volatile [8]u32 = @ptrCast(@alignCast(tel_ptr));
    const seq1 = raw_words[1];
    if (seq1 == 0 or (seq1 & 1) != 0) return null;
    if (builtin.cpu.arch == .thumb) asm volatile ("dsb sy" ::: .{ .memory = true });
    var copy: [8]u32 = undefined;
    copy[0] = raw_words[0];
    if (copy[0] != ipc_layout.mailbox_magic) return null;
    copy[1] = seq1;
    for (2..8) |i| copy[i] = raw_words[i];
    if (builtin.cpu.arch == .thumb) asm volatile ("dsb sy" ::: .{ .memory = true });
    if (raw_words[1] != seq1) return null;
    return @as(*const ipc_layout.TelemetryIpcBridge, @ptrCast(@alignCast(&copy))).*;
}

pub fn decodeTmp1075DeciC(raw_be: [2]u8) i16 {
    const raw_u16 = std.mem.readInt(u16, &raw_be, .big);
    const raw_i16: i16 = @bitCast(raw_u16);
    const counts: i32 = raw_i16 >> 4;
    return @intCast(@divTrunc(counts * 10, 16));
}

pub fn decodeMax17261CellMv(raw_le: [2]u8) u16 {
    const raw = std.mem.readInt(u16, &raw_le, .little);
    return @intCast((@as(u64, raw) * 625) / 8000);
}

pub fn decodeMax17261CurrentMa(raw_le: [2]u8) i16 {
    const raw_u16 = std.mem.readInt(u16, &raw_le, .little);
    const raw_i16: i16 = @bitCast(raw_u16);
    return @intCast(std.math.clamp(@divTrunc(@as(i32, raw_i16) * 10, 64), std.math.minInt(i16), std.math.maxInt(i16)));
}

pub fn decodeMax17261TempDeciC(raw_le: [2]u8) i16 {
    const raw_u16 = std.mem.readInt(u16, &raw_le, .little);
    const raw_i16: i16 = @bitCast(raw_u16);
    return @intCast(@divTrunc(@as(i32, raw_i16) * 10, 256));
}

/// Decode MAX17261 `TTE` (`0x11`) or `TTF` (`0x20`) register (`5.625 s/LSB`, `0xFFFF` = invalid).
pub fn decodeMax17261TimeMin(raw_le: [2]u8) ?u16 {
    const raw: u32 = std.mem.readInt(u16, &raw_le, .little);
    if (raw == 0xFFFF) return null;
    return @intCast(@min((raw * 5625) / 60_000, std.math.maxInt(u16)));
}

/// Decode MAX17261 `Cycles` (`0x17`) register (`1%` of full cycle per LSB -> whole cycles).
pub fn decodeMax17261Cycles(raw_le: [2]u8) u16 {
    const raw = std.mem.readInt(u16, &raw_le, .little);
    return raw / 100;
}

/// Bounded hold filter that preserves the last known-good `soc_pct` and `pack_mv`
/// across transient RIIC2 I2C NACK glitches so status bars never flash a fake `0%`,
/// while still reverting honestly to `null` after `max_hold_polls` consecutive failures.
pub const TelemetryFilter = struct {
    pub const default_max_hold_polls: u8 = 3;

    last_soc_pct: ?u8 = null,
    last_pack_mv: ?u16 = null,
    soc_nack_streak: u8 = 0,
    pack_nack_streak: u8 = 0,
    max_hold_polls: u8 = default_max_hold_polls,

    pub fn apply(self: *TelemetryFilter, raw: HardwareTelemetry) HardwareTelemetry {
        var out = raw;
        if (raw.soc_pct) |soc| {
            self.last_soc_pct = soc;
            self.soc_nack_streak = 0;
        } else if (self.last_soc_pct) |held| {
            self.soc_nack_streak +|= 1;
            if (self.soc_nack_streak <= self.max_hold_polls) {
                out.soc_pct = held;
            } else {
                self.last_soc_pct = null;
            }
        }
        if (raw.pack_mv) |mv| {
            self.last_pack_mv = mv;
            self.pack_nack_streak = 0;
        } else if (self.last_pack_mv) |held_mv| {
            self.pack_nack_streak +|= 1;
            if (self.pack_nack_streak <= self.max_hold_polls) {
                out.pack_mv = held_mv;
            } else {
                self.last_pack_mv = null;
            }
        }
        return out;
    }
};

fn readLe16(bus: *bsp_bindings.HardwareRiicBus, addr: u7, reg: u8) ?[2]u8 {
    var buf: [2]u8 = @splat(0);
    bus.writeRead(addr, &.{reg}, &buf) catch return null;
    return buf;
}

fn readLe16Retry(bus: *bsp_bindings.HardwareRiicBus, addr: u7, reg: u8, attempts: u8) ?[2]u8 {
    var i: u8 = 0;
    while (i < attempts) : (i += 1) {
        if (readLe16(bus, addr, reg)) |v| return v;
    }
    return null;
}

/// Poll live board sensors and filter transient SoC/pack NACK glitches through `filter`.
pub fn pollHardwareFiltered(mmio: hal_mmio.MmioBus, filter: *TelemetryFilter) HardwareTelemetry {
    return filter.apply(pollHardware(mmio));
}

/// Poll all available live board sensors (`TMP1075`, `MAX17261`, `TPS25751S`,
/// `BQ25798` via `I2Cr` proxy, and `TPS651851`) with zero fabricated defaults.
pub fn pollHardware(mmio: hal_mmio.MmioBus) HardwareTelemetry {
    var out: HardwareTelemetry = .{};

    // Hardware comparator pins: active-low AUDIO_THERM_ALERT_N (P805),
    // WET_PORT_FAULT_N (P006), and WET_PORT_B_FAULT_N (PC12).
    const therm_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.therm_alert_n);
    out.therm_alert_active = !therm_pin.readHigh();
    const wet_a_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.wet_port_fault_n);
    const wet_b_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.wet_port_b_fault_n);
    out.pd_wet_port_a = !wet_a_pin.readHigh();
    out.pd_wet_port_b = !wet_b_pin.readHigh();
    out.pd_wet_fault = out.pd_wet_port_a or out.pd_wet_port_b;

    if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |pwr_bus_init| {
        var pwr_bus = pwr_bus_init;

        // 1. TMP1075 @ 0x49 (audio hot-zone temp)
        if (readLe16(&pwr_bus, i2c.addr.tmp1075, 0x00)) |tb| {
            out.amp_temp_dc = decodeTmp1075DeciC(tb);
        }

        // 2. MAX17261 @ 0x36 (2S fuel gauge): retry RepSOC (0x06) once on transient NACK.
        if (readLe16Retry(&pwr_bus, i2c.addr.max17261, 0x06, 2)) |sb| {
            const raw = std.mem.readInt(u16, &sb, .little);
            out.soc_pct = @min(@as(u8, @truncate(raw >> 8)), 100);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x09)) |vb| {
            out.pack_mv = decodeMax17261CellMv(vb) *| 2;
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x0A)) |cb| {
            out.current_ma = decodeMax17261CurrentMa(cb);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x0B)) |acb| {
            out.avg_current_ma = decodeMax17261CurrentMa(acb);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x08)) |tb| {
            out.battery_temp_dc = decodeMax17261TempDeciC(tb);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x10)) |fcap_b| {
            if (readLe16(&pwr_bus, i2c.addr.max17261, 0x18)) |dcap_b| {
                const fcap: u32 = std.mem.readInt(u16, &fcap_b, .little);
                const dcap: u32 = std.mem.readInt(u16, &dcap_b, .little);
                if (dcap > 0) out.health_pct = @intCast(@min((fcap * 100) / dcap, 100));
            }
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x11)) |tte_b| {
            out.tte_min = decodeMax17261TimeMin(tte_b);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x20)) |ttf_b| {
            out.ttf_min = decodeMax17261TimeMin(ttf_b);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x17)) |cyc_b| {
            out.cycle_count = decodeMax17261Cycles(cyc_b);
        }

        // 3. TPS25751S @ 0x20 Port A & @ 0x21 Port B (USB-C PD status & active contract PDO).
        // Wet-port detection comes strictly from hardware GPIO pins (P006 / PC12), never reserved STATUS[10].
        var best_mw: u32 = 0;
        for ([_]struct { addr: u7, is_port_b: bool }{
            .{ .addr = i2c.addr.tps25751_port_a, .is_port_b = false },
            .{ .addr = i2c.addr.tps25751_port_b, .is_port_b = true },
        }) |port| {
            var st_buf: [5]u8 = @splat(0);
            var port_polled = false;
            var port_conn = false;
            if (pwr_bus.writeRead(port.addr, &.{0x1A}, &st_buf)) |_| {
                if (st_buf[0] >= 4) {
                    port_polled = true;
                    const st_word = std.mem.readInt(u32, st_buf[1..5], .little);
                    port_conn = (st_word & 0x0000_0001) != 0;
                }
            } else |_| {}
            if (!port.is_port_b) {
                out.pd_polled = port_polled;
                if (port_conn) out.pd_connected = true;
            } else {
                out.pd_b_polled = port_polled;
                out.pd_b_connected = port_conn;
                if (port_polled) out.pd_polled = true;
                if (port_conn) out.pd_connected = true;
            }
            if (port_polled) {
                var pdo_buf: [5]u8 = @splat(0);
                if (pwr_bus.writeRead(port.addr, &.{0x34}, &pdo_buf)) |_| {
                    if (pdo_buf[0] >= 4) {
                        const pdo = std.mem.readInt(u32, pdo_buf[1..5], .little);
                        const v_mv: u32 = ((pdo >> 10) & 0x3FF) * 50;
                        const i_ma: u32 = (pdo & 0x3FF) * 10;
                        const mw: u32 = (v_mv * i_ma) / 1000;
                        if (out.pd_mv == null or mw > best_mw) {
                            best_mw = mw;
                            out.pd_mv = @intCast(@min(v_mv, std.math.maxInt(u16)));
                            out.pd_ma = @intCast(@min(i_ma, std.math.maxInt(u16)));
                            out.pd_watts = @intCast(@min(mw / 1000, std.math.maxInt(u16)));
                        }
                        const port_wet = if (port.is_port_b) out.pd_wet_port_b else out.pd_wet_port_a;
                        if (port_conn and !out.pd_wet_fault and !port_wet and v_mv >= 9000 and mw >= 20_000) {
                            out.pd_desktop_ready = true;
                        }
                    }
                } else |_| {}
            }
        }

        // 4. BQ25798 @ 0x6B via TPS25751S 0x20 I2Cr 4CC proxy
        var proxy = bsp_bindings.Tps25751ProxyI2cBus.init(&pwr_bus);
        var chg_st1: [1]u8 = .{0};
        if (proxy.writeRead(i2c.addr.bq25798, &.{0x1C}, &chg_st1)) |_| {
            const raw_phase: u3 = @truncate(chg_st1[0] >> 5);
            out.charge_phase = switch (raw_phase) {
                0 => .not_charging,
                1 => .trickle,
                2 => .precharge,
                3 => .fast_charge,
                4 => .taper,
                6 => .topoff,
                7 => .charge_done,
                else => .fault,
            };
        } else |_| {}
        var chg_flt: [1]u8 = .{0};
        if (proxy.writeRead(i2c.addr.bq25798, &.{0x20}, &chg_flt)) |_| {
            out.charger_fault_bits = chg_flt[0];
            if (chg_flt[0] != 0) out.charge_phase = .fault;
        } else |_| {}
    }

    // 5. TPS651851 @ 0x68 (RIIC2 / I2C_PWR, gated by PERIPH_5V_EN and EPD_WAKEUP).
    // Trigger TMST1 (0x0D) bit 7 (READ_THERM=1) and poll CONV_END (bit 5) before reading TMST_VALUE (0x00).
    const epd_wake = bsp_bindings.HardwareGpioPin.init(mmio, gpio.epd.wakeup);
    if (epd_wake.readHigh()) {
        if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |disp_bus_init| {
            var disp_bus = disp_bus_init;
            if (disp_bus.write(i2c.addr.tps651851, &.{ 0x0D, 0x80 })) |_| {
                for (0..16) |_| {
                    var tmst1: [1]u8 = .{0};
                    disp_bus.writeRead(i2c.addr.tps651851, &.{0x0D}, &tmst1) catch break;
                    if ((tmst1[0] & 0x20) != 0) break;
                }
                var tmst: [1]u8 = .{0};
                if (disp_bus.writeRead(i2c.addr.tps651851, &.{0x00}, &tmst)) |_| {
                    const temp_c: i8 = @bitCast(tmst[0]);
                    out.epd_pmic_temp_dc = @as(i16, temp_c) * 10;
                } else |_| {}
            } else |_| {}
        }
    }

    return out;
}

/// BQ25798 (0x6B via TPS25751S 0x20 I2Cw/I2Cr proxy) register addresses.
pub const bq25798_reg = struct {
    pub const vsysmin: u8 = 0x00;
    pub const vreg_hi: u8 = 0x01;
    pub const vreg_lo: u8 = 0x02;
    pub const ichg_hi: u8 = 0x03;
    pub const ichg_lo: u8 = 0x04;
    pub const iindpm_hi: u8 = 0x06;
    pub const iindpm_lo: u8 = 0x07;
    pub const charger_ctrl0: u8 = 0x0F;
    pub const charger_ctrl1: u8 = 0x10;
    pub const ctrl0_en_chg_bit: u8 = 1 << 5;
    pub const ctrl1_wdt_mask: u8 = 0x07;
    pub const ctrl1_wdt_disable_val: u8 = 0x80; // WATCHDOG=000 (disabled)
};

pub const ChargeCareMode = enum(u8) {
    full_100 = 0, // 8400 mV (4.20 V/cell)
    longevity_80 = 1, // 8000 mV (4.00 V/cell), stop >=80%, resume <=75%
    desk_bypass_60 = 2, // 7800 mV (3.90 V/cell), NVDC bypass >=60%, resume <=50%

    pub fn targetVregMv(self: ChargeCareMode) u16 {
        return switch (self) {
            .full_100 => 8400,
            .longevity_80 => 8000,
            .desk_bypass_60 => 7800,
        };
    }

    pub fn stopSocPct(self: ChargeCareMode) u8 {
        return switch (self) {
            .full_100 => 100,
            .longevity_80 => 80,
            .desk_bypass_60 => 60,
        };
    }

    pub fn resumeSocPct(self: ChargeCareMode) u8 {
        return switch (self) {
            .full_100 => 100,
            .longevity_80 => 75,
            .desk_bypass_60 => 50,
        };
    }
};

pub const Bq25798BootConfig = struct {
    vsysmin_mv: u16 = 7000, // 2S LiPo minimum VSYS
    vreg_mv: u16 = 8400,
    ichg_ma: u16 = 1500,
    iindpm_ma: u16 = 3000,
    charge_enabled: bool = true,
};

fn encodeVsysMinReg(mv: u16) u8 {
    const clamped = std.math.clamp(mv, 2500, 16000);
    return @intCast((clamped - 2500) / 250);
}

/// Programs BQ25798 boot defaults (`VSYSMIN` for 2S, `VREG`, `ICHG`, `IINDPM`,
/// `WATCHDOG=000`, and `EN_CHG`) via TPS25751S 0x20 I2Cw proxy, plus hardware
/// `CHG_CE_N` (`P308`, active-LOW).
pub fn initBq25798(mmio: hal_mmio.MmioBus, cfg: Bq25798BootConfig) bool {
    var ce_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.chg_ce_n);
    // Active-low CHG_CE_N: HIGH disables charging (pure NVDC bypass), LOW enables charging.
    ce_n.writeHigh(!cfg.charge_enabled);
    mmio.barrier();

    var pwr_bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return false;
    var proxy = bsp_bindings.Tps25751ProxyI2cBus.init(&pwr_bus);

    const vreg_code: u16 = std.math.clamp(cfg.vreg_mv, 6000, 8400) / 10;
    const ichg_code: u16 = std.math.clamp(cfg.ichg_ma, 50, 2000) / 10;
    const iindpm_code: u16 = std.math.clamp(cfg.iindpm_ma, 100, 3300) / 10;
    const ctrl0_val: u8 = if (cfg.charge_enabled) (0x82 | bq25798_reg.ctrl0_en_chg_bit) else 0x82;

    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.charger_ctrl1, bq25798_reg.ctrl1_wdt_disable_val }) catch return false;
    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.vsysmin, encodeVsysMinReg(cfg.vsysmin_mv) }) catch return false;
    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.vreg_hi, @truncate(vreg_code >> 8), @truncate(vreg_code) }) catch return false;
    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.ichg_hi, @truncate(ichg_code >> 8), @truncate(ichg_code) }) catch return false;
    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.iindpm_hi, @truncate(iindpm_code >> 8), @truncate(iindpm_code) }) catch return false;
    proxy.write(i2c.addr.bq25798, &.{ bq25798_reg.charger_ctrl0, ctrl0_val }) catch return false;
    return true;
}

/// Stateful BQ25798 charge-care & NVDC desktop bypass controller with SoC & thermal
/// hysteresis so 80% longevity / 60% desk bypass persist across reboots and VBUS re-plugs.
pub const Bq25798CareController = struct {
    mode: ChargeCareMode = .full_100,
    bypass_active: bool = false,
    thermal_paused: bool = false,
    last_vreg_mv: u16 = 0,
    last_ichg_ma: u16 = 0,
    last_charge_en: ?bool = null,

    pub fn setMode(self: *Bq25798CareController, next: ChargeCareMode) void {
        if (self.mode != next) {
            self.mode = next;
            if (next == .full_100) self.bypass_active = false;
            self.last_charge_en = null; // force resync
        }
    }

    pub fn computePolicy(
        self: *Bq25798CareController,
        soc_pct: ?u8,
        board_temp_dc: ?i16,
        desktop_hv_active: bool,
    ) Bq25798BootConfig {
        if (board_temp_dc) |tdc| {
            if (tdc >= 450) {
                self.thermal_paused = true;
            } else if (tdc <= 420) {
                self.thermal_paused = false;
            }
        }
        if (self.mode != .full_100) {
            if (soc_pct) |soc| {
                if (soc >= self.mode.stopSocPct()) {
                    self.bypass_active = true;
                } else if (soc <= self.mode.resumeSocPct()) {
                    self.bypass_active = false;
                }
            }
        } else {
            self.bypass_active = false;
        }
        const charge_en = !self.bypass_active and !self.thermal_paused;
        const ichg: u16 = if (!charge_en) 0 else if (desktop_hv_active) 500 else if (self.mode == .desk_bypass_60) 500 else 1500;
        return .{
            .vsysmin_mv = 7000,
            .vreg_mv = self.mode.targetVregMv(),
            .ichg_ma = if (ichg == 0) 50 else ichg,
            .iindpm_ma = 3000,
            .charge_enabled = charge_en,
        };
    }

    pub fn apply(
        self: *Bq25798CareController,
        mmio: hal_mmio.MmioBus,
        soc_pct: ?u8,
        board_temp_dc: ?i16,
        desktop_hv_active: bool,
        force: bool,
    ) bool {
        const cfg = self.computePolicy(soc_pct, board_temp_dc, desktop_hv_active);
        if (!force and self.last_charge_en != null and
            self.last_charge_en.? == cfg.charge_enabled and
            self.last_vreg_mv == cfg.vreg_mv and
            self.last_ichg_ma == cfg.ichg_ma)
        {
            return true;
        }
        if (!initBq25798(mmio, cfg)) return false;
        self.last_vreg_mv = cfg.vreg_mv;
        self.last_ichg_ma = cfg.ichg_ma;
        self.last_charge_en = cfg.charge_enabled;
        return true;
    }
};

test "TMP1075 and MAX17261 register decoders match exact silicon math" {
    // TMP1075: 34.0 C = 544 counts -> 544 << 4 = 0x2200 -> 340 deci-C
    try std.testing.expectEqual(@as(i16, 340), decodeTmp1075DeciC(.{ 0x22, 0x00 }));
    // TMP1075: 42.5 C = 680 counts -> 680 << 4 = 0x2A80 -> 425 deci-C
    try std.testing.expectEqual(@as(i16, 425), decodeTmp1075DeciC(.{ 0x2A, 0x80 }));
    // TMP1075: -10.0 C = -160 counts -> (-160 << 4) = 0xF600 -> -100 deci-C
    try std.testing.expectEqual(@as(i16, -100), decodeTmp1075DeciC(.{ 0xF6, 0x00 }));

    // MAX17261 VCell: 3900 mV -> raw = (3900 * 1000 * 8) / 625 = 49920 (0xC300)
    var v_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &v_le, 49920, .little);
    try std.testing.expectEqual(@as(u16, 3900), decodeMax17261CellMv(v_le));

    // MAX17261 Current: -280 mA -> raw = (-280 * 64) / 10 = -1792
    var c_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &c_le, @bitCast(@as(i16, -1792)), .little);
    try std.testing.expectEqual(@as(i16, -280), decodeMax17261CurrentMa(c_le));

    // MAX17261 Temp: 26.0 C -> raw = 26 * 256 = 6656
    var t_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &t_le, 6656, .little);
    try std.testing.expectEqual(@as(i16, 260), decodeMax17261TempDeciC(t_le));
}

test "HardwareTelemetry defaults strictly honest (all null until polled)" {
    const empty = HardwareTelemetry{};
    try std.testing.expectEqual(@as(u8, 0), empty.validMask());
    try std.testing.expectEqual(@as(?i16, null), empty.amp_temp_dc);
    try std.testing.expectEqual(@as(?u8, null), empty.soc_pct);
    try std.testing.expectEqual(@as(?u16, null), empty.pack_mv);
    try std.testing.expectEqual(@as(?i16, null), empty.peakTempDc());
    try std.testing.expect(!empty.pd_desktop_ready);
    try std.testing.expect(!empty.isCharging());
}

test "pollHardware reads real wet-port GPIOs, polls Port B 0x21, and triggers TPS651851 TMST1 before TMST_VALUE" {
    const TelemetryMock = struct {
        port_in: [16]u32 = @splat(0),
        active_addr: u7 = 0,
        reg_ptr: u8 = 0,
        tx_idx: usize = 0,
        rx_stage: [8]u8 = @splat(0),
        rx_pos: usize = 0,
        rx_primed: bool = false,
        tmst1_triggered: bool = false,
        port_b_polled: bool = false,
        port_a_status_word: u32 = 0x0000_0400, // reserved bit 10 set -> MUST be ignored!
        port_b_status_word: u32 = 0x0000_0001, // Port B connected
        port_b_pdo: u32 = ((15_000 / 50) << 10) | (3_000 / 10), // 15V/3A = 45W

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn setPin(self: *@This(), sig: gpio.Signal, high: bool) void {
            const bit: u32 = @as(u32, 1) << sig.port.pin;
            if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2) return 0;
            if (off == hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre | (1 << 6) | (1 << 5);
            if (off == hal_mmio.riic.off_icdrr) {
                if (!s.rx_primed) {
                    s.rx_primed = true;
                    return 0;
                }
                const b = if (s.rx_pos < s.rx_stage.len) s.rx_stage[s.rx_pos] else 0;
                s.rx_pos += 1;
                return b;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2 and (val & (hal_mmio.riic.iccr2_st | hal_mmio.riic.iccr2_rs)) != 0) {
                s.tx_idx = 0;
                s.rx_pos = 0;
                s.rx_primed = false;
                return;
            }
            if (off == hal_mmio.riic.off_icdrt) {
                if (s.tx_idx == 0) {
                    s.active_addr = @truncate(val >> 1);
                    if ((val & 1) != 0) s.stageRead();
                } else if (s.tx_idx == 1) {
                    s.reg_ptr = val;
                } else if (s.tx_idx == 2) {
                    if (s.active_addr == i2c.addr.tps651851 and s.reg_ptr == 0x0D and (val & 0x80) != 0) {
                        s.tmst1_triggered = true;
                    }
                }
                s.tx_idx += 1;
            }
        }
        fn stageRead(s: *@This()) void {
            s.rx_stage = @splat(0);
            if (s.active_addr == i2c.addr.tps25751_port_a and s.reg_ptr == 0x1A) {
                s.rx_stage[0] = 4;
                std.mem.writeInt(u32, s.rx_stage[1..5], s.port_a_status_word, .little);
            } else if (s.active_addr == i2c.addr.tps25751_port_b and s.reg_ptr == 0x1A) {
                s.port_b_polled = true;
                s.rx_stage[0] = 4;
                std.mem.writeInt(u32, s.rx_stage[1..5], s.port_b_status_word, .little);
            } else if (s.active_addr == i2c.addr.tps25751_port_b and s.reg_ptr == 0x34) {
                s.rx_stage[0] = 4;
                std.mem.writeInt(u32, s.rx_stage[1..5], s.port_b_pdo, .little);
            } else if (s.active_addr == i2c.addr.tps25751_port_a and s.reg_ptr == 0x08) {
                s.rx_stage[0] = 4;
            } else if (s.active_addr == i2c.addr.tps25751_port_a and s.reg_ptr == 0x09) {
                s.rx_stage[0] = 2;
                s.rx_stage[1] = 0x00;
                s.rx_stage[2] = 0x00;
            } else if (s.active_addr == i2c.addr.tps651851 and s.reg_ptr == 0x0D) {
                s.rx_stage[0] = if (s.tmst1_triggered) 0x20 else 0x00;
            } else if (s.active_addr == i2c.addr.tps651851 and s.reg_ptr == 0x00) {
                s.rx_stage[0] = if (s.tmst1_triggered) 29 else 0;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const bank = (addr - hal_mmio.port_io.port0_base) / hal_mmio.port_io.port_stride;
                return s.port_in[bank];
            }
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var hw: TelemetryMock = .{};
    hw.setPin(gpio.audio.therm_alert_n, true);
    hw.setPin(gpio.power.wet_port_fault_n, true);
    hw.setPin(gpio.power.wet_port_b_fault_n, true);
    hw.setPin(gpio.power.periph_5v_en, true);
    hw.setPin(gpio.epd.wakeup, true);

    const t_dry = pollHardware(hw.bus());
    // Reserved STATUS[10] on Port A must NOT set pd_wet_fault when both hardware wet pins are HIGH.
    try std.testing.expect(!t_dry.pd_wet_fault);
    try std.testing.expect(hw.port_b_polled);
    try std.testing.expect(t_dry.pd_b_connected);
    try std.testing.expect(t_dry.pd_desktop_ready);
    try std.testing.expectEqual(@as(?u16, 45), t_dry.pd_watts);
    // TPS651851 TMST1 bit 7 must have been written before reading TMST_VALUE.
    try std.testing.expect(hw.tmst1_triggered);
    try std.testing.expectEqual(@as(?i16, 290), t_dry.epd_pmic_temp_dc);

    // Sub-20 W contracts (e.g. 9V/2A = 18 W) must NOT unlock pd_desktop_ready (20 W safety gate).
    hw.port_b_pdo = ((9_000 / 50) << 10) | (2_000 / 10);
    const t_18w = pollHardware(hw.bus());
    try std.testing.expectEqual(@as(?u16, 18), t_18w.pd_watts);
    try std.testing.expect(!t_18w.pd_desktop_ready);
    // Exact 20 W contract (20V/1A) unlocks pd_desktop_ready when dry.
    hw.port_b_pdo = ((20_000 / 50) << 10) | (1_000 / 10);
    const t_20w = pollHardware(hw.bus());
    try std.testing.expectEqual(@as(?u16, 20), t_20w.pd_watts);
    try std.testing.expect(t_20w.pd_desktop_ready);

    // Asserting WET_PORT_B_FAULT_N (PC12) LOW trips wet fault and locks out desktop mode.
    hw.setPin(gpio.power.wet_port_b_fault_n, false);
    const t_wet = pollHardware(hw.bus());
    try std.testing.expect(t_wet.pd_wet_port_b);
    try std.testing.expect(t_wet.pd_wet_fault);
    try std.testing.expect(!t_wet.pd_desktop_ready);
}

test "writeToIpcBridge publishes even/odd seqlock with barriers bracketing payload writes" {
    const Op = struct { is_barrier: bool = false, addr: usize = 0, val: u32 = 0 };
    const TraceBus = struct {
        ops: [32]Op = @splat(.{}),
        count: usize = 0,
        mem: [8]u32 = @splat(0),

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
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
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.count < self.ops.len) {
                self.ops[self.count] = .{ .is_barrier = false, .addr = addr, .val = val };
                self.count += 1;
            }
            const base = ipc_layout.mailbox_header.base + ipc_layout.telemetry_bridge_offset;
            if (addr >= base and addr < base + 32) {
                self.mem[(addr - base) / 4] = val;
            }
        }
        fn bar(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.count < self.ops.len) {
                self.ops[self.count] = .{ .is_barrier = true };
                self.count += 1;
            }
        }
    };

    const base = ipc_layout.mailbox_header.base + ipc_layout.telemetry_bridge_offset;
    var trace: TraceBus = .{};
    const tel: HardwareTelemetry = .{
        .soc_pct = 77,
        .pd_desktop_ready = true,
        .therm_alert_active = false,
        .amp_temp_dc = 365,
        .pack_mv = 7950,
        .pd_watts = 45,
        .charge_phase = .fast_charge,
    };
    tel.writeToIpcBridge(trace.bus(), 3);

    // Exact seqlock sequence: odd seq (5), barrier, magic + words 2..7, barrier, even seq (6), barrier.
    try std.testing.expectEqual(@as(usize, 12), trace.count);
    try std.testing.expect(!trace.ops[0].is_barrier);
    try std.testing.expectEqual(base + 4, trace.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 5), trace.ops[0].val);
    try std.testing.expect(trace.ops[1].is_barrier);
    try std.testing.expectEqual(base + 0, trace.ops[2].addr);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, trace.ops[2].val);
    for (2..8) |w_idx| {
        try std.testing.expectEqual(base + w_idx * 4, trace.ops[1 + w_idx].addr);
    }
    try std.testing.expect(trace.ops[9].is_barrier);
    try std.testing.expect(!trace.ops[10].is_barrier);
    try std.testing.expectEqual(base + 4, trace.ops[10].addr);
    try std.testing.expectEqual(@as(u32, 6), trace.ops[10].val);
    try std.testing.expect(trace.ops[11].is_barrier);

    const snap: *const ipc_layout.TelemetryIpcBridge = @ptrCast(@alignCast(&trace.mem));
    try std.testing.expectEqual(ipc_layout.mailbox_magic, snap.magic);
    try std.testing.expectEqual(@as(u32, 6), snap.seq);
    try std.testing.expectEqual(@as(u8, 77), snap.soc_pct);
    try std.testing.expectEqual(@as(u8, 1), snap.pd_desktop_capable);
    try std.testing.expectEqual(@as(i16, 365), snap.amp_temp_dc);
    try std.testing.expectEqual(@as(u16, 45), snap.pd_watts);
}

test "BQ25798 boot init and CareController enforce 80% (8000 mV) / 60% NVDC bypass with hysteresis and CHG_CE_N" {
    const BqMock = struct {
        port_out: [16]u32 = @splat(0),
        writes: u32 = 0,
        last_vreg_hi: u8 = 0,
        last_vreg_lo: u8 = 0,
        last_ctrl0: u8 = 0,
        last_ctrl1: u8 = 0,
        tx_buf: [16]u8 = @splat(0),
        tx_len: usize = 0,
        rx_stage: [8]u8 = @splat(0),
        rx_pos: usize = 0,
        rx_primed: bool = false,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn pinOutHigh(self: *const @This(), sig: gpio.Signal) bool {
            return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2) return 0;
            if (off == hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre | (1 << 6) | (1 << 5) | hal_mmio.riic.icsr2_stop;
            if (off == hal_mmio.riic.off_icdrr) {
                if (!s.rx_primed) {
                    s.rx_primed = true;
                    return 0;
                }
                const b = if (s.rx_pos < s.rx_stage.len) s.rx_stage[s.rx_pos] else 0;
                s.rx_pos += 1;
                return b;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2 and (val & (hal_mmio.riic.iccr2_st | hal_mmio.riic.iccr2_rs)) != 0) {
                s.tx_len = 0;
                s.rx_pos = 0;
                s.rx_primed = false;
                return;
            }
            if (off == hal_mmio.riic.off_icdrt) {
                if (s.tx_len < s.tx_buf.len) {
                    s.tx_buf[s.tx_len] = val;
                    s.tx_len += 1;
                }
                // TPS25751 I2Cw DATA1 (0x09): [addr_w, 0x09, smb_len, 0x6B, write_len, reg, d0, d1...]
                if (s.tx_len >= 7 and s.tx_buf[1] == 0x09 and s.tx_buf[3] == i2c.addr.bq25798) {
                    const bq_reg = s.tx_buf[5];
                    if (bq_reg == bq25798_reg.charger_ctrl0) s.last_ctrl0 = s.tx_buf[6];
                    if (bq_reg == bq25798_reg.charger_ctrl1) s.last_ctrl1 = s.tx_buf[6];
                    if (bq_reg == bq25798_reg.vreg_hi and s.tx_len >= 8) {
                        s.last_vreg_hi = s.tx_buf[6];
                        s.last_vreg_lo = s.tx_buf[7];
                    }
                    s.writes += 1;
                }
                // Prepare clean completion read for CMD1 (0x08 -> all zero) & DATA1 (0x09 -> status 0).
                s.rx_stage = @splat(0);
                s.rx_stage[0] = 4;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const bank = (addr - hal_mmio.port_io.port0_base) / hal_mmio.port_io.port_stride;
                const off = (addr - hal_mmio.port_io.port0_base) % hal_mmio.port_io.port_stride;
                if (off == hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var mk = BqMock{};
    var care = Bq25798CareController{};
    care.setMode(.longevity_80);

    // At 78% SoC: charging enabled, VREG = 8000 mV (code 800 = 0x0320), CHG_CE_N = LOW, WDT disabled.
    try std.testing.expect(care.apply(mk.bus(), 78, 320, false, true));
    try std.testing.expect(!care.bypass_active);
    try std.testing.expect(!mk.pinOutHigh(gpio.power.chg_ce_n));
    try std.testing.expectEqual(@as(u16, 800), (@as(u16, mk.last_vreg_hi) << 8) | mk.last_vreg_lo);
    try std.testing.expectEqual(@as(u8, 0), mk.last_ctrl1 & bq25798_reg.ctrl1_wdt_mask);
    try std.testing.expect((mk.last_ctrl0 & bq25798_reg.ctrl0_en_chg_bit) != 0);

    // Hit 80% SoC -> engages NVDC bypass (CHG_CE_N = HIGH, EN_CHG = 0).
    try std.testing.expect(care.apply(mk.bus(), 80, 320, false, false));
    try std.testing.expect(care.bypass_active);
    try std.testing.expect(mk.pinOutHigh(gpio.power.chg_ce_n));
    try std.testing.expectEqual(@as(u8, 0), mk.last_ctrl0 & bq25798_reg.ctrl0_en_chg_bit);

    // Hysteresis: 77% stays in bypass until <= 75%.
    try std.testing.expect(care.apply(mk.bus(), 77, 320, false, false));
    try std.testing.expect(care.bypass_active);
    try std.testing.expect(care.apply(mk.bus(), 75, 320, false, false));
    try std.testing.expect(!care.bypass_active);
    try std.testing.expect(!mk.pinOutHigh(gpio.power.chg_ce_n));

    // Thermal >= 45 C pauses charging cleanly via CHG_CE_N=HIGH until <= 42 C.
    try std.testing.expect(care.apply(mk.bus(), 60, 450, true, false));
    try std.testing.expect(care.thermal_paused);
    try std.testing.expect(mk.pinOutHigh(gpio.power.chg_ce_n));
    try std.testing.expect(care.apply(mk.bus(), 60, 430, true, false));
    try std.testing.expect(care.thermal_paused);
    try std.testing.expect(care.apply(mk.bus(), 60, 420, true, false));
    try std.testing.expect(!care.thermal_paused);
}

test "MAX17261 TTF (0x20), Cycles (0x17), effectiveEtaMin, and TelemetryFilter prevent fake 0% NACK glitches" {
    // 640 counts * 5.625 s = 3600 s = 60 min; 0xFFFF = invalid (null).
    var ttf_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &ttf_le, 640, .little);
    try std.testing.expectEqual(@as(?u16, 60), decodeMax17261TimeMin(ttf_le));
    try std.testing.expectEqual(@as(?u16, null), decodeMax17261TimeMin(.{ 0xFF, 0xFF }));

    // Cycles: 4250 = 42.50 full cycles -> 42.
    var cyc_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &cyc_le, 4250, .little);
    try std.testing.expectEqual(@as(u16, 42), decodeMax17261Cycles(cyc_le));

    // effectiveEtaMin selects ttf_min while charging and tte_min while discharging.
    var tel: HardwareTelemetry = .{
        .soc_pct = 62,
        .pack_mv = 7900,
        .tte_min = 480,
        .ttf_min = 45,
        .charge_phase = .fast_charge,
    };
    try std.testing.expectEqual(@as(?u16, 45), tel.effectiveEtaMin());
    tel.charge_phase = .not_charging;
    try std.testing.expectEqual(@as(?u16, 480), tel.effectiveEtaMin());

    // TelemetryFilter holds last known-good SoC across transient NACKs (up to 3 polls)
    // and reverts to honest null on sustained disconnect.
    var filt: TelemetryFilter = .{};
    const g1 = filt.apply(tel);
    try std.testing.expectEqual(@as(?u8, 62), g1.soc_pct);
    const nack_raw: HardwareTelemetry = .{};
    for (0..3) |_| {
        const held = filt.apply(nack_raw);
        try std.testing.expectEqual(@as(?u8, 62), held.soc_pct);
        try std.testing.expectEqual(@as(?u16, 7900), held.pack_mv);
    }
    const expired = filt.apply(nack_raw);
    try std.testing.expectEqual(@as(?u8, null), expired.soc_pct);
    try std.testing.expectEqual(@as(?u16, null), expired.pack_mv);
}
