//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8P1 low-power mode entry/exit (Sleep, Software Standby, Deep Software Standby),
//! `WUPEN0`/`WUPEN1`, `DSLPWUPIRQEN0..2`, and `DPSIER0..5`/`LPSCR` wake-source routing
//! aligned with `fw_os.PowerPolicy.WakeMask`, SDRAM self-refresh (`SDRFEN`/`SDSELF`/`SDSR.SRFST`),
//! CPU1 IPC quiesce enforcement, and `MSTPCRA..E` peripheral clock-gate save/restore
//! over `hal_mmio.MmioBus`.
//!
//! All register addresses match Renesas RA8P1 HUM & `ra8_hal` (`lpm.zig`, `mstp.zig`, `sdramc.zig`).

const std = @import("std");
const builtin = @import("builtin");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const ipc_layout = @import("ipc_layout.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");

pub const sysc_base: usize = 0x4001_E000;
pub const icu_base: usize = 0x4000_C000;
pub const mstp_base: usize = 0x4020_3000;
pub const scb_scr_addr: usize = 0xE000_ED10;
pub const systick_csr_addr: usize = 0xE000_E010;
pub const systick_csr_enable: u32 = 1 << 0;
pub const systick_csr_tickint: u32 = 1 << 1;

pub const off_sbycr: usize = 0x00C;
pub const off_prcr: usize = 0x3FA;
/// RA8P1 internal buck DCDC control register (`R_SYSTEM + 0x440`, HUM Ch 11 / `ra8_hal` `vreg.zig`).
pub const off_dcdcctl: usize = 0x440;
pub const dcdcctl_dcdcon: u8 = 0x01;
pub const dcdcctl_lcboost: u8 = 0x20;
pub const off_dpsbycr: usize = 0xA00;
/// RA8P1 `CPU_CTRL` block (`CPU1WAITCR` @ `0x4000_F054`) for CPU1 quiesce verification/halt.
pub const cpu_ctrl_base: usize = 0x4000_F000;
pub const off_cpu1_waitcr: usize = 0x054;
pub const waitcr_cpuwait: u8 = 1 << 0;
/// RA8P1 Low Power State Control Register (`LPSCR` @ `R_SYSTEM + 0xA90`, HUM Ch 11.2.21).
pub const off_lpscr: usize = 0xA90;
/// RA8P1 Deep Standby Interrupt Enable registers (`DPSIER0..3` `0xA08..0xA14`, `DPSIER4..5` `0xB40..0xB44`).
pub const off_dpsier: [6]usize = .{ 0xA08, 0xA0C, 0xA10, 0xA14, 0xB40, 0xB44 };
/// RA8P1 Deep Standby Interrupt Flag registers (`DPSIFR0..3` `0xA18..0xA24`, `DPSIFR4..5` `0xB48..0xB4C`).
pub const off_dpsifr: [6]usize = .{ 0xA18, 0xA1C, 0xA20, 0xA24, 0xB48, 0xB4C };
pub const off_wupen0: usize = 0x1A0;
pub const off_wupen1: usize = 0x1A4;
/// RA8P1 Deep Sleep / Software Standby ICU wake-up IRQ enable registers (`0x4000_C210..218`).
pub const off_dslpwupirqen: [3]usize = .{ 0x210, 0x214, 0x218 };

comptime {
    // Guard against RA8M1 offset drift that would overwrite RSTSR0/2/3 (0xA40/0xA44/0xA48).
    for (off_dpsier) |off| {
        if (off == 0xA40 or off == 0xA44 or off == 0xA48) {
            @compileError("DPSIER offset collides with RSTSR0/2/3");
        }
    }
    for (off_dpsifr) |off| {
        if (off == 0xA40 or off == 0xA44 or off == 0xA48) {
            @compileError("DPSIFR offset collides with RSTSR0/2/3");
        }
    }
}

pub const prcr_unlock_lpm: u16 = 0xA502;
pub const prcr_lock_all: u16 = 0xA500;

pub const scr_sleepdeep: u32 = 1 << 2;
pub const sbycr_ope: u8 = 1 << 6;
pub const dpsbycr_dcssmode_mask: u8 = 0x0C;
pub const dpsbycr_dcssmode_128us: u8 = 0x04;
pub const dpsbycr_dcssmode_256us: u8 = 0x08;
pub const dpsbycr_dcssmode_512us: u8 = 0x0C;
pub const dpsbycr_reset_val: u8 = 0x14;
pub const dpsbycr_iokeep: u8 = 1 << 6;

/// `LPSCR.LPMD[3:0]` RA8P1 low-power mode selector values (HUM Ch 11.2.21).
pub const lpscr_lpmd_normal: u8 = 0x0;
pub const lpscr_lpmd_sw_standby: u8 = 0x5;
pub const lpscr_lpmd_deep_standby_1: u8 = 0x8;
pub const lpscr_lpmd_deep_standby_2: u8 = 0x9;
pub const lpscr_lpmd_deep_standby_3: u8 = 0xA;

pub const DeepStandbyTier = enum(u8) {
    deep_1 = lpscr_lpmd_deep_standby_1,
    deep_2 = lpscr_lpmd_deep_standby_2,
    deep_3 = lpscr_lpmd_deep_standby_3,
};

/// Minimum PCLKB register-read wait cycles required after updating `DPSIER` before clearing `DPSIFR` (HUM p.464).
pub const dpsier_to_dpsifr_pclkb_reads: usize = 8;

