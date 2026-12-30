//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Real-silicon Renesas RA8P1 `MIPI_CSI2` (`0x4034_7000`) + `VIN0` (`0x4034_7400`)
//! capture driver and `Sony IMX708 @ 0x1A` 2-lane CSI-2 SCCB initialization helper
//! for the Rev 1.1 Raspberry Pi Camera Module 3 (`SC1223`, 24 MHz onboard XVCLK).
//!
//! Hardware-truth notes:
//! - `0x4034_7000` is `MIPI_CSI2` and `0x4034_7400` is `VIN0` (HUM Ch 67, `ra8_hal/regs/{mipi_csi,vin}.zig`).
//! - Both share module-stop bit `MSTPCRC[17]` (`hal_mmio.mstp.ungateMipiCsi`).
//! - `VIN0` uses its own internal AXI bus-master DMA (`VNMB1..3`, 128-byte aligned),
//!   NOT `DMAC0`. Target on-chip 2 MiB SRAM (`0x2200_0000`) for preview or pause EPD
//!   during 12 MP full-res capture so CSI-2 + EPD + SDHI does not saturate 16-bit SDRAM.
//! - Emulator `test-emu` uses `camera_ceu_driver.zig` (`CEU @ 0x4034_8000`) as the
//!   emulation transport bridge; real Rev 1.1 silicon binds to this module.

const std = @import("std");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const camera_ceu = @import("camera_ceu_driver.zig");

/// RA8P1 `MIPI_CSI2` receiver register map (`0x4034_7000`, `ra8_hal/regs/mipi_csi.zig`).
pub const mipi_csi2 = struct {
    pub const base_addr: usize = 0x4034_7000;

    pub const off_mcg: usize = 0x000;
    pub const off_mct0: usize = 0x010;
    pub const off_mct2: usize = 0x018;
    pub const off_mct3: usize = 0x01C;
    pub const off_rtct: usize = 0x028;
    pub const off_rtst: usize = 0x02C;
    pub const off_epct: usize = 0x040;
    pub const off_emct: usize = 0x044;
    pub const off_mist: usize = 0x050;
    pub const off_dtel: usize = 0x060;
    pub const off_dteh: usize = 0x064;
    pub const off_rxst: usize = 0x070;
    pub const off_rxsc: usize = 0x074;
    pub const off_rxie: usize = 0x078;
    pub const off_dlst0: usize = 0x080;
    pub const off_dlsc0: usize = 0x084;
    pub const off_dlie0: usize = 0x088;
    pub const off_dlst1: usize = 0x090;
    pub const off_dlsc1: usize = 0x094;
    pub const off_dlie1: usize = 0x098;
    pub const off_vcst0: usize = 0x100;
    pub const off_vcsc0: usize = 0x104;
    pub const off_vcie0: usize = 0x108;
    pub const off_pmst: usize = 0x200;
    pub const off_pmsc: usize = 0x204;
    pub const off_pmie: usize = 0x208;

    pub const mct0_vdln_mask: u32 = 0x0000_000F;
    pub const mct0_vdln_2lanes: u32 = 0x0000_0002;
    pub const mct0_eccv13: u32 = 0x0100_0000;
    pub const mct3_rxen: u32 = 0x0000_0001;
    pub const rtct_vsrst: u32 = 0x0000_0001;
    pub const rtst_vsrsts: u32 = 0x0000_0001;

    pub const dtel_yuv422_8: u32 = 0x4000_0000;
    pub const dteh_rgb888: u32 = 0x0000_0010;
    pub const dteh_raw8: u32 = 0x0000_0400;
    pub const dteh_raw10: u32 = 0x0000_0800;
};

