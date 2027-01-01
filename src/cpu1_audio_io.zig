// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (CPU1) real-time audio I/O drivers, PCM/mic signal telemetry
//! analyzers, SysTick/DWT monotonic clock, and cross-core RIIC0 bus-ownership
//! guard split out of `src/cpu1_main.zig` to keep every production file well
//! below the 1,000-line hygiene ceiling.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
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

/// Default bounded poll iterations waiting for `AUDIO_AUX_PG` (`PC14`) after `AUDIO_AUX_EN=1`.
pub const default_aux_pg_poll_limit: u32 = 4096;
pub const relay_release_settle_ms: u32 = 10;
pub const ndk_osc_settle_ms: u32 = 5;

/// Shared-SRAM lock-free CPU1->CPU0 stereo RX mic frame ring in `IPC_RESERVED_TAIL`
/// (`0x2218_C500`, 64 B header + 1024 words = 512 stereo frames, zero overlap with
/// `pcm_staging_ctrl_addr` at +0x00 or `riic0_lock_addr` at +0x3BE0).
pub const mic_rx_ring_magic: u32 = 0x5241_4D52;
pub const mic_rx_ring_words: u32 = 1024;
pub const mic_rx_ctrl_addr: usize = board.ipc_layout.reserved_tail.base + 0x100;
pub const mic_rx_data_addr: usize = mic_rx_ctrl_addr + 64;

pub const MicRxRingCtrl = extern struct {
    magic: u32 = mic_rx_ring_magic,
    head_words: u32 = 0,
    tail_words: u32 = 0,
    dropped_frames: u32 = 0,
    _reserved: [12]u32 = @splat(0),
};

pub const MicRxRing = struct {
    ctrl: *volatile MicRxRingCtrl,
    words: [*]volatile u32,
    cap_words: u32 = mic_rx_ring_words,

    pub fn hardware() MicRxRing {
        return .{
            .ctrl = @ptrFromInt(mic_rx_ctrl_addr),
            .words = @ptrFromInt(mic_rx_data_addr),
            .cap_words = mic_rx_ring_words,
        };
    }

    pub fn fromSlice(ctrl: *MicRxRingCtrl, buf: []u32) MicRxRing {
        return .{ .ctrl = ctrl, .words = buf.ptr, .cap_words = @intCast(buf.len) };
    }

    pub fn reset(self: *const MicRxRing) void {
        self.ctrl.head_words = 0;
        self.ctrl.tail_words = 0;
        self.ctrl.dropped_frames = 0;
        self.ctrl.magic = mic_rx_ring_magic;
        pcmMemoryBarrier();
    }

    pub fn availableWords(self: *const MicRxRing) u32 {
        if (self.ctrl.magic != mic_rx_ring_magic) return 0;
        const used = self.ctrl.head_words -% self.ctrl.tail_words;
        return if (used > self.cap_words) 0 else used;
    }

    pub fn writeStereoFrame(self: *const MicRxRing, left: i32, right: i32) bool {
        if (self.cap_words < 2) return false;
        if (self.ctrl.magic != mic_rx_ring_magic) {
            self.reset();
        }
        const used = self.ctrl.head_words -% self.ctrl.tail_words;
        if (used + 2 > self.cap_words) {
            self.ctrl.dropped_frames +|= 1;
            return false;
        }
        const mask = self.cap_words - 1;
        const h = self.ctrl.head_words;
        self.words[@intCast(h & mask)] = @bitCast(left);
        self.words[@intCast((h +% 1) & mask)] = @bitCast(right);
        pcmMemoryBarrier();
        self.ctrl.head_words = h +% 2;
        pcmMemoryBarrier();
        return true;
    }

    pub fn readStereoFrame(self: *const MicRxRing) ?[2]i32 {
        if (self.availableWords() < 2 or self.cap_words < 2) return null;
        pcmMemoryBarrier();
        const mask = self.cap_words - 1;
        const t = self.ctrl.tail_words;
        const l: i32 = @bitCast(self.words[@intCast(t & mask)]);
        const r: i32 = @bitCast(self.words[@intCast((t +% 1) & mask)]);
        pcmMemoryBarrier();
        self.ctrl.tail_words = t +% 2;
        pcmMemoryBarrier();
        return .{ l, r };
    }
};

/// Bounded cycle-accurate millisecond settle delay using `DWT_CYCCNT` (240 MHz CPU1)
/// on freestanding Thumb, with a bounded fallback if DWT is stationary.
pub fn busyWaitMs(mmio: board.hal_mmio.MmioBus, ms: u32) void {
    if (ms == 0) return;
    if (builtin.os.tag == .freestanding and builtin.cpu.arch == .thumb) {
        const clamped_ms: u32 = @min(ms, 1_000);
        const start = mmio.read32(Cpu1Clock.dwt_cyccnt_addr);
        const target_cyc: u64 = @as(u64, clamped_ms) * Cpu1Clock.cycles_per_ms;
        var elapsed: u64 = 0;
        var prev = start;
        var stagnant: u32 = 0;
        const max_stagnant: u32 = clamped_ms * 4_000;
        while (elapsed < target_cyc) {
            const cur = mmio.read32(Cpu1Clock.dwt_cyccnt_addr);
            const delta = cur -% prev;
            if (delta != 0) {
                elapsed += delta;
                prev = cur;
                stagnant = 0;
            } else {
                stagnant += 1;
                if (stagnant >= max_stagnant) break;
                asm volatile ("nop");
            }
        }
    }
    mmio.barrier();
}

/// Thermal tier matching `fw_os_audio.protocol.ThermalTier` with Schmitt hysteresis
/// (`45/42 C` warm throttle, `50/47 C` desktop-HV foldback, `60/55 C` latched critical)
/// to prevent Omron relay chatter around 50 C.
pub const ThermalTierLocal = enum(u8) {
    normal = 0,
    warm_throttle = 1,
    hot_disable_desktop_amp = 2,
    critical_shutdown = 3,
};

