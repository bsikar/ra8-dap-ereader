//! Maxim MAX17261METD+T virtual 2S ModelGauge m5 EZ Fuel Gauge (`I2C_PWR`
//! @ 0x36, always-on `2S_PACK_AON`, 10 mOhm sense resistor).
//!
//! 16-bit little-endian I2C register file exposing SoC, per-cell & 2S pack
//! voltage, per-cell delta (`MaxMinVolt` `0x1B`), instantaneous/average current,
//! temperature, TTE/TTF, cycle count (`Cycles` `0x17`), nominal full capacity
//! (`FullCapNom` `0x23` -> `health_pct`), deterministic configurable Coulomb
//! counter integration (`tick(delta_ns)`), alert pin (`GAUGE_ALERT_N`), and
//! J201 3.0 A continuous discharge cap monitoring.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x36;
pub const default_dev_name: u16 = 0x4033;
pub const j201_max_discharge_ma: u16 = 3000;

pub const reg = struct {
    pub const status: u8 = 0x00;
    pub const valrt_th: u8 = 0x01;
    pub const talrt_th: u8 = 0x02;
    pub const salrt_th: u8 = 0x03;
    pub const rep_cap: u8 = 0x05;
    pub const rep_soc: u8 = 0x06;
    pub const temp: u8 = 0x08;
    pub const vcell: u8 = 0x09;
    pub const current: u8 = 0x0A;
    pub const avg_current: u8 = 0x0B;
    pub const full_cap_rep: u8 = 0x10;
    pub const tte: u8 = 0x11;
    pub const cycles: u8 = 0x17;
    pub const design_cap: u8 = 0x18;
    pub const avg_vcell: u8 = 0x19;
    pub const max_min_volt: u8 = 0x1B;
    pub const ttf: u8 = 0x20;
    pub const dev_name: u8 = 0x21;
    pub const full_cap_nom: u8 = 0x23;
};

pub const Telemetry = struct {
    soc_pct: u8,
    pack_mv: u16,
    cell_mv: u16,
    cell1_mv: u16,
    cell2_mv: u16,
    cell_delta_mv: u16,
    current_ma: i16,
    temp_mc: i32,
    remaining_mah: u16,
    full_cap_nom_mah: u16,
    design_cap_mah: u16,
    health_pct: u8,
    cycles: u16,
    alert_active: bool,
    j201_overcurrent: bool,
};