/// `WUPEN0` wake bits for non-IRQ system wake sources on RA8P1 (HUM Ch 14.2.19):
/// `RTCALM` = bit 24, `USBHS` = bit 26. (`IRQ0..15` -> `WUPEN0[15:0]`, `IRQ16..31` -> `WUPEN1[31:16]`.)
pub const wupen0_rtc_alarm: u32 = @as(u32, 1) << 24;
pub const wupen0_usbhs_vbus: u32 = @as(u32, 1) << 26;
/// `DPSIER2` RTC alarm (`DRTCAIE` bit 3, HUM Ch 11.2.24) & `DPSIER3` USBHS (`DUSBHSIE` bit 1, HUM Ch 11.2.25).
pub const dpsier2_rtc_alarm: u8 = 1 << 3;
pub const dpsier3_usbhs_vbus: u8 = 1 << 1;

/// `MSTPCRA` bits 0..3 correspond to ECC SRAM0..3 and MUST ALWAYS remain 0 (running).
pub const mstpcra_sram_running_mask: u32 = 0x0000_000F;
pub const mstp_reg_count: usize = 5;

/// Hardware sleep state corresponding to `fw_os.PowerPolicy` sleep tiers.
pub const HardwareSleepMode = enum(u8) {
    sleep,
    software_standby,
    deep_software_standby,
};

/// Structurally aligned with `fw_os.PowerPolicy.WakeMask` (zero dependency on `fw_os`).
pub const PolicyWakeMask = packed struct(u8) {
    power_button: bool = true,
    home_button: bool = false,
    page_buttons: bool = false,
    touch: bool = false,
    usb_vbus: bool = true,
    rtc_alarm: bool = true,
    hall_cover: bool = true,
    _reserved: bool = false,

    pub const sleep_default: PolicyWakeMask = .{
        .power_button = true,
        .home_button = true,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };

    pub const deep_sleep_default: PolicyWakeMask = .{
        .power_button = true,
        .home_button = false,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };
};

pub const WakeRouting = struct {
    wupen0: u32 = 0,
    wupen1: u32 = 0,
    dslpwupirqen: [3]u32 = @splat(0),
    dpsier: [6]u8 = @splat(0),

    comptime {
        const canonical_wake_signals = [_]gpio.Signal{
            gpio.buttons.power_button_n,
            gpio.buttons.cover_int_n,
            gpio.power.pd_int_n,
            gpio.power.pd_b_int_n,
            gpio.buttons.page_prev_n,
            gpio.buttons.page_next_n,
            gpio.touch.int_n,
        };
        for (canonical_wake_signals) |sig| {
            const ch = sig.irq_channel orelse @compileError("canonical wake signal missing irq_channel");
            if (ch >= 32) @compileError("canonical wake signal irq_channel out of WUPEN/DPSIER range");
        }
    }

    /// Translate an OS `PolicyWakeMask` into exact RA8P1 `WUPEN0/1`, `DSLPWUPIRQEN0..2`,
    /// and `DPSIER0..5` masks using the canonical IRQ assignments from `gpio.zig`.
    pub fn fromPolicyMask(mask: PolicyWakeMask, mode: HardwareSleepMode) WakeRouting {
        var r: WakeRouting = .{};
        if (mask.power_button) {
            // POWER_BUTTON_N = P303 / IRQ29-DS (WUPEN1[29], DPSIER5[5])
            r.enableSignalIrqDs(gpio.buttons.power_button_n);
        }
        if (mask.hall_cover) {
            // COVER_INT_N = P412 / IRQ20-DS (WUPEN1[20], DPSIER4[4])
            r.enableSignalIrqDs(gpio.buttons.cover_int_n);
        }
        if (mask.usb_vbus) {
            // Port A PD_INT_N (IRQ8-DS) + Port B PD_B_INT_N (IRQ22-DS) + USBHS VBUS wake (WUPEN0[26])
            r.enableSignalIrqDs(gpio.power.pd_int_n);
            r.enableSignalIrqDs(gpio.power.pd_b_int_n);
            r.wupen0 |= wupen0_usbhs_vbus;
            r.dpsier[3] |= dpsier3_usbhs_vbus;
        }
        if (mask.rtc_alarm) {
            r.wupen0 |= wupen0_rtc_alarm;
            r.dpsier[2] |= dpsier2_rtc_alarm;
        }
        // Page buttons & capacitive touch are allowed in Sleep / Software Standby,
        // and explicitly suppressed in Deep Software Standby to prevent pocket wakes.
        if (mode != .deep_software_standby) {
            if (mask.page_buttons) {
                r.enableSignalIrqDs(gpio.buttons.page_prev_n);
                r.enableSignalIrqDs(gpio.buttons.page_next_n);
            }
            if (mask.touch) {
                r.enableSignalIrqDs(gpio.touch.int_n);
            }
        }
        return r;
    }

    pub fn enableSignalIrqDs(self: *WakeRouting, sig: gpio.Signal) void {
        if (sig.irq_channel) |ch| self.enableIrqDs(ch);
    }

    fn enableIrqDs(self: *WakeRouting, irq_ch: u8) void {
        if (irq_ch < 16) {
            self.wupen0 |= (@as(u32, 1) << @intCast(irq_ch));
            self.dslpwupirqen[0] |= (@as(u32, 1) << @intCast(irq_ch));
        } else if (irq_ch < 32) {
            // RA8P1 HUM Ch 14.2.20: IRQ16..31 map to WUPEN1[31:16], never WUPEN0[31:16].
            self.wupen1 |= (@as(u32, 1) << @intCast(irq_ch));
            self.dslpwupirqen[0] |= (@as(u32, 1) << @intCast(irq_ch));
        }
        if (irq_ch < 8) {
            self.dpsier[0] |= (@as(u8, 1) << @intCast(irq_ch));
        } else if (irq_ch < 16) {
            self.dpsier[1] |= (@as(u8, 1) << @intCast(irq_ch - 8));
        } else if (irq_ch < 24) {
            self.dpsier[4] |= (@as(u8, 1) << @intCast(irq_ch - 16));
        } else if (irq_ch < 32) {
            self.dpsier[5] |= (@as(u8, 1) << @intCast(irq_ch - 24));
        }
    }
};

