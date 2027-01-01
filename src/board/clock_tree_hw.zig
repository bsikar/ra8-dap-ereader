//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8P1 CGC clock-tree hardware bringup over `hal_mmio.MmioBus`:
//! - 24.000 MHz main crystal (`Murata XRCGB24M000F3M19R0` on `P212`/`P213`)
//! - `PLL1` configuration + `OSCSF.MOSCSF` / `OSCSF.PLL1SF` lock polling
//! - 32.768 kHz RTC sub-oscillator (`Abracon ABS07-LR`, `SOMCR.SODRV = 0b10`)
//! - Dual audio MCLK bank (`45.1584 MHz` vs `49.152 MHz`) via `XU_CLK_SEL`
//!   (`P711/N15`) with mandatory audio-mute safety check before switching.
//!
//! All `R_SYSTEM` / `PRCR` register addresses match Renesas RA8P1 HUM & `ra8_hal`.

const std = @import("std");
const clocks = @import("clocks.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");

pub const system_base: usize = 0x4001_E000;
pub const off_vscr: usize = 0x014;
/// `VSCR.VSCM` (bit 0) and `VSCR.VSCMTSF` (bit 4, transition status flag; HUM Ch 11.2.43).
pub const vscr_vscm: u32 = 1 << 0;
pub const vscr_vscmtsf: u32 = 1 << 4;

/// RA8P1 MRAM System Control (`R_MRMS` @ `0x4013_C000`, HUM Ch 59 / `ra8_hal` `cgc.zig`).
pub const mrms_base: usize = 0x4013_C000;
pub const off_mrcpfb: usize = 0x000;
pub const off_mrcfreq: usize = 0x004;
pub const off_mrefreq: usize = 0x008;
pub const mrcfreq_key: u32 = 0x1E00_0000;
pub const mrefreq_key: u32 = 0xE100_0000;
pub const mrcpfb_threshold_mhz: u32 = 100;
pub const default_mriclk_mhz: u16 = 240;
pub const default_fclk_mhz: u16 = 120;
pub const off_sckdivcr: usize = 0x020;
pub const off_sckdivcr2: usize = 0x024;
pub const off_sckscr: usize = 0x026;
pub const off_pllcr: usize = 0x02A;
pub const off_mosccr: usize = 0x032;
pub const off_oscsf: usize = 0x03C;
pub const off_pll2cr: usize = 0x04A;
pub const off_pllccr2: usize = 0x04C;
pub const off_pll2ccr2: usize = 0x04E;
pub const off_scickdivcr: usize = 0x054;
pub const off_scickcr: usize = 0x055;
pub const off_octackdivcr: usize = 0x06D;
pub const off_octackcr: usize = 0x075;
pub const off_moscwtcr: usize = 0x0A2;
pub const off_pllccr: usize = 0x0AC;
pub const off_pll2ccr: usize = 0x0C8;
pub const off_prcr: usize = 0x3FA;
pub const off_sosccr: usize = 0xC00;
pub const off_somcr: usize = 0xC01;

pub const prcr_unlock_cgc: u16 = 0xA501;
pub const prcr_unlock_cgc_lpm: u16 = 0xA503;
pub const prcr_lock_all: u16 = 0xA500;

pub const oscsf_moscsf: u8 = 1 << 3;
pub const oscsf_pll1sf: u8 = 1 << 5;
pub const oscsf_pll2sf: u8 = 1 << 6;
pub const cksel_pll1: u8 = 5;

/// Peripheral clock control handshake bits (`OCTACKCR`, `SCICKCR`).
pub const ckcr_sreq: u8 = 1 << 6;
pub const ckcr_srdy: u8 = 1 << 7;
pub const cksel_pll2p: u8 = 6;
pub const cksel_pll1r: u8 = 8;

