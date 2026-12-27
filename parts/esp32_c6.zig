//! Virtual ESP32-C6-WROOM-1-N8 2.4 GHz-only Wi-Fi 6 (802.11ax, 20 MHz,
//! ch 1..14, <= 143 Mbps) / BLE co-processor on RA8P1 `SCI0` (`TXD0_B` P603,
//! `RXD0_B` P602) with control GPIOs `WIFI_PWR_EN` (P707),
//! `RADIO_RESET_REQ_N` (P706), `RADIO_BOOT` (P601), `RADIO_DATA_READY` (P704),
//! and `RADIO_HANDSHAKE` (P705).
//!
//! Zero external dependencies so this module compiles both standalone
//! (`zig test parts/esp32_c6.zig`) and mounted into `ra8-emulator` via
//! `sciFeedThunk` (`ra8.chip.periph.sci.device.Device.feedFn`).
//!
//! AT command wire contract (`\r` or `\n` terminated, replies end with `OK` or `ERROR`):
//! - `AT` -> `OK`
//! - `AT+VER` -> `+VER=<fw_version>` + `OK`
//! - `AT+SCAN` -> `+SCAN=<ssid>,<rssi_dbm>,<noise_floor_dbm>,<snr_db>,<channel>,<auth>` per AP + `OK`
//! - `AT+JOIN=<ssid>,<pass>` (or `AT+JOIN=<ssid>` for OPEN) -> `+JOIN=OK,<ssid>,<ipv4>` + `OK`
//! - `AT+LEAVE` -> `+LEAVE=OK` + `OK`
//! - `AT+STAT` -> `+STAT=CONNECTED,<ssid>,<ipv4>,<rssi_dbm>,<noise_floor_dbm>,<snr_db>,<channel>,<link_rate_mbps>`
//!   (or `+STAT=DISCONNECTED` when not connected) + `OK`
//! - `AT+RSSI` -> `+RSSI=<rssi_dbm>,<noise_floor_dbm>,<snr_db>,<channel>,<link_rate_mbps>`
//!   (or `+RSSI=NONE` when not connected) + `OK`
const std = @import("std");

pub const sci_channel: usize = 0;
pub const max_scan_entries: usize = 8;
pub const max_at_line_len: usize = 128;
pub const max_channel_24ghz: u8 = 14;
pub const max_link_rate_mbps: u16 = 143;
pub const default_mpn: []const u8 = "ESP32-C6-WROOM-1-N8";
pub const default_fw_version: []const u8 = "ESP32-C6-WROOM-1-N8,V1.2.0";

pub const WifiState = enum(u8) {
    off = 0,
    idle = 1,
    scanning = 2,
    connecting = 3,
    connected = 4,
    faulted = 5,
    bootloader = 6,

    pub fn label(self: WifiState) []const u8 {
        return switch (self) {
            .off => "off",
            .idle => "idle",
            .scanning => "scanning",
            .connecting => "connecting",
            .connected => "connected",
            .faulted => "faulted",
            .bootloader => "bootloader",
        };
    }
};

pub const WifiAuth = enum(u8) {
    open = 0,
    wpa2 = 1,
    wpa3 = 2,

    pub fn label(self: WifiAuth) []const u8 {
        return switch (self) {
            .open => "OPEN",
            .wpa2 => "WPA2",
            .wpa3 => "WPA3",
        };
    }
};

pub const FaultKind = enum(u8) {
    none = 0,
    scan_timeout = 1,
    connect_timeout = 2,
    unexpected_disconnect = 3,
    tls_handshake_failed = 4,

    pub fn code(self: FaultKind) []const u8 {
        return switch (self) {
            .none => "NONE",
            .scan_timeout => "WIFI_SCAN_TIMEOUT",
            .connect_timeout => "WIFI_CONNECT_TIMEOUT",
            .unexpected_disconnect => "WIFI_UNEXPECTED_DISCONNECT",
            .tls_handshake_failed => "WIFI_TLS_HANDSHAKE_FAILED",
        };
    }
};

/// Honest optional radio telemetry contract matching Settings `WifiRadioTelemetry`.
/// Every field is `null` whenever the radio is powered off or not connected.
pub const WifiRadioTelemetry = struct {
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    link_rate_mbps: ?u16 = null,
};

