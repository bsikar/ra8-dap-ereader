//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! EMULATOR TRANSPORT BRIDGE (`ra8-emulator` `CEU @ 0x4034_8000`):
//! Zero-heap freestanding RA8P1 CEU (`0x4034_8000`) + Rear RPi Camera Module 3
//! (`Sony IMX708 @ 0x1A` + `Dongwoon DW9807 VCM AF @ 0x0C` on `IIC1_CAM`)
//! capture bridge driver used by `test-emu` and `parts/camera.zig`.
//!
//! Real Rev 1.1 RA8P1 silicon wires `IMX708` strictly to dedicated 2-lane
//! `MIPI_CSI2` (`0x4034_7000`) + `VIN0` (`0x4034_7400`); see `camera_mipi_vin.zig`.
//!
//! Responsibilities:
//! - Programs real RA8P1 CEU Plane-A DMA registers (`CAPSR`, `CMCYR`, `CAPWR`,
//!   `CDWDR`, `CDAYR`, `CETCR`, `CSTSR`, `CDSSR`) over `hal_mmio.MmioBus`.
//! - Captures `224x224` 8-bit luma preview frames (plus arbitrary width/height
//!   luma captures and downsampling to `160x120` viewfinder buffers).
//! - Reads real `IMX708` chip ID (`0x0708`) and coarse exposure / analog gain
//!   registers into honest optional `AeTelemetry` (`exposure_us`, `iso`,
//!   `aperture_tenths`) with zero fabricated fallback numbers when unpowered
//!   or unreachable.
//! - Drives `DW9807` 10-bit VCM autofocus positions (`0..1023`).
//! - Provides zero-heap binary PGM (`P5\n<w> <h>\n255\n` + luma bytes) encoding
//!   and chunked sink serialization for `Gallery.CaptureSink`.

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const linker_contract = @import("linker_contract.zig");
const memory_map = @import("memory_map.zig");

/// Default CEU square 8-bit luma preview geometry (`224x224`, 50,176 bytes).
pub const preview_width: u16 = 224;
pub const preview_height: u16 = 224;
pub const preview_bytes: usize = @as(usize, preview_width) * @as(usize, preview_height);

/// Fixed aperture of Raspberry Pi Camera Module 3 (SC1223): f/1.8 (18 tenths).
pub const rpi_cam3_aperture_tenths: u8 = 18;

/// Default IMX708 2x2-binned line period in nanoseconds (16.0 us/line).
pub const default_line_time_ns: u32 = 16_000;

/// Maximum serialized PGM header size (`"P5\n65535 65535\n255\n"` = 19 bytes).
pub const max_pgm_header_len: usize = 24;

/// RA8P1 Capture Engine Unit (CEU) MMIO register map (HUM Ch 60).
pub const ceu_regs = struct {
    pub const base_addr: usize = 0x4034_8000;
    pub const off_capsr: usize = 0x00;
    pub const off_cmcyr: usize = 0x0C;
    pub const off_capwr: usize = 0x14;
    pub const off_cdwdr: usize = 0x38;
    pub const off_cdayr: usize = 0x3C;
    pub const off_cetcr: usize = 0x74;
    pub const off_cstsr: usize = 0x7C;
    pub const off_cdssr: usize = 0x84;

    pub const capsr_ce: u32 = 1 << 0;
    pub const capsr_cpkil: u32 = 1 << 16;
    pub const cetcr_cpe: u32 = 1 << 0;
    pub const cstsr_cpton: u32 = 1 << 0;

    pub const max_line_bytes: u16 = 8192;
    pub const max_lines: u16 = 4096;
};

/// Sony IMX708 (`0x1A` on `IIC1_CAM`) register constants.
pub const imx708_regs = struct {
    pub const address: u7 = i2c.addr.imx708;
    pub const expected_model_id: u16 = 0x0708;
    pub const model_id_hi: u16 = 0x0016;
    pub const model_id_lo: u16 = 0x0017;
    pub const mode_select: u16 = 0x0100;
    pub const coarse_exp_hi: u16 = 0x0202;
    pub const coarse_exp_lo: u16 = 0x0203;
    pub const ana_gain_hi: u16 = 0x0204;
    pub const ana_gain_lo: u16 = 0x0205;
    pub const max_ana_gain_code: u16 = 978; // 1024 / (1024 - 978) ~= 22.2x
};

/// Dongwoon DW9807 (`0x0C` on `IIC1_CAM`) 10-bit VCM register constants.
pub const dw9807_regs = struct {
    pub const address: u7 = i2c.addr.dw9807_vcm;
    pub const reg_control: u8 = 0x02;
    pub const reg_vcm_msb: u8 = 0x03;
    pub const reg_vcm_lsb: u8 = 0x04;
};

pub const Error = error{
    NotPowered,
    NoSignal,
    SensorNotFound,
    SensorNotStreaming,
    I2cFailed,
    InvalidGeometry,
    InvalidAddress,
    CaptureTimeout,
    ShortCapture,
    BufferTooSmall,
    SinkWriteFailed,
};