pub const MstpSnapshot = struct {
    regs: [mstp_reg_count]u32,
};

pub const PowerModeError = error{
    NoWakeSourceEnabled,
    Cpu1NotQuiesced,
    SdramSelfRefreshEnterTimeout,
    SdramSelfRefreshExitTimeout,
};

/// Compose a legal RA8P1 `DPSBYCR` value preserving `DCSSMODE[3:2] != 00b`
/// (HUM Ch 11.2.20 prohibits `DCSSMODE == 00b`; bit 7 is reserved 0).
pub fn sanitizeDpsbycr(current: u8, iokeep: bool) u8 {
    var dcss = current & dpsbycr_dcssmode_mask;
    if (dcss == 0) dcss = dpsbycr_dcssmode_128us;
    const preserved = current & ~@as(u8, dpsbycr_iokeep | dpsbycr_dcssmode_mask | 0x80);
    return preserved | dcss | (if (iokeep) dpsbycr_iokeep else 0);
}

/// Switch RA8P1 internal buck DCDC to LDO prior to Software Standby or Deep Software Standby
/// (`RA8FW-A-29` Finding 6: on-chip DCDC is not supported in standby modes).
/// Returns the prior `DCDCCTL` value if DCDC was enabled so Software Standby wake can restore it.
pub fn switchDcdcToLdo(mmio: hal_mmio.MmioBus, keep_lcboost: bool) ?u8 {
    const cur = mmio.read8(sysc_base + off_dcdcctl);
    if ((cur & dcdcctl_dcdcon) == 0) return null;
    mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
    mmio.write8(sysc_base + off_dcdcctl, if (keep_lcboost) dcdcctl_lcboost else 0x00);
    mmio.write16(sysc_base + off_prcr, prcr_lock_all);
    mmio.barrier();
    return cur;
}

/// Restore internal buck DCDC after waking from Software Standby if it was active before sleep.
pub fn restoreDcdcFromLdo(mmio: hal_mmio.MmioBus, prior_dcdcctl: ?u8) void {
    const saved = prior_dcdcctl orelse return;
    mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
    mmio.write8(sysc_base + off_dcdcctl, saved);
    mmio.write16(sysc_base + off_prcr, prcr_lock_all);
    mmio.barrier();
}

/// Check shared IPC mailbox (`0x2218_0000`) & `CPU1WAITCR` (`0x4000_F054`) to confirm CPU1
/// (Cortex-M33) is either not yet released, held in `CPUWAIT`, or has acknowledged quiesce
/// (`cpu1_ready == 0`) before CPU0 gates `MSTPCRA..E`.
pub fn isCpu1IpcQuiesced(mmio: hal_mmio.MmioBus) bool {
    if ((mmio.read8(cpu_ctrl_base + off_cpu1_waitcr) & waitcr_cpuwait) != 0) return true;
    const base = ipc_layout.mailbox_header.base;
    const ack = mmio.read32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_magic_ack"));
    if (ack != ipc_layout.mailbox_magic) return true;
    const ready_word = mmio.read32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"));
    const cpu1_ready: u16 = @truncate(ready_word);
    return cpu1_ready == 0;
}

/// Quiesce an idle CPU1 (when audio is inactive) by parking `CPU1WAITCR.CPUWAIT=1` and
/// clearing `cpu1_ready` in the IPC mailbox. Returns `true` if CPU1 was actively running
/// and should be resumed on Software Standby wake.
pub fn quiesceCpu1ForStandby(mmio: hal_mmio.MmioBus) bool {
    if (isCpu1IpcQuiesced(mmio)) return false;
    const base = ipc_layout.mailbox_header.base;
    mmio.write8(cpu_ctrl_base + off_cpu1_waitcr, waitcr_cpuwait);
    const ready_word = mmio.read32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"));
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"), ready_word & 0xFFFF_0000);
    mmio.barrier();
    return true;
}

/// Resume CPU1 after Software Standby wake if it was quiesced by `quiesceCpu1ForStandby`.
pub fn resumeCpu1FromStandby(mmio: hal_mmio.MmioBus) void {
    const base = ipc_layout.mailbox_header.base;
    const ready_word = mmio.read32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"));
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"), (ready_word & 0xFFFF_0000) | 1);
    mmio.write8(cpu_ctrl_base + off_cpu1_waitcr, 0);
    mmio.barrier();
}

pub const WaitFn = *const fn () void;

pub fn defaultWfi() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

pub fn saveMstp(mmio: hal_mmio.MmioBus) MstpSnapshot {
    var snap: MstpSnapshot = .{ .regs = @splat(0) };
    for (0..mstp_reg_count) |i| {
        snap.regs[i] = mmio.read32(mstp_base + i * 4);
    }
    return snap;
}

/// Gate off non-essential peripherals while preserving `MSTPCRA` bits 0..3 (SRAM0..3 = 0).
/// Refuses to gate clocks unless CPU1 (M33 audio core) is IPC-quiesced first.
pub fn quiesceMstp(mmio: hal_mmio.MmioBus, keep_running_masks: [mstp_reg_count]u32) PowerModeError!void {
    if (!isCpu1IpcQuiesced(mmio)) return error.Cpu1NotQuiesced;
    for (0..mstp_reg_count) |i| {
        var val: u32 = ~keep_running_masks[i];
        if (i == 0) val &= ~mstpcra_sram_running_mask;
        mmio.write32(mstp_base + i * 4, val);
    }
    mmio.barrier();
}

/// Restore saved `MSTPCRA..E` values while always guaranteeing ECC SRAM0..3 remain running.
pub fn restoreMstp(mmio: hal_mmio.MmioBus, snap: MstpSnapshot) void {
    for (0..mstp_reg_count) |i| {
        var val = snap.regs[i];
        if (i == 0) val &= ~mstpcra_sram_running_mask;
        mmio.write32(mstp_base + i * 4, val);
    }
    mmio.barrier();
}

