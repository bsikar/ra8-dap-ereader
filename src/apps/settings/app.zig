//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! System Settings application controller unifying Wi-Fi,
//! Bluetooth, Display/Frontlight, Power/2S Battery/PD, Task Manager, Storage,
//! Apps (.fwapp), Thermal, About/Versions, fw_ota Update, and Factory Reset screens.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const connectivity = @import("connectivity.zig");
const device = @import("device.zig");
const system = @import("system.zig");
const apps_manager = @import("apps_manager.zig");
const task_manager = @import("task_manager.zig");
const fmt_text = @import("text.zig");

pub const Section = enum(u8) {
    root_menu,
    wifi,
    bluetooth,
    display,
    power,
    task_manager,
    storage,
    apps,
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
            .task_manager => "System Monitor",
            .storage => "Storage",
            .apps => "Apps",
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

/// Root-menu row order shared by layout, render, touch, and key navigation.
/// Legacy rows keep their indices; Apps and Task Manager are appended.
pub const menu_sections = [_]Section{
    .wifi, .bluetooth, .display,       .power, .storage,      .thermal,
    .ota,  .about,     .factory_reset, .apps,  .task_manager,
};

pub const RadioControlHook = connectivity.RadioControlHook;
pub const AppInstallerHook = apps_manager.AppInstallerHook;
pub const TaskControlHook = task_manager.TaskControlHook;
pub const ClearCachesHook = device.ClearCachesHook;
pub const DisplayControlHook = device.DisplayControlHook;
pub const StorageControlHook = device.StorageControlHook;
pub const ClockControlHook = device.ClockControlHook;
pub const OtaControlHook = system.OtaControlHook;
pub const ClockInfo = device.ClockInfo;
pub const SystemNotice = device.SystemNotice;

/// Live Task Manager feed pushed by the platform (`main.zig`). `null` fields
/// leave the previous sample untouched; `tasks` replaces the whole task table.
pub const TaskDataFeed = struct {
    tasks: ?[]const task_manager.TaskEntry = null,
    cpu0_active_pct: ?u8 = null,
    cpu0_wfi_pct: ?u8 = null,
    audio_state: ?task_manager.AudioDaemonState = null,
    power: ?task_manager.PowerTelemetry = null,
    memory: ?task_manager.MemoryTelemetry = null,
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
    wifi_cycle_country,
    bt_toggle,
    bt_toggle_discover,
    bt_scan,
    bt_select: usize,
    bt_pair_selected,
    bt_disconnect,
    bt_unpair_selected,
    bt_select_codec: connectivity.BtCodec,
    bt_cycle_ldac_bitrate,
    display_cycle_refresh,
    display_set_refresh: device.RefreshPreference,
    display_set_warm: u8,
    display_set_cool: u8,
    display_toggle_frontlight,
    display_toggle_auto_frontlight,
    display_set_gc16_cadence: u8,
    display_step_gc16_cadence: i8,
    display_step_sleep_timeout: i8,
    display_cycle_theme,
    display_rotate_cw,
    display_toggle_rotation_lock,
    display_cycle_sleep_mode,
    display_step_vcom: i8,
    display_cycle_gamma,
    power_toggle_charge_limit_80,
    storage_safe_eject_sd,
    storage_remount_sd,
    storage_toggle_usb_msc,
    storage_enter_usb_dfu,
    storage_clear_caches,
    clock_step_hour: i8,
    clock_step_minute: i8,
    clock_cycle_tz,
    clock_toggle_24h,
    clock_toggle_temp_unit,
    clock_toggle_simple_mode,
    clock_toggle_pin_lock,
    clock_sync_sntp,
    open_setup_wizard,
    about_toggle_hw_specs,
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
    update_clock: device.ClockInfo,
    update_notice: device.SystemNotice,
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
    clock: device.ClockInfo = .{},
    notice: device.SystemNotice = .{},
    ota: system.OtaController = system.OtaController.init(),
    reset: system.FactoryResetController = system.FactoryResetController.init(),
    apps: apps_manager.AppsManager = .{},
    tasks: task_manager.TaskManagerApp = .{},
    wifi_kb_open: bool = false,
    wifi_kb: ui_gfx.keyboard.KeyboardState = .{},
    wifi_kb_error: ?[]const u8 = null,
    radio_hook: ?RadioControlHook = null,
    clear_caches_hook: ?ClearCachesHook = null,
    display_hook: ?DisplayControlHook = null,
    storage_hook: ?StorageControlHook = null,
    clock_hook: ?ClockControlHook = null,
    nav_focus_visible: bool = false,
    storage_status_buf: [64]u8 = @splat(0),
    storage_status_len: u8 = 0,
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

    /// Wires Settings -> Apps to the SD `/APPS/` installer and pulls the installed `.fwapp` list.
    pub fn attachAppInstallerHook(self: *SettingsApp, hook: AppInstallerHook) void {
        self.apps.attachHook(hook);
        self.apps.refreshInstalled();
    }

    pub fn detachAppInstallerHook(self: *SettingsApp) void {
        self.apps.detachHook();
    }

    /// Wires Settings -> Task Manager switch/suspend/stop and power-governor actions.
    pub fn attachTaskControlHook(self: *SettingsApp, hook: TaskControlHook) void {
        self.tasks.attachHook(hook);
    }

    pub fn detachTaskControlHook(self: *SettingsApp) void {
        self.tasks.hook = null;
    }

    pub fn attachClearCachesHook(self: *SettingsApp, hook: ClearCachesHook) void {
        self.clear_caches_hook = hook;
    }

    pub fn detachClearCachesHook(self: *SettingsApp) void {
        self.clear_caches_hook = null;
    }

    pub fn attachDisplayControlHook(self: *SettingsApp, hook: DisplayControlHook) void {
        self.display_hook = hook;
    }

    pub fn attachStorageControlHook(self: *SettingsApp, hook: StorageControlHook) void {
        self.storage_hook = hook;
    }

    pub fn attachClockControlHook(self: *SettingsApp, hook: ClockControlHook) void {
        self.clock_hook = hook;
    }

    pub fn attachOtaControlHook(self: *SettingsApp, hook: OtaControlHook) void {
        self.ota.attachHook(hook);
    }

    fn notifyDisplayChanged(self: *SettingsApp) void {
        if (self.display_hook) |h| {
            if (h.onDisplayChanged) |f| f(h.ctx, &self.display);
        }
    }

    fn notifyClockUpdated(self: *SettingsApp) void {
        if (self.clock_hook) |h| {
            if (h.onClockUpdated) |f| f(h.ctx, &self.clock);
        }
    }

    pub fn storageStatusMessage(self: *const SettingsApp) []const u8 {
        return self.storage_status_buf[0..self.storage_status_len];
    }

    fn setStorageStatus(self: *SettingsApp, msg: []const u8) void {
        self.storage_status_len = ui_gfx.copyBounded(self.storage_status_buf.len, &self.storage_status_buf, msg);
    }

    pub fn openWifiPassphraseKeyboard(self: *SettingsApp) void {
        self.wifi_kb.reset("", 63, "Enter Wi-Fi passphrase", true);
        self.wifi_kb_open = true;
        self.wifi_kb_error = null;
        self.dirty_refresh = .quality_gc16;
    }

    pub fn closeWifiPassphraseKeyboard(self: *SettingsApp) void {
        if (!self.wifi_kb_open and self.wifi_kb_error == null) return;
        self.wifi_kb_open = false;
        self.wifi_kb_error = null;
        self.dirty_refresh = .quality_gc16;
    }

    pub fn setClock(self: *SettingsApp, clock: device.ClockInfo) void {
        self.clock = clock;
        if (self.section == .about or self.section == .display) self.dirty_refresh = .fast_du;
    }

    pub fn setSystemNotice(self: *SettingsApp, notice: device.SystemNotice) void {
        self.notice = notice;
        self.dirty_refresh = .fast_du;
    }

    pub fn clearSystemNotice(self: *SettingsApp) void {
        self.notice.clear();
        self.dirty_refresh = .fast_du;
    }

    /// Pushes live task, CPU, power-rail, and memory telemetry into the Task Manager section.
    pub fn updateTaskData(self: *SettingsApp, feed: TaskDataFeed) void {
        const tm = &self.tasks;
        if (feed.tasks) |list| {
            const sel = tm.selected_task;
            const prev_scroll = tm.scroll_offset;
            tm.clearTasks();
            for (list) |entry| _ = tm.registerTask(entry);
            tm.selected_task = if (tm.task_count == 0) 0 else @min(sel, tm.task_count - 1);
            tm.scroll_offset = if (tm.task_count == 0) 0 else @min(prev_scroll, tm.task_count - 1);
        }
        if (feed.cpu0_active_pct != null or feed.cpu0_wfi_pct != null) {
            tm.updateCpuTelemetry(feed.cpu0_active_pct orelse tm.cpu0_active_pct, feed.cpu0_wfi_pct, feed.audio_state orelse tm.audio_daemon_state);
        } else if (feed.audio_state) |st| {
            tm.audio_daemon_state = st;
        }
        if (feed.power) |pwr| tm.updatePowerTelemetry(pwr);
        if (feed.memory) |mem| tm.updateMemoryTelemetry(mem);
        if (self.section == .task_manager and self.dirty_refresh != .quality_gc16) self.dirty_refresh = .fast_du;
    }

    /// Deep-links straight into a section (e.g. QuickShade long-press -> Wi-Fi / Bluetooth / Display).
    pub fn openSection(self: *SettingsApp, section: Section) void {
        for (menu_sections, 0..) |sec, i| {
            if (sec == section) self.menu_index = i;
        }
        self.handleAction(.{ .open_section = section });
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
                if (sec != .wifi) self.closeWifiPassphraseKeyboard();
                if (sec != .factory_reset) {
                    self.reset.cancel();
                }
                if (sec == .apps) self.apps.refreshInstalled();
                self.dirty_refresh = .quality_gc16;
            },
            .back => {
                if (self.section == .wifi and self.wifi_kb_open) {
                    self.closeWifiPassphraseKeyboard();
                    return;
                }
                if (self.section == .apps and self.apps.modal != .none) {
                    self.apps.dismissModal();
                    self.dirty_refresh = .quality_gc16;
                    return;
                }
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
                if (!next) self.closeWifiPassphraseKeyboard();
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
            .wifi_cycle_country => {
                const cc = self.wifi.cycleCountryCode();
                if (self.radio_hook) |hook| {
                    if (hook.setWifiCountry) |cc_fn| _ = cc_fn(hook.ctx, cc);
                }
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
                    if (self.radio_hook) |hook| {
                        if (dev.state == .connected) {
                            if (hook.disconnectBt) |disc_fn| _ = disc_fn(hook.ctx);
                        }
                        if (hook.unpairBt) |unpair_fn| _ = unpair_fn(hook.ctx, dev.connectTarget());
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
            .bt_cycle_ldac_bitrate => {
                const next_br = self.bt.ldac_bitrate.next();
                if (self.radio_hook) |hook| {
                    if (hook.setLdacBitrate) |br_fn| {
                        if (!br_fn(hook.ctx, next_br)) {
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                self.bt.ldac_bitrate = next_br;
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_refresh => {
                self.display.refresh_pref = self.display.refresh_pref.next();
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_set_refresh => |pref| {
                self.display.refresh_pref = pref;
                self.notifyDisplayChanged();
                self.dirty_refresh = if (pref == .quality_gc16) .quality_gc16 else .fast_du;
            },
            .display_set_warm => |pct| {
                self.display.setWarmPct(pct);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_set_cool => |pct| {
                self.display.setCoolPct(pct);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_toggle_frontlight => {
                self.display.toggleFrontlight();
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_toggle_auto_frontlight => {
                self.display.auto_frontlight = !self.display.auto_frontlight;
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_set_gc16_cadence => |pages| {
                self.display.setGc16Cadence(pages);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_step_gc16_cadence => |dir| {
                self.display.stepGc16Cadence(dir);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_step_sleep_timeout => |dir| {
                self.display.stepSleepTimeout(dir);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_theme => {
                self.display.cycleThemePreset();
                ui_gfx.theme.setActivePreset(self.display.theme_preset);
                self.notifyDisplayChanged();
                self.dirty_refresh = .quality_gc16;
            },
            .display_rotate_cw => {
                self.display.rotateCw();
                self.notifyDisplayChanged();
                self.dirty_refresh = .quality_gc16;
            },
            .display_toggle_rotation_lock => {
                self.display.rotation_locked = !self.display.rotation_locked;
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_sleep_mode => {
                self.display.cycleSleepMode();
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_step_vcom => |dir| {
                self.display.stepVcomMv(dir);
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_gamma => {
                self.display.cycleGamma();
                self.notifyDisplayChanged();
                self.dirty_refresh = .fast_du;
            },
            .power_toggle_charge_limit_80 => {
                // Routed through the Task Manager power hook so both pages share one charger state.
                self.tasks.power.charge_limit_80_pct = self.power.charge_limit_80_pct;
                if (self.tasks.toggleChargeLimit80()) self.power.charge_limit_80_pct = self.tasks.power.charge_limit_80_pct;
                self.dirty_refresh = .fast_du;
            },
            .storage_safe_eject_sd => {
                if (self.storage_hook) |h| {
                    if (h.ejectSd) |eject_fn| {
                        if (!eject_fn(h.ctx)) {
                            self.setStorageStatus("Safe eject failed");
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                if (self.storage.safeEjectSd()) self.setStorageStatus("microSD safely ejected");
                self.dirty_refresh = .fast_du;
            },
            .storage_remount_sd => {
                if (self.storage_hook) |h| {
                    if (h.remountSd) |remount_fn| {
                        if (!remount_fn(h.ctx)) {
                            self.setStorageStatus("microSD remount failed");
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                if (self.storage.remountSd()) self.setStorageStatus("microSD remounted");
                self.dirty_refresh = .fast_du;
            },
            .storage_toggle_usb_msc => {
                const next = !self.storage.usb_msc_active;
                if (self.storage_hook) |h| {
                    if (h.toggleUsbMsc) |msc_fn| {
                        if (!msc_fn(h.ctx, next)) {
                            self.setStorageStatus("USB Drive mode unavailable");
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                self.storage.usb_msc_active = next;
                self.setStorageStatus(if (next) "USB Drive (MSC) active" else "USB Drive (MSC) disconnected");
                self.dirty_refresh = .fast_du;
            },
            .storage_enter_usb_dfu => {
                if (self.storage_hook) |h| {
                    if (h.enterUsbDfu) |dfu_fn| _ = dfu_fn(h.ctx);
                }
                self.dirty_refresh = .fast_du;
            },
            .storage_clear_caches => {
                if (self.clear_caches_hook) |hook| {
                    if (hook.clearCaches) |clear_fn| {
                        if (!clear_fn(hook.ctx)) {
                            self.setStorageStatus("Cache clear failed");
                            self.dirty_refresh = .fast_du;
                            return;
                        }
                    }
                }
                const freed = self.storage.clearCaches();
                var sbuf: [24]u8 = undefined;
                var msg_buf: [64]u8 = undefined;
                const sz = device.StorageInfo.formatSizeMib(freed, &sbuf);
                const msg = if (freed > 0)
                    fmt_text.print(&msg_buf, "Cleared {s} of caches", .{sz})
                else
                    "Caches cleared (0 MB freed)";
                self.setStorageStatus(msg);
                self.dirty_refresh = .fast_du;
            },
            .clock_step_hour => |d| {
                self.clock.stepHour(d);
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_step_minute => |d| {
                self.clock.stepMinute(d);
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_cycle_tz => {
                self.clock.cycleTzPreset(1);
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_toggle_24h => {
                self.clock.clock_24h = !self.clock.clock_24h;
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_toggle_temp_unit => {
                self.clock.temp_fahrenheit = !self.clock.temp_fahrenheit;
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_toggle_simple_mode => {
                self.clock.simple_mode = !self.clock.simple_mode;
                self.clock.volume_0_100 = self.clock.simple_mode;
                self.notifyClockUpdated();
                self.dirty_refresh = .quality_gc16;
            },
            .clock_toggle_pin_lock => {
                self.clock.pin_enabled = !self.clock.pin_enabled;
                self.notifyClockUpdated();
                self.dirty_refresh = .fast_du;
            },
            .clock_sync_sntp => {
                if (self.clock_hook) |h| {
                    if (h.requestSntpSync) |sync_fn| _ = sync_fn(h.ctx);
                }
                self.dirty_refresh = .fast_du;
            },
            .open_setup_wizard => {
                if (self.clock_hook) |h| {
                    if (h.openSetupWizard) |oobe_fn| oobe_fn(h.ctx);
                }
                self.dirty_refresh = .quality_gc16;
            },
            .about_toggle_hw_specs => {
                self.about.show_hw_specs = !self.about.show_hw_specs;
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
            .update_clock => |clk| {
                self.clock = clk;
                self.dirty_refresh = .fast_du;
            },
            .update_notice => |nt| {
                self.notice = nt;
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
    try std.testing.expectEqual(@as(u8, 65), s.display.frontlight_warm_pct);
    try std.testing.expectEqual(RefreshHint.fast_du, s.consumeRefreshHint());

    // Deep-link (QuickShade long-press) lands on the subpage and syncs the menu cursor.
    s.openSection(.bluetooth);
    try std.testing.expectEqual(Section.bluetooth, s.section);
    try std.testing.expectEqual(@as(usize, 1), s.menu_index);
    s.openSection(.apps);
    try std.testing.expectEqual(@as(usize, 9), s.menu_index);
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
        .desktop_amp_capable = true,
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

test "settings Apps and Task Manager sections drive installer/task hooks and accept the live task feed" {
    const Mock = struct {
        installs: u32 = 0,
        uninstalls: u32 = 0,
        limit_calls: u32 = 0,
        last_limit: bool = false,
        stops: u32 = 0,

        fn list(_: ?*anyopaque, out: []apps_manager.InstalledUserApp) apps_manager.HookError!usize {
            out[0] = apps_manager.InstalledUserApp.init("notes", "Notes", "0.2.0", "Dev", 4096, 0, .verified);
            return 1;
        }
        fn uninstall(raw: ?*anyopaque, _: []const u8) apps_manager.HookError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.uninstalls += 1;
        }
        fn setLimit(raw: *anyopaque, on: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.limit_calls += 1;
            self.last_limit = on;
            return true;
        }
        fn stop(raw: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.stops += 1;
            return true;
        }
    };
    var mock = Mock{};
    var s = SettingsApp.init();

    // Apps: attaching the installer hook pulls the installed .fwapp registry.
    s.attachAppInstallerHook(.{ .ctx = &mock, .list_installed = Mock.list, .uninstall_app = Mock.uninstall });
    try std.testing.expectEqual(@as(usize, 1), s.apps.user_app_count);
    try std.testing.expectEqualStrings("Notes", s.apps.user_apps[0].name());
    s.openSection(.apps);
    s.apps.requestUninstall(0);
    // Back closes the uninstall modal first, then leaves the section.
    s.handleAction(.back);
    try std.testing.expectEqual(Section.apps, s.section);
    try std.testing.expect(s.apps.modal == .none);
    s.apps.requestUninstall(0);
    try std.testing.expect(s.apps.confirmUninstallModal());
    try std.testing.expectEqual(@as(u32, 1), mock.uninstalls);
    s.handleAction(.back);
    try std.testing.expectEqual(Section.root_menu, s.section);

    // Task Manager: platform feed replaces the task table and telemetry.
    s.attachTaskControlHook(.{ .ctx = &mock, .set_charge_limit = Mock.setLimit, .stop_app = Mock.stop });
    const feed_tasks = [_]task_manager.TaskEntry{
        task_manager.TaskEntry.init("reader", "E-Reader", .built_in, .active, 96, 30, true),
        task_manager.TaskEntry.init("notes", "Notes", .fwapp, .paused, 40, 5, true),
    };
    s.openSection(.task_manager);
    _ = s.consumeRefreshHint();
    s.updateTaskData(.{ .tasks = &feed_tasks, .cpu0_active_pct = 30, .power = .{ .soc_pct = 70, .pack_mv = 7700, .current_ma = -200 } });
    try std.testing.expectEqual(@as(usize, 2), s.tasks.task_count);
    try std.testing.expectEqual(@as(?u8, 70), s.tasks.cpu0_wfi_pct);
    try std.testing.expectEqual(@as(?i32, -1540), s.tasks.power.packPowerMw());
    try std.testing.expectEqual(RefreshHint.fast_du, s.consumeRefreshHint());
    try std.testing.expect(s.tasks.stopTask(1));
    try std.testing.expectEqual(@as(u32, 1), mock.stops);

    // Power page 80% toggle routes through the same task power hook.
    s.handleAction(.{ .open_section = .power });
    s.handleAction(.power_toggle_charge_limit_80);
    try std.testing.expect(s.power.charge_limit_80_pct and s.tasks.power.charge_limit_80_pct);
    try std.testing.expect(mock.last_limit and mock.limit_calls == 1);
    s.detachTaskControlHook();
    s.detachAppInstallerHook();
}

test "settings RadioControlHook executes all 9 callbacks with honest failure handling" {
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

    s.detachRadioControlHook();
    try std.testing.expect(!s.wifi.radio_attached and !s.bt.radio_attached);
}

test "settings storage clear caches hook, wifi keyboard lifecycle, clock/notice, and task scroll preservation" {
    const MockCache = struct {
        calls: u32 = 0,
        allow: bool = true,
        fn clear(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return self.allow;
        }
    };
    var mc = MockCache{};
    var s = SettingsApp.init();
    s.storage = .{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 65_536,
        .sd_books_mib = 1_024,
        .sd_caches_mib = 256,
    };
    s.attachClearCachesHook(.{ .ctx = &mc, .clearCaches = MockCache.clear });
    s.handleAction(.storage_clear_caches);
    try std.testing.expectEqual(@as(u32, 1), mc.calls);
    try std.testing.expectEqual(@as(u32, 0), s.storage.sd_caches_mib);
    try std.testing.expectEqualStrings("Cleared 256 MB of caches", s.storageStatusMessage());

    // Failure leaves caches untouched and reports failure.
    s.storage.sd_caches_mib = 128;
    mc.allow = false;
    s.handleAction(.storage_clear_caches);
    try std.testing.expectEqual(@as(u32, 128), s.storage.sd_caches_mib);
    try std.testing.expectEqualStrings("Cache clear failed", s.storageStatusMessage());
    s.detachClearCachesHook();

    // Wi-Fi keyboard opens cleanly and closes on Back before leaving Wi-Fi section.
    s.openSection(.wifi);
    s.openWifiPassphraseKeyboard();
    try std.testing.expect(s.wifi_kb_open);
    try std.testing.expect(s.wifi_kb.masked);
    s.handleAction(.back);
    try std.testing.expect(!s.wifi_kb_open);
    try std.testing.expectEqual(Section.wifi, s.section);
    s.handleAction(.back);
    try std.testing.expectEqual(Section.root_menu, s.section);

    // Clock & Safe Mode notice actions.
    s.handleAction(.{ .update_clock = .{ .year = 2026, .month = 12, .day = 30, .hour = 14, .minute = 22, .tz_offset_min = 0, .rtc_synced = true } });
    try std.testing.expectEqual(@as(?u16, 2026), s.clock.year);
    var n = device.SystemNotice{ .safe_mode = true };
    n.setReason("Safe mode active");
    s.handleAction(.{ .update_notice = n });
    try std.testing.expect(s.notice.isActive());
    s.clearSystemNotice();
    try std.testing.expect(!s.notice.isActive());

    // updateTaskData preserves scroll_offset when task table refreshes.
    var list: [8]task_manager.TaskEntry = undefined;
    for (&list, 0..) |*t, i| {
        var idb: [12]u8 = undefined;
        t.* = task_manager.TaskEntry.init(fmt_text.print(&idb, "app{d}", .{i}), "App", .fwapp, .paused, 32, 10, true);
    }
    s.updateTaskData(.{ .tasks = &list });
    s.tasks.scroll_offset = 4;
    s.updateTaskData(.{ .tasks = &list });
    try std.testing.expectEqual(@as(usize, 4), s.tasks.scroll_offset);
}
