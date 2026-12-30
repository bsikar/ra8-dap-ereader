//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Unified zero-heap RA8P1 board initialization orchestrator for Cortex-M85
//! (`initCpu0Board`) and Cortex-M33 (`initCpu1Board`), tying together startup,
//! clocks, SDRAM/OSPI0, DMA contracts, LPM wake, PMSAv8 MPU, 10-step bringup,
//! boot selftest, and freestanding BSP handles. Preserves `VBTBKR` and `NOINIT_CRASHLOG`.

const std = @import("std");
const board_selftest = @import("board_selftest.zig");
const bringup = @import("bringup.zig");
const bsp_bindings = @import("bsp_bindings.zig");
const clock_tree_hw = @import("clock_tree_hw.zig");
const clocks = @import("clocks.zig");
const dma_channels = @import("dma_channels.zig");
const epd_port9_driver = @import("epd_port9_driver.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");
const linker_contract = @import("linker_contract.zig");
const mcu = @import("mcu.zig");
const memory_map = @import("memory_map.zig");
const pinmux = @import("pinmux.zig");
const power_modes = @import("power_modes.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");
const startup = @import("startup.zig");

/// Canonical RA8P1 `R_SYSTEM` reset-status and VBATT backup register offsets
/// matching Renesas RA8P1 HUM Ch 6.2 & Ch 12 (`ra8_hal` `reset.zig` & `bkup.zig`).
pub const sysc_regs = struct {
    pub const base: usize = power_modes.sysc_base;
    pub const off_rstsr1: usize = 0x0C0;
    pub const off_rstsr0: usize = 0xA40;
    pub const off_rstsr2: usize = 0xA44;
    pub const off_rstsr3: usize = 0xA48;
    /// RA8P1 HUM Ch 11.2.32-33: DPSIFR0..3 (0xA18..0xA24) + DPSIFR4/5 (0xB48/0xB4C).
    pub const off_dpsifr: [6]usize = .{ 0xA18, 0xA1C, 0xA20, 0xA24, 0xB48, 0xB4C };
    pub const off_vbtber: usize = 0xC40;
    /// Single-sourced from `hal_mmio.port_io` (`VBTICTLR` @ `0x4001_EC4C`).
    pub const off_vbtictlr: usize = hal_mmio.port_io.sysc_vbtictlr_addr - power_modes.sysc_base;
    pub const off_vbtbkr0: usize = 0xD00;

    pub const vbtber_vbae: u8 = 0x08;
    pub const vbtictlr_vch_mask: u8 = hal_mmio.port_io.vbtictlr_vch0_2_mask;
    pub const rstsr0_porf: u8 = 0x01;
    pub const rstsr0_dpsrstf: u8 = 0x80;
    pub const rstsr2_cwsf: u8 = 0x01;
    /// Watchdog, bus, lockup, or ECC fault reset bits in `RSTSR1`.
    pub const rstsr1_fault_mask: u32 = 0x0002_0433;
};

/// Canonical RA8P1 `CPU_CTRL` block for CPU0 releasing/halting CPU1 (Cortex-M33).
/// Matches Renesas RA8P1 HUM Ch 2.9.1 (`ra8_hal` `dual_core.zig`).
pub const cpu_ctrl = struct {
    pub const base: usize = 0x4000_F000;
    pub const off_cpu1_initvtor: usize = 0x044;
    pub const off_cpu1_waitcr: usize = 0x054;
    pub const off_cpu1_actcsr: usize = 0x064;

    pub const waitcr_cpuwait: u8 = 1 << 0;
    pub const actcsr_actreq: u16 = 1 << 0;
    pub const actcsr_act: u16 = 1 << 7;
    pub const actcsr_key_actreq: u16 = (0xA5 << 8) | actcsr_actreq;
};

/// Magic `"RA8B"` (`0x5241_3842`) and schema version for persistent `VBTBKR` boot state.
pub const vbtbkr_magic: u32 = 0x5241_3842;
pub const vbtbkr_version: u16 = 1;
pub const default_crash_loop_threshold: u16 = 3;

pub const BootMode = enum(u8) {
    cold_boot = 0,
    warm_wake_standby = 1,
    warm_wake_deep_standby = 2,
    crash_loop_safe_mode = 3,
};

/// Raw RA8P1 reset-status and deep-standby wake flags (`DPSIFR0..5`) captured before clearing.
pub const ResetSnapshot = struct {
    rstsr0: u8 = 0,
    rstsr1: u32 = 0,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    dpsifr: [6]u8 = @splat(0),

    pub fn packedWakeFlags(self: ResetSnapshot) u32 {
        return @as(u32, self.dpsifr[0]) | (@as(u32, self.dpsifr[1]) << 8) | (@as(u32, self.dpsifr[2]) << 16) | (@as(u32, self.dpsifr[3]) << 24);
    }
    /// Pack `DPSIFR4` (IRQ16..23) and `DPSIFR5` (IRQ24..31, incl. Cover IRQ20 & Power Button IRQ29).
    pub fn packedHighWakeFlags(self: ResetSnapshot) u16 {
        return @as(u16, self.dpsifr[4]) | (@as(u16, self.dpsifr[5]) << 8);
    }
    pub fn packedAllWakeFlags(self: ResetSnapshot) u64 {
        return @as(u64, self.packedWakeFlags()) | (@as(u64, self.packedHighWakeFlags()) << 32);
    }
    pub fn isDeepStandbyWake(self: ResetSnapshot) bool {
        return (self.rstsr0 & sysc_regs.rstsr0_dpsrstf) != 0;
    }
    pub fn isWarmReset(self: ResetSnapshot) bool {
        return (self.rstsr2 & sysc_regs.rstsr2_cwsf) != 0 and (self.rstsr0 & sysc_regs.rstsr0_porf) == 0;
    }
    pub fn hasFaultReset(self: ResetSnapshot) bool {
        return (self.rstsr1 & sysc_regs.rstsr1_fault_mask) != 0;
    }
};

/// CRC-32 protected boot control record persisted in `VBTBKR[0..23]` (6 x `u32`).
/// Leaves `VBTBKR[24..127]` free for OS RTC/sleep state.
pub const BootControlBlock = extern struct {
    magic: u32 = vbtbkr_magic,
    version: u16 = vbtbkr_version,
    consecutive_crash_boots: u16 = 0,
    total_boots: u32 = 0,
    last_boot_mode: u8 = 0,
    safe_mode_latched: u8 = 0,
    reserved: u16 = 0,
    last_wake_flags: u32 = 0,
    crc32: u32 = 0,

    pub fn computeCrc(self: *const BootControlBlock) u32 {
        return std.hash.Crc32.hash(std.mem.asBytes(self)[0..@offsetOf(BootControlBlock, "crc32")]);
    }
    pub fn finalize(self: *BootControlBlock) void {
        self.magic = vbtbkr_magic;
        self.version = vbtbkr_version;
        self.crc32 = self.computeCrc();
    }
    pub fn isValid(self: *const BootControlBlock) bool {
        return self.magic == vbtbkr_magic and self.version == vbtbkr_version and self.crc32 == self.computeCrc();
    }
};

comptime {
    if (@sizeOf(BootControlBlock) != 24) @compileError("BootControlBlock must be 24 bytes (6 VBTBKR words)");
}

pub const SafeModeSkipMask = packed struct(u8) {
    epd_hv: bool = false,
    cpu1_m33: bool = false,
    selftest: bool = false,
    _reserved: u5 = 0,
};

pub const BoardInitError = error{
    StartupFailed,
    DmaContractFailed,
    MpuLoadFailed,
    RiicBindingFailed,
    SciBindingFailed,
    Cpu1AudioClockFailed,
    Cpu1MailboxMagicMissing,
};

/// Optional board-level probe hooks for external I2C/PMIC/fuel-gauge/thermal checks
/// during `bringup.Sequencer`. Default no-op hooks return `.ok` so bringup runs
/// cleanly on minimal boards while allowing full driver or fault-injection wiring.
pub const PlatformProbes = struct {
    ptr: ?*anyopaque = null,
    probeI2cAndIsolators: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    probePdChargerProxy: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    checkFuelGaugePor: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus, min_vbat_mv: u16) bringup.StepOutcome = null,
    checkThermalGate: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus, max_temp_c: i16) bringup.StepOutcome = null,
    initEpdHv: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    onSafeHalt: ?*const fn (ctx: ?*anyopaque, step: bringup.Step, code: bringup.FaultCode) void = null,
};

pub const Cpu0InitConfig = struct {
    core_config: startup.BootConfig = startup.defaultCpu0Config(),
    clock_config: clock_tree_hw.Pll1Config = .{},
    sdram_vcc_mv: u16 = 3300,
    sdram_poll_limit: u32 = 1_000_000,
    ospi_read_cmd: u8 = sdram_ospi_init.nor_xip.cmd_fast_read_4b,
    ospi_addr_bytes: u8 = 4,
    ospi_enable_dtr: bool = false,
    ospi_require_jedec: bool = true,
    cpu1_vtor_addr: u32 = linker_contract.mram_cpu1_audio_dsp.base,
    cpu1_release_poll_limit: u32 = 1_000_000,
    epd_pwrgood_poll_limit: u32 = 200_000,
    epd_pwrgood_timeout_ms: u32 = 30,
    epd_vcom_mv: i16 = epd_port9_driver.default_vcom_mv,
    bringup_policy: bringup.Policy = .{},
    crash_loop_threshold: u16 = default_crash_loop_threshold,
    /// Caller hint when resuming directly from Software Standby WFI.
    warm_standby_resume: bool = false,
    /// Run non-destructive 7-check `board_selftest` on cold boot.
    run_selftest: bool = true,
    selftest_sdram_scratch_addr: usize = memory_map.sdram.base + 0x0010_0000,
    probes: PlatformProbes = .{},
    clock_ctx: ?*anyopaque = null,
    clock_now_ms: ?*const fn (ptr: *anyopaque) u64 = null,
    clock_delay_ms: ?*const fn (ptr: *anyopaque, ms: u32) void = null,
};

pub const Cpu1InitConfig = struct {
    core_config: startup.BootConfig = startup.defaultCpu1Config(),
    initial_mclk_family: clocks.audio_mclk.Family = .family_44k1,
    /// Require CPU0 to have written `ipc_layout.mailbox_magic` before CPU1 marks ready.
    require_cpu0_magic: bool = true,
};

/// Zero-heap CPU0 (Cortex-M85) hardware handles returned by `initCpu0Board`.
pub const Cpu0BoardHandles = struct {
    mmio: hal_mmio.MmioBus,
    boot_mode: BootMode,
    reset_info: ResetSnapshot,
    boot_control: BootControlBlock,
    prior_crash: ?startup.CrashRecord,
    bringup_phase: bringup.Phase,
    bringup_completed_mask: u16,
    fault_report: ?bringup.FaultReport,
    selftest: ?board_selftest.SelftestReport,
    skipped_in_safe_mode: SafeModeSkipMask,
    i2c_pwr: bsp_bindings.HardwareRiicBus,
    i2c_sens: bsp_bindings.HardwareRiicBus,
    i2c_cam: bsp_bindings.HardwareRiicBus,
    fl_cool_pwm: bsp_bindings.HardwareFrontlightPwm,
    fl_warm_pwm: bsp_bindings.HardwareFrontlightPwm,
    uart_esp32: bsp_bindings.HardwareSciUart,
    uart_bt: bsp_bindings.HardwareSciUart,
    power_kill_pin: bsp_bindings.HardwareGpioPin,
    clock: bsp_bindings.HardwareClock,

    pub fn isReady(self: *const Cpu0BoardHandles) bool {
        return self.bringup_phase == .running;
    }
    pub fn isSafeMode(self: *const Cpu0BoardHandles) bool {
        return self.boot_mode == .crash_loop_safe_mode;
    }
    /// Borrow `&self.i2c_pwr` to construct the `TPS25751` (`0x20`) -> `BQ25798` (`0x6B`) proxy.
    pub fn pdChargerProxy(self: *Cpu0BoardHandles) bsp_bindings.Tps25751ProxyI2cBus {
        return bsp_bindings.Tps25751ProxyI2cBus.init(&self.i2c_pwr);
    }
    /// Mark the current boot healthy in `VBTBKR`, resetting the crash-loop counter.
    pub fn confirmHealthy(self: *Cpu0BoardHandles) void {
        self.boot_control.consecutive_crash_boots = 0;
        self.boot_control.safe_mode_latched = 0;
        self.boot_control.finalize();
        writeBootControl(self.mmio, &self.boot_control);
    }
};