/// Disable SDRAM auto-refresh (`SDRFEN = 0`) before entering self-refresh (`SDSELF = 1`).
pub fn enterSdramSelfRefresh(mmio: hal_mmio.MmioBus, poll_limit: u32) PowerModeError!void {
    const base = sdram_ospi_init.sdramc.base;
    mmio.write8(base + sdram_ospi_init.sdramc.off_sdrfen, 0x00);
    mmio.write8(base + sdram_ospi_init.sdramc.off_sdself, 0x01);
    for (0..poll_limit) |_| {
        if ((mmio.read8(base + sdram_ospi_init.sdramc.off_sdsr) & 0x10) != 0) return;
    }
    return error.SdramSelfRefreshEnterTimeout;
}

/// Exit SDRAM self-refresh (`SDSELF = 0`) and re-enable auto-refresh (`SDRFEN = 1`) once idle.
pub fn exitSdramSelfRefresh(mmio: hal_mmio.MmioBus, poll_limit: u32) PowerModeError!void {
    const base = sdram_ospi_init.sdramc.base;
    mmio.write8(base + sdram_ospi_init.sdramc.off_sdself, 0x00);
    for (0..poll_limit) |_| {
        if ((mmio.read8(base + sdram_ospi_init.sdramc.off_sdsr) & 0x10) == 0) {
            mmio.write8(base + sdram_ospi_init.sdramc.off_sdrfen, sdram_ospi_init.sdramc.kick);
            mmio.barrier();
            return;
        }
    }
    return error.SdramSelfRefreshExitTimeout;
}

/// Pause Cortex-M85 SysTick (`ENABLE | TICKINT = 0`) before Standby WFI so 100 Hz ticks
/// never prematurely abort Software/Deep Standby, returning prior `SYST_CSR`.
pub fn pauseSysTick(mmio: hal_mmio.MmioBus) u32 {
    const csr = mmio.read32(systick_csr_addr);
    const mask = systick_csr_enable | systick_csr_tickint;
    if ((csr & mask) != 0) {
        mmio.write32(systick_csr_addr, csr & ~mask);
        mmio.barrier();
    }
    return csr;
}

/// Restore prior Cortex-M85 `SYST_CSR` after waking from low-power Standby.
pub fn restoreSysTick(mmio: hal_mmio.MmioBus, prior_csr: u32) void {
    const mask = systick_csr_enable | systick_csr_tickint;
    if ((prior_csr & mask) != 0) {
        mmio.write32(systick_csr_addr, prior_csr);
        mmio.barrier();
    }
}

pub const TransitionOptions = struct {
    poll_limit: u32 = 10_000,
    /// Peripheral bits kept un-stopped in Software Standby (0 = stop all non-SRAM).
    standby_mstp_keep: [mstp_reg_count]u32 = @splat(0),
    /// Deep Software Standby tier (`LPSCR.LPMD = 0x8/0x9/0xA`).
    deep_standby_tier: DeepStandbyTier = .deep_1,
    /// Optional extra `DSLPWUPIRQEN0..2` bits OR'd with the external IRQ wake mask.
    extra_dslpwupirqen: [3]u32 = @splat(0),
    /// When true (caller confirmed audio is idle), automatically quiesce CPU1 via `CPU1WAITCR`
    /// before entering Software/Deep Standby and resume it on Software Standby wake.
    quiesce_cpu1_if_idle: bool = false,
    /// Pause SysTick before Standby WFI and restore on wake (prevents 100 Hz standby aborts).
    pause_systick: bool = true,
    /// Optional SysTick pause during normal `.sleep` WFI (false by default for tick-driven wake).
    pause_systick_in_sleep: bool = false,
    /// Injectable WFI hook for deterministic host unit tests.
    wait_fn: WaitFn = defaultWfi,
};

