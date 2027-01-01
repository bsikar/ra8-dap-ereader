// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (cpu1) always-running audio daemon entrypoint.
//! Coordinates `board.board_init.initCpu1Board()`, `fw_os_audio.AudioDaemon`,
//! `fw_os_audio.DcAndUnderrunWatchdog`, zero-heap `fw_drv_audio` DSP/safety,
//! `fw_os_diagnostics.FlightRecorder`, shared-SRAM `fw_rpc` IPC polling,
//! and lock-free `SharedSnapshot` publishing at `0x2218_0100` for `cpu0`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board");
pub const daemon_core = "cortex-m33";
pub const full_stack_enabled = build_options.has_fw_libs;
pub const audio_signal_mirror_magic = board.ipc_layout.audio_signal_mirror_magic;
pub const audio_signal_mirror_offset = board.ipc_layout.audio_signal_mirror_offset;
pub const unmeasured_i16 = board.ipc_layout.unmeasured_i16;
pub const unmeasured_u16 = board.ipc_layout.unmeasured_u16;
pub const AudioSignalFlags = board.ipc_layout.AudioSignalFlags;
pub const AudioSignalIpcMirror = board.ipc_layout.AudioSignalIpcMirror;
pub const pcm_staging_magic = board.ipc_layout.pcm_staging_magic;
pub const pcm_staging_ring_words = board.ipc_layout.pcm_staging_ring_words;
pub const pcm_staging_ctrl_addr = board.ipc_layout.pcm_staging_ctrl_addr;
pub const PcmStagingCtrl = board.ipc_layout.PcmStagingCtrl;
pub const cpu1_audio_io = @import("cpu1_audio_io.zig");
pub const PcmStagingRing = cpu1_audio_io.PcmStagingRing;
const pcmMemoryBarrier = cpu1_audio_io.pcmMemoryBarrier;
pub const tryReadTelemetrySnapshot = board.telemetry.tryReadTelemetrySnapshot;
pub const Cpu1Clock = cpu1_audio_io.Cpu1Clock;
pub const Ssie1Hw = cpu1_audio_io.Ssie1Hw;
pub const PcmSignalAnalyzer = cpu1_audio_io.PcmSignalAnalyzer;
pub const MicVuAnalyzer = cpu1_audio_io.MicVuAnalyzer;
pub const Riic0BusLock = cpu1_audio_io.Riic0BusLock;
pub const riic0_lock_magic = cpu1_audio_io.riic0_lock_magic;
pub const riic0_lock_addr = cpu1_audio_io.riic0_lock_addr;
pub const riic0LockPtr = cpu1_audio_io.riic0LockPtr;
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
            ch.send(bytes) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
        }
        fn receive(ctx: *anyopaque, into: []u8) fw_rpc.Transport.Error!usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.receive(into) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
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
    const PipelineGlue = struct {
        fn applyDsp(ctx: *anyopaque, _: *const fw_os_audio.DspConfig) void {
            const self: *FullAudioCore = @ptrCast(@alignCast(ctx));
            self.syncDspProFromDaemon();
        }
    };
    local_snapshot: fw_os_audio.SharedSnapshot = .{},
    daemon: fw_os_audio.AudioDaemon = undefined,
    watchdog: fw_os_audio.DcAndUnderrunWatchdog = undefined,
    eq: fw_drv_audio.biquad_eq.ParametricEq = .{},
    dsp_pro: board.audio_dsp_pro.DspProChain = undefined,
    last_synced_dsp: fw_os_audio.DspConfig = .{},
    last_synced_sr: u32 = 0,
    last_ring_sr: u32 = 0,
    last_ring_bits: u8 = 0,
    last_ring_active: bool = false,
    dsp_sync_valid: bool = false,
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
    last_tel_seq: u32 = 0,
    last_tel: ?board.ipc_layout.TelemetryIpcBridge = null,
    last_hw_therm_alert: bool = false,
    es_dac_initialized: bool = false,
    es_dac_deferred: bool = false,
    es_dac_retry_at_ms: u64 = 0,
    es_dac_init_attempts: u32 = 0,
    es_dac_last_vol_half_db: i16 = -90,
    es_dac_last_balance_half_db: i8 = 0,
    es_dac_target_balance_half_db: i8 = 0,
    es_dac_last_muted: bool = true,
    fault_recovery: board.audio_fault_recovery.AudioFaultRecovery = .{},
    es_dac_last_err: ?board.audio_dsp_pro.DacError = null,
    es_dac_mclk_family: ?board.clocks.audio_mclk.Family = null,
    es_dac_target_filter: board.audio_dsp_pro.DacFilterPreset = .linear_phase_fast_apodizing,
    es_dac_target_thd: board.audio_dsp_pro.ThdCompConfig = .{},
    es_dac_target_mode: board.audio_dsp_pro.DacInputMode = .i2s_pcm,
    es_dac_target_rate: board.audio_dsp_pro.DacSampleRate = .pcm_48k,
    es_dac_target_depth: board.audio_dsp_pro.DacBitDepth = .bits_32,
    seek_fade: board.audio_dsp_pro.SeekFadeEnvelope = .{},
    last_seek_fade_seq: u8 = 0,
    last_ring_fmt: u8 = 0,
    dsp_ext_ipc: ?*volatile board.audio_dsp_pro.AudioDspExtIpc = null,
    last_ext_seq: u32 = 0,
    mic_muted: bool = false,
    hw_fault_latched: bool = false,
    thermal_fsm: cpu1_audio_io.ThermalHysteresisState = .{},
    last_sag: cpu1_audio_io.BatterySagEval = .{},
    mic_rx_ring: ?cpu1_audio_io.MicRxRing = null,
    xu316_stream_active: bool = false,
    xu316_host_muted: bool = false,
    xu316_input_mode: board.audio_dsp_pro.DacInputMode = .i2s_pcm,
    xu316_rate: board.audio_dsp_pro.DacSampleRate = .pcm_48k,
    xu316_depth: board.audio_dsp_pro.DacBitDepth = .bits_32,
    active_input_mux: board.xu316_driver.AudioInputMux = .mute_gnd,
    analog_route_pref: board.audio_dsp_pro.OutputRouteKind = .se_3_5mm,
    desktop_hi_z_12v: bool = true,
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
        self.last_synced_dsp = .{};
        self.last_synced_sr = 0;
        self.dsp_sync_valid = false;
        self.rate_ramp = .{};
        self.flight_recorder.cfg = .{};
        self.flight_recorder.next_seq = 1;
        self.signal_analyzer = .{};
        self.es_dac_last_vol_half_db = -90;
        self.es_dac_last_balance_half_db = 0;
        self.es_dac_target_balance_half_db = 0;
        self.es_dac_last_muted = true;
        self.fault_recovery = .{};
        self.es_dac_mclk_family = null;
        self.es_dac_target_filter = .linear_phase_fast_apodizing;
        self.es_dac_target_rate = .pcm_48k;
        self.es_dac_target_depth = .bits_32;
        self.xu316_rate = .pcm_48k;
        self.xu316_depth = .bits_32;
        self.active_input_mux = .mute_gnd;
        self.desktop_hi_z_12v = true;
        self.last_sag = .{};
        const snap_ptr = shared_snapshot_override orelse &self.local_snapshot;
        snap_ptr.* = .{};
        // Initialize AudioDaemon strictly in-place to avoid placing its ~10 KiB
        // PlaybackQueue/BookmarkStore/RpcServer on CPU1's 8 KiB stack (MSPLIM).
        var pipeline = fw_os_audio.AudioPipeline.noop();
        pipeline.ptr = @ptrCast(self);
        pipeline.applyDsp = PipelineGlue.applyDsp;
        self.daemon.pipeline = pipeline;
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
    pub fn attachDspExtIpc(self: *FullAudioCore, ext: *volatile board.audio_dsp_pro.AudioDspExtIpc) void {
        self.dsp_ext_ipc = ext;
        self.last_ext_seq = 0;
    }
    pub fn setThdComp(self: *FullAudioCore, cfg: board.audio_dsp_pro.ThdCompConfig) void {
        self.es_dac_target_thd = cfg;
    }
    pub fn setMicMuted(self: *FullAudioCore, muted: bool) void {
        self.mic_muted = muted;
    }
    /// Mirror live `daemon.dsp` 10-band EQ, headroom preamp, BS2B crossfeed,
    /// ReplayGain/EBU R128, DAC filter/THD, and mic mute into `self.dsp_pro`.
    pub fn syncDspProFromDaemon(self: *FullAudioCore) void {
        const cfg = self.daemon.dsp;
        const sr = self.dsp_pro.eq.sample_rate_hz;
        const ext_opt: ?board.audio_dsp_pro.AudioDspExtIpc = if (self.dsp_ext_ipc) |ptr|
            board.audio_dsp_pro.readAudioDspExt(ptr)
        else
            null;
        const ext_changed = if (ext_opt) |e| e.seq != self.last_ext_seq else false;
        if (self.dsp_sync_valid and !ext_changed and sr == self.last_synced_sr and std.meta.eql(cfg, self.last_synced_dsp)) {
            return;
        }
        if (ext_opt) |e| {
            self.es_dac_target_filter = e.dacFilter();
            self.es_dac_target_thd = e.thdComp();
            self.mic_muted = e.mic_muted != 0;
            self.es_dac_target_balance_half_db = std.math.clamp(e.balance_half_db, -20, 20);
            self.last_ext_seq = e.seq;
        }
        const target_rg: board.audio_dsp_pro.ReplayGainMode = switch (cfg.loudness_mode) {
            .off => .off,
            .track => .track,
            .album => .album,
            .ebu_r128 => .ebu_r128,
        };
        board.audio_dsp_pro.audio_ipc_ext.syncEqAndReplayGain(
            &self.dsp_pro,
            cfg.eq_enabled,
            cfg.eq_bands_half_db,
            target_rg,
            cfg.loudness_preamp_tenth_db,
            ext_opt,
            !self.dsp_sync_valid or sr != self.last_synced_sr,
        );
        const target_xf: board.audio_dsp_pro.Bs2bPreset = if (!cfg.crossfeed_enabled) .off else switch (cfg.crossfeed_preset) {
            .off => .off,
            .subtle => .jan_meier,
            .meier => .chu_moy,
            .bauer, .strong => .default,
        };
        if (!self.dsp_sync_valid or target_xf != self.dsp_pro.crossfeed.preset or sr != self.dsp_pro.crossfeed.sample_rate_hz) {
            self.dsp_pro.crossfeed.configure(target_xf, sr) catch {};
        }
        self.last_synced_dsp = cfg;
        self.last_synced_sr = sr;
        self.dsp_sync_valid = true;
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
    pub fn attachMicRxRing(self: *FullAudioCore, ring: cpu1_audio_io.MicRxRing) void {
        self.mic_rx_ring = ring;
    }
    pub fn latchHardwareFault(self: *FullAudioCore) void {
        self.hw_fault_latched = true;
    }
    pub fn clearHardwareFault(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus) bool {
        if (builtin.os.tag == .freestanding and cpu1_audio_io.hasAudioHardwareFault(mmio)) return false;
        if (self.daemon.routing.hasCriticalFault() or self.watchdog.isFaulted() or self.last_hw_therm_alert) return false;
        self.hw_fault_latched = false;
        return true;
    }
    pub fn isFaultLocked(self: *const FullAudioCore, mmio: board.hal_mmio.MmioBus) bool {
        return self.hw_fault_latched or
            self.daemon.routing.hasCriticalFault() or
            self.watchdog.isFaulted() or
            self.last_hw_therm_alert or
            (builtin.os.tag == .freestanding and cpu1_audio_io.hasAudioHardwareFault(mmio));
    }
    /// Sample `TelemetryIpcBridge` via seqlock, enforce Schmitt thermal hysteresis
    /// across all sensors, and gate 2S pack_mv sag + 3.0 A J201 discharge limit.
    pub fn stepSafetyTelemetry(
        self: *FullAudioCore,
        tel_ptr: *const volatile board.ipc_layout.TelemetryIpcBridge,
        hw_therm_alert: bool,
    ) bool {
        var tel_updated = false;
        if (tryReadTelemetrySnapshot(tel_ptr)) |snap| {
            if (snap.seq != self.last_tel_seq) {
                self.last_tel_seq = snap.seq;
                self.last_tel = snap;
                tel_updated = true;
            }
        }
        if (!tel_updated and hw_therm_alert == self.last_hw_therm_alert) return false;
        self.last_hw_therm_alert = hw_therm_alert;
        const th = board.power.thermal;
        if (self.last_tel) |t| {
            const alert = (t.therm_alert_active != 0) or hw_therm_alert;
            const temp_dc = cpu1_audio_io.peakBoardTempDc(t.amp_temp_dc, t.battery_temp_dc, t.epd_pmic_temp_dc);
            const tier_local = self.thermal_fsm.update(temp_dc, alert);
            const soc: u8 = if (t.soc_pct <= 100) t.soc_pct else 0;
            const sag = cpu1_audio_io.evaluateBatterySag(soc, t.pack_mv, t.current_ma);
            self.last_sag = sag;
            self.daemon.updateSafety(.{
                .pd_desktop_capable = (t.pd_desktop_capable != 0) and !alert and (t.pd_watts > 0 or sag.allow_desktop_on_battery),
                .battery_soc_pct = soc,
                .battery_discharge_ok = sag.discharge_ok,
                .temp_deci_c = temp_dc,
                .thermal_tier = @fromBackingInt(@backingInt(tier_local)),
            }, self.now_ms);
        } else {
            _ = self.thermal_fsm.update(th.foldback_board_temp_dc, hw_therm_alert);
            self.daemon.updateSafety(.{
                .pd_desktop_capable = false,
                .battery_soc_pct = 0,
                .battery_discharge_ok = false,
                .temp_deci_c = th.critical_shutdown_board_dc,
                .thermal_tier = .hot_disable_desktop_amp,
            }, self.now_ms);
        }
        return true;
    }
    /// True when CPU1 has no immediate RPC or pumpable SSIE1 work and should WFI.
    pub fn shouldWaitForInterrupt(self: *const FullAudioCore, mmio: board.hal_mmio.MmioBus) bool {
        if (self.daemon.server_attached and self.rpc_channel.poll() > 0) return false;
        const ring = self.pcm_ring orelse return true;
        const ctrl = ring.ctrl;
        if (ctrl.magic != pcm_staging_magic) return true;
        if (ctrl.mic_capture_en != 0) return false;
        const want_tx = (ctrl.stream_active != 0) or (ring.availableWords() >= 2);
        if (!want_tx) return true;
        if (ring.availableWords() < 2) return true;
        return ctrl.sample_rate_hz <= 48_000 and Ssie1Hw.txFifoRoomWords(mmio) < 2;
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
        // RA8FW-2151: Never run SSIE1 TX or re-enable AUDIO_DIG_EN/AUDIO_AUX_EN while faulted!
        if (self.isFaultLocked(mmio)) {
            if (self.ssie1.tx_enabled or self.ssie1.rx_enabled) self.ssie1.setDirections(mmio, false, false);
            if (builtin.os.tag == .freestanding) {
                _ = cpu1_audio_io.applyAmpRailStage(mmio, .off, cpu1_audio_io.default_aux_pg_poll_limit);
            }
            ctrl.tail_words = ctrl.head_words;
            pcmMemoryBarrier();
            self.signal_analyzer.setIdle();
            return;
        }
        const gen = ctrl.generation;
        if (gen != ctrl.consumed_generation) {
            pcmMemoryBarrier();
            const fmt_changed = !self.last_ring_active or ctrl.stream_active == 0 or
                ctrl.sample_rate_hz != self.last_ring_sr or ctrl.bit_depth != self.last_ring_bits or
                ctrl.audio_format != self.last_ring_fmt;
            if (fmt_changed) {
                const rf = cpu1_audio_io.resolveRingDacFormat(ctrl.audio_format, ctrl.dsd_rate_code, ctrl.sample_rate_hz, ctrl.bit_depth);
                self.es_dac_target_mode = rf.mode;
                self.dsp_pro.bypass_all = rf.is_dsd;
                self.signal_analyzer.resetWindow(ctrl.bit_depth);
                self.dsp_pro.resetState();
                if (ctrl.sample_rate_hz >= 8_000 and ctrl.sample_rate_hz <= 768_000) {
                    self.dsp_pro.setSampleRate(ctrl.sample_rate_hz) catch {
                        self.dsp_pro.eq.sample_rate_hz = ctrl.sample_rate_hz;
                    };
                    self.es_dac_target_rate = rf.rate;
                    self.es_dac_target_depth = rf.depth;
                    self.ssie1.configureFormat(mmio, ctrl.sample_rate_hz, ctrl.bit_depth);
                    self.dsp_sync_valid = false;
                }
            }
            if (ctrl.stream_active == 0) {
                ctrl.tail_words = ctrl.head_words;
                pcmMemoryBarrier();
            }
            self.last_ring_sr = ctrl.sample_rate_hz;
            self.last_ring_bits = ctrl.bit_depth;
            self.last_ring_fmt = ctrl.audio_format;
            self.last_ring_active = (ctrl.stream_active != 0);
            ctrl.consumed_generation = gen;
            pcmMemoryBarrier();
        } else if (ctrl.stream_active == 0) {
            self.last_ring_active = false;
        }
        self.syncDspProFromDaemon();
        if (ctrl.seek_fade_seq != self.last_seek_fade_seq) {
            self.last_seek_fade_seq = ctrl.seek_fade_seq;
            if (!self.dsp_pro.bypass_all) self.seek_fade.trigger(ctrl.sample_rate_hz);
        }
        const atten = @min(ctrl.fade_atten_q30, @as(u32, @intCast(board.audio_dsp_pro.q30_one_i32)));
        self.dsp_pro.fade_gain_q30 = board.audio_dsp_pro.q30_one_i32 - @as(i32, @intCast(atten));
        const want_tx = (ctrl.stream_active != 0) or (ring.availableWords() >= 2);
        if (want_tx) {
            if (builtin.os.tag == .freestanding) {
                var dig = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.dig_en);
                var aux = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_en);
                if (!dig.readHigh() or !aux.readHigh()) {
                    var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
                    mute_n.writeHigh(false);
                    mmio.barrier();
                    if (!dig.readHigh()) dig.writeHigh(true);
                    if (!aux.readHigh()) aux.writeHigh(true);
                    mmio.barrier();
                    if (!cpu1_audio_io.pollAudioAuxPowerGood(mmio, cpu1_audio_io.default_aux_pg_poll_limit)) {
                        self.fault_recovery.recordAuxPgFault(mmio);
                        self.latchHardwareFault();
                        return;
                    }
                }
            }
            var sent: u32 = 0;
            while (sent < max_tx_frames) {
                if (Ssie1Hw.txFifoRoomWords(mmio) < 2) break;
                const raw_fr = ring.peekStereoFrame() orelse break;
                var fr = self.dsp_pro.processPair(raw_fr[0], raw_fr[1]);
                if (!self.dsp_pro.bypass_all and self.seek_fade.isActive()) {
                    const sf = self.seek_fade.nextGainQ30();
                    if (sf.crossed_zero) self.dsp_pro.resetState();
                    fr = board.audio_dsp_pro.DspProChain.applyQ30Gain(sf.gain_q30, fr, &self.dsp_pro.saturation_count);
                }
                if (!self.ssie1.tryWriteStereoFrame(mmio, fr[0], fr[1])) break;
                ring.consumeStereoFrame();
                sent += 1;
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
            if (self.ssie1.tx_enabled) self.ssie1.setDirections(mmio, false, self.ssie1.rx_enabled);
            self.signal_analyzer.setIdle();
        }
        if (ctrl.mic_capture_en != 0) {
            self.ssie1.setDirections(mmio, self.ssie1.tx_enabled, true);
            var rx_n: u32 = 0;
            var max_peak: f64 = 0.0;
            while (rx_n < max_rx_frames) {
                const raw_fr = self.ssie1.tryReadStereoFrame(mmio) orelse break;
                const fr: [2]i32 = if (self.mic_muted) .{ 0, 0 } else raw_fr;
                if (self.mic_rx_ring) |mring| _ = mring.writeStereoFrame(fr[0], fr[1]);
                const nl = @abs(@as(f64, @floatFromInt(fr[0])) / 2_147_483_648.0);
                const nr = @abs(@as(f64, @floatFromInt(fr[1])) / 2_147_483_648.0);
                max_peak = @max(max_peak, @max(nl, nr));
                rx_n += 1;
            }
            if (self.mic_muted) {
                self.mic_analyzer.setIdle();
                if (rx_n > 0) ctrl.ssie_rx_words = self.ssie1.rx_words;
            } else if (rx_n > 0) {
                self.mic_analyzer.recordPeakLinear(max_peak, rx_n);
                ctrl.ssie_rx_words = self.ssie1.rx_words;
            }
        } else {
            if (self.ssie1.rx_enabled) self.ssie1.setDirections(mmio, self.ssie1.tx_enabled, false);
            self.mic_analyzer.setIdle();
        }
    }
    fn nextEvenSignalSeq(self: *FullAudioCore) u32 {
        var next = (self.signal_mirror_seq +% 2) & ~@as(u32, 1);
        if (next == 0) next = 2;
        self.signal_mirror_seq = next;
        return next;
    }
    pub fn buildSignalMirror(self: *FullAudioCore) AudioSignalIpcMirror {
        const even_seq = self.nextEvenSignalSeq();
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
            .seq = even_seq,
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
    fn volumeStepFromHalfDb(volume_half_db: i16) u8 {
        const max_step: i16 = board.audio_dsp_pro.HearingProtectionCap.max_step;
        const clamped_atten: i16 = std.math.clamp(-volume_half_db, 0, max_step);
        return @intCast(max_step - clamped_atten);
    }
    /// Sets the target ES9039Q2M digital reconstruction filter applied via `setFilterGuarded`.
    pub fn setDacFilter(self: *FullAudioCore, preset: board.audio_dsp_pro.DacFilterPreset) void {
        self.es_dac_target_filter = preset;
    }
    fn desiredSampleRateAndDepth(self: *const FullAudioCore) struct {
        rate: board.audio_dsp_pro.DacSampleRate,
        depth: board.audio_dsp_pro.DacBitDepth,
    } {
        if (self.pcm_ring) |ring| {
            const ctrl = ring.ctrl;
            if (ctrl.magic == pcm_staging_magic and ctrl.sample_rate_hz >= 8_000 and ctrl.sample_rate_hz <= 768_000) {
                return .{
                    .rate = cpu1_audio_io.dacSampleRateFromHz(ctrl.sample_rate_hz),
                    .depth = cpu1_audio_io.dacBitDepthFromBits(ctrl.bit_depth),
                };
            }
        }
        return .{ .rate = self.es_dac_target_rate, .depth = self.es_dac_target_depth };
    }
    /// Guarded ES9039Q2M lifecycle: defers cleanly while `AUDIO_DIG_EN`/`AUDIO_AUX_EN`
    /// are off, retries with bounded backoff on RIIC0 contention, re-initializes if
    /// rails power-cycle, and applies guarded MCLK (`selectAudioMclk`), format
    /// (`setFormatGuarded`), filter (`setFilterGuarded`), route (`switchOutputRouteGuarded`),
    /// volume, and mute transitions.
    pub fn serviceEs9039Dac(
        self: *FullAudioCore,
        dac: *board.audio_dsp_pro.Es9039Controller,
    ) bool {
        const mmio_opt: ?board.hal_mmio.MmioBus = if (self.board_handles) |h| h.mmio else null;
        return self.serviceEs9039DacWithBus(dac, mmio_opt);
    }
    pub fn serviceEs9039DacWithBus(
        self: *FullAudioCore,
        dac: *board.audio_dsp_pro.Es9039Controller,
        mmio_opt: ?board.hal_mmio.MmioBus,
    ) bool {
        if (!dac.guard.isolatorRailsReady(dac.guard.ctx)) {
            self.es_dac_initialized = false;
            self.es_dac_deferred = true;
            self.es_dac_mclk_family = null;
            self.es_dac_last_err = error.IsolatorRailsOff;
            return false;
        }
        const active_r = self.daemon.routing.active_route;
        if (active_r == .bal_4_4mm) self.analog_route_pref = .bal_4_4mm else if (active_r == .se_3_5mm) self.analog_route_pref = .se_3_5mm;
        const route: board.audio_dsp_pro.OutputRouteKind = switch (active_r) {
            .bal_4_4mm => .bal_4_4mm,
            .se_3_5mm => .se_3_5mm,
            .usb_dac, .bluetooth => self.analog_route_pref,
        };
        const target_mux: board.xu316_driver.AudioInputMux = switch (active_r) {
            .usb_dac => .xu316_usb_dac,
            .bluetooth => .bt_rx_sink,
            .se_3_5mm, .bal_4_4mm => .ra8p1_ssie1,
        };
        if (mmio_opt) |bus| {
            if (self.active_input_mux != target_mux) {
                board.xu316_driver.setAudioSourceMux(bus, target_mux);
                self.active_input_mux = target_mux;
            }
        }
        const want_desktop_hv = (route == .bal_4_4mm) and (self.daemon.routing.active_mode == .desktop) and
            !self.daemon.routing.hasCriticalFault() and !self.last_hw_therm_alert and !self.hw_fault_latched;
        dac.desktop_hi_z_12v = self.desktop_hi_z_12v;
        const vol_step = volumeStepFromHalfDb(self.daemon.dsp.volume_half_db);
        const fmt_target = self.desiredSampleRateAndDepth();
        const use_xu_fmt = (active_r == .usb_dac) and self.xu316_stream_active;
        const target_mode: board.audio_dsp_pro.DacInputMode = if (use_xu_fmt) self.xu316_input_mode else self.es_dac_target_mode;
        const target_rate = if (use_xu_fmt) self.xu316_rate else fmt_target.rate;
        const target_depth = if (use_xu_fmt) self.xu316_depth else fmt_target.depth;
        self.es_dac_target_rate = target_rate;
        self.es_dac_target_depth = target_depth;
        if (!self.es_dac_initialized) {
            if (self.es_dac_init_attempts > 0 and self.now_ms < self.es_dac_retry_at_ms) {
                return false;
            }
            dac.route = route;
            dac.filter = self.es_dac_target_filter;
            dac.vol_left_step = vol_step;
            dac.vol_right_step = vol_step;
            dac.initSafeMuted() catch |err| {
                self.es_dac_deferred = true;
                self.es_dac_last_err = err;
                if (self.es_dac_init_attempts == 0) {
                    _ = self.flight_recorder.record(self.now_ms, .audio_fault, .warn, 0x01F2, 0, "es9039_defer");
                }
                self.es_dac_init_attempts +|= 1;
                self.es_dac_retry_at_ms = self.now_ms +| 50;
                return false;
            };
            cpu1_audio_io.applyGuardedInputFormatAndMclk(dac, mmio_opt, &self.es_dac_mclk_family, target_mode, target_rate, target_depth) catch |err| {
                self.es_dac_deferred = true;
                self.es_dac_last_err = err;
                self.es_dac_init_attempts +|= 1;
                self.es_dac_retry_at_ms = self.now_ms +| 50;
                return false;
            };
            self.es_dac_initialized = true;
            self.es_dac_deferred = false;
            self.es_dac_last_err = null;
            self.es_dac_init_attempts = 0;
            self.es_dac_last_vol_half_db = self.daemon.dsp.volume_half_db;
            self.es_dac_last_muted = true;
            _ = self.flight_recorder.record(self.now_ms, .audio_fault, .info, 0x0102, 0, "es9039_ok");
            return true;
        }
        if (dac.route != route or dac.desktop_hv_enabled != want_desktop_hv) {
            dac.switchOutputRouteGuarded(route, want_desktop_hv) catch |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
                return self.es_dac_initialized;
            };
            self.es_dac_last_vol_half_db = self.daemon.dsp.volume_half_db;
        }
        if (self.es_dac_initialized) {
            cpu1_audio_io.applyGuardedInputFormatAndMclk(dac, mmio_opt, &self.es_dac_mclk_family, target_mode, target_rate, target_depth) catch |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
            };
        }
        if (self.es_dac_initialized and dac.filter != self.es_dac_target_filter) {
            dac.setFilterGuarded(self.es_dac_target_filter) catch |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
            };
        }
        if (self.es_dac_initialized and !std.meta.eql(dac.thd, self.es_dac_target_thd)) {
            dac.setThdCompGuarded(self.es_dac_target_thd) catch |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
            };
        }
        if (self.es_dac_initialized and (self.daemon.dsp.volume_half_db != self.es_dac_last_vol_half_db or self.es_dac_target_balance_half_db != self.es_dac_last_balance_half_db)) {
            const bal = self.es_dac_target_balance_half_db;
            const left_step: u8 = if (bal > 0) vol_step -| @as(u8, @intCast(bal)) else vol_step;
            const right_step: u8 = if (bal < 0) vol_step -| @as(u8, @intCast(-@as(i16, bal))) else vol_step;
            if (dac.setVolumeLR(left_step, right_step)) |_| {
                self.es_dac_last_vol_half_db = self.daemon.dsp.volume_half_db;
                self.es_dac_last_balance_half_db = bal;
            } else |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
            }
        }
        const source_streaming = (active_r == .usb_dac and self.xu316_stream_active and !self.xu316_host_muted) or
            (self.daemon.state == .playing);
        const want_mute = self.daemon.dsp.muted or
            self.hw_fault_latched or
            self.daemon.routing.hasCriticalFault() or
            self.daemon.routing.isTransitioning() or
            !source_streaming;
        if (self.es_dac_initialized and want_mute != self.es_dac_last_muted) {
            if (dac.setMute(want_mute)) |_| {
                self.es_dac_last_muted = want_mute;
            } else |err| {
                self.es_dac_last_err = err;
                if (err == error.IsolatorRailsOff) self.es_dac_initialized = false;
            }
        }
        return self.es_dac_initialized;
    }
    /// Build an `Es9039Controller` guarded by Rev 1.1 `AUDIO_DIG_EN` (U404) + `AUDIO_AUX_EN` (U424)
    /// and cross-core `Riic0BusLock` ownership + `RIIC0.ICCR2` busy verification.
    pub const makeEs9039Controller = cpu1_audio_io.makeEs9039Controller;
    /// Publish `AudioIpcMirror` with explicit memory barriers ordering payload before
    /// `magic` / `snapshot_seq` visibility on CPU0 and host/emulator readers.
    pub fn publishAudioMirror(
        self: *const FullAudioCore,
        mirror_ptr: *volatile board.ipc_layout.AudioIpcMirror,
        shared_snap: *const fw_os_audio.SharedSnapshot,
        cpu1_hw_fault: bool,
        mmio: board.hal_mmio.MmioBus,
    ) void {
        const st = self.daemon.buildStatus();
        const tel = self.daemon.buildTelemetry();
        mirror_ptr.playback_state = @backingInt(st.state);
        mirror_ptr.output_route = @backingInt(st.route);
        mirror_ptr.amp_mode = @backingInt(st.amp_mode);
        mirror_ptr.eq_preset = @backingInt(st.eq_preset);
        mirror_ptr.volume_half_db = st.volume_half_db;
        mirror_ptr.active_faults = tel.active_faults | (if (cpu1_hw_fault) fw_os_audio.protocol.FaultBits.dac_fault else 0);
        mirror_ptr.underrun_count = tel.underrun_count +| self.signal_analyzer.underrun_count;
        mirror_ptr.frames_rendered = @truncate(tel.frames_rendered +| self.signal_analyzer.tx_frames);
        mirror_ptr.rpc_peer_ready = if (self.daemon.server_attached and self.daemon.server.peer_caps != null) 1 else 0;
        mirror_ptr.watchdog_faulted = if (self.watchdog.isFaulted()) 1 else 0;
        mmio.barrier();
        mirror_ptr.magic = board.ipc_layout.mailbox_magic;
        mirror_ptr.snapshot_seq = shared_snap.seq.load(.acquire);
        mmio.barrier();
    }
    /// Publish `AudioSignalIpcMirror` using the exact even/odd seqlock protocol matching
    /// `TelemetryIpcBridge` (`seq = odd`, barrier, word 0 + payload words 2..7, barrier,
    /// `seq = even`, barrier).
    pub fn publishSignalMirror(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus, base_addr: usize) void {
        const m = self.buildSignalMirror();
        const even_seq = m.seq;
        const odd_seq = even_seq -% 1;
        const words: *const [8]u32 = @ptrCast(@alignCast(&m));
        mmio.write32(base_addr + 4, odd_seq);
        mmio.barrier();
        mmio.write32(base_addr + 0, words[0]);
        for (words[2..], 2..) |w, i| mmio.write32(base_addr + i * 4, w);
        mmio.barrier();
        mmio.write32(base_addr + 4, even_seq);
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
    const ds: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_data_start);
    const dl: [*]const u8 = @ptrCast(&syms.g_ra8_cpu1_data_load);
    const bs: [*]u8 = @ptrCast(&syms.g_ra8_cpu1_bss_start);
    const dlen = @intFromPtr(&syms.g_ra8_cpu1_data_end) - @intFromPtr(ds);
    const blen = @intFromPtr(&syms.g_ra8_cpu1_bss_end) - @intFromPtr(bs);
    board.startup.initDataAndBss(ds[0..dlen], dl[0..dlen], bs[0..blen]) catch faultSpin();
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
var cpu1_systick_ticks: u32 = 0;
fn readCpu1SysTickTicks() u32 {
    const p: *const volatile u32 = &cpu1_systick_ticks;
    return p.*;
}
fn cpu1SysTickHandler() callconv(.c) void {
    const p: *volatile u32 = &cpu1_systick_ticks;
    p.* +%= 1;
}
inline fn cpu1WaitForInterrupt() void {
    if (builtin.os.tag == .freestanding and builtin.cpu.arch == .thumb) {
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}
fn makeFaultHandler(comptime kind: board.startup.FaultKind) fn () callconv(.c) noreturn {
    return struct {
        fn handler() callconv(.c) noreturn {
            trapCpu1Fault(kind);
        }
    }.handler;
}
pub fn bootCpu1() callconv(.c) noreturn {
    board.startup.writeMspLim(board.linker_contract.cpu1_stack_limit);
    initCpu1RuntimeMemory();
    if (cpu1_data_init_sentinel != 0x5241_3831) {
        trapCpu1Fault(.hard_fault);
    }
    if (full_stack_enabled) {
        // Enable Armv8-M FPU (CP10/CP11) before any VFP/f64 init runs.
        const mmio = board.hal_mmio.HardwareMmio.bus();
        mmio.write32(board.startup.scb_cpacr_addr, mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access);
        mmio.barrier();
        const HardwareAmpGpio = struct {
            var token: u8 = 0;
            var reported_faults: u16 = FullAudioCore.fw_os_audio.protocol.FaultBits.none;
            fn setDacMute(_: *anyopaque, muted: bool) bool {
                var pin = board.bsp_bindings.HardwareGpioPin.init(board.hal_mmio.HardwareMmio.bus(), board.gpio.audio.mute_relay_n);
                pin.writeHigh(!muted);
                return true;
            }
            fn setOutputRelay(_: *anyopaque, route: FullAudioCore.fw_os_audio.protocol.OutputRoute) bool {
                var pin = board.bsp_bindings.HardwareGpioPin.init(board.hal_mmio.HardwareMmio.bus(), board.gpio.audio.out_sel);
                pin.writeHigh(route == .bal_4_4mm);
                return true;
            }
            fn setAmpStage(_: *anyopaque, rail: FullAudioCore.fw_os_audio.protocol.AmpRailLevel) bool {
                const bus = board.hal_mmio.HardwareMmio.bus();
                const stage: cpu1_audio_io.AmpRailStage = switch (rail) {
                    .off => .off,
                    .portable_5v => .portable_5v,
                    .desktop_8v5 => .desktop_8v5,
                    .desktop_12v => .desktop_12v,
                };
                return cpu1_audio_io.applyAmpRailStage(bus, stage, cpu1_audio_io.default_aux_pg_poll_limit);
            }
            fn readFaults(_: *anyopaque) u16 {
                const bus = board.hal_mmio.HardwareMmio.bus();
                const Fb = FullAudioCore.fw_os_audio.protocol.FaultBits;
                var raw: u16 = Fb.none;
                if (!board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.therm_alert_n).readHigh()) raw |= Fb.thermal_trip;
                if (!board.bsp_bindings.HardwareGpioPin.init(bus, board.gpio.audio.fault_n).readHigh()) raw |= Fb.amp_ocp;
                reported_faults &= raw & cpu1_core_storage.daemon.routing.active_faults;
                const newly_tripped = raw & ~reported_faults;
                reported_faults |= newly_tripped;
                return newly_tripped;
            }
            fn bind() FullAudioCore.fw_os_audio.AmpHardware {
                return .{ .ptr = @ptrCast(&token), .setDacMute = setDacMute, .setOutputRelay = setOutputRelay, .setAmpStage = setAmpStage, .readFaults = readFaults };
            }
        };
        const shared_snap: *FullAudioCore.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu1_core_storage.initInPlace(HardwareAmpGpio.bind(), shared_snap);
        var hw_chan = board.ipc_transport.SharedRpcChannel.cpu1Hardware();
        if (!hw_chan.isInitialized()) {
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
        _ = cpu1_core_storage.serviceEs9039DacWithBus(&es_dac, mmio);
        cpu1_core_storage.attachPcmRing(PcmStagingRing.hardware());
        cpu1_core_storage.attachMicRxRing(cpu1_audio_io.MicRxRing.hardware());
        cpu1_core_storage.attachDspExtIpc(board.audio_dsp_pro.audioDspExtPtr());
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
        const tel_ptr: *const volatile board.ipc_layout.TelemetryIpcBridge = @ptrFromInt(mb_base + board.ipc_layout.telemetry_bridge_offset);
        const mirror_ptr: *volatile board.ipc_layout.AudioIpcMirror = @ptrFromInt(mb_base + board.ipc_layout.audio_mirror_offset);
        const signal_mirror_addr: usize = mb_base + audio_signal_mirror_offset;
        const therm_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.therm_alert_n);
        var clock: Cpu1Clock = .{};
        clock.start(mmio, readCpu1SysTickTicks());
        cpu1_core_storage.now_ms = clock.now_ms;
        var published_initial = false;
        while (true) {
            const dt_ms = clock.sampleDtMs(mmio, readCpu1SysTickTicks());
            var state_changed = !published_initial or dt_ms > 0;
            if (cpu1_hw_fault) {
                cpu1_core_storage.latchHardwareFault();
                _ = HardwareAmpGpio.setDacMute(&HardwareAmpGpio.token, true);
                _ = HardwareAmpGpio.setAmpStage(&HardwareAmpGpio.token, .off);
            } else if (cpu1_core_storage.stepSafetyTelemetry(tel_ptr, !therm_pin.readHigh())) {
                state_changed = true;
            }
            const rpc_had_msg = cpu1_core_storage.daemon.server_attached and cpu1_core_storage.rpc_channel.poll() > 0;
            if (state_changed or rpc_had_msg) {
                cpu1_core_storage.tick(dt_ms, if (dt_ms > 0) @min(dt_ms *| 48, 480) else 0);
                state_changed = true;
            }
            const prev_tx = cpu1_core_storage.ssie1.tx_words;
            const prev_rx = cpu1_core_storage.ssie1.rx_words;
            const faulted = cpu1_hw_fault or cpu1_core_storage.isFaultLocked(mmio);
            if (!faulted) {
                _ = cpu1_core_storage.serviceEs9039DacWithBus(&es_dac, mmio);
                cpu1_core_storage.pumpAudioIo(mmio, 32, 16);
            } else {
                _ = HardwareAmpGpio.setDacMute(&HardwareAmpGpio.token, true);
                _ = HardwareAmpGpio.setAmpStage(&HardwareAmpGpio.token, .off);
            }
            if (cpu1_core_storage.ssie1.tx_words != prev_tx or cpu1_core_storage.ssie1.rx_words != prev_rx) state_changed = true;
            if (state_changed) {
                published_initial = true;
                cpu1_core_storage.publishAudioMirror(mirror_ptr, shared_snap, cpu1_hw_fault, mmio);
                cpu1_core_storage.publishSignalMirror(mmio, signal_mirror_addr);
                mmio.write32(cpu1_hb_addr, @truncate(cpu1_core_storage.now_ms));
            }
            if (cpu1_core_storage.shouldWaitForInterrupt(mmio)) cpu1WaitForInterrupt();
        }
    }
    while (true) {}
}
fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}
const cpu1_initial_sp: usize = board.linker_contract.sram_cpu1_audio.base + board.linker_contract.sram_cpu1_audio.size;
const cpu1_vector_table = [8]*const anyopaque{
    @ptrFromInt(cpu1_initial_sp),
    @ptrCast(&bootCpu1),
    @ptrCast(&makeFaultHandler(.nmi)),
    @ptrCast(&makeFaultHandler(.hard_fault)),
    @ptrCast(&makeFaultHandler(.mem_manage)),
    @ptrCast(&makeFaultHandler(.bus_fault)),
    @ptrCast(&makeFaultHandler(.usage_fault)),
    @ptrCast(&makeFaultHandler(.secure_fault)),
} ++ @as([7]*const anyopaque, @splat(@ptrCast(&faultSpin))) ++ [1]*const anyopaque{@ptrCast(&cpu1SysTickHandler)};
comptime {
    if (builtin.os.tag == .freestanding) {
        @export(&bootCpu1, .{ .name = "_start" });
        @export(&cpu1_vector_table, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
    }
}
pub fn main() void {}
test {
    _ = cpu1_audio_io;
}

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

    // Mic RX capture reads live samples from SSIFRDR (~-6.0 dBFS) only when SSIFSR.RDC >= 2 (C6).
    ctrl.stream_active = 0;
    ctrl.mic_capture_en = 1;
    fake.rx_sample = 1_073_741_824; // 0.5 FS = -6.0 dBFS (-60 dc)
    fake.ssifsr = Ssie1Hw.ssifsr_tde | Ssie1Hw.ssifsr_rdf | (@as(u32, 2) << Ssie1Hw.ssifsr_rdc_shift);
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
        iccr2_val: u8 = 0,
        stop_seen: bool = false,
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
            if (off == board.hal_mmio.riic.off_icsr2) {
                return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) |
                    (if (self.stop_seen) board.hal_mmio.riic.icsr2_stop else 0);
            }
            if (off == board.hal_mmio.riic.off_iccr2) return self.iccr2_val;
            if (off == board.hal_mmio.riic.off_icdrr) {
                const st = self.rx_stage;
                self.rx_stage +|= 1;
                return if (st == 0) 0 else self.chip_id;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_iccr2) {
                if ((val & board.hal_mmio.riic.iccr2_st) != 0) {
                    self.rx_stage = 0;
                    self.stop_seen = false;
                }
                if ((val & board.hal_mmio.riic.iccr2_sp) != 0) {
                    self.stop_seen = true;
                }
            } else if (off == board.hal_mmio.riic.off_icsr2 and (val & board.hal_mmio.riic.icsr2_stop) == 0) {
                self.stop_seen = false;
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

test "TelemetryIpcBridge seqlock rejects odd/torn reads and hardware thermal alert folds back amp even when CPU0 stalls" {
    if (!full_stack_enabled) return;

    const fw_os_audio = FullAudioCore.fw_os_audio;
    var core: FullAudioCore = undefined;
    core.initInPlace(fw_os_audio.AmpHardware.noop(), null);

    var bridge: board.ipc_layout.TelemetryIpcBridge = .{
        .magic = board.ipc_layout.mailbox_magic,
        .seq = 0,
        .soc_pct = 90,
        .pd_desktop_capable = 1,
        .therm_alert_active = 0,
        .amp_temp_dc = 320,
    };

    // Uninitialized (seq == 0) and odd (write in progress) snapshots are rejected cleanly.
    try std.testing.expectEqual(@as(?board.ipc_layout.TelemetryIpcBridge, null), tryReadTelemetrySnapshot(&bridge));
    bridge.seq = 1;
    try std.testing.expectEqual(@as(?board.ipc_layout.TelemetryIpcBridge, null), tryReadTelemetrySnapshot(&bridge));
    try std.testing.expect(!core.stepSafetyTelemetry(&bridge, false));
    try std.testing.expectEqual(@as(u32, 0), core.last_tel_seq);

    // Valid even seqlock snapshot (seq == 2) unlocks 4.4mm BAL desktop amp.
    bridge.seq = 2;
    const snap = tryReadTelemetrySnapshot(&bridge) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), snap.seq);
    try std.testing.expect(core.stepSafetyTelemetry(&bridge, false));
    try std.testing.expectEqual(@as(u32, 2), core.last_tel_seq);

    core.now_ms = 10;
    try core.daemon.routing.requestRoute(.bal_4_4mm, core.now_ms);
    while (core.daemon.routing.isTransitioning()) {
        core.now_ms += 100;
        _ = core.daemon.routing.tick(core.now_ms);
    }
    try core.daemon.routing.requestAmpMode(.desktop, core.now_ms);
    while (core.daemon.routing.isTransitioning()) {
        core.now_ms += 100;
        _ = core.daemon.routing.tick(core.now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.daemon.routing.active_mode);

    // CPU0 stalls (bridge.seq stays 2), yet hardware AUDIO_THERM_ALERT_N asserts LOW -> immediate foldback!
    core.now_ms += 50;
    try std.testing.expect(core.stepSafetyTelemetry(&bridge, true));
    while (core.daemon.routing.isTransitioning()) {
        core.now_ms += 100;
        _ = core.daemon.routing.tick(core.now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.portable, core.daemon.routing.active_mode);
}

test "pumpAudioIo peek-before-pop preserves stereo frames on FIFO write failure and generation drain works cleanly" {
    if (!full_stack_enabled) return;

    const FlakyFifoBus = struct {
        fsr_reads: u32 = 0,
        fail_second_check: bool = true,
        tx_log: [16]u32 = @splat(0),
        tx_count: usize = 0,
        ssicr: u32 = 0,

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
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) {
                self.fsr_reads += 1;
                // First read (pumpAudioIo guard) sees room; second read (inside tryWriteStereoFrame) sees full!
                if (self.fail_second_check and (self.fsr_reads % 2) == 0) {
                    return @as(u32, 32) << Ssie1Hw.ssifsr_tdc_shift;
                }
                return Ssie1Hw.ssifsr_tde;
            }
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssicr) return self.ssicr;
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssicr) {
                self.ssicr = val;
            } else if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssiftdr) {
                if (self.tx_count < self.tx_log.len) self.tx_log[self.tx_count] = val;
                self.tx_count += 1;
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: FlakyFifoBus = .{};
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    core.ssie1.init(hw.bus());

    var ctrl: PcmStagingCtrl = .{ .magic = pcm_staging_magic, .bit_depth = 32, .generation = 1, .stream_active = 1 };
    var words: [16]u32 = @splat(0);
    words[0] = @bitCast(@as(i32, 0x1122_3344));
    words[1] = @bitCast(@as(i32, -0x1122_3344));
    ctrl.head_words = 2;
    core.attachPcmRing(PcmStagingRing.fromSlice(&ctrl, &words));

    // Failed FIFO write must NOT advance tail_words or drop the stereo frame.
    core.pumpAudioIo(hw.bus(), 4, 0);
    try std.testing.expectEqual(@as(usize, 0), hw.tx_count);
    try std.testing.expectEqual(@as(u32, 0), ctrl.tail_words);

    // Once FIFO accepts the write, the exact preserved frame is transmitted intact.
    hw.fail_second_check = false;
    core.pumpAudioIo(hw.bus(), 4, 0);
    try std.testing.expectEqual(@as(usize, 2), hw.tx_count);
    try std.testing.expectEqual(@as(u32, 2), ctrl.tail_words);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), hw.tx_log[0]);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -0x1122_3344))), hw.tx_log[1]);

    // Generation change while stream_active == 0 drains stale words on CPU1 cleanly.
    words[2] = 0xDEAD_BEEF;
    words[3] = 0xCAFE_BABE;
    ctrl.head_words = 4;
    ctrl.stream_active = 0;
    ctrl.generation = 2;
    core.pumpAudioIo(hw.bus(), 4, 0);
    try std.testing.expectEqual(@as(u32, 4), ctrl.tail_words);
    try std.testing.expectEqual(@as(u32, 2), ctrl.consumed_generation);
    try std.testing.expectEqual(@as(usize, 2), hw.tx_count);
}