/// Zero-heap CPU1 (Cortex-M33) audio daemon handles returned by `initCpu1Board`.
pub const Cpu1BoardHandles = struct {
    mmio: hal_mmio.MmioBus,
    core_config: startup.BootConfig,
    mpu_loaded: bool,
    mailbox_magic_seen: u32,
    mclk_family: clocks.audio_mclk.Family,
    audio_muted: bool,
    dma_tx_channel: u8,
    mute_relay_pin: bsp_bindings.HardwareGpioPin,
    desk_en_pin: bsp_bindings.HardwareGpioPin,
    aux_en_pin: bsp_bindings.HardwareGpioPin,
    xu_clk_sel_pin: bsp_bindings.HardwareGpioPin,
    uart_bt: bsp_bindings.HardwareSciUart,
};

fn enableVbtbkrAccess(mmio: hal_mmio.MmioBus) void {
    const vbtber = mmio.read8(sysc_regs.base + sysc_regs.off_vbtber);
    if ((vbtber & sysc_regs.vbtber_vbae) == 0) {
        mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
        mmio.write8(sysc_regs.base + sysc_regs.off_vbtber, vbtber | sysc_regs.vbtber_vbae);
        mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
        mmio.barrier();
    }
}

/// Read and CRC-verify the persistent `BootControlBlock` from `VBTBKR[0..23]`.
pub fn readBootControl(mmio: hal_mmio.MmioBus) ?BootControlBlock {
    enableVbtbkrAccess(mmio);
    var rec: BootControlBlock = undefined;
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(&rec));
    for (words, 0..) |*w, i| {
        w.* = mmio.read32(sysc_regs.base + sysc_regs.off_vbtbkr0 + i * 4);
    }
    return if (rec.isValid()) rec else null;
}

/// Write a finalized `BootControlBlock` into `VBTBKR[0..23]` under `PRCR` protection.
pub fn writeBootControl(mmio: hal_mmio.MmioBus, rec: *const BootControlBlock) void {
    enableVbtbkrAccess(mmio);
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(rec));
    for (words, 0..) |w, i| {
        mmio.write32(sysc_regs.base + sysc_regs.off_vbtbkr0 + i * 4, w);
    }
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
    mmio.barrier();
}

/// Snapshot RA8P1 `RSTSR0..3` and `DPSIFR0..5` before clearing LPM wake flags.
pub fn readResetSnapshot(mmio: hal_mmio.MmioBus) ResetSnapshot {
    var snap: ResetSnapshot = .{
        .rstsr0 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr0),
        .rstsr1 = mmio.read32(sysc_regs.base + sysc_regs.off_rstsr1),
        .rstsr2 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr2),
        .rstsr3 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr3),
    };
    for (sysc_regs.off_dpsifr, 0..) |off, i| {
        snap.dpsifr[i] = mmio.read8(sysc_regs.base + off);
    }
    return snap;
}

fn clearLpmWakeState(mmio: hal_mmio.MmioBus, deep_wake: bool) void {
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
    mmio.write8(sysc_regs.base + power_modes.off_sbycr, 0x00);
    // RA8P1 selects standby via LPSCR.LPMD[3:0]; return it to Normal so the next WFI is a plain sleep.
    mmio.write8(sysc_regs.base + power_modes.off_lpscr, power_modes.lpscr_lpmd_normal);
    // Preserve DPSBYCR.DCSSMODE[3:2] while releasing the Deep Standby I/O latch (IOKEEP, bit 6).
    const dpsbycr = mmio.read8(sysc_regs.base + power_modes.off_dpsbycr);
    mmio.write8(sysc_regs.base + power_modes.off_dpsbycr, dpsbycr & ~power_modes.dpsbycr_iokeep);
    if (deep_wake) {
        for (sysc_regs.off_dpsifr) |off| {
            _ = mmio.read8(sysc_regs.base + off);
            mmio.write8(sysc_regs.base + off, 0x00);
        }
        const r0 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr0);
        mmio.write8(sysc_regs.base + sysc_regs.off_rstsr0, r0 & ~sysc_regs.rstsr0_dpsrstf);
    }
    mmio.write8(sysc_regs.base + sysc_regs.off_rstsr2, sysc_regs.rstsr2_cwsf);
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
    mmio.barrier();
}

pub const tp_power_settle_ms: u32 = 10;
pub const tmp1075_default_tlow_c: i8 = 65;
pub const tmp1075_default_thigh_c: i8 = 75;
pub const max17261_expected_dev_name: u16 = 0x4033;

/// Encode RA8P1 `PmnPFS` register value from a `pinmux.PinMuxEntry` (HUM Ch 20).
/// Encodes Rev 1.1 ECO assignments: `EPD_LEH` (`P110` `GTIOC9B`) & `EPD_OEH` (`PA07`
/// `GTIOC7A`) use `PSEL=0x03` (`PMR=1`), `INT_SD_*` (`PC00/PC02/PC03/PC04`) use `SCI7_C`
/// (`PSEL=0x05`), `AUDIO_THERM_ALERT_N` (`P805` `IRQ30`) & `AUDIO_ADC_INT_N` (`PC13`
/// `IRQ1`) set `ISEL=1`, `P408` (`VBUS_DET`) stays `ISEL=0`, and `POWER_KILL_N` (`P207`)
/// sets `NCODR=1`.
pub fn encodePinmuxPfs(entry: pinmux.PinMuxEntry) u32 {
    if (std.mem.startsWith(u8, entry.function, "AN0")) return 1 << 15; // ASEL=1, PMR=0, PDR=0
    const dscr: u32 = switch (entry.drive) {
        .medium, .open_drain => 1 << 10,
        .high => 3 << 10,
        else => 0,
    };
    const is_no_isel = (entry.port.bank == 0x4 and entry.port.pin == 8); // P408 USBHS_VBUS IRQ7 collision
    const isel: u32 = if (entry.irq != null and !is_no_isel) (1 << 14) else 0;
    if (entry.direction == .output_od) return (1 << 6) | (1 << 2) | (1 << 0) | dscr; // NCODR=1,PDR=1,PODR=1
    if (std.mem.eql(u8, entry.function, "GPIO_OUT")) return (1 << 2) | dscr;
    if (std.mem.eql(u8, entry.function, "GPIO_IN") or std.mem.startsWith(u8, entry.function, "IRQ")) {
        return isel | dscr;
    }
    const psel: u32 = switch (entry.subsystem) {
        .sdram => 0x0B,
        .nor => 0x1C,
        .internal_sd_nand => 0x05, // SCI7_C (odd SCI channel)
        .microsd => 0x15,
        .i2c_pwr, .i2c_sens, .camera => 0x07,
        .frontlight => 0x03,
        .usb, .usb_c_pd_wetport => 0x14,
        .epd => if (std.mem.startsWith(u8, entry.function, "GTIOC")) @as(u32, 0x03) else 0x19,
        .radio_esp32 => if (std.mem.startsWith(u8, entry.function, "SD0")) @as(u32, 0x15) else 0x04,
        .audio => if (std.mem.startsWith(u8, entry.function, "SSI")) @as(u32, 0x12) else 0x05,
        else => 0x00,
    };
    const ncodr: u32 = if (psel == 0x07) (1 << 6) else 0;
    return (psel << 24) | (1 << 16) | isel | dscr | ncodr;
}

/// Apply full Rev 1.1 `PmnPFS` pinmux table at cold boot via the shared `hal_mmio.port_io`
/// helpers: clears `VBTICTLR.VCH0..2INEN=0` for `SD_DAT0..2` (`P402..404`), writes every
/// `PmnPFS` through `writePfs` (unlocks/re-locks BOTH `PWPR` `0x4040_0D0C` and `PWPRS`
/// `0x4040_0D14`), sets `POWER_KILL_N` (`P207`) `NCODR=1`, and enforces `P814`/`P514`
/// `PMR=0` & `P108`/`P908`/`P408` `ISEL=0`.
pub fn applyPinmuxTable(mmio: hal_mmio.MmioBus) void {
    // 1. Clear VBTICTLR.VCH0..2INEN so RTCIC0..2 tamper never overrides SD_DAT0..2 after warm reset.
    hal_mmio.port_io.clearVbtictlrTamper(mmio);

    // 2. Program every PmnPFS under the dual PWPR/PWPRS unlock -> write -> re-lock sequence.
    for (pinmux.entries) |entry| {
        if (entry.direction == .nc_spare or entry.direction == .spare or entry.subsystem == .clocks_debug) {
            continue;
        }
        const addr = hal_mmio.port_io.pfsAddr(entry.port);
        var val = encodePinmuxPfs(entry);
        if ((val & (1 << 16)) == 0 and (val & (1 << 2)) != 0 and entry.direction != .output_od) {
            val |= mmio.read32(addr) & 1; // preserve existing PODR on GPIO_OUT
        }
        hal_mmio.port_io.writePfs(mmio, entry.port, val);
    }
    mmio.barrier();
}

/// Release required RA8P1 `MSTPCRA..E` module-stop bits at boot while keeping
/// `USBFS` (`MSTPCRB[11]=1`) stopped for the `P814`/`P815` EPD workaround.
pub fn ungateBoardPeripherals(mmio: hal_mmio.MmioBus) void {
    const m = hal_mmio.mstp;
    comptime {
        if (m.base_addr != power_modes.mstp_base) @compileError("hal_mmio.mstp base drifted from power_modes.mstp_base");
    }
    // HUM Ch 11.2.7 MSTPCRB Note 3: complete an OCTACKCR SREQ->SRDY->clear handshake
    // BEFORE releasing MSTPCRB[16] (OSPI0) so the xSPI manual-command engine never wedges.
    clock_tree_hw.ensureOctaClkHandshake(mmio);
    const gpt2: u32 = @as(u32, 1) << 29;
    m.ungate(mmio, m.off_mstpcra, m.mstpcra_dmac0_dtc0 | m.mstpcra_dmac1_dtc1 | power_modes.mstpcra_sram_running_mask);
    m.ungate(mmio, m.off_mstpcrb, m.mstpcrb_iic0 | m.mstpcrb_iic1 | m.mstpcrb_iic2 | m.mstpcrb_usbhs | m.mstpcrb_ospi0 | m.mstpcrb_sci0 | m.mstpcrb_sci5);
    m.gate(mmio, m.off_mstpcrb, m.mstpcrb_usbfs); // keep USBFS stopped (P814/P815 EPD guard)
    m.ungate(mmio, m.off_mstpcrc, m.mstpcrc_ssie1 | m.mstpcrc_sdhi0 | m.mstpcrc_sdhi1 | m.mstpcrc_mipi_csi);
    m.ungate(mmio, m.off_mstpcrd, m.mstpcrd_agt0 | m.mstpcrd_adc_b);
    m.ungate(mmio, m.off_mstpcre, m.mstpcre_gpt13 | m.mstpcre_gpt12 | m.mstpcre_gpt10 | m.mstpcre_gpt4_9 | gpt2);
}

/// Power up `TT21100` enforcing `>= 10 ms` rail settle between `TP_PWR_EN` and `TP_XRES_N`.
pub fn powerUpTouchController(mmio: hal_mmio.MmioBus, clk: *bsp_bindings.HardwareClock) void {
    driveGpio(mmio, gpio.touch.xres_n, false);
    driveGpio(mmio, gpio.touch.pwr_en, true);
    mmio.barrier();
    clk.delayMs(tp_power_settle_ms);
    driveGpio(mmio, gpio.touch.xres_n, true);
    mmio.barrier();
}

