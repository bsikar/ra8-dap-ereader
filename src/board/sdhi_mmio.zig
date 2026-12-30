//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding Renesas RA8P1 SDHI0/SDHI1 MMIO register driver and
//! `HardwareSdhiBlockIo` adapter for the Rev 1.1 microSD slot (`SDHI1` @
//! `0x4025_2400`, `MSTPCRC` bit 11, `SD_PWR_EN` P106, `SD_IO_REQ` P414,
//! `SD_CD_N` P406, `SD_READY` P407).
//!
//! Generic over `hal_mmio.MmioBus` so host unit tests exercise full SD
//! Physical Layer identification (`CMD0 -> CMD8 -> CMD55+ACMD41 -> CMD2 ->
//! CMD3 -> CMD9 -> CMD7`) and 512-byte PIO block reads/writes (`CMD17`/`CMD24`)
//! deterministically, while freestanding Cortex-M85 silicon and `ra8-emulator`
//! bind directly to `hal_mmio.HardwareMmio`.

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");

pub const SECTOR_SIZE: usize = 512;
pub const WORDS_PER_SECTOR: usize = SECTOR_SIZE / 4;

pub const SdhiError = error{
    IoError,
    Timeout,
    NotReady,
    MediaRemoved,
    OutOfRange,
    WriteProtected,
};

/// Renesas RA8P1 / RA8D2 SDHI0 & SDHI1 register definitions (HUM Ch 47).
pub const regs = struct {
    pub const base_addr: usize = 0x4025_2000;
    pub const stride: usize = 0x400;
    pub const channel_count: u8 = 2;

    pub const sdhi0_base: usize = base_addr;
    pub const sdhi1_base: usize = base_addr + stride;

    /// Module Stop Control Register C (`R_MSTP.MSTPCRC`, HUM Ch 11.2.8).
    pub const mstpcrc_addr: usize = 0x4020_3008;
    pub const mstp_sdhi0_bit: u32 = @as(u32, 1) << 12;
    pub const mstp_sdhi1_bit: u32 = @as(u32, 1) << 11;

    pub const off_sd_cmd: usize = 0x000;
    pub const off_sd_arg: usize = 0x008;
    pub const off_sd_stop: usize = 0x010;
    pub const off_sd_seccnt: usize = 0x014;
    pub const off_sd_rsp10: usize = 0x018;
    pub const off_sd_rsp32: usize = 0x020;
    pub const off_sd_rsp54: usize = 0x028;
    pub const off_sd_rsp76: usize = 0x030;
    pub const off_sd_info1: usize = 0x038;
    pub const off_sd_info2: usize = 0x03C;
    pub const off_sd_info1_mask: usize = 0x040;
    pub const off_sd_info2_mask: usize = 0x044;
    pub const off_sd_clk_ctrl: usize = 0x048;
    pub const off_sd_size: usize = 0x04C;
    pub const off_sd_option: usize = 0x050;
    pub const off_sd_buf0: usize = 0x060;
    pub const off_sdio_mode: usize = 0x068;
    pub const off_sd_dmaen: usize = 0x1B0;
    pub const off_soft_rst: usize = 0x1C0;
    pub const off_sdif_mode: usize = 0x1CC;
    pub const off_ext_swap: usize = 0x1E0;

    pub const info1_rspend: u32 = 0x0000_0001;
    /// `SD_INFO1.ACEND` bit 2: data access end (HUM Ch 47.2.9).
    pub const info1_acend: u32 = 0x0000_0004;

    /// `SD_INFO2` error and status flags (HUM Ch 47.2.10).
    pub const info2_cmde: u32 = 0x0000_0001;
    pub const info2_crce: u32 = 0x0000_0002;
    pub const info2_ende: u32 = 0x0000_0004;
    pub const info2_dto: u32 = 0x0000_0008;
    pub const info2_ilw: u32 = 0x0000_0010;
    pub const info2_ilr: u32 = 0x0000_0020;
    pub const info2_rspt: u32 = 0x0000_0040;
    pub const info2_dat0: u32 = 0x0000_0080;
    pub const info2_bre: u32 = 0x0000_0100;
    pub const info2_bwe: u32 = 0x0000_0200;
    pub const info2_sclkdiven: u32 = 0x0000_2000;
    pub const info2_cbsy: u32 = 0x0000_4000;
    pub const info2_ila: u32 = 0x0000_8000;
    pub const info2_timeout_mask: u32 = info2_dto | info2_rspt;
    pub const info2_err_mask: u32 =
        info2_cmde | info2_crce | info2_ende | info2_dto | info2_ilw | info2_ilr | info2_rspt | info2_ila;

    pub const soft_rst_assert: u32 = 0x0000_0000;
    pub const soft_rst_release: u32 = 0x0000_0001;
    /// `SD_CLK_CTRL.CLKEN` bit 8 must be 1 for `SD1CLK` to clock on silicon.
    pub const clk_ctrl_clken: u32 = 0x0000_0100;
    /// `PCLKA (120 MHz) / 512 = 234.375 kHz` (`<= 400 kHz` SD identification spec).
    pub const clk_div_512: u32 = 0x0000_0080;
    /// `PCLKA (120 MHz) / 4 = 30 MHz` (`<= 50 MHz` post-identification data clock).
    pub const clk_div_4: u32 = 0x0000_0001;
    pub const clk_ctrl_init: u32 = clk_ctrl_clken | clk_div_512;
    pub const clk_ctrl_data: u32 = clk_ctrl_clken | clk_div_4;
    pub const clk_ctrl_default: u32 = clk_ctrl_init;
    pub const option_bus_1bit: u32 = 0x0000_C0E0;
    pub const option_bus_4bit: u32 = 0x0000_40E0;

    /// `SD_CMD.CMDTYP = 0b01` (`0x40`): application-specific command (ACMD, HUM Ch 47.2.1).
    pub const cmd_type_acmd: u32 = 0x0000_0040;
    pub const cmd_go_idle: u32 = 0;
    pub const cmd_send_cid: u32 = 2;
    pub const cmd_send_rca: u32 = 3;
    pub const cmd_set_bus_width: u32 = 6;
    pub const cmd_select_card: u32 = 7;
    pub const cmd_send_if_cond: u32 = 8;
    pub const cmd_send_csd: u32 = 9;
    pub const cmd_stop_transmission: u32 = 12;
    pub const cmd_read_single: u32 = 17;
    pub const cmd_write_single: u32 = 24;
    pub const cmd_sd_send_op_cond: u32 = 41;
    pub const cmd_app_cmd: u32 = 55;
    pub const acmd_set_bus_width: u32 = cmd_type_acmd | cmd_set_bus_width;
    pub const acmd_sd_send_op_cond: u32 = cmd_type_acmd | cmd_sd_send_op_cond;

    /// `ra8-emulator` synthetic CID fill word (`"RA8D"`).
    pub const emu_cid_word: u32 = 0x5241_3844;

    pub const acmd6_arg_4bit: u32 = 0x0000_0002;

    pub const cmd8_arg_vhs_2v7_3v6: u32 = 0x0000_01AA;
    pub const acmd41_arg_hcs_3v3: u32 = 0x40FF_8000;
    pub const ocr_busy_mask: u32 = 0x8000_0000;
    pub const ocr_ccs_mask: u32 = 0x4000_0000;
    pub const r1_app_cmd_mask: u32 = 0x0000_0020;
    pub const r1_error_mask: u32 = 0xFDF9_0008;

    pub fn base(channel: u8) ?usize {
        if (channel >= channel_count) return null;
        return base_addr + @as(usize, channel) * stride;
    }

    pub fn mstpBit(channel: u8) ?u32 {
        return switch (channel) {
            0 => mstp_sdhi0_bit,
            1 => mstp_sdhi1_bit,
            else => null,
        };
    }
};