/// Honest optional auto-exposure telemetry read from live IMX708 registers.
/// Every field remains `null` when hardware is unpowered or unreachable.
pub const AeTelemetry = struct {
    exposure_us: ?u32 = null,
    iso: ?u16 = null,
    aperture_tenths: ?u8 = null,

    pub fn isComplete(self: AeTelemetry) bool {
        return self.exposure_us != null and self.iso != null and self.aperture_tenths != null;
    }
};

/// Raw IMX708 register snapshot read over `IIC1_CAM`.
pub const RawExposureRegs = struct {
    model_id: u16,
    streaming: bool,
    coarse_exposure: u16,
    analog_gain_code: u16,
};

/// Freestanding mockable I2C transport for `IIC1_CAM` (`IMX708` + `DW9807`).
pub const I2cTransport = struct {
    ptr: *anyopaque,
    writeFn: *const fn (*anyopaque, addr: u7, data: []const u8) Error!void,
    writeReadFn: *const fn (*anyopaque, addr: u7, tx: []const u8, rx: []u8) Error!void,

    pub fn write(self: I2cTransport, addr: u7, data: []const u8) Error!void {
        return self.writeFn(self.ptr, addr, data);
    }

    pub fn writeRead(self: I2cTransport, addr: u7, tx: []const u8, rx: []u8) Error!void {
        return self.writeReadFn(self.ptr, addr, tx, rx);
    }

    /// Adapt `bsp_bindings.HardwareRiicBus` (configured for `.iic1_cam`).
    pub fn fromHardwareRiic(bus: *bsp_bindings.HardwareRiicBus) I2cTransport {
        const Glue = struct {
            fn mapErr(err: bsp_bindings.TransferError) Error {
                return switch (err) {
                    error.IsolatorDisabled => error.NotPowered,
                    else => error.I2cFailed,
                };
            }
            fn w(raw: *anyopaque, addr: u7, data: []const u8) Error!void {
                const b: *bsp_bindings.HardwareRiicBus = @ptrCast(@alignCast(raw));
                b.write(addr, data) catch |e| return mapErr(e);
            }
            fn wr(raw: *anyopaque, addr: u7, tx: []const u8, rx: []u8) Error!void {
                const b: *bsp_bindings.HardwareRiicBus = @ptrCast(@alignCast(raw));
                b.writeRead(addr, tx, rx) catch |e| return mapErr(e);
            }
        };
        return .{ .ptr = bus, .writeFn = Glue.w, .writeReadFn = Glue.wr };
    }
};

/// Byte-chunk sink callback for streaming PGM files into FAT32 / `Gallery.CaptureSink`.
pub const ByteSink = struct {
    ptr: *anyopaque,
    writeAllFn: *const fn (*anyopaque, chunk: []const u8) Error!void,

    pub fn writeAll(self: ByteSink, chunk: []const u8) Error!void {
        return self.writeAllFn(self.ptr, chunk);
    }
};

/// Convert IMX708 `coarse_exposure` register (lines) to microseconds.
/// Returns `null` for uninitialized zero exposure.
pub fn exposureUsFromCoarseLines(coarse_lines: u16, line_time_ns: u32) ?u32 {
    if (coarse_lines == 0 or line_time_ns == 0) return null;
    const ns: u64 = @as(u64, coarse_lines) * @as(u64, line_time_ns);
    const us: u64 = (ns + 500) / 1000;
    if (us == 0) return 1;
    return @intCast(@min(us, std.math.maxInt(u32)));
}

/// Convert Sony IMX708 SMIA/CCS analog gain code (`gain = 1024 / (1024 - code)`)
/// to ISO sensitivity (base ISO 100). Returns `null` if `code >= 1024`.
pub fn isoFromAnalogGainCode(code: u16) ?u16 {
    if (code >= 1024) return null;
    const denom: u32 = 1024 - @as(u32, code);
    const num: u32 = 100 * 1024 + (denom / 2);
    const iso = num / denom;
    return @intCast(std.math.clamp(iso, 100, 6400));
}

/// Format binary PGM (`P5`) header: `"P5\n<w> <h>\n255\n"`.
pub fn formatPgmHeader(width: u16, height: u16, out: []u8) Error![]const u8 {
    if (width == 0 or height == 0) return error.InvalidGeometry;
    return std.fmt.bufPrint(out, "P5\n{d} {d}\n255\n", .{ width, height }) catch error.BufferTooSmall;
}

/// Compute exact encoded byte length of a binary `P5` PGM image.
pub fn pgmEncodedSize(width: u16, height: u16) Error!usize {
    var hdr_buf: [max_pgm_header_len]u8 = undefined;
    const hdr = try formatPgmHeader(width, height, &hdr_buf);
    const pixels: usize = @as(usize, width) * @as(usize, height);
    return std.math.add(usize, hdr.len, pixels) catch error.BufferTooSmall;
}