/// Program `TMP1075 @ 0x49` hardware comparator thresholds (`THIGH <= 75 C`, `TLOW = 65 C`).
pub fn configureTmp1075Thresholds(pwr_bus: *bsp_bindings.HardwareRiicBus, tlow_c: i8, thigh_c: i8) bsp_bindings.TransferError!void {
    const hi_c: i8 = @min(thigh_c, tmp1075_default_thigh_c);
    const lo_c: i8 = @min(tlow_c, hi_c -| 1);
    const lo_raw: u16 = @bitCast(@as(i16, lo_c) << 8);
    const hi_raw: u16 = @bitCast(@as(i16, hi_c) << 8);
    try pwr_bus.write(i2c.addr.tmp1075, &.{ 0x02, @truncate(lo_raw >> 8), @truncate(lo_raw & 0xFF) });
    try pwr_bus.write(i2c.addr.tmp1075, &.{ 0x03, @truncate(hi_raw >> 8), @truncate(hi_raw & 0xFF) });
}

/// Bounded poll limits for MAX17261 EZ-Config `FSTAT.DNR` (0x3D bit 0) and `ModelCfg.Refresh` (0xDB bit 15).
pub const max17261_ez_poll_limit: u32 = 128;

/// Verify `MAX17261` `DevName == 0x4033` and run ModelGauge m5 EZ init if `Status.POR` (bit 1) is set,
/// enforcing datasheet `FSTAT.DNR == 0` (pre-config) and `ModelCfg.Refresh == 0` (post-config) bounded polls.
pub fn initMax17261EzPor(pwr_bus: *bsp_bindings.HardwareRiicBus) bsp_bindings.TransferError!bool {
    var dev_id_buf: [2]u8 = @splat(0);
    try pwr_bus.writeRead(i2c.addr.max17261, &.{0x21}, &dev_id_buf);
    if (std.mem.readInt(u16, &dev_id_buf, .little) != max17261_expected_dev_name) return error.Nack;

    var st_buf: [2]u8 = @splat(0);
    try pwr_bus.writeRead(i2c.addr.max17261, &.{0x00}, &st_buf);
    const status = std.mem.readInt(u16, &st_buf, .little);
    if ((status & 0x0002) == 0) return false;

    // 1. Wait for FSTAT.DNR (0x3D bit 0) == 0 before writing ModelGauge m5 EZ registers.
    var dnr_clear = false;
    for (0..max17261_ez_poll_limit) |_| {
        var fstat_buf: [2]u8 = @splat(0);
        try pwr_bus.writeRead(i2c.addr.max17261, &.{0x3D}, &fstat_buf);
        if ((std.mem.readInt(u16, &fstat_buf, .little) & 0x0001) == 0) {
            dnr_clear = true;
            break;
        }
    }
    if (!dnr_clear) return error.Timeout;

    // 2. 3500 mAh @ 10 mOhm (7000 * 0.5 mAh), IChgTerm=100 mA (640), VEmpty=3.0V/3.6V (0x965A), ModelCfg EZ (0x8000).
    try pwr_bus.write(i2c.addr.max17261, &.{ 0x18, 0x58, 0x1B });
    try pwr_bus.write(i2c.addr.max17261, &.{ 0x1E, 0x80, 0x02 });
    try pwr_bus.write(i2c.addr.max17261, &.{ 0x3A, 0x5A, 0x96 });
    try pwr_bus.write(i2c.addr.max17261, &.{ 0xDB, 0x00, 0x80 });

    // 3. Wait for ModelCfg.Refresh (0xDB bit 15) == 0 before clearing Status.POR.
    var refresh_done = false;
    for (0..max17261_ez_poll_limit) |_| {
        var mcfg_buf: [2]u8 = @splat(0);
        try pwr_bus.writeRead(i2c.addr.max17261, &.{0xDB}, &mcfg_buf);
        if ((std.mem.readInt(u16, &mcfg_buf, .little) & 0x8000) == 0) {
            refresh_done = true;
            break;
        }
    }
    if (!refresh_done) return error.Timeout;

    const cleared = status & ~@as(u16, 0x0002);
    try pwr_bus.write(i2c.addr.max17261, &.{ 0x00, @truncate(cleared & 0xFF), @truncate(cleared >> 8) });
    return true;
}

fn defaultClockNowMs(_: *anyopaque) u64 {
    return 0;
}
fn defaultClockDelayMs(_: *anyopaque, _: u32) void {}
var dummy_clock_ctx: u8 = 0;

fn driveGpio(mmio: hal_mmio.MmioBus, sig: gpio.Signal, high: bool) void {
    var pin = bsp_bindings.HardwareGpioPin.init(mmio, sig);
    pin.writeHigh(high);
}

fn writeMailboxCpu0Header(mmio: hal_mmio.MmioBus, state: u16) void {
    const base = ipc_layout.mailbox_header.base;
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "magic"), ipc_layout.mailbox_magic);
    const ver_state: u32 = @as(u32, ipc_layout.mailbox_version) | (@as(u32, state) << 16);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "version"), ver_state);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu0_doorbell"), 0);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu0_heartbeat_ms"), 0);
    mmio.barrier();
}

const HardwareBringupCtx = struct {
    mmio: hal_mmio.MmioBus,
    cfg: Cpu0InitConfig,
    boot_mode: BootMode,
    skipped: SafeModeSkipMask = .{},

    fn ops(self: *HardwareBringupCtx) bringup.BringupOps {
        return .{
            .ptr = self,
            .initClocks = initClocks,
            .initSdram = initSdram,
            .initOspiNor = initOspiNor,
            .holdPowerLatch = holdPowerLatch,
            .probeI2cAndIsolators = probeI2cAndIsolators,
            .probePdChargerProxy = probePdChargerProxy,
            .checkFuelGaugePor = checkFuelGaugePor,
            .checkThermalGate = checkThermalGate,
            .initEpdHv = initEpdHv,
            .releaseCpu1M33 = releaseCpu1M33,
            .quiesceCpu1 = quiesceCpu1,
            .disableEpdHv = disableEpdHv,
            .disablePeriph5v = disablePeriph5v,
            .isolateGatedRails = isolateGatedRails,
            .releasePowerKill = releasePowerKill,
            .enterSafeHalt = enterSafeHalt,
        };
    }

    fn initClocks(ptr: *anyopaque, min_vcc_mv: u16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.cfg.sdram_vcc_mv < min_vcc_mv) {
            return .{ .fault = .vcc_below_sdram_min };
        }
        // On Software Standby warm wake, skip redundant PLL restart if already locked.
        if (self.boot_mode == .warm_wake_standby) {
            const oscsf = self.mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_oscsf);
            const locked = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf;
            if ((oscsf & locked) == locked) return .ok;
        }
        clock_tree_hw.initMainOscAndPll1(self.mmio, self.cfg.clock_config) catch {
            return .{ .fault = .clock_lock_failed };
        };
        // PLL2 (264 MHz) + OCTACKCR (OSPI0 132 MHz) + SCICKCR must be live before OSPI0/SCI bring-up.
        clock_tree_hw.initPll2AndPeripheralClocks(self.mmio, .{}) catch {
            return .{ .fault = .clock_lock_failed };
        };
        clock_tree_hw.initRtcSubOsc(self.mmio);
        return .ok;
    }

    fn initSdram(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .warm_wake_standby) {
            power_modes.exitSdramSelfRefresh(self.mmio, self.cfg.sdram_poll_limit) catch {
                return .{ .fault = .sdram_test_failed };
            };
            return .ok;
        }
        sdram_ospi_init.initSdram16Bit(self.mmio, .{
            .vcc_mv = self.cfg.sdram_vcc_mv,
            .poll_limit = self.cfg.sdram_poll_limit,
            .delay_ctx = self.cfg.clock_ctx,
            .delay_ms_fn = self.cfg.clock_delay_ms,
        }) catch |err| {
            return switch (err) {
                error.VccBelowSdramMin => .{ .fault = .vcc_below_sdram_min },
                else => .{ .fault = .sdram_test_failed },
            };
        };
        return .ok;
    }

    fn initOspiNor(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        sdram_ospi_init.initOspi0Cs1NorXip(self.mmio, self.cfg.ospi_read_cmd, self.cfg.ospi_addr_bytes, self.cfg.ospi_enable_dtr) catch |err| {
            if (err == error.UnexpectedJedecId and !self.cfg.ospi_require_jedec) {
                const ob = hal_mmio.ospi0.base_addr;
                var liocfg1 = self.mmio.read32(ob + hal_mmio.ospi0.off_liocfg1);
                liocfg1 = if (self.cfg.ospi_enable_dtr) (liocfg1 | sdram_ospi_init.nor_xip.liocfg_ddren) else (liocfg1 & ~sdram_ospi_init.nor_xip.liocfg_ddren);
                self.mmio.write32(ob + hal_mmio.ospi0.off_liocfg1, liocfg1);
                self.mmio.write32(ob + sdram_ospi_init.nor_xip.off_cmcfg_read_cmd, @as(u32, self.cfg.ospi_read_cmd) << 16);
                self.mmio.write32(ob + sdram_ospi_init.nor_xip.off_cmcfg_addr, self.cfg.ospi_addr_bytes);
                self.mmio.write32(ob + hal_mmio.ospi0.off_bmctl0, sdram_ospi_init.nor_xip.bmctl0_read_only);
                self.mmio.write32(ob + hal_mmio.ospi0.off_cmctlch1, sdram_ospi_init.nor_xip.cmctl_xipen);
                self.mmio.barrier();
                return .ok;
            }
            return .{ .fault = .ospi_id_failed };
        };
        return .ok;
    }

    fn holdPowerLatch(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(self.mmio, gpio.power.kill_n, true);
        return .ok;
    }

    fn probeI2cAndIsolators(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        const mstpcrb_addr: usize = power_modes.mstp_base + 4;
        self.mmio.write32(mstpcrb_addr, self.mmio.read32(mstpcrb_addr) & ~@as(u32, (1 << 9) | (1 << 8) | (1 << 7)));
        _ = self.mmio.read32(mstpcrb_addr);
        self.mmio.barrier();
        for ([_]u8{ 0, 1, 2 }) |ch| {
            if (!hal_mmio.riic.configureController(self.mmio, ch, 1, 0x10, 0x0F, ch == 1)) return .{ .fault = .i2c_bus_stuck };
        }
        return if (self.cfg.probes.probeI2cAndIsolators) |f| f(self.cfg.probes.ptr, self.mmio) else .ok;
    }

    fn probePdChargerProxy(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.probePdChargerProxy) |f| f(self.cfg.probes.ptr, self.mmio) else .ok;
    }
    fn checkFuelGaugePor(ptr: *anyopaque, min_vbat_mv: u16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.checkFuelGaugePor) |f| f(self.cfg.probes.ptr, self.mmio, min_vbat_mv) else .ok;
    }
    fn checkThermalGate(ptr: *anyopaque, max_temp_c: i16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.checkThermalGate) |f| f(self.cfg.probes.ptr, self.mmio, max_temp_c) else .ok;
    }

    fn initEpdHv(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .crash_loop_safe_mode) {
            disableEpdHv(ptr);
            self.skipped.epd_hv = true;
            return .ok;
        }
        if (self.cfg.probes.initEpdHv) |f| return f(self.cfg.probes.ptr, self.mmio);
        // Rev 1.1 order: PERIPH_5V_EN (+5V0_PERIPH/+3V3_EPD_LOGIC) -> settle -> EPD_WAKEUP -> EPD_PWRUP
        // -> timed EPD_PWRGOOD poll (>= 20 ms TPS651851 ramp) -> I2C VCOM (0x03/0x04) -> VCOM_CTRL.
        driveGpio(self.mmio, gpio.power.periph_5v_en, true);
        self.mmio.barrier();
        if (self.cfg.clock_delay_ms) |df| {
            if (self.cfg.clock_ctx) |ctx| df(ctx, 1);
        }
        driveGpio(self.mmio, gpio.epd.wakeup, true);
        self.mmio.barrier();
        driveGpio(self.mmio, gpio.epd.pwrup, true);
        self.mmio.barrier();
        const pwrgood = bsp_bindings.HardwareGpioPin.init(self.mmio, gpio.epd.pwrgood);
        var settled = false;
        for (0..@max(self.cfg.epd_pwrgood_poll_limit, 1)) |_| {
            if (pwrgood.readHigh()) {
                settled = true;
                break;
            }
        }
        if (!settled) {
            if (self.cfg.clock_delay_ms) |df| {
                if (self.cfg.clock_ctx) |ctx| {
                    for (0..self.cfg.epd_pwrgood_timeout_ms) |_| {
                        df(ctx, 1);
                        if (pwrgood.readHigh()) {
                            settled = true;
                            break;
                        }
                    }
                }
            }
        }
        if (!settled) {
            disableEpdHv(ptr);
            return .{ .fault = .epd_hv_fault };
        }
        if (bsp_bindings.HardwareRiicBus.init(self.mmio, .i2c_pwr)) |bus_val| {
            var pwr_bus = bus_val;
            epd_port9_driver.programTps651851Vcom(&pwr_bus, self.cfg.epd_vcom_mv) catch {};
        }
        driveGpio(self.mmio, gpio.epd.vcom_ctrl, true);
        self.mmio.barrier();
        return .ok;
    }

    fn releaseCpu1M33(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .crash_loop_safe_mode) {
            self.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, cpu_ctrl.waitcr_cpuwait);
            self.skipped.cpu1_m33 = true;
            return .ok;
        }
        const cpu1_mram = linker_contract.mram_cpu1_audio_dsp;
        if ((self.cfg.cpu1_vtor_addr & 0x7F) != 0 or
            self.cfg.cpu1_vtor_addr < cpu1_mram.base or
            self.cfg.cpu1_vtor_addr >= cpu1_mram.base + cpu1_mram.size)
        {
            return .{ .fault = .cpu1_boot_timeout };
        }
        if (self.boot_mode != .warm_wake_standby) {
            writeMailboxCpu0Header(self.mmio, 1);
        }
        self.mmio.write32(cpu_ctrl.base + cpu_ctrl.off_cpu1_initvtor, self.cfg.cpu1_vtor_addr);
        self.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, 0);
        self.mmio.write16(cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr, cpu_ctrl.actcsr_key_actreq);
        self.mmio.barrier();

        for (0..self.cfg.cpu1_release_poll_limit) |_| {
            if ((self.mmio.read16(cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr) & cpu_ctrl.actcsr_act) != 0) {
                return .ok;
            }
        }
        return .{ .fault = .cpu1_boot_timeout };
    }

    fn quiesceCpu1(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        s.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, cpu_ctrl.waitcr_cpuwait);
        s.mmio.barrier();
    }
    fn disableEpdHv(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        for ([_]gpio.Signal{ gpio.epd.vcom_ctrl, gpio.epd.pwrup, gpio.epd.wakeup }) |sig| driveGpio(s.mmio, sig, false);
        s.mmio.barrier();
    }
    fn disablePeriph5v(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(s.mmio, gpio.power.periph_5v_en, false);
    }
    fn isolateGatedRails(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        const rails = [_]gpio.Signal{
            gpio.camera.pwr_en,      gpio.touch.pwr_en,     gpio.microsd.pwr_en, gpio.radio.wifi_pwr_en,
            gpio.audio.bt_pwr_en,    gpio.audio.xu_core_en, gpio.usb.otg_a_en,   gpio.usb.otg_b_en,
            gpio.audio.mute_relay_n, gpio.audio.desk_en,    gpio.audio.aux_en,   gpio.audio.dig_en,
        };
        for (rails) |sig| driveGpio(s.mmio, sig, false);
    }
    fn releasePowerKill(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(s.mmio, gpio.power.kill_n, false);
        s.mmio.barrier();
    }
    fn enterSafeHalt(ptr: *anyopaque, step: bringup.Step, code: bringup.FaultCode) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (s.cfg.probes.onSafeHalt) |f| f(s.cfg.probes.ptr, step, code);
    }
};

