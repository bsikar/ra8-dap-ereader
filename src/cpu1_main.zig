// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (cpu1) always-running audiophile audio daemon entrypoint.
//! Coordinates `board.board_init.initCpu1Board()`, `fw_os_audio.AudioDaemon`,
//! `fw_os_audio.DcAndUnderrunWatchdog`, zero-heap `fw_drv_audio` DSP/safety,
//! `fw_os_diagnostics.FlightRecorder`, shared-SRAM `fw_rpc` IPC polling,
//! and lock-free `SharedSnapshot` publishing at `0x2218_0100` for `cpu0`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");

pub const daemon_core = "cortex-m33";
pub const full_stack_enabled = build_options.has_fw_libs;

/// Shared-SRAM live audio signal & mic VU mirror placed at
/// `mailbox_header.base + 0xA0` (`0x2218_00A0`, exact 32-byte cacheline
/// matching `src/apps/dap/drivers.zig` `AudioSignalIpcMirror`).
pub const audio_signal_mirror_magic: u32 = 0x5241_3841;
pub const audio_signal_mirror_offset: u32 = 0xA0;
pub const unmeasured_i16: i16 = std.math.minInt(i16);
pub const unmeasured_u16: u16 = std.math.maxInt(u16);

pub const AudioSignalFlags = struct {
    pub const valid: u16 = 1 << 0;
    pub const clock_locked_valid: u16 = 1 << 1;
    pub const clock_locked: u16 = 1 << 2;
    pub const dc_fault_active: u16 = 1 << 3;
    pub const mic_rx_active: u16 = 1 << 4;
};

pub const AudioSignalIpcMirror = extern struct {
    magic: u32 = audio_signal_mirror_magic,
    seq: u32 = 0,
    rms_dbfs_dc: i16 = unmeasured_i16,
    peak_dbfs_dc: i16 = unmeasured_i16,
    noise_floor_dbfs_dc: i16 = unmeasured_i16,
    snr_db_dc: u16 = unmeasured_u16,
    mic_peak_dbfs_dc: i16 = unmeasured_i16,
    flags: u16 = 0,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    tx_frames: u32 = 0,
};

comptime {
    if (@sizeOf(AudioSignalIpcMirror) != 32) {
        @compileError("AudioSignalIpcMirror must fit one 32-byte cacheline");
    }
    if (audio_signal_mirror_offset + @sizeOf(AudioSignalIpcMirror) > board.ipc_layout.hw_services_mirror_offset) {
        @compileError("AudioSignalIpcMirror overlaps HwServicesIpcMirror");
    }
}

/// Shared-SRAM SPSC 32-bit PCM word staging ring control block at start of
/// `IPC_RESERVED_TAIL` (`0x2218_C400`, 64 B = 2 cachelines) paired with
/// `IPC_AUDIO_PCM_STAGING_RING` (`0x2218_4400`, 32 KiB = 8192 x `u32`).
pub const pcm_staging_magic: u32 = 0x5241_3850;
pub const pcm_staging_ring_words: u32 = board.ipc_layout.audio_pcm_staging_ring.size / 4;
pub const pcm_staging_ctrl_addr: usize = board.ipc_layout.reserved_tail.base;

pub const PcmStagingCtrl = extern struct {
    magic: u32 align(32) = pcm_staging_magic,
    head_words: u32 = 0,
    sample_rate_hz: u32 = 48_000,
    track_id: u32 = 0,
    generation: u32 = 0,
    bit_depth: u8 = 16,
    channels: u8 = 2,
    stream_active: u8 = 0,
    mic_capture_en: u8 = 0,
    fade_atten_q30: u32 = 0,
    _pad0: [4]u8 = @splat(0),

    tail_words: u32 align(32) = 0,
    consumed_generation: u32 = 0,
    ssie_tx_words: u32 = 0,
    ssie_rx_words: u32 = 0,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    _pad1: [8]u8 = @splat(0),
};

comptime {
    if (@sizeOf(PcmStagingCtrl) != 64) {
        @compileError("PcmStagingCtrl must be 64 bytes (2 cachelines)");
    }
    if (@offsetOf(PcmStagingCtrl, "tail_words") != 32) {
        @compileError("PcmStagingCtrl consumer line must start at offset 32");
    }
}

inline fn pcmMemoryBarrier() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