test "Cpu1Clock tracks real SysTick/DWT elapsed ms and shouldWaitForInterrupt gates idle WFI" {
    if (!full_stack_enabled) return;

    const ClockMockBus = struct {
        dwt_cyccnt: u32 = 0,
        systick_csr: u32 = 0,
        systick_rvr: u32 = 0,
        ssifsr: u32 = Ssie1Hw.ssifsr_tde,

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
            if (addr == Cpu1Clock.dwt_cyccnt_addr) return self.dwt_cyccnt;
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) return self.ssifsr;
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Cpu1Clock.systick_csr_addr) self.systick_csr = val;
            if (addr == Cpu1Clock.systick_rvr_addr) self.systick_rvr = val;
            if (addr == Cpu1Clock.dwt_cyccnt_addr) self.dwt_cyccnt = val;
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: ClockMockBus = .{};
    var clk: Cpu1Clock = .{};
    clk.start(hw.bus(), 0);
    try std.testing.expectEqual(@as(u32, 0x0000_0007), hw.systick_csr);
    try std.testing.expectEqual(Cpu1Clock.systick_reload_250us, hw.systick_rvr);

    // Sub-ms spin advances 0 ms (never fabricates +10 ms per busy spin).
    hw.dwt_cyccnt = 120_000;
    try std.testing.expectEqual(@as(u32, 0), clk.sampleDtMs(hw.bus(), 0));
    hw.dwt_cyccnt = 360_000;
    try std.testing.expectEqual(@as(u32, 1), clk.sampleDtMs(hw.bus(), 0));
    try std.testing.expectEqual(@as(u64, 2), clk.now_ms);

    // 4 SysTick IRQs (4 * 250 us) = 1 ms.
    try std.testing.expectEqual(@as(u32, 0), clk.sampleDtMs(hw.bus(), 3));
    try std.testing.expectEqual(@as(u32, 1), clk.sampleDtMs(hw.bus(), 4));
    try std.testing.expectEqual(@as(u64, 3), clk.now_ms);

    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    var ctrl: PcmStagingCtrl = .{ .magic = pcm_staging_magic, .sample_rate_hz = 48_000, .stream_active = 0 };
    var ring_words: [16]u32 = @splat(0);
    core.attachPcmRing(PcmStagingRing.fromSlice(&ctrl, &ring_words));

    // Idle -> WFI; active stream with queued PCM and FIFO room -> no WFI; full 48 kHz TX FIFO -> WFI.
    try std.testing.expect(core.shouldWaitForInterrupt(hw.bus()));
    ctrl.stream_active = 1;
    ctrl.head_words = 4;
    try std.testing.expect(!core.shouldWaitForInterrupt(hw.bus()));
    hw.ssifsr = @as(u32, 32) << Ssie1Hw.ssifsr_tdc_shift;
    try std.testing.expect(core.shouldWaitForInterrupt(hw.bus()));
}

