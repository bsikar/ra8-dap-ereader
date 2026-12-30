//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! External memory controller bringup over `hal_mmio.MmioBus`:
//! 1. `ISSI IS42S16320F-6BLI` (U100, 64 MiB, 16-bit bus `DQ0..15`, `SDCS` `P813/B1`,
//!    `0x6800_0000`) SDRAMC init + 32-bit walking-ones data/address integrity check.
//! 2. `ISSI IS25LX512M-JHLE` (U101, 64 MiB Octal SPI NOR on `OM_0_CS1` `P104/M6`,
//!    `0x9000_0000`) OSPI0/xSPI0 JEDEC ID probe (`0x9D 0x5A 0x1A`) + CS1 XIP enable.
//!
//! Register addresses match Renesas RA8P1 HUM & `ra8_hal` (`sdramc.zig`, `xspi_xip.zig`).

const std = @import("std");
const clock_tree_hw = @import("clock_tree_hw.zig");
const hal_mmio = @import("hal_mmio.zig");
const memory_map = @import("memory_map.zig");

/// RA8P1 SDRAMC register map (`0x4000_3C00`, HUM Ch 16).
pub const sdramc = struct {
    pub const base: usize = 0x4000_3C00;
    pub const sdckocr_addr: usize = 0x4001_E053;
    pub const prcr_addr: usize = 0x4001_E3FA;

    pub const off_sdccr: usize = 0x00;
    pub const off_sdcmod: usize = 0x01;
    pub const off_sdamod: usize = 0x02;
    pub const off_sdself: usize = 0x10;
    pub const off_sdrfcr: usize = 0x14;
    pub const off_sdrfen: usize = 0x16;
    pub const off_sdicr: usize = 0x20;
    pub const off_sdir: usize = 0x24;
    pub const off_sdadr: usize = 0x40;
    pub const off_sdtr: usize = 0x44;
    pub const off_sdmod: usize = 0x48;
    pub const off_sdsr: usize = 0x50;

    /// 16-bit data bus (`BSIZE[5:4] = 0b00`) for `IS42S16320F-6BLI` (vs `0x10` for 32-bit).
    pub const sdccr_cfg_16bit: u8 = 0x00;
    pub const sdccr_enable_16bit: u8 = 0x01;
    pub const sdamod_be: u8 = 0x01;
    /// 10-bit column address (`MXC = 0b10`) for `IS42S16320F` (13 rows x 10 cols x 4 banks x 16b = 64 MiB).
    pub const sdadr_mxc_10col: u8 = 0x02;
    pub const sdir_init: u16 = 0x0088;
    pub const sdmod_lmr_cl3: u16 = 0x0230;
    /// Default `REFW=0xB` (12 cycles) and `RFC=779` (`0x30B` -> 780 SDCLK cycles),
    /// satisfying `tREFI <= 7.8125 us` across `100..120 MHz` SDCLK (`7.80 us @ 100 MHz`, `6.50 us @ 120 MHz`).
    pub const sdrfcr_refw_default: u4 = 0xB;
    pub const sdrfcr_init: u16 = 0xB30B;
    pub const sdtr_init: u32 = 0x0005_3703;
    pub const kick: u8 = 0x01;
    pub const sdsr_busy_mask: u8 = 0x19; // MRSST | INIST | SRFST
    pub const prcr_unlock_cgc: u16 = 0xA501;
    pub const prcr_lock_all: u16 = 0xA500;

    /// Compute `SDRFCR` (`REFW[15:12] | RFC[11:0]`) guaranteeing `tREFI <= 7.8125 us`
    /// (`<= 7800 ns` nominal margin) for any valid `sdclk_hz` in `(0, 120 MHz]`.
    pub fn computeSdrfcr(sdclk_hz: u32, refw: u4) MemInitError!u16 {
        if (sdclk_hz == 0 or sdclk_hz > 120_000_000) return error.InvalidSdramTiming;
        const cycles_u64: u64 = (@as(u64, sdclk_hz) * 7_800) / 1_000_000_000;
        if (cycles_u64 < 2 or cycles_u64 > 4096) return error.InvalidSdramTiming;
        const rfc: u16 = @intCast(cycles_u64 - 1);
        return (@as(u16, refw) << 12) | (rfc & 0x0FFF);
    }
};