/// Enter and cleanly exit an RA8P1 low-power mode according to `PolicyWakeMask`.
pub fn enterLowPower(
    mmio: hal_mmio.MmioBus,
    mode: HardwareSleepMode,
    mask: PolicyWakeMask,
    opts: TransitionOptions,
) PowerModeError!WakeRouting {
    var routing = WakeRouting.fromPolicyMask(mask, mode);
    for (0..3) |i| {
        routing.dslpwupirqen[i] |= opts.extra_dslpwupirqen[i];
    }
    if (mode != .sleep and routing.wupen0 == 0 and routing.wupen1 == 0) {
        return error.NoWakeSourceEnabled;
    }

    switch (mode) {
        .sleep => {
            const saved_systick = if (opts.pause_systick_in_sleep) pauseSysTick(mmio) else 0;
            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr & ~scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();
            if (opts.pause_systick_in_sleep) restoreSysTick(mmio, saved_systick);
            return routing;
        },
        .software_standby => {
            const halted_cpu1 = if (opts.quiesce_cpu1_if_idle) quiesceCpu1ForStandby(mmio) else false;
            errdefer if (halted_cpu1) resumeCpu1FromStandby(mmio);
            if (!isCpu1IpcQuiesced(mmio)) return error.Cpu1NotQuiesced;
            const saved_dcdc = switchDcdcToLdo(mmio, false);
            errdefer restoreDcdcFromLdo(mmio, saved_dcdc);
            try enterSdramSelfRefresh(mmio, opts.poll_limit);
            const saved_mstp = saveMstp(mmio);
            try quiesceMstp(mmio, opts.standby_mstp_keep);

            mmio.write32(icu_base + off_wupen0, routing.wupen0);
            mmio.write32(icu_base + off_wupen1, routing.wupen1);
            for (off_dslpwupirqen, 0..) |off, i| {
                mmio.write32(icu_base + off, routing.dslpwupirqen[i]);
            }

            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            const cur_dpsbycr = mmio.read8(sysc_base + off_dpsbycr);
            mmio.write8(sysc_base + off_sbycr, sbycr_ope);
            mmio.write8(sysc_base + off_dpsbycr, sanitizeDpsbycr(cur_dpsbycr, false));
            mmio.write8(sysc_base + off_lpscr, lpscr_lpmd_sw_standby);
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);

            const saved_systick = if (opts.pause_systick) pauseSysTick(mmio) else 0;
            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr | scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();

            // Wake sequence: clear SLEEPDEEP and LPSCR.LPMD, restore MSTPCR, exit SDRAM self-refresh.
            mmio.write32(scb_scr_addr, scr & ~scr_sleepdeep);
            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            mmio.write8(sysc_base + off_lpscr, lpscr_lpmd_normal);
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);
            restoreMstp(mmio, saved_mstp);
            restoreDcdcFromLdo(mmio, saved_dcdc);
            if (opts.pause_systick) restoreSysTick(mmio, saved_systick);
            try exitSdramSelfRefresh(mmio, opts.poll_limit);
            if (halted_cpu1) resumeCpu1FromStandby(mmio);
            return routing;
        },
        .deep_software_standby => {
            const halted_cpu1 = if (opts.quiesce_cpu1_if_idle) quiesceCpu1ForStandby(mmio) else false;
            errdefer if (halted_cpu1) resumeCpu1FromStandby(mmio);
            if (!isCpu1IpcQuiesced(mmio)) return error.Cpu1NotQuiesced;
            const saved_dcdc = switchDcdcToLdo(mmio, false);
            errdefer restoreDcdcFromLdo(mmio, saved_dcdc);
            try enterSdramSelfRefresh(mmio, opts.poll_limit);
            try quiesceMstp(mmio, @splat(0));

            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            // 1. Arm DPSIER0..5 first.
            for (0..off_dpsier.len) |i| {
                mmio.write8(sysc_base + off_dpsier[i], routing.dpsier[i]);
            }
            // 2. Wait >= 6 PCLKB cycles after modifying DPSIER before clearing DPSIFR (HUM p.464).
            for (0..dpsier_to_dpsifr_pclkb_reads) |_| {
                _ = mmio.read8(sysc_base + off_dpsier[0]);
            }
            mmio.barrier();
            // 3. Read-then-zero DPSIFR0..5 after settle delay.
            for (0..off_dpsifr.len) |i| {
                _ = mmio.read8(sysc_base + off_dpsifr[i]);
                mmio.write8(sysc_base + off_dpsifr[i], 0);
            }
            const cur_dpsbycr = mmio.read8(sysc_base + off_dpsbycr);
            mmio.write8(sysc_base + off_sbycr, sbycr_ope);
            mmio.write8(sysc_base + off_dpsbycr, sanitizeDpsbycr(cur_dpsbycr, true));
            mmio.write8(sysc_base + off_lpscr, @backingInt(opts.deep_standby_tier));
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);

            if (opts.pause_systick) _ = pauseSysTick(mmio);
            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr | scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();
            return routing;
        },
    }
}

