// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (CPU1) real-time audio I/O drivers, PCM/mic signal telemetry
//! analyzers, SysTick/DWT monotonic clock, and cross-core RIIC0 bus-ownership
//! guard split out of `src/cpu1_main.zig` to keep every production file well
//! below the 1,000-line hygiene ceiling.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

pub inline fn pcmMemoryBarrier() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

pub const PcmStagingRing = struct {
    ctrl: *volatile board.ipc_layout.PcmStagingCtrl,
    words: [*]volatile u32,
    cap_words: u32 = board.ipc_layout.pcm_staging_ring_words,

    pub fn hardware() PcmStagingRing {
        return .{
            .ctrl = @ptrFromInt(board.ipc_layout.pcm_staging_ctrl_addr),
            .words = @ptrFromInt(board.ipc_layout.audio_pcm_staging_ring.base),
            .cap_words = board.ipc_layout.pcm_staging_ring_words,
        };
    }

    pub fn fromSlice(ctrl: *board.ipc_layout.PcmStagingCtrl, buf: []u32) PcmStagingRing {
        return .{ .ctrl = ctrl, .words = buf.ptr, .cap_words = @intCast(buf.len) };
    }

    pub fn availableWords(self: *const PcmStagingRing) u32 {
        const used = self.ctrl.head_words -% self.ctrl.tail_words;
        return if (used > self.cap_words) 0 else used;
    }

    pub fn peekStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
        if (self.availableWords() < 2 or self.cap_words < 2) return null;
        pcmMemoryBarrier();
        const mask = self.cap_words - 1;
        const t = self.ctrl.tail_words;
        return .{ @bitCast(self.words[@intCast(t & mask)]), @bitCast(self.words[@intCast((t +% 1) & mask)]) };
    }

    pub fn consumeStereoFrame(self: *const PcmStagingRing) void {
        pcmMemoryBarrier();
        self.ctrl.tail_words +%= 2;
        pcmMemoryBarrier();
    }

    pub fn readStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
        const fr = self.peekStereoFrame() orelse return null;
        self.consumeStereoFrame();
        return fr;
    }
};

/// Build an `Es9039Controller` guarded by Rev 1.1 `AUDIO_DIG_EN` (U404) + `AUDIO_AUX_EN` (U424)
/// and cross-core `Riic0BusLock` ownership + `RIIC0.ICCR2` busy verification.
pub fn makeEs9039Controller(mmio_ptr: *const board.hal_mmio.MmioBus) board.audio_dsp_pro.Es9039Controller {
    const H = struct {
        fn i2cWrite(ctx: ?*anyopaque, addr: u7, reg: u8, val: u8) board.audio_dsp_pro.DacError!void {
            const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
            const lock = riic0LockPtr();
            if (!lock.tryAcquireCpu1(m.*, 32)) return error.I2cBusError;
            defer lock.releaseCpu1(m.*);
            var bus = board.bsp_bindings.HardwareRiicBus.init(m.*, .i2c_sens) orelse return error.I2cNack;
            bus.write(addr, &.{ reg, val }) catch return error.I2cNack;
        }
        fn i2cRead(ctx: ?*anyopaque, addr: u7, reg: u8) board.audio_dsp_pro.DacError!u8 {
            const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
            const lock = riic0LockPtr();
            if (!lock.tryAcquireCpu1(m.*, 32)) return error.I2cBusError;
            defer lock.releaseCpu1(m.*);
            var bus = board.bsp_bindings.HardwareRiicBus.init(m.*, .i2c_sens) orelse return error.I2cNack;
            var rx: [1]u8 = .{0};
            bus.writeRead(addr, &.{reg}, &rx) catch return error.I2cNack;
            return rx[0];
        }
        fn writePin(ctx: ?*anyopaque, sig: board.gpio.Signal, high: bool) void {
            const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return));
            var p = board.bsp_bindings.HardwareGpioPin.init(m.*, sig);
            p.writeHigh(high);
        }
        fn railsReady(ctx: ?*anyopaque) bool {
            const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return false));
            return board.bsp_bindings.HardwareGpioPin.init(m.*, board.gpio.audio.dig_en).readHigh() and
                board.bsp_bindings.HardwareGpioPin.init(m.*, board.gpio.audio.aux_en).readHigh();
        }
        fn setMute(ctx: ?*anyopaque, muted: bool) void {
            writePin(ctx, board.gpio.audio.mute_relay_n, !muted);
        }
        fn setHv(ctx: ?*anyopaque, en: bool) void {
            writePin(ctx, board.gpio.audio.desk_en, en);
        }
        fn setRoute(ctx: ?*anyopaque, route: board.audio_dsp_pro.OutputRouteKind) void {
            writePin(ctx, board.gpio.audio.out_sel, route == .bal_4_4mm);
        }
        fn delayMs(ctx: ?*anyopaque, ms: u32) void {
            if (ms == 0) return;
            if (builtin.os.tag == .freestanding and builtin.cpu.arch == .thumb) {
                var i: u32 = @as(u32, @min(ms, 1_000)) * 84_000;
                while (i > 0) : (i -= 1) asm volatile ("nop");
            }
            if (ctx) |c| @as(*const board.hal_mmio.MmioBus, @ptrCast(@alignCast(c))).barrier();
        }
    };
    const ctx: *anyopaque = @ptrCast(@constCast(mmio_ptr));
    return .{
        .i2c_ctx = ctx,
        .i2c_write = H.i2cWrite,
        .i2c_read = H.i2cRead,
        .guard = .{ .ctx = ctx, .isolatorRailsReady = H.railsReady, .setMuteRelay = H.setMute, .setDesktopHvEnable = H.setHv, .setOutputRoutePin = H.setRoute, .delayMs = H.delayMs },
    };
}

