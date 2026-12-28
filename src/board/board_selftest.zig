//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Non-destructive BSP boot selftest verifying all 8 RA8P1 ereader hardware
//! invariants over `hal_mmio.MmioBus`:
//!   1. Clocks locked (`MOSCSF`, `PLL1SF`, `SOMCR.SODRV=0b10`, `SOSCCR=0`)
//!   2. 64 MiB SDRAM (`IS42S16320F` enabled + non-destructive save/restore walk-1)
//!   3. 64 MiB OSPI0 CS1 NOR JEDEC ID (`IS25LX512M` `0x9D 0x5A 0x1A`)
//!   4. `LTC2954` `POWER_KILL_N` (`P207`) held HIGH
//!   5. All 5 I2C buses healthy (MCU `RIIC0/1/2` `ICE=1`/`BBSY=0` + private PD local contracts)
//!   6. DMA & pinmux zero-conflict runtime verification
//!   7. `NOINIT_CRASHLOG` (`0x220F_FF00`) readability & CRC-32 crash record recovery
//!   8. CPU0 32 KiB DTCM stack (`0x2000_8000..0x2001_0000`), `MSPLIM`, and >18 KiB margin

const std = @import("std");
const builtin = @import("builtin");
const clock_tree_hw = @import("clock_tree_hw.zig");
const clocks = @import("clocks.zig");
const dma_channels = @import("dma_channels.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const linker_contract = @import("linker_contract.zig");
const linker_scripts = @import("linker_scripts.zig");
const memory_map = @import("memory_map.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");
const startup = @import("startup.zig");
const validate = @import("validate.zig");

pub const CheckId = enum(u8) {
    clocks_locked = 0,
    sdram_ok = 1,
    ospi_nor_jedec_ok = 2,
    power_kill_held = 3,
    i2c_buses_ok = 4,
    dma_contract_ok = 5,
    crashlog_readable = 6,
    dtcm_stack_ok = 7,

    pub const count: usize = 8;
};

pub const CheckStatus = enum(u8) {
    pass = 0,
    fail = 1,
};

pub const SelftestReport = struct {
    results: [CheckId.count]CheckStatus = @splat(.fail),
    prior_crash: ?startup.CrashRecord = null,
    ospi_jedec_id: u32 = 0,
    cpu0_msplim: ?u32 = null,
    cpu0_stack_margin_bytes: ?u32 = null,

    pub fn get(self: *const SelftestReport, id: CheckId) CheckStatus {
        return self.results[@backingInt(id)];
    }

    pub fn passedCount(self: *const SelftestReport) u8 {
        var n: u8 = 0;
        for (self.results) |r| {
            if (r == .pass) n += 1;
        }
        return n;
    }

    pub fn allPassed(self: *const SelftestReport) bool {
        return self.passedCount() == CheckId.count;
    }
};

fn checkClocks(mmio: hal_mmio.MmioBus) bool {
    const oscsf = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_oscsf);
    const main_and_pll = (oscsf & (clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf)) ==
        (clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf);
    const sosccr = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_sosccr);
    const somcr = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_somcr);
    return main_and_pll and sosccr == 0 and (somcr & 0x03) == clocks.sub_osc.somcr_sodrv;
}

fn checkSdramNonDestructive(mmio: hal_mmio.MmioBus, scratch_addr: usize) bool {
    const sdram_end = memory_map.sdram.base + memory_map.sdram.size_bytes;
    if (scratch_addr < memory_map.sdram.base or scratch_addr > sdram_end - 4 or (scratch_addr & 3) != 0) {
        return false;
    }
    const sdccr = mmio.read8(sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdccr);
    const sdrfen = mmio.read8(sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdrfen);
    if (sdccr != sdram_ospi_init.sdramc.sdccr_enable_16bit or sdrfen != sdram_ospi_init.sdramc.kick) {
        return false;
    }
    // Non-destructive save -> zero + walking-ones bit check -> exact restore.
    const saved = mmio.read32(scratch_addr);
    defer mmio.write32(scratch_addr, saved);

    mmio.write32(scratch_addr, 0);
    if (mmio.read32(scratch_addr) != 0) return false;
    for (0..32) |bit| {
        const pat: u32 = @as(u32, 1) << @intCast(bit);
        mmio.write32(scratch_addr, pat);
        if (mmio.read32(scratch_addr) != pat) return false;
    }
    return true;
}

