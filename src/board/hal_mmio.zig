//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed, freestanding RA8P1 MMIO register-map glue for the ereader board:
//! - RIIC0 (`I2C_SENS`), RIIC1 (`IIC1_CAM`), RIIC2 (`I2C_PWR`) (HUM Ch 39.2)
//! - SCI5 (`FSC-BT1058` Bluetooth UART) & SCI0 (`ESP32-C6` UART) (HUM Ch 38)
//! - OSPI0 / xSPI0 (`IS25LX512M` 64 MiB Octal NOR on `OM_0_CS1`) (HUM Ch 44)
//! - Port 9 `PCNTR3` atomic single-write EPD strobe (`EPD_D0..D7` + `EPD_SPH`) & `PmnPFS` (HUM Ch 19-20)
//! - GPT10 dual-channel Cool/Warm frontlight PWM (`FL_COOL_PWM`/`FL_WARM_PWM`) & AGT0 timer (HUM Ch 22, 24)
//! - Armv8-M PMSAv8 MPU register loader for Cortex-M85 & Cortex-M33 (`0xE000_ED90`)
//!
//! All register addresses match Renesas RA8P1 HUM and `ra8_hal` / `ra8_mpu` verbatim.
//! Generic over `MmioBus` so host unit tests exercise every register write sequence
//! deterministically while freestanding M85/M33 builds bind directly to `HardwareMmio`.

const std = @import("std");
const gpio = @import("gpio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");
const mcu = @import("mcu.zig");

/// Freestanding typed MMIO bus vtable (zero heap, zero libc, mockable on host).
pub const MmioBus = struct {
    ptr: *anyopaque,
    read8Fn: *const fn (*anyopaque, addr: usize) u8,
    write8Fn: *const fn (*anyopaque, addr: usize, val: u8) void,
    read16Fn: *const fn (*anyopaque, addr: usize) u16,
    write16Fn: *const fn (*anyopaque, addr: usize, val: u16) void,
    read32Fn: *const fn (*anyopaque, addr: usize) u32,
    write32Fn: *const fn (*anyopaque, addr: usize, val: u32) void,
    barrierFn: *const fn (*anyopaque) void,

    pub fn read8(self: MmioBus, addr: usize) u8 {
        return self.read8Fn(self.ptr, addr);
    }
    pub fn write8(self: MmioBus, addr: usize, val: u8) void {
        self.write8Fn(self.ptr, addr, val);
    }
    pub fn read16(self: MmioBus, addr: usize) u16 {
        return self.read16Fn(self.ptr, addr);
    }
    pub fn write16(self: MmioBus, addr: usize, val: u16) void {
        self.write16Fn(self.ptr, addr, val);
    }
    pub fn read32(self: MmioBus, addr: usize) u32 {
        return self.read32Fn(self.ptr, addr);
    }
    pub fn write32(self: MmioBus, addr: usize, val: u32) void {
        self.write32Fn(self.ptr, addr, val);
    }
    pub fn barrier(self: MmioBus) void {
        self.barrierFn(self.ptr);
    }
};

/// Direct volatile MMIO implementation for Cortex-M85 & Cortex-M33 freestanding silicon.
pub const HardwareMmio = struct {
    var token: u8 = 0;

    pub fn bus() MmioBus {
        return .{
            .ptr = @ptrCast(&token),
            .read8Fn = hwRead8,
            .write8Fn = hwWrite8,
            .read16Fn = hwRead16,
            .write16Fn = hwWrite16,
            .read32Fn = hwRead32,
            .write32Fn = hwWrite32,
            .barrierFn = hwBarrier,
        };
    }

    fn hwRead8(_: *anyopaque, addr: usize) u8 {
        if (addr == 0) return 0;
        return @as(*const volatile u8, @ptrFromInt(addr)).*;
    }
    fn hwWrite8(_: *anyopaque, addr: usize, val: u8) void {
        if (addr == 0) return;
        @as(*volatile u8, @ptrFromInt(addr)).* = val;
    }
    fn hwRead16(_: *anyopaque, addr: usize) u16 {
        if (addr == 0 or (addr & 1) != 0) return 0;
        return @as(*const volatile u16, @ptrFromInt(addr)).*;
    }
    fn hwWrite16(_: *anyopaque, addr: usize, val: u16) void {
        if (addr == 0 or (addr & 1) != 0) return;
        @as(*volatile u16, @ptrFromInt(addr)).* = val;
    }
    fn hwRead32(_: *anyopaque, addr: usize) u32 {
        if (addr == 0 or (addr & 3) != 0) return 0;
        return @as(*const volatile u32, @ptrFromInt(addr)).*;
    }
    fn hwWrite32(_: *anyopaque, addr: usize, val: u32) void {
        if (addr == 0 or (addr & 3) != 0) return;
        @as(*volatile u32, @ptrFromInt(addr)).* = val;
    }
    fn hwBarrier(_: *anyopaque) void {
        const builtin = @import("builtin");
        if (builtin.cpu.arch == .thumb) {
            asm volatile ("dsb sy\nisb sy" ::: .{ .memory = true });
        }
    }
};

