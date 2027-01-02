//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Static zero-conflict RA8P1 DMAC0 (`0x4000_A000`, CPU0 Cortex-M85),
//! DMAC1 (`0x4000_A400`, CPU1 Cortex-M33), and DTC0 (`0x4000_AC00`, 96 slots)
//! channel assignment table covering EPD, OSPI0 NOR, SDHI0 Wi-Fi, SDHI1 microSD,
//! SPI/blit, SSI1 audio TX, RIIC0/1/2 I2C, SCI0/SCI5 UARTs, and GPT10 frontlight.
//!
//! Hardware-truth notes:
//! - CPU1 `AUDIO_SSI1_TX` owns `DMAC1 Ch 0` (`0x4000_A400`) exclusively so M85
//!   `DMAC0` EPD bursts never contend with M33 real-time audio FIFO service.
//! - `SSIE1_B` is half-duplex TX-only (`TLV320ADC5120` capture wires
//!   exclusively to `XU316`), so there is no `AUDIO_SSI1_RX` DMA channel.
//! - Rear `IMX708` camera uses `MIPI_CSI2` (`0x4034_7000`) -> `VIN0` (`0x4034_7400`),
//!   which drives its own internal AXI initiator DMA (`VNMB1..3`), not DMAC0.

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");

pub const dmac0_base_addr: usize = 0x4000_A000;
pub const dmac1_base_addr: usize = 0x4000_A400;
pub const dmac_channel_stride: usize = 0x40;
pub const dmac_channel_count: u8 = 8;

pub const dtc0_base_addr: usize = 0x4000_AC00;
pub const dtc1_base_addr: usize = 0x4000_AC80;
pub const dtc_vector_slots: u16 = 96;

/// `VIN0` (`0x4034_7400`) uses its own internal AXI initiator DMA (`VNMB1..3`),
/// NOT `DMAC0`. (`0x4034_7000` is `MIPI_CSI2`.)
pub const vin0_internal_axi_dma_base: usize = 0x4034_7400;

pub const DmacController = enum(u8) {
    dmac0 = 0,
    dmac1 = 1,

    pub fn baseAddr(self: DmacController) usize {
        return switch (self) {
            .dmac0 => dmac0_base_addr,
            .dmac1 => dmac1_base_addr,
        };
    }
};

pub const CoreOwner = enum(u8) {
    cpu0_m85,
    cpu1_m33,
};

pub const Direction = enum(u8) {
    memory_to_periph,
    periph_to_memory,
    bidirectional,
    memory_to_memory,
};

pub const TransferWidth = enum(u8) {
    byte = 1,
    halfword = 2,
    word = 4,
};

pub const DmacAssignment = struct {
    controller: DmacController = .dmac0,
    channel: u8,
    priority: u8,
    name: []const u8,
    subsystem: []const u8,
    owner: CoreOwner,
    direction: Direction,
    width: TransferWidth,
    /// Target peripheral MMIO register address (0 for memory-to-memory / multi-target).
    periph_reg_addr: usize,

    pub fn channelRegBase(self: DmacAssignment) usize {
        return self.controller.baseAddr() + @as(usize, self.channel) * dmac_channel_stride;
    }
};

pub const DtcAssignment = struct {
    vector_slot: u16,
    name: []const u8,
    subsystem: []const u8,
    owner: CoreOwner,
    direction: Direction,
    width: TransferWidth,
    periph_reg_addr: usize,
};

/// Canonical RA8P1 DMAC0 (CPU0 M85) + DMAC1 (CPU1 M33) static table.
/// - `DMAC0` is strictly CPU0-owned (`Ch 0` EPD, `Ch 3` OSPI0, `Ch 4` SDHI0, `Ch 5` SDHI1, `Ch 7` blit).
/// - `DMAC1` is strictly CPU1-owned (`Ch 0` `AUDIO_SSI1_TX` -> `SSIE1 SSIFTDR`).
/// - No bogus `AUDIO_SSI1_RX` (half-duplex TX-only) and no bogus `VIN0` (uses internal AXI DMA).
pub const dmac_channels: [6]DmacAssignment = .{
    .{
        .controller = .dmac0,
        .channel = 0,
        .priority = 0,
        .name = "EPD_PORT9_STROBE",
        .subsystem = "epd",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = hal_mmio.port_io.port9_pcntr3_addr,
    },
    .{
        .controller = .dmac0,
        .channel = 3,
        .priority = 1,
        .name = "OSPI0_NOR_BURST",
        .subsystem = "nor",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0,
    },
    .{
        .controller = .dmac0,
        .channel = 4,
        .priority = 2,
        .name = "SDHI0_ESP32_SDIO",
        .subsystem = "radio_esp32",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = 0x4025_2060, // SDHI0 SD_BUF0 (0x4025_2000 + 0x60)
    },
    .{
        .controller = .dmac0,
        .channel = 5,
        .priority = 3,
        .name = "SDHI1_MICROSD",
        .subsystem = "microsd",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = 0x4025_2460, // SDHI1 SD_BUF0 (0x4025_2400 + 0x60)
    },
    .{
        .controller = .dmac0,
        .channel = 7,
        .priority = 4,
        .name = "SPI_MEM_BLIT",
        .subsystem = "spi_mem",
        .owner = .cpu0_m85,
        .direction = .memory_to_memory,
        .width = .word,
        .periph_reg_addr = 0,
    },
    .{
        .controller = .dmac1,
        .channel = 0,
        .priority = 0,
        .name = "AUDIO_SSI1_TX",
        .subsystem = "audio",
        .owner = .cpu1_m33,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = 0x4025_D118, // SSIE1 SSIFTDR
    },
};

