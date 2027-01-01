//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Wi-Fi (ESP32-C6 via fw_c6link) and Bluetooth (FSC-BT1058) settings state
//! machines for the System Settings app.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const copyBounded = ui_gfx.copyBounded;

pub const max_wifi_aps: usize = 16;
pub const max_bt_devices: usize = 16;
pub const max_ssid_len: usize = 32;
pub const max_name_len: usize = 40;
pub const max_bt_addr_len: usize = 17;
pub const max_ip_len: usize = 20;

pub const LdacBitrate = enum(u8) {
    abr = 0,
    kbps_330 = 1,
    kbps_660 = 2,
    kbps_990 = 3,

    pub fn label(self: LdacBitrate) []const u8 {
        return switch (self) {
            .abr => "Adaptive",
            .kbps_330 => "330k",
            .kbps_660 => "660k",
            .kbps_990 => "990k",
        };
    }

    pub fn next(self: LdacBitrate) LdacBitrate {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const wifi_country_codes = [_][2]u8{
    .{ 'U', 'S' },
    .{ 'E', 'U' },
    .{ 'J', 'P' },
    .{ 'G', 'B' },
    .{ 'A', 'U' },
};

/// Zero-heap platform hook routing Settings Wi-Fi/BT UI actions to real
/// `SCI0` (ESP32-C6) / `SCI5` (FSC-BT1058) AT commands and power pins.
/// All callbacks are optional; unbound callbacks preserve honest local behavior.
pub const RadioControlHook = struct {
    ctx: ?*anyopaque = null,
    toggleWifi: ?*const fn (ctx: ?*anyopaque, enable: bool) bool = null,
    scanWifi: ?*const fn (ctx: ?*anyopaque) bool = null,
    joinWifi: ?*const fn (ctx: ?*anyopaque, ssid: []const u8, passphrase: []const u8) bool = null,
    leaveWifi: ?*const fn (ctx: ?*anyopaque) bool = null,
    setWifiCountry: ?*const fn (ctx: ?*anyopaque, country: []const u8) bool = null,
    toggleBt: ?*const fn (ctx: ?*anyopaque, enable: bool) bool = null,
    scanBt: ?*const fn (ctx: ?*anyopaque) bool = null,
    connectBt: ?*const fn (ctx: ?*anyopaque, addr_or_name: []const u8) bool = null,
    disconnectBt: ?*const fn (ctx: ?*anyopaque) bool = null,
    unpairBt: ?*const fn (ctx: ?*anyopaque, addr_or_name: []const u8) bool = null,
    selectCodec: ?*const fn (ctx: ?*anyopaque, codec: BtCodec) bool = null,
    setLdacBitrate: ?*const fn (ctx: ?*anyopaque, mode: LdacBitrate) bool = null,
};

pub const WifiSecurity = enum(u8) {
    open,
    wpa2,
    wpa3,

    pub fn label(self: WifiSecurity) []const u8 {
        return switch (self) {
            .open => "Open",
            .wpa2 => "WPA2",
            .wpa3 => "WPA3",
        };
    }
};

pub const WifiState = enum(u8) {
    off,
    disconnected,
    scanning,
    connecting,
    connected,
    auth_failed,
};

pub const WifiRadioTelemetry = struct {
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    link_rate_mbps: ?u16 = null,
};

pub const WifiAp = struct {
    ssid_buf: [max_ssid_len]u8 = @splat(0),
    ssid_len: u8 = 0,
    rssi_dbm: i8 = -70,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: u8 = 1,
    security: WifiSecurity = .wpa2,
    saved: bool = false,

    pub fn ssid(self: *const WifiAp) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn snrDb(self: *const WifiAp) ?u8 {
        if (self.snr_db) |s| return s;
        if (self.noise_floor_dbm) |nf| {
            const diff: i16 = @as(i16, self.rssi_dbm) - @as(i16, nf);
            return @intCast(@max(diff, 0));
        }
        return null;
    }

    pub fn signalBars(self: *const WifiAp) u8 {
        if (self.rssi_dbm >= -55) return 4;
        if (self.rssi_dbm >= -67) return 3;
        if (self.rssi_dbm >= -78) return 2;
        if (self.rssi_dbm >= -88) return 1;
        return 0;
    }

    pub fn signalQualityLabel(self: *const WifiAp) []const u8 {
        return switch (self.signalBars()) {
            4 => "Excellent",
            3 => "Good",
            2 => "Fair",
            else => "Weak",
        };
    }
};

pub const WifiSettings = struct {
    enabled: bool = false,
    radio_attached: bool = false,
    state: WifiState = .off,
    aps: [max_wifi_aps]WifiAp = @splat(.{}),
    ap_count: usize = 0,
    selected_index: usize = 0,
    scroll_offset: usize = 0,
    connected_ssid_buf: [max_ssid_len]u8 = @splat(0),
    connected_ssid_len: u8 = 0,
    ipv4_buf: [max_ip_len]u8 = @splat(0),
    ipv4_len: u8 = 0,
    connected_rssi_dbm: i8 = 0,
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    link_rate_mbps: ?u16 = null,
    country_idx: u8 = 0,

    pub fn countryCode(self: *const WifiSettings) []const u8 {
        return &wifi_country_codes[@min(self.country_idx, wifi_country_codes.len - 1)];
    }

    pub fn cycleCountryCode(self: *WifiSettings) []const u8 {
        self.country_idx = @intCast((self.country_idx + 1) % wifi_country_codes.len);
        return self.countryCode();
    }

    pub fn init() WifiSettings {
        return .{};
    }

    fn clearRadioTelemetry(self: *WifiSettings) void {
        self.connected_rssi_dbm = 0;
        self.rssi_dbm = null;
        self.noise_floor_dbm = null;
        self.snr_db = null;
        self.channel = null;
        self.link_rate_mbps = null;
    }

    pub fn setEnabled(self: *WifiSettings, on: bool) void {
        self.enabled = on;
        if (!on) {
            self.state = .off;
            self.connected_ssid_len = 0;
            self.ipv4_len = 0;
            self.clearRadioTelemetry();
        } else if (self.state == .off) {
            self.state = .disconnected;
        }
    }

    pub fn startScan(self: *WifiSettings) bool {
        if (!self.enabled) return false;
        self.state = .scanning;
        return true;
    }

    pub fn finishScan(self: *WifiSettings) void {
        if (self.state == .scanning) {
            self.state = if (self.connected_ssid_len > 0 and self.ipv4_len > 0) .connected else .disconnected;
        }
    }

    pub fn clearScanResults(self: *WifiSettings) void {
        self.ap_count = 0;
        self.selected_index = 0;
        self.scroll_offset = 0;
    }

    pub fn clampScrollOffset(self: *WifiSettings, visible_rows: usize) void {
        if (visible_rows == 0 or self.ap_count <= visible_rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_off = self.ap_count - visible_rows;
        if (self.scroll_offset > max_off) self.scroll_offset = max_off;
    }

    pub fn pagePrev(self: *WifiSettings, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.scroll_offset == 0) return false;
        self.scroll_offset = self.scroll_offset -| visible_rows;
        return true;
    }

    pub fn pageNext(self: *WifiSettings, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.ap_count <= visible_rows) return false;
        const max_off = self.ap_count - visible_rows;
        if (self.scroll_offset >= max_off) return false;
        self.scroll_offset = @min(self.scroll_offset + visible_rows, max_off);
        return true;
    }

    pub fn addScanResult(
        self: *WifiSettings,
        ssid_str: []const u8,
        rssi_dbm: i8,
        channel: u8,
        security: WifiSecurity,
        saved: bool,
    ) error{ScanListFull}!void {
        return self.addScanResultDetailed(ssid_str, rssi_dbm, null, null, channel, security, saved);
    }

    pub fn addScanResultDetailed(
        self: *WifiSettings,
        ssid_str: []const u8,
        rssi_dbm: i8,
        noise_floor_dbm: ?i8,
        snr_db: ?u8,
        channel: u8,
        security: WifiSecurity,
        saved: bool,
    ) error{ScanListFull}!void {
        if (self.ap_count >= max_wifi_aps) return error.ScanListFull;
        var ap: WifiAp = .{
            .rssi_dbm = rssi_dbm,
            .noise_floor_dbm = noise_floor_dbm,
            .snr_db = snr_db,
            .channel = channel,
            .security = security,
            .saved = saved,
        };
        ap.ssid_len = copyBounded(max_ssid_len, &ap.ssid_buf, ssid_str);
        self.aps[self.ap_count] = ap;
        self.ap_count += 1;
        self.finishScan();
    }

    pub fn selectedAp(self: *const WifiSettings) ?*const WifiAp {
        if (self.ap_count == 0 or self.selected_index >= self.ap_count) return null;
        return &self.aps[self.selected_index];
    }

    pub fn connectSelected(self: *WifiSettings) bool {
        if (!self.enabled or self.ap_count == 0 or self.selected_index >= self.ap_count) return false;
        self.state = .connecting;
        const ap = &self.aps[self.selected_index];
        self.connected_ssid_len = copyBounded(max_ssid_len, &self.connected_ssid_buf, ap.ssid());
        self.connected_rssi_dbm = ap.rssi_dbm;
        self.rssi_dbm = ap.rssi_dbm;
        self.noise_floor_dbm = ap.noise_floor_dbm;
        self.snr_db = ap.snr_db;
        self.channel = ap.channel;
        self.link_rate_mbps = null;
        return true;
    }

    pub fn onConnected(self: *WifiSettings, ip_str: []const u8) void {
        if (!self.enabled or self.state != .connecting) return;
        self.state = .connected;
        self.ipv4_len = copyBounded(max_ip_len, &self.ipv4_buf, ip_str);
        if (self.selected_index < self.ap_count) {
            self.aps[self.selected_index].saved = true;
        }
    }

    pub fn updateRadioTelemetry(self: *WifiSettings, telemetry: WifiRadioTelemetry) void {
        if (!self.enabled) return;
        self.rssi_dbm = telemetry.rssi_dbm;
        self.connected_rssi_dbm = telemetry.rssi_dbm orelse 0;
        self.noise_floor_dbm = telemetry.noise_floor_dbm;
        self.snr_db = telemetry.snr_db;
        self.channel = telemetry.channel;
        self.link_rate_mbps = telemetry.link_rate_mbps;
    }

    pub fn onAuthFailed(self: *WifiSettings) void {
        if (!self.enabled) return;
        self.state = .auth_failed;
        self.connected_ssid_len = 0;
        self.ipv4_len = 0;
        self.clearRadioTelemetry();
    }

    pub fn disconnect(self: *WifiSettings) void {
        if (!self.enabled) return;
        self.state = .disconnected;
        self.connected_ssid_len = 0;
        self.ipv4_len = 0;
        self.clearRadioTelemetry();
    }

    pub fn forgetSelected(self: *WifiSettings) void {
        if (self.selected_index >= self.ap_count) return;
        const target = &self.aps[self.selected_index];
        target.saved = false;
        if (std.mem.eql(u8, target.ssid(), self.connectedSsid())) {
            self.disconnect();
        }
    }

    pub fn connectedSsid(self: *const WifiSettings) []const u8 {
        return self.connected_ssid_buf[0..self.connected_ssid_len];
    }

    pub fn ipv4(self: *const WifiSettings) []const u8 {
        return self.ipv4_buf[0..self.ipv4_len];
    }

    pub fn snrDb(self: *const WifiSettings) ?u8 {
        if (!self.enabled or self.state != .connected) return null;
        if (self.snr_db) |s| return s;
        if (self.rssi_dbm != null and self.noise_floor_dbm != null) {
            const diff: i16 = @as(i16, self.rssi_dbm.?) - @as(i16, self.noise_floor_dbm.?);
            return @intCast(@max(diff, 0));
        }
        return null;
    }

    /// Returns 0..3 signal bars derived strictly from live connected RSSI (`0` when null/disconnected/off).
    pub fn connectedSignalBars(self: *const WifiSettings) u8 {
        if (!self.enabled or self.state != .connected) return 0;
        const rssi = self.rssi_dbm orelse return 0;
        if (rssi >= -55) return 3;
        if (rssi >= -67) return 2;
        if (rssi >= -80) return 1;
        return 0;
    }

    /// Returns human-readable signal quality label for the active Wi-Fi link (`null` when unmeasured/disconnected).
    pub fn connectedSignalQualityLabel(self: *const WifiSettings) ?[]const u8 {
        if (!self.enabled or self.state != .connected) return null;
        const rssi = self.rssi_dbm orelse return null;
        if (rssi >= -55) return "Excellent";
        if (rssi >= -67) return "Good";
        if (rssi >= -78) return "Fair";
        return "Weak";
    }
};

pub const BtCodec = enum(u8) {
    sbc,
    aac,
    aptx,
    aptx_hd,
    aptx_adaptive,
    aptx_lossless,
    ldac,
    unknown,

    pub fn label(self: BtCodec) []const u8 {
        return switch (self) {
            .sbc => "SBC",
            .aac => "AAC",
            .aptx => "aptX",
            .aptx_hd => "aptX HD",
            .aptx_adaptive => "aptX Adaptive",
            .aptx_lossless => "aptX Lossless",
            .ldac => "LDAC",
            .unknown => "--",
        };
    }
};

pub const LdacQualityTier = enum(u8) {
    abr,
    hq_990,
    std_660,
    conn_330,

    pub fn label(self: LdacQualityTier) []const u8 {
        return switch (self) {
            .abr => "ABR",
            .hq_990 => "990k",
            .std_660 => "660k",
            .conn_330 => "330k",
        };
    }

    pub fn next(self: LdacQualityTier) LdacQualityTier {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const BtPairState = enum(u8) {
    discovered,
    pairing,
    paired,
    connected,
};

pub const BtRadioTelemetry = struct {
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,
    battery_pct: ?u8 = null,
};

pub const BtDevice = struct {
    id: u32 = 0,
    addr_buf: [max_bt_addr_len]u8 = @splat(0),
    addr_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    preferred_codec: BtCodec = .ldac,
    state: BtPairState = .discovered,
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,
    battery_pct: ?u8 = null,

    pub fn addr(self: *const BtDevice) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    pub fn name(self: *const BtDevice) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Returns BD_ADDR when known (for `AT+A2DPCONN=<addr>`), else device name.
    pub fn connectTarget(self: *const BtDevice) []const u8 {
        return if (self.addr_len > 0) self.addr() else self.name();
    }

    /// Returns 0..4 BLE/BT signal bars strictly from live RSSI (`0` when unmeasured).
    pub fn signalBars(self: *const BtDevice) u8 {
        const rssi = self.rssi_dbm orelse return 0;
        if (rssi >= -58) return 4;
        if (rssi >= -70) return 3;
        if (rssi >= -82) return 2;
        if (rssi >= -92) return 1;
        return 0;
    }
};

pub const BluetoothSettings = struct {
    enabled: bool = false,
    starting: bool = false,
    radio_attached: bool = false,
    discovering: bool = false,
    ldac_quality: LdacQualityTier = .abr,
    native_sample_rate: bool = true,
    auto_reconnect: bool = true,
    avrcp_abs_volume: bool = true,
    devices: [max_bt_devices]BtDevice = @splat(.{}),
    device_count: usize = 0,
    selected_index: usize = 0,
    scroll_offset: usize = 0,
    active_codec: BtCodec = .ldac,
    ldac_bitrate: LdacBitrate = .abr,
    sink_mode_enabled: bool = false,
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,

    pub fn init() BluetoothSettings {
        return .{};
    }

    fn clearRadioTelemetry(self: *BluetoothSettings) void {
        self.rssi_dbm = null;
        self.tx_power_dbm = null;
        self.snr_db = null;
        self.link_quality_pct = null;
        self.bitrate_kbps = null;
    }

    pub fn setEnabled(self: *BluetoothSettings, on: bool) void {
        self.enabled = on;
        if (!on) {
            self.discovering = false;
            self.clearRadioTelemetry();
            for (self.devices[0..self.device_count]) |*dev| {
                if (dev.state == .connected) {
                    dev.state = .paired;
                } else if (dev.state == .pairing) {
                    dev.state = .discovered;
                }
                dev.rssi_dbm = null;
                dev.tx_power_dbm = null;
                dev.snr_db = null;
                dev.link_quality_pct = null;
                dev.bitrate_kbps = null;
            }
        }
    }

    pub fn updateRadioTelemetry(self: *BluetoothSettings, device_id: ?u32, telemetry: BtRadioTelemetry) void {
        if (!self.enabled) return;
        const clamped_lq: ?u8 = if (telemetry.link_quality_pct) |lq| @min(lq, 100) else null;
        const clamped_bat: ?u8 = if (telemetry.battery_pct) |bp| @min(bp, 100) else null;
        var target: ?*BtDevice = null;
        for (self.devices[0..self.device_count]) |*dev| {
            if (device_id) |id| {
                if (dev.id == id) {
                    target = dev;
                    break;
                }
            } else if (dev.state == .connected) {
                target = dev;
                break;
            }
        }
        if (target) |dev| {
            dev.rssi_dbm = telemetry.rssi_dbm;
            dev.tx_power_dbm = telemetry.tx_power_dbm;
            dev.snr_db = telemetry.snr_db;
            dev.link_quality_pct = clamped_lq;
            dev.bitrate_kbps = telemetry.bitrate_kbps;
            if (clamped_bat != null) dev.battery_pct = clamped_bat;
            if (dev.state == .connected) {
                self.rssi_dbm = telemetry.rssi_dbm;
                self.tx_power_dbm = telemetry.tx_power_dbm;
                self.snr_db = telemetry.snr_db;
                self.link_quality_pct = clamped_lq;
                self.bitrate_kbps = telemetry.bitrate_kbps;
            }
        } else if (device_id == null) {
            self.rssi_dbm = telemetry.rssi_dbm;
            self.tx_power_dbm = telemetry.tx_power_dbm;
            self.snr_db = telemetry.snr_db;
            self.link_quality_pct = clamped_lq;
            self.bitrate_kbps = telemetry.bitrate_kbps;
        }
    }

    pub fn setDiscovering(self: *BluetoothSettings, active: bool) bool {
        if (!self.enabled) return false;
        self.discovering = active;
        return true;
    }

    pub fn clearDevices(self: *BluetoothSettings) void {
        self.device_count = 0;
        self.selected_index = 0;
        self.scroll_offset = 0;
        self.clearRadioTelemetry();
    }

    pub fn clampScrollOffset(self: *BluetoothSettings, visible_rows: usize) void {
        if (visible_rows == 0 or self.device_count <= visible_rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_off = self.device_count - visible_rows;
        if (self.scroll_offset > max_off) self.scroll_offset = max_off;
    }

    pub fn pagePrev(self: *BluetoothSettings, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.scroll_offset == 0) return false;
        self.scroll_offset = self.scroll_offset -| visible_rows;
        return true;
    }

    pub fn pageNext(self: *BluetoothSettings, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.device_count <= visible_rows) return false;
        const max_off = self.device_count - visible_rows;
        if (self.scroll_offset >= max_off) return false;
        self.scroll_offset = @min(self.scroll_offset + visible_rows, max_off);
        return true;
    }

    pub fn addDevice(
        self: *BluetoothSettings,
        id: u32,
        name_str: []const u8,
        codec: BtCodec,
        state: BtPairState,
    ) error{ DeviceListFull, DuplicateId }!void {
        return self.addDeviceWithAddr(id, "", name_str, codec, state, null);
    }

    pub fn addDeviceWithAddr(
        self: *BluetoothSettings,
        id: u32,
        addr_str: []const u8,
        name_str: []const u8,
        codec: BtCodec,
        state: BtPairState,
        rssi_dbm: ?i8,
    ) error{ DeviceListFull, DuplicateId }!void {
        for (self.devices[0..self.device_count]) |*d| {
            if (d.id == id) return error.DuplicateId;
        }
        if (self.device_count >= max_bt_devices) return error.DeviceListFull;
        if (state == .connected) {
            for (self.devices[0..self.device_count]) |*existing| {
                if (existing.state == .connected) existing.state = .paired;
            }
            self.active_codec = codec;
        }
        var dev: BtDevice = .{
            .id = id,
            .preferred_codec = codec,
            .state = state,
            .rssi_dbm = rssi_dbm,
        };
        dev.addr_len = copyBounded(max_bt_addr_len, &dev.addr_buf, addr_str);
        dev.name_len = copyBounded(max_name_len, &dev.name_buf, name_str);
        self.devices[self.device_count] = dev;
        self.device_count += 1;
    }

    pub fn selectCodec(self: *BluetoothSettings, codec: BtCodec) void {
        self.active_codec = codec;
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.state == .connected) {
                dev.preferred_codec = codec;
                break;
            }
        }
    }

    pub fn selectedDevice(self: *const BluetoothSettings) ?*const BtDevice {
        if (self.device_count == 0 or self.selected_index >= self.device_count) return null;
        return &self.devices[self.selected_index];
    }

    pub fn disconnectActive(self: *BluetoothSettings) bool {
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.state == .connected or dev.state == .pairing) {
                return self.onDisconnected(dev.id);
            }
        }
        return false;
    }

    pub fn beginPairSelected(self: *BluetoothSettings) bool {
        if (!self.enabled or self.selected_index >= self.device_count) return false;
        self.devices[self.selected_index].state = .pairing;
        return true;
    }

    pub fn completePairAndConnect(self: *BluetoothSettings, device_id: u32, negotiated_codec: BtCodec, battery_pct: ?u8) bool {
        if (!self.enabled) return false;
        var target_idx: ?usize = null;
        for (self.devices[0..self.device_count], 0..) |*dev, idx| {
            if (dev.id == device_id) {
                target_idx = idx;
                break;
            }
        }
        const idx = target_idx orelse return false;
        for (self.devices[0..self.device_count], 0..) |*dev, i| {
            if (i == idx) {
                dev.state = .connected;
                dev.preferred_codec = negotiated_codec;
                dev.battery_pct = if (battery_pct) |pct| @min(pct, 100) else null;
                self.active_codec = negotiated_codec;
            } else if (dev.state == .connected) {
                dev.state = .paired;
            }
        }
        return true;
    }

    pub fn onDisconnected(self: *BluetoothSettings, device_id: u32) bool {
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.id == device_id) {
                if (dev.state == .connected) {
                    dev.state = .paired;
                    dev.rssi_dbm = null;
                    dev.snr_db = null;
                    dev.link_quality_pct = null;
                    dev.bitrate_kbps = null;
                    self.clearRadioTelemetry();
                    return true;
                }
                if (dev.state == .pairing) {
                    dev.state = .discovered;
                    return true;
                }
                return false;
            }
        }
        return false;
    }

    pub fn unpairSelected(self: *BluetoothSettings) bool {
        if (self.selected_index >= self.device_count) return false;
        var i = self.selected_index;
        while (i + 1 < self.device_count) : (i += 1) {
            self.devices[i] = self.devices[i + 1];
        }
        self.device_count -= 1;
        if (self.device_count == 0) {
            self.selected_index = 0;
        } else if (self.selected_index >= self.device_count) {
            self.selected_index = self.device_count - 1;
        }
        return true;
    }

    pub fn connectedDevice(self: *const BluetoothSettings) ?*const BtDevice {
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.state == .connected) return dev;
        }
        return null;
    }
};