/// Encode an 8-bit luma frame (`width * height` bytes, row-major with `stride >= width`)
/// into a complete binary PGM (`P5\n<w> <h>\n255\n` + pixel bytes) in `out`.
pub fn encodePgmStrided(
    width: u16,
    height: u16,
    stride: u16,
    pixels: []const u8,
    out: []u8,
) Error![]const u8 {
    if (width == 0 or height == 0 or stride < width) return error.InvalidGeometry;
    const needed_src = @as(usize, stride) * @as(usize, height - 1) + @as(usize, width);
    if (pixels.len < needed_src) return error.ShortCapture;

    const hdr = try formatPgmHeader(width, height, out);
    const pixel_bytes: usize = @as(usize, width) * @as(usize, height);
    const total = std.math.add(usize, hdr.len, pixel_bytes) catch return error.BufferTooSmall;
    if (out.len < total) return error.BufferTooSmall;

    var dst_off: usize = hdr.len;
    for (0..height) |row_idx| {
        const row: u16 = @intCast(row_idx);
        const src_off: usize = @as(usize, row) * @as(usize, stride);
        @memcpy(out[dst_off .. dst_off + width], pixels[src_off .. src_off + width]);
        dst_off += width;
    }
    return out[0..total];
}

/// Encode a tightly-packed 8-bit luma frame into binary PGM (`P5`).
pub fn encodePgm(width: u16, height: u16, pixels: []const u8, out: []u8) Error![]const u8 {
    return encodePgmStrided(width, height, width, pixels, out);
}

/// Stream a binary PGM (`P5`) header and luma rows directly into a `ByteSink`
/// with zero heap allocation (ideal for `Gallery.CaptureSink` -> FAT32 writer).
/// Returns total bytes written.
pub fn writePgmToSink(
    sink: ByteSink,
    width: u16,
    height: u16,
    stride: u16,
    pixels: []const u8,
) Error!usize {
    if (width == 0 or height == 0 or stride < width) return error.InvalidGeometry;
    const needed_src = @as(usize, stride) * @as(usize, height - 1) + @as(usize, width);
    if (pixels.len < needed_src) return error.ShortCapture;

    var hdr_buf: [max_pgm_header_len]u8 = undefined;
    const hdr = try formatPgmHeader(width, height, &hdr_buf);
    try sink.writeAll(hdr);

    var total: usize = hdr.len;
    for (0..height) |row_idx| {
        const row: u16 = @intCast(row_idx);
        const src_off: usize = @as(usize, row) * @as(usize, stride);
        try sink.writeAll(pixels[src_off .. src_off + width]);
        total += width;
    }
    return total;
}

/// Nearest-neighbor luma resampler (e.g. `224x224` CEU DMA preview -> `160x120` viewfinder).
pub fn resampleLuma(
    src: []const u8,
    src_w: u16,
    src_h: u16,
    src_stride: u16,
    dst: []u8,
    dst_w: u16,
    dst_h: u16,
) Error!void {
    if (src_w == 0 or src_h == 0 or dst_w == 0 or dst_h == 0 or src_stride < src_w) {
        return error.InvalidGeometry;
    }
    const min_src = @as(usize, src_stride) * @as(usize, src_h - 1) + @as(usize, src_w);
    if (src.len < min_src) return error.ShortCapture;
    if (dst.len < @as(usize, dst_w) * @as(usize, dst_h)) return error.BufferTooSmall;

    for (0..dst_h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const sy: usize = (@as(usize, dy) * @as(usize, src_h)) / @as(usize, dst_h);
        const src_row = sy * @as(usize, src_stride);
        const dst_row = @as(usize, dy) * @as(usize, dst_w);
        for (0..dst_w) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const sx: usize = (@as(usize, dx) * @as(usize, src_w)) / @as(usize, dst_w);
            dst[dst_row + dx] = src[src_row + sx];
        }
    }
}