pub const Max17261 = struct {
    soc_pct: u8 = 82,
    soc_frac: u8 = 0,
    pack_mv: u16 = 7800,
    cell_delta_mv: u16 = 12,
    current_ma: i16 = -280,
    temp_mc: i32 = 26_000,
    design_cap_mah: u16 = 3500,
    /// Optional aged nominal full capacity (`FullCapNom` `0x23`). When null,
    /// tracks `design_cap_mah` (100% health).
    full_cap_nom_mah: ?u16 = null,
    /// MAX17261 `Cycles` (`0x17`) register units: 1% of a full cycle per LSB
    /// (`100` counts = 1 complete charge/discharge cycle).
    cycles_centi: u32 = 1200, // 12 full cycles default

    /// Configurable deterministic Coulomb-counter integration in `tick(delta_ns)`.
    coulomb_tick_enabled: bool = false,
    coulomb_time_scale: u32 = 1,
    auto_update_pack_mv: bool = true,
    remaining_uah: u64 = 2_870_000, // 82% of 3500 mAh
    coulomb_rem_mans: i128 = 0,
    discharge_accum_uah: u64 = 0,

    reg_salrt_th: u16 = 0xFF0A,
    reg_valrt_th: u16 = 0xFF96,
    reg_talrt_th: u16 = 0x3C00,
    reg_status: u16 = 0x0000,
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Max17261) bool {
        return true;
    }

    pub fn effectiveFullCapMah(self: *const Max17261) u16 {
        return self.full_cap_nom_mah orelse self.design_cap_mah;
    }

    pub fn healthPct(self: *const Max17261) u8 {
        if (self.design_cap_mah == 0) return 0;
        const eff: u32 = self.effectiveFullCapMah();
        return @intCast(@min((eff * 100) / self.design_cap_mah, 100));
    }

    pub fn cyclesCount(self: *const Max17261) u16 {
        return @intCast(@min(self.cycles_centi / 100, std.math.maxInt(u16)));
    }

    pub fn cell1Mv(self: *const Max17261) u16 {
        const half: u16 = self.pack_mv / 2;
        const delta_hi: u16 = (self.cell_delta_mv + 1) / 2;
        return half +| delta_hi;
    }

    pub fn cell2Mv(self: *const Max17261) u16 {
        const half: u16 = self.pack_mv / 2;
        const delta_lo: u16 = self.cell_delta_mv / 2;
        return half -| delta_lo;
    }

    pub fn setBattery(self: *Max17261, soc_pct: u8, pack_mv: u16, current_ma: i16, temp_mc: i32) void {
        self.soc_pct = @min(soc_pct, 100);
        self.soc_frac = 0;
        self.pack_mv = pack_mv;
        self.current_ma = current_ma;
        self.temp_mc = temp_mc;
        self.remaining_uah = @as(u64, self.effectiveFullCapMah()) * @as(u64, self.soc_pct) * 10;
        self.coulomb_rem_mans = 0;
        self.refreshAlerts();
    }

    pub fn setHealth(self: *Max17261, full_cap_nom_mah: u16, cycles: u16) void {
        self.full_cap_nom_mah = full_cap_nom_mah;
        self.cycles_centi = @as(u32, cycles) * 100;
        const max_uah = @as(u64, full_cap_nom_mah) * 1000;
        self.remaining_uah = @min(self.remaining_uah, max_uah);
    }

    pub fn setCycles(self: *Max17261, cycles: u16) void {
        self.cycles_centi = @as(u32, cycles) * 100;
    }

    pub fn setCellDeltaMv(self: *Max17261, delta_mv: u16) void {
        self.cell_delta_mv = delta_mv;
    }

    pub fn enableCoulombTick(self: *Max17261, enabled: bool, time_scale: u32) void {
        self.coulomb_tick_enabled = enabled;
        self.coulomb_time_scale = @max(time_scale, 1);
        self.remaining_uah = (@as(u64, self.effectiveFullCapMah()) * (@as(u64, @min(self.soc_pct, 100)) * 256 + self.soc_frac) * 10) / 256;
        self.coulomb_rem_mans = 0;
    }

    /// Deterministic integer Coulomb-counter update over `delta_ns`.
    /// Active when `coulomb_tick_enabled` is true; integrates `current_ma`
    /// into `remaining_uah`, updates `soc_pct`/`soc_frac`, optional 2S pack OCV,
    /// `cycles_centi` on discharge, and `GAUGE_ALERT_N`.
    pub fn tick(self: *Max17261, delta_ns: u64) void {
        if (!self.coulomb_tick_enabled or delta_ns == 0 or self.current_ma == 0) return;
        const full_mah = self.effectiveFullCapMah();
        if (full_mah == 0) return;
        const full_uah: u64 = @as(u64, full_mah) * 1000;

        // 1 uAh = 3,600,000,000 mA*ns.
        const mans_per_uah: i128 = 3_600_000_000;
        const scaled_ns: u128 = @as(u128, delta_ns) * @as(u128, @max(self.coulomb_time_scale, 1));
        const delta_mans: i128 = @as(i128, self.current_ma) * @as(i128, @intCast(scaled_ns));
        const total_mans: i128 = self.coulomb_rem_mans + delta_mans;
        const delta_uah: i128 = @divTrunc(total_mans, mans_per_uah);
        self.coulomb_rem_mans = @rem(total_mans, mans_per_uah);

        if (delta_uah == 0) return;

        const prev_uah = self.remaining_uah;
        if (delta_uah > 0) {
            const add_u64: u64 = @intCast(@min(delta_uah, @as(i128, full_uah)));
            self.remaining_uah = @min(prev_uah +| add_u64, full_uah);
        } else {
            const sub_u64: u64 = @intCast(@min(-delta_uah, @as(i128, full_uah)));
            self.remaining_uah = prev_uah -| sub_u64;
            const actual_discharged = prev_uah - self.remaining_uah;
            self.discharge_accum_uah +|= actual_discharged;
            const centi_uah: u64 = @max(full_uah / 100, 1);
            if (self.discharge_accum_uah >= centi_uah) {
                const steps = self.discharge_accum_uah / centi_uah;
                self.cycles_centi +|= @intCast(@min(steps, std.math.maxInt(u32)));
                self.discharge_accum_uah %= centi_uah;
            }
        }

        const soc_256: u64 = (self.remaining_uah * 25_600) / full_uah;
        self.soc_pct = @intCast(@min(soc_256 >> 8, 100));
        self.soc_frac = if (self.soc_pct >= 100) 0 else @truncate(soc_256 & 0xFF);

        if (self.auto_update_pack_mv) {
            // Deterministic 2S LiPo OCV curve: 6000 mV (0%) .. 8200 mV (100%).
            self.pack_mv = @intCast(6000 + ((@as(u64, self.remaining_uah) * 2200) / full_uah));
        }
        self.refreshAlerts();
    }

    pub fn exceedsJ201DischargeLimit(self: *const Max17261) bool {
        return self.current_ma < -@as(i16, @intCast(j201_max_discharge_ma));
    }

    pub fn alertActive(self: *const Max17261) bool {
        const min_soc: u8 = @truncate(self.reg_salrt_th & 0xFF);
        return self.soc_pct < min_soc or (self.reg_status & 0x0400) != 0;
    }

    pub fn alertNPin(self: *const Max17261) bool {
        return !self.alertActive();
    }

    fn refreshAlerts(self: *Max17261) void {
        const min_soc: u8 = @truncate(self.reg_salrt_th & 0xFF);
        if (self.soc_pct < min_soc) {
            self.reg_status |= 0x0400;
        } else {
            self.reg_status &= ~@as(u16, 0x0400);
        }
    }

    pub fn i2cWrite(self: *Max17261, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        if (data.len > 1 and (data.len - 1) % 2 != 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        var off: usize = 1;
        var r = self.reg_ptr;
        while (data.len - off >= 2) : (off += 2) {
            const word: u16 = @as(u16, data[off]) | (@as(u16, data[off + 1]) << 8);
            self.writeWord(r, word);
            r +%= 1;
        }
    }

    pub fn i2cRead(self: *Max17261, out: []u8) i2c.I2cError!usize {
        if (out.len < 2) return error.InvalidLength;
        var offset: usize = 0;
        var r = self.reg_ptr;
        while (out.len - offset >= 2) : (offset += 2) {
            const w = self.readWord(r);
            out[offset] = @truncate(w & 0xFF);
            out[offset + 1] = @truncate(w >> 8);
            r +%= 1;
        }
        return offset;
    }

    fn writeWord(self: *Max17261, addr: u8, val: u16) void {
        switch (addr) {
            reg.status => self.reg_status &= val,
            reg.valrt_th => self.reg_valrt_th = val,
            reg.talrt_th => self.reg_talrt_th = val,
            reg.salrt_th => {
                self.reg_salrt_th = val;
                self.refreshAlerts();
            },
            reg.cycles => self.cycles_centi = val,
            reg.design_cap => self.design_cap_mah = val / 2,
            reg.full_cap_nom => self.full_cap_nom_mah = val / 2,
            else => {},
        }
    }

    fn readWord(self: *const Max17261, addr: u8) u16 {
        const cell_mv: u32 = self.pack_mv / 2;
        const vcell_raw: u16 = @intCast(@min((cell_mv * 1000) * 8 / 625, 0xFFFF));
        const curr_raw_i32: i32 = @divTrunc(@as(i32, self.current_ma) * 64, 10);
        const curr_raw: u16 = @bitCast(@as(i16, @intCast(std.math.clamp(curr_raw_i32, -32768, 32767))));
        const temp_raw_i64: i64 = @divTrunc(@as(i64, self.temp_mc) * 256, 1000);
        const temp_raw: u16 = @bitCast(@as(i16, @intCast(std.math.clamp(temp_raw_i64, -32768, 32767))));
        const full_mah: u16 = self.effectiveFullCapMah();
        const soc: u32 = @min(self.soc_pct, 100);
        const rem_mah: u16 = @intCast((@as(u32, full_mah) * soc) / 100);
        const vmax_byte: u8 = @intCast(@min(self.cell1Mv() / 20, 0xFF));
        const vmin_byte: u8 = @intCast(@min(self.cell2Mv() / 20, 0xFF));

        return switch (addr) {
            reg.status => self.reg_status,
            reg.valrt_th => self.reg_valrt_th,
            reg.talrt_th => self.reg_talrt_th,
            reg.salrt_th => self.reg_salrt_th,
            reg.rep_cap => rem_mah *| 2,
            reg.rep_soc => (@as(u16, self.soc_pct) << 8) | self.soc_frac,
            reg.temp => temp_raw,
            reg.vcell, reg.avg_vcell => vcell_raw,
            reg.current, reg.avg_current => curr_raw,
            reg.full_cap_rep, reg.full_cap_nom => full_mah *| 2,
            reg.cycles => @intCast(@min(self.cycles_centi, std.math.maxInt(u16))),
            reg.design_cap => self.design_cap_mah *| 2,
            reg.max_min_volt => (@as(u16, vmax_byte) << 8) | vmin_byte,
            // MAX17261 TTE/TTF LSB = 5.625 s (3600 s/hr / 5.625 s/LSB = 640 LSB/hr).
            reg.tte => if (self.current_ma < 0)
                @intCast(@min((@as(u32, rem_mah) * 640) / @as(u32, @intCast(-@as(i32, self.current_ma))), 0xFFFF))
            else
                0xFFFF,
            reg.ttf => if (self.current_ma > 0)
                @intCast(@min((@as(u32, full_mah -| rem_mah) * 640) / @as(u32, @intCast(self.current_ma)), 0xFFFF))
            else
                0xFFFF,
            reg.dev_name => default_dev_name,
            else => 0x0000,
        };
    }

    pub fn telemetry(self: *const Max17261) Telemetry {
        const full_mah = self.effectiveFullCapMah();
        return .{
            .soc_pct = self.soc_pct,
            .pack_mv = self.pack_mv,
            .cell_mv = self.pack_mv / 2,
            .cell1_mv = self.cell1Mv(),
            .cell2_mv = self.cell2Mv(),
            .cell_delta_mv = self.cell_delta_mv,
            .current_ma = self.current_ma,
            .temp_mc = self.temp_mc,
            .remaining_mah = @intCast((@as(u32, full_mah) * @min(self.soc_pct, 100)) / 100),
            .full_cap_nom_mah = full_mah,
            .design_cap_mah = self.design_cap_mah,
            .health_pct = self.healthPct(),
            .cycles = self.cyclesCount(),
            .alert_active = self.alertActive(),
            .j201_overcurrent = self.exceedsJ201DischargeLimit(),
        };
    }
};