/// Canonical DTC0 static vector slots for low-rate serial & control peripherals (I2C, UART, PWM).
pub const dtc_slots: [11]DtcAssignment = .{
    .{ .vector_slot = 10, .name = "RIIC0_SENS_TX", .subsystem = "i2c_sens", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 11, .name = "RIIC0_SENS_RX", .subsystem = "i2c_sens", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 12, .name = "RIIC1_CAM_TX", .subsystem = "camera", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 13, .name = "RIIC1_CAM_RX", .subsystem = "camera", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 14, .name = "RIIC2_PWR_TX", .subsystem = "i2c_pwr", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + 2 * hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 15, .name = "RIIC2_PWR_RX", .subsystem = "i2c_pwr", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + 2 * hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 20, .name = "SCI0_ESP32_TX", .subsystem = "radio_esp32", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + hal_mmio.sci.off_tdr },
    .{ .vector_slot = 21, .name = "SCI0_ESP32_RX", .subsystem = "radio_esp32", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + hal_mmio.sci.off_rdr },
    .{ .vector_slot = 22, .name = "SCI5_BT_TX", .subsystem = "audio", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + 5 * hal_mmio.sci.channel_stride + hal_mmio.sci.off_tdr },
    .{ .vector_slot = 23, .name = "SCI5_BT_RX", .subsystem = "audio", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + 5 * hal_mmio.sci.channel_stride + hal_mmio.sci.off_rdr },
    .{ .vector_slot = 30, .name = "GPT10_FRONTLIGHT_RAMP", .subsystem = "frontlight", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .word, .periph_reg_addr = hal_mmio.timers.gpt_base_addr + 10 * hal_mmio.timers.gpt_stride + hal_mmio.timers.off_gtccra },
};

pub const DmaError = error{
    DmacChannelOutOfRange,
    DuplicateDmacChannel,
    DuplicateDmacPriority,
    DuplicateAssignmentName,
    CrossCoreControllerViolation,
    UnalignedPeripheralAddress,
    DtcSlotOutOfRange,
    DuplicateDtcSlot,
};

pub fn validateDmac(list: []const DmacAssignment) DmaError!void {
    var seen_ch: [2][dmac_channel_count]bool = .{ @splat(false), @splat(false) };
    var seen_prio: [2][dmac_channel_count]bool = .{ @splat(false), @splat(false) };
    for (list, 0..) |entry, i| {
        const ctrl_idx: usize = @backingInt(entry.controller);
        // Enforce strict dual-core controller isolation: DMAC0 = CPU0 (M85), DMAC1 = CPU1 (M33).
        if ((entry.controller == .dmac0 and entry.owner != .cpu0_m85) or
            (entry.controller == .dmac1 and entry.owner != .cpu1_m33))
        {
            return error.CrossCoreControllerViolation;
        }
        if (entry.channel >= dmac_channel_count) return error.DmacChannelOutOfRange;
        if (entry.priority >= dmac_channel_count) return error.DuplicateDmacPriority;
        if (seen_ch[ctrl_idx][entry.channel]) return error.DuplicateDmacChannel;
        if (seen_prio[ctrl_idx][entry.priority]) return error.DuplicateDmacPriority;
        seen_ch[ctrl_idx][entry.channel] = true;
        seen_prio[ctrl_idx][entry.priority] = true;

        const align_bytes: usize = @backingInt(entry.width);
        if (entry.periph_reg_addr != 0 and (entry.periph_reg_addr % align_bytes) != 0) {
            return error.UnalignedPeripheralAddress;
        }
        for (list[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.name, other.name)) return error.DuplicateAssignmentName;
        }
    }
}

pub fn validateDtc(list: []const DtcAssignment) DmaError!void {
    var seen_slot: [dtc_vector_slots]bool = @splat(false);
    for (list, 0..) |entry, i| {
        if (entry.vector_slot >= dtc_vector_slots) return error.DtcSlotOutOfRange;
        if (seen_slot[entry.vector_slot]) return error.DuplicateDtcSlot;
        seen_slot[entry.vector_slot] = true;

        const align_bytes: usize = @backingInt(entry.width);
        if (entry.periph_reg_addr != 0 and (entry.periph_reg_addr % align_bytes) != 0) {
            return error.UnalignedPeripheralAddress;
        }
        for (list[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.name, other.name)) return error.DuplicateAssignmentName;
        }
    }
}

