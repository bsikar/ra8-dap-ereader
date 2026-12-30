//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! DAP application state machine and UI controller.
//! Coordinates Library browse, Now Playing (cover art hook, codec badge, seek,
//! gapless queue, 10-band EQ, crossfeed, loudness norm, 0.5 dB volume),
//! Output/Amp switcher with PD & thermal lockouts, and Mic Recorder stub.

const std = @import("std");
const library = @import("library.zig");
const dsp = @import("dsp.zig");
const output = @import("output.zig");
const queue_ops = @import("queue_ops.zig");
pub const max_queue_len: usize = 1024;
pub const Screen = enum(u8) {
    library,
    now_playing,
    eq_editor,
    output_amp,
    recorder,
};
pub const TrackModal = enum(u8) { none, action_sheet, track_info };
pub const SafetyConfirmModal = output.SafetyConfirmModal;
pub const PlaybackState = enum(u8) { stopped, playing, paused };
pub const RepeatMode = enum(u8) {
    off,
    all,
    one,
    pub fn next(self: RepeatMode) RepeatMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 3));
    }
};
pub const GaplessStatus = enum(u8) {
    disabled,
    idle,
    preloading_next,
    armed,
    transitioned,
    pub fn label(self: GaplessStatus) []const u8 {
        return switch (self) {
            .disabled => "Gapless Off",
            .idle => "Gapless Ready",
            .preloading_next => "Preloading Next",
            .armed => "Gapless Armed",
            .transitioned => "Gapless Seamless",
        };
    }
};
pub const RefreshHint = enum(u8) { none, fast_du, quality_gc16 };
pub const CoverArtHook = struct {
    track_id: u32 = 0,
    available: bool = false,
    requested: bool = false,
    decoded_generation: u32 = 0,
    width_px: u16 = 420,
    height_px: u16 = 420,
};
pub const DaemonCommandKind = enum(u8) {
    none,
    play_track,
    pause,
    resume_play,
    seek_ms,
    set_volume_half_db,
    set_output_route,
    set_amp_mode,
    sync_dsp,
};
pub const DaemonCommand = struct {
    kind: DaemonCommandKind = .none,
    track_id: u32 = 0,
    position_ms: u32 = 0,
    volume_step: u8 = 0,
    route: output.OutputRoute = .se_3_5mm,
    amp_mode: output.AmpMode = .portable,
};
pub const TrackLoadError = error{ LoaderUnavailable, SdNotMounted, TrackNotFound, UnsupportedFormat, BufferTooSmall, IoFailed };
/// Metadata & PCM bounds returned by `TrackLoaderHook.load_track_fn` for `/MUSIC/*.WAV`.
pub const LoadedTrackInfo = struct {
    track_id: u32 = 0,
    codec: ?library.Codec = null,
    sample_rate_hz: u32 = 0,
    channels: u8 = 0,
    bits_per_sample: u8 = 0,
    duration_ms: u32 = 0,
    total_bytes: usize = 0,
    pcm_data_offset: usize = 0,
    pcm_data_len: usize = 0,
};
/// Zero-heap SD track loader / chunk streamer hook bound by `hw_services.zig`.
pub const TrackLoaderHook = struct {
    ctx: ?*anyopaque = null,
    load_track_fn: *const fn (ctx: ?*anyopaque, track: *const library.TrackMeta, start_ms: u32) TrackLoadError!LoadedTrackInfo,
    stream_chunk_fn: ?*const fn (ctx: ?*anyopaque, track_id: u32, byte_offset: usize, dst: []u8) TrackLoadError!usize = null,
    on_seek_fn: ?*const fn (ctx: ?*anyopaque, track_id: u32, position_ms: u32) void = null,
};
pub const Action = union(enum) {
    open_screen: Screen,
    back,
    select_browse_tab: library.BrowseTab,
    next_browse_tab,
    prev_browse_tab,
    play_track_id: u32,
    play_artist: []const u8,
    play_album: []const u8,
    play_folder: []const u8,
    play_cue_sheet: u16,
    play_playlist: u16,
    open_track_action_sheet: u32,
    dismiss_track_modal,
    track_action_play_now,
    track_action_play_next,
    track_action_add_to_queue,
    track_action_info,
    toggle_play_pause,
    next_track,
    prev_track,
    seek_to_ms: u32,
    seek_relative_ms: i32,
    toggle_gapless,
    cycle_repeat,
    toggle_shuffle,
    volume_up: u8,
    volume_down: u8,
    toggle_mute,
    apply_eq_preset: dsp.EqPreset,
    eq_select_next_band,
    eq_select_prev_band,
    eq_adjust_band: i8,
    toggle_eq,
    cycle_crossfeed,
    cycle_loudness,
    cycle_dac_filter,
    select_dac_filter: dsp.DacFilterPreset,
    toggle_thd_comp,
    adjust_thd_c2: i16,
    adjust_thd_c3: i16,
    adjust_rg_preamp: i8,
    select_output_route: output.OutputRoute,
    select_amp_mode: output.AmpMode,
    update_environment: output.EnvironmentTelemetry,
    update_signal: output.AudioSignalTelemetry,
    recorder_start,
    recorder_pause,
    recorder_stop_save,
    recorder_select_source: output.MicSource,
    recorder_gain_delta: i8,
    recorder_toggle_hpf,
    recorder_toggle_mute,
    recorder_set_mute: bool,
    recorder_ptt_set: bool,
    mic_mute_chord,
    request_desktop_hv_confirm,
    request_fixed_line_out_confirm,
    confirm_safety_modal,
    cancel_safety_modal,
    lib_page_prev,
    lib_page_next,
};
pub const DapApp = struct {
    pub const app_id: []const u8 = "dap";
    pub const app_title: []const u8 = "Music";
    screen: Screen = .library,
    prev_screen: Screen = .library,
    nav_stack: [8]Screen = @splat(.library),
    nav_stack_len: u8 = 0,
    browse_tab: library.BrowseTab = .artists,
    selected_index: usize = 0,
    track_modal: TrackModal = .none,
    safety_modal: SafetyConfirmModal = .none,
    modal_track_id: u32 = 0,
    lib_page_offset: usize = 0,
    lib: library.MusicLibrary = library.MusicLibrary.init(),
    dsp_state: dsp.DspState = dsp.DspState.init(),
    out_ctrl: output.OutputController = output.OutputController.init(),
    recorder: output.MicRecorderStub = output.MicRecorderStub.init(),
    queue: [max_queue_len]u32 = @splat(0),
    natural_queue: [max_queue_len]u32 = @splat(0),
    queue_len: usize = 0,
    queue_index: usize = 0,
    playback: PlaybackState = .stopped,
    position_ms: u32 = 0,
    duration_ms: u32 = 0,
    gapless_enabled: bool = true,
    gapless_status: GaplessStatus = .idle,
    repeat: RepeatMode = .off,
    shuffle: bool = false,
    shuffle_seed: u32 = 0x5241_3853,
    cover_art: CoverArtHook = .{},
    suspended: bool = false,
    dirty_refresh: RefreshHint = .quality_gc16,
    last_command: DaemonCommand = .{},
    command_seq: u32 = 0,
    track_loader: ?TrackLoaderHook = null,
    loaded_track: ?LoadedTrackInfo = null,
    track_load_error: ?TrackLoadError = null,
    state_changed_ctx: ?*anyopaque = null,
    on_state_changed_fn: ?*const fn (ctx: ?*anyopaque, app: *const DapApp) void = null,
    pub fn init() DapApp {
        return .{};
    }
    pub fn attachTrackLoader(self: *DapApp, hook: ?TrackLoaderHook) void {
        self.track_loader = hook;
        if (hook == null) {
            self.loaded_track = null;
            self.track_load_error = null;
        }
    }
    pub fn setOnStateChanged(
        self: *DapApp,
        ctx: ?*anyopaque,
        cb: ?*const fn (ctx: ?*anyopaque, app: *const DapApp) void,
    ) void {
        self.state_changed_ctx = ctx;
        self.on_state_changed_fn = cb;
    }
    /// Replaces the music library index from SD `/MUSIC` scan entries without heap allocation.
    /// Preserves playback if the active track ID remains present; otherwise stops cleanly.
    pub fn syncLibraryFromSd(self: *DapApp, tracks: []const library.TrackSpec) usize {
        const active_tid: ?u32 = if (self.queue_len > 0 and self.queue_index < self.queue_len)
            self.queue[self.queue_index]
        else
            null;
        self.lib.clearTracks();
        const cap = self.lib.capacity();
        var loaded: usize = 0;
        for (tracks) |spec| {
            if (loaded >= cap) break;
            self.lib.addTrack(spec) catch continue;
            loaded += 1;
        }
        if (self.queue_len > 0) {
            const old_len = self.queue_len;
            var kept: usize = 0;
            var new_index: usize = 0;
            var active_survived = false;
            for (self.queue[0..old_len]) |qid| {
                if (self.lib.findTrack(qid) != null) {
                    if (active_tid != null and qid == active_tid.?) {
                        new_index = kept;
                        active_survived = true;
                    }
                    self.queue[kept] = qid;
                    kept += 1;
                }
            }
            var nat_kept: usize = 0;
            for (self.natural_queue[0..old_len]) |qid| {
                if (self.lib.findTrack(qid) != null and nat_kept < kept) {
                    self.natural_queue[nat_kept] = qid;
                    nat_kept += 1;
                }
            }
            if (nat_kept != kept) {
                @memcpy(self.natural_queue[0..kept], self.queue[0..kept]);
            }
            self.queue_len = kept;
            if (kept == 0 or !active_survived) {
                self.queue_len = 0;
                self.queue_index = 0;
                self.playback = .stopped;
                self.position_ms = 0;
                self.duration_ms = 0;
                self.loaded_track = null;
                self.gapless_status = if (self.gapless_enabled) .idle else .disabled;
            } else {
                self.queue_index = new_index;
                self.refreshGaplessState();
            }
        }
        self.selected_index = 0;
        self.lib_page_offset = 0;
        self.dirty_refresh = .quality_gc16;
        return loaded;
    }
    /// Streams up to `dst.len` bytes from the currently selected track via `TrackLoaderHook`.
    pub fn streamTrackChunk(self: *DapApp, byte_offset: usize, dst: []u8) TrackLoadError!usize {
        const hook = self.track_loader orelse return error.LoaderUnavailable;
        const stream_fn = hook.stream_chunk_fn orelse return error.LoaderUnavailable;
        const tr = self.currentTrack() orelse return error.TrackNotFound;
        return stream_fn(hook.ctx, tr.id, byte_offset, dst);
    }
    pub fn currentTrack(self: *const DapApp) ?*const library.TrackMeta {
        if (self.queue_len == 0 or self.queue_index >= self.queue_len) return null;
        return self.lib.findTrack(self.queue[self.queue_index]);
    }
    pub fn modalTrack(self: *const DapApp) ?*const library.TrackMeta {
        if (self.track_modal == .none) return null;
        return self.lib.findTrack(self.modal_track_id);
    }
    pub fn seekByMs(self: *DapApp, delta_ms: i32) void {
        if (self.queue_len == 0) return;
        const cur: i64 = @intCast(self.position_ms);
        const target = std.math.clamp(cur + @as(i64, delta_ms), 0, @as(i64, @intCast(self.duration_ms)));
        self.seekTo(@intCast(target));
    }
    pub fn nextQueuedTrackId(self: *const DapApp) ?u32 {
        if (self.queue_len == 0) return null;
        if (self.repeat == .one) return self.queue[self.queue_index];
        if (self.queue_index + 1 < self.queue_len) return self.queue[self.queue_index + 1];
        if (self.repeat == .all) return self.queue[0];
        return null;
    }
    pub fn formatCurrentBadge(self: *const DapApp, out: []u8) []const u8 {
        const track = self.currentTrack() orelse {
            if (out.len < 4) return out[0..0];
            @memcpy(out[0..4], "IDLE");
            return out[0..4];
        };
        return track.formatBadge(out);
    }
    pub fn onSuspend(self: *DapApp) void {
        self.suspended = true;
        self.track_modal = .none;
        // Audio continues on cpu1; persist audiobook bookmark if currently listening.
        self.persistCurrentAudiobookBookmark();
        self.notifyStateChanged();
    }
    pub fn onResume(self: *DapApp) void {
        self.suspended = false;
        self.dirty_refresh = .quality_gc16;
    }
    fn pushScreen(self: *DapApp, next_screen: Screen) void {
        if (next_screen == self.screen) return;
        if (self.nav_stack_len < self.nav_stack.len) {
            self.nav_stack[self.nav_stack_len] = self.screen;
            self.nav_stack_len += 1;
        } else {
            for (0..self.nav_stack.len - 1) |i| self.nav_stack[i] = self.nav_stack[i + 1];
            self.nav_stack[self.nav_stack.len - 1] = self.screen;
        }
        self.prev_screen = self.screen;
        self.screen = next_screen;
        self.dirty_refresh = .quality_gc16;
    }
    pub fn handleAction(self: *DapApp, action: Action) void {
        switch (action) {
            .open_screen => |scr| {
                self.track_modal = .none;
                self.pushScreen(scr);
            },
            .back => {
                if (self.track_modal != .none) {
                    self.track_modal = .none;
                    self.dirty_refresh = .fast_du;
                    return;
                }
                if (self.nav_stack_len > 0) {
                    self.nav_stack_len -= 1;
                    self.screen = self.nav_stack[self.nav_stack_len];
                    self.prev_screen = if (self.nav_stack_len > 0) self.nav_stack[self.nav_stack_len - 1] else .library;
                    self.dirty_refresh = .quality_gc16;
                } else if (self.screen != .library) {
                    const target = if (self.prev_screen != self.screen) self.prev_screen else .library;
                    self.screen = target;
                    self.prev_screen = .library;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .select_browse_tab => |tab| {
                self.track_modal = .none;
                self.browse_tab = tab;
                self.selected_index = 0;
                self.lib_page_offset = 0;
                self.dirty_refresh = .fast_du;
            },
            .next_browse_tab => {
                self.track_modal = .none;
                self.browse_tab = self.browse_tab.next();
                self.selected_index = 0;
                self.lib_page_offset = 0;
                self.dirty_refresh = .fast_du;
            },
            .prev_browse_tab => {
                self.track_modal = .none;
                self.browse_tab = self.browse_tab.prev();
                self.selected_index = 0;
                self.lib_page_offset = 0;
                self.dirty_refresh = .fast_du;
            },
            .play_track_id => |tid| self.loadSingleAndPlay(tid),
            .play_artist => |art| {
                var ids: [max_queue_len]u32 = undefined;
                const n = self.lib.collectTracksByArtist(art, &ids);
                if (n > 0) self.loadQueueAndPlay(ids[0..n], 0);
            },
            .play_album => |alb| {
                var ids: [max_queue_len]u32 = undefined;
                const n = self.lib.collectTracksByAlbum(alb, &ids);
                if (n > 0) self.loadQueueAndPlay(ids[0..n], 0);
            },
            .play_folder => |fld| {
                var ids: [max_queue_len]u32 = undefined;
                const n = self.lib.collectTracksByFolder(fld, &ids);
                if (n > 0) self.loadQueueAndPlay(ids[0..n], 0);
            },
            .play_cue_sheet => |cue_id| {
                for (self.lib.cue_sheets[0..self.lib.cue_count]) |*c| {
                    if (c.id == cue_id and c.track_count > 0) {
                        self.loadQueueAndPlay(c.tracks(), 0);
                        break;
                    }
                }
            },
            .play_playlist => |pl_id| {
                if (self.lib.findPlaylist(pl_id)) |pl| {
                    if (pl.track_count > 0) self.loadQueueAndPlay(pl.tracks(), 0);
                }
            },
            .open_track_action_sheet => |tid| {
                if (self.lib.findTrack(tid) == null) return;
                self.modal_track_id = tid;
                self.track_modal = .action_sheet;
                self.dirty_refresh = .fast_du;
            },
            .dismiss_track_modal => {
                if (self.track_modal != .none) {
                    self.track_modal = .none;
                    self.dirty_refresh = .fast_du;
                }
            },
            .track_action_play_now => {
                if (self.track_modal != .action_sheet) return;
                const tid = self.modal_track_id;
                self.track_modal = .none;
                self.loadSingleAndPlay(tid);
            },
            .track_action_play_next => {
                if (self.track_modal != .action_sheet) return;
                const tid = self.modal_track_id;
                self.track_modal = .none;
                self.enqueuePlayNext(tid);
            },
            .track_action_add_to_queue => {
                if (self.track_modal != .action_sheet) return;
                const tid = self.modal_track_id;
                self.track_modal = .none;
                self.appendToQueue(tid);
            },
            .track_action_info => {
                if (self.track_modal != .action_sheet) return;
                if (self.lib.findTrack(self.modal_track_id) == null) {
                    self.track_modal = .none;
                    return;
                }
                self.track_modal = .track_info;
                self.dirty_refresh = .fast_du;
            },
            .toggle_play_pause => {
                if (self.queue_len == 0) return;
                if (self.playback == .playing) {
                    self.playback = .paused;
                    self.persistCurrentAudiobookBookmark();
                    self.emit(.{ .kind = .pause });
                } else {
                    if (self.out_ctrl.emergency_muted) return;
                    self.playback = .playing;
                    self.emit(.{
                        .kind = .resume_play,
                        .track_id = self.queue[self.queue_index],
                        .position_ms = self.position_ms,
                    });
                }
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .next_track => self.advanceTrack(false),
            .prev_track => self.retreatTrack(),
            .seek_to_ms => |ms| self.seekTo(ms),
            .seek_relative_ms => |delta| self.seekByMs(delta),
            .toggle_gapless => {
                self.gapless_enabled = !self.gapless_enabled;
                self.refreshGaplessState();
                self.dirty_refresh = .fast_du;
            },
            .cycle_repeat => {
                self.repeat = self.repeat.next();
                self.refreshGaplessState();
                self.dirty_refresh = .fast_du;
            },
            .toggle_shuffle => {
                self.shuffle = !self.shuffle;
                if (self.queue_len > 0) {
                    if (self.shuffle) {
                        self.applyShuffleOrder();
                    } else {
                        self.restoreNaturalOrder();
                    }
                }
                self.refreshGaplessState();
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .volume_up => |steps| {
                self.dsp_state.volume.stepUp(steps);
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .volume_down => |steps| {
                self.dsp_state.volume.stepDown(steps);
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .toggle_mute => {
                self.dsp_state.volume.toggleMute();
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = if (self.dsp_state.volume.muted) 0 else self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .apply_eq_preset => |p| {
                self.dsp_state.applyPreset(p);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .eq_select_next_band => {
                self.dsp_state.selectNextBand();
                self.dirty_refresh = .fast_du;
            },
            .eq_select_prev_band => {
                self.dsp_state.selectPrevBand();
                self.dirty_refresh = .fast_du;
            },
            .eq_adjust_band => |delta| {
                self.dsp_state.adjustSelectedBand(delta);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .toggle_eq => {
                self.dsp_state.toggleEq();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .cycle_crossfeed => {
                self.dsp_state.cycleCrossfeed();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .cycle_loudness => {
                self.dsp_state.cycleLoudness();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .cycle_dac_filter => {
                self.dsp_state.cycleDacFilter();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .select_dac_filter => |preset| {
                self.dsp_state.setDacFilter(preset);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .toggle_thd_comp => {
                self.dsp_state.toggleThdComp();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .adjust_thd_c2 => |d| {
                self.dsp_state.adjustThdC2(d);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .adjust_thd_c3 => |d| {
                self.dsp_state.adjustThdC3(d);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .adjust_rg_preamp => |d| {
                self.dsp_state.adjustReplayGainPreamp(d);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
            },
            .select_output_route => |route| {
                const res = self.out_ctrl.setRoute(route);
                if (res.accepted) {
                    const is_se = (self.out_ctrl.effectiveAnalogRoute() == .se_3_5mm);
                    self.dsp_state.volume.syncRouteCap(is_se, self.out_ctrl.hearing_cap_enabled, self.out_ctrl.fixed_line_out);
                    self.emit(.{ .kind = .set_output_route, .route = route, .amp_mode = self.out_ctrl.amp_mode });
                    self.notifyStateChanged();
                }
                self.dirty_refresh = .fast_du;
            },
            .select_amp_mode => |mode| {
                const res = self.out_ctrl.setAmpMode(mode);
                if (res.accepted) {
                    self.emit(.{
                        .kind = .set_amp_mode,
                        .route = self.out_ctrl.route,
                        .amp_mode = mode,
                    });
                    self.notifyStateChanged();
                }
                self.dirty_refresh = .fast_du;
            },
            .update_environment => |env| {
                const res = self.out_ctrl.updateEnvironment(env);
                if (res.jack_unplugged or res.jack_replugged) {
                    self.dsp_state.volume.dropToSafeFloor();
                    self.dsp_state.volume.muted = true;
                    if (self.playback == .playing) {
                        self.playback = .paused;
                        self.emit(.{ .kind = .pause });
                    }
                    if (res.demoted_to_portable) self.emit(.{ .kind = .set_amp_mode, .route = self.out_ctrl.route, .amp_mode = .portable });
                    self.emit(.{ .kind = .set_volume_half_db, .volume_step = 0 });
                } else if (res.lockout == .thermal_critical_mute and self.playback == .playing) {
                    self.playback = .paused;
                    self.emit(.{ .kind = .pause });
                } else if (res.demoted_to_portable) {
                    self.emit(.{ .kind = .set_amp_mode, .route = self.out_ctrl.route, .amp_mode = .portable });
                }
                if (self.screen == .output_amp or res.demoted_to_portable or res.jack_unplugged or res.jack_replugged or res.lockout != .none) self.dirty_refresh = .fast_du;
            },
            .update_signal => |sig| {
                self.out_ctrl.signal = sig;
                if (self.screen == .output_amp) self.dirty_refresh = .fast_du;
            },
            .recorder_start => {
                self.recorder.start();
                self.dirty_refresh = .fast_du;
            },
            .recorder_pause => {
                self.recorder.pause();
                self.dirty_refresh = .fast_du;
            },
            .recorder_stop_save => {
                _ = self.recorder.stopAndSave();
                self.dirty_refresh = .fast_du;
            },
            .recorder_select_source => |src| {
                self.recorder.selectSource(src) catch {};
                self.dirty_refresh = .fast_du;
            },
            .recorder_gain_delta => |delta| {
                self.recorder.adjustGainDb(delta);
                self.dirty_refresh = .fast_du;
            },
            .recorder_toggle_hpf => {
                self.recorder.toggleHpf();
                self.dirty_refresh = .fast_du;
            },
            .recorder_toggle_mute, .mic_mute_chord => {
                self.recorder.toggleMute();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .recorder_set_mute => |m| {
                self.recorder.setMuted(m);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .recorder_ptt_set => |held| {
                self.recorder.setPttHeld(held);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .request_desktop_hv_confirm => {
                if (self.out_ctrl.canEnableDesktop() == .none) {
                    self.safety_modal = .confirm_desktop_hv;
                } else {
                    _ = self.out_ctrl.setAmpMode(.desktop);
                }
                self.dirty_refresh = .fast_du;
            },
            .request_fixed_line_out_confirm => {
                if (self.out_ctrl.fixed_line_out) {
                    _ = self.out_ctrl.setFixedLineOut(false, true);
                    self.dsp_state.volume.syncRouteCap(self.out_ctrl.effectiveAnalogRoute() == .se_3_5mm, self.out_ctrl.hearing_cap_enabled, false);
                } else if (self.out_ctrl.effectiveAnalogRoute() != .bt_tx) {
                    self.safety_modal = .confirm_fixed_line_out;
                }
                self.dirty_refresh = .fast_du;
            },
            .confirm_safety_modal => {
                const m = self.safety_modal;
                self.safety_modal = .none;
                if (m == .confirm_desktop_hv) self.handleAction(.{ .select_amp_mode = .desktop }) else if (m == .confirm_fixed_line_out and self.out_ctrl.setFixedLineOut(true, true)) {
                    self.dsp_state.volume.setLimit(dsp.VolumeControl.max_step);
                    self.dsp_state.volume.setStep(dsp.VolumeControl.max_step);
                    self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
                }
                self.dirty_refresh = .fast_du;
            },
            .cancel_safety_modal => {
                self.safety_modal = .none;
                self.dirty_refresh = .fast_du;
            },
            .lib_page_prev => {
                self.lib_page_offset -|= 12;
                self.dirty_refresh = .fast_du;
            },
            .lib_page_next => {
                self.lib_page_offset +|= 12;
                self.dirty_refresh = .fast_du;
            },
        }
    }
    pub fn tick(self: *DapApp, dt_ms: u32) void {
        if (self.recorder.backend_attached and self.recorder.state == .recording) {
            self.recorder.tick(dt_ms, null);
        }
        if (self.playback != .playing or self.queue_len == 0) return;
        const next_pos: u64 = @as(u64, self.position_ms) + dt_ms;
        if (self.duration_ms > 0 and next_pos >= self.duration_ms) {
            self.advanceTrack(true);
            return;
        }
        self.position_ms = @intCast(@min(next_pos, std.math.maxInt(u32)));
        if (self.gapless_enabled and self.duration_ms > 5_000 and
            self.duration_ms - self.position_ms <= 5_000 and
            self.nextQueuedTrackId() != null)
        {
            self.gapless_status = .armed;
        }
    }
    pub fn updateSignalTelemetry(self: *DapApp, sig: output.AudioSignalTelemetry) void {
        self.handleAction(.{ .update_signal = sig });
    }
    pub fn feedRecorderPeak(self: *DapApp, dt_ms: u32, measured_peak_tenths: i16) void {
        if (!self.recorder.backend_attached or self.recorder.state != .recording) return;
        self.recorder.tick(dt_ms, measured_peak_tenths);
        self.dirty_refresh = .fast_du;
    }
    pub fn setEqBand(self: *DapApp, band: usize, half_db: i8) error{InvalidBand}!void {
        try self.dsp_state.setBandHalfDb(band, half_db);
        self.dsp_state.selected_band = @intCast(band);
        self.emit(.{ .kind = .sync_dsp });
        self.dirty_refresh = .fast_du;
        self.notifyStateChanged();
    }
    pub fn consumeRefreshHint(self: *DapApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
    fn loadSingleAndPlay(self: *DapApp, track_id: u32) void {
        if (self.lib.findTrack(track_id) == null) return;
        const single = [_]u32{track_id};
        self.loadQueueAndPlay(&single, 0);
    }
    fn enqueuePlayNext(self: *DapApp, track_id: u32) void {
        if (self.lib.findTrack(track_id) == null) return;
        queue_ops.enqueuePlayNext(&self.queue, &self.natural_queue, &self.queue_len, &self.queue_index, track_id);
        self.refreshGaplessState();
        self.dirty_refresh = .fast_du;
    }
    fn appendToQueue(self: *DapApp, track_id: u32) void {
        if (self.lib.findTrack(track_id) == null) return;
        if (self.queue_len >= max_queue_len) {
            self.dirty_refresh = .fast_du;
            return;
        }
        self.queue[self.queue_len] = track_id;
        self.natural_queue[self.queue_len] = track_id;
        self.queue_len += 1;
        self.refreshGaplessState();
        self.dirty_refresh = .fast_du;
    }
    fn loadQueueAndPlay(self: *DapApp, track_ids: []const u32, start_index: usize) void {
        const count = @min(track_ids.len, max_queue_len);
        if (count == 0) return;
        self.persistCurrentAudiobookBookmark();
        @memcpy(self.queue[0..count], track_ids[0..count]);
        @memcpy(self.natural_queue[0..count], track_ids[0..count]);
        self.queue_len = count;
        self.queue_index = @min(start_index, count - 1);
        if (self.shuffle) self.applyShuffleOrder();
        self.startCurrentTrack(false);
        self.pushScreen(.now_playing);
        self.dirty_refresh = .quality_gc16;
    }
    fn applyShuffleOrder(self: *DapApp) void {
        queue_ops.applyShuffleOrder(&self.queue, self.queue_len, &self.queue_index, &self.shuffle_seed);
    }
    fn restoreNaturalOrder(self: *DapApp) void {
        queue_ops.restoreNaturalOrder(&self.queue, &self.natural_queue, self.queue_len, &self.queue_index);
    }
    fn startCurrentTrack(self: *DapApp, seamless_gapless: bool) void {
        const track = self.currentTrack() orelse {
            self.playback = .stopped;
            self.loaded_track = null;
            return;
        };
        const tid = track.id;
        const start_pos = if (track.is_audiobook) track.resume_position_ms else track.cue_offset_ms;
        self.duration_ms = track.duration_ms;
        self.position_ms = start_pos;
        self.track_load_error = null;
        if (self.track_loader) |hook| {
            const info = hook.load_track_fn(hook.ctx, track, start_pos) catch |err| {
                self.track_load_error = err;
                self.loaded_track = null;
                self.playback = .stopped;
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
                return;
            };
            var resolved_dur_ms = info.duration_ms;
            if (resolved_dur_ms == 0 and info.pcm_data_len > 0 and info.sample_rate_hz > 0 and info.channels > 0 and info.bits_per_sample >= 8) {
                const bpf: u64 = @as(u64, info.channels) * (@as(u64, info.bits_per_sample) / 8);
                if (bpf > 0) {
                    const total_frames: u64 = @as(u64, info.pcm_data_len) / bpf;
                    resolved_dur_ms = @intCast(@min((total_frames * 1000) / info.sample_rate_hz, std.math.maxInt(u32)));
                }
            }
            self.loaded_track = info;
            if (resolved_dur_ms > 0) self.duration_ms = resolved_dur_ms;
            if (self.lib.findTrackMut(tid)) |mut_tr| {
                if (info.codec) |c| mut_tr.codec = c;
                if (info.sample_rate_hz > 0) mut_tr.sample_rate_hz = info.sample_rate_hz;
                if (info.bits_per_sample > 0) mut_tr.bit_depth = info.bits_per_sample;
                if (resolved_dur_ms > 0) mut_tr.duration_ms = resolved_dur_ms;
            }
        } else {
            self.loaded_track = null;
        }
        const refreshed = self.currentTrack() orelse return;
        self.dsp_state.active_replay_gain = refreshed.replay_gain;
        self.playback = if (self.out_ctrl.emergency_muted) .paused else .playing;
        self.cover_art = .{
            .track_id = refreshed.id,
            .available = refreshed.has_cover_art,
            .requested = refreshed.has_cover_art,
            .decoded_generation = self.cover_art.decoded_generation +% 1,
        };
        self.gapless_status = if (!self.gapless_enabled)
            .disabled
        else if (seamless_gapless)
            .transitioned
        else if (self.nextQueuedTrackId() != null)
            .preloading_next
        else
            .idle;
        self.emit(.{
            .kind = .play_track,
            .track_id = refreshed.id,
            .position_ms = self.position_ms,
        });
        self.notifyStateChanged();
    }
    fn advanceTrack(self: *DapApp, from_eof: bool) void {
        if (self.queue_len == 0) return;
        self.persistCurrentAudiobookBookmark();
        if (self.repeat == .one and from_eof) {
            self.startCurrentTrack(self.gapless_enabled);
            return;
        }
        if (self.queue_index + 1 < self.queue_len) {
            self.queue_index += 1;
            self.startCurrentTrack(from_eof and self.gapless_enabled);
            self.dirty_refresh = .fast_du;
            return;
        }
        if (self.repeat == .all) {
            self.queue_index = 0;
            self.startCurrentTrack(from_eof and self.gapless_enabled);
            self.dirty_refresh = .fast_du;
            return;
        }
        self.playback = .stopped;
        self.position_ms = 0;
        self.gapless_status = if (self.gapless_enabled) .idle else .disabled;
        self.dirty_refresh = .fast_du;
    }
    fn retreatTrack(self: *DapApp) void {
        if (self.queue_len == 0) return;
        if (self.position_ms > 3_000) {
            self.seekTo(0);
            return;
        }
        if (self.queue_index > 0) {
            self.queue_index -= 1;
            self.startCurrentTrack(false);
            self.dirty_refresh = .fast_du;
        } else if (self.repeat == .all) {
            self.queue_index = self.queue_len - 1;
            self.startCurrentTrack(false);
            self.dirty_refresh = .fast_du;
        } else {
            self.seekTo(0);
        }
    }
    fn seekTo(self: *DapApp, target_ms: u32) void {
        if (self.queue_len == 0) return;
        self.position_ms = @min(target_ms, self.duration_ms);
        const tid = self.queue[self.queue_index];
        if (self.track_loader) |hook| {
            if (hook.on_seek_fn) |seek_fn| {
                seek_fn(hook.ctx, tid, self.position_ms);
            }
        }
        self.emit(.{
            .kind = .seek_ms,
            .track_id = tid,
            .position_ms = self.position_ms,
        });
        self.dirty_refresh = .fast_du;
        self.notifyStateChanged();
    }
    fn refreshGaplessState(self: *DapApp) void {
        if (!self.gapless_enabled) {
            self.gapless_status = .disabled;
        } else if (self.nextQueuedTrackId() != null) {
            self.gapless_status = .preloading_next;
        } else {
            self.gapless_status = .idle;
        }
    }
    fn persistCurrentAudiobookBookmark(self: *DapApp) void {
        const track = self.currentTrack() orelse return;
        if (!track.is_audiobook) return;
        self.lib.saveAudiobookBookmark(track.id, self.position_ms, track.chapter_index) catch {};
    }
    fn emit(self: *DapApp, cmd: DaemonCommand) void {
        self.last_command = cmd;
        self.command_seq +%= 1;
    }
    fn notifyStateChanged(self: *DapApp) void {
        if (self.on_state_changed_fn) |cb| {
            cb(self.state_changed_ctx, self);
        }
    }
};
test "dap end-to-end playback, gapless transition, eq, lockouts, and audiobook resume" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{
        .id = 10,
        .title = "Time",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 96_000,
        .bit_depth = 24,
        .duration_ms = 10_000,
        .has_cover_art = true,
    });
    try dap.lib.addTrack(.{
        .id = 11,
        .title = "The Great Gig in the Sky",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 96_000,
        .bit_depth = 24,
        .duration_ms = 12_000,
        .has_cover_art = true,
    });
    try dap.lib.addTrack(.{
        .id = 20,
        .title = "Foundation",
        .artist = "Isaac Asimov",
        .album = "Foundation",
        .codec = .opus,
        .sample_rate_hz = 48_000,
        .bit_depth = 16,
        .duration_ms = 60_000,
        .is_audiobook = true,
        .resume_position_ms = 15_000,
    });

    dap.handleAction(.{ .play_album = "DSOTM" });
    try std.testing.expectEqual(Screen.now_playing, dap.screen);
    try std.testing.expectEqual(PlaybackState.playing, dap.playback);
    try std.testing.expect(dap.cover_art.requested);
    try std.testing.expectEqual(GaplessStatus.preloading_next, dap.gapless_status);

    var badge: [32]u8 = undefined;
    try std.testing.expectEqualStrings("FLAC 96kHz/24-bit", dap.formatCurrentBadge(&badge));

    dap.tick(6_000);
    try std.testing.expectEqual(GaplessStatus.armed, dap.gapless_status);
    dap.tick(4_500);
    const next_tr = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 11), next_tr.id);
    try std.testing.expectEqual(GaplessStatus.transitioned, dap.gapless_status);

    dap.handleAction(.{ .seek_relative_ms = 5_000 });
    try std.testing.expectEqual(@as(u32, 5_000), dap.position_ms);

    // Output route safety cap + Desktop PD/thermal lockout flow.
    dap.handleAction(.{ .open_screen = .output_amp });
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .pd_watts = 30, .thermal_tier = .normal } });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    try std.testing.expectEqual(output.AmpMode.desktop, dap.out_ctrl.amp_mode);

    // Thermal critical pauses playback and demotes amp.
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .pd_watts = 30, .thermal_tier = .critical_shutdown } });
    try std.testing.expectEqual(output.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);

    // Clear thermal fault and verify audiobook resume bookmark saves on suspend.
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = false, .thermal_tier = .normal } });
    dap.handleAction(.{ .play_track_id = 20 });
    try std.testing.expectEqual(@as(u32, 15_000), dap.position_ms);
    dap.tick(5_000);
    dap.onSuspend();
    const resumed_ab = dap.lib.findTrack(20) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 20_000), resumed_ab.resume_position_ms);
}

test "dap cue sheet, playlist playback, repeat modes, prev-track restart, eq and recorder screens" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "One", .artist = "A", .album = "Alb", .duration_ms = 10_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Two", .artist = "A", .album = "Alb", .duration_ms = 10_000 });
    try dap.lib.addCueSheet(7, "Live CUE", "/Music/live.cue", &.{ 1, 2 });
    const pl = try dap.lib.createPlaylist(3, "Mix");
    try pl.appendTrack(2);
    try pl.appendTrack(1);

    // Play CUE sheet and verify repeat .one loops track 1 at EOF.
    dap.handleAction(.{ .play_cue_sheet = 7 });
    const cue_tr1 = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cue_tr1.id);
    dap.handleAction(.cycle_repeat); // .all
    dap.handleAction(.cycle_repeat); // .one
    dap.tick(10_500);
    const cue_loop = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cue_loop.id);

    // Switch to playlist, advance >3s then prev_track restarts at 0; second prev_track wraps in .all.
    dap.handleAction(.cycle_repeat); // .off
    dap.handleAction(.cycle_repeat); // .all
    dap.handleAction(.{ .play_playlist = 3 });
    const pl_tr2 = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), pl_tr2.id);
    dap.tick(4_000);
    dap.handleAction(.prev_track);
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);
    dap.handleAction(.prev_track);
    const pl_wrap = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), pl_wrap.id);

    // EQ, crossfeed, loudness, mute, and recorder navigation flow.
    dap.handleAction(.{ .open_screen = .eq_editor });
    dap.handleAction(.{ .apply_eq_preset = .jazz });
    dap.handleAction(.eq_select_next_band);
    dap.handleAction(.{ .eq_adjust_band = 2 });
    dap.handleAction(.cycle_crossfeed);
    dap.handleAction(.cycle_loudness);
    try std.testing.expectEqual(dsp.EqPreset.custom, dap.dsp_state.preset);
    try std.testing.expectEqual(dsp.CrossfeedMode.subtle, dap.dsp_state.crossfeed);
    try std.testing.expectEqual(dsp.LoudnessNorm.replaygain_track, dap.dsp_state.loudness);

    dap.handleAction(.{ .open_screen = .recorder });
    // Unattached recorder refuses to record or inject fake VU readings on tick.
    dap.handleAction(.recorder_start);
    dap.tick(1_500);
    try std.testing.expectEqual(output.RecorderState.idle, dap.recorder.state);
    try std.testing.expectEqual(@as(?i16, null), dap.recorder.peak_dbfs_tenths);
    // Attached recorder tracks real elapsed time and explicitly fed peak readings.
    dap.recorder.attachBackend(true);
    dap.handleAction(.recorder_start);
    dap.tick(1_500);
    try std.testing.expectEqual(@as(?i16, null), dap.recorder.peak_dbfs_tenths);
    dap.feedRecorderPeak(500, -145);
    try std.testing.expectEqual(@as(?i16, -145), dap.recorder.peak_dbfs_tenths);
    dap.handleAction(.recorder_stop_save);
    try std.testing.expectEqual(@as(u32, 1), dap.recorder.saved_clips);

    dap.handleAction(.back);
    try std.testing.expectEqual(Screen.eq_editor, dap.screen);
    dap.handleAction(.back);
    try std.testing.expectEqual(Screen.now_playing, dap.screen);
    dap.handleAction(.back);
    try std.testing.expectEqual(Screen.library, dap.screen);

    // Wet-jack mute latch persists across thermal lockout clear.
    dap.out_ctrl.setWetJackMute(true);
    _ = dap.out_ctrl.updateEnvironment(.{ .pd_watts = 25, .board_temp_dc = 700, .bal_jack_inserted = true, .thermal_tier = .critical_shutdown });
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    _ = dap.out_ctrl.updateEnvironment(.{ .pd_watts = 25, .board_temp_dc = 300, .bal_jack_inserted = true, .thermal_tier = .normal });
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    dap.out_ctrl.setWetJackMute(false);
    try std.testing.expect(!dap.out_ctrl.emergency_muted);
}

