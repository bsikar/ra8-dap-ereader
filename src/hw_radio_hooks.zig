//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Interactive Wi-Fi (`ESP32-C6` on `SCI0`), Bluetooth (`FSC-BT1058` on `SCI5`),
//! and `FactoryResetController` `WipeHook` bridge for `src/hw_services.zig`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

const mstpcrb_addr: usize = 0x4020_3004;
const mstp_sci0_bit: u32 = @as(u32, 1) << 31;
const mstp_sci5_bit: u32 = @as(u32, 1) << 26;

fn ungateMstpBit(mmio: board.hal_mmio.MmioBus, reg_addr: usize, bit: u32) void {
    mmio.write32(reg_addr, mmio.read32(reg_addr) & ~bit);
    _ = mmio.read32(reg_addr);
    mmio.barrier();
}

/// FSC-BT1058 3-stage Power-On Reset state machine (Rev 1.1 datasheet):
/// 1. `wait_sys_ctrl`: `BT_PWR_EN=1, BT_RESET_N=0, BT_SYS_CTRL=0` for >= 100 ms.
/// 2. `wait_reset_release`: `BT_PWR_EN=1, BT_SYS_CTRL=1, BT_RESET_N=0` for >= 25 ms (> 20 ms min).
/// 3. `idle`: release `BT_RESET_N=1` (`pwr=1, sys=1, rst=1`), radio ready for SCI5 AT traffic.
pub const BtPorStage = enum(u8) {
    idle = 0,
    wait_sys_ctrl = 1,
    wait_reset_release = 2,
};

