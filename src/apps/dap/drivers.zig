//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_os_audio` & `fw_os.Services` driver bridge for the //! DAP app. Zero mocks in production code: binds directly via
//! comptime types to `fw_os_audio.AudioClient`, `fw_os_audio.protocol`, and
//! `fw_os.Services` (audio, power, thermal).

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");
const ipc_layout = board.ipc_layout;
const audio_dsp_pro = board.audio_dsp_pro;
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_out = @import("output.zig");

pub const audio_signal_mirror_magic = ipc_layout.audio_signal_mirror_magic;
pub const audio_signal_mirror_offset = ipc_layout.audio_signal_mirror_offset;
pub const audio_signal_mirror_addr = ipc_layout.audio_signal_mirror_addr;
pub const unmeasured_i16 = ipc_layout.unmeasured_i16;
pub const unmeasured_u16 = ipc_layout.unmeasured_u16;
pub const AudioSignalFlags = ipc_layout.AudioSignalFlags;
pub const AudioSignalIpcMirror = ipc_layout.AudioSignalIpcMirror;

/// CPU0 bridge reading CPU1's `AudioSignalIpcMirror` (`0x2218_00A0`) into
/// `DapApp.out_ctrl.signal` and live mic VU in `DAP -> REC`.
pub const AudioSignalMirrorBridge = struct {
    pub const max_seqlock_retries: usize = 8;

    fn readSeqlock(
        ctx: *const anyopaque,
        readWord: *const fn (*const anyopaque, usize) u32,
    ) AudioSignalIpcMirror {
        const invalid: AudioSignalIpcMirror = .{ .magic = 0, .seq = 0, .flags = 0 };
        for (0..max_seqlock_retries) |_| {
            const seq1 = readWord(ctx, 1);
            if (seq1 == 0 or (seq1 & 1) != 0) continue;
            pcmBarrier();
            var words: [8]u32 = undefined;
            words[0] = readWord(ctx, 0);
            if (words[0] != audio_signal_mirror_magic) return invalid;
            words[1] = seq1;
            for (2..8) |i| {
                words[i] = readWord(ctx, i);
            }
            pcmBarrier();
            const seq2 = readWord(ctx, 1);
            if (seq1 == seq2) {
                return @as(*const AudioSignalIpcMirror, @ptrCast(@alignCast(&words))).*;
            }
        }
        return invalid;
    }

    pub fn readHardware(base_addr: usize) AudioSignalIpcMirror {
        if (base_addr == 0) return .{ .magic = 0, .seq = 0, .flags = 0 };
        const H = struct {
            fn readWord(ctx: *const anyopaque, idx: usize) u32 {
                const addr: *const usize = @ptrCast(@alignCast(ctx));
                const p: *const volatile u32 = @ptrFromInt(addr.* + idx * 4);
                return p.*;
            }
        };
        return readSeqlock(@ptrCast(&base_addr), H.readWord);
    }

    pub fn toSignalTelemetry(
        mirror: AudioSignalIpcMirror,
        prev: dap_out.AudioSignalTelemetry,
    ) dap_out.AudioSignalTelemetry {
        return .{
            .rms_dbfs_dc = if (mirror.rms_dbfs_dc == unmeasured_i16) null else mirror.rms_dbfs_dc,
            .peak_dbfs_dc = if (mirror.peak_dbfs_dc == unmeasured_i16) null else mirror.peak_dbfs_dc,
            .noise_floor_dbfs_dc = if (mirror.noise_floor_dbfs_dc == unmeasured_i16) null else mirror.noise_floor_dbfs_dc,
            .snr_db_dc = if (mirror.snr_db_dc == unmeasured_u16) null else mirror.snr_db_dc,
            .clock_locked = mirror.clockLocked(),
            .underrun_count = mirror.underrun_count,
            .dc_fault_count = mirror.dc_fault_count,
            .bt_rssi_dbm = prev.bt_rssi_dbm,
            .bt_snr_db = prev.bt_snr_db,
            .bt_bitrate_kbps = prev.bt_bitrate_kbps,
            .bt_codec = prev.bt_codec,
            .bt_sample_rate_hz = prev.bt_sample_rate_hz,
            .bt_role = prev.bt_role,
            .bt_peer_name_buf = prev.bt_peer_name_buf,
            .bt_peer_name_len = prev.bt_peer_name_len,
        };
    }

    /// Mirrors live measured PCM telemetry and RX mic VU into `DapApp`.
    /// Returns `true` when `mirror` had a valid magic header.
    pub fn syncFromMirror(
        app: *dap_app.DapApp,
        mirror: AudioSignalIpcMirror,
        recorder_dt_ms: u32,
    ) bool {
        if (!mirror.isValid()) return false;
        const next_sig = toSignalTelemetry(mirror, app.out_ctrl.signal);
        const non_meter_changed = (app.out_ctrl.signal.clock_locked != next_sig.clock_locked) or
            (app.out_ctrl.signal.underrun_count != next_sig.underrun_count) or
            (app.out_ctrl.signal.dc_fault_count != next_sig.dc_fault_count);
        const meter_changed = (app.out_ctrl.signal.rms_dbfs_dc != next_sig.rms_dbfs_dc) or
            (app.out_ctrl.signal.peak_dbfs_dc != next_sig.peak_dbfs_dc) or
            (app.out_ctrl.signal.snr_db_dc != next_sig.snr_db_dc);
        app.out_ctrl.signal = next_sig;
        const shows_meters = (app.screen == .output_amp) or (app.screen == .usb_dac and app.out_ctrl.desk_meters_enabled);
        app.meter_last_refresh_ms +|= recorder_dt_ms;
        if (non_meter_changed or (meter_changed and shows_meters and app.meter_last_refresh_ms >= 1000)) {
            app.dirty_refresh = .fast_du;
            app.meter_last_refresh_ms = 0;
        }
        app.syncCpu1PlayedFrames(mirror.tx_frames);
        if (mirror.micPeakDbfsDc()) |pk| {
            if (app.recorder.backend_attached and (app.recorder.state == .recording or app.screen == .recorder or app.screen == .usb_dac)) {
                app.feedRecorderPeak(recorder_dt_ms, pk);
            }
        }
        return true;
    }
};

