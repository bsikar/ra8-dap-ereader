//! Rear Camera Subsystem Virtual Hardware (`IIC1_CAM` & `I2C_PWR`):
//!
//! EMULATOR-BRIDGE SCOPE (`CEU` vs Rev 1.1 `MIPI_CSI2`/`VIN0`):
//! On Rev 1.1 silicon (`camera.kicad_sch`, `mcu_interfaces.kicad_sch`), `J304`
//! (`IMX708` RPi Cam 3 `SC1223`) wires strictly to dedicated 2-lane
//! `MIPI_CSI2` (`0x4034_7000`) + `VIN0` (`0x4034_7400`) D-PHY balls
//! (`MIPI_DL0/1_P/N`, `MIPI_CL_P/N`); zero parallel `CEU` (`0x4034_8000`,
//! `VIO_*`) pins are wired. The `renderCeuFrame` / `CEU FrameSource` hook below
//! is an emulator-only bridge until `ra8-emulator` models `MIPI_CSI2` + `VIN0`;
//! do NOT treat `CEU` capture as valid Rev 1.1 silicon transport.
//!
//! - `Imx708` (`0x1A`): Rev 1.1 Raspberry Pi Camera Module 3 (Sony IMX708)
//!   CSI-2 sensor (chip ID `0x0708`, standby/streaming, exposure/gain,
//!   calibrated AF sharpness scoring peaking at `optimal_vcm_code`, and an
//!   emulator-bridge optical frame provider `renderCeuFrame` + `loadHostPgm`
//!   attachable to `ra8-emulator` `CEU` as a `FrameSource`).
//! - `Ov5640` (`0x3C`): Optional legacy OV5640 SCCB/I2C sensor (unpopulated
//!   by default on Rev 1.1; enable via `setPopulated(true)`).
//! - `Dw9807` (`0x0C`): Rev 1.1 DW9807 10-bit VCM autofocus actuator.
//! - `Tps61052` (`0x33`): Rev 1.1 TPS61052 rear flash/torch LED driver with
//!   `FLASH_STROBE` (`P206`) hardware pin support.
//! - `CameraSubsystem`: Rev 1.1 bundle uniting `PCA9306` (`U328`), `IMX708`,
//!   `OV5640`, `DW9807`, `TPS61052`, and `CAM_SHUTTER_N` (`P909`).
const std = @import("std");
const pca9306 = @import("pca9306.zig");

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

pub const PgmError = error{
    InvalidPgm,
    UnsupportedMaxval,
    TruncatedPixels,
};

pub const ov5640_address: u7 = 0x3C;
pub const imx708_address: u7 = 0x1A;
pub const dw9807_address: u7 = 0x0C;
pub const tps61052_address: u7 = 0x33;

/// Max internal pixel buffer for host-loaded PGM images (256x256 or 320x204).
/// Larger PGM files are automatically downsampled on load to fit zero-heap.
pub const max_host_pgm_bytes: usize = 65_536;

pub const PatternMode = enum(u8) {
    checkerboard = 0,
    gradient = 1,
};

/// Deterministic unimodal AF contrast/sharpness score peaking at
/// `optimal_code` (0..1023), allowing tap-to-focus sweeps to converge cleanly.
pub fn computeAfSharpness(vcm_code: u10, optimal_code: u10) u32 {
    const diff: u32 = if (vcm_code >= optimal_code)
        @as(u32, vcm_code - optimal_code)
    else
        @as(u32, optimal_code - vcm_code);
    const denom: u32 = 1024 + diff * diff;
    return (100_000 * 1024) / denom;
}

/// Synthesize a deterministic 8-bit grayscale test pattern whose contrast
/// scales with AF focus accuracy (`vcm_code` vs `optimal_code`).
pub fn renderGray8TestPattern(
    dst: []u8,
    width: u16,
    height: u16,
    pattern: PatternMode,
    vcm_code: u10,
    optimal_code: u10,
    frame_idx: u32,
) usize {
    const total = @min(dst.len, @as(usize, width) * @as(usize, height));
    const sharpness = computeAfSharpness(vcm_code, optimal_code);
    const contrast_scale: u32 = @min(100, @max(12, sharpness / 1000));
    var idx: usize = 0;
    var y: u16 = 0;
    while (y < height and idx < total) : (y += 1) {
        var x: u16 = 0;
        while (x < width and idx < total) : (x += 1) {
            const raw = synthPatternPixel(x, y, width, pattern, frame_idx);
            dst[idx] = applyFocusContrast(raw, 128, contrast_scale);
            idx += 1;
        }
    }
    return idx;
}

fn synthPatternPixel(x: u16, y: u16, width: u16, pattern: PatternMode, frame_idx: u32) u8 {
    return switch (pattern) {
        .checkerboard => blk: {
            const tile = ((x >> 3) ^ (y >> 3)) & 1;
            break :blk if (tile == 0) 220 else 24;
        },
        .gradient => @truncate(((@as(u32, x) * 240) / @max(@as(u32, width -| 1), 1)) ^ ((frame_idx & 0x03) << 1)),
    };
}

fn applyFocusContrast(raw: u8, mean: u8, contrast_scale: u32) u8 {
    const centered: i32 = @as(i32, raw) - @as(i32, mean);
    const scaled: i32 = @as(i32, mean) + @divTrunc(centered * @as(i32, @intCast(contrast_scale)), 100);
    return @intCast(std.math.clamp(scaled, 0, 255));
}

/// Synthesize a deterministic 8-bit RGGB Bayer RAW8 color test-scene frame
/// (azure sky + golden sun + indigo foothills + emerald foliage + central
/// terracotta subject with neutral calibration strip) whose contrast scales
/// with AF focus accuracy (`vcm_code` vs `optimal_code`).
pub fn renderBayerRggb8TestScene(
    dst: []u8,
    width: u16,
    height: u16,
    vcm_code: u10,
    optimal_code: u10,
    frame_idx: u32,
) usize {
    const total = @min(dst.len, @as(usize, width) * @as(usize, height));
    if (total == 0) return 0;
    const sharpness = computeAfSharpness(vcm_code, optimal_code);
    const contrast_scale: u32 = @min(100, @max(12, sharpness / 1000));
    var idx: usize = 0;
    var y: u16 = 0;
    while (y < height and idx < total) : (y += 1) {
        var x: u16 = 0;
        while (x < width and idx < total) : (x += 1) {
            const rgb = synthSceneRgb(x, y, width, height, frame_idx);
            const raw = bayerSampleFromRgb(x, y, rgb);
            dst[idx] = applyFocusContrast(raw, 128, contrast_scale);
            idx += 1;
        }
    }
    return idx;
}

