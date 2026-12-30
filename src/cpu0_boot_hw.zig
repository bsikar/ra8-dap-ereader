// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) boot-time and low-level board hardware helpers extracted
//! from `src/main.zig`: headphone jack-detect polarity decoders, emulator-only
//! SPI1 EPD display transport bridge, and the freestanding monotonic clock.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board");

/// Rev 1.1 PCB uses inverting `U459` (`SN74LVC1G14DBVR`) on NC `J402` (`NBA1-24-001`),
/// making `HP_JACK_DET_44_N` (`P010`) active-LOW (HIGH empty, LOW plugged), matching
/// `parts/amp_relay.zig` and `board.gpio.audio.hp_jack_det_44_n` (`.active_low`).
/// Set `rev11_u459_non_inverting = true` only on legacy boards populated with `SN74LVC1G17DBVR`.
pub const hp_jack_44_rev11_u459_active_high: bool = false;

const emu_spi1_base_addr: usize = 0x4035_C100;
const emu_spi1_off_spdr: usize = 0x00;
const emu_spi1_off_spcr: usize = 0x08;
const emu_spi1_spcr_spe: u32 = 0x0000_0001;

const epd_spi_cmd_begin: u8 = 0xF1;
const epd_spi_cmd_rle: u8 = 0xF2;
const epd_spi_cmd_lit: u8 = 0xF3;
const epd_spi_cmd_commit: u8 = 0xF4;

/// Decode 4.4mm balanced headphone jack insertion (`HP_JACK_DET_44_N`, `P010`),
/// accounting for Rev 1.1 `U459` (`SN74LVC1G14` inverting Schmitt -> active-LOW default)
/// vs optional non-inverting `SN74LVC1G17` (`rev11_u459_non_inverting = true` -> active-HIGH).
pub fn isHpJack44Inserted(pin_high: bool, rev11_u459_non_inverting: bool) bool {
    return if (rev11_u459_non_inverting) pin_high else !pin_high;
}

pub fn readHpJack44Inserted(mmio: board.hal_mmio.MmioBus, rev11_u459_non_inverting: bool) bool {
    const high = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_jack_det_44_n).readHigh();
    return isHpJack44Inserted(high, rev11_u459_non_inverting);
}

/// Decode 3.5mm SE headphone jack insertion (`HP_JACK_DET_35_N`, `P009`, `U444` active-LOW).
pub fn isHpJack35Inserted(pin_high: bool) bool {
    return !pin_high;
}

pub fn readHpJack35Inserted(mmio: board.hal_mmio.MmioBus) bool {
    const high = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_jack_det_35_n).readHigh();
    return isHpJack35Inserted(high);
}

fn emuSpi1SendByte(mmio: board.hal_mmio.MmioBus, byte: u8) void {
    mmio.write32(emu_spi1_base_addr + emu_spi1_off_spdr, byte);
    _ = mmio.read32(emu_spi1_base_addr + emu_spi1_off_spdr);
}