/// RA8P1 `VIN0` Video Input Module register map (`0x4034_7400`, HUM Ch 67, `ra8_hal/regs/vin.zig`).
pub const vin0 = struct {
    pub const base_addr: usize = 0x4034_7400;

    pub const off_mc: usize = 0x000;
    pub const off_ms: usize = 0x004;
    pub const off_fc: usize = 0x008;
    pub const off_slprc: usize = 0x00C;
    pub const off_elprc: usize = 0x010;
    pub const off_spprc: usize = 0x014;
    pub const off_epprc: usize = 0x018;
    pub const off_csi_ifmd: usize = 0x020;
    pub const off_csifld: usize = 0x024;
    pub const off_is: usize = 0x02C;
    pub const off_mb1: usize = 0x030;
    pub const off_mb2: usize = 0x034;
    pub const off_mb3: usize = 0x038;
    pub const off_lc: usize = 0x03C;
    pub const off_ie: usize = 0x040;
    pub const off_ints: usize = 0x044;
    pub const off_si: usize = 0x048;
    pub const off_mtcstop: usize = 0x054;
    pub const off_dmr: usize = 0x058;

    pub const mc_me: u32 = 0x0000_0001;
    pub const mc_bps: u32 = 0x0000_0002;
    pub const mc_en: u32 = 0x0000_0040;
    pub const mc_inf_shift: u5 = 16;
    pub const mc_inf_mask: u32 = 0x0007_0000;
    pub const mc_st: u32 = 0x0040_0000;
    pub const mc_clp_shift: u5 = 28;

    pub const fc_cc: u32 = 0x0000_0002;
    pub const ms_ca: u32 = 0x0000_0001;
    pub const ms_ma: u32 = 0x0001_0000;
    pub const int_fos: u32 = 0x0000_0001;
    pub const int_eof: u32 = 0x0000_0002;
    pub const int_fme: u32 = 0x0000_0020;
    pub const int_axi_err: u32 = 0x0000_8000;
    pub const int_w1c_mask: u32 = 0x8000_8000 | int_fos | int_eof | int_fme;

    pub const mtcstop_req: u32 = 0x0000_0001;
    pub const mtcstop_outstand: u32 = 0x003F_0000;

    /// `VNMB1..3` AXI DMA framebuffers MUST be 128-byte aligned (`addr & 0x7F == 0`).
    pub const mb_align_mask: u32 = 0x0000_007F;
    pub const st_settle_reads: usize = 10;
    /// Supports full 12 MP IMX708 sensor width (`4608x2592`) as well as binned preview.
    pub const max_dim: u16 = 4608;

    pub const csi_dt_yuv422_8: u8 = 0x1E;
    pub const csi_dt_rgb888: u8 = 0x24;
    pub const csi_dt_raw8: u8 = 0x2A;
    pub const csi_dt_raw10: u8 = 0x2B;
};

/// Sony `IMX708` (`0x1A` on `IIC1_CAM`) SCCB register definitions and 2-lane 24 MHz init table.
pub const imx708 = struct {
    pub const address: u7 = i2c.addr.imx708;
    pub const expected_model_id: u16 = 0x0708;

    pub const reg_model_id_hi: u16 = 0x0016;
    pub const reg_model_id_lo: u16 = 0x0017;
    pub const reg_mode_select: u16 = 0x0100;
    pub const reg_sw_reset: u16 = 0x0103;
    pub const reg_csi_data_format_hi: u16 = 0x0112;
    pub const reg_csi_data_format_lo: u16 = 0x0113;
    pub const reg_csi_lane_mode: u16 = 0x0114;
    pub const reg_exck_freq_hi: u16 = 0x0136;
    pub const reg_exck_freq_lo: u16 = 0x0137;
    pub const reg_coarse_exp_hi: u16 = 0x0202;
    pub const reg_coarse_exp_lo: u16 = 0x0203;
    pub const reg_ana_gain_hi: u16 = 0x0204;
    pub const reg_ana_gain_lo: u16 = 0x0205;
    pub const reg_x_output_size_hi: u16 = 0x034C;
    pub const reg_x_output_size_lo: u16 = 0x034D;
    pub const reg_y_output_size_hi: u16 = 0x034E;
    pub const reg_y_output_size_lo: u16 = 0x034F;
    pub const reg_binning_mode: u16 = 0x0900;

    pub const lane_mode_2lane: u8 = 0x01;
    pub const exck_24mhz_hi: u8 = 0x18;
    pub const exck_24mhz_lo: u8 = 0x00;

    pub const RegWrite = struct {
        reg: u16,
        val: u8,
    };

    /// Baseline 2-lane MIPI CSI-2 / 24 MHz XVCLK 2x2-binned RAW8 preview SCCB sequence.
    pub const preview_2lane_raw8_seq = [_]RegWrite{
        .{ .reg = reg_mode_select, .val = 0x00 }, // SW standby
        .{ .reg = reg_csi_lane_mode, .val = lane_mode_2lane }, // 2-lane CSI-2
        .{ .reg = reg_exck_freq_hi, .val = exck_24mhz_hi }, // 24.0 MHz XVCLK
        .{ .reg = reg_exck_freq_lo, .val = exck_24mhz_lo },
        .{ .reg = reg_csi_data_format_hi, .val = 0x08 }, // RAW8
        .{ .reg = reg_csi_data_format_lo, .val = 0x08 },
        .{ .reg = reg_binning_mode, .val = 0x01 }, // 2x2 binned preview
    };
};

