//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pull-down Quick-Toggles Shade for the Home Launcher:
//! dual warm/cool frontlight sliders, Wi-Fi & Bluetooth toggles,
//! audio output route switcher, and E-Ink refresh mode control.

const std = @import("std");

pub const AudioRoute = enum(u8) {
    se_3_5mm,
    bal_4_4mm,
    bluetooth,
    usb_dac,

    pub fn label(self: AudioRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm SE",
            .bal_4_4mm => "4.4mm BAL",
            .bluetooth => "Bluetooth",
            .usb_dac => "USB-DAC",
        };
    }

    pub fn next(self: AudioRoute) AudioRoute {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const RefreshMode = enum(u8) {
    gc16,
    gc4,
    du,
    a2,

    pub fn label(self: RefreshMode) []const u8 {
        return switch (self) {
            .gc16 => "GC16",
            .gc4 => "GC4",
            .du => "DU",
            .a2 => "A2",
        };
    }

    pub fn plainLabel(self: RefreshMode) []const u8 {
        return switch (self) {
            .gc16 => "Crisp",
            .gc4 => "Balanced",
            .du => "Fast",
            .a2 => "Turbo",
        };
    }

    pub fn next(self: RefreshMode) RefreshMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const FrontlightPreset = enum(u8) {
    off,
    night_warm,
    reading_balanced,
    daylight_cool,
};

pub const SettingsSection = enum(u8) {
    wifi,
    bluetooth,
    audio_route,
    frontlight,

    pub fn label(self: SettingsSection) []const u8 {
        return switch (self) {
            .wifi => "Wi-Fi",
            .bluetooth => "Bluetooth",
            .audio_route => "Audio Route",
            .frontlight => "Display & Frontlight",
        };
    }
};

/// Zero-heap platform hook routing QuickShade radio actions to real
/// `SCI0` (ESP32-C6) / `SCI5` (FSC-BT1058) AT commands and power pins.
/// All callbacks are optional; unbound callbacks preserve honest local behavior.
pub const RadioControlHook = struct {
    ctx: ?*anyopaque = null,
    toggleWifi: ?*const fn (ctx: ?*anyopaque, enable: bool) bool = null,
    scanWifi: ?*const fn (ctx: ?*anyopaque) bool = null,
    joinWifi: ?*const fn (ctx: ?*anyopaque, ssid: []const u8, passphrase: []const u8) bool = null,
    leaveWifi: ?*const fn (ctx: ?*anyopaque) bool = null,
    toggleBt: ?*const fn (ctx: ?*anyopaque, enable: bool) bool = null,
    scanBt: ?*const fn (ctx: ?*anyopaque) bool = null,
    connectBt: ?*const fn (ctx: ?*anyopaque, addr_or_name: []const u8) bool = null,
    disconnectBt: ?*const fn (ctx: ?*anyopaque) bool = null,
    selectCodec: ?*const fn (ctx: ?*anyopaque, codec: []const u8) bool = null,
};

/// Zero-heap callback invoked when the user long-presses a QuickShade tile
/// (`Wi-Fi`, `Bluetooth`, `Audio Route`, `Frontlight`) to jump directly to the
/// matching Settings/Audio subpage.
pub const OpenSettingsSectionHook = struct {
    ctx: ?*anyopaque = null,
    open_section_fn: *const fn (ctx: ?*anyopaque, section: SettingsSection) void,
};

/// Zero-heap callback invoked when the user taps the QuickShade Clean Refresh
/// (GC16) tile to request a full-panel GC16 clean refresh.
pub const CleanRefreshHook = struct {
    ctx: ?*anyopaque = null,
    request_clean_refresh_fn: *const fn (ctx: ?*anyopaque) void,
};

/// Zero-heap callback invoked when the user taps the QuickShade MIC MUTE tile.
pub const MicMuteHook = struct {
    ctx: ?*anyopaque = null,
    set_mic_mute_fn: *const fn (ctx: ?*anyopaque, muted: bool) void,
};

pub const PocketHoldHook = struct {
    ctx: ?*anyopaque = null,
    set_pocket_hold_fn: *const fn (ctx: ?*anyopaque, locked: bool) void,
};

pub const ShadeAudioCmd = enum(u8) {
    none,
    prev_track,
    toggle_play_pause,
    next_track,
    volume_down,
    volume_up,
    toggle_mute,
};

pub const AudioControlHook = struct {
    ctx: ?*anyopaque = null,
    on_cmd_fn: *const fn (ctx: ?*anyopaque, cmd: ShadeAudioCmd) void,
};

pub const AirplaneModeHook = struct {
    ctx: ?*anyopaque = null,
    set_airplane_fn: *const fn (ctx: ?*anyopaque, enabled: bool) void,
};

pub const DarkModeHook = struct {
    ctx: ?*anyopaque = null,
    set_dark_mode_fn: *const fn (ctx: ?*anyopaque, dark: bool) void,
};

pub const RotationLockHook = struct {
    ctx: ?*anyopaque = null,
    set_rotation_lock_fn: *const fn (ctx: ?*anyopaque, locked: bool) void,
};

pub const QuickShade = struct {
    open: bool = false,
    frontlight_warm_pct: u8 = 30,
    frontlight_cool_pct: u8 = 30,
    wifi_enabled: bool = false,
    bt_enabled: bool = false,
    radios_attached: bool = false,
    audio_route: AudioRoute = .se_3_5mm,
    audio_route_attached: bool = false,
    desktop_amp_active: bool = false,
    mic_active: bool = false,
    mic_muted: bool = false,
    refresh_mode: RefreshMode = .gc16,
    manual_gc16_requested: bool = false,
    pending_settings_section: ?SettingsSection = null,
    radio_hook: ?RadioControlHook = null,
    open_settings_hook: ?OpenSettingsSectionHook = null,
    clean_refresh_hook: ?CleanRefreshHook = null,
    mic_mute_hook: ?MicMuteHook = null,
    pocket_hold_enabled: bool = false,
    pending_pocket_hold: ?bool = null,
    pending_audio_cmd: ShadeAudioCmd = .none,
    pocket_hold_hook: ?PocketHoldHook = null,
    audio_ctrl_hook: ?AudioControlHook = null,
    airplane_mode: bool = false,
    saved_wifi_before_airplane: bool = false,
    saved_bt_before_airplane: bool = false,
    dark_mode: bool = false,
    rotation_locked: bool = false,
    simple_mode: bool = true,
    volume_display_0_100: bool = true,
    airplane_hook: ?AirplaneModeHook = null,
    dark_mode_hook: ?DarkModeHook = null,
    rotation_lock_hook: ?RotationLockHook = null,

    pub fn init() QuickShade {
        return .{};
    }

    pub fn attachRadioControlHook(self: *QuickShade, hook: RadioControlHook) void {
        self.radio_hook = hook;
        self.radios_attached = hook.toggleWifi != null or hook.toggleBt != null or
            hook.scanWifi != null or hook.scanBt != null or
            hook.joinWifi != null or hook.leaveWifi != null or
            hook.connectBt != null or hook.disconnectBt != null or hook.selectCodec != null;
    }

    pub fn detachRadioControlHook(self: *QuickShade) void {
        self.radio_hook = null;
        self.radios_attached = false;
    }

    pub fn attachOpenSettingsSectionHook(self: *QuickShade, hook: OpenSettingsSectionHook) void {
        self.open_settings_hook = hook;
    }

    pub fn detachOpenSettingsSectionHook(self: *QuickShade) void {
        self.open_settings_hook = null;
    }

    pub fn attachCleanRefreshHook(self: *QuickShade, hook: CleanRefreshHook) void {
        self.clean_refresh_hook = hook;
    }

    pub fn detachCleanRefreshHook(self: *QuickShade) void {
        self.clean_refresh_hook = null;
    }

    pub fn attachMicMuteHook(self: *QuickShade, hook: MicMuteHook) void {
        self.mic_mute_hook = hook;
    }

    pub fn detachMicMuteHook(self: *QuickShade) void {
        self.mic_mute_hook = null;
    }

    pub fn syncMicStatus(self: *QuickShade, active: bool, muted: bool) bool {
        const changed = (self.mic_active != active) or (self.mic_muted != muted);
        self.mic_active = active;
        self.mic_muted = muted;
        return changed;
    }

    pub fn setMicMuted(self: *QuickShade, muted: bool) void {
        self.mic_muted = muted;
        if (self.mic_mute_hook) |hook| {
            hook.set_mic_mute_fn(hook.ctx, muted);
        }
    }

    pub fn toggleMicMute(self: *QuickShade) void {
        self.setMicMuted(!self.mic_muted);
    }

    pub fn attachPocketHoldHook(self: *QuickShade, hook: PocketHoldHook) void {
        self.pocket_hold_hook = hook;
    }

    pub fn attachAudioControlHook(self: *QuickShade, hook: AudioControlHook) void {
        self.audio_ctrl_hook = hook;
    }

    pub fn attachAirplaneModeHook(self: *QuickShade, hook: AirplaneModeHook) void {
        self.airplane_hook = hook;
    }

    pub fn attachDarkModeHook(self: *QuickShade, hook: DarkModeHook) void {
        self.dark_mode_hook = hook;
    }

    pub fn attachRotationLockHook(self: *QuickShade, hook: RotationLockHook) void {
        self.rotation_lock_hook = hook;
    }

    /// One-tap Airplane Mode (`RA8FW-2544`): saves/restores `(wifi, bt)` states
    /// while shutting down both radios when enabled. Bluetooth can still be
    /// re-enabled manually during a flight without clearing Airplane Mode.
    pub fn setAirplaneMode(self: *QuickShade, enabled: bool) void {
        if (self.airplane_mode == enabled) return;
        self.airplane_mode = enabled;
        if (enabled) {
            self.saved_wifi_before_airplane = self.wifi_enabled;
            self.saved_bt_before_airplane = self.bt_enabled;
            if (self.wifi_enabled) {
                if (self.radio_hook) |hook| {
                    if (hook.toggleWifi) |f| _ = f(hook.ctx, false);
                }
                self.wifi_enabled = false;
            }
            if (self.bt_enabled) {
                if (self.radio_hook) |hook| {
                    if (hook.toggleBt) |f| _ = f(hook.ctx, false);
                }
                self.bt_enabled = false;
            }
        } else {
            if (self.saved_wifi_before_airplane and !self.wifi_enabled) {
                var ok = true;
                if (self.radio_hook) |hook| {
                    if (hook.toggleWifi) |f| ok = f(hook.ctx, true);
                }
                if (ok) self.wifi_enabled = true;
            }
            if (self.saved_bt_before_airplane and !self.bt_enabled) {
                var ok = true;
                if (self.radio_hook) |hook| {
                    if (hook.toggleBt) |f| ok = f(hook.ctx, true);
                }
                if (ok) self.bt_enabled = true;
            }
        }
        if (self.airplane_hook) |hook| {
            hook.set_airplane_fn(hook.ctx, enabled);
        }
    }

    pub fn toggleAirplaneMode(self: *QuickShade) void {
        self.setAirplaneMode(!self.airplane_mode);
    }

    pub fn setDarkMode(self: *QuickShade, dark: bool) void {
        self.dark_mode = dark;
        if (self.dark_mode_hook) |hook| {
            hook.set_dark_mode_fn(hook.ctx, dark);
        }
    }

    pub fn toggleDarkMode(self: *QuickShade) void {
        self.setDarkMode(!self.dark_mode);
    }

    pub fn setRotationLocked(self: *QuickShade, locked: bool) void {
        self.rotation_locked = locked;
        if (self.rotation_lock_hook) |hook| {
            hook.set_rotation_lock_fn(hook.ctx, locked);
        }
    }

    pub fn toggleRotationLock(self: *QuickShade) void {
        self.setRotationLocked(!self.rotation_locked);
    }

    pub fn setPocketHold(self: *QuickShade, locked: bool) void {
        self.pocket_hold_enabled = locked;
        self.pending_pocket_hold = locked;
        if (self.pocket_hold_hook) |hook| {
            hook.set_pocket_hold_fn(hook.ctx, locked);
            self.pending_pocket_hold = null;
        }
    }

    pub fn togglePocketHold(self: *QuickShade) void {
        self.setPocketHold(!self.pocket_hold_enabled);
    }

    pub fn syncPocketHold(self: *QuickShade, locked: bool) bool {
        const changed = self.pocket_hold_enabled != locked;
        self.pocket_hold_enabled = locked;
        return changed;
    }

    pub fn consumePendingPocketHold(self: *QuickShade) ?bool {
        const v = self.pending_pocket_hold;
        self.pending_pocket_hold = null;
        return v;
    }

    pub fn requestAudioCmd(self: *QuickShade, cmd: ShadeAudioCmd) void {
        if (cmd == .none) return;
        if (self.audio_ctrl_hook) |hook| {
            hook.on_cmd_fn(hook.ctx, cmd);
            return;
        }
        self.pending_audio_cmd = cmd;
    }

    pub fn consumePendingAudioCmd(self: *QuickShade) ShadeAudioCmd {
        const cmd = self.pending_audio_cmd;
        self.pending_audio_cmd = .none;
        return cmd;
    }

    pub fn requestOpenSettingsSection(self: *QuickShade, section: SettingsSection) void {
        self.pending_settings_section = section;
        self.open = false;
        if (self.open_settings_hook) |hook| {
            hook.open_section_fn(hook.ctx, section);
        }
    }

    pub fn consumePendingSettingsSection(self: *QuickShade) ?SettingsSection {
        const sec = self.pending_settings_section;
        self.pending_settings_section = null;
        return sec;
    }

    pub fn requestCleanRefresh(self: *QuickShade) void {
        self.manual_gc16_requested = true;
        if (self.clean_refresh_hook) |hook| {
            hook.request_clean_refresh_fn(hook.ctx);
        }
    }

    pub fn setOpen(self: *QuickShade, visible: bool) void {
        self.open = visible;
    }

    pub fn toggleOpen(self: *QuickShade) void {
        self.open = !self.open;
    }

    pub fn setWarmPct(self: *QuickShade, pct: u8) void {
        self.frontlight_warm_pct = @min(pct, 100);
    }

    pub fn setCoolPct(self: *QuickShade, pct: u8) void {
        self.frontlight_cool_pct = @min(pct, 100);
    }

    pub fn stepWarm(self: *QuickShade, delta: i8) void {
        const next_val: i16 = @as(i16, self.frontlight_warm_pct) + delta;
        self.frontlight_warm_pct = @intCast(std.math.clamp(next_val, 0, 100));
    }

    pub fn stepCool(self: *QuickShade, delta: i8) void {
        const next_val: i16 = @as(i16, self.frontlight_cool_pct) + delta;
        self.frontlight_cool_pct = @intCast(std.math.clamp(next_val, 0, 100));
    }

    pub fn applyFrontlightPreset(self: *QuickShade, preset: FrontlightPreset) void {
        switch (preset) {
            .off => {
                self.frontlight_warm_pct = 0;
                self.frontlight_cool_pct = 0;
            },
            .night_warm => {
                self.frontlight_warm_pct = 45;
                self.frontlight_cool_pct = 5;
            },
            .reading_balanced => {
                self.frontlight_warm_pct = 40;
                self.frontlight_cool_pct = 40;
            },
            .daylight_cool => {
                self.frontlight_warm_pct = 15;
                self.frontlight_cool_pct = 75;
            },
        }
    }

    pub fn toggleWifi(self: *QuickShade) void {
        const next = !self.wifi_enabled;
        if (self.radio_hook) |hook| {
            if (hook.toggleWifi) |toggle_fn| {
                if (!toggle_fn(hook.ctx, next)) return;
            }
        }
        self.wifi_enabled = next;
        if (next and self.airplane_mode) {
            self.airplane_mode = false;
            if (self.airplane_hook) |hook| hook.set_airplane_fn(hook.ctx, false);
        }
    }

    pub fn toggleBt(self: *QuickShade) void {
        const next = !self.bt_enabled;
        if (self.radio_hook) |hook| {
            if (hook.toggleBt) |toggle_fn| {
                if (!toggle_fn(hook.ctx, next)) return;
            }
        }
        self.bt_enabled = next;
    }

    pub fn scanWifi(self: *QuickShade) bool {
        if (!self.wifi_enabled) return false;
        const hook = self.radio_hook orelse return false;
        const scan_fn = hook.scanWifi orelse return false;
        return scan_fn(hook.ctx);
    }

    pub fn joinWifi(self: *QuickShade, ssid: []const u8, passphrase: []const u8) bool {
        if (!self.wifi_enabled) return false;
        const hook = self.radio_hook orelse return false;
        const join_fn = hook.joinWifi orelse return false;
        return join_fn(hook.ctx, ssid, passphrase);
    }

    pub fn leaveWifi(self: *QuickShade) bool {
        const hook = self.radio_hook orelse return false;
        const leave_fn = hook.leaveWifi orelse return false;
        return leave_fn(hook.ctx);
    }

    pub fn scanBt(self: *QuickShade) bool {
        if (!self.bt_enabled) return false;
        const hook = self.radio_hook orelse return false;
        const scan_fn = hook.scanBt orelse return false;
        return scan_fn(hook.ctx);
    }

    pub fn connectBt(self: *QuickShade, addr_or_name: []const u8) bool {
        if (!self.bt_enabled) return false;
        const hook = self.radio_hook orelse return false;
        const conn_fn = hook.connectBt orelse return false;
        return conn_fn(hook.ctx, addr_or_name);
    }

    pub fn disconnectBt(self: *QuickShade) bool {
        const hook = self.radio_hook orelse return false;
        const disc_fn = hook.disconnectBt orelse return false;
        return disc_fn(hook.ctx);
    }

    pub fn selectCodec(self: *QuickShade, codec: []const u8) bool {
        const hook = self.radio_hook orelse return false;
        const codec_fn = hook.selectCodec orelse return false;
        return codec_fn(hook.ctx, codec);
    }

    pub fn cycleAudioRoute(self: *QuickShade) void {
        self.audio_route = self.audio_route.next();
        if (self.audio_route != .bal_4_4mm) {
            self.desktop_amp_active = false;
        }
    }

    pub fn cycleRefreshMode(self: *QuickShade) void {
        self.refresh_mode = self.refresh_mode.next();
    }

    pub fn requestFullRefresh(self: *QuickShade) void {
        self.manual_gc16_requested = true;
    }

    pub fn consumeManualRefresh(self: *QuickShade) bool {
        const req = self.manual_gc16_requested;
        self.manual_gc16_requested = false;
        return req;
    }
};

test "quick toggles shade warm/cool sliders, presets, radios, audio route, and refresh mode" {
    var shade = QuickShade.init();
    shade.toggleOpen();
    try std.testing.expect(shade.open);

    shade.stepWarm(15);
    shade.stepCool(-50);
    try std.testing.expectEqual(@as(u8, 45), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_cool_pct);

    shade.applyFrontlightPreset(.night_warm);
    try std.testing.expectEqual(@as(u8, 45), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 5), shade.frontlight_cool_pct);

    shade.toggleWifi();
    shade.toggleBt();
    try std.testing.expect(shade.wifi_enabled);
    try std.testing.expect(shade.bt_enabled);

    shade.desktop_amp_active = true;
    shade.cycleAudioRoute(); // bal_4_4mm
    try std.testing.expectEqual(AudioRoute.bal_4_4mm, shade.audio_route);
    try std.testing.expect(shade.desktop_amp_active);
    shade.cycleAudioRoute(); // bluetooth clears desktop flag
    try std.testing.expectEqual(AudioRoute.bluetooth, shade.audio_route);
    try std.testing.expect(!shade.desktop_amp_active);

    shade.cycleRefreshMode();
    try std.testing.expectEqual(RefreshMode.gc4, shade.refresh_mode);
    shade.requestFullRefresh();
    try std.testing.expect(shade.consumeManualRefresh());
    try std.testing.expect(!shade.consumeManualRefresh());
}

test "quick_shade fault injection: frontlight slider clamping, desktop auto-clear, and one-shot refresh" {
    var shade = QuickShade.init();
    shade.setWarmPct(255);
    shade.setCoolPct(255);
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_cool_pct);
    shade.stepWarm(std.math.minInt(i8));
    shade.stepCool(std.math.minInt(i8));
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_cool_pct);
    shade.stepWarm(std.math.maxInt(i8));
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_warm_pct);

    // Leaving 4.4mm BAL clears desktop_amp_active cleanly.
    shade.audio_route = .bal_4_4mm;
    shade.desktop_amp_active = true;
    shade.cycleAudioRoute();
    try std.testing.expectEqual(AudioRoute.bluetooth, shade.audio_route);
    try std.testing.expect(!shade.desktop_amp_active);

    // Manual full refresh is strictly one-shot.
    try std.testing.expect(!shade.consumeManualRefresh());
    shade.requestFullRefresh();
    try std.testing.expect(shade.consumeManualRefresh());
    try std.testing.expect(!shade.consumeManualRefresh());
}