pub const bt_por_sys_ctrl_delay_ms: u64 = 100;
pub const bt_por_reset_release_delay_ms: u64 = 25;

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
        var bt_paired_scratch: [SettingsMod.connectivity.max_bt_devices]board.bt_fsc_driver.PairedDevice = undefined;

        fn wifiPowerDelayMs(_: *anyopaque, ms: u32) void {
            if (builtin.os.tag == .freestanding) {
                var rem: u32 = ms;
                while (rem > 0) : (rem -= 1) {
                    var i: u32 = 0;
                    while (i < 48_000) : (i += 1) std.atomic.spinLoopHint();
                }
            }
        }

        fn normalizeAddrEqual(a: []const u8, b: []const u8) bool {
            var ia: usize = 0;
            var ib: usize = 0;
            while (true) {
                while (ia < a.len and (a[ia] == ':' or a[ia] == '-')) ia += 1;
                while (ib < b.len and (b[ib] == ':' or b[ib] == '-')) ib += 1;
                if (ia >= a.len or ib >= b.len) return ia >= a.len and ib >= b.len;
                if (std.ascii.toUpper(a[ia]) != std.ascii.toUpper(b[ib])) return false;
                ia += 1;
                ib += 1;
            }
        }

        /// Coordinates U405 I2S clock ownership and TS3A24159 AUDIO_SRC_SEL0/1 mux
        /// so U405 never contends on BCLK/LRCK against RA8P1 SSIE1 or XU316.
        pub fn setBtAudioMuxGuarded(self: *Owner, rx_sink_active: bool) bool {
            if (!ensureBtReady(self)) return false;
            if (rx_sink_active) {
                self.bt_drv.setAudioRole(.rx_sink) catch return false;
                self.bt_drv.setI2sMode(.master_rx) catch return false;
                board.xu316_driver.setAudioSourceMux(self.mmio, .bt_rx_sink);
            } else {
                board.xu316_driver.setAudioSourceMux(self.mmio, .ra8p1_ssie1);
                self.bt_drv.setI2sMode(.slave_hiz) catch return false;
                self.bt_drv.setAudioRole(.tx_source) catch return false;
            }
            return true;
        }

        /// Loads persisted FSC-BT1058 NVRAM paired devices (`AT+PLIST`) into Settings without
        /// wiping already-connected entries, and disables forced 48 kHz A2DP resampling.
        pub fn syncBtPairedList(self: *Owner, sapp: *SettingsMod.SettingsApp) usize {
            if (!ensureBtReady(self)) return 0;
            _ = self.bt_drv.setA2dpResample48k(false) catch {};
            if (self.bt_drv.i2s_mode != .slave_hiz) {
                _ = self.bt_drv.setI2sMode(.slave_hiz) catch {};
            }
            const n = self.bt_drv.queryPairedList(&bt_paired_scratch) catch return 0;
            self.bt_drv.paired_list_synced = true;
            var added: usize = 0;
            for (bt_paired_scratch[0..n], 0..) |*peer, idx| {
                const nm = if (peer.name().len > 0) peer.name() else peer.addr();
                if (upsertBtDevice(sapp, peer.addr(), nm, .paired, null, @intCast(idx + 1))) {
                    added += 1;
                }
            }
            return added;
        }

        fn upsertBtDevice(
            sapp: *SettingsMod.SettingsApp,
            addr_str: []const u8,
            name_str: []const u8,
            state: anytype,
            rssi_dbm: ?i8,
            fallback_id: u32,
        ) bool {
            const BtType = @TypeOf(sapp.bt);
            if (@hasField(BtType, "devices") and @hasField(BtType, "device_count")) {
                for (sapp.bt.devices[0..sapp.bt.device_count]) |*existing| {
                    if (addr_str.len > 0 and existing.addr().len > 0 and normalizeAddrEqual(existing.addr(), addr_str)) {
                        if (rssi_dbm != null) existing.rssi_dbm = rssi_dbm;
                        if (existing.state == .discovered and state == .paired) existing.state = .paired;
                        return false;
                    }
                }
                var next_id: u32 = fallback_id;
                while (true) : (next_id +|= 1) {
                    var dup = false;
                    for (sapp.bt.devices[0..sapp.bt.device_count]) |*existing| {
                        if (existing.id == next_id) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) break;
                }
                sapp.bt.addDeviceWithAddr(next_id, addr_str, name_str, .ldac, state, rssi_dbm) catch return false;
                return true;
            } else {
                sapp.bt.addDeviceWithAddr(fallback_id, addr_str, name_str, .ldac, state, rssi_dbm) catch return false;
                return true;
            }
        }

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

        fn ownerNowMs(raw: ?*anyopaque) u64 {
            const self: *const Owner = @ptrCast(@alignCast(raw orelse return 0));
            return self.last_uptime_ms;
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
            if (self.wifi_sci.now_ms_fn == null) {
                self.wifi_sci.clock_ctx = @ptrCast(self);
                self.wifi_sci.now_ms_fn = ownerNowMs;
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
            if (self.bt_sci.now_ms_fn == null) {
                self.bt_sci.clock_ctx = @ptrCast(self);
                self.bt_sci.now_ms_fn = ownerNowMs;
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
            const OutCtrlT = @TypeOf(dap_app.out_ctrl);
            if (@hasField(OutCtrlT, "env")) {
                if (@hasField(@TypeOf(dap_app.out_ctrl.env), "bt_connected")) {
                    var env = dap_app.out_ctrl.env;
                    if (env.bt_connected != self.last_bt.connected) {
                        env.bt_connected = self.last_bt.connected;
                        if (@hasDecl(OutCtrlT, "updateEnvironment")) {
                            _ = dap_app.out_ctrl.updateEnvironment(env);
                        } else {
                            dap_app.out_ctrl.env.bt_connected = self.last_bt.connected;
                        }
                    }
                }
            }
        }

        fn notifyWifiDisconnected(settings_app: *SettingsMod.SettingsApp) void {
            const WifiT = @TypeOf(settings_app.wifi);
            if (@hasDecl(WifiT, "disconnect")) {
                settings_app.wifi.disconnect();
            } else if (@hasField(WifiT, "state")) {
                settings_app.wifi.state = .disconnected;
            }
        }

        fn notifyBtDisconnected(settings_app: *SettingsMod.SettingsApp, dap_app: *DapMod.DapApp) void {
            const BtT = @TypeOf(settings_app.bt);
            if (@hasDecl(BtT, "connectedDevice") and @hasDecl(BtT, "onDisconnected")) {
                if (settings_app.bt.connectedDevice()) |dev| {
                    _ = settings_app.bt.onDisconnected(dev.id);
                }
            } else if (@hasDecl(BtT, "disconnectActive")) {
                _ = settings_app.bt.disconnectActive();
            }
            const DapT = @TypeOf(dap_app.*);
            if (@hasField(DapT, "playback") and @hasField(@TypeOf(dap_app.out_ctrl), "route")) {
                if (dap_app.out_ctrl.route == .bluetooth and dap_app.playback == .playing) {
                    dap_app.playback = .paused;
                }
            }
        }

        pub fn toggleWifi(raw: ?*anyopaque, enable: bool) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            if (enable) {
                // Rev 1.1 strapping: holds RADIO_UART_RTS (P604 / IO4) LOW >= 3 ms across
                // C6_EN rising edge so {IO4, IO5} = 00 latches SDIO boot mode cleanly.
                board.wifi_c6_driver.powerOnSequence(self.mmio, @ptrCast(self), wifiPowerDelayMs, .normal);
                _ = ensureWifiReady(self);
            } else {
                if (ensureWifiReady(self)) {
                    _ = self.wifi_drv.leave() catch {};
                }
                board.wifi_c6_driver.powerOffSequence(self.mmio);
                self.last_wifi.clearLinkState();
                self.wifi_drv.telemetry.clearLinkState();
                self.wifi_drv.clearSavedCredentials();
                self.wifi_drv.was_connected = false;
                self.wifi_drv.poll_pacer.reset();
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
            self.wifi_drv.was_connected = self.last_wifi.connected;
            self.wifi_drv.last_activity_ms = self.last_uptime_ms;
            self.wifi_drv.poll_pacer.markPolled(self.last_uptime_ms);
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
            if (self.settings_app_ptr) |sapp| {
                notifyWifiDisconnected(sapp);
                pushWifiTelemetry(self, sapp);
            }
            if (self.runtime_ptr) |rt| pushConnectivity(self, rt);
            return true;
        }

        pub fn toggleBt(raw: ?*anyopaque, enable: bool) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            var pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_pwr_en);
            var rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_reset_n);
            var sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl);
            if (enable) {
                const was_ready = pwr.readHigh() and rst.readHigh() and sys.readHigh();
                if (was_ready and self.bt_por_stage == .idle) {
                    _ = ensureBtReady(self);
                } else if (self.bt_por_stage == .idle) {
                    // FSC-BT1058 Stage 1: pwr=1, rst=0, sys=0; hold >= 100 ms before sys=1.
                    sys.writeHigh(false);
                    rst.writeHigh(false);
                    pwr.writeHigh(true);
                    self.mmio.barrier();
                    self.bt_por_stage = .wait_sys_ctrl;
                    self.bt_pwr_on_ms = self.last_uptime_ms;
                    self.bt_sys_ctrl_on_ms = 0;
                }
            } else {
                if (ensureBtReady(self)) {
                    _ = self.bt_drv.disconnectA2dp() catch {};
                }
                self.bt_por_stage = .idle;
                self.bt_pwr_on_ms = 0;
                self.bt_sys_ctrl_on_ms = 0;
                sys.writeHigh(false);
                rst.writeHigh(false);
                pwr.writeHigh(false);
                self.mmio.barrier();
                self.last_bt.clearLinkState();
                self.bt_drv.telemetry.clearLinkState();
                self.bt_drv.clearLastPeerAddr();
                self.bt_drv.was_connected = false;
                self.bt_drv.poll_pacer.reset();
                self.bt_drv.paired_list_synced = false;
                if (self.settings_app_ptr) |sapp| {
                    if (self.dap_app_ptr) |dapp| {
                        notifyBtDisconnected(sapp, dapp);
                        pushBtTelemetry(self, sapp, dapp);
                    }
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
                // Preserve paired and connected devices across rescans: prune only stale
                // `.discovered` entries and deduplicate newly discovered peers by BD_ADDR.
                const BtType = @TypeOf(sapp.bt);
                if (@hasField(BtType, "devices") and @hasField(BtType, "device_count")) {
                    var keep: usize = 0;
                    for (sapp.bt.devices[0..sapp.bt.device_count]) |dev| {
                        if (dev.state == .paired or dev.state == .connected or dev.state == .pairing) {
                            sapp.bt.devices[keep] = dev;
                            keep += 1;
                        }
                    }
                    sapp.bt.device_count = keep;
                    if (sapp.bt.selected_index >= keep) sapp.bt.selected_index = 0;
                }
                for (peers[0..n], 0..) |*peer, idx| {
                    const nm = if (peer.name().len > 0) peer.name() else peer.addr();
                    _ = upsertBtDevice(sapp, peer.addr(), nm, .discovered, peer.rssi_dbm, @intCast(idx + 1));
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
            self.bt_drv.was_connected = self.last_bt.connected;
            self.bt_drv.last_activity_ms = self.last_uptime_ms;
            self.bt_drv.poll_pacer.markPolled(self.last_uptime_ms);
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
                if (self.dap_app_ptr) |dapp| {
                    notifyBtDisconnected(sapp, dapp);
                    pushBtTelemetry(self, sapp, dapp);
                }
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
            self.last_uptime_ms = uptime_ms;
            switch (self.bt_por_stage) {
                .idle => {},
                .wait_sys_ctrl => {
                    // FSC-BT1058 Stage 2: after >= 100 ms, raise sys=1 while holding rst=0.
                    if (uptime_ms -| self.bt_pwr_on_ms >= bt_por_sys_ctrl_delay_ms) {
                        var sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl);
                        sys.writeHigh(true);
                        self.mmio.barrier();
                        self.bt_sys_ctrl_on_ms = uptime_ms;
                        self.bt_por_stage = .wait_reset_release;
                    }
                },
                .wait_reset_release => {
                    // FSC-BT1058 Stage 3: after +25 ms (> 20 ms min), release rst=1.
                    if (uptime_ms -| self.bt_sys_ctrl_on_ms >= bt_por_reset_release_delay_ms) {
                        var rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_reset_n);
                        rst.writeHigh(true);
                        self.mmio.barrier();
                        self.bt_por_stage = .idle;
                    }
                },
            }

            if (ensureWifiReady(self)) {
                if (self.wifi_drv.poll_pacer.isDue(uptime_ms)) {
                    self.wifi_drv.poll_pacer.markPolled(uptime_ms);
                    if (!self.wifi_ver_polled) {
                        if (self.wifi_drv.queryVersion()) |ver| {
                            settings_app.about.c6_fw_ver = ver;
                            self.wifi_ver_polled = true;
                        } else |_| {}
                    }
                    const prev_conn = self.wifi_drv.was_connected;
                    self.last_wifi = self.wifi_drv.pollTelemetryBounded();
                    if (!settings_app.wifi.enabled) settings_app.wifi.setEnabled(true);
                    if (self.launcher_app_ptr) |lapp| lapp.shade.wifi_enabled = true;
                    if (self.last_wifi.connected) {
                        self.wifi_drv.was_connected = true;
                        self.wifi_drv.reconnect.reset();
                    } else {
                        if (prev_conn) {
                            self.wifi_drv.was_connected = false;
                            notifyWifiDisconnected(settings_app);
                            if (self.wifi_drv.savedSsid() != null) {
                                self.wifi_drv.reconnect.arm(uptime_ms);
                            }
                        } else if (self.wifi_drv.savedSsid() != null and !self.wifi_drv.reconnect.armed and self.wifi_drv.reconnect.attempts == 0) {
                            self.wifi_drv.reconnect.arm(uptime_ms);
                        }
                        if (self.wifi_drv.tryAutoReconnect(uptime_ms)) {
                            self.last_wifi = self.wifi_drv.telemetry;
                            settings_app.wifi.onConnected(self.last_wifi.ip() orelse "0.0.0.0");
                        }
                    }
                    pushWifiTelemetry(self, settings_app);
                }
            } else {
                if (self.wifi_drv.was_connected) {
                    self.wifi_drv.was_connected = false;
                    notifyWifiDisconnected(settings_app);
                }
                self.last_wifi.clearLinkState();
            }

            if (ensureBtReady(self)) {
                if (self.bt_drv.poll_pacer.isDue(uptime_ms)) {
                    self.bt_drv.poll_pacer.markPolled(uptime_ms);
                    if (!self.bt_ver_polled) {
                        if (self.bt_drv.queryVersion()) |ver| {
                            settings_app.about.bt_fw_ver = ver;
                            self.bt_ver_polled = true;
                        } else |_| {}
                    }
                    if (!self.bt_drv.paired_list_synced) {
                        _ = syncBtPairedList(self, settings_app);
                    }
                    const prev_bt = self.bt_drv.was_connected;
                    self.last_bt = self.bt_drv.pollTelemetryBounded();
                    if (!settings_app.bt.enabled) settings_app.bt.setEnabled(true);
                    if (self.launcher_app_ptr) |lapp| lapp.shade.bt_enabled = true;
                    if (self.last_bt.connected) {
                        self.bt_drv.was_connected = true;
                        self.bt_drv.reconnect.reset();
                        if (self.last_bt.peerAddr()) |addr| self.bt_drv.saveLastPeerAddr(addr);
                    } else {
                        if (prev_bt) {
                            self.bt_drv.was_connected = false;
                            notifyBtDisconnected(settings_app, dap_app);
                            if (self.bt_drv.lastPeerAddr() != null) {
                                self.bt_drv.reconnect.arm(uptime_ms);
                            }
                        } else if (self.bt_drv.lastPeerAddr() != null and !self.bt_drv.reconnect.armed and self.bt_drv.reconnect.attempts == 0) {
                            self.bt_drv.reconnect.arm(uptime_ms);
                        }
                        if (self.bt_drv.tryAutoReconnect(uptime_ms)) {
                            self.last_bt = self.bt_drv.telemetry;
                        }
                    }
                    pushBtTelemetry(self, settings_app, dap_app);
                }
            } else {
                if (self.bt_drv.was_connected) {
                    self.bt_drv.was_connected = false;
                    notifyBtDisconnected(settings_app, dap_app);
                    pushBtTelemetry(self, settings_app, dap_app);
                }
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

test "rssiToBars maps signal thresholds cleanly" {
    try std.testing.expectEqual(@as(u8, 0), rssiToBars(null));
    try std.testing.expectEqual(@as(u8, 1), rssiToBars(-90));
    try std.testing.expectEqual(@as(u8, 1), rssiToBars(-79));
    try std.testing.expectEqual(@as(u8, 2), rssiToBars(-78));
    try std.testing.expectEqual(@as(u8, 2), rssiToBars(-68));
    try std.testing.expectEqual(@as(u8, 3), rssiToBars(-67));
    try std.testing.expectEqual(@as(u8, 3), rssiToBars(-56));
    try std.testing.expectEqual(@as(u8, 4), rssiToBars(-55));
    try std.testing.expectEqual(@as(u8, 4), rssiToBars(-35));
}

const RadioMockMmio = struct {
    port_out: [16]u32 = @splat(0),
    mstpcrb: u32 = mstp_sci0_bit | mstp_sci5_bit,
    sci0_rx: []const u8 = &.{},
    sci0_rx_pos: usize = 0,
    sci5_rx: []const u8 = &.{},
    sci5_rx_pos: usize = 0,
    sci5_repeat_reply: bool = false,
    sci0_tx_buf: [256]u8 = @splat(0),
    sci0_tx_len: usize = 0,
    sci5_tx_buf: [256]u8 = @splat(0),
    sci5_tx_len: usize = 0,

    fn bus(self: *RadioMockMmio) board.hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = bar,
        };
    }

    fn setSci0Reply(self: *RadioMockMmio, reply: []const u8) void {
        self.sci0_rx = reply;
        self.sci0_rx_pos = 0;
    }

    fn setSci5Reply(self: *RadioMockMmio, reply: []const u8) void {
        self.sci5_rx = reply;
        self.sci5_rx_pos = 0;
    }

    fn pinOutHigh(self: *const RadioMockMmio, sig: board.gpio.Signal) bool {
        return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *RadioMockMmio = @ptrCast(@alignCast(ptr));
        if (addr == mstpcrb_addr) return self.mstpcrb;
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            return self.port_out[bank];
        }
        const sci0 = board.hal_mmio.sci.base(board.hal_mmio.sci.esp32_channel).?;
        if (addr == sci0 + board.hal_mmio.sci.off_csr) {
            var csr: u32 = board.hal_mmio.sci.csr_tdre | board.hal_mmio.sci.csr_tend;
            if (self.sci0_rx_pos < self.sci0_rx.len) csr |= board.hal_mmio.sci.csr_rdrf;
            return csr;
        }
        if (addr == sci0 + board.hal_mmio.sci.off_rdr) {
            if (self.sci0_rx_pos < self.sci0_rx.len) {
                const b = self.sci0_rx[self.sci0_rx_pos];
                self.sci0_rx_pos += 1;
                return b;
            }
            return 0;
        }
        const sci5 = board.hal_mmio.sci.base(board.hal_mmio.sci.bt_channel).?;
        if (addr == sci5 + board.hal_mmio.sci.off_csr) {
            var csr: u32 = board.hal_mmio.sci.csr_tdre | board.hal_mmio.sci.csr_tend;
            if (self.sci5_rx_pos < self.sci5_rx.len) csr |= board.hal_mmio.sci.csr_rdrf;
            return csr;
        }
        if (addr == sci5 + board.hal_mmio.sci.off_rdr) {
            if (self.sci5_rx_pos < self.sci5_rx.len) {
                const b = self.sci5_rx[self.sci5_rx_pos];
                self.sci5_rx_pos += 1;
                return b;
            }
            return 0;
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *RadioMockMmio = @ptrCast(@alignCast(ptr));
        if (addr == mstpcrb_addr) {
            self.mstpcrb = val;
            return;
        }
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            if (off == board.hal_mmio.port_io.off_pcntr3) {
                self.port_out[bank] |= (val & 0xFFFF);
                self.port_out[bank] &= ~(val >> 16);
            }
            return;
        }
        const sci0 = board.hal_mmio.sci.base(board.hal_mmio.sci.esp32_channel).?;
        if (addr == sci0 + board.hal_mmio.sci.off_tdr and self.sci0_tx_len < self.sci0_tx_buf.len) {
            self.sci0_tx_buf[self.sci0_tx_len] = @truncate(val);
            self.sci0_tx_len += 1;
            return;
        }
        const sci5 = board.hal_mmio.sci.base(board.hal_mmio.sci.bt_channel).?;
        if (addr == sci5 + board.hal_mmio.sci.off_tdr) {
            const ch: u8 = @truncate(val);
            if (self.sci5_tx_len < self.sci5_tx_buf.len) {
                self.sci5_tx_buf[self.sci5_tx_len] = ch;
                self.sci5_tx_len += 1;
            }
            if (self.sci5_repeat_reply and ch == '\n') self.sci5_rx_pos = 0;
        }
    }

    fn bar(_: *anyopaque) void {}
};