fn bayerSampleFromRgb(x: u16, y: u16, rgb: [3]u8) u8 {
    const odd_x = (x & 1) != 0;
    const odd_y = (y & 1) != 0;
    if (!odd_y and !odd_x) return rgb[0];
    if (odd_y and odd_x) return rgb[2];
    return rgb[1];
}

fn synthSceneRgb(x: u16, y: u16, width: u16, height: u16, frame_idx: u32) [3]u8 {
    if (width == 0 or height == 0) return .{ 0, 0, 0 };
    const nx: u32 = if (width > 1) (@as(u32, x) * 1000) / @as(u32, width - 1) else 500;
    const ny: u32 = if (height > 1) (@as(u32, y) * 1000) / @as(u32, height - 1) else 500;

    // Foreground central terracotta subject (pitched roof + body + neutral calibration strip)
    if (ny >= 440 and ny < 530) {
        const half_w: u32 = 20 + ((ny - 440) * 125) / 90;
        const dx_c: u32 = if (nx >= 500) nx - 500 else 500 - nx;
        if (dx_c <= half_w) return .{ 178, 46, 42 };
    }
    if (nx >= 390 and nx <= 610 and ny >= 530 and ny <= 840) {
        if (nx >= 430 and nx <= 570 and ny >= 690 and ny <= 760) {
            const g: u8 = if (nx < 500) 188 else 64;
            return .{ g, g, g };
        }
        if (nx >= 420 and nx <= 580 and ny >= 575 and ny <= 645) {
            return .{ 216, 158, 52 };
        }
        const shade: u32 = ((nx - 390) * 20) / 220;
        return .{
            @intCast(196 + shade),
            @intCast(58 + shade / 2),
            @intCast(46 + shade / 3),
        };
    }

    // Horizon mountain ridge profile
    const d_peak1: u32 = if (nx >= 220) nx - 220 else 220 - nx;
    const d_peak2: u32 = if (nx >= 800) nx - 800 else 800 - nx;
    const ridge_lift: u32 = (@as(u32, 95) -| (d_peak1 / 3)) + (@as(u32, 75) -| (d_peak2 / 3));
    const ridge_y: u32 = 490 -| ridge_lift;
    const meadow_y: u32 = 540;

    if (ny < ridge_y) {
        // Sky gradient + warm sun disc + soft cloud
        const sun_dx: u32 = if (nx >= 760) nx - 760 else 760 - nx;
        const sun_dy: u32 = if (ny >= 180) ny - 180 else 180 - ny;
        const sun_d2: u32 = sun_dx * sun_dx + sun_dy * sun_dy;
        if (sun_d2 <= 4900) return .{ 236, 216, 124 };

        const cl_dx: u32 = if (nx >= 265) nx - 265 else 265 - nx;
        const cl_dy: u32 = (if (ny >= 188) ny - 188 else 188 - ny) * 3;
        if (cl_dx * cl_dx + cl_dy * cl_dy <= 12000) return .{ 216, 222, 228 };

        var r: u32 = 44 + (ny * 72) / 500;
        var g: u32 = 112 + (ny * 64) / 500;
        var b: u32 = 198 + (ny * 28) / 500;
        if (sun_d2 <= 14400) {
            r = @min(255, r + 52);
            g = @min(255, g + 36);
            b -|= 16;
        }
        return .{ @intCast(@min(r, 255)), @intCast(@min(g, 255)), @intCast(@min(b, 255)) };
    }

    if (ny < meadow_y) {
        const md: u32 = ny - ridge_y;
        return .{
            @intCast(@min(72 + md / 4, 255)),
            @intCast(@min(88 + md / 4, 255)),
            @intCast(@min(122 + md / 6, 255)),
        };
    }

    // Lush meadow / foliage foreground with subtle deterministic leaf texture
    const depth: u32 = ny - meadow_y;
    const tex: u32 = ((@as(u32, x) ^ @as(u32, y)) + (frame_idx & 3)) & 7;
    const fr: u32 = (46 -| (depth / 28)) + tex;
    const fg: u32 = (162 -| (depth / 10)) + tex * 2;
    const fb: u32 = (56 -| (depth / 24)) + tex;
    return .{ @intCast(@min(fr, 255)), @intCast(@min(fg, 255)), @intCast(@min(fb, 255)) };
}

pub const Ov5640 = struct {
    pub const address: u7 = ov5640_address;
    pub const chip_id_h: u16 = 0x300A;
    pub const chip_id_l: u16 = 0x300B;
    pub const sys_ctrl0: u16 = 0x3008;
    pub const format_ctrl00: u16 = 0x4300;
    pub const pre_isp_test: u16 = 0x503D;

    /// Rev 1.1 populates IMX708; OV5640 is unpopulated by default.
    populated: bool = false,
    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    reg_ptr: u16 = 0,
    reg_sys_ctrl0: u8 = 0x42,
    reg_format: u8 = 0x61,
    reg_test_pattern: u8 = 0x00,
    width: u16 = 640,
    height: u16 = 480,
    frame_counter: u32 = 0,

    pub fn setPopulated(self: *Ov5640, populated: bool) void {
        self.populated = populated;
    }

    pub fn setPower(self: *Ov5640, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
    }

    pub fn attachIsolator(self: *Ov5640, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Ov5640) bool {
        if (!self.populated) return false;
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn isStreaming(self: *const Ov5640) bool {
        return self.populated and self.cam_pwr_en and ((self.reg_sys_ctrl0 & 0x40) == 0);
    }

    pub fn i2cWrite(self: *Ov5640, data: []const u8) I2cError!void {
        if (!self.populated) return error.Nack;
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len < 2) return error.InvalidLength;
        const base_reg: u16 = (@as(u16, data[0]) << 8) | @as(u16, data[1]);
        self.reg_ptr = base_reg;
        for (data[2..], 0..) |byte, idx| {
            self.writeReg(base_reg +% @as(u16, @truncate(idx)), byte);
        }
    }

    pub fn i2cRead(self: *Ov5640, out: []u8) I2cError!usize {
        if (!self.populated) return error.Nack;
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            slot.* = self.readReg(self.reg_ptr +% @as(u16, @truncate(idx)));
        }
        return out.len;
    }

    fn writeReg(self: *Ov5640, addr: u16, val: u8) void {
        switch (addr) {
            sys_ctrl0 => {
                if ((val & 0x80) != 0) {
                    const pop = self.populated;
                    const pwr = self.cam_pwr_en;
                    const iso = self.isolator;
                    self.* = .{ .populated = pop, .cam_pwr_en = pwr, .isolator = iso };
                    return;
                }
                self.reg_sys_ctrl0 = val;
            },
            format_ctrl00 => self.reg_format = val,
            pre_isp_test => self.reg_test_pattern = val,
            0x3808 => self.width = (@as(u16, val & 0x0F) << 8) | (self.width & 0xFF),
            0x3809 => self.width = (self.width & 0x0F00) | @as(u16, val),
            0x380A => self.height = (@as(u16, val & 0x0F) << 8) | (self.height & 0xFF),
            0x380B => self.height = (self.height & 0x0F00) | @as(u16, val),
            else => {},
        }
    }

    fn readReg(self: *const Ov5640, addr: u16) u8 {
        return switch (addr) {
            chip_id_h => 0x56,
            chip_id_l => 0x40,
            sys_ctrl0 => self.reg_sys_ctrl0,
            format_ctrl00 => self.reg_format,
            pre_isp_test => self.reg_test_pattern,
            0x3808 => @truncate(self.width >> 8),
            0x3809 => @truncate(self.width & 0xFF),
            0x380A => @truncate(self.height >> 8),
            0x380B => @truncate(self.height & 0xFF),
            else => 0x00,
        };
    }

    pub fn fillTestPatternRow(self: *Ov5640, row_index: u16, dst: []u8) usize {
        for (dst, 0..) |*slot, i| {
            slot.* = @truncate((i +% row_index +% self.frame_counter) & 0xFF);
        }
        return dst.len;
    }
};

