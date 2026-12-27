//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_os_audio` & `fw_os.Services` driver bridge for the first-party
//! Audiophile DAP app. Zero mocks in production code: binds directly via
//! comptime types to `fw_os_audio.AudioClient`, `fw_os_audio.protocol`, and
//! `fw_os.Services` (audio, power, thermal).

const std = @import("std");
const builtin = @import("builtin");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_out = @import("output.zig");

/// ABI-stable shared-SRAM live audio signal & mic VU mirror placed at
/// `mailbox_header.base + 0xA0` (`0x2218_00A0`, exact 32-byte cacheline
/// strictly between `AudioIpcMirror` @ `+0x80` and `HwServicesIpcMirror` @ `+0xC0`).
/// Leaves `src/board/ipc_layout.zig` sizes and offsets completely untouched.
pub const audio_signal_mirror_magic: u32 = 0x5241_3841;
pub const audio_signal_mirror_offset: u32 = 0xA0;
pub const audio_signal_mirror_addr: usize = 0x2218_0000 + audio_signal_mirror_offset;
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

    pub fn isValid(self: *const AudioSignalIpcMirror) bool {
        return self.magic == audio_signal_mirror_magic and (self.flags & AudioSignalFlags.valid) != 0;
    }

    pub fn clockLocked(self: *const AudioSignalIpcMirror) ?bool {
        if ((self.flags & AudioSignalFlags.clock_locked_valid) == 0) return null;
        return (self.flags & AudioSignalFlags.clock_locked) != 0;
    }

    pub fn micPeakDbfsDc(self: *const AudioSignalIpcMirror) ?i16 {
        if ((self.flags & AudioSignalFlags.mic_rx_active) == 0) return null;
        if (self.mic_peak_dbfs_dc == unmeasured_i16) return null;
        return self.mic_peak_dbfs_dc;
    }

    pub fn toSignalTelemetry(
        self: *const AudioSignalIpcMirror,
        prev: dap_out.AudioSignalTelemetry,
    ) dap_out.AudioSignalTelemetry {
        return .{
            .rms_dbfs_dc = if (self.rms_dbfs_dc == unmeasured_i16) null else self.rms_dbfs_dc,
            .peak_dbfs_dc = if (self.peak_dbfs_dc == unmeasured_i16) null else self.peak_dbfs_dc,
            .noise_floor_dbfs_dc = if (self.noise_floor_dbfs_dc == unmeasured_i16) null else self.noise_floor_dbfs_dc,
            .snr_db_dc = if (self.snr_db_dc == unmeasured_u16) null else self.snr_db_dc,
            .clock_locked = self.clockLocked(),
            .underrun_count = self.underrun_count,
            .dc_fault_count = self.dc_fault_count,
            .bt_rssi_dbm = prev.bt_rssi_dbm,
            .bt_snr_db = prev.bt_snr_db,
            .bt_bitrate_kbps = prev.bt_bitrate_kbps,
        };
    }
};

comptime {
    if (@sizeOf(AudioSignalIpcMirror) != 32) {
        @compileError("AudioSignalIpcMirror must fit one exact 32-byte cacheline");
    }
}

/// CPU0 bridge reading CPU1's `AudioSignalIpcMirror` (`0x2218_00A0`) into
/// `DapApp.out_ctrl.signal` and live mic VU in `DAP -> REC`.
pub const AudioSignalMirrorBridge = struct {
    pub fn readHardware(base_addr: usize) AudioSignalIpcMirror {
        var words: [8]u32 = undefined;
        for (&words, 0..) |*w, i| {
            const p: *const volatile u32 = @ptrFromInt(base_addr + i * 4);
            w.* = p.*;
        }
        return @as(*const AudioSignalIpcMirror, @ptrCast(@alignCast(&words))).*;
    }

    /// Mirrors live measured PCM telemetry and RX mic VU into `DapApp`.
    /// Returns `true` when `mirror` had a valid magic header.
    pub fn syncFromMirror(
        app: *dap_app.DapApp,
        mirror: AudioSignalIpcMirror,
        recorder_dt_ms: u32,
    ) bool {
        if (!mirror.isValid()) return false;
        const next_sig = mirror.toSignalTelemetry(app.out_ctrl.signal);
        const changed = !std.meta.eql(app.out_ctrl.signal, next_sig);
        app.out_ctrl.signal = next_sig;
        if (changed) {
            app.dirty_refresh = .fast_du;
        }
        if (mirror.micPeakDbfsDc()) |pk| {
            if (app.recorder.backend_attached and app.recorder.state == .recording) {
                app.feedRecorderPeak(recorder_dt_ms, pk);
            }
        }
        return true;
    }
};

