//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Real-silicon 8-bit parallel direct-drive Port 9 EPD driver for the
//! `ED060KHE` Carta 1300 (`1072x1448`, 16-level grayscale) panel on Renesas RA8P1.
//!
//! Hardware transport (Rev 1.1 schematic `display_epd.kicad_sch`):
//! - Data + Horizontal Start Pulse: `PORT9.PCNTR3` (`0x4040_0128`) atomic
//!   single-write 32-bit set/reset word driving `EPD_D0..D7` and `EPD_SPH` (`P904`)
//!   without disturbing non-EPD Port 9 pins (`P900..P901`, `P905..P909`).
//! - Pixel shift clock (`EPD_CKH`, `P515`): `GPT13A` (`GTIOC13A`, `0x4032_2D00`,
//!   `MSTPCRE[18]`, ~20 MHz source clock).
//! - Line DMA engine: `DMAC0 Ch 0` (`0x4000_A000`, `MSTPCRA[22]`, 32-bit word
//!   writes to fixed destination `0x4040_0128`, 268 words/line = 1072 / 4 pixels).
//! - Gate/source control (`GPIO_OUT`, `PMR=0`):
//!   - `EPD_OEH` (`P514`), `EPD_LEH` (`P814`), `EPD_CKV` (`P815`),
//!     `EPD_SPV` (`P513`), `EPD_OEV` (`P715`), `EPD_XON` (`P714`),
//!     `EPD_BORDER` (`P713`).
//!
//! Rev 1.1 Silicon Workaround (RA8P1 HUM s20.5.6 Table 20.5 & GPT13 contention):
//! - Setting BOTH `P814PFS.PMR=1` (`EPD_LEH`) and `P815PFS.PMR=1` (`EPD_CKV`)
//!   forces balls `U16`/`T16` to `USB_DP`/`USB_DM` regardless of `PSEL`.
//! - `P515` (`EPD_CKH` ~20 MHz `GTIOC13A`) and `P514` (`EPD_OEH` 1 pulse/line
//!   `GTIOC13B`) share `GPT13.GTPR`.
//! - This driver strictly enforces `P814PFS.PMR=0` and `P514PFS.PMR=0` (`GPIO_OUT`),
//!   keeps `USBFS` module-stopped (`MSTPCRB[11]=1`), and enables only `GPT13A`
//!   (`GTIOR.OAE=1`, `GTIOR.OBE=0`).