test "MAX17261 encodes SoC, cell voltage, current, cycles, health, and J201 discharge limit" {
    var fg = Max17261{};
    fg.setBattery(65, 7700, -1200, 28_500);
    fg.setHealth(3150, 42);
    fg.setCellDeltaMv(40);

    var buf: [2]u8 = undefined;
    try fg.i2cWrite(&.{reg.rep_soc});
    _ = try fg.i2cRead(&buf);
    const soc_raw = std.mem.readInt(u16, &buf, .little);
    try std.testing.expectEqual(@as(u8, 65), @as(u8, @truncate(soc_raw >> 8)));

    try fg.i2cWrite(&.{reg.cycles});
    _ = try fg.i2cRead(&buf);
    try std.testing.expectEqual(@as(u16, 4200), std.mem.readInt(u16, &buf, .little));

    try fg.i2cWrite(&.{reg.full_cap_nom});
    _ = try fg.i2cRead(&buf);
    try std.testing.expectEqual(@as(u16, 6300), std.mem.readInt(u16, &buf, .little));

    try fg.i2cWrite(&.{reg.max_min_volt});
    _ = try fg.i2cRead(&buf);
    const mmv = std.mem.readInt(u16, &buf, .little);
    const vmax_mv: u16 = @as(u16, @truncate(mmv >> 8)) * 20;
    const vmin_mv: u16 = @as(u16, @truncate(mmv & 0xFF)) * 20;
    try std.testing.expectEqual(@as(u16, 40), vmax_mv - vmin_mv);

    const t = fg.telemetry();
    try std.testing.expectEqual(@as(u8, 90), t.health_pct);
    try std.testing.expectEqual(@as(u16, 42), t.cycles);
    try std.testing.expectEqual(@as(u16, 40), t.cell_delta_mv);
    try std.testing.expectEqual(@as(u16, 3870), t.cell1_mv);
    try std.testing.expectEqual(@as(u16, 3830), t.cell2_mv);

    try fg.i2cWrite(&.{reg.dev_name});
    _ = try fg.i2cRead(&buf);
    try std.testing.expectEqual(default_dev_name, std.mem.readInt(u16, &buf, .little));

    fg.setBattery(5, 6500, -3400, 32_000);
    try std.testing.expect(!fg.alertNPin());
    try std.testing.expect(fg.exceedsJ201DischargeLimit());

    // Exact 5.625 s/LSB encoding on TTE (0x11) and TTF (0x20):
    // 50% of 2000 mAh = 1000 mAh @ -1000 mA = 1.0 h = 3600 s = 640 LSBs.
    fg.setHealth(2000, 1);
    fg.setBattery(50, 7400, -1000, 25_000);
    try fg.i2cWrite(&.{reg.tte});
    _ = try fg.i2cRead(&buf);
    try std.testing.expectEqual(@as(u16, 640), std.mem.readInt(u16, &buf, .little));
    fg.setBattery(50, 7400, 1000, 25_000);
    try fg.i2cWrite(&.{reg.ttf});
    _ = try fg.i2cRead(&buf);
    try std.testing.expectEqual(@as(u16, 640), std.mem.readInt(u16, &buf, .little));
}