/// Emulator-only SPI1 RLE transport bridge (`parts/epd_spi_bridge.zig`).
/// Real silicon uses `board.epd_port9_driver.EpdPort9Driver`.
pub fn streamGray4FrameOverEmuSpi1(mmio: board.hal_mmio.MmioBus, fb: []const u8, mode: u8) void {
    // Cancel RA8P1 module-stop for SPI1 (MSTPCRB bit 18) and read back to settle.
    const mstpcrb_addr: usize = 0x4020_3004;
    const spi1_mstp_bit: u32 = @as(u32, 1) << 18;
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) & ~spi1_mstp_bit);
    _ = mmio.read32(mstpcrb_addr);
    mmio.barrier();
    mmio.write32(emu_spi1_base_addr + emu_spi1_off_spcr, emu_spi1_spcr_spe);
    emuSpi1SendByte(mmio, epd_spi_cmd_begin);

    var i: usize = 0;
    while (i < fb.len) {
        const first = fb[i];
        var run_len: usize = 1;
        while (i + run_len < fb.len and run_len < 256 and fb[i + run_len] == first) : (run_len += 1) {}
        if (run_len >= 3) {
            emuSpi1SendByte(mmio, epd_spi_cmd_rle);
            emuSpi1SendByte(mmio, @intCast(run_len - 1));
            emuSpi1SendByte(mmio, first);
            i += run_len;
            continue;
        }
        const lit_start = i;
        var lit_len: usize = 0;
        while (i + lit_len < fb.len and lit_len < 256) {
            if (i + lit_len + 2 < fb.len and fb[i + lit_len] == fb[i + lit_len + 1] and fb[i + lit_len] == fb[i + lit_len + 2]) break;
            lit_len += 1;
        }
        if (lit_len == 0) lit_len = 1;
        emuSpi1SendByte(mmio, epd_spi_cmd_lit);
        emuSpi1SendByte(mmio, @intCast(lit_len - 1));
        for (fb[lit_start .. lit_start + lit_len]) |b| emuSpi1SendByte(mmio, b);
        i += lit_len;
    }

    emuSpi1SendByte(mmio, epd_spi_cmd_commit);
    emuSpi1SendByte(mmio, mode);
    mmio.barrier();
}