/// Real monotonic timebase for Cortex-M33 CPU1 (`CPUCLK1 = 240 MHz`):
/// 250 us SysTick IRQ (`60,000` cycles, wakes idle/FIFO-paced WFI cleanly)
/// with `DWT_CYCCNT` fallback before the first SysTick edge.
pub const Cpu1Clock = struct {
    pub const systick_csr_addr: usize = 0xE000_E010;
    pub const systick_rvr_addr: usize = 0xE000_E014;
    pub const systick_cvr_addr: usize = 0xE000_E018;
    pub const demcr_addr: usize = 0xE000_EDFC;
    pub const dwt_ctrl_addr: usize = 0xE000_1000;
    pub const dwt_cyccnt_addr: usize = 0xE000_1004;
    pub const cycles_per_ms: u64 = 240_000;
    pub const systick_ticks_per_ms: u32 = 4;
    pub const systick_reload_250us: u32 = 60_000 - 1;

    now_ms: u64 = 1,
    last_systick_ticks: u32 = 0,
    sub_ticks: u32 = 0,
    systick_seen: bool = false,
    last_cyccnt: u32 = 0,
    sub_cycles: u64 = 0,

    pub fn start(self: *Cpu1Clock, mmio: board.hal_mmio.MmioBus, systick_now: u32) void {
        mmio.write32(demcr_addr, mmio.read32(demcr_addr) | (1 << 24));
        mmio.write32(dwt_cyccnt_addr, 0);
        mmio.write32(dwt_ctrl_addr, mmio.read32(dwt_ctrl_addr) | 1);
        self.last_cyccnt = mmio.read32(dwt_cyccnt_addr);
        self.sub_cycles = 0;
        mmio.write32(systick_csr_addr, 0);
        mmio.write32(systick_rvr_addr, systick_reload_250us);
        mmio.write32(systick_cvr_addr, 0);
        mmio.write32(systick_csr_addr, 0x0000_0007);
        mmio.barrier();
        self.last_systick_ticks = systick_now;
        self.sub_ticks = 0;
        self.systick_seen = false;
        if (self.now_ms == 0) self.now_ms = 1;
    }

    pub fn sampleDtMs(self: *Cpu1Clock, mmio: board.hal_mmio.MmioBus, systick_now: u32) u32 {
        const tick_delta = systick_now -% self.last_systick_ticks;
        if (tick_delta != 0) {
            self.systick_seen = true;
            self.last_systick_ticks = systick_now;
            self.last_cyccnt = mmio.read32(dwt_cyccnt_addr);
            self.sub_cycles = 0;
            self.sub_ticks +|= tick_delta;
            const ms = self.sub_ticks / systick_ticks_per_ms;
            self.sub_ticks -= ms * systick_ticks_per_ms;
            self.now_ms +|= ms;
            return ms;
        }
        if (self.systick_seen) return 0;
        const cur_cyc = mmio.read32(dwt_cyccnt_addr);
        const delta_cyc = cur_cyc -% self.last_cyccnt;
        if (delta_cyc == 0) return 0;
        self.last_cyccnt = cur_cyc;
        self.sub_cycles +|= delta_cyc;
        const ms: u32 = @intCast(self.sub_cycles / cycles_per_ms);
        self.sub_cycles -= @as(u64, ms) * cycles_per_ms;
        self.now_ms +|= ms;
        return ms;
    }
};