test "quick_shade RadioControlHook, OpenSettingsSectionHook, and CleanRefreshHook execute callbacks cleanly" {
    const MockHooks = struct {
        wifi_toggles: u32 = 0,
        wifi_scans: u32 = 0,
        wifi_joins: u32 = 0,
        wifi_leaves: u32 = 0,
        bt_toggles: u32 = 0,
        bt_scans: u32 = 0,
        bt_connects: u32 = 0,
        bt_disconnects: u32 = 0,
        codec_selects: u32 = 0,
        settings_calls: u32 = 0,
        last_section: SettingsSection = .wifi,
        clean_refresh_calls: u32 = 0,
        allow: bool = true,

        fn toggleWifi(raw: ?*anyopaque, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_toggles += 1;
            return self.allow;
        }
        fn scanWifi(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_scans += 1;
            return self.allow;
        }
        fn joinWifi(raw: ?*anyopaque, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_joins += 1;
            return self.allow;
        }
        fn leaveWifi(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_leaves += 1;
            return self.allow;
        }
        fn toggleBt(raw: ?*anyopaque, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_toggles += 1;
            return self.allow;
        }
        fn scanBt(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_scans += 1;
            return self.allow;
        }
        fn connectBt(raw: ?*anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_connects += 1;
            return self.allow;
        }
        fn disconnectBt(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_disconnects += 1;
            return self.allow;
        }
        fn selectCodec(raw: ?*anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.codec_selects += 1;
            return self.allow;
        }
        fn openSettings(raw: ?*anyopaque, section: SettingsSection) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.settings_calls += 1;
            self.last_section = section;
        }
        fn onCleanRefresh(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.clean_refresh_calls += 1;
        }
    };

    var shade = QuickShade.init();
    try std.testing.expect(!shade.radios_attached);
    try std.testing.expect(!shade.scanWifi());
    try std.testing.expect(!shade.scanBt());

    var mock = MockHooks{};
    shade.attachRadioControlHook(.{
        .ctx = &mock,
        .toggleWifi = MockHooks.toggleWifi,
        .scanWifi = MockHooks.scanWifi,
        .joinWifi = MockHooks.joinWifi,
        .leaveWifi = MockHooks.leaveWifi,
        .toggleBt = MockHooks.toggleBt,
        .scanBt = MockHooks.scanBt,
        .connectBt = MockHooks.connectBt,
        .disconnectBt = MockHooks.disconnectBt,
        .selectCodec = MockHooks.selectCodec,
    });
    shade.attachOpenSettingsSectionHook(.{ .ctx = &mock, .open_section_fn = MockHooks.openSettings });
    shade.attachCleanRefreshHook(.{ .ctx = &mock, .request_clean_refresh_fn = MockHooks.onCleanRefresh });
    try std.testing.expect(shade.radios_attached);

    shade.toggleWifi();
    try std.testing.expect(shade.wifi_enabled and mock.wifi_toggles == 1);
    try std.testing.expect(shade.scanWifi() and mock.wifi_scans == 1);
    try std.testing.expect(shade.joinWifi("RA8-Lab-5G", "passphrase123") and mock.wifi_joins == 1);
    try std.testing.expect(shade.leaveWifi() and mock.wifi_leaves == 1);

    shade.toggleBt();
    try std.testing.expect(shade.bt_enabled and mock.bt_toggles == 1);
    try std.testing.expect(shade.scanBt() and mock.bt_scans == 1);
    try std.testing.expect(shade.connectBt("020000001001") and mock.bt_connects == 1);
    try std.testing.expect(shade.selectCodec("LDAC") and mock.codec_selects == 1);
    try std.testing.expect(shade.disconnectBt() and mock.bt_disconnects == 1);

    // Rejected toggle leaves radio state unchanged honestly.
    mock.allow = false;
    shade.toggleWifi();
    try std.testing.expect(shade.wifi_enabled);
    shade.toggleBt();
    try std.testing.expect(shade.bt_enabled);

    // OpenSettingsSectionHook closes shade, records pending section, and invokes callback.
    shade.setOpen(true);
    shade.requestOpenSettingsSection(.bluetooth);
    try std.testing.expect(!shade.open);
    try std.testing.expectEqual(@as(u32, 1), mock.settings_calls);
    try std.testing.expectEqual(SettingsSection.bluetooth, mock.last_section);
    try std.testing.expectEqual(@as(?SettingsSection, .bluetooth), shade.consumePendingSettingsSection());
    try std.testing.expectEqual(@as(?SettingsSection, null), shade.consumePendingSettingsSection());

    // CleanRefreshHook marks one-shot GC16 request and fires callback.
    shade.requestCleanRefresh();
    try std.testing.expectEqual(@as(u32, 1), mock.clean_refresh_calls);
    try std.testing.expect(shade.consumeManualRefresh());
    try std.testing.expect(!shade.consumeManualRefresh());

    shade.detachRadioControlHook();
    shade.detachOpenSettingsSectionHook();
    shade.detachCleanRefreshHook();
    try std.testing.expect(!shade.radios_attached);
}