test "RadioHooks manages Wi-Fi and BT power, scan, connect, 110 ms BT holdoff, codec, and factory wipe" {
    const StubOs = struct {
        pub const Os = struct {
            wifi_connected: bool = false,
            wifi_bars: u8 = 0,
            bt_connected: bool = false,
            bt_audio: bool = false,
            pub fn setConnectivityStatus(self: *@This(), wc: bool, wb: u8, bc: bool, ba: bool) void {
                self.wifi_connected = wc;
                self.wifi_bars = wb;
                self.bt_connected = bc;
                self.bt_audio = ba;
            }
        };
    };
    const StubSettings = struct {
        pub const connectivity = struct {
            pub const max_wifi_aps: usize = 4;
            pub const max_bt_devices: usize = 4;
            pub const WifiSecurity = enum(u8) { open, wpa2, wpa3 };
            pub const BtCodec = enum(u8) { sbc, aac, aptx, aptx_hd, ldac };
        };
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, connectivity.BtCodec) bool,
        };
        pub const SettingsApp = struct {
            about: struct { c6_fw_ver: []const u8 = "", bt_fw_ver: []const u8 = "" } = .{},
            wifi: struct {
                enabled: bool = false,
                scan_count: usize = 0,
                scan_finished: bool = false,
                first_sec: connectivity.WifiSecurity = .open,
                second_sec: connectivity.WifiSecurity = .open,
                connected_ip_buf: [20]u8 = @splat(0),
                connected_ip_len: usize = 0,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn clearScanResults(self: *@This()) void {
                    self.scan_count = 0;
                    self.scan_finished = false;
                }
                pub fn addScanResultDetailed(
                    self: *@This(),
                    _: []const u8,
                    _: i8,
                    _: ?i8,
                    _: ?u8,
                    _: u8,
                    sec: connectivity.WifiSecurity,
                    _: bool,
                ) error{Full}!void {
                    if (self.scan_count == 0) self.first_sec = sec;
                    if (self.scan_count == 1) self.second_sec = sec;
                    self.scan_count += 1;
                }
                pub fn finishScan(self: *@This()) void {
                    self.scan_finished = true;
                }
                pub fn onConnected(self: *@This(), ip: []const u8) void {
                    const n = @min(ip.len, self.connected_ip_buf.len);
                    @memcpy(self.connected_ip_buf[0..n], ip[0..n]);
                    self.connected_ip_len = n;
                }
            } = .{},
            bt: struct {
                const Dev = struct { id: u32 };
                enabled: bool = false,
                dev_count: usize = 0,
                discovering: bool = true,
                selected: ?Dev = .{ .id = 1 },
                last_codec: connectivity.BtCodec = .sbc,
                paired_count: u32 = 0,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn clearDevices(self: *@This()) void {
                    self.dev_count = 0;
                }
                pub fn addDeviceWithAddr(self: *@This(), _: u32, _: []const u8, _: []const u8, _: connectivity.BtCodec, _: enum { discovered, pairing, paired, connected }, _: ?i8) error{Full}!void {
                    self.dev_count += 1;
                }
                pub fn setDiscovering(self: *@This(), d: bool) bool {
                    self.discovering = d;
                    return d;
                }
                pub fn selectedDevice(self: *const @This()) ?Dev {
                    return self.selected;
                }
                pub fn completePairAndConnect(self: *@This(), _: u32, codec: connectivity.BtCodec, _: ?u8) bool {
                    self.last_codec = codec;
                    self.paired_count += 1;
                    return true;
                }
                pub fn selectCodec(self: *@This(), codec: connectivity.BtCodec) void {
                    self.last_codec = codec;
                }
            } = .{},
            wifi_telemetry_updates: u32 = 0,
            bt_telemetry_updates: u32 = 0,
            pub fn handleAction(self: *@This(), act: anytype) void {
                if (@hasField(@TypeOf(act), "update_wifi_radio")) self.wifi_telemetry_updates += 1;
                if (@hasField(@TypeOf(act), "update_bt_radio")) self.bt_telemetry_updates += 1;
            }
        };
    };
    const StubDap = struct {
        pub const DapApp = struct {
            out_ctrl: struct {
                signal: struct {
                    bt_rssi_dbm: ?i8 = null,
                    bt_snr_db: ?u8 = null,
                    bt_bitrate_kbps: ?u16 = null,
                } = .{},
            } = .{},
            pub fn updateSignalTelemetry(self: *@This(), sig: anytype) void {
                self.out_ctrl.signal = sig;
            }
        };
    };
    const StubLauncher = struct {
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, []const u8) bool,
        };
        pub const LauncherApp = struct {
            shade: struct { wifi_enabled: bool = false, bt_enabled: bool = false } = .{},
            recent_feed: struct {
                cleared: bool = false,
                pub fn clear(self: *@This()) void {
                    self.cleared = true;
                }
            } = .{},
        };
    };
    const StubOwner = struct {
        mmio: board.hal_mmio.MmioBus,
        last_uptime_ms: u64 = 1000,
        wifi_sci: board.wifi_c6_driver.Sci0Transport,
        wifi_drv: board.wifi_c6_driver.WifiC6Driver = .{},
        wifi_configured: bool = false,
        wifi_ver_polled: bool = false,
        last_wifi: board.wifi_c6_driver.WifiTelemetry = .{},
        bt_sci: board.bt_fsc_driver.Sci5Transport,
        bt_drv: board.bt_fsc_driver.BtFscDriver = .{},
        bt_configured: bool = false,
        bt_ver_polled: bool = false,
        bt_por_stage: BtPorStage = .idle,
        bt_pwr_on_ms: u64 = 0,
        bt_sys_ctrl_on_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},
        runtime_ptr: ?*StubOs.Os = null,
        settings_app_ptr: ?*StubSettings.SettingsApp = null,
        dap_app_ptr: ?*StubDap.DapApp = null,
        launcher_app_ptr: ?*StubLauncher.LauncherApp = null,
        sd_state_loaded_mask: u16 = 0x0F,
        sd_saves_count: u16 = 0,
        storage_applied: u32 = 0,
        sd_svc: struct {
            mounted: bool = true,
            wiped: bool = false,
            pub fn isMounted(self: *const @This()) bool {
                return self.mounted;
            }
            pub fn wipeStateFiles(self: *@This()) !u8 {
                self.wiped = true;
                return 3;
            }
        } = .{},
        pub fn rebindIoPtrs(_: *@This()) void {}
        pub fn applySettingsStorage(self: *@This(), _: *StubSettings.SettingsApp) void {
            self.storage_applied += 1;
        }
    };

    var mock = RadioMockMmio{};
    var rt = StubOs.Os{};
    var sapp = StubSettings.SettingsApp{};
    var dapp = StubDap.DapApp{};
    var lapp = StubLauncher.LauncherApp{};
    var owner = StubOwner{
        .mmio = mock.bus(),
        .wifi_sci = board.wifi_c6_driver.Sci0Transport.init(mock.bus()),
        .bt_sci = board.bt_fsc_driver.Sci5Transport.init(mock.bus()),
        .runtime_ptr = &rt,
        .settings_app_ptr = &sapp,
        .dap_app_ptr = &dapp,
        .launcher_app_ptr = &lapp,
    };
    owner.wifi_sci.poll_limit = 64;
    owner.bt_sci.poll_limit = 64;

    const Hooks = RadioHooks(StubOwner, StubOs, StubSettings, StubDap, StubLauncher);

    // 1. Scan fails cleanly when Wi-Fi rail is off; toggleWifi(true) powers rail + ungates SCI0.
    try std.testing.expect(!Hooks.scanWifi(@ptrCast(&owner)));
    try std.testing.expect(Hooks.toggleWifi(@ptrCast(&owner), true));
    try std.testing.expect(mock.pinOutHigh(board.gpio.radio.wifi_pwr_en));
    try std.testing.expect(mock.pinOutHigh(board.gpio.radio.reset_req_n));
    try std.testing.expectEqual(@as(u32, 0), mock.mstpcrb & mstp_sci0_bit);
    try std.testing.expect(owner.wifi_configured);
    try std.testing.expect(sapp.wifi.enabled and lapp.shade.wifi_enabled);

    // 2. Wi-Fi scan parses multiple APs and maps unknown security -> .wpa2.
    mock.setSci0Reply("+SCAN=Studio,-54,6,OPEN\r\n+SCAN=Lab,-68,11,WEP\r\nOK\r\n");
    try std.testing.expect(Hooks.scanWifi(@ptrCast(&owner)));
    try std.testing.expectEqual(@as(usize, 2), sapp.wifi.scan_count);
    try std.testing.expect(sapp.wifi.scan_finished);
    try std.testing.expectEqual(StubSettings.connectivity.WifiSecurity.open, sapp.wifi.first_sec);
    try std.testing.expectEqual(StubSettings.connectivity.WifiSecurity.wpa2, sapp.wifi.second_sec);

    // 3. Wi-Fi disable drives rails LOW and clears link state.
    mock.setSci0Reply("OK\r\n");
    owner.last_wifi.connected = true;
    try std.testing.expect(Hooks.toggleWifi(@ptrCast(&owner), false));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.radio.wifi_pwr_en));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.radio.reset_req_n));
    try std.testing.expect(!owner.last_wifi.connected);
    try std.testing.expect(!sapp.wifi.enabled and !lapp.shade.wifi_enabled);

    // 4. BT cold power-on enforces FSC-BT1058 3-stage POR:
    //    Stage 1: pwr=1, rst=0, sys=0 -> wait 100 ms
    //    Stage 2: sys=1, rst=0        -> wait +25 ms
    //    Stage 3: rst=1               -> SCI5 ready
    owner.last_uptime_ms = 1000;
    try std.testing.expect(Hooks.toggleBt(@ptrCast(&owner), true));
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.bt_pwr_en));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expectEqual(BtPorStage.wait_sys_ctrl, owner.bt_por_stage);
    try std.testing.expect(!Hooks.scanBt(@ptrCast(&owner)));
    try std.testing.expectEqual(mstp_sci5_bit, mock.mstpcrb & mstp_sci5_bit);

    // Duplicate toggleBt(true) mid-POR must NOT prematurely release sys_ctrl or reset_n.
    owner.last_uptime_ms = 1050;
    try std.testing.expect(Hooks.toggleBt(@ptrCast(&owner), true));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expectEqual(@as(u64, 1000), owner.bt_pwr_on_ms);

    // 99 ms elapsed: still Stage 1 (sys=0, rst=0).
    Hooks.pollRadios(&owner, &rt, 1099, &sapp, &dapp);
    try std.testing.expectEqual(BtPorStage.wait_sys_ctrl, owner.bt_por_stage);
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));

    // 100 ms elapsed: Stage 2 raises sys=1 while still holding rst=0 for +25 ms.
    Hooks.pollRadios(&owner, &rt, 1100, &sapp, &dapp);
    try std.testing.expectEqual(BtPorStage.wait_reset_release, owner.bt_por_stage);
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expect(!Hooks.scanBt(@ptrCast(&owner)));

    // +24 ms after sys=1: still holding rst=0.
    Hooks.pollRadios(&owner, &rt, 1124, &sapp, &dapp);
    try std.testing.expectEqual(BtPorStage.wait_reset_release, owner.bt_por_stage);
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));

    // +25 ms after sys=1 (125 ms total): Stage 3 releases rst=1 and ungates SCI5.
    Hooks.pollRadios(&owner, &rt, 1125, &sapp, &dapp);
    try std.testing.expectEqual(BtPorStage.idle, owner.bt_por_stage);
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.bt_pwr_en));
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expectEqual(@as(u32, 0), mock.mstpcrb & mstp_sci5_bit);

    // 5. BT scan + launcher codec validation (rejects unknown label, accepts LDAC).
    mock.setSci5Reply("+SCAN=AA:BB:CC:DD:EE:FF,-52,Headphones\r\nOK\r\n");
    try std.testing.expect(Hooks.scanBt(@ptrCast(&owner)));
    try std.testing.expectEqual(@as(usize, 1), sapp.bt.dev_count);
    try std.testing.expect(!sapp.bt.discovering);
    try std.testing.expect(!Hooks.selectBtCodecLauncher(@ptrCast(&owner), "INVALID_CODEC"));

    mock.setSci5Reply("OK\r\n");
    try std.testing.expect(Hooks.selectBtCodecLauncher(@ptrCast(&owner), "LDAC"));
    try std.testing.expectEqual(StubSettings.connectivity.BtCodec.ldac, sapp.bt.last_codec);

    // 6. BT disable drives all three BT pins LOW and clears link state.
    mock.setSci5Reply("OK\r\n");
    try std.testing.expect(Hooks.toggleBt(@ptrCast(&owner), false));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_pwr_en));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));
    try std.testing.expectEqual(BtPorStage.idle, owner.bt_por_stage);

    // 6b. Disabling BT mid-POR cancels the pending sequence cleanly and drives all 3 pins LOW.
    owner.last_uptime_ms = 2000;
    try std.testing.expect(Hooks.toggleBt(@ptrCast(&owner), true));
    try std.testing.expectEqual(BtPorStage.wait_sys_ctrl, owner.bt_por_stage);
    try std.testing.expect(Hooks.toggleBt(@ptrCast(&owner), false));
    try std.testing.expectEqual(BtPorStage.idle, owner.bt_por_stage);
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_pwr_en));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_reset_n));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.bt_sys_ctrl));

    // 7. factoryResetWipe wipes SD state files, clears recent feed, and refreshes settings.
    try std.testing.expect(Hooks.factoryResetWipe(@ptrCast(&owner), true));
    try std.testing.expect(owner.sd_svc.wiped);
    try std.testing.expectEqual(@as(u16, 0), owner.sd_state_loaded_mask);
    try std.testing.expect(lapp.recent_feed.cleared);
    try std.testing.expectEqual(@as(u32, 1), owner.storage_applied);
}