/// Freestanding CEU + IMX708 + DW9807 camera capture adapter.
pub const CameraCeuDriver = struct {
    mmio: hal_mmio.MmioBus,
    i2c_bus: ?I2cTransport = null,
    ceu_base: usize = ceu_regs.base_addr,
    line_time_ns: u32 = default_line_time_ns,
    capture_poll_limit: u32 = 4096,
    /// When true, verifies `CAM_PWR_EN` (`P415`) via `PCNTR2` before CEU/I2C access.
    enforce_pwr_pin: bool = true,
    last_bytes_captured: u32 = 0,
    capture_count: u32 = 0,

    pub fn init(mmio: hal_mmio.MmioBus, i2c_bus: ?I2cTransport) CameraCeuDriver {
        return .{
            .mmio = mmio,
            .i2c_bus = i2c_bus,
        };
    }

    /// Read `CAM_PWR_EN` (`P415`) high/low state directly from `PORT4.PCNTR2`.
    pub fn isCameraPowered(self: *const CameraCeuDriver) bool {
        if (!self.enforce_pwr_pin) return true;
        const p = gpio.camera.pwr_en.port;
        const pcntr2_addr = hal_mmio.port_io.port0_base +
            @as(usize, p.bank) * hal_mmio.port_io.port_stride +
            hal_mmio.port_io.off_pcntr2;
        return ((self.mmio.read32(pcntr2_addr) >> p.pin) & 1) != 0;
    }

    /// Issue a CEU software reset (`CAPSR.CPKIL = 1`).
    pub fn resetCeu(self: *CameraCeuDriver) void {
        self.mmio.write32(self.ceu_base + ceu_regs.off_capsr, ceu_regs.capsr_cpkil);
        self.mmio.barrier();
    }

    /// Arm a single CEU Plane-A DMA capture into physical address `dma_addr` and
    /// wait for `CETCR.CPE`. Validates `CDSSR` byte count before succeeding.
    pub fn captureDmaFrame(
        self: *CameraCeuDriver,
        width: u16,
        height: u16,
        stride: u16,
        dma_addr: u32,
    ) Error!u32 {
        if (!self.isCameraPowered()) return error.NotPowered;
        if (width == 0 or height == 0 or stride < width) return error.InvalidGeometry;
        if (stride > ceu_regs.max_line_bytes or height > ceu_regs.max_lines) return error.InvalidGeometry;
        if (dma_addr == 0) return error.InvalidAddress;

        const base = self.ceu_base;
        const capwr: u32 = @as(u32, width) | (@as(u32, height) << 16);

        // Clear any stale capture-end flag without raising new bits.
        self.mmio.write32(base + ceu_regs.off_cetcr, 0);
        self.mmio.write32(base + ceu_regs.off_capwr, capwr);
        self.mmio.write32(base + ceu_regs.off_cmcyr, capwr);
        self.mmio.write32(base + ceu_regs.off_cdwdr, stride);
        self.mmio.write32(base + ceu_regs.off_cdayr, dma_addr);
        self.mmio.barrier();
        self.mmio.write32(base + ceu_regs.off_capsr, ceu_regs.capsr_ce);

        var completed = false;
        for (0..self.capture_poll_limit) |_| {
            if ((self.mmio.read32(base + ceu_regs.off_cetcr) & ceu_regs.cetcr_cpe) != 0) {
                completed = true;
                break;
            }
        }
        if (!completed) return error.CaptureTimeout;

        // Acknowledge frame-end event.
        self.mmio.write32(base + ceu_regs.off_cetcr, 0);

        const landed = self.mmio.read32(base + ceu_regs.off_cdssr);
        const expected: u32 = @as(u32, width) * @as(u32, height);
        if (landed == 0) return error.NoSignal;
        if (landed < expected) return error.ShortCapture;

        self.last_bytes_captured = landed;
        self.capture_count +|= 1;
        return landed;
    }

    /// Capture a `224x224` 8-bit luma preview frame via CEU DMA.
    /// Pass `dma_addr_override` on host tests where 64-bit pointers exceed `u32`;
    /// on 32-bit freestanding Cortex-M85, pass `null` to derive `@intFromPtr(dst.ptr)`.
    pub fn capturePreview224(
        self: *CameraCeuDriver,
        dst: *[preview_bytes]u8,
        dma_addr_override: ?u32,
    ) Error!u32 {
        const dma_addr = dma_addr_override orelse blk: {
            const raw = @intFromPtr(dst.ptr);
            if (raw == 0 or raw > std.math.maxInt(u32)) return error.InvalidAddress;
            break :blk @as(u32, @intCast(raw));
        };
        return self.captureDmaFrame(preview_width, preview_height, preview_width, dma_addr);
    }

    /// Read a 16-bit big-endian IMX708 register over `IIC1_CAM`.
    pub fn readImx708Reg16(self: *const CameraCeuDriver, reg_hi: u16) Error!u16 {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        const tx = [2]u8{ @truncate(reg_hi >> 8), @truncate(reg_hi & 0xFF) };
        var rx: [2]u8 = .{ 0, 0 };
        try bus.writeRead(imx708_regs.address, &tx, &rx);
        return (@as(u16, rx[0]) << 8) | @as(u16, rx[1]);
    }

    /// Read an 8-bit IMX708 register over `IIC1_CAM`.
    pub fn readImx708Reg8(self: *const CameraCeuDriver, reg: u16) Error!u8 {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        const tx = [2]u8{ @truncate(reg >> 8), @truncate(reg & 0xFF) };
        var rx: [1]u8 = .{0};
        try bus.writeRead(imx708_regs.address, &tx, &rx);
        return rx[0];
    }

    /// Write an 8-bit IMX708 register over `IIC1_CAM`.
    pub fn writeImx708Reg8(self: *const CameraCeuDriver, reg: u16, value: u8) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        const tx = [3]u8{ @truncate(reg >> 8), @truncate(reg & 0xFF), value };
        try bus.write(imx708_regs.address, &tx);
    }

    /// Probe IMX708 model ID (`0x0016..0x0017` == `0x0708`).
    pub fn probeImx708(self: *const CameraCeuDriver) Error!void {
        const model_id = try self.readImx708Reg16(imx708_regs.model_id_hi);
        if (model_id != imx708_regs.expected_model_id) return error.SensorNotFound;
    }

    /// Start or stop IMX708 CSI-2 streaming (`0x0100`).
    pub fn setStreaming(self: *const CameraCeuDriver, enable: bool) Error!void {
        try self.writeImx708Reg8(imx708_regs.mode_select, if (enable) 0x01 else 0x00);
    }

    /// Read raw IMX708 identity, streaming bit, exposure lines, and analog gain code.
    pub fn readRawExposureRegs(self: *const CameraCeuDriver) Error!RawExposureRegs {
        const model_id = try self.readImx708Reg16(imx708_regs.model_id_hi);
        if (model_id != imx708_regs.expected_model_id) return error.SensorNotFound;
        const mode = try self.readImx708Reg8(imx708_regs.mode_select);
        const coarse_exp = try self.readImx708Reg16(imx708_regs.coarse_exp_hi);
        const ana_gain = try self.readImx708Reg16(imx708_regs.ana_gain_hi);
        return .{
            .model_id = model_id,
            .streaming = (mode & 0x01) != 0,
            .coarse_exposure = coarse_exp,
            .analog_gain_code = ana_gain,
        };
    }

    /// Read live IMX708 AE registers into honest optional `AeTelemetry`.
    /// Never invents values: unpowered, unattached, or non-IMX708 sensors return all `null`.
    pub fn pollAeTelemetry(self: *const CameraCeuDriver) AeTelemetry {
        const raw = self.readRawExposureRegs() catch return .{};
        return .{
            .exposure_us = exposureUsFromCoarseLines(raw.coarse_exposure, self.line_time_ns),
            .iso = isoFromAnalogGainCode(raw.analog_gain_code),
            .aperture_tenths = rpi_cam3_aperture_tenths,
        };
    }

    /// Wake (`active=true`) or power down (`active=false`) the DW9807 VCM actuator.
    pub fn setVcmActive(self: *const CameraCeuDriver, active: bool) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        try bus.write(dw9807_regs.address, &.{ dw9807_regs.reg_control, if (active) 0x00 else 0x01 });
    }

    /// Program a 10-bit DW9807 VCM lens position (`0..1023`).
    pub fn setVcmPosition(self: *const CameraCeuDriver, code: u10) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        const msb: u8 = @intCast((code >> 8) & 0x03);
        const lsb: u8 = @intCast(code & 0xFF);
        try bus.write(dw9807_regs.address, &.{ dw9807_regs.reg_vcm_msb, msb, lsb });
    }

    /// Read back the current 10-bit DW9807 VCM lens position (`0..1023`).
    pub fn readVcmPosition(self: *const CameraCeuDriver) Error!u10 {
        if (!self.isCameraPowered()) return error.NotPowered;
        const bus = self.i2c_bus orelse return error.NoSignal;
        var rx: [2]u8 = .{ 0, 0 };
        try bus.writeRead(dw9807_regs.address, &.{dw9807_regs.reg_vcm_msb}, &rx);
        return (@as(u10, rx[0] & 0x03) << 8) | @as(u10, rx[1]);
    }
};