/// Pack 128-bit SD R2 response (`SD_RSP10..SD_RSP76`, low word first) into
/// MSB-first `[16]u8` matching `fw_drv_comms.sdhi.{CidInfo,CsdInfo}.decode`.
///
/// Real RA8P1 SDHI silicon strips CRC7+stop and right-aligns bits `[127:8]` into
/// `[119:0]`, so `SD_RSP76[31:24]` is ALWAYS `0x00` for both `CID` (all valid
/// Manufacturer IDs) and `CSD` (v1.0/v2.0), whereas unshifted emulator words
/// populate `SD_RSP76[31:24]` directly (`0x52` for `"RA8D"` CID, `0x40` for CSD v2.0).
pub fn packR2Response(rsp: [4]u32, out: *[16]u8) void {
    const silicon_shifted = (rsp[3] >> 24) == 0;
    if (silicon_shifted) {
        const w3 = (rsp[3] << 8) | (rsp[2] >> 24);
        const w2 = (rsp[2] << 8) | (rsp[1] >> 24);
        const w1 = (rsp[1] << 8) | (rsp[0] >> 24);
        const w0 = rsp[0] << 8;
        std.mem.writeInt(u32, out[0..4], w3, .big);
        std.mem.writeInt(u32, out[4..8], w2, .big);
        std.mem.writeInt(u32, out[8..12], w1, .big);
        std.mem.writeInt(u32, out[12..16], w0, .big);
        return;
    }
    std.mem.writeInt(u32, out[0..4], rsp[3], .big);
    std.mem.writeInt(u32, out[4..8], rsp[2], .big);
    std.mem.writeInt(u32, out[8..12], rsp[1], .big);
    std.mem.writeInt(u32, out[12..16], rsp[0], .big);
}

pub fn cancelModuleStop(mmio: hal_mmio.MmioBus, channel: u8) bool {
    const bit = regs.mstpBit(channel) orelse return false;
    mmio.write32(regs.mstpcrc_addr, mmio.read32(regs.mstpcrc_addr) & ~bit);
    _ = mmio.read32(regs.mstpcrc_addr);
    mmio.barrier();
    return true;
}

pub fn assertModuleStop(mmio: hal_mmio.MmioBus, channel: u8) bool {
    const bit = regs.mstpBit(channel) orelse return false;
    mmio.write32(regs.mstpcrc_addr, mmio.read32(regs.mstpcrc_addr) | bit);
    _ = mmio.read32(regs.mstpcrc_addr);
    mmio.barrier();
    return true;
}

pub fn initController(mmio: hal_mmio.MmioBus, channel: u8) bool {
    const b = regs.base(channel) orelse return false;
    if (!cancelModuleStop(mmio, channel)) return false;

    mmio.write32(b + regs.off_sd_info1, 0);
    mmio.write32(b + regs.off_soft_rst, regs.soft_rst_assert);
    mmio.write32(b + regs.off_soft_rst, regs.soft_rst_release);
    mmio.write32(b + regs.off_sd_clk_ctrl, regs.clk_ctrl_default);
    mmio.write32(b + regs.off_sdio_mode, 0);
    mmio.write32(b + regs.off_sd_dmaen, 0);
    mmio.write32(b + regs.off_sdif_mode, 0);
    mmio.write32(b + regs.off_ext_swap, 0);
    mmio.write32(b + regs.off_sd_option, regs.option_bus_1bit);
    mmio.write32(b + regs.off_sd_info1_mask, 0);
    mmio.write32(b + regs.off_sd_info2_mask, 0);
    mmio.write32(b + regs.off_sd_info2, 0);
    mmio.barrier();
    return true;
}

pub fn deinitController(mmio: hal_mmio.MmioBus, channel: u8) void {
    const b = regs.base(channel) orelse return;
    mmio.write32(b + regs.off_soft_rst, regs.soft_rst_assert);
    mmio.write32(b + regs.off_sd_info1, 0);
    mmio.write32(b + regs.off_sd_info2, 0);
    mmio.write32(b + regs.off_sd_info1_mask, 0);
    mmio.write32(b + regs.off_sd_info2_mask, 0);
    mmio.write32(b + regs.off_sd_clk_ctrl, 0);
    mmio.barrier();
    _ = assertModuleStop(mmio, channel);
}

/// Update `SD_CLK_CTRL` safely (HUM Ch 47.2.15): disable `CLKEN`, program the
/// new divider, then re-enable `CLKEN`.
pub fn setClockCtrl(mmio: hal_mmio.MmioBus, channel: u8, clk_ctrl: u32) bool {
    const b = regs.base(channel) orelse return false;
    mmio.write32(b + regs.off_sd_clk_ctrl, clk_ctrl & ~regs.clk_ctrl_clken);
    mmio.write32(b + regs.off_sd_clk_ctrl, clk_ctrl);
    mmio.barrier();
    return true;
}

fn info2ErrorToSdhi(info2: u32) SdhiError {
    const errs = info2 & regs.info2_err_mask;
    if ((errs & regs.info2_timeout_mask) != 0 and (errs & ~regs.info2_timeout_mask) == 0) {
        return SdhiError.Timeout;
    }
    return SdhiError.IoError;
}

fn clearInfo2Errors(mmio: hal_mmio.MmioBus, base: usize) void {
    mmio.write32(base + regs.off_sd_info2, ~regs.info2_err_mask);
}

fn waitInfo2Flag(mmio: hal_mmio.MmioBus, base: usize, mask: u32, budget: u32) SdhiError!void {
    for (0..budget) |_| {
        const info2 = mmio.read32(base + regs.off_sd_info2);
        if ((info2 & regs.info2_err_mask) != 0) {
            clearInfo2Errors(mmio, base);
            return info2ErrorToSdhi(info2);
        }
        if ((info2 & mask) != 0) return;
    }
    return SdhiError.Timeout;
}

fn waitAcend(mmio: hal_mmio.MmioBus, base: usize, budget: u32) SdhiError!void {
    for (0..budget) |_| {
        const info2 = mmio.read32(base + regs.off_sd_info2);
        if ((info2 & regs.info2_err_mask) != 0) {
            clearInfo2Errors(mmio, base);
            mmio.write32(base + regs.off_sd_info1, ~regs.info1_acend);
            return info2ErrorToSdhi(info2);
        }
        const info1 = mmio.read32(base + regs.off_sd_info1);
        if ((info1 & regs.info1_acend) != 0) {
            const err2 = mmio.read32(base + regs.off_sd_info2);
            mmio.write32(base + regs.off_sd_info1, ~regs.info1_acend);
            if ((err2 & regs.info2_err_mask) != 0) {
                clearInfo2Errors(mmio, base);
                return info2ErrorToSdhi(err2);
            }
            return;
        }
    }
    return SdhiError.Timeout;
}