pub const Dw9807 = struct {
    pub const address: u7 = dw9807_address;

    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    powered_down: bool = true,
    vcm_position: u10 = 512,
    reg_ptr: u8 = 0,

    pub fn setPower(self: *Dw9807, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
        if (!cam_pwr_en) self.powered_down = true;
    }

    pub fn attachIsolator(self: *Dw9807, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Dw9807) bool {
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Dw9807, data: []const u8) I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const r: u8 = base_reg +% @as(u8, @truncate(idx));
            switch (r) {
                0x02 => self.powered_down = (byte & 0x01) != 0,
                0x03 => {
                    const hi: u10 = @as(u10, byte & 0x03) << 8;
                    self.vcm_position = hi | (self.vcm_position & 0x00FF);
                },
                0x04 => {
                    self.vcm_position = (self.vcm_position & 0x0300) | @as(u10, byte);
                },
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Dw9807, out: []u8) I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const r = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = switch (r) {
                0x02 => if (self.powered_down) 0x01 else 0x00,
                0x03 => @truncate(self.vcm_position >> 8),
                0x04 => @truncate(self.vcm_position & 0xFF),
                else => 0x00,
            };
        }
        return out.len;
    }
};

pub const Tps61052 = struct {
    pub const address: u7 = tps61052_address;

    reg_ctrl0: u8 = 0x00,
    reg_ctrl1: u8 = 0x00,
    reg_ctrl2: u8 = 0x00,
    reg_ptr: u8 = 0,
    /// Hardware `FLASH_STROBE` (`P206`) input pin.
    flash_strobe_pin: bool = false,
    strobe_count: u32 = 0,

    pub fn i2cAck(_: *const Tps61052) bool {
        return true;
    }

    pub fn setFlashStrobe(self: *Tps61052, high: bool) void {
        if (high and !self.flash_strobe_pin) {
            self.strobe_count +|= 1;
        }
        self.flash_strobe_pin = high;
    }

    pub fn torchEnabled(self: *const Tps61052) bool {
        return ((self.reg_ctrl0 >> 6) & 0x03) == 0x01;
    }

    pub fn flashEnabled(self: *const Tps61052) bool {
        return ((self.reg_ctrl0 >> 6) & 0x03) == 0x02;
    }

    pub fn isIlluminating(self: *const Tps61052) bool {
        return self.torchEnabled() or self.flashEnabled() or self.flash_strobe_pin;
    }

    /// Relative scene brightness boost in permille (0 = off, 350 = torch, 800 = flash/strobe).
    pub fn illuminationBoostPermille(self: *const Tps61052) u16 {
        if (self.flash_strobe_pin or self.flashEnabled()) return 800;
        if (self.torchEnabled()) return 350;
        return 0;
    }

    pub fn i2cWrite(self: *Tps61052, data: []const u8) I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        for (data[1..], 0..) |b, idx| {
            switch (self.reg_ptr +% @as(u8, @truncate(idx))) {
                0x00 => self.reg_ctrl0 = b,
                0x01 => self.reg_ctrl1 = b,
                0x02 => self.reg_ctrl2 = b,
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Tps61052, out: []u8) I2cError!usize {
        for (out, 0..) |*slot, idx| {
            slot.* = switch (self.reg_ptr +% @as(u8, @truncate(idx))) {
                0x00 => self.reg_ctrl0,
                0x01 => self.reg_ctrl1,
                0x02 => self.reg_ctrl2,
                else => 0x00,
            };
        }
        return out.len;
    }
};

pub const Imx708 = struct {
    pub const address: u7 = imx708_address;
    pub const reg_model_id_hi: u16 = 0x0016;
    pub const reg_model_id_lo: u16 = 0x0017;
    pub const reg_mode_select: u16 = 0x0100;
    pub const reg_coarse_exp_hi: u16 = 0x0202;
    pub const reg_coarse_exp_lo: u16 = 0x0203;
    pub const reg_ana_gain_hi: u16 = 0x0204;
    pub const reg_ana_gain_lo: u16 = 0x0205;
    pub const reg_x_out_size_hi: u16 = 0x034C;
    pub const reg_x_out_size_lo: u16 = 0x034D;
    pub const reg_y_out_size_hi: u16 = 0x034E;
    pub const reg_y_out_size_lo: u16 = 0x034F;

    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    vcm: ?*const Dw9807 = null,
    flash: ?*const Tps61052 = null,
    reg_ptr: u16 = 0,
    streaming: bool = false,
    coarse_exposure: u16 = 0x03E8,
    analog_gain: u16 = 0x0070,
    x_output_size: u16 = 224,
    y_output_size: u16 = 224,
    optimal_vcm_code: u10 = 580,
    pattern: PatternMode = .checkerboard,
    frame_counter: u32 = 0,

    // Optional host-loaded PGM scene buffer (zero-heap, auto-downsampled if > 64 KiB)
    host_pgm_buf: [max_host_pgm_bytes]u8 = @splat(0),
    host_pgm_w: u16 = 0,
    host_pgm_h: u16 = 0,
    host_pgm_mean: u8 = 128,

    pub fn setPower(self: *Imx708, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
        if (!cam_pwr_en) self.streaming = false;
    }

    pub fn attachIsolator(self: *Imx708, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn attachVcm(self: *Imx708, vcm: *const Dw9807) void {
        self.vcm = vcm;
    }

    pub fn attachFlash(self: *Imx708, flash: *const Tps61052) void {
        self.flash = flash;
    }

    pub fn setAfTargetCode(self: *Imx708, code: u10) void {
        self.optimal_vcm_code = code;
    }

    pub fn afSharpnessScore(self: *const Imx708, vcm_code: u10) u32 {
        return computeAfSharpness(vcm_code, self.optimal_vcm_code);
    }

    pub fn hasHostPgm(self: *const Imx708) bool {
        return self.host_pgm_w > 0 and self.host_pgm_h > 0;
    }

    pub fn clearHostPgm(self: *Imx708) void {
        self.host_pgm_w = 0;
        self.host_pgm_h = 0;
        self.host_pgm_mean = 128;
    }

    /// Loads a binary (`P5`) or ASCII (`P2`) grayscale PGM image as the virtual
    /// optical scene rendered by `renderCeuFrame`. Images exceeding 64 KiB are
    /// nearest-neighbor downsampled to fit zero-heap inside `host_pgm_buf`.
    pub fn loadHostPgm(self: *Imx708, bytes: []const u8) PgmError!void {
        var pos: usize = 0;
        const magic = nextPgmToken(bytes, &pos) orelse return error.InvalidPgm;
        const is_binary = std.mem.eql(u8, magic, "P5");
        const is_ascii = std.mem.eql(u8, magic, "P2");
        if (!is_binary and !is_ascii) return error.InvalidPgm;

        const w_tok = nextPgmToken(bytes, &pos) orelse return error.InvalidPgm;
        const h_tok = nextPgmToken(bytes, &pos) orelse return error.InvalidPgm;
        const max_tok = nextPgmToken(bytes, &pos) orelse return error.InvalidPgm;

        const src_w = std.fmt.parseInt(u32, w_tok, 10) catch return error.InvalidPgm;
        const src_h = std.fmt.parseInt(u32, h_tok, 10) catch return error.InvalidPgm;
        const maxval = std.fmt.parseInt(u32, max_tok, 10) catch return error.InvalidPgm;
        if (src_w == 0 or src_h == 0) return error.InvalidPgm;
        if (maxval == 0 or maxval > 255) return error.UnsupportedMaxval;

        const src_pixels: u64 = @as(u64, src_w) * @as(u64, src_h);
        var dst_w: u16 = @intCast(@min(src_w, 256));
        var dst_h: u16 = @intCast(@min(src_h, 256));
        if (src_pixels <= max_host_pgm_bytes and src_w <= std.math.maxInt(u16) and src_h <= std.math.maxInt(u16)) {
            dst_w = @intCast(src_w);
            dst_h = @intCast(src_h);
        } else {
            // Preserve aspect ratio within 256x256 (<= 65536 bytes).
            if (src_w >= src_h) {
                dst_w = 256;
                dst_h = @intCast(@max(@as(u32, 1), (src_h * 256) / src_w));
            } else {
                dst_h = 256;
                dst_w = @intCast(@max(@as(u32, 1), (src_w * 256) / src_h));
            }
        }

        var sum: u64 = 0;
        const dst_count: usize = @as(usize, dst_w) * @as(usize, dst_h);

        if (is_binary) {
            if (pos >= bytes.len) return error.TruncatedPixels;
            // Exactly one whitespace byte separates header maxval from P5 raw payload.
            if (isWhitespace(bytes[pos])) pos += 1;
            const payload = bytes[pos..];
            if (@as(u64, payload.len) < src_pixels) return error.TruncatedPixels;

            var y: u16 = 0;
            while (y < dst_h) : (y += 1) {
                const sy: usize = (@as(usize, y) * @as(usize, src_h)) / @as(usize, dst_h);
                var x: u16 = 0;
                while (x < dst_w) : (x += 1) {
                    const sx: usize = (@as(usize, x) * @as(usize, src_w)) / @as(usize, dst_w);
                    const raw_v = payload[sy * @as(usize, src_w) + sx];
                    const scaled: u8 = if (maxval == 255) raw_v else @intCast((@as(u32, raw_v) * 255) / maxval);
                    self.host_pgm_buf[@as(usize, y) * @as(usize, dst_w) + @as(usize, x)] = scaled;
                    sum += scaled;
                }
            }
        } else {
            // P2 ASCII PGM (must fit directly or downsample sequentially).
            if (src_pixels > max_host_pgm_bytes) return error.InvalidPgm;
            var i: usize = 0;
            while (i < dst_count) : (i += 1) {
                const ptok = nextPgmToken(bytes, &pos) orelse return error.TruncatedPixels;
                const val = std.fmt.parseInt(u32, ptok, 10) catch return error.InvalidPgm;
                const clamped = @min(val, maxval);
                const scaled: u8 = if (maxval == 255) @intCast(clamped) else @intCast((clamped * 255) / maxval);
                self.host_pgm_buf[i] = scaled;
                sum += scaled;
            }
        }

        self.host_pgm_w = dst_w;
        self.host_pgm_h = dst_h;
        self.host_pgm_mean = @intCast(sum / @max(dst_count, 1));
    }

    pub fn isOpticalOutputActive(self: *const Imx708) bool {
        if (!self.cam_pwr_en or !self.streaming) return false;
        if (self.isolator) |iso| {
            if (!iso.isPassThrough()) return false;
        }
        return true;
    }

    /// Virtual optical frame provider attachable directly to MCU `CEU` as a
    /// real `FrameSource`. Writes YUYV422 (`2 * w * h` bytes) when `dst.len >= 2 * w * h`,
    /// or 8-bit luma (`w * h` bytes) otherwise. Returns dark/unpowered frame
    /// whenever `CAM_PWR_EN=0`, isolator is open, or sensor is not streaming.
    pub fn renderCeuFrame(self: *Imx708, dst: []u8, w: u16, h: u16) usize {
        const pixels: usize = @as(usize, w) * @as(usize, h);
        if (pixels == 0 or dst.len == 0) return 0;
        if (dst.len >= pixels * 2) {
            return self.renderCeuYuyvFrame(dst, w, h);
        }
        return self.renderCeuLumaFrame(dst, w, h);
    }

    pub fn renderCeuLumaFrame(self: *Imx708, dst: []u8, w: u16, h: u16) usize {
        const pixels: usize = @min(dst.len, @as(usize, w) * @as(usize, h));
        if (pixels == 0) return 0;
        if (!self.isOpticalOutputActive()) {
            @memset(dst[0..pixels], 0);
            return pixels;
        }

        self.frame_counter +|= 1;
        const params = self.opticalParams();
        var idx: usize = 0;
        var y: u16 = 0;
        while (y < h and idx < pixels) : (y += 1) {
            var x: u16 = 0;
            while (x < w and idx < pixels) : (x += 1) {
                dst[idx] = self.sampleModulatedLuma(x, y, w, h, params);
                idx += 1;
            }
        }
        return idx;
    }

    pub fn renderCeuYuyvFrame(self: *Imx708, dst: []u8, w: u16, h: u16) usize {
        const pixels: usize = @as(usize, w) * @as(usize, h);
        const bytes_needed: usize = @min(dst.len & ~@as(usize, 1), pixels * 2);
        if (bytes_needed == 0) return 0;
        if (!self.isOpticalOutputActive()) {
            var i: usize = 0;
            while (i + 1 < bytes_needed) : (i += 2) {
                dst[i] = 0; // Y = 0 (dark)
                dst[i + 1] = 128; // U/V = 128 (neutral chroma)
            }
            return bytes_needed;
        }

        self.frame_counter +|= 1;
        const params = self.opticalParams();
        var out_idx: usize = 0;
        var y: u16 = 0;
        while (y < h and out_idx + 1 < bytes_needed) : (y += 1) {
            var x: u16 = 0;
            while (x < w and out_idx + 1 < bytes_needed) : (x += 1) {
                dst[out_idx] = self.sampleModulatedLuma(x, y, w, h, params);
                dst[out_idx + 1] = 128;
                out_idx += 2;
            }
        }
        return out_idx;
    }

    pub fn captureGray8Frame(self: *Imx708, dst: []u8, width: u16, height: u16, vcm_code: u10) usize {
        self.frame_counter +|= 1;
        return renderGray8TestPattern(dst, width, height, self.pattern, vcm_code, self.optimal_vcm_code, self.frame_counter);
    }

    /// Captures a deterministic RGGB Bayer RAW8 color test-scene frame modulated
    /// by active `DW9807` focus contrast, exposure/analog gain, and `TPS61052`
    /// flash illumination. Writes a dark frame when power/isolator/streaming is off.
    pub fn captureBayerRggb8(self: *Imx708, dst: []u8, width: u16, height: u16) usize {
        const pixels: usize = @min(dst.len, @as(usize, width) * @as(usize, height));
        if (pixels == 0) return 0;
        if (!self.isOpticalOutputActive()) {
            @memset(dst[0..pixels], 0);
            return pixels;
        }
        self.frame_counter +|= 1;
        const p = self.opticalParams();
        var idx: usize = 0;
        var y: u16 = 0;
        while (y < height and idx < pixels) : (y += 1) {
            var x: u16 = 0;
            while (x < width and idx < pixels) : (x += 1) {
                const rgb = synthSceneRgb(x, y, width, height, self.frame_counter);
                const raw = bayerSampleFromRgb(x, y, rgb);
                const focused = applyFocusContrast(raw, 128, p.contrast_scale);
                const scaled: u64 = (@as(u64, focused) * @as(u64, p.total_gain_permille)) / 1000;
                dst[idx] = @intCast(@min(scaled, 255));
                idx += 1;
            }
        }
        return idx;
    }

    pub fn i2cAck(self: *const Imx708) bool {
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Imx708, data: []const u8) I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len < 2) return error.InvalidLength;
        self.reg_ptr = (@as(u16, data[0]) << 8) | @as(u16, data[1]);
        for (data[2..], 0..) |byte, idx| {
            const a = self.reg_ptr +% @as(u16, @truncate(idx));
            switch (a) {
                reg_mode_select => self.streaming = (byte & 0x01) != 0,
                reg_coarse_exp_hi => self.coarse_exposure = (@as(u16, byte) << 8) | (self.coarse_exposure & 0xFF),
                reg_coarse_exp_lo => self.coarse_exposure = (self.coarse_exposure & 0xFF00) | @as(u16, byte),
                reg_ana_gain_hi => self.analog_gain = (@as(u16, byte) << 8) | (self.analog_gain & 0xFF),
                reg_ana_gain_lo => self.analog_gain = (self.analog_gain & 0xFF00) | @as(u16, byte),
                reg_x_out_size_hi => self.x_output_size = (@as(u16, byte) << 8) | (self.x_output_size & 0xFF),
                reg_x_out_size_lo => self.x_output_size = (self.x_output_size & 0xFF00) | @as(u16, byte),
                reg_y_out_size_hi => self.y_output_size = (@as(u16, byte) << 8) | (self.y_output_size & 0xFF),
                reg_y_out_size_lo => self.y_output_size = (self.y_output_size & 0xFF00) | @as(u16, byte),
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Imx708, out: []u8) I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const a = self.reg_ptr +% @as(u16, @truncate(idx));
            slot.* = switch (a) {
                reg_model_id_hi => 0x07,
                reg_model_id_lo => 0x08,
                reg_mode_select => if (self.streaming) 0x01 else 0x00,
                reg_coarse_exp_hi => @truncate(self.coarse_exposure >> 8),
                reg_coarse_exp_lo => @truncate(self.coarse_exposure & 0xFF),
                reg_ana_gain_hi => @truncate(self.analog_gain >> 8),
                reg_ana_gain_lo => @truncate(self.analog_gain & 0xFF),
                reg_x_out_size_hi => @truncate(self.x_output_size >> 8),
                reg_x_out_size_lo => @truncate(self.x_output_size & 0xFF),
                reg_y_out_size_hi => @truncate(self.y_output_size >> 8),
                reg_y_out_size_lo => @truncate(self.y_output_size & 0xFF),
                else => 0x00,
            };
        }
        return out.len;
    }

    const OpticalParams = struct {
        contrast_scale: u32,
        total_gain_permille: u32,
        mean: u8,
    };

    fn opticalParams(self: *const Imx708) OpticalParams {
        const vcm_code: u10 = if (self.vcm) |v|
            (if (!v.powered_down) v.vcm_position else 512)
        else
            512;
        const sharpness = computeAfSharpness(vcm_code, self.optimal_vcm_code);
        const contrast_scale: u32 = @min(100, @max(12, sharpness / 1000));

        // Exposure scaling relative to default coarse_exposure = 1000 (0x03E8).
        const exp_permille: u64 = @min(@as(u64, self.coarse_exposure), 8000);
        // Sony IMX SMIA analog gain: gain = 1024 / (1024 - reg), normalized to reg=0 -> 1000.
        const clamped_gain: u64 = @min(@as(u64, self.analog_gain), 960);
        const gain_permille: u64 = (1024 * 1000) / (1024 - clamped_gain);
        const flash_boost: u64 = if (self.flash) |fl| @as(u64, fl.illuminationBoostPermille()) else 0;

        const eg_pm: u64 = (exp_permille * gain_permille) / 1000;
        const total_pm: u64 = (eg_pm * (1000 + flash_boost)) / 1000;
        return .{
            .contrast_scale = contrast_scale,
            .total_gain_permille = @intCast(@min(total_pm, 16_000)),
            .mean = if (self.hasHostPgm()) self.host_pgm_mean else 128,
        };
    }

    fn sampleModulatedLuma(self: *const Imx708, x: u16, y: u16, w: u16, h: u16, p: OpticalParams) u8 {
        const raw: u8 = if (self.hasHostPgm()) blk: {
            const sx: usize = (@as(usize, x) * @as(usize, self.host_pgm_w)) / @max(@as(usize, w), 1);
            const sy: usize = (@as(usize, y) * @as(usize, self.host_pgm_h)) / @max(@as(usize, h), 1);
            break :blk self.host_pgm_buf[sy * @as(usize, self.host_pgm_w) + sx];
        } else synthPatternPixel(x, y, w, self.pattern, self.frame_counter);

        const focused = applyFocusContrast(raw, p.mean, p.contrast_scale);
        const scaled: u64 = (@as(u64, focused) * @as(u64, p.total_gain_permille)) / 1000;
        return @intCast(@min(scaled, 255));
    }
};