test "wifi esp32-c6 scan, connect, forget, and radio off cleanup" {
    var wifi = WifiSettings.init();
    try std.testing.expect(!wifi.startScan());

    wifi.setEnabled(true);
    try std.testing.expect(wifi.startScan());
    try wifi.addScanResult("LibraryGuest", -52, 6, .wpa3, false);
    try std.testing.expectEqual(@as(u8, 4), wifi.aps[0].signalBars());

    try std.testing.expect(wifi.connectSelected());
    try std.testing.expectEqual(WifiState.connecting, wifi.state);
    wifi.onConnected("192.0.2.44");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
    try std.testing.expectEqualStrings("LibraryGuest", wifi.connectedSsid());
    try std.testing.expectEqualStrings("192.0.2.44", wifi.ipv4());
    try std.testing.expect(wifi.aps[0].saved);

    wifi.forgetSelected();
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);
    try std.testing.expect(!wifi.aps[0].saved);

    wifi.setEnabled(false);
    try std.testing.expectEqual(WifiState.off, wifi.state);
}

test "bluetooth fsc-bt1058 pairing, single active connection, codec tracking, and unpair" {
    var bt = BluetoothSettings.init();
    bt.setEnabled(true);
    try std.testing.expect(bt.setDiscovering(true));
    try bt.addDevice(1, "Focal Bathys", .aptx_hd, .discovered);
    try bt.addDevice(2, "Sony WH-1000XM5", .ldac, .paired);

    try std.testing.expect(bt.beginPairSelected());
    try std.testing.expectEqual(BtPairState.pairing, bt.devices[0].state);
    try std.testing.expect(bt.completePairAndConnect(1, .aptx_hd, 85));
    const connected_focal = bt.connectedDevice() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Focal Bathys", connected_focal.name());

    // Connecting second device demotes first cleanly to .paired.
    try std.testing.expect(bt.completePairAndConnect(2, .ldac, 90));
    try std.testing.expectEqual(BtPairState.paired, bt.devices[0].state);
    try std.testing.expectEqual(BtPairState.connected, bt.devices[1].state);
    try std.testing.expectEqual(BtCodec.ldac, bt.active_codec);

    bt.selected_index = 1;
    try std.testing.expect(bt.unpairSelected());
    try std.testing.expectEqual(@as(usize, 1), bt.device_count);
    try std.testing.expect(bt.connectedDevice() == null);
}