/// Issue an SD/ACMD command, check `SD_INFO2` hardware errors on every poll,
/// wait for `SD_INFO1.RSPEND`, and clear `RSPEND` via W0C write.
pub fn sendCommandChecked(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    cmd: u32,
    arg: u32,
    budget: u32,
) SdhiError![4]u32 {
    const b = regs.base(channel) orelse return SdhiError.IoError;
    mmio.write32(b + regs.off_sd_info1, ~(regs.info1_rspend | regs.info1_acend));
    clearInfo2Errors(mmio, b);
    mmio.write32(b + regs.off_sd_arg, arg);
    mmio.write32(b + regs.off_sd_cmd, cmd);

    for (0..budget) |_| {
        const info2 = mmio.read32(b + regs.off_sd_info2);
        if ((info2 & regs.info2_err_mask) != 0) {
            clearInfo2Errors(mmio, b);
            mmio.write32(b + regs.off_sd_info1, ~regs.info1_rspend);
            return info2ErrorToSdhi(info2);
        }
        const info1 = mmio.read32(b + regs.off_sd_info1);
        if ((info1 & regs.info1_rspend) != 0) {
            const err2 = mmio.read32(b + regs.off_sd_info2);
            if ((err2 & regs.info2_err_mask) != 0) {
                clearInfo2Errors(mmio, b);
                mmio.write32(b + regs.off_sd_info1, ~regs.info1_rspend);
                return info2ErrorToSdhi(err2);
            }
            const rsp = [4]u32{
                mmio.read32(b + regs.off_sd_rsp10),
                mmio.read32(b + regs.off_sd_rsp32),
                mmio.read32(b + regs.off_sd_rsp54),
                mmio.read32(b + regs.off_sd_rsp76),
            };
            mmio.write32(b + regs.off_sd_info1, ~regs.info1_rspend);
            return rsp;
        }
    }
    return SdhiError.Timeout;
}

pub fn sendCommand(mmio: hal_mmio.MmioBus, channel: u8, cmd: u32, arg: u32, budget: u32) ?[4]u32 {
    return sendCommandChecked(mmio, channel, cmd, arg, budget) catch return null;
}

