//! STMicro LIS2DTW12TR virtual 3-axis accelerometer (`I2C_SENS` @ 0x18).
//!
//! Register map and 14-bit signed left-justified little-endian axis encoding
//! byte-identical with `libs/drivers/fw_drv_sensors/src/accel.zig`: `0x44` WHO_AM_I,
//! `CTRL1`/`CTRL2` (`IF_ADD_INC`)/`CTRL3` (`H_LACTIVE`/`LIR`)/`CTRL4_INT1`/
//! `CTRL6` (`FS` 2g/4g/8g/16g), 6-byte burst `OUT_X_L..OUT_Z_H`, hardware
//! `SENS_INT1` (`P306` / IRQ28-DS) interrupt pin modeling, and live
//! `accel.orientation` & `accel.drop` knobs.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x18;
pub const expected_who_am_i: u8 = 0x44;

pub const reg = struct {
    pub const out_t_l: u8 = 0x0D;
    pub const out_t_h: u8 = 0x0E;
    pub const who_am_i: u8 = 0x0F;
    pub const ctrl1: u8 = 0x20;
    pub const ctrl2: u8 = 0x21;
    pub const ctrl3: u8 = 0x22;
    pub const ctrl4_int1: u8 = 0x23;
    pub const ctrl5_int2: u8 = 0x24;
    pub const ctrl6: u8 = 0x25;
    pub const out_t: u8 = 0x26;
    pub const status: u8 = 0x27;
    pub const out_x_l: u8 = 0x28;
    pub const out_x_h: u8 = 0x29;
    pub const out_y_l: u8 = 0x2A;
    pub const out_y_h: u8 = 0x2B;
    pub const out_z_l: u8 = 0x2C;
    pub const out_z_h: u8 = 0x2D;
    pub const wake_up_src: u8 = 0x38;
    pub const sixd_src: u8 = 0x3A;
    pub const all_int_src: u8 = 0x3B;
};

pub const int1_bits = struct {
    pub const drdy: u8 = 1 << 0;
    pub const fth: u8 = 1 << 1;
    pub const diff5: u8 = 1 << 2;
    pub const tap: u8 = 1 << 3;
    pub const ff: u8 = 1 << 4;
    pub const wu: u8 = 1 << 5;
    pub const single_tap: u8 = 1 << 6;
    pub const sixd: u8 = 1 << 7;
};

pub const FullScale = enum(u2) {
    g2 = 0,
    g4 = 1,
    g8 = 2,
    g16 = 3,

    /// Sensitivity in micro-g per 14-bit LSB (matches `fw_drv_sensors.accel`).
    pub fn ugPerLsb(self: FullScale) i32 {
        return switch (self) {
            .g2 => 244,
            .g4 => 488,
            .g8 => 976,
            .g16 => 1952,
        };
    }
};

pub const OrientationPreset = enum(u8) {
    portrait = 0,
    landscape_cw = 1,
    portrait_inv = 2,
    landscape_ccw = 3,
    flat = 4,

    pub fn label(self: OrientationPreset) []const u8 {
        return switch (self) {
            .portrait => "portrait",
            .landscape_cw => "landscape_cw",
            .portrait_inv => "portrait_inv",
            .landscape_ccw => "landscape_ccw",
            .flat => "flat",
        };
    }

    pub fn gravityMg(self: OrientationPreset) struct { x: i32, y: i32, z: i32 } {
        return switch (self) {
            .portrait => .{ .x = 0, .y = 1000, .z = 50 },
            .landscape_cw => .{ .x = 1000, .y = 0, .z = 50 },
            .portrait_inv => .{ .x = 0, .y = -1000, .z = 50 },
            .landscape_ccw => .{ .x = -1000, .y = 0, .z = 50 },
            .flat => .{ .x = 0, .y = 0, .z = 1000 },
        };
    }
};

pub const DropPhase = enum(u8) {
    none = 0,
    freefall = 1,
    impact = 2,

    pub fn label(self: DropPhase) []const u8 {
        return switch (self) {
            .none => "none",
            .freefall => "freefall",
            .impact => "impact",
        };
    }
};