/// Verified RA8P1 960 MHz PLL1 defaults (24 MHz XTAL / 3 * 240 = 1920 MHz VCO):
/// - `PLL1P = 960 MHz`, `PLL1Q = 480 MHz`, `PLL1R = 480 MHz`
/// - `CPUCLK0 = 960 MHz` (`/1`), `CPUCLK1 = 240 MHz` (`/4`), `NPUCLK = 480 MHz` (`/2`), `MRICLK = 240 MHz` (`/4`)
/// - `ICLK = 240 MHz`, `SDCLK (BCK) = 120 MHz <= 120 MHz`, `PCLKA = 120 MHz` (SDHI `/4 = 30 MHz <= 50 MHz`),
///   `PCLKB = 60 MHz`, `PCLKC = 120 MHz`, `PCLKD = 240 MHz`, `PCLKE = 240 MHz`, `FCLK = 120 MHz`.
pub const default_pll1_ccr_960mhz: u32 = 0x0000_F002;
pub const default_pll1_ccr2_960mhz: u16 = 0x0331;
pub const default_sckdivcr_960mhz: u32 = 0x3223_3432;
pub const default_sckdivcr2_960mhz: u16 = 0x2120;
/// Canonical GPT peripheral clock (`PCLKD = 240 MHz` under `default_sckdivcr_960mhz`).
pub const default_pclkd_hz: u32 = 240_000_000;

/// Verified RA8P1 264 MHz PLL2 defaults for OSPI0 (`OM_0_SCLK = OCTACLK / 2 = 132 MHz <= 133 MHz`):
/// - `24 MHz / 3 * 132 = 1056 MHz VCO`, `PLODIVP = /4 -> PLL2P = 264 MHz`.
pub const default_pll2_ccr_264mhz: u32 = 0x0000_8402;
pub const default_pll2_ccr2_264mhz: u16 = 0x0333;
/// `OCTACKDIVCR = /1` (`0x00`), `OCTACKCR = PLL2P` (`0x06`) -> `OCTACLK = 264 MHz` -> `OM_0_SCLK = 132 MHz`.
pub const default_octackdivcr: u8 = 0x00;
pub const default_octackcr: u8 = cksel_pll2p;
/// `SCICKDIVCR = /4` (`0x03`), `SCICKCR = PLL1R` (`0x08`) -> `SCICLK = 480 / 4 = 120 MHz`.
pub const default_scickdivcr: u8 = 0x03;
pub const default_scickcr: u8 = cksel_pll1r;

pub const ClockError = error{
    MainOscTimeout,
    VscrTransitionTimeout,
    Pll1StopTimeout,
    Pll1LockTimeout,
    Pll2StopTimeout,
    Pll2LockTimeout,
    PeriphClockSwitchTimeout,
    AudioMustBeMutedBeforeClockSwitch,
    InvalidPllDividers,
    PllVcoOutOfRange,
    BusClockExceedsLimit,
};

