//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party System Settings application controller unifying Wi-Fi,
//! Bluetooth, Display/Frontlight, Power/2S Battery/PD, Storage, Thermal,
//! About/Versions, fw_ota Update, and Factory Reset screens.

const std = @import("std");
const connectivity = @import("connectivity.zig");
const device = @import("device.zig");
const system = @import("system.zig");

pub const Section = enum(u8) {
    root_menu,
    wifi,
    bluetooth,
    display,
    power,
    storage,
    thermal,
    ota,
    about,
    factory_reset,

    pub fn title(self: Section) []const u8 {
        return switch (self) {
            .root_menu => "Settings",
            .wifi => "Wi-Fi",
            .bluetooth => "Bluetooth",
            .display => "Display & Frontlight",
            .power => "Power & Battery",
            .storage => "Storage",
            .thermal => "Thermal",
            .ota => "System Update",
            .about => "About",
            .factory_reset => "Factory Reset",
        };
    }
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const RadioControlHook = connectivity.RadioControlHook;

/// Global dark-mode propagation hook invoked when the user toggles Eclipse Dark
/// Mode in Settings -> Display so `fw_os` and all 5 apps switch themes in lockstep.
pub const ThemeHook = struct {
    ctx: ?*anyopaque = null,
    set_dark_mode_fn: *const fn (ctx: ?*anyopaque, dark_mode: bool) void,
};

pub const Action = union(enum) {
    open_section: Section,
    back,
    wifi_toggle,
    wifi_scan,
    wifi_select: usize,
    wifi_connect_selected,
    wifi_join_selected: []const u8,
    wifi_disconnect,
    wifi_forget_selected,
    bt_toggle,
    bt_toggle_discover,
    bt_scan,
    bt_select: usize,
    bt_pair_selected,
    bt_disconnect,
    bt_unpair_selected,
    bt_select_codec: connectivity.BtCodec,
    display_cycle_refresh,
    display_set_refresh: device.RefreshPreference,
    display_set_warm: u8,
    display_set_cool: u8,
    display_set_gc16_cadence: u8,
    display_toggle_dark_mode,
    power_toggle_charge_limit_80,
    storage_safe_eject_sd,
    ota_check,
    ota_apply,
    ota_commit_reboot,
    factory_reset_begin,
    factory_reset_toggle_keep_sd,
    factory_reset_advance,
    factory_reset_confirm,
    factory_reset_cancel,
    update_power: device.PowerStatus,
    update_thermal: device.ThermalTelemetry,
    update_storage: device.StorageInfo,
    update_wifi_radio: connectivity.WifiRadioTelemetry,
    update_bt_radio: struct {
        device_id: ?u32 = null,
        telemetry: connectivity.BtRadioTelemetry,
    },
};

pub const SettingsApp = struct {
    pub const app_id: []const u8 = "settings";
    pub const app_title: []const u8 = "Settings";

    section: Section = .root_menu,
    menu_index: usize = 0,
    wifi: connectivity.WifiSettings = connectivity.WifiSettings.init(),
    bt: connectivity.BluetoothSettings = connectivity.BluetoothSettings.init(),
    display: device.DisplaySettings = .{},
    power: device.PowerStatus = .{},
    storage: device.StorageInfo = .{},
    thermal: device.ThermalTelemetry = .{},
    about: system.AboutInfo = .{},
    ota: system.OtaController = system.OtaController.init(),
    reset: system.FactoryResetController = system.FactoryResetController.init(),
    radio_hook: ?RadioControlHook = null,
    theme_hook: ?ThemeHook = null,
    dirty_refresh: RefreshHint = .quality_gc16,

    pub fn init() SettingsApp {
        return .{};
    }

    pub fn attachRadioControlHook(self: *SettingsApp, hook: RadioControlHook) void {
        self.radio_hook = hook;
        self.wifi.radio_attached = hook.toggleWifi != null or hook.scanWifi != null or
            hook.joinWifi != null or hook.leaveWifi != null;
        self.bt.radio_attached = hook.toggleBt != null or hook.scanBt != null or
            hook.connectBt != null or hook.disconnectBt != null or hook.selectCodec != null;
    }

    pub fn detachRadioControlHook(self: *SettingsApp) void {
        self.radio_hook = null;
        self.wifi.radio_attached = false;
        self.bt.radio_attached = false;
    }

    pub fn attachThemeHook(self: *SettingsApp, hook: ThemeHook) void {
        self.theme_hook = hook;
    }

    pub fn detachThemeHook(self: *SettingsApp) void {
        self.theme_hook = null;
    }

    /// Synchronizes global dark mode into Settings without re-firing `theme_hook`.
    pub fn setDarkMode(self: *SettingsApp, dark_mode: bool) void {
        if (self.display.dark_mode != dark_mode) {
            self.display.dark_mode = dark_mode;
            self.dirty_refresh = .quality_gc16;
        }
    }

    fn joinSelectedWifi(self: *SettingsApp, passphrase: []const u8) void {
        if (!self.wifi.connectSelected()) return;
        if (self.radio_hook) |hook| {
            if (hook.joinWifi) |join_fn| {
                if (!join_fn(hook.ctx, self.wifi.connectedSsid(), passphrase)) {
                    self.wifi.onAuthFailed();
                }
            }
        }
    }

    pub fn handleAction(self: *SettingsApp, action: Action) void {
        switch (action) {
            .open_section => |sec| {
                self.section = sec;
                if (sec != .factory_reset) {
                    self.reset.cancel();
                }
                self.dirty_refresh = .quality_gc16;
            },
            .back => {
                if (self.section == .factory_reset) {
                    self.reset.cancel();
                }
                self.section = .root_menu;
                self.dirty_refresh = .quality_gc16;
            },
            .wifi_toggle => {
                const next = !self.wifi.enabled;
                if (self.radio_hook) |hook| {
                    if (hook.toggleWifi) |toggle_fn| {
                        if (!toggle_fn(hook.ctx, next)) {
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                self.wifi.setEnabled(next);
                self.dirty_refresh = .fast_du;
            },
            .wifi_scan => {
                if (self.wifi.startScan()) {
                    if (self.radio_hook) |hook| {
                        if (hook.scanWifi) |scan_fn| {
                            if (!scan_fn(hook.ctx)) {
                                self.wifi.finishScan();
                            }
                        }
                    }
                }
                self.dirty_refresh = .fast_du;
            },
            .wifi_select => |idx| {
                if (idx < self.wifi.ap_count) {
                    self.wifi.selected_index = idx;
                    self.dirty_refresh = .fast_du;
                }
            },
            .wifi_connect_selected => {
                self.joinSelectedWifi("");
                self.dirty_refresh = .fast_du;
            },
            .wifi_join_selected => |passphrase| {
                self.joinSelectedWifi(passphrase);
                self.dirty_refresh = .fast_du;
            },
            .wifi_disconnect => {
                if (self.radio_hook) |hook| {
                    if (hook.leaveWifi) |leave_fn| {
                        _ = leave_fn(hook.ctx);
                    }
                }
                self.wifi.disconnect();
                self.dirty_refresh = .fast_du;
            },
            .wifi_forget_selected => {
                if (self.wifi.selectedAp()) |ap| {
                    if (std.mem.eql(u8, ap.ssid(), self.wifi.connectedSsid())) {
                        if (self.radio_hook) |hook| {
                            if (hook.leaveWifi) |leave_fn| {
                                _ = leave_fn(hook.ctx);
                            }
                        }
                    }
                }
                self.wifi.forgetSelected();
                self.dirty_refresh = .fast_du;
            },
            .bt_toggle => {
                const next = !self.bt.enabled;
                if (self.radio_hook) |hook| {
                    if (hook.toggleBt) |toggle_fn| {
                        if (!toggle_fn(hook.ctx, next)) {
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                self.bt.setEnabled(next);
                self.dirty_refresh = .fast_du;
            },
            .bt_toggle_discover => {
                const next = !self.bt.discovering;
                if (self.bt.setDiscovering(next) and next) {
                    if (self.radio_hook) |hook| {
                        if (hook.scanBt) |scan_fn| {
                            if (!scan_fn(hook.ctx)) {
                                _ = self.bt.setDiscovering(false);
                            }
                        }
                    }
                }
                self.dirty_refresh = .fast_du;
            },
            .bt_scan => {
                if (self.bt.setDiscovering(true)) {
                    if (self.radio_hook) |hook| {
                        if (hook.scanBt) |scan_fn| {
                            if (!scan_fn(hook.ctx)) {
                                _ = self.bt.setDiscovering(false);
                            }
                        }
                    }
                }
                self.dirty_refresh = .fast_du;
            },
            .bt_select => |idx| {
                if (idx < self.bt.device_count) {
                    self.bt.selected_index = idx;
                    self.dirty_refresh = .fast_du;
                }
            },
            .bt_pair_selected => {
                if (self.bt.beginPairSelected()) {
                    if (self.bt.selectedDevice()) |dev| {
                        if (self.radio_hook) |hook| {
                            if (hook.connectBt) |conn_fn| {
                                if (!conn_fn(hook.ctx, dev.connectTarget())) {
                                    _ = self.bt.onDisconnected(dev.id);
                                }
                            }
                        }
                    }
                }
                self.dirty_refresh = .fast_du;
            },
            .bt_disconnect => {
                if (self.radio_hook) |hook| {
                    if (hook.disconnectBt) |disc_fn| {
                        _ = disc_fn(hook.ctx);
                    }
                }
                _ = self.bt.disconnectActive();
                self.dirty_refresh = .fast_du;
            },
            .bt_unpair_selected => {
                if (self.bt.selectedDevice()) |dev| {
                    if (dev.state == .connected) {
                        if (self.radio_hook) |hook| {
                            if (hook.disconnectBt) |disc_fn| {
                                _ = disc_fn(hook.ctx);
                            }
                        }
                    }
                }
                _ = self.bt.unpairSelected();
                self.dirty_refresh = .fast_du;
            },
            .bt_select_codec => |codec| {
                if (self.radio_hook) |hook| {
                    if (hook.selectCodec) |codec_fn| {
                        if (!codec_fn(hook.ctx, codec)) {
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                self.bt.selectCodec(codec);
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_refresh => {
                self.display.refresh_pref = self.display.refresh_pref.next();
                self.dirty_refresh = .fast_du;
            },
            .display_set_refresh => |pref| {
                self.display.refresh_pref = pref;
                self.dirty_refresh = if (pref == .quality_gc16) .quality_gc16 else .fast_du;
            },
            .display_set_warm => |pct| {
                self.display.setWarmPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .display_set_cool => |pct| {
                self.display.setCoolPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .display_set_gc16_cadence => |pages| {
                self.display.setGc16Cadence(pages);
                self.dirty_refresh = .fast_du;
            },
            .display_toggle_dark_mode => {
                self.display.dark_mode = !self.display.dark_mode;
                if (self.theme_hook) |hook| {
                    hook.set_dark_mode_fn(hook.ctx, self.display.dark_mode);
                }
                self.dirty_refresh = .quality_gc16;
            },
            .power_toggle_charge_limit_80 => {
                self.power.charge_limit_80_pct = !self.power.charge_limit_80_pct;
                self.dirty_refresh = .fast_du;
            },
            .storage_safe_eject_sd => {
                _ = self.storage.safeEjectSd();
                self.dirty_refresh = .fast_du;
            },
            .ota_check => {
                _ = self.ota.checkForUpdate(self.wifi.state == .connected);
                self.dirty_refresh = .fast_du;
            },
            .ota_apply => {
                _ = self.ota.startDownloadAndApply(&self.power, self.wifi.state == .connected);
                self.dirty_refresh = .fast_du;
            },
            .ota_commit_reboot => {
                _ = self.ota.commitAndReboot(&self.power);
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_begin => {
                self.reset.begin();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_toggle_keep_sd => {
                self.reset.toggleKeepSdMedia();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_advance => {
                _ = self.reset.advanceToFinalConfirm();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_confirm => {
                _ = self.reset.confirmErase();
                self.dirty_refresh = .quality_gc16;
            },
            .factory_reset_cancel => {
                self.reset.cancel();
                self.dirty_refresh = .fast_du;
            },
            .update_power => |pwr| {
                self.power.updateTelemetry(pwr);
                self.dirty_refresh = .fast_du;
            },
            .update_thermal => |th| {
                self.thermal = th;
                self.dirty_refresh = .fast_du;
            },
            .update_storage => |st| {
                self.storage = st;
                self.dirty_refresh = .fast_du;
            },
            .update_wifi_radio => |wt| {
                self.wifi.updateRadioTelemetry(wt);
                self.dirty_refresh = .fast_du;
            },
            .update_bt_radio => |bt_upd| {
                self.bt.updateRadioTelemetry(bt_upd.device_id, bt_upd.telemetry);
                self.dirty_refresh = .fast_du;
            },
        }
    }

    pub fn consumeRefreshHint(self: *SettingsApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
};

test "settings navigation across wifi, bt, display, power, storage, thermal, ota, and factory reset" {
    var s = SettingsApp.init();
    s.handleAction(.{ .open_section = .wifi });
    s.handleAction(.wifi_toggle);
    try s.wifi.addScanResult("HomeFiber", -60, 11, .wpa3, false);
    s.handleAction(.wifi_connect_selected);
    s.wifi.onConnected("198.51.100.12");

    s.handleAction(.{ .open_section = .ota });
    s.handleAction(.{ .update_power = .{ .soc_pct = 80, .pack_mv = 7800, .charge_state = .discharging } });
    s.handleAction(.ota_check);
    s.ota.onCheckComplete(true, "1.2.0", 1500);
    s.handleAction(.ota_apply);
    try std.testing.expectEqual(system.OtaState.downloading, s.ota.state);
    s.ota.onDownloadProgress(100);
    s.ota.onSignatureVerified(true);
    s.handleAction(.ota_commit_reboot);
    try std.testing.expect(s.ota.reboot_requested);

    s.handleAction(.{ .open_section = .display });
    s.handleAction(.{ .display_set_warm = 65 });
    s.handleAction(.display_toggle_dark_mode);
    try std.testing.expect(s.display.dark_mode);
    try std.testing.expectEqual(RefreshHint.quality_gc16, s.consumeRefreshHint());

    // Leaving factory reset mid-confirmation cancels safely.
    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    s.handleAction(.factory_reset_advance);
    s.handleAction(.back);
    try std.testing.expectEqual(Section.root_menu, s.section);
    try std.testing.expectEqual(system.FactoryResetStage.idle, s.reset.stage);
}

test "settings exercises bluetooth, power 80% limit, storage eject, thermal, and full reset flow" {
    var s = SettingsApp.init();
    s.handleAction(.{ .open_section = .bluetooth });
    s.handleAction(.bt_toggle);
    s.handleAction(.bt_toggle_discover);
    try s.bt.addDevice(7, "Meze Empyrean BT", .ldac, .discovered);
    s.handleAction(.{ .bt_select = 0 });
    s.handleAction(.bt_pair_selected);
    try std.testing.expectEqual(connectivity.BtPairState.pairing, s.bt.devices[0].state);

    s.handleAction(.{ .open_section = .power });
    s.handleAction(.power_toggle_charge_limit_80);
    s.handleAction(.{ .update_power = .{
        .soc_pct = 45,
        .pack_mv = 7600,
        .charge_state = .fast_charge,
        .pd_voltage = .v20,
        .pd_watts = 45,
    } });
    try std.testing.expect(s.power.charge_limit_80_pct);
    try std.testing.expect(s.power.desktop_amp_capable);

    s.handleAction(.{ .open_section = .storage });
    s.handleAction(.{ .update_storage = .{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 122_880,
    } });
    s.handleAction(.storage_safe_eject_sd);
    try std.testing.expect(!s.storage.sd_mounted);

    s.handleAction(.{ .open_section = .thermal });
    s.handleAction(.{ .update_thermal = .{ .amp_temp_dc = 620, .tier = .hot_disable_desktop_amp } });
    try std.testing.expectEqual(@as(?device.ThermalTier, .hot_disable_desktop_amp), s.thermal.tier);

    // Without a wipe hook attached, factory reset refuses to fake a wipe.
    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    s.handleAction(.factory_reset_toggle_keep_sd);
    s.handleAction(.factory_reset_advance);
    s.handleAction(.factory_reset_confirm);
    try std.testing.expect(!s.reset.wipe_executed);
    try std.testing.expectEqual(system.FactoryResetStage.unavailable, s.reset.stage);
    try std.testing.expect(!s.reset.keep_sd_media);

    // With a wipe hook attached, factory reset executes cleanly.
    const MockWipe = struct {
        ran: bool = false,
        fn run(raw: *anyopaque, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ran = true;
            return true;
        }
    };
    var mock_wipe = MockWipe{};
    s.reset.attachWipeHook(.{ .ctx = &mock_wipe, .eraseAndReboot = MockWipe.run });
    s.handleAction(.factory_reset_begin);
    s.handleAction(.factory_reset_advance);
    s.handleAction(.factory_reset_confirm);
    try std.testing.expect(mock_wipe.ran);
    try std.testing.expect(s.reset.wipe_executed);
}

test "settings RadioControlHook executes all 9 callbacks with honest failure handling and ThemeHook propagates dark mode" {
    const MockPlatform = struct {
        wifi_toggles: u32 = 0,
        last_wifi_enable: bool = false,
        wifi_scans: u32 = 0,
        wifi_joins: u32 = 0,
        last_ssid_buf: [32]u8 = @splat(0),
        last_ssid_len: usize = 0,
        last_pass_buf: [64]u8 = @splat(0),
        last_pass_len: usize = 0,
        wifi_leaves: u32 = 0,
        bt_toggles: u32 = 0,
        last_bt_enable: bool = false,
        bt_scans: u32 = 0,
        bt_connects: u32 = 0,
        last_bt_target_buf: [32]u8 = @splat(0),
        last_bt_target_len: usize = 0,
        bt_disconnects: u32 = 0,
        codec_selects: u32 = 0,
        last_codec: connectivity.BtCodec = .sbc,
        theme_calls: u32 = 0,
        last_dark: bool = false,
        allow: bool = true,
        app_ptr: *SettingsApp = undefined,

        fn toggleWifi(raw: ?*anyopaque, enable: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_toggles += 1;
            self.last_wifi_enable = enable;
            return self.allow;
        }
        fn scanWifi(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_scans += 1;
            if (!self.allow) return false;
            self.app_ptr.wifi.clearScanResults();
            self.app_ptr.wifi.addScanResultDetailed("RA8-Lab-5G", -48, -94, 46, 36, .wpa3, false) catch return false;
            return true;
        }
        fn joinWifi(raw: ?*anyopaque, ssid: []const u8, pass: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_joins += 1;
            const sn = @min(ssid.len, self.last_ssid_buf.len);
            @memcpy(self.last_ssid_buf[0..sn], ssid[0..sn]);
            self.last_ssid_len = sn;
            const pn = @min(pass.len, self.last_pass_buf.len);
            @memcpy(self.last_pass_buf[0..pn], pass[0..pn]);
            self.last_pass_len = pn;
            if (!self.allow) return false;
            self.app_ptr.wifi.onConnected("192.0.2.42");
            return true;
        }
        fn leaveWifi(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.wifi_leaves += 1;
            return self.allow;
        }
        fn toggleBt(raw: ?*anyopaque, enable: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_toggles += 1;
            self.last_bt_enable = enable;
            return self.allow;
        }
        fn scanBt(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_scans += 1;
            if (!self.allow) return false;
            self.app_ptr.bt.clearDevices();
            self.app_ptr.bt.addDeviceWithAddr(1, "020000001001", "Studio-Headphones", .ldac, .paired, -58) catch return false;
            return true;
        }
        fn connectBt(raw: ?*anyopaque, target: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_connects += 1;
            const tn = @min(target.len, self.last_bt_target_buf.len);
            @memcpy(self.last_bt_target_buf[0..tn], target[0..tn]);
            self.last_bt_target_len = tn;
            if (!self.allow) return false;
            _ = self.app_ptr.bt.completePairAndConnect(1, .ldac, 84);
            return true;
        }
        fn disconnectBt(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.bt_disconnects += 1;
            return self.allow;
        }
        fn selectCodec(raw: ?*anyopaque, codec: connectivity.BtCodec) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.codec_selects += 1;
            self.last_codec = codec;
            return self.allow;
        }
        fn setDark(raw: ?*anyopaque, dark: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.theme_calls += 1;
            self.last_dark = dark;
        }
    };

    var s = SettingsApp.init();
    var mock = MockPlatform{ .app_ptr = &s };
    s.attachRadioControlHook(.{
        .ctx = &mock,
        .toggleWifi = MockPlatform.toggleWifi,
        .scanWifi = MockPlatform.scanWifi,
        .joinWifi = MockPlatform.joinWifi,
        .leaveWifi = MockPlatform.leaveWifi,
        .toggleBt = MockPlatform.toggleBt,
        .scanBt = MockPlatform.scanBt,
        .connectBt = MockPlatform.connectBt,
        .disconnectBt = MockPlatform.disconnectBt,
        .selectCodec = MockPlatform.selectCodec,
    });
    s.attachThemeHook(.{ .ctx = &mock, .set_dark_mode_fn = MockPlatform.setDark });
    try std.testing.expect(s.wifi.radio_attached);
    try std.testing.expect(s.bt.radio_attached);

    // Wi-Fi: toggle -> scan -> join -> leave.
    s.handleAction(.wifi_toggle);
    try std.testing.expect(s.wifi.enabled and mock.last_wifi_enable);
    s.handleAction(.wifi_scan);
    try std.testing.expectEqual(@as(usize, 1), s.wifi.ap_count);
    try std.testing.expectEqual(@as(?u8, 46), s.wifi.aps[0].snrDb());
    s.handleAction(.{ .wifi_join_selected = "passphrase123" });
    try std.testing.expectEqual(connectivity.WifiState.connected, s.wifi.state);
    try std.testing.expectEqualStrings("RA8-Lab-5G", mock.last_ssid_buf[0..mock.last_ssid_len]);
    try std.testing.expectEqualStrings("passphrase123", mock.last_pass_buf[0..mock.last_pass_len]);
    s.handleAction(.wifi_disconnect);
    try std.testing.expectEqual(@as(u32, 1), mock.wifi_leaves);
    try std.testing.expectEqual(connectivity.WifiState.disconnected, s.wifi.state);

    // BT: toggle -> scan -> connect (uses BD_ADDR!) -> selectCodec -> disconnect.
    s.handleAction(.bt_toggle);
    try std.testing.expect(s.bt.enabled and mock.last_bt_enable);
    s.handleAction(.bt_scan);
    try std.testing.expectEqual(@as(usize, 1), s.bt.device_count);
    s.handleAction(.bt_pair_selected);
    try std.testing.expectEqualStrings("020000001001", mock.last_bt_target_buf[0..mock.last_bt_target_len]);
    try std.testing.expectEqual(connectivity.BtPairState.connected, s.bt.devices[0].state);
    s.handleAction(.{ .bt_select_codec = .aptx_hd });
    try std.testing.expectEqual(connectivity.BtCodec.aptx_hd, s.bt.active_codec);
    try std.testing.expectEqual(connectivity.BtCodec.aptx_hd, mock.last_codec);
    s.handleAction(.bt_disconnect);
    try std.testing.expectEqual(@as(u32, 1), mock.bt_disconnects);
    try std.testing.expect(s.bt.connectedDevice() == null);

    // Failure honesty: rejected hook calls do not lie about radio/codec state.
    mock.allow = false;
    s.handleAction(.wifi_toggle);
    try std.testing.expect(s.wifi.enabled);
    s.handleAction(.{ .wifi_join_selected = "wrongpass" });
    try std.testing.expectEqual(connectivity.WifiState.auth_failed, s.wifi.state);
    s.handleAction(.{ .bt_select_codec = .sbc });
    try std.testing.expectEqual(connectivity.BtCodec.aptx_hd, s.bt.active_codec);
    s.handleAction(.bt_pair_selected);
    try std.testing.expectEqual(connectivity.BtPairState.discovered, s.bt.devices[0].state);

    // ThemeHook fires on user toggle, not on external setDarkMode sync.
    s.handleAction(.display_toggle_dark_mode);
    try std.testing.expect(s.display.dark_mode and mock.last_dark and mock.theme_calls == 1);
    s.setDarkMode(false);
    try std.testing.expect(!s.display.dark_mode and mock.theme_calls == 1);

    s.detachRadioControlHook();
    s.detachThemeHook();
    try std.testing.expect(!s.wifi.radio_attached and !s.bt.radio_attached);
}