/// RIIC0 (`I2C_SENS`), RIIC1 (`IIC1_CAM`), RIIC2 (`I2C_PWR`) register map (HUM Ch 39.2.1).
pub const riic = struct {
    pub const base_addr: usize = 0x4025_E000;
    pub const channel_stride: usize = 0x100;
    pub const channel_count: u8 = 3;

    pub const off_iccr1: usize = 0x00;
    pub const off_iccr2: usize = 0x01;
    pub const off_icmr1: usize = 0x02;
    pub const off_icfer: usize = 0x05;
    pub const off_icsr2: usize = 0x09;
    pub const off_icbrl: usize = 0x10;
    pub const off_icbrh: usize = 0x11;
    pub const off_icdrt: usize = 0x12;
    pub const off_icdrr: usize = 0x13;

    pub const iccr1_iicrst: u8 = 1 << 6;
    pub const iccr1_ice: u8 = 1 << 7;
    pub const iccr2_st: u8 = 1 << 1;
    pub const iccr2_rs: u8 = 1 << 2;
    pub const iccr2_sp: u8 = 1 << 3;
    pub const iccr2_bbsy: u8 = 1 << 7;
    pub const icfer_male: u8 = 1 << 1;
    pub const icfer_nacke: u8 = 1 << 4;
    pub const icfer_scle: u8 = 1 << 6;
    pub const icfer_fmpe: u8 = 1 << 7;
    pub const icsr2_al: u8 = 1 << 1;
    pub const icsr2_start: u8 = 1 << 2;
    pub const icsr2_stop: u8 = 1 << 3;
    pub const icsr2_nackf: u8 = 1 << 4;
    pub const icsr2_tdre: u8 = 1 << 7;

    pub fn channelForBus(bus_id: i2c.BusId) ?u8 {
        return switch (bus_id) {
            .i2c_sens => 0,
            .iic1_cam => 1,
            .i2c_pwr => 2,
            .i2c_pd_local, .i2c_pdb_local => null,
        };
    }

    pub fn base(channel: u8) ?usize {
        if (channel >= channel_count) return null;
        return base_addr + @as(usize, channel) * channel_stride;
    }

    /// Execute HUM Ch 39.3.2 RIIC reset + bitrate + enable sequence.
    pub fn configureController(mmio: MmioBus, channel: u8, cks: u3, icbrl: u8, icbrh: u8, fast_plus: bool) bool {
        const b = base(channel) orelse return false;
        // 1. Disable ICE, assert IICRST, re-enable ICE for register programming.
        mmio.write8(b + off_iccr1, 0);
        mmio.write8(b + off_iccr1, iccr1_iicrst);
        mmio.write8(b + off_iccr1, iccr1_ice | iccr1_iicrst);
        // 2. Clock divider + bit-rate high/low + single-controller feature enables.
        mmio.write8(b + off_icmr1, (@as(u8, cks) << 4) | 0x08);
        mmio.write8(b + off_icbrl, icbrl | 0xE0);
        mmio.write8(b + off_icbrh, icbrh | 0xE0);
        var fer: u8 = icfer_male | icfer_nacke | icfer_scle;
        if (fast_plus) fer |= icfer_fmpe;
        mmio.write8(b + off_icfer, fer);
        // 3. Release IICRST while keeping ICE asserted.
        mmio.write8(b + off_iccr1, iccr1_ice);
        return true;
    }
};

/// SCI_B (`SCI0` ESP32-C6 service UART, `SCI5` FSC-BT1058 BT UART) (HUM Ch 38).
pub const sci = struct {
    pub const base_addr: usize = 0x4035_8000;
    pub const channel_stride: usize = 0x100;
    pub const channel_count: u8 = 10;
    pub const esp32_channel: u8 = 0;
    pub const bt_channel: u8 = 5;

    pub const off_rdr: usize = 0x00;
    pub const off_tdr: usize = 0x04;
    pub const off_ccr0: usize = 0x08;
    pub const off_ccr1: usize = 0x0C;
    pub const off_ccr2: usize = 0x10;
    pub const off_ccr3: usize = 0x14;
    pub const off_fcr: usize = 0x24;
    pub const off_csr: usize = 0x48;
    pub const off_cfclr: usize = 0x68;
    pub const off_ffclr: usize = 0x70;

    pub const ccr0_re: u32 = 1 << 0;
    pub const ccr0_te: u32 = 1 << 4;
    pub const ccr1_ctse: u32 = 1 << 0;
    pub const ccr1_spb2dt: u32 = 1 << 4;
    pub const ccr1_spb2io: u32 = 1 << 5;
    /// Keep TXD idling HIGH when `TE=0` (HUM Ch 38.2.6 `CCR1.SPB2DT|SPB2IO`).
    pub const ccr1_tx_idle_high: u32 = ccr1_spb2dt | ccr1_spb2io;
    /// Default bit-rate modulation duty `MDDR[31:24] = 0xFF` (HUM Ch 38.2.7).
    pub const ccr2_mddr_default: u32 = @as(u32, 0xFF) << 24;
    /// Async 8N1 (`LSBF=1<<12`, `CHR=8bit(2)<<8`, `BPEN=1<<7`, `CPHA=0`, `CPOL=0`).
    pub const ccr3_async_8n1: u32 = 0x0000_1280;
    /// Defined writable clear mask for `CFCLR` (`ra8_hal/regs/sci.zig`).
    pub const cfclr_clear_all: u32 = 0x9D07_0010;
    /// Clear FIFO receive data ready flag in `FFCLR`.
    pub const ffclr_drc: u32 = 0x0000_0001;
    pub const csr_tdre: u32 = 1 << 29;
    pub const csr_tend: u32 = 1 << 30;
    pub const csr_rdrf: u32 = 1 << 31;

    pub fn base(channel: u8) ?usize {
        if (channel >= channel_count) return null;
        return base_addr + @as(usize, channel) * channel_stride;
    }

    pub fn configureAsyncUart(mmio: MmioBus, channel: u8, brr: u8, hw_flow_ctrl: bool) bool {
        const b = base(channel) orelse return false;
        mmio.write32(b + off_ccr0, 0);
        mmio.write32(b + off_ccr1, ccr1_tx_idle_high | (if (hw_flow_ctrl) ccr1_ctse else 0));
        mmio.write32(b + off_ccr2, (@as(u32, brr) << 8) | ccr2_mddr_default);
        mmio.write32(b + off_ccr3, ccr3_async_8n1);
        mmio.write32(b + off_cfclr, cfclr_clear_all);
        mmio.write32(b + off_ffclr, ffclr_drc);
        mmio.write32(b + off_ccr0, ccr0_re | ccr0_te);
        return true;
    }

    pub fn writeByteBlocking(mmio: MmioBus, channel: u8, byte: u8, poll_limit: u32) bool {
        const b = base(channel) orelse return false;
        for (0..poll_limit) |_| {
            if ((mmio.read32(b + off_csr) & csr_tdre) != 0) {
                mmio.write32(b + off_tdr, byte);
                return true;
            }
        }
        return false;
    }
};