test "AudioSignalIpcMirror seqlock writes odd-barrier-payload-barrier-even-barrier and AudioIpcMirror emits barriers" {
    if (!full_stack_enabled) return;

    const EventKind = enum { write32, barrier };
    const Event = struct { kind: EventKind, addr: usize = 0, val: u32 = 0 };
    const TraceBus = struct {
        events: [64]Event = undefined,
        len: usize = 0,
        words: [8]u32 = @splat(0),
        base: usize = 0x2218_00A0,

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
        fn push(self: *@This(), ev: Event) void {
            if (self.len < self.events.len) {
                self.events[self.len] = ev;
                self.len += 1;
            }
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
            self.push(.{ .kind = .write32, .addr = addr, .val = val });
            if (addr >= self.base and addr < self.base + 32) {
                self.words[(addr - self.base) / 4] = val;
            }
        }
        fn bar(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.push(.{ .kind = .barrier });
        }
    };

    var trace = TraceBus{};
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);

    core.publishSignalMirror(trace.bus(), trace.base);
    // Expected exact sequence:
    // [0] write seq=1 (odd), [1] barrier, [2] write magic, [3..8] write words 2..7,
    // [9] barrier, [10] write seq=2 (even), [11] barrier.
    try std.testing.expectEqual(@as(usize, 12), trace.len);
    try std.testing.expectEqual(Event{ .kind = .write32, .addr = trace.base + 4, .val = 1 }, trace.events[0]);
    try std.testing.expectEqual(EventKind.barrier, trace.events[1].kind);
    try std.testing.expectEqual(Event{ .kind = .write32, .addr = trace.base + 0, .val = audio_signal_mirror_magic }, trace.events[2]);
    try std.testing.expectEqual(EventKind.barrier, trace.events[9].kind);
    try std.testing.expectEqual(Event{ .kind = .write32, .addr = trace.base + 4, .val = 2 }, trace.events[10]);
    try std.testing.expectEqual(EventKind.barrier, trace.events[11].kind);
    try std.testing.expectEqual(@as(u32, 2), trace.words[1]);
    try std.testing.expectEqual(@as(u32, 0), trace.words[1] & 1);

    // Wrapping u32 near max skips 0 cleanly (odd=1, even=2).
    trace.len = 0;
    core.signal_mirror_seq = 0xFFFF_FFFE;
    core.publishSignalMirror(trace.bus(), trace.base);
    try std.testing.expectEqual(@as(u32, 1), trace.events[0].val);
    try std.testing.expectEqual(@as(u32, 2), trace.events[10].val);

    // publishAudioMirror emits explicit barriers ordering payload before magic/seq commit.
    trace.len = 0;
    var mirror: board.ipc_layout.AudioIpcMirror = .{};
    core.publishAudioMirror(&mirror, &core.local_snapshot, false, trace.bus());
    try std.testing.expectEqual(@as(usize, 2), trace.len);
    try std.testing.expectEqual(EventKind.barrier, trace.events[0].kind);
    try std.testing.expectEqual(EventKind.barrier, trace.events[1].kind);
    try std.testing.expectEqual(board.ipc_layout.mailbox_magic, mirror.magic);
}

