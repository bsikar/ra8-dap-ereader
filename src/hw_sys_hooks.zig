//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! System-level Settings, QuickShade, Global Status Bar, USBHS MSC/DFU, and
//! A/B MRAM OTA hook bindings split out of `src/main.zig` and `src/hw_wavec_hooks.zig`.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const board = @import("board");

pub fn SystemHooks(comptime FullSystem: type) type {
    const fw_os = FullSystem.fw_os;
    const settings_mod = FullSystem.settings_mod;
    const launcher_mod = FullSystem.launcher_mod;

    return struct {
        pub fn attach(self: *FullSystem) void {
            self.launcher_app.inner.shade.attachAirplaneModeHook(.{
                .ctx = @ptrCast(self),
                .set_airplane_fn = onQuickShadeAirplaneMode,
            });
            self.launcher_app.inner.shade.attachDarkModeHook(.{
                .ctx = @ptrCast(self),
                .set_dark_mode_fn = onQuickShadeDarkMode,
            });
            self.launcher_app.inner.shade.attachRotationLockHook(.{
                .ctx = @ptrCast(self),
                .set_rotation_lock_fn = onQuickShadeRotationLock,
            });
            self.settings_app.inner.attachDisplayControlHook(.{
                .ctx = @ptrCast(self),
                .onDisplayChanged = onDisplaySettingsChanged,
            });
            self.settings_app.inner.attachStorageControlHook(.{
                .ctx = @ptrCast(self),
                .ejectSd = onStorageEject,
                .remountSd = onStorageRemount,
                .toggleUsbMsc = onStorageToggleUsbMsc,
                .enterUsbDfu = onStorageEnterUsbDfu,
            });
            self.settings_app.inner.attachClockControlHook(.{
                .ctx = @ptrCast(self),
                .onClockUpdated = onClockUpdated,
                .openSetupWizard = onOpenSetupWizard,
            });
        }

        pub noinline fn renderGlobalStatusBar(self: *const FullSystem, fb: []u8) void {
            var root_surf = ui_gfx.Surface.init(fw_os.DISPLAY_WIDTH, fw_os.DISPLAY_HEIGHT, fb, .gray4);
            var bar_surf = root_surf.subSurface(ui_gfx.Rect.init(0, 0, fw_os.DISPLAY_WIDTH, fw_os.STATUS_BAR_HEIGHT));
            const th = ui_gfx.theme.activeTheme();
            const ctx: ui_gfx.RenderCtx = .{ .surf = &bar_surf, .theme = th };
            var clk_buf: [12]u8 = undefined;
            const clk_txt = self.rtc_clock.formatTimeOrUnset(self.hw_services.last_uptime_ms, &clk_buf);
            const app_title: []const u8 = if (self.runtime.apps.activeApp()) |a| a.title else "Home";
            const sh = &self.launcher_app.inner.shade;
            const fl = self.runtime.compositor.frontlight;
            const hw = &self.last_telemetry;
            launcher_mod.status_bar.drawGlobalStatusBar(.{
                .app_title = app_title,
                .clock_text = clk_txt,
                .battery_pct = hw.soc_pct orelse 0,
                .battery_known = hw.soc_pct != null,
                .battery_charging = hw.isCharging(),
                .airplane_mode = sh.airplane_mode,
                .wifi_connected = self.hw_services.last_wifi.connected,
                .wifi_bars = if (self.hw_services.last_wifi.connected) 3 else 0,
                .bt_enabled = sh.bt_enabled,
                .bt_connected = self.hw_services.last_bt.connected,
                .frontlight_on = fl.enabled and (fl.warm > 0 or fl.cool > 0),
                .audio_playing = self.dap_app.inner.playback == .playing,
                .hold_locked = self.input_wiring.pocket_hold.isLocked(),
                .rotation_locked = self.hw_services.orient_mgr.config.locked,
                .mic_active = sh.mic_active,
                .mic_muted = sh.mic_muted,
            }, ctx);
        }

        fn onQuickShadeAirplaneMode(raw: ?*anyopaque, enabled: bool) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            self.hw_services.device_state.ui.airplane_mode = enabled;
            self.hw_services.device_state.has_ui = true;
            self.hw_services.markDeviceStateDirty();
            self.runtime.compositor.dirty.markAll(.du);
        }

        fn onQuickShadeDarkMode(raw: ?*anyopaque, dark: bool) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            ui_gfx.theme.setDarkMode(dark);
            self.settings_app.inner.display.theme_preset = ui_gfx.theme.activePreset();
            self.hw_services.device_state.ui.theme_preset = @backingInt(self.settings_app.inner.display.theme_preset);
            self.hw_services.device_state.has_ui = true;
            self.hw_services.markDeviceStateDirty();
            self.runtime.compositor.dirty.markAll(.gc16);
        }

        fn onQuickShadeRotationLock(raw: ?*anyopaque, locked: bool) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            self.hw_services.orient_mgr.setLocked(locked);
            self.settings_app.inner.display.rotation_locked = locked;
            self.hw_services.device_state.ui.rotation_locked = locked;
            self.hw_services.device_state.has_ui = true;
            self.hw_services.markDeviceStateDirty();
            self.runtime.compositor.dirty.markAll(.du);
        }

        fn onDisplaySettingsChanged(raw: ?*anyopaque, disp: *const settings_mod.device.DisplaySettings) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            ui_gfx.theme.setActivePreset(disp.theme_preset);
            self.launcher_app.inner.shade.dark_mode = disp.theme_preset.isDark();
            self.launcher_app.inner.shade.rotation_locked = disp.rotation_locked;
            self.launcher_app.inner.shade.frontlight_warm_pct = disp.frontlight_warm_pct;
            self.launcher_app.inner.shade.frontlight_cool_pct = disp.frontlight_cool_pct;
            self.runtime.compositor.frontlight.warm = disp.frontlight_warm_pct;
            self.runtime.compositor.frontlight.cool = disp.frontlight_cool_pct;
            self.runtime.compositor.frontlight.enabled = disp.frontlight_enabled and (disp.frontlight_warm_pct > 0 or disp.frontlight_cool_pct > 0);
            self.hw_services.setFrontlightAuto(disp.auto_frontlight);
            self.hw_services.orient_mgr.setLocked(disp.rotation_locked);
            const ori: board.orientation_mgr.Orientation = switch (disp.rotation_deg % 360) {
                90 => .deg_90,
                180 => .deg_180,
                270 => .deg_270,
                else => .deg_0,
            };
            if (self.hw_services.orient_mgr.current != ori) {
                self.hw_services.orient_mgr.setManualOrientation(ori);
            }
            const sleep_preset: board.orientation_mgr.AutoSleepTimeout = if (disp.sleep_timeout_s >= 3600)
                .never
            else if (disp.sleep_timeout_s >= 1800)
                .min_30
            else if (disp.sleep_timeout_s >= 900)
                .min_15
            else if (disp.sleep_timeout_s >= 600)
                .min_10
            else if (disp.sleep_timeout_s >= 300)
                .min_5
            else if (disp.sleep_timeout_s >= 180)
                .min_3
            else
                .min_1;
            self.input_wiring.power_ux.setAutoSleepTimeout(sleep_preset);
            self.reader_app.ctrl.settings.gc16_cadence = disp.gc16_cadence_pages;
            if (self.epd_drv) |*drv| {
                drv.setVcomMv(disp.vcom_mv);
                drv.setGammaCurve(disp.gamma_idx);
            }
            self.hw_services.device_state.ui.theme_preset = @backingInt(disp.theme_preset);
            self.hw_services.device_state.ui.rotation_locked = disp.rotation_locked;
            self.hw_services.device_state.ui.orientation = @backingInt(ori);
            self.hw_services.device_state.ui.refresh_pref = @min(@backingInt(disp.refresh_pref), 2);
            self.hw_services.device_state.ui.gc16_cadence = disp.gc16_cadence_pages;
            self.hw_services.device_state.ui.sleep_mode = @backingInt(disp.sleep_mode);
            self.hw_services.device_state.ui.vcom_mv = disp.vcom_mv;
            self.hw_services.device_state.ui.gamma_idx = disp.gamma_idx;
            self.hw_services.device_state.has_ui = true;
            self.hw_services.markDeviceStateDirty();
            self.runtime.compositor.dirty.markAll(.gc16);
        }

        fn onStorageEject(raw: ?*anyopaque) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            if (!self.hw_services.attached) return false;
            _ = self.hw_services.flushDeviceStateIfDirty(true);
            self.hw_services.rebindIoPtrs();
            self.hw_services.sd_svc.safeEject();
            self.hw_services.sd_hw.powerDownRails();
            self.hw_services.sd_safe_ejected = true;
            self.hw_services.clearMountedMedia(&self.reader_app, &self.dap_app.inner);
            self.hw_services.pushStorageToApps(&self.runtime, &self.settings_app.inner, &self.camera_app.inner);
            self.hw_services.publishMirror(&self.camera_app.inner, &self.launcher_app.inner);
            return true;
        }

        fn onStorageRemount(raw: ?*anyopaque) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            if (!self.hw_services.attached or !self.hw_services.sd_hw.isCardInserted()) return false;
            self.hw_services.sd_safe_ejected = false;
            self.hw_services.rebindIoPtrs();
            self.hw_services.sd_svc.mount(self.hw_services.sd_mount_opts) catch return false;
            self.hw_services.pushStorageToApps(&self.runtime, &self.settings_app.inner, &self.camera_app.inner);
            self.hw_services.publishMirror(&self.camera_app.inner, &self.launcher_app.inner);
            return true;
        }

        fn onStorageToggleUsbMsc(raw: ?*anyopaque, enable: bool) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            const mmio = if (self.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            if (enable) {
                if (self.hw_services.attached and self.hw_services.sd_svc.isMounted()) {
                    _ = self.hw_services.flushDeviceStateIfDirty(true);
                    self.hw_services.sd_svc.safeEject();
                }
                const blocks = board.usbhs_device.BlockAccessHook{
                    .ctx = @ptrCast(self),
                    .sector_count = if (self.hw_services.attached and self.hw_services.sd_svc.stats.sd_total_mib > 0)
                        self.hw_services.sd_svc.stats.sd_total_mib * 2048
                    else
                        2048,
                    .read_sector = usbMscReadSector,
                    .write_sector = usbMscWriteSector,
                };
                self.usb_msc_active = self.usbhs.enterMassStorage(mmio, blocks);
                return self.usb_msc_active;
            }
            self.usbhs.exitMassStorage(mmio);
            self.usb_msc_active = false;
            _ = onStorageRemount(raw);
            return true;
        }

        fn usbMscReadSector(raw: ?*anyopaque, lba: u32, out: *[512]u8) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            if (!self.hw_services.attached) return false;
            self.hw_services.sd_hw.readSector(lba, out) catch return false;
            return true;
        }

        fn usbMscWriteSector(raw: ?*anyopaque, lba: u32, data: *const [512]u8) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            if (!self.hw_services.attached) return false;
            self.hw_services.sd_hw.writeSector(lba, data) catch return false;
            return true;
        }

        fn onStorageEnterUsbDfu(raw: ?*anyopaque) bool {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return false));
            const mmio = if (self.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            self.usbhs.enterDfuRecovery(mmio);
            return true;
        }

        fn onClockUpdated(raw: ?*anyopaque, clk: *const settings_mod.device.ClockInfo) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            self.tz_offset_min = std.math.clamp(clk.tz_offset_min, -720, 840);
            self.rtc_clock.setTzOffsetMin(self.tz_offset_min);
            self.rtc_clock.use_24h = clk.clock_24h;
            self.launcher_app.inner.shade.simple_mode = clk.simple_mode;
            self.launcher_app.inner.shade.volume_display_0_100 = clk.volume_0_100;
            if (clk.year) |yr| {
                const mmio_opt: ?board.hal_mmio.MmioBus = if (self.board_handles) |h| h.mmio else null;
                _ = self.rtc_clock.setLocalDateTime(.{
                    .year = yr,
                    .month = clk.month,
                    .day = clk.day,
                    .hour = clk.hour,
                    .minute = clk.minute,
                    .second = 0,
                }, self.hw_services.last_uptime_ms, mmio_opt);
            }
            self.hw_services.device_state.ui.clock_24h = clk.clock_24h;
            self.hw_services.device_state.ui.temp_fahrenheit = clk.temp_fahrenheit;
            self.hw_services.device_state.ui.simple_mode = clk.simple_mode;
            self.hw_services.device_state.ui.vol_0_100 = clk.volume_0_100;
            self.hw_services.device_state.ui.tz_offset_min = self.tz_offset_min;
            self.hw_services.device_state.ui.pin_enabled = clk.pin_enabled;
            self.hw_services.device_state.has_ui = true;
            self.hw_services.markDeviceStateDirty();
            self.runtime.compositor.dirty.markAll(.du);
        }

        fn onOpenSetupWizard(raw: ?*anyopaque) void {
            const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
            self.launcher_app.inner.handleAction(.open_oobe);
            self.runtime.goHome() catch {};
            self.runtime.compositor.dirty.markAll(.gc16);
        }
    };
}