/// Module Stop Control Registers (`R_MSTP.MSTPCRA..E` @ `0x4020_3000`, HUM Ch 11.2.7-10).
/// Bit = 0 releases module stop (ungated/running); bit = 1 asserts module stop (clock gated).
pub const mstp = struct {
    pub const base_addr: usize = 0x4020_3000;
    pub const off_mstpcra: usize = 0x00;
    pub const off_mstpcrb: usize = 0x04;
    pub const off_mstpcrc: usize = 0x08;
    pub const off_mstpcrd: usize = 0x0C;
    pub const off_mstpcre: usize = 0x10;

    pub const mstpcra_dmac0_dtc0: u32 = @as(u32, 1) << 22;
    pub const mstpcra_dmac1_dtc1: u32 = @as(u32, 1) << 23;

    pub const mstpcrb_iic2: u32 = @as(u32, 1) << 7;
    pub const mstpcrb_iic1: u32 = @as(u32, 1) << 8;
    pub const mstpcrb_iic0: u32 = @as(u32, 1) << 9;
    pub const mstpcrb_usbfs: u32 = @as(u32, 1) << 11;
    pub const mstpcrb_usbhs: u32 = @as(u32, 1) << 12;
    pub const mstpcrb_ospi0: u32 = @as(u32, 1) << 16;
    pub const mstpcrb_sci5: u32 = @as(u32, 1) << 26;
    pub const mstpcrb_sci0: u32 = @as(u32, 1) << 31;

    pub const mstpcrc_ssie1: u32 = @as(u32, 1) << 7;
    pub const mstpcrc_sdhi1: u32 = @as(u32, 1) << 11;
    pub const mstpcrc_sdhi0: u32 = @as(u32, 1) << 12;
    pub const mstpcrc_ceu: u32 = @as(u32, 1) << 16;
    pub const mstpcrc_mipi_csi: u32 = @as(u32, 1) << 17;

    pub const mstpcrd_agt0: u32 = @as(u32, 1) << 5;
    pub const mstpcrd_adc_b: u32 = @as(u32, 1) << 21;

    pub const mstpcre_gpt13: u32 = @as(u32, 1) << 18;
    pub const mstpcre_gpt12: u32 = @as(u32, 1) << 19;
    pub const mstpcre_gpt10: u32 = @as(u32, 1) << 21;
    pub const mstpcre_gpt4_9: u32 = @as(u32, 1) << 27;

    pub fn ungate(mmio: MmioBus, reg_off: usize, mask: u32) void {
        const addr = base_addr + reg_off;
        mmio.write32(addr, mmio.read32(addr) & ~mask);
        _ = mmio.read32(addr);
        mmio.barrier();
    }

    pub fn gate(mmio: MmioBus, reg_off: usize, mask: u32) void {
        const addr = base_addr + reg_off;
        mmio.write32(addr, mmio.read32(addr) | mask);
        _ = mmio.read32(addr);
        mmio.barrier();
    }

    pub fn ungateAgt0(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrd, mstpcrd_agt0);
    }
    pub fn ungateOspi0(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrb, mstpcrb_ospi0);
    }
    pub fn ungateSsie1(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrc, mstpcrc_ssie1);
    }
    pub fn ungateDmac0(mmio: MmioBus) void {
        ungate(mmio, off_mstpcra, mstpcra_dmac0_dtc0);
    }
    pub fn ungateDmac1(mmio: MmioBus) void {
        ungate(mmio, off_mstpcra, mstpcra_dmac1_dtc1);
    }
    pub fn ungateGpt8(mmio: MmioBus) void {
        ungate(mmio, off_mstpcre, mstpcre_gpt4_9);
    }
    pub fn ungateGpt10(mmio: MmioBus) void {
        ungate(mmio, off_mstpcre, mstpcre_gpt10);
    }
    pub fn ungateGpt12(mmio: MmioBus) void {
        ungate(mmio, off_mstpcre, mstpcre_gpt12);
    }
    pub fn ungateGpt13(mmio: MmioBus) void {
        ungate(mmio, off_mstpcre, mstpcre_gpt13);
    }
    pub fn ungateMipiCsi(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrc, mstpcrc_mipi_csi);
    }
    pub fn ungateAdcB(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrd, mstpcrd_adc_b);
    }
    pub fn ungateUsbhs(mmio: MmioBus) void {
        ungate(mmio, off_mstpcrb, mstpcrb_usbhs);
    }
};

/// OSPI0 / xSPI0 (`IS25LX512M-JHLE` 64 MiB Octal NOR on `OM_0_CS1`, XIP `0x9000_0000`).
pub const ospi0 = struct {
    pub const base_addr: usize = 0x4026_8000;
    pub const off_wrapcfg: usize = 0x000;
    pub const off_comcfg: usize = 0x004;
    pub const off_liocfg0: usize = 0x050;
    pub const off_liocfg1: usize = 0x054;
    pub const off_bmctl0: usize = 0x060;
    pub const off_cmctlch0: usize = 0x068;
    pub const off_cmctlch1: usize = 0x06C;
    pub const off_cdctl0: usize = 0x070;
    pub const off_cdbuf0: usize = 0x080;
    pub const off_cdbuf1: usize = 0x084;
    pub const off_cdbuf2: usize = 0x088;
    pub const off_cdbuf3: usize = 0x08C;
    pub const off_lioctl: usize = 0x108;
    pub const off_ints: usize = 0x190;
    pub const off_intc: usize = 0x194;
    pub const off_inte: usize = 0x198;

    /// `IS25LX512M` chip select sits on CS1 (`CDCTL0.CSSEL` bit 3 = 1).
    pub const cs1_select: u32 = 1 << 3;
    pub const cdctl0_trreq: u32 = 1 << 0;
    pub const lioctl_rstcs1: u32 = 1 << 17;
    pub const ints_cmdcmp: u32 = 1 << 0;

    /// `CDTBUF0` word for JEDEC RDID (`0x9F`, 1-byte cmd, 0-byte addr, 3-byte read).
    pub const cdt_read_jedec_id: u32 = 0x9F00_0061;

    /// Pack xSPI `CDTBUF0`: `CMDSIZE[1:0] | ADDSIZE[4:2] | DATASIZE[8:5] | TRTYPE[15] | CMD[31:16]`.
    pub fn makeCdt(opcode: u8, cmd_bytes: u8, addr_bytes: u8, data_bytes: u8, is_write: bool) u32 {
        const size: u32 = cmd_bytes & 0x3;
        const cmd_word: u32 = if (size > 2) 0 else (@as(u32, opcode) << @intCast(8 * (2 - size))) & 0xFFFF;
        return size |
            (@as(u32, addr_bytes & 0x7) << 2) |
            (@as(u32, data_bytes & 0xF) << 5) |
            (@as(u32, @intFromBool(is_write)) << 15) |
            (cmd_word << 16);
    }

    pub fn configureCs1XipWindow(mmio: MmioBus, liocfg1_val: u32, bmctl0_val: u32) void {
        mmio.write32(base_addr + off_liocfg1, liocfg1_val);
        mmio.write32(base_addr + off_bmctl0, bmctl0_val);
        mmio.barrier();
    }

    pub fn issueCs1DirectCommand(mmio: MmioBus, cmd_word: u32) void {
        mmio.write32(base_addr + off_cdbuf0, cmd_word);
        mmio.write32(base_addr + off_cdbuf1, 0);
        mmio.write32(base_addr + off_cdbuf2, 0);
        mmio.write32(base_addr + off_cdbuf3, 0);
        mmio.write32(base_addr + off_cdctl0, cs1_select | cdctl0_trreq);
        mmio.barrier();
    }

    /// Issue a full CS1 direct command (`CDTBUF0`, `CDABUF0`, `CDDBUF0`) and poll `INTS.CMDCMP`.
    pub fn executeCs1DirectCommand(
        mmio: MmioBus,
        cdt: u32,
        addr: u32,
        data_out: u32,
        poll_limit: u32,
    ) bool {
        mmio.write32(base_addr + off_cdbuf0, cdt);
        mmio.write32(base_addr + off_cdbuf1, addr);
        mmio.write32(base_addr + off_cdbuf2, data_out);
        mmio.write32(base_addr + off_cdbuf3, 0);
        mmio.write32(base_addr + off_cdctl0, cs1_select | cdctl0_trreq);
        mmio.barrier();
        return waitCmdComplete(mmio, poll_limit);
    }

    /// Poll `INTS.CMDCMP` (`0x190[0]`) and clear pending `INTS` bits via `INTC` (`0x194`).
    pub fn waitCmdComplete(mmio: MmioBus, poll_limit: u32) bool {
        for (0..poll_limit) |_| {
            const st = mmio.read32(base_addr + off_ints);
            if ((st & ints_cmdcmp) != 0) {
                mmio.write32(base_addr + off_intc, st);
                return true;
            }
        }
        return false;
    }
};