pub const ThermalHysteresisState = struct {
    pub const warm_enter_dc: i16 = 450;
    pub const warm_exit_dc: i16 = 420;
    pub const hot_enter_dc: i16 = 500;
    pub const hot_exit_dc: i16 = 470;
    pub const crit_enter_dc: i16 = 600;
    pub const crit_exit_dc: i16 = 550;

    tier: ThermalTierLocal = .normal,

    pub fn update(self: *ThermalHysteresisState, temp_dc: i16, hw_therm_alert: bool) ThermalTierLocal {
        if (temp_dc >= crit_enter_dc) {
            self.tier = .critical_shutdown;
            return self.tier;
        }
        if (self.tier == .critical_shutdown) {
            if (temp_dc <= crit_exit_dc and !hw_therm_alert) {
                self.tier = if (temp_dc >= hot_enter_dc) .hot_disable_desktop_amp else if (temp_dc >= warm_enter_dc) .warm_throttle else .normal;
            }
            return self.tier;
        }
        if (hw_therm_alert or temp_dc >= hot_enter_dc) {
            self.tier = .hot_disable_desktop_amp;
            return self.tier;
        }
        if (self.tier == .hot_disable_desktop_amp) {
            if (temp_dc <= hot_exit_dc) {
                self.tier = if (temp_dc >= warm_enter_dc) .warm_throttle else .normal;
            }
            return self.tier;
        }
        if (temp_dc >= warm_enter_dc) {
            self.tier = .warm_throttle;
            return self.tier;
        }
        if (self.tier == .warm_throttle and temp_dc <= warm_exit_dc) {
            self.tier = .normal;
        }
        return self.tier;
    }
};

pub fn peakBoardTempDc(amp_dc: i16, bat_dc: i16, epd_dc: i16) i16 {
    const unk = board.telemetry.unknown_temp_dc;
    var best: ?i16 = null;
    for ([_]i16{ amp_dc, bat_dc, epd_dc }) |t| {
        if (t != unk) best = if (best) |b| @max(b, t) else t;
    }
    return best orelse board.power.thermal.critical_shutdown_board_dc;
}

pub const BatterySagTier = enum(u8) {
    normal = 0,
    warn_step_down = 1,
    foldback_portable = 2,
    pre_uvlo_cutoff = 3,
};

pub const BatterySagEval = struct {
    tier: BatterySagTier = .normal,
    discharge_ok: bool = true,
    allow_desktop_on_battery: bool = true,
};

/// Evaluates 2S LiPo voltage-sag (`TPS3700` UVLO = 6470 mV) and `J201` 3.0 A
/// continuous discharge limit (`board.power.battery.max_continuous_discharge_ma`).
pub fn evaluateBatterySag(soc_pct: u8, pack_mv: u16, current_ma: i16) BatterySagEval {
    const discharge_ma: u16 = if (current_ma < 0) @intCast(@min(-@as(i32, current_ma), std.math.maxInt(u16))) else 0;
    const j201_limit = board.power.battery.max_continuous_discharge_ma; // 3000 mA
    const has_mv = pack_mv > 0;
    if (soc_pct <= 5 or (has_mv and pack_mv < 6650) or discharge_ma >= j201_limit) {
        return .{ .tier = .pre_uvlo_cutoff, .discharge_ok = false, .allow_desktop_on_battery = false };
    }
    if (soc_pct <= 12 or (has_mv and pack_mv < 6800) or discharge_ma >= 2800) {
        return .{ .tier = .foldback_portable, .discharge_ok = true, .allow_desktop_on_battery = false };
    }
    if (soc_pct <= 20 or (has_mv and pack_mv < 7000) or discharge_ma >= 2400) {
        return .{ .tier = .warn_step_down, .discharge_ok = true, .allow_desktop_on_battery = true };
    }
    return .{ .tier = .normal, .discharge_ok = true, .allow_desktop_on_battery = true };
}

/// Returns true when hardware `AUDIO_THERM_ALERT_N` or `AUDIO_FLT_N` is asserted LOW.
pub fn hasAudioHardwareFault(mmio: board.hal_mmio.MmioBus) bool {
    const therm_alert = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.therm_alert_n).readHigh();
    const amp_fault = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.fault_n).readHigh();
    return therm_alert or amp_fault;
}

/// Polls `AUDIO_AUX_PG` (`PC14`, active-high) up to `max_polls` iterations.
pub fn pollAudioAuxPowerGood(mmio: board.hal_mmio.MmioBus, max_polls: u32) bool {
    const pg = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_pg);
    var i: u32 = 0;
    while (i < max_polls) : (i += 1) {
        if (pg.readHigh()) return true;
        mmio.barrier();
    }
    return pg.readHigh();
}

/// Enforces Rev 1.1 safe audio HV rail enable sequence before asserting `AUDIO_DESK_EN` (`+/-12V0_HP`):
/// 1. Drive `AUDIO_MUTE_RELAY_N = 0` (output muted).
/// 2. Verify `AUDIO_AUX_EN = 1` and poll `AUDIO_AUX_PG` (`PC14`) high.
/// 3. Verify `AUDIO_THERM_ALERT_N` and `AUDIO_FLT_N` are both unasserted (HIGH).
/// 4. Assert `AUDIO_DESK_EN = 1` only if all guards pass; otherwise fail closed with `AUDIO_DESK_EN = 0`.
pub fn tryEnableDesktopHvGuarded(mmio: board.hal_mmio.MmioBus, aux_pg_poll_limit: u32) bool {
    var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
    var desk = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.desk_en);
    const aux = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_en);

    mute_n.writeHigh(false);
    desk.writeHigh(false);
    mmio.barrier();

    if (!aux.readHigh()) return false;
    if (!pollAudioAuxPowerGood(mmio, aux_pg_poll_limit)) return false;
    if (hasAudioHardwareFault(mmio)) return false;

    desk.writeHigh(true);
    mmio.barrier();
    return true;
}

/// Amp rail stage selector mirroring `fw_os_audio.protocol.AmpRailLevel` without importing `fw_os_audio`.
pub const AmpRailStage = enum(u8) {
    off = 0,
    portable_5v = 1,
    desktop_8v5 = 2,
    desktop_12v = 3,
};