const MockCeuHw = struct {
    cam_pwr_en: bool = true,
    capsr: u32 = 0,
    cmcyr: u32 = 0,
    capwr: u32 = 0,
    cdwdr: u32 = 0,
    cdayr: u32 = 0,
    cetcr: u32 = 0,
    cdssr: u32 = 0,
    faked_cetcr_writes: u32 = 0,
    resets: u32 = 0,
    arm_count: u32 = 0,
    inject_timeout: bool = false,
    inject_short_bytes: ?u32 = null,
    dma_base_addr: u32 = linker_contract.sdram_camera_capture.base,
    dma_target: ?[]u8 = null,

    fn bus(self: *MockCeuHw) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = noop,
        };
    }

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn noop(_: *anyopaque) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *MockCeuHw = @ptrCast(@alignCast(ptr));
        const p4_pcntr2 = hal_mmio.port_io.port0_base +
            @as(usize, gpio.camera.pwr_en.port.bank) * hal_mmio.port_io.port_stride +
            hal_mmio.port_io.off_pcntr2;
        if (addr == p4_pcntr2) {
            return if (self.cam_pwr_en) (@as(u32, 1) << gpio.camera.pwr_en.port.pin) else 0;
        }
        if (addr < ceu_regs.base_addr or addr >= ceu_regs.base_addr + 0x100) return 0;
        return switch (addr - ceu_regs.base_addr) {
            ceu_regs.off_capsr => self.capsr,
            ceu_regs.off_cmcyr => self.cmcyr,
            ceu_regs.off_capwr => self.capwr,
            ceu_regs.off_cdwdr => self.cdwdr,
            ceu_regs.off_cdayr => self.cdayr,
            ceu_regs.off_cetcr => self.cetcr,
            ceu_regs.off_cstsr => 0,
            ceu_regs.off_cdssr => self.cdssr,
            else => 0,
        };
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockCeuHw = @ptrCast(@alignCast(ptr));
        if (addr < ceu_regs.base_addr or addr >= ceu_regs.base_addr + 0x100) return;
        switch (addr - ceu_regs.base_addr) {
            ceu_regs.off_cmcyr => self.cmcyr = val,
            ceu_regs.off_capwr => self.capwr = val,
            ceu_regs.off_cdwdr => self.cdwdr = val,
            ceu_regs.off_cdayr => self.cdayr = val,
            ceu_regs.off_cetcr => {
                if ((val & ~self.cetcr) != 0) self.faked_cetcr_writes += 1;
                self.cetcr &= val;
            },
            ceu_regs.off_capsr => {
                if ((val & ceu_regs.capsr_cpkil) != 0) {
                    self.cetcr = 0;
                    self.capsr = 0;
                    self.resets += 1;
                    return;
                }
                self.capsr = val;
                if ((val & ceu_regs.capsr_ce) != 0) {
                    self.arm_count += 1;
                    if (self.inject_timeout) return;
                    const w: usize = self.capwr & 0x1FFF;
                    const h: usize = (self.capwr >> 16) & 0x0FFF;
                    const stride: usize = if (self.cdwdr != 0) self.cdwdr & 0x1FFF else w;
                    if (self.dma_target) |buf| {
                        if (self.cdayr == self.dma_base_addr) {
                            for (0..h) |y| {
                                for (0..w) |x| {
                                    const off = y * stride + x;
                                    if (off < buf.len) {
                                        buf[off] = @truncate((x + y * 3) & 0xFF);
                                    }
                                }
                            }
                        }
                    }
                    self.cdssr = self.inject_short_bytes orelse @intCast(w * h);
                    self.cetcr |= ceu_regs.cetcr_cpe;
                }
            },
            else => {},
        }
    }
};