/// `IS25LX512M-JHLE` Octal SPI NOR JEDEC ID & OSPI0 CS1 XIP constants.
pub const nor_xip = struct {
    pub const jedec_manufacturer_issi: u8 = 0x9D;
    pub const jedec_mem_type_octal_3v: u8 = 0x5A;
    pub const jedec_capacity_512mbit: u8 = 0x1A;
    pub const cmd_write_enable: u8 = 0x06;
    pub const cmd_write_vcr: u8 = 0x81;
    pub const cmd_read_jedec_id: u8 = 0x9F;
    pub const cmd_octal_dtr_read_4b: u8 = 0xEE;
    pub const cmd_fast_read_4b: u8 = 0x0C;

    /// `IS25LX512M` Volatile Configuration Register address `0x00` = I/O Mode (`0xE7` Octal DTR+DQS, `0xFF` Extended SPI).
    pub const vcr_addr_io_mode: u32 = 0x0000_0000;
    pub const vcr_io_mode_octal_dtr_dqs: u8 = 0xE7;
    pub const vcr_io_mode_extended_spi: u8 = 0xFF;

    /// OSPI0 CS1 memory-mapped command config registers: `CMCFGCS[5]` (`0x24`) & `CMCFGCS[7]` (`0x2C`).
    pub const off_cmcfg_read_cmd: usize = 0x24;
    pub const off_cmcfg_addr: usize = 0x2C;
    pub const bmctl0_read_only: u32 = 0x55;
    pub const bmctl0_read_write: u32 = 0xFF;
    pub const cmctl_xipen: u32 = 1 << 16;
    pub const liocfg_ddren: u32 = 1 << 11;
    pub const default_cmd_poll_limit: u32 = 50_000;
};

pub const MemInitError = error{
    VccBelowSdramMin,
    SdramInitTimeout,
    SdramWalkingOnesFailed,
    SdramAddressAliasFailed,
    InvalidSdramTestWindow,
    InvalidOspiAddrBytes,
    OspiCmdTimeout,
    UnexpectedJedecId,
    InvalidSdramTiming,
    InvalidOspiTiming,
};

/// `IS42S16320F-6BLI` (64 MiB, 8192 rows / 64 ms) SDRAMC timing envelope.
pub const SdramTimingSpec = struct {
    sdclk_hz: u32,
    cas_latency: u8 = 3,
    trcd_cycles: u8 = 3,
    trp_cycles: u8 = 3,
    tras_cycles: u8 = 6,
    trc_cycles: u8 = 9,
    refresh_interval_ns: u32 = 7_800,

    pub fn validate(self: SdramTimingSpec) MemInitError!void {
        // IS42S16320F-6BLI max 166 MHz, RA8P1 SDRAMC SDCLK <= 120 MHz, tREFI <= 7812 ns.
        if (self.sdclk_hz == 0 or self.sdclk_hz > 120_000_000) return error.InvalidSdramTiming;
        if (self.cas_latency != 2 and self.cas_latency != 3) return error.InvalidSdramTiming;
        if (self.trcd_cycles < 2 or self.trcd_cycles > 4) return error.InvalidSdramTiming;
        if (self.trp_cycles < 2 or self.trp_cycles > 4) return error.InvalidSdramTiming;
        if (self.tras_cycles < 4 or self.tras_cycles > 10) return error.InvalidSdramTiming;
        if (self.trc_cycles < self.tras_cycles + self.trp_cycles) return error.InvalidSdramTiming;
        if (self.refresh_interval_ns == 0 or self.refresh_interval_ns > 7_812) return error.InvalidSdramTiming;
    }
};