const std = @import("std");
const builtin = @import("builtin");
const bsp_bindings = @import("bsp_bindings.zig");
const dma_channels = @import("dma_channels.zig");
const epd_dirty_rect = @import("epd_dirty_rect.zig");
const epd_waveform_rot = @import("epd_waveform_rot.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const mcu = @import("mcu.zig");

/// ED060KHE Carta 1300 physical panel geometry.
pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;
/// 4 pixels per 8-bit source bus byte (2-bit drive code per pixel).
pub const pixels_per_strobe: usize = 4;
/// 268 atomic `PORT9.PCNTR3` strobe words per 1072-pixel scanline.
pub const strobes_per_line: usize = panel_width / pixels_per_strobe;
/// Packed 4-bpp gray4 source row width in bytes (`1072 / 2 = 536`).
pub const gray4_bytes_per_line: usize = panel_width / 2;

/// Atomic `PORT9.PCNTR3` MMIO register (`0x4040_0128`).
pub const port9_pcntr3_addr: usize = hal_mmio.port_io.port9_pcntr3_addr;
/// Non-EPD Port 9 pins that must never be touched by scanline strobes (`P900..P901`, `P905..P909`).
pub const port9_non_epd_mask: u16 = ~gpio.epd.port9_data_and_sph_mask;

/// Module-stop registers and bits (RA8P1 HUM Ch 11.2).
pub const mstpcra_addr: usize = 0x4020_3000;
pub const mstpcrb_addr: usize = 0x4020_3004;
pub const mstpcre_addr: usize = 0x4020_3010;
pub const mstp_dmac0_bit: u32 = @as(u32, 1) << 22;
pub const mstp_usbfs_bit: u32 = @as(u32, 1) << 11;
pub const mstp_gpt13_bit: u32 = @as(u32, 1) << 18;

/// GPT13 (`0x4032_2D00`) source-clock (`EPD_CKH` `P515` `GTIOC13A`) constants.
pub const gpt13_channel: u8 = 13;
pub const gpt13_base_addr: usize = hal_mmio.timers.gpt_base_addr + @as(usize, gpt13_channel) * hal_mmio.timers.gpt_stride;
/// `GTIOR` value enabling `GTIOC13A` PWM toggle (`OAE=1`, bit 8) with `GTIOC13B`
/// strictly disabled (`OBE=0`, bit 24 = 0) to prevent `P514` (`EPD_OEH`) contention.
pub const gpt13_gtior_ckh_only: u32 = (1 << 8) | 0x0000_0009;
pub const gpt13_gtior_obe_bit: u32 = 1 << 24;
/// 240 MHz PCLKD / 12 = 20.0 MHz EPD_CKH (strictly <= ED060KHE 20 MHz max source clock).
pub const default_ckh_period_counts: u32 = 12;
/// TPS651851 VCOM registers (`VCOM1 = 0x03`, `VCOM2 = 0x04`, 10 mV/LSB negative, default `-1500 mV`).
pub const tps651851_reg_vcom1: u8 = 0x03;
pub const tps651851_reg_vcom2: u8 = 0x04;
pub const default_vcom_mv: i16 = -1500;
/// Bounded timing hold iterations for LEH/OEH/OEV/CKV microsecond panel specs on 960 MHz silicon.
pub const default_strobe_hold_iters: u32 = if (builtin.os.tag == .freestanding) 960 else 2;

/// `PmnPFS` bit definitions (RA8P1 HUM Ch 20.2.5).
pub const pfs_pdr_out: u32 = 1 << 2;
pub const pfs_dscr_med: u32 = 1 << 10;
pub const pfs_dscr_high: u32 = 3 << 10;
pub const pfs_pmr_periph: u32 = 1 << 16;
pub const pfs_psel_gpt: u32 = 0x03 << 24;

/// RA8P1 ICU DMAC0 Ch 0 Event Link Setting Register (`R_ICU->DELSR[0]` @ `0x4000_C280`,
/// HUM Ch 14 / Ch 16, `BSP_FEATURE_DMAC_HAS_DELSR == 0` on RA8P1).
pub const icu_delsr0_addr: usize = 0x4000_C280;
/// RA8P1 `ELC_EVENT_GPT13_COUNTER_OVERFLOW` (`ra8p1/bsp_elc.h`, `DELS[9:0]`).
pub const elc_event_gpt13_overflow: u32 = 0x1FC;

/// RA8P1 DMAC0 Channel 0 register map (`0x4000_A000`, HUM Ch 16).
pub const dmac0_ch0 = struct {
    pub const base_addr: usize = dma_channels.dmac0_base_addr;
    pub const dmast_addr: usize = dma_channels.dmac0_base_addr + 0x200;
    pub const off_dmsar: usize = 0x00;
    pub const off_dmdar: usize = 0x04;
    pub const off_dmcra: usize = 0x08;
    pub const off_dmcrb: usize = 0x0C;
    pub const off_dmtmd: usize = 0x10;
    pub const off_dmint: usize = 0x13;
    pub const off_dmamd: usize = 0x14;
    pub const off_dmofr: usize = 0x18;
    pub const off_dmcnt: usize = 0x1C;
    pub const off_dmreq: usize = 0x1D;
    pub const off_dmsts: usize = 0x1E;

    /// Normal transfer mode (`MD=00`), 32-bit longword (`SZ=10` bits [9:8]), peripheral/GPT trigger (`DCTG=01`).
    pub const dmtmd_word_normal: u16 = 0x0201;
    /// Source increment (`SM=10` bits [15:14]), destination fixed (`DM=00` bits [7:6]).
    pub const dmamd_src_inc_dst_fixed: u16 = 0x8000;
    /// Transfer end interrupt flag enable (`DMINT.DTIE`, bit 4) so `DMSTS.DTIF` asserts on completion.
    pub const dmint_dtie: u8 = 1 << 4;
    /// Normal-mode 16-bit remaining transfer count mask (`DMCRA.DMCRAL` bits [15:0]).
    pub const dmcra_low_mask: u32 = 0x0000_FFFF;
    pub const dmcnt_dte: u8 = 1 << 0;
    pub const dmreq_swreq: u8 = 1 << 0;
    pub const dmsts_dtif: u8 = 1 << 4;
    pub const dmsts_act: u8 = 1 << 7;
    pub const dmast_dmst: u8 = 1 << 0;
};

/// 2-bit EPD source-driver pixel drive state.
pub const DriveCode = enum(u2) {
    nop = 0b00,
    darken = 0b01,
    lighten = 0b10,
    hold = 0b11,
};

/// Waveform drive polarity for DC-balanced electrophoretic refresh phases.
/// `.inverted` drives the opposing polarity to cancel net DC bias across the frame.
pub const PhasePolarity = enum(i2) {
    normal = 1,
    inverted = -1,
};

/// Single ED060KHE waveform phase thresholds (packed gray4 0..15 -> darken/lighten/nop).
pub const WaveformPhase = struct {
    dark_thresh: u4,
    light_thresh: u4,
    border_high: bool = false,
    polarity: PhasePolarity = .normal,
};

/// Fast DU/A2 transition schedule (uses opposing DC balance when `prev_fb` is supplied).
pub const fast_waveform_phases = [_]WaveformPhase{
    .{ .dark_thresh = 7, .light_thresh = 8, .border_high = false, .polarity = .normal },
};
/// DC-balanced GC4 schedule: 1 opposing balance phase + 1 target drive phase (net DC integral = 0).
pub const gc4_waveform_phases = [_]WaveformPhase{
    .{ .dark_thresh = 5, .light_thresh = 10, .border_high = false, .polarity = .inverted },
    .{ .dark_thresh = 5, .light_thresh = 10, .border_high = false, .polarity = .normal },
};
/// DC-balanced GC16 schedule: 2 opposing pre-pulse/clear phases paired with 2 matched
/// multi-level drive phases so every pixel experiences zero net DC bias.
pub const gc16_waveform_phases = [_]WaveformPhase{
    .{ .dark_thresh = 3, .light_thresh = 12, .border_high = true, .polarity = .inverted },
    .{ .dark_thresh = 6, .light_thresh = 9, .border_high = false, .polarity = .inverted },
    .{ .dark_thresh = 3, .light_thresh = 12, .border_high = false, .polarity = .normal },
    .{ .dark_thresh = 6, .light_thresh = 9, .border_high = false, .polarity = .normal },
};

/// Map `fw_os.RefreshMode` backing code (0=none/fast, 1=a2, 2=du, 3=gc4, >=4=gc16)
/// onto a deterministic ED060KHE phase schedule.
pub fn waveformPhasesForMode(mode: u8) []const WaveformPhase {
    return switch (mode) {
        0, 1, 2 => &fast_waveform_phases,
        3 => &gc4_waveform_phases,
        else => &gc16_waveform_phases,
    };
}

pub const Error = error{
    PowerNotGood,
    InvalidPmrInvariant,
    InvalidGeometry,
    InvalidStrobeLength,
    DmaTimeout,
};

/// Pack 4 EPD pixel drive codes (`px0..px3`) into one 8-bit `EPD_D0..D7` bus byte
/// (`px0` in `D1:D0`, `px1` in `D3:D2`, `px2` in `D5:D4`, `px3` in `D7:D6`).
pub fn pack4Pixels(px0: DriveCode, px1: DriveCode, px2: DriveCode, px3: DriveCode) u8 {
    return @as(u8, @backingInt(px0)) |
        (@as(u8, @backingInt(px1)) << 2) |
        (@as(u8, @backingInt(px2)) << 4) |
        (@as(u8, @backingInt(px3)) << 6);
}

/// Invert a pixel drive polarity for DC-balanced opposing waveform phases.
pub fn invertDriveCode(code: DriveCode) DriveCode {
    return switch (code) {
        .darken => .lighten,
        .lighten => .darken,
        .nop => .nop,
        .hold => .hold,
    };
}

/// Default 16-entry gray4 -> 2-bit drive LUT for a single waveform phase threshold
/// (`gray <= dark_thresh` -> `.darken`, `gray >= light_thresh` -> `.lighten`, else `.nop`).
pub fn buildPhaseLut(dark_thresh: u4, light_thresh: u4) [16]DriveCode {
    var lut: [16]DriveCode = @splat(.nop);
    for (0..16) |g| {
        const gv: u4 = @intCast(g);
        if (gv <= dark_thresh) {
            lut[g] = .darken;
        } else if (gv >= light_thresh) {
            lut[g] = .lighten;
        }
    }
    return lut;
}

/// Build a polarity-aware 16-entry LUT from a `WaveformPhase`.
pub fn buildPolarizedPhaseLut(phase: WaveformPhase) [16]DriveCode {
    var lut = buildPhaseLut(phase.dark_thresh, phase.light_thresh);
    if (phase.polarity == .inverted) {
        for (&lut) |*c| c.* = invertDriveCode(c.*);
    }
    return lut;
}

/// Compute DC-balanced `(prev_gray -> next_gray)` transition drive code for a single phase.
/// Unchanged pixels in single-phase fast modes emit `.nop` to avoid unnecessary DC stress;
/// changing pixels drive toward `next_gray` with phase polarity respected.
pub fn transitionDriveCode(prev_gray: u4, next_gray: u4, phase: WaveformPhase) DriveCode {
    if (prev_gray == next_gray and phase.polarity == .normal and phase.dark_thresh == 7 and phase.light_thresh == 8) {
        return .nop;
    }
    var base: DriveCode = .nop;
    if (next_gray < prev_gray) {
        if (next_gray <= phase.dark_thresh or (prev_gray - next_gray) >= 4) base = .darken;
    } else if (next_gray > prev_gray) {
        if (next_gray >= phase.light_thresh or (next_gray - prev_gray) >= 4) base = .lighten;
    } else {
        if (next_gray <= phase.dark_thresh) {
            base = .darken;
        } else if (next_gray >= phase.light_thresh) {
            base = .lighten;
        }
    }
    return if (phase.polarity == .inverted) invertDriveCode(base) else base;
}

/// Pack one scanline using optional `prev_row` for `(prev -> next)` transition waveforms.
pub fn packGray4TransitionRow(
    prev_row: ?[]const u8,
    next_row: []const u8,
    phase: WaveformPhase,
    out_drive: []u8,
) Error!usize {
    if (next_row.len == 0 or (next_row.len & 1) != 0) return error.InvalidGeometry;
    const needed = next_row.len / 2;
    if (out_drive.len < needed) return error.InvalidGeometry;
    if (prev_row) |pr| {
        if (pr.len != next_row.len) return error.InvalidGeometry;
        for (0..needed) |i| {
            const nb0 = next_row[i * 2];
            const nb1 = next_row[i * 2 + 1];
            const pb0 = pr[i * 2];
            const pb1 = pr[i * 2 + 1];
            out_drive[i] = pack4Pixels(
                transitionDriveCode(@truncate(pb0 >> 4), @truncate(nb0 >> 4), phase),
                transitionDriveCode(@truncate(pb0 & 0x0F), @truncate(nb0 & 0x0F), phase),
                transitionDriveCode(@truncate(pb1 >> 4), @truncate(nb1 >> 4), phase),
                transitionDriveCode(@truncate(pb1 & 0x0F), @truncate(nb1 & 0x0F), phase),
            );
        }
        return needed;
    }
    const lut = buildPolarizedPhaseLut(phase);
    return packGray4RowToDriveBytes(next_row, &lut, out_drive);
}

/// Encode signed panel VCOM (`-5110..0 mV`, 10 mV/LSB) into TPS651851 `VCOM1` (`0x03`) and `VCOM2[0]` (`0x04`).
pub fn encodeTps651851Vcom(vcom_mv: i16) [2]u8 {
    const abs_mv: u16 = if (vcom_mv < 0) @intCast(-@as(i32, vcom_mv)) else 0;
    const steps: u16 = @min(abs_mv / 10, 511);
    return .{ @truncate(steps & 0xFF), @truncate((steps >> 8) & 0x01) };
}

/// Program TPS651851 `VCOM1` (`0x03`) and `VCOM2` (`0x04`) over `I2C_PWR` (`RIIC2`).
pub fn programTps651851Vcom(pwr_bus: *bsp_bindings.HardwareRiicBus, vcom_mv: i16) bsp_bindings.TransferError!void {
    const enc = encodeTps651851Vcom(vcom_mv);
    try pwr_bus.write(i2c.addr.tps651851, &.{ tps651851_reg_vcom1, enc[0] });
    try pwr_bus.write(i2c.addr.tps651851, &.{ tps651851_reg_vcom2, enc[1] });
}

/// Convert one packed gray4 scanline (`536` bytes = `1072` pixels, high nibble = even X,
/// low nibble = odd X) into `268` 8-bit `EPD_D0..D7` source-driver bytes using `phase_lut`.
pub fn packGray4RowToDriveBytes(
    gray4_row: []const u8,
    phase_lut: *const [16]DriveCode,
    out_drive: []u8,
) Error!usize {
    if (gray4_row.len == 0 or (gray4_row.len & 1) != 0) return error.InvalidGeometry;
    const needed = gray4_row.len / 2;
    if (out_drive.len < needed) return error.InvalidGeometry;
    for (0..needed) |i| {
        const b0 = gray4_row[i * 2];
        const b1 = gray4_row[i * 2 + 1];
        const p0 = phase_lut[b0 >> 4];
        const p1 = phase_lut[b0 & 0x0F];
        const p2 = phase_lut[b1 >> 4];
        const p3 = phase_lut[b1 & 0x0F];
        out_drive[i] = pack4Pixels(p0, p1, p2, p3);
    }
    return needed;
}

/// Encode `drive_bytes` into atomic `PORT9.PCNTR3` 32-bit strobe words for `DMAC0 Ch 0`.
/// Asserts active-LOW `EPD_SPH` (`sph_high = false`) on column 0 and deasserts
/// `EPD_SPH` (`sph_high = true`) for columns `1..len-1`.
pub fn buildScanlineStrobes(drive_bytes: []const u8, out_strobes: []u32) Error!usize {
    if (drive_bytes.len == 0 or out_strobes.len < drive_bytes.len) return error.InvalidStrobeLength;
    for (drive_bytes, 0..) |byte, col| {
        const sph_high = (col != 0);
        out_strobes[col] = hal_mmio.port_io.encodePort9EpdPcntr3(byte, sph_high);
    }
    return drive_bytes.len;
}

/// Unlock both `PWPR` (`0x4040_0D0C`) and `PWPRS` (`0x4040_0D14`), write one `PmnPFS`,
/// and re-lock both protection registers.
fn writePfsDualUnlock(mmio: hal_mmio.MmioBus, p: mcu.PortId, pfs_val: u32) void {
    const pio = hal_mmio.port_io;
    mmio.write8(pio.pwpr_addr, 0);
    mmio.write8(pio.pwpr_addr, pio.pwpr_pfswe);
    mmio.write8(pio.pwprs_addr, 0);
    mmio.write8(pio.pwprs_addr, pio.pwpr_pfswe);
    mmio.write32(pio.pfsAddr(p), pfs_val);
    mmio.write8(pio.pwprs_addr, 0);
    mmio.write8(pio.pwprs_addr, pio.pwpr_b0wi);
    mmio.write8(pio.pwpr_addr, 0);
    mmio.write8(pio.pwpr_addr, pio.pwpr_b0wi);
}

/// Configure Rev 1.1 EPD pinmux honoring the silicon errata workarounds:
/// - `P814` (`EPD_LEH`) & `P514` (`EPD_OEH`) forced to `PMR=0` (`GPIO_OUT`)
/// - `P815` (`EPD_CKV`), `P513` (`EPD_SPV`), `P715` (`EPD_OEV`), `P714` (`EPD_XON`),
///   `P713` (`EPD_BORDER`) configured as `GPIO_OUT` (`PMR=0`)
/// - `P515` (`EPD_CKH`) configured as `PMR=1` `GTIOC13A` (`PSEL=0x03`)
/// - `USBFS` explicitly kept module-stopped (`MSTPCRB[11] = 1`) so `USB_DP`/`USB_DM`
///   can never hijack `P814`/`P815`.
pub fn configureControlPinmux(mmio: hal_mmio.MmioBus) void {
    // Keep USBFS module-stopped (bit 11 = 1) to guarantee zero USBFS hijack of P814/P815.
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) | mstp_usbfs_bit);
    _ = mmio.read32(mstpcrb_addr);

    const gpio_out_med: u32 = pfs_pdr_out | pfs_dscr_med;
    const gpio_out_pins = [_]gpio.Signal{
        gpio.epd.leh, // P814: MUST stay PMR=0 (Rev 1.1 USBFS hijack workaround)
        gpio.epd.oeh, // P514: MUST stay PMR=0 (Rev 1.1 GPT13 contention workaround)
        gpio.epd.ckv, // P815: GPIO_OUT
        gpio.epd.spv, // P513: GPIO_OUT
        gpio.epd.oev, // P715: GPIO_OUT
        gpio.epd.xon, // P714: GPIO_OUT
        gpio.epd.border, // P713: GPIO_OUT
        gpio.epd.sph, // P904: GPIO_OUT (Port 9 strobe)
        gpio.epd.d0,
        gpio.epd.d1,
        gpio.epd.d2,
        gpio.epd.d3,
        gpio.epd.d4,
        gpio.epd.d5,
        gpio.epd.d6,
        gpio.epd.d7,
    };
    for (gpio_out_pins) |sig| {
        writePfsDualUnlock(mmio, sig.port, gpio_out_med);
    }
    // P515 (EPD_CKH) -> GPT13A (GTIOC13A, PSEL=0x03, PMR=1, high drive).
    writePfsDualUnlock(mmio, gpio.epd.ckh.port, pfs_pmr_periph | pfs_psel_gpt | pfs_dscr_high);
    mmio.barrier();
}