pub const FreestandingClock = struct {
    pub const demcr_addr: usize = 0xE000_EDFC;
    pub const demcr_trcena: u32 = 1 << 24;
    pub const dwt_ctrl_addr: usize = 0xE000_1000;
    pub const dwt_ctrl_cyccntena: u32 = 1 << 0;
    pub const dwt_cyccnt_addr: usize = 0xE000_1004;
    pub const syst_rvr_addr: usize = 0xE000_E014;
    pub const syst_cvr_addr: usize = 0xE000_E018;
    pub const syst_val_mask: u32 = 0x00FF_FFFF;
    pub const cycles_per_ms: u64 = 960_000; // RA8P1 Cortex-M85 CPUCLK0 = 960 MHz (PLL1P)
    pub const unclocked_probe_spins: u32 = 64;

    now_ms: u64 = 1,
    last_cyccnt: u32 = 0,
    sub_cycles: u64 = 0,
    last_systick: u32 = 0,
    last_agt: u16 = 32_767,
    sub_agt_num: u64 = 0,
    dwt_seen: bool = false,
    systick_seen: bool = false,
    agt_seen: bool = false,
    mmio_valid: bool = false,

    pub fn start(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus) void {
        self.* = .{ .now_ms = @max(self.now_ms, 1) };
        mmio.write32(demcr_addr, mmio.read32(demcr_addr) | demcr_trcena);
        mmio.write32(dwt_cyccnt_addr, 0);
        mmio.write32(dwt_ctrl_addr, mmio.read32(dwt_ctrl_addr) | dwt_ctrl_cyccntena);
        self.last_cyccnt = mmio.read32(dwt_cyccnt_addr);
        self.last_systick = mmio.read32(syst_cvr_addr) & syst_val_mask;
        // Release AGT0 module-stop (MSTPCRD[5] = 0) BEFORE programming AGT0 registers on real silicon.
        board.hal_mmio.mstp.ungate(mmio, board.hal_mmio.mstp.off_mstpcrd, board.hal_mmio.mstp.mstpcrd_agt0);
        _ = board.hal_mmio.timers.startAgtPeriodic(mmio, 0, 32_767, 0x40, 0x00);
        if (board.hal_mmio.timers.agtBase(0)) |base| {
            self.last_agt = mmio.read16(base + board.hal_mmio.timers.off_agt);
            self.mmio_valid = true;
        }
    }

    /// Re-start AGT0 after `ungateBoardPeripherals()` while preserving monotonic `now_ms`.
    pub fn restartAgt0(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus) void {
        board.hal_mmio.mstp.ungate(mmio, board.hal_mmio.mstp.off_mstpcrd, board.hal_mmio.mstp.mstpcrd_agt0);
        _ = board.hal_mmio.timers.startAgtPeriodic(mmio, 0, 32_767, 0x40, 0x00);
        if (board.hal_mmio.timers.agtBase(0)) |base| {
            self.last_agt = mmio.read16(base + board.hal_mmio.timers.off_agt);
            self.mmio_valid = true;
        }
    }

    pub fn hasHardwareClock(self: *const FreestandingClock) bool {
        return self.dwt_seen or self.systick_seen or self.agt_seen;
    }

    fn addCycles(self: *FreestandingClock, delta: u64) u32 {
        self.sub_cycles +|= delta;
        const ms: u32 = @intCast(self.sub_cycles / cycles_per_ms);
        if (ms > 0) {
            self.sub_cycles -= @as(u64, ms) * cycles_per_ms;
            self.now_ms +|= ms;
        }
        return ms;
    }

    /// Read real elapsed ms from DWT_CYCCNT, SysTick, or AGT0 without fabricating
    /// `fallback_dt_ms` once any hardware counter is live.
    pub fn sampleDtMs(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus, fallback_dt_ms: u32) u32 {
        if (self.mmio_valid) {
            const cur_cyc = mmio.read32(dwt_cyccnt_addr);
            const delta_cyc = cur_cyc -% self.last_cyccnt;
            if (delta_cyc != 0) {
                self.dwt_seen = true;
                self.last_cyccnt = cur_cyc;
                return self.addCycles(delta_cyc);
            }
            if (self.dwt_seen) return 0;

            const rvr = mmio.read32(syst_rvr_addr) & syst_val_mask;
            if (rvr != 0) {
                const cur_syst = mmio.read32(syst_cvr_addr) & syst_val_mask;
                if (cur_syst != self.last_systick) {
                    const prev = self.last_systick;
                    self.last_systick = cur_syst;
                    self.systick_seen = true;
                    if (prev > rvr) return 0;
                    const delta_syst: u64 = if (prev >= cur_syst) prev - cur_syst else (@as(u64, rvr) + 1 - cur_syst) + prev;
                    return self.addCycles(delta_syst);
                }
                if (self.systick_seen) return 0;
            }

            if (board.hal_mmio.timers.agtBase(0)) |base| {
                const cur = mmio.read16(base + board.hal_mmio.timers.off_agt);
                if (cur != self.last_agt) {
                    self.agt_seen = true;
                    const delta: u64 = if (self.last_agt >= cur) self.last_agt - cur else (32_768 - @as(u64, cur)) + self.last_agt;
                    self.last_agt = cur;
                    self.sub_agt_num +|= delta * 1000;
                    const ms: u32 = @intCast(self.sub_agt_num / 32_768);
                    if (ms > 0) {
                        self.sub_agt_num -= @as(u64, ms) * 32_768;
                        self.now_ms +|= ms;
                    }
                    return ms;
                }
                if (self.agt_seen) return 0;
            }
        }
        self.now_ms +|= fallback_dt_ms;
        return fallback_dt_ms;
    }

    pub fn noteSleepMs(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus, agt_slept_ms: u32) u32 {
        const prev_cyc = self.last_cyccnt;
        const prev_syst = self.last_systick;
        const active_ms = self.sampleDtMs(mmio, 0);
        // If DWT or SysTick kept running across WFI (e.g. emulator or active core clock),
        // trust the cycle-accurate core counter rather than letting a coarse AGT0 step inflate `now_ms`.
        // Fall back to `agt_slept_ms` only when core counters genuinely froze (silicon WFI / Standby).
        const min_live_cycles: u64 = cycles_per_ms / 20;
        var core_clock_ran = (self.dwt_seen or self.systick_seen) and active_ms > 0;
        if (!core_clock_ran and self.mmio_valid) {
            if (self.dwt_seen) {
                if ((self.last_cyccnt -% prev_cyc) >= min_live_cycles) core_clock_ran = true;
            } else if (self.systick_seen) {
                const rvr = mmio.read32(syst_rvr_addr) & syst_val_mask;
                if (rvr != 0 and prev_syst <= rvr) {
                    const delta_syst: u64 = if (prev_syst >= self.last_systick)
                        prev_syst - self.last_systick
                    else
                        (@as(u64, rvr) + 1 - self.last_systick) + prev_syst;
                    if (delta_syst >= min_live_cycles) core_clock_ran = true;
                }
            }
        }
        if (core_clock_ran) return active_ms;
        if (agt_slept_ms <= active_ms) return active_ms;
        self.now_ms +|= agt_slept_ms - active_ms;
        if (self.mmio_valid) {
            self.last_cyccnt = mmio.read32(dwt_cyccnt_addr);
            self.last_systick = mmio.read32(syst_cvr_addr) & syst_val_mask;
        }
        return agt_slept_ms;
    }

    pub fn nowMs(ptr: *anyopaque) u64 {
        const self: *FreestandingClock = @ptrCast(@alignCast(ptr));
        if (self.mmio_valid) _ = self.sampleDtMs(board.hal_mmio.HardwareMmio.bus(), 0);
        return self.now_ms;
    }

    pub fn delayMsWithMmio(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus, ms: u32) void {
        if (ms == 0) return;
        _ = self.sampleDtMs(mmio, 0);
        const target_ms = self.now_ms +| ms;
        const start_cyc = self.sub_cycles;
        const start_agt = self.sub_agt_num;
        var unclocked_spins: u32 = 0;
        while (true) {
            _ = self.sampleDtMs(mmio, 0);
            if (self.hasHardwareClock()) {
                const sub_ok = if (self.dwt_seen or self.systick_seen) self.sub_cycles >= start_cyc else self.sub_agt_num >= start_agt;
                if (self.now_ms > target_ms or (self.now_ms == target_ms and sub_ok)) return;
                unclocked_spins = 0;
            } else {
                unclocked_spins += 1;
                if (unclocked_spins >= unclocked_probe_spins) return;
            }
        }
    }

    pub fn delayMs(ptr: *anyopaque, ms: u32) void {
        const self: *FreestandingClock = @ptrCast(@alignCast(ptr));
        self.delayMsWithMmio(board.hal_mmio.HardwareMmio.bus(), ms);
    }
};