pub const PcmStagingRing = struct {
    ctrl: *volatile PcmStagingCtrl,
    words: [*]volatile u32,
    cap_words: u32 = pcm_staging_ring_words,

    pub fn hardware() PcmStagingRing {
        return .{
            .ctrl = @ptrFromInt(pcm_staging_ctrl_addr),
            .words = @ptrFromInt(board.ipc_layout.audio_pcm_staging_ring.base),
            .cap_words = pcm_staging_ring_words,
        };
    }

    pub fn fromSlice(ctrl: *PcmStagingCtrl, buf: []u32) PcmStagingRing {
        return .{
            .ctrl = ctrl,
            .words = buf.ptr,
            .cap_words = @intCast(buf.len),
        };
    }

    pub fn availableWords(self: *const PcmStagingRing) u32 {
        const used = self.ctrl.head_words -% self.ctrl.tail_words;
        return if (used > self.cap_words) 0 else used;
    }

    pub fn readStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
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

    pub fn setIdle(self: *PcmSignalAnalyzer) void {
        self.win_frames = 0;
        self.win_sum_sq = 0.0;
        self.win_sum_dc_l = 0.0;
        self.win_sum_dc_r = 0.0;
        self.win_peak = 0.0;
        self.rms_dbfs_dc = null;
        self.peak_dbfs_dc = null;
        self.noise_floor_dbfs_dc = null;
        self.snr_db_dc = null;
        self.clock_locked = null;
    }

    pub fn resetWindow(self: *PcmSignalAnalyzer, bit_depth: u8) void {
        self.bit_depth = if (bit_depth == 16 or bit_depth == 24) bit_depth else 32;
        self.win_frames = 0;
        self.win_sum_sq = 0.0;
        self.win_sum_dc_l = 0.0;
        self.win_sum_dc_r = 0.0;
        self.win_peak = 0.0;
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
        const frame_peak = @max(@abs(nl), @abs(nr));
        if (frame_peak > self.win_peak) self.win_peak = frame_peak;
        self.win_frames += 1;

        const n_f: f64 = @floatFromInt(self.win_frames);
        const rms = @sqrt(self.win_sum_sq / n_f);
        const floor_dc = dacFloorDbfsDc(self.bit_depth);
        const rms_dc = linearToDbfsDc(rms, floor_dc);
        const peak_dc = linearToDbfsDc(self.win_peak, floor_dc);

        const completed = self.win_frames >= analysis_window_frames;
        if (completed or self.rms_dbfs_dc == null) {
            self.rms_dbfs_dc = rms_dc;
            self.peak_dbfs_dc = peak_dc;
        }

        if (completed) {
            if (rms_dc <= -600) {
                if (self.measured_noise_floor_dc) |prev| {
                    self.measured_noise_floor_dc = @min(prev, rms_dc);
                } else {
                    self.measured_noise_floor_dc = rms_dc;
                }
            }
            const dc_l = self.win_sum_dc_l / n_f;
            const dc_r = self.win_sum_dc_r / n_f;
            const dom_dc = @max(@abs(dc_l), @abs(dc_r));
            const dc_pm: u16 = @intCast(std.math.clamp(@as(i32, @intFromFloat(@round(dom_dc * 1000.0))), 0, 1000));
            if (dc_pm >= dc_fault_threshold_permille) {
                if (!self.dc_fault_active) {
                    self.dc_fault_count +|= 1;
                }
                self.dc_fault_active = true;
            } else {
                self.dc_fault_active = false;
            }
            self.win_frames = 0;
            self.win_sum_sq = 0.0;
            self.win_sum_dc_l = 0.0;
            self.win_sum_dc_r = 0.0;
            self.win_peak = 0.0;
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

pub const AudioCore = if (full_stack_enabled) FullAudioCore else MinimalAudioCore;

const MinimalAudioCore = struct {
    pub fn init() MinimalAudioCore {
        return .{};
    }
};

const FullAudioCore = struct {
    pub const fw_rpc = @import("fw_rpc");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");

    comptime {
        if (fw_os_audio.protocol_version != 1)
            @compileError("unexpected fw_os_audio protocol version");
        if (fw_drv_audio.es9039q2m.default_i2c_addr != 0x48)
            @compileError("ES9039Q2M default I2C address mismatch");
        if (board.ipc_layout.seqlock_audio_snapshot.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("SharedSnapshot exceeds IPC_SEQLOCK_AUDIO_SNAPSHOT window");
        _ = fw_drv_audio.biquad_eq.ParametricEq;
        _ = fw_drv_audio.transition_ramp.RateTransitionFsm;
        _ = fw_os_diagnostics.flight_recorder.DefaultFlightRecorder;
    }

    const RpcTransportGlue = struct {
        fn send(ctx: *anyopaque, bytes: []const u8) fw_rpc.Transport.Error!void {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            if (!ch.send(bytes)) return error.LinkFull;
        }
        fn receive(ctx: *anyopaque, into: []u8) fw_rpc.Transport.Error!usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.receive(into);
        }
        fn poll(ctx: *anyopaque) usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.poll();
        }
        const vtable: fw_rpc.Transport.VTable = .{
            .send = send,
            .receive = receive,
            .poll = poll,
        };
    };

    const WatchdogRelayGlue = struct {
        fn emergencyMute(ctx: *anyopaque, fault_bits: u16) void {
            const self: *FullAudioCore = @ptrCast(@alignCast(ctx));
            self.daemon.routing.emergencyShutdown(fault_bits);
            _ = self.flight_recorder.record(self.now_ms, .audio_fault, .fault, 0x01F9, fault_bits, "wdog_mute");
        }
        fn softMute(ctx: *anyopaque, muted: bool) void {
            const self: *FullAudioCore = @ptrCast(@alignCast(ctx));
            self.daemon.routing.setUserMute(muted);
        }
    };

    local_snapshot: fw_os_audio.SharedSnapshot = .{},
    daemon: fw_os_audio.AudioDaemon = undefined,
    watchdog: fw_os_audio.DcAndUnderrunWatchdog = undefined,
    eq: fw_drv_audio.biquad_eq.ParametricEq = .{},
    dsp_pro: board.audio_dsp_pro.DspProChain = undefined,
    rate_ramp: fw_drv_audio.transition_ramp.RateTransitionFsm = .{},
    flight_recorder: fw_os_diagnostics.flight_recorder.DefaultFlightRecorder = .{},
    board_handles: ?board.board_init.Cpu1BoardHandles = null,

    rpc_channel: board.ipc_transport.SharedRpcChannel = undefined,
    rpc_rx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    rpc_tx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    ssie1: Ssie1Hw = .{},
    signal_analyzer: PcmSignalAnalyzer = .{},
    mic_analyzer: MicVuAnalyzer = .{},
    pcm_ring: ?PcmStagingRing = null,
    signal_mirror_seq: u32 = 0,
    now_ms: u64 = 0,

    pub noinline fn initInPlace(
        self: *FullAudioCore,
        hw: fw_os_audio.AmpHardware,
        shared_snapshot_override: ?*fw_os_audio.SharedSnapshot,
    ) void {
        @memset(std.mem.asBytes(self), 0);
        // Initialize non-zero defaults strictly in-place after @memset(0) to avoid
        // staging large FlightRecorder(64) (~3.7 KiB) and ParametricEq (~0.7 KiB)
        // .rodata init templates in MRAM_CPU1.
        self.local_snapshot = .{};
        self.eq.sample_rate_hz = 48_000;
        self.eq.auto_headroom = true;
        self.eq.headroom_gain_q30 = fw_drv_audio.biquad_eq.BiquadCoeffs.unity.b0;
        for (&self.eq.specs) |*s| s.* = .{};
        for (&self.eq.coeffs) |*c| c.* = fw_drv_audio.biquad_eq.BiquadCoeffs.unity;
        self.dsp_pro = .{};
        self.dsp_pro.eq.sample_rate_hz = 48_000;
        self.rate_ramp = .{};
        self.flight_recorder.cfg = .{};
        self.flight_recorder.next_seq = 1;
        self.board_handles = null;
        self.ssie1 = .{};
        self.signal_analyzer = .{};
        self.mic_analyzer = .{};
        self.pcm_ring = null;
        self.signal_mirror_seq = 0;
        self.now_ms = 0;

        const snap_ptr = shared_snapshot_override orelse &self.local_snapshot;
        snap_ptr.* = .{};
        // Initialize AudioDaemon strictly in-place to avoid placing its ~10 KiB
        // PlaybackQueue/BookmarkStore/RpcServer on CPU1's 8 KiB stack (MSPLIM).
        self.daemon.pipeline = fw_os_audio.AudioPipeline.noop();
        self.daemon.routing = fw_os_audio.RouteController.init(hw, .{});
        self.daemon.dsp = .{};
        self.daemon.shared_snapshot = snap_ptr;
        self.daemon.state_dirty = true;
        self.daemon.pipeline.applyDsp(self.daemon.pipeline.ptr, &self.daemon.dsp);
        self.daemon.publishSnapshot();
        self.watchdog = fw_os_audio.DcAndUnderrunWatchdog.init(.{
            .ptr = @ptrCast(self),
            .emergencyMute = WatchdogRelayGlue.emergencyMute,
            .softMute = WatchdogRelayGlue.softMute,
        }, .{});
        _ = self.flight_recorder.record(0, .audio_fault, .info, 0x0100, 0, "cpu1_init");
    }

    pub fn attachRpc(self: *FullAudioCore, channel: board.ipc_transport.SharedRpcChannel) void {
        self.rpc_channel = channel;
        const wire: fw_rpc.Transport = .{
            .ctx = @ptrCast(&self.rpc_channel),
            .vtable = &RpcTransportGlue.vtable,
        };
        self.daemon.attachRpc(wire, &self.rpc_rx_buf);
    }

    pub noinline fn initHardware(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu1InitConfig) !void {
        self.board_handles = null;
        const handles = board.board_init.initCpu1Board(mmio, cfg) catch |err| {
            _ = self.flight_recorder.record(1, .audio_fault, .fault, 0x01F0, 0, "cpu1_hw_fail");
            return err;
        };
        self.board_handles = handles;
        _ = self.flight_recorder.record(1, .audio_fault, .info, 0x0101, handles.dma_tx_channel, "cpu1_hw_ok");
    }

    pub fn tick(self: *FullAudioCore, dt_ms: u32, render_budget_frames: u32) void {
        self.now_ms +|= dt_ms;
        self.daemon.tick(self.now_ms, &self.rpc_tx_buf, render_budget_frames);
    }

    /// Inspect real rendered stereo PCM frames through the DC-offset watchdog.
    pub fn inspectRenderedFrames(self: *FullAudioCore, frames: []const [2]f64) bool {
        if (frames.len == 0) return false;
        return self.watchdog.inspectFramesF64(frames);
    }

    pub fn attachPcmRing(self: *FullAudioCore, ring: PcmStagingRing) void {
        self.pcm_ring = ring;
    }

    /// Non-blocking SSIE1 TX/RX FIFO pump and live PCM/mic telemetry update.
    /// Never stalls CPU1 if TX FIFO is full or RX ADC is asleep/silent.
    pub fn pumpAudioIo(
        self: *FullAudioCore,
        mmio: board.hal_mmio.MmioBus,
        max_tx_frames: u32,
        max_rx_frames: u32,
    ) void {
        const ring = self.pcm_ring orelse return;
        const ctrl = ring.ctrl;
        if (ctrl.magic != pcm_staging_magic) return;

        if (ctrl.generation != ctrl.consumed_generation) {
            self.signal_analyzer.resetWindow(ctrl.bit_depth);
            self.dsp_pro.resetState();
            if (ctrl.sample_rate_hz >= 8_000 and ctrl.sample_rate_hz <= 768_000) {
                self.dsp_pro.setSampleRate(ctrl.sample_rate_hz) catch {};
            }
            ctrl.consumed_generation = ctrl.generation;
        }
        const atten = @min(ctrl.fade_atten_q30, @as(u32, @intCast(board.audio_dsp_pro.q30_one_i32)));
        self.dsp_pro.fade_gain_q30 = board.audio_dsp_pro.q30_one_i32 - @as(i32, @intCast(atten));

        const want_tx = (ctrl.stream_active != 0) or (ring.availableWords() >= 2);
        if (want_tx) {
            if (builtin.os.tag == .freestanding) {
                var dig = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.dig_en);
                var aux = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_en);
                if (!dig.readHigh()) dig.writeHigh(true);
                if (!aux.readHigh()) aux.writeHigh(true);
            }
            var sent: u32 = 0;
            while (sent < max_tx_frames) : (sent += 1) {
                if (Ssie1Hw.txFifoRoomWords(mmio) < 2) break;
                const raw_fr = ring.readStereoFrame() orelse break;
                const fr = self.dsp_pro.processPair(raw_fr[0], raw_fr[1]);
                if (!self.ssie1.tryWriteStereoFrame(mmio, fr[0], fr[1])) break;
                const prev_dc_trips = self.watchdog.telemetry().dc_trip_count;
                const norm = self.signal_analyzer.feedStereoFrame(fr[0], fr[1]);
                _ = self.watchdog.inspectFramesF64(&.{norm});
                if (self.watchdog.telemetry().dc_trip_count > prev_dc_trips and !self.signal_analyzer.dc_fault_active) {
                    self.signal_analyzer.dc_fault_count +|= 1;
                    self.signal_analyzer.dc_fault_active = true;
                }
            }
            if (sent == 0 and ctrl.stream_active != 0 and self.daemon.state == .playing and ring.availableWords() < 2) {
                self.signal_analyzer.underrun_count +|= 1;
            }
            ctrl.ssie_tx_words = self.ssie1.tx_words;
            ctrl.underrun_count = self.signal_analyzer.underrun_count;
            ctrl.dc_fault_count = self.signal_analyzer.dc_fault_count;
        } else {
            if (self.ssie1.tx_enabled) {
                self.ssie1.setDirections(mmio, false, self.ssie1.rx_enabled);
            }
            self.signal_analyzer.setIdle();
        }

        const want_rx = (ctrl.mic_capture_en != 0);
        if (want_rx) {
            self.ssie1.setDirections(mmio, self.ssie1.tx_enabled, true);
            var rx_n: u32 = 0;
            var max_peak: f64 = 0.0;
            while (rx_n < max_rx_frames) {
                const fr = self.ssie1.tryReadStereoFrame(mmio) orelse break;
                const nl = @abs(@as(f64, @floatFromInt(fr[0])) / 2_147_483_648.0);
                const nr = @abs(@as(f64, @floatFromInt(fr[1])) / 2_147_483_648.0);
                max_peak = @max(max_peak, @max(nl, nr));
                rx_n += 1;
            }
            if (rx_n > 0) {
                self.mic_analyzer.recordPeakLinear(max_peak, rx_n);
                ctrl.ssie_rx_words = self.ssie1.rx_words;
            }
        } else {
            if (self.ssie1.rx_enabled) {
                self.ssie1.setDirections(mmio, self.ssie1.tx_enabled, false);
            }
            self.mic_analyzer.setIdle();
        }
    }

    pub fn buildSignalMirror(self: *FullAudioCore) AudioSignalIpcMirror {
        self.signal_mirror_seq +%= 1;
        var flags: u16 = AudioSignalFlags.valid;
        if (self.signal_analyzer.clock_locked) |lk| {
            flags |= AudioSignalFlags.clock_locked_valid;
            if (lk) flags |= AudioSignalFlags.clock_locked;
        }
        if (self.signal_analyzer.dc_fault_active or self.watchdog.isFaulted()) {
            flags |= AudioSignalFlags.dc_fault_active;
        }
        if (self.mic_analyzer.active and self.mic_analyzer.peak_dbfs_dc != null) {
            flags |= AudioSignalFlags.mic_rx_active;
        }
        return .{
            .magic = audio_signal_mirror_magic,
            .seq = self.signal_mirror_seq,
            .rms_dbfs_dc = self.signal_analyzer.rms_dbfs_dc orelse unmeasured_i16,
            .peak_dbfs_dc = self.signal_analyzer.peak_dbfs_dc orelse unmeasured_i16,
            .noise_floor_dbfs_dc = self.signal_analyzer.noise_floor_dbfs_dc orelse unmeasured_i16,
            .snr_db_dc = self.signal_analyzer.snr_db_dc orelse unmeasured_u16,
            .mic_peak_dbfs_dc = self.mic_analyzer.peak_dbfs_dc orelse unmeasured_i16,
            .flags = flags,
            .underrun_count = self.daemon.underrun_count +| self.signal_analyzer.underrun_count,
            .dc_fault_count = self.signal_analyzer.dc_fault_count,
            .tx_frames = self.signal_analyzer.tx_frames,
        };
    }

    /// Build an `Es9039Controller` guarded by Rev 1.1 `AUDIO_DIG_EN` (U404) + `AUDIO_AUX_EN` (U424).
    pub fn makeEs9039Controller(mmio_ptr: *const board.hal_mmio.MmioBus) board.audio_dsp_pro.Es9039Controller {
        const H = struct {
            fn i2cWrite(ctx: ?*anyopaque, addr: u7, reg: u8, val: u8) board.audio_dsp_pro.DacError!void {
                const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
                var bus = board.bsp_bindings.HardwareRiicBus.init(m.*, .i2c_sens) orelse return error.I2cNack;
                bus.write(addr, &.{ reg, val }) catch return error.I2cNack;
            }
            fn i2cRead(ctx: ?*anyopaque, addr: u7, reg: u8) board.audio_dsp_pro.DacError!u8 {
                const m: *const board.hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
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
        return .{
            .i2c_ctx = @ptrCast(@constCast(mmio_ptr)),
            .i2c_write = H.i2cWrite,
            .i2c_read = H.i2cRead,
            .guard = .{
                .ctx = @ptrCast(@constCast(mmio_ptr)),
                .isolatorRailsReady = H.railsReady,
                .setMuteRelay = H.setMute,
                .setDesktopHvEnable = H.setHv,
                .setOutputRoutePin = H.setRoute,
                .delayMs = H.delayMs,
            },
        };
    }

    pub fn publishSignalMirror(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus, base_addr: usize) void {
        const m = self.buildSignalMirror();
        const words: *const [8]u32 = @ptrCast(@alignCast(&m));
        for (words, 0..) |w, i| {
            mmio.write32(base_addr + i * 4, w);
        }
        mmio.barrier();
    }
};

var cpu1_core_storage: AudioCore = undefined;
/// Non-zero `.data` sentinel verified after `board.startup.initDataAndBss` at reset.
var cpu1_data_init_sentinel: u32 = 0x5241_3831;

fn initCpu1RuntimeMemory() void {
    if (builtin.os.tag != .freestanding) return;
    const syms = struct {
        extern var g_ra8_cpu1_data_start: u8;
        extern var g_ra8_cpu1_data_end: u8;
        extern const g_ra8_cpu1_data_load: u8;
        extern var g_ra8_cpu1_bss_start: u8;
        extern var g_ra8_cpu1_bss_end: u8;
    };
    const data_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_data_start);
    const data_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_data_end);
    const data_load: [*]const u8 = @ptrCast(&syms.g_ra8_cpu1_data_load);
    const bss_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_bss_start);
    const bss_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_bss_end);
    const data_len = @intFromPtr(data_end) - @intFromPtr(data_start);
    const bss_len = @intFromPtr(bss_end) - @intFromPtr(bss_start);
    board.startup.initDataAndBss(
        data_start[0..data_len],
        data_load[0..data_len],
        bss_start[0..bss_len],
    ) catch faultSpin();
}