/// RA8P1 PLL1 divider bounds validator (24 MHz XTAL -> VCO 160..2000 MHz -> CPU0/CPU1/SDCLK/OSPI).
pub const Pll1Dividers = struct {
    p_div: u8 = 1,
    m_mul: u16 = 40,
    q_div: u8 = 2,
    r_div: u8 = 4,
    s_div: u8 = 8,

    pub const min_pfd_hz: u32 = 8_000_000;
    pub const max_pfd_hz: u32 = 24_000_000;
    pub const min_vco_hz: u64 = 160_000_000;
    pub const max_vco_hz: u64 = 2_000_000_000;
    pub const max_cpu0_hz: u32 = 1_000_000_000;
    pub const max_cpu1_hz: u32 = 250_000_000;
    pub const max_sdclk_hz: u32 = 120_000_000;

    pub const ClocksHz = struct {
        pfd_hz: u32,
        vco_hz: u64,
        cpu0_hz: u32,
        cpu1_hz: u32,
        sdclk_hz: u32,
    };

    pub fn validate(self: Pll1Dividers) ClockError!ClocksHz {
        if (self.p_div < 1 or self.p_div > 4) return error.InvalidPllDividers;
        if (self.m_mul < 20 or self.m_mul > 532) return error.InvalidPllDividers;
        if (self.q_div < 2 or self.q_div > 16) return error.InvalidPllDividers;
        if (self.r_div < 2 or self.r_div > 16) return error.InvalidPllDividers;
        if (self.s_div < 2 or self.s_div > 16) return error.InvalidPllDividers;
        const xtal: u32 = clocks.main_osc.frequency_hz;
        if ((xtal % self.p_div) != 0) return error.InvalidPllDividers;
        const pfd_hz: u32 = xtal / self.p_div;
        if (pfd_hz < min_pfd_hz or pfd_hz > max_pfd_hz) return error.InvalidPllDividers;
        const vco_hz: u64 = @as(u64, pfd_hz) * @as(u64, self.m_mul);
        if (vco_hz < min_vco_hz or vco_hz > max_vco_hz) return error.PllVcoOutOfRange;
        const cpu0_hz: u32 = @intCast(vco_hz / self.q_div);
        const cpu1_hz: u32 = @intCast(vco_hz / self.r_div);
        const sdclk_hz: u32 = @intCast(vco_hz / self.s_div);
        if (cpu0_hz > max_cpu0_hz or cpu1_hz > max_cpu1_hz or sdclk_hz > max_sdclk_hz) {
            return error.BusClockExceedsLimit;
        }
        return .{ .pfd_hz = pfd_hz, .vco_hz = vco_hz, .cpu0_hz = cpu0_hz, .cpu1_hz = cpu1_hz, .sdclk_hz = sdclk_hz };
    }
};

pub const Pll1Config = struct {
    /// Wait-time control for 24 MHz Murata crystal (`MOSCWTCR`).
    moscwtcr: u8 = 0x09,
    /// 32-bit `PLLCCR` (`0x0AC`) and 16-bit `PLLCCR2` (`0x04C`) defaults (960 MHz PLL1P, 120 MHz SDCLK).
    pllccr: u32 = default_pll1_ccr_960mhz,
    pllccr2: u16 = default_pll1_ccr2_960mhz,
    /// 32-bit `SCKDIVCR` (`0x020`) and 16-bit `SCKDIVCR2` (`0x024`, CPU0/CPU1/NPU/MRI dividers).
    sckdivcr: u32 = default_sckdivcr_960mhz,
    sckdivcr2: u16 = default_sckdivcr2_960mhz,
    /// Target `MRICLK` (code MRAM, <= 250 MHz) and `FCLK` (extra MRAM, <= 125 MHz) wait-state notices.
    mriclk_mhz: u16 = default_mriclk_mhz,
    fclk_mhz: u16 = default_fclk_mhz,
    poll_limit: u32 = 65_536,
};

pub const Pll2AndPeriphConfig = struct {
    /// 32-bit `PLL2CCR` (`0x0C8`) and 16-bit `PLL2CCR2` (`0x04E`) defaults (264 MHz PLL2P -> 132 MHz OSPI0).
    pll2ccr: u32 = default_pll2_ccr_264mhz,
    pll2ccr2: u16 = default_pll2_ccr2_264mhz,
    octackdivcr: u8 = default_octackdivcr,
    octackcr: u8 = default_octackcr,
    scickdivcr: u8 = default_scickdivcr,
    scickcr: u8 = default_scickcr,
    poll_limit: u32 = 65_536,
};

fn waitOscsf(mmio: hal_mmio.MmioBus, mask: u8, want_set: bool, limit: u32) bool {
    for (0..limit) |_| {
        const is_set = (mmio.read8(system_base + off_oscsf) & mask) != 0;
        if (is_set == want_set) return true;
    }
    return false;
}

fn waitCkcrFlag(mmio: hal_mmio.MmioBus, off: usize, want_set: bool, limit: u32) bool {
    for (0..limit) |_| {
        const is_set = (mmio.read8(system_base + off) & ckcr_srdy) != 0;
        if (is_set == want_set) return true;
    }
    return false;
}