const full_stack_enabled = build_options.has_fw_libs;
const use_emu_spi_display_bridge = @hasDecl(build_options, "emu_bridges") and build_options.emu_bridges;
const diag_fb_gray4_bytes: usize = 1072 * 1448 / 2;

pub fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}

pub fn initCpu0RuntimeMemory() void {
    if (builtin.os.tag != .freestanding) return;
    const syms = struct {
        extern var g_ra8_cpu0_data_start: u8;
        extern var g_ra8_cpu0_data_end: u8;
        extern const g_ra8_cpu0_data_load: u8;
        extern var g_ra8_cpu0_bss_start: u8;
        extern var g_ra8_cpu0_bss_end: u8;
    };
    const data_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_data_start);
    const data_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_data_end);
    const data_load: [*]const u8 = @ptrCast(&syms.g_ra8_cpu0_data_load);
    const bss_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_bss_start);
    const bss_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_bss_end);
    const data_len = @intFromPtr(data_end) - @intFromPtr(data_start);
    const bss_len = @intFromPtr(bss_end) - @intFromPtr(bss_start);
    if (builtin.os.tag == .freestanding) {
        // Ensure SDRAMC EXENB (0x4000_3C00 bit 0) is active before early boot
        // reads MCUboot/ELF-staged `.rodata` from SDRAM_RODATA (`0x6BF0_0000`).
        const sdccr: *volatile u8 = @ptrFromInt(0x4000_3C00);
        sdccr.* = sdccr.* | 0x01;
    }
    board.startup.initDataAndBss(
        data_start[0..data_len],
        data_load[0..data_len],
        bss_start[0..bss_len],
    ) catch faultSpin();
}

pub fn currentSp() u32 {
    if (builtin.cpu.arch == .thumb) {
        return asm ("mov %[out], sp"
            : [out] "=r" (-> u32),
        );
    }
    return 0;
}