fn currentSp() u32 {
    if (builtin.cpu.arch == .thumb) {
        return asm ("mov %[out], sp"
            : [out] "=r" (-> u32),
        );
    }
    return 0;
}

fn trapCpu1Fault(kind: board.startup.FaultKind) noreturn {
    const mmio = board.hal_mmio.HardwareMmio.bus();
    const pc: u32 = @truncate(@intFromPtr(&trapCpu1Fault));
    const lr: u32 = @truncate(@returnAddress());
    _ = board.startup.faultTrap(mmio, .cpu1_m33, kind, 0, pc, lr, currentSp());
    faultSpin();
}

fn cpu1NmiHandler() callconv(.c) noreturn {
    trapCpu1Fault(.nmi);
}
fn cpu1HardFaultHandler() callconv(.c) noreturn {
    trapCpu1Fault(.hard_fault);
}
fn cpu1MemManageHandler() callconv(.c) noreturn {
    trapCpu1Fault(.mem_manage);
}
fn cpu1BusFaultHandler() callconv(.c) noreturn {
    trapCpu1Fault(.bus_fault);
}
fn cpu1UsageFaultHandler() callconv(.c) noreturn {
    trapCpu1Fault(.usage_fault);
}
fn cpu1SecureFaultHandler() callconv(.c) noreturn {
    trapCpu1Fault(.secure_fault);
}