pub const Telemetry = struct {
    u328_pass: bool,
    imx708_powered: bool,
    imx708_streaming: bool,
    ov5640_populated: bool,
    dw9807_pos: u10,
    af_sharpness: u32,
    flash_illuminating: bool,
    flash_strobe: bool,
    shutter_pressed: bool,
    host_pgm_loaded: bool,
    frame_counter: u32,
};

/// Cohesive Rev 1.1 Rear Camera Subsystem uniting `PCA9306` (`U328`),
/// `IMX708` (`0x1A`), optional `OV5640` (`0x3C`), `DW9807` (`0x0C`),
/// `TPS61052` (`0x33`, `FLASH_STROBE` P206), and `CAM_SHUTTER_N` (`P909`).
pub const CameraSubsystem = struct {
    iso: pca9306.Pca9306 = pca9306.Pca9306.initNamed("U328_CAM", pca9306.u328_cam_settle_ns),
    imx708: Imx708 = .{ .cam_pwr_en = false },
    ov5640: Ov5640 = .{ .populated = false, .cam_pwr_en = false },
    dw9807: Dw9807 = .{ .cam_pwr_en = false },
    flash: Tps61052 = .{},
    shutter_pressed: bool = false,
    shutter_press_count: u32 = 0,

    /// Connects internal pointers after the struct is at its final address.
    pub fn bindLinks(self: *CameraSubsystem) void {
        self.imx708.attachIsolator(&self.iso);
        self.imx708.attachVcm(&self.dw9807);
        self.imx708.attachFlash(&self.flash);
        self.ov5640.attachIsolator(&self.iso);
        self.dw9807.attachIsolator(&self.iso);
    }

    pub fn setPower(self: *CameraSubsystem, cam_pwr_en: bool, periph_5v_en: bool, now_ns: u64) void {
        self.iso.setGate(cam_pwr_en, cam_pwr_en and periph_5v_en, now_ns);
        self.imx708.setPower(cam_pwr_en);
        self.ov5640.setPower(cam_pwr_en);
        self.dw9807.setPower(cam_pwr_en);
    }

    pub fn setFlashStrobe(self: *CameraSubsystem, high: bool) void {
        self.flash.setFlashStrobe(high);
    }

    pub fn setShutterPressed(self: *CameraSubsystem, pressed: bool) void {
        if (pressed and !self.shutter_pressed) {
            self.shutter_press_count +|= 1;
        }
        self.shutter_pressed = pressed;
    }

    /// Active-low `CAM_SHUTTER_N` (`P909`, IRQ21-DS).
    pub fn shutterNPin(self: *const CameraSubsystem) bool {
        return !self.shutter_pressed;
    }

    pub fn loadHostPgm(self: *CameraSubsystem, bytes: []const u8) PgmError!void {
        return self.imx708.loadHostPgm(bytes);
    }

    pub fn renderCeuFrame(self: *CameraSubsystem, dst: []u8, w: u16, h: u16) usize {
        return self.imx708.renderCeuFrame(dst, w, h);
    }

    pub fn captureBayerRggb8(self: *CameraSubsystem, dst: []u8, width: u16, height: u16) usize {
        return self.imx708.captureBayerRggb8(dst, width, height);
    }

    pub fn telemetry(self: *const CameraSubsystem) Telemetry {
        return .{
            .u328_pass = self.iso.isPassThrough(),
            .imx708_powered = self.imx708.cam_pwr_en,
            .imx708_streaming = self.imx708.streaming,
            .ov5640_populated = self.ov5640.populated,
            .dw9807_pos = self.dw9807.vcm_position,
            .af_sharpness = self.imx708.afSharpnessScore(self.dw9807.vcm_position),
            .flash_illuminating = self.flash.isIlluminating(),
            .flash_strobe = self.flash.flash_strobe_pin,
            .shutter_pressed = self.shutter_pressed,
            .host_pgm_loaded = self.imx708.hasHostPgm(),
            .frame_counter = self.imx708.frame_counter,
        };
    }
};