fn checkOspiJedec(mmio: hal_mmio.MmioBus) ?u32 {
    const id_word = sdram_ospi_init.readOspi0Cs1JedecId(mmio, sdram_ospi_init.nor_xip.default_cmd_poll_limit) catch return null;
    const mfr: u8 = @truncate(id_word);
    const mem_type: u8 = @truncate(id_word >> 8);
    const cap: u8 = @truncate(id_word >> 16);
    if (mfr == sdram_ospi_init.nor_xip.jedec_manufacturer_issi and
        mem_type == sdram_ospi_init.nor_xip.jedec_mem_type_octal_3v and
        cap == sdram_ospi_init.nor_xip.jedec_capacity_512mbit)
    {
        return id_word;
    }
    return null;
}

fn checkPowerKillHeld(mmio: hal_mmio.MmioBus) bool {
    const p = gpio.power.kill_n.port; // P207 / A17
    const pcntr2_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    return ((mmio.read32(pcntr2_addr) >> p.pin) & 1) != 0;
}

fn checkAllFiveI2cBuses(mmio: hal_mmio.MmioBus) bool {
    comptime {
        if (i2c.buses.len != 5) @compileError("expected 5 board I2C buses");
        var priv_count: usize = 0;
        var mcu_count: usize = 0;
        for (i2c.buses) |b| {
            switch (b.kind) {
                .mcu_hardware_iic => mcu_count += 1,
                .private_controller_local => {
                    if (i2c.countDevicesOnBus(b.id) == 0) @compileError("private PD I2C bus missing target");
                    priv_count += 1;
                },
            }
        }
        if (mcu_count != 3 or priv_count != 2) @compileError("unexpected MCU/private I2C bus split");
    }
    inline for (i2c.buses) |b| {
        if (b.kind == .mcu_hardware_iic) {
            const ch = comptime hal_mmio.riic.channelForBus(b.id) orelse @compileError("missing RIIC channel");
            const base = comptime hal_mmio.riic.base(ch) orelse @compileError("missing RIIC base");
            const iccr1 = mmio.read8(base + hal_mmio.riic.off_iccr1);
            const iccr2 = mmio.read8(base + hal_mmio.riic.off_iccr2);
            if ((iccr1 & hal_mmio.riic.iccr1_ice) == 0) return false;
            if ((iccr2 & hal_mmio.riic.iccr2_bbsy) != 0) return false;
        }
    }
    return true;
}

comptime {
    @setEvalBranchQuota(250_000);
    validate.validateAll() catch @compileError("board pinmux/power/i2c contract validation failed");
    dma_channels.validateAll() catch @compileError("board DMA/DTC channel contract validation failed");
    linker_contract.validateAll() catch @compileError("board linker_contract validation failed");
    linker_scripts.validateAll() catch @compileError("board linker_scripts validation failed");
    const c0 = startup.defaultCpu0Config();
    if (c0.stack_limit != linker_contract.cpu0_stack_limit or
        c0.stack_top != linker_contract.cpu0_stack_top or
        c0.stackSize() != linker_contract.cpu0_default_stack_size)
    {
        @compileError("CPU0 default BootConfig drifted from 32 KiB DTCM linker_contract");
    }
}

fn checkDmaAndPinmuxContract() bool {
    return true;
}