pub fn bootCpu1() callconv(.c) noreturn {
    board.startup.writeMspLim(board.linker_contract.cpu1_stack_limit);
    initCpu1RuntimeMemory();
    if (cpu1_data_init_sentinel != 0x5241_3831) {
        trapCpu1Fault(.hard_fault);
    }
    if (full_stack_enabled) {
        // Enable Armv8-M FPU (CP10/CP11) before any VFP/f64 init runs.
        const cpacr_mmio = board.hal_mmio.HardwareMmio.bus();
        cpacr_mmio.write32(
            board.startup.scb_cpacr_addr,
            cpacr_mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access,
        );
        cpacr_mmio.barrier();
        const mmio = board.hal_mmio.HardwareMmio.bus();
        const HardwareAmpGpio = struct {
            var token: u8 = 0;

            fn setDacMute(_: *anyopaque, muted: bool) bool {
                const bus = board.hal_mmio.HardwareMmio.bus();
                var pin = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.mute_relay_n);
                pin.writeHigh(!muted);
                return true;
            }

            fn setOutputRelay(_: *anyopaque, route: FullAudioCore.fw_os_audio.protocol.OutputRoute) bool {
                const bus = board.hal_mmio.HardwareMmio.bus();
                var pin = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.out_sel);
                pin.writeHigh(route == .bal_4_4mm);
                return true;
            }

            fn setAmpStage(_: *anyopaque, rail: FullAudioCore.fw_os_audio.protocol.AmpRailLevel) bool {
                const bus = board.hal_mmio.HardwareMmio.bus();
                var aux = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.aux_en);
                var desk = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.desk_en);
                var hv = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.hp_rail_sel);
                const is_desk = rail == .desktop_8v5 or rail == .desktop_12v;
                if (rail == .off) {
                    desk.writeHigh(false);
                    hv.writeHigh(false);
                    bus.barrier();
                    aux.writeHigh(false);
                } else {
                    aux.writeHigh(true);
                    bus.barrier();
                    hv.writeHigh(rail == .desktop_12v);
                    desk.writeHigh(is_desk);
                }
                bus.barrier();
                return true;
            }

            var reported_faults: u16 = FullAudioCore.fw_os_audio.protocol.FaultBits.none;

            fn readFaults(_: *anyopaque) u16 {
                const bus = board.hal_mmio.HardwareMmio.bus();
                const therm_n = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.therm_alert_n);
                const fault_n = board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.fault_n);
                var raw: u16 = FullAudioCore.fw_os_audio.protocol.FaultBits.none;
                if (!therm_n.readHigh()) raw |= FullAudioCore.fw_os_audio.protocol.FaultBits.thermal_trip;
                if (!fault_n.readHigh()) raw |= FullAudioCore.fw_os_audio.protocol.FaultBits.amp_ocp;
                // Edge-report newly asserted hardware faults (and re-assert if cleared while pin
                // stays physically low) so RouteController latches emergencyShutdown once without
                // flooding the fw_rpc event ring on every tick.
                const active = cpu1_core_storage.daemon.routing.active_faults;
                reported_faults &= raw & active;
                const newly_tripped = raw & ~reported_faults;
                reported_faults |= newly_tripped;
                return newly_tripped;
            }

            fn bind() FullAudioCore.fw_os_audio.AmpHardware {
                return .{
                    .ptr = @ptrCast(&token),
                    .setDacMute = setDacMute,
                    .setOutputRelay = setOutputRelay,
                    .setAmpStage = setAmpStage,
                    .readFaults = readFaults,
                };
            }
        };

        const shared_snap: *FullAudioCore.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu1_core_storage.initInPlace(HardwareAmpGpio.bind(), shared_snap);

        const hw_chan = board.ipc_transport.SharedRpcChannel.cpu1Hardware();
        if (hw_chan.tx.ctrl.capacity != board.ipc_transport.ring_capacity or
            hw_chan.rx.ctrl.capacity != board.ipc_transport.ring_capacity)
        {
            hw_chan.resetBoth();
        }
        cpu1_core_storage.attachRpc(hw_chan);

        var cpu1_hw_fault = false;
        cpu1_core_storage.initHardware(mmio, .{
            .require_cpu0_magic = false,
        }) catch {
            cpu1_hw_fault = true;
            _ = HardwareAmpGpio.setDacMute(&HardwareAmpGpio.token, true);
            _ = HardwareAmpGpio.setAmpStage(&HardwareAmpGpio.token, .off);
            const mb_rdy = board.ipc_layout.mailbox_header.base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready");
            mmio.write32(mb_rdy, (mmio.read32(mb_rdy) & 0x0000_FFFF) | (@as(u32, 0x0001) << 16));
        };
        cpu1_core_storage.ssie1.init(mmio);
        var es_dac = FullAudioCore.makeEs9039Controller(&mmio);
        es_dac.initSafeMuted() catch {};
        cpu1_core_storage.attachPcmRing(PcmStagingRing.hardware());

        // Fail-closed safety defaults until CPU0 publishes real live RIIC2 telemetry.
        cpu1_core_storage.daemon.updateSafety(.{
            .pd_desktop_capable = false,
            .battery_soc_pct = 0,
            .battery_discharge_ok = false,
            .temp_deci_c = board.power.thermal.critical_shutdown_board_dc,
            .thermal_tier = if (cpu1_hw_fault) .critical_shutdown else .hot_disable_desktop_amp,
        }, 0);

        const mb_base = board.ipc_layout.mailbox_header.base;
        const cpu1_hb_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_heartbeat_ms");
        const tel_ptr: *const volatile board.ipc_layout.TelemetryIpcBridge = @ptrFromInt(
            mb_base + board.ipc_layout.telemetry_bridge_offset,
        );
        const mirror_ptr: *volatile board.ipc_layout.AudioIpcMirror = @ptrFromInt(
            mb_base + board.ipc_layout.audio_mirror_offset,
        );
        const signal_mirror_addr: usize = mb_base + audio_signal_mirror_offset;
        const therm_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.therm_alert_n);
        var last_tel_seq: u32 = 0;

        while (true) {
            if (cpu1_hw_fault) {
                _ = HardwareAmpGpio.setDacMute(&HardwareAmpGpio.token, true);
                _ = HardwareAmpGpio.setAmpStage(&HardwareAmpGpio.token, .off);
            } else if (tel_ptr.magic == board.ipc_layout.mailbox_magic and tel_ptr.seq != last_tel_seq) {
                last_tel_seq = tel_ptr.seq;
                const therm_alert = (tel_ptr.therm_alert_active != 0) or !therm_pin.readHigh();
                const temp_dc: i16 = if (tel_ptr.amp_temp_dc != board.telemetry.unknown_temp_dc)
                    tel_ptr.amp_temp_dc
                else
                    board.power.thermal.critical_shutdown_board_dc;
                const soc: u8 = if (tel_ptr.soc_pct <= 100) tel_ptr.soc_pct else 0;
                const tier: FullAudioCore.fw_os_audio.protocol.ThermalTier = if (temp_dc >= board.power.thermal.critical_shutdown_board_dc)
                    .critical_shutdown
                else if (therm_alert or temp_dc >= board.power.thermal.foldback_board_temp_dc)
                    .hot_disable_desktop_amp
                else if (temp_dc >= board.power.thermal.warm_throttle_board_dc)
                    .warm_throttle
                else
                    .normal;
                cpu1_core_storage.daemon.updateSafety(.{
                    .pd_desktop_capable = tel_ptr.pd_desktop_capable != 0 and !therm_alert,
                    .battery_soc_pct = soc,
                    .battery_discharge_ok = soc > 5,
                    .temp_deci_c = temp_dc,
                    .thermal_tier = tier,
                }, cpu1_core_storage.now_ms);
            }
            cpu1_core_storage.tick(10, 480);
            cpu1_core_storage.pumpAudioIo(mmio, 32, 16);
            const st = cpu1_core_storage.daemon.buildStatus();
            const tel = cpu1_core_storage.daemon.buildTelemetry();
            mirror_ptr.magic = board.ipc_layout.mailbox_magic;
            mirror_ptr.snapshot_seq = shared_snap.seq.load(.acquire);
            mirror_ptr.playback_state = @backingInt(st.state);
            mirror_ptr.output_route = @backingInt(st.route);
            mirror_ptr.amp_mode = @backingInt(st.amp_mode);
            mirror_ptr.eq_preset = @backingInt(st.eq_preset);
            mirror_ptr.volume_half_db = st.volume_half_db;
            mirror_ptr.active_faults = tel.active_faults | (if (cpu1_hw_fault) FullAudioCore.fw_os_audio.protocol.FaultBits.dac_fault else 0);
            mirror_ptr.underrun_count = tel.underrun_count +| cpu1_core_storage.signal_analyzer.underrun_count;
            mirror_ptr.frames_rendered = @truncate(tel.frames_rendered +| cpu1_core_storage.signal_analyzer.tx_frames);
            mirror_ptr.rpc_peer_ready = if (cpu1_core_storage.daemon.server_attached and cpu1_core_storage.daemon.server.peer_caps != null) 1 else 0;
            mirror_ptr.watchdog_faulted = if (cpu1_core_storage.watchdog.isFaulted()) 1 else 0;
            cpu1_core_storage.publishSignalMirror(mmio, signal_mirror_addr);
            mmio.write32(cpu1_hb_addr, @truncate(cpu1_core_storage.now_ms));
        }
    }
    while (true) {}
}

fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}

const cpu1_initial_sp: usize = board.linker_contract.sram_cpu1_audio.base + board.linker_contract.sram_cpu1_audio.size;

const cpu1_vector_table = [16]*const anyopaque{
    @ptrFromInt(cpu1_initial_sp),
    @ptrCast(&bootCpu1),
    @ptrCast(&cpu1NmiHandler),
    @ptrCast(&cpu1HardFaultHandler),
    @ptrCast(&cpu1MemManageHandler),
    @ptrCast(&cpu1BusFaultHandler),
    @ptrCast(&cpu1UsageFaultHandler),
    @ptrCast(&cpu1SecureFaultHandler),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
};

comptime {
    if (builtin.os.tag == .freestanding) {
        @export(&bootCpu1, .{ .name = "_start" });
        @export(&cpu1_vector_table, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
    }
}

pub fn main() void {}

test "cpu1 daemon metadata and IPC/audio clock alignment" {
    try std.testing.expectEqualStrings("cortex-m33", daemon_core);
    try std.testing.expectEqual(@as(u32, 0x2218_0000), board.ipc_layout.region_base);
    try std.testing.expectEqual(@as(u32, 0x5241_3849), board.ipc_layout.mailbox_magic);
}

test "full cpu1 audio core wires AudioDaemon, RPC IPC round-trip, and safe muted amp startup" {
    if (!full_stack_enabled) return;

    const fw_os_audio = FullAudioCore.fw_os_audio;
    const MockHw = struct {
        muted: bool = true,
        rail: fw_os_audio.AmpRailLevel = .off,
        route: fw_os_audio.OutputRoute = .se_3_5mm,

        fn setDacMute(ptr: *anyopaque, m: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.muted = m;
            return true;
        }
        fn setAmpStage(ptr: *anyopaque, r: fw_os_audio.AmpRailLevel) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.rail = r;
            return true;
        }
        fn setOutputRelay(ptr: *anyopaque, o: fw_os_audio.OutputRoute) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.route = o;
            return true;
        }
        fn readFaults(_: *anyopaque) u16 {
            return fw_os_audio.FaultBits.none;
        }
        fn hw(self: *@This()) fw_os_audio.AmpHardware {
            return .{
                .ptr = self,
                .setDacMute = setDacMute,
                .setOutputRelay = setOutputRelay,
                .setAmpStage = setAmpStage,
                .readFaults = readFaults,
            };
        }
    };

    var mock = MockHw{};
    var core: FullAudioCore = undefined;
    core.initInPlace(mock.hw(), null);
    var test_track: FullAudioCore.fw_os_audio.QueueTrack = .{
        .track_id = 1,
        .duration_ms = 240_000,
        .sample_rate_hz = 96_000,
        .bit_depth = 24,
        .codec = .flac,
    };
    test_track.setTitle("Test Reference 24/96");
    test_track.setArtist("Audio Test");
    const test_tracks = [_]FullAudioCore.fw_os_audio.QueueTrack{test_track};
    core.daemon.loadQueue(&test_tracks, 0, .off, false, 1, false, false) catch {};
    core.daemon.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90 }, 0);
    try std.testing.expect(mock.muted);
    try std.testing.expectEqual(fw_os_audio.AmpRailLevel.off, mock.rail);
    try std.testing.expectError(
        error.SeHvLockout,
        core.daemon.routing.requestAmpMode(.desktop, 0),
    );
    try std.testing.expectEqual(@as(usize, 1), core.flight_recorder.count);

    // Exercise live fw_rpc AudioClient <-> AudioDaemon over SharedRpcChannel loopback.
    var pair: board.ipc_transport.LoopbackPair = .{};
    pair.init();
    core.attachRpc(pair.cpu1Channel());

    var client_chan = pair.cpu0Channel();
    var cli_rx: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    var cli_tx: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    const client_wire: FullAudioCore.fw_rpc.Transport = .{
        .ctx = @ptrCast(&client_chan),
        .vtable = &FullAudioCore.RpcTransportGlue.vtable,
    };
    var client = fw_os_audio.AudioClient.init(client_wire, &cli_rx, &cli_tx, &core.local_snapshot);
    try client.greet();
    core.tick(10, 480);
    _ = try client.poll();
    try std.testing.expect(client.isReady());

    _ = try client.setVolumeHalfDb(-24);
    _ = try client.setEq(true, .vocal, .{ 0, 0, 2, 4, 4, 2, 0, 0, 0, 0 });
    _ = try client.setOutputRoute(.bal_4_4mm);
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        core.tick(25, 480);
        _ = try client.poll();
    }
    _ = try client.play();
    step = 0;
    while (step < 12) : (step += 1) {
        core.tick(25, 480);
        _ = try client.poll();
    }
    var st: fw_os_audio.AudioStatus = undefined;
    try std.testing.expect(client.pollStatus(&st));
    try std.testing.expectEqual(fw_os_audio.PlaybackState.playing, st.state);
    try std.testing.expectEqual(@as(i16, -24), st.volume_half_db);
    try std.testing.expectEqual(fw_os_audio.EqPreset.vocal, st.eq_preset);
    try std.testing.expectEqual(fw_os_audio.OutputRoute.bal_4_4mm, st.route);
    try std.testing.expect(!core.watchdog.isFaulted());

    _ = try client.pause();
    core.tick(10, 480);
    _ = try client.poll();
    try std.testing.expect(client.pollStatus(&st));
    try std.testing.expectEqual(fw_os_audio.PlaybackState.paused, st.state);
}