test "syncDspProFromDaemon mirrors live EQ, BS2B crossfeed, and loudness into dsp_pro without resetting on volume change" {
    if (!full_stack_enabled) return;

    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);

    // Enable bass boost EQ (+6 dB on 31/62 Hz), subtle crossfeed, and ReplayGain track +3.0 dB preamp.
    core.daemon.dsp.eq_enabled = true;
    core.daemon.dsp.eq_preset = .bass_boost;
    core.daemon.dsp.eq_bands_half_db = .{ 12, 12, 0, 0, 0, 0, 0, 0, 0, 0 };
    core.daemon.dsp.crossfeed_enabled = true;
    core.daemon.dsp.crossfeed_preset = .meier;
    core.daemon.dsp.loudness_mode = .track;
    core.daemon.dsp.loudness_preamp_tenth_db = 30;
    core.daemon.pipeline.applyDsp(core.daemon.pipeline.ptr, &core.daemon.dsp);

    try std.testing.expect(core.dsp_pro.eq.enabled);
    try std.testing.expectEqual(@as(i16, 60), core.dsp_pro.eq.specs[0].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, 60), core.dsp_pro.eq.specs[1].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, -60), core.dsp_pro.eq.preamp_tenth_db);
    try std.testing.expectEqual(board.audio_dsp_pro.Bs2bPreset.chu_moy, core.dsp_pro.crossfeed.preset);
    try std.testing.expectEqual(board.audio_dsp_pro.ReplayGainMode.track, core.dsp_pro.replay_gain.mode);
    try std.testing.expectEqual(@as(i16, 30), core.dsp_pro.replay_gain.preamp_tenth_db);

    // Feed left-only DC signal: EQ auto-headroom (-6 dB) cancels +6 dB bass boost at DC (no clipping),
    // crossfeed injects low-frequency feed into right channel, and +3 dB ReplayGain preamp scales both.
    var out = [2]i32{ 0, 0 };
    for (0..4_000) |_| out = core.dsp_pro.processPair(100_000_000, 0);
    try std.testing.expect(out[0] > 80_000_000 and out[0] < 130_000_000);
    try std.testing.expect(out[1] > 35_000_000);

    // Volume-only change must NOT reset crossfeed delay state.
    const prev_cross_y_l = core.dsp_pro.crossfeed.cross_y_l;
    try std.testing.expect(prev_cross_y_l != 0);
    core.daemon.dsp.volume_half_db = -30;
    core.daemon.pipeline.applyDsp(core.daemon.pipeline.ptr, &core.daemon.dsp);
    try std.testing.expectEqual(prev_cross_y_l, core.dsp_pro.crossfeed.cross_y_l);
}