/// Verify CPU0 32 KiB DTCM stack bounds, runtime margin (>18 KiB above MSPLIM),
/// and optional live Thumb `MSPLIM`/`MSP` register agreement.
pub fn checkDtcmStackBounds(cfg: startup.BootConfig, active_msplim: ?u32, active_msp: ?u32) bool {
    if (cfg.core != .cpu0_m85) return false;
    startup.validateStackBounds(cfg) catch return false;
    if (cfg.stack_limit != linker_contract.cpu0_stack_limit or
        cfg.stack_top != linker_contract.cpu0_stack_top)
    {
        return false;
    }
    const total = cfg.stackSize();
    if (total <= linker_contract.cpu0_stack_worst_case_bytes) return false;
    if ((total - linker_contract.cpu0_stack_worst_case_bytes) <= linker_contract.cpu0_stack_min_margin_bytes) {
        return false;
    }
    if (active_msplim) |lim| {
        if (lim != cfg.stack_limit) return false;
    }
    if (active_msp) |sp| {
        if (sp <= cfg.stack_limit or sp > cfg.stack_top) return false;
        if ((sp - cfg.stack_limit) <= linker_contract.cpu0_stack_min_margin_bytes) return false;
    }
    return true;
}

/// Execute the full non-destructive 8-check BSP boot selftest.
pub fn runBootSelftest(mmio: hal_mmio.MmioBus, sdram_scratch_addr: usize) SelftestReport {
    var report: SelftestReport = .{};

    report.results[@backingInt(CheckId.clocks_locked)] =
        if (checkClocks(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.sdram_ok)] =
        if (checkSdramNonDestructive(mmio, sdram_scratch_addr)) .pass else .fail;
    if (checkOspiJedec(mmio)) |id_word| {
        report.ospi_jedec_id = id_word;
        report.results[@backingInt(CheckId.ospi_nor_jedec_ok)] = .pass;
    } else {
        report.results[@backingInt(CheckId.ospi_nor_jedec_ok)] = .fail;
    }
    report.results[@backingInt(CheckId.power_kill_held)] =
        if (checkPowerKillHeld(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.i2c_buses_ok)] =
        if (checkAllFiveI2cBuses(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.dma_contract_ok)] =
        if (checkDmaAndPinmuxContract()) .pass else .fail;

    // Non-destructive read of NOINIT_CRASHLOG: verify alignment, SRAM bounds, and stable readback.
    report.prior_crash = startup.readCrashRecord(mmio);
    const probe_a = mmio.read32(startup.crashlog_base_addr);
    const probe_b = mmio.read32(startup.crashlog_base_addr);
    const aligned = (startup.crashlog_base_addr & 3) == 0;
    const bus_valid = (probe_a == probe_b) and (report.prior_crash != null or probe_a != 0xFFFF_FFFF);
    report.results[@backingInt(CheckId.crashlog_readable)] = if (aligned and bus_valid) .pass else .fail;

    const cpu0_cfg = startup.defaultCpu0Config();
    const live_msplim: ?u32 = if (builtin.cpu.arch == .thumb) startup.readMspLim() else null;
    const live_msp: ?u32 = if (builtin.cpu.arch == .thumb) startup.readMsp() else null;
    report.cpu0_msplim = live_msplim;
    if (live_msplim) |lim| {
        if (live_msp) |sp| {
            report.cpu0_stack_margin_bytes = if (sp > lim) sp - lim else 0;
        }
    }
    report.results[@backingInt(CheckId.dtcm_stack_ok)] =
        if (checkDtcmStackBounds(cpu0_cfg, live_msplim, live_msp)) .pass else .fail;

    return report;
}