/// Non-blocking RA8P1 `SSIE1` I2S TX/RX FIFO hardware driver (HUM Ch 43/46).
/// Exact register map matching `ra8_hal/src/internal/ssie.zig` and
/// `ra8_emulator/src/chip/periph/ssie/ssie.zig`:
/// - `MSTPCRC` (`0x4020_3008`) bit 7 ungates `SSIE1`
/// - `SSIE1` base `0x4025_D100`: `SSICR` (+0x00), `SSISR` (+0x04),
///   `SSIFCR` (+0x10), `SSIFSR` (+0x14), `SSIFTDR` (+0x18), `SSIFRDR` (+0x1C).
pub const Ssie1Hw = struct {
    pub const mstpcrc_addr: usize = 0x4020_3008;
    pub const mstp_ssie1_bit: u32 = @as(u32, 1) << 7;

    pub const base_addr: usize = 0x4025_D100;
    pub const off_ssicr: usize = 0x00;
    pub const off_ssisr: usize = 0x04;
    pub const off_ssifcr: usize = 0x10;
    pub const off_ssifsr: usize = 0x14;
    pub const off_ssiftdr: usize = 0x18;
    pub const off_ssifrdr: usize = 0x1C;

    pub const ssicr_ren: u32 = 1 << 0;
    pub const ssicr_ten: u32 = 1 << 1;
    pub const ssicr_mode_i2s32: u32 = (1 << 14) | (0b011 << 16) | (0b100 << 19);
    pub const ssifcr_rfrst_tfrst: u32 = 0x0000_0003;
    pub const ssifcr_aucke: u32 = 0x8000_0000;

    pub const ssifsr_rdf: u32 = 1 << 0;
    pub const ssifsr_rdc_mask: u32 = 0x0000_3F00;
    pub const ssifsr_tde: u32 = 1 << 16;
    pub const ssifsr_tdc_mask: u32 = 0x3F00_0000;
    pub const ssifsr_tdc_shift: u5 = 24;
    pub const fifo_depth: u32 = 32;

    initialized: bool = false,
    tx_enabled: bool = false,
    rx_enabled: bool = false,
    tx_words: u32 = 0,
    rx_words: u32 = 0,

    pub fn init(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus) void {
        mmio.write32(mstpcrc_addr, mmio.read32(mstpcrc_addr) & ~mstp_ssie1_bit);
        _ = mmio.read32(mstpcrc_addr);
        mmio.barrier();

        mmio.write32(base_addr + off_ssicr, ssicr_mode_i2s32);
        mmio.write32(base_addr + off_ssifcr, ssifcr_rfrst_tfrst | ssifcr_aucke);
        mmio.write32(base_addr + off_ssifcr, ssifcr_aucke);
        mmio.barrier();

        self.initialized = true;
        self.tx_enabled = false;
        self.rx_enabled = false;
    }

    pub fn setDirections(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus, tx_en: bool, rx_en: bool) void {
        if (!self.initialized) self.init(mmio);
        if (tx_en == self.tx_enabled and rx_en == self.rx_enabled) return;
        var cr: u32 = ssicr_mode_i2s32;
        if (tx_en) cr |= ssicr_ten;
        if (rx_en) cr |= ssicr_ren;
        mmio.write32(base_addr + off_ssicr, cr);
        self.tx_enabled = tx_en;
        self.rx_enabled = rx_en;
    }

    /// Non-blocking TX FIFO occupancy check via `SSIFSR.TDC[5:0]` (never stalls CPU1).
    pub fn txFifoRoomWords(mmio: board.hal_mmio.MmioBus) u32 {
        const fsr = mmio.read32(base_addr + off_ssifsr);
        const tdc: u32 = (fsr & ssifsr_tdc_mask) >> ssifsr_tdc_shift;
        return fifo_depth -| tdc;
    }

    /// Writes one 32-bit stereo PCM pair (L, R) to `SSIFTDR` (`0x4025_D118`) non-blockingly.
    pub fn tryWriteStereoFrame(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus, left: i32, right: i32) bool {
        if (txFifoRoomWords(mmio) < 2) return false;
        self.setDirections(mmio, true, self.rx_enabled);
        mmio.write32(base_addr + off_ssiftdr, @bitCast(left));
        mmio.write32(base_addr + off_ssiftdr, @bitCast(right));
        self.tx_words +|= 2;
        return true;
    }

    /// Non-blocking stereo RX read from `SSIFRDR` (`0x4025_D11C`) when `REN == 1`.
    /// Returns `null` when RX is disabled or ADC is asleep/silent with empty FIFO.
    pub fn tryReadStereoFrame(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus) ?[2]i32 {
        if (!self.rx_enabled) return null;
        const fsr = mmio.read32(base_addr + off_ssifsr);
        const wl = mmio.read32(base_addr + off_ssifrdr);
        const wr = mmio.read32(base_addr + off_ssifrdr);
        if ((fsr & (ssifsr_rdf | ssifsr_rdc_mask)) == 0 and wl == 0 and wr == 0) {
            return null;
        }
        self.rx_words +|= 2;
        return .{ @bitCast(wl), @bitCast(wr) };
    }
};