test "dap app deep fault injection: live zero-duration tick overflow, u32 seq wrap, extreme seek, and empty queue guards" {
    var dap = DapApp.init();
    // Empty queue operations are safe no-ops.
    dap.handleAction(.toggle_play_pause);
    dap.handleAction(.next_track);
    dap.handleAction(.prev_track);
    dap.handleAction(.{ .seek_to_ms = 5000 });
    dap.handleAction(.{ .seek_relative_ms = std.math.minInt(i32) });
    dap.handleAction(.{ .play_track_id = 999 });
    dap.handleAction(.{ .play_album = "Missing" });
    dap.handleAction(.{ .play_cue_sheet = 99 });
    dap.handleAction(.{ .play_playlist = 99 });
    try std.testing.expectEqual(PlaybackState.stopped, dap.playback);

    // Zero-duration live stream must saturate position_ms instead of @intCast panicking.
    try dap.lib.addTrack(.{ .id = 50, .title = "Live Stream", .artist = "Radio", .album = "Stream", .duration_ms = 0 });
    dap.command_seq = std.math.maxInt(u32);
    dap.cover_art.decoded_generation = std.math.maxInt(u32);
    dap.handleAction(.{ .play_track_id = 50 });
    try std.testing.expectEqual(@as(u32, 0), dap.command_seq);
    try std.testing.expectEqual(@as(u32, 0), dap.cover_art.decoded_generation);

    dap.position_ms = std.math.maxInt(u32) - 10;
    dap.tick(100);
    try std.testing.expectEqual(std.math.maxInt(u32), dap.position_ms);

    // Extreme signed seek deltas clamp safely to [0, duration_ms].
    try dap.lib.addTrack(.{ .id = 51, .title = "Finite", .artist = "A", .album = "B", .duration_ms = 20_000 });
    dap.handleAction(.{ .play_track_id = 51 });
    dap.handleAction(.{ .seek_relative_ms = std.math.maxInt(i32) });
    try std.testing.expectEqual(@as(u32, 20_000), dap.position_ms);
    dap.handleAction(.{ .seek_relative_ms = std.math.minInt(i32) });
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);

    // setEqBand updates DSP, selects band, emits sync_dsp, and rejects invalid band.
    const seq_before = dap.command_seq;
    try dap.setEqBand(3, 6);
    try std.testing.expectEqual(DaemonCommandKind.sync_dsp, dap.last_command.kind);
    try std.testing.expectEqual(seq_before +% 1, dap.command_seq);
    try std.testing.expectEqual(@as(u8, 3), dap.dsp_state.selected_band);
    try std.testing.expectError(error.InvalidBand, dap.setEqBand(99, 0));

    // Emergency mute refuses toggle_play_pause resume.
    dap.handleAction(.{ .update_environment = .{ .thermal_tier = .critical_shutdown } });
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);
    dap.handleAction(.toggle_play_pause);
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);
}