test "connectivity fault injection: scan/device limits, stray wifi callbacks, unknown BT ID, and pairing abort" {
    // Wi-Fi: stray onConnected ignored when not connecting, ScanListFull enforced, oversized SSID truncated.
    var wifi = WifiSettings.init();
    wifi.setEnabled(true);
    const long_ssid: [60]u8 = @splat('S');
    try wifi.addScanResult(&long_ssid, -95, 11, .open, false);
    try std.testing.expectEqual(@as(usize, max_ssid_len), wifi.aps[0].ssid().len);
    try std.testing.expectEqual(@as(u8, 0), wifi.aps[0].signalBars());
    wifi.onConnected("198.51.100.10");
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);
    try std.testing.expect(!wifi.aps[0].saved);
    try std.testing.expect(wifi.connectSelected());
    wifi.onAuthFailed();
    try std.testing.expectEqual(WifiState.auth_failed, wifi.state);
    try std.testing.expectEqual(@as(usize, 0), wifi.connectedSsid().len);
    for (1..max_wifi_aps) |_| {
        try wifi.addScanResult("AP", -60, 1, .wpa2, false);
    }
    try std.testing.expectError(error.ScanListFull, wifi.addScanResult("Over", -60, 1, .wpa2, false));

    // Bluetooth: unknown completePairAndConnect preserves active headset; radio off reverts .pairing -> .discovered.
    var bt = BluetoothSettings.init();
    try std.testing.expect(!bt.setDiscovering(true));
    bt.setEnabled(true);
    try bt.addDevice(10, "Primary", .ldac, .paired);
    try bt.addDevice(20, "Candidate", .aac, .discovered);
    try std.testing.expectError(error.DuplicateId, bt.addDevice(10, "Dup", .sbc, .discovered));
    try std.testing.expect(bt.completePairAndConnect(10, .ldac, 80));
    try std.testing.expect(!bt.completePairAndConnect(999, .sbc, null));
    try std.testing.expectEqual(BtPairState.connected, bt.devices[0].state);

    bt.selected_index = 1;
    try std.testing.expect(bt.beginPairSelected());
    try std.testing.expectEqual(BtPairState.pairing, bt.devices[1].state);
    bt.setEnabled(false);
    try std.testing.expectEqual(BtPairState.paired, bt.devices[0].state);
    try std.testing.expectEqual(BtPairState.discovered, bt.devices[1].state);

    bt.setEnabled(true);
    for (2..max_bt_devices) |i| {
        try bt.addDevice(@intCast(100 + i), "Dev", .sbc, .discovered);
    }
    try std.testing.expectError(error.DeviceListFull, bt.addDevice(9999, "Over", .sbc, .discovered));
}