fn readSingleBlockInternal(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    out: *[SECTOR_SIZE]u8,
    budget: u32,
    require_acend: bool,
) SdhiError!void {
    const b = regs.base(channel) orelse return SdhiError.IoError;
    mmio.write32(b + regs.off_sd_stop, 0);
    mmio.write32(b + regs.off_sd_size, SECTOR_SIZE);

    const rsp = try sendCommandChecked(mmio, channel, regs.cmd_read_single, card_addr, budget);
    if ((rsp[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

    try waitInfo2Flag(mmio, b, regs.info2_bre, budget);
    for (0..WORDS_PER_SECTOR) |w| {
        const word = mmio.read32(b + regs.off_sd_buf0);
        std.mem.writeInt(u32, out[w * 4 ..][0..4], word, .little);
    }
    if (require_acend) {
        try waitAcend(mmio, b, budget);
    } else {
        const err2 = mmio.read32(b + regs.off_sd_info2);
        if ((err2 & regs.info2_err_mask) != 0) {
            clearInfo2Errors(mmio, b);
            return info2ErrorToSdhi(err2);
        }
        mmio.write32(b + regs.off_sd_info1, ~regs.info1_acend);
    }
    mmio.write32(b + regs.off_sd_info2, ~(regs.info2_bre | regs.info2_err_mask));
}

pub fn readSingleBlock(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    out: *[SECTOR_SIZE]u8,
    budget: u32,
) SdhiError!void {
    return readSingleBlockInternal(mmio, channel, card_addr, out, budget, true);
}

fn writeSingleBlockInternal(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    data: *const [SECTOR_SIZE]u8,
    budget: u32,
    require_acend: bool,
) SdhiError!void {
    const b = regs.base(channel) orelse return SdhiError.IoError;
    mmio.write32(b + regs.off_sd_stop, 0);
    mmio.write32(b + regs.off_sd_size, SECTOR_SIZE);

    const rsp = try sendCommandChecked(mmio, channel, regs.cmd_write_single, card_addr, budget);
    if ((rsp[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

    try waitInfo2Flag(mmio, b, regs.info2_bwe, budget);
    for (0..WORDS_PER_SECTOR) |w| {
        const word = std.mem.readInt(u32, data[w * 4 ..][0..4], .little);
        mmio.write32(b + regs.off_sd_buf0, word);
    }
    if (require_acend) {
        try waitAcend(mmio, b, budget);
    } else {
        const err2 = mmio.read32(b + regs.off_sd_info2);
        if ((err2 & regs.info2_err_mask) != 0) {
            clearInfo2Errors(mmio, b);
            return info2ErrorToSdhi(err2);
        }
        mmio.write32(b + regs.off_sd_info1, ~regs.info1_acend);
    }
    mmio.write32(b + regs.off_sd_info2, ~(regs.info2_bwe | regs.info2_err_mask));
}

pub fn writeSingleBlock(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    data: *const [SECTOR_SIZE]u8,
    budget: u32,
) SdhiError!void {
    return writeSingleBlockInternal(mmio, channel, card_addr, data, budget, true);
}

/// Switch an initialized SD card in `tran` state to 4-bit bus width via
/// `CMD55(RCA)` + `ACMD6(0x2)` (`CMDTYP=0x40 | 6`) and update `SD_OPTION` to 4-bit (`0x40E0`).
/// Returns `true` when 4-bit mode is active, `false` if the card declined (stays 1-bit).
pub fn switchBusWidth4Bit(mmio: hal_mmio.MmioBus, channel: u8, rca: u16, budget: u32) bool {
    const b = regs.base(channel) orelse return false;
    const rca_arg = @as(u32, rca) << 16;
    const r55 = sendCommand(mmio, channel, regs.cmd_app_cmd, rca_arg, budget) orelse return false;
    if ((r55[0] & regs.r1_app_cmd_mask) == 0 or (r55[0] & regs.r1_error_mask) != 0) return false;
    const r6 = sendCommand(mmio, channel, regs.acmd_set_bus_width, regs.acmd6_arg_4bit, budget) orelse return false;
    if ((r6[0] & regs.r1_error_mask) != 0) return false;
    mmio.write32(b + regs.off_sd_option, regs.option_bus_4bit);
    mmio.barrier();
    return true;
}

/// Optional microsecond delay hook for silicon rail power-down guards (`>= 1 us`).
pub const DelayUsFn = *const fn (ctx: ?*anyopaque, us: u32) void;

/// Freestanding SDHI1 microSD block driver with safe `+3V3_SD` (`SD_PWR_EN`)
/// and `TMUX1511` (`SD_IO_REQ`) rail sequencing and `fw_drv_comms.BlockIo`
/// comptime binder.
pub const HardwareSdhiBlockIo = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8 = 1,
    pwr_en: bsp_bindings.HardwareGpioPin,
    io_req: bsp_bindings.HardwareGpioPin,
    cd_n: bsp_bindings.HardwareGpioPin,
    ready: bsp_bindings.HardwareGpioPin,
    poll_budget: u32 = 65_536,
    /// Bounded poll iterations waiting for `SD_READY` (`P407`, U103 12-28 ms delay) before `CMD0`.
    ready_poll_budget: u32 = 4_000_000,
    acmd41_max_rounds: u16 = 1000,
    /// Optional microsecond delay hook; defaults to >= 1 us MMIO-readback guard loop on teardown.
    delay_us_fn: ?DelayUsFn = null,
    delay_ctx: ?*anyopaque = null,
    /// Minimum `SD_IO_REQ=0 -> SD_PWR_EN=0` guard time in microseconds (`>= 1 us`).
    power_down_guard_us: u32 = 2,

    rails_powered: bool = false,
    card_initialized: bool = false,
    /// Require `SD_INFO1.ACEND` after PIO FIFO transfers (true on RA8P1 silicon;
    /// cleared only when `ra8-emulator`'s synthetic SDHI stub is detected at init).
    wait_acend: bool = true,
    high_capacity: bool = true,
    bus_width_bits: u8 = 1,
    rca: u16 = 0,
    cid: [16]u8 = @splat(0),
    csd: [16]u8 = @splat(0),
    reads: u32 = 0,
    writes: u32 = 0,
    power_down_guard_count: u32 = 0,

    pub fn init(mmio: hal_mmio.MmioBus) HardwareSdhiBlockIo {
        return .{
            .mmio = mmio,
            .channel = 1,
            .pwr_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.microsd.pwr_en),
            .io_req = bsp_bindings.HardwareGpioPin.init(mmio, gpio.microsd.io_req),
            .cd_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.microsd.cd_n),
            .ready = bsp_bindings.HardwareGpioPin.init(mmio, gpio.microsd.ready),
        };
    }

    /// Mechanical card-detect (`SD_CD_N` P406, active-low).
    pub fn isCardInserted(self: *const HardwareSdhiBlockIo) bool {
        return !self.cd_n.readHigh();
    }

    /// Hardware power+isolation ready (`SD_READY` P407).
    pub fn isReadyPinHigh(self: *const HardwareSdhiBlockIo) bool {
        return self.ready.readHigh();
    }

    /// Poll `SD_READY` (`P407`) until HIGH (`U103` 12-28 ms supervisor delay) before `CMD0`.
    pub fn waitSdReady(self: *const HardwareSdhiBlockIo) bool {
        for (0..self.ready_poll_budget) |_| {
            if (self.isReadyPinHigh()) return true;
        }
        return false;
    }

    /// Power up `+3V3_SD` (`SD_PWR_EN`) before closing `TMUX1511` (`SD_IO_REQ`).
    pub fn powerUpRails(self: *HardwareSdhiBlockIo) void {
        self.pwr_en.writeHigh(true);
        self.mmio.barrier();
        self.io_req.writeHigh(true);
        self.mmio.barrier();
        self.rails_powered = true;
    }

    /// Safe reverse rail teardown (`SD_IO_REQ=0` -> `>= 1 us` guard -> `SD_PWR_EN=0`)
    /// so `TMUX1511` isolates before `+3V3_SD` drops and triggers zero `SD_UNSAFE_HOT_EJECT` faults.
    pub fn powerDownRails(self: *HardwareSdhiBlockIo) void {
        deinitController(self.mmio, self.channel);
        self.io_req.writeHigh(false);
        self.mmio.barrier();
        const guard_us = @max(self.power_down_guard_us, 1);
        if (self.delay_us_fn) |delay_fn| {
            delay_fn(self.delay_ctx, guard_us);
        } else {
            // Freestanding >= 1 us guard via bounded Port 4 input reads (guaranteed not optimized away).
            const reads_per_us: u32 = 16;
            for (0..guard_us * reads_per_us) |_| {
                _ = self.ready.readHigh();
            }
        }
        self.power_down_guard_count +|= 1;
        self.pwr_en.writeHigh(false);
        self.mmio.barrier();
        self.rails_powered = false;
        self.card_initialized = false;
        self.bus_width_bits = 1;
        self.rca = 0;
    }

    /// Run SD Physical Layer identification (`SD_READY` poll -> `CMD0 -> CMD8 -> ACMD41 ->
    /// CMD2 -> CMD3 -> CMD9 -> CMD7 -> ACMD6 4-bit`) to move the card into `tran` state.
    pub fn probeAndInitCard(self: *HardwareSdhiBlockIo) SdhiError!void {
        self.card_initialized = false;
        self.bus_width_bits = 1;
        if (!self.isCardInserted()) return SdhiError.MediaRemoved;

        self.powerUpRails();
        errdefer self.powerDownRails();
        if (!self.waitSdReady()) return SdhiError.NotReady;
        if (!initController(self.mmio, self.channel)) return SdhiError.IoError;
        const base = regs.base(self.channel) orelse return SdhiError.IoError;
        const idle_info2 = self.mmio.read32(base + regs.off_sd_info2);

        // CMD0: GO_IDLE_STATE (runs at <= 400 kHz init clock /512)
        _ = try sendCommandChecked(self.mmio, self.channel, regs.cmd_go_idle, 0, self.poll_budget);
        // CMD8: SEND_IF_COND (echo 0x1AA)
        const r8 = try sendCommandChecked(
            self.mmio,
            self.channel,
            regs.cmd_send_if_cond,
            regs.cmd8_arg_vhs_2v7_3v6,
            self.poll_budget,
        );
        if ((r8[0] & 0x0FFF) != regs.cmd8_arg_vhs_2v7_3v6) return SdhiError.IoError;

        // CMD55 + ACMD41 (SD_CMD.CMDTYP=0x40 | 41) until OCR busy bit clears
        var ocr: u32 = 0;
        var ready = false;
        for (0..self.acmd41_max_rounds) |_| {
            const r55 = try sendCommandChecked(self.mmio, self.channel, regs.cmd_app_cmd, 0, self.poll_budget);
            if ((r55[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;
            const r41 = try sendCommandChecked(
                self.mmio,
                self.channel,
                regs.acmd_sd_send_op_cond,
                regs.acmd41_arg_hcs_3v3,
                self.poll_budget,
            );
            if ((r41[0] & regs.ocr_busy_mask) != 0) {
                ocr = r41[0];
                ready = true;
                break;
            }
        }
        if (!ready) return SdhiError.Timeout;
        self.high_capacity = (ocr & regs.ocr_ccs_mask) != 0;

        // CMD2: ALL_SEND_CID
        const r2 = try sendCommandChecked(self.mmio, self.channel, regs.cmd_send_cid, 0, self.poll_budget);
        if (r2[0] == 0 and r2[1] == 0 and r2[2] == 0 and r2[3] == 0) return SdhiError.NotReady;
        packR2Response(r2, &self.cid);

        // CMD3: SEND_RELATIVE_ADDR
        const r3 = try sendCommandChecked(self.mmio, self.channel, regs.cmd_send_rca, 0, self.poll_budget);
        if ((r3[0] & 0x0000_E000) != 0) return SdhiError.IoError;
        self.rca = @truncate(r3[0] >> 16);
        if (self.rca == 0) return SdhiError.NotReady;

        // CMD9: SEND_CSD
        const rca_arg = @as(u32, self.rca) << 16;
        const r9 = try sendCommandChecked(self.mmio, self.channel, regs.cmd_send_csd, rca_arg, self.poll_budget);
        if (r9[0] == 0 and r9[1] == 0 and r9[2] == 0 and r9[3] == 0) return SdhiError.NotReady;
        packR2Response(r9, &self.csd);

        // CMD7: SELECT_CARD -> tran state
        const r7 = try sendCommandChecked(self.mmio, self.channel, regs.cmd_select_card, rca_arg, self.poll_budget);
        if ((r7[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

        // CMD55 + ACMD6: switch to 4-bit bus width (gracefully falls back to 1-bit if declined).
        if (switchBusWidth4Bit(self.mmio, self.channel, self.rca, self.poll_budget)) {
            self.bus_width_bits = 4;
        }

        // Card is now in `tran` state: raise SD1CLK from /512 (234.375 kHz) to /4 (30 MHz).
        if (!setClockCtrl(self.mmio, self.channel, regs.clk_ctrl_data)) return SdhiError.IoError;

        // `ra8-emulator` synthetic SDHI omits `SD_INFO1.ACEND` and `SD_INFO2.{SCLKDIVEN,DAT0}`
        // while returning unshifted `"RA8D"` CID words. Require `ACEND` unconditionally on silicon.
        const is_emu_stub = (idle_info2 & (regs.info2_sclkdiven | regs.info2_dat0)) == 0 and
            r2[0] == regs.emu_cid_word and r2[1] == regs.emu_cid_word and
            r2[2] == regs.emu_cid_word and r2[3] == regs.emu_cid_word and
            (r9[3] >> 24) != 0;
        self.wait_acend = !is_emu_stub;

        self.card_initialized = true;
    }

    pub fn readCidCsd(self: *HardwareSdhiBlockIo, cid_out: *[16]u8, csd_out: *[16]u8) SdhiError!void {
        if (!self.isCardInserted()) {
            self.card_initialized = false;
            return SdhiError.MediaRemoved;
        }
        try self.probeAndInitCard();
        cid_out.* = self.cid;
        csd_out.* = self.csd;
    }

    fn cardBlockAddr(self: *const HardwareSdhiBlockIo, lba: u32) SdhiError!u32 {
        if (self.high_capacity) return lba;
        return std.math.mul(u32, lba, SECTOR_SIZE) catch SdhiError.OutOfRange;
    }

    pub fn readSector(self: *HardwareSdhiBlockIo, lba: u32, out: *[SECTOR_SIZE]u8) SdhiError!void {
        if (!self.isCardInserted()) {
            self.card_initialized = false;
            return SdhiError.MediaRemoved;
        }
        if (!self.card_initialized) return SdhiError.NotReady;
        const addr = try self.cardBlockAddr(lba);
        try readSingleBlockInternal(self.mmio, self.channel, addr, out, self.poll_budget, self.wait_acend);
        self.reads +|= 1;
    }

    pub fn writeSector(self: *HardwareSdhiBlockIo, lba: u32, data: *const [SECTOR_SIZE]u8) SdhiError!void {
        if (!self.isCardInserted()) {
            self.card_initialized = false;
            return SdhiError.MediaRemoved;
        }
        if (!self.card_initialized) return SdhiError.NotReady;
        const addr = try self.cardBlockAddr(lba);
        try writeSingleBlockInternal(self.mmio, self.channel, addr, data, self.poll_budget, self.wait_acend);
        self.writes +|= 1;
    }

    pub fn syncHardware(self: *HardwareSdhiBlockIo) SdhiError!void {
        if (!self.isCardInserted()) {
            self.card_initialized = false;
            return SdhiError.MediaRemoved;
        }
        self.mmio.barrier();
    }

    /// Comptime binder producing `fw_drv_comms.bus.BlockIo` (or any structurally
    /// matching block I/O vtable).
    pub fn bind(self: *HardwareSdhiBlockIo, comptime TargetBlockIo: type) TargetBlockIo {
        const ReadFn = @typeInfo(@FieldType(TargetBlockIo, "readSector")).pointer.child;
        const ErrSet = @typeInfo(@typeInfo(ReadFn).@"fn".return_type.?).error_union.error_set;

        const Glue = struct {
            fn mapErr(err: SdhiError) ErrSet {
                return switch (err) {
                    SdhiError.IoError => ErrSet.IoError,
                    SdhiError.Timeout => ErrSet.Timeout,
                    SdhiError.NotReady => ErrSet.NotReady,
                    SdhiError.MediaRemoved => ErrSet.MediaRemoved,
                    SdhiError.OutOfRange => ErrSet.OutOfRange,
                    SdhiError.WriteProtected => ErrSet.WriteProtected,
                };
            }

            fn isInserted(raw: *anyopaque) bool {
                const dev: *const HardwareSdhiBlockIo = @ptrCast(@alignCast(raw));
                return dev.isCardInserted();
            }

            fn isWp(_: *anyopaque) bool {
                return false;
            }

            fn readCidCsdFn(raw: *anyopaque, cid_out: *[16]u8, csd_out: *[16]u8) ErrSet!void {
                const dev: *HardwareSdhiBlockIo = @ptrCast(@alignCast(raw));
                dev.readCidCsd(cid_out, csd_out) catch |err| return mapErr(err);
            }

            fn readSecFn(raw: *anyopaque, lba: u32, out: *[SECTOR_SIZE]u8) ErrSet!void {
                const dev: *HardwareSdhiBlockIo = @ptrCast(@alignCast(raw));
                dev.readSector(lba, out) catch |err| return mapErr(err);
            }

            fn writeSecFn(raw: *anyopaque, lba: u32, data: *const [SECTOR_SIZE]u8) ErrSet!void {
                const dev: *HardwareSdhiBlockIo = @ptrCast(@alignCast(raw));
                dev.writeSector(lba, data) catch |err| return mapErr(err);
            }

            fn syncFn(raw: *anyopaque) ErrSet!void {
                const dev: *HardwareSdhiBlockIo = @ptrCast(@alignCast(raw));
                dev.syncHardware() catch |err| return mapErr(err);
            }
        };

        return .{
            .ptr = @ptrCast(self),
            .isCardInserted = Glue.isInserted,
            .isWriteProtected = Glue.isWp,
            .readCidCsd = Glue.readCidCsdFn,
            .readSector = Glue.readSecFn,
            .writeSector = Glue.writeSecFn,
            .syncHardware = Glue.syncFn,
        };
    }
};

test "packR2Response decodes ra8-emulator 64 MiB CSD v2.0 and silicon-shifted R2 identically" {
    // 64 MiB = 131,072 sectors => c_size = 127 (0x7F).
    const emu_rsp = [4]u32{ 0, 0x007F_0000, 0x0000_0000, 0x4000_0000 };
    var csd_emu: [16]u8 = undefined;
    packR2Response(emu_rsp, &csd_emu);
    try std.testing.expectEqual(@as(u2, 1), @as(u2, @truncate(csd_emu[0] >> 6)));
    const c_size_emu: u64 = (@as(u64, csd_emu[7] & 0x3F) << 16) | (@as(u64, csd_emu[8]) << 8) | csd_emu[9];
    try std.testing.expectEqual(@as(u64, 127), c_size_emu);
    try std.testing.expectEqual(@as(u64, 131_072), (c_size_emu + 1) * 1024);

    // Real-silicon R2 shifted right by 8 bits (CRC7 stripped).
    const sil_rsp = [4]u32{ 0, 0x0000_7F00, 0x0000_0000, 0x0040_0000 };
    var csd_sil: [16]u8 = undefined;
    packR2Response(sil_rsp, &csd_sil);
    const c_size_sil: u64 = (@as(u64, csd_sil[7] & 0x3F) << 16) | (@as(u64, csd_sil[8]) << 8) | csd_sil[9];
    try std.testing.expectEqual(@as(u64, 127), c_size_sil);

    // Real-silicon CID responses with MID=0x03 (SanDisk), 0x1B (Samsung):
    // bits [23:22] of SD_RSP76 are NOT 0b01, yet SD_RSP76[31:24] == 0x00 so all must left-shift by 8.
    const sandisk_cid_sil = [4]u32{ 0x5678_017A, 0x4780_1234, 0x5344_3634, 0x0003_5344 };
    var cid_sd: [16]u8 = undefined;
    packR2Response(sandisk_cid_sil, &cid_sd);
    try std.testing.expectEqual(@as(u8, 0x03), cid_sd[0]); // MID = SanDisk
    try std.testing.expectEqualSlices(u8, "SD", cid_sd[1..3]); // OID
    try std.testing.expectEqualSlices(u8, "SD64G", cid_sd[3..8]); // PNM
    try std.testing.expectEqual(@as(u8, 0x80), cid_sd[8]); // PRV
    try std.testing.expectEqual(@as(u8, 0x00), cid_sd[15]); // CRC7+stop zero-padded

    const samsung_cid_sil = [4]u32{ 0xAABB_0211, 0x4410_9988, 0x4543_3247, 0x001B_534D };
    var cid_sam: [16]u8 = undefined;
    packR2Response(samsung_cid_sil, &cid_sam);
    try std.testing.expectEqual(@as(u8, 0x1B), cid_sam[0]); // MID = Samsung
    try std.testing.expectEqualSlices(u8, "SM", cid_sam[1..3]);
    try std.testing.expectEqualSlices(u8, "EC2GD", cid_sam[3..8]);
}

test "HardwareSdhiBlockIo runs full SDHI1 init, rail sequencing, block R/W, and safe teardown" {
    const MockSdhiBus = struct {
        mstpcrc: u32 = 0xFFFF_FFFF,
        port_out: [14]u16 = @splat(0),
        card_present: bool = true,
        pwr_seq_ok: bool = true,
        teardown_seq_ok: bool = true,

        soft_rst: u32 = 0,
        sd_clk_ctrl: u32 = 0,
        sd_option: u32 = 0,
        sd_arg: u32 = 0,
        sd_info1: u32 = 0,
        sd_info2: u32 = 0,
        rsp: [4]u32 = @splat(0),
        app_pending: bool = false,
        state: enum { idle, ready, ident, stby, tran } = .idle,
        bad_cmd8_echo: bool = false,
        force_not_ready: bool = false,
        ready_delay_polls: u32 = 0,
        acmd6_seen: bool = false,
        last_acmd41_raw_cmd: u32 = 0,
        last_acmd6_raw_cmd: u32 = 0,
        clk_ctrl_at_cmd0: u32 = 0,
        acend_delay_polls: u32 = 0,
        acend_pending: bool = false,
        acend_polls_left: u32 = 0,
        suppress_acend: bool = false,
        inject_cmd_info2_err: u32 = 0,
        inject_data_info2_err: u32 = 0,
        guard_us_recorded: u32 = 0,

        sectors: [4][SECTOR_SIZE]u8 = @splat(@splat(0)),
        xfer_mode: enum { none, read, write } = .none,
        xfer_lba: u32 = 0,
        xfer_word: usize = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{
                .ptr = @ptrCast(self),
                .read8Fn = r8,
                .write8Fn = w8,
                .read16Fn = r16,
                .write16Fn = w16,
                .read32Fn = r32,
                .write32Fn = w32,
                .barrierFn = noop,
            };
        }

        fn sdPwrEn(self: *const @This()) bool {
            return (self.port_out[1] & (@as(u16, 1) << 6)) != 0;
        }
        fn sdIoReq(self: *const @This()) bool {
            return (self.port_out[4] & (@as(u16, 1) << 14)) != 0;
        }

        fn noop(_: *anyopaque) void {}
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}

        fn r32(raw: *anyopaque, addr: usize) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (addr == regs.mstpcrc_addr) return self.mstpcrc;

            const p4_pcntr2 = hal_mmio.port_io.port0_base + 4 * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
            if (addr == p4_pcntr2) {
                var val: u32 = 0;
                if (!self.card_present) val |= (@as(u32, 1) << 6);
                if (!self.force_not_ready and self.card_present and self.sdPwrEn() and self.sdIoReq()) {
                    if (self.ready_delay_polls > 0) {
                        self.ready_delay_polls -= 1;
                    } else {
                        val |= (@as(u32, 1) << 7);
                    }
                }
                return val;
            }

            if (addr >= regs.sdhi1_base and addr < regs.sdhi1_base + 0x200) {
                if ((self.mstpcrc & regs.mstp_sdhi1_bit) != 0) return 0;
                const off = addr - regs.sdhi1_base;
                return switch (off) {
                    regs.off_sd_rsp10 => self.rsp[0],
                    regs.off_sd_rsp32 => self.rsp[1],
                    regs.off_sd_rsp54 => self.rsp[2],
                    regs.off_sd_rsp76 => self.rsp[3],
                    regs.off_sd_info1 => blk: {
                        if (self.acend_pending and !self.suppress_acend) {
                            if (self.acend_polls_left > 0) {
                                self.acend_polls_left -= 1;
                            } else {
                                self.acend_pending = false;
                                self.sd_info1 |= regs.info1_acend;
                            }
                        }
                        break :blk self.sd_info1;
                    },
                    regs.off_sd_info2 => self.sd_info2 | regs.info2_sclkdiven | regs.info2_dat0,
                    regs.off_sd_buf0 => blk: {
                        if (self.xfer_mode != .read or self.xfer_lba >= self.sectors.len) break :blk 0;
                        const w = std.mem.readInt(u32, self.sectors[self.xfer_lba][self.xfer_word * 4 ..][0..4], .little);
                        self.xfer_word += 1;
                        if (self.xfer_word >= WORDS_PER_SECTOR) {
                            self.xfer_mode = .none;
                            self.sd_info2 &= ~regs.info2_bre;
                            if (self.inject_data_info2_err != 0) {
                                self.sd_info2 |= self.inject_data_info2_err;
                                self.inject_data_info2_err = 0;
                            } else {
                                self.acend_pending = true;
                                self.acend_polls_left = self.acend_delay_polls;
                            }
                        }
                        break :blk w;
                    },
                    else => 0,
                };
            }
            return 0;
        }

        fn w32(raw: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (addr == regs.mstpcrc_addr) {
                self.mstpcrc = val;
                return;
            }
            for ([_]u4{ 1, 4 }) |port| {
                if (addr == hal_mmio.port_io.pcntr3Addr(port)) {
                    const prev_pwr = self.sdPwrEn();
                    const prev_io = self.sdIoReq();
                    const set_bits: u16 = @truncate(val & 0xFFFF);
                    const clr_bits: u16 = @truncate((val >> 16) & 0xFFFF);
                    self.port_out[port] = (self.port_out[port] | set_bits) & ~clr_bits;
                    if (!prev_io and self.sdIoReq() and !self.sdPwrEn()) self.pwr_seq_ok = false;
                    if (prev_pwr and !self.sdPwrEn() and self.sdIoReq()) self.teardown_seq_ok = false;
                    return;
                }
            }
            if (addr >= regs.sdhi1_base and addr < regs.sdhi1_base + 0x200) {
                if ((self.mstpcrc & regs.mstp_sdhi1_bit) != 0) return;
                const off = addr - regs.sdhi1_base;
                switch (off) {
                    regs.off_soft_rst => self.soft_rst = val,
                    regs.off_sd_clk_ctrl => self.sd_clk_ctrl = val,
                    regs.off_sd_option => self.sd_option = val,
                    regs.off_sd_arg => self.sd_arg = val,
                    regs.off_sd_info1 => self.sd_info1 &= val,
                    regs.off_sd_info2 => self.sd_info2 &= val,
                    regs.off_sd_cmd => self.issueCmd(val),
                    regs.off_sd_buf0 => {
                        if (self.xfer_mode == .write and self.xfer_lba < self.sectors.len) {
                            std.mem.writeInt(u32, self.sectors[self.xfer_lba][self.xfer_word * 4 ..][0..4], val, .little);
                            self.xfer_word += 1;
                            if (self.xfer_word >= WORDS_PER_SECTOR) {
                                self.xfer_mode = .none;
                                self.sd_info2 &= ~regs.info2_bwe;
                                if (self.inject_data_info2_err != 0) {
                                    self.sd_info2 |= self.inject_data_info2_err;
                                    self.inject_data_info2_err = 0;
                                } else {
                                    self.acend_pending = true;
                                    self.acend_polls_left = self.acend_delay_polls;
                                }
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        fn issueCmd(self: *@This(), raw_cmd: u32) void {
            if ((self.soft_rst & 1) == 0) return;
            if (self.inject_cmd_info2_err != 0) {
                self.sd_info2 |= self.inject_cmd_info2_err;
                self.inject_cmd_info2_err = 0;
                return;
            }
            const cmd = raw_cmd & 0x3F;
            const is_acmd = (raw_cmd & regs.cmd_type_acmd) != 0;
            const was_app = self.app_pending;
            self.app_pending = (!is_acmd and cmd == regs.cmd_app_cmd);
            self.rsp = .{ 0x0000_0900, 0, 0, 0 };
            if (cmd == regs.cmd_sd_send_op_cond and was_app and is_acmd) {
                self.last_acmd41_raw_cmd = raw_cmd;
                self.state = .ready;
                self.rsp[0] = 0xC0FF_8000;
            } else if (cmd == regs.cmd_set_bus_width and was_app and is_acmd) {
                self.last_acmd6_raw_cmd = raw_cmd;
                if (self.sd_arg == regs.acmd6_arg_4bit) self.acmd6_seen = true;
                self.rsp[0] = 0x0000_0900;
            } else switch (cmd) {
                regs.cmd_go_idle => {
                    self.clk_ctrl_at_cmd0 = self.sd_clk_ctrl;
                    self.state = .idle;
                },
                regs.cmd_send_if_cond => self.rsp[0] = if (self.bad_cmd8_echo) 0x0000_01AB else 0x0000_01AA,
                regs.cmd_app_cmd => self.rsp[0] = 0x0000_0920,
                regs.cmd_send_cid => {
                    if (self.state == .ready) {
                        self.state = .ident;
                        self.rsp = .{ 0x5241_3801, 0x5241_3801, 0x5241_3801, 0x5241_3801 };
                    } else {
                        self.rsp = @splat(0);
                    }
                },
                regs.cmd_send_rca => {
                    self.state = .stby;
                    self.rsp[0] = 0x0001_0000;
                },
                regs.cmd_send_csd => {
                    self.rsp = .{ 0, 0x007F_0000, 0, 0x4000_0000 };
                },
                regs.cmd_select_card => self.state = .tran,
                regs.cmd_read_single => {
                    if (self.state != .tran or self.sd_arg >= self.sectors.len) {
                        self.rsp[0] = 0x0040_0000;
                    } else {
                        self.xfer_mode = .read;
                        self.xfer_lba = self.sd_arg;
                        self.xfer_word = 0;
                        self.sd_info2 |= regs.info2_bre;
                    }
                },
                regs.cmd_write_single => {
                    if (self.state != .tran or self.sd_arg >= self.sectors.len) {
                        self.rsp[0] = 0x0040_0000;
                    } else {
                        self.xfer_mode = .write;
                        self.xfer_lba = self.sd_arg;
                        self.xfer_word = 0;
                        self.sd_info2 |= regs.info2_bwe;
                    }
                },
                else => {},
            }
            self.sd_info1 |= regs.info1_rspend;
        }
    };

    var mock = MockSdhiBus{ .ready_delay_polls = 3 };
    var sd = HardwareSdhiBlockIo.init(mock.bus());
    sd.poll_budget = 32;
    sd.ready_poll_budget = 16;
    sd.delay_ctx = &mock;
    sd.delay_us_fn = struct {
        fn delay(ctx: ?*anyopaque, us: u32) void {
            const m: *MockSdhiBus = @ptrCast(@alignCast(ctx.?));
            // Verify SD_IO_REQ is already LOW while SD_PWR_EN is still HIGH during >= 1 us guard.
            if (!m.sdIoReq() and m.sdPwrEn()) m.guard_us_recorded = us;
        }
    }.delay;

    try std.testing.expect(sd.isCardInserted());
    var cid: [16]u8 = undefined;
    var csd: [16]u8 = undefined;
    try sd.readCidCsd(&cid, &csd);
    try std.testing.expect(sd.card_initialized);
    try std.testing.expect(sd.high_capacity);
    try std.testing.expect(sd.isReadyPinHigh());
    try std.testing.expect(mock.pwr_seq_ok);
    try std.testing.expectEqual(@as(u32, 0), mock.mstpcrc & regs.mstp_sdhi1_bit);
    // Init clock must be /512 (234.375 kHz <= 400 kHz) at CMD0, then /4 (30 MHz) after identification.
    try std.testing.expectEqual(regs.clk_ctrl_init, mock.clk_ctrl_at_cmd0);
    try std.testing.expectEqual(regs.clk_ctrl_data, mock.sd_clk_ctrl);
    try std.testing.expect((mock.sd_clk_ctrl & regs.clk_ctrl_clken) != 0);
    // ACMD41 and ACMD6 must carry SD_CMD.CMDTYP=0x40.
    try std.testing.expectEqual(regs.acmd_sd_send_op_cond, mock.last_acmd41_raw_cmd);
    try std.testing.expectEqual(regs.acmd_set_bus_width, mock.last_acmd6_raw_cmd);
    try std.testing.expect(mock.acmd6_seen);
    try std.testing.expectEqual(@as(u8, 4), sd.bus_width_bits);
    try std.testing.expectEqual(regs.option_bus_4bit, mock.sd_option);
    try std.testing.expect(sd.wait_acend);

    // Delayed ACEND must be polled and cleared without wiping unrelated SD_INFO1 bits.
    mock.acend_delay_polls = 3;
    mock.sd_info1 |= 0x0000_0010; // unrelated SD_INFO1 flag preserved by W0C
    var tx_sec: [SECTOR_SIZE]u8 = @splat(0xA5);
    tx_sec[0] = 0xDE;
    tx_sec[511] = 0xEF;
    try sd.writeSector(2, &tx_sec);
    try std.testing.expectEqual(@as(u32, 0), mock.sd_info1 & regs.info1_acend);
    try std.testing.expect((mock.sd_info1 & 0x0000_0010) != 0);

    var rx_sec: [SECTOR_SIZE]u8 = @splat(0);
    try sd.readSector(2, &rx_sec);
    try std.testing.expectEqual(@as(u32, 0), mock.sd_info1 & regs.info1_acend);

    // Missing ACEND must return Timeout; SD_INFO2 CRC/DTO errors must fail immediately.
    mock.suppress_acend = true;
    try std.testing.expectError(SdhiError.Timeout, sd.writeSector(2, &tx_sec));
    try std.testing.expectError(SdhiError.Timeout, sd.readSector(2, &rx_sec));
    mock.suppress_acend = false;

    mock.inject_data_info2_err = regs.info2_crce;
    try std.testing.expectError(SdhiError.IoError, sd.writeSector(2, &tx_sec));
    mock.inject_data_info2_err = regs.info2_dto;
    try std.testing.expectError(SdhiError.Timeout, sd.readSector(2, &rx_sec));
    mock.inject_cmd_info2_err = regs.info2_cmde;
    try std.testing.expectError(SdhiError.IoError, sd.readSector(2, &rx_sec));
    mock.inject_cmd_info2_err = regs.info2_rspt;
    try std.testing.expectError(SdhiError.Timeout, sd.writeSector(2, &tx_sec));
    try std.testing.expectEqualSlices(u8, &tx_sec, &rx_sec);
    try std.testing.expectEqual(@as(u32, 1), sd.writes);
    try std.testing.expectEqual(@as(u32, 1), sd.reads);

    const TestErr = error{ IoError, Timeout, NotReady, BufferFull, MediaRemoved, OutOfRange, WriteProtected };
    const TestBlockIo = struct {
        ptr: *anyopaque,
        isCardInserted: *const fn (*anyopaque) bool,
        isWriteProtected: *const fn (*anyopaque) bool,
        readCidCsd: *const fn (*anyopaque, *[16]u8, *[16]u8) TestErr!void,
        readSector: *const fn (*anyopaque, u32, *[SECTOR_SIZE]u8) TestErr!void,
        writeSector: *const fn (*anyopaque, u32, *const [SECTOR_SIZE]u8) TestErr!void,
        syncHardware: ?*const fn (*anyopaque) TestErr!void = null,
    };
    const bio = sd.bind(TestBlockIo);
    try std.testing.expect(bio.isCardInserted(bio.ptr));
    try std.testing.expect(!bio.isWriteProtected(bio.ptr));
    var rx2: [SECTOR_SIZE]u8 = @splat(0);
    try bio.readSector(bio.ptr, 2, &rx2);
    try std.testing.expectEqual(@as(u8, 0xDE), rx2[0]);

    sd.powerDownRails();
    try std.testing.expect(mock.teardown_seq_ok);
    try std.testing.expect(mock.guard_us_recorded >= 1);
    try std.testing.expectEqual(@as(u32, 1), sd.power_down_guard_count);
    try std.testing.expect(!mock.sdIoReq());
    try std.testing.expect(!mock.sdPwrEn());
    try std.testing.expect((mock.mstpcrc & regs.mstp_sdhi1_bit) != 0);

    // If SD_READY never rises before CMD0, probeAndInitCard powers down and returns NotReady.
    mock.force_not_ready = true;
    try std.testing.expectError(SdhiError.NotReady, sd.probeAndInitCard());
    try std.testing.expect(!mock.sdPwrEn());
    mock.force_not_ready = false;

    mock.card_present = false;
    try std.testing.expect(!sd.isCardInserted());
    try std.testing.expectError(SdhiError.MediaRemoved, sd.readCidCsd(&cid, &csd));

    mock.card_present = true;
    mock.bad_cmd8_echo = true;
    const guards_before_bad_cmd8 = sd.power_down_guard_count;
    try std.testing.expectError(SdhiError.IoError, sd.probeAndInitCard());
    try std.testing.expect(!sd.rails_powered);
    try std.testing.expect(!sd.card_initialized);
    try std.testing.expect(!mock.sdIoReq());
    try std.testing.expect(!mock.sdPwrEn());
    try std.testing.expect(mock.teardown_seq_ok);
    try std.testing.expectEqual(guards_before_bad_cmd8 + 1, sd.power_down_guard_count);
    try std.testing.expect((mock.mstpcrc & regs.mstp_sdhi1_bit) != 0);
}

test "HardwareSdhiBlockIo powers down rails cleanly on CMD8 and ACMD41 init failure" {
    const FaultMode = enum { cmd0_timeout, cmd8_timeout, acmd41_timeout };
    const FaultMockBus = struct {
        fault: FaultMode,
        mstpcrc: u32 = 0xFFFF_FFFF,
        port_out: [14]u16 = @splat(0),
        teardown_seq_ok: bool = true,
        soft_rst: u32 = 0,
        sd_info1: u32 = 0,
        rsp: [4]u32 = @splat(0),
        app_pending: bool = false,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{
                .ptr = @ptrCast(self),
                .read8Fn = r8,
                .write8Fn = w8,
                .read16Fn = r16,
                .write16Fn = w16,
                .read32Fn = r32,
                .write32Fn = w32,
                .barrierFn = noop,
            };
        }

        fn sdPwrEn(self: *const @This()) bool {
            return (self.port_out[1] & (@as(u16, 1) << 6)) != 0;
        }
        fn sdIoReq(self: *const @This()) bool {
            return (self.port_out[4] & (@as(u16, 1) << 14)) != 0;
        }

        fn noop(_: *anyopaque) void {}
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}

        fn r32(raw: *anyopaque, addr: usize) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (addr == regs.mstpcrc_addr) return self.mstpcrc;
            const p4_pcntr2 = hal_mmio.port_io.port0_base + 4 * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
            if (addr == p4_pcntr2) {
                // Card inserted (CD_N=0) and SD_READY=1 whenever rails are up.
                return if (self.sdPwrEn() and self.sdIoReq()) (@as(u32, 1) << 7) else 0;
            }
            if (addr >= regs.sdhi1_base and addr < regs.sdhi1_base + 0x200) {
                if ((self.mstpcrc & regs.mstp_sdhi1_bit) != 0) return 0;
                return switch (addr - regs.sdhi1_base) {
                    regs.off_sd_rsp10 => self.rsp[0],
                    regs.off_sd_rsp32 => self.rsp[1],
                    regs.off_sd_rsp54 => self.rsp[2],
                    regs.off_sd_rsp76 => self.rsp[3],
                    regs.off_sd_info1 => self.sd_info1,
                    else => 0,
                };
            }
            return 0;
        }

        fn w32(raw: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (addr == regs.mstpcrc_addr) {
                self.mstpcrc = val;
                return;
            }
            for ([_]u4{ 1, 4 }) |port| {
                if (addr == hal_mmio.port_io.pcntr3Addr(port)) {
                    const prev_pwr = self.sdPwrEn();
                    const set_bits: u16 = @truncate(val & 0xFFFF);
                    const clr_bits: u16 = @truncate((val >> 16) & 0xFFFF);
                    self.port_out[port] = (self.port_out[port] | set_bits) & ~clr_bits;
                    if (prev_pwr and !self.sdPwrEn() and self.sdIoReq()) self.teardown_seq_ok = false;
                    return;
                }
            }
            if (addr >= regs.sdhi1_base and addr < regs.sdhi1_base + 0x200) {
                if ((self.mstpcrc & regs.mstp_sdhi1_bit) != 0) return;
                switch (addr - regs.sdhi1_base) {
                    regs.off_soft_rst => self.soft_rst = val,
                    regs.off_sd_info1 => self.sd_info1 &= val,
                    regs.off_sd_cmd => self.issueCmd(val),
                    else => {},
                }
            }
        }

        fn issueCmd(self: *@This(), raw_cmd: u32) void {
            if ((self.soft_rst & 1) == 0) return;
            const cmd = raw_cmd & 0x3F;
            const is_acmd = (raw_cmd & regs.cmd_type_acmd) != 0;
            const was_app = self.app_pending;
            self.app_pending = (!is_acmd and cmd == regs.cmd_app_cmd);
            if (self.fault == .cmd0_timeout and cmd == regs.cmd_go_idle) return;
            if (self.fault == .cmd8_timeout and cmd == regs.cmd_send_if_cond) return;
            if (cmd == regs.cmd_sd_send_op_cond and was_app and is_acmd) {
                if (self.fault == .acmd41_timeout) {
                    // Never clear OCR busy bit (bit 31 stays 0).
                    self.rsp = .{ 0x00FF_8000, 0, 0, 0 };
                    self.sd_info1 |= regs.info1_rspend;
                    return;
                }
            }
            self.rsp = switch (cmd) {
                regs.cmd_send_if_cond => .{ regs.cmd8_arg_vhs_2v7_3v6, 0, 0, 0 },
                regs.cmd_app_cmd => .{ 0x0000_0920, 0, 0, 0 },
                else => .{ 0x0000_0900, 0, 0, 0 },
            };
            self.sd_info1 |= regs.info1_rspend;
        }
    };

    inline for ([_]FaultMode{ .cmd0_timeout, .cmd8_timeout, .acmd41_timeout }) |mode| {
        var mock = FaultMockBus{ .fault = mode };
        var sd = HardwareSdhiBlockIo.init(mock.bus());
        sd.poll_budget = 8;
        sd.ready_poll_budget = 8;
        sd.acmd41_max_rounds = 4;

        try std.testing.expectError(SdhiError.Timeout, sd.probeAndInitCard());
        try std.testing.expect(!sd.rails_powered);
        try std.testing.expect(!sd.card_initialized);
        try std.testing.expectEqual(@as(u32, 1), sd.power_down_guard_count);
        try std.testing.expect(!mock.sdIoReq());
        try std.testing.expect(!mock.sdPwrEn());
        try std.testing.expect(mock.teardown_seq_ok);
        try std.testing.expect((mock.mstpcrc & regs.mstp_sdhi1_bit) != 0);
    }
}

test "HardwareSdhiBlockIo default ready_poll_budget covers 960 MHz U103 20-30 ms SD_READY ramp" {
    const Dummy = struct {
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
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var dummy: u8 = 0;
    const bus = hal_mmio.MmioBus{
        .ptr = &dummy,
        .read8Fn = Dummy.r8,
        .write8Fn = Dummy.w8,
        .read16Fn = Dummy.r16,
        .write16Fn = Dummy.w16,
        .read32Fn = Dummy.r32,
        .write32Fn = Dummy.w32,
        .barrierFn = Dummy.bar,
    };
    const sd = HardwareSdhiBlockIo.init(bus);
    try std.testing.expect(sd.ready_poll_budget >= 2_000_000);
}