/// RA8P1 I/O Ports (`PCNTR1..3`) & Pin Function Select (`PmnPFS`), plus atomic Port 9 EPD strobe.
pub const port_io = struct {
    pub const port0_base: usize = 0x4040_0000;
    pub const port_stride: usize = 0x20;
    pub const off_pcntr1: usize = 0x00;
    pub const off_pcntr2: usize = 0x04;
    pub const off_pcntr3: usize = 0x08;
    pub const pfs_base: usize = 0x4040_0800;
    pub const pwpr_addr: usize = 0x4040_0D0C;
    pub const pwprs_addr: usize = 0x4040_0D14;
    pub const pwpr_pfswe: u8 = 1 << 6;
    pub const pwpr_b0wi: u8 = 1 << 7;

    pub const sysc_prcr_addr: usize = 0x4001_E3FA;
    pub const sysc_vbtictlr_addr: usize = 0x4001_EC4C;
    pub const prcr_unlock_lpm: u16 = 0xA502;
    pub const prcr_lock_all: u16 = 0xA500;
    /// `VBTICTLR.VCH0INEN..VCH2INEN` bits `[2:0]` (`RTCIC0..2` tamper inputs on `P402..P404`).
    pub const vbtictlr_vch0_2_mask: u8 = 0x07;

    /// `PORT9.PCNTR3` address (`0x4040_0000 + 9 * 0x20 + 0x08 = 0x4040_0128`).
    pub const port9_pcntr3_addr: usize = port0_base + (9 * port_stride) + off_pcntr3;

    pub fn pcntr3Addr(bank: u4) usize {
        return port0_base + @as(usize, bank) * port_stride + off_pcntr3;
    }

    pub fn pfsAddr(p: mcu.PortId) usize {
        return pfs_base + (@as(usize, p.bank) * 16 + @as(usize, p.pin)) * 4;
    }

    /// Encode an atomic single-write `PORT9.PCNTR3` word driving `EPD_D0..D7` and `EPD_SPH`
    /// while leaving all non-EPD Port 9 pins (`P905..P909`) strictly undisturbed.
    pub fn encodePort9EpdPcntr3(data: u8, sph_high: bool) u32 {
        const bit_pins = [8]u4{
            gpio.epd.d0.port.pin,
            gpio.epd.d1.port.pin,
            gpio.epd.d2.port.pin,
            gpio.epd.d3.port.pin,
            gpio.epd.d4.port.pin,
            gpio.epd.d5.port.pin,
            gpio.epd.d6.port.pin,
            gpio.epd.d7.port.pin,
        };
        var posr: u16 = 0;
        var porr: u16 = 0;
        for (bit_pins, 0..) |pin_idx, bit_i| {
            const bit_mask: u16 = @as(u16, 1) << pin_idx;
            if (((data >> @intCast(bit_i)) & 1) != 0) {
                posr |= bit_mask;
            } else {
                porr |= bit_mask;
            }
        }
        const sph_mask: u16 = @as(u16, 1) << gpio.epd.sph.port.pin;
        if (sph_high) {
            posr |= sph_mask;
        } else {
            porr |= sph_mask;
        }
        return (@as(u32, porr) << 16) | @as(u32, posr);
    }

    /// Perform one atomic 32-bit `PORT9.PCNTR3` write for an 8-bit EPD pixel byte + `SPH`.
    pub fn strobePort9Epd(mmio: MmioBus, data: u8, sph_high: bool) void {
        mmio.write32(port9_pcntr3_addr, encodePort9EpdPcntr3(data, sph_high));
    }

    /// Unlock both `PWPR` (`0x4040_0D0C`) and `PWPRS` (`0x4040_0D14`) (`B0WI=0` -> `PFSWE=1`),
    /// write `PmnPFS`, and re-lock both (`PFSWE=0` -> `B0WI=1`) per HUM Ch 20.2.5-20.2.6.
    pub fn writePfs(mmio: MmioBus, p: mcu.PortId, pfs_val: u32) void {
        mmio.write8(pwpr_addr, 0);
        mmio.write8(pwpr_addr, pwpr_pfswe);
        mmio.write8(pwprs_addr, 0);
        mmio.write8(pwprs_addr, pwpr_pfswe);
        mmio.write32(pfsAddr(p), pfs_val);
        mmio.write8(pwpr_addr, 0);
        mmio.write8(pwpr_addr, pwpr_b0wi);
        mmio.write8(pwprs_addr, 0);
        mmio.write8(pwprs_addr, pwpr_b0wi);
    }

    /// Clear `VBTICTLR.VCH0..2INEN = 0` under `PRCR.PRC1` so VBATT tamper priority
    /// cannot hijack `SD_DAT0..2` (`P402..P404`) after a warm reset (HUM Table 20.4).
    pub fn clearVbtictlrTamper(mmio: MmioBus) void {
        mmio.write16(sysc_prcr_addr, prcr_unlock_lpm);
        const cur = mmio.read8(sysc_vbtictlr_addr);
        mmio.write8(sysc_vbtictlr_addr, cur & ~vbtictlr_vch0_2_mask);
        mmio.write16(sysc_prcr_addr, prcr_lock_all);
        mmio.barrier();
    }
};