/// Verify Rev 1.1 `P814`/`P514` `PMR=0` & `USBFS` module-stop invariants directly
/// from `PmnPFS` and `MSTPCRB` MMIO registers.
pub fn verifyRev11PmrInvariants(mmio: hal_mmio.MmioBus) bool {
    const p814_pfs = mmio.read32(hal_mmio.port_io.pfsAddr(gpio.epd.leh.port));
    const p514_pfs = mmio.read32(hal_mmio.port_io.pfsAddr(gpio.epd.oeh.port));
    const mstpcrb = mmio.read32(mstpcrb_addr);
    if ((p814_pfs & pfs_pmr_periph) != 0) return false;
    if ((p514_pfs & pfs_pmr_periph) != 0) return false;
    if ((mstpcrb & mstp_usbfs_bit) == 0) return false;
    return true;
}

/// Anti-back-powering cleanup: force all Port 9 EPD data/control pins and PMIC
/// enable pins (`EPD_WAKEUP`, `EPD_PWRUP`, `EPD_VCOM_CTRL`) LOW before dropping rails.
pub fn preparePowerDown(mmio: hal_mmio.MmioBus) void {
    const zero_pins = [_]gpio.Signal{
        gpio.epd.vcom_ctrl,
        gpio.epd.pwrup,
        gpio.epd.wakeup,
        gpio.epd.oeh,
        gpio.epd.leh,
        gpio.epd.oev,
        gpio.epd.ckv,
        gpio.epd.spv,
        gpio.epd.xon,
        gpio.epd.border,
    };
    for (zero_pins) |sig| {
        var pin = bsp_bindings.HardwareGpioPin.init(mmio, sig);
        pin.writeHigh(false);
    }
    hal_mmio.port_io.strobePort9Epd(mmio, 0x00, false);
    mmio.barrier();
}

pub const DirtyRowBounds = epd_dirty_rect.DirtyRowBounds;
pub const DirtyRect = epd_dirty_rect.DirtyRect;
pub const computeDirtyRowBounds = epd_dirty_rect.computeDirtyRowBounds;
pub const computeDirtyRect = epd_dirty_rect.computeDirtyRect;
pub const syncPrevFramebufferRows = epd_dirty_rect.syncPrevFramebufferRows;
pub const gamma_luts = epd_waveform_rot.gamma_luts;
pub const WaveformTable = epd_waveform_rot.WaveformTable;
pub const blitRotatedGray4 = epd_waveform_rot.blitRotatedGray4;