test "connectivity disconnect storms preserve wifi ipv4/rssi and single-connected BT invariants" {
    var wifi = WifiSettings.init();
    wifi.setEnabled(true);
    try wifi.addScanResult("CafeNet", -58, 6, .wpa2, false);

    // Scan initiated mid-connecting (no IPv4 yet) must NOT falsely report .connected.
    try std.testing.expect(wifi.connectSelected());
    try std.testing.expectEqual(WifiState.connecting, wifi.state);
    try std.testing.expect(wifi.startScan());
    try wifi.addScanResult("CafeNet", -57, 6, .wpa2, false);
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);

    // 30-cycle Wi-Fi auth-fail / connect / disconnect storm never leaks stale RSSI or IP.
    for (0..30) |cycle| {
        try std.testing.expect(wifi.connectSelected());
        if ((cycle % 3) == 0) {
            wifi.onAuthFailed();
            try std.testing.expectEqual(WifiState.auth_failed, wifi.state);
            try std.testing.expectEqual(@as(i8, 0), wifi.connected_rssi_dbm);
            try std.testing.expectEqualStrings("", wifi.connectedSsid());
            try std.testing.expectEqualStrings("", wifi.ipv4());
        } else {
            wifi.onConnected("192.0.2.77");
            try std.testing.expectEqual(WifiState.connected, wifi.state);
            wifi.disconnect();
            try std.testing.expectEqual(WifiState.disconnected, wifi.state);
            try std.testing.expectEqual(@as(i8, 0), wifi.connected_rssi_dbm);
        }
    }

    // BT single-connected invariant across addDevice, connect, battery clamp, and disconnect storm.
    var bt = BluetoothSettings.init();
    bt.setEnabled(true);
    try bt.addDevice(1, "Headphones-A", .ldac, .connected);
    try bt.addDevice(2, "IEM-B", .aptx_hd, .connected);
    var connected_count: usize = 0;
    for (bt.devices[0..bt.device_count]) |d| {
        if (d.state == .connected) connected_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), connected_count);
    const connected_iem = bt.connectedDevice() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), connected_iem.id);
    try std.testing.expectEqual(BtCodec.aptx_hd, bt.active_codec);

    for (0..25) |i| {
        const target: u32 = if ((i % 2) == 0) 1 else 2;
        try std.testing.expect(bt.completePairAndConnect(target, .ldac, 250));
        const connected_dev = bt.connectedDevice() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u8, 100), connected_dev.battery_pct);
        try std.testing.expect(bt.onDisconnected(target));
        try std.testing.expect(bt.connectedDevice() == null);
        try std.testing.expect(!bt.onDisconnected(target));
    }
}

