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

/// Global dark-mode propagation hook invoked when the user toggles the
/// QuickShade dark-mode tile so `fw_os` and all 5 apps switch themes in lockstep.
pub const ThemeHook = struct {
    ctx: ?*anyopaque = null,
    set_dark_mode_fn: *const fn (ctx: ?*anyopaque, dark_mode: bool) void,
};

pub const QuickShade = struct {
    open: bool = false,
    frontlight_warm_pct: u8 = 30,
    frontlight_cool_pct: u8 = 30,
    wifi_enabled: bool = false,
    bt_enabled: bool = false,
    radios_attached: bool = false,
    dark_mode: bool = false,
    audio_route: AudioRoute = .se_3_5mm,
    audio_route_attached: bool = false,
    desktop_amp_active: bool = false,
    refresh_mode: RefreshMode = .gc16,
    manual_gc16_requested: bool = false,
    radio_hook: ?RadioControlHook = null,
    theme_hook: ?ThemeHook = null,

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

    pub fn attachThemeHook(self: *QuickShade, hook: ThemeHook) void {
        self.theme_hook = hook;
    }

    pub fn detachThemeHook(self: *QuickShade) void {
        self.theme_hook = null;
    }

    /// Synchronizes global dark mode into QuickShade without re-firing `theme_hook`.
    pub fn setDarkMode(self: *QuickShade, enabled: bool) void {
        self.dark_mode = enabled;
    }

    pub fn toggleDarkMode(self: *QuickShade) void {
        self.dark_mode = !self.dark_mode;
        if (self.theme_hook) |hook| {
            hook.set_dark_mode_fn(hook.ctx, self.dark_mode);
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

test "quick_shade RadioControlHook and ThemeHook execute callbacks with honest failure gating" {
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
        theme_calls: u32 = 0,
        last_dark: bool = false,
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
        fn setDark(raw: ?*anyopaque, dark: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.theme_calls += 1;
            self.last_dark = dark;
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
    shade.attachThemeHook(.{ .ctx = &mock, .set_dark_mode_fn = MockHooks.setDark });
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

    // ThemeHook fires on toggleDarkMode and stays silent on setDarkMode sync.
    shade.toggleDarkMode();
    try std.testing.expect(shade.dark_mode and mock.last_dark and mock.theme_calls == 1);
    shade.setDarkMode(false);
    try std.testing.expect(!shade.dark_mode and mock.theme_calls == 1);

    shade.detachRadioControlHook();
    shade.detachThemeHook();
    try std.testing.expect(!shade.radios_attached);
}