const MockCameraI2c = struct {
    model_id: u16 = imx708_regs.expected_model_id,
    streaming: bool = false,
    coarse_exposure: u16 = 0x03E8, // 1000 lines * 16 us = 16000 us
    analog_gain: u16 = 0x0300, // 768 -> 1024/(1024-768) = 4.0x -> ISO 400
    vcm_powered_down: bool = true,
    vcm_position: u10 = 512,
    nack_all: bool = false,

    fn transport(self: *MockCameraI2c) I2cTransport {
        return .{ .ptr = self, .writeFn = writeFn, .writeReadFn = writeReadFn };
    }

    fn writeFn(ptr: *anyopaque, addr: u7, data: []const u8) Error!void {
        const self: *MockCameraI2c = @ptrCast(@alignCast(ptr));
        if (self.nack_all) return error.I2cFailed;
        if (addr == imx708_regs.address) {
            if (data.len < 3) return error.I2cFailed;
            const reg: u16 = (@as(u16, data[0]) << 8) | data[1];
            if (reg == imx708_regs.mode_select) {
                self.streaming = (data[2] & 0x01) != 0;
            }
            return;
        }
        if (addr == dw9807_regs.address) {
            if (data.len < 2) return error.I2cFailed;
            var idx: usize = 1;
            while (idx < data.len) : (idx += 1) {
                const reg = data[0] +% @as(u8, @truncate(idx - 1));
                switch (reg) {
                    dw9807_regs.reg_control => self.vcm_powered_down = (data[idx] & 0x01) != 0,
                    dw9807_regs.reg_vcm_msb => {
                        self.vcm_position = (@as(u10, data[idx] & 0x03) << 8) | (self.vcm_position & 0xFF);
                    },
                    dw9807_regs.reg_vcm_lsb => {
                        self.vcm_position = (self.vcm_position & 0x300) | @as(u10, data[idx]);
                    },
                    else => {},
                }
            }
            return;
        }
        return error.I2cFailed;
    }

    fn writeReadFn(ptr: *anyopaque, addr: u7, tx: []const u8, rx: []u8) Error!void {
        const self: *MockCameraI2c = @ptrCast(@alignCast(ptr));
        if (self.nack_all) return error.I2cFailed;
        if (addr == imx708_regs.address) {
            if (tx.len != 2) return error.I2cFailed;
            const base: u16 = (@as(u16, tx[0]) << 8) | tx[1];
            for (rx, 0..) |*slot, i| {
                const reg = base +% @as(u16, @truncate(i));
                slot.* = switch (reg) {
                    imx708_regs.model_id_hi => @truncate(self.model_id >> 8),
                    imx708_regs.model_id_lo => @truncate(self.model_id & 0xFF),
                    imx708_regs.mode_select => if (self.streaming) 0x01 else 0x00,
                    imx708_regs.coarse_exp_hi => @truncate(self.coarse_exposure >> 8),
                    imx708_regs.coarse_exp_lo => @truncate(self.coarse_exposure & 0xFF),
                    imx708_regs.ana_gain_hi => @truncate(self.analog_gain >> 8),
                    imx708_regs.ana_gain_lo => @truncate(self.analog_gain & 0xFF),
                    else => 0x00,
                };
            }
            return;
        }
        if (addr == dw9807_regs.address) {
            if (tx.len != 1) return error.I2cFailed;
            for (rx, 0..) |*slot, i| {
                const reg = tx[0] +% @as(u8, @truncate(i));
                slot.* = switch (reg) {
                    dw9807_regs.reg_control => if (self.vcm_powered_down) 0x01 else 0x00,
                    dw9807_regs.reg_vcm_msb => @truncate(self.vcm_position >> 8),
                    dw9807_regs.reg_vcm_lsb => @truncate(self.vcm_position & 0xFF),
                    else => 0x00,
                };
            }
            return;
        }
        return error.I2cFailed;
    }
};

