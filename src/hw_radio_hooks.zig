//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Interactive Wi-Fi (`ESP32-C6` on `SCI0`), Bluetooth (`FSC-BT1058` on `SCI5`),
//! and `FactoryResetController` `WipeHook` bridge for `src/hw_services.zig`.

const std = @import("std");
const board = @import("board");

const mstpcrb_addr: usize = 0x4020_3004;
const mstp_sci0_bit: u32 = @as(u32, 1) << 31;
const mstp_sci5_bit: u32 = @as(u32, 1) << 26;

fn ungateMstpBit(mmio: board.hal_mmio.MmioBus, reg_addr: usize, bit: u32) void {
    mmio.write32(reg_addr, mmio.read32(reg_addr) & ~bit);
    _ = mmio.read32(reg_addr);
    mmio.barrier();
}

pub fn rssiToBars(rssi: ?i8) u8 {
    const r = rssi orelse return 0;
    if (r >= -55) return 4;
    if (r >= -67) return 3;
    if (r >= -78) return 2;
    return 1;
}

pub fn RadioHooks(
    comptime Owner: type,
    comptime FwOs: type,
    comptime SettingsMod: type,
    comptime DapMod: type,
    comptime LauncherMod: type,
) type {
    return struct {
        // Static .bss scan buffers keep ScanEntry/ScanPeer arrays off CPU0's 32 KiB DTCM stack.
        var wifi_scan_scratch: [SettingsMod.connectivity.max_wifi_aps]board.wifi_c6_driver.ScanEntry = undefined;
        var bt_scan_scratch: [SettingsMod.connectivity.max_bt_devices]board.bt_fsc_driver.ScanPeer = undefined;

        fn mapWifiSec(sec: board.wifi_c6_driver.WifiSecurity) SettingsMod.connectivity.WifiSecurity {
            return switch (sec) {
                .open => .open,
                .wpa2 => .wpa2,
                .wpa3 => .wpa3,
                .unknown => .wpa2,
            };
        }

        fn mapSettingsBtCodecToDrv(c: SettingsMod.connectivity.BtCodec) board.bt_fsc_driver.BtCodec {
            return switch (c) {
                .sbc => .sbc,
                .aac => .aac,
                .aptx => .aptx,
                .aptx_hd => .aptx_hd,
                .ldac => .ldac,
            };
        }

        fn mapDrvBtCodecToSettings(c: board.bt_fsc_driver.BtCodec) SettingsMod.connectivity.BtCodec {
            return switch (c) {
                .sbc => .sbc,
                .aac => .aac,
                .aptx => .aptx,
                .aptx_hd => .aptx_hd,
                .ldac, .aptx_adaptive, .aptx_lossless, .unknown => .ldac,
            };
        }

        fn ensureWifiReady(self: *Owner) bool {
            const pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.wifi_pwr_en).readHigh();
            const rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.reset_req_n).readHigh();
            if (!pwr or !rst) return false;
            if (!self.wifi_configured) {
                ungateMstpBit(self.mmio, mstpcrb_addr, mstp_sci0_bit);
                _ = self.wifi_sci.configure(0x19, false);
                self.wifi_configured = true;
            }
            self.wifi_drv.attach(self.wifi_sci.transport());
            return true;
        }

        fn ensureBtReady(self: *Owner) bool {
            const pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_pwr_en).readHigh();
            const rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_reset_n).readHigh();
            const sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl).readHigh();
            if (!pwr or !rst or !sys) return false;
            if (!self.bt_configured) {
                ungateMstpBit(self.mmio, mstpcrb_addr, mstp_sci5_bit);
                _ = self.bt_sci.configure(0x19, false);
                self.bt_configured = true;
            }
            self.bt_drv.attach(self.bt_sci.transport());
            return true;
        }

        fn pushConnectivity(self: *const Owner, runtime: *FwOs.Os) void {
            const bars: u8 = if (self.last_wifi.connected) rssiToBars(self.last_wifi.rssi_dbm) else 0;
            runtime.setConnectivityStatus(self.last_wifi.connected, bars, self.last_bt.connected, self.last_bt.connected);
        }

        fn pushWifiTelemetry(self: *const Owner, settings_app: *SettingsMod.SettingsApp) void {
            settings_app.handleAction(.{ .update_wifi_radio = .{
                .rssi_dbm = self.last_wifi.rssi_dbm,
                .noise_floor_dbm = self.last_wifi.noise_floor_dbm,
                .snr_db = self.last_wifi.computedSnrDb(),
                .channel = self.last_wifi.channel,
                .link_rate_mbps = self.last_wifi.link_rate_mbps,
            } });
        }

        fn pushBtTelemetry(self: *const Owner, settings_app: *SettingsMod.SettingsApp, dap_app: *DapMod.DapApp) void {
            settings_app.handleAction(.{ .update_bt_radio = .{
                .device_id = null,
                .telemetry = .{
                    .rssi_dbm = self.last_bt.rssi_dbm,
                    .tx_power_dbm = self.last_bt.tx_power_dbm,
                    .snr_db = self.last_bt.snr_db,
                    .link_quality_pct = self.last_bt.link_quality_pct,
                    .bitrate_kbps = self.last_bt.bitrate_kbps,
                    .battery_pct = self.last_bt.peer_battery_pct,
                },
            } });
            var sig = dap_app.out_ctrl.signal;
            sig.bt_rssi_dbm = self.last_bt.rssi_dbm;
            sig.bt_snr_db = self.last_bt.snr_db;
            sig.bt_bitrate_kbps = self.last_bt.bitrate_kbps;
            dap_app.updateSignalTelemetry(sig);
        }

        pub fn toggleWifi(raw: ?*anyopaque, enable: bool) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            var pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.wifi_pwr_en);
            var rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.reset_req_n);
            if (enable) {
                pwr.writeHigh(true);
                rst.writeHigh(true);
                self.mmio.barrier();
                _ = ensureWifiReady(self);
            } else {
                if (ensureWifiReady(self)) {
                    _ = self.wifi_drv.leave() catch {};
                }
                rst.writeHigh(false);
                pwr.writeHigh(false);
                self.mmio.barrier();
                self.last_wifi.clearLinkState();
                self.wifi_drv.telemetry.clearLinkState();
            }
            if (self.launcher_app_ptr) |lapp| lapp.shade.wifi_enabled = enable;
            if (self.settings_app_ptr) |sapp| sapp.wifi.setEnabled(enable);
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn scanWifi(raw: ?*anyopaque) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureWifiReady(self)) return false;
            const entries = &wifi_scan_scratch;
            const n = self.wifi_drv.scan(entries) catch return false;
            if (self.settings_app_ptr) |sapp| {
                sapp.wifi.clearScanResults();
                for (entries[0..n]) |*ap| {
                    sapp.wifi.addScanResultDetailed(
                        ap.ssid(),
                        ap.rssi_dbm orelse -70,
                        ap.noise_floor_dbm,
                        ap.snr_db,
                        ap.channel orelse 1,
                        mapWifiSec(ap.security),
                        false,
                    ) catch break;
                }
                sapp.wifi.finishScan();
            }
            return true;
        }

        pub fn joinWifi(raw: ?*anyopaque, ssid: []const u8, passphrase: []const u8) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureWifiReady(self)) return false;
            self.wifi_drv.join(ssid, passphrase) catch return false;
            self.last_wifi = self.wifi_drv.pollTelemetry();
            if (self.settings_app_ptr) |sapp| {
                sapp.wifi.onConnected(self.last_wifi.ip() orelse "0.0.0.0");
                pushWifiTelemetry(self, sapp);
            }
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn leaveWifi(raw: ?*anyopaque) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureWifiReady(self)) return false;
            self.wifi_drv.leave() catch return false;
            self.last_wifi.clearLinkState();
            if (self.settings_app_ptr) |sapp| pushWifiTelemetry(self, sapp);
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn toggleBt(raw: ?*anyopaque, enable: bool) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            var pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_pwr_en);
            var rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_reset_n);
            var sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl);
            if (enable) {
                const was_pwr = pwr.readHigh();
                pwr.writeHigh(true);
                rst.writeHigh(true);
                if (was_pwr) {
                    sys.writeHigh(true);
                } else {
                    self.bt_sys_ctrl_pending = true;
                    self.bt_pwr_on_ms = self.last_uptime_ms;
                }
                self.mmio.barrier();
                _ = ensureBtReady(self);
            } else {
                if (ensureBtReady(self)) {
                    _ = self.bt_drv.disconnectA2dp() catch {};
                }
                self.bt_sys_ctrl_pending = false;
                sys.writeHigh(false);
                rst.writeHigh(false);
                pwr.writeHigh(false);
                self.mmio.barrier();
                self.last_bt.clearLinkState();
                self.bt_drv.telemetry.clearLinkState();
                if (self.settings_app_ptr) |sapp| {
                    if (self.dap_app_ptr) |dapp| pushBtTelemetry(self, sapp, dapp);
                }
            }
            if (self.launcher_app_ptr) |lapp| lapp.shade.bt_enabled = enable;
            if (self.settings_app_ptr) |sapp| sapp.bt.setEnabled(enable);
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn scanBt(raw: ?*anyopaque) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureBtReady(self)) return false;
            const peers = &bt_scan_scratch;
            const n = self.bt_drv.btScan(peers) catch return false;
            if (self.settings_app_ptr) |sapp| {
                sapp.bt.clearDevices();
                for (peers[0..n], 0..) |*peer, idx| {
                    const nm = if (peer.name().len > 0) peer.name() else peer.addr();
                    sapp.bt.addDeviceWithAddr(
                        @intCast(idx + 1),
                        peer.addr(),
                        nm,
                        .ldac,
                        .discovered,
                        peer.rssi_dbm,
                    ) catch break;
                }
                _ = sapp.bt.setDiscovering(false);
            }
            return true;
        }

        pub fn connectBt(raw: ?*anyopaque, addr_or_name: []const u8) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureBtReady(self)) return false;
            self.bt_drv.connectA2dp(addr_or_name) catch return false;
            self.last_bt = self.bt_drv.pollTelemetry();
            if (self.settings_app_ptr) |sapp| {
                if (sapp.bt.selectedDevice()) |dev| {
                    _ = sapp.bt.completePairAndConnect(
                        dev.id,
                        mapDrvBtCodecToSettings(self.last_bt.codec_kind),
                        self.last_bt.peer_battery_pct,
                    );
                }
                if (self.dap_app_ptr) |dapp| pushBtTelemetry(self, sapp, dapp);
            }
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn disconnectBt(raw: ?*anyopaque) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureBtReady(self)) return false;
            self.bt_drv.disconnectA2dp() catch return false;
            self.last_bt.clearLinkState();
            if (self.settings_app_ptr) |sapp| {
                if (self.dap_app_ptr) |dapp| pushBtTelemetry(self, sapp, dapp);
            }
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn selectBtCodecSettings(raw: ?*anyopaque, codec: SettingsMod.connectivity.BtCodec) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureBtReady(self)) return false;
            self.bt_drv.setCodec(mapSettingsBtCodecToDrv(codec)) catch return false;
            self.last_bt = self.bt_drv.pollTelemetry();
            if (self.settings_app_ptr) |sapp| {
                if (self.dap_app_ptr) |dapp| pushBtTelemetry(self, sapp, dapp);
            }
            return true;
        }

        pub fn selectBtCodecLauncher(raw: ?*anyopaque, codec_label: []const u8) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (!ensureBtReady(self)) return false;
            const parsed = board.bt_fsc_driver.BtCodec.parse(codec_label);
            if (parsed == .unknown) return false;
            self.bt_drv.setCodec(parsed) catch return false;
            self.last_bt = self.bt_drv.pollTelemetry();
            if (self.settings_app_ptr) |sapp| {
                sapp.bt.selectCodec(mapDrvBtCodecToSettings(parsed));
                if (self.dap_app_ptr) |dapp| pushBtTelemetry(self, sapp, dapp);
            }
            return true;
        }

        pub fn settingsHook(self: *Owner) SettingsMod.RadioControlHook {
            return .{
                .ctx = @ptrCast(self),
                .toggleWifi = toggleWifi,
                .scanWifi = scanWifi,
                .joinWifi = joinWifi,
                .leaveWifi = leaveWifi,
                .toggleBt = toggleBt,
                .scanBt = scanBt,
                .connectBt = connectBt,
                .disconnectBt = disconnectBt,
                .selectCodec = selectBtCodecSettings,
            };
        }

        pub fn launcherHook(self: *Owner) LauncherMod.RadioControlHook {
            return .{
                .ctx = @ptrCast(self),
                .toggleWifi = toggleWifi,
                .scanWifi = scanWifi,
                .joinWifi = joinWifi,
                .leaveWifi = leaveWifi,
                .toggleBt = toggleBt,
                .scanBt = scanBt,
                .connectBt = connectBt,
                .disconnectBt = disconnectBt,
                .selectCodec = selectBtCodecLauncher,
            };
        }

        pub fn pollRadios(
            self: *Owner,
            runtime: *FwOs.Os,
            uptime_ms: u64,
            settings_app: *SettingsMod.SettingsApp,
            dap_app: *DapMod.DapApp,
        ) void {
            if (self.bt_sys_ctrl_pending and uptime_ms -| self.bt_pwr_on_ms >= 110) {
                var sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl);
                sys.writeHigh(true);
                self.mmio.barrier();
                self.bt_sys_ctrl_pending = false;
            }

            if (ensureWifiReady(self)) {
                if (!self.wifi_ver_polled) {
                    if (self.wifi_drv.queryVersion()) |ver| {
                        settings_app.about.c6_fw_ver = ver;
                        self.wifi_ver_polled = true;
                    } else |_| {}
                }
                self.last_wifi = self.wifi_drv.pollTelemetry();
                if (!settings_app.wifi.enabled) settings_app.wifi.setEnabled(true);
                if (self.launcher_app_ptr) |lapp| lapp.shade.wifi_enabled = true;
                pushWifiTelemetry(self, settings_app);
            } else {
                self.last_wifi.clearLinkState();
            }

            if (ensureBtReady(self)) {
                if (!self.bt_ver_polled) {
                    if (self.bt_drv.queryVersion()) |ver| {
                        settings_app.about.bt_fw_ver = ver;
                        self.bt_ver_polled = true;
                    } else |_| {}
                }
                self.last_bt = self.bt_drv.pollTelemetry();
                if (!settings_app.bt.enabled) settings_app.bt.setEnabled(true);
                if (self.launcher_app_ptr) |lapp| lapp.shade.bt_enabled = true;
                pushBtTelemetry(self, settings_app, dap_app);
            } else {
                self.last_bt.clearLinkState();
            }

            pushConnectivity(self, runtime);
        }

        pub fn factoryResetWipe(raw: *anyopaque, keep_sd_media: bool) bool {
            _ = keep_sd_media;
            const self: *Owner = @ptrCast(@alignCast(raw));
            if (self.sd_svc.isMounted()) {
                self.rebindIoPtrs();
                _ = self.sd_svc.wipeStateFiles() catch return false;
                self.sd_saves_count +|= 1;
            }
            self.sd_state_loaded_mask = 0;
            if (self.launcher_app_ptr) |lapp| lapp.recent_feed.clear();
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
            return true;
        }
    };
}