const FakeLpmHw = struct {
    scr: u32 = 0,
    sbycr: u8 = 0,
    dpsbycr: u8 = dpsbycr_reset_val,
    lpscr: u8 = 0,
    dpsier: [6]u8 = @splat(0),
    dpsifr: [6]u8 = @splat(0xFF),
    dpsier_writes_before_first_dpsifr_clear: usize = 0,
    pclkb_reads_between_dpsier_and_dpsifr: usize = 0,
    saw_first_dpsifr_clear: bool = false,
    dpsier_write_count: usize = 0,
    rstsr_touched: bool = false,
    wupen0: u32 = 0,
    wupen1: u32 = 0,
    dslpwupirqen: [3]u32 = @splat(0),
    prcr: u16 = prcr_lock_all,
    mstp: [mstp_reg_count]u32 = .{ 0xFFFF_FF00, 0x1234_5678, 0xAAAA_5555, 0x00FF_00FF, 0x0F0F_0F0F },
    sdrfen: u8 = sdram_ospi_init.sdramc.kick,
    sdrfen_zero_before_sdself: bool = true,
    sdself: u8 = 0,
    sdsr: u8 = 0,
    cpu1_magic_ack: u32 = 0,
    cpu1_ready: u16 = 0,
    fail_srf_enter: bool = false,
    fail_srf_exit: bool = false,
    wfi_seen_srf_active: bool = false,
    wfi_seen_sleepdeep: bool = false,
    wfi_seen_lpscr: u8 = 0,
    wfi_count: usize = 0,

    fn bus(self: *FakeLpmHw) hal_mmio.MmioBus {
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
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdsr) return self.sdsr;
        if (addr == sysc_base + off_dpsbycr) return self.dpsbycr;
        if (addr == sysc_base + off_dpsier[0]) {
            if (self.dpsier_write_count == off_dpsier.len and !self.saw_first_dpsifr_clear) {
                self.pclkb_reads_between_dpsier_and_dpsifr += 1;
            }
            return self.dpsier[0];
        }
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdrfen) {
            self.sdrfen = val;
            return;
        }
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdself) {
            if (val != 0 and self.sdrfen != 0) self.sdrfen_zero_before_sdself = false;
            self.sdself = val;
            if (val != 0 and !self.fail_srf_enter) self.sdsr |= 0x10;
            if (val == 0 and !self.fail_srf_exit) self.sdsr &= ~@as(u8, 0x10);
            return;
        }
        if (addr >= sysc_base and addr < sysc_base + 0x1000) {
            const off = addr - sysc_base;
            if (off == 0xA40 or off == 0xA44 or off == 0xA48) self.rstsr_touched = true;
            if (off == off_sbycr) self.sbycr = val;
            if (off == off_dpsbycr) self.dpsbycr = val;
            if (off == off_lpscr) self.lpscr = val;
            for (off_dpsier, 0..) |doff, i| {
                if (off == doff) {
                    self.dpsier[i] = val;
                    self.dpsier_write_count += 1;
                }
            }
            for (off_dpsifr, 0..) |foff, i| {
                if (off == foff) {
                    if (!self.saw_first_dpsifr_clear) {
                        self.saw_first_dpsifr_clear = true;
                        self.dpsier_writes_before_first_dpsifr_clear = self.dpsier_write_count;
                    }
                    self.dpsifr[i] = val;
                }
            }
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sysc_base + off_prcr) self.prcr = val;
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == scb_scr_addr) return self.scr;
        if (addr == ipc_layout.mailbox_header.base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_magic_ack")) {
            return self.cpu1_magic_ack;
        }
        if (addr == ipc_layout.mailbox_header.base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready")) {
            return self.cpu1_ready;
        }
        if (addr >= mstp_base and addr < mstp_base + mstp_reg_count * 4) {
            return self.mstp[(addr - mstp_base) / 4];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == scb_scr_addr) self.scr = val;
        if (addr == icu_base + off_wupen0) self.wupen0 = val;
        if (addr == icu_base + off_wupen1) self.wupen1 = val;
        for (off_dslpwupirqen, 0..) |doff, i| {
            if (addr == icu_base + doff) self.dslpwupirqen[i] = val;
        }
        if (addr >= mstp_base and addr < mstp_base + mstp_reg_count * 4) {
            self.mstp[(addr - mstp_base) / 4] = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

var test_hw_ptr: ?*FakeLpmHw = null;
fn testWfiHook() void {
    if (test_hw_ptr) |hw| {
        hw.wfi_count += 1;
        hw.wfi_seen_srf_active = (hw.sdsr & 0x10) != 0;
        hw.wfi_seen_sleepdeep = (hw.scr & scr_sleepdeep) != 0;
        hw.wfi_seen_lpscr = hw.lpscr;
    }
}

test "software standby uses RA8P1 LPSCR=0x5, SDRFEN bracket, WUPEN0/1, DSLPWUPIRQEN, and preserves DCSSMODE" {
    var hw: FakeLpmHw = .{};
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    const orig_mstp = hw.mstp;
    const routing = try enterLowPower(hw.bus(), .software_standby, PolicyWakeMask.sleep_default, .{
        .poll_limit = 8,
        .wait_fn = testWfiHook,
    });
    try std.testing.expectEqual(@as(usize, 1), hw.wfi_count);
    try std.testing.expect(hw.wfi_seen_srf_active);
    try std.testing.expect(hw.wfi_seen_sleepdeep);
    try std.testing.expectEqual(lpscr_lpmd_sw_standby, hw.wfi_seen_lpscr);
    try std.testing.expect(hw.sdrfen_zero_before_sdself);
    try std.testing.expectEqual(sdram_ospi_init.sdramc.kick, hw.sdrfen);
    try std.testing.expect((hw.dpsbycr & dpsbycr_dcssmode_mask) != 0);
    try std.testing.expectEqual(@as(u8, 0), hw.dpsbycr & 0x80);
    try std.testing.expectEqual(@as(u8, 0), hw.sbycr & 0x80);
    // After wake: SLEEPDEEP and LPSCR cleared, SDRAM exited self-refresh, MSTPCR restored verbatim, PRCR locked.
    try std.testing.expectEqual(@as(u32, 0), hw.scr & scr_sleepdeep);
    try std.testing.expectEqual(lpscr_lpmd_normal, hw.lpscr);
    try std.testing.expectEqual(@as(u8, 0), hw.sdsr & 0x10);
    try std.testing.expectEqualSlices(u32, &orig_mstp, &hw.mstp);
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[0] & mstpcra_sram_running_mask);
    try std.testing.expectEqual(prcr_lock_all, hw.prcr);
    // RA8P1 WUPEN0/1 mapping: IRQ16..31 in WUPEN1[31:16], RTCALM in WUPEN0[24], USBHS in WUPEN0[26].
    try std.testing.expect((routing.wupen1 & (@as(u32, 1) << 29)) != 0); // POWER_BUTTON_N IRQ29
    try std.testing.expect((routing.wupen1 & (@as(u32, 1) << 20)) != 0); // COVER_INT_N IRQ20
    try std.testing.expect((routing.wupen1 & (@as(u32, 1) << 22)) != 0); // PD_B_INT_N IRQ22
    try std.testing.expect((routing.wupen0 & (@as(u32, 1) << 8)) != 0); // PD_INT_N IRQ8
    try std.testing.expect((routing.wupen0 & wupen0_rtc_alarm) != 0);
    try std.testing.expect((routing.wupen0 & wupen0_usbhs_vbus) != 0);
    try std.testing.expectEqual(@as(u32, 0), routing.wupen0 & (@as(u32, 1) << 29));
    try std.testing.expectEqual(routing.dslpwupirqen[0], hw.dslpwupirqen[0]);
    try std.testing.expect((hw.dslpwupirqen[0] & (@as(u32, 1) << 29)) != 0);
}

