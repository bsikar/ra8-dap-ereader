//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Home Launcher controller unifying the app grid (E-Reader,
//! Music/DAP, Camera, Settings + discovered `.fwapp` third-party apps),
//! recent activity feed, and pull-down quick-toggles shade.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const registry = @import("registry.zig");
const recent = @import("recent.zig");
const quick_shade = @import("quick_shade.zig");
const oobe_mod = @import("oobe.zig");

pub const max_audio_text_len: usize = 64;
pub const RadioControlHook = quick_shade.RadioControlHook;
pub const SettingsSection = quick_shade.SettingsSection;
pub const OpenSettingsSectionHook = quick_shade.OpenSettingsSectionHook;
pub const CleanRefreshHook = quick_shade.CleanRefreshHook;
pub const MicMuteHook = quick_shade.MicMuteHook;
pub const PocketHoldHook = quick_shade.PocketHoldHook;
pub const AudioControlHook = quick_shade.AudioControlHook;
pub const AirplaneModeHook = quick_shade.AirplaneModeHook;
pub const DarkModeHook = quick_shade.DarkModeHook;
pub const RotationLockHook = quick_shade.RotationLockHook;
pub const ShadeAudioCmd = quick_shade.ShadeAudioCmd;
pub const FrontlightPreset = quick_shade.FrontlightPreset;
pub const OobeState = oobe_mod.OobeState;

pub const AudioRouteChangeHook = struct {
    ctx: ?*anyopaque = null,
    on_route_changed_fn: *const fn (ctx: ?*anyopaque, route: quick_shade.AudioRoute) void,
};

pub const PlayPauseHook = struct {
    ctx: ?*anyopaque = null,
    toggle_play_pause_fn: *const fn (ctx: ?*anyopaque) void,
};

/// Honest live audio snapshot synced from CPU1 `AudioStatus` (zero-init safe).
pub const LiveAudioStatus = struct {
    playing: bool = false,
    title_buf: [max_audio_text_len]u8 = @splat(0),
    title_len: u8 = 0,
    artist_buf: [max_audio_text_len]u8 = @splat(0),
    artist_len: u8 = 0,
    route: quick_shade.AudioRoute = .se_3_5mm,
    desktop_amp_active: bool = false,
    volume_half_db: i16 = -40,
    volume_muted: bool = false,

    pub fn title(self: *const LiveAudioStatus) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn artist(self: *const LiveAudioStatus) []const u8 {
        return self.artist_buf[0..self.artist_len];
    }
};