pub const ScanResult = struct {
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: usize = 0,
    rssi_dbm: i8 = -60,
    noise_floor_dbm: i8 = -94,
    channel: u8 = 6,
    auth: WifiAuth = .wpa3,
    wpa3: bool = true,
    link_rate_mbps: u16 = max_link_rate_mbps,

    pub fn init(name: []const u8, rssi_dbm: i8, channel: u8, wpa3: bool) ScanResult {
        return initDetailed(
            name,
            rssi_dbm,
            -94,
            channel,
            if (wpa3) .wpa3 else .wpa2,
            max_link_rate_mbps,
        );
    }

    pub fn initDetailed(
        name: []const u8,
        rssi_dbm: i8,
        noise_floor_dbm: i8,
        channel: u8,
        auth: WifiAuth,
        link_rate_mbps: u16,
    ) ScanResult {
        var r = ScanResult{
            .rssi_dbm = rssi_dbm,
            .noise_floor_dbm = noise_floor_dbm,
            .channel = std.math.clamp(channel, 1, max_channel_24ghz),
            .auth = auth,
            .wpa3 = auth == .wpa3,
            .link_rate_mbps = @min(link_rate_mbps, max_link_rate_mbps),
        };
        const n = @min(name.len, r.ssid_buf.len);
        @memcpy(r.ssid_buf[0..n], name[0..n]);
        r.ssid_len = n;
        return r;
    }

    pub fn ssid(self: *const ScanResult) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn snrDb(self: *const ScanResult) u8 {
        return computeSnrDb(self.rssi_dbm, self.noise_floor_dbm);
    }
};

pub const Error = error{
    PoweredOff,
    BootloaderMode,
    ScanTimeout,
    ConnectTimeout,
    AuthFailed,
    NotConnected,
    TlsHandshakeFailed,
    ScanTableFull,
    InvalidSsid,
};

pub const Telemetry = struct {
    powered: bool,
    bootloader_mode: bool,
    data_ready: bool,
    handshake: bool,
    state: WifiState,
    rssi_dbm: i8,
    noise_floor_dbm: i8,
    snr_db: u8,
    channel: u8,
    link_rate_mbps: u16,
    radio: WifiRadioTelemetry,
    ipv4: [4]u8,
    tls_active: bool,
    scan_count: u32,
    command_count: u32,
    fault_kind: FaultKind,
    fault_count: u32,
    fw_version: []const u8,
};

/// Zero-dependency CR/LF UART line framer for `ra8.chip.periph.sci.device.Device`.
pub const UartLineBridge = struct {
    buf: [max_at_line_len]u8 = @splat(0),
    len: usize = 0,
    overflow: bool = false,

    pub const Step = union(enum) {
        none,
        line: []const u8,
        overflow,
    };

    pub fn reset(self: *UartLineBridge) void {
        self.len = 0;
        self.overflow = false;
    }

    pub fn pushByte(self: *UartLineBridge, byte: u8) Step {
        if (byte == '\r' or byte == '\n') {
            if (self.overflow) {
                self.len = 0;
                self.overflow = false;
                return .overflow;
            }
            if (self.len == 0) return .none;
            const out = self.buf[0..self.len];
            self.len = 0;
            return .{ .line = out };
        }
        if (self.len < self.buf.len) {
            self.buf[self.len] = byte;
            self.len += 1;
        } else {
            self.overflow = true;
        }
        return .none;
    }
};

pub fn computeSnrDb(rssi_dbm: i8, noise_floor_dbm: i8) u8 {
    const diff: i16 = @as(i16, rssi_dbm) - @as(i16, noise_floor_dbm);
    return @intCast(@max(diff, 0));
}