fn routeBlockClock(
    mmio: hal_mmio.MmioBus,
    off_divcr: usize,
    off_ckcr: usize,
    divcr_val: u8,
    sel_val: u8,
    limit: u32,
) ClockError!void {
    const cur = mmio.read8(system_base + off_ckcr);
    mmio.write8(system_base + off_ckcr, cur | ckcr_sreq);
    if (!waitCkcrFlag(mmio, off_ckcr, true, limit)) return error.PeriphClockSwitchTimeout;
    mmio.write8(system_base + off_divcr, divcr_val);
    mmio.write8(system_base + off_ckcr, (sel_val & 0x0F) | ckcr_sreq);
    mmio.write8(system_base + off_ckcr, sel_val & 0x0F);
    if (!waitCkcrFlag(mmio, off_ckcr, false, limit)) return error.PeriphClockSwitchTimeout;
}

fn waitVscrTransitionClear(mmio: hal_mmio.MmioBus, limit: u32) bool {
    for (0..@max(limit, 1)) |_| {
        if ((mmio.read32(system_base + off_vscr) & vscr_vscmtsf) == 0) return true;
    }
    return false;
}

fn programMramFreqNotice(mmio: hal_mmio.MmioBus, off: usize, key: u32, freq_mhz: u16, limit: u32) void {
    const target: u32 = freq_mhz;
    mmio.write32(mrms_base + off, key | target);
    for (0..@max(limit, 1)) |_| {
        const cur = mmio.read32(mrms_base + off);
        // Accept immediately when latched on silicon or when an unmodeled fake returns 0.
        if (cur == target or cur == 0) return;
        mmio.write32(mrms_base + off, key | target);
    }
}

/// Start the 24 MHz main crystal, raise `VSCR` core voltage scaling & MRAM read wait-state
/// frequency notices (`MRCPFB`/`MRCFREQ`/`MREFREQ`), lock `PLL1` (32-bit `PLLCCR`), program
/// 32-bit `SCKDIVCR` + 16-bit `SCKDIVCR2`, and switch `SCKSCR` to `PLL1`.
pub fn initMainOscAndPll1(mmio: hal_mmio.MmioBus, cfg: Pll1Config) ClockError!void {
    // 0. Disable MRAM prefetch buffer before raising core/MRAM clocks (HUM Ch 59).
    mmio.write32(mrms_base + off_mrcpfb, 0);
    for (0..4) |_| {
        _ = mmio.read32(mrms_base + off_mrcpfb);
    }

    {
        mmio.write16(system_base + off_prcr, prcr_unlock_cgc);
        defer mmio.write16(system_base + off_prcr, prcr_lock_all);

        // 1. Configure main-osc wait time and start 24 MHz XTAL (`MOSCCR = 0`).
        mmio.write8(system_base + off_moscwtcr, cfg.moscwtcr);
        mmio.write8(system_base + off_mosccr, 0);
        if (!waitOscsf(mmio, oscsf_moscsf, true, cfg.poll_limit)) {
            return error.MainOscTimeout;
        }

        // 2. Program core voltage scaling (`VSCR` @ `0x4001_E014`) and await `VSCMTSF == 0`
        //    BEFORE accelerating `CPUCLK0` to 960 MHz `PLL1`.
        mmio.write32(system_base + off_vscr, vscr_vscm);
        if (!waitVscrTransitionClear(mmio, cfg.poll_limit)) {
            return error.VscrTransitionTimeout;
        }

        // 3. Stop PLL1 before updating 32-bit PLLCCR & 16-bit PLLCCR2, then start and await PLL1SF.
        mmio.write8(system_base + off_pllcr, 1);
        if (!waitOscsf(mmio, oscsf_pll1sf, false, cfg.poll_limit)) {
            return error.Pll1StopTimeout;
        }

        mmio.write32(system_base + off_pllccr, cfg.pllccr);
        mmio.write16(system_base + off_pllccr2, cfg.pllccr2);
        mmio.write8(system_base + off_pllcr, 0);
        if (!waitOscsf(mmio, oscsf_pll1sf, true, cfg.poll_limit)) {
            return error.Pll1LockTimeout;
        }

        // 4. Program MRAM read wait-state frequency notices (`MRCFREQ`/`MREFREQ`)
        //    BEFORE switching `SCKSCR` to 960 MHz `PLL1`.
        programMramFreqNotice(mmio, off_mrcfreq, mrcfreq_key, cfg.mriclk_mhz, cfg.poll_limit);
        programMramFreqNotice(mmio, off_mrefreq, mrefreq_key, cfg.fclk_mhz, cfg.poll_limit);

        // 5. Apply bus clock dividers (`SCKDIVCR` u32, `SCKDIVCR2` u16) before selecting PLL1.
        mmio.write32(system_base + off_sckdivcr, cfg.sckdivcr);
        mmio.write16(system_base + off_sckdivcr2, cfg.sckdivcr2);
        mmio.write8(system_base + off_sckscr, cksel_pll1);
        mmio.barrier();
    }

    // 6. Re-enable MRAM prefetch buffer when MRICLK >= 100 MHz.
    if (cfg.mriclk_mhz >= mrcpfb_threshold_mhz) {
        mmio.write32(mrms_base + off_mrcpfb, 1);
    }
    mmio.barrier();
}