/// Hardware-safe Rev 1.1 audio rail sequencer enforcing `AUDIO_MUTE_RELAY_N=0`,
/// `AUDIO_AUX_EN=1`, `AUDIO_AUX_PG` (`PC14`) polling, and `AUDIO_THERM_ALERT_N` /
/// `AUDIO_FLT_N` fault checks before enabling `+/-12V0_HP` (`AUDIO_DESK_EN`).
pub fn applyAmpRailStage(mmio: board.hal_mmio.MmioBus, stage: AmpRailStage, aux_pg_poll_limit: u32) bool {
    var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
    var aux = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_en);
    var desk = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.desk_en);
    var hv = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_rail_sel);

    // Always mute output relay BEFORE changing any supply rail, and wait for Omron G6K release
    // (`>= 10 ms`) before collapsing active HV or AUX rails.
    const dropping_rails = (stage == .off) or desk.readHigh();
    mute_n.writeHigh(false);
    mmio.barrier();
    if (dropping_rails) {
        busyWaitMs(mmio, relay_release_settle_ms);
    }

    if (stage == .off) {
        desk.writeHigh(false);
        hv.writeHigh(false);
        mmio.barrier();
        busyWaitMs(mmio, relay_release_settle_ms);
        aux.writeHigh(false);
        mmio.barrier();
        return true;
    }

    const want_desktop = (stage == .desktop_8v5 or stage == .desktop_12v);
    const stepping_down_hv = hv.readHigh() and stage == .desktop_8v5;
    desk.writeHigh(false);
    if (stepping_down_hv) {
        busyWaitMs(mmio, relay_release_settle_ms);
    }
    if (want_desktop and hasAudioHardwareFault(mmio)) {
        hv.writeHigh(false);
        mmio.barrier();
        return false;
    }

    aux.writeHigh(true);
    mmio.barrier();
    if (!pollAudioAuxPowerGood(mmio, aux_pg_poll_limit)) {
        hv.writeHigh(false);
        desk.writeHigh(false);
        mmio.barrier();
        return false;
    }

    if (want_desktop) {
        if (hasAudioHardwareFault(mmio)) {
            hv.writeHigh(false);
            desk.writeHigh(false);
            mmio.barrier();
            return false;
        }
        hv.writeHigh(stage == .desktop_12v);
        mmio.barrier();
        desk.writeHigh(true);
    } else {
        hv.writeHigh(false);
        desk.writeHigh(false);
    }
    mmio.barrier();
    return true;
}

/// Maps a PCM sample rate in Hz to `Es9039Controller`'s `DacSampleRate`.
pub fn dacSampleRateFromHz(sample_rate_hz: u32) board.audio_dsp_pro.DacSampleRate {
    return switch (sample_rate_hz) {
        44_100 => .pcm_44k1,
        48_000 => .pcm_48k,
        88_200 => .pcm_88k2,
        96_000 => .pcm_96k,
        176_400 => .pcm_176k4,
        192_000 => .pcm_192k,
        352_800 => .pcm_352k8,
        384_000 => .pcm_384k,
        705_600 => .pcm_705k6,
        768_000 => .pcm_768k,
        else => if (sample_rate_hz != 0 and (sample_rate_hz % 44_100) == 0) .pcm_44k1 else .pcm_48k,
    };
}

/// Maps PCM bit depth (`16`/`24`/`32`) to `Es9039Controller`'s `DacBitDepth`.
pub fn dacBitDepthFromBits(bit_depth: u8) board.audio_dsp_pro.DacBitDepth {
    return switch (bit_depth) {
        16 => .bits_16,
        24 => .bits_24,
        else => .bits_32,
    };
}

pub const ResolvedRingFormat = struct {
    mode: board.audio_dsp_pro.DacInputMode = .i2s_pcm,
    rate: board.audio_dsp_pro.DacSampleRate = .pcm_48k,
    depth: board.audio_dsp_pro.DacBitDepth = .bits_32,
    is_dsd: bool = false,
};

/// Maps `PcmStagingCtrl` format/DSD fields into ES9039Q2M mode, rate, and bit depth.
pub fn resolveRingDacFormat(audio_format: u8, dsd_rate_code: u8, sample_rate_hz: u32, bit_depth: u8) ResolvedRingFormat {
    if (audio_format == 1 or audio_format == 2) {
        const dsd_rate: board.audio_dsp_pro.DacSampleRate = switch (dsd_rate_code) {
            2 => .dsd128,
            3 => .dsd256,
            4 => .dsd512,
            else => .dsd64,
        };
        const mode: board.audio_dsp_pro.DacInputMode = if (audio_format == 2 or dsd_rate == .dsd512) .dsd_native else .dop;
        return .{ .mode = mode, .rate = dsd_rate, .depth = if (mode == .dop) .bits_24 else .bits_32, .is_dsd = true };
    }
    return .{
        .mode = .i2s_pcm,
        .rate = dacSampleRateFromHz(sample_rate_hz),
        .depth = dacBitDepthFromBits(bit_depth),
        .is_dsd = false,
    };
}

/// Selects the dual-oscillator MCLK family (45.1584 MHz vs 49.152 MHz) for `rate`.
pub fn mclkFamilyFromRate(rate: board.audio_dsp_pro.DacSampleRate) board.clocks.audio_mclk.Family {
    return if (rate.is44k1Family()) .family_44k1 else .family_48k;
}

/// Switches `XU_CLK_SEL` (45.1584 MHz vs 49.152 MHz) and ES9039Q2M format/clock gears
/// under full mute-relay + DAC mute guard so 44.1 <-> 48 kHz transitions never produce
/// an ~8.8-11.4% pitch error or click/pop.
/// Guarded `AUDIO_GAIN_SEL` (`P606`) portable gain switch (Low +6 dB vs High +9.54 dB).
pub fn setAudioGainGuarded(mmio: board.hal_mmio.MmioBus, high_gain: bool) void {
    var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
    var gain = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.gain_sel);
    mute_n.writeHigh(false);
    mmio.barrier();
    busyWaitMs(mmio, relay_release_settle_ms);
    gain.writeHigh(high_gain);
    mmio.barrier();
}