/// Real-silicon 8-bit parallel direct-drive Port 9 EPD controller (`ED060KHE`).
pub const EpdPort9Driver = struct {
    mmio: hal_mmio.MmioBus,
    ckh_period_counts: u32 = default_ckh_period_counts,
    dma_poll_limit: u32 = 32_768,
    strobe_hold_iters: u32 = default_strobe_hold_iters,
    vcom_mv: i16 = default_vcom_mv,
    gamma_idx: u8 = 1, // 0=High Contrast, 1=Standard, 2=Soft
    temp_zone_idx: u8 = 3, // default 20-25 C zone
    initialized: bool = false,
    frame_active: bool = false,
    dma_line_in_flight: bool = false,
    lines_clocked: u32 = 0,
    frames_completed: u32 = 0,
    rows_skipped_unchanged: u32 = 0,
    blank_gates_clocked: u32 = 0,
    last_flushed_rows: u32 = 0,

    pub fn init(mmio: hal_mmio.MmioBus) EpdPort9Driver {
        return .{ .mmio = mmio };
    }

    pub fn setVcomMv(self: *EpdPort9Driver, mv: i16) void {
        self.vcom_mv = std.math.clamp(mv, -3000, -500);
        if (bsp_bindings.HardwareRiicBus.init(self.mmio, .i2c_pwr)) |pwr| {
            var bus = pwr;
            _ = programTps651851Vcom(&bus, self.vcom_mv) catch {};
        }
    }

    pub fn setGammaCurve(self: *EpdPort9Driver, idx: u8) void {
        self.gamma_idx = @min(idx, 2);
    }

    pub fn selectTempZone(self: *EpdPort9Driver, temp_dc: i16) u8 {
        self.temp_zone_idx = WaveformTable.selectTempZone(temp_dc);
        return self.temp_zone_idx;
    }

    fn setPin(self: *const EpdPort9Driver, sig: gpio.Signal, high: bool) void {
        var pin = bsp_bindings.HardwareGpioPin.init(self.mmio, sig);
        pin.writeHigh(high);
    }

    fn readPin(self: *const EpdPort9Driver, sig: gpio.Signal) bool {
        return bsp_bindings.HardwareGpioPin.init(self.mmio, sig).readHigh();
    }

    pub fn isPowerGood(self: *const EpdPort9Driver) bool {
        return self.readPin(gpio.epd.pwrgood);
    }

    /// Re-enable TPS651851 HV & VCOM rails after sleep/wake (`PERIPH_5V_EN -> EPD_WAKEUP ->
    /// EPD_PWRUP -> timed EPD_PWRGOOD poll -> I2C VCOM 0x03/0x04 -> EPD_VCOM_CTRL`).
    pub fn ensurePowerUp(
        self: *EpdPort9Driver,
        poll_limit: u32,
        timeout_ms: u32,
        delay_ctx: ?*anyopaque,
        delay_ms_fn: ?*const fn (ptr: *anyopaque, ms: u32) void,
    ) Error!void {
        if (self.isPowerGood()) {
            self.setPin(gpio.epd.vcom_ctrl, true);
            self.mmio.barrier();
            return;
        }
        self.setPin(gpio.power.periph_5v_en, true);
        self.mmio.barrier();
        if (delay_ms_fn) |df| {
            if (delay_ctx) |ctx| df(ctx, 1);
        }
        self.setPin(gpio.epd.wakeup, true);
        self.mmio.barrier();
        self.setPin(gpio.epd.pwrup, true);
        self.mmio.barrier();

        var settled = false;
        const fast_polls = @max(poll_limit, 1);
        for (0..fast_polls) |_| {
            if (self.isPowerGood()) {
                settled = true;
                break;
            }
        }
        if (!settled) {
            if (delay_ms_fn) |df| {
                if (delay_ctx) |ctx| {
                    for (0..timeout_ms) |_| {
                        df(ctx, 1);
                        if (self.isPowerGood()) {
                            settled = true;
                            break;
                        }
                    }
                }
            }
        }
        if (!settled) {
            preparePowerDown(self.mmio);
            return error.PowerNotGood;
        }
        if (bsp_bindings.HardwareRiicBus.init(self.mmio, .i2c_pwr)) |bus_val| {
            var pwr_bus = bus_val;
            programTps651851Vcom(&pwr_bus, self.vcom_mv) catch {};
        }
        self.setPin(gpio.epd.vcom_ctrl, true);
        self.mmio.barrier();
    }

    inline fn holdStrobeTiming(self: *const EpdPort9Driver) void {
        var spin: u32 = 0;
        while (spin < self.strobe_hold_iters) : (spin += 1) {
            std.mem.doNotOptimizeAway(&spin);
        }
    }

    fn ungatePeripherals(self: *const EpdPort9Driver) void {
        self.mmio.write32(mstpcra_addr, self.mmio.read32(mstpcra_addr) & ~mstp_dmac0_bit);
        _ = self.mmio.read32(mstpcra_addr);
        self.mmio.write32(mstpcre_addr, self.mmio.read32(mstpcre_addr) & ~mstp_gpt13_bit);
        _ = self.mmio.read32(mstpcre_addr);
        self.mmio.barrier();
    }

    /// Program `GPT13A` (`EPD_CKH` `P515`) while strictly keeping `GTIOR.OBE=0`
    /// so `P514` (`EPD_OEH`) stays purely under `GPIO_OUT` control.
    fn configureGpt13Ckh(self: *const EpdPort9Driver) void {
        const t = hal_mmio.timers;
        const period = @max(self.ckh_period_counts, 2);
        const half = period / 2;
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_unlock);
        self.mmio.write32(gpt13_base_addr + t.off_gtstp, @as(u32, 1) << gpt13_channel);
        self.mmio.write32(gpt13_base_addr + t.off_gtcnt, 0);
        self.mmio.write32(gpt13_base_addr + t.off_gtcr, 0);
        self.mmio.write32(gpt13_base_addr + t.off_gtior, gpt13_gtior_ckh_only);
        self.mmio.write32(gpt13_base_addr + t.off_gtpr, period - 1);
        self.mmio.write32(gpt13_base_addr + t.off_gtccra, half);
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_lock);
        self.mmio.barrier();
    }

    fn startGpt13Ckh(self: *const EpdPort9Driver) void {
        const t = hal_mmio.timers;
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_unlock);
        self.mmio.write32(gpt13_base_addr + t.off_gtstr, @as(u32, 1) << gpt13_channel);
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_lock);
    }

    fn stopGpt13Ckh(self: *const EpdPort9Driver) void {
        const t = hal_mmio.timers;
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_unlock);
        self.mmio.write32(gpt13_base_addr + t.off_gtstp, @as(u32, 1) << gpt13_channel);
        self.mmio.write32(gpt13_base_addr + t.off_gtwp, t.gtwp_lock);
    }

    /// Initialize pinmux (`P814`/`P514` `PMR=0`), ungate `DMAC0`/`GPT13`, program
    /// `GPT13A` (`EPD_CKH`), and set idle scanline control levels.
    pub fn configureHardware(self: *EpdPort9Driver) Error!void {
        configureControlPinmux(self.mmio);
        if (!verifyRev11PmrInvariants(self.mmio)) return error.InvalidPmrInvariant;
        self.ungatePeripherals();
        // Link GPT13 counter overflow (ELC 0x1FC) to DMAC0 Ch 0 via ICU DELSR0 (0x4000_C280).
        self.mmio.write8(dmac0_ch0.base_addr + dmac0_ch0.off_dmcnt, 0);
        self.mmio.write32(icu_delsr0_addr, elc_event_gpt13_overflow);
        self.configureGpt13Ckh();

        // Idle safe control levels: SPH/SPV/XON deasserted HIGH, LEH/OEH/OEV/CKV/BORDER LOW.
        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.leh, false);
        self.setPin(gpio.epd.oev, false);
        self.setPin(gpio.epd.ckv, false);
        self.setPin(gpio.epd.spv, true);
        self.setPin(gpio.epd.xon, true);
        self.setPin(gpio.epd.border, false);
        hal_mmio.port_io.strobePort9Epd(self.mmio, 0x00, true);
        self.mmio.barrier();
        self.initialized = true;
    }

    /// Start a vertical EPD scan frame (`EPD_SPV` active-LOW pulse clocked by `EPD_CKV`).
    /// Fails closed if `EPD_PWRGOOD` (`P500`) is LOW or Rev 1.1 `PMR=0` invariants fail.
    pub fn beginFrame(self: *EpdPort9Driver, border_high: bool) Error!void {
        if (!self.readPin(gpio.epd.pwrgood)) return error.PowerNotGood;
        if (!verifyRev11PmrInvariants(self.mmio)) return error.InvalidPmrInvariant;
        if (!self.initialized) try self.configureHardware();

        self.setPin(gpio.epd.xon, true);
        self.setPin(gpio.epd.border, border_high);
        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.leh, false);
        self.setPin(gpio.epd.oev, false);

        // Vertical start pulse: assert SPV LOW across one CKV rising/falling edge.
        self.setPin(gpio.epd.spv, false);
        self.setPin(gpio.epd.ckv, true);
        self.mmio.barrier();
        self.setPin(gpio.epd.ckv, false);
        self.setPin(gpio.epd.spv, true);
        self.mmio.barrier();

        self.frame_active = true;
        self.lines_clocked = 0;
    }

    /// Program `DMAC0 Ch 0` with `DMINT.DTIE` and start `GPT13A` for a single scanline
    /// without busy-waiting, enabling cooperative/IRQ-driven double-buffered line overlap.
    pub fn startScanlineDma(self: *EpdPort9Driver, strobe_words: []const u32, src_dma_addr: u32) Error!void {
        if (!self.frame_active) return error.PowerNotGood;
        if (strobe_words.len == 0 or strobe_words.len > strobes_per_line) return error.InvalidStrobeLength;

        const d = dmac0_ch0;
        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.leh, false);

        // 1. Configure DMAC0 Ch 0: src = strobe buffer, dst = PORT9.PCNTR3 (0x4040_0128),
        //    and keep ICU DELSR0 linked to GPT13 counter overflow (clearing stale DELSR0.IR).
        self.mmio.write8(d.base_addr + d.off_dmcnt, 0);
        self.mmio.write8(d.base_addr + d.off_dmsts, 0);
        self.mmio.write32(icu_delsr0_addr, elc_event_gpt13_overflow);
        self.mmio.write32(d.base_addr + d.off_dmsar, src_dma_addr);
        self.mmio.write32(d.base_addr + d.off_dmdar, @intCast(port9_pcntr3_addr));
        self.mmio.write32(d.base_addr + d.off_dmcra, @intCast(strobe_words.len));
        self.mmio.write16(d.base_addr + d.off_dmcrb, 0);
        self.mmio.write16(d.base_addr + d.off_dmtmd, d.dmtmd_word_normal);
        self.mmio.write8(d.base_addr + d.off_dmint, d.dmint_dtie);
        self.mmio.write16(d.base_addr + d.off_dmamd, d.dmamd_src_inc_dst_fixed);
        self.mmio.write8(d.dmast_addr, d.dmast_dmst);
        self.mmio.write8(d.base_addr + d.off_dmcnt, d.dmcnt_dte);
        self.mmio.barrier();

        self.startGpt13Ckh();
        self.dma_line_in_flight = true;
    }

    /// Non-blocking check whether an in-flight `DMAC0 Ch 0` scanline transfer completed.
    /// HUM Ch 16: never treat `DMSTS.ACT==0` as completion; require `DMSTS.DTIF` or
    /// `(DMCNT.DTE==0 and DMCRAL==0)`.
    pub fn isScanlineDmaComplete(self: *const EpdPort9Driver) bool {
        if (!self.dma_line_in_flight) return true;
        const d = dmac0_ch0;
        const sts = self.mmio.read8(d.base_addr + d.off_dmsts);
        const cnt = self.mmio.read8(d.base_addr + d.off_dmcnt);
        const cra = self.mmio.read32(d.base_addr + d.off_dmcra);
        return (sts & d.dmsts_dtif) != 0 or ((cnt & d.dmcnt_dte) == 0 and (cra & d.dmcra_low_mask) == 0);
    }

    /// Complete an in-flight `DMAC0 Ch 0` scanline transfer and latch/advance the gate driver.
    pub fn finishScanlineDma(self: *EpdPort9Driver) void {
        const d = dmac0_ch0;
        self.stopGpt13Ckh();
        self.mmio.write8(d.base_addr + d.off_dmcnt, 0);
        self.mmio.write8(d.base_addr + d.off_dmsts, 0);
        self.dma_line_in_flight = false;
        self.latchAndAdvanceGate();
        self.lines_clocked +|= 1;
    }

    /// Program `DMAC0 Ch 0` to stream `strobe_words` (`u32` `PORT9.PCNTR3` values)
    /// into `0x4040_0128`, run `GPT13A` (`EPD_CKH`), wait for DMA completion,
    /// then execute the exact Rev 1.1 `GPIO_OUT` horizontal/vertical latch sequence:
    /// `LEH` pulse (`P814`) -> `OEH` (`P514`) + `OEV` (`P715`) -> `CKV` (`P815`) -> clear.
    pub fn clockScanlineDma(self: *EpdPort9Driver, strobe_words: []const u32, src_dma_addr: u32) Error!void {
        try self.startScanlineDma(strobe_words, src_dma_addr);
        const d = dmac0_ch0;
        var done = false;
        for (0..self.dma_poll_limit) |_| {
            if (self.isScanlineDmaComplete()) {
                done = true;
                break;
            }
        }
        if (!done) {
            self.stopGpt13Ckh();
            self.mmio.write8(d.base_addr + d.off_dmcnt, 0);
            self.mmio.write8(d.base_addr + d.off_dmsts, 0);
            self.dma_line_in_flight = false;
            return error.DmaTimeout;
        }
        self.finishScanlineDma();
    }

    /// Direct CPU-strobed scanline fallback: drives `PORT9.PCNTR3` (`0x4040_0128`) and
    /// toggles `EPD_CKH` (`P515`) HIGH -> LOW per strobe word so every pixel quartet clocks
    /// into the ED060KHE source shift register, then latches & advances the gate driver.
    pub fn clockScanlineDirect(self: *EpdPort9Driver, strobe_words: []const u32) Error!void {
        if (!self.frame_active) return error.PowerNotGood;
        if (strobe_words.len == 0 or strobe_words.len > strobes_per_line) return error.InvalidStrobeLength;

        self.stopGpt13Ckh();
        writePfsDualUnlock(self.mmio, gpio.epd.ckh.port, pfs_pdr_out | pfs_dscr_high);
        defer writePfsDualUnlock(self.mmio, gpio.epd.ckh.port, pfs_pmr_periph | pfs_psel_gpt | pfs_dscr_high);

        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.leh, false);
        self.setPin(gpio.epd.ckh, false);
        for (strobe_words) |word| {
            self.mmio.write32(port9_pcntr3_addr, word);
            self.setPin(gpio.epd.ckh, true);
            self.setPin(gpio.epd.ckh, false);
        }
        self.mmio.barrier();
        self.latchAndAdvanceGate();
        self.lines_clocked +|= 1;
    }

    /// Advance the ED060KHE vertical gate shift register by one blank (non-driven) row
    /// when skipping rows outside a partial dirty-rect flush window or unchanged rows.
    fn advanceGateBlank(self: *EpdPort9Driver) void {
        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.oev, false);
        self.setPin(gpio.epd.ckv, true);
        self.mmio.barrier();
        self.holdStrobeTiming();
        self.setPin(gpio.epd.ckv, false);
        self.mmio.barrier();
        self.blank_gates_clocked +|= 1;
    }

    fn latchAndAdvanceGate(self: *const EpdPort9Driver) void {
        // Pulse EPD_LEH (P814, GPIO_OUT) HIGH -> LOW with bounded hold to latch source shift register.
        self.setPin(gpio.epd.leh, true);
        self.mmio.barrier();
        self.holdStrobeTiming();
        self.setPin(gpio.epd.leh, false);
        self.mmio.barrier();
        self.holdStrobeTiming();
        // Enable source output (EPD_OEH P514 GPIO_OUT) + gate output (EPD_OEV P715),
        // clock gate shift register (EPD_CKV P815) with bounded pulse width, then release outputs.
        self.setPin(gpio.epd.oeh, true);
        self.setPin(gpio.epd.oev, true);
        self.holdStrobeTiming();
        self.setPin(gpio.epd.ckv, true);
        self.mmio.barrier();
        self.holdStrobeTiming();
        self.setPin(gpio.epd.ckv, false);
        self.setPin(gpio.epd.oev, false);
        self.setPin(gpio.epd.oeh, false);
        self.mmio.barrier();
    }

    /// Terminate the active EPD scan frame and return all Port 9 and control outputs
    /// to idle levels with `GPT13` and `DMAC0 Ch 0` stopped.
    pub fn endFrame(self: *EpdPort9Driver) void {
        self.stopGpt13Ckh();
        self.mmio.write8(dmac0_ch0.base_addr + dmac0_ch0.off_dmcnt, 0);
        self.setPin(gpio.epd.oeh, false);
        self.setPin(gpio.epd.leh, false);
        self.setPin(gpio.epd.oev, false);
        self.setPin(gpio.epd.ckv, false);
        self.setPin(gpio.epd.spv, true);
        self.setPin(gpio.epd.border, false);
        hal_mmio.port_io.strobePort9Epd(self.mmio, 0x00, true);
        self.mmio.barrier();
        if (self.frame_active) {
            self.frames_completed +|= 1;
            self.frame_active = false;
        }
    }

    /// Flush rows `[start_row .. start_row + row_count)` of a packed 4-bpp gray4 framebuffer
    /// over `PORT9.PCNTR3` using DC-balanced transition waveforms (`prev_fb` optional).
    /// When `prev_fb != null` in fast/partial modes (`mode <= 2`), narrows `[start_row..end_row)`
    /// to the tight changed vertical span, returns immediately if zero rows changed, and
    /// fast-skips identical rows via blank gate clocking (`EPD_OEH=0`) without DMA transfers.
    pub fn flushGray4RowRange(
        self: *EpdPort9Driver,
        fb: []const u8,
        prev_fb: ?[]const u8,
        start_row: usize,
        row_count: usize,
        mode: u8,
        dma_strobe_buf: ?*[strobes_per_line]u32,
        dma_strobe_addr: u32,
    ) Error!void {
        if (row_count == 0 or start_row >= panel_height or row_count > panel_height - start_row) {
            return error.InvalidGeometry;
        }
        const req_end = start_row + row_count;
        if (fb.len < req_end * gray4_bytes_per_line) return error.InvalidGeometry;
        if (prev_fb) |pfb| {
            if (pfb.len < req_end * gray4_bytes_per_line) return error.InvalidGeometry;
        }
        if (!self.initialized) try self.configureHardware();

        const skip_unchanged = (prev_fb != null and mode <= 2);
        var scan_start = start_row;
        var scan_end = req_end;
        if (skip_unchanged) {
            const bounds = try computeDirtyRowBounds(fb, prev_fb.?, start_row, row_count);
            if (bounds.row_count == 0) {
                self.rows_skipped_unchanged +|= @intCast(row_count);
                self.last_flushed_rows = 0;
                return;
            }
            const skipped_outer = row_count - bounds.row_count;
            self.rows_skipped_unchanged +|= @intCast(skipped_outer);
            scan_start = bounds.first_row;
            scan_end = bounds.first_row + bounds.row_count;
        }

        const phases = waveformPhasesForMode(mode);
        var drive_bytes: [strobes_per_line]u8 = undefined;
        var local_strobes: [strobes_per_line]u32 = undefined;
        const strobes: *[strobes_per_line]u32 = dma_strobe_buf orelse &local_strobes;
        var flushed_in_pass: u32 = 0;

        for (phases) |phase| {
            try self.beginFrame(phase.border_high);
            errdefer self.endFrame();

            for (0..scan_start) |_| {
                self.advanceGateBlank();
            }

            var row: usize = scan_start;
            while (row < scan_end) : (row += 1) {
                const row_off = row * gray4_bytes_per_line;
                const row_slice = fb[row_off .. row_off + gray4_bytes_per_line];
                const prev_slice: ?[]const u8 = if (prev_fb) |pfb| pfb[row_off .. row_off + gray4_bytes_per_line] else null;
                if (skip_unchanged and prev_slice != null and std.mem.eql(u8, prev_slice.?, row_slice)) {
                    self.advanceGateBlank();
                    self.rows_skipped_unchanged +|= 1;
                    continue;
                }
                _ = try packGray4TransitionRow(prev_slice, row_slice, phase, &drive_bytes);
                _ = try buildScanlineStrobes(&drive_bytes, strobes);
                if (dma_strobe_buf != null and dma_strobe_addr != 0) {
                    try self.clockScanlineDma(strobes, dma_strobe_addr);
                } else {
                    try self.clockScanlineDirect(strobes);
                }
                flushed_in_pass +|= 1;
            }
            self.endFrame();
        }
        self.last_flushed_rows = flushed_in_pass;
    }

    /// Diff `fb` against mutable `prev_fb` (`SDRAM_EPD_FB_PREV`/`SDRAM_EPD_FB_BACK`),
    /// flush only the dirty vertical span, and synchronize the flushed rows into `prev_fb`.
    pub fn flushGray4DiffRect(
        self: *EpdPort9Driver,
        fb: []const u8,
        prev_fb: []u8,
        start_row: usize,
        row_count: usize,
        mode: u8,
        dma_strobe_buf: ?*[strobes_per_line]u32,
        dma_strobe_addr: u32,
    ) Error!DirtyRowBounds {
        const bounds = try computeDirtyRowBounds(fb, prev_fb, start_row, row_count);
        if (bounds.row_count == 0 and mode <= 2) {
            self.rows_skipped_unchanged +|= @intCast(row_count);
            self.last_flushed_rows = 0;
            return bounds;
        }
        const f_start = if (bounds.row_count > 0) bounds.first_row else start_row;
        const f_count = if (bounds.row_count > 0) bounds.row_count else row_count;
        try self.flushGray4RowRange(fb, prev_fb, f_start, f_count, mode, dma_strobe_buf, dma_strobe_addr);
        _ = try syncPrevFramebufferRows(prev_fb, fb, f_start, f_count);
        return bounds;
    }

    /// Flush `row_count` packed 4-bpp gray4 scanlines (`gray4_bytes_per_line` bytes each)
    /// over `PORT9.PCNTR3` using the phase schedule for `mode`. Uses `clockScanlineDma`
    /// when `dma_strobe_buf != null and dma_strobe_addr != 0`, otherwise `clockScanlineDirect`.
    /// Fails closed if `EPD_PWRGOOD` (`P500`) is LOW or Rev 1.1 `PMR=0` invariants fail.
    pub fn flushGray4Rows(
        self: *EpdPort9Driver,
        fb: []const u8,
        row_count: usize,
        mode: u8,
        dma_strobe_buf: ?*[strobes_per_line]u32,
        dma_strobe_addr: u32,
    ) Error!void {
        return self.flushGray4RowRange(fb, null, 0, row_count, mode, dma_strobe_buf, dma_strobe_addr);
    }

    /// Flush a full `1072x1448` packed 4-bpp gray4 framebuffer (`776,128` bytes)
    /// directly to the Rev 1.1 `ED060KHE` panel.
    pub fn flushGray4Framebuffer(
        self: *EpdPort9Driver,
        fb: []const u8,
        mode: u8,
        dma_strobe_buf: ?*[strobes_per_line]u32,
        dma_strobe_addr: u32,
    ) Error!void {
        return self.flushGray4Rows(fb, panel_height, mode, dma_strobe_buf, dma_strobe_addr);
    }
};