test "serviceEs9039Dac defers when AUDIO_AUX_EN=0, backs off on RIIC0 contention, and initializes once rails enable" {
    if (!full_stack_enabled) return;

    const MockDacBus = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        iccr2_val: u8 = 0,
        stop_seen: bool = false,
        i2c_writes: u32 = 0,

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
            if (off == board.hal_mmio.riic.off_icsr2) {
                return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) |
                    (if (self.stop_seen) board.hal_mmio.riic.icsr2_stop else 0);
            }
            if (off == board.hal_mmio.riic.off_iccr2) return self.iccr2_val;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_icdrt) self.i2c_writes +|= 1;
            if (off == board.hal_mmio.riic.off_iccr2) {
                if ((val & board.hal_mmio.riic.iccr2_st) != 0) self.stop_seen = false;
                if ((val & board.hal_mmio.riic.iccr2_sp) != 0) self.stop_seen = true;
            } else if (off == board.hal_mmio.riic.off_icsr2 and (val & board.hal_mmio.riic.icsr2_stop) == 0) {
                self.stop_seen = false;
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
        fn bar(_: *anyopaque) void {}
    };

    const lock = riic0LockPtr();
    lock.* = .{};

    var mock = MockDacBus{};
    const mmio = mock.bus();
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    var dac = FullAudioCore.makeEs9039Controller(&mmio);

    // 1. At boot, AUDIO_AUX_EN=0 -> deferred cleanly with zero RIIC0 bus writes.
    mock.setPinHigh(board.gpio.audio.dig_en, true);
    mock.setPinHigh(board.gpio.audio.aux_en, false);
    try std.testing.expect(!core.serviceEs9039Dac(&dac));
    try std.testing.expect(core.es_dac_deferred);
    try std.testing.expect(!core.es_dac_initialized);
    try std.testing.expectEqual(@as(u32, 0), mock.i2c_writes);

    // 2. Rails turn on while RIIC0 is busy (CPU0 transfer active) -> backs off with I2cBusError.
    mock.setPinHigh(board.gpio.audio.aux_en, true);
    mock.iccr2_val = board.hal_mmio.riic.iccr2_bbsy;
    core.now_ms = 100;
    try std.testing.expect(!core.serviceEs9039Dac(&dac));
    try std.testing.expectEqual(board.audio_dsp_pro.DacError.I2cBusError, core.es_dac_last_err.?);
    try std.testing.expectEqual(@as(u32, 0), mock.i2c_writes);

    // 3. Once backoff elapses and RIIC0 is idle -> initSafeMuted succeeds cleanly!
    mock.iccr2_val = 0;
    core.now_ms = 160;
    try std.testing.expect(core.serviceEs9039Dac(&dac));
    try std.testing.expect(core.es_dac_initialized);
    try std.testing.expect(!core.es_dac_deferred);
    try std.testing.expect(mock.i2c_writes > 0);
    try std.testing.expectEqual(Riic0BusLock.owner_none, lock.owner);

    // 4. Rail power-drop marks DAC uninitialized so it re-inits when rails return.
    mock.setPinHigh(board.gpio.audio.aux_en, false);
    try std.testing.expect(!core.serviceEs9039Dac(&dac));
    try std.testing.expect(!core.es_dac_initialized);
    mock.setPinHigh(board.gpio.audio.aux_en, true);
    const prev_writes = mock.i2c_writes;
    try std.testing.expect(core.serviceEs9039Dac(&dac));
    try std.testing.expect(core.es_dac_initialized);
    try std.testing.expect(mock.i2c_writes > prev_writes);
}