/// Shared-SRAM lock-free SPSC 32-bit PCM word staging ring connecting CPU0
/// (`/MUSIC/*.WAV` loader in `hw_services.zig`) to CPU1 (`SSIE1` TX pump in `cpu1_main.zig`).
/// Buffer sits in `IPC_AUDIO_PCM_STAGING_RING` (`0x2218_4400`, 32 KiB = 8192 x `u32`).
/// Control block sits at start of `IPC_RESERVED_TAIL` (`0x2218_C400`, 64 B = 2 cachelines).
pub const pcm_staging_magic: u32 = 0x5241_3850;
pub const pcm_staging_ring_base: usize = 0x2218_4400;
pub const pcm_staging_ring_words: u32 = 8192;
pub const pcm_staging_ring_mask: u32 = pcm_staging_ring_words - 1;
pub const pcm_staging_ctrl_addr: usize = 0x2218_C400;

pub const PcmStagingCtrl = extern struct {
    // Cacheline 0: written exclusively by CPU0 (Cortex-M85 producer).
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

    // Cacheline 1: written exclusively by CPU1 (Cortex-M33 consumer).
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
        @compileError("PcmStagingCtrl must be exactly 64 bytes (2 cachelines)");
    }
    if (@offsetOf(PcmStagingCtrl, "tail_words") != 32) {
        @compileError("PcmStagingCtrl consumer cacheline must start at offset 32");
    }
}

inline fn pcmBarrier() void {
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
            .words = @ptrFromInt(pcm_staging_ring_base),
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

    pub fn resetProducer(self: *const PcmStagingRing) void {
        self.ctrl.head_words = 0;
        self.ctrl.generation = 1;
        self.ctrl.stream_active = 0;
        self.ctrl.mic_capture_en = 0;
        self.ctrl.track_id = 0;
        self.ctrl.magic = pcm_staging_magic;
        pcmBarrier();
    }

    pub fn beginTrack(
        self: *const PcmStagingRing,
        track_id: u32,
        sample_rate_hz: u32,
        bit_depth: u8,
        channels: u8,
    ) void {
        self.ctrl.magic = pcm_staging_magic;
        self.ctrl.track_id = track_id;
        self.ctrl.sample_rate_hz = if (sample_rate_hz > 0) sample_rate_hz else 48_000;
        self.ctrl.bit_depth = if (bit_depth > 0) bit_depth else 16;
        self.ctrl.channels = if (channels > 0) channels else 2;
        self.ctrl.head_words = self.ctrl.tail_words;
        self.ctrl.generation +%= 1;
        self.ctrl.stream_active = 1;
        pcmBarrier();
    }

    pub fn stopStream(self: *const PcmStagingRing) void {
        self.ctrl.stream_active = 0;
        pcmBarrier();
    }

    pub fn setMicCapture(self: *const PcmStagingRing, enabled: bool) void {
        self.ctrl.magic = pcm_staging_magic;
        self.ctrl.mic_capture_en = @intFromBool(enabled);
        pcmBarrier();
    }

    pub fn setFadeGainQ30(self: *const PcmStagingRing, gain_q30: i32) void {
        const clamped = std.math.clamp(gain_q30, 0, @as(i32, 1) << 30);
        self.ctrl.fade_atten_q30 = @intCast((@as(i32, 1) << 30) - clamped);
        pcmBarrier();
    }

    pub fn availableWords(self: *const PcmStagingRing) u32 {
        const used = self.ctrl.head_words -% self.ctrl.tail_words;
        return if (used > self.cap_words) 0 else used;
    }

    pub fn freeWords(self: *const PcmStagingRing) u32 {
        const used = self.availableWords();
        return self.cap_words -| used;
    }

    pub fn writeStereoFrame(self: *const PcmStagingRing, left: i32, right: i32) bool {
        if (self.freeWords() < 2 or self.cap_words < 2) return false;
        const mask = self.cap_words - 1;
        const h = self.ctrl.head_words;
        self.words[@intCast(h & mask)] = @bitCast(left);
        self.words[@intCast((h +% 1) & mask)] = @bitCast(right);
        pcmBarrier();
        self.ctrl.head_words = h +% 2;
        pcmBarrier();
        return true;
    }

    pub fn writePcmWords(self: *const PcmStagingRing, src: []const u32) usize {
        const avail = self.freeWords();
        const to_write: usize = @min(src.len, @as(usize, avail));
        if (to_write == 0 or self.cap_words == 0) return 0;
        const mask = self.cap_words - 1;
        const h = self.ctrl.head_words;
        for (0..to_write) |i| {
            self.words[@intCast((h +% @as(u32, @intCast(i))) & mask)] = src[i];
        }
        pcmBarrier();
        self.ctrl.head_words = h +% @as(u32, @intCast(to_write));
        pcmBarrier();
        return to_write;
    }

    pub fn readStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
        if (self.availableWords() < 2 or self.cap_words < 2) return null;
        pcmBarrier();
        const mask = self.cap_words - 1;
        const t = self.ctrl.tail_words;
        const l: i32 = @bitCast(self.words[@intCast(t & mask)]);
        const r: i32 = @bitCast(self.words[@intCast((t +% 1) & mask)]);
        pcmBarrier();
        self.ctrl.tail_words = t +% 2;
        pcmBarrier();
        return .{ l, r };
    }
};