test "dap syncLibraryFromSd, TrackLoaderHook streaming/seek/error, on_state_changed_fn, and refresh hints" {
    const LoaderCtx = struct {
        fail_load: bool = false,
        loads: u32 = 0,
        last_seek_ms: u32 = 0,
        wav_bytes: [16]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 },
        state_saves: u32 = 0,

        fn loadTrack(raw: ?*anyopaque, tr: *const library.TrackMeta, _: u32) TrackLoadError!LoadedTrackInfo {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return error.LoaderUnavailable));
            if (self.fail_load) return error.SdNotMounted;
            self.loads += 1;
            return .{
                .track_id = tr.id,
                .sample_rate_hz = 48_000,
                .channels = 2,
                .bits_per_sample = 16,
                .duration_ms = 120_000,
                .total_bytes = self.wav_bytes.len,
                .pcm_data_offset = 0,
                .pcm_data_len = self.wav_bytes.len,
            };
        }

        fn streamChunk(raw: ?*anyopaque, _: u32, byte_offset: usize, dst: []u8) TrackLoadError!usize {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return error.LoaderUnavailable));
            if (byte_offset >= self.wav_bytes.len) return 0;
            const n = @min(dst.len, self.wav_bytes.len - byte_offset);
            @memcpy(dst[0..n], self.wav_bytes[byte_offset .. byte_offset + n]);
            return n;
        }

        fn onSeek(raw: ?*anyopaque, _: u32, pos_ms: u32) void {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return));
            self.last_seek_ms = pos_ms;
        }

        fn onStateChanged(raw: ?*anyopaque, _: *const DapApp) void {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return));
            self.state_saves += 1;
        }
    };

    var lctx = LoaderCtx{};
    var dap = DapApp.init();
    dap.attachTrackLoader(.{
        .ctx = @ptrCast(&lctx),
        .load_track_fn = LoaderCtx.loadTrack,
        .stream_chunk_fn = LoaderCtx.streamChunk,
        .on_seek_fn = LoaderCtx.onSeek,
    });
    dap.setOnStateChanged(@ptrCast(&lctx), LoaderCtx.onStateChanged);

    const sd_tracks = [_]library.TrackSpec{
        .{ .id = 101, .title = "TRACK01.WAV", .artist = "SD Card", .album = "/MUSIC", .folder = "/MUSIC", .codec = .wav, .sample_rate_hz = 44_100, .bit_depth = 16, .duration_ms = 10_000 },
        .{ .id = 102, .title = "TRACK02.WAV", .artist = "SD Card", .album = "/MUSIC", .folder = "/MUSIC", .codec = .wav, .sample_rate_hz = 44_100, .bit_depth = 16, .duration_ms = 10_000 },
    };
    try std.testing.expectEqual(@as(usize, 2), dap.syncLibraryFromSd(&sd_tracks));
    try std.testing.expectEqual(@as(usize, 2), dap.lib.track_count);

    // Play track 101 -> TrackLoaderHook populates real WAV metadata & fires state callback.
    dap.handleAction(.{ .play_track_id = 101 });
    try std.testing.expectEqual(@as(u32, 1), lctx.loads);
    try std.testing.expectEqual(PlaybackState.playing, dap.playback);
    try std.testing.expectEqual(@as(u32, 120_000), dap.duration_ms);
    try std.testing.expectEqual(@as(u32, 48_000), dap.currentTrack().?.sample_rate_hz);
    try std.testing.expect(lctx.state_saves >= 1);

    // Stream PCM chunk through hook.
    var chunk: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), try dap.streamTrackChunk(4, &chunk));
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7, 8, 9, 10 }, &chunk);

    // Seek triggers on_seek_fn & state callback.
    const saves_before_seek = lctx.state_saves;
    dap.handleAction(.{ .seek_to_ms = 25_000 });
    try std.testing.expectEqual(@as(u32, 25_000), lctx.last_seek_ms);
    try std.testing.expectEqual(saves_before_seek + 1, lctx.state_saves);

    // Syncing SD library with active track still present keeps playback alive.
    try std.testing.expectEqual(@as(usize, 1), dap.syncLibraryFromSd(sd_tracks[0..1]));
    try std.testing.expectEqual(PlaybackState.playing, dap.playback);

    // Syncing empty SD library stops playback cleanly (no dangling queue IDs).
    try std.testing.expectEqual(@as(usize, 0), dap.syncLibraryFromSd(&.{}));
    try std.testing.expectEqual(PlaybackState.stopped, dap.playback);
    try std.testing.expectEqual(@as(usize, 0), dap.queue_len);

    // Detached SD error stops playback honestly without emitting .play_track.
    _ = dap.syncLibraryFromSd(&sd_tracks);
    lctx.fail_load = true;
    const seq_before_err = dap.command_seq;
    dap.handleAction(.{ .play_track_id = 101 });
    try std.testing.expectEqual(PlaybackState.stopped, dap.playback);
    try std.testing.expectEqual(@as(?TrackLoadError, error.SdNotMounted), dap.track_load_error);
    try std.testing.expectEqual(seq_before_err, dap.command_seq);

    // A forced full-quality hint is consumed exactly once.
    _ = dap.consumeRefreshHint();
    dap.dirty_refresh = .quality_gc16;
    try std.testing.expectEqual(RefreshHint.quality_gc16, dap.consumeRefreshHint());
}