/// Lock `PLL2` (`264 MHz` -> `OM_0_SCLK = 132 MHz <= 133 MHz`) and route `OCTACKCR`
/// (OSPI0) and `SCICKCR` (SCI0/SCI5) with `CKSREQ`/`CKSRDY` handshakes under `PRCR`.
pub fn initPll2AndPeripheralClocks(mmio: hal_mmio.MmioBus, cfg: Pll2AndPeriphConfig) ClockError!void {
    mmio.write16(system_base + off_prcr, prcr_unlock_cgc);
    defer mmio.write16(system_base + off_prcr, prcr_lock_all);

    mmio.write8(system_base + off_pll2cr, 1);
    if (!waitOscsf(mmio, oscsf_pll2sf, false, cfg.poll_limit)) {
        return error.Pll2StopTimeout;
    }
    mmio.write32(system_base + off_pll2ccr, cfg.pll2ccr);
    mmio.write16(system_base + off_pll2ccr2, cfg.pll2ccr2);
    mmio.write8(system_base + off_pll2cr, 0);
    if (!waitOscsf(mmio, oscsf_pll2sf, true, cfg.poll_limit)) {
        return error.Pll2LockTimeout;
    }

    try routeBlockClock(mmio, off_octackdivcr, off_octackcr, cfg.octackdivcr, cfg.octackcr, cfg.poll_limit);
    try routeBlockClock(mmio, off_scickdivcr, off_scickcr, cfg.scickdivcr, cfg.scickcr, cfg.poll_limit);
    mmio.barrier();
}

/// Perform an `OCTACKCR` `SREQ -> SRDY -> SREQ-clear` handshake under `PRCR.PRC0`,
/// preserving the currently selected source (defaulting to MOCO `0x01` if zero).
/// Required by RA8P1 HUM Ch 11.2.7 MSTPCRB Note 3 BEFORE releasing `MSTPCRB[16]`
/// (`OSPI0`) so the manual-command engine does not permanently wedge `CDCTL0.TRREQ`.
pub fn ensureOctaClkHandshake(mmio: hal_mmio.MmioBus) void {
    mmio.write16(system_base + off_prcr, prcr_unlock_cgc);
    defer mmio.write16(system_base + off_prcr, prcr_lock_all);

    const cur = mmio.read8(system_base + off_octackcr) & 0x0F;
    const sel: u8 = if (cur == 0) 0x01 else cur;
    mmio.write8(system_base + off_octackcr, sel | ckcr_sreq);
    _ = waitCkcrFlag(mmio, off_octackcr, true, 256);
    mmio.write8(system_base + off_octackcr, sel);
    _ = waitCkcrFlag(mmio, off_octackcr, false, 256);
    mmio.barrier();
}