fn classifyBootAndUpdateControl(
    reset: ResetSnapshot,
    prior_crash: ?startup.CrashRecord,
    existing_ctrl: ?BootControlBlock,
    cfg: Cpu0InitConfig,
) struct { mode: BootMode, ctrl: BootControlBlock } {
    var ctrl = existing_ctrl orelse BootControlBlock{};
    const had_crash_or_fault = (prior_crash != null) or reset.hasFaultReset();

    const crash_threshold: u16 = @max(cfg.crash_loop_threshold, 1);
    var mode: BootMode = .cold_boot;
    if (had_crash_or_fault) {
        ctrl.consecutive_crash_boots = ctrl.consecutive_crash_boots +| 1;
        if (ctrl.consecutive_crash_boots >= crash_threshold or ctrl.safe_mode_latched != 0) {
            ctrl.safe_mode_latched = 1;
            mode = .crash_loop_safe_mode;
        } else {
            mode = .cold_boot;
        }
    } else if (ctrl.safe_mode_latched != 0 or ctrl.consecutive_crash_boots >= crash_threshold) {
        ctrl.safe_mode_latched = 1;
        mode = .crash_loop_safe_mode;
    } else if (reset.isDeepStandbyWake()) {
        mode = .warm_wake_deep_standby;
    } else if (cfg.warm_standby_resume or reset.isWarmReset()) {
        mode = .warm_wake_standby;
    } else {
        mode = .cold_boot;
    }

    ctrl.total_boots = ctrl.total_boots +| 1;
    ctrl.last_boot_mode = @backingInt(mode);
    ctrl.last_wake_flags = reset.packedWakeFlags();
    ctrl.finalize();
    return .{ .mode = mode, .ctrl = ctrl };
}

/// Unified Cortex-M85 (CPU0) board initialization entrypoint ready for `src/main.zig`.
const HardwareBootProbes = struct {
    var ctx_token: u8 = 0;

    fn probePdChargerProxy(_: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome {
        const wet_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.wet_port_fault_n);
        if (!wet_n.readHigh()) return .{ .fault = .wet_port_fault };
        var pwr_bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return .{ .fault = .pd_proxy_failed };
        var mode_buf: [5]u8 = @splat(0);
        pwr_bus.writeRead(i2c.addr.tps25751_port_a, &.{0x03}, &mode_buf) catch {
            return .{ .fault = .pd_proxy_failed };
        };
        if (mode_buf[0] != 4 or (mode_buf[1] | mode_buf[2] | mode_buf[3] | mode_buf[4]) == 0) {
            return .{ .fault = .pd_proxy_failed };
        }
        return .ok;
    }

    fn checkFuelGaugePor(_: ?*anyopaque, mmio: hal_mmio.MmioBus, min_vbat_mv: u16) bringup.StepOutcome {
        var pwr_bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return .{ .fault = .fuel_gauge_comm_failed };
        _ = initMax17261EzPor(&pwr_bus) catch return .{ .fault = .fuel_gauge_comm_failed };

        var vcell_buf: [2]u8 = @splat(0);
        pwr_bus.writeRead(i2c.addr.max17261, &.{0x09}, &vcell_buf) catch {
            return .{ .fault = .fuel_gauge_comm_failed };
        };
        const vcell_raw = std.mem.readInt(u16, &vcell_buf, .little);
        // MAX17261 VCell LSB = 78.125 uV = 625 / 8000 mV; 2S pack = 2 * cell_mv.
        const cell_mv: u32 = @intCast((@as(u64, vcell_raw) * 625) / 8000);
        const pack_mv: u32 = cell_mv * 2;
        if (pack_mv < min_vbat_mv) return .{ .fault = .battery_undervoltage };
        return .ok;
    }

    fn checkThermalGate(_: ?*anyopaque, mmio: hal_mmio.MmioBus, max_temp_c: i16) bringup.StepOutcome {
        var pwr_bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return .{ .fault = .thermal_sensor_failed };
        var id_buf: [2]u8 = @splat(0);
        pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x0F}, &id_buf) catch {
            return .{ .fault = .thermal_sensor_failed };
        };
        const die_id = std.mem.readInt(u16, &id_buf, .big);
        if ((die_id & 0xFF00) != 0x7500) return .{ .fault = .thermal_sensor_failed };

        configureTmp1075Thresholds(&pwr_bus, tmp1075_default_tlow_c, tmp1075_default_thigh_c) catch {
            return .{ .fault = .thermal_sensor_failed };
        };

        var temp_buf: [2]u8 = @splat(0);
        pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x00}, &temp_buf) catch {
            return .{ .fault = .thermal_sensor_failed };
        };
        const raw_u16 = std.mem.readInt(u16, &temp_buf, .big);
        const raw_signed: i16 = @bitCast(raw_u16);
        const temp_c: i32 = @divTrunc(@as(i32, raw_signed >> 4), 16);
        if (temp_c > max_temp_c) return .{ .fault = .over_temperature_abort };
        return .ok;
    }
};

/// Real I2C_PWR (`RIIC2`) hardware boot probes for `TPS25751S` (`0x20`),
/// `MAX17261` (`0x36`), and `TMP1075` (`0x49`).
pub fn hardwareProbes() PlatformProbes {
    return .{
        .ptr = @ptrCast(&HardwareBootProbes.ctx_token),
        .probePdChargerProxy = HardwareBootProbes.probePdChargerProxy,
        .checkFuelGaugePor = HardwareBootProbes.checkFuelGaugePor,
        .checkThermalGate = HardwareBootProbes.checkThermalGate,
    };
}

pub fn initCpu0Board(mmio: hal_mmio.MmioBus, cfg: Cpu0InitConfig) BoardInitError!Cpu0BoardHandles {
    if (cfg.core_config.core != .cpu0_m85) return error.StartupFailed;
    startup.initCoreRegisters(mmio, cfg.core_config) catch return error.StartupFailed;
    comptime dma_channels.validateAll() catch @compileError("board DMA/DTC contract validation failed");

    // 1. Read and immediately clear/invalidate NOINIT_CRASHLOG so subsequent clean warm
    //    resets never re-read stale faults and permanently latch VBATT safe mode.
    const prior_crash = startup.readCrashRecord(mmio);
    if (prior_crash != null) {
        startup.clearCrashRecord(mmio);
    }
    const reset = readResetSnapshot(mmio);
    const existing_ctrl = readBootControl(mmio);
    const classified = classifyBootAndUpdateControl(reset, prior_crash, existing_ctrl, cfg);
    writeBootControl(mmio, &classified.ctrl);

    // 2. Program CPU0 strictly non-overlapping 3-region PMSAv8 IPC SRAM MPU split.
    if (!hal_mmio.pmsav8_mpu.loadRegions(
        mmio,
        &ipc_layout.cpu0_ipc_mpu_regions,
        hal_mmio.pmsav8_mpu.default_mair0,
        hal_mmio.pmsav8_mpu.default_mair1,
    )) {
        return error.MpuLoadFailed;
    }

    // 3. Apply full Rev 1.1 PmnPFS pinmux table FIRST while DPSBYCR.IOKEEP still holds
    //    output latches (prevents POWER_KILL_N / AUDIO_MUTE_RELAY_N glitches on Deep Standby
    //    wake), THEN clear IOKEEP/SBYCR/DPSIFR and ungate required MSTPCR peripherals.
    applyPinmuxTable(mmio);
    clearLpmWakeState(mmio, classified.mode == .warm_wake_deep_standby);
    ungateBoardPeripherals(mmio);

    // 4. Execute the deterministic 10-step bringup sequencer with automatic rollback.
    var ctx: HardwareBringupCtx = .{
        .mmio = mmio,
        .cfg = cfg,
        .boot_mode = classified.mode,
    };
    var seq = bringup.Sequencer.init(ctx.ops(), cfg.bringup_policy);
    const phase = seq.runToCompletion();

    // 5. Run non-destructive 7-check boot selftest on cold boot when healthy.
    var selftest_report: ?board_selftest.SelftestReport = null;
    if (phase == .running) {
        if (classified.mode == .crash_loop_safe_mode) {
            ctx.skipped.selftest = true;
        } else if (cfg.run_selftest and classified.mode == .cold_boot) {
            selftest_report = board_selftest.runBootSelftest(mmio, cfg.selftest_sdram_scratch_addr);
        }
    }

    // 6. Bind freestanding hardware trait handles for `src/main.zig`.
    const i2c_pwr = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return error.RiicBindingFailed;
    const i2c_sens = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return error.RiicBindingFailed;
    const i2c_cam = bsp_bindings.HardwareRiicBus.init(mmio, .iic1_cam) orelse return error.RiicBindingFailed;
    const uart_esp32 = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.esp32_channel) orelse return error.SciBindingFailed;
    const uart_bt = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.bt_channel) orelse return error.SciBindingFailed;

    const clk = bsp_bindings.HardwareClock.init(cfg.clock_ctx orelse @ptrCast(&dummy_clock_ctx), cfg.clock_now_ms orelse defaultClockNowMs, cfg.clock_delay_ms orelse defaultClockDelayMs);

    return .{
        .mmio = mmio,
        .boot_mode = classified.mode,
        .reset_info = reset,
        .boot_control = classified.ctrl,
        .prior_crash = prior_crash,
        .bringup_phase = phase,
        .bringup_completed_mask = seq.completed_mask,
        .fault_report = seq.last_fault,
        .selftest = selftest_report,
        .skipped_in_safe_mode = ctx.skipped,
        .i2c_pwr = i2c_pwr,
        .i2c_sens = i2c_sens,
        .i2c_cam = i2c_cam,
        .fl_cool_pwm = bsp_bindings.HardwareFrontlightPwm.init(mmio, .cool),
        .fl_warm_pwm = bsp_bindings.HardwareFrontlightPwm.init(mmio, .warm),
        .uart_esp32 = uart_esp32,
        .uart_bt = uart_bt,
        .power_kill_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.kill_n),
        .clock = clk,
    };
}