/// `IS25LX512M-JHLE` Octal SPI NOR (OSPI0 CS1) timing envelope.
pub const OspiTimingSpec = struct {
    sclk_hz: u32,
    dtr_mode: bool = false,
    addr_bytes: u8 = 4,
    dummy_cycles: u8 = 8,

    pub fn validate(self: OspiTimingSpec) MemInitError!void {
        const max_hz: u32 = if (self.dtr_mode) 100_000_000 else 133_000_000;
        if (self.sclk_hz == 0 or self.sclk_hz > max_hz) return error.InvalidOspiTiming;
        if (self.addr_bytes != 3 and self.addr_bytes != 4) return error.InvalidOspiAddrBytes;
        const min_dummy: u8 = if (self.dtr_mode) 16 else 8;
        if (self.dummy_cycles < min_dummy or self.dummy_cycles > 31) return error.InvalidOspiTiming;
    }
};

pub const SdramConfig = struct {
    vcc_mv: u16 = 3300,
    sdclk_hz: u32 = 120_000_000,
    /// Silicon-safe poll budget at 960 MHz CPUCLK0 (>= 200 us SDRAM auto-init window).
    poll_limit: u32 = 1_000_000,
    /// Optional monotonic millisecond delay callback for real-silicon timed waits.
    delay_ctx: ?*anyopaque = null,
    delay_ms_fn: ?*const fn (ptr: *anyopaque, ms: u32) void = null,
    /// Maximum millisecond wait budget when `delay_ms_fn` is attached.
    timeout_ms: u32 = 5,
};

fn waitSdramIdle(mmio: hal_mmio.MmioBus, cfg: SdramConfig) bool {
    for (0..cfg.poll_limit) |_| {
        if ((mmio.read8(sdramc.base + sdramc.off_sdsr) & sdramc.sdsr_busy_mask) == 0) return true;
    }
    if (cfg.delay_ms_fn) |df| {
        const ctx = cfg.delay_ctx orelse return false;
        for (0..cfg.timeout_ms) |_| {
            df(ctx, 1);
            if ((mmio.read8(sdramc.base + sdramc.off_sdsr) & sdramc.sdsr_busy_mask) == 0) return true;
        }
    }
    return false;
}

/// Initialize the 64 MiB 16-bit `IS42S16320F-6BLI` SDRAM (`0x6800_0000`).
/// Enforces RA8P1 Table 2.2/2.4 `VCC/VCC2 >= 3000 mV` rule before enabling `SDCLK`,
/// and computes `SDRFCR` to satisfy `tREFI <= 7.8125 us` for `cfg.sdclk_hz`.
pub fn initSdram16Bit(mmio: hal_mmio.MmioBus, cfg: SdramConfig) MemInitError!void {
    if (cfg.vcc_mv < memory_map.sdram.min_vcc_mv) return error.VccBelowSdramMin;
    const sdrfcr_val = try sdramc.computeSdrfcr(cfg.sdclk_hz, sdramc.sdrfcr_refw_default);

    // 1. Enable SDCLK output under PRCR protection.
    mmio.write16(sdramc.prcr_addr, sdramc.prcr_unlock_cgc);
    mmio.write8(sdramc.sdckocr_addr, sdramc.kick);
    mmio.write16(sdramc.prcr_addr, sdramc.prcr_lock_all);

    // 2. Program 16-bit bus width, 10-bit column geometry, timing, and auto-init sequence.
    mmio.write8(sdramc.base + sdramc.off_sdccr, sdramc.sdccr_cfg_16bit);
    mmio.write8(sdramc.base + sdramc.off_sdadr, sdramc.sdadr_mxc_10col);
    mmio.write32(sdramc.base + sdramc.off_sdtr, sdramc.sdtr_init);
    mmio.write16(sdramc.base + sdramc.off_sdir, sdramc.sdir_init);
    mmio.write8(sdramc.base + sdramc.off_sdicr, sdramc.kick);
    if (!waitSdramIdle(mmio, cfg)) return error.SdramInitTimeout;

    // 3. Issue Mode Register Set (CAS latency 3), enable auto-refresh + burst access.
    mmio.write16(sdramc.base + sdramc.off_sdmod, sdramc.sdmod_lmr_cl3);
    if (!waitSdramIdle(mmio, cfg)) return error.SdramInitTimeout;

    mmio.write16(sdramc.base + sdramc.off_sdrfcr, sdrfcr_val);
    mmio.write8(sdramc.base + sdramc.off_sdrfen, sdramc.kick);
    mmio.write8(sdramc.base + sdramc.off_sdamod, sdramc.sdamod_be);
    mmio.write8(sdramc.base + sdramc.off_sdccr, sdramc.sdccr_enable_16bit);
    mmio.barrier();
}