/// Typed bridge translating `DapApp` state/commands to `fw_os_audio.AudioClient`.
pub fn AudioBridge(comptime AudioMod: type) type {
    return struct {
        pub fn mapRoute(route: dap_out.OutputRoute) AudioMod.OutputRoute {
            return switch (route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
        }

        pub fn mapAmpMode(mode: dap_out.AmpMode) AudioMod.AmpMode {
            return switch (mode) {
                .portable => .portable,
                .desktop => .desktop,
            };
        }

        pub fn mapEqPreset(preset: dap_dsp.EqPreset) AudioMod.EqPreset {
            return switch (preset) {
                .flat => .flat,
                .bass_boost => .bass_boost,
                .vocal => .vocal,
                .classical => .classical,
                .jazz => .jazz,
                .rock => .rock,
                .reference, .electronic, .warm_tube, .custom => .custom,
            };
        }

        pub fn mapCrossfeed(mode: dap_dsp.CrossfeedMode) AudioMod.CrossfeedPreset {
            return switch (mode) {
                .off => .off,
                .subtle => .subtle,
                .medium => .meier,
                .strong => .strong,
            };
        }

        pub fn mapLoudness(mode: dap_dsp.LoudnessNorm) AudioMod.LoudnessNormMode {
            return switch (mode) {
                .off => .off,
                .replaygain_track => .track,
                .replaygain_album => .album,
                .ebu_r128 => .ebu_r128,
            };
        }

        pub fn mapRepeat(mode: dap_app.RepeatMode) AudioMod.RepeatMode {
            return switch (mode) {
                .off => .off,
                .one => .one,
                .all => .all,
            };
        }

        /// Dispatches the most recent `DapApp.last_command` to `fw_os_audio.AudioClient`.
        pub fn flushCommand(app: *const dap_app.DapApp, client: *AudioMod.AudioClient) !void {
            switch (app.last_command.kind) {
                .none => {},
                .play_track => {
                    if (@hasDecl(AudioMod.AudioClient, "playTrack")) {
                        _ = try client.playTrack(app.last_command.track_id, app.last_command.position_ms);
                    } else {
                        if (app.last_command.position_ms > 0) {
                            _ = try client.seekMs(app.last_command.position_ms);
                        }
                        _ = try client.play();
                    }
                },
                .resume_play => {
                    _ = try client.play();
                },
                .pause => {
                    _ = try client.pause();
                },
                .seek_ms => {
                    _ = try client.seekMs(app.last_command.position_ms);
                },
                .set_volume_half_db => {
                    const atten: i16 = -@as(i16, app.dsp_state.volume.attenuationHalfDb());
                    _ = try client.setVolumeHalfDb(atten);
                    _ = try client.setMuted(app.dsp_state.volume.muted);
                },
                .set_output_route => {
                    _ = try client.setOutputRoute(mapRoute(app.last_command.route));
                },
                .set_amp_mode => {
                    _ = try client.setAmpMode(mapAmpMode(app.last_command.amp_mode));
                },
                .sync_dsp => {
                    _ = try client.setEq(
                        app.dsp_state.eq_enabled,
                        mapEqPreset(app.dsp_state.preset),
                        app.dsp_state.bands_half_db,
                    );
                    _ = try client.setCrossfeed(
                        app.dsp_state.crossfeed != .off,
                        mapCrossfeed(app.dsp_state.crossfeed),
                    );
                    _ = try client.setLoudnessNorm(
                        mapLoudness(app.dsp_state.loudness),
                        @as(i16, app.dsp_state.preamp_half_db) * 5,
                    );
                },
            }
        }

        /// Pulls live `fw_os_audio.AudioStatus` back into `DapApp` playback/lockout state.
        pub fn syncFromStatus(app: *dap_app.DapApp, status: AudioMod.AudioStatus) void {
            app.playback = switch (status.state) {
                .playing => .playing,
                .paused => .paused,
                else => .stopped,
            };
            app.position_ms = status.position_ms;
            if (status.duration_ms > 0) app.duration_ms = status.duration_ms;
            app.out_ctrl.route = switch (status.route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
            app.out_ctrl.amp_mode = switch (status.amp_mode) {
                .portable => .portable,
                .desktop => .desktop,
            };
            app.out_ctrl.active_lockout = switch (status.desktop_lockout_reason) {
                .none => .none,
                .se_headphone_connected => .se_headphone_hv_blocked,
                .no_pd_power => .pd_contract_required,
                .thermal_limit => .thermal_hot_lockout,
            };
            if (@hasField(AudioMod.AudioStatus, "volume_half_db")) {
                const clamped_atten: i16 = std.math.clamp(-status.volume_half_db, 0, dap_dsp.VolumeControl.max_step);
                app.dsp_state.volume.step = dap_dsp.VolumeControl.max_step -| @as(u8, @intCast(clamped_atten));
            }
            if (@hasField(AudioMod.AudioStatus, "muted")) {
                app.dsp_state.volume.muted = status.muted;
            }
            if (@hasField(AudioMod.AudioStatus, "underrun_count")) {
                app.out_ctrl.signal.underrun_count = status.underrun_count;
            }
            if (@hasField(AudioMod.AudioStatus, "active_faults")) {
                app.out_ctrl.signal.dc_fault_count = status.active_faults;
            }
        }
    };
}

/// Typed bridge syncing `fw_drv_power` (`tps25751s.Contract` + `tmp1075.ThermalTier`)
/// directly into `DapApp`'s output safety environment.
pub fn PowerThermalBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn applyTelemetry(
            app: *dap_app.DapApp,
            contract: PowerDrv.tps25751s.Contract,
            tier: PowerDrv.tmp1075.ThermalTier,
            board_temp_dc: ?i16,
        ) void {
            const mapped_tier: dap_out.ThermalTier = switch (tier) {
                .normal => .normal,
                .warm_throttle => .warm_throttle,
                .hot_disable_desktop_amp => .hot_disable_desktop_amp,
                .critical_shutdown => .critical_shutdown,
            };
            var env = app.out_ctrl.env;
            env.pd_desktop_capable = contract.desktop_amp_capable;
            env.pd_watts = @intCast(@min(contract.power_mw / 1000, 240));
            env.thermal_tier = mapped_tier;
            env.board_temp_dc = board_temp_dc;
            app.handleAction(.{ .update_environment = env });
        }
    };
}