/// GPT10 dual-channel Cool/Warm frontlight PWM (`FL_COOL_PWM` GTIOC10A, `FL_WARM_PWM` GTIOC10B)
/// and AGT0 low-power timer (HUM Ch 22 & Ch 24).
pub const timers = struct {
    pub const gpt_base_addr: usize = 0x4032_2000;
    pub const gpt_stride: usize = 0x100;
    pub const gpt_channel_count: u8 = 14;
    pub const gpt_frontlight_channel: u8 = 10;
    pub const gtclkcr_addr: usize = 0x4032_3F10;
    pub const gtclkcr_bpen: u32 = 1 << 0;

    pub const off_gtwp: usize = 0x00;
    pub const off_gtstr: usize = 0x04;
    pub const off_gtstp: usize = 0x08;
    pub const off_gtcr: usize = 0x2C;
    pub const off_gtior: usize = 0x34;
    pub const off_gtber: usize = 0x40;
    pub const off_gtcnt: usize = 0x48;
    pub const off_gtccra: usize = 0x4C;
    pub const off_gtccrb: usize = 0x50;
    pub const off_gtpr: usize = 0x64;
    pub const off_gtpbr: usize = 0x68;

    pub const gtwp_unlock: u32 = 0xA500;
    pub const gtwp_lock: u32 = 0xA501;
    pub const gtcr_cst: u32 = 1 << 0;
    /// Active-high sawtooth PWM: initial HIGH, low at compare match, HIGH at cycle end (`0x9`).
    pub const gtior_gtioa_pwm_high: u32 = 0x0000_0009;
    pub const gtior_oae: u32 = @as(u32, 1) << 8;
    pub const gtior_gtiob_pwm_high: u32 = @as(u32, 0x0009) << 16;
    pub const gtior_obe: u32 = @as(u32, 1) << 24;
    pub const gtior_ch_a_pwm: u32 = gtior_oae | gtior_gtioa_pwm_high;
    pub const gtior_ch_b_pwm: u32 = gtior_obe | gtior_gtiob_pwm_high;
    pub const gtior_dual_pwm: u32 = gtior_ch_a_pwm | gtior_ch_b_pwm;

    pub const agt_base_addr: usize = 0x4022_1000;
    pub const agt_stride: usize = 0x100;
    pub const agt_channel_count: u8 = 2;
    pub const off_agt: usize = 0x00;
    pub const off_agtcr: usize = 0x08;
    pub const off_agtmr1: usize = 0x09;
    pub const off_agtmr2: usize = 0x0A;
    pub const agtcr_tstart: u8 = 1 << 0;

    pub fn gptBase(channel: u8) ?usize {
        if (channel >= gpt_channel_count) return null;
        return gpt_base_addr + @as(usize, channel) * gpt_stride;
    }

    pub fn agtBase(channel: u8) ?usize {
        if (channel >= agt_channel_count) return null;
        return agt_base_addr + @as(usize, channel) * agt_stride;
    }

    /// Program GPT10 `GTCR`, `GTIOR` (`OAE`/`OBE` + active-high PWM), period, and
    /// Cool (`GTCCRA`) / Warm (`GTCCRB`) frontlight PWM duties with `GTWP` bracketing.
    pub fn setFrontlightPwm(mmio: MmioBus, period: u32, cool_duty: u32, warm_duty: u32) bool {
        if (period == 0 or cool_duty > period or warm_duty > period) return false;
        const b = gptBase(gpt_frontlight_channel) orelse return false;
        mmio.write32(b + off_gtwp, gtwp_unlock);
        mmio.write32(b + off_gtcr, gtcr_cst);
        mmio.write32(b + off_gtior, gtior_dual_pwm);
        mmio.write32(b + off_gtpr, period);
        mmio.write32(b + off_gtpbr, period);
        mmio.write32(b + off_gtccra, cool_duty);
        mmio.write32(b + off_gtccrb, warm_duty);
        mmio.write32(b + off_gtstr, @as(u32, 1) << gpt_frontlight_channel);
        mmio.write32(b + off_gtwp, gtwp_lock);
        return true;
    }

    /// Program a single GPT10 frontlight channel (`GTCCRA` for cool, `GTCCRB` for warm)
    /// while configuring `GTCR` and its `GTIOR` halfword without overwriting the sibling channel.
    pub fn setFrontlightChannelPwm(mmio: MmioBus, is_warm: bool, period: u32, duty: u32) bool {
        if (period == 0 or duty > period) return false;
        const b = gptBase(gpt_frontlight_channel) orelse return false;
        mmio.write32(b + off_gtwp, gtwp_unlock);
        mmio.write32(b + off_gtcr, gtcr_cst);
        const cur_gtior = mmio.read32(b + off_gtior);
        const next_gtior = if (is_warm)
            (cur_gtior & 0x0000_FFFF) | gtior_ch_b_pwm
        else
            (cur_gtior & 0xFFFF_0000) | gtior_ch_a_pwm;
        mmio.write32(b + off_gtior, next_gtior);
        mmio.write32(b + off_gtpr, period);
        mmio.write32(b + off_gtpbr, period);
        mmio.write32(b + (if (is_warm) off_gtccrb else off_gtccra), duty);
        mmio.write32(b + off_gtstr, @as(u32, 1) << gpt_frontlight_channel);
        mmio.write32(b + off_gtwp, gtwp_lock);
        return true;
    }

    /// Configure and start an AGT low-power periodic timer (`reload` counts).
    pub fn startAgtPeriodic(mmio: MmioBus, channel: u8, reload: u16, mr1: u8, mr2: u8) bool {
        const b = agtBase(channel) orelse return false;
        mmio.write8(b + off_agtcr, 0);
        mmio.write8(b + off_agtmr1, mr1);
        mmio.write8(b + off_agtmr2, mr2);
        mmio.write16(b + off_agt, reload);
        mmio.write8(b + off_agtcr, agtcr_tstart);
        return true;
    }
};

