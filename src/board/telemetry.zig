//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding live hardware telemetry poller over RA8P1 `RIIC2` (`I2C_PWR`),
//! `RIIC1` (`I2C_DISP`), and GPIO fault pins (`P108` `AUDIO_THERM_ALERT_N`).
//!
//! Never fabricates default sensor values: every reading is optional (`?T = null`)
//! until an actual I2C transfer succeeds with valid data.

const std = @import("std");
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
    // TMP1075 @ 0x49 (RIIC2) + P108 AUDIO_THERM_ALERT_N
    amp_temp_dc: ?i16 = null,
    therm_alert_active: bool = false,

    // MAX17261 @ 0x36 (RIIC2, 2S fuel gauge)
    soc_pct: ?u8 = null,
    pack_mv: ?u16 = null,
    current_ma: ?i16 = null,
    battery_temp_dc: ?i16 = null,
    health_pct: ?u8 = null,
    tte_min: ?u16 = null,

    // TPS25751S @ 0x20 Port A (RIIC2, USB-C PD)
    pd_polled: bool = false,
    pd_connected: bool = false,
    pd_wet_fault: bool = false,
    pd_mv: ?u16 = null,
    pd_ma: ?u16 = null,
    pd_watts: ?u16 = null,
    pd_desktop_ready: bool = false,

    // BQ25798 @ 0x6B via TPS25751S 0x20 I2Cr 4CC proxy
    charge_phase: ?ChargePhase = null,
    charger_fault_bits: ?u8 = null,

    // TPS651851 @ 0x68 (RIIC1, when PERIPH_5V_EN & EPD_WAKEUP high)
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
        const bridge: ipc_layout.TelemetryIpcBridge = .{
            .magic = ipc_layout.mailbox_magic,
            .seq = seq,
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
        for (words, 0..) |w, idx| {
            mmio.write32(base + idx * 4, w);
        }
        mmio.barrier();
    }
};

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

fn readLe16(bus: *bsp_bindings.HardwareRiicBus, addr: u7, reg: u8) ?[2]u8 {
    var buf: [2]u8 = @splat(0);
    bus.writeRead(addr, &.{reg}, &buf) catch return null;
    return buf;
}

/// Poll all available live board sensors (`TMP1075`, `MAX17261`, `TPS25751S`,
/// `BQ25798` via `I2Cr` proxy, and `TPS651851`) with zero fabricated defaults.
pub fn pollHardware(mmio: hal_mmio.MmioBus) HardwareTelemetry {
    var out: HardwareTelemetry = .{};

    // Hardware comparator pin: active-low AUDIO_THERM_ALERT_N (P108).
    const therm_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.therm_alert_n);
    out.therm_alert_active = !therm_pin.readHigh();

    if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |pwr_bus_init| {
        var pwr_bus = pwr_bus_init;

        // 1. TMP1075 @ 0x49 (audio hot-zone temp)
        if (readLe16(&pwr_bus, i2c.addr.tmp1075, 0x00)) |tb| {
            out.amp_temp_dc = decodeTmp1075DeciC(tb);
        }

        // 2. MAX17261 @ 0x36 (2S fuel gauge)
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x06)) |sb| {
            const raw = std.mem.readInt(u16, &sb, .little);
            out.soc_pct = @min(@as(u8, @truncate(raw >> 8)), 100);
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x09)) |vb| {
            out.pack_mv = decodeMax17261CellMv(vb) *| 2;
        }
        if (readLe16(&pwr_bus, i2c.addr.max17261, 0x0A)) |cb| {
            out.current_ma = decodeMax17261CurrentMa(cb);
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
            const tte_raw: u32 = std.mem.readInt(u16, &tte_b, .little);
            if (tte_raw != 0xFFFF) {
                out.tte_min = @intCast(@min((tte_raw * 5625) / 60_000, std.math.maxInt(u16)));
            }
        }

        // 3. TPS25751S @ 0x20 Port A (USB-C PD status & active contract PDO)
        var st_buf: [5]u8 = @splat(0);
        if (pwr_bus.writeRead(i2c.addr.tps25751_port_a, &.{0x1A}, &st_buf)) |_| {
            if (st_buf[0] >= 4) {
                out.pd_polled = true;
                const st_word = std.mem.readInt(u32, st_buf[1..5], .little);
                out.pd_connected = (st_word & 0x0000_0001) != 0;
                out.pd_wet_fault = (st_word & 0x0000_0400) != 0;
            }
        } else |_| {}

        var pdo_buf: [5]u8 = @splat(0);
        if (out.pd_polled) {
            if (pwr_bus.writeRead(i2c.addr.tps25751_port_a, &.{0x34}, &pdo_buf)) |_| {
                if (pdo_buf[0] >= 4) {
                    const pdo = std.mem.readInt(u32, pdo_buf[1..5], .little);
                    const v_mv: u32 = ((pdo >> 10) & 0x3FF) * 50;
                    const i_ma: u32 = (pdo & 0x3FF) * 10;
                    const mw: u32 = (v_mv * i_ma) / 1000;
                    out.pd_mv = @intCast(@min(v_mv, std.math.maxInt(u16)));
                    out.pd_ma = @intCast(@min(i_ma, std.math.maxInt(u16)));
                    out.pd_watts = @intCast(@min(mw / 1000, std.math.maxInt(u16)));
                    out.pd_desktop_ready = out.pd_connected and !out.pd_wet_fault and v_mv >= 9000 and mw >= 15_000;
                }
            } else |_| {}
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

    // 5. TPS651851 @ 0x68 (RIIC1 / I2C_DISP, gated by PERIPH_5V_EN and EPD_WAKEUP)
    const epd_wake = bsp_bindings.HardwareGpioPin.init(mmio, gpio.epd.wakeup);
    if (epd_wake.readHigh()) {
        if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |disp_bus_init| {
            var disp_bus = disp_bus_init;
            var tmst: [1]u8 = .{0};
            if (disp_bus.writeRead(i2c.addr.tps651851, &.{0x00}, &tmst)) |_| {
                const temp_c: i8 = @bitCast(tmst[0]);
                out.epd_pmic_temp_dc = @as(i16, temp_c) * 10;
            } else |_| {}
        }
    }

    return out;
}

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