test "dap Track Action Sheet queue actions, track info, back dismiss, and seekByMs +/-15s clamping" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "First", .artist = "A", .album = "Alb", .duration_ms = 40_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Second", .artist = "A", .album = "Alb", .duration_ms = 40_000 });
    try dap.lib.addTrack(.{ .id = 3, .title = "Third", .artist = "A", .album = "Alb", .duration_ms = 40_000 });

    // Start playing track 1 -> queue [1].
    dap.handleAction(.{ .open_track_action_sheet = 1 });
    try std.testing.expectEqual(TrackModal.action_sheet, dap.track_modal);
    dap.handleAction(.track_action_play_now);
    try std.testing.expectEqual(TrackModal.none, dap.track_modal);
    try std.testing.expectEqual(Screen.now_playing, dap.screen);
    try std.testing.expectEqual(@as(usize, 1), dap.queue_len);

    // Add track 3 to queue -> [1, 3]; Play Next track 2 -> [1, 2, 3].
    dap.handleAction(.{ .open_track_action_sheet = 3 });
    dap.handleAction(.track_action_add_to_queue);
    try std.testing.expectEqual(@as(usize, 2), dap.queue_len);
    try std.testing.expectEqual(@as(u32, 3), dap.queue[1]);

    dap.handleAction(.{ .open_track_action_sheet = 2 });
    dap.handleAction(.track_action_play_next);
    try std.testing.expectEqual(@as(usize, 3), dap.queue_len);
    try std.testing.expectEqual(@as(u32, 2), dap.queue[1]);
    try std.testing.expectEqual(@as(u32, 3), dap.queue[2]);
    try std.testing.expectEqual(@as(?u32, 2), dap.nextQueuedTrackId());

    // Track Info modal opens from Action Sheet and dismisses on .back without popping screen.
    dap.handleAction(.{ .open_track_action_sheet = 2 });
    dap.handleAction(.track_action_info);
    try std.testing.expectEqual(TrackModal.track_info, dap.track_modal);
    try std.testing.expectEqual(@as(u32, 2), dap.modalTrack().?.id);
    dap.handleAction(.back);
    try std.testing.expectEqual(TrackModal.none, dap.track_modal);
    try std.testing.expectEqual(Screen.now_playing, dap.screen);

    // seekByMs +/- 15_000 clamps strictly to 0..duration_ms.
    dap.seekByMs(15_000);
    try std.testing.expectEqual(@as(u32, 15_000), dap.position_ms);
    dap.seekByMs(15_000);
    try std.testing.expectEqual(@as(u32, 30_000), dap.position_ms);
    dap.seekByMs(15_000);
    try std.testing.expectEqual(@as(u32, 40_000), dap.position_ms);
    dap.seekByMs(-15_000);
    try std.testing.expectEqual(@as(u32, 25_000), dap.position_ms);
    dap.seekByMs(-15_000);
    dap.seekByMs(-15_000);
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);
}

