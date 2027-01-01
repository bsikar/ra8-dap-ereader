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
const gapless_mod = @import("gapless.zig");
const lib_nav_mod = @import("library_nav.zig");
const app_helpers = @import("app_helpers.zig");
const sheets_mod = @import("sheets.zig");
pub const max_queue_len: usize = 1024;
pub const Screen = enum(u8) {
    library,
    now_playing,
    eq_editor,
    output_amp,
    recorder,
    usb_dac,
};
pub const ActiveDrawer = enum(u8) { none, queue, overflow, filter_picker, dual_jack };
pub const SleepTimerMode = enum(u8) {
    off,
    min_15,
    min_30,
    min_45,
    min_60,
    min_90,
    end_of_track,

    pub fn next(self: SleepTimerMode) SleepTimerMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 7));
    }

    pub fn label(self: SleepTimerMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .min_15 => "15 min",
            .min_30 => "30 min",
            .min_45 => "45 min",
            .min_60 => "60 min",
            .min_90 => "90 min",
            .end_of_track => "End of Track",
        };
    }

    pub fn toBoardPreset(self: SleepTimerMode) @import("board").dap_extras.SleepPreset {
        return switch (self) {
            .off => .off,
            .min_15 => .min_15,
            .min_30 => .min_30,
            .min_45 => .min_45,
            .min_60 => .min_60,
            .min_90 => .min_90,
            .end_of_track => .end_of_track,
        };
    }
};
pub const RouteProfile = struct {
    volume_step: u8 = dsp.VolumeControl.default_safe_step,
    max_volume_lock: u8 = dsp.VolumeControl.max_step,
    high_gain: bool = false,
    amp_mode: output.AmpMode = .portable,
    eq_preset: dsp.EqPreset = .flat,
    dac_filter: dsp.DacFilterPreset = .linear_phase_fast_apodizing,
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
    stride_bytes: u16 = 0,
    pixels_gray4: ?[]const u8 = null,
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
    bitrate_kbps: u32 = 0,
    total_bytes: usize = 0,
    pcm_data_offset: usize = 0,
    pcm_data_len: usize = 0,
    cover_art_pixels: ?[]const u8 = null,
    cover_art_w: u16 = 0,
    cover_art_h: u16 = 0,
    cover_art_stride: u16 = 0,
};
/// Zero-heap SD track loader / chunk streamer hook bound by `hw_services.zig`.
pub const TrackLoaderHook = struct {
    ctx: ?*anyopaque = null,
    load_track_fn: *const fn (ctx: ?*anyopaque, track: *const library.TrackMeta, start_ms: u32) TrackLoadError!LoadedTrackInfo,
    stream_chunk_fn: ?*const fn (ctx: ?*anyopaque, track_id: u32, byte_offset: usize, dst: []u8) TrackLoadError!usize = null,
    on_seek_fn: ?*const fn (ctx: ?*anyopaque, track_id: u32, position_ms: u32) void = null,
    preload_next_fn: ?*const fn (ctx: ?*anyopaque, track: *const library.TrackMeta) TrackLoadError!LoadedTrackInfo = null,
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
    lib_jump_letter: u8,
    drill_artist: []const u8,
    drill_album: struct { name: []const u8, from_artist: bool },
    drill_folder: []const u8,
    drill_back,
    play_drilled_all,
    open_group_action_sheet: struct { kind: lib_nav_mod.GroupTargetKind, name: []const u8, id: u16, fallback_track_id: u32 },
    dismiss_track_error,
    skip_failed_track,
    open_drawer: ActiveDrawer,
    close_drawer,
    queue_jump_index: usize,
    queue_remove_index: usize,
    queue_clear,
    cycle_sleep_timer,
    ab_loop_tap,
    toggle_favorite,
    adjust_balance: i8,
    reset_balance,
    toggle_mono_downmix,
    set_user_max_vol_lock: u8,
    eq_reset_flat,
    eq_save_custom,
    eq_freq_step: bool,
    eq_q_step: bool,
    eq_cycle_kind,
    cycle_sidetone,
    toggle_uac2_profile,
    cycle_usb_data_port,
    toggle_desk_meters,
    rearm_amp_oc,
    recorder_start_auto_gain,
    recorder_toggle_headset_mic,
    recorder_play_clip: usize,
    recorder_delete_clip: usize,
    play_genre: []const u8,
    drill_genre: []const u8,
    play_file_path: []const u8,
    toggle_favorite_id: u32,
    toggle_current_favorite,
    open_search,
    set_search_query: []const u8,
    clear_search,
    open_up_next,
    close_sheet,
    queue_jump: usize,
    queue_remove: usize,
    queue_move_up: usize,
    queue_move_down: usize,
    queue_clear_upcoming,
    queue_save_as_playlist,
    open_playlist_editor: u16,
    playlist_create,
    playlist_add_current: u16,
    playlist_remove_at: usize,
    playlist_delete: u16,
    cycle_playback_speed,
    set_playback_speed: u8,
    skip_back_15s,
    skip_fwd_30s,
    open_bookmarks,
    add_audiobook_bookmark,
    jump_audiobook_bookmark: usize,
    remove_audiobook_bookmark: usize,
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
    active_drawer: ActiveDrawer = .none,
    queue_scroll_offset: usize = 0,
    modal_track_id: u32 = 0,
    sleep_timer_mode: SleepTimerMode = .off,
    sleep_timer: @import("board").dap_extras.SleepTimer = .{},
    ab_loop: @import("board").dap_extras.AbLoopState = .{},
    route_profiles: [4]RouteProfile = @splat(.{}),
    favorite_ids: [32]u32 = @splat(0),
    favorite_count: usize = 0,
    meter_last_refresh_ms: u32 = 0,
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
    cmd_queue: sheets_mod.CommandQueue(DaemonCommand, 16) = .{},
    command_seq: u32 = 0,
    playback_speed_pct: u8 = 100,
    sheets: sheets_mod.SheetController = .{},
    file_path_open_ctx: ?*anyopaque = null,
    file_path_open_fn: ?*const fn (ctx: ?*anyopaque, app: *DapApp, path: []const u8) bool = null,
    playlist_save_ctx: ?*anyopaque = null,
    playlist_save_fn: ?*const fn (ctx: ?*anyopaque, pl: *const library.Playlist) void = null,
    track_loader: ?TrackLoaderHook = null,
    loaded_track: ?LoadedTrackInfo = null,
    track_load_error: ?TrackLoadError = null,
    track_load_error_title_buf: [64]u8 = @splat(0),
    track_load_error_title_len: u8 = 0,
    gapless: gapless_mod.GaplessController = .{},
    lib_nav: lib_nav_mod.LibraryViewStack = .{},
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
    pub fn setFilePathOpenHook(self: *DapApp, ctx: ?*anyopaque, cb: ?*const fn (?*anyopaque, *DapApp, []const u8) bool) void {
        self.file_path_open_ctx = ctx;
        self.file_path_open_fn = cb;
    }
    pub fn setPlaylistSaveHook(self: *DapApp, ctx: ?*anyopaque, cb: ?*const fn (?*anyopaque, *const library.Playlist) void) void {
        self.playlist_save_ctx = ctx;
        self.playlist_save_fn = cb;
    }
    pub fn hasPendingCommands(self: *const DapApp) bool {
        return !self.cmd_queue.isEmpty() or self.last_command.kind != .none;
    }
    pub fn pendingCommandCount(self: *const DapApp) usize {
        return self.cmd_queue.len();
    }
    pub fn peekCommand(self: *const DapApp) ?DaemonCommand {
        return self.cmd_queue.peek();
    }
    pub fn popCommand(self: *DapApp) ?DaemonCommand {
        const out = self.cmd_queue.pop();
        if (self.cmd_queue.isEmpty()) self.last_command.kind = .none;
        return out;
    }
    /// Replaces the music library index from SD `/MUSIC` scan entries without heap allocation.
    /// Preserves playback if the active track ID remains present; otherwise stops cleanly.
    pub fn syncLibraryFromSd(self: *DapApp, tracks: []const library.TrackSpec) usize {
        return app_helpers.syncLibraryFromSd(self, tracks);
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
    pub fn trackLoadErrorTitle(self: *const DapApp) []const u8 {
        return self.track_load_error_title_buf[0..self.track_load_error_title_len];
    }
    pub fn currentLibOffset(self: *const DapApp) usize {
        return self.lib_nav.currentOffset(self.browse_tab);
    }
    pub fn currentLibraryItemCount(self: *const DapApp) usize {
        return self.lib_nav.itemCount(&self.lib, self.browse_tab);
    }
    pub fn syncCpu1PlayedFrames(self: *DapApp, total_tx_frames: u32) void {
        const ev = self.gapless.advanceCpu1Frames(total_tx_frames, self.playback == .playing and self.queue_len > 0);
        if (self.playback == .playing and self.queue_len > 0 and self.gapless.sample_clock_active) {
            self.position_ms = @min(self.gapless.positionMs(), if (self.duration_ms > 0) self.duration_ms else std.math.maxInt(u32));
        }
        self.handleGaplessSeamEvent(ev);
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
        app_helpers.pushScreen(self, next_screen);
    }
    pub fn handleAction(self: *DapApp, action: Action) void {
        switch (action) {
            .open_screen => |scr| {
                self.track_modal = .none;
                self.pushScreen(scr);
            },
            .back => app_helpers.handleBack(self),
            .select_browse_tab => |tab| self.switchBrowseTab(tab),
            .next_browse_tab => self.switchBrowseTab(self.browse_tab.next()),
            .prev_browse_tab => self.switchBrowseTab(self.browse_tab.prev()),
            .play_track_id => |tid| self.loadSingleAndPlay(tid),
            .play_artist => |art| self.playGroup(.artist, art, 0),
            .play_album => |alb| self.playGroup(.album, alb, 0),
            .play_folder => |fld| self.playGroup(.folder, fld, 0),
            .play_cue_sheet => |cue_id| self.playGroup(.cue_sheet, "", cue_id),
            .play_playlist => |pl_id| self.playGroup(.playlist, "", pl_id),
            .open_track_action_sheet => |tid| {
                if (self.lib.findTrack(tid) == null) return;
                self.lib_nav.clearModalGroup();
                self.modal_track_id = tid;
                self.track_modal = .action_sheet;
                self.dirty_refresh = .fast_du;
            },
            .open_group_action_sheet => |g| {
                self.lib_nav.setModalGroup(g.kind, g.name, g.id);
                self.modal_track_id = g.fallback_track_id;
                self.track_modal = .action_sheet;
                self.dirty_refresh = .fast_du;
            },
            .dismiss_track_modal => {
                if (self.track_modal != .none) {
                    self.track_modal = .none;
                    self.lib_nav.clearModalGroup();
                    self.dirty_refresh = .fast_du;
                }
            },
            .track_action_play_now => self.applyTrackModalQueueOp(.play_now),
            .track_action_play_next => self.applyTrackModalQueueOp(.play_next),
            .track_action_add_to_queue => self.applyTrackModalQueueOp(.append),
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
            .eq_select_next_band, .eq_select_prev_band, .eq_adjust_band, .toggle_eq, .cycle_crossfeed, .cycle_loudness, .cycle_dac_filter, .select_dac_filter, .toggle_thd_comp, .adjust_thd_c2, .adjust_thd_c3, .adjust_rg_preamp => _ = app_helpers.handleDspOrRecorderAction(self, action),
            .select_output_route => |route| {
                self.saveCurrentRouteProfile();
                const res = self.out_ctrl.setRoute(route);
                if (res.accepted) {
                    self.restoreRouteProfile(route);
                    if (route == .usb_dac) self.screen = .usb_dac;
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
            .recorder_start, .recorder_pause, .recorder_stop_save, .recorder_select_source, .recorder_gain_delta, .recorder_toggle_hpf, .recorder_toggle_mute, .mic_mute_chord, .recorder_set_mute, .recorder_ptt_set, .request_desktop_hv_confirm, .request_fixed_line_out_confirm, .confirm_safety_modal, .cancel_safety_modal => _ = app_helpers.handleDspOrRecorderAction(self, action),
            .lib_page_prev => {
                self.lib_page_offset = self.lib_nav.pagePrev(self.browse_tab, 12);
                self.dirty_refresh = .fast_du;
            },
            .lib_page_next => {
                const t = self.currentLibraryItemCount();
                self.lib_page_offset = self.lib_nav.pageNext(self.browse_tab, 12, if (t > 0) t else 1024);
                self.dirty_refresh = .fast_du;
            },
            .lib_jump_letter => |ch| {
                self.jumpLibraryToLetter(ch);
                self.dirty_refresh = .fast_du;
            },
            .drill_artist => |art| {
                self.lib_nav.pushArtist(art);
                self.lib_page_offset = 0;
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .drill_album => |d| {
                self.lib_nav.pushAlbum(d.name, d.from_artist);
                self.lib_page_offset = 0;
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .drill_folder => |fld| {
                self.lib_nav.pushFolder(fld);
                self.lib_page_offset = 0;
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .drill_back => if (self.lib_nav.pop()) {
                self.lib_page_offset = self.lib_nav.currentOffset(self.browse_tab);
                self.selected_index = self.lib_page_offset;
                self.dirty_refresh = .fast_du;
            },
            .play_drilled_all => self.playDrilledAll(),
            .dismiss_track_error => {
                self.track_load_error = null;
                self.track_load_error_title_len = 0;
                self.dirty_refresh = .fast_du;
            },
            .skip_failed_track => {
                self.track_load_error = null;
                self.track_load_error_title_len = 0;
                self.advanceTrack(false);
            },
            else => _ = app_helpers.handleExtendedAction(self, action),
        }
    }

    pub fn activeFaultBannerText(self: *const DapApp) ?[]const u8 {
        return app_helpers.activeFaultBannerText(self);
    }
    pub fn sleepTimerLabel(self: *const DapApp) []const u8 {
        return self.sleep_timer_mode.label();
    }
    pub fn abLoopLabel(self: *const DapApp) []const u8 {
        return app_helpers.abLoopLabel(self);
    }
    pub fn isCurrentTrackFavorite(self: *const DapApp) bool {
        return app_helpers.isCurrentTrackFavorite(self);
    }
    pub fn saveCurrentRouteProfile(self: *DapApp) void {
        app_helpers.saveCurrentRouteProfile(self);
    }
    pub fn restoreRouteProfile(self: *DapApp, route: output.OutputRoute) void {
        app_helpers.restoreRouteProfile(self, route);
    }
    pub fn tick(self: *DapApp, dt_ms: u32) void {
        if (self.recorder.backend_attached and self.recorder.state == .recording) {
            self.recorder.tick(dt_ms, null);
        }
        app_helpers.tickSleepTimer(self, dt_ms);
        if (self.playback != .playing or self.queue_len == 0) return;
        if (self.gapless.sample_clock_active) return;
        const eff_dt: u32 = if (self.playback_speed_pct != 100 and self.playback_speed_pct >= 75)
            @max(@as(u32, @intCast((@as(u64, dt_ms) * self.playback_speed_pct) / 100)), 1)
        else
            dt_ms;
        const next_pos: u64 = @as(u64, self.position_ms) + eff_dt;
        const ev = self.gapless.advanceFallbackMs(eff_dt);
        if (ev == .seam_crossed or (self.duration_ms > 0 and next_pos >= self.duration_ms)) {
            if (ev == .seam_crossed) self.handleGaplessSeamEvent(ev) else self.advanceTrack(true);
            return;
        }
        self.position_ms = @intCast(@min(next_pos, std.math.maxInt(u32)));
        if (self.ab_loop.shouldSeekToA(self.position_ms)) |loop_a| {
            self.seekTo(loop_a);
            return;
        }
        if (ev == .prebuffer_trigger) self.handleGaplessSeamEvent(ev);
        if (self.gapless_enabled and self.duration_ms > 5_000 and
            self.duration_ms - self.position_ms <= 5_000 and
            self.nextQueuedTrackId() != null)
        {
            self.prestageNextTrack();
            self.gapless_status = .armed;
        }
    }
    pub fn updateSignalTelemetry(self: *DapApp, sig: output.AudioSignalTelemetry) void {
        self.handleAction(.{ .update_signal = sig });
    }
    pub fn feedRecorderPeak(self: *DapApp, dt_ms: u32, measured_peak_tenths: i16) void {
        if (!self.recorder.backend_attached) return;
        if (self.recorder.state == .recording) {
            self.recorder.tick(dt_ms, measured_peak_tenths);
        }
        self.recorder.feedStandbyPeak(dt_ms, measured_peak_tenths);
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
    pub noinline fn loadQueueAndPlay(self: *DapApp, track_ids: []const u32, start_index: usize) void {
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
    pub noinline fn startCurrentTrack(self: *DapApp, seamless_gapless: bool) void {
        const track = self.currentTrack() orelse {
            self.playback = .stopped;
            self.loaded_track = null;
            return;
        };
        const tid = track.id;
        const is_cue = track.isVirtualCue();
        const saved_bm = if (track.is_audiobook) self.sheets.bookmarks.findResume(tid) else null;
        if (saved_bm) |bm| self.playback_speed_pct = bm.speed_pct;
        const start_pos = if (track.is_audiobook)
            (if (saved_bm) |bm| @max(bm.position_ms, track.resume_position_ms) else track.resume_position_ms)
        else if (is_cue)
            0
        else
            track.cue_offset_ms;
        const load_start_ms = if (is_cue) track.cue_offset_ms else start_pos;
        self.duration_ms = if (is_cue) (track.cue_end_ms - track.cue_offset_ms) else track.duration_ms;
        self.position_ms = start_pos;
        self.track_load_error = null;
        if (self.track_loader) |hook| {
            const pre_opt = if (seamless_gapless) self.gapless.consumePrestaged(tid) else null;
            const info: LoadedTrackInfo = if (pre_opt) |ps| .{
                .track_id = ps.track_id,
                .sample_rate_hz = ps.sample_rate_hz,
                .channels = ps.channels,
                .bits_per_sample = ps.bit_depth,
                .duration_ms = ps.duration_ms,
                .pcm_data_len = ps.pcm_data_len,
            } else hook.load_track_fn(hook.ctx, track, load_start_ms) catch |err| {
                self.track_load_error = err;
                const tn = @min(track.title().len, self.track_load_error_title_buf.len);
                @memcpy(self.track_load_error_title_buf[0..tn], track.title()[0..tn]);
                self.track_load_error_title_len = @intCast(tn);
                self.loaded_track = null;
                self.playback = .stopped;
                self.dirty_refresh = .fast_du;
                self.notifyStateChanged();
                return;
            };
            const eff_codec = info.codec orelse track.codec;
            const resolved_dur_ms = if (is_cue)
                (track.cue_end_ms - track.cue_offset_ms)
            else
                gapless_mod.resolveDurationMsForCodec(eff_codec, info.duration_ms, info.pcm_data_len, info.sample_rate_hz, info.channels, info.bits_per_sample, info.bitrate_kbps);
            self.loaded_track = info;
            if (resolved_dur_ms > 0) self.duration_ms = resolved_dur_ms;
            if (self.lib.findTrackMut(tid)) |mut_tr| {
                if (info.codec) |c| mut_tr.codec = c;
                if (info.sample_rate_hz > 0) mut_tr.sample_rate_hz = info.sample_rate_hz;
                if (info.bits_per_sample > 0) mut_tr.bit_depth = info.bits_per_sample;
                if (info.bitrate_kbps > 0) mut_tr.bitrate_kbps = info.bitrate_kbps;
                if (info.total_bytes > 0 and mut_tr.file_size_bytes == 0) mut_tr.file_size_bytes = @intCast(@min(info.total_bytes, std.math.maxInt(u32)));
                if (info.cover_art_pixels != null) mut_tr.has_cover_art = true;
                if (resolved_dur_ms > 0 and !is_cue) mut_tr.duration_ms = resolved_dur_ms;
            }
        } else {
            self.loaded_track = null;
        }
        const refreshed = self.currentTrack() orelse return;
        self.dsp_state.active_replay_gain = refreshed.replay_gain;
        self.playback = if (self.out_ctrl.emergency_muted) .paused else .playing;
        const lt_cov = self.loaded_track;
        const cov_pix = if (lt_cov) |x| x.cover_art_pixels else null;
        self.cover_art = .{
            .track_id = refreshed.id,
            .available = (cov_pix != null) or refreshed.has_cover_art,
            .requested = refreshed.has_cover_art,
            .decoded_generation = self.cover_art.decoded_generation +% 1,
            .width_px = if (lt_cov != null and lt_cov.?.cover_art_w > 0) lt_cov.?.cover_art_w else 420,
            .height_px = if (lt_cov != null and lt_cov.?.cover_art_h > 0) lt_cov.?.cover_art_h else 420,
            .stride_bytes = if (lt_cov) |x| x.cover_art_stride else 0,
            .pixels_gray4 = cov_pix,
        };
        const lt = self.loaded_track;
        const cur_h = gapless_mod.GaplessController.buildHandoff(
            refreshed,
            if (lt) |x| x.sample_rate_hz else 0,
            if (lt) |x| x.bits_per_sample else 0,
            if (lt) |x| x.channels else 0,
            self.duration_ms,
            if (lt) |x| x.pcm_data_len else 0,
        );
        self.gapless.startTrack(cur_h, app_helpers.buildNextHandoff(self), self.position_ms);
        self.gapless_status = if (!self.gapless_enabled)
            .disabled
        else if (seamless_gapless)
            .transitioned
        else if (self.nextQueuedTrackId() != null)
            .preloading_next
        else
            .idle;
        if (!seamless_gapless) {
            self.emit(.{ .kind = .play_track, .track_id = refreshed.id, .position_ms = self.position_ms });
        }
        self.notifyStateChanged();
    }
    fn advanceTrack(self: *DapApp, from_eof: bool) void {
        if (self.queue_len == 0) return;
        self.persistCurrentAudiobookBookmark();
        if (from_eof and app_helpers.handleSleepEndOfTrack(self)) return;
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
        self.gapless.seekMs(self.position_ms);
        const tid = self.queue[self.queue_index];
        const seek_abs_ms = if (self.currentTrack()) |ct| (if (ct.isVirtualCue()) ct.cue_offset_ms +| self.position_ms else self.position_ms) else self.position_ms;
        if (self.track_loader) |hook| {
            if (hook.on_seek_fn) |seek_fn| {
                seek_fn(hook.ctx, tid, seek_abs_ms);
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
    fn prestageNextTrack(self: *DapApp) void {
        app_helpers.prestageNextTrack(self);
    }
    fn handleGaplessSeamEvent(self: *DapApp, ev: gapless_mod.SeamEvent) void {
        switch (ev) {
            .none => {},
            .prebuffer_trigger => self.prestageNextTrack(),
            .seam_crossed, .queue_ended => self.advanceTrack(true),
        }
    }
    fn jumpLibraryToLetter(self: *DapApp, letter: u8) void {
        app_helpers.jumpLibraryToLetter(self, letter);
    }
    pub fn refreshGaplessState(self: *DapApp) void {
        app_helpers.refreshGaplessState(self);
    }
    fn persistCurrentAudiobookBookmark(self: *DapApp) void {
        app_helpers.persistCurrentAudiobookBookmark(self);
    }
    pub fn persistAudiobookPublic(self: *DapApp) void {
        app_helpers.persistCurrentAudiobookBookmark(self);
    }
    pub fn startCurrentTrackPublic(self: *DapApp, seamless_gapless: bool) void {
        self.startCurrentTrack(seamless_gapless);
    }
    pub fn playGroupPublic(self: *DapApp, kind: lib_nav_mod.GroupTargetKind, name: []const u8, id: u16) void {
        app_helpers.playGroup(self, kind, name, id);
    }
    fn switchBrowseTab(self: *DapApp, tab: library.BrowseTab) void {
        app_helpers.switchBrowseTab(self, tab);
    }
    pub fn syncDspDirty(self: *DapApp) void {
        self.emit(.{ .kind = .sync_dsp });
        self.dirty_refresh = .fast_du;
        self.notifyStateChanged();
    }
    noinline fn playDrilledAll(self: *DapApp) void {
        app_helpers.playDrilledAll(self);
    }
    noinline fn playGroup(self: *DapApp, kind: lib_nav_mod.GroupTargetKind, name: []const u8, id: u16) void {
        app_helpers.playGroup(self, kind, name, id);
    }
    noinline fn applyTrackModalQueueOp(self: *DapApp, op: app_helpers.TrackModalQueueOp) void {
        app_helpers.applyTrackModalQueueOp(self, op);
    }
    pub fn emit(self: *DapApp, cmd: DaemonCommand) void {
        self.last_command = cmd;
        self.cmd_queue.push(cmd);
        self.command_seq +%= 1;
    }
    pub fn notifyStateChanged(self: *DapApp) void {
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

test "w9-er-audio-hw-bt integration: PEQ/AutoEQ, balance/mono, per-output profiles, USB-DAC, recorder standby/clips, sleep/AB-loop, faults" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "Track One", .artist = "Artist", .album = "Album", .duration_ms = 120_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Track Two", .artist = "Artist", .album = "Album", .duration_ms = 120_000 });
    dap.handleAction(.{ .play_track_id = 1 });

    // Per-output remembered profile & Max-Volume Lock (RA8FW-2368)
    dap.handleAction(.{ .select_output_route = .se_3_5mm });
    dap.handleAction(.{ .set_user_max_vol_lock = 140 });
    dap.dsp_state.volume.setStep(150);
    try std.testing.expectEqual(@as(u8, 140), dap.dsp_state.volume.step);
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .select_output_route = .se_3_5mm });
    try std.testing.expectEqual(@as(u8, 140), dap.dsp_state.volume.user_max_lock_step);

    // Balance & Mono Downmix (RA8FW-2369)
    dap.handleAction(.{ .adjust_balance = 4 });
    try std.testing.expectEqual(@as(i8, 4), dap.dsp_state.balance_half_db);
    dap.handleAction(.toggle_mono_downmix);
    try std.testing.expect(dap.dsp_state.mono_downmix);
    dap.handleAction(.reset_balance);
    try std.testing.expectEqual(@as(i8, 0), dap.dsp_state.balance_half_db);

    // PEQ Freq/Q/Type/Reset/Save & AutoEQ import (RA8FW-2558, RA8FW-2593, RA8FW-2649)
    dap.handleAction(.{ .eq_freq_step = true });
    dap.handleAction(.{ .eq_q_step = true });
    dap.handleAction(.eq_cycle_kind);
    try std.testing.expect(dap.dsp_state.peq_active);
    dap.handleAction(.eq_save_custom);
    try std.testing.expect(dap.dsp_state.has_saved_custom);
    dap.handleAction(.eq_reset_flat);
    try std.testing.expectEqual(dsp.EqPreset.flat, dap.dsp_state.preset);
    try std.testing.expect(dap.dsp_state.importAutoEqTxt("HD800S", "Preamp: -6.0 dB\nFilter 1: ON PK Fc 1000 Hz Gain 3.0 dB Q 1.41\n"));
    try std.testing.expect(dap.dsp_state.peq_active);

    // USB-DAC auto-enter, Sidetone, UAC2 profile, Data port (RA8FW-2328, RA8FW-2339, RA8FW-2340, RA8FW-2327)
    dap.handleAction(.{ .select_output_route = .usb_dac });
    try std.testing.expectEqual(Screen.usb_dac, dap.screen);
    dap.handleAction(.cycle_sidetone);
    dap.handleAction(.toggle_uac2_profile);
    dap.handleAction(.cycle_usb_data_port);
    try std.testing.expect(dap.out_ctrl.sidetone_level != .off);

    // SleepTimer end_of_track & A-B Loop (RA8FW-2372)
    dap.handleAction(.ab_loop_tap);
    dap.position_ms = 20_000;
    dap.handleAction(.ab_loop_tap);
    try std.testing.expect(dap.ab_loop.active);
    dap.sleep_timer_mode = .end_of_track;
    dap.sleep_timer.setPreset(.end_of_track);
    dap.advanceTrack(true);
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);

    // Fault banner & OC Re-arm (RA8FW-2317, RA8FW-2540)
    dap.out_ctrl.setFaultClass(.recoverable_desktop_oc);
    try std.testing.expect(dap.activeFaultBannerText() != null);
    dap.handleAction(.rearm_amp_oc);
    try std.testing.expect(dap.activeFaultBannerText() == null);

    // Recorder standby peak-hold/CLIP/Auto-Gain, TRRS toast, Saved Clips play/delete (RA8FW-2337, RA8FW-2341, RA8FW-2596)
    dap.recorder.attachBackend(true);
    dap.handleAction(.{ .recorder_select_source = .inline_trrs_ctia });
    try std.testing.expect(dap.recorder.toastText() != null);
    dap.handleAction(.recorder_toggle_headset_mic);
    dap.handleAction(.{ .recorder_select_source = .inline_trrs_ctia });
    try std.testing.expectEqual(output.MicSource.inline_trrs_ctia, dap.recorder.source);
    dap.feedRecorderPeak(100, -2);
    try std.testing.expect(dap.recorder.clip_latched);
    dap.handleAction(.recorder_start);
    dap.tick(2000);
    dap.handleAction(.recorder_stop_save);
    try std.testing.expectEqual(@as(usize, 1), dap.recorder.clip_count);
    dap.handleAction(.{ .recorder_play_clip = 0 });
    try std.testing.expect(dap.recorder.playing_clip_id != null);
    dap.handleAction(.{ .recorder_delete_clip = 0 });
    try std.testing.expectEqual(@as(usize, 0), dap.recorder.clip_count);
}

test "RA8FW-2361/2363/2364/2365/2366/2373 virtual CUE, audiobooks, genres, favs, search, queue, IPC ring, bitrate" {
    var dap = DapApp.init();
    // 1. Real compressed bitrate vs uncompressed PCM (RA8FW-2373) & VBR duration math (RA8FW-2365)
    try dap.lib.addTrack(.{
        .id = 100,
        .title = "Compressed Song",
        .artist = "Radiohead",
        .album = "OK Computer",
        .genre = "Rock",
        .codec = .mp3,
        .sample_rate_hz = 44_100,
        .bit_depth = 16,
        .duration_ms = 240_000,
        .bitrate_kbps = 128,
    });
    try dap.lib.addTrack(.{
        .id = 101,
        .title = "Untagged FLAC",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .genre = "Jazz",
        .codec = .flac,
        .sample_rate_hz = 44_100,
        .bit_depth = 16,
        .duration_ms = 300_000,
    });
    try std.testing.expectEqual(@as(u32, 128), dap.lib.findTrack(100).?.estimatedBitrateKbps(2));
    try std.testing.expectEqual(@as(u32, 0), dap.lib.findTrack(101).?.estimatedBitrateKbps(2));
    try std.testing.expectEqual(@as(u32, 312_500), gapless_mod.resolveDurationMsForCodec(.mp3, 0, 5_000_000, 44_100, 2, 16, 128));
    try std.testing.expectEqual(@as(u32, 0), gapless_mod.resolveDurationMsForCodec(.flac, 0, 5_000_000, 44_100, 2, 16, 0));

    // 2. Genres, Favorites, Search, Up-Next Queue, Playlist editor (RA8FW-2364)
    var genres: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), dap.lib.collectUniqueGenres(&genres));
    var sids: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), dap.lib.searchTracks("jazz", &sids));
    try std.testing.expectEqual(@as(u32, 101), sids[0]);
    dap.handleAction(.{ .toggle_favorite_id = 100 });
    try std.testing.expectEqual(@as(usize, 1), dap.lib.collectFavorites(&sids));
    try std.testing.expectEqual(@as(u32, 100), sids[0]);

    // 3. Virtual CUE track preserves virtual duration even when backing file is 45 min (RA8FW-2361)
    try dap.lib.addTrack(.{
        .id = 200,
        .title = "Track 02 (CUE)",
        .artist = "CD Artist",
        .album = "Live CD",
        .codec = .flac,
        .duration_ms = 210_000,
        .cue_offset_ms = 180_000,
        .cue_end_ms = 390_000,
    });
    const CueLoader = struct {
        var last_start: u32 = 0;
        var last_seek: u32 = 0;
        fn load(_: ?*anyopaque, tr: *const library.TrackMeta, start_ms: u32) TrackLoadError!LoadedTrackInfo {
            last_start = start_ms;
            return .{ .track_id = tr.id, .codec = .flac, .sample_rate_hz = 44_100, .channels = 2, .bits_per_sample = 16, .duration_ms = 2_700_000 };
        }
        fn onSeek(_: ?*anyopaque, _: u32, pos_ms: u32) void {
            last_seek = pos_ms;
        }
    };
    dap.attachTrackLoader(.{ .load_track_fn = CueLoader.load, .on_seek_fn = CueLoader.onSeek });
    dap.handleAction(.{ .play_track_id = 200 });
    try std.testing.expectEqual(@as(u32, 180_000), CueLoader.last_start);
    try std.testing.expectEqual(@as(u32, 210_000), dap.duration_ms);
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);
    dap.handleAction(.{ .seek_to_ms = 30_000 });
    try std.testing.expectEqual(@as(u32, 210_000), CueLoader.last_seek);
    dap.attachTrackLoader(null);

    // 4. Audiobook -15s/+30s, speed 0.75x..2.0x, multi-timestamp bookmarks (RA8FW-2363)
    try dap.lib.addTrack(.{
        .id = 300,
        .title = "3-Hour Podcast",
        .artist = "Host",
        .album = "Podcasts",
        .is_audiobook = true,
        .duration_ms = 10_800_000,
    });
    dap.handleAction(.{ .play_track_id = 300 });
    dap.handleAction(.skip_fwd_30s);
    try std.testing.expectEqual(@as(u32, 30_000), dap.position_ms);
    dap.handleAction(.skip_back_15s);
    try std.testing.expectEqual(@as(u32, 15_000), dap.position_ms);
    dap.handleAction(.add_audiobook_bookmark);
    dap.handleAction(.cycle_playback_speed);
    try std.testing.expectEqual(@as(u8, 125), dap.playback_speed_pct);
    dap.handleAction(.{ .seek_to_ms = 5_000_000 });
    dap.handleAction(.{ .jump_audiobook_bookmark = 0 });
    try std.testing.expectEqual(@as(u32, 15_000), dap.position_ms);

    // 5. Multi-slot IPC command queue does not drop route switch on rapid Vol+ (RA8FW-2366)
    while (dap.popCommand() != null) {}
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .volume_up = 2 });
    dap.handleAction(.{ .volume_up = 2 });
    dap.handleAction(.{ .apply_eq_preset = .jazz });
    try std.testing.expectEqual(@as(usize, 3), dap.pendingCommandCount());
    try std.testing.expectEqual(DaemonCommandKind.set_output_route, dap.popCommand().?.kind);
    try std.testing.expectEqual(DaemonCommandKind.set_volume_half_db, dap.popCommand().?.kind);
    try std.testing.expectEqual(DaemonCommandKind.sync_dsp, dap.popCommand().?.kind);
    try std.testing.expect(!dap.hasPendingCommands());

    // 6. Direct play_file_path hook (RA8FW-2373)
    const PathHook = struct {
        var opened_len: usize = 0;
        fn open(_: ?*anyopaque, _: *DapApp, path: []const u8) bool {
            opened_len = path.len;
            return true;
        }
    };
    dap.setFilePathOpenHook(null, PathHook.open);
    dap.handleAction(.{ .play_file_path = "/MUSIC/Jazz/Sub/02_Blue.flac" });
    try std.testing.expectEqual(@as(usize, 28), PathHook.opened_len);
}