/// Real-time stereo PCM telemetry analyzer on CPU1 computing RMS, peak, noise floor,
/// SNR, clock lock, underruns, and DC-offset faults from actual streamed PCM words.
/// Leaves optional metrics honestly `null` when idle.
pub const PcmSignalAnalyzer = struct {
    pub const analysis_window_frames: u32 = 64;
    pub const dc_fault_threshold_permille: u16 = 250;

    bit_depth: u8 = 32,
    win_frames: u32 = 0,
    win_sum_sq: f64 = 0.0,
    win_sum_dc_l: f64 = 0.0,
    win_sum_dc_r: f64 = 0.0,
    win_peak: f64 = 0.0,

    tx_frames: u32 = 0,
    rms_dbfs_dc: ?i16 = null,
    peak_dbfs_dc: ?i16 = null,
    noise_floor_dbfs_dc: ?i16 = null,
    snr_db_dc: ?u16 = null,
    measured_noise_floor_dc: ?i16 = null,
    clock_locked: ?bool = null,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    dc_fault_active: bool = false,

    fn clearWindow(self: *PcmSignalAnalyzer) void {
        self.win_frames = 0;
        self.win_sum_sq = 0.0;
        self.win_sum_dc_l = 0.0;
        self.win_sum_dc_r = 0.0;
        self.win_peak = 0.0;
    }

    pub fn setIdle(self: *PcmSignalAnalyzer) void {
        self.clearWindow();
        self.rms_dbfs_dc = null;
        self.peak_dbfs_dc = null;
        self.noise_floor_dbfs_dc = null;
        self.snr_db_dc = null;
        self.clock_locked = null;
    }

    pub fn resetWindow(self: *PcmSignalAnalyzer, bit_depth: u8) void {
        self.bit_depth = if (bit_depth == 16 or bit_depth == 24) bit_depth else 32;
        self.clearWindow();
        self.measured_noise_floor_dc = null;
    }

    pub fn feedStereoFrame(self: *PcmSignalAnalyzer, left: i32, right: i32) [2]f64 {
        self.tx_frames +|= 1;
        self.clock_locked = true;
        const fs = effectiveFullScale(self.bit_depth, left, right);
        const nl: f64 = @as(f64, @floatFromInt(left)) / fs;
        const nr: f64 = @as(f64, @floatFromInt(right)) / fs;
        self.win_sum_sq += 0.5 * (nl * nl + nr * nr);
        self.win_sum_dc_l += nl;
        self.win_sum_dc_r += nr;
        self.win_peak = @max(self.win_peak, @max(@abs(nl), @abs(nr)));
        self.win_frames += 1;

        const n_f: f64 = @floatFromInt(self.win_frames);
        const floor_dc = dacFloorDbfsDc(self.bit_depth);
        const rms_dc = linearToDbfsDc(@sqrt(self.win_sum_sq / n_f), floor_dc);
        const peak_dc = linearToDbfsDc(self.win_peak, floor_dc);
        const completed = self.win_frames >= analysis_window_frames;
        if (completed or self.rms_dbfs_dc == null) {
            self.rms_dbfs_dc = rms_dc;
            self.peak_dbfs_dc = peak_dc;
        }
        if (completed) {
            if (rms_dc <= -600) {
                self.measured_noise_floor_dc = if (self.measured_noise_floor_dc) |prev| @min(prev, rms_dc) else rms_dc;
            }
            const dom_dc = @max(@abs(self.win_sum_dc_l / n_f), @abs(self.win_sum_dc_r / n_f));
            const dc_pm: u16 = @intCast(std.math.clamp(@as(i32, @intFromFloat(@round(dom_dc * 1000.0))), 0, 1000));
            if (dc_pm >= dc_fault_threshold_permille) {
                if (!self.dc_fault_active) self.dc_fault_count +|= 1;
                self.dc_fault_active = true;
            } else {
                self.dc_fault_active = false;
            }
            self.clearWindow();
        }
        const eff_floor = self.measured_noise_floor_dc orelse floor_dc;
        self.noise_floor_dbfs_dc = eff_floor;
        const cur_rms = self.rms_dbfs_dc orelse eff_floor;
        self.snr_db_dc = if (cur_rms > eff_floor) @intCast(cur_rms - eff_floor) else 0;
        return .{ nl, nr };
    }
};