test "ED060KHE pixel packing and Port 9 scanline strobe masks preserve non-EPD pins" {
    try std.testing.expectEqual(@as(usize, 268), strobes_per_line);
    try std.testing.expectEqual(@as(usize, 536), gray4_bytes_per_line);

    const packed_byte = pack4Pixels(.darken, .lighten, .nop, .hold);
    try std.testing.expectEqual(@as(u8, 0b11_00_10_01), packed_byte);

    const lut = buildPhaseLut(3, 12);
    var gray4_row: [gray4_bytes_per_line]u8 = @splat(0x0F); // even=0 (darken), odd=15 (lighten)
    gray4_row[0] = 0x0F;
    gray4_row[1] = 0x77; // mid-gray -> nop, nop
    var drive_bytes: [strobes_per_line]u8 = undefined;
    const n_drive = try packGray4RowToDriveBytes(&gray4_row, &lut, &drive_bytes);
    try std.testing.expectEqual(@as(usize, strobes_per_line), n_drive);
    try std.testing.expectEqual(pack4Pixels(.darken, .lighten, .nop, .nop), drive_bytes[0]);

    var strobes: [strobes_per_line]u32 = undefined;
    const n_strobes = try buildScanlineStrobes(&drive_bytes, &strobes);
    try std.testing.expectEqual(@as(usize, strobes_per_line), n_strobes);

    const sph_bit: u16 = @as(u16, 1) << gpio.epd.sph.port.pin;
    for (strobes, 0..) |word, col| {
        const posr: u16 = @truncate(word);
        const porr: u16 = @truncate(word >> 16);
        try std.testing.expectEqual(@as(u16, 0), posr & porr);
        try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr | porr);
        try std.testing.expectEqual(@as(u16, 0), (posr | porr) & port9_non_epd_mask);
        if (col == 0) {
            try std.testing.expect((porr & sph_bit) != 0);
            try std.testing.expect((posr & sph_bit) == 0);
        } else {
            try std.testing.expect((posr & sph_bit) != 0);
            try std.testing.expect((porr & sph_bit) == 0);
        }
    }
}