/// Validate that a Cortex-M85 stacked exception frame pointer lies inside DTCM or on-chip SRAM.
pub fn isValidExceptionFrameAddr(sp: u32) bool {
    if ((sp & 0x3) != 0) return false;
    const dtcm_base = board.linker_contract.dtcm_stack_hot.base;
    const dtcm_end = dtcm_base + board.linker_contract.dtcm_stack_hot.size;
    if (sp >= dtcm_base and sp + 32 <= dtcm_end) return true;
    const sram_base: u32 = 0x2200_0000;
    const sram_end: u32 = 0x221A_0000;
    return (sp >= sram_base and sp + 32 <= sram_end);
}

pub fn formatHex32(buf: *[10]u8, val: u32) []const u8 {
    const hex = "0123456789ABCDEF";
    buf[0] = '0';
    buf[1] = 'x';
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const shift: u5 = @intCast(28 - i * 4);
        buf[2 + i] = hex[@as(usize, (val >> shift) & 0xF)];
    }
    return buf[0..10];
}

pub fn formatFaultSummaryLine(out: []u8, kind_name: []const u8, pc: u32, cfsr: u32) []const u8 {
    var pc_buf: [10]u8 = undefined;
    var cf_buf: [10]u8 = undefined;
    return std.fmt.bufPrint(out, "Fault: {s}   PC={s}   CFSR={s}", .{
        kind_name,
        formatHex32(&pc_buf, pc),
        formatHex32(&cf_buf, cfsr),
    }) catch kind_name;
}

/// Render a zero-heap Safe Mode / Fatal Fault diagnostic banner into a packed 1072x1448 gray4 FB.
pub fn renderDiagnosticBanner(
    fb: []u8,
    title: []const u8,
    line1: []const u8,
    line2: []const u8,
    footer: []const u8,
) void {
    if (comptime !full_stack_enabled) return;
    const ui_gfx = @import("ui_gfx");
    const fw_os = @import("fw_os");
    var surf = ui_gfx.Surface.init(fw_os.DISPLAY_WIDTH, fw_os.DISPLAY_HEIGHT, fb, .gray4);
    const th = ui_gfx.Theme.epaper_light;
    surf.clear(th.bg);

    const card = ui_gfx.Rect.init(72, 240, fw_os.DISPLAY_WIDTH - 144, 620);
    ui_gfx.fillRoundedRect(&surf, card, 20, th.bg);
    ui_gfx.strokeRoundedRect(&surf, card, 20, 4, th.ink);

    const header = ui_gfx.Rect.init(card.x + 4, card.y + 4, card.w - 8, 96);
    surf.fillRect(header, th.ink);
    ui_gfx.drawTextAligned(&surf, th.font(.heading), header, title, .center, th.bg, th.ink);

    _ = ui_gfx.drawTextWrapped(&surf, th.font(.body), ui_gfx.Rect.init(card.x + 36, card.y + 132, card.w - 72, 120), line1, .left, th.ink, th.bg, 4);
    _ = ui_gfx.drawTextWrapped(&surf, th.font(.body), ui_gfx.Rect.init(card.x + 36, card.y + 276, card.w - 72, 140), line2, .left, th.ink, th.bg, 4);
    ui_gfx.drawRule(&surf, card.x + 36, card.y + 470, card.w - 72, th.border_strong, false);
    _ = ui_gfx.drawTextWrapped(&surf, th.font(.caption), ui_gfx.Rect.init(card.x + 36, card.y + 492, card.w - 72, 96), footer, .center, th.muted, th.bg, 3);
}

pub fn flushDiagnosticFramebuffer(mmio: board.hal_mmio.MmioBus, clock: *FreestandingClock, fb: []const u8) void {
    if (comptime use_emu_spi_display_bridge) {
        streamGray4FrameOverEmuSpi1(mmio, fb, 4);
    } else {
        var drv = board.epd_port9_driver.EpdPort9Driver.init(mmio);
        drv.ensurePowerUp(200_000, 30, @ptrCast(clock), FreestandingClock.delayMs) catch return;
        drv.flushGray4Framebuffer(fb, 4, null, 0) catch {};
    }
}