/// Non-destructive walking-ones data test + power-of-two address-line alias test
/// across a caller-selected base inside the 64 MiB SDRAM window.
pub fn runSdramWalkingOnes(mmio: hal_mmio.MmioBus, test_base: usize, span_bytes: usize) MemInitError!void {
    const sdram_end = memory_map.sdram.base + memory_map.sdram.size_bytes;
    const effective_span = @max(span_bytes, 4);
    const end_addr = std.math.add(usize, test_base, effective_span) catch return error.InvalidSdramTestWindow;
    if (test_base < memory_map.sdram.base or (test_base & 3) != 0 or end_addr > sdram_end) {
        return error.InvalidSdramTestWindow;
    }
    // 1. Walking-ones across all 32 data bits (exercises both 16-bit beats on DQ0..15).
    for (0..32) |bit| {
        const pattern: u32 = @as(u32, 1) << @intCast(bit);
        mmio.write32(test_base, pattern);
        if (mmio.read32(test_base) != pattern) return error.SdramWalkingOnesFailed;

        const inv_pattern: u32 = ~pattern;
        mmio.write32(test_base, inv_pattern);
        if (mmio.read32(test_base) != inv_pattern) return error.SdramWalkingOnesFailed;
    }

    // 2. Power-of-two address line alias test (catches shorted/open A0..A12/BA0..1).
    const sentinel: u32 = 0xA55A_5AA5;
    mmio.write32(test_base, sentinel);
    if (span_bytes < 8) return;
    var offset: usize = 4;
    while (offset <= span_bytes - 4) {
        const tag: u32 = 0x5A00_0000 | @as(u32, @truncate(offset));
        mmio.write32(test_base + offset, tag);
        if (mmio.read32(test_base) != sentinel) return error.SdramAddressAliasFailed;
        if (mmio.read32(test_base + offset) != tag) return error.SdramAddressAliasFailed;
        if (offset > (std.math.maxInt(usize) >> 1)) break;
        offset <<= 1;
    }
}

/// Read `IS25LX512M-JHLE` 3-byte JEDEC ID (`0x9F`) via OSPI0 CS1 (`CDTBUF0=0x9F00_0061`,
/// poll `INTS.CMDCMP 0x190[0]`, read `CDBUF[2] 0x088`).
pub fn readOspi0Cs1JedecId(mmio: hal_mmio.MmioBus, poll_limit: u32) MemInitError!u32 {
    if (!hal_mmio.ospi0.executeCs1DirectCommand(
        mmio,
        hal_mmio.ospi0.cdt_read_jedec_id,
        0,
        0,
        poll_limit,
    )) {
        return error.OspiCmdTimeout;
    }
    return mmio.read32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf2);
}

/// Write `IS25LX512M` Volatile Configuration Register (`WREN 0x06` -> `WRVCR 0x81`,
/// address `0x00` I/O Mode) BEFORE toggling `LIOCFG1.DDREN`.
pub fn writeIs25lx512mVcrIoMode(
    mmio: hal_mmio.MmioBus,
    addr_bytes: u8,
    vcr_val: u8,
    poll_limit: u32,
) MemInitError!void {
    if (addr_bytes != 3 and addr_bytes != 4) return error.InvalidOspiAddrBytes;
    const wren_cdt = hal_mmio.ospi0.makeCdt(nor_xip.cmd_write_enable, 1, 0, 0, false);
    if (!hal_mmio.ospi0.executeCs1DirectCommand(mmio, wren_cdt, 0, 0, poll_limit)) {
        return error.OspiCmdTimeout;
    }
    const wrvcr_cdt = hal_mmio.ospi0.makeCdt(nor_xip.cmd_write_vcr, 1, addr_bytes, 1, true);
    if (!hal_mmio.ospi0.executeCs1DirectCommand(mmio, wrvcr_cdt, nor_xip.vcr_addr_io_mode, vcr_val, poll_limit)) {
        return error.OspiCmdTimeout;
    }
}