fn isWhitespace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

fn nextPgmToken(bytes: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < bytes.len) {
        const b = bytes[pos.*];
        if (isWhitespace(b)) {
            pos.* += 1;
        } else if (b == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') : (pos.* += 1) {}
        } else {
            break;
        }
    }
    if (pos.* >= bytes.len) return null;
    const start = pos.*;
    while (pos.* < bytes.len and !isWhitespace(bytes[pos.*]) and bytes[pos.*] != '#') : (pos.* += 1) {}
    return bytes[start..pos.*];
}

test "OV5640 defaults unpopulated on Rev 1.1 and supports optional enable" {
    var ov = Ov5640{};
    try std.testing.expect(!ov.i2cAck());
    try std.testing.expectError(error.Nack, ov.i2cWrite(&.{ 0x30, 0x0A }));

    ov.setPopulated(true);
    try std.testing.expect(ov.i2cAck());
    try ov.i2cWrite(&.{ 0x30, 0x0A });
    var id: [2]u8 = undefined;
    _ = try ov.i2cRead(&id);
    try std.testing.expectEqual(@as(u8, 0x56), id[0]);
    try std.testing.expectEqual(@as(u8, 0x40), id[1]);
}

test "IMX708 + DW9807 + TPS61052 support AF sweep peak, FLASH_STROBE, CAM_SHUTTER_N, and CEU frame rendering" {
    var cam = CameraSubsystem{};
    cam.bindLinks();

    // Unpowered: I2C flags PCA9306 isolation violation and CEU frame is dark.
    try std.testing.expectError(error.BusIsolated, cam.imx708.i2cWrite(&.{ 0x00, 0x16 }));
    try std.testing.expect(cam.iso.hasViolation());
    var luma: [32 * 16]u8 = @splat(0xAA);
    try std.testing.expectEqual(luma.len, cam.renderCeuFrame(&luma, 32, 16));
    for (luma) |px| try std.testing.expectEqual(@as(u8, 0), px);

    // Power on, still standby -> CEU frame stays dark.
    cam.iso.clearFaults();
    cam.setPower(true, true, 0);
    var yuyv: [32 * 16 * 2]u8 = @splat(0x55);
    try std.testing.expectEqual(yuyv.len, cam.renderCeuFrame(&yuyv, 32, 16));
    try std.testing.expectEqual(@as(u8, 0), yuyv[0]);
    try std.testing.expectEqual(@as(u8, 128), yuyv[1]);

    // Start streaming and focus VCM at target 620.
    cam.imx708.setAfTargetCode(620);
    try cam.imx708.i2cWrite(&.{ 0x01, 0x00, 0x01 });
    try cam.dw9807.i2cWrite(&.{ 0x02, 0x00, 0x02, 0x6C }); // active + 620

    var sharp: [32 * 16]u8 = undefined;
    _ = cam.renderCeuFrame(&sharp, 32, 16);
    const sharp_diff = @abs(@as(i32, sharp[0]) - @as(i32, sharp[8]));

    // Defocus VCM to 100 -> lower contrast.
    try cam.dw9807.i2cWrite(&.{ 0x03, 0x00, 100 });
    var blurred: [32 * 16]u8 = undefined;
    _ = cam.renderCeuFrame(&blurred, 32, 16);
    const blur_diff = @abs(@as(i32, blurred[0]) - @as(i32, blurred[8]));
    try std.testing.expect(sharp_diff > blur_diff);

    // Lower exposure (500 vs 1000) dims the image; FLASH_STROBE brightens it.
    try cam.imx708.i2cWrite(&.{ 0x02, 0x02, 0x01, 0xF4 }); // 500
    var dim: [32 * 16]u8 = undefined;
    _ = cam.renderCeuFrame(&dim, 32, 16);
    cam.setFlashStrobe(true);
    var flashed: [32 * 16]u8 = undefined;
    _ = cam.renderCeuFrame(&flashed, 32, 16);
    try std.testing.expect(flashed[0] > dim[0]);
    try std.testing.expectEqual(@as(u32, 1), cam.flash.strobe_count);

    // CAM_SHUTTER_N (P909) active-low tracking.
    try std.testing.expect(cam.shutterNPin());
    cam.setShutterPressed(true);
    try std.testing.expect(!cam.shutterNPin());
    try std.testing.expectEqual(@as(u32, 1), cam.shutter_press_count);
}