pub fn renderAndFlushFaultBanner(
    mmio: board.hal_mmio.MmioBus,
    clock: *FreestandingClock,
    kind_name: []const u8,
    pc: u32,
    cfsr: u32,
) void {
    if (!full_stack_enabled or builtin.os.tag != .freestanding) return;
    const fb_ptr: [*]u8 = @ptrFromInt(board.linker_contract.sdram_epd_fb_front.base);
    const fb = fb_ptr[0..diag_fb_gray4_bytes];
    var l1: [96]u8 = undefined;
    const l1_s = formatFaultSummaryLine(&l1, kind_name, pc, cfsr);
    renderDiagnosticBanner(
        fb,
        "CPU0 FATAL FAULT",
        l1_s,
        "Crash record saved to NOINIT_CRASHLOG. Hardware halted safely.",
        "Hold Power button to reset device.",
    );
    flushDiagnosticFramebuffer(mmio, clock, fb);
}

pub fn renderAndFlushInitError(
    mmio: board.hal_mmio.MmioBus,
    clock: *FreestandingClock,
    title: []const u8,
    line1: []const u8,
    line2: []const u8,
) void {
    if (!full_stack_enabled or builtin.os.tag != .freestanding) return;
    const fb_ptr: [*]u8 = @ptrFromInt(board.linker_contract.sdram_epd_fb_front.base);
    const fb = fb_ptr[0..diag_fb_gray4_bytes];
    renderDiagnosticBanner(fb, title, line1, line2, "Hold Power button to restart.");
    flushDiagnosticFramebuffer(mmio, clock, fb);
}

pub fn runSafeModeBannerLoop(
    mmio: board.hal_mmio.MmioBus,
    clock: *FreestandingClock,
    fb: []u8,
    h: *board.board_init.Cpu0BoardHandles,
) void {
    var l1_buf: [96]u8 = undefined;
    var l2_buf: [96]u8 = undefined;
    const l1 = if (h.prior_crash) |cr|
        formatFaultSummaryLine(&l1_buf, @tagName(std.enums.fromInt(board.startup.FaultKind, cr.fault_kind) orelse .hard_fault), cr.pc, cr.cfsr)
    else
        std.fmt.bufPrint(&l1_buf, "Crash-loop threshold reached ({d} consecutive faults).", .{h.boot_control.consecutive_crash_boots}) catch "Crash-loop safe mode active.";
    const l2 = std.fmt.bufPrint(&l2_buf, "Total boots: {d}   Audio CPU1 & selftest paused for safety.", .{h.boot_control.total_boots}) catch "Audio CPU1 paused for safety.";
    renderDiagnosticBanner(
        fb,
        "SAFE MODE - RECOVERY",
        l1,
        l2,
        "Press Page Next to clear Safe Mode and continue, or hold Power to reboot.",
    );
    flushDiagnosticFramebuffer(mmio, clock, fb);
    startCpu0SysTick(mmio);
    const page_next = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.buttons.page_next_n);
    while (page_next.readHigh()) {
        _ = clock.sampleDtMs(mmio, 16);
        board.power_modes.defaultWfi();
    }
    h.confirmHealthy();
}

pub fn makeFaultHandler(comptime kind: board.startup.FaultKind) fn () callconv(.naked) noreturn {
    return struct {
        fn handler() callconv(.naked) noreturn {
            if (comptime builtin.cpu.arch == .thumb) {
                asm volatile (
                    \\tst lr, #4
                    \\ite eq
                    \\mrseq r1, msp
                    \\mrsne r1, psp
                    \\movs r0, %[k]
                    \\b ra8_cpu0_trap_fault_with_frame
                    :
                    : [k] "i" (@as(u8, @backingInt(kind))),
                );
            } else {
                unreachable;
            }
        }
    }.handler;
}