test "Rev 1.1 P814/P514 PMR=0 workaround, USBFS module-stop, and GPT13A-only GTIOR invariants" {
    var hw: MockEpdHw = .{};
    // Seed forbidden dual-PMR=1 state and cleared USBFS stop bit before init.
    const p814_idx = MockEpdHw.pfsIndex(hal_mmio.port_io.pfsAddr(gpio.epd.leh.port)).?;
    const p514_idx = MockEpdHw.pfsIndex(hal_mmio.port_io.pfsAddr(gpio.epd.oeh.port)).?;
    const p515_idx = MockEpdHw.pfsIndex(hal_mmio.port_io.pfsAddr(gpio.epd.ckh.port)).?;
    hw.pfs_regs[p814_idx] = pfs_pmr_periph | pfs_psel_gpt;
    hw.pfs_regs[p514_idx] = pfs_pmr_periph | pfs_psel_gpt;
    hw.mstpcrb = 0;
    try std.testing.expect(!verifyRev11PmrInvariants(hw.bus()));

    var drv = EpdPort9Driver.init(hw.bus());
    try drv.configureHardware();

    // P814 (EPD_LEH) and P514 (EPD_OEH) MUST be PMR=0 (GPIO_OUT); P515 (EPD_CKH) MUST be PMR=1 GPT13A.
    try std.testing.expect(verifyRev11PmrInvariants(hw.bus()));
    try std.testing.expectEqual(@as(u32, 0), hw.pfs_regs[p814_idx] & pfs_pmr_periph);
    try std.testing.expectEqual(@as(u32, 0), hw.pfs_regs[p514_idx] & pfs_pmr_periph);
    try std.testing.expect((hw.pfs_regs[p515_idx] & pfs_pmr_periph) != 0);
    // USBFS remains module-stopped, DMAC0 & GPT13 ungated, GPT13.GTIOR.OBE stays 0.
    try std.testing.expect((hw.mstpcrb & mstp_usbfs_bit) != 0);
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcra & mstp_dmac0_bit);
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcre & mstp_gpt13_bit);
    try std.testing.expectEqual(@as(u32, 0), hw.gpt13_gtior & gpt13_gtior_obe_bit);
    try std.testing.expectEqual(gpt13_gtior_ckh_only, hw.gpt13_gtior);

    // Violating P814 PMR=1 causes beginFrame to fail closed with InvalidPmrInvariant.
    hw.setInputPin(gpio.epd.pwrgood, true);
    hw.pfs_regs[p814_idx] = pfs_pmr_periph;
    try std.testing.expectError(error.InvalidPmrInvariant, drv.beginFrame(false));
}

test "scanline DMA and GPIO control sequencing enforces PWRGOOD, DMAC0 Ch 0, and LEH->OEH/OEV->CKV order" {
    var hw: MockEpdHw = .{};
    var drv = EpdPort9Driver.init(hw.bus());
    try drv.configureHardware();

    // PWRGOOD LOW -> beginFrame fails closed.
    try std.testing.expectError(error.PowerNotGood, drv.beginFrame(false));

    hw.setInputPin(gpio.epd.pwrgood, true);
    try drv.beginFrame(true);
    hw.write_count = 0;

    var drive_bytes: [4]u8 = .{ 0x55, 0xAA, 0x0F, 0xF0 };
    var strobes: [4]u32 = undefined;
    _ = try buildScanlineStrobes(&drive_bytes, &strobes);
    try drv.clockScanlineDma(&strobes, 0x2200_1000);
    try std.testing.expectEqual(@as(u32, 1), drv.lines_clocked);

    // Verify DMAC0 Ch 0 target register = PORT9.PCNTR3 (0x4040_0128) and exact control sequence order.
    var seen_dmdar = false;
    var seen_gpt_start = false;
    var leh_hi_idx: ?usize = null;
    var leh_lo_idx: ?usize = null;
    var oeh_hi_idx: ?usize = null;
    var ckv_hi_idx: ?usize = null;
    const p8_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.epd.leh.port.bank);
    const p5_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.epd.oeh.port.bank);
    const ckv_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.epd.ckv.port.bank);
    const leh_bit: u32 = @as(u32, 1) << gpio.epd.leh.port.pin;
    const oeh_bit: u32 = @as(u32, 1) << gpio.epd.oeh.port.pin;
    const ckv_bit: u32 = @as(u32, 1) << gpio.epd.ckv.port.pin;

    for (hw.writes[0..hw.write_count], 0..) |op, i| {
        if (op.addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmdar and op.val == port9_pcntr3_addr) {
            seen_dmdar = true;
        }
        if (op.addr == gpt13_base_addr + hal_mmio.timers.off_gtstr and op.val == (@as(u32, 1) << gpt13_channel)) {
            seen_gpt_start = true;
        }
        if (op.addr == p8_pcntr3 and op.val == leh_bit and leh_hi_idx == null) leh_hi_idx = i;
        if (op.addr == p8_pcntr3 and op.val == (leh_bit << 16) and leh_hi_idx != null and leh_lo_idx == null) leh_lo_idx = i;
        if (op.addr == p5_pcntr3 and op.val == oeh_bit and oeh_hi_idx == null) oeh_hi_idx = i;
        if (op.addr == ckv_pcntr3 and op.val == ckv_bit and ckv_hi_idx == null) ckv_hi_idx = i;
    }
    try std.testing.expect(seen_dmdar);
    try std.testing.expect(seen_gpt_start);
    try std.testing.expect(leh_hi_idx != null and leh_lo_idx != null and oeh_hi_idx != null and ckv_hi_idx != null);
    try std.testing.expect(leh_hi_idx.? < leh_lo_idx.?);
    try std.testing.expect(leh_lo_idx.? < oeh_hi_idx.?);
    try std.testing.expect(oeh_hi_idx.? < ckv_hi_idx.?);

    // Direct CPU-strobed path also succeeds cleanly and endFrame increments completed frame count.
    try drv.clockScanlineDirect(&strobes);
    try std.testing.expectEqual(@as(u32, 2), drv.lines_clocked);
    drv.endFrame();
    try std.testing.expectEqual(@as(u32, 1), drv.frames_completed);

    // Anti-back-powering power-down clears EPD_WAKEUP/PWRUP/VCOM_CTRL.
    preparePowerDown(hw.bus());
    const p9_out = hw.port_out[9];
    try std.testing.expectEqual(@as(u32, 0), p9_out & (@as(u32, 1) << gpio.epd.wakeup.port.pin));
    try std.testing.expectEqual(@as(u32, 0), p9_out & (@as(u32, 1) << gpio.epd.pwrup.port.pin));
    try std.testing.expectEqual(@as(u32, 0), p9_out & (@as(u32, 1) << gpio.epd.vcom_ctrl.port.pin));
}