/// Switches `XU_CLK_SEL` (45.1584 MHz vs 49.152 MHz) with NDK oscillator settle delay
/// and ES9039Q2M format/clock gears (supporting `.i2s_pcm`, `.dop`, and `.dsd_native`).
pub fn applyGuardedInputFormatAndMclk(
    dac: *board.audio_dsp_pro.Es9039Controller,
    mmio: ?board.hal_mmio.MmioBus,
    current_family: *?board.clocks.audio_mclk.Family,
    mode: board.audio_dsp_pro.DacInputMode,
    rate: board.audio_dsp_pro.DacSampleRate,
    depth: board.audio_dsp_pro.DacBitDepth,
) board.audio_dsp_pro.DacError!void {
    const target_family = mclkFamilyFromRate(rate);
    const family_changed = (current_family.* == null) or (current_family.*.? != target_family);
    const format_changed = dac.input_mode != mode or dac.sample_rate != rate or dac.bit_depth != depth;
    if (!family_changed and !format_changed) return;

    if (mode == .dsd_native) {
        if (mmio) |bus| {
            sleepMicAdcForDsd(bus);
        }
    }

    const was_muted = dac.muted;
    if (family_changed) {
        if (!was_muted) {
            try dac.setMute(true);
            dac.guard.delayMs(dac.guard.ctx, dac.mute_settle_ms);
        } else {
            dac.guard.setMuteRelay(dac.guard.ctx, true);
        }
        if (mmio) |bus| {
            board.clock_tree_hw.selectAudioMclk(bus, target_family, true) catch return error.I2cBusError;
        }
        // NDK NZ2520SDA oscillator startup/settle dwell (>= 4 ms max datasheet spec).
        dac.guard.delayMs(dac.guard.ctx, ndk_osc_settle_ms);
        current_family.* = target_family;
    }

    try dac.setFormatGuarded(mode, rate, depth);

    if (family_changed and !was_muted) {
        try dac.setMute(false);
    }
}

/// Put U450 (`TLV320ADC5120` @ `0x4E` on `I2C_SENS`) into sleep/Hi-Z (`SLEEP_CFG = 0x00`)
/// before enabling Native DSD so 2.82-22.58 MHz DSD clocks never violate U450 FSYNC <= 768 kHz.
pub fn sleepMicAdcForDsd(mmio: board.hal_mmio.MmioBus) void {
    const lock = riic0LockPtr();
    if (!lock.tryAcquireCpu1(mmio, 16)) return;
    defer lock.releaseCpu1(mmio);
    var bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return;
    bus.write(0x4E, &.{ 0x02, 0x00 }) catch {};
}