/// Ungate `OSPI0`, probe `IS25LX512M-JHLE` JEDEC ID via CS1 (`CDTBUF0=0x9F00_0061`,
/// `INTS.CMDCMP`, `CDBUF[2]`), write Flash VCR before enabling `LIOCFG1.DDREN`,
/// and configure CS1 XIP (`CMCFGCS[5]=0x24`, `CMCFGCS[7]=0x2C`, `0x9000_0000`).
pub fn initOspi0Cs1NorXip(
    mmio: hal_mmio.MmioBus,
    read_cmd: u8,
    addr_bytes: u8,
    enable_dtr: bool,
) MemInitError!void {
    if (addr_bytes != 3 and addr_bytes != 4) return error.InvalidOspiAddrBytes;

    // 0. Ensure OCTACKCR has completed a SREQ -> SRDY -> SREQ-clear handshake
    //    BEFORE releasing MSTPCRB[16] (RA8P1 HUM Ch 11.2.7 MSTPCRB Note 3).
    clock_tree_hw.ensureOctaClkHandshake(mmio);
    hal_mmio.mstp.ungateOspi0(mmio);

    // 1. Issue JEDEC ID (0x9F) direct command on CS1, poll INTS.CMDCMP, and read CDBUF[2].
    const id_word = try readOspi0Cs1JedecId(mmio, nor_xip.default_cmd_poll_limit);
    const mfr: u8 = @truncate(id_word);
    const mem_type: u8 = @truncate(id_word >> 8);
    const cap: u8 = @truncate(id_word >> 16);
    if (mfr != nor_xip.jedec_manufacturer_issi or
        mem_type != nor_xip.jedec_mem_type_octal_3v or
        cap != nor_xip.jedec_capacity_512mbit)
    {
        return error.UnexpectedJedecId;
    }

    // 2. If entering Octal DTR, write IS25LX512M VCR (0x00 <- 0xE7) BEFORE setting LIOCFG1.DDREN.
    if (enable_dtr) {
        try writeIs25lx512mVcrIoMode(
            mmio,
            addr_bytes,
            nor_xip.vcr_io_mode_octal_dtr_dqs,
            nor_xip.default_cmd_poll_limit,
        );
    }

    // 3. Configure CS1 line-IO mode (SDR vs DTR) and CS1 XIP memory-mapped read command (`CMCFGCS[5]/[7]`).
    var liocfg1 = mmio.read32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1);
    if (enable_dtr) {
        liocfg1 |= nor_xip.liocfg_ddren;
    } else {
        liocfg1 &= ~nor_xip.liocfg_ddren;
    }
    mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1, liocfg1);
    mmio.write32(hal_mmio.ospi0.base_addr + nor_xip.off_cmcfg_read_cmd, @as(u32, read_cmd) << 16);
    mmio.write32(hal_mmio.ospi0.base_addr + nor_xip.off_cmcfg_addr, addr_bytes);
    mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_bmctl0, nor_xip.bmctl0_read_only);
    mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1, nor_xip.cmctl_xipen);
    mmio.barrier();
}