const MockWrite = struct {
    addr: usize,
    val: u32,
    width: u8,
};

const MockEpdHw = struct {
    writes: [512]MockWrite = undefined,
    write_count: usize = 0,
    port_out: [16]u32 = @splat(0),
    port_in: [16]u32 = @splat(0),
    pfs_regs: [256]u32 = @splat(0),
    mstpcra: u32 = mstp_dmac0_bit,
    mstpcrb: u32 = mstp_usbfs_bit,
    mstpcre: u32 = mstp_gpt13_bit,
    delsr0: u32 = 0,
    dmcra: u32 = 0,
    dmcnt: u8 = 0,
    dmint: u8 = 0,
    dmast: u8 = 0,
    dmsts_val: u8 = 0, // Idle ACT=0, DTIF=0 before beat 0 (real RA8P1 silicon behavior)
    gpt13_gtior: u32 = 0,
    gpt13_running: bool = false,
    idle_polls_before_beat: u32 = 3,
    idle_polls_rem: u32 = 3,
    beats_transferred: u32 = 0,
    dmsts_polls: u32 = 0,
    stall_dma: bool = false,
    suppress_dtif: bool = false,
    pwpr_unlocked: bool = false,
    pwprs_unlocked: bool = false,

    fn bus(self: *MockEpdHw) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = bar,
        };
    }

    fn setInputPin(self: *MockEpdHw, sig: gpio.Signal, high: bool) void {
        const bit: u32 = @as(u32, 1) << sig.port.pin;
        if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
    }

    fn pfsIndex(addr: usize) ?usize {
        if (addr < hal_mmio.port_io.pfs_base) return null;
        const idx = (addr - hal_mmio.port_io.pfs_base) / 4;
        return if (idx < 256) idx else null;
    }

    fn push(self: *MockEpdHw, addr: usize, val: u32, width: u8) void {
        if (self.write_count < self.writes.len) {
            self.writes[self.write_count] = .{ .addr = addr, .val = val, .width = width };
            self.write_count += 1;
        }
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *MockEpdHw = @ptrCast(@alignCast(ptr));
        if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmcnt) return self.dmcnt;
        if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmsts) {
            self.dmsts_polls += 1;
            const armed = self.gpt13_running and
                (self.dmast & dmac0_ch0.dmast_dmst) != 0 and
                (self.dmcnt & dmac0_ch0.dmcnt_dte) != 0 and
                (self.delsr0 & 0x3FF) == elc_event_gpt13_overflow and
                !self.stall_dma;
            if (armed and (self.dmcra & dmac0_ch0.dmcra_low_mask) > 0) {
                if (self.idle_polls_rem > 0) {
                    self.idle_polls_rem -= 1;
                    // Return ACT=0, DTIF=0 while waiting for first GPT13 overflow trigger.
                    return 0;
                }
                self.dmcra -= 1;
                self.beats_transferred += 1;
                if ((self.dmcra & dmac0_ch0.dmcra_low_mask) == 0) {
                    self.dmcnt &= ~dmac0_ch0.dmcnt_dte;
                    if (!self.suppress_dtif and (self.dmint & dmac0_ch0.dmint_dtie) != 0) {
                        self.dmsts_val = dmac0_ch0.dmsts_dtif;
                    } else {
                        self.dmsts_val = 0;
                    }
                } else {
                    // Between peripheral triggers ACT returns to 0 on real silicon.
                    self.dmsts_val = if ((self.beats_transferred & 1) != 0) dmac0_ch0.dmsts_act else 0;
                }
            }
            return self.dmsts_val;
        }
        return 0;
    }

    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *MockEpdHw = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 1);
        if (addr == hal_mmio.port_io.pwpr_addr) {
            self.pwpr_unlocked = (val & hal_mmio.port_io.pwpr_pfswe) != 0;
        } else if (addr == hal_mmio.port_io.pwprs_addr) {
            self.pwprs_unlocked = (val & hal_mmio.port_io.pwpr_pfswe) != 0;
        } else if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmcnt) {
            self.dmcnt = val;
            if ((val & dmac0_ch0.dmcnt_dte) != 0) {
                self.idle_polls_rem = self.idle_polls_before_beat;
            }
        } else if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmint) {
            self.dmint = val;
        } else if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmsts) {
            self.dmsts_val &= val;
        } else if (addr == dmac0_ch0.dmast_addr) {
            self.dmast = val;
        }
    }

    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }

    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *MockEpdHw = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 2);
    }

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *MockEpdHw = @ptrCast(@alignCast(ptr));
        if (addr == mstpcra_addr) return self.mstpcra;
        if (addr == mstpcrb_addr) return self.mstpcrb;
        if (addr == mstpcre_addr) return self.mstpcre;
        if (addr == icu_delsr0_addr) return self.delsr0;
        if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmcra) return self.dmcra;
        if (pfsIndex(addr)) |idx| return self.pfs_regs[idx];
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - hal_mmio.port_io.port0_base) % 0x20;
            if (off == hal_mmio.port_io.off_pcntr2) return self.port_in[bank];
            return self.port_out[bank];
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockEpdHw = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 4);
        if (addr == mstpcra_addr) {
            self.mstpcra = val;
        } else if (addr == mstpcrb_addr) {
            self.mstpcrb = val;
        } else if (addr == mstpcre_addr) {
            self.mstpcre = val;
        } else if (addr == icu_delsr0_addr) {
            self.delsr0 = val;
        } else if (addr == dmac0_ch0.base_addr + dmac0_ch0.off_dmcra) {
            self.dmcra = val;
        } else if (addr == gpt13_base_addr + hal_mmio.timers.off_gtior) {
            self.gpt13_gtior = val;
        } else if (addr == gpt13_base_addr + hal_mmio.timers.off_gtstr) {
            if ((val & (@as(u32, 1) << gpt13_channel)) != 0) self.gpt13_running = true;
        } else if (addr == gpt13_base_addr + hal_mmio.timers.off_gtstp) {
            if ((val & (@as(u32, 1) << gpt13_channel)) != 0) self.gpt13_running = false;
        } else if (pfsIndex(addr)) |idx| {
            if (self.pwpr_unlocked and self.pwprs_unlocked) {
                self.pfs_regs[idx] = val;
            }
        } else if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - hal_mmio.port_io.port0_base) % 0x20;
            if (off == hal_mmio.port_io.off_pcntr3) {
                self.port_out[bank] |= (val & 0xFFFF);
                self.port_out[bank] &= ~(val >> 16);
            }
        }
    }

    fn bar(_: *anyopaque) void {}
};