const StubAudioMod = struct {
    pub const OutputRoute = enum(u8) { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
    pub const AmpMode = enum(u8) { portable, desktop };
    pub const EqPreset = enum(u8) { flat, bass_boost, vocal, classical, jazz, rock, custom };
    pub const CrossfeedPreset = enum(u8) { off, subtle, meier, bauer, strong };
    pub const LoudnessNormMode = enum(u8) { off, track, album, ebu_r128 };
    pub const RepeatMode = enum(u8) { off, one, all };
    pub const PlaybackState = enum(u8) { stopped, playing, paused, buffering, faulted };
    pub const DesktopLockout = enum(u8) { none, se_headphone_connected, no_pd_power, thermal_limit };
    pub const AudioStatus = struct {
        state: PlaybackState = .stopped,
        position_ms: u32 = 0,
        duration_ms: u32 = 0,
        route: OutputRoute = .se_3_5mm,
        amp_mode: AmpMode = .portable,
        desktop_lockout_reason: DesktopLockout = .none,
    };
    pub const AudioClient = struct {
        play_calls: u32 = 0,
        pause_calls: u32 = 0,
        last_seek_ms: u32 = 0,
        last_vol_half_db: i16 = 0,
        last_route: OutputRoute = .se_3_5mm,
        last_amp: AmpMode = .portable,
        eq_synced: bool = false,
        pub fn play(self: *AudioClient) !u32 {
            self.play_calls += 1;
            return self.play_calls;
        }
        pub fn pause(self: *AudioClient) !u32 {
            self.pause_calls += 1;
            return self.pause_calls;
        }
        pub fn seekMs(self: *AudioClient, pos: u32) !u32 {
            self.last_seek_ms = pos;
            return 1;
        }
        pub fn setVolumeHalfDb(self: *AudioClient, v: i16) !u32 {
            self.last_vol_half_db = v;
            return 1;
        }
        pub fn setMuted(_: *AudioClient, _: bool) !u32 {
            return 1;
        }
        pub fn setOutputRoute(self: *AudioClient, r: OutputRoute) !u32 {
            self.last_route = r;
            return 1;
        }
        pub fn setAmpMode(self: *AudioClient, m: AmpMode) !u32 {
            self.last_amp = m;
            return 1;
        }
        pub fn setEq(self: *AudioClient, _: bool, _: EqPreset, _: [10]i8) !u32 {
            self.eq_synced = true;
            return 1;
        }
        pub fn setCrossfeed(_: *AudioClient, _: bool, _: CrossfeedPreset) !u32 {
            return 1;
        }
        pub fn setLoudnessNorm(_: *AudioClient, _: LoudnessNormMode, _: i16) !u32 {
            return 1;
        }
    };
};

test "dap audio bridge flushes commands and syncs daemon status and lockouts" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "Aja", .artist = "Steely Dan", .album = "Aja", .duration_ms = 300_000 });
    var client = StubAudioMod.AudioClient{};
    const Bridge = AudioBridge(StubAudioMod);

    dap.handleAction(.{ .play_track_id = 1 });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expectEqual(@as(u32, 1), client.play_calls);

    dap.handleAction(.{ .seek_to_ms = 42_000 });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expectEqual(@as(u32, 42_000), client.last_seek_ms);

    dap.handleAction(.{ .apply_eq_preset = .warm_tube });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expect(client.eq_synced);

    Bridge.syncFromStatus(&dap, .{
        .state = .paused,
        .position_ms = 88_000,
        .duration_ms = 300_000,
        .route = .bal_4_4mm,
        .amp_mode = .portable,
        .desktop_lockout_reason = .thermal_limit,
    });
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);
    try std.testing.expectEqual(@as(u32, 88_000), dap.position_ms);
    try std.testing.expectEqual(dap_out.LockoutReason.thermal_hot_lockout, dap.out_ctrl.active_lockout);
}