/// Armv8-M PMSAv8 MPU register loader (`0xE000_ED90`) shared by Cortex-M85 & Cortex-M33.
pub const pmsav8_mpu = struct {
    pub const base_addr: usize = 0xE000_ED90;
    pub const shcsr_addr: usize = 0xE000_ED24;
    pub const shcsr_memfaultena: u32 = 1 << 16;

    pub const off_type: usize = 0x00;
    pub const off_ctrl: usize = 0x04;
    pub const off_rnr: usize = 0x08;
    pub const off_rbar: usize = 0x0C;
    pub const off_rlar: usize = 0x10;
    pub const off_mair0: usize = 0x30;
    pub const off_mair1: usize = 0x34;

    pub const ctrl_enable: u32 = 1 << 0;
    pub const ctrl_hfnmiena: u32 = 1 << 1;
    pub const ctrl_privdefena: u32 = 1 << 2;

    /// Boot MAIR0 matching `ra8_mpu` (`Attr0 = 0xFF` WBWA, `Attr1 = 0x44` Non-Cacheable, `Attr2 = 0x04` Device-nGnRE).
    pub const default_mair0: u32 = 0x0004_44FF;
    pub const default_mair1: u32 = 0x0000_0000;

    /// Disable MPU, validate non-overlapping `Pmsav8Region` descriptors, clear unused slots,
    /// load MAIR0/1 + descriptors, and enable MemManage fault + MPU.
    pub fn loadRegions(mmio: MmioBus, regions: []const ipc_layout.Pmsav8Region, mair0: u32, mair1: u32) bool {
        const mpu_type = mmio.read32(base_addr + off_type);
        const dregion_raw: u32 = (mpu_type >> 8) & 0xFF;
        const slot_count: u8 = if (dregion_raw == 0) 8 else @intCast(@min(dregion_raw, 16));

        var used_mask: u16 = 0;
        for (regions, 0..) |r, i| {
            if (!r.isValid()) return false;
            if (r.region_index >= slot_count) return false;
            const slot_bit: u16 = @as(u16, 1) << @intCast(r.region_index);
            if ((used_mask & slot_bit) != 0) return false;
            used_mask |= slot_bit;
            for (regions[i + 1 ..]) |other| {
                if (ipc_layout.regionsOverlap(r, other)) return false;
            }
        }
        mmio.barrier();
        mmio.write32(base_addr + off_ctrl, 0);
        mmio.write32(base_addr + off_mair0, mair0);
        mmio.write32(base_addr + off_mair1, mair1);
        for (0..slot_count) |slot_idx| {
            const slot: u8 = @intCast(slot_idx);
            const slot_bit: u16 = @as(u16, 1) << @intCast(slot);
            if ((used_mask & slot_bit) == 0) {
                mmio.write32(base_addr + off_rnr, slot);
                mmio.write32(base_addr + off_rbar, 0);
                mmio.write32(base_addr + off_rlar, 0);
            }
        }
        for (regions) |r| {
            mmio.write32(base_addr + off_rnr, r.region_index);
            mmio.write32(base_addr + off_rbar, r.rbar());
            mmio.write32(base_addr + off_rlar, r.rlar());
        }
        const shcsr_val = mmio.read32(shcsr_addr);
        mmio.write32(shcsr_addr, shcsr_val | shcsr_memfaultena);
        mmio.write32(base_addr + off_ctrl, ctrl_enable | ctrl_privdefena);
        mmio.barrier();
        return true;
    }
};

const MockOp = struct {
    addr: usize,
    val: u32,
    width: u8,
};

const MockMmio = struct {
    ops: [64]MockOp = undefined,
    op_count: usize = 0,
    barrier_count: usize = 0,
    read32_val: u32 = 0,

    fn bus(self: *MockMmio) MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn push(self: *MockMmio, addr: usize, val: u32, width: u8) void {
        if (self.op_count < self.ops.len) {
            self.ops[self.op_count] = .{ .addr = addr, .val = val, .width = width };
            self.op_count += 1;
        }
    }

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 1);
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 2);
    }
    fn r32(ptr: *anyopaque, _: usize) u32 {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        return self.read32_val;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 4);
    }
    fn onBarrier(ptr: *anyopaque) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.barrier_count += 1;
    }
};

test "Port 9 atomic PCNTR3 encoder maps EPD_D0..D7 + SPH and never disturbs P905..P909" {
    const reserved_p9_mask: u16 =
        (@as(u16, 1) << 5) | (@as(u16, 1) << 6) | (@as(u16, 1) << 7) |
        (@as(u16, 1) << 8) | (@as(u16, 1) << 9);

    const w_all_high = port_io.encodePort9EpdPcntr3(0xFF, true);
    const posr_high: u16 = @truncate(w_all_high);
    const porr_high: u16 = @truncate(w_all_high >> 16);
    try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr_high);
    try std.testing.expectEqual(@as(u16, 0), porr_high);
    try std.testing.expectEqual(@as(u16, 0), posr_high & reserved_p9_mask);

    const w_pattern = port_io.encodePort9EpdPcntr3(0xA5, false);
    const posr_pat: u16 = @truncate(w_pattern);
    const porr_pat: u16 = @truncate(w_pattern >> 16);
    try std.testing.expectEqual(@as(u16, 0), posr_pat & porr_pat);
    try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr_pat | porr_pat);
    try std.testing.expectEqual(@as(u16, 0), (posr_pat | porr_pat) & reserved_p9_mask);

    var mock: MockMmio = .{};
    port_io.strobePort9Epd(mock.bus(), 0x5A, true);
    try std.testing.expectEqual(@as(usize, 1), mock.op_count);
    try std.testing.expectEqual(@as(usize, 0x4040_0128), mock.ops[0].addr);
}