test "IMX708 loadHostPgm supports P5 binary and P2 ASCII PGM images and renders through CEU" {
    var cam = CameraSubsystem{};
    cam.bindLinks();
    cam.setPower(true, true, 0);
    try cam.imx708.i2cWrite(&.{ 0x01, 0x00, 0x01 }); // streaming
    try cam.dw9807.i2cWrite(&.{ 0x02, 0x00, 0x02, 0x44 }); // active + 580 (exact optimal)
    try cam.imx708.i2cWrite(&.{ 0x02, 0x04, 0x00, 0x00 }); // 1.0x gain

    // Binary P5 2x2 PGM with comment header.
    const pgm_p5 = "P5\n# virtual scene\n2 2\n255\n" ++ "\x20\xC0\x40\xE0";
    try cam.loadHostPgm(pgm_p5);
    try std.testing.expect(cam.imx708.hasHostPgm());

    var frame: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), cam.renderCeuFrame(&frame, 2, 2));
    try std.testing.expectEqual(@as(u8, 0x20), frame[0]);
    try std.testing.expectEqual(@as(u8, 0xC0), frame[1]);
    try std.testing.expectEqual(@as(u8, 0x40), frame[2]);
    try std.testing.expectEqual(@as(u8, 0xE0), frame[3]);

    // ASCII P2 2x1 PGM with maxval=100 (scales 50->127, 100->255).
    const pgm_p2 = "P2\n2 1\n100\n50 100\n";
    try cam.loadHostPgm(pgm_p2);
    var frame2: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), cam.renderCeuFrame(&frame2, 2, 1));
    try std.testing.expectEqual(@as(u8, 127), frame2[0]);
    try std.testing.expectEqual(@as(u8, 255), frame2[1]);

    // Reject malformed / truncated PGM cleanly.
    try std.testing.expectError(error.InvalidPgm, cam.loadHostPgm("P6\n2 2\n255\n1234"));
    try std.testing.expectError(error.TruncatedPixels, cam.loadHostPgm("P5\n4 4\n255\nabc"));
}