/// Unified Cortex-M33 (CPU1) audio daemon board initialization ready for `src/cpu1_main.zig`.
pub fn initCpu1Board(mmio: hal_mmio.MmioBus, cfg: Cpu1InitConfig) BoardInitError!Cpu1BoardHandles {
    comptime if (@offsetOf(ipc_layout.MailboxHeader, "cpu1_fault_code") != @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready") + 2) @compileError("MailboxHeader cpu1_ready/cpu1_fault_code word packing changed");
    if (cfg.core_config.core != .cpu1_m33) return error.StartupFailed;
    startup.initCoreRegisters(mmio, cfg.core_config) catch return error.StartupFailed;
    comptime {
        dma_channels.validateAll() catch @compileError("board DMA/DTC contract validation failed");
    }

    // 1. Assert safe-muted audio posture BEFORE switching audio MCLK.
    var mute_relay = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.mute_relay_n);
    var desk_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.desk_en);
    var aux_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.aux_en);
    mute_relay.writeHigh(false);
    desk_en.writeHigh(false);
    aux_en.writeHigh(false);

    clock_tree_hw.selectAudioMclk(mmio, cfg.initial_mclk_family, true) catch return error.Cpu1AudioClockFailed;

    // 2. Program CPU1 PMSAv8 non-cacheable IPC SRAM MPU region.
    const cpu1_regions = [_]ipc_layout.Pmsav8Region{ipc_layout.cpu1_ipc_mpu_region};
    if (!hal_mmio.pmsav8_mpu.loadRegions(mmio, &cpu1_regions, hal_mmio.pmsav8_mpu.default_mair0, hal_mmio.pmsav8_mpu.default_mair1)) return error.MpuLoadFailed;

    // 3. Verify CPU1 exclusive DMAC1 Ch 0 ownership for SSI1 TX (Rev 1.1 SSIE1_B is TX-only, no RX DMA).
    const ssi_tx = dma_channels.findDmacByName("AUDIO_SSI1_TX") orelse return error.DmaContractFailed;
    if (ssi_tx.owner != .cpu1_m33 or ssi_tx.controller != .dmac1) return error.DmaContractFailed;

    // 4. Verify CPU0 IPC mailbox magic and publish CPU1 ready ack on cacheline 1.
    const mb_base = ipc_layout.mailbox_header.base;
    const magic_seen = mmio.read32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "magic"));
    if (cfg.require_cpu0_magic and magic_seen != ipc_layout.mailbox_magic) return error.Cpu1MailboxMagicMissing;
    mmio.write32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_magic_ack"), ipc_layout.mailbox_magic);
    mmio.write32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"), 1);
    mmio.barrier();

    const uart_bt = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.bt_channel) orelse return error.SciBindingFailed;

    return .{
        .mmio = mmio,
        .core_config = cfg.core_config,
        .mpu_loaded = true,
        .mailbox_magic_seen = magic_seen,
        .mclk_family = cfg.initial_mclk_family,
        .audio_muted = true,
        .dma_tx_channel = ssi_tx.channel,
        .mute_relay_pin = mute_relay,
        .desk_en_pin = desk_en,
        .aux_en_pin = aux_en,
        .xu_clk_sel_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_clk_sel),
        .uart_bt = uart_bt,
    };
}

test "cold boot orchestrates CPU0 + CPU1 end-to-end with selftest, MPU, mailbox, and muted audio" {
    var hw: FakeBoardHw = .{};
    var cpu0 = try initCpu0Board(hw.bus(), .{});

    try std.testing.expectEqual(BootMode.cold_boot, cpu0.boot_mode);
    try std.testing.expect(cpu0.isReady());
    try std.testing.expect(!cpu0.isSafeMode());
    try std.testing.expectEqual(@as(?bringup.FaultReport, null), cpu0.fault_report);
    try std.testing.expectEqual(@as(u32, 1), cpu0.boot_control.total_boots);
    try std.testing.expectEqual(@as(u16, 0), cpu0.boot_control.consecutive_crash_boots);
    try std.testing.expectEqual(linker_contract.mram_app_slot_a.base, hw.vtor);
    try std.testing.expect((hw.cpacr & startup.cpacr_fpu_full_access) == startup.cpacr_fpu_full_access);
    try std.testing.expectEqual(@as(usize, 3), hw.mpu_regions_written);
    try std.testing.expectEqual(@as(usize, 5), hw.mpu_slots_cleared);
    try std.testing.expect(hw.pinHigh(gpio.epd.pwrgood));
    try std.testing.expect(hw.pinHigh(gpio.epd.vcom_ctrl));
    try std.testing.expect(hw.ospi_xip_enabled);
    try std.testing.expect(hw.pinHigh(gpio.power.kill_n));
    try std.testing.expectEqual(linker_contract.mram_cpu1_audio_dsp.base, hw.cpu1_initvtor);
    try std.testing.expectEqual(@as(u8, 0), hw.cpu1_waitcr);
    try std.testing.expect((hw.cpu1_actcsr & cpu_ctrl.actcsr_act) != 0);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, hw.mailbox_words[0]);

    // 7/7 non-destructive selftest passes and restores SDRAM scratch verbatim.
    const st = cpu0.selftest orelse return error.TestUnexpectedResult;
    try std.testing.expect(st.allPassed());
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw.sdram_scratch);

    // Boot CPU1 audio daemon: enforces muted relay + HV rails off + DMAC1 Ch 0 TX + mailbox ack.
    const cpu1 = try initCpu1Board(hw.bus(), .{ .initial_mclk_family = .family_48k });
    try std.testing.expect(cpu1.mpu_loaded);
    try std.testing.expect(cpu1.audio_muted);
    try std.testing.expectEqual(@as(u8, 0), cpu1.dma_tx_channel);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, cpu1.mailbox_magic_seen);
    try std.testing.expect(!hw.pinHigh(gpio.audio.mute_relay_n));
    try std.testing.expect(!hw.pinHigh(gpio.audio.desk_en));
    try std.testing.expect(!hw.pinHigh(gpio.audio.aux_en));
    try std.testing.expectEqual(ipc_layout.mailbox_magic, hw.mailbox_words[8]);
    try std.testing.expectEqual(@as(u32, 1), hw.mailbox_words[9]);

    // Confirm healthy boot clears crash counter cleanly in VBTBKR.
    cpu0.confirmHealthy();
    const persisted = readBootControl(hw.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 0), persisted.consecutive_crash_boots);
    try std.testing.expectEqual(@as(u32, 1), persisted.total_boots);
}

test "warm wake from Software Standby and Deep Software Standby preserves VBTBKR and NOINIT_CRASHLOG" {
    var hw: FakeBoardHw = .{
        .rstsr0 = 0,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
        .oscsf = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf,
        .sdccr = sdram_ospi_init.sdramc.sdccr_enable_16bit,
        .sdrfen = sdram_ospi_init.sdramc.kick,
        .sdself = 1,
        .sdsr = 0x10,
    };
    var prev_ctrl: BootControlBlock = .{ .total_boots = 41, .consecutive_crash_boots = 0 };
    prev_ctrl.finalize();
    writeBootControl(hw.bus(), &prev_ctrl);

    const cpu0_sw = try initCpu0Board(hw.bus(), .{ .warm_standby_resume = true });
    try std.testing.expectEqual(BootMode.warm_wake_standby, cpu0_sw.boot_mode);
    try std.testing.expect(cpu0_sw.isReady());
    try std.testing.expectEqual(@as(u32, 42), cpu0_sw.boot_control.total_boots);
    try std.testing.expectEqual(@as(usize, 0), hw.pll_init_writes);
    try std.testing.expectEqual(@as(usize, 0), hw.sdram_init_writes);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(@as(?board_selftest.SelftestReport, null), cpu0_sw.selftest);

    // Deep Software Standby wake preserves VBTBKR, captures DPSIFR0..5 wake flags, clears IOKEEP while keeping DCSSMODE.
    var deep_hw: FakeBoardHw = .{
        .rstsr0 = sysc_regs.rstsr0_dpsrstf,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
        .lpscr = power_modes.lpscr_lpmd_deep_standby_2,
        .dpsbycr = power_modes.dpsbycr_iokeep | power_modes.dpsbycr_dcssmode_512us,
        .dpsifr = .{ 0x00, 0x01, 0x04, 0x00, 0x10, 0x20 },
    };
    writeBootControl(deep_hw.bus(), &prev_ctrl);

    const cpu0_deep = try initCpu0Board(deep_hw.bus(), .{});
    try std.testing.expectEqual(BootMode.warm_wake_deep_standby, cpu0_deep.boot_mode);
    try std.testing.expect(cpu0_deep.isReady());
    try std.testing.expectEqual(@as(u32, 42), cpu0_deep.boot_control.total_boots);
    try std.testing.expectEqual(@as(u32, 0x0004_0100), cpu0_deep.reset_info.packedWakeFlags());
    try std.testing.expectEqual(@as(u16, 0x2010), cpu0_deep.reset_info.packedHighWakeFlags());
    try std.testing.expectEqual(@as(u64, 0x0000_2010_0004_0100), cpu0_deep.reset_info.packedAllWakeFlags());
    try std.testing.expectEqual(power_modes.dpsbycr_dcssmode_512us, deep_hw.dpsbycr);
    try std.testing.expectEqual(power_modes.lpscr_lpmd_normal, deep_hw.lpscr);
    try std.testing.expectEqual(@as(u8, 0), deep_hw.rstsr0 & sysc_regs.rstsr0_dpsrstf);
    try std.testing.expect(deep_hw.sdram_init_writes > 0);
}