test "quick_shade MicMuteHook toggles mic mute state and notifies callback" {
    const Rec = struct {
        calls: u32 = 0,
        last_muted: bool = false,
        fn onMute(ctx: ?*anyopaque, m: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_muted = m;
        }
    };
    var rec = Rec{};
    var shade = QuickShade.init();
    shade.attachMicMuteHook(.{ .ctx = &rec, .set_mic_mute_fn = Rec.onMute });
    try std.testing.expect(shade.syncMicStatus(true, false));
    shade.toggleMicMute();
    try std.testing.expect(shade.mic_muted);
    try std.testing.expectEqual(@as(u32, 1), rec.calls);
    try std.testing.expect(rec.last_muted);
    shade.toggleMicMute();
    try std.testing.expect(!shade.mic_muted);
    try std.testing.expectEqual(@as(u32, 2), rec.calls);
    try std.testing.expect(!rec.last_muted);
}

test "RA8FW-2544: Airplane Mode saves/restores radios and allows in-flight BT re-enable" {
    var shade = QuickShade.init();
    shade.toggleWifi();
    shade.toggleBt();
    try std.testing.expect(shade.wifi_enabled and shade.bt_enabled);

    // Enable Airplane Mode -> both radios shut off, prior states saved.
    shade.toggleAirplaneMode();
    try std.testing.expect(shade.airplane_mode);
    try std.testing.expect(!shade.wifi_enabled and !shade.bt_enabled);

    // Commuter turns BT headphones back on mid-flight -> Airplane Mode stays active.
    shade.toggleBt();
    try std.testing.expect(shade.airplane_mode and shade.bt_enabled and !shade.wifi_enabled);

    // Disable Airplane Mode -> Wi-Fi restores cleanly too.
    shade.toggleAirplaneMode();
    try std.testing.expect(!shade.airplane_mode);
    try std.testing.expect(shade.wifi_enabled and shade.bt_enabled);
}