test "cpu1 fault injection: initHardware errors log fault and thermal critical demotes desktop then recovers" {
    if (!full_stack_enabled) return;

    const fw_os_audio = FullAudioCore.fw_os_audio;
    const StubBus = struct {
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
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var stub: StubBus = .{};
    var core: FullAudioCore = undefined;
    core.initInPlace(fw_os_audio.AmpHardware.noop(), null);

    // Missing CPU0 mailbox magic fails closed, clears handles, and logs fault.
    try std.testing.expectError(
        error.Cpu1MailboxMagicMissing,
        core.initHardware(stub.bus(), .{ .require_cpu0_magic = true }),
    );
    try std.testing.expectEqual(@as(?board.board_init.Cpu1BoardHandles, null), core.board_handles);
    try std.testing.expectEqual(@as(usize, 2), core.flight_recorder.count);

    // Misaligned CPU1 VTOR fails cleanly with StartupFailed (leaves board_handles null).
    var bad_cfg: board.board_init.Cpu1InitConfig = .{ .require_cpu0_magic = false };
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, core.initHardware(stub.bus(), bad_cfg));
    try std.testing.expectEqual(@as(?board.board_init.Cpu1BoardHandles, null), core.board_handles);

    // Clean initHardware with require_cpu0_magic=false succeeds and logs cpu1_hw_ok.
    const count_before_ok = core.flight_recorder.count;
    try core.initHardware(stub.bus(), .{ .require_cpu0_magic = false });
    try std.testing.expect(core.board_handles != null);
    try std.testing.expect(core.board_handles.?.audio_muted);
    try std.testing.expectEqual(count_before_ok + 1, core.flight_recorder.count);

    // Thermal hot demotes 4.4mm BAL desktop -> portable safely, and recovery re-enables desktop.
    var now_ms: u64 = 10;
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 300, .thermal_tier = .normal }, now_ms);
    try core.daemon.routing.requestRoute(.bal_4_4mm, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try core.daemon.routing.requestAmpMode(.desktop, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.daemon.routing.active_mode);

    now_ms += 100;
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 650, .thermal_tier = .hot_disable_desktop_amp }, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.portable, core.daemon.routing.active_mode);

    now_ms += 1_000;
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 320, .thermal_tier = .normal }, now_ms);
    try core.daemon.routing.requestAmpMode(.desktop, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.daemon.routing.active_mode);
}