pub fn applyGuardedFormatAndMclk(
    dac: *board.audio_dsp_pro.Es9039Controller,
    mmio: ?board.hal_mmio.MmioBus,
    current_family: *?board.clocks.audio_mclk.Family,
    rate: board.audio_dsp_pro.DacSampleRate,
    depth: board.audio_dsp_pro.DacBitDepth,
) board.audio_dsp_pro.DacError!void {
    return applyGuardedInputFormatAndMclk(dac, mmio, current_family, .i2s_pcm, rate, depth);
}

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
        fn setHv(ctx: ?*anyopaque, en: bool) bool {
            const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return false));
            if (!en) {
                writePin(ctx, board.gpio.audio.desk_en, false);
                return true;
            }
            return tryEnableDesktopHvGuarded(m.*, default_aux_pg_poll_limit);
        }
        fn setRoute(ctx: ?*anyopaque, route: board.audio_dsp_pro.OutputRouteKind) void {
            writePin(ctx, board.gpio.audio.out_sel, route == .bal_4_4mm);
        }
        fn setGain(ctx: ?*anyopaque, high_gain: bool) void {
            writePin(ctx, board.gpio.audio.gain_sel, high_gain);
        }
        fn setHpRail(ctx: ?*anyopaque, hi_z_12v: bool) void {
            writePin(ctx, board.gpio.audio.hp_rail_sel, hi_z_12v);
        }
        fn delayMs(ctx: ?*anyopaque, ms: u32) void {
            if (ms == 0) return;
            if (ctx) |c| {
                const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(c));
                busyWaitMs(m.*, ms);
            }
        }
    };
    const ctx: *anyopaque = @ptrCast(@constCast(mmio_ptr));
    return .{
        .i2c_ctx = ctx,
        .i2c_write = H.i2cWrite,
        .i2c_read = H.i2cRead,
        .guard = .{
            .ctx = ctx,
            .isolatorRailsReady = H.railsReady,
            .setMuteRelay = H.setMute,
            .setDesktopHvEnable = H.setHv,
            .setOutputRoutePin = H.setRoute,
            .delayMs = H.delayMs,
            .setGainSelect = H.setGain,
            .setHpRailSelect = H.setHpRail,
        },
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
    pub const ssicr_ckdv_shift: u5 = 4;
    pub const ssicr_mst_bit: u32 = 1 << 14;
    pub const ssicr_swl_32: u32 = 0b011 << 16;
    pub const ssicr_dwl_16: u32 = 0b001 << 19;
    pub const ssicr_dwl_24: u32 = 0b100 << 19;
    pub const ssicr_dwl_32: u32 = 0b101 << 19;
    pub const ssicr_mode_i2s32: u32 = ssicr_mst_bit | ssicr_swl_32 | ssicr_dwl_24;
    pub const ssifcr_rfrst_tfrst: u32 = 0x0000_0003;
    pub const ssifcr_aucke: u32 = 0x8000_0000;

    pub const ssifsr_rdf: u32 = 1 << 0;
    pub const ssifsr_rdc_mask: u32 = 0x0000_3F00;
    pub const ssifsr_rdc_shift: u5 = 8;
    pub const ssifsr_tde: u32 = 1 << 16;
    pub const ssifsr_tdc_mask: u32 = 0x3F00_0000;
    pub const ssifsr_tdc_shift: u5 = 24;
    pub const fifo_depth: u32 = 32;

    initialized: bool = false,
    tx_enabled: bool = false,
    rx_enabled: bool = false,
    current_mode_bits: u32 = ssicr_mode_i2s32,
    sample_rate_hz: u32 = 48_000,
    bit_depth: u8 = 24,
    tx_words: u32 = 0,
    rx_words: u32 = 0,

    /// Computes dynamic RA8P1 `SSIE1.SSICR` `CKDV[3:0]` (from 45.1584/49.152 MHz MCLK
    /// to 64*Fs BCLK across 44.1k-768k) and `DWL[2:0]` (16/24/32-bit).
    pub fn computeSsicrMode(sample_rate_hz: u32, bit_depth: u8) u32 {
        const ckdv: u32 = if (sample_rate_hz >= 705_600)
            0b0000 // /1
        else if (sample_rate_hz >= 352_800)
            0b0001 // /2
        else if (sample_rate_hz >= 176_400)
            0b0010 // /4
        else if (sample_rate_hz >= 88_200)
            0b0011 // /8
        else
            0b0100; // /16 (44.1k / 48k)
        const dwl: u32 = switch (bit_depth) {
            16 => ssicr_dwl_16,
            32 => ssicr_dwl_32,
            else => ssicr_dwl_24,
        };
        return ssicr_mst_bit | ssicr_swl_32 | dwl | (ckdv << ssicr_ckdv_shift);
    }

    pub fn init(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus) void {
        mmio.write32(mstpcrc_addr, mmio.read32(mstpcrc_addr) & ~mstp_ssie1_bit);
        _ = mmio.read32(mstpcrc_addr);
        mmio.barrier();

        self.current_mode_bits = computeSsicrMode(self.sample_rate_hz, self.bit_depth);
        mmio.write32(base_addr + off_ssicr, self.current_mode_bits);
        mmio.write32(base_addr + off_ssifcr, ssifcr_rfrst_tfrst | ssifcr_aucke);
        mmio.write32(base_addr + off_ssifcr, ssifcr_aucke);
        mmio.barrier();

        self.initialized = true;
        self.tx_enabled = false;
        self.rx_enabled = false;
    }

    pub fn configureFormat(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus, sample_rate_hz: u32, bit_depth: u8) void {
        if (!self.initialized) self.init(mmio);
        const sr = if (sample_rate_hz >= 8_000 and sample_rate_hz <= 768_000) sample_rate_hz else 48_000;
        const bd: u8 = if (bit_depth == 16 or bit_depth == 24 or bit_depth == 32) bit_depth else 24;
        const next_mode = computeSsicrMode(sr, bd);
        self.sample_rate_hz = sr;
        self.bit_depth = bd;
        if (next_mode == self.current_mode_bits) return;
        const was_tx = self.tx_enabled;
        const was_rx = self.rx_enabled;
        // Stop TX/RX cleanly before changing CKDV/DWL, then restore active directions.
        mmio.write32(base_addr + off_ssicr, next_mode);
        self.current_mode_bits = next_mode;
        var cr = next_mode;
        if (was_tx) cr |= ssicr_ten;
        if (was_rx) cr |= ssicr_ren;
        if (was_tx or was_rx) mmio.write32(base_addr + off_ssicr, cr);
        mmio.barrier();
    }

    pub fn setDirections(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus, tx_en: bool, rx_en: bool) void {
        if (!self.initialized) self.init(mmio);
        if (tx_en == self.tx_enabled and rx_en == self.rx_enabled) return;
        var cr: u32 = self.current_mode_bits;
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

    /// Non-blocking RX FIFO occupancy check via `SSIFSR.RDC[5:0]` (never pops `SSIFRDR`).
    pub fn rxFifoAvailWords(mmio: board.hal_mmio.MmioBus) u32 {
        const fsr = mmio.read32(base_addr + off_ssifsr);
        return (fsr & ssifsr_rdc_mask) >> ssifsr_rdc_shift;
    }

    /// Non-blocking stereo RX read from `SSIFRDR` (`0x4025_D11C`) when `REN == 1`.
    /// On silicon (`!build_options.emu_bridges`), strictly checks `SSIFSR.RDC >= 2`
    /// BEFORE popping `SSIFRDR` so a single-word arrival never splits an L/R stereo pair
    /// and causes permanent channel desync (Rev 1.1 `TLV320ADC5120 SDOUT` routes to
    /// `XU316`, not `SSIE1_B`). Under `-Demu-bridges=true` (`-Dwith-emu=true`),
    /// `ra8-emulator`'s `ssie.zig` serves attached `rx_source` words on `SSIFRDR` reads
    /// with `RDC == 0`, so `RDC == 0` falls back to non-zero sample reads while `RDC == 1`
    /// remains strictly blocked.
    pub fn tryReadStereoFrame(self: *Ssie1Hw, mmio: board.hal_mmio.MmioBus) ?[2]i32 {
        if (!self.rx_enabled) return null;
        const rdc = rxFifoAvailWords(mmio);
        if (rdc < 2) {
            if (!build_options.emu_bridges or rdc != 0) return null;
            const wl = mmio.read32(base_addr + off_ssifrdr);
            const wr = mmio.read32(base_addr + off_ssifrdr);
            if (wl == 0 and wr == 0) return null;
            self.rx_words +|= 2;
            return .{ @bitCast(wl), @bitCast(wr) };
        }
        const wl = mmio.read32(base_addr + off_ssifrdr);
        const wr = mmio.read32(base_addr + off_ssifrdr);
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

/// Re-exported shared-SRAM two-sided Dekker `RIIC0` bus-ownership lock from `board.ipc_layout`.
pub const riic0_lock_magic = board.ipc_layout.riic0_lock_magic;
pub const riic0_lock_addr = board.ipc_layout.riic0_lock_addr;
pub const Riic0BusLock = board.ipc_layout.Riic0BusLock;
pub const riic0LockPtr = board.ipc_layout.riic0LockPtr;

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

test "Ssie1Hw.tryReadStereoFrame checks SSIFSR.RDC >= 2 before popping SSIFRDR (C6)" {
    const MockRxBus = struct {
        ssifsr: u32 = 0,
        fifo: [4]u32 = .{ 0x1111_0001, 0x2222_0002, 0x3333_0003, 0x4444_0004 },
        fifo_idx: usize = 0,
        rdr_reads: u32 = 0,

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
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) return self.ssifsr;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifrdr) {
                self.rdr_reads += 1;
                const v = self.fifo[self.fifo_idx % self.fifo.len];
                self.fifo_idx += 1;
                return v;
            }
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var mock = MockRxBus{};
    var ssie = Ssie1Hw{ .initialized = true, .rx_enabled = true };

    // RDC == 0 (idle / Rev 1.1 ADC routed to XU316): must NOT pop SSIFRDR.
    mock.ssifsr = 0;
    try std.testing.expectEqual(@as(?[2]i32, null), ssie.tryReadStereoFrame(mock.bus()));
    try std.testing.expectEqual(@as(u32, 0), mock.rdr_reads);

    // RDC == 1 (only left channel arrived): must NOT pop SSIFRDR (prevents permanent L/R desync).
    mock.ssifsr = Ssie1Hw.ssifsr_rdf | (@as(u32, 1) << Ssie1Hw.ssifsr_rdc_shift);
    try std.testing.expectEqual(@as(?[2]i32, null), ssie.tryReadStereoFrame(mock.bus()));
    try std.testing.expectEqual(@as(u32, 0), mock.rdr_reads);

    // RDC == 2 (complete stereo pair ready): pops exact L/R pair intact.
    mock.ssifsr = Ssie1Hw.ssifsr_rdf | (@as(u32, 2) << Ssie1Hw.ssifsr_rdc_shift);
    const fr = ssie.tryReadStereoFrame(mock.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), mock.rdr_reads);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x1111_0001))), fr[0]);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x2222_0002))), fr[1]);
    try std.testing.expectEqual(@as(u32, 2), ssie.rx_words);
}