test "serviceEs9039DacWithBus wires selectAudioMclk, setFormatGuarded, setFilterGuarded, and switchOutputRouteGuarded (M1)" {
    if (!full_stack_enabled) return;

    const MockM1Bus = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        stop_seen: bool = false,
        i2c_regs: [128]u8 = @splat(0),
        i2c_vals: [128]u8 = @splat(0),
        i2c_len: usize = 0,
        last_reg_pending: bool = false,
        last_reg: u8 = 0,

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
            if (high) {
                self.port_in[sig.port.bank] |= bit;
                self.port_out[sig.port.bank] |= bit;
            } else {
                self.port_in[sig.port.bank] &= ~bit;
                self.port_out[sig.port.bank] &= ~bit;
            }
        }
        fn outHigh(self: *const @This(), sig: board.gpio.Signal) bool {
            return (self.port_out[sig.port.bank] & (@as(u32, 1) << sig.port.pin)) != 0;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_icsr2) {
                return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) |
                    (if (self.stop_seen) board.hal_mmio.riic.icsr2_stop else 0);
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_iccr2) {
                if ((val & board.hal_mmio.riic.iccr2_st) != 0) {
                    self.stop_seen = false;
                    self.last_reg_pending = false;
                }
                if ((val & board.hal_mmio.riic.iccr2_sp) != 0) self.stop_seen = true;
            } else if (off == board.hal_mmio.riic.off_icsr2 and (val & board.hal_mmio.riic.icsr2_stop) == 0) {
                self.stop_seen = false;
            } else if (off == board.hal_mmio.riic.off_icdrt) {
                // First byte after START is SLA+W (0x90), then reg, then val.
                if (val == (@as(u8, board.audio_dsp_pro.es9039_reg.default_i2c_addr) << 1) and !self.last_reg_pending) {
                    return;
                }
                if (!self.last_reg_pending) {
                    self.last_reg = val;
                    self.last_reg_pending = true;
                } else {
                    if (self.i2c_len < self.i2c_regs.len) {
                        self.i2c_regs[self.i2c_len] = self.last_reg;
                        self.i2c_vals[self.i2c_len] = val;
                        self.i2c_len += 1;
                    }
                    self.last_reg_pending = false;
                }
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
                    self.port_in[bank] |= (val & 0xFFFF);
                    self.port_in[bank] &= ~(val >> 16);
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    const lock = riic0LockPtr();
    lock.* = .{};

    var mock = MockM1Bus{};
    mock.setPinHigh(board.gpio.audio.dig_en, true);
    mock.setPinHigh(board.gpio.audio.aux_en, true);
    mock.setPinHigh(board.gpio.audio.aux_pg, true);
    mock.setPinHigh(board.gpio.audio.therm_alert_n, true);
    mock.setPinHigh(board.gpio.audio.fault_n, true);

    const mmio = mock.bus();
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    var ctrl: PcmStagingCtrl = .{ .magic = pcm_staging_magic, .sample_rate_hz = 48_000, .bit_depth = 24 };
    var words: [16]u32 = @splat(0);
    core.attachPcmRing(PcmStagingRing.fromSlice(&ctrl, &words));

    var dac = FullAudioCore.makeEs9039Controller(&mmio);
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.clocks.audio_mclk.Family.family_48k, core.es_dac_mclk_family.?);
    try std.testing.expectEqual(board.clocks.audio_mclk.sel_48k_level, mock.outHigh(board.gpio.audio.xu_clk_sel));
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.pcm_48k, dac.sample_rate);
    try std.testing.expectEqual(board.audio_dsp_pro.DacBitDepth.bits_24, dac.bit_depth);

    // Switch to 44.1 kHz / 16-bit -> updates XU_CLK_SEL to 44.1 kHz family and ES9039 clock gears.
    ctrl.sample_rate_hz = 44_100;
    ctrl.bit_depth = 16;
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.clocks.audio_mclk.Family.family_44k1, core.es_dac_mclk_family.?);
    try std.testing.expectEqual(board.clocks.audio_mclk.sel_44k1_level, mock.outHigh(board.gpio.audio.xu_clk_sel));
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.pcm_44k1, dac.sample_rate);
    try std.testing.expectEqual(board.audio_dsp_pro.DacBitDepth.bits_16, dac.bit_depth);

    // Update DAC filter preset -> setFilterGuarded writes filter_shape register.
    core.setDacFilter(.minimum_phase_slow);
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.audio_dsp_pro.DacFilterPreset.minimum_phase_slow, dac.filter);

    // Switch output route to 4.4mm balanced desktop -> switchOutputRouteGuarded engages OUT_SEL and DESK_EN.
    core.daemon.routing.active_route = .bal_4_4mm;
    core.daemon.routing.active_mode = .desktop;
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.audio_dsp_pro.OutputRouteKind.bal_4_4mm, dac.route);
    try std.testing.expect(dac.desktop_hv_enabled);
    try std.testing.expect(mock.outHigh(board.gpio.audio.out_sel));
    try std.testing.expect(mock.outHigh(board.gpio.audio.desk_en));
}