test "CEU captures 224x224 luma preview, clears CETCR cleanly, and resamples to 160x120" {
    var preview_buf: [preview_bytes]u8 = @splat(0);
    var hw: MockCeuHw = .{ .dma_target = &preview_buf };
    try std.testing.expectEqual(linker_contract.sdram_camera_capture.base, hw.dma_base_addr);
    try std.testing.expect(memory_map.sdram.region.containsRange(hw.dma_base_addr, preview_bytes));
    var drv = CameraCeuDriver.init(hw.bus(), null);

    const landed = try drv.capturePreview224(&preview_buf, hw.dma_base_addr);
    try std.testing.expectEqual(@as(u32, preview_bytes), landed);
    try std.testing.expectEqual(@as(u32, 1), drv.capture_count);
    try std.testing.expectEqual(@as(u32, 0), hw.faked_cetcr_writes);
    try std.testing.expectEqual(@as(u32, 0), hw.cetcr);
    try std.testing.expectEqual(@as(u8, 0), preview_buf[0]);
    try std.testing.expectEqual(@as(u8, 10), preview_buf[10]);
    try std.testing.expectEqual(@as(u8, 13), preview_buf[preview_width + 10]);

    var small: [160 * 120]u8 = @splat(0);
    try resampleLuma(&preview_buf, preview_width, preview_height, preview_width, &small, 160, 120);
    try std.testing.expectEqual(preview_buf[0], small[0]);
    try std.testing.expect(small[160 * 60 + 80] != 0);

    drv.resetCeu();
    try std.testing.expectEqual(@as(u32, 1), hw.resets);
}

test "IMX708 AE telemetry and DW9807 VCM control read live registers with zero fake fallbacks" {
    var hw: MockCeuHw = .{};
    var cam_i2c: MockCameraI2c = .{};
    var drv = CameraCeuDriver.init(hw.bus(), cam_i2c.transport());

    try drv.probeImx708();
    try drv.setStreaming(true);
    try std.testing.expect(cam_i2c.streaming);

    const ae = drv.pollAeTelemetry();
    try std.testing.expect(ae.isComplete());
    try std.testing.expectEqual(@as(?u32, 16_000), ae.exposure_us);
    try std.testing.expectEqual(@as(?u16, 400), ae.iso);
    try std.testing.expectEqual(@as(?u8, 18), ae.aperture_tenths);

    // Base gain code 0 -> ISO 100; out-of-range gain code -> null ISO.
    cam_i2c.analog_gain = 0;
    cam_i2c.coarse_exposure = 250; // 4000 us
    const ae_base = drv.pollAeTelemetry();
    try std.testing.expectEqual(@as(?u32, 4_000), ae_base.exposure_us);
    try std.testing.expectEqual(@as(?u16, 100), ae_base.iso);

    cam_i2c.analog_gain = 1024;
    cam_i2c.coarse_exposure = 0;
    const ae_zero = drv.pollAeTelemetry();
    try std.testing.expectEqual(@as(?u32, null), ae_zero.exposure_us);
    try std.testing.expectEqual(@as(?u16, null), ae_zero.iso);
    try std.testing.expectEqual(@as(?u8, 18), ae_zero.aperture_tenths);

    // DW9807 VCM wake + 10-bit focus write/read round-trip.
    try drv.setVcmActive(true);
    try std.testing.expect(!cam_i2c.vcm_powered_down);
    try drv.setVcmPosition(620);
    try std.testing.expectEqual(@as(u10, 620), try drv.readVcmPosition());
    try drv.setVcmActive(false);
    try std.testing.expect(cam_i2c.vcm_powered_down);
}