test "cpu1 SSIE1 TX/RX FIFO, MSTPCRC ungate, live SNR/DC-fault/mic VU, and ABI parity with dap/drivers" {
    if (!full_stack_enabled) return;

    const dap_drivers = @import("apps/dap/drivers.zig");
    try std.testing.expectEqual(@sizeOf(dap_drivers.AudioSignalIpcMirror), @sizeOf(AudioSignalIpcMirror));
    try std.testing.expectEqual(@sizeOf(dap_drivers.PcmStagingCtrl), @sizeOf(PcmStagingCtrl));
    try std.testing.expectEqual(dap_drivers.audio_signal_mirror_magic, audio_signal_mirror_magic);
    try std.testing.expectEqual(dap_drivers.audio_signal_mirror_offset, audio_signal_mirror_offset);
    try std.testing.expectEqual(dap_drivers.pcm_staging_magic, pcm_staging_magic);
    try std.testing.expectEqual(dap_drivers.pcm_staging_ctrl_addr, pcm_staging_ctrl_addr);
    try std.testing.expectEqual(dap_drivers.pcm_staging_ring_base, board.ipc_layout.audio_pcm_staging_ring.base);

    const FakeSsieBus = struct {
        mstpcrc: u32 = Ssie1Hw.mstp_ssie1_bit,
        ssicr: u32 = 0,
        ssifcr: u32 = 0,
        ssifsr: u32 = Ssie1Hw.ssifsr_tde,
        tx_log: [256]u32 = @splat(0),
        tx_count: usize = 0,
        rx_sample: i32 = 0,
        rx_reads: u32 = 0,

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
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Ssie1Hw.mstpcrc_addr) return self.mstpcrc;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssicr) return self.ssicr;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifcr) return self.ssifcr;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) return self.ssifsr;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifrdr) {
                self.rx_reads += 1;
                if ((self.ssicr & Ssie1Hw.ssicr_ren) == 0) return 0;
                return @bitCast(self.rx_sample);
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Ssie1Hw.mstpcrc_addr) {
                self.mstpcrc = val;
            } else if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssicr) {
                self.ssicr = val;
            } else if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifcr) {
                self.ssifcr = val;
            } else if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssiftdr) {
                if (self.tx_count < self.tx_log.len) {
                    self.tx_log[self.tx_count] = val;
                }
                self.tx_count += 1;
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var fake = FakeSsieBus{};
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    core.ssie1.init(fake.bus());
    // MSTPCRC bit 7 cleared safely.
    try std.testing.expectEqual(@as(u32, 0), fake.mstpcrc & Ssie1Hw.mstp_ssie1_bit);
    try std.testing.expectEqual(Ssie1Hw.ssifcr_aucke, fake.ssifcr);

    var ctrl: PcmStagingCtrl = .{};
    var ring_words: [256]u32 = @splat(0);
    core.attachPcmRing(PcmStagingRing.fromSlice(&ctrl, &ring_words));

    // Idle state leaves all measured signal and mic fields honestly unmeasured (null).
    core.pumpAudioIo(fake.bus(), 32, 8);
    const idle_m = core.buildSignalMirror();
    try std.testing.expectEqual(unmeasured_i16, idle_m.rms_dbfs_dc);
    try std.testing.expectEqual(unmeasured_i16, idle_m.peak_dbfs_dc);
    try std.testing.expectEqual(unmeasured_i16, idle_m.noise_floor_dbfs_dc);
    try std.testing.expectEqual(unmeasured_u16, idle_m.snr_db_dc);
    try std.testing.expectEqual(unmeasured_i16, idle_m.mic_peak_dbfs_dc);
    try std.testing.expectEqual(@as(u16, 0), idle_m.flags & AudioSignalFlags.clock_locked_valid);

    // Non-blocking guard: full TX FIFO (TDC == 32) refuses write without stalling.
    fake.ssifsr = @as(u32, 32) << Ssie1Hw.ssifsr_tdc_shift;
    try std.testing.expect(!core.ssie1.tryWriteStereoFrame(fake.bus(), 100, -100));
    try std.testing.expectEqual(@as(usize, 0), fake.tx_count);
    fake.ssifsr = Ssie1Hw.ssifsr_tde;

    // Stage 64 frames of 0 dBFS stereo sine wave -> pump through SSIE1 TX FIFO.
    ctrl.magic = pcm_staging_magic;
    ctrl.bit_depth = 32;
    ctrl.generation = 1;
    ctrl.stream_active = 1;
    const amp: f64 = 2_147_483_000.0;
    for (0..64) |i| {
        const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 16.0;
        const s: i32 = @intFromFloat(@round(@sin(theta) * amp));
        ring_words[(ctrl.head_words) & 255] = @bitCast(s);
        ring_words[(ctrl.head_words +% 1) & 255] = @bitCast(s);
        ctrl.head_words +%= 2;
    }
    core.pumpAudioIo(fake.bus(), 64, 0);
    try std.testing.expectEqual(@as(usize, 128), fake.tx_count);
    try std.testing.expect((fake.ssicr & Ssie1Hw.ssicr_ten) != 0);

    const live_m = core.buildSignalMirror();
    try std.testing.expectEqual(@as(u32, 64), live_m.tx_frames);
    try std.testing.expect((live_m.flags & AudioSignalFlags.clock_locked) != 0);
    try std.testing.expect(live_m.peak_dbfs_dc >= -2 and live_m.peak_dbfs_dc <= 0);
    try std.testing.expect(live_m.rms_dbfs_dc >= -33 and live_m.rms_dbfs_dc <= -27);
    try std.testing.expect(live_m.snr_db_dc >= 1200 and live_m.snr_db_dc != unmeasured_u16);
    try std.testing.expectEqual(@as(u32, 0), live_m.dc_fault_count);

    // Empty ring while playing increments underrun_count honestly.
    core.daemon.state = .playing;
    core.pumpAudioIo(fake.bus(), 16, 0);
    try std.testing.expectEqual(@as(u32, 1), core.signal_analyzer.underrun_count);

    // Sustained +50% DC offset triggers real DC fault count.
    for (0..64) |_| {
        const dc_w: u32 = @bitCast(@as(i32, 1_100_000_000));
        ring_words[(ctrl.head_words) & 255] = dc_w;
        ring_words[(ctrl.head_words +% 1) & 255] = dc_w;
        ctrl.head_words +%= 2;
    }
    core.pumpAudioIo(fake.bus(), 64, 0);
    try std.testing.expect(core.signal_analyzer.dc_fault_count >= 1);

    // Mic RX capture reads live samples from SSIFRDR (~-6.0 dBFS) and mirrors mic_peak_dbfs_dc.
    ctrl.stream_active = 0;
    ctrl.mic_capture_en = 1;
    fake.rx_sample = 1_073_741_824; // 0.5 FS = -6.0 dBFS (-60 dc)
    core.pumpAudioIo(fake.bus(), 0, 8);
    try std.testing.expect((fake.ssicr & Ssie1Hw.ssicr_ren) != 0);
    const rx_m = core.buildSignalMirror();
    try std.testing.expect((rx_m.flags & AudioSignalFlags.mic_rx_active) != 0);
    try std.testing.expect(rx_m.mic_peak_dbfs_dc >= -62 and rx_m.mic_peak_dbfs_dc <= -58);
}