test "hw_radio_hooks preserves paired BT devices on rescan, syncs AT+PLIST, guards I2S mux, and uses C6 strap sequence" {
    const BtStubSettings = struct {
        pub const connectivity = struct {
            pub const max_wifi_aps: usize = 4;
            pub const max_bt_devices: usize = 6;
            pub const WifiSecurity = enum(u8) { open, wpa2, wpa3 };
            pub const BtCodec = enum(u8) { sbc, aac, aptx, aptx_hd, ldac };
            pub const BtPairState = enum(u8) { discovered, pairing, paired, connected };
        };
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, connectivity.BtCodec) bool,
        };
        pub const Dev = struct {
            id: u32 = 0,
            addr_buf: [18]u8 = @splat(0),
            addr_len: u8 = 0,
            name_buf: [32]u8 = @splat(0),
            name_len: u8 = 0,
            preferred_codec: connectivity.BtCodec = .ldac,
            state: connectivity.BtPairState = .discovered,
            rssi_dbm: ?i8 = null,
            pub fn addr(self: *const @This()) []const u8 {
                return self.addr_buf[0..self.addr_len];
            }
        };
        pub const SettingsApp = struct {
            about: struct { c6_fw_ver: []const u8 = "", bt_fw_ver: []const u8 = "" } = .{},
            wifi: struct {
                enabled: bool = false,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn clearScanResults(_: *@This()) void {}
                pub fn addScanResultDetailed(_: *@This(), _: []const u8, _: i8, _: ?i8, _: ?u8, _: u8, _: connectivity.WifiSecurity, _: bool) error{Full}!void {}
                pub fn finishScan(_: *@This()) void {}
                pub fn onConnected(_: *@This(), _: []const u8) void {}
            } = .{},
            bt: struct {
                enabled: bool = false,
                discovering: bool = true,
                devices: [connectivity.max_bt_devices]Dev = @splat(.{}),
                device_count: usize = 0,
                selected_index: usize = 0,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn setDiscovering(self: *@This(), d: bool) bool {
                    self.discovering = d;
                    return d;
                }
                pub fn addDeviceWithAddr(self: *@This(), id: u32, addr_s: []const u8, name_s: []const u8, c: connectivity.BtCodec, st: connectivity.BtPairState, rssi: ?i8) error{Full}!void {
                    if (self.device_count >= self.devices.len) return error.Full;
                    var d: Dev = .{ .id = id, .preferred_codec = c, .state = st, .rssi_dbm = rssi };
                    const al = @min(addr_s.len, d.addr_buf.len);
                    @memcpy(d.addr_buf[0..al], addr_s[0..al]);
                    d.addr_len = @intCast(al);
                    const nl = @min(name_s.len, d.name_buf.len);
                    @memcpy(d.name_buf[0..nl], name_s[0..nl]);
                    d.name_len = @intCast(nl);
                    self.devices[self.device_count] = d;
                    self.device_count += 1;
                }
                pub fn selectedDevice(_: *const @This()) ?Dev {
                    return null;
                }
                pub fn completePairAndConnect(_: *@This(), _: u32, _: connectivity.BtCodec, _: ?u8) bool {
                    return true;
                }
                pub fn disconnectActive(_: *@This()) bool {
                    return true;
                }
                pub fn selectCodec(_: *@This(), _: connectivity.BtCodec) void {}
            } = .{},
            pub fn handleAction(_: *@This(), _: anytype) void {}
        };
    };
    const StubOs = struct {
        pub const Os = struct {
            pub fn setConnectivityStatus(_: *@This(), _: bool, _: u8, _: bool, _: bool) void {}
        };
    };
    const StubDap = struct {
        pub const DapApp = struct {
            out_ctrl: struct { signal: struct { bt_rssi_dbm: ?i8 = null, bt_snr_db: ?u8 = null, bt_bitrate_kbps: ?u16 = null } = .{} } = .{},
            pub fn updateSignalTelemetry(_: *@This(), _: anytype) void {}
        };
    };
    const StubLauncher = struct {
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, []const u8) bool,
        };
        pub const LauncherApp = struct {
            shade: struct { wifi_enabled: bool = false, bt_enabled: bool = false } = .{},
            recent_feed: struct {
                pub fn clear(_: *@This()) void {}
            } = .{},
        };
    };
    const Owner = struct {
        mmio: board.hal_mmio.MmioBus,
        wifi_sci: board.wifi_c6_driver.Sci0Transport,
        wifi_drv: board.wifi_c6_driver.WifiC6Driver = .{},
        wifi_configured: bool = false,
        wifi_ver_polled: bool = false,
        last_wifi: board.wifi_c6_driver.WifiTelemetry = .{},
        bt_sci: board.bt_fsc_driver.Sci5Transport,
        bt_drv: board.bt_fsc_driver.BtFscDriver = .{},
        bt_configured: bool = false,
        bt_ver_polled: bool = false,
        bt_por_stage: BtPorStage = .idle,
        bt_pwr_on_ms: u64 = 0,
        bt_sys_ctrl_on_ms: u64 = 0,
        last_uptime_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},
        sd_svc: struct {
            pub fn isMounted(_: *const @This()) bool {
                return false;
            }
            pub fn wipeStateFiles(_: *@This()) !void {}
        } = .{},
        sd_saves_count: u16 = 0,
        sd_state_loaded_mask: u16 = 0,
        settings_app_ptr: ?*BtStubSettings.SettingsApp = null,
        launcher_app_ptr: ?*StubLauncher.LauncherApp = null,
        dap_app_ptr: ?*StubDap.DapApp = null,
        runtime_ptr: ?*StubOs.Os = null,
        pub fn rebindIoPtrs(_: *@This()) void {}
        pub fn applySettingsStorage(_: *@This(), _: *BtStubSettings.SettingsApp) void {}
    };
    const Hooks = RadioHooks(Owner, StubOs, BtStubSettings, StubDap, StubLauncher);

    var mock: RadioMockMmio = .{};
    var sapp: BtStubSettings.SettingsApp = .{};
    var owner: Owner = .{
        .mmio = mock.bus(),
        .wifi_sci = board.wifi_c6_driver.Sci0Transport.init(mock.bus()),
        .bt_sci = board.bt_fsc_driver.Sci5Transport.init(mock.bus()),
        .settings_app_ptr = &sapp,
    };

    // Wi-Fi toggle uses wifi_c6_driver.powerOnSequence (sets boot=1, pwr=1, rst=1).
    try std.testing.expect(Hooks.toggleWifi(@ptrCast(&owner), true));
    try std.testing.expect(mock.pinOutHigh(board.gpio.radio.wifi_pwr_en));
    try std.testing.expect(mock.pinOutHigh(board.gpio.radio.reset_req_n));
    try std.testing.expect(mock.pinOutHigh(board.gpio.radio.boot));

    // Seed an already-connected device and a stale discovered device.
    try sapp.bt.addDeviceWithAddr(10, "001122334455", "Focal Bathys", .ldac, .connected, -55);
    try sapp.bt.addDeviceWithAddr(11, "AABBCCDDEEFF", "Stale Earbuds", .sbc, .discovered, -80);
    // Bring BT pins high directly for unit test.
    var bt_pwr = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_pwr_en);
    var bt_sys = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_sys_ctrl);
    var bt_rst = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_reset_n);
    bt_pwr.writeHigh(true);
    bt_sys.writeHigh(true);
    bt_rst.writeHigh(true);

    // Rescan must keep the connected peer, drop stale discovered, and add new peer (plus update RSSI on existing).
    mock.setSci5Reply("+SCAN=00:11:22:33:44:55,-49,Focal Bathys\r\n+SCAN=112233445566,-61,Sony WH1000XM5\r\nOK\r\n");
    try std.testing.expect(Hooks.scanBt(@ptrCast(&owner)));
    try std.testing.expectEqual(@as(usize, 2), sapp.bt.device_count);
    try std.testing.expectEqual(BtStubSettings.connectivity.BtPairState.connected, sapp.bt.devices[0].state);
    try std.testing.expectEqual(@as(?i8, -49), sapp.bt.devices[0].rssi_dbm);
    try std.testing.expectEqualStrings("112233445566", sapp.bt.devices[1].addr());

    // BT RX sink mux guard sets AUDIO_SRC_SEL=01 and switches back to SSIE1 + slave/Hi-Z on TX.
    mock.sci5_repeat_reply = true;
    mock.setSci5Reply("OK\r\n");
    try std.testing.expect(Hooks.setBtAudioMuxGuarded(&owner, true));
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.src_sel0));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.src_sel1));
    try std.testing.expectEqual(board.bt_fsc_driver.BtI2sMode.master_rx, owner.bt_drv.i2s_mode);

    mock.setSci5Reply("OK\r\nOK\r\nOK\r\nOK\r\n");
    try std.testing.expect(Hooks.setBtAudioMuxGuarded(&owner, false));
    try std.testing.expect(!mock.pinOutHigh(board.gpio.audio.src_sel0));
    try std.testing.expect(mock.pinOutHigh(board.gpio.audio.src_sel1));
    try std.testing.expectEqual(board.bt_fsc_driver.BtI2sMode.slave_hiz, owner.bt_drv.i2s_mode);
}