test "MAX17261 tick(delta_ns) deterministically integrates Coulomb drain, charge, cycles, and alerts" {
    var fg = Max17261{};
    fg.setHealth(3500, 10);
    fg.setBattery(50, 7400, -1750, 25_000);

    // Disabled by default -> tick is a no-op.
    fg.tick(3_600_000_000_000);
    try std.testing.expectEqual(@as(u8, 50), fg.soc_pct);

    // Enable Coulomb integration: discharging 1750 mA for 1 hour = 1750 mAh = 50% of 3500 mAh.
    fg.enableCoulombTick(true, 1);
    fg.tick(1_800_000_000_000); // 30 min -> 25% drop -> 25% SoC
    try std.testing.expectEqual(@as(u8, 25), fg.soc_pct);
    try std.testing.expectEqual(@as(u32, 1025), fg.cycles_centi);
    try std.testing.expect(fg.alertNPin());

    // Another 24 minutes (40% of hour = 700 mAh = 20% drop -> 5% SoC < 10% SALRT_TH) trips alert.
    fg.tick(1_440_000_000_000);
    try std.testing.expectEqual(@as(u8, 5), fg.soc_pct);
    try std.testing.expect(!fg.alertNPin());

    // Switch to +1750 mA charge for 30 minutes -> +25% SoC -> 30% SoC, clears low-SoC alert.
    fg.current_ma = 1750;
    fg.tick(1_800_000_000_000);
    try std.testing.expectEqual(@as(u8, 30), fg.soc_pct);
    try std.testing.expect(fg.alertNPin());
}

