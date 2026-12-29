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
    pub const info2_bre: u32 = 0x0000_0100;
    pub const info2_bwe: u32 = 0x0000_0200;

    pub const soft_rst_assert: u32 = 0x0000_0000;
    pub const soft_rst_release: u32 = 0x0000_0001;
    /// `SD_CLK_CTRL.CLKEN` bit 8 must be 1 for `SD1CLK` to clock on silicon (`0x0120`).
    pub const clk_ctrl_clken: u32 = 0x0000_0100;
    pub const clk_ctrl_default: u32 = clk_ctrl_clken | 0x0000_0020;
    pub const option_bus_1bit: u32 = 0x0000_C0E0;
    pub const option_bus_4bit: u32 = 0x0000_40E0;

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
/// Handles both emulator/HAL-aligned words (`rsp[3]` bits `[31:30]` = CSD
/// structure) and real-silicon R2 words where hardware strips CRC7+stop and
/// right-aligns bits `[127:8]` into `[119:0]`.
pub fn packR2Response(rsp: [4]u32, out: *[16]u8) void {
    const silicon_shifted = (rsp[3] >> 24) == 0 and ((rsp[3] >> 22) & 0x03) == 1;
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

fn pollMask(mmio: hal_mmio.MmioBus, addr: usize, mask: u32, budget: u32) bool {
    for (0..budget) |_| {
        if ((mmio.read32(addr) & mask) != 0) return true;
    }
    return false;
}

pub fn sendCommand(mmio: hal_mmio.MmioBus, channel: u8, cmd: u32, arg: u32, budget: u32) ?[4]u32 {
    const b = regs.base(channel) orelse return null;
    mmio.write32(b + regs.off_sd_arg, arg);
    mmio.write32(b + regs.off_sd_cmd, cmd);

    if (!pollMask(mmio, b + regs.off_sd_info1, regs.info1_rspend, budget)) {
        return null;
    }
    const rsp = [4]u32{
        mmio.read32(b + regs.off_sd_rsp10),
        mmio.read32(b + regs.off_sd_rsp32),
        mmio.read32(b + regs.off_sd_rsp54),
        mmio.read32(b + regs.off_sd_rsp76),
    };
    const info1 = mmio.read32(b + regs.off_sd_info1);
    mmio.write32(b + regs.off_sd_info1, info1 & ~regs.info1_rspend);
    return rsp;
}

pub fn readSingleBlock(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    out: *[SECTOR_SIZE]u8,
    budget: u32,
) SdhiError!void {
    const b = regs.base(channel) orelse return SdhiError.IoError;
    mmio.write32(b + regs.off_sd_stop, 0);
    mmio.write32(b + regs.off_sd_size, SECTOR_SIZE);

    const rsp = sendCommand(mmio, channel, regs.cmd_read_single, card_addr, budget) orelse
        return SdhiError.Timeout;
    if ((rsp[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

    if (!pollMask(mmio, b + regs.off_sd_info2, regs.info2_bre, budget)) {
        return SdhiError.Timeout;
    }
    for (0..WORDS_PER_SECTOR) |w| {
        const word = mmio.read32(b + regs.off_sd_buf0);
        std.mem.writeInt(u32, out[w * 4 ..][0..4], word, .little);
    }
    mmio.write32(b + regs.off_sd_info1, 0);
    mmio.write32(b + regs.off_sd_info2, 0);
}

pub fn writeSingleBlock(
    mmio: hal_mmio.MmioBus,
    channel: u8,
    card_addr: u32,
    data: *const [SECTOR_SIZE]u8,
    budget: u32,
) SdhiError!void {
    const b = regs.base(channel) orelse return SdhiError.IoError;
    mmio.write32(b + regs.off_sd_stop, 0);
    mmio.write32(b + regs.off_sd_size, SECTOR_SIZE);

    const rsp = sendCommand(mmio, channel, regs.cmd_write_single, card_addr, budget) orelse
        return SdhiError.Timeout;
    if ((rsp[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

    if (!pollMask(mmio, b + regs.off_sd_info2, regs.info2_bwe, budget)) {
        return SdhiError.Timeout;
    }
    for (0..WORDS_PER_SECTOR) |w| {
        const word = std.mem.readInt(u32, data[w * 4 ..][0..4], .little);
        mmio.write32(b + regs.off_sd_buf0, word);
    }
    mmio.write32(b + regs.off_sd_info1, 0);
    mmio.write32(b + regs.off_sd_info2, 0);
}

/// Switch an initialized SD card in `tran` state to 4-bit bus width via
/// `CMD55(RCA)` + `ACMD6(0x2)` and update `SD_OPTION` to 4-bit (`0x40E0`).
/// Returns `true` when 4-bit mode is active, `false` if the card declined (stays 1-bit).
pub fn switchBusWidth4Bit(mmio: hal_mmio.MmioBus, channel: u8, rca: u16, budget: u32) bool {
    const b = regs.base(channel) orelse return false;
    const rca_arg = @as(u32, rca) << 16;
    const r55 = sendCommand(mmio, channel, regs.cmd_app_cmd, rca_arg, budget) orelse return false;
    if ((r55[0] & regs.r1_app_cmd_mask) == 0 or (r55[0] & regs.r1_error_mask) != 0) return false;
    const r6 = sendCommand(mmio, channel, regs.cmd_set_bus_width, regs.acmd6_arg_4bit, budget) orelse return false;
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
    ready_poll_budget: u32 = 250_000,
    acmd41_max_rounds: u16 = 1000,
    /// Optional microsecond delay hook; defaults to >= 1 us MMIO-readback guard loop on teardown.
    delay_us_fn: ?DelayUsFn = null,
    delay_ctx: ?*anyopaque = null,
    /// Minimum `SD_IO_REQ=0 -> SD_PWR_EN=0` guard time in microseconds (`>= 1 us`).
    power_down_guard_us: u32 = 2,

    rails_powered: bool = false,
    card_initialized: bool = false,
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

        // CMD0: GO_IDLE_STATE
        if (sendCommand(self.mmio, self.channel, regs.cmd_go_idle, 0, self.poll_budget) == null) {
            return SdhiError.Timeout;
        }
        // CMD8: SEND_IF_COND (echo 0x1AA)
        const r8 = sendCommand(
            self.mmio,
            self.channel,
            regs.cmd_send_if_cond,
            regs.cmd8_arg_vhs_2v7_3v6,
            self.poll_budget,
        ) orelse return SdhiError.Timeout;
        if ((r8[0] & 0x0FFF) != regs.cmd8_arg_vhs_2v7_3v6) return SdhiError.IoError;

        // CMD55 + ACMD41 until OCR busy bit clears
        var ocr: u32 = 0;
        var ready = false;
        for (0..self.acmd41_max_rounds) |_| {
            const r55 = sendCommand(self.mmio, self.channel, regs.cmd_app_cmd, 0, self.poll_budget) orelse
                return SdhiError.Timeout;
            if ((r55[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;
            const r41 = sendCommand(
                self.mmio,
                self.channel,
                regs.cmd_sd_send_op_cond,
                regs.acmd41_arg_hcs_3v3,
                self.poll_budget,
            ) orelse return SdhiError.Timeout;
            if ((r41[0] & regs.ocr_busy_mask) != 0) {
                ocr = r41[0];
                ready = true;
                break;
            }
        }
        if (!ready) return SdhiError.Timeout;
        self.high_capacity = (ocr & regs.ocr_ccs_mask) != 0;

        // CMD2: ALL_SEND_CID
        const r2 = sendCommand(self.mmio, self.channel, regs.cmd_send_cid, 0, self.poll_budget) orelse
            return SdhiError.Timeout;
        if (r2[0] == 0 and r2[1] == 0 and r2[2] == 0 and r2[3] == 0) return SdhiError.NotReady;
        packR2Response(r2, &self.cid);

        // CMD3: SEND_RELATIVE_ADDR
        const r3 = sendCommand(self.mmio, self.channel, regs.cmd_send_rca, 0, self.poll_budget) orelse
            return SdhiError.Timeout;
        if ((r3[0] & 0x0000_E000) != 0) return SdhiError.IoError;
        self.rca = @truncate(r3[0] >> 16);
        if (self.rca == 0) return SdhiError.NotReady;

        // CMD9: SEND_CSD
        const rca_arg = @as(u32, self.rca) << 16;
        const r9 = sendCommand(self.mmio, self.channel, regs.cmd_send_csd, rca_arg, self.poll_budget) orelse
            return SdhiError.Timeout;
        if (r9[0] == 0 and r9[1] == 0 and r9[2] == 0 and r9[3] == 0) return SdhiError.NotReady;
        packR2Response(r9, &self.csd);

        // CMD7: SELECT_CARD -> tran state
        const r7 = sendCommand(self.mmio, self.channel, regs.cmd_select_card, rca_arg, self.poll_budget) orelse
            return SdhiError.Timeout;
        if ((r7[0] & regs.r1_error_mask) != 0) return SdhiError.IoError;

        // CMD55 + ACMD6: switch to 4-bit bus width (gracefully falls back to 1-bit if declined).
        if (switchBusWidth4Bit(self.mmio, self.channel, self.rca, self.poll_budget)) {
            self.bus_width_bits = 4;
        }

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
        try readSingleBlock(self.mmio, self.channel, addr, out, self.poll_budget);
        self.reads +|= 1;
    }

    pub fn writeSector(self: *HardwareSdhiBlockIo, lba: u32, data: *const [SECTOR_SIZE]u8) SdhiError!void {
        if (!self.isCardInserted()) {
            self.card_initialized = false;
            return SdhiError.MediaRemoved;
        }
        if (!self.card_initialized) return SdhiError.NotReady;
        const addr = try self.cardBlockAddr(lba);
        try writeSingleBlock(self.mmio, self.channel, addr, data, self.poll_budget);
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
                    regs.off_sd_info1 => self.sd_info1,
                    regs.off_sd_info2 => self.sd_info2,
                    regs.off_sd_buf0 => blk: {
                        if (self.xfer_mode != .read or self.xfer_lba >= self.sectors.len) break :blk 0;
                        const w = std.mem.readInt(u32, self.sectors[self.xfer_lba][self.xfer_word * 4 ..][0..4], .little);
                        self.xfer_word += 1;
                        if (self.xfer_word >= WORDS_PER_SECTOR) {
                            self.xfer_mode = .none;
                            self.sd_info2 &= ~regs.info2_bre;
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
                    regs.off_sd_cmd => self.issueCmd(val & 0x3F),
                    regs.off_sd_buf0 => {
                        if (self.xfer_mode == .write and self.xfer_lba < self.sectors.len) {
                            std.mem.writeInt(u32, self.sectors[self.xfer_lba][self.xfer_word * 4 ..][0..4], val, .little);
                            self.xfer_word += 1;
                            if (self.xfer_word >= WORDS_PER_SECTOR) {
                                self.xfer_mode = .none;
                                self.sd_info2 &= ~regs.info2_bwe;
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        fn issueCmd(self: *@This(), cmd: u32) void {
            if ((self.soft_rst & 1) == 0) return;
            const was_app = self.app_pending;
            self.app_pending = (cmd == regs.cmd_app_cmd);
            self.rsp = .{ 0x0000_0900, 0, 0, 0 };
            if (cmd == regs.cmd_sd_send_op_cond and was_app) {
                self.state = .ready;
                self.rsp[0] = 0xC0FF_8000;
            } else if (cmd == regs.cmd_set_bus_width and was_app) {
                if (self.sd_arg == regs.acmd6_arg_4bit) self.acmd6_seen = true;
                self.rsp[0] = 0x0000_0900;
            } else switch (cmd) {
                regs.cmd_go_idle => self.state = .idle,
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
    try std.testing.expectEqual(regs.clk_ctrl_default, mock.sd_clk_ctrl);
    try std.testing.expect((mock.sd_clk_ctrl & regs.clk_ctrl_clken) != 0);
    try std.testing.expect(mock.acmd6_seen);
    try std.testing.expectEqual(@as(u8, 4), sd.bus_width_bits);
    try std.testing.expectEqual(regs.option_bus_4bit, mock.sd_option);

    var tx_sec: [SECTOR_SIZE]u8 = @splat(0xA5);
    tx_sec[0] = 0xDE;
    tx_sec[511] = 0xEF;
    try sd.writeSector(2, &tx_sec);

    var rx_sec: [SECTOR_SIZE]u8 = @splat(0);
    try sd.readSector(2, &rx_sec);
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
                    regs.off_sd_cmd => self.issueCmd(val & 0x3F),
                    else => {},
                }
            }
        }

        fn issueCmd(self: *@This(), cmd: u32) void {
            if ((self.soft_rst & 1) == 0) return;
            const was_app = self.app_pending;
            self.app_pending = (cmd == regs.cmd_app_cmd);
            if (self.fault == .cmd0_timeout and cmd == regs.cmd_go_idle) return;
            if (self.fault == .cmd8_timeout and cmd == regs.cmd_send_if_cond) return;
            if (cmd == regs.cmd_sd_send_op_cond and was_app) {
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