pub const pcm_staging_magic = ipc_layout.pcm_staging_magic;
pub const pcm_staging_ring_base = ipc_layout.pcm_staging_ring_base;
pub const pcm_staging_ring_words = ipc_layout.pcm_staging_ring_words;
pub const pcm_staging_ring_mask = ipc_layout.pcm_staging_ring_mask;
pub const pcm_staging_ctrl_addr = ipc_layout.pcm_staging_ctrl_addr;
pub const PcmStagingCtrl = ipc_layout.PcmStagingCtrl;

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
        self.beginTrackWithFormat(track_id, sample_rate_hz, bit_depth, channels, 0, 0, 100);
    }

    pub fn beginTrackWithFormat(
        self: *const PcmStagingRing,
        track_id: u32,
        sample_rate_hz: u32,
        bit_depth: u8,
        channels: u8,
        audio_format: u8,
        dsd_rate_code: u8,
        speed_pct: u8,
    ) void {
        self.ctrl.stream_active = 0;
        pcmBarrier();
        self.ctrl.magic = pcm_staging_magic;
        self.ctrl.track_id = track_id;
        self.ctrl.sample_rate_hz = if (sample_rate_hz > 0) sample_rate_hz else 48_000;
        self.ctrl.bit_depth = if (bit_depth > 0) bit_depth else 16;
        self.ctrl.channels = if (channels > 0) channels else 2;
        self.ctrl.audio_format = audio_format;
        self.ctrl.dsd_rate_code = dsd_rate_code;
        self.ctrl.speed_q8 = if (speed_pct == 0) 100 else speed_pct;
        pcmBarrier();
        self.ctrl.generation +%= 1;
        pcmBarrier();
        self.ctrl.stream_active = 1;
        pcmBarrier();
    }

    /// Pop-free seek transition (RA8FW-2365): signals CPU1 5 ms raised-cosine
    /// fade-out/fade-in without tearing down `stream_active` or bumping `generation`.
    pub fn seekTrack(
        self: *const PcmStagingRing,
        track_id: u32,
        sample_rate_hz: u32,
        bit_depth: u8,
        channels: u8,
    ) void {
        const eff_sr: u32 = if (sample_rate_hz > 0) sample_rate_hz else 48_000;
        const eff_bps: u8 = if (bit_depth > 0) bit_depth else 16;
        const eff_ch: u8 = if (channels > 0) channels else 2;
        if (self.ctrl.magic == pcm_staging_magic and
            self.ctrl.sample_rate_hz == eff_sr and
            self.ctrl.bit_depth == eff_bps and
            self.ctrl.channels == eff_ch)
        {
            self.ctrl.track_id = track_id;
            self.ctrl.seek_fade_seq +%= 1;
            self.ctrl.stream_active = 1;
            pcmBarrier();
            return;
        }
        self.beginTrack(track_id, eff_sr, eff_bps, eff_ch);
    }

    /// Seamless format-matched gapless handoff: updates `track_id` in place without
    /// tearing down `stream_active` or bumping `generation` when sample rate, bit depth,
    /// and channel count match. Falls back to `beginTrack` on format change or stopped ring.
    pub fn beginTrackGapless(
        self: *const PcmStagingRing,
        track_id: u32,
        sample_rate_hz: u32,
        bit_depth: u8,
        channels: u8,
    ) bool {
        const eff_sr: u32 = if (sample_rate_hz > 0) sample_rate_hz else 48_000;
        const eff_bps: u8 = if (bit_depth > 0) bit_depth else 16;
        const eff_ch: u8 = if (channels > 0) channels else 2;
        if (self.ctrl.magic == pcm_staging_magic and
            self.ctrl.stream_active != 0 and
            self.ctrl.sample_rate_hz == eff_sr and
            self.ctrl.bit_depth == eff_bps and
            self.ctrl.channels == eff_ch)
        {
            self.ctrl.track_id = track_id;
            pcmBarrier();
            return true;
        }
        self.beginTrack(track_id, eff_sr, eff_bps, eff_ch);
        return false;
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

    pub fn peekStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
        if (self.availableWords() < 2 or self.cap_words < 2) return null;
        pcmBarrier();
        const mask = self.cap_words - 1;
        const t = self.ctrl.tail_words;
        const l: i32 = @bitCast(self.words[@intCast(t & mask)]);
        const r: i32 = @bitCast(self.words[@intCast((t +% 1) & mask)]);
        return .{ l, r };
    }

    pub fn consumeStereoFrame(self: *const PcmStagingRing) void {
        pcmBarrier();
        self.ctrl.tail_words +%= 2;
        pcmBarrier();
    }

    pub fn readStereoFrame(self: *const PcmStagingRing) ?[2]i32 {
        const fr = self.peekStereoFrame() orelse return null;
        self.consumeStereoFrame();
        return fr;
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

        pub fn mapHardwareDacFilter(preset: dap_dsp.DacFilterPreset) audio_dsp_pro.DacFilterPreset {
            return switch (preset) {
                .minimum_phase => .minimum_phase,
                .linear_phase_fast_apodizing => .linear_phase_fast_apodizing,
                .linear_phase_fast => .linear_phase_fast,
                .linear_phase_fast_low_ripple => .linear_phase_fast_low_ripple,
                .linear_phase_slow => .linear_phase_slow,
                .minimum_phase_fast => .minimum_phase_fast,
                .minimum_phase_slow => .minimum_phase_slow,
                .minimum_phase_slow_low_dispersion => .minimum_phase_slow_low_dispersion,
            };
        }

        pub fn buildExtIpc(app: *const dap_app.DapApp) audio_dsp_pro.AudioDspExtIpc {
            const thd = app.dsp_state.thd_comp.toHardware();
            var ext = audio_dsp_pro.AudioDspExtIpc{
                .eq_preamp_tenth_db = @as(i16, app.dsp_state.preamp_half_db) * 5,
                .eq_peq_override = @intFromBool(app.dsp_state.peq_active),
                .dac_filter = @backingInt(mapHardwareDacFilter(app.dsp_state.dac_filter)),
                .thd_enabled = @intFromBool(thd.enabled),
                .mic_muted = @intFromBool(app.recorder.muted),
                .mic_active = @intFromBool(app.recorder.isMicSessionActive()),
                .balance_half_db = app.dsp_state.balance_half_db,
                .mono_downmix = @intFromBool(app.dsp_state.mono_downmix),
                .thd_c2_ch1 = thd.c2_ch1,
                .thd_c2_ch2 = thd.c2_ch2,
                .thd_c3_ch1 = thd.c3_ch1,
                .thd_c3_ch2 = thd.c3_ch2,
                .rg_preamp_tenth_db = @as(i16, app.dsp_state.replaygain_preamp_half_db) * 5,
                .rg_track_id = if (app.currentTrack()) |t| t.id else 0,
            };
            const rg_tags = if (app.currentTrack()) |t| t.replay_gain else app.dsp_state.active_replay_gain;
            ext.setReplayGainTags(rg_tags, app.dsp_state.replaygain_prevent_clipping);
            for (0..audio_dsp_pro.eq_band_count) |i| {
                const sp = app.dsp_state.peq_specs[i];
                ext.peq_freq_hz[i] = @intCast(@min(sp.freq_hz, std.math.maxInt(u16)));
                ext.peq_q_milli[i] = sp.q_milli;
                ext.peq_gain_tenth_db[i] = sp.gain_tenth_db;
                ext.peq_kind[i] = @backingInt(sp.kind);
            }
            return ext;
        }

        pub fn publishExtState(app: *const dap_app.DapApp, dst: *volatile audio_dsp_pro.AudioDspExtIpc) void {
            audio_dsp_pro.publishAudioDspExt(dst, buildExtIpc(app));
        }

        pub fn flushOneCommand(app: *const dap_app.DapApp, cmd: dap_app.DaemonCommand, client: *AudioMod.AudioClient) !void {
            switch (cmd.kind) {
                .none => {},
                .play_track => {
                    publishExtState(app, audio_dsp_pro.audioDspExtPtr());
                    if (@hasDecl(AudioMod.AudioClient, "playTrack")) {
                        _ = try client.playTrack(cmd.track_id, cmd.position_ms);
                    } else {
                        if (cmd.position_ms > 0) {
                            _ = try client.seekMs(cmd.position_ms);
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
                    _ = try client.seekMs(cmd.position_ms);
                },
                .set_volume_half_db => {
                    const atten: i16 = -@as(i16, dap_dsp.VolumeControl.max_step -| app.dsp_state.volume.step);
                    _ = try client.setMuted(app.dsp_state.volume.muted);
                    _ = try client.setVolumeHalfDb(atten);
                },
                .set_output_route => {
                    _ = try client.setOutputRoute(mapRoute(cmd.route));
                },
                .set_amp_mode => {
                    _ = try client.setAmpMode(mapAmpMode(cmd.amp_mode));
                },
                .sync_dsp => {
                    publishExtState(app, audio_dsp_pro.audioDspExtPtr());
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
                        @as(i16, app.dsp_state.replaygain_preamp_half_db) * 5,
                    );
                },
            }
        }

        /// Dispatches the most recent `DapApp.last_command` to `fw_os_audio.AudioClient`.
        pub fn flushCommand(app: *const dap_app.DapApp, client: *AudioMod.AudioClient) !void {
            return flushOneCommand(app, app.last_command, client);
        }

        /// Drains all queued FIFO commands from `DapApp.cmd_queue` without dropping route/mute/DSP commands (RA8FW-2366).
        pub fn flushAllCommands(app: *dap_app.DapApp, client: *AudioMod.AudioClient) !usize {
            var flushed: usize = 0;
            while (app.peekCommand()) |cmd| {
                try flushOneCommand(app, cmd, client);
                _ = app.popCommand();
                flushed += 1;
            }
            if (flushed == 0 and app.last_command.kind != .none) {
                try flushOneCommand(app, app.last_command, client);
                app.last_command.kind = .none;
                flushed = 1;
            }
            return flushed;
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
    const idle_m = AudioSignalIpcMirror{ .seq = 2, .flags = AudioSignalFlags.valid };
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
        .seq = 4,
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

test "PcmStagingRing beginTrack never regresses head_words behind tail_words and supports peek-before-pop" {
    var ctrl: PcmStagingCtrl = .{};
    var buf: [16]u32 = @splat(0);
    const ring = PcmStagingRing.fromSlice(&ctrl, &buf);
    ring.resetProducer();
    ring.beginTrack(1, 48_000, 16, 2);
    const gen1 = ctrl.generation;

    // Stage 3 frames; simulate consumer reading 1 frame while 2 remain queued.
    try std.testing.expect(ring.writeStereoFrame(10, -10));
    try std.testing.expect(ring.writeStereoFrame(20, -20));
    try std.testing.expect(ring.writeStereoFrame(30, -30));
    const first = ring.peekStereoFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 10), first[0]);
    try std.testing.expectEqual(@as(u32, 0), ctrl.tail_words);
    // Repeated peek returns the exact same unconsumed frame.
    const first_again = ring.peekStereoFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(first, first_again);
    ring.consumeStereoFrame();
    try std.testing.expectEqual(@as(u32, 2), ctrl.tail_words);

    // Switching tracks keeps head_words monotonic (>= tail_words) while incrementing generation.
    const head_before = ctrl.head_words;
    ring.beginTrack(2, 96_000, 24, 2);
    try std.testing.expectEqual(gen1 +% 1, ctrl.generation);
    try std.testing.expectEqual(head_before, ctrl.head_words);
    try std.testing.expectEqual(@as(u32, 96_000), ctrl.sample_rate_hz);
    try std.testing.expectEqual(@as(u8, 24), ctrl.bit_depth);
    try std.testing.expectEqual(@as(u32, 4), ring.availableWords());
    // Concurrent consumer advancing tail_words cannot make head_words wrap behind tail_words.
    ring.consumeStereoFrame();
    try std.testing.expectEqual(@as(u32, 2), ring.availableWords());
    try std.testing.expect(ring.writeStereoFrame(400, -400));
    try std.testing.expectEqual(@as(u32, 4), ring.availableWords());
}

test "AudioSignalMirrorBridge seqlock validates even seq, retries torn reads, and rejects odd/zero" {
    var mem: AudioSignalIpcMirror = .{
        .magic = audio_signal_mirror_magic,
        .seq = 0,
        .rms_dbfs_dc = -45,
        .peak_dbfs_dc = -3,
        .flags = AudioSignalFlags.valid,
        .tx_frames = 128,
    };
    // seq == 0 (uninitialized) is rejected.
    try std.testing.expect(!AudioSignalMirrorBridge.readHardware(@intFromPtr(&mem)).isValid());

    // Odd seq (write in progress) is rejected.
    mem.seq = 3;
    try std.testing.expect(!AudioSignalMirrorBridge.readHardware(@intFromPtr(&mem)).isValid());

    // Non-zero even seq with valid magic succeeds cleanly.
    mem.seq = 4;
    const ok_m = AudioSignalMirrorBridge.readHardware(@intFromPtr(&mem));
    try std.testing.expect(ok_m.isValid());
    try std.testing.expectEqual(@as(u32, 4), ok_m.seq);
    try std.testing.expectEqual(@as(i16, -45), ok_m.rms_dbfs_dc);
    try std.testing.expectEqual(@as(u32, 128), ok_m.tx_frames);

    // Wrong magic is rejected even with valid even seq.
    mem.magic = 0x1234_5678;
    try std.testing.expect(!AudioSignalMirrorBridge.readHardware(@intFromPtr(&mem)).isValid());

    // Simulated torn read on attempt 1 (seq1=2 -> seq2=4), odd on attempt 2 (seq1=5), coherent even on attempt 3 (seq1=seq2=6).
    const TornReader = struct {
        seq_reads: usize = 0,
        const seq_schedule = [_]u32{ 2, 4, 5, 6, 6 };

        fn readWord(ctx: *const anyopaque, idx: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(@constCast(ctx)));
            if (idx == 1) {
                const pos = @min(s.seq_reads, seq_schedule.len - 1);
                s.seq_reads += 1;
                return seq_schedule[pos];
            }
            const snap: AudioSignalIpcMirror = .{
                .magic = audio_signal_mirror_magic,
                .seq = 6,
                .rms_dbfs_dc = if (s.seq_reads <= 2) -999 else -18,
                .flags = AudioSignalFlags.valid,
                .dc_fault_count = 7,
            };
            const words: *const [8]u32 = @ptrCast(@alignCast(&snap));
            return words[idx];
        }
    };
    var torn: TornReader = .{};
    const recovered = AudioSignalMirrorBridge.readSeqlock(@ptrCast(&torn), TornReader.readWord);
    try std.testing.expect(recovered.isValid());
    try std.testing.expectEqual(@as(u32, 6), recovered.seq);
    try std.testing.expectEqual(@as(i16, -18), recovered.rms_dbfs_dc);
    try std.testing.expectEqual(@as(u32, 7), recovered.dc_fault_count);

    // Permanently torn reader returns invalid once retries are exhausted.
    const AlwaysTorn = struct {
        n: u32 = 2,
        fn readWord(ctx: *const anyopaque, idx: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(@constCast(ctx)));
            if (idx == 0) return audio_signal_mirror_magic;
            if (idx == 1) {
                const v = s.n;
                s.n +%= 2;
                return v;
            }
            return 0;
        }
    };
    var bad_torn: AlwaysTorn = .{};
    try std.testing.expect(!AudioSignalMirrorBridge.readSeqlock(@ptrCast(&bad_torn), AlwaysTorn.readWord).isValid());
}