pub const Telemetry = struct {
    x_mg: i32,
    y_mg: i32,
    z_mg: i32,
    orientation: OrientationPreset,
    drop: DropPhase,
    full_scale: FullScale,
    int1_pin: bool,
};

/// Encode milli-g into 14-bit left-justified signed LIS2DTW12 word.
/// Byte-identical to `fw_drv_sensors.accel.encodeAxisRaw`.
pub fn encodeAxisRaw(mg: i32, fs: FullScale) u16 {
    const counts_14: i64 = @divTrunc(@as(i64, mg) * 1000, fs.ugPerLsb());
    const clamped: i16 = @intCast(std.math.clamp(counts_14, -8192, 8191));
    return @bitCast(clamped << 2);
}

/// Decode 14-bit left-justified signed LIS2DTW12 word into milli-g.
pub fn decodeAxisMg(raw: u16, fs: FullScale) i32 {
    const signed: i16 = @bitCast(raw);
    const counts_14: i32 = signed >> 2;
    return @divTrunc(counts_14 * fs.ugPerLsb(), 1000);
}

pub const Lis2dtw12 = struct {
    x_mg: i32 = 0,
    y_mg: i32 = 1000,
    z_mg: i32 = 50,
    temp_mc: i32 = 25_000,
    orientation: OrientationPreset = .portrait,
    drop: DropPhase = .none,

    ctrl1: u8 = 0x44, // 50 Hz, high-performance
    ctrl2: u8 = 0x0C, // BDU + IF_ADD_INC
    ctrl3: u8 = 0x00, // H_LACTIVE=0 (active-high), LIR=0
    ctrl4_int1: u8 = 0x00,
    ctrl5_int2: u8 = 0x00,
    ctrl6: u8 = 0x14, // +/-4g, low-noise
    reg_ptr: u8 = 0,

    drdy_pending: bool = false,
    ff_latched: bool = false,
    wu_latched: bool = false,
    sixd_latched: bool = false,

    pub fn i2cAck(_: *const Lis2dtw12) bool {
        return true;
    }

    pub fn fullScale(self: *const Lis2dtw12) FullScale {
        return @fromBackingInt(@intCast(@as(u2, @truncate((self.ctrl6 >> 4) & 0x03))));
    }

    /// Hardware `SENS_INT1` (`P306` / IRQ28-DS). Active-high by default
    /// (`CTRL3.H_LACTIVE` bit 3 = 0); reflects enabled `CTRL4_INT1` routes
    /// (DRDY, free-fall, wakeup/impact, and 6D orientation change).
    pub fn int1Pin(self: *const Lis2dtw12) bool {
        const active = ((self.ctrl4_int1 & int1_bits.drdy) != 0 and self.drdy_pending) or
            ((self.ctrl4_int1 & int1_bits.ff) != 0 and (self.drop == .freefall or self.ff_latched)) or
            ((self.ctrl4_int1 & int1_bits.wu) != 0 and (self.drop == .impact or self.wu_latched)) or
            ((self.ctrl4_int1 & int1_bits.sixd) != 0 and self.sixd_latched);
        const active_low = (self.ctrl3 & 0x08) != 0;
        return if (active_low) !active else active;
    }

    /// Emulator knob: sets explicit 3-axis acceleration in milli-g.
    pub fn setAxesMg(self: *Lis2dtw12, x_mg: i32, y_mg: i32, z_mg: i32) void {
        self.x_mg = x_mg;
        self.y_mg = y_mg;
        self.z_mg = z_mg;
        if ((self.ctrl1 & 0xF0) != 0) self.drdy_pending = true;
    }

    /// Emulator knob (`accel.orientation`): applies gravity vector for a preset.
    pub fn setOrientation(self: *Lis2dtw12, preset: OrientationPreset) void {
        if (self.orientation != preset) {
            self.sixd_latched = true;
        }
        self.orientation = preset;
        self.drop = .none;
        const g = preset.gravityMg();
        self.x_mg = g.x;
        self.y_mg = g.y;
        self.z_mg = g.z;
        if ((self.ctrl1 & 0xF0) != 0) self.drdy_pending = true;
    }

    /// Emulator knob (`accel.drop`): injects free-fall (<350 mg), high-G impact
    /// (>3500 mg), or restores normal orientation gravity.
    pub fn injectDrop(self: *Lis2dtw12, phase: DropPhase) void {
        self.drop = phase;
        switch (phase) {
            .none => {
                const g = self.orientation.gravityMg();
                self.x_mg = g.x;
                self.y_mg = g.y;
                self.z_mg = g.z;
                if ((self.ctrl3 & 0x10) == 0) {
                    self.ff_latched = false;
                    self.wu_latched = false;
                }
            },
            .freefall => {
                self.x_mg = 30;
                self.y_mg = 40;
                self.z_mg = 20;
                self.ff_latched = true;
            },
            .impact => {
                self.x_mg = 3700;
                self.y_mg = 900;
                self.z_mg = 400;
                self.wu_latched = true;
            },
        }
        if ((self.ctrl1 & 0xF0) != 0) self.drdy_pending = true;
    }

    pub fn clearDrop(self: *Lis2dtw12) void {
        self.ff_latched = false;
        self.wu_latched = false;
        if (self.drop != .none) self.injectDrop(.none);
    }

    fn encodeTemp12(self: *const Lis2dtw12) u16 {
        const delta_mc = self.temp_mc - 25_000;
        const counts: i32 = @divTrunc(delta_mc * 16, 1000);
        const clamped: i16 = @intCast(std.math.clamp(counts, -2048, 2047));
        return @bitCast(clamped << 4);
    }

    fn statusByte(self: *const Lis2dtw12) u8 {
        var st: u8 = 0;
        if ((self.ctrl1 & 0xF0) != 0) st |= 0x01; // DRDY
        if (self.drop == .freefall or self.ff_latched) st |= 0x04; // FF_IA
        if (self.sixd_latched) st |= 0x02; // 6D_IA
        if (self.drop == .impact or self.wu_latched) st |= 0x40; // WU_IA
        return st;
    }

    fn wakeUpSrcByte(self: *const Lis2dtw12) u8 {
        var v: u8 = 0;
        if (self.drop == .freefall or self.ff_latched) v |= 0x20; // FF_IA
        if (self.drop == .impact or self.wu_latched) v |= 0x08 | 0x04; // WU_IA | X_WU
        return v;
    }

    fn sixdSrcByte(self: *const Lis2dtw12) u8 {
        var v: u8 = if (self.sixd_latched) 0x40 else 0x00; // 6D_IA
        v |= switch (self.orientation) {
            .portrait => 0x08, // YH
            .landscape_cw => 0x02, // XH
            .portrait_inv => 0x04, // YL
            .landscape_ccw => 0x01, // XL
            .flat => 0x20, // ZH
        };
        return v;
    }

    fn allIntSrcByte(self: *const Lis2dtw12) u8 {
        var v: u8 = 0;
        if (self.drop == .freefall or self.ff_latched) v |= 0x01; // FF_IA
        if (self.drop == .impact or self.wu_latched) v |= 0x02; // WU_IA
        if (self.sixd_latched) v |= 0x10; // 6D_IA
        return v;
    }

    fn readRegByte(self: *Lis2dtw12, r: u8) u8 {
        const fs = self.fullScale();
        const rx = encodeAxisRaw(self.x_mg, fs);
        const ry = encodeAxisRaw(self.y_mg, fs);
        const rz = encodeAxisRaw(self.z_mg, fs);
        const rt = self.encodeTemp12();
        return switch (r) {
            reg.out_t_l => @truncate(rt),
            reg.out_t_h => @truncate(rt >> 8),
            reg.who_am_i => expected_who_am_i,
            reg.ctrl1 => self.ctrl1,
            reg.ctrl2 => self.ctrl2,
            reg.ctrl3 => self.ctrl3,
            reg.ctrl4_int1 => self.ctrl4_int1,
            reg.ctrl5_int2 => self.ctrl5_int2,
            reg.ctrl6 => self.ctrl6,
            reg.out_t => @truncate(rt >> 8),
            reg.status => self.statusByte(),
            reg.out_x_l => @truncate(rx),
            reg.out_x_h => @truncate(rx >> 8),
            reg.out_y_l => @truncate(ry),
            reg.out_y_h => @truncate(ry >> 8),
            reg.out_z_l => @truncate(rz),
            reg.out_z_h => blk: {
                self.drdy_pending = false;
                break :blk @truncate(rz >> 8);
            },
            reg.wake_up_src => blk: {
                const v = self.wakeUpSrcByte();
                self.ff_latched = false;
                self.wu_latched = false;
                break :blk v;
            },
            reg.sixd_src => blk: {
                const v = self.sixdSrcByte();
                self.sixd_latched = false;
                break :blk v;
            },
            reg.all_int_src => blk: {
                const v = self.allIntSrcByte();
                self.ff_latched = false;
                self.wu_latched = false;
                self.sixd_latched = false;
                break :blk v;
            },
            else => 0x00,
        };
    }

    pub fn i2cWrite(self: *Lis2dtw12, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        var ptr = self.reg_ptr;
        for (data[1..]) |val| {
            switch (ptr) {
                reg.ctrl1 => self.ctrl1 = val,
                reg.ctrl2 => {
                    if ((val & 0x40) != 0) {
                        // DS12107 s7.5: SOFT_RESET restores control registers and self-clears bit 6.
                        self.ctrl1 = 0x44;
                        self.ctrl2 = 0x0C;
                        self.ctrl3 = 0x00;
                        self.ctrl4_int1 = 0x00;
                        self.ctrl5_int2 = 0x00;
                        self.ctrl6 = 0x14;
                        self.drdy_pending = false;
                        self.ff_latched = false;
                        self.wu_latched = false;
                        self.sixd_latched = false;
                    } else {
                        self.ctrl2 = val;
                    }
                },
                reg.ctrl3 => self.ctrl3 = val,
                reg.ctrl4_int1 => self.ctrl4_int1 = val,
                reg.ctrl5_int2 => self.ctrl5_int2 = val,
                reg.ctrl6 => self.ctrl6 = val,
                else => {},
            }
            if ((self.ctrl2 & 0x04) != 0) ptr +%= 1;
        }
    }

    pub fn i2cRead(self: *Lis2dtw12, dst: []u8) i2c.I2cError!usize {
        const auto_inc = (self.ctrl2 & 0x04) != 0;
        for (dst) |*slot| {
            slot.* = self.readRegByte(self.reg_ptr);
            if (auto_inc) self.reg_ptr +%= 1;
        }
        return dst.len;
    }

    pub fn telemetry(self: *const Lis2dtw12) Telemetry {
        return .{
            .x_mg = self.x_mg,
            .y_mg = self.y_mg,
            .z_mg = self.z_mg,
            .orientation = self.orientation,
            .drop = self.drop,
            .full_scale = self.fullScale(),
            .int1_pin = self.int1Pin(),
        };
    }
};