test "makeEs9039Controller wires real i2c_read and bounded non-blocking mock delayMs" {
    if (!full_stack_enabled) return;

    const MockEsBus = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        barriers: u32 = 0,
        rx_stage: u8 = 0,
        chip_id: u8 = board.audio_dsp_pro.es9039_reg.expected_chip_id,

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
        fn setPinHigh(self: *@This(), sig: board.gpio.Signal, high: bool) void {
            const bit: u32 = @as(u32, 1) << sig.port.pin;
            if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6);
            if (off == board.hal_mmio.riic.off_iccr2) return 0;
            if (off == board.hal_mmio.riic.off_icdrr) {
                const st = self.rx_stage;
                self.rx_stage +|= 1;
                return if (st == 0) 0 else self.chip_id;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
                self.rx_stage = 0;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) self.port_in[bank] else self.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    self.port_out[bank] |= (val & 0xFFFF);
                    self.port_out[bank] &= ~(val >> 16);
                }
            }
        }
        fn bar(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.barriers +|= 1;
        }
    };

    var mock = MockEsBus{};
    const mmio = mock.bus();
    var dac = FullAudioCore.makeEs9039Controller(&mmio);
    try std.testing.expect(dac.i2c_read != null);
    try std.testing.expectError(board.audio_dsp_pro.DacError.IsolatorRailsOff, dac.verifyChipId());

    mock.setPinHigh(board.gpio.audio.dig_en, true);
    mock.setPinHigh(board.gpio.audio.aux_en, true);
    try std.testing.expectEqual(board.audio_dsp_pro.es9039_reg.expected_chip_id, try dac.verifyChipId());

    mock.chip_id = 0xAA;
    try std.testing.expectError(board.audio_dsp_pro.DacError.UnexpectedChipId, dac.verifyChipId());

    mock.barriers = 0;
    dac.guard.delayMs(dac.guard.ctx, 0);
    try std.testing.expectEqual(@as(u32, 0), mock.barriers);
    dac.guard.delayMs(dac.guard.ctx, 15);
    try std.testing.expectEqual(@as(u32, 1), mock.barriers);

    try dac.switchOutputRouteGuarded(.bal_4_4mm, false);
    try std.testing.expect(mock.barriers >= 2);
}