test "applyAmpRailStage enforces AUDIO_MUTE_RELAY_N=0, AUDIO_AUX_PG poll, and therm/fault checks before AUDIO_DESK_EN (M2)" {
    const PinEv = struct { bank: u8, pin: u4, high: bool };
    const MockRailBus = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        pg_ready_after_polls: u32 = 0,
        pg_polls: u32 = 0,
        never_pg: bool = false,
        log: [32]PinEv = undefined,
        log_len: usize = 0,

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
        fn setInput(self: *@This(), sig: board.gpio.Signal, high: bool) void {
            const bit: u32 = @as(u32, 1) << sig.port.pin;
            if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
        }
        fn outHigh(self: *const @This(), sig: board.gpio.Signal) bool {
            return (self.port_out[sig.port.bank] & (@as(u32, 1) << sig.port.pin)) != 0;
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
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr2) {
                    if (bank == board.gpio.audio.aux_pg.port.bank and !self.never_pg) {
                        self.pg_polls += 1;
                        if (self.pg_polls >= self.pg_ready_after_polls and self.outHigh(board.gpio.audio.aux_en)) {
                            self.setInput(board.gpio.audio.aux_pg, true);
                        }
                    }
                    return self.port_in[bank];
                }
                return self.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    const set_bits = val & 0xFFFF;
                    const clr_bits = val >> 16;
                    self.port_out[bank] |= set_bits;
                    self.port_out[bank] &= ~clr_bits;
                    self.port_in[bank] |= set_bits;
                    self.port_in[bank] &= ~clr_bits;
                    if (self.log_len < self.log.len) {
                        if (set_bits != 0) {
                            self.log[self.log_len] = .{ .bank = @intCast(bank), .pin = @intCast(@ctz(set_bits)), .high = true };
                            self.log_len += 1;
                        } else if (clr_bits != 0) {
                            self.log[self.log_len] = .{ .bank = @intCast(bank), .pin = @intCast(@ctz(clr_bits)), .high = false };
                            self.log_len += 1;
                        }
                    }
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    // 1. Healthy bringup: AUDIO_MUTE_RELAY_N=0 -> AUDIO_AUX_EN=1 -> poll AUDIO_AUX_PG -> AUDIO_DESK_EN=1.
    var mock = MockRailBus{ .pg_ready_after_polls = 3 };
    mock.setInput(board.gpio.audio.therm_alert_n, true);
    mock.setInput(board.gpio.audio.fault_n, true);
    mock.setInput(board.gpio.audio.mute_relay_n, true);
    try std.testing.expect(applyAmpRailStage(mock.bus(), .desktop_12v, 16));
    try std.testing.expect(!mock.outHigh(board.gpio.audio.mute_relay_n));
    try std.testing.expect(mock.outHigh(board.gpio.audio.aux_en));
    try std.testing.expect(mock.outHigh(board.gpio.audio.hp_rail_sel));
    try std.testing.expect(mock.outHigh(board.gpio.audio.desk_en));
    try std.testing.expect(mock.pg_polls >= 3);
    // First write MUST drive AUDIO_MUTE_RELAY_N LOW.
    try std.testing.expectEqual(board.gpio.audio.mute_relay_n.port.bank, mock.log[0].bank);
    try std.testing.expectEqual(board.gpio.audio.mute_relay_n.port.pin, mock.log[0].pin);
    try std.testing.expect(!mock.log[0].high);

    // 2. AUDIO_AUX_PG never rises -> refuses AUDIO_DESK_EN.
    var no_pg = MockRailBus{ .never_pg = true };
    no_pg.setInput(board.gpio.audio.therm_alert_n, true);
    no_pg.setInput(board.gpio.audio.fault_n, true);
    try std.testing.expect(!applyAmpRailStage(no_pg.bus(), .desktop_12v, 8));
    try std.testing.expect(!no_pg.outHigh(board.gpio.audio.desk_en));
    try std.testing.expect(!no_pg.outHigh(board.gpio.audio.mute_relay_n));

    // 3. AUDIO_THERM_ALERT_N asserted LOW -> refuses AUDIO_DESK_EN.
    var therm = MockRailBus{ .pg_ready_after_polls = 1 };
    therm.setInput(board.gpio.audio.therm_alert_n, false);
    therm.setInput(board.gpio.audio.fault_n, true);
    try std.testing.expect(!applyAmpRailStage(therm.bus(), .desktop_12v, 8));
    try std.testing.expect(!therm.outHigh(board.gpio.audio.desk_en));

    // 4. AUDIO_FLT_N asserted LOW -> refuses AUDIO_DESK_EN.
    var flt = MockRailBus{ .pg_ready_after_polls = 1 };
    flt.setInput(board.gpio.audio.therm_alert_n, true);
    flt.setInput(board.gpio.audio.fault_n, false);
    try std.testing.expect(!applyAmpRailStage(flt.bus(), .desktop_8v5, 8));
    try std.testing.expect(!flt.outHigh(board.gpio.audio.desk_en));

    // 5. Stage .off tears down mute -> desk -> aux cleanly.
    try std.testing.expect(applyAmpRailStage(mock.bus(), .off, 8));
    try std.testing.expect(!mock.outHigh(board.gpio.audio.desk_en));
    try std.testing.expect(!mock.outHigh(board.gpio.audio.aux_en));
    try std.testing.expect(!mock.outHigh(board.gpio.audio.mute_relay_n));
}