pub const Esp32C6 = struct {
    /// Control pins: P707 (`WIFI_PWR_EN`), P706 (`RADIO_RESET_REQ_N`),
    /// P601 (`RADIO_BOOT`, active-low strap), P704 (`RADIO_DATA_READY` IRQ26),
    /// P705 (`RADIO_HANDSHAKE`).
    pwr_en: bool = true,
    reset_n: bool = true,
    boot_n: bool = true,
    data_ready_pin: bool = false,
    handshake_pin: bool = false,

    state: WifiState = .idle,
    rssi_dbm: i8 = -52,
    noise_floor_dbm: i8 = -94,
    /// 2.4 GHz-only channel (1..14) and 802.11ax 20 MHz rate (<= 143 Mbps).
    channel: u8 = 1,
    link_rate_mbps: u16 = max_link_rate_mbps,

    /// RFC 5737 TEST-NET-1 documentation address (never RFC 1918).
    ipv4: [4]u8 = .{ 0, 0, 0, 0 },
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: usize = 0,
    tls_active: bool = false,
    tls_host_buf: [64]u8 = @splat(0),
    tls_host_len: usize = 0,
    fw_ver_buf: [48]u8 = initFwVer(default_fw_version),
    fw_ver_len: usize = default_fw_version.len,

    scan_table: [max_scan_entries]ScanResult = defaultScanTable(),
    scan_len: usize = 3,
    scan_count: u32 = 0,
    command_count: u32 = 0,

    /// Fault injection knobs for deterministic emulator scenarios.
    inject_timeout: bool = false,
    inject_scan_timeout: bool = false,
    inject_connect_timeout: bool = false,
    inject_tls_fail: bool = false,
    last_fault: FaultKind = .none,
    fault_count: u32 = 0,

    uart_line: UartLineBridge = .{},
    tx_buf: [768]u8 = @splat(0),
    tx_len: usize = 0,

    fn initFwVer(comptime s: []const u8) [48]u8 {
        var out: [48]u8 = @splat(0);
        @memcpy(out[0..s.len], s);
        return out;
    }

    fn defaultScanTable() [max_scan_entries]ScanResult {
        var tbl: [max_scan_entries]ScanResult = @splat(.{});
        tbl[0] = ScanResult.initDetailed("RA8-Lab-2G", -48, -94, 1, .wpa3, 143);
        tbl[1] = ScanResult.initDetailed("Library-WiFi", -63, -92, 6, .wpa2, 114);
        tbl[2] = ScanResult.initDetailed("Offline-AP", -78, -95, 11, .wpa2, 72);
        return tbl;
    }

    pub fn setPowerPins(self: *Esp32C6, pwr_en: bool, reset_n: bool) void {
        self.setControlPins(pwr_en, reset_n, self.boot_n, self.handshake_pin);
    }

    pub fn setControlPins(
        self: *Esp32C6,
        pwr_en: bool,
        reset_n: bool,
        boot_n: bool,
        handshake: bool,
    ) void {
        const was_powered = self.isPowered();
        const prev_handshake = self.handshake_pin;
        self.pwr_en = pwr_en;
        self.reset_n = reset_n;
        self.boot_n = boot_n;
        self.handshake_pin = handshake;

        if (!pwr_en or !reset_n) {
            self.state = .off;
            self.tls_active = false;
            self.tls_host_len = 0;
            self.ipv4 = .{ 0, 0, 0, 0 };
            self.ssid_len = 0;
            self.data_ready_pin = false;
            self.uart_line.reset();
            self.tx_len = 0;
            return;
        }

        if (!was_powered) {
            self.uart_line.reset();
            self.tx_len = 0;
            self.state = if (boot_n) .idle else .bootloader;
            self.data_ready_pin = boot_n;
        } else if (handshake and !prev_handshake) {
            // Host acknowledged RADIO_DATA_READY via RADIO_HANDSHAKE rising edge.
            self.data_ready_pin = false;
        }
    }

    pub fn isPowered(self: *const Esp32C6) bool {
        return self.pwr_en and self.reset_n;
    }

    pub fn isBootloaderMode(self: *const Esp32C6) bool {
        return self.isPowered() and self.state == .bootloader;
    }

    pub fn isAtReady(self: *const Esp32C6) bool {
        return self.isPowered() and self.state != .bootloader;
    }

    pub fn dataReadyPin(self: *const Esp32C6) bool {
        return self.isPowered() and self.data_ready_pin;
    }

    pub fn handshakePin(self: *const Esp32C6) bool {
        return self.isPowered() and self.handshake_pin;
    }

    pub fn ackDataReady(self: *Esp32C6) void {
        self.data_ready_pin = false;
    }

    pub fn setFwVersion(self: *Esp32C6, ver: []const u8) void {
        const n = @min(ver.len, self.fw_ver_buf.len);
        @memcpy(self.fw_ver_buf[0..n], ver[0..n]);
        self.fw_ver_len = n;
    }

    pub fn fwVersion(self: *const Esp32C6) []const u8 {
        return self.fw_ver_buf[0..self.fw_ver_len];
    }

    /// Host setter for live 2.4 GHz Wi-Fi link RF telemetry (`#2497` `WifiRadioTelemetry`).
    pub fn setLinkTelemetry(
        self: *Esp32C6,
        rssi_dbm: i8,
        noise_floor_dbm: i8,
        channel: u8,
        link_rate_mbps: u16,
    ) void {
        self.rssi_dbm = rssi_dbm;
        self.noise_floor_dbm = noise_floor_dbm;
        self.channel = std.math.clamp(channel, 1, max_channel_24ghz);
        self.link_rate_mbps = @min(link_rate_mbps, max_link_rate_mbps);
    }

    pub fn clearScanTable(self: *Esp32C6) void {
        self.scan_len = 0;
    }

    pub fn addScanAp(
        self: *Esp32C6,
        ssid_name: []const u8,
        rssi_dbm: i8,
        noise_floor_dbm: i8,
        channel: u8,
        auth: WifiAuth,
        link_rate_mbps: u16,
    ) Error!void {
        if (ssid_name.len == 0) return Error.InvalidSsid;
        const entry = ScanResult.initDetailed(
            ssid_name,
            rssi_dbm,
            noise_floor_dbm,
            channel,
            auth,
            link_rate_mbps,
        );
        for (self.scan_table[0..self.scan_len]) |*existing| {
            if (std.mem.eql(u8, existing.ssid(), entry.ssid())) {
                existing.* = entry;
                return;
            }
        }
        if (self.scan_len >= max_scan_entries) return Error.ScanTableFull;
        self.scan_table[self.scan_len] = entry;
        self.scan_len += 1;
    }

    pub fn setFaultKnobs(self: *Esp32C6, timeout: bool, tls_fail: bool) void {
        self.inject_timeout = timeout;
        self.inject_scan_timeout = timeout;
        self.inject_connect_timeout = timeout;
        self.inject_tls_fail = tls_fail;
    }

    pub fn injectFault(self: *Esp32C6, fault: FaultKind) void {
        switch (fault) {
            .none => self.clearFault(),
            .scan_timeout => self.inject_scan_timeout = true,
            .connect_timeout => self.inject_connect_timeout = true,
            .tls_handshake_failed => self.inject_tls_fail = true,
            .unexpected_disconnect => self.triggerUnexpectedDisconnect(),
        }
    }

    pub fn triggerUnexpectedDisconnect(self: *Esp32C6) void {
        if (self.state == .connected) {
            self.state = .faulted;
            self.tls_active = false;
            self.tls_host_len = 0;
            self.ipv4 = .{ 0, 0, 0, 0 };
            self.ssid_len = 0;
            self.last_fault = .unexpected_disconnect;
            self.fault_count += 1;
            self.data_ready_pin = true;
        }
    }

    pub fn clearFault(self: *Esp32C6) void {
        self.inject_timeout = false;
        self.inject_scan_timeout = false;
        self.inject_connect_timeout = false;
        self.inject_tls_fail = false;
        self.last_fault = .none;
        if (self.isAtReady() and self.state == .faulted) {
            self.state = .idle;
        }
    }

    pub fn scan(self: *Esp32C6) Error![]const ScanResult {
        if (!self.isPowered()) return Error.PoweredOff;
        if (self.state == .bootloader) return Error.BootloaderMode;
        self.scan_count += 1;
        if (self.inject_timeout or self.inject_scan_timeout) {
            self.state = .faulted;
            self.last_fault = .scan_timeout;
            self.fault_count += 1;
            self.data_ready_pin = true;
            return Error.ScanTimeout;
        }
        self.state = if (self.ssid_len > 0) .connected else .idle;
        self.data_ready_pin = true;
        return self.scan_table[0..self.scan_len];
    }

    pub fn connect(self: *Esp32C6, target_ssid: []const u8, passphrase: []const u8) Error!void {
        if (!self.isPowered()) return Error.PoweredOff;
        if (self.state == .bootloader) return Error.BootloaderMode;
        if (self.inject_timeout or self.inject_connect_timeout) {
            self.state = .faulted;
            self.last_fault = .connect_timeout;
            self.fault_count += 1;
            self.data_ready_pin = true;
            return Error.ConnectTimeout;
        }
        if (target_ssid.len == 0) return Error.AuthFailed;

        var matched: ?ScanResult = null;
        for (self.scan_table[0..self.scan_len]) |entry| {
            if (std.mem.eql(u8, entry.ssid(), target_ssid)) {
                matched = entry;
                break;
            }
        }
        const is_open = if (matched) |m| m.auth == .open else false;
        if (!is_open and passphrase.len < 8) return Error.AuthFailed;

        const n = @min(target_ssid.len, self.ssid_buf.len);
        @memcpy(self.ssid_buf[0..n], target_ssid[0..n]);
        self.ssid_len = n;
        if (matched) |m| {
            self.rssi_dbm = m.rssi_dbm;
            self.noise_floor_dbm = m.noise_floor_dbm;
            self.channel = m.channel;
            self.link_rate_mbps = m.link_rate_mbps;
        } else {
            self.rssi_dbm = -55;
            self.noise_floor_dbm = -94;
            self.channel = 6;
            self.link_rate_mbps = 114;
        }
        self.ipv4 = .{ 192, 0, 2, 42 };
        self.last_fault = .none;
        self.state = .connected;
        self.data_ready_pin = true;
    }

    pub fn disconnect(self: *Esp32C6) void {
        self.tls_active = false;
        self.tls_host_len = 0;
        self.ipv4 = .{ 0, 0, 0, 0 };
        self.ssid_len = 0;
        if (self.isAtReady()) self.state = .idle;
    }

    pub fn openTlsSession(self: *Esp32C6, host: []const u8) Error!void {
        if (!self.isPowered()) return Error.PoweredOff;
        if (self.state == .bootloader) return Error.BootloaderMode;
        if (self.state != .connected) return Error.NotConnected;
        if (self.inject_tls_fail or host.len == 0) {
            self.last_fault = .tls_handshake_failed;
            self.fault_count += 1;
            return Error.TlsHandshakeFailed;
        }
        const n = @min(host.len, self.tls_host_buf.len);
        @memcpy(self.tls_host_buf[0..n], host[0..n]);
        self.tls_host_len = n;
        self.tls_active = true;
    }

    pub fn closeTlsSession(self: *Esp32C6) void {
        self.tls_active = false;
        self.tls_host_len = 0;
    }

    pub fn connectedSsid(self: *const Esp32C6) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn computedSnrDb(self: *const Esp32C6) u8 {
        return computeSnrDb(self.rssi_dbm, self.noise_floor_dbm);
    }

    /// Honest optional radio telemetry (`null` fields whenever disconnected or off).
    pub fn radioTelemetry(self: *const Esp32C6) WifiRadioTelemetry {
        if (!self.isAtReady() or self.state != .connected) return .{};
        return .{
            .rssi_dbm = self.rssi_dbm,
            .noise_floor_dbm = self.noise_floor_dbm,
            .snr_db = self.computedSnrDb(),
            .channel = self.channel,
            .link_rate_mbps = self.link_rate_mbps,
        };
    }

    pub fn telemetry(self: *const Esp32C6) Telemetry {
        return .{
            .powered = self.isPowered(),
            .bootloader_mode = self.isBootloaderMode(),
            .data_ready = self.dataReadyPin(),
            .handshake = self.handshakePin(),
            .state = self.state,
            .rssi_dbm = self.rssi_dbm,
            .noise_floor_dbm = self.noise_floor_dbm,
            .snr_db = self.computedSnrDb(),
            .channel = self.channel,
            .link_rate_mbps = self.link_rate_mbps,
            .radio = self.radioTelemetry(),
            .ipv4 = self.ipv4,
            .tls_active = self.tls_active,
            .scan_count = self.scan_count,
            .command_count = self.command_count,
            .fault_kind = self.last_fault,
            .fault_count = self.fault_count,
            .fw_version = self.fwVersion(),
        };
    }

    /// Feed a single UART TX byte from RA8P1 `SCI0` and return any immediate reply slice.
    pub fn feedByte(self: *Esp32C6, byte: u8) []const u8 {
        if (!self.isAtReady()) return &.{};
        switch (self.uart_line.pushByte(byte)) {
            .none => return &.{},
            .overflow => return self.replyFmt("\r\nERROR\r\n", .{}),
            .line => |raw| return self.handleCommand(raw),
        }
    }

    pub fn feedSlice(self: *Esp32C6, bytes: []const u8, out: []u8) usize {
        var written: usize = 0;
        for (bytes) |b| {
            const reply = self.feedByte(b);
            if (reply.len > 0 and written + reply.len <= out.len) {
                @memcpy(out[written .. written + reply.len], reply);
                written += reply.len;
            }
        }
        return written;
    }

    /// Compatible with `ra8.chip.periph.sci.device.Device.feedFn`.
    pub fn sciFeedThunk(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        return self.feedByte(byte);
    }

    fn replyFmt(self: *Esp32C6, comptime fmt: []const u8, args: anytype) []const u8 {
        const slice = std.fmt.bufPrint(&self.tx_buf, fmt, args) catch return "\r\nERROR\r\n";
        self.tx_len = slice.len;
        self.data_ready_pin = true;
        return slice;
    }

    fn handleCommand(self: *Esp32C6, raw: []const u8) []const u8 {
        const cmd = std.mem.trim(u8, raw, " \t\r\n");
        self.command_count += 1;

        if (std.mem.eql(u8, cmd, "AT")) {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+VER")) {
            return self.replyFmt("\r\n+VER={s}\r\nOK\r\n", .{self.fwVersion()});
        }
        if (std.mem.eql(u8, cmd, "AT+SCAN")) {
            const aps = self.scan() catch |err| {
                return self.replyFmt("\r\n+ERR={s}\r\nERROR\r\n", .{@errorName(err)});
            };
            return self.formatScanReply(aps);
        }
        if (std.mem.startsWith(u8, cmd, "AT+JOIN=")) {
            const arg = cmd["AT+JOIN=".len..];
            const comma = std.mem.indexOfScalar(u8, arg, ',');
            const target_ssid = if (comma) |idx| arg[0..idx] else arg;
            const pass = if (comma) |idx| arg[idx + 1 ..] else "";
            self.connect(target_ssid, pass) catch |err| {
                return self.replyFmt("\r\n+ERR={s}\r\nERROR\r\n", .{@errorName(err)});
            };
            return self.replyFmt(
                "\r\n+JOIN=OK,{s},{d}.{d}.{d}.{d}\r\nOK\r\n",
                .{ self.connectedSsid(), self.ipv4[0], self.ipv4[1], self.ipv4[2], self.ipv4[3] },
            );
        }
        if (std.mem.eql(u8, cmd, "AT+LEAVE")) {
            self.disconnect();
            return self.replyFmt("\r\n+LEAVE=OK\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+STAT")) {
            if (self.state != .connected) {
                return self.replyFmt("\r\n+STAT=DISCONNECTED\r\nOK\r\n", .{});
            }
            return self.replyFmt(
                "\r\n+STAT=CONNECTED,{s},{d}.{d}.{d}.{d},{d},{d},{d},{d},{d}\r\nOK\r\n",
                .{
                    self.connectedSsid(),
                    self.ipv4[0],
                    self.ipv4[1],
                    self.ipv4[2],
                    self.ipv4[3],
                    self.rssi_dbm,
                    self.noise_floor_dbm,
                    self.computedSnrDb(),
                    self.channel,
                    self.link_rate_mbps,
                },
            );
        }
        if (std.mem.eql(u8, cmd, "AT+RSSI")) {
            if (self.state != .connected) {
                return self.replyFmt("\r\n+RSSI=NONE\r\nOK\r\n", .{});
            }
            return self.replyFmt(
                "\r\n+RSSI={d},{d},{d},{d},{d}\r\nOK\r\n",
                .{
                    self.rssi_dbm,
                    self.noise_floor_dbm,
                    self.computedSnrDb(),
                    self.channel,
                    self.link_rate_mbps,
                },
            );
        }
        return self.replyFmt("\r\nERROR\r\n", .{});
    }

    fn formatScanReply(self: *Esp32C6, aps: []const ScanResult) []const u8 {
        var pos: usize = 0;
        const head = std.fmt.bufPrint(self.tx_buf[pos..], "\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += head.len;
        for (aps) |ap| {
            const line = std.fmt.bufPrint(
                self.tx_buf[pos..],
                "+SCAN={s},{d},{d},{d},{d},{s}\r\n",
                .{
                    ap.ssid(),
                    ap.rssi_dbm,
                    ap.noise_floor_dbm,
                    ap.snrDb(),
                    ap.channel,
                    ap.auth.label(),
                },
            ) catch return "\r\nERROR\r\n";
            pos += line.len;
        }
        const tail = std.fmt.bufPrint(self.tx_buf[pos..], "OK\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += tail.len;
        self.tx_len = pos;
        self.data_ready_pin = true;
        return self.tx_buf[0..pos];
    }
};

test "ESP32-C6 scans, connects with RFC 5737 IP, opens TLS, and handles timeout/disconnect faults" {
    var wifi = Esp32C6{};
    const aps = try wifi.scan();
    try std.testing.expectEqual(@as(usize, 3), aps.len);
    try std.testing.expectEqualStrings("RA8-Lab-2G", aps[0].ssid());
    try std.testing.expectEqual(@as(u8, 1), aps[0].channel);
    try std.testing.expectEqual(@as(u16, 143), aps[0].link_rate_mbps);
    try std.testing.expectEqual(@as(u8, 46), aps[0].snrDb());

    // Disconnected radio telemetry is strictly null.
    const disconn_radio = wifi.radioTelemetry();
    try std.testing.expectEqual(@as(?i8, null), disconn_radio.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), disconn_radio.snr_db);

    try wifi.connect("RA8-Lab-2G", "securepass123");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
    try std.testing.expectEqual(@as(i8, -48), wifi.rssi_dbm);
    try std.testing.expectEqual([4]u8{ 192, 0, 2, 42 }, wifi.ipv4);
    try std.testing.expectEqual(@as(?u8, 46), wifi.telemetry().radio.snr_db);

    try wifi.openTlsSession("opds.example.org");
    try std.testing.expect(wifi.tls_active);

    wifi.injectFault(.unexpected_disconnect);
    try std.testing.expectEqual(WifiState.faulted, wifi.state);
    try std.testing.expectEqual(FaultKind.unexpected_disconnect, wifi.last_fault);
    try std.testing.expect(!wifi.tls_active);
    try std.testing.expectEqual(@as(?i8, null), wifi.radioTelemetry().rssi_dbm);

    wifi.clearFault();
    wifi.injectFault(.connect_timeout);
    try std.testing.expectError(Error.ConnectTimeout, wifi.connect("RA8-Lab-2G", "securepass123"));
    wifi.clearFault();
    try wifi.connect("Library-WiFi", "securepass123");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
    try std.testing.expectEqual(@as(?u8, 6), wifi.radioTelemetry().channel);
}

test "ESP32-C6 SCI0 UART AT engine handles VER, SCAN, JOIN, STAT, RSSI, LEAVE, and custom APs" {
    var wifi = Esp32C6{};
    try wifi.addScanAp("Cafe-Open", -70, -96, 1, .open, 72);

    var out: [768]u8 = undefined;
    var n = wifi.feedSlice("AT\r\n", &out);
    try std.testing.expectEqualStrings("\r\nOK\r\n", out[0..n]);

    n = wifi.feedSlice("AT+VER\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "+VER=ESP32-C6-WROOM-1-N8,V1.2.0") != null);

    // Disconnected AT+STAT and AT+RSSI report honest disconnected/NONE markers.
    n = wifi.feedSlice("AT+STAT\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+STAT=DISCONNECTED\r\nOK\r\n", out[0..n]);
    n = wifi.feedSlice("AT+RSSI\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+RSSI=NONE\r\nOK\r\n", out[0..n]);

    // AT+SCAN returns all 4 2.4 GHz APs with RSSI, noise floor, SNR, channel, auth.
    n = wifi.feedSlice("AT+SCAN\r\n", &out);
    const scan_reply = out[0..n];
    try std.testing.expect(std.mem.indexOf(u8, scan_reply, "+SCAN=RA8-Lab-2G,-48,-94,46,1,WPA3\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scan_reply, "+SCAN=Cafe-Open,-70,-96,26,1,OPEN\r\n") != null);

    // Join open network without password, then override 2.4 GHz link telemetry (clamped <= ch 14 / 143 Mbps).
    n = wifi.feedSlice("AT+JOIN=Cafe-Open\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "+JOIN=OK,Cafe-Open,192.0.2.42") != null);

    wifi.setLinkTelemetry(-54, -92, 11, 143);
    n = wifi.feedSlice("AT+STAT\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+STAT=CONNECTED,Cafe-Open,192.0.2.42,-54,-92,38,11,143\r\nOK\r\n", out[0..n]);

    n = wifi.feedSlice("AT+RSSI\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+RSSI=-54,-92,38,11,143\r\nOK\r\n", out[0..n]);

    const t = wifi.telemetry();
    try std.testing.expectEqual(@as(?i8, -54), t.radio.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, -92), t.radio.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, 38), t.radio.snr_db);
    try std.testing.expectEqual(@as(?u8, 11), t.radio.channel);
    try std.testing.expectEqual(@as(?u16, 143), t.radio.link_rate_mbps);

    n = wifi.feedSlice("AT+LEAVE\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+LEAVE=OK\r\nOK\r\n", out[0..n]);
    try std.testing.expectEqual(WifiState.idle, wifi.state);
    try std.testing.expectEqual(@as(?u8, null), wifi.radioTelemetry().snr_db);
}

test "ESP32-C6 control pins track RADIO_BOOT download mode, DATA_READY, HANDSHAKE, and SCI thunk" {
    var wifi = Esp32C6{};

    // Hold RADIO_BOOT (P601) low while releasing reset -> bootloader mode blocks AT engine.
    wifi.setControlPins(false, false, false, false);
    try std.testing.expect(!wifi.isPowered());
    try std.testing.expect(!wifi.dataReadyPin());

    wifi.setControlPins(true, true, false, false);
    try std.testing.expect(wifi.isPowered());
    try std.testing.expect(wifi.isBootloaderMode());
    try std.testing.expectEqual(@as(usize, 0), Esp32C6.sciFeedThunk(&wifi, '\r').len);

    // Normal boot with RADIO_BOOT high -> AT ready, DATA_READY asserted, HANDSHAKE ack clears it.
    wifi.setControlPins(true, false, true, false);
    wifi.setControlPins(true, true, true, false);
    try std.testing.expect(!wifi.isBootloaderMode());
    try std.testing.expect(wifi.dataReadyPin());

    wifi.setControlPins(true, true, true, true);
    try std.testing.expect(!wifi.dataReadyPin());
    try std.testing.expect(wifi.handshakePin());

    // Drive AT via sciFeedThunk directly (same contract as SCI0 Device.feedFn).
    _ = Esp32C6.sciFeedThunk(&wifi, 'A');
    _ = Esp32C6.sciFeedThunk(&wifi, 'T');
    const reply = Esp32C6.sciFeedThunk(&wifi, '\r');
    try std.testing.expectEqualStrings("\r\nOK\r\n", reply);
    try std.testing.expect(wifi.dataReadyPin());
}

test "ESP32-C6 UartLineBridge rejects overlong commands cleanly and recovers" {
    var wifi = Esp32C6{};
    var long_cmd: [max_at_line_len + 16]u8 = @splat('X');
    long_cmd[0] = 'A';
    long_cmd[1] = 'T';
    long_cmd[long_cmd.len - 2] = '\r';
    long_cmd[long_cmd.len - 1] = '\n';

    var out: [64]u8 = undefined;
    const n1 = wifi.feedSlice(&long_cmd, &out);
    try std.testing.expectEqualStrings("\r\nERROR\r\n", out[0..n1]);

    const n2 = wifi.feedSlice("AT\r\n", &out);
    try std.testing.expectEqualStrings("\r\nOK\r\n", out[0..n2]);
}