const FakeExtMem = struct {
    mstpcrb: u32 = 0xFFFF_FFFF,
    octackcr: u8 = 0x01,
    octack_sreq_seen: bool = false,
    octack_handshaken: bool = false,
    octack_handshaken_before_ungate: bool = false,
    sdccr: u8 = 0,
    sdadr: u8 = 0,
    sdmod: u16 = 0,
    sdrfcr: u16 = 0,
    sdrfen: u8 = 0,
    sdckocr: u8 = 0,
    prcr: u16 = sdramc.prcr_lock_all,
    sdsr: u8 = 0,
    stuck_bit_mask: u32 = 0,
    alias_offset: ?usize = null,
    sdram_words: [256]u32 = @splat(0),
    ospi_jedec_reply: u32 = (@as(u32, nor_xip.jedec_capacity_512mbit) << 16) |
        (@as(u32, nor_xip.jedec_mem_type_octal_3v) << 8) |
        nor_xip.jedec_manufacturer_issi,
    ospi_cdbuf0: u32 = 0,
    ospi_cdbuf1: u32 = 0,
    ospi_cdbuf2: u32 = 0,
    ospi_ints: u32 = 0,
    ospi_intc_cleared: u32 = 0,
    ospi_liocfg1: u32 = 0,
    ospi_cmcfg5: u32 = 0,
    ospi_cmcfg7: u32 = 0,
    ospi_cmctlch1: u32 = 0,
    ospi_bmctl0: u32 = 0,
    ospi_wren_seen: bool = false,
    ospi_vcr_written: bool = false,
    ospi_vcr_before_ddren: bool = false,
    ospi_vcr_val: u8 = 0,
    ospi_timeout: bool = false,

    fn bus(self: *FakeExtMem) hal_mmio.MmioBus {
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

    fn sdramIndex(self: *const FakeExtMem, addr: usize) ?usize {
        if (addr < memory_map.sdram.base) return null;
        var off = addr - memory_map.sdram.base;
        if (self.alias_offset) |ao| {
            if (off == ao) off = 0;
        }
        const idx = off / 4;
        return if (idx < self.sdram_words.len) idx else null;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *FakeExtMem = @ptrCast(@alignCast(ptr));
        if (addr == sdramc.base + sdramc.off_sdsr) return self.sdsr;
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_octackcr) return self.octackcr;
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *FakeExtMem = @ptrCast(@alignCast(ptr));
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_octackcr) {
            if ((val & clock_tree_hw.ckcr_sreq) != 0) {
                self.octack_sreq_seen = true;
                self.octackcr = val | clock_tree_hw.ckcr_srdy;
            } else {
                if (self.octack_sreq_seen) self.octack_handshaken = true;
                self.octackcr = val & ~clock_tree_hw.ckcr_srdy;
            }
            return;
        }
        if (addr == sdramc.sdckocr_addr) self.sdckocr = val;
        if (addr >= sdramc.base and addr < sdramc.base + 0x100) {
            switch (addr - sdramc.base) {
                sdramc.off_sdccr => self.sdccr = val,
                sdramc.off_sdadr => self.sdadr = val,
                sdramc.off_sdrfen => self.sdrfen = val,
                else => {},
            }
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *FakeExtMem = @ptrCast(@alignCast(ptr));
        if (addr == sdramc.prcr_addr) self.prcr = val;
        if (addr == sdramc.base + sdramc.off_sdmod) self.sdmod = val;
        if (addr == sdramc.base + sdramc.off_sdrfcr) self.sdrfcr = val;
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeExtMem = @ptrCast(@alignCast(ptr));
        if (addr == hal_mmio.mstp.base_addr + hal_mmio.mstp.off_mstpcrb) return self.mstpcrb;
        if (self.sdramIndex(addr)) |idx| return self.sdram_words[idx] | self.stuck_bit_mask;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf2) return self.ospi_cdbuf2;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_ints) return self.ospi_ints;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1) return self.ospi_liocfg1;
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeExtMem = @ptrCast(@alignCast(ptr));
        if (addr == hal_mmio.mstp.base_addr + hal_mmio.mstp.off_mstpcrb) {
            if ((self.mstpcrb & hal_mmio.mstp.mstpcrb_ospi0) != 0 and
                (val & hal_mmio.mstp.mstpcrb_ospi0) == 0 and
                self.octack_handshaken)
            {
                self.octack_handshaken_before_ungate = true;
            }
            self.mstpcrb = val;
            return;
        }
        if (self.sdramIndex(addr)) |idx| {
            self.sdram_words[idx] = val;
            return;
        }
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0) self.ospi_cdbuf0 = val;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf1) self.ospi_cdbuf1 = val;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf2) self.ospi_cdbuf2 = val;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdctl0 and (val & hal_mmio.ospi0.cdctl0_trreq) != 0) {
            if (self.ospi_cdbuf0 == hal_mmio.ospi0.cdt_read_jedec_id) {
                self.ospi_cdbuf2 = self.ospi_jedec_reply;
            } else if ((self.ospi_cdbuf0 >> 24) == nor_xip.cmd_write_enable) {
                self.ospi_wren_seen = true;
            } else if ((self.ospi_cdbuf0 >> 24) == nor_xip.cmd_write_vcr) {
                self.ospi_vcr_written = true;
                self.ospi_vcr_val = @truncate(self.ospi_cdbuf2);
                if ((self.ospi_liocfg1 & nor_xip.liocfg_ddren) == 0) {
                    self.ospi_vcr_before_ddren = true;
                }
            }
            if (!self.ospi_timeout) self.ospi_ints |= hal_mmio.ospi0.ints_cmdcmp;
        }
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_intc) {
            self.ospi_intc_cleared = val;
            self.ospi_ints &= ~val;
        }
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1) self.ospi_liocfg1 = val;
        if (addr == hal_mmio.ospi0.base_addr + nor_xip.off_cmcfg_read_cmd) self.ospi_cmcfg5 = val;
        if (addr == hal_mmio.ospi0.base_addr + nor_xip.off_cmcfg_addr) self.ospi_cmcfg7 = val;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1) self.ospi_cmctlch1 = val;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_bmctl0) self.ospi_bmctl0 = val;
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "IS42S16320F 16-bit SDRAM init, VCC guard, tREFI <= 7.8125 us SDRFCR, and walking-ones/alias checks" {
    var fake: FakeExtMem = .{};
    try std.testing.expectError(error.VccBelowSdramMin, initSdram16Bit(fake.bus(), .{ .vcc_mv = 2950 }));
    try std.testing.expectEqual(@as(u8, 0), fake.sdckocr);

    fake.sdsr = sdramc.sdsr_busy_mask;
    try std.testing.expectError(error.SdramInitTimeout, initSdram16Bit(fake.bus(), .{ .poll_limit = 8 }));

    fake.sdsr = 0;
    try initSdram16Bit(fake.bus(), .{ .vcc_mv = 3300, .sdclk_hz = 100_000_000, .poll_limit = 16 });
    try std.testing.expectEqual(sdramc.sdccr_enable_16bit, fake.sdccr);
    try std.testing.expectEqual(sdramc.sdadr_mxc_10col, fake.sdadr);
    try std.testing.expectEqual(sdramc.sdmod_lmr_cl3, fake.sdmod);
    try std.testing.expectEqual(sdramc.kick, fake.sdrfen);
    try std.testing.expectEqual(sdramc.prcr_lock_all, fake.prcr);
    // Verify SDRFCR RFC gives tREFI <= 7.8125 us at 100 MHz SDCLK (<= 781 cycles).
    const rfc_cycles: u32 = @as(u32, fake.sdrfcr & 0x0FFF) + 1;
    try std.testing.expect(rfc_cycles <= 781);
    const sdrfcr_120 = try sdramc.computeSdrfcr(120_000_000, sdramc.sdrfcr_refw_default);
    const rfc_120: u32 = @as(u32, sdrfcr_120 & 0x0FFF) + 1;
    try std.testing.expect(rfc_120 * 1_000_000 <= 7_812_500 * 120);

    try runSdramWalkingOnes(fake.bus(), memory_map.sdram.base, 1024);

    // Fault injection: stuck data bit and aliased address line must both be caught.
    fake.stuck_bit_mask = 1 << 7;
    try std.testing.expectError(error.SdramWalkingOnesFailed, runSdramWalkingOnes(fake.bus(), memory_map.sdram.base, 1024));
    fake.stuck_bit_mask = 0;
    fake.alias_offset = 64;
    try std.testing.expectError(error.SdramAddressAliasFailed, runSdramWalkingOnes(fake.bus(), memory_map.sdram.base, 1024));
}