test "PGM P5 serialization handles packed frames, padded strides, streaming sinks, and error bounds" {
    const src = [_]u8{
        0x10, 0x20, 0x30, 0xFF, // row 0 (3 pixels + 1 pad byte)
        0x40, 0x50, 0x60, 0xFF, // row 1 (3 pixels + 1 pad byte)
    };
    const expected_size = try pgmEncodedSize(3, 2);
    try std.testing.expectEqual(@as(usize, "P5\n3 2\n255\n".len + 6), expected_size);

    var out: [32]u8 = @splat(0);
    const pgm = try encodePgmStrided(3, 2, 4, &src, &out);
    try std.testing.expectEqualStrings("P5\n3 2\n255\n\x10\x20\x30\x40\x50\x60", pgm);

    // Packed helper matches identically.
    const packed_pixels = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50, 0x60 };
    var out2: [32]u8 = @splat(0);
    const pgm2 = try encodePgm(3, 2, &packed_pixels, &out2);
    try std.testing.expectEqualStrings(pgm, pgm2);

    // Streaming ByteSink helper emits exact identical byte sequence.
    const SliceSink = struct {
        buf: [32]u8 = @splat(0),
        len: usize = 0,
        fn sink(self: *@This()) ByteSink {
            return .{ .ptr = self, .writeAllFn = writeAll };
        }
        fn writeAll(raw: *anyopaque, chunk: []const u8) Error!void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            if (s.len + chunk.len > s.buf.len) return error.SinkWriteFailed;
            @memcpy(s.buf[s.len .. s.len + chunk.len], chunk);
            s.len += chunk.len;
        }
    };
    var ss: SliceSink = .{};
    const streamed_len = try writePgmToSink(ss.sink(), 3, 2, 4, &src);
    try std.testing.expectEqual(pgm.len, streamed_len);
    try std.testing.expectEqualStrings(pgm, ss.buf[0..ss.len]);

    // Boundary errors: tiny buffer, zero geometry, short source.
    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, encodePgm(3, 2, &packed_pixels, &tiny));
    try std.testing.expectError(error.InvalidGeometry, encodePgm(0, 2, &packed_pixels, &out));
    try std.testing.expectError(error.ShortCapture, encodePgm(3, 2, packed_pixels[0..4], &out));
}

test "unpowered camera, wrong chip ID, NACK, CEU timeout, and short capture fail honestly" {
    var frame_buf: [64]u8 = @splat(0);
    var hw: MockCeuHw = .{ .cam_pwr_en = false, .dma_target = &frame_buf };
    var cam_i2c: MockCameraI2c = .{};
    var drv = CameraCeuDriver.init(hw.bus(), cam_i2c.transport());

    // Unpowered camera blocks both CEU DMA and I2C, returning all-null AE telemetry.
    try std.testing.expect(!drv.isCameraPowered());
    try std.testing.expectError(error.NotPowered, drv.captureDmaFrame(8, 8, 8, hw.dma_base_addr));
    try std.testing.expectError(error.NotPowered, drv.probeImx708());
    try std.testing.expectError(error.NotPowered, drv.setVcmPosition(400));
    const ae_off = drv.pollAeTelemetry();
    try std.testing.expectEqual(@as(?u32, null), ae_off.exposure_us);
    try std.testing.expectEqual(@as(?u16, null), ae_off.iso);
    try std.testing.expectEqual(@as(?u8, null), ae_off.aperture_tenths);

    // Powered on, but sensor missing / NACK -> SensorNotFound / I2cFailed + null AE.
    hw.cam_pwr_en = true;
    cam_i2c.nack_all = true;
    try std.testing.expectError(error.I2cFailed, drv.probeImx708());
    try std.testing.expect(!drv.pollAeTelemetry().isComplete());

    cam_i2c.nack_all = false;
    cam_i2c.model_id = 0x5640; // Wrong sensor (OV5640)
    try std.testing.expectError(error.SensorNotFound, drv.probeImx708());
    const ae_wrong = drv.pollAeTelemetry();
    try std.testing.expectEqual(@as(?u32, null), ae_wrong.exposure_us);
    try std.testing.expectEqual(@as(?u8, null), ae_wrong.aperture_tenths);

    // CEU timeout, zero-byte no-signal, short capture, and invalid geometry/address.
    drv.capture_poll_limit = 8;
    hw.inject_timeout = true;
    try std.testing.expectError(error.CaptureTimeout, drv.captureDmaFrame(8, 8, 8, hw.dma_base_addr));

    hw.inject_timeout = false;
    hw.inject_short_bytes = 0;
    try std.testing.expectError(error.NoSignal, drv.captureDmaFrame(8, 8, 8, hw.dma_base_addr));

    hw.inject_short_bytes = 32;
    try std.testing.expectError(error.ShortCapture, drv.captureDmaFrame(8, 8, 8, hw.dma_base_addr));

    hw.inject_short_bytes = null;
    try std.testing.expectError(error.InvalidGeometry, drv.captureDmaFrame(0, 8, 8, hw.dma_base_addr));
    try std.testing.expectError(error.InvalidGeometry, drv.captureDmaFrame(8, 8, 4, hw.dma_base_addr));
    try std.testing.expectError(error.InvalidAddress, drv.captureDmaFrame(8, 8, 8, 0));
}