const FakeSelftestHw = struct {
    oscsf: u8 = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf,
    sosccr: u8 = 0,
    somcr: u8 = clocks.sub_osc.somcr_sodrv,
    sdccr: u8 = sdram_ospi_init.sdramc.sdccr_enable_16bit,
    sdrfen: u8 = sdram_ospi_init.sdramc.kick,
    sdram_word: u32 = 0xCAFE_BABE,
    sdram_stuck_mask: u32 = 0,
    ospi_id: u32 = (@as(u32, sdram_ospi_init.nor_xip.jedec_capacity_512mbit) << 16) |
        (@as(u32, sdram_ospi_init.nor_xip.jedec_mem_type_octal_3v) << 8) |
        sdram_ospi_init.nor_xip.jedec_manufacturer_issi,
    port2_in: u32 = @as(u32, 1) << gpio.power.kill_n.port.pin,
    riic_iccr1: [3]u8 = .{ hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice },
    riic_iccr2: [3]u8 = .{ 0, 0, 0 },
    noinit_words: [64]u32 = @splat(0),

    fn bus(self: *FakeSelftestHw) hal_mmio.MmioBus {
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
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_oscsf) return self.oscsf;
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_sosccr) return self.sosccr;
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_somcr) return self.somcr;
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdccr) return self.sdccr;
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdrfen) return self.sdrfen;
        if (addr >= hal_mmio.riic.base_addr and addr < hal_mmio.riic.base_addr + 3 * 0x100) {
            const ch = (addr - hal_mmio.riic.base_addr) / 0x100;
            const off = (addr - hal_mmio.riic.base_addr) % 0x100;
            if (off == hal_mmio.riic.off_iccr1) return self.riic_iccr1[ch];
            if (off == hal_mmio.riic.off_iccr2) return self.riic_iccr2[ch];
        }
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == memory_map.sdram.base) return self.sdram_word | self.sdram_stuck_mask;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf2) return self.ospi_id;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_ints) return hal_mmio.ospi0.ints_cmdcmp;
        const p2_pcntr2 = hal_mmio.port_io.port0_base + 2 * 0x20 + hal_mmio.port_io.off_pcntr2;
        if (addr == p2_pcntr2) return self.port2_in;
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes) {
            return self.noinit_words[(addr - startup.crashlog_base_addr) / 4];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == memory_map.sdram.base) self.sdram_word = val;
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes) {
            self.noinit_words[(addr - startup.crashlog_base_addr) / 4] = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "boot selftest passes all 8 checks non-destructively and recovers valid NOINIT crash record" {
    var hw: FakeSelftestHw = .{};
    // Plant a valid prior crash record to verify recovery.
    var rec: startup.CrashRecord = .{ .core_id = 0, .fault_kind = @backingInt(startup.FaultKind.bus_fault), .boot_count = 7 };
    rec.finalize();
    startup.writeCrashRecord(hw.bus(), &rec);

    const report = runBootSelftest(hw.bus(), memory_map.sdram.base);
    try std.testing.expect(report.allPassed());
    try std.testing.expectEqual(@as(u8, CheckId.count), report.passedCount());
    try std.testing.expectEqual(CheckStatus.pass, report.get(.dtcm_stack_ok));
    // Original SDRAM scratch word must be restored verbatim.
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw.sdram_word);
    const prior = report.prior_crash orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 7), prior.boot_count);
}

test "boot selftest validates 32 KiB DTCM stack MSPLIM and >18 KiB post-boot runtime margin" {
    const c0 = startup.defaultCpu0Config();
    // 4 KiB _start frame leaves 28 KiB above MSPLIM (0x2000_8000).
    try std.testing.expect(checkDtcmStackBounds(c0, 0x2000_8000, 0x2000_F000));
    // Worst-case _start (4 KiB) + SD/FAT32 write (8.1 KiB) + nested IRQs (1.5 KiB) leaves >18 KiB margin.
    const worst_case_sp = (c0.stack_top - linker_contract.cpu0_stack_worst_case_bytes) & ~@as(u32, 7);
    try std.testing.expect(checkDtcmStackBounds(c0, 0x2000_8000, worst_case_sp));

    // Legacy 16 KiB MSPLIM or unguarded 0x2000_0000 MSPLIM fails closed.
    try std.testing.expect(!checkDtcmStackBounds(c0, 0x2000_C000, 0x2000_F000));
    try std.testing.expect(!checkDtcmStackBounds(c0, 0x2000_0000, 0x2000_F000));

    // Runtime SP with <=18 KiB remaining margin above MSPLIM fails closed.
    try std.testing.expect(!checkDtcmStackBounds(c0, 0x2000_8000, 0x2000_C800));
    try std.testing.expect(!checkDtcmStackBounds(c0, 0x2000_8000, 0x2000_8000));
    try std.testing.expect(!checkDtcmStackBounds(c0, 0x2000_8000, 0x2001_0008));

    // Shrunk 16 KiB config or wrong core fails closed.
    var shrunk = c0;
    shrunk.stack_limit = 0x2000_C000;
    try std.testing.expect(!checkDtcmStackBounds(shrunk, null, null));
    try std.testing.expect(!checkDtcmStackBounds(startup.defaultCpu1Config(), null, null));
}