test "RA8FW-2151: pumpAudioIo refuses TX and drains ring when hw_fault_latched or watchdog faulted" {
    if (!full_stack_enabled) return;

    const DummyBus = struct {
        tx_writes: u32 = 0,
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
        fn r32(_: *anyopaque, addr: usize) u32 {
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) return Ssie1Hw.ssifsr_tde;
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, _: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssiftdr) self.tx_writes += 1;
        }
        fn bar(_: *anyopaque) void {}
    };

    var db = DummyBus{};
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    var ctrl: PcmStagingCtrl = .{ .magic = pcm_staging_magic, .stream_active = 1, .head_words = 4, .tail_words = 0 };
    var words: [16]u32 = @splat(0x1234_5678);
    core.attachPcmRing(PcmStagingRing.fromSlice(&ctrl, &words));

    core.latchHardwareFault();
    try std.testing.expect(core.isFaultLocked(db.bus()));
    core.pumpAudioIo(db.bus(), 8, 8);
    try std.testing.expectEqual(@as(u32, 0), db.tx_writes);
    try std.testing.expectEqual(ctrl.head_words, ctrl.tail_words);

    try std.testing.expect(core.clearHardwareFault(db.bus()));
    try std.testing.expect(!core.isFaultLocked(db.bus()));
}