pub fn cpu0SysTickHandler() callconv(.c) void {}

pub fn startCpu0SysTick(mmio: board.hal_mmio.MmioBus) void {
    // 10 ms Armv8-M SysTick @ 960 MHz CPUCLK0 (PLL1P) for drift-free WFI wakeups.
    mmio.write32(0xE000_E010, 0);
    mmio.write32(0xE000_E014, 9_600_000 - 1);
    mmio.write32(0xE000_E018, 0);
    mmio.write32(0xE000_E010, 0x0000_0007);
}

test "jack-detect polarity helpers and SPI1 RLE/LIT display streamer" {
    // Rev 1.1 U459 is inverting SN74LVC1G14DBVR (active-LOW): HIGH empty, LOW plugged.
    try std.testing.expect(!hp_jack_44_rev11_u459_active_high);
    try std.testing.expect(isHpJack44Inserted(false, hp_jack_44_rev11_u459_active_high));
    try std.testing.expect(!isHpJack44Inserted(true, hp_jack_44_rev11_u459_active_high));
    // Explicit non-inverting override (legacy SN74LVC1G17DBVR) remains selectable.
    try std.testing.expect(!isHpJack44Inserted(false, true));
    try std.testing.expect(isHpJack44Inserted(true, true));
    try std.testing.expect(isHpJack35Inserted(false));
    try std.testing.expect(!isHpJack35Inserted(true));

    const MockSpiAndGpio = struct {
        port_in: [16]u32 = @splat(0),
        mstpcrb: u32 = 0xFFFF_FFFF,
        spcr: u32 = 0,
        bytes: [64]u8 = @splat(0),
        len: usize = 0,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == 0x4020_3004) return s.mstpcrb;
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr2) return s.port_in[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == 0x4020_3004) s.mstpcrb = val;
            if (addr == emu_spi1_base_addr + emu_spi1_off_spcr) s.spcr = val;
            if (addr == emu_spi1_base_addr + emu_spi1_off_spdr and s.len < s.bytes.len) {
                s.bytes[s.len] = @truncate(val);
                s.len += 1;
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: MockSpiAndGpio = .{};
    // Both pins HIGH: both 3.5mm SE (U444) and 4.4mm BAL (Rev 1.1 U459 SN74LVC1G14) active-LOW -> unplugged.
    hw.port_in[board.gpio.audio.hp_jack_det_35_n.port.bank] |= (@as(u32, 1) << board.gpio.audio.hp_jack_det_35_n.port.pin);
    hw.port_in[board.gpio.audio.hp_jack_det_44_n.port.bank] |= (@as(u32, 1) << board.gpio.audio.hp_jack_det_44_n.port.pin);
    try std.testing.expect(!readHpJack35Inserted(hw.bus()));
    try std.testing.expect(!readHpJack44Inserted(hw.bus(), hp_jack_44_rev11_u459_active_high));
    // Drive 4.4mm BAL pin LOW -> plugged.
    hw.port_in[board.gpio.audio.hp_jack_det_44_n.port.bank] &= ~(@as(u32, 1) << board.gpio.audio.hp_jack_det_44_n.port.pin);
    try std.testing.expect(readHpJack44Inserted(hw.bus(), hp_jack_44_rev11_u459_active_high));

    // Stream mixed RLE + literal payload and check MSTPCRB ungate and protocol bytes.
    const fb = [_]u8{ 0xAA, 0xAA, 0xAA, 0xAA, 0x12, 0x34 };
    streamGray4FrameOverEmuSpi1(hw.bus(), &fb, 2);
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcrb & (@as(u32, 1) << 18));
    try std.testing.expectEqual(emu_spi1_spcr_spe, hw.spcr);
    try std.testing.expectEqualSlices(u8, &.{ epd_spi_cmd_begin, epd_spi_cmd_rle, 3, 0xAA, epd_spi_cmd_lit, 1, 0x12, 0x34, epd_spi_cmd_commit, 2 }, hw.bytes[0..hw.len]);
}