test "crash-loop safe mode preserves NOINIT_CRASHLOG + VBTBKR and skips EPD HV, CPU1, and selftest" {
    var hw: FakeBoardHw = .{
        .rstsr0 = 0,
        .rstsr1 = 0x0000_0002,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
    };

    var ctrl: BootControlBlock = .{ .total_boots = 10, .consecutive_crash_boots = 2 };
    ctrl.finalize();
    writeBootControl(hw.bus(), &ctrl);

    var crash: startup.CrashRecord = .{
        .core_id = @backingInt(startup.CoreId.cpu0_m85),
        .fault_kind = @backingInt(startup.FaultKind.hard_fault),
        .boot_count = 10,
        .pc = 0x0201_2344,
        .lr = 0x0201_2301,
        .sp = 0x2001_FF80,
    };
    crash.finalize();
    startup.writeCrashRecord(hw.bus(), &crash);

    const cpu0 = try initCpu0Board(hw.bus(), .{});
    try std.testing.expectEqual(BootMode.crash_loop_safe_mode, cpu0.boot_mode);
    try std.testing.expect(cpu0.isSafeMode());
    try std.testing.expect(cpu0.isReady());
    try std.testing.expectEqual(@as(u16, 3), cpu0.boot_control.consecutive_crash_boots);
    try std.testing.expectEqual(@as(u8, 1), cpu0.boot_control.safe_mode_latched);
    try std.testing.expectEqual(@as(u32, 11), cpu0.boot_control.total_boots);

    const recovered = cpu0.prior_crash orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x0201_2344), recovered.pc);
    // NOINIT_CRASHLOG is cleared after consumption so subsequent warm resets do not re-trigger safe mode.
    try std.testing.expectEqual(@as(?startup.CrashRecord, null), startup.readCrashRecord(hw.bus()));

    try std.testing.expect(hw.pinHigh(gpio.power.kill_n));
    try std.testing.expect(cpu0.skipped_in_safe_mode.epd_hv);
    try std.testing.expect(cpu0.skipped_in_safe_mode.cpu1_m33);
    try std.testing.expect(cpu0.skipped_in_safe_mode.selftest);
    try std.testing.expectEqual(cpu_ctrl.waitcr_cpuwait, hw.cpu1_waitcr);
    try std.testing.expectEqual(@as(u16, 0), hw.cpu1_actcsr);
    try std.testing.expectEqual(@as(?board_selftest.SelftestReport, null), cpu0.selftest);
}

test "fatal thermal fault triggers reverse rollback and releases LTC2954 POWER_KILL_N" {
    const FaultProbes = struct {
        fn overTemp(_: ?*anyopaque, _: hal_mmio.MmioBus, _: i16) bringup.StepOutcome {
            return .{ .fault = .over_temperature_abort };
        }
        fn busStuck(_: ?*anyopaque, _: hal_mmio.MmioBus) bringup.StepOutcome {
            return .{ .fault = .i2c_bus_stuck };
        }
    };

    var hw_therm: FakeBoardHw = .{};
    driveGpio(hw_therm.bus(), gpio.camera.pwr_en, true);
    driveGpio(hw_therm.bus(), gpio.audio.desk_en, true);

    const res_therm = try initCpu0Board(hw_therm.bus(), .{
        .probes = .{ .checkThermalGate = FaultProbes.overTemp },
    });
    try std.testing.expect(!res_therm.isReady());
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_therm.bringup_phase);
    const fr = res_therm.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bringup.Step.thermal_gate, fr.failed_step);
    try std.testing.expectEqual(bringup.FaultCode.over_temperature_abort, fr.fault_code);
    try std.testing.expect(fr.power_kill_released);
    try std.testing.expect(!hw_therm.pinHigh(gpio.power.kill_n));
    try std.testing.expect(!hw_therm.pinHigh(gpio.camera.pwr_en));
    try std.testing.expect(!hw_therm.pinHigh(gpio.audio.desk_en));

    var hw_i2c: FakeBoardHw = .{};
    const res_i2c = try initCpu0Board(hw_i2c.bus(), .{
        .probes = .{ .probeI2cAndIsolators = FaultProbes.busStuck },
    });
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_i2c.bringup_phase);
    const fr_i2c = res_i2c.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expect(!fr_i2c.power_kill_released);
    try std.testing.expect(hw_i2c.pinHigh(gpio.power.kill_n));

    var hw_no_mb: FakeBoardHw = .{};
    try std.testing.expectError(
        error.Cpu1MailboxMagicMissing,
        initCpu1Board(hw_no_mb.bus(), .{ .require_cpu0_magic = true }),
    );
    try std.testing.expect(!hw_no_mb.pinHigh(gpio.audio.mute_relay_n));

    // 4. CPU1 release timeout rolls back CPU1 waitcr, EPD HV, 5V rail, and gated rails.
    var hw_cpu1_to: FakeBoardHw = .{};
    driveGpio(hw_cpu1_to.bus(), gpio.epd.pwrup, true);
    driveGpio(hw_cpu1_to.bus(), gpio.power.periph_5v_en, true);
    const res_cpu1_to = try initCpu0Board(hw_cpu1_to.bus(), .{
        .cpu1_vtor_addr = linker_contract.mram_cpu1_audio_dsp.base + 4, // misaligned -> cpu1_boot_timeout
    });
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_cpu1_to.bringup_phase);
    const fr_cpu1 = res_cpu1_to.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bringup.FaultCode.cpu1_boot_timeout, fr_cpu1.fault_code);
    try std.testing.expectEqual(cpu_ctrl.waitcr_cpuwait, hw_cpu1_to.cpu1_waitcr);
    try std.testing.expect(!hw_cpu1_to.pinHigh(gpio.epd.pwrup));
    try std.testing.expect(!hw_cpu1_to.pinHigh(gpio.power.periph_5v_en));
}