test "Camera ICs handle DW9807 burst/split writes, power-loss reset, OV5640 soft-reset burst, and invalid lengths" {
    var iso = pca9306.Pca9306{};
    iso.setGate(true, true, 0);

    var vcm = Dw9807{};
    vcm.attachIsolator(&iso);
    vcm.setPower(true);

    try vcm.i2cWrite(&.{ 0x02, 0x00, 0x02, 0x6C });
    try std.testing.expect(!vcm.powered_down);
    try std.testing.expectEqual(@as(u10, 620), vcm.vcm_position);

    try vcm.i2cWrite(&.{ 0x03, 0x03 });
    try vcm.i2cWrite(&.{ 0x04, 0x10 });
    try std.testing.expectEqual(@as(u10, 0x310), vcm.vcm_position);

    vcm.setPower(false);
    try std.testing.expect(vcm.powered_down);
    try std.testing.expectError(error.BusIsolated, vcm.i2cWrite(&.{ 0x02, 0x00 }));

    var imx = Imx708{};
    imx.attachIsolator(&iso);
    imx.setPower(true);
    try std.testing.expectError(error.InvalidLength, imx.i2cWrite(&.{0x01}));
    try imx.i2cWrite(&.{ 0x01, 0x00, 0x01 });
    try std.testing.expect(imx.streaming);
    imx.setPower(false);
    try std.testing.expect(!imx.streaming);

    var ov = Ov5640{ .populated = true };
    ov.attachIsolator(&iso);
    try std.testing.expectError(error.InvalidLength, ov.i2cWrite(&.{0x30}));
    try ov.i2cWrite(&.{ 0x30, 0x08, 0x80 });
    try std.testing.expect(ov.i2cAck());

    var flash = Tps61052{};
    try std.testing.expectError(error.InvalidLength, flash.i2cWrite(&.{}));
    try flash.i2cWrite(&.{0x10});
    var fbuf: [1]u8 = undefined;
    _ = try flash.i2cRead(&fbuf);
    try std.testing.expectEqual(@as(u8, 0x00), fbuf[0]);
}