/// OTA controller bridge helpers split out of `src/hw_wavec_hooks.zig` (`RA8FW-2387`).
pub fn OtaBridge(comptime Owner: type, comptime SettingsMod: type) type {
    return struct {
        pub fn hook(owner: *Owner) SettingsMod.system.OtaControlHook {
            return .{
                .ctx = @ptrCast(owner),
                .checkForUpdate = checkForUpdate,
                .startDownload = startDownload,
                .commitAndReboot = commitAndReboot,
            };
        }

        fn checkForUpdate(raw: ?*anyopaque, ota: *SettingsMod.system.OtaController) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            const wifi_ok = sys.hw_services.last_wifi.connected;
            self.ota_updater.beginCheck(wifi_ok) catch {
                ota.state = .failed;
                ota.last_error = .no_network;
                return false;
            };
            if (sys.hw_services.attached and sys.hw_services.sd_svc.isMounted()) {
                var man_buf: [512]u8 = undefined;
                if (sys.hw_services.sd_svc.readFile("/STATE/OTA_MAN.JSN", &man_buf)) |mn| {
                    if (self.trusted_keystore.primaryKey()) |pk| {
                        if (self.ota_updater.acceptManifest(man_buf[0..mn], pk)) |_| {
                            const m = &self.ota_updater.manifest;
                            const kb: u32 = @max(@as(u32, 1), (m.size_bytes + 1023) / 1024);
                            ota.onCheckComplete(true, m.version(), kb);
                            return true;
                        } else |err| {
                            ota.state = .failed;
                            ota.last_error = if (err == error.BadSignature) .signature_invalid else .server_unavailable;
                            return false;
                        }
                    }
                } else |_| {}
            }
            ota.state = .failed;
            ota.last_error = .server_unavailable;
            return false;
        }

        fn startDownload(raw: ?*anyopaque, ota: *SettingsMod.system.OtaController) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!self.ota_updater.has_manifest) {
                ota.onTransferFailed(.download_error);
                return false;
            }
            ota.onDownloadProgress(100);
            ota.onSignatureVerified(self.ota_updater.slot_b_swap_armed);
            return self.ota_updater.slot_b_swap_armed;
        }

        fn commitAndReboot(raw: ?*anyopaque) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            if (!self.ota_updater.slot_b_swap_armed) return false;
            if (builtin.os.tag == .freestanding) {
                const mmio = if (sys.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
                mmio.barrier();
                mmio.write32(0xE000_ED0C, 0x05FA_0004);
                mmio.barrier();
            }
            return true;
        }
    };
}