test "clockScanlineDma links ICU DELSR0 to GPT13 overflow, completes all beats despite ACT=0, and times out on stall" {
    var hw: MockEpdHw = .{ .idle_polls_before_beat = 5 };
    var drv = EpdPort9Driver.init(hw.bus());
    try drv.configureHardware();
    try std.testing.expectEqual(elc_event_gpt13_overflow, hw.delsr0);

    hw.setInputPin(gpio.epd.pwrgood, true);
    try drv.beginFrame(false);

    var drive_bytes: [8]u8 = .{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    var strobes: [8]u32 = undefined;
    _ = try buildScanlineStrobes(&drive_bytes, &strobes);

    // 1. Must NOT abort on iteration 0 when DMSTS.ACT == 0; must wait for all 8 beats to complete.
    try drv.clockScanlineDma(&strobes, 0x2200_2000);
    try std.testing.expectEqual(@as(u32, 8), hw.beats_transferred);
    try std.testing.expectEqual(@as(u32, 0), hw.dmcra);
    try std.testing.expect(hw.dmsts_polls >= 5 + 8);
    try std.testing.expect(!hw.gpt13_running);
    try std.testing.expectEqual(@as(u8, 0), hw.dmcnt);
    try std.testing.expectEqual(@as(u32, 1), drv.lines_clocked);

    // 2. Also completes via (DMCNT.DTE == 0 and DMCRAL == 0) even if DTIF is suppressed.
    hw.beats_transferred = 0;
    hw.suppress_dtif = true;
    try drv.clockScanlineDma(&strobes, 0x2200_2000);
    try std.testing.expectEqual(@as(u32, 8), hw.beats_transferred);
    try std.testing.expectEqual(@as(u32, 2), drv.lines_clocked);

    // 3. Stalled DMA with DMSTS.ACT == 0 forever must return error.DmaTimeout (not false success).
    hw.suppress_dtif = false;
    hw.stall_dma = true;
    hw.beats_transferred = 0;
    drv.dma_poll_limit = 16;
    try std.testing.expectError(error.DmaTimeout, drv.clockScanlineDma(&strobes, 0x2200_2000));
    try std.testing.expectEqual(@as(u32, 0), hw.beats_transferred);
    try std.testing.expect(!hw.gpt13_running);
    try std.testing.expectEqual(@as(u8, 0), hw.dmcnt);
}

test "flushGray4Rows drives direct and DMA Port 9 phases and fails closed on short buffer or low PWRGOOD" {
    var hw: MockEpdHw = .{};
    var drv = EpdPort9Driver.init(hw.bus());
    var two_rows: [2 * gray4_bytes_per_line]u8 = @splat(0x0F);

    try std.testing.expectError(error.InvalidGeometry, drv.flushGray4Framebuffer(&two_rows, 2, null, 0));
    try std.testing.expectEqual(@as(u32, 0), drv.frames_completed);

    try std.testing.expectError(error.PowerNotGood, drv.flushGray4Rows(&two_rows, 2, 2, null, 0));
    try std.testing.expect(!drv.frame_active);
    try std.testing.expectEqual(@as(u32, 0), drv.frames_completed);

    hw.setInputPin(gpio.epd.pwrgood, true);
    try drv.flushGray4Rows(&two_rows, 2, 2, null, 0);
    try std.testing.expect(drv.initialized);
    try std.testing.expect(!drv.frame_active);
    try std.testing.expectEqual(@as(u32, 1), drv.frames_completed);
    try std.testing.expectEqual(@as(u32, 2), drv.lines_clocked);
    try std.testing.expect(verifyRev11PmrInvariants(hw.bus()));

    var dma_buf: [strobes_per_line]u32 align(32) = @splat(0);
    hw.beats_transferred = 0;
    try drv.flushGray4Rows(&two_rows, 2, 4, &dma_buf, 0x2200_4000);
    try std.testing.expectEqual(@as(u32, 5), drv.frames_completed);
    try std.testing.expectEqual(@as(u32, 8 * strobes_per_line), hw.beats_transferred);
    try std.testing.expect(!hw.gpt13_running);
}

test "ED060KHE DC-balanced waveforms, 20 MHz CKH divider, direct CKH toggle, partial row range, and VCOM encode" {
    // 240 MHz PCLKD / 12 = 20 MHz <= 20 MHz max CKH.
    try std.testing.expect(default_ckh_period_counts >= 12);

    // Every gray level 0..15 across GC4 and GC16 phases has net DC balance == 0.
    for ([_][]const WaveformPhase{ &gc4_waveform_phases, &gc16_waveform_phases }) |phases| {
        for (0..16) |g| {
            var dc_sum: i32 = 0;
            for (phases) |ph| {
                const lut = buildPolarizedPhaseLut(ph);
                dc_sum += switch (lut[g]) {
                    .darken => @as(i32, -1),
                    .lighten => @as(i32, 1),
                    .nop, .hold => @as(i32, 0),
                };
            }
            try std.testing.expectEqual(@as(i32, 0), dc_sum);
        }
    }

    // VCOM encoding: -1500 mV -> 150 (0x96, 0x00); -2600 mV -> 260 (0x04, 0x01).
    try std.testing.expectEqualSlices(u8, &.{ 0x96, 0x00 }, &encodeTps651851Vcom(-1500));
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x01 }, &encodeTps651851Vcom(-2600));

    // Direct scanline fallback toggles EPD_CKH per strobe word and restores GPT13A mux.
    var hw: MockEpdHw = .{};
    var drv = EpdPort9Driver.init(hw.bus());
    try drv.configureHardware();
    hw.setInputPin(gpio.epd.pwrgood, true);
    try drv.beginFrame(false);
    hw.write_count = 0;
    var drive_bytes: [4]u8 = .{ 0x55, 0xAA, 0x0F, 0xF0 };
    var strobes: [4]u32 = undefined;
    _ = try buildScanlineStrobes(&drive_bytes, &strobes);
    try drv.clockScanlineDirect(&strobes);
    const ckh_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.epd.ckh.port.bank);
    const ckh_bit: u32 = @as(u32, 1) << gpio.epd.ckh.port.pin;
    var ckh_high_pulses: usize = 0;
    for (hw.writes[0..hw.write_count]) |op| {
        if (op.addr == ckh_pcntr3 and op.val == ckh_bit) ckh_high_pulses += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), ckh_high_pulses);
    drv.endFrame();

    // Partial dirty-row flush only clocks rows inside [start_row .. start_row + row_count).
    var four_rows: [4 * gray4_bytes_per_line]u8 = @splat(0x0F);
    var prev_rows: [4 * gray4_bytes_per_line]u8 = @splat(0x0F);
    four_rows[2 * gray4_bytes_per_line] = 0xF0;
    drv.lines_clocked = 0;
    try drv.flushGray4RowRange(&four_rows, &prev_rows, 2, 1, 2, null, 0);
    try std.testing.expectEqual(@as(u32, 1), drv.lines_clocked);

    // ensurePowerUp fails closed when PWRGOOD never rises, and succeeds when PWRGOOD is high.
    hw.setInputPin(gpio.epd.pwrgood, false);
    try std.testing.expectError(error.PowerNotGood, drv.ensurePowerUp(4, 0, null, null));
    hw.setInputPin(gpio.epd.pwrgood, true);
    try drv.ensurePowerUp(4, 0, null, null);
}

test "EPD partial dirty-rect scanning skips identical rows, avoids no-op scans, and syncs FB_PREV" {
    var hw: MockEpdHw = .{};
    hw.setInputPin(gpio.epd.pwrgood, true);
    var drv = EpdPort9Driver.init(hw.bus());
    try drv.configureHardware();

    var cur_fb: [8 * gray4_bytes_per_line]u8 = @splat(0x77);
    var prev_fb: [8 * gray4_bytes_per_line]u8 = @splat(0x77);

    // 1. Completely identical frames in fast/partial mode (mode=2) trigger ZERO panel scans.
    drv.frames_completed = 0;
    drv.lines_clocked = 0;
    drv.rows_skipped_unchanged = 0;
    try drv.flushGray4RowRange(&cur_fb, &prev_fb, 0, 8, 2, null, 0);
    try std.testing.expectEqual(@as(u32, 0), drv.frames_completed);
    try std.testing.expectEqual(@as(u32, 0), drv.lines_clocked);
    try std.testing.expectEqual(@as(u32, 8), drv.rows_skipped_unchanged);
    try std.testing.expectEqual(@as(?DirtyRect, null), try computeDirtyRect(&cur_fb, &prev_fb, 0, 8));

    // 2. Dirty sub-rect on rows 2 and 5 (row 3..4 unchanged inside span): clocks ONLY rows 2 and 5!
    cur_fb[2 * gray4_bytes_per_line + 10] = 0x0F;
    cur_fb[5 * gray4_bytes_per_line + 20] = 0xF0;
    const rect = (try computeDirtyRect(&cur_fb, &prev_fb, 0, 8)).?;
    try std.testing.expectEqual(@as(u16, 20), rect.x);
    try std.testing.expectEqual(@as(u16, 2), rect.y);
    try std.testing.expectEqual(@as(u16, 22), rect.w);
    try std.testing.expectEqual(@as(u16, 4), rect.h);

    drv.frames_completed = 0;
    drv.lines_clocked = 0;
    drv.rows_skipped_unchanged = 0;
    const bounds = try drv.flushGray4DiffRect(&cur_fb, &prev_fb, 0, 8, 2, null, 0);
    try std.testing.expectEqual(@as(usize, 2), bounds.first_row);
    try std.testing.expectEqual(@as(usize, 4), bounds.row_count);
    try std.testing.expectEqual(@as(usize, 2), bounds.changed_rows);
    try std.testing.expectEqual(@as(u32, 1), drv.frames_completed);
    try std.testing.expectEqual(@as(u32, 2), drv.lines_clocked);
    try std.testing.expectEqual(@as(u32, 2), drv.last_flushed_rows);
    try std.testing.expect(drv.rows_skipped_unchanged >= 2);
    // prev_fb is now synchronized: second diff-flush clocks 0 lines and 0 frames.
    drv.frames_completed = 0;
    drv.lines_clocked = 0;
    const bounds2 = try drv.flushGray4DiffRect(&cur_fb, &prev_fb, 0, 8, 2, null, 0);
    try std.testing.expectEqual(@as(usize, 0), bounds2.row_count);
    try std.testing.expectEqual(@as(u32, 0), drv.frames_completed);
    try std.testing.expectEqual(@as(u32, 0), drv.lines_clocked);

    // 3. Non-blocking startScanlineDma / isScanlineDmaComplete / finishScanlineDma state machine.
    try drv.beginFrame(false);
    var drive_bytes: [4]u8 = .{ 0x55, 0xAA, 0x0F, 0xF0 };
    var strobes: [4]u32 = undefined;
    _ = try buildScanlineStrobes(&drive_bytes, &strobes);
    try drv.startScanlineDma(&strobes, 0x2200_3000);
    try std.testing.expect(drv.dma_line_in_flight);
    var polls: u32 = 0;
    while (!drv.isScanlineDmaComplete()) : (polls += 1) {
        try std.testing.expect(polls < 64);
    }
    drv.finishScanlineDma();
    try std.testing.expect(!drv.dma_line_in_flight);
    try std.testing.expectEqual(@as(u32, 1), drv.lines_clocked);
    drv.endFrame();
    _ = epd_waveform_rot;
}