test "applyGuardedFormatAndMclk switches XU_CLK_SEL while muted across 44.1 <-> 48 kHz families (M1)" {
    const MockMclkBus = struct {
        xu_clk_sel_high: bool = true,
        xu_clk_writes: u32 = 0,
        mute_relay_high_at_clk_switch: bool = true,
        port_out: [16]u32 = @splat(0),
        i2c_regs: [32]u8 = @splat(0),
        i2c_len: usize = 0,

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
        fn r8(_: *anyopaque, _: usize) u8 {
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
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const p = board.gpio.audio.xu_clk_sel.port;
            if (addr == board.hal_mmio.port_io.pcntr3Addr(p.bank)) {
                const bit: u32 = @as(u32, 1) << p.pin;
                if ((val & bit) != 0) {
                    self.xu_clk_sel_high = true;
                    self.xu_clk_writes += 1;
                    self.mute_relay_high_at_clk_switch = (self.port_out[board.gpio.audio.mute_relay_n.port.bank] & (@as(u32, 1) << board.gpio.audio.mute_relay_n.port.pin)) != 0;
                } else if ((val & (bit << 16)) != 0) {
                    self.xu_clk_sel_high = false;
                    self.xu_clk_writes += 1;
                    self.mute_relay_high_at_clk_switch = (self.port_out[board.gpio.audio.mute_relay_n.port.bank] & (@as(u32, 1) << board.gpio.audio.mute_relay_n.port.pin)) != 0;
                }
            }
        }
        fn bar(_: *anyopaque) void {}
        fn railsReady(_: ?*anyopaque) bool {
            return true;
        }
        fn setMute(ctx: ?*anyopaque, muted: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const mp = board.gpio.audio.mute_relay_n.port;
            const bit: u32 = @as(u32, 1) << mp.pin;
            if (!muted) self.port_out[mp.bank] |= bit else self.port_out[mp.bank] &= ~bit;
        }
        fn setHv(_: ?*anyopaque, _: bool) bool {
            return true;
        }
        fn setRoute(_: ?*anyopaque, _: board.audio_dsp_pro.OutputRouteKind) void {}
        fn delayMs(_: ?*anyopaque, _: u32) void {}
        fn i2cWrite(ctx: ?*anyopaque, _: u7, reg: u8, _: u8) board.audio_dsp_pro.DacError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.i2c_len < self.i2c_regs.len) {
                self.i2c_regs[self.i2c_len] = reg;
                self.i2c_len += 1;
            }
        }
    };

    var hw = MockMclkBus{};
    var dac = board.audio_dsp_pro.Es9039Controller{
        .i2c_ctx = &hw,
        .i2c_write = MockMclkBus.i2cWrite,
        .guard = .{
            .ctx = &hw,
            .isolatorRailsReady = MockMclkBus.railsReady,
            .setMuteRelay = MockMclkBus.setMute,
            .setDesktopHvEnable = MockMclkBus.setHv,
            .setOutputRoutePin = MockMclkBus.setRoute,
            .delayMs = MockMclkBus.delayMs,
        },
    };
    try dac.initSafeMuted();
    try dac.setMute(false);

    var cur_fam: ?board.clocks.audio_mclk.Family = .family_48k;
    // Switch unmuted 48 kHz -> 44.1 kHz: must mute relay before toggling XU_CLK_SEL LOW, then unmute.
    try applyGuardedFormatAndMclk(&dac, hw.bus(), &cur_fam, dacSampleRateFromHz(44_100), dacBitDepthFromBits(16));
    try std.testing.expectEqual(board.clocks.audio_mclk.Family.family_44k1, cur_fam.?);
    try std.testing.expectEqual(board.clocks.audio_mclk.sel_44k1_level, hw.xu_clk_sel_high);
    try std.testing.expect(!hw.mute_relay_high_at_clk_switch);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.pcm_44k1, dac.sample_rate);
    try std.testing.expectEqual(board.audio_dsp_pro.DacBitDepth.bits_16, dac.bit_depth);
    try std.testing.expect(!dac.muted);

    // Switch back 44.1 kHz -> 96 kHz (48 kHz family): XU_CLK_SEL toggles HIGH while muted.
    try applyGuardedFormatAndMclk(&dac, hw.bus(), &cur_fam, dacSampleRateFromHz(96_000), dacBitDepthFromBits(24));
    try std.testing.expectEqual(board.clocks.audio_mclk.Family.family_48k, cur_fam.?);
    try std.testing.expectEqual(board.clocks.audio_mclk.sel_48k_level, hw.xu_clk_sel_high);
    try std.testing.expect(!hw.mute_relay_high_at_clk_switch);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.pcm_96k, dac.sample_rate);
    try std.testing.expectEqual(board.audio_dsp_pro.DacBitDepth.bits_24, dac.bit_depth);
}