test "IS25LX512M OSPI0 CS1 ungates MSTPCRB[16], probes JEDEC via CDBUF[2]/INTS, writes VCR before DDREN, uses CMCFGCS[5]/[7]" {
    var fake: FakeExtMem = .{};
    try initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_octal_dtr_read_4b, 4, true);
    try std.testing.expect(fake.octack_handshaken_before_ungate);
    try std.testing.expectEqual(@as(u32, 0), fake.mstpcrb & hal_mmio.mstp.mstpcrb_ospi0);
    try std.testing.expect(fake.ospi_wren_seen);
    try std.testing.expect(fake.ospi_vcr_written);
    try std.testing.expect(fake.ospi_vcr_before_ddren);
    try std.testing.expectEqual(nor_xip.vcr_io_mode_octal_dtr_dqs, fake.ospi_vcr_val);
    try std.testing.expectEqual(@as(u32, nor_xip.cmd_octal_dtr_read_4b) << 16, fake.ospi_cmcfg5);
    try std.testing.expectEqual(@as(u32, 4), fake.ospi_cmcfg7);
    try std.testing.expectEqual(nor_xip.cmctl_xipen, fake.ospi_cmctlch1);
    try std.testing.expectEqual(nor_xip.bmctl0_read_only, fake.ospi_bmctl0);
    try std.testing.expect((fake.ospi_liocfg1 & nor_xip.liocfg_ddren) != 0);
    try std.testing.expectEqual(hal_mmio.ospi0.ints_cmdcmp, fake.ospi_intc_cleared);

    try std.testing.expectError(
        error.InvalidOspiAddrBytes,
        initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_fast_read_4b, 2, false),
    );

    fake.ospi_jedec_reply = 0x00FF_FFFF;
    try std.testing.expectError(
        error.UnexpectedJedecId,
        initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_octal_dtr_read_4b, 4, true),
    );

    fake.ospi_timeout = true;
    try std.testing.expectError(
        error.OspiCmdTimeout,
        initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_fast_read_4b, 4, false),
    );
}