test "LIS2DTW12 serves 0x44 WHO_AM_I and 6-byte burst signed 14-bit axes across FullScale" {
    var acc = Lis2dtw12{};
    var id_buf: [1]u8 = undefined;
    try acc.i2cWrite(&.{reg.who_am_i});
    try std.testing.expectEqual(@as(usize, 1), try acc.i2cRead(&id_buf));
    try std.testing.expectEqual(expected_who_am_i, id_buf[0]);

    try acc.i2cWrite(&.{ reg.ctrl2, 0x0C });
    try acc.i2cWrite(&.{ reg.ctrl6, 0x24 });
    try acc.i2cWrite(&.{ reg.ctrl1, 0x44 });
    try std.testing.expectEqual(FullScale.g8, acc.fullScale());

    acc.setAxesMg(-1000, 500, 250);
    var raw: [6]u8 = undefined;
    try acc.i2cWrite(&.{reg.out_x_l});
    try std.testing.expectEqual(@as(usize, 6), try acc.i2cRead(&raw));

    const rx = std.mem.readInt(u16, raw[0..2], .little);
    const ry = std.mem.readInt(u16, raw[2..4], .little);
    const rz = std.mem.readInt(u16, raw[4..6], .little);
    const x_mg = decodeAxisMg(rx, .g8);
    const y_mg = decodeAxisMg(ry, .g8);
    const z_mg = decodeAxisMg(rz, .g8);
    try std.testing.expect(x_mg <= -995 and x_mg >= -1005);
    try std.testing.expect(y_mg >= 495 and y_mg <= 505);
    try std.testing.expect(z_mg >= 245 and z_mg <= 255);
}