test "AudioBridge syncFromStatus preserves dc_fault_count and flushCommand orders mute before volume" {
    const FaultStatusAudioMod = struct {
        pub const OutputRoute = StubAudioMod.OutputRoute;
        pub const AmpMode = StubAudioMod.AmpMode;
        pub const EqPreset = StubAudioMod.EqPreset;
        pub const CrossfeedPreset = StubAudioMod.CrossfeedPreset;
        pub const LoudnessNormMode = StubAudioMod.LoudnessNormMode;
        pub const RepeatMode = StubAudioMod.RepeatMode;
        pub const PlaybackState = StubAudioMod.PlaybackState;
        pub const DesktopLockout = StubAudioMod.DesktopLockout;
        pub const AudioStatus = struct {
            state: PlaybackState = .playing,
            position_ms: u32 = 0,
            duration_ms: u32 = 10_000,
            route: OutputRoute = .se_3_5mm,
            amp_mode: AmpMode = .portable,
            desktop_lockout_reason: DesktopLockout = .none,
            volume_half_db: i16 = -40,
            muted: bool = false,
            underrun_count: u32 = 3,
            active_faults: u16 = 0x00FF,
        };
        pub const AudioClient = struct {
            cached_vol: i16 = -40,
            last_vol_half_db: i16 = -40,
            last_muted: bool = false,
            pub fn play(_: *AudioClient) !u32 {
                return 1;
            }
            pub fn pause(_: *AudioClient) !u32 {
                return 1;
            }
            pub fn seekMs(_: *AudioClient, _: u32) !u32 {
                return 1;
            }
            pub fn setVolumeHalfDb(self: *AudioClient, v: i16) !u32 {
                self.last_vol_half_db = v;
                return 1;
            }
            pub fn setMuted(self: *AudioClient, m: bool) !u32 {
                // Mirrors fw_os_audio.AudioClient.setMuted re-sending cached_status.volume_half_db.
                self.last_vol_half_db = self.cached_vol;
                self.last_muted = m;
                return 1;
            }
            pub fn setOutputRoute(_: *AudioClient, _: OutputRoute) !u32 {
                return 1;
            }
            pub fn setAmpMode(_: *AudioClient, _: AmpMode) !u32 {
                return 1;
            }
            pub fn setEq(_: *AudioClient, _: bool, _: EqPreset, _: [10]i8) !u32 {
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

    var dap = dap_app.DapApp.init();
    dap.out_ctrl.signal.dc_fault_count = 4;
    const Bridge = AudioBridge(FaultStatusAudioMod);

    // active_faults bitmask must NOT clobber dc_fault_count.
    Bridge.syncFromStatus(&dap, .{ .active_faults = 0x00FF, .underrun_count = 9 });
    try std.testing.expectEqual(@as(u32, 4), dap.out_ctrl.signal.dc_fault_count);
    try std.testing.expectEqual(@as(u32, 9), dap.out_ctrl.signal.underrun_count);

    // flushCommand sends setMuted before setVolumeHalfDb so stale cached_vol does not overwrite new volume.
    var client: FaultStatusAudioMod.AudioClient = .{ .cached_vol = -40 };
    dap.handleAction(.{ .volume_up = 6 });
    const want_atten: i16 = -@as(i16, dap.dsp_state.volume.attenuationHalfDb());
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expectEqual(want_atten, client.last_vol_half_db);
    try std.testing.expect(!client.last_muted);
}

test "AudioBridge separates EQ headroom from ReplayGain preamp and publishes DAC filter/THD/RG/mic over IPC" {
    const MockClient = struct {
        pub const OutputRoute = dap_out.OutputRoute;
        pub const AmpMode = dap_out.AmpMode;
        pub const EqPreset = enum { flat, bass_boost, vocal, classical, jazz, rock, custom };
        pub const CrossfeedPreset = enum { off, subtle, meier, strong };
        pub const LoudnessNormMode = enum { off, track, album, ebu_r128 };
        pub const RepeatMode = dap_app.RepeatMode;
        pub const AudioStatus = struct {
            state: enum { stopped, playing, paused } = .stopped,
            position_ms: u32 = 0,
            duration_ms: u32 = 0,
            route: OutputRoute = .se_3_5mm,
            amp_mode: AmpMode = .portable,
            desktop_lockout_reason: enum { none, se_headphone_connected, no_pd_power, thermal_limit } = .none,
        };
        pub const AudioClient = struct {
            last_rg_preamp: i16 = 999,
            last_rg_mode: LoudnessNormMode = .off,
            pub fn play(_: *@This()) !void {}
            pub fn pause(_: *@This()) !void {}
            pub fn seekMs(_: *@This(), _: u32) !void {}
            pub fn setMuted(_: *@This(), _: bool) !void {}
            pub fn setVolumeHalfDb(_: *@This(), _: i16) !void {}
            pub fn setOutputRoute(_: *@This(), _: OutputRoute) !void {}
            pub fn setAmpMode(_: *@This(), _: AmpMode) !void {}
            pub fn setEq(_: *@This(), _: bool, _: EqPreset, _: [10]i8) !void {}
            pub fn setCrossfeed(_: *@This(), _: bool, _: CrossfeedPreset) !void {}
            pub fn setLoudnessNorm(self: *@This(), m: LoudnessNormMode, pre: i16) !void {
                self.last_rg_mode = m;
                self.last_rg_preamp = pre;
            }
        };
    };

    var app = dap_app.DapApp.init();
    try app.lib.addTrack(.{
        .id = 7,
        .title = "RG Track",
        .artist = "Artist",
        .album = "Album",
        .replay_gain = .{ .track_gain_centi_db = -625, .track_peak_q16 = 61_000 },
    });
    app.handleAction(.{ .play_track_id = 7 });
    app.handleAction(.{ .apply_eq_preset = .bass_boost }); // EQ headroom = -4.0 dB (-40 tenth-dB)
    app.handleAction(.{ .adjust_rg_preamp = 4 }); // RG preamp = +2.0 dB (+20 tenth-dB)
    app.handleAction(.{ .select_dac_filter = .minimum_phase_slow });
    app.handleAction(.{ .adjust_thd_c2 = 96 });
    app.handleAction(.{ .recorder_set_mute = true });

    var client = MockClient.AudioClient{};
    try AudioBridge(MockClient).flushCommand(&app, &client);
    // ReplayGain preamp MUST NOT be polluted by EQ headroom (-40)!
    try std.testing.expectEqual(@as(i16, 20), client.last_rg_preamp);

    const ext = audio_dsp_pro.readAudioDspExt(audio_dsp_pro.audioDspExtPtr()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i16, -40), ext.eq_preamp_tenth_db);
    try std.testing.expectEqual(@as(i16, 20), ext.rg_preamp_tenth_db);
    try std.testing.expectEqual(audio_dsp_pro.DacFilterPreset.minimum_phase_slow, ext.dacFilter());
    try std.testing.expectEqual(@as(i16, 96), ext.thdComp().c2_ch1);
    try std.testing.expectEqual(@as(u8, 1), ext.mic_muted);
    try std.testing.expectEqual(@as(?i16, -625), ext.replayGainTags().track_gain_centi_db);
}

test "PcmStagingRing.beginTrackGapless preserves stream_active and generation when format matches" {
    var ctrl: PcmStagingCtrl = .{};
    var buf: [64]u32 = @splat(0);
    const ring = PcmStagingRing.fromSlice(&ctrl, &buf);
    ring.beginTrack(10, 48_000, 24, 2);
    const gen_after_t1 = ctrl.generation;
    try std.testing.expect(ring.writeStereoFrame(1000, -1000));
    try std.testing.expect(ring.beginTrackGapless(11, 48_000, 24, 2));
    try std.testing.expectEqual(gen_after_t1, ctrl.generation);
    try std.testing.expectEqual(@as(u8, 1), ctrl.stream_active);
    try std.testing.expectEqual(@as(u32, 11), ctrl.track_id);
    try std.testing.expectEqual(@as(u32, 2), ring.availableWords());
    try std.testing.expect(!ring.beginTrackGapless(12, 96_000, 24, 2));
    try std.testing.expectEqual(gen_after_t1 +% 1, ctrl.generation);
    try std.testing.expectEqual(@as(u32, 96_000), ctrl.sample_rate_hz);
}

test "AudioBridge.flushAllCommands drains multi-slot ring and PcmStagingRing.seekTrack triggers seek_fade_seq (RA8FW-2365/2366)" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "Aja", .artist = "Steely Dan", .album = "Aja", .duration_ms = 300_000 });
    var client = StubAudioMod.AudioClient{};
    const Bridge = AudioBridge(StubAudioMod);

    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .volume_up = 2 });
    dap.handleAction(.{ .volume_up = 4 });
    dap.handleAction(.{ .apply_eq_preset = .jazz });
    const flushed = try Bridge.flushAllCommands(&dap, &client);
    try std.testing.expectEqual(@as(usize, 3), flushed);
    try std.testing.expectEqual(StubAudioMod.OutputRoute.bal_4_4mm, client.last_route);
    try std.testing.expect(client.eq_synced);
    try std.testing.expect(!dap.hasPendingCommands());

    var ctrl: PcmStagingCtrl = .{};
    var words: [64]u32 = @splat(0);
    const ring = PcmStagingRing.fromSlice(&ctrl, &words);
    ring.beginTrack(1, 48_000, 24, 2);
    const gen_before = ctrl.generation;
    const seq_before = ctrl.seek_fade_seq;
    ring.seekTrack(1, 48_000, 24, 2);
    try std.testing.expectEqual(gen_before, ctrl.generation);
    try std.testing.expectEqual(seq_before +% 1, ctrl.seek_fade_seq);
}