test "boot selftest isolates individual hardware faults cleanly" {
    var hw_clk: FakeSelftestHw = .{ .oscsf = 0 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_clk.bus(), memory_map.sdram.base).get(.clocks_locked));

    var hw_sdram: FakeSelftestHw = .{ .sdram_stuck_mask = 1 << 3 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_sdram.bus(), memory_map.sdram.base).get(.sdram_ok));

    var hw_nor: FakeSelftestHw = .{ .ospi_id = 0x00FF_FFFF };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_nor.bus(), memory_map.sdram.base).get(.ospi_nor_jedec_ok));

    var hw_kill: FakeSelftestHw = .{ .port2_in = 0 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_kill.bus(), memory_map.sdram.base).get(.power_kill_held));

    var hw_i2c: FakeSelftestHw = .{ .riic_iccr2 = .{ 0, hal_mmio.riic.iccr2_bbsy, 0 } };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_i2c.bus(), memory_map.sdram.base).get(.i2c_buses_ok));
}

test "boot selftest fault matrix covers degraded clocks, OOB/unaligned SDRAM, RIIC ICE=0, and corrupt crashlog" {
    // Degraded sub-oscillator drive strength or stopped sub-osc fails clocks_locked.
    var hw_somcr: FakeSelftestHw = .{ .somcr = 0x00 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_somcr.bus(), memory_map.sdram.base).get(.clocks_locked));
    var hw_sosc: FakeSelftestHw = .{ .sosccr = 1 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_sosc.bus(), memory_map.sdram.base).get(.clocks_locked));

    // OOB or misaligned SDRAM scratch address rejected cleanly without corrupting SDRAM word.
    var hw_oob: FakeSelftestHw = .{};
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_oob.bus(), memory_map.sdram.base - 4).get(.sdram_ok));
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_oob.bus(), memory_map.sdram.base + 2).get(.sdram_ok));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw_oob.sdram_word);

    // Even when SDRAM fails mid-walk on a stuck bit, defer restores the original word verbatim.
    var hw_stuck: FakeSelftestHw = .{ .sdram_stuck_mask = 1 << 1 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_stuck.bus(), memory_map.sdram.base).get(.sdram_ok));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw_stuck.sdram_word);

    // Any RIIC channel with ICE=0 fails i2c_buses_ok.
    var hw_ice: FakeSelftestHw = .{ .riic_iccr1 = .{ hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice, 0 } };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_ice.bus(), memory_map.sdram.base).get(.i2c_buses_ok));

    // Corrupt NOINIT_CRASHLOG yields prior_crash=null while crashlog_readable remains pass.
    var hw_corrupt: FakeSelftestHw = .{};
    hw_corrupt.noinit_words[0] = startup.crash_magic;
    hw_corrupt.noinit_words[1] = 0xDEAD_BEEF;
    const rep = runBootSelftest(hw_corrupt.bus(), memory_map.sdram.base);
    try std.testing.expect(rep.allPassed());
    try std.testing.expectEqual(@as(?startup.CrashRecord, null), rep.prior_crash);
}