test "LIS2DTW12 drives SENS_INT1 (P306) on routed freefall, impact, 6D orientation, and DRDY events" {
    var acc = Lis2dtw12{};
    // By default CTRL4_INT1=0 -> SENS_INT1 idles LOW (active-high polarity).
    try std.testing.expect(!acc.int1Pin());

    // Route FF + WU + 6D to INT1.
    try acc.i2cWrite(&.{ reg.ctrl4_int1, int1_bits.ff | int1_bits.wu | int1_bits.sixd });
    try std.testing.expect(!acc.int1Pin());

    // Orientation change asserts SENS_INT1 HIGH until SIXD_SRC/ALL_INT_SRC read clears it.
    acc.setOrientation(.landscape_cw);
    try std.testing.expect(acc.int1Pin());
    var src: [1]u8 = undefined;
    try acc.i2cWrite(&.{reg.sixd_src});
    _ = try acc.i2cRead(&src);
    try std.testing.expect((src[0] & 0x40) != 0);
    try std.testing.expect(!acc.int1Pin());

    // Free-fall drop asserts SENS_INT1; clearing drop deasserts it.
    acc.injectDrop(.freefall);
    try std.testing.expect(acc.int1Pin());
    acc.clearDrop();
    try std.testing.expect(!acc.int1Pin());

    // High-G impact with LIR (latched IRQ) stays asserted until ALL_INT_SRC is read.
    try acc.i2cWrite(&.{ reg.ctrl3, 0x10 }); // LIR=1, active-high
    acc.injectDrop(.impact);
    try std.testing.expect(acc.int1Pin());
    acc.injectDrop(.none);
    try std.testing.expect(acc.int1Pin()); // latched!
    try acc.i2cWrite(&.{reg.all_int_src});
    _ = try acc.i2cRead(&src);
    try std.testing.expect((src[0] & 0x02) != 0);
    try std.testing.expect(!acc.int1Pin());

    // H_LACTIVE=1 inverts SENS_INT1 to active-low.
    try acc.i2cWrite(&.{ reg.ctrl3, 0x08 });
    try std.testing.expect(acc.int1Pin());
    acc.injectDrop(.freefall);
    try std.testing.expect(!acc.int1Pin());
}