test "dap PowerThermalBridge preserves jack/BT/USB attachment flags and clamps extreme PD wattage" {
    const FakePowerDrv = struct {
        pub const tps25751s = struct {
            pub const Contract = struct {
                desktop_amp_capable: bool = false,
                power_mw: u32 = 0,
            };
        };
        pub const tmp1075 = struct {
            pub const ThermalTier = enum(u8) {
                normal,
                warm_throttle,
                hot_disable_desktop_amp,
                critical_shutdown,
            };
        };
    };

    var dap = dap_app.DapApp.init();
    dap.out_ctrl.env.bt_connected = true;
    dap.out_ctrl.env.usb_host_attached = true;
    dap.out_ctrl.env.bal_jack_inserted = true;

    const Bridge = PowerThermalBridge(FakePowerDrv);
    Bridge.applyTelemetry(&dap, .{ .desktop_amp_capable = true, .power_mw = 999_999 }, .normal, 310);
    try std.testing.expectEqual(@as(?u16, 240), dap.out_ctrl.env.pd_watts);
    try std.testing.expectEqual(@as(?i16, 310), dap.out_ctrl.env.board_temp_dc);
    try std.testing.expect(dap.out_ctrl.env.bt_connected);
    try std.testing.expect(dap.out_ctrl.env.usb_host_attached);
    try std.testing.expect(dap.out_ctrl.env.bal_jack_inserted);

    // Thermal critical via bridge demotes desktop amp and preserves attachment flags.
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    try std.testing.expectEqual(dap_out.AmpMode.desktop, dap.out_ctrl.amp_mode);
    Bridge.applyTelemetry(&dap, .{ .desktop_amp_capable = true, .power_mw = 45_000 }, .critical_shutdown, 700);
    try std.testing.expectEqual(dap_out.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    try std.testing.expect(dap.out_ctrl.env.bal_jack_inserted);
}

test "AudioSignalMirrorBridge syncs honest idle nulls, live SNR/clock/faults, BT preservation, and mic VU" {
    var dap = dap_app.DapApp.init();
    dap.out_ctrl.signal.bt_rssi_dbm = -55;
    dap.out_ctrl.signal.bt_snr_db = 28;
    dap.out_ctrl.signal.bt_bitrate_kbps = 990;

    // Invalid magic is ignored without clobbering state.
    const bad = AudioSignalIpcMirror{ .magic = 0xDEAD_BEEF, .flags = AudioSignalFlags.valid };
    try std.testing.expect(!AudioSignalMirrorBridge.syncFromMirror(&dap, bad, 10));

    // Valid idle mirror keeps all measured metrics honestly null while preserving BT telemetry.
    const idle_m = AudioSignalIpcMirror{ .seq = 1, .flags = AudioSignalFlags.valid };
    try std.testing.expect(AudioSignalMirrorBridge.syncFromMirror(&dap, idle_m, 10));
    try std.testing.expectEqual(@as(?i16, null), dap.out_ctrl.signal.rms_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, null), dap.out_ctrl.signal.peak_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, null), dap.out_ctrl.signal.noise_floor_dbfs_dc);
    try std.testing.expectEqual(@as(?u16, null), dap.out_ctrl.signal.snr_db_dc);
    try std.testing.expectEqual(@as(?bool, null), dap.out_ctrl.signal.clock_locked);
    try std.testing.expectEqual(@as(?i8, -55), dap.out_ctrl.signal.bt_rssi_dbm);

    // Live PCM + mic RX mirror populates out_ctrl.signal and recorder peak VU.
    dap.recorder.attachBackend(true);
    dap.handleAction(.recorder_start);
    const live_m = AudioSignalIpcMirror{
        .seq = 2,
        .rms_dbfs_dc = -31,
        .peak_dbfs_dc = -1,
        .noise_floor_dbfs_dc = -1260,
        .snr_db_dc = 1229,
        .mic_peak_dbfs_dc = -142,
        .flags = AudioSignalFlags.valid | AudioSignalFlags.clock_locked_valid | AudioSignalFlags.clock_locked | AudioSignalFlags.mic_rx_active,
        .underrun_count = 2,
        .dc_fault_count = 1,
        .tx_frames = 512,
    };
    try std.testing.expect(AudioSignalMirrorBridge.syncFromMirror(&dap, live_m, 20));
    try std.testing.expectEqual(@as(?i16, -31), dap.out_ctrl.signal.rms_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, -1), dap.out_ctrl.signal.peak_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, -1260), dap.out_ctrl.signal.noise_floor_dbfs_dc);
    try std.testing.expectEqual(@as(?u16, 1229), dap.out_ctrl.signal.snr_db_dc);
    try std.testing.expectEqual(@as(?bool, true), dap.out_ctrl.signal.clock_locked);
    try std.testing.expectEqual(@as(u32, 2), dap.out_ctrl.signal.underrun_count);
    try std.testing.expectEqual(@as(u32, 1), dap.out_ctrl.signal.dc_fault_count);
    try std.testing.expectEqual(@as(?i8, -55), dap.out_ctrl.signal.bt_rssi_dbm);
    try std.testing.expectEqual(@as(?i16, -142), dap.recorder.peak_dbfs_tenths);
    try std.testing.expectEqual(@as(u32, 20), dap.recorder.elapsed_ms);
}

test "PcmStagingRing transfers stereo PCM frames with wraparound and generation resets" {
    var ctrl: PcmStagingCtrl = .{};
    var buf: [16]u32 = @splat(0);
    const ring = PcmStagingRing.fromSlice(&ctrl, &buf);
    ring.resetProducer();
    ring.beginTrack(7, 48_000, 16, 2);
    try std.testing.expectEqual(@as(u8, 1), ctrl.stream_active);
    try std.testing.expectEqual(@as(u32, 7), ctrl.track_id);

    // Write & read 12 stereo frames across 16-word (8-frame) wraparound boundary.
    var i: i32 = 0;
    while (i < 12) : (i += 1) {
        try std.testing.expect(ring.writeStereoFrame(i * 1000, -i * 1000));
        const fr = ring.readStereoFrame() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(i * 1000, fr[0]);
        try std.testing.expectEqual(-i * 1000, fr[1]);
    }
    try std.testing.expectEqual(@as(?[2]i32, null), ring.readStereoFrame());
    ring.setMicCapture(true);
    try std.testing.expectEqual(@as(u8, 1), ctrl.mic_capture_en);
    ring.stopStream();
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);
}