const FakeBoardHw = struct {
    vtor: u32 = 0,
    cpacr: u32 = 0,
    mpu_ctrl: u32 = 0,
    mpu_mair0: u32 = 0,
    mpu_regions_written: usize = 0,
    mpu_slots_cleared: usize = 0,
    epd_pwrgood_fault: bool = false,
    rstsr0: u8 = sysc_regs.rstsr0_porf,
    rstsr1: u32 = 0,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    dpsifr: [6]u8 = @splat(0),
    sbycr: u8 = 0,
    lpscr: u8 = 0,
    dpsbycr: u8 = 0,
    vbtber: u8 = 0,
    vbtictlr: u8 = 0x07,
    vbtbkr: [32]u32 = @splat(0),
    pwpr: u8 = hal_mmio.port_io.pwpr_b0wi,
    pwprs: u8 = hal_mmio.port_io.pwpr_b0wi,
    pwpr_unlocked_seen: bool = false,
    pwprs_unlocked_seen: bool = false,
    pfs_regs: [16 * 16]u32 = @splat(0),
    mstp: [5]u32 = @splat(0xFFFF_FFFF),
    oscsf: u8 = 0,
    octackcr: u8 = 0,
    scickcr: u8 = 0,
    sosccr: u8 = 1,
    somcr: u8 = 0,
    prcr: u16 = 0,
    pll_init_writes: usize = 0,
    sdccr: u8 = 0,
    sdrfen: u8 = 0,
    sdself: u8 = 0,
    sdsr: u8 = 0,
    sdram_init_writes: usize = 0,
    sdram_scratch: u32 = 0xCAFE_BABE,
    ospi_jedec_word: u32 = 0x001A_5A9D,
    ospi_ints: u32 = 0,
    ospi_xip_enabled: bool = false,
    cpu1_initvtor: u32 = 0,
    cpu1_waitcr: u8 = cpu_ctrl.waitcr_cpuwait,
    cpu1_actcsr: u16 = 0,
    riic_iccr1: [3]u8 = @splat(0),
    riic_iccr2: [3]u8 = @splat(0),
    riic_icfer: [3]u8 = @splat(0),
    port_state: [16]u16 = @splat(0),
    mailbox_words: [64]u32 = @splat(0),
    crashlog_words: [64]u32 = @splat(0),

    fn bus(self: *FakeBoardHw) hal_mmio.MmioBus {
        return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = onBarrier };
    }
    fn pinHigh(self: *const FakeBoardHw, sig: gpio.Signal) bool {
        return ((self.port_state[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }
    fn wordSlice(s: *FakeBoardHw, addr: usize) ?*u32 {
        const vb = sysc_regs.base + sysc_regs.off_vbtbkr0;
        if (addr >= vb and addr < vb + 128) return &s.vbtbkr[(addr - vb) / 4];
        if (addr >= ipc_layout.mailbox_header.base and addr < ipc_layout.mailbox_header.base + 256)
            return &s.mailbox_words[(addr - ipc_layout.mailbox_header.base) / 4];
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes)
            return &s.crashlog_words[(addr - startup.crashlog_base_addr) / 4];
        return null;
    }
    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        const sb = sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        return switch (addr) {
            sb + sysc_regs.off_rstsr0 => s.rstsr0,
            sb + sysc_regs.off_rstsr2 => s.rstsr2,
            sb + sysc_regs.off_rstsr3 => s.rstsr3,
            sb + sysc_regs.off_dpsifr[0] => s.dpsifr[0],
            sb + sysc_regs.off_dpsifr[1] => s.dpsifr[1],
            sb + sysc_regs.off_dpsifr[2] => s.dpsifr[2],
            sb + sysc_regs.off_dpsifr[3] => s.dpsifr[3],
            sb + sysc_regs.off_dpsifr[4] => s.dpsifr[4],
            sb + sysc_regs.off_dpsifr[5] => s.dpsifr[5],
            sb + power_modes.off_sbycr => s.sbycr,
            sb + power_modes.off_lpscr => s.lpscr,
            sb + power_modes.off_dpsbycr => s.dpsbycr,
            sb + sysc_regs.off_vbtber => s.vbtber,
            sb + sysc_regs.off_vbtictlr => s.vbtictlr,
            hal_mmio.port_io.pwpr_addr => s.pwpr,
            hal_mmio.port_io.pwprs_addr => s.pwprs,
            sb + clock_tree_hw.off_oscsf => s.oscsf,
            // CKSRDY (bit 7) mirrors CKSREQ (bit 6) so OCTACKCR/SCICKCR handshakes complete.
            sb + clock_tree_hw.off_octackcr => s.octackcr | ((s.octackcr & clock_tree_hw.ckcr_sreq) << 1),
            sb + clock_tree_hw.off_scickcr => s.scickcr | ((s.scickcr & clock_tree_hw.ckcr_sreq) << 1),
            sb + clock_tree_hw.off_sosccr => s.sosccr,
            sb + clock_tree_hw.off_somcr => s.somcr,
            sd.base + sd.off_sdccr => s.sdccr,
            sd.base + sd.off_sdrfen => s.sdrfen,
            sd.base + sd.off_sdsr => s.sdsr,
            cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr,
            else => blk: {
                for (0..3) |ch| {
                    const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
                    if (addr == rb + hal_mmio.riic.off_iccr1) break :blk s.riic_iccr1[ch];
                    if (addr == rb + hal_mmio.riic.off_iccr2) break :blk s.riic_iccr2[ch];
                }
                break :blk 0;
            },
        };
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        const sb = sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        switch (addr) {
            sb + sysc_regs.off_rstsr0 => s.rstsr0 = val,
            sb + sysc_regs.off_rstsr2 => s.rstsr2 = val,
            sb + sysc_regs.off_dpsifr[0] => s.dpsifr[0] = val,
            sb + sysc_regs.off_dpsifr[1] => s.dpsifr[1] = val,
            sb + sysc_regs.off_dpsifr[2] => s.dpsifr[2] = val,
            sb + sysc_regs.off_dpsifr[3] => s.dpsifr[3] = val,
            sb + sysc_regs.off_dpsifr[4] => s.dpsifr[4] = val,
            sb + sysc_regs.off_dpsifr[5] => s.dpsifr[5] = val,
            sb + power_modes.off_sbycr => s.sbycr = val,
            sb + power_modes.off_lpscr => s.lpscr = val,
            sb + power_modes.off_dpsbycr => s.dpsbycr = val,
            sb + sysc_regs.off_vbtber => s.vbtber = val,
            sb + sysc_regs.off_vbtictlr => s.vbtictlr = val,
            hal_mmio.port_io.pwpr_addr => {
                s.pwpr = val;
                if ((val & hal_mmio.port_io.pwpr_pfswe) != 0) s.pwpr_unlocked_seen = true;
            },
            hal_mmio.port_io.pwprs_addr => {
                s.pwprs = val;
                if ((val & hal_mmio.port_io.pwpr_pfswe) != 0) s.pwprs_unlocked_seen = true;
            },
            sb + clock_tree_hw.off_mosccr => {
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_moscsf else s.oscsf &= ~clock_tree_hw.oscsf_moscsf;
            },
            sb + clock_tree_hw.off_pllcr => {
                s.pll_init_writes += 1;
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_pll1sf else s.oscsf &= ~clock_tree_hw.oscsf_pll1sf;
            },
            sb + clock_tree_hw.off_pll2cr => {
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_pll2sf else s.oscsf &= ~clock_tree_hw.oscsf_pll2sf;
            },
            sb + clock_tree_hw.off_octackcr => s.octackcr = val,
            sb + clock_tree_hw.off_scickcr => s.scickcr = val,
            sb + clock_tree_hw.off_sosccr => s.sosccr = val,
            sb + clock_tree_hw.off_somcr => s.somcr = val,
            sd.base + sd.off_sdccr => {
                s.sdccr = val;
                s.sdram_init_writes += 1;
            },
            sd.base + sd.off_sdrfen => s.sdrfen = val,
            sd.base + sd.off_sdself => {
                s.sdself = val;
                if (val != 0) s.sdsr |= 0x10 else s.sdsr &= ~@as(u8, 0x10);
            },
            cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr = val & cpu_ctrl.waitcr_cpuwait,
            else => for (0..3) |ch| {
                const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
                if (addr == rb + hal_mmio.riic.off_iccr1) s.riic_iccr1[ch] = val;
                if (addr == rb + hal_mmio.riic.off_iccr2) s.riic_iccr2[ch] = val;
                if (addr == rb + hal_mmio.riic.off_icfer) s.riic_icfer[ch] = val;
            },
        }
    }
    fn r16(ptr: *anyopaque, addr: usize) u16 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        return if (addr == cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr) s.cpu1_actcsr else 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (addr == sysc_regs.base + power_modes.off_prcr) s.prcr = val;
        if (addr == cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr and val == cpu_ctrl.actcsr_key_actreq) s.cpu1_actcsr |= cpu_ctrl.actcsr_act;
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (s.wordSlice(addr)) |slot| return slot.*;
        if (addr >= hal_mmio.port_io.pfs_base and addr < hal_mmio.port_io.pfs_base + 16 * 16 * 4) {
            return s.pfs_regs[(addr - hal_mmio.port_io.pfs_base) / 4];
        }
        if (addr >= power_modes.mstp_base and addr < power_modes.mstp_base + 5 * 4) {
            return s.mstp[(addr - power_modes.mstp_base) / 4];
        }
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr2) return @as(u32, s.port_state[rel / hal_mmio.port_io.port_stride]);
        }
        return switch (addr) {
            startup.scb_vtor_addr => s.vtor,
            startup.scb_cpacr_addr => s.cpacr,
            sysc_regs.base + sysc_regs.off_rstsr1 => s.rstsr1,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf2 => s.ospi_jedec_word,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_ints => s.ospi_ints,
            memory_map.sdram.base + 0x0010_0000 => s.sdram_scratch,
            else => 0,
        };
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (s.wordSlice(addr)) |slot| {
            slot.* = val;
            return;
        }
        if (addr >= hal_mmio.port_io.pfs_base and addr < hal_mmio.port_io.pfs_base + 16 * 16 * 4) {
            if ((s.pwpr & hal_mmio.port_io.pwpr_pfswe) != 0 and (s.pwprs & hal_mmio.port_io.pwpr_pfswe) != 0) {
                s.pfs_regs[(addr - hal_mmio.port_io.pfs_base) / 4] = val;
            }
            return;
        }
        if (addr >= power_modes.mstp_base and addr < power_modes.mstp_base + 5 * 4) {
            s.mstp[(addr - power_modes.mstp_base) / 4] = val;
            return;
        }
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr3) {
                const bank = rel / hal_mmio.port_io.port_stride;
                s.port_state[bank] = (s.port_state[bank] | @as(u16, @truncate(val))) & ~@as(u16, @truncate(val >> 16));
                const pg_ok = !s.epd_pwrgood_fault and s.pinHigh(gpio.power.periph_5v_en) and s.pinHigh(gpio.epd.wakeup) and s.pinHigh(gpio.epd.pwrup);
                const pg_bit: u16 = @as(u16, 1) << gpio.epd.pwrgood.port.pin;
                if (pg_ok) {
                    s.port_state[gpio.epd.pwrgood.port.bank] |= pg_bit;
                } else {
                    s.port_state[gpio.epd.pwrgood.port.bank] &= ~pg_bit;
                }
            }
            return;
        }
        switch (addr) {
            startup.scb_vtor_addr => s.vtor = val,
            startup.scb_cpacr_addr => s.cpacr = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_ctrl => s.mpu_ctrl = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_mair0 => s.mpu_mair0 = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_rlar => {
                if ((val & 1) != 0) s.mpu_regions_written += 1 else s.mpu_slots_cleared += 1;
            },
            memory_map.sdram.base + 0x0010_0000 => s.sdram_scratch = val,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1 => s.ospi_xip_enabled = (val & sdram_ospi_init.nor_xip.cmctl_xipen) != 0,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdctl0 => {
                if ((val & hal_mmio.ospi0.cdctl0_trreq) != 0) s.ospi_ints |= hal_mmio.ospi0.ints_cmdcmp;
            },
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_intc => s.ospi_ints &= ~val,
            cpu_ctrl.base + cpu_ctrl.off_cpu1_initvtor => s.cpu1_initvtor = val,
            else => {},
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "VBTBKR words 0..5 stay strictly disjoint from RTC backup slots 8..23 and deep wake clears DPSIFR4..5" {
    // Compile-time contract: BootControlBlock occupies words 0..5 (bytes 0..23), disjoint from words 8..23 (bytes 32..95).
    comptime {
        const bcb_words = @sizeOf(BootControlBlock) / 4;
        if (bcb_words != 6) @compileError("BootControlBlock must occupy VBTBKR words 0..5");
    }

    var hw: FakeBoardHw = .{};
    // Seed VBTBKR words 6..31 (including RTC A/B backup slots 8..23) with sentinel words.
    for (6..hw.vbtbkr.len) |idx| {
        hw.vbtbkr[idx] = 0xA500_0000 | @as(u32, @intCast(idx));
    }

    // Zero crash_loop_threshold must clamp to >= 1 so a healthy cold boot never enters safe mode.
    var cpu0 = try initCpu0Board(hw.bus(), .{ .crash_loop_threshold = 0 });
    try std.testing.expectEqual(BootMode.cold_boot, cpu0.boot_mode);
    try std.testing.expect(!cpu0.isSafeMode());
    cpu0.confirmHealthy();

    // Corrupt VBTBKR[0..5] CRC must reset cleanly without touching VBTBKR[6..31].
    hw.vbtbkr[2] ^= 0x00FF_0000;
    try std.testing.expectEqual(@as(?BootControlBlock, null), readBootControl(hw.bus()));
    const cpu0_reinit = try initCpu0Board(hw.bus(), .{});
    try std.testing.expectEqual(@as(u32, 1), cpu0_reinit.boot_control.total_boots);

    // Every word in VBTBKR[6..31] (especially RTC backup slots 8..23) must remain bit-exact.
    for (6..hw.vbtbkr.len) |idx| {
        try std.testing.expectEqual(@as(u32, 0xA500_0000 | @as(u32, @intCast(idx))), hw.vbtbkr[idx]);
    }

    // Startup validation failures abort early before mutating board handles.
    var bad_cfg: Cpu0InitConfig = .{};
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, initCpu0Board(hw.bus(), bad_cfg));

    // Re-init idempotency on CPU1 with require_cpu0_magic=false and repeated init.
    const c1_a = try initCpu1Board(hw.bus(), .{ .require_cpu0_magic = false });
    const c1_b = try initCpu1Board(hw.bus(), .{ .require_cpu0_magic = true });
    try std.testing.expectEqual(c1_a.dma_tx_channel, c1_b.dma_tx_channel);

    // Deep wake clears all 6 DPSIFR registers including DPSIFR4 (IRQ20 cover) and DPSIFR5 (IRQ29 power button).
    const DpsifrSpy = struct {
        cleared_mask: u8 = 0,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0xFF;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            for (sysc_regs.off_dpsifr, 0..) |off, i| {
                if (addr == sysc_regs.base + off and val == 0) self.cleared_mask |= (@as(u8, 1) << @intCast(i));
            }
        }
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
    var spy: DpsifrSpy = .{};
    clearLpmWakeState(spy.bus(), true);
    try std.testing.expectEqual(@as(u8, 0b11_1111), spy.cleared_mask);
}

test "EPD_PWRGOOD timeout aborts HV bringup before asserting VCOM_CTRL and rolls back rails" {
    var hw: FakeBoardHw = .{ .epd_pwrgood_fault = true };
    const res = try initCpu0Board(hw.bus(), .{ .epd_pwrgood_poll_limit = 8 });
    try std.testing.expect(!res.isReady());
    try std.testing.expectEqual(bringup.Phase.safe_halted, res.bringup_phase);
    const fr = res.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bringup.Step.epd_hv_init, fr.failed_step);
    try std.testing.expectEqual(bringup.FaultCode.epd_hv_fault, fr.fault_code);
    try std.testing.expect(!hw.pinHigh(gpio.epd.vcom_ctrl));
    try std.testing.expect(!hw.pinHigh(gpio.epd.pwrup));
    try std.testing.expect(!hw.pinHigh(gpio.epd.wakeup));
}