test "dap toggle_shuffle permutes queue, pins active track, fires notifyStateChanged, and restores natural order" {
    const StateTracker = struct {
        saves: u32 = 0,
        fn onChanged(raw: ?*anyopaque, _: *const DapApp) void {
            const s: *@This() = @ptrCast(@alignCast(raw orelse return));
            s.saves += 1;
        }
    };

    var tracker: StateTracker = .{};
    var dap = DapApp.init();
    dap.setOnStateChanged(@ptrCast(&tracker), StateTracker.onChanged);

    var id: u32 = 1;
    while (id <= 8) : (id += 1) {
        try dap.lib.addTrack(.{ .id = id, .title = "Track", .artist = "Artist", .album = "Album", .duration_ms = 10_000 });
    }
    dap.handleAction(.{ .play_album = "Album" });
    dap.handleAction(.next_track); // move to track 2
    dap.handleAction(.next_track); // move to track 3
    try std.testing.expectEqual(@as(u32, 3), dap.currentTrack().?.id);

    const saves_before = tracker.saves;
    dap.handleAction(.toggle_shuffle);
    try std.testing.expect(dap.shuffle);
    try std.testing.expectEqual(saves_before + 1, tracker.saves);
    // Currently playing track 3 stays pinned at queue[0] (queue_index == 0).
    try std.testing.expectEqual(@as(usize, 0), dap.queue_index);
    try std.testing.expectEqual(@as(u32, 3), dap.currentTrack().?.id);

    // Every track 1..8 appears exactly once in the shuffled permutation and order differs from natural 1..8.
    var seen: [9]bool = @splat(false);
    var differs = false;
    for (dap.queue[0..dap.queue_len], 0..) |qid, idx| {
        try std.testing.expect(qid >= 1 and qid <= 8);
        try std.testing.expect(!seen[qid]);
        seen[qid] = true;
        if (qid != dap.natural_queue[idx]) differs = true;
    }
    try std.testing.expect(differs);

    // Stepping forward through the entire shuffled queue visits all 8 tracks without duplicates,
    // and retreating returns to the exact previous shuffled track.
    var visited: [8]u32 = undefined;
    visited[0] = dap.currentTrack().?.id;
    for (1..8) |step| {
        dap.handleAction(.next_track);
        visited[step] = dap.currentTrack().?.id;
    }
    try std.testing.expectEqualSlices(u32, dap.queue[0..8], &visited);
    dap.handleAction(.prev_track);
    try std.testing.expectEqual(visited[6], dap.currentTrack().?.id);
    const active_before_unshuffle = dap.currentTrack().?.id;

    // Turning shuffle OFF restores exact natural order 1..8 while pinning active_before_unshuffle.
    const saves_before_off = tracker.saves;
    dap.handleAction(.toggle_shuffle);
    try std.testing.expect(!dap.shuffle);
    try std.testing.expectEqual(saves_before_off + 1, tracker.saves);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, dap.queue[0..8]);
    try std.testing.expectEqual(active_before_unshuffle, dap.currentTrack().?.id);
    try std.testing.expectEqual(@as(usize, active_before_unshuffle - 1), dap.queue_index);

    // Loading a new album while shuffle is already ON shuffles immediately.
    dap.handleAction(.toggle_shuffle);
    dap.handleAction(.{ .play_album = "Album" });
    try std.testing.expectEqual(@as(u32, 1), dap.currentTrack().?.id);
    var album_differs = false;
    for (dap.queue[0..8], 0..) |qid, idx| {
        if (qid != idx + 1) album_differs = true;
    }
    try std.testing.expect(album_differs);
}