pub const Error = error{
    NotPowered,
    InvalidLanes,
    InvalidGeometry,
    UnalignedFramebuffer,
    CsiResetTimeout,
    VinStopTimeout,
    FrameTimeout,
    SensorNotFound,
    I2cFailed,
};

pub const CaptureConfig = struct {
    lanes: u8 = 2,
    virtual_channel: u4 = 0,
    csi_data_type: u8 = vin0.csi_dt_raw8,
    width: u16 = 640,
    height: u16 = 480,
    stride_px: u16 = 640,
    /// 128-byte aligned AXI DMA destination buffers (`VNMB1..3`).
    mb1_addr: u32,
    mb2_addr: u32 = 0,
    mb3_addr: u32 = 0,
    bypass_csc: bool = true,
    continuous: bool = false,
    poll_limit: u32 = 4096,
};

pub const MipiVinDriver = struct {
    mmio: hal_mmio.MmioBus,
    i2c_bus: ?camera_ceu.I2cTransport = null,
    enforce_pwr_pin: bool = true,
    initialized: bool = false,
    streaming: bool = false,

    pub fn init(mmio: hal_mmio.MmioBus, i2c_bus: ?camera_ceu.I2cTransport) MipiVinDriver {
        return .{ .mmio = mmio, .i2c_bus = i2c_bus };
    }

    pub fn isCameraPowered(self: *const MipiVinDriver) bool {
        if (!self.enforce_pwr_pin) return true;
        const p = gpio.camera.pwr_en.port;
        const pcntr2 = hal_mmio.port_io.port0_base +
            @as(usize, p.bank) * hal_mmio.port_io.port_stride +
            hal_mmio.port_io.off_pcntr2;
        return ((self.mmio.read32(pcntr2) >> p.pin) & 1) != 0;
    }

    /// Ungate `MSTPCRC[17]`, reset & configure `MIPI_CSI2 (0x4034_7000)` + `VIN0 (0x4034_7400)`.
    pub fn configurePipeline(self: *MipiVinDriver, cfg: CaptureConfig) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        if (cfg.lanes != 1 and cfg.lanes != 2) return error.InvalidLanes;
        if (cfg.width == 0 or cfg.height == 0 or cfg.width > vin0.max_dim or cfg.height > vin0.max_dim or cfg.stride_px < cfg.width) {
            return error.InvalidGeometry;
        }
        if (cfg.mb1_addr == 0 or ((cfg.mb1_addr | cfg.mb2_addr | cfg.mb3_addr) & vin0.mb_align_mask) != 0) {
            return error.UnalignedFramebuffer;
        }

        // 1. Release MIPI_CSI2 + VIN0 shared module-stop (`MSTPCRC[17] = 0`).
        hal_mmio.mstp.ungateMipiCsi(self.mmio);

        // 2. Stop and reset MIPI_CSI2 receiver, wait for RTST.VSRSTS == 0.
        const csi = mipi_csi2.base_addr;
        self.mmio.write32(csi + mipi_csi2.off_mct3, 0);
        self.mmio.write32(csi + mipi_csi2.off_rtct, mipi_csi2.rtct_vsrst);
        var idle = false;
        for (0..cfg.poll_limit) |_| {
            if ((self.mmio.read32(csi + mipi_csi2.off_rtst) & mipi_csi2.rtst_vsrsts) == 0) {
                idle = true;
                break;
            }
        }
        if (!idle) return error.CsiResetTimeout;

        // 3. Program 2-lane CSI-2 receiver & data-type filter.
        self.mmio.write32(csi + mipi_csi2.off_mct0, (@as(u32, cfg.lanes) & mipi_csi2.mct0_vdln_mask) | mipi_csi2.mct0_eccv13);
        const dteh: u32 = switch (cfg.csi_data_type) {
            vin0.csi_dt_raw8 => mipi_csi2.dteh_raw8,
            vin0.csi_dt_raw10 => mipi_csi2.dteh_raw10,
            vin0.csi_dt_rgb888 => mipi_csi2.dteh_rgb888,
            else => 0,
        };
        const dtel: u32 = if (cfg.csi_data_type == vin0.csi_dt_yuv422_8) mipi_csi2.dtel_yuv422_8 else 0;
        self.mmio.write32(csi + mipi_csi2.off_dtel, dtel);
        self.mmio.write32(csi + mipi_csi2.off_dteh, dteh);

        // 4. Configure VIN0 preclip, CSI input selector, stride, and 128B-aligned AXI DMA buffers.
        const v = vin0.base_addr;
        self.mmio.write32(v + vin0.off_fc, 0);
        var mc: u32 = (@as(u32, 3) << vin0.mc_clp_shift); // clipping disabled for RAW bypass
        if (cfg.bypass_csc) mc |= vin0.mc_bps;
        self.mmio.write32(v + vin0.off_mc, mc);
        self.mmio.write32(v + vin0.off_csi_ifmd, @as(u32, cfg.virtual_channel) | (@as(u32, cfg.csi_data_type) << 8));
        self.mmio.write32(v + vin0.off_slprc, 0);
        self.mmio.write32(v + vin0.off_elprc, cfg.height - 1);
        self.mmio.write32(v + vin0.off_spprc, 0);
        self.mmio.write32(v + vin0.off_epprc, cfg.width - 1);
        self.mmio.write32(v + vin0.off_is, cfg.stride_px);
        self.mmio.write32(v + vin0.off_mb1, cfg.mb1_addr);
        self.mmio.write32(v + vin0.off_mb2, if (cfg.mb2_addr != 0) cfg.mb2_addr else cfg.mb1_addr);
        self.mmio.write32(v + vin0.off_mb3, if (cfg.mb3_addr != 0) cfg.mb3_addr else cfg.mb1_addr);
        self.mmio.write32(v + vin0.off_ie, vin0.int_fme);
        self.mmio.write32(v + vin0.off_ints, vin0.int_w1c_mask);
        self.mmio.barrier();
        self.initialized = true;
    }

    /// Start MIPI CSI-2 RX (`MCT3.RXEN=1`) and arm `VIN0` AXI DMA (`MC.ST` settle -> `MC.ME=1`).
    /// Clears stale `VIN0.INTS` (`FME`/`EOF`/`FOS`/`AXI_ERR`) before arming so Frame 2+ never
    /// triggers on latched Frame-1 completion bits.
    pub fn startCapture(self: *MipiVinDriver, continuous: bool) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        const csi = mipi_csi2.base_addr;
        const v = vin0.base_addr;

        self.mmio.write32(v + vin0.off_ints, vin0.int_w1c_mask);
        self.mmio.write32(csi + mipi_csi2.off_mct3, mipi_csi2.mct3_rxen);
        const mc_now = self.mmio.read32(v + vin0.off_mc) & ~vin0.mc_me;
        self.mmio.write32(v + vin0.off_mc, mc_now | vin0.mc_st);
        for (0..vin0.st_settle_reads) |_| {
            _ = self.mmio.read32(v + vin0.off_mc);
        }
        self.mmio.write32(v + vin0.off_mc, mc_now | vin0.mc_me);
        if (continuous) {
            self.mmio.write32(v + vin0.off_fc, vin0.fc_cc);
        }
        self.mmio.barrier();
        self.streaming = true;
    }

    /// Disarm `VIN0`, drain outstanding AXI transfers (`MTCSTOP.REQ`), and stop `MIPI_CSI2`.
    pub fn stopCapture(self: *MipiVinDriver, poll_limit: u32) Error!void {
        const v = vin0.base_addr;
        const csi = mipi_csi2.base_addr;
        self.mmio.write32(v + vin0.off_fc, 0);
        const mc_now = self.mmio.read32(v + vin0.off_mc);
        self.mmio.write32(v + vin0.off_mc, mc_now & ~vin0.mc_me);
        self.mmio.write32(v + vin0.off_mtcstop, vin0.mtcstop_req);
        var drained = false;
        for (0..poll_limit) |_| {
            if ((self.mmio.read32(v + vin0.off_mtcstop) & vin0.mtcstop_outstand) == 0) {
                drained = true;
                break;
            }
        }
        // Disable CSI-2 RX (`MCT3 = 0`) without asserting `RTCT.VSRST`, preserving
        // lane (`MCT0`) and datatype (`DTEL`/`DTEH`) registers for Frame 2+ captures.
        self.mmio.write32(csi + mipi_csi2.off_mct3, 0);
        self.mmio.write32(v + vin0.off_ints, vin0.int_w1c_mask);
        self.mmio.barrier();
        self.streaming = false;
        if (!drained) return error.VinStopTimeout;
    }

    /// Explicitly reset `MIPI_CSI2` (`RTCT.VSRST`), requiring `configurePipeline()` afterwards.
    pub fn resetCsi2(self: *MipiVinDriver, poll_limit: u32) Error!void {
        const csi = mipi_csi2.base_addr;
        self.mmio.write32(csi + mipi_csi2.off_mct3, 0);
        self.mmio.write32(csi + mipi_csi2.off_rtct, mipi_csi2.rtct_vsrst);
        self.streaming = false;
        self.initialized = false;
        for (0..@max(poll_limit, 1)) |_| {
            if ((self.mmio.read32(csi + mipi_csi2.off_rtst) & mipi_csi2.rtst_vsrsts) == 0) {
                self.mmio.barrier();
                return;
            }
        }
        return error.CsiResetTimeout;
    }

    /// Probe `IMX708` chip ID (`0x0016..0x0017 == 0x0708`), write the 2-lane 24 MHz SCCB
    /// configuration table, set output geometry, and optionally start streaming (`0x0100 = 1`).
    pub fn initImx708Sccb(self: *const MipiVinDriver, width: u16, height: u16, start_stream: bool) Error!void {
        if (!self.isCameraPowered()) return error.NotPowered;
        if (width == 0 or height == 0 or width > vin0.max_dim or height > vin0.max_dim) {
            return error.InvalidGeometry;
        }
        const bus = self.i2c_bus orelse return error.I2cFailed;
        const id_tx = [2]u8{ @truncate(imx708.reg_model_id_hi >> 8), @truncate(imx708.reg_model_id_hi & 0xFF) };
        var id_rx: [2]u8 = .{ 0, 0 };
        bus.writeRead(imx708.address, &id_tx, &id_rx) catch return error.I2cFailed;
        const model_id: u16 = (@as(u16, id_rx[0]) << 8) | id_rx[1];
        if (model_id != imx708.expected_model_id) return error.SensorNotFound;

        for (imx708.preview_2lane_raw8_seq) |entry| {
            const tx = [3]u8{ @truncate(entry.reg >> 8), @truncate(entry.reg & 0xFF), entry.val };
            bus.write(imx708.address, &tx) catch return error.I2cFailed;
        }
        const geom = [_]imx708.RegWrite{
            .{ .reg = imx708.reg_x_output_size_hi, .val = @truncate(width >> 8) },
            .{ .reg = imx708.reg_x_output_size_lo, .val = @truncate(width & 0xFF) },
            .{ .reg = imx708.reg_y_output_size_hi, .val = @truncate(height >> 8) },
            .{ .reg = imx708.reg_y_output_size_lo, .val = @truncate(height & 0xFF) },
        };
        for (geom) |entry| {
            const tx = [3]u8{ @truncate(entry.reg >> 8), @truncate(entry.reg & 0xFF), entry.val };
            bus.write(imx708.address, &tx) catch return error.I2cFailed;
        }
        if (start_stream) {
            const tx = [3]u8{ @truncate(imx708.reg_mode_select >> 8), @truncate(imx708.reg_mode_select & 0xFF), 0x01 };
            bus.write(imx708.address, &tx) catch return error.I2cFailed;
        }
    }
};