pub fn findDmacByName(name: []const u8) ?DmacAssignment {
    for (dmac_channels) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub fn findDtcByName(name: []const u8) ?DtcAssignment {
    for (dtc_slots) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub fn countDmacByOwner(owner: CoreOwner) usize {
    var n: usize = 0;
    for (dmac_channels) |entry| {
        if (entry.owner == owner) n += 1;
    }
    return n;
}

pub fn validateAll() DmaError!void {
    try validateDmac(&dmac_channels);
    try validateDtc(&dtc_slots);
}

comptime {
    validateAll() catch |err| @compileError("dma_channels invariant failed: " ++ @errorName(err));
}

test "static DMAC0 (CPU0), DMAC1 (CPU1), and DTC0 tables have zero conflicts and clean controller isolation" {
    try validateAll();
    try std.testing.expectEqual(@as(usize, 5), countDmacByOwner(.cpu0_m85));
    try std.testing.expectEqual(@as(usize, 1), countDmacByOwner(.cpu1_m33));

    const epd = findDmacByName("EPD_PORT9_STROBE") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(DmacController.dmac0, epd.controller);
    try std.testing.expectEqual(@as(u8, 0), epd.channel);
    try std.testing.expectEqual(hal_mmio.port_io.port9_pcntr3_addr, epd.periph_reg_addr);
    try std.testing.expectEqual(@as(usize, 0x4000_A000), epd.channelRegBase());

    const ssi_tx = findDmacByName("AUDIO_SSI1_TX") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(DmacController.dmac1, ssi_tx.controller);
    try std.testing.expectEqual(@as(u8, 0), ssi_tx.channel);
    try std.testing.expectEqual(CoreOwner.cpu1_m33, ssi_tx.owner);
    try std.testing.expectEqual(@as(usize, 0x4000_A400), ssi_tx.channelRegBase());
    try std.testing.expectEqual(@as(usize, 0x4000_AC80), dtc1_base_addr);

    // Bogus AUDIO_SSI1_RX and VIN0 channels must be absent (VIN0 uses internal AXI DMA @ 0x4034_7400).
    try std.testing.expectEqual(@as(?DmacAssignment, null), findDmacByName("AUDIO_SSI1_RX"));
    try std.testing.expectEqual(@as(?DmacAssignment, null), findDmacByName("VIN0_CAMERA_IMX708"));
    try std.testing.expectEqual(@as(usize, 0x4034_7400), vin0_internal_axi_dma_base);

    const pwr_i2c_tx = findDtcByName("RIIC2_PWR_TX") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0x4025_E212), pwr_i2c_tx.periph_reg_addr);

    const sdhi0 = findDmacByName("SDHI0_ESP32_SDIO") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0x4025_2060), sdhi0.periph_reg_addr);
    const sdhi1 = findDmacByName("SDHI1_MICROSD") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0x4025_2460), sdhi1.periph_reg_addr);
}

test "negative DMAC and DTC validators reject duplicate channels, cross-core mix, OOB slots, and misaligned regs" {
    const dup_ch = [_]DmacAssignment{ dmac_channels[0], .{
        .controller = .dmac0,
        .channel = 0,
        .priority = 1,
        .name = "CONFLICT",
        .subsystem = "test",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = 0x4000_0000,
    } };
    try std.testing.expectError(error.DuplicateDmacChannel, validateDmac(&dup_ch));

    var cross_core = dmac_channels[0];
    cross_core.owner = .cpu1_m33;
    try std.testing.expectError(error.CrossCoreControllerViolation, validateDmac(&.{cross_core}));

    var oob_ch = dmac_channels[0];
    oob_ch.channel = 8;
    try std.testing.expectError(error.DmacChannelOutOfRange, validateDmac(&.{oob_ch}));

    var bad_align = dmac_channels[0];
    bad_align.periph_reg_addr = 0x4040_012A;
    try std.testing.expectError(error.UnalignedPeripheralAddress, validateDmac(&.{bad_align}));

    const dup_dtc = [_]DtcAssignment{ dtc_slots[0], .{
        .vector_slot = dtc_slots[0].vector_slot,
        .name = "DTC_DUP",
        .subsystem = "test",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .byte,
        .periph_reg_addr = 0x4025_E012,
    } };
    try std.testing.expectError(error.DuplicateDtcSlot, validateDtc(&dup_dtc));

    var oob_dtc = dtc_slots[0];
    oob_dtc.vector_slot = 96;
    try std.testing.expectError(error.DtcSlotOutOfRange, validateDtc(&.{oob_dtc}));
}