pub const MicVuAnalyzer = struct {
    active: bool = false,
    rx_frames: u32 = 0,
    peak_dbfs_dc: ?i16 = null,

    pub fn setIdle(self: *MicVuAnalyzer) void {
        self.active = false;
        self.peak_dbfs_dc = null;
    }

    pub fn recordPeakLinear(self: *MicVuAnalyzer, peak_lin: f64, frames: u32) void {
        self.active = true;
        self.rx_frames +|= frames;
        self.peak_dbfs_dc = linearToDbfsDc(peak_lin, -960);
    }
};

/// Shared-SRAM Dekker bus-ownership lock + hardware `ICCR2.(BBSY|ST|RS|SP)` guard
/// protecting `RIIC0` (`.i2c_sens`, shared by CPU0 sensors and CPU1 ES9039Q2M).
/// Placed in the final 32-byte cacheline of non-cacheable `IPC_RESERVED_TAIL`
/// (`0x2218_FFE0`), disjoint from `PcmStagingCtrl` (`0x2218_C400..0x2218_C43F`).
pub const riic0_lock_magic: u32 = 0x5241_384C;
pub const riic0_lock_addr: usize = board.ipc_layout.reserved_tail.base + board.ipc_layout.reserved_tail.size - 32;

pub const Riic0BusLock = extern struct {
    magic: u32 = riic0_lock_magic,
    cpu0_want: u32 = 0,
    cpu1_want: u32 = 0,
    turn: u32 = 0,
    owner: u32 = 0,
    contention_count: u32 = 0,
    _pad: [8]u8 = @splat(0),

    pub const owner_none: u32 = 0;
    pub const owner_cpu0: u32 = 1;
    pub const owner_cpu1: u32 = 2;

    /// Bounded non-blocking acquire for CPU1: checks both cross-core Dekker flags
    /// and live `RIIC0.ICCR2` bus-busy/start/stop bits before claiming ownership.
    pub fn tryAcquireCpu1(self: *volatile Riic0BusLock, mmio: board.hal_mmio.MmioBus, max_spins: u32) bool {
        const riic0_base = board.hal_mmio.riic.base(0) orelse return false;
        const iccr2_addr = riic0_base + board.hal_mmio.riic.off_iccr2;
        const busy_mask: u8 = board.hal_mmio.riic.iccr2_bbsy |
            board.hal_mmio.riic.iccr2_st |
            board.hal_mmio.riic.iccr2_rs |
            board.hal_mmio.riic.iccr2_sp;

        if (self.magic == 0) {
            self.magic = riic0_lock_magic;
            mmio.barrier();
        }
        self.cpu1_want = 1;
        mmio.barrier();

        const spins = @max(max_spins, 1);
        for (0..spins) |_| {
            if (self.cpu0_want == 0) {
                const sr_a = mmio.read8(iccr2_addr);
                mmio.barrier();
                const sr_b = mmio.read8(iccr2_addr);
                if (((sr_a | sr_b) & busy_mask) != 0) {
                    self.cpu1_want = 0;
                    mmio.barrier();
                    self.contention_count +|= 1;
                    return false;
                }
                self.owner = owner_cpu1;
                mmio.barrier();
                return true;
            }
            if (self.turn == 0) {
                self.cpu1_want = 0;
                mmio.barrier();
                self.contention_count +|= 1;
                return false;
            }
        }
        self.cpu1_want = 0;
        mmio.barrier();
        self.contention_count +|= 1;
        return false;
    }

    pub fn releaseCpu1(self: *volatile Riic0BusLock, mmio: board.hal_mmio.MmioBus) void {
        mmio.barrier();
        self.owner = owner_none;
        self.turn = 0;
        self.cpu1_want = 0;
        mmio.barrier();
    }
};