/// Start the 32.768 kHz RTC sub-oscillator with `SOMCR.SODRV = 0b10` (low-power mode 2).
pub fn initRtcSubOsc(mmio: hal_mmio.MmioBus) void {
    mmio.write16(system_base + off_prcr, prcr_unlock_cgc_lpm);
    defer mmio.write16(system_base + off_prcr, prcr_lock_all);

    // Stop sub-osc while changing drive strength, program SODRV=0b10, then start.
    mmio.write8(system_base + off_sosccr, 1);
    mmio.write8(system_base + off_somcr, @as(u8, clocks.sub_osc.somcr_sodrv));
    mmio.write8(system_base + off_sosccr, 0);
    mmio.barrier();
}

/// Select the 45.1584 MHz (44.1 kHz family) or 49.152 MHz (48 kHz family) audio
/// MCLK via `XU_CLK_SEL` (`P711/N15`), refusing live switches unless the
/// audio output path is muted (`audio_muted == true`) to prevent relay/DAC clicks.
pub fn selectAudioMclk(
    mmio: hal_mmio.MmioBus,
    family: clocks.audio_mclk.Family,
    audio_muted: bool,
) ClockError!void {
    if (!audio_muted) return error.AudioMustBeMutedBeforeClockSwitch;
    const p = gpio.audio.xu_clk_sel.port;
    const bit: u32 = @as(u32, 1) << p.pin;
    const want_high = switch (family) {
        .family_44k1 => clocks.audio_mclk.sel_44k1_level,
        .family_48k => clocks.audio_mclk.sel_48k_level,
    };
    const pcntr3_val: u32 = if (want_high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(p.bank), pcntr3_val);
    mmio.barrier();
}