test "deep software standby uses DPSIER4/5=0xB40/0xB44, clears DPSIFR after >=6 PCLKB reads, and uses LPSCR" {
    var hw: FakeLpmHw = .{};
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    const pocket_mask: PolicyWakeMask = .{
        .power_button = true,
        .page_buttons = true,
        .touch = true,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };
    const routing = try enterLowPower(hw.bus(), .deep_software_standby, pocket_mask, .{
        .poll_limit = 8,
        .deep_standby_tier = .deep_2,
        .wait_fn = testWfiHook,
    });
    try std.testing.expect(!hw.rstsr_touched);
    try std.testing.expectEqual(lpscr_lpmd_deep_standby_2, hw.lpscr);
    try std.testing.expect((hw.dpsbycr & dpsbycr_iokeep) != 0);
    try std.testing.expect((hw.dpsbycr & dpsbycr_dcssmode_mask) != 0);
    try std.testing.expectEqual(@as(u8, 0), hw.dpsbycr & 0x80);
    // DPSIER0..5 must all be written BEFORE DPSIFR clear, separated by >= 6 PCLKB reads.
    try std.testing.expectEqual(@as(usize, 6), hw.dpsier_writes_before_first_dpsifr_clear);
    try std.testing.expect(hw.pclkb_reads_between_dpsier_and_dpsifr >= 6);
    for (hw.dpsifr) |f| try std.testing.expectEqual(@as(u8, 0), f);
    // Touch (IRQ6) and Page Prev/Next (IRQ25/24) MUST stay disabled in Deep Software Standby.
    try std.testing.expectEqual(@as(u8, 0), routing.dpsier[0] & (@as(u8, 1) << 6));
    try std.testing.expectEqual(@as(u8, 0), routing.dpsier[5] & ((@as(u8, 1) << 0) | (@as(u8, 1) << 1)));
    // Power button (IRQ29 -> DPSIER5 bit 5) and Hall cover (IRQ20 -> DPSIER4 bit 4) enabled.
    try std.testing.expect((hw.dpsier[5] & (@as(u8, 1) << 5)) != 0);
    try std.testing.expect((hw.dpsier[4] & (@as(u8, 1) << 4)) != 0);

    // Empty wake mask must fail closed instead of bricking the device in standby.
    const empty_mask: PolicyWakeMask = .{
        .power_button = false,
        .home_button = false,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = false,
        .rtc_alarm = false,
        .hall_cover = false,
    };
    try std.testing.expectError(
        error.NoWakeSourceEnabled,
        enterLowPower(hw.bus(), .software_standby, empty_mask, .{ .wait_fn = testWfiHook }),
    );
}

test "power_modes requires CPU1 IPC quiesce before quiesceMstp or standby entry" {
    var hw: FakeLpmHw = .{
        .cpu1_magic_ack = ipc_layout.mailbox_magic,
        .cpu1_ready = 1,
    };
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    const orig_mstp = hw.mstp;
    try std.testing.expect(!isCpu1IpcQuiesced(hw.bus()));
    try std.testing.expectError(error.Cpu1NotQuiesced, quiesceMstp(hw.bus(), @splat(0)));
    try std.testing.expectError(
        error.Cpu1NotQuiesced,
        enterLowPower(hw.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .wait_fn = testWfiHook }),
    );
    try std.testing.expectEqualSlices(u32, &orig_mstp, &hw.mstp);
    try std.testing.expectEqual(@as(usize, 0), hw.wfi_count);

    // Once CPU1 clears cpu1_ready = 0, quiesceMstp and standby succeed.
    hw.cpu1_ready = 0;
    try std.testing.expect(isCpu1IpcQuiesced(hw.bus()));
    try quiesceMstp(hw.bus(), @splat(0));
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[0] & mstpcra_sram_running_mask);
}