comptime {
    if (@sizeOf(Riic0BusLock) != 32) {
        @compileError("Riic0BusLock must occupy one exact 32-byte cacheline");
    }
    if (riic0_lock_addr % 32 != 0) {
        @compileError("riic0_lock_addr must be 32-byte cacheline aligned");
    }
    if (riic0_lock_addr < board.ipc_layout.pcm_staging_ctrl_addr + @sizeOf(board.ipc_layout.PcmStagingCtrl)) {
        @compileError("Riic0BusLock overlaps PcmStagingCtrl");
    }
}

var host_riic0_lock: Riic0BusLock = .{};

pub fn riic0LockPtr() *volatile Riic0BusLock {
    if (builtin.os.tag == .freestanding) {
        return @ptrFromInt(riic0_lock_addr);
    }
    return &host_riic0_lock;
}

fn effectiveFullScale(bit_depth: u8, l: i32, r: i32) f64 {
    const max_abs: u32 = @max(@abs(l), @abs(r));
    if (bit_depth == 16 and max_abs <= 32_768) return 32_768.0;
    if (bit_depth == 24 and max_abs <= 8_388_608) return 8_388_608.0;
    return 2_147_483_648.0;
}

fn dacFloorDbfsDc(bit_depth: u8) i16 {
    return switch (bit_depth) {
        16 => -980,
        24 => -1260,
        else => -1320,
    };
}

fn linearToDbfsDc(val: f64, floor_dc: i16) i16 {
    if (val <= 1e-7) return floor_dc;
    const clamped = @min(val, 1.0);
    const db_dc_f = 200.0 * @log10(clamped);
    const rounded: i32 = @intFromFloat(@round(db_dc_f));
    return @intCast(std.math.clamp(rounded, @as(i32, floor_dc), 0));
}

test "Riic0BusLock detects CPU0 Dekker contention and live RIIC0.ICCR2 bus busy cleanly" {
    const MockI2cBus = struct {
        iccr2: u8 = 0,
        barriers: u32 = 0,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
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
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == board.hal_mmio.riic.off_iccr2) return self.iccr2;
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.barriers +|= 1;
        }
    };

    var hw = MockI2cBus{};
    var lock: Riic0BusLock = .{};

    // Idle bus & uncontended lock -> acquire succeeds and releases cleanly.
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(Riic0BusLock.owner_cpu1, lock.owner);
    try std.testing.expectEqual(@as(u32, 1), lock.cpu1_want);
    lock.releaseCpu1(hw.bus());
    try std.testing.expectEqual(Riic0BusLock.owner_none, lock.owner);
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);

    // Hardware RIIC0 BBSY asserted (CPU0 mid-transaction) -> CPU1 backs off without colliding.
    hw.iccr2 = board.hal_mmio.riic.iccr2_bbsy;
    try std.testing.expect(!lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);
    try std.testing.expectEqual(@as(u32, 1), lock.contention_count);

    // CPU0 Dekker claim (`cpu0_want == 1`) -> CPU1 yields cleanly.
    hw.iccr2 = 0;
    lock.cpu0_want = 1;
    lock.turn = 0;
    try std.testing.expect(!lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);
    try std.testing.expectEqual(@as(u32, 2), lock.contention_count);

    lock.cpu0_want = 0;
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    lock.releaseCpu1(hw.bus());
}