test "USB-DAC mode unmutes ES9039Q2M when local SD stopped, switches SRC_SEL=00, and applies DSD native" {
    if (!full_stack_enabled) return;

    const MuxMock = struct {
        port_out: [16]u32 = @splat(0),
        port_in: [16]u32 = @splat(0xFFFF),
        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn outHigh(self: *const @This(), sig: board.gpio.Signal) bool {
            return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
        }
        fn r8(_: *anyopaque, addr: usize) u8 {
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_iccr2) return 0;
            if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 6) | (1 << 5) | board.hal_mmio.riic.icsr2_stop;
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
        fn bar(_: *anyopaque) void {}
    };

    riic0LockPtr().* = .{};
    var mk = MuxMock{};
    const mmio = mk.bus();
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    core.daemon.routing.active_route = .bal_4_4mm;
    var dac = FullAudioCore.makeEs9039Controller(&mmio);
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.xu316_driver.AudioInputMux.ra8p1_ssie1, core.active_input_mux);
    try std.testing.expect(mk.outHigh(board.gpio.audio.src_sel1) and !mk.outHigh(board.gpio.audio.src_sel0));

    // Switch to USB-DAC while local SD state == .stopped, with XU316 streaming DSD256 on 4.4mm BAL Desktop-HV!
    core.daemon.routing.active_route = .usb_dac;
    core.daemon.routing.active_mode = .desktop;
    core.xu316_stream_active = true;
    core.xu316_host_muted = false;
    core.xu316_input_mode = .dsd_native;
    core.xu316_rate = .dsd256;
    core.xu316_depth = .bits_32;
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.xu316_driver.AudioInputMux.xu316_usb_dac, core.active_input_mux);
    try std.testing.expect(!mk.outHigh(board.gpio.audio.src_sel1) and !mk.outHigh(board.gpio.audio.src_sel0));
    try std.testing.expectEqual(board.audio_dsp_pro.OutputRouteKind.bal_4_4mm, dac.route);
    try std.testing.expect(dac.desktop_hv_enabled);
    try std.testing.expect(!dac.muted);
    try std.testing.expectEqual(board.audio_dsp_pro.DacInputMode.dsd_native, dac.input_mode);
    try std.testing.expectEqual(board.audio_dsp_pro.DacSampleRate.dsd256, dac.sample_rate);

    // Bluetooth switches mux to 01=BT without blindly collapsing BAL route to SE.
    core.daemon.routing.active_route = .bluetooth;
    try std.testing.expect(core.serviceEs9039DacWithBus(&dac, mmio));
    try std.testing.expectEqual(board.xu316_driver.AudioInputMux.bt_rx_sink, core.active_input_mux);
    try std.testing.expect(!mk.outHigh(board.gpio.audio.src_sel1) and mk.outHigh(board.gpio.audio.src_sel0));
    try std.testing.expectEqual(board.audio_dsp_pro.OutputRouteKind.bal_4_4mm, dac.route);
}

test "AudioDspExtIpc wires true 10-band EQ, headroom preamp, ReplayGain/EBU R128, DAC filter/THD, and mic mute on CPU1" {
    if (!full_stack_enabled) return;
    var core: AudioCore = undefined;
    core.initInPlace(AudioCore.fw_os_audio.AmpHardware.noop(), null);

    var ext_slot: board.audio_dsp_pro.AudioDspExtIpc = .{};
    core.attachDspExtIpc(&ext_slot);

    var ext_cfg: board.audio_dsp_pro.AudioDspExtIpc = .{
        .eq_preamp_tenth_db = -60,
        .dac_filter = @backingInt(board.audio_dsp_pro.DacFilterPreset.minimum_phase_fast),
        .thd_enabled = 1,
        .thd_c2_ch1 = 64,
        .thd_c2_ch2 = -64,
        .thd_c3_ch1 = 32,
        .thd_c3_ch2 = -32,
        .mic_muted = 1,
        .mic_active = 1,
        .rg_preamp_tenth_db = -15,
    };
    ext_cfg.setReplayGainTags(.{
        .track_gain_centi_db = -450,
        .album_gain_centi_db = -300,
        .track_peak_q16 = 62_000,
    }, true);
    board.audio_dsp_pro.publishAudioDspExt(&ext_slot, ext_cfg);

    core.daemon.dsp.eq_enabled = true;
    core.daemon.dsp.eq_bands_half_db = .{ 12, 0, -4, 2, 0, 4, 0, -2, 6, 8 };
    core.daemon.dsp.loudness_mode = .ebu_r128;
    core.daemon.dsp.loudness_preamp_tenth_db = -15;
    core.syncDspProFromDaemon();

    // True 10-band 1:1 mapping (no pairwise averaging) + dedicated EQ headroom preamp.
    try std.testing.expectEqual(@as(i16, 60), core.dsp_pro.eq.specs[0].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, 0), core.dsp_pro.eq.specs[1].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, -20), core.dsp_pro.eq.specs[2].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, 40), core.dsp_pro.eq.specs[9].gain_tenth_db);
    try std.testing.expectEqual(@as(i16, -60), core.dsp_pro.eq.preamp_tenth_db);

    // True EBU R128 mode + ReplayGain tags + separate ReplayGain preamp.
    try std.testing.expectEqual(board.audio_dsp_pro.ReplayGainMode.ebu_r128, core.dsp_pro.replay_gain.mode);
    try std.testing.expectEqual(@as(?i16, -450), core.dsp_pro.replay_gain.tags.track_gain_centi_db);
    try std.testing.expectEqual(@as(i16, -15), core.dsp_pro.replay_gain.preamp_tenth_db);

    // DAC filter + THD C2/C3 + hardware mic mute synced from IPC.
    try std.testing.expectEqual(board.audio_dsp_pro.DacFilterPreset.minimum_phase_fast, core.es_dac_target_filter);
    try std.testing.expect(core.es_dac_target_thd.enabled);
    try std.testing.expectEqual(@as(i16, 64), core.es_dac_target_thd.c2_ch1);
    try std.testing.expect(core.mic_muted);
}

test "cpu1 pumpAudioIo preserves DSP delay state across format-matched gapless boundary" {
    if (!full_stack_enabled) return;
    const TestSsieMmio = struct {
        tx_writes: u32 = 0,
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, addr: usize) u32 {
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssifsr) return Ssie1Hw.ssifsr_tde;
            return 0;
        }
        fn w32(ctx: *anyopaque, addr: usize, _: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr == Ssie1Hw.base_addr + Ssie1Hw.off_ssiftdr) self.tx_writes += 1;
        }
        fn bar(_: *anyopaque) void {}
        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
    };
    var core: FullAudioCore = undefined;
    core.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), null);
    var mock: TestSsieMmio = .{};
    var ctrl: PcmStagingCtrl = .{};
    var buf: [64]u32 = @splat(0);
    const ring = PcmStagingRing.fromSlice(&ctrl, &buf);
    core.attachPcmRing(ring);
    ctrl.magic = pcm_staging_magic;
    ctrl.track_id = 1;
    ctrl.sample_rate_hz = 48_000;
    ctrl.bit_depth = 24;
    ctrl.channels = 2;
    ctrl.stream_active = 1;
    ctrl.generation = 1;
    for (0..8) |_| {
        buf[ctrl.head_words & 63] = @bitCast(@as(i32, 100_000));
        buf[(ctrl.head_words + 1) & 63] = @bitCast(@as(i32, -100_000));
        ctrl.head_words += 2;
    }
    core.pumpAudioIo(mock.bus(), 8, 0);
    const tx_after_t1 = core.signal_analyzer.tx_frames;
    try std.testing.expectEqual(@as(u32, 8), tx_after_t1);
    // Seamless format-matched boundary (48 kHz / 24-bit unchanged, stream_active == 1):
    // must NOT reset signal_analyzer/dsp_pro or flush ring!
    ctrl.track_id = 2;
    ctrl.generation +%= 1;
    buf[ctrl.head_words & 63] = @bitCast(@as(i32, 100_000));
    buf[(ctrl.head_words + 1) & 63] = @bitCast(@as(i32, -100_000));
    ctrl.head_words += 2;
    core.pumpAudioIo(mock.bus(), 1, 0);
    try std.testing.expectEqual(ctrl.generation, ctrl.consumed_generation);
    try std.testing.expectEqual(@as(u32, 9), core.signal_analyzer.tx_frames);
    try std.testing.expect(core.ssie1.tx_words >= 18);
}