/// Input payload for `LauncherApp.syncAudioStatus` from `src/main.zig`.
pub const AudioSyncUpdate = struct {
    playing: bool = false,
    title: []const u8 = "",
    artist: []const u8 = "",
    route: quick_shade.AudioRoute = .se_3_5mm,
    desktop_amp_active: bool = false,
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const LaunchIntent = struct {
    app_id_buf: [registry.max_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    pending: bool = false,

    pub fn appId(self: *const LaunchIntent) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
};

pub const Action = union(enum) {
    select_tile_index: usize,
    launch_selected,
    launch_app_id: []const u8,
    launch_recent_index: usize,
    next_page,
    prev_page,
    register_fwapp: registry.FwappDescriptor,
    unregister_fwapp: []const u8,
    record_activity: struct {
        kind: recent.ActivityKind,
        app_id: []const u8,
        label: []const u8,
        subtitle: []const u8,
        timestamp_s: u64,
    },
    clear_recent,
    shade_open,
    shade_close,
    shade_toggle,
    shade_set_warm: u8,
    shade_set_cool: u8,
    shade_step_warm: i8,
    shade_step_cool: i8,
    shade_frontlight_preset: quick_shade.FrontlightPreset,
    shade_toggle_wifi,
    shade_toggle_bt,
    shade_toggle_airplane,
    shade_toggle_dark_mode,
    shade_toggle_rotation_lock,
    shade_toggle_mic_mute,
    shade_toggle_pocket_hold,
    request_sleep,
    open_oobe,
    shade_audio_prev,
    shade_audio_play_pause,
    shade_audio_next,
    shade_volume_down,
    shade_volume_up,
    shade_toggle_mute,
    shade_clean_refresh,
    mini_bar_toggle_play_pause,
    open_settings_section: quick_shade.SettingsSection,
    shade_cycle_audio_route,
    shade_cycle_refresh_mode,
    shade_full_refresh,
};

pub const LauncherApp = struct {
    pub const app_id: []const u8 = "launcher";
    pub const app_title: []const u8 = "Home";

    reg: registry.AppRegistry = registry.AppRegistry.initWithFirstParty(),
    recent_feed: recent.RecentActivity = recent.RecentActivity.init(),
    shade: quick_shade.QuickShade = quick_shade.QuickShade.init(),
    oobe: OobeState = .{},
    live_audio: LiveAudioStatus = .{},
    play_pause_hook: ?PlayPauseHook = null,
    audio_route_hook: ?AudioRouteChangeHook = null,
    pending_launch: LaunchIntent = .{},
    nav_focus_visible: bool = false,
    sleep_requested: bool = false,
    dirty_refresh: RefreshHint = .quality_gc16,
    now_s: ?u64 = null,
    last_timestamp_s: u64 = 0,

    pub fn init() LauncherApp {
        return .{};
    }

    pub fn attachRadioControlHook(self: *LauncherApp, hook: RadioControlHook) void {
        self.shade.attachRadioControlHook(hook);
    }

    pub fn detachRadioControlHook(self: *LauncherApp) void {
        self.shade.detachRadioControlHook();
    }

    pub fn attachOpenSettingsSectionHook(self: *LauncherApp, hook: OpenSettingsSectionHook) void {
        self.shade.attachOpenSettingsSectionHook(hook);
    }

    pub fn detachOpenSettingsSectionHook(self: *LauncherApp) void {
        self.shade.detachOpenSettingsSectionHook();
    }

    pub fn attachCleanRefreshHook(self: *LauncherApp, hook: CleanRefreshHook) void {
        self.shade.attachCleanRefreshHook(hook);
    }

    pub fn detachCleanRefreshHook(self: *LauncherApp) void {
        self.shade.detachCleanRefreshHook();
    }

    pub fn attachMicMuteHook(self: *LauncherApp, hook: MicMuteHook) void {
        self.shade.attachMicMuteHook(hook);
    }

    pub fn detachMicMuteHook(self: *LauncherApp) void {
        self.shade.detachMicMuteHook();
    }

    pub fn syncMicStatus(self: *LauncherApp, active: bool, muted: bool) void {
        if (self.shade.syncMicStatus(active, muted)) {
            self.dirty_refresh = .fast_du;
        }
    }

    pub fn attachPocketHoldHook(self: *LauncherApp, hook: PocketHoldHook) void {
        self.shade.attachPocketHoldHook(hook);
    }

    pub fn attachAudioControlHook(self: *LauncherApp, hook: AudioControlHook) void {
        self.shade.attachAudioControlHook(hook);
    }

    pub fn attachAirplaneModeHook(self: *LauncherApp, hook: AirplaneModeHook) void {
        self.shade.attachAirplaneModeHook(hook);
    }

    pub fn attachDarkModeHook(self: *LauncherApp, hook: DarkModeHook) void {
        self.shade.attachDarkModeHook(hook);
    }

    pub fn attachRotationLockHook(self: *LauncherApp, hook: RotationLockHook) void {
        self.shade.attachRotationLockHook(hook);
    }

    pub fn consumeSleepRequest(self: *LauncherApp) bool {
        const req = self.sleep_requested;
        self.sleep_requested = false;
        return req;
    }

    /// Removes the most recent `.app_launch` entry if `launchApp` failed (e.g., unregistered `.fwapp`).
    pub fn rollbackFailedLaunch(self: *LauncherApp, id: []const u8) void {
        if (self.recent_feed.count == 0) return;
        const top = &self.recent_feed.items[0];
        if (top.kind == .app_launch and std.mem.eql(u8, top.appId(), id)) {
            var i: usize = 1;
            while (i < self.recent_feed.count) : (i += 1) {
                self.recent_feed.items[i - 1] = self.recent_feed.items[i];
            }
            self.recent_feed.count -= 1;
            self.dirty_refresh = .fast_du;
        }
    }

    pub fn syncAudioVolume(self: *LauncherApp, volume_half_db: i16, muted: bool) void {
        if (self.live_audio.volume_half_db != volume_half_db or self.live_audio.volume_muted != muted) {
            self.live_audio.volume_half_db = volume_half_db;
            self.live_audio.volume_muted = muted;
            if (self.shade.open and self.dirty_refresh == .none) self.dirty_refresh = .fast_du;
        }
    }

    pub fn attachAudioPlayPauseHook(self: *LauncherApp, hook: PlayPauseHook) void {
        self.play_pause_hook = hook;
    }
    pub fn attachAudioRouteHook(self: *LauncherApp, hook: AudioRouteChangeHook) void {
        self.audio_route_hook = hook;
    }

    pub fn detachAudioPlayPauseHook(self: *LauncherApp) void {
        self.play_pause_hook = null;
    }

    pub fn consumePendingSettingsSection(self: *LauncherApp) ?SettingsSection {
        return self.shade.consumePendingSettingsSection();
    }

    /// Updates the Launcher's live clock in seconds (e.g. `AppContext.uptime_ms / 1000`).
    pub fn setNowSeconds(self: *LauncherApp, now_s: u64) void {
        self.now_s = now_s;
    }

    /// Synchronizes live CPU1 `AudioStatus` into the Launcher mini-bar and route indicator.
    pub fn syncAudioStatus(self: *LauncherApp, status: AudioSyncUpdate) void {
        const title_n = ui_gfx.utf8SafeLen(status.title[0..@min(status.title.len, max_audio_text_len)]);
        const artist_n = ui_gfx.utf8SafeLen(status.artist[0..@min(status.artist.len, max_audio_text_len)]);
        const changed = (self.live_audio.playing != status.playing) or
            (self.live_audio.route != status.route) or
            (self.live_audio.desktop_amp_active != status.desktop_amp_active) or
            !std.mem.eql(u8, self.live_audio.title(), status.title[0..title_n]) or
            !std.mem.eql(u8, self.live_audio.artist(), status.artist[0..artist_n]) or
            !self.shade.audio_route_attached;

        self.live_audio.playing = status.playing;
        self.live_audio.route = status.route;
        self.live_audio.desktop_amp_active = status.desktop_amp_active;
        @memcpy(self.live_audio.title_buf[0..title_n], status.title[0..title_n]);
        self.live_audio.title_len = @intCast(title_n);
        @memcpy(self.live_audio.artist_buf[0..artist_n], status.artist[0..artist_n]);
        self.live_audio.artist_len = @intCast(artist_n);
        self.shade.audio_route = status.route;
        self.shade.audio_route_attached = true;
        self.shade.desktop_amp_active = status.desktop_amp_active;

        if (changed and self.dirty_refresh == .none) {
            self.dirty_refresh = .fast_du;
        }
    }

    pub fn handleAction(self: *LauncherApp, action: Action) void {
        switch (action) {
            .select_tile_index => |idx| {
                if (idx < self.reg.count) {
                    self.reg.selected_index = idx;
                    self.reg.page_index = idx / self.reg.itemsPerPage();
                    self.dirty_refresh = .fast_du;
                }
            },
            .launch_selected => {
                if (self.reg.selected_index < self.reg.count) {
                    const id = self.reg.entries[self.reg.selected_index].id();
                    self.emitLaunch(id, self.now_s);
                }
            },
            .launch_app_id => |id| {
                self.emitLaunch(id, self.now_s);
            },
            .launch_recent_index => |idx| {
                if (idx < self.recent_feed.count) {
                    const id = self.recent_feed.items[idx].appId();
                    self.emitLaunch(id, self.now_s);
                }
            },
            .next_page => {
                self.reg.nextPage();
                self.dirty_refresh = .quality_gc16;
            },
            .prev_page => {
                self.reg.prevPage();
                self.dirty_refresh = .quality_gc16;
            },
            .register_fwapp => |desc| {
                self.reg.registerFwapp(desc) catch return;
                self.dirty_refresh = .quality_gc16;
            },
            .unregister_fwapp => |id| {
                self.reg.unregisterFwapp(id) catch return;
                self.dirty_refresh = .quality_gc16;
            },
            .record_activity => |act| {
                self.last_timestamp_s = act.timestamp_s;
                self.recent_feed.record(act.kind, act.app_id, act.label, act.subtitle, act.timestamp_s);
                self.dirty_refresh = .fast_du;
            },
            .clear_recent => {
                self.recent_feed.clear();
                self.dirty_refresh = .fast_du;
            },
            .shade_open => {
                self.shade.setOpen(true);
                self.dirty_refresh = .fast_du;
            },
            .shade_close => {
                self.shade.setOpen(false);
                self.dirty_refresh = .quality_gc16;
            },
            .shade_toggle => {
                self.shade.toggleOpen();
                self.dirty_refresh = if (self.shade.open) .fast_du else .quality_gc16;
            },
            .shade_set_warm => |pct| {
                self.shade.setWarmPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .shade_set_cool => |pct| {
                self.shade.setCoolPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .shade_step_warm => |d| {
                self.shade.stepWarm(d);
                self.dirty_refresh = .fast_du;
            },
            .shade_step_cool => |d| {
                self.shade.stepCool(d);
                self.dirty_refresh = .fast_du;
            },
            .shade_frontlight_preset => |p| {
                self.shade.applyFrontlightPreset(p);
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_wifi => {
                self.shade.toggleWifi();
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_bt => {
                self.shade.toggleBt();
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_airplane => {
                self.shade.toggleAirplaneMode();
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_dark_mode => {
                self.shade.toggleDarkMode();
                ui_gfx.theme.setDarkMode(self.shade.dark_mode);
                self.dirty_refresh = .quality_gc16;
            },
            .shade_toggle_rotation_lock => {
                self.shade.toggleRotationLock();
                self.dirty_refresh = .fast_du;
            },
            .request_sleep => {
                self.sleep_requested = true;
                self.dirty_refresh = .quality_gc16;
            },
            .open_oobe => {
                self.oobe.start();
                self.shade.setOpen(false);
                self.dirty_refresh = .quality_gc16;
            },
            .shade_toggle_mic_mute => {
                self.shade.toggleMicMute();
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_pocket_hold => {
                self.shade.togglePocketHold();
                self.dirty_refresh = .fast_du;
            },
            .shade_audio_prev => {
                self.shade.requestAudioCmd(.prev_track);
                self.dirty_refresh = .fast_du;
            },
            .shade_audio_play_pause => {
                self.live_audio.playing = !self.live_audio.playing;
                if (self.play_pause_hook) |hook| {
                    hook.toggle_play_pause_fn(hook.ctx);
                } else {
                    self.shade.requestAudioCmd(.toggle_play_pause);
                }
                self.dirty_refresh = .fast_du;
            },
            .shade_audio_next => {
                self.shade.requestAudioCmd(.next_track);
                self.dirty_refresh = .fast_du;
            },
            .shade_volume_down => {
                self.live_audio.volume_half_db = @max(self.live_audio.volume_half_db - 2, -199);
                self.shade.requestAudioCmd(.volume_down);
                self.dirty_refresh = .fast_du;
            },
            .shade_volume_up => {
                self.live_audio.volume_half_db = @min(self.live_audio.volume_half_db + 2, 0);
                self.shade.requestAudioCmd(.volume_up);
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_mute => {
                self.live_audio.volume_muted = !self.live_audio.volume_muted;
                self.shade.requestAudioCmd(.toggle_mute);
                self.dirty_refresh = .fast_du;
            },
            .shade_clean_refresh => {
                self.shade.requestCleanRefresh();
                self.dirty_refresh = .quality_gc16;
            },

            .mini_bar_toggle_play_pause => {
                self.live_audio.playing = !self.live_audio.playing;
                if (self.play_pause_hook) |hook| {
                    hook.toggle_play_pause_fn(hook.ctx);
                }
                self.dirty_refresh = .fast_du;
            },
            .open_settings_section => |section| {
                self.shade.requestOpenSettingsSection(section);
                self.dirty_refresh = .quality_gc16;
            },
            .shade_cycle_audio_route => {
                self.shade.cycleAudioRoute();
                self.live_audio.route = self.shade.audio_route;
                self.live_audio.desktop_amp_active = self.shade.desktop_amp_active;
                if (self.audio_route_hook) |hook| {
                    hook.on_route_changed_fn(hook.ctx, self.shade.audio_route);
                }
                self.dirty_refresh = .fast_du;
            },
            .shade_cycle_refresh_mode => {
                self.shade.cycleRefreshMode();
                self.dirty_refresh = .fast_du;
            },
            .shade_full_refresh => {
                self.shade.requestFullRefresh();
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    /// Maps a portrait 1072x1448 viewport tap to a grid tile index (3x3 layout).
    pub fn hitTestGridTile(self: *const LauncherApp, x: u16, y: u16, viewport_w: u16, viewport_h: u16) ?usize {
        if (self.shade.open or viewport_w == 0 or viewport_h == 0) return null;
        if (x >= viewport_w or y >= viewport_h) return null;
        const grid_top: u16 = 48;
        const grid_bottom: u16 = @intCast((@as(u32, viewport_h) * 65) / 100);
        if (grid_bottom <= grid_top or y < grid_top or y >= grid_bottom) return null;

        const cols: u16 = self.reg.grid_cols;
        const rows: u16 = self.reg.grid_rows;
        if (cols == 0 or rows == 0) return null;
        const cell_w = viewport_w / cols;
        const cell_h = (grid_bottom - grid_top) / rows;
        if (cell_w == 0 or cell_h == 0) return null;

        const col: usize = @min(@as(usize, x / cell_w), @as(usize, cols - 1));
        const row: usize = @min(@as(usize, (y - grid_top) / cell_h), @as(usize, rows - 1));
        const local_idx = row * cols + col;
        const global_idx = self.reg.page_index * self.reg.itemsPerPage() + local_idx;
        if (global_idx >= self.reg.count) return null;
        return global_idx;
    }

    pub fn consumeLaunchIntent(self: *LauncherApp) ?[]const u8 {
        if (!self.pending_launch.pending) return null;
        self.pending_launch.pending = false;
        return self.pending_launch.appId();
    }

    pub fn consumeRefreshHint(self: *LauncherApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }

    pub fn emitLaunchAt(self: *LauncherApp, id: []const u8, now_s: ?u64) void {
        self.emitLaunch(id, now_s);
    }

    fn emitLaunch(self: *LauncherApp, id: []const u8, now_s: ?u64) void {
        const entry = self.reg.recordLaunch(id) orelse return;
        const n = @min(id.len, registry.max_id_len);
        @memcpy(self.pending_launch.app_id_buf[0..n], id[0..n]);
        self.pending_launch.app_id_len = @intCast(n);
        self.pending_launch.pending = true;
        self.shade.setOpen(false);
        const ts = now_s orelse self.now_s orelse self.last_timestamp_s;
        self.last_timestamp_s = ts;
        self.recent_feed.record(.app_launch, entry.id(), entry.title(), "Opened", ts);
        self.dirty_refresh = .quality_gc16;
    }
};

test "launcher grid hit-testing, fwapp launch, recent activity, and quick shade controls" {
    var home = LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.2.0",
        .signature_verified = true,
    } });
    try std.testing.expectEqual(@as(usize, 6), home.reg.count);

    // Hit test top-left (reader = 0), center (files = 4), and middle-right (notes.fwapp = 5) on 1072x1408 viewport.
    try std.testing.expectEqual(@as(?usize, 0), home.hitTestGridTile(100, 120, 1072, 1408));
    try std.testing.expectEqual(@as(?usize, 4), home.hitTestGridTile(500, 400, 1072, 1408));
    try std.testing.expectEqual(@as(?usize, 5), home.hitTestGridTile(850, 400, 1072, 1408));

    home.handleAction(.{ .select_tile_index = 5 });
    home.handleAction(.launch_selected);
    const launched = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("notes.fwapp", launched);
    const notes_entry = home.reg.find("notes.fwapp") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), notes_entry.launch_count);
    try std.testing.expectEqualStrings("notes.fwapp", home.recent_feed.items[0].appId());

    // Shade blocks background grid taps until closed.
    home.handleAction(.shade_open);
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.handleAction(.{ .shade_set_warm = 70 });
    home.handleAction(.shade_toggle_wifi);
    home.handleAction(.shade_cycle_audio_route);
    home.handleAction(.shade_clean_refresh);
    try std.testing.expect(home.shade.consumeManualRefresh());
    try std.testing.expectEqual(RefreshHint.quality_gc16, home.consumeRefreshHint());
    home.handleAction(.{ .open_settings_section = .wifi });
    try std.testing.expect(!home.shade.open);
    try std.testing.expectEqual(@as(?SettingsSection, .wifi), home.consumePendingSettingsSection());
    try std.testing.expectEqual(@as(u8, 70), home.shade.frontlight_warm_pct);
    try std.testing.expect(home.shade.wifi_enabled);
    try std.testing.expectEqual(quick_shade.AudioRoute.bal_4_4mm, home.shade.audio_route);
}

test "launcher hitTestGridTile rejects OOB coords, tiny viewports, zero grid, and saturates timestamp" {
    var home = LauncherApp.init();
    // Out-of-bounds X/Y must never launch rightmost tile.
    try std.testing.expect(home.hitTestGridTile(1072, 120, 1072, 1408) == null);
    try std.testing.expect(home.hitTestGridTile(65_000, 120, 1072, 1408) == null);
    try std.testing.expect(home.hitTestGridTile(100, 1408, 1072, 1408) == null);
    // Tiny viewport where grid_bottom <= grid_top returns null cleanly.
    try std.testing.expect(home.hitTestGridTile(10, 50, 100, 60) == null);
    // Zero grid dimensions never divide by zero.
    home.reg.grid_cols = 0;
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.reg.grid_cols = 3;
    home.reg.grid_rows = 0;
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.reg.grid_rows = 3;

    // Launch timestamp saturates cleanly and honors real clock seconds when provided.
    home.last_timestamp_s = std.math.maxInt(u64);
    home.handleAction(.{ .launch_app_id = "reader" });
    try std.testing.expectEqual(std.math.maxInt(u64), home.last_timestamp_s);
    const reader_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("reader", reader_intent);

    home.setNowSeconds(42_000);
    home.handleAction(.{ .launch_app_id = "dap" });
    try std.testing.expectEqual(@as(u64, 42_000), home.last_timestamp_s);
    try std.testing.expectEqual(@as(u64, 42_000), home.recent_feed.items[0].timestamp_s);
    _ = home.consumeLaunchIntent();

    // syncAudioStatus reflects real playback state and only dirties on actual changes.
    _ = home.consumeRefreshHint();
    home.syncAudioStatus(.{
        .playing = true,
        .title = "Blue in Green",
        .artist = "Miles Davis",
        .route = .bal_4_4mm,
        .desktop_amp_active = true,
    });
    try std.testing.expect(home.live_audio.playing);
    try std.testing.expectEqualStrings("Blue in Green", home.live_audio.title());
    try std.testing.expectEqualStrings("Miles Davis", home.live_audio.artist());
    try std.testing.expectEqual(quick_shade.AudioRoute.bal_4_4mm, home.live_audio.route);
    try std.testing.expect(home.shade.audio_route_attached);
    try std.testing.expectEqual(RefreshHint.fast_du, home.consumeRefreshHint());
    // Idempotent repeat sync does not cause spurious refresh.
    home.syncAudioStatus(.{
        .playing = true,
        .title = "Blue in Green",
        .artist = "Miles Davis",
        .route = .bal_4_4mm,
        .desktop_amp_active = true,
    });
    try std.testing.expectEqual(RefreshHint.none, home.consumeRefreshHint());
}