test "LIS2DTW12 extreme i32 encoding, CTRL2 SOFT_RESET self-clear, and IF_ADD_INC=0 burst behavior" {
    try std.testing.expectEqual(@as(u16, 0x7FFC), encodeAxisRaw(std.math.maxInt(i32), .g4));
    try std.testing.expectEqual(@as(u16, 0x8000), encodeAxisRaw(std.math.minInt(i32), .g4));

    var acc = Lis2dtw12{};
    try std.testing.expectError(error.InvalidLength, acc.i2cWrite(&.{}));

    try acc.i2cWrite(&.{ reg.ctrl2, 0x08 });
    try acc.i2cWrite(&.{reg.who_am_i});
    var who: [3]u8 = undefined;
    _ = try acc.i2cRead(&who);
    try std.testing.expectEqualSlices(u8, &.{ 0x44, 0x44, 0x44 }, &who);

    try acc.i2cWrite(&.{ reg.ctrl6, 0x34 });
    try std.testing.expectEqual(FullScale.g16, acc.fullScale());
    try acc.i2cWrite(&.{ reg.ctrl2, 0x40 });
    try std.testing.expectEqual(@as(u8, 0x0C), acc.ctrl2);
    try std.testing.expectEqual(FullScale.g4, acc.fullScale());

    try acc.i2cWrite(&.{0x7F});
    var inv: [1]u8 = undefined;
    _ = try acc.i2cRead(&inv);
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);
}