test "honest wifi SNR and BLE signal telemetry defaults null and computes live SNR/bars" {
    var wifi = WifiSettings.init();
    try std.testing.expectEqual(@as(?i8, null), wifi.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, null), wifi.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, null), wifi.snrDb());
    try std.testing.expectEqual(@as(?u8, null), wifi.channel);
    try std.testing.expectEqual(@as(?u16, null), wifi.link_rate_mbps);
    try std.testing.expectEqual(@as(u8, 0), wifi.connectedSignalBars());

    wifi.setEnabled(true);
    try std.testing.expectEqual(@as(u8, 0), wifi.connectedSignalBars());
    try wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);
    try std.testing.expect(wifi.connectSelected());
    wifi.onConnected("192.0.2.50");
    wifi.updateRadioTelemetry(.{
        .rssi_dbm = -54,
        .noise_floor_dbm = -92,
        .channel = 6,
        .link_rate_mbps = 72,
    });
    try std.testing.expectEqual(@as(?u8, 38), wifi.snrDb());
    try std.testing.expectEqual(@as(u8, 3), wifi.connectedSignalBars());
    try std.testing.expectEqual(@as(?u16, 72), wifi.link_rate_mbps);

    wifi.disconnect();
    try std.testing.expectEqual(@as(?u8, null), wifi.snrDb());
    try std.testing.expectEqual(@as(u8, 0), wifi.connectedSignalBars());

    var bt = BluetoothSettings.init();
    try std.testing.expectEqual(@as(?i8, null), bt.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), bt.snr_db);
    try std.testing.expectEqual(@as(?u8, null), bt.link_quality_pct);
    bt.setEnabled(true);
    try bt.addDevice(42, "Focal Bathys", .ldac, .connected);
    try std.testing.expectEqual(@as(u8, 0), bt.devices[0].signalBars());

    bt.updateRadioTelemetry(42, .{
        .rssi_dbm = -62,
        .tx_power_dbm = 4,
        .snr_db = 28,
        .link_quality_pct = 94,
        .bitrate_kbps = 990,
        .battery_pct = 85,
    });
    try std.testing.expectEqual(@as(u8, 3), bt.devices[0].signalBars());
    try std.testing.expectEqual(@as(?i8, -62), bt.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, 28), bt.snr_db);
    try std.testing.expectEqual(@as(?u8, 94), bt.link_quality_pct);
    try std.testing.expectEqual(@as(?u16, 990), bt.bitrate_kbps);
    try std.testing.expectEqual(@as(?u8, 85), bt.devices[0].battery_pct);

    try std.testing.expect(bt.onDisconnected(42));
    try std.testing.expectEqual(@as(?i8, null), bt.rssi_dbm);
    try std.testing.expectEqual(@as(u8, 0), bt.devices[0].signalBars());
}