test "dap app enforces IEM hot-swap mute/pause/safe-floor, safety modals, fast_du skip, and signal refresh gating" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "T1", .artist = "A", .album = "B", .duration_ms = 200_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "T2", .artist = "A", .album = "B", .duration_ms = 200_000 });
    dap.handleAction(.{ .play_artist = "A" });
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    // Honest BAL cap matches hardware -12.0 dB default (step 175).
    try std.testing.expectEqual(dsp.VolumeControl.bal_route_cap_step, dap.dsp_state.volume.limit_step);
    dap.handleAction(.{ .volume_up = 80 });
    try std.testing.expectEqual(dsp.VolumeControl.bal_route_cap_step, dap.dsp_state.volume.step);

    // Signal telemetry while on Now Playing must NOT thrash E-Ink with dirty_refresh.
    _ = dap.consumeRefreshHint();
    dap.handleAction(.{ .update_signal = .{ .rms_dbfs_dc = -180 } });
    try std.testing.expectEqual(RefreshHint.none, dap.consumeRefreshHint());

    // Rapid track skip uses fast_du instead of full-flash quality_gc16.
    dap.handleAction(.next_track);
    try std.testing.expectEqual(RefreshHint.fast_du, dap.consumeRefreshHint());
    dap.handleAction(.prev_track);
    try std.testing.expectEqual(RefreshHint.fast_du, dap.consumeRefreshHint());

    // Desktop-HV confirmation modal gates desktop enable cleanly.
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .bal_jack_inserted = true } });
    dap.handleAction(.request_desktop_hv_confirm);
    try std.testing.expectEqual(SafetyConfirmModal.confirm_desktop_hv, dap.safety_modal);
    try std.testing.expectEqual(output.AmpMode.portable, dap.out_ctrl.amp_mode);
    dap.handleAction(.confirm_safety_modal);
    try std.testing.expectEqual(SafetyConfirmModal.none, dap.safety_modal);
    try std.testing.expectEqual(output.AmpMode.desktop, dap.out_ctrl.amp_mode);

    // Unplugging 4.4mm jack auto-pauses, auto-mutes, demotes Desktop-HV, and drops volume to safe floor (-30 dB).
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .bal_jack_inserted = false } });
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);
    try std.testing.expect(dap.dsp_state.volume.muted);
    try std.testing.expectEqual(output.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expect(dap.dsp_state.volume.step <= dsp.VolumeControl.safe_floor_step);
}