test "renderBayerRggb8TestScene produces deterministic RGGB sky, foliage, subject, and focus contrast" {
    const w: u16 = 64;
    const h: u16 = 48;
    var sharp_a: [w * h]u8 = undefined;
    var sharp_b: [w * h]u8 = undefined;
    try std.testing.expectEqual(@as(usize, w * h), renderBayerRggb8TestScene(&sharp_a, w, h, 580, 580, 1));
    try std.testing.expectEqual(@as(usize, w * h), renderBayerRggb8TestScene(&sharp_b, w, h, 580, 580, 1));
    try std.testing.expectEqualSlices(u8, &sharp_a, &sharp_b);

    // Sky 2x2 quad at top-left (x=4, y=4): B > G > R
    const sky_r = sharp_a[4 * w + 4];
    const sky_g = sharp_a[4 * w + 5];
    const sky_b = sharp_a[5 * w + 5];
    try std.testing.expect(sky_b > sky_g);
    try std.testing.expect(sky_g > sky_r);

    // Foliage 2x2 quad at bottom-left (x=8, y=36): G > R and G > B
    const fol_r = sharp_a[36 * w + 8];
    const fol_g = sharp_a[36 * w + 9];
    const fol_b = sharp_a[37 * w + 9];
    try std.testing.expect(fol_g > fol_r + 60);
    try std.testing.expect(fol_g > fol_b + 50);

    // Central terracotta subject 2x2 quad (x=28, y=26): R > G and R > B
    const sub_r = sharp_a[26 * w + 28];
    const sub_g = sharp_a[26 * w + 29];
    const sub_b = sharp_a[27 * w + 29];
    try std.testing.expect(sub_r > sub_g + 100);
    try std.testing.expect(sub_r > sub_b + 100);

    // Neutral calibration strip left/right edge (y=34, x=28 vs x=34): R == G == B and high contrast
    const neu_l_r = sharp_a[34 * w + 28];
    const neu_l_g = sharp_a[34 * w + 29];
    const neu_l_b = sharp_a[35 * w + 29];
    try std.testing.expectEqual(neu_l_r, neu_l_g);
    try std.testing.expectEqual(neu_l_g, neu_l_b);
    const neu_r_r = sharp_a[34 * w + 34];
    try std.testing.expect(neu_l_r > neu_r_r + 100);

    // Defocusing VCM lowers contrast across the neutral calibration step edge.
    var blurred: [w * h]u8 = undefined;
    _ = renderBayerRggb8TestScene(&blurred, w, h, 100, 580, 1);
    const sharp_edge = @abs(@as(i32, sharp_a[34 * w + 28]) - @as(i32, sharp_a[34 * w + 34]));
    const blur_edge = @abs(@as(i32, blurred[34 * w + 28]) - @as(i32, blurred[34 * w + 34]));
    try std.testing.expect(sharp_edge > blur_edge);

    // Zero-size and truncated buffers never panic.
    var tiny: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), renderBayerRggb8TestScene(&tiny, 0, h, 580, 580, 0));
    try std.testing.expectEqual(@as(usize, 5), renderBayerRggb8TestScene(&tiny, w, h, 580, 580, 0));
}

test "IMX708 and CameraSubsystem captureBayerRggb8 respect power, focus, exposure, and flash strobe" {
    var cam = CameraSubsystem{};
    cam.bindLinks();
    const w: u16 = 64;
    const h: u16 = 48;

    // Unpowered / standby returns dark zeros without advancing frame_counter.
    var dark: [w * h]u8 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, w * h), cam.captureBayerRggb8(&dark, w, h));
    try std.testing.expectEqual(@as(u8, 0), dark[0]);
    try std.testing.expectEqual(@as(u8, 0), dark[w * h - 1]);
    try std.testing.expectEqual(@as(u32, 0), cam.imx708.frame_counter);

    // Power up + start streaming + focus at optimal VCM code + 1.0x analog gain.
    cam.setPower(true, true, 0);
    try cam.imx708.i2cWrite(&.{ 0x01, 0x00, 0x01 }); // streaming
    try cam.imx708.i2cWrite(&.{ 0x02, 0x04, 0x00, 0x00 }); // 1.0x gain
    try cam.dw9807.i2cWrite(&.{ 0x02, 0x00, 0x02, 0x44 }); // active + 580 (optimal)

    var bayer: [w * h]u8 = undefined;
    try std.testing.expectEqual(@as(usize, w * h), cam.captureBayerRggb8(&bayer, w, h));
    try std.testing.expectEqual(@as(u32, 1), cam.imx708.frame_counter);
    // Vivid blue sky, green foliage, red subject in RGGB Bayer channels.
    try std.testing.expect(bayer[5 * w + 5] > bayer[4 * w + 4] + 100); // sky B > R
    try std.testing.expect(bayer[36 * w + 9] > bayer[36 * w + 8] + 60); // foliage G > R
    try std.testing.expect(bayer[26 * w + 28] > bayer[27 * w + 29] + 100); // subject R > B

    // Lower exposure dims the Bayer frame; FLASH_STROBE brightens it back up.
    try cam.imx708.i2cWrite(&.{ 0x02, 0x02, 0x01, 0xF4 }); // coarse_exposure = 500
    var dim: [w * h]u8 = undefined;
    _ = cam.captureBayerRggb8(&dim, w, h);
    try std.testing.expect(dim[36 * w + 9] < bayer[36 * w + 9]);

    cam.setFlashStrobe(true);
    var flashed: [w * h]u8 = undefined;
    _ = cam.captureBayerRggb8(&flashed, w, h);
    try std.testing.expect(flashed[36 * w + 9] > dim[36 * w + 9]);
}