test "hardwareProbes validates TPS25751S, MAX17261, and TMP1075 over RIIC2 and fails closed on faults" {
    const MockI2cPwr = struct {
        wet_port_n: bool = true,
        pd_nack: bool = false,
        vcell_raw: u16 = 49920,
        temp_raw: u16 = 0x2200,
        gauge_status: u16 = 0x0002,
        gauge_ez_writes: usize = 0,
        tmp_tlow_raw: u16 = 0,
        tmp_thigh_raw: u16 = 0,
        active_addr: u7 = 0,
        reg_ptr: u8 = 0,
        tx_index: usize = 0,
        tx_buf: [4]u8 = @splat(0),
        rx_stage: [8]u8 = @splat(0),
        rx_pos: usize = 0,
        rx_primed: bool = false,
        nack_flag: bool = false,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2) return 0;
            if (off == hal_mmio.riic.off_icsr2) {
                return if (s.nack_flag) hal_mmio.riic.icsr2_nackf else (hal_mmio.riic.icsr2_tdre | (1 << 6) | (1 << 5));
            }
            if (off == hal_mmio.riic.off_icdrr) {
                if (!s.rx_primed) {
                    s.rx_primed = true;
                    return 0xFF;
                }
                const b = if (s.rx_pos < s.rx_stage.len) s.rx_stage[s.rx_pos] else 0;
                s.rx_pos += 1;
                return b;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == hal_mmio.riic.off_iccr2) {
                if ((val & (hal_mmio.riic.iccr2_st | hal_mmio.riic.iccr2_rs)) != 0) {
                    s.tx_index = 0;
                    s.rx_pos = 0;
                    s.rx_primed = false;
                    s.nack_flag = false;
                }
                return;
            }
            if (off == hal_mmio.riic.off_icdrt) {
                if (s.tx_index == 0) {
                    s.active_addr = @truncate(val >> 1);
                    const is_read = (val & 1) != 0;
                    if (s.active_addr == i2c.addr.tps25751_port_a and s.pd_nack) {
                        s.nack_flag = true;
                    } else if (is_read) {
                        s.stageRead();
                    }
                } else {
                    if (s.tx_index - 1 < s.tx_buf.len) s.tx_buf[s.tx_index - 1] = val;
                    if (s.tx_index == 1) s.reg_ptr = val;
                    if (s.tx_index == 3) {
                        const word_be = (@as(u16, s.tx_buf[1]) << 8) | s.tx_buf[2];
                        const word_le = @as(u16, s.tx_buf[1]) | (@as(u16, s.tx_buf[2]) << 8);
                        if (s.active_addr == i2c.addr.tmp1075 and s.reg_ptr == 0x02) s.tmp_tlow_raw = word_be;
                        if (s.active_addr == i2c.addr.tmp1075 and s.reg_ptr == 0x03) s.tmp_thigh_raw = word_be;
                        if (s.active_addr == i2c.addr.max17261) {
                            if (s.reg_ptr == 0x00) s.gauge_status = word_le else s.gauge_ez_writes += 1;
                        }
                    }
                }
                s.tx_index += 1;
            }
        }
        fn stageRead(s: *@This()) void {
            s.rx_stage = @splat(0);
            if (s.active_addr == i2c.addr.tps25751_port_a and s.reg_ptr == 0x03) {
                s.rx_stage[0] = 4;
                s.rx_stage[1] = 'A';
                s.rx_stage[2] = 'P';
                s.rx_stage[3] = 'P';
                s.rx_stage[4] = ' ';
            } else if (s.active_addr == i2c.addr.max17261 and s.reg_ptr == 0x21) {
                s.rx_stage[0] = 0x33;
                s.rx_stage[1] = 0x40;
            } else if (s.active_addr == i2c.addr.max17261 and s.reg_ptr == 0x00) {
                s.rx_stage[0] = @truncate(s.gauge_status & 0xFF);
                s.rx_stage[1] = @truncate(s.gauge_status >> 8);
            } else if (s.active_addr == i2c.addr.max17261 and s.reg_ptr == 0x09) {
                s.rx_stage[0] = @truncate(s.vcell_raw & 0xFF);
                s.rx_stage[1] = @truncate(s.vcell_raw >> 8);
            } else if (s.active_addr == i2c.addr.tmp1075 and s.reg_ptr == 0x0F) {
                s.rx_stage[0] = 0x75;
                s.rx_stage[1] = 0x00;
            } else if (s.active_addr == i2c.addr.tmp1075 and s.reg_ptr == 0x00) {
                s.rx_stage[0] = @truncate(s.temp_raw >> 8);
                s.rx_stage[1] = @truncate(s.temp_raw & 0xFF);
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const p0_pcntr2 = hal_mmio.port_io.port0_base + hal_mmio.port_io.off_pcntr2;
            if (addr == p0_pcntr2 and s.wet_port_n) {
                return @as(u32, 1) << gpio.power.wet_port_fault_n.port.pin;
            }
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    const probes = hardwareProbes();
    var ok_hw: MockI2cPwr = .{};
    try std.testing.expectEqual(bringup.StepOutcome.ok, probes.probePdChargerProxy.?(probes.ptr, ok_hw.bus()));
    try std.testing.expectEqual(bringup.StepOutcome.ok, probes.checkFuelGaugePor.?(probes.ptr, ok_hw.bus(), 6000));
    try std.testing.expectEqual(@as(usize, 4), ok_hw.gauge_ez_writes);
    try std.testing.expectEqual(@as(u16, 0), ok_hw.gauge_status & 0x0002);
    // Second call skips EZ POR init once Status.POR is cleared.
    try std.testing.expectEqual(bringup.StepOutcome.ok, probes.checkFuelGaugePor.?(probes.ptr, ok_hw.bus(), 6000));
    try std.testing.expectEqual(@as(usize, 4), ok_hw.gauge_ez_writes);
    try std.testing.expectEqual(bringup.StepOutcome.ok, probes.checkThermalGate.?(probes.ptr, ok_hw.bus(), 55));
    try std.testing.expectEqual(@as(u16, 0x4100), ok_hw.tmp_tlow_raw); // 65 C
    try std.testing.expectEqual(@as(u16, 0x4B00), ok_hw.tmp_thigh_raw); // 75 C

    var pd_fail: MockI2cPwr = .{ .pd_nack = true };
    try std.testing.expectEqual(bringup.StepOutcome{ .fault = .pd_proxy_failed }, probes.probePdChargerProxy.?(probes.ptr, pd_fail.bus()));
    var wet_fail: MockI2cPwr = .{ .wet_port_n = false };
    try std.testing.expectEqual(bringup.StepOutcome{ .fault = .wet_port_fault }, probes.probePdChargerProxy.?(probes.ptr, wet_fail.bus()));
    var uv_fail: MockI2cPwr = .{ .vcell_raw = 32000 };
    try std.testing.expectEqual(bringup.StepOutcome{ .fault = .battery_undervoltage }, probes.checkFuelGaugePor.?(probes.ptr, uv_fail.bus(), 6000));
    var hot_fail: MockI2cPwr = .{ .temp_raw = 0x5000 };
    try std.testing.expectEqual(bringup.StepOutcome{ .fault = .over_temperature_abort }, probes.checkThermalGate.?(probes.ptr, hot_fail.bus(), 55));
}

test "boot pinmux, MSTPCR ungating, IIC1_CAM FMPE, and touch >=10ms power sequence match Rev 1.1" {
    var hw: FakeBoardHw = .{};
    _ = try initCpu0Board(hw.bus(), .{});

    // 1. VBTICTLR.VCH0..2INEN cleared; PWPR + PWPRS unlocked and re-locked; Rev 1.1 PFS workarounds applied.
    try std.testing.expectEqual(@as(u8, 0), hw.vbtictlr & sysc_regs.vbtictlr_vch_mask);
    try std.testing.expect(hw.pwpr_unlocked_seen and hw.pwprs_unlocked_seen);
    try std.testing.expectEqual(hal_mmio.port_io.pwpr_b0wi, hw.pwpr);
    try std.testing.expectEqual(hal_mmio.port_io.pwpr_b0wi, hw.pwprs);
    const pfsOf = struct {
        fn get(h: *const FakeBoardHw, p: mcu.PortId) u32 {
            return h.pfs_regs[@as(usize, p.bank) * 16 + @as(usize, p.pin)];
        }
    }.get;
    try std.testing.expect((pfsOf(&hw, gpio.power.kill_n.port) & (1 << 6)) != 0); // P207 NCODR=1
    // Rev 1.1 ECO: EPD_LEH (P110 GTIOC9B) & EPD_OEH (PA07 GTIOC7A) use GPT PSEL=0x03, PMR=1; vacated P814/P514 stay PMR=0.
    try std.testing.expectEqual(@as(u32, (0x03 << 24) | (1 << 16)), pfsOf(&hw, gpio.epd.leh.port) & ((0x1F << 24) | (1 << 16)));
    try std.testing.expectEqual(@as(u32, (0x03 << 24) | (1 << 16)), pfsOf(&hw, gpio.epd.oeh.port) & ((0x1F << 24) | (1 << 16)));
    try std.testing.expect((pfsOf(&hw, mcu.PortId.init(0x8, 14)) & (1 << 16)) == 0); // vacated P814 PMR=0
    try std.testing.expect((pfsOf(&hw, mcu.PortId.init(0x5, 14)) & (1 << 16)) == 0); // vacated P514 PMR=0
    // Rev 1.1 ECO: AUDIO_THERM_ALERT_N (P805 IRQ30) & AUDIO_ADC_INT_N (PC13 IRQ1) set ISEL=1; vacated P108/P908 & P408 stay ISEL=0.
    try std.testing.expect((pfsOf(&hw, gpio.audio.therm_alert_n.port) & (1 << 14)) != 0); // P805 ISEL=1
    try std.testing.expect((pfsOf(&hw, gpio.audio.adc_int_n.port) & (1 << 14)) != 0); // PC13 ISEL=1
    try std.testing.expect((pfsOf(&hw, mcu.PortId.init(0x1, 8)) & (1 << 14)) == 0); // vacated P108 ISEL=0
    try std.testing.expect((pfsOf(&hw, mcu.PortId.init(0x9, 8)) & (1 << 14)) == 0); // vacated P908 ISEL=0
    try std.testing.expect((pfsOf(&hw, mcu.PortId.init(0x4, 8)) & (1 << 14)) == 0); // P408 ISEL=0
    // Rev 1.1 ECO: internal SD NAND (SCI7_C PSEL=0x05) & USB_PORTB_HUB_EN (P806 GPIO_OUT).
    try std.testing.expectEqual(@as(u32, (0x05 << 24) | (1 << 16)), pfsOf(&hw, gpio.internal_sd_nand.sck.port) & ((0x1F << 24) | (1 << 16)));
    try std.testing.expectEqual(@as(u32, 1 << 2), pfsOf(&hw, gpio.usb.portb_hub_en.port) & ((1 << 16) | (1 << 2)));

    // 2. MSTPCR ungated for DMAC0/1, OSPI0, USBHS, AGT0, ADC_B, GPT8/12/13; USBFS bit 11 remains stopped (1).
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[0] & ((@as(u32, 1) << 22) | (@as(u32, 1) << 23)));
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[1] & ((@as(u32, 1) << 12) | (@as(u32, 1) << 16)));
    try std.testing.expect((hw.mstp[1] & (@as(u32, 1) << 11)) != 0); // USBFS stays stopped
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[3] & ((@as(u32, 1) << 5) | (@as(u32, 1) << 21)));
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[4] & ((@as(u32, 1) << 18) | (@as(u32, 1) << 19) | (@as(u32, 1) << 27)));

    // 3. IIC1_CAM enables Fast-mode Plus (ICFER.FMPE=1), RIIC0/2 keep FMPE=0; PERIPH_5V_EN asserted before EPD HV.
    try std.testing.expect((hw.riic_icfer[1] & hal_mmio.riic.icfer_fmpe) != 0);
    try std.testing.expect((hw.riic_icfer[0] & hal_mmio.riic.icfer_fmpe) == 0);
    try std.testing.expect((hw.riic_icfer[2] & hal_mmio.riic.icfer_fmpe) == 0);
    try std.testing.expect(hw.pinHigh(gpio.power.periph_5v_en));

    // 4. Touch power-up enforces >= 10 ms settle between TP_PWR_EN and TP_XRES_N.
    const TouchClk = struct {
        hw_ref: *FakeBoardHw,
        delay_seen_ms: u32 = 0,
        pwr_high_during_delay: bool = false,
        xres_low_during_delay: bool = false,
        fn now(_: *anyopaque) u64 {
            return 0;
        }
        fn delay(raw: *anyopaque, ms: u32) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.delay_seen_ms += ms;
            self.pwr_high_during_delay = self.hw_ref.pinHigh(gpio.touch.pwr_en);
            self.xres_low_during_delay = !self.hw_ref.pinHigh(gpio.touch.xres_n);
        }
    };
    var tc: TouchClk = .{ .hw_ref = &hw };
    var clk = bsp_bindings.HardwareClock.init(&tc, TouchClk.now, TouchClk.delay);
    powerUpTouchController(hw.bus(), &clk);
    try std.testing.expect(tc.delay_seen_ms >= 10);
    try std.testing.expect(tc.pwr_high_during_delay and tc.xres_low_during_delay);
    try std.testing.expect(hw.pinHigh(gpio.touch.pwr_en) and hw.pinHigh(gpio.touch.xres_n));
}

test "single fault followed by 3 clean warm resets does not permanently latch VBATT safe mode" {
    var hw: FakeBoardHw = .{
        .rstsr0 = 0,
        .rstsr1 = 0,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
    };
    var crash: startup.CrashRecord = .{
        .core_id = @backingInt(startup.CoreId.cpu0_m85),
        .fault_kind = @backingInt(startup.FaultKind.hard_fault),
        .boot_count = 1,
        .pc = 0x0200_4444,
        .lr = 0x0200_4401,
        .sp = 0x2000_FC00,
    };
    crash.finalize();
    startup.writeCrashRecord(hw.bus(), &crash);

    // Boot 1 after fault: consumes & clears NOINIT_CRASHLOG, consecutive_crash_boots == 1 (not safe mode).
    var b1 = try initCpu0Board(hw.bus(), .{ .run_selftest = false });
    try std.testing.expect(!b1.isSafeMode());
    try std.testing.expectEqual(@as(u16, 1), b1.boot_control.consecutive_crash_boots);
    try std.testing.expect(b1.prior_crash != null);
    try std.testing.expectEqual(@as(?startup.CrashRecord, null), startup.readCrashRecord(hw.bus()));

    // Boots 2..4: clean warm resets without new faults must NOT increment consecutive_crash_boots or latch safe mode.
    for (0..3) |_| {
        const bn = try initCpu0Board(hw.bus(), .{ .run_selftest = false });
        try std.testing.expect(!bn.isSafeMode());
        try std.testing.expectEqual(@as(u16, 1), bn.boot_control.consecutive_crash_boots);
        try std.testing.expectEqual(@as(?startup.CrashRecord, null), bn.prior_crash);
    }

    // confirmHealthy() clears consecutive_crash_boots back to 0.
    b1.confirmHealthy();
    const after_ok = readBootControl(hw.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 0), after_ok.consecutive_crash_boots);
    try std.testing.expectEqual(@as(u8, 0), after_ok.safe_mode_latched);
}