test "power_modes fault injection: SDRAM self-refresh timeouts, pocket-only deep sleep rejection, and LPSCR cleanup" {
    var hw: FakeLpmHw = .{ .fail_srf_enter = true };
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    // SDRAM self-refresh entry failure aborts before touching SBYCR/LPSCR/WFI.
    try std.testing.expectError(
        error.SdramSelfRefreshEnterTimeout,
        enterLowPower(hw.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );
    try std.testing.expectEqual(@as(usize, 0), hw.wfi_count);
    try std.testing.expectEqual(@as(u8, 0), hw.lpscr);

    // SDRAM self-refresh exit timeout propagates cleanly after wake with LPSCR cleared.
    var hw_exit: FakeLpmHw = .{ .fail_srf_exit = true };
    test_hw_ptr = &hw_exit;
    try std.testing.expectError(
        error.SdramSelfRefreshExitTimeout,
        enterLowPower(hw_exit.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );
    try std.testing.expectEqual(lpscr_lpmd_normal, hw_exit.lpscr);
    try std.testing.expectEqual(prcr_lock_all, hw_exit.prcr);

    // Deep Software Standby with ONLY touch + page buttons suppressed -> NoWakeSourceEnabled.
    const pocket_only: PolicyWakeMask = .{
        .power_button = false,
        .home_button = false,
        .page_buttons = true,
        .touch = true,
        .usb_vbus = false,
        .rtc_alarm = false,
        .hall_cover = false,
    };
    try std.testing.expectError(
        error.NoWakeSourceEnabled,
        enterLowPower(hw.bus(), .deep_software_standby, pocket_only, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );

    // Light .sleep mode succeeds even with empty wake mask and forces SLEEPDEEP=0.
    var hw_sleep: FakeLpmHw = .{ .scr = scr_sleepdeep };
    test_hw_ptr = &hw_sleep;
    _ = try enterLowPower(hw_sleep.bus(), .sleep, .{ .power_button = false, .usb_vbus = false, .rtc_alarm = false, .hall_cover = false }, .{ .wait_fn = testWfiHook });
    try std.testing.expectEqual(@as(usize, 1), hw_sleep.wfi_count);
    try std.testing.expect(!hw_sleep.wfi_seen_sleepdeep);

    // restoreMstp always guarantees ECC SRAM0..3 bits (0..3) remain 0 (running).
    restoreMstp(hw_sleep.bus(), .{ .regs = .{ 0xFFFF_FFFF, 0, 0, 0, 0 } });
    try std.testing.expectEqual(@as(u32, 0), hw_sleep.mstp[0] & mstpcra_sram_running_mask);

    // sanitizeDpsbycr never emits prohibited DCSSMODE == 00b or reserved bit 7.
    try std.testing.expectEqual(@as(u8, dpsbycr_dcssmode_128us), sanitizeDpsbycr(0x80, false));
    try std.testing.expectEqual(@as(u8, dpsbycr_iokeep | dpsbycr_dcssmode_256us), sanitizeDpsbycr(dpsbycr_dcssmode_256us, true));
}

test "WakeRouting.enableSignalIrqDs ignores null or out-of-range irq_channel safely" {
    var r: WakeRouting = .{};
    const no_irq: gpio.Signal = .{
        .name = "SYNTH_NO_IRQ",
        .port = gpio.PortId.init(0, 0),
        .ball = gpio.Ball.init('A', 1),
        .active = .active_low,
        .irq_channel = null,
    };
    const oob_irq: gpio.Signal = .{
        .name = "SYNTH_OOB_IRQ",
        .port = gpio.PortId.init(0, 1),
        .ball = gpio.Ball.init('A', 2),
        .active = .active_low,
        .irq_channel = 32,
    };
    r.enableSignalIrqDs(no_irq);
    r.enableSignalIrqDs(oob_irq);
    try std.testing.expectEqual(@as(u32, 0), r.wupen0);
    try std.testing.expectEqual(@as(u32, 0), r.wupen1);
    for (r.dpsier) |b| try std.testing.expectEqual(@as(u8, 0), b);

    r.enableSignalIrqDs(gpio.buttons.power_button_n);
    try std.testing.expectEqual(@as(u32, 0), r.wupen0);
    try std.testing.expectEqual(@as(u32, 1) << 29, r.wupen1);
    try std.testing.expectEqual(@as(u8, 1) << 5, r.dpsier[5]);
}

test "power_modes switches DCDC->LDO before standby and supports idle CPU1 quiesce/resume handshake" {
    const DcdcCpu1Mock = struct {
        dcdcctl: u8 = 0x13, // DCDC active with OCP
        dcdc_at_wfi: u8 = 0xFF,
        cpu1_waitcr: u8 = 0,
        cpu1_magic_ack: u32 = ipc_layout.mailbox_magic,
        cpu1_ready: u32 = 1,
        sdsr: u8 = 0,
        prcr: u16 = prcr_lock_all,
        var active: ?*@This() = null;
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn onWfi() void {
            if (active) |s| s.dcdc_at_wfi = s.dcdcctl;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == sysc_base + off_dcdcctl) return s.dcdcctl;
            if (addr == cpu_ctrl_base + off_cpu1_waitcr) return s.cpu1_waitcr;
            if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdsr) return s.sdsr;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == sysc_base + off_dcdcctl and (s.prcr & 0x0002) != 0) s.dcdcctl = val;
            if (addr == cpu_ctrl_base + off_cpu1_waitcr) s.cpu1_waitcr = val;
            if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdself) {
                s.sdsr = if (val != 0) 0x10 else 0x00;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == sysc_base + off_prcr) s.prcr = val;
        }
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const mb = ipc_layout.mailbox_header.base;
            if (addr == mb + @offsetOf(ipc_layout.MailboxHeader, "cpu1_magic_ack")) return s.cpu1_magic_ack;
            if (addr == mb + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready")) return s.cpu1_ready;
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const mb = ipc_layout.mailbox_header.base;
            if (addr == mb + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready")) s.cpu1_ready = val;
        }
        fn bar(_: *anyopaque) void {}
    };

    var mock: DcdcCpu1Mock = .{};
    DcdcCpu1Mock.active = &mock;
    defer DcdcCpu1Mock.active = null;

    // Without quiesce_cpu1_if_idle, active CPU1 blocks standby.
    try std.testing.expectError(
        error.Cpu1NotQuiesced,
        enterLowPower(mock.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .wait_fn = DcdcCpu1Mock.onWfi }),
    );
    // With quiesce_cpu1_if_idle, CPU1 is halted for standby, DCDC switches to LDO at WFI, and both restore on wake.
    _ = try enterLowPower(mock.bus(), .software_standby, PolicyWakeMask.sleep_default, .{
        .quiesce_cpu1_if_idle = true,
        .wait_fn = DcdcCpu1Mock.onWfi,
    });
    try std.testing.expectEqual(@as(u8, 0x00), mock.dcdc_at_wfi);
    try std.testing.expectEqual(@as(u8, 0x13), mock.dcdcctl);
    try std.testing.expectEqual(@as(u8, 0), mock.cpu1_waitcr);
    try std.testing.expectEqual(@as(u32, 1), mock.cpu1_ready);
}

test "power_modes pauses SysTick before Software Standby WFI and restores exact SYST_CSR on wake" {
    const SysTickMock = struct {
        systick_csr: u32 = 0x0000_0007, // CLKSOURCE | TICKINT | ENABLE
        csr_at_wfi: u32 = 0xFFFF_FFFF,
        sdsr: u8 = 0,
        var active: ?*@This() = null;
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn onWfi() void {
            if (active) |s| s.csr_at_wfi = s.systick_csr;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdsr) return s.sdsr;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdself) {
                s.sdsr = if (val != 0) 0x10 else 0x00;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == systick_csr_addr) return s.systick_csr;
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == systick_csr_addr) s.systick_csr = val;
        }
        fn bar(_: *anyopaque) void {}
    };

    var mk: SysTickMock = .{};
    SysTickMock.active = &mk;
    defer SysTickMock.active = null;

    _ = try enterLowPower(mk.bus(), .software_standby, PolicyWakeMask.sleep_default, .{
        .wait_fn = SysTickMock.onWfi,
    });
    // At WFI, ENABLE & TICKINT must be cleared; after wake, original 0x7 is restored.
    try std.testing.expectEqual(@as(u32, 0), mk.csr_at_wfi & (systick_csr_enable | systick_csr_tickint));
    try std.testing.expectEqual(@as(u32, 0x0000_0007), mk.systick_csr);
}