test "RIIC, SCI5, OSPI0, GPT10 frontlight, AGT0, and PMSAv8 MPU register glue emit exact RA8P1 sequences" {
    const sens_ch = riic.channelForBus(.i2c_sens) orelse return error.TestUnexpectedResult;
    const cam_ch = riic.channelForBus(.iic1_cam) orelse return error.TestUnexpectedResult;
    const pwr_ch = riic.channelForBus(.i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?usize, 0x4025_E000), riic.base(sens_ch));
    try std.testing.expectEqual(@as(?usize, 0x4025_E100), riic.base(cam_ch));
    try std.testing.expectEqual(@as(?usize, 0x4025_E200), riic.base(pwr_ch));
    try std.testing.expectEqual(@as(?u8, null), riic.channelForBus(.i2c_pd_local));
    try std.testing.expectEqual(@as(?usize, 0x4035_8500), sci.base(sci.bt_channel));
    try std.testing.expectEqual(@as(?usize, 0x4032_2A00), timers.gptBase(timers.gpt_frontlight_channel));
    try std.testing.expectEqual(@as(u8, 2), timers.agt_channel_count);
    try std.testing.expectEqual(@as(?usize, 0x4022_1000), timers.agtBase(0));
    try std.testing.expectEqual(@as(?usize, 0x4022_1100), timers.agtBase(1));
    try std.testing.expectEqual(@as(?usize, null), timers.agtBase(2));

    var mock: MockMmio = .{ .read32_val = sci.csr_tdre };
    try std.testing.expect(riic.configureController(mock.bus(), 2, 1, 0x10, 0x0F, false));
    try std.testing.expect(sci.configureAsyncUart(mock.bus(), sci.bt_channel, 25, true));
    try std.testing.expect(sci.writeByteBlocking(mock.bus(), sci.bt_channel, 'A', 4));
    ospi0.configureCs1XipWindow(mock.bus(), 0x0001_0000, 0x0000_00FF);
    ospi0.issueCs1DirectCommand(mock.bus(), 0x9F00_0000);
    try std.testing.expect(timers.setFrontlightPwm(mock.bus(), 1000, 300, 700));
    try std.testing.expect(!timers.setFrontlightPwm(mock.bus(), 1000, 1001, 0));
    try std.testing.expect(timers.startAgtPeriodic(mock.bus(), 0, 32_767, 0x40, 0x00));
    try std.testing.expect(timers.startAgtPeriodic(mock.bus(), 1, 32_767, 0x40, 0x00));
    try std.testing.expect(!timers.startAgtPeriodic(mock.bus(), 2, 32_767, 0x40, 0x00));

    // PMSAv8 MPU loader programming non-overlapping 3-way CPU0 IPC split and clearing unused slots.
    var mpu_mock: MockMmio = .{};
    try std.testing.expect(pmsav8_mpu.loadRegions(
        mpu_mock.bus(),
        &ipc_layout.cpu0_ipc_mpu_regions,
        pmsav8_mpu.default_mair0,
        pmsav8_mpu.default_mair1,
    ));
    try std.testing.expectEqual(@as(usize, 2), mpu_mock.barrier_count);
    try std.testing.expectEqual(@as(usize, pmsav8_mpu.base_addr + pmsav8_mpu.off_ctrl), mpu_mock.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 0), mpu_mock.ops[0].val);
    try std.testing.expectEqual(@as(usize, pmsav8_mpu.base_addr + pmsav8_mpu.off_ctrl), mpu_mock.ops[mpu_mock.op_count - 1].addr);
    try std.testing.expectEqual(pmsav8_mpu.ctrl_enable | pmsav8_mpu.ctrl_privdefena, mpu_mock.ops[mpu_mock.op_count - 1].val);
    var cleared_rlar: usize = 0;
    var enabled_rlar: usize = 0;
    for (mpu_mock.ops[0..mpu_mock.op_count]) |op| {
        if (op.addr == pmsav8_mpu.base_addr + pmsav8_mpu.off_rlar) {
            if (op.val == 0) cleared_rlar += 1 else enabled_rlar += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), cleared_rlar);
    try std.testing.expectEqual(@as(usize, 3), enabled_rlar);

    // Reject overlapping enabled PMSAv8 descriptors without touching MPU registers.
    var overlap_mock: MockMmio = .{};
    const overlapping = [_]ipc_layout.Pmsav8Region{
        ipc_layout.cpu1_ipc_mpu_region,
        ipc_layout.cpu0_snapshot_ro_mpu_region,
    };
    try std.testing.expect(!pmsav8_mpu.loadRegions(overlap_mock.bus(), &overlapping, pmsav8_mpu.default_mair0, 0));
    try std.testing.expectEqual(@as(usize, 0), overlap_mock.op_count);

    // Reject duplicate region_index without touching MPU registers.
    var dup_mock: MockMmio = .{};
    var dup_second = ipc_layout.cpu0_snapshot_ro_mpu_region;
    dup_second.region_index = ipc_layout.cpu0_ipc_mailbox_mpu_region.region_index;
    const dup_regions = [_]ipc_layout.Pmsav8Region{
        ipc_layout.cpu0_ipc_mailbox_mpu_region,
        dup_second,
    };
    try std.testing.expect(!pmsav8_mpu.loadRegions(dup_mock.bus(), &dup_regions, pmsav8_mpu.default_mair0, 0));
    try std.testing.expectEqual(@as(usize, 0), dup_mock.op_count);

    // Reject unaligned PMSAv8 region cleanly without touching MPU registers.
    var bad_mock: MockMmio = .{};
    const bad = [_]ipc_layout.Pmsav8Region{.{
        .region_index = 4,
        .base = ipc_layout.region_base + 8,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    }};
    try std.testing.expect(!pmsav8_mpu.loadRegions(bad_mock.bus(), &bad, pmsav8_mpu.default_mair0, 0));
    try std.testing.expectEqual(@as(usize, 0), bad_mock.op_count);
}

test "HardwareMmio rejects null and misaligned 16/32-bit addresses without trapping" {
    const mmio = HardwareMmio.bus();
    try std.testing.expectEqual(@as(u8, 0), mmio.read8(0));
    mmio.write8(0, 0x5A);
    try std.testing.expectEqual(@as(u16, 0), mmio.read16(0));
    try std.testing.expectEqual(@as(u16, 0), mmio.read16(0x4000_0001));
    mmio.write16(0, 0x1234);
    mmio.write16(0x4000_0003, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0001));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0002));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0003));
    mmio.write32(0, 0xDEAD_BEEF);
    mmio.write32(0x4000_0002, 0xDEAD_BEEF);
}

