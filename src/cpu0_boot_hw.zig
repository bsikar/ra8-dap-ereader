// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) boot-time and low-level board hardware helpers extracted
//! from `src/main.zig`: headphone jack-detect polarity decoders, emulator-only
//! SPI1 EPD display transport bridge, and the freestanding monotonic clock.

const std = @import("std");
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
    pub const cycles_per_ms: u64 = 1_000_000; // RA8P1 Cortex-M85 CPUCLK0 = 1 GHz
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
        const active_ms = self.sampleDtMs(mmio, 0);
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