test "wifi signal quality labels and pagination scroll clamping" {
    var wifi = WifiSettings.init();
    wifi.setEnabled(true);
    try wifi.addScanResult("StrongAP", -48, 6, .wpa3, true);
    try wifi.addScanResult("GoodAP", -62, 1, .wpa2, false);
    try wifi.addScanResult("FairAP", -74, 11, .wpa2, false);
    try wifi.addScanResult("WeakAP", -85, 6, .open, false);

    try std.testing.expectEqualStrings("Excellent", wifi.aps[0].signalQualityLabel());
    try std.testing.expectEqualStrings("Good", wifi.aps[1].signalQualityLabel());
    try std.testing.expectEqualStrings("Fair", wifi.aps[2].signalQualityLabel());
    try std.testing.expectEqualStrings("Weak", wifi.aps[3].signalQualityLabel());

    for (4..12) |_| {
        try wifi.addScanResult("ExtraAP", -70, 6, .wpa2, false);
    }
    try std.testing.expect(!wifi.pagePrev(5));
    try std.testing.expect(wifi.pageNext(5));
    try std.testing.expectEqual(@as(usize, 5), wifi.scroll_offset);
    try std.testing.expect(wifi.pageNext(5));
    try std.testing.expectEqual(@as(usize, 7), wifi.scroll_offset);
    try std.testing.expect(!wifi.pageNext(5));
    try std.testing.expect(wifi.pagePrev(5));
    try std.testing.expectEqual(@as(usize, 2), wifi.scroll_offset);
    try std.testing.expect(wifi.pagePrev(5));
    try std.testing.expectEqual(@as(usize, 0), wifi.scroll_offset);

    wifi.clearScanResults();
    try std.testing.expectEqual(@as(usize, 0), wifi.scroll_offset);
}