test "pollRadios paces AT polling at 2.5 s, propagates stale Wi-Fi/BT drops to Settings+DAP, and auto-pauses BT audio" {
    const TransitSettings = struct {
        pub const connectivity = struct {
            pub const max_wifi_aps: usize = 4;
            pub const max_bt_devices: usize = 4;
            pub const WifiSecurity = enum(u8) { open, wpa2, wpa3 };
            pub const BtCodec = enum(u8) { sbc, aac, aptx, aptx_hd, ldac };
            pub const BtPairState = enum(u8) { discovered, pairing, paired, connected };
        };
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, connectivity.BtCodec) bool,
        };
        pub const Dev = struct { id: u32 = 1 };
        pub const SettingsApp = struct {
            about: struct { c6_fw_ver: []const u8 = "", bt_fw_ver: []const u8 = "" } = .{},
            wifi: struct {
                enabled: bool = true,
                connected_ui: bool = true,
                disconnect_calls: u32 = 0,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn clearScanResults(_: *@This()) void {}
                pub fn addScanResultDetailed(_: *@This(), _: []const u8, _: i8, _: ?i8, _: ?u8, _: u8, _: connectivity.WifiSecurity, _: bool) error{Full}!void {}
                pub fn finishScan(_: *@This()) void {}
                pub fn onConnected(self: *@This(), _: []const u8) void {
                    self.connected_ui = true;
                }
                pub fn disconnect(self: *@This()) void {
                    self.connected_ui = false;
                    self.disconnect_calls += 1;
                }
            } = .{},
            bt: struct {
                enabled: bool = true,
                connected_ui: bool = true,
                disconnected_id: ?u32 = null,
                pub fn setEnabled(self: *@This(), on: bool) void {
                    self.enabled = on;
                }
                pub fn addDeviceWithAddr(_: *@This(), _: u32, _: []const u8, _: []const u8, _: connectivity.BtCodec, _: connectivity.BtPairState, _: ?i8) error{Full}!void {}
                pub fn setDiscovering(_: *@This(), d: bool) bool {
                    return d;
                }
                pub fn selectedDevice(_: *const @This()) ?Dev {
                    return .{ .id = 7 };
                }
                pub fn connectedDevice(self: *const @This()) ?Dev {
                    return if (self.connected_ui) .{ .id = 7 } else null;
                }
                pub fn completePairAndConnect(self: *@This(), _: u32, _: connectivity.BtCodec, _: ?u8) bool {
                    self.connected_ui = true;
                    return true;
                }
                pub fn onDisconnected(self: *@This(), id: u32) bool {
                    self.connected_ui = false;
                    self.disconnected_id = id;
                    return true;
                }
                pub fn selectCodec(_: *@This(), _: connectivity.BtCodec) void {}
            } = .{},
            pub fn handleAction(_: *@This(), _: anytype) void {}
        };
    };
    const TransitOs = struct {
        pub const Os = struct {
            wifi_up: bool = false,
            bt_up: bool = false,
            pub fn setConnectivityStatus(self: *@This(), w: bool, _: u8, b: bool, _: bool) void {
                self.wifi_up = w;
                self.bt_up = b;
            }
        };
    };
    const TransitDap = struct {
        pub const DapApp = struct {
            playback: enum { stopped, playing, paused } = .playing,
            out_ctrl: struct {
                route: enum { se_3_5mm, bal_4_4mm, bluetooth, usb_dac } = .bluetooth,
                env: struct { bt_connected: bool = true } = .{},
                signal: struct { bt_rssi_dbm: ?i8 = null, bt_snr_db: ?u8 = null, bt_bitrate_kbps: ?u16 = null } = .{},
                pub fn updateEnvironment(self: *@This(), e: @TypeOf(self.env)) void {
                    self.env = e;
                }
            } = .{},
            pub fn updateSignalTelemetry(_: *@This(), _: anytype) void {}
        };
    };
    const TransitLauncher = struct {
        pub const RadioControlHook = struct {
            ctx: ?*anyopaque = null,
            toggleWifi: *const fn (?*anyopaque, bool) bool,
            scanWifi: *const fn (?*anyopaque) bool,
            joinWifi: *const fn (?*anyopaque, []const u8, []const u8) bool,
            leaveWifi: *const fn (?*anyopaque) bool,
            toggleBt: *const fn (?*anyopaque, bool) bool,
            scanBt: *const fn (?*anyopaque) bool,
            connectBt: *const fn (?*anyopaque, []const u8) bool,
            disconnectBt: *const fn (?*anyopaque) bool,
            selectCodec: *const fn (?*anyopaque, []const u8) bool,
        };
        pub const LauncherApp = struct {
            shade: struct { wifi_enabled: bool = false, bt_enabled: bool = false } = .{},
            recent_feed: struct {
                pub fn clear(_: *@This()) void {}
            } = .{},
        };
    };
    const TransitOwner = struct {
        mmio: board.hal_mmio.MmioBus,
        last_uptime_ms: u64 = 1000,
        wifi_sci: board.wifi_c6_driver.Sci0Transport,
        wifi_drv: board.wifi_c6_driver.WifiC6Driver = .{},
        wifi_configured: bool = false,
        wifi_ver_polled: bool = true,
        last_wifi: board.wifi_c6_driver.WifiTelemetry = .{},
        bt_sci: board.bt_fsc_driver.Sci5Transport,
        bt_drv: board.bt_fsc_driver.BtFscDriver = .{},
        bt_configured: bool = false,
        bt_ver_polled: bool = true,
        bt_por_stage: BtPorStage = .idle,
        bt_pwr_on_ms: u64 = 0,
        bt_sys_ctrl_on_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},
        sd_svc: struct {
            pub fn isMounted(_: *const @This()) bool {
                return false;
            }
            pub fn wipeStateFiles(_: *@This()) !void {}
        } = .{},
        sd_saves_count: u16 = 0,
        sd_state_loaded_mask: u16 = 0,
        settings_app_ptr: ?*TransitSettings.SettingsApp = null,
        launcher_app_ptr: ?*TransitLauncher.LauncherApp = null,
        dap_app_ptr: ?*TransitDap.DapApp = null,
        runtime_ptr: ?*TransitOs.Os = null,
        pub fn rebindIoPtrs(_: *@This()) void {}
        pub fn applySettingsStorage(_: *@This(), _: *TransitSettings.SettingsApp) void {}
    };

    const Hooks = RadioHooks(TransitOwner, TransitOs, TransitSettings, TransitDap, TransitLauncher);
    var mock: RadioMockMmio = .{};
    var rt: TransitOs.Os = .{};
    var sapp: TransitSettings.SettingsApp = .{};
    var dapp: TransitDap.DapApp = .{};
    var lapp: TransitLauncher.LauncherApp = .{};
    var owner: TransitOwner = .{
        .mmio = mock.bus(),
        .wifi_sci = board.wifi_c6_driver.Sci0Transport.init(mock.bus()),
        .bt_sci = board.bt_fsc_driver.Sci5Transport.init(mock.bus()),
        .runtime_ptr = &rt,
        .settings_app_ptr = &sapp,
        .dap_app_ptr = &dapp,
        .launcher_app_ptr = &lapp,
    };
    owner.bt_drv.paired_list_synced = true;

    // Power on Wi-Fi and BT rails.
    try std.testing.expect(Hooks.toggleWifi(@ptrCast(&owner), true));
    var bt_pwr = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_pwr_en);
    var bt_sys = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_sys_ctrl);
    var bt_rst = board.bsp_bindings.HardwareGpioPin.init(mock.bus(), board.gpio.audio.bt_reset_n);
    bt_pwr.writeHigh(true);
    bt_sys.writeHigh(true);
    bt_rst.writeHigh(true);

    // First poll at t=1000 ms sees both connected, binds monotonic clock, and saves credentials/peer.
    owner.wifi_drv.telemetry.fw_version_len = 1;
    owner.bt_drv.telemetry.fw_version_len = 1;
    owner.wifi_drv.saveCredentials("MetroWifi", "secret123");
    mock.setSci0Reply("+STAT=CONNECTED,MetroWifi,192.0.2.5,-58,-92,34,6,114\r\nOK\r\n");
    mock.setSci5Reply("+LINKSTAT=CONNECTED,001122334455,Bathys,-60,4,28,90,LDAC,990,80\r\nOK\r\n");
    Hooks.pollRadios(&owner, &rt, 1000, &sapp, &dapp);
    try std.testing.expect(owner.wifi_sci.now_ms_fn != null);
    try std.testing.expect(owner.bt_sci.now_ms_fn != null);
    try std.testing.expect(owner.last_wifi.connected and owner.last_bt.connected);
    try std.testing.expect(dapp.out_ctrl.env.bt_connected);

    // Calls at 16 ms cadence within 2.5 s MUST NOT transmit AT commands (zero 62.5 Hz AT storm).
    const tx0_before = mock.sci0_tx_len;
    const tx5_before = mock.sci5_tx_len;
    Hooks.pollRadios(&owner, &rt, 1016, &sapp, &dapp);
    Hooks.pollRadios(&owner, &rt, 2000, &sapp, &dapp);
    try std.testing.expectEqual(tx0_before, mock.sci0_tx_len);
    try std.testing.expectEqual(tx5_before, mock.sci5_tx_len);

    // At t=3500 ms (+2.5 s), tunnel drop clears Settings CONNECTED, syncs DAP bt_connected=false,
    // auto-pauses BT audio playback, and arms bounded auto-reconnect backoff!
    mock.setSci0Reply("\r\nWIFI DISCONNECT\r\nOK\r\n");
    mock.setSci5Reply("+LINKSTAT=DISCONNECTED\r\nOK\r\n");
    Hooks.pollRadios(&owner, &rt, 3500, &sapp, &dapp);
    try std.testing.expect(!owner.last_wifi.connected);
    try std.testing.expect(!sapp.wifi.connected_ui);
    try std.testing.expectEqual(@as(u32, 1), sapp.wifi.disconnect_calls);
    try std.testing.expect(owner.wifi_drv.reconnect.armed);
    try std.testing.expect(!owner.last_bt.connected);
    try std.testing.expect(!sapp.bt.connected_ui);
    try std.testing.expectEqual(@as(?u32, 7), sapp.bt.disconnected_id);
    try std.testing.expect(!dapp.out_ctrl.env.bt_connected);
    try std.testing.expectEqual(@TypeOf(dapp.playback).paused, dapp.playback);
    try std.testing.expect(owner.bt_drv.reconnect.armed);
}