const FakeMipiVinHw = struct {
    cam_pwr_en: bool = true,
    mstpcrc: u32 = 0xFFFF_FFFF,
    csi_regs: [0x240 / 4]u32 = @splat(0),
    vin_regs: [0x80 / 4]u32 = @splat(0),
    csi_rtst_busy: u32 = 0,
    vin_outstand_polls: u32 = 0,
    vin_st_seen: bool = false,
    vin_mc_reads_after_st: usize = 0,

    fn bus(self: *FakeMipiVinHw) hal_mmio.MmioBus {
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
    fn bar(_: *anyopaque) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const s: *FakeMipiVinHw = @ptrCast(@alignCast(ptr));
        const p4_pcntr2 = hal_mmio.port_io.port0_base +
            @as(usize, gpio.camera.pwr_en.port.bank) * hal_mmio.port_io.port_stride +
            hal_mmio.port_io.off_pcntr2;
        if (addr == p4_pcntr2) return if (s.cam_pwr_en) (@as(u32, 1) << gpio.camera.pwr_en.port.pin) else 0;
        if (addr == hal_mmio.mstp.base_addr + hal_mmio.mstp.off_mstpcrc) return s.mstpcrc;
        if (addr >= mipi_csi2.base_addr and addr < mipi_csi2.base_addr + 0x240) {
            const off = addr - mipi_csi2.base_addr;
            if (off == mipi_csi2.off_rtst and s.csi_rtst_busy > 0) {
                s.csi_rtst_busy -= 1;
                return mipi_csi2.rtst_vsrsts;
            }
            return s.csi_regs[off / 4];
        }
        if (addr >= vin0.base_addr and addr < vin0.base_addr + 0x80) {
            const off = addr - vin0.base_addr;
            if (off == vin0.off_mc and s.vin_st_seen) s.vin_mc_reads_after_st += 1;
            if (off == vin0.off_mtcstop and s.vin_outstand_polls > 0) {
                s.vin_outstand_polls -= 1;
                return 0x0001_0000;
            }
            return s.vin_regs[off / 4];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const s: *FakeMipiVinHw = @ptrCast(@alignCast(ptr));
        if (addr == hal_mmio.mstp.base_addr + hal_mmio.mstp.off_mstpcrc) {
            s.mstpcrc = val;
            return;
        }
        if (addr >= mipi_csi2.base_addr and addr < mipi_csi2.base_addr + 0x240) {
            s.csi_regs[(addr - mipi_csi2.base_addr) / 4] = val;
            return;
        }
        if (addr >= vin0.base_addr and addr < vin0.base_addr + 0x80) {
            const off = addr - vin0.base_addr;
            if (off == vin0.off_mc and (val & vin0.mc_st) != 0) s.vin_st_seen = true;
            s.vin_regs[off / 4] = val;
        }
    }
};

const FakeImx708Bus = struct {
    model_id: u16 = imx708.expected_model_id,
    writes: usize = 0,
    lane_mode: u8 = 0,
    streaming: bool = false,
    out_w: u16 = 0,
    out_h: u16 = 0,

    fn transport(self: *FakeImx708Bus) camera_ceu.I2cTransport {
        return .{ .ptr = self, .writeFn = w, .writeReadFn = wr };
    }
    fn w(ptr: *anyopaque, addr: u7, data: []const u8) camera_ceu.Error!void {
        const s: *FakeImx708Bus = @ptrCast(@alignCast(ptr));
        if (addr != imx708.address or data.len != 3) return error.I2cFailed;
        const reg: u16 = (@as(u16, data[0]) << 8) | data[1];
        s.writes += 1;
        switch (reg) {
            imx708.reg_csi_lane_mode => s.lane_mode = data[2],
            imx708.reg_mode_select => s.streaming = (data[2] & 1) != 0,
            imx708.reg_x_output_size_hi => s.out_w = (s.out_w & 0x00FF) | (@as(u16, data[2]) << 8),
            imx708.reg_x_output_size_lo => s.out_w = (s.out_w & 0xFF00) | data[2],
            imx708.reg_y_output_size_hi => s.out_h = (s.out_h & 0x00FF) | (@as(u16, data[2]) << 8),
            imx708.reg_y_output_size_lo => s.out_h = (s.out_h & 0xFF00) | data[2],
            else => {},
        }
    }
    fn wr(ptr: *anyopaque, addr: u7, tx: []const u8, rx: []u8) camera_ceu.Error!void {
        const s: *FakeImx708Bus = @ptrCast(@alignCast(ptr));
        if (addr != imx708.address or tx.len != 2 or rx.len != 2) return error.I2cFailed;
        rx[0] = @truncate(s.model_id >> 8);
        rx[1] = @truncate(s.model_id & 0xFF);
    }
};

test "MIPI_CSI2 (0x4034_7000) + VIN0 (0x4034_7400) pipeline init, start, stop, and IMX708 SCCB helper" {
    var hw: FakeMipiVinHw = .{ .csi_rtst_busy = 2, .vin_outstand_polls = 2 };
    var sensor: FakeImx708Bus = .{};
    var drv = MipiVinDriver.init(hw.bus(), sensor.transport());

    try drv.configurePipeline(.{
        .width = 640,
        .height = 480,
        .stride_px = 640,
        .mb1_addr = 0x2204_0000, // 128-byte aligned on-chip SRAM preview buffer
    });
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcrc & hal_mmio.mstp.mstpcrc_mipi_csi);
    try std.testing.expectEqual(mipi_csi2.mct0_vdln_2lanes | mipi_csi2.mct0_eccv13, hw.csi_regs[mipi_csi2.off_mct0 / 4]);
    try std.testing.expectEqual(mipi_csi2.dteh_raw8, hw.csi_regs[mipi_csi2.off_dteh / 4]);
    try std.testing.expectEqual(@as(u32, 0x2204_0000), hw.vin_regs[vin0.off_mb1 / 4]);
    try std.testing.expectEqual(@as(u32, 639), hw.vin_regs[vin0.off_epprc / 4]);
    try std.testing.expectEqual(@as(u32, 479), hw.vin_regs[vin0.off_elprc / 4]);

    try drv.initImx708Sccb(640, 480, true);
    try std.testing.expectEqual(imx708.lane_mode_2lane, sensor.lane_mode);
    try std.testing.expectEqual(@as(u16, 640), sensor.out_w);
    try std.testing.expectEqual(@as(u16, 480), sensor.out_h);
    try std.testing.expect(sensor.streaming);

    try drv.startCapture(true);
    try std.testing.expectEqual(mipi_csi2.mct3_rxen, hw.csi_regs[mipi_csi2.off_mct3 / 4]);
    try std.testing.expect(hw.vin_st_seen);
    try std.testing.expect(hw.vin_mc_reads_after_st >= vin0.st_settle_reads);
    try std.testing.expect((hw.vin_regs[vin0.off_mc / 4] & vin0.mc_me) != 0);
    try std.testing.expectEqual(vin0.fc_cc, hw.vin_regs[vin0.off_fc / 4]);

    try drv.stopCapture(16);
    try std.testing.expectEqual(@as(u32, 0), hw.csi_regs[mipi_csi2.off_mct3 / 4]);
    try std.testing.expectEqual(@as(u32, 0), hw.vin_regs[vin0.off_mc / 4] & vin0.mc_me);
    // Frame-2 regression guard: stopCapture must preserve MCT0/DTEH (no RTCT.VSRST wipe) and W1C must clear FME & EOF.
    try std.testing.expect((vin0.int_w1c_mask & vin0.int_fme) != 0);
    try std.testing.expect((vin0.int_w1c_mask & vin0.int_eof) != 0);
    try std.testing.expectEqual(mipi_csi2.mct0_vdln_2lanes | mipi_csi2.mct0_eccv13, hw.csi_regs[mipi_csi2.off_mct0 / 4]);
    try std.testing.expectEqual(mipi_csi2.dteh_raw8, hw.csi_regs[mipi_csi2.off_dteh / 4]);

    // Frame 2 re-arm succeeds without re-running configurePipeline().
    try drv.startCapture(false);
    try std.testing.expect(drv.streaming);
    try std.testing.expectEqual(vin0.int_w1c_mask, hw.vin_regs[vin0.off_ints / 4]);
    try drv.stopCapture(16);

    // Full 12 MP IMX708 width (4608x2592) is accepted cleanly.
    try drv.configurePipeline(.{
        .width = 4608,
        .height = 2592,
        .stride_px = 4608,
        .mb1_addr = 0x6840_0000,
    });
    try std.testing.expectEqual(@as(u32, 4607), hw.vin_regs[vin0.off_epprc / 4]);
    try std.testing.expectEqual(@as(u32, 2591), hw.vin_regs[vin0.off_elprc / 4]);
}

test "MipiVinDriver rejects unpowered rail, misaligned VNMB buffers, invalid lanes, and wrong IMX708 ID" {
    var hw: FakeMipiVinHw = .{ .cam_pwr_en = false };
    var sensor: FakeImx708Bus = .{ .model_id = 0x1234 };
    var drv = MipiVinDriver.init(hw.bus(), sensor.transport());

    try std.testing.expectError(error.NotPowered, drv.configurePipeline(.{ .mb1_addr = 0x2204_0000 }));
    hw.cam_pwr_en = true;
    try std.testing.expectError(error.UnalignedFramebuffer, drv.configurePipeline(.{ .mb1_addr = 0x2204_0040 }));
    try std.testing.expectError(error.InvalidLanes, drv.configurePipeline(.{ .lanes = 4, .mb1_addr = 0x2204_0000 }));
    try std.testing.expectError(error.SensorNotFound, drv.initImx708Sccb(640, 480, false));
}