test "Ssie1Hw computes dynamic CKDV and DWL across 44.1k-768k and 16/24/32-bit" {
    const m48_24 = Ssie1Hw.computeSsicrMode(48_000, 24);
    try std.testing.expectEqual(@as(u32, 0b0100), (m48_24 >> Ssie1Hw.ssicr_ckdv_shift) & 0xF);
    try std.testing.expectEqual(Ssie1Hw.ssicr_dwl_24, m48_24 & (0b111 << 19));

    const m96_16 = Ssie1Hw.computeSsicrMode(96_000, 16);
    try std.testing.expectEqual(@as(u32, 0b0011), (m96_16 >> Ssie1Hw.ssicr_ckdv_shift) & 0xF);
    try std.testing.expectEqual(Ssie1Hw.ssicr_dwl_16, m96_16 & (0b111 << 19));

    const m192_32 = Ssie1Hw.computeSsicrMode(192_000, 32);
    try std.testing.expectEqual(@as(u32, 0b0010), (m192_32 >> Ssie1Hw.ssicr_ckdv_shift) & 0xF);
    try std.testing.expectEqual(Ssie1Hw.ssicr_dwl_32, m192_32 & (0b111 << 19));

    const m384_24 = Ssie1Hw.computeSsicrMode(384_000, 24);
    try std.testing.expectEqual(@as(u32, 0b0001), (m384_24 >> Ssie1Hw.ssicr_ckdv_shift) & 0xF);

    const m768_32 = Ssie1Hw.computeSsicrMode(768_000, 32);
    try std.testing.expectEqual(@as(u32, 0b0000), (m768_32 >> Ssie1Hw.ssicr_ckdv_shift) & 0xF);
    try std.testing.expectEqual(Ssie1Hw.ssicr_dwl_32, m768_32 & (0b111 << 19));
}

test "ThermalHysteresisState prevents relay chatter at 50 C and BatterySagEval enforces pack_mv + J201 3A limit" {
    var tfsm: ThermalHysteresisState = .{};
    try std.testing.expectEqual(ThermalTierLocal.normal, tfsm.update(440, false));
    try std.testing.expectEqual(ThermalTierLocal.warm_throttle, tfsm.update(450, false));
    // 43.0 C stays warm_throttle until <= 42.0 C.
    try std.testing.expectEqual(ThermalTierLocal.warm_throttle, tfsm.update(430, false));
    try std.testing.expectEqual(ThermalTierLocal.normal, tfsm.update(420, false));

    // Enter hot_disable_desktop_amp at 50.0 C; 49.0 C and 48.0 C MUST NOT chatter back!
    try std.testing.expectEqual(ThermalTierLocal.hot_disable_desktop_amp, tfsm.update(500, false));
    try std.testing.expectEqual(ThermalTierLocal.hot_disable_desktop_amp, tfsm.update(490, false));
    try std.testing.expectEqual(ThermalTierLocal.hot_disable_desktop_amp, tfsm.update(471, false));
    try std.testing.expectEqual(ThermalTierLocal.warm_throttle, tfsm.update(470, false));

    // Critical shutdown at 60.0 C latches until <= 55.0 C.
    try std.testing.expectEqual(ThermalTierLocal.critical_shutdown, tfsm.update(600, false));
    try std.testing.expectEqual(ThermalTierLocal.critical_shutdown, tfsm.update(560, false));
    try std.testing.expectEqual(ThermalTierLocal.hot_disable_desktop_amp, tfsm.update(550, false));

    // Battery sag + J201 3.0 A discharge cap.
    const ok = evaluateBatterySag(80, 7800, -500);
    try std.testing.expectEqual(BatterySagTier.normal, ok.tier);
    try std.testing.expect(ok.discharge_ok and ok.allow_desktop_on_battery);

    const warn = evaluateBatterySag(25, 6950, -1200);
    try std.testing.expectEqual(BatterySagTier.warn_step_down, warn.tier);
    try std.testing.expect(warn.discharge_ok);

    const fold = evaluateBatterySag(25, 6750, -1500);
    try std.testing.expectEqual(BatterySagTier.foldback_portable, fold.tier);
    try std.testing.expect(!fold.allow_desktop_on_battery);

    const uvlo = evaluateBatterySag(15, 6600, -2000);
    try std.testing.expectEqual(BatterySagTier.pre_uvlo_cutoff, uvlo.tier);
    try std.testing.expect(!uvlo.discharge_ok);

    const j201 = evaluateBatterySag(80, 7800, -3000);
    try std.testing.expectEqual(BatterySagTier.pre_uvlo_cutoff, j201.tier);
    try std.testing.expect(!j201.discharge_ok);

    // MicRxRing forwards stereo frames cleanly.
    var mctrl: MicRxRingCtrl = .{};
    var mbuf: [8]u32 = @splat(0);
    const mring = MicRxRing.fromSlice(&mctrl, &mbuf);
    try std.testing.expect(mring.writeStereoFrame(12345, -67890));
    const got = mring.readStereoFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual([2]i32{ 12345, -67890 }, got);
    try std.testing.expectEqual(@as(?[2]i32, null), mring.readStereoFrame());
}

test "resolveRingDacFormat maps DoP and Native DSD512 accurately (RA8FW-2351)" {
    const dop64 = resolveRingDacFormat(1, 1, 176_400, 24);
    try std.testing.expect(dop64.is_dsd);
    try std.testing.expectEqual(board.audio_dsp_pro.DacInputMode.dop, dop64.mode);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.dsd64, dop64.rate);

    const nat512 = resolveRingDacFormat(2, 4, 705_600, 32);
    try std.testing.expect(nat512.is_dsd);
    try std.testing.expectEqual(board.audio_dsp_pro.DacInputMode.dsd_native, nat512.mode);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.dsd512, nat512.rate);

    const pcm = resolveRingDacFormat(0, 0, 96_000, 24);
    try std.testing.expect(!pcm.is_dsd);
    try std.testing.expectEqual(board.audio_dsp_pro.DacInputMode.i2s_pcm, pcm.mode);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.pcm_96k, pcm.rate);
}