test "silicon fixes: PWPR+PWPRS writePfs, VBTICTLR tamper clear, GPT10 GTIOR/GTCR, SCI_B, and MSTPCR ungate" {
    // 1. writePfs unlocks and re-locks both PWPR (0x4040_0D0C) and PWPRS (0x4040_0D14).
    var pfs_mock: MockMmio = .{};
    port_io.writePfs(pfs_mock.bus(), gpio.epd.d0.port, 0x0001_0004);
    try std.testing.expectEqual(@as(usize, 9), pfs_mock.op_count);
    try std.testing.expectEqual(port_io.pwpr_addr, pfs_mock.ops[0].addr);
    try std.testing.expectEqual(port_io.pwprs_addr, pfs_mock.ops[2].addr);
    try std.testing.expectEqual(@as(u32, port_io.pwpr_pfswe), pfs_mock.ops[3].val);
    try std.testing.expectEqual(port_io.pfsAddr(gpio.epd.d0.port), pfs_mock.ops[4].addr);
    try std.testing.expectEqual(port_io.pwpr_addr, pfs_mock.ops[6].addr);
    try std.testing.expectEqual(@as(u32, port_io.pwpr_b0wi), pfs_mock.ops[6].val);
    try std.testing.expectEqual(port_io.pwprs_addr, pfs_mock.ops[8].addr);
    try std.testing.expectEqual(@as(u32, port_io.pwpr_b0wi), pfs_mock.ops[8].val);

    // 2. clearVbtictlrTamper unlocks PRCR.PRC1, clears VCH0..2INEN (bits 0..2), and re-locks PRCR.
    var tamper_mock: MockMmio = .{};
    port_io.clearVbtictlrTamper(tamper_mock.bus());
    try std.testing.expectEqual(@as(usize, 3), tamper_mock.op_count);
    try std.testing.expectEqual(port_io.sysc_prcr_addr, tamper_mock.ops[0].addr);
    try std.testing.expectEqual(@as(u32, port_io.prcr_unlock_lpm), tamper_mock.ops[0].val);
    try std.testing.expectEqual(port_io.sysc_vbtictlr_addr, tamper_mock.ops[1].addr);
    try std.testing.expectEqual(@as(u32, 0), tamper_mock.ops[1].val & port_io.vbtictlr_vch0_2_mask);
    try std.testing.expectEqual(port_io.sysc_prcr_addr, tamper_mock.ops[2].addr);
    try std.testing.expectEqual(@as(u32, port_io.prcr_lock_all), tamper_mock.ops[2].val);

    // 3. SCI_B async UART programs CCR1=0x30|CTSE, CCR2=BRR<<8|0xFF<<24 (bit 2 clear), CCR3=0x1280, CFCLR, FFCLR.
    var sci_mock: MockMmio = .{};
    try std.testing.expect(sci.configureAsyncUart(sci_mock.bus(), sci.esp32_channel, 0x19, false));
    const sci0 = sci.base(sci.esp32_channel).?;
    try std.testing.expectEqual(@as(usize, 7), sci_mock.op_count);
    try std.testing.expectEqual(sci0 + sci.off_ccr1, sci_mock.ops[1].addr);
    try std.testing.expectEqual(@as(u32, 0x30), sci_mock.ops[1].val);
    try std.testing.expectEqual(sci0 + sci.off_ccr2, sci_mock.ops[2].addr);
    try std.testing.expectEqual(@as(u32, 0xFF00_1900), sci_mock.ops[2].val);
    try std.testing.expectEqual(sci0 + sci.off_ccr3, sci_mock.ops[3].addr);
    try std.testing.expectEqual(@as(u32, 0x0000_1280), sci_mock.ops[3].val);
    try std.testing.expectEqual(sci0 + sci.off_cfclr, sci_mock.ops[4].addr);
    try std.testing.expectEqual(@as(u32, 0x9D07_0010), sci_mock.ops[4].val);
    try std.testing.expectEqual(sci0 + sci.off_ffclr, sci_mock.ops[5].addr);
    try std.testing.expectEqual(@as(u32, 0x1), sci_mock.ops[5].val);

    // 4. GPT10 setFrontlightPwm & setFrontlightChannelPwm program GTCR + GTIOR (OAE/OBE + 0x9 PWM).
    var gpt_mock: MockMmio = .{};
    try std.testing.expect(timers.setFrontlightPwm(gpt_mock.bus(), 5000, 1000, 2000));
    const gpt10 = timers.gptBase(10).?;
    try std.testing.expectEqual(gpt10 + timers.off_gtcr, gpt_mock.ops[1].addr);
    try std.testing.expectEqual(timers.gtcr_cst, gpt_mock.ops[1].val);
    try std.testing.expectEqual(gpt10 + timers.off_gtior, gpt_mock.ops[2].addr);
    try std.testing.expectEqual(timers.gtior_dual_pwm, gpt_mock.ops[2].val);

    // 5. MSTPCR ungate helpers clear exact RA8P1 module-stop bits.
    var mstp_mock: MockMmio = .{ .read32_val = 0xFFFF_FFFF };
    mstp.ungateAgt0(mstp_mock.bus());
    mstp.ungateOspi0(mstp_mock.bus());
    mstp.ungateSsie1(mstp_mock.bus());
    mstp.ungateDmac0(mstp_mock.bus());
    mstp.ungateDmac1(mstp_mock.bus());
    mstp.ungateGpt8(mstp_mock.bus());
    mstp.ungateGpt12(mstp_mock.bus());
    mstp.ungateGpt13(mstp_mock.bus());
    mstp.ungateMipiCsi(mstp_mock.bus());
    mstp.ungateAdcB(mstp_mock.bus());
    mstp.ungateUsbhs(mstp_mock.bus());
    try std.testing.expectEqual(@as(usize, 11), mstp_mock.op_count);
    try std.testing.expectEqual(mstp.base_addr + mstp.off_mstpcrd, mstp_mock.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[0].val & mstp.mstpcrd_agt0);
    try std.testing.expectEqual(mstp.base_addr + mstp.off_mstpcrb, mstp_mock.ops[1].addr);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[1].val & mstp.mstpcrb_ospi0);
    try std.testing.expectEqual(mstp.base_addr + mstp.off_mstpcrc, mstp_mock.ops[2].addr);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[2].val & mstp.mstpcrc_ssie1);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[3].val & mstp.mstpcra_dmac0_dtc0);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[4].val & mstp.mstpcra_dmac1_dtc1);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[5].val & mstp.mstpcre_gpt4_9);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[6].val & mstp.mstpcre_gpt12);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[7].val & mstp.mstpcre_gpt13);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[8].val & mstp.mstpcrc_mipi_csi);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[9].val & mstp.mstpcrd_adc_b);
    try std.testing.expectEqual(@as(u32, 0), mstp_mock.ops[10].val & mstp.mstpcrb_usbhs);
}