test "sdram_ospi_init fault injection: VCC boundary 2999 vs 3000 mV, zero poll_limit, short span, and SDR/DTR toggle" {
    var fake: FakeExtMem = .{};
    try std.testing.expectError(error.VccBelowSdramMin, initSdram16Bit(fake.bus(), .{ .vcc_mv = 2999 }));
    try std.testing.expectError(error.SdramInitTimeout, initSdram16Bit(fake.bus(), .{ .vcc_mv = 3000, .poll_limit = 0 }));

    // Exact 3000 mV minimum passes and short span (< 8B) completes walking-ones without OOB alias loop.
    try initSdram16Bit(fake.bus(), .{ .vcc_mv = 3000, .poll_limit = 4 });
    try runSdramWalkingOnes(fake.bus(), memory_map.sdram.base, 0);
    try runSdramWalkingOnes(fake.bus(), memory_map.sdram.base, 4);

    // OSPI rejects addr_bytes=0 and 5, and toggling DTR -> SDR clears DDREN bit cleanly.
    try std.testing.expectError(error.InvalidOspiAddrBytes, initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_fast_read_4b, 0, false));
    try std.testing.expectError(error.InvalidOspiAddrBytes, initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_fast_read_4b, 5, false));
    try initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_octal_dtr_read_4b, 4, true);
    try std.testing.expect((fake.ospi_liocfg1 & nor_xip.liocfg_ddren) != 0);
    try initOspi0Cs1NorXip(fake.bus(), nor_xip.cmd_fast_read_4b, 3, false);
    try std.testing.expectEqual(@as(u32, 0), fake.ospi_liocfg1 & nor_xip.liocfg_ddren);
}