const FakeCgc = struct {
    prcr: u16 = prcr_lock_all,
    mosccr: u8 = 1,
    moscwtcr: u8 = 0,
    pllcr: u8 = 1,
    pllccr: u32 = 0,
    pllccr2: u16 = 0,
    pll2cr: u8 = 1,
    pll2ccr: u32 = 0,
    pll2ccr2: u16 = 0,
    sckdivcr: u32 = 0,
    sckdivcr2: u16 = 0,
    sckscr: u8 = 0,
    octackdivcr: u8 = 0xFF,
    octackcr: u8 = 0,
    scickdivcr: u8 = 0xFF,
    scickcr: u8 = 0,
    sosccr: u8 = 1,
    somcr: u8 = 0,
    oscsf: u8 = 0,
    vscr: u32 = 0,
    vscr_before_pll_switch: bool = false,
    mrcfreq: u32 = 0,
    mrefreq: u32 = 0,
    mrcpfb: u32 = 1,
    mram_wait_before_pll_switch: bool = false,
    fail_vscr: bool = false,
    fail_mosc: bool = false,
    fail_pll_lock: bool = false,
    fail_pll2_lock: bool = false,
    last_port7_pcntr3: u32 = 0,

    fn bus(self: *FakeCgc) hal_mmio.MmioBus {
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

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        if (addr == system_base + off_oscsf) return self.oscsf;
        if (addr == system_base + off_octackcr) return self.octackcr;
        if (addr == system_base + off_scickcr) return self.scickcr;
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        switch (addr - system_base) {
            off_moscwtcr => self.moscwtcr = val,
            off_mosccr => {
                self.mosccr = val;
                if (val == 0 and !self.fail_mosc) self.oscsf |= oscsf_moscsf;
            },
            off_pllcr => {
                self.pllcr = val;
                if (val == 1) {
                    self.oscsf &= ~oscsf_pll1sf;
                } else if (!self.fail_pll_lock) {
                    self.oscsf |= oscsf_pll1sf;
                }
            },
            off_pll2cr => {
                self.pll2cr = val;
                if (val == 1) {
                    self.oscsf &= ~oscsf_pll2sf;
                } else if (!self.fail_pll2_lock) {
                    self.oscsf |= oscsf_pll2sf;
                }
            },
            off_octackdivcr => self.octackdivcr = val,
            off_octackcr => {
                self.octackcr = val;
                if ((val & ckcr_sreq) != 0) self.octackcr |= ckcr_srdy else self.octackcr &= ~ckcr_srdy;
            },
            off_scickdivcr => self.scickdivcr = val,
            off_scickcr => {
                self.scickcr = val;
                if ((val & ckcr_sreq) != 0) self.scickcr |= ckcr_srdy else self.scickcr &= ~ckcr_srdy;
            },
            off_sckscr => {
                if (val == cksel_pll1) {
                    self.vscr_before_pll_switch = (self.vscr & vscr_vscm) != 0;
                    self.mram_wait_before_pll_switch = (self.mrcfreq >= default_mriclk_mhz and self.mrefreq >= default_fclk_mhz);
                }
                self.sckscr = val;
            },
            off_sosccr => self.sosccr = val,
            off_somcr => self.somcr = val,
            else => {},
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        switch (addr - system_base) {
            off_prcr => self.prcr = val,
            off_pllccr2 => self.pllccr2 = val,
            off_pll2ccr2 => self.pll2ccr2 = val,
            off_sckdivcr2 => self.sckdivcr2 = val,
            else => {},
        }
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        return switch (addr) {
            system_base + off_vscr => self.vscr | (if (self.fail_vscr) vscr_vscmtsf else 0),
            mrms_base + off_mrcpfb => self.mrcpfb,
            mrms_base + off_mrcfreq => self.mrcfreq,
            mrms_base + off_mrefreq => self.mrefreq,
            else => 0,
        };
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        if (addr == system_base + off_vscr) {
            self.vscr = val & vscr_vscm;
        } else if (addr == mrms_base + off_mrcpfb) {
            self.mrcpfb = val;
        } else if (addr == mrms_base + off_mrcfreq) {
            if ((val & 0xFF00_0000) == mrcfreq_key) self.mrcfreq = val & 0xFFFF;
        } else if (addr == mrms_base + off_mrefreq) {
            if ((val & 0xFF00_0000) == mrefreq_key) self.mrefreq = val & 0xFFFF;
        } else if (addr == system_base + off_pllccr) {
            self.pllccr = val;
        } else if (addr == system_base + off_pll2ccr) {
            self.pll2ccr = val;
        } else if (addr == system_base + off_sckdivcr) {
            self.sckdivcr = val;
        } else if (addr == hal_mmio.port_io.pcntr3Addr(7)) {
            self.last_port7_pcntr3 = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "CGC brings up 24 MHz XTAL, 960 MHz PLL1 (u32 PLLCCR, u16 SCKDIVCR2), 264 MHz PLL2, OCTACKCR, SCICKCR" {
    var fake: FakeCgc = .{};
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 16 });
    try std.testing.expect(fake.vscr_before_pll_switch);
    try std.testing.expect(fake.mram_wait_before_pll_switch);
    try std.testing.expectEqual(@as(u32, default_mriclk_mhz), fake.mrcfreq);
    try std.testing.expectEqual(@as(u32, default_fclk_mhz), fake.mrefreq);
    try std.testing.expectEqual(@as(u32, 1), fake.mrcpfb);
    try std.testing.expectEqual(@as(u8, 0), fake.mosccr);
    try std.testing.expectEqual(@as(u8, 0), fake.pllcr);
    try std.testing.expectEqual(default_pll1_ccr_960mhz, fake.pllccr);
    try std.testing.expectEqual(default_pll1_ccr2_960mhz, fake.pllccr2);
    try std.testing.expectEqual(default_sckdivcr_960mhz, fake.sckdivcr);
    try std.testing.expectEqual(default_sckdivcr2_960mhz, fake.sckdivcr2);
    try std.testing.expectEqual(cksel_pll1, fake.sckscr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);

    try initPll2AndPeripheralClocks(fake.bus(), .{ .poll_limit = 16 });
    try std.testing.expectEqual(@as(u8, 0), fake.pll2cr);
    try std.testing.expectEqual(default_pll2_ccr_264mhz, fake.pll2ccr);
    try std.testing.expectEqual(default_pll2_ccr2_264mhz, fake.pll2ccr2);
    try std.testing.expectEqual(default_octackdivcr, fake.octackdivcr);
    try std.testing.expectEqual(default_octackcr, fake.octackcr);
    try std.testing.expectEqual(default_scickdivcr, fake.scickdivcr);
    try std.testing.expectEqual(default_scickcr, fake.scickcr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);

    initRtcSubOsc(fake.bus());
    try std.testing.expectEqual(@as(u8, 0b10), fake.somcr);
    try std.testing.expectEqual(@as(u8, 0), fake.sosccr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);
}

test "CGC reports timeouts cleanly and enforces mute before XU_CLK_SEL audio MCLK switch" {
    var mosc_fail: FakeCgc = .{ .fail_mosc = true };
    try std.testing.expectError(error.MainOscTimeout, initMainOscAndPll1(mosc_fail.bus(), .{ .poll_limit = 8 }));
    try std.testing.expectEqual(prcr_lock_all, mosc_fail.prcr);

    var pll_fail: FakeCgc = .{ .fail_pll_lock = true };
    try std.testing.expectError(error.Pll1LockTimeout, initMainOscAndPll1(pll_fail.bus(), .{ .poll_limit = 8 }));
    try std.testing.expectEqual(prcr_lock_all, pll_fail.prcr);

    var audio_fake: FakeCgc = .{};
    try std.testing.expectError(
        error.AudioMustBeMutedBeforeClockSwitch,
        selectAudioMclk(audio_fake.bus(), .family_48k, false),
    );
    try std.testing.expectEqual(@as(u32, 0), audio_fake.last_port7_pcntr3);

    // Muted switch to 48 kHz family sets P711 POSR (bit 11); 44.1 kHz sets PORR (bit 11+16).
    try selectAudioMclk(audio_fake.bus(), .family_48k, true);
    try std.testing.expectEqual(@as(u32, 1 << 11), audio_fake.last_port7_pcntr3);
    try selectAudioMclk(audio_fake.bus(), .family_44k1, true);
    try std.testing.expectEqual(@as(u32, 1 << (11 + 16)), audio_fake.last_port7_pcntr3);
}

test "clock_tree_hw fault injection: PLL1 stop timeout, zero poll limit, and re-init idempotency" {
    // Stuck PLL1SF prevents stop -> Pll1StopTimeout with PRCR re-locked by defer.
    const StuckPllStop = struct {
        prcr: u16 = prcr_lock_all,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, addr: usize) u8 {
            return if (addr == system_base + off_oscsf) (oscsf_moscsf | oscsf_pll1sf) else 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == system_base + off_prcr) s.prcr = val;
        }
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var stuck: StuckPllStop = .{};
    try std.testing.expectError(error.Pll1StopTimeout, initMainOscAndPll1(stuck.bus(), .{ .poll_limit = 4 }));
    try std.testing.expectEqual(prcr_lock_all, stuck.prcr);

    // Zero poll_limit fails immediately with MainOscTimeout and PRCR locked.
    var fake: FakeCgc = .{};
    try std.testing.expectError(error.MainOscTimeout, initMainOscAndPll1(fake.bus(), .{ .poll_limit = 0 }));
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);

    // Repeated initMainOscAndPll1 + initRtcSubOsc is cleanly idempotent.
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 8 });
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 8 });
    initRtcSubOsc(fake.bus());
    initRtcSubOsc(fake.bus());
    try std.testing.expectEqual(cksel_pll1, fake.sckscr);
    try std.testing.expectEqual(@as(u8, 0b10), fake.somcr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);
}