test "MAX17261 handles minInt(i16) discharge TTE, multi-word writes, odd-length error, and W0C status" {
    var fg = Max17261{};

    fg.setBattery(50, 7400, std.math.minInt(i16), 25_000);
    try std.testing.expect(fg.exceedsJ201DischargeLimit());
    try fg.i2cWrite(&.{reg.tte});
    var tte_buf: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try fg.i2cRead(&tte_buf));

    try fg.i2cWrite(&.{ reg.valrt_th, 0x10, 0xA0, 0x20, 0xB0, 0x55, 0xFF });
    try fg.i2cWrite(&.{reg.valrt_th});
    var th_buf: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), try fg.i2cRead(&th_buf));
    try std.testing.expectEqual(@as(u16, 0xA010), std.mem.readInt(u16, th_buf[0..2], .little));
    try std.testing.expectEqual(@as(u16, 0xB020), std.mem.readInt(u16, th_buf[2..4], .little));
    try std.testing.expectEqual(@as(u16, 0xFF55), std.mem.readInt(u16, th_buf[4..6], .little));

    try std.testing.expect(fg.alertActive());
    try std.testing.expect((fg.reg_status & 0x0400) != 0);
    try fg.i2cWrite(&.{ reg.status, 0xFF, 0xFB });
    try std.testing.expectEqual(@as(u16, 0), fg.reg_status & 0x0400);
    fg.setBattery(90, 8100, -100, 25_000);
    try std.testing.expect(!fg.alertActive());

    try std.testing.expectError(error.InvalidLength, fg.i2cWrite(&.{}));
    try std.testing.expectError(error.InvalidLength, fg.i2cWrite(&.{ reg.valrt_th, 0x11 }));
    var one_byte: [1]u8 = undefined;
    try std.testing.expectError(error.InvalidLength, fg.i2cRead(&one_byte));
    try fg.i2cWrite(&.{0xFE});
    var inv: [2]u8 = undefined;
    _ = try fg.i2cRead(&inv);
    try std.testing.expectEqual(@as(u16, 0x0000), std.mem.readInt(u16, &inv, .little));
}

test "MAX17261 rejects short/odd I2C payloads and clamps out-of-range SoC and capacity" {
    var fg = Max17261{};
    try std.testing.expectError(error.InvalidLength, fg.i2cWrite(&.{}));
    try std.testing.expectError(error.InvalidLength, fg.i2cWrite(&.{ reg.salrt_th, 0x10 }));
    var short_buf: [1]u8 = undefined;
    try std.testing.expectError(error.InvalidLength, fg.i2cRead(&short_buf));

    fg.design_cap_mah = 40_000;
    fg.soc_pct = 255;
    try fg.i2cWrite(&.{reg.rep_cap});
    var buf: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try fg.i2cRead(&buf));
    try std.testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, &buf, .little));
    try std.testing.expectEqual(@as(u16, 40_000), fg.telemetry().remaining_mah);
}
