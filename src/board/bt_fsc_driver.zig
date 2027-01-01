//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding Feasycom FSC-BT1058 (QCC5181) Bluetooth Audio AT
//! client driver over RA8P1 `SCI5` (`BT_UART_TX/RX/RTS/CTS`) or any mockable
//! `ByteTransport`.
//!
//! Parses `AT+VER`, `AT+PLIST`, `AT+SCAN`, `AT+CODEC`, `AT+RSSI`, and
//! `AT+LINKSTAT` responses from `parts/fsc_bt1058.zig` into honest optional
//! telemetry (`?i8`, `?u8`, `?u16`, `?[]const u8`). Unattached, disconnected,
//! or malformed replies leave optional fields `null` with zero fabricated
//! fallback numbers.

const std = @import("std");
const builtin = @import("builtin");
const at_util = @import("at_util.zig");
const bt_parse = @import("bt_fsc_parse.zig");
const hal_mmio = @import("hal_mmio.zig");
pub const radio_backoff = @import("radio_backoff.zig");
const copyBounded = at_util.copyBounded;
const stripAtPrefix = at_util.stripAtPrefix;

pub const sci_channel: u8 = hal_mmio.sci.bt_channel;
pub const max_name_len: usize = bt_parse.max_name_len;
pub const max_addr_len: usize = bt_parse.max_addr_len;
pub const max_codec_len: usize = bt_parse.max_codec_len;
pub const max_fw_ver_len: usize = bt_parse.max_fw_ver_len;
pub const max_paired_devices: usize = 16;
pub const max_scan_peers: usize = 16;
pub const max_response_bytes: usize = 1024;
pub const max_cmd_bytes: usize = at_util.max_cmd_bytes;
pub const Error = at_util.Error;
/// Freestanding zero-heap byte transport (mockable on host, SCI5 on silicon).
pub const ByteTransport = at_util.ByteTransport;
pub const BtCodec = bt_parse.BtCodec;
pub const PairedDevice = bt_parse.PairedDevice;
pub const ScanPeer = bt_parse.ScanPeer;
pub const parsePlistLine = bt_parse.parsePlistLine;
pub const parseScanLine = bt_parse.parseScanLine;
const trimQuotesAndSpace = bt_parse.trimQuotesAndSpace;
const isPlaceholder = bt_parse.isPlaceholder;
const parseOptI8 = bt_parse.parseOptI8;
const parseOptU8 = bt_parse.parseOptU8;
const parseOptPct = bt_parse.parseOptPct;
const parseOptU16NonZero = bt_parse.parseOptU16NonZero;
const parseOptU32NonZero = bt_parse.parseOptU32NonZero;
const parseConnectedToken = bt_parse.parseConnectedToken;
const normalizeBdAddr = bt_parse.normalizeBdAddr;
const hasAlpha = bt_parse.hasAlpha;

/// Direct `hal_mmio` RA8P1 `SCI5` UART helper implementing `ByteTransport`.
pub const Sci5Transport = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8 = sci_channel,
    poll_limit: u32 = 4096,
    clock_ctx: ?*anyopaque = null,
    now_ms_fn: ?*const fn (?*anyopaque) u64 = null,
    delay_us_fn: ?*const fn (?*anyopaque, us: u32) void = null,

    pub fn init(mmio: hal_mmio.MmioBus) Sci5Transport {
        return .{ .mmio = mmio, .channel = sci_channel };
    }

    pub fn configure(self: *const Sci5Transport, brr: u8, hw_flow_ctrl: bool) bool {
        return hal_mmio.sci.configureAsyncUart(self.mmio, self.channel, brr, hw_flow_ctrl);
    }

    pub fn transport(self: *Sci5Transport) ByteTransport {
        const delay_fn: ?*const fn (*anyopaque, u32) void = if (self.delay_us_fn != null)
            delayUsImpl
        else if (builtin.os.tag == .freestanding)
            at_util.defaultFreestandingDelayUs
        else
            null;
        return .{
            .ptr = self,
            .writeFn = writeImpl,
            .readFn = readImpl,
            .nowMsFn = if (self.now_ms_fn != null) nowMsImpl else null,
            .delayUsFn = delay_fn,
        };
    }

    fn nowMsImpl(raw: *anyopaque) u64 {
        const self: *Sci5Transport = @ptrCast(@alignCast(raw));
        return self.now_ms_fn.?(self.clock_ctx);
    }

    fn delayUsImpl(raw: *anyopaque, us: u32) void {
        const self: *Sci5Transport = @ptrCast(@alignCast(raw));
        self.delay_us_fn.?(self.clock_ctx, us);
    }

    fn writeImpl(raw: *anyopaque, data: []const u8) Error!usize {
        const self: *Sci5Transport = @ptrCast(@alignCast(raw));
        var written: usize = 0;
        for (data) |byte| {
            if (!hal_mmio.sci.writeByteBlocking(self.mmio, self.channel, byte, self.poll_limit)) {
                return if (written > 0) written else error.Timeout;
            }
            written += 1;
        }
        return written;
    }

    fn readImpl(raw: *anyopaque, out: []u8) Error!usize {
        const self: *Sci5Transport = @ptrCast(@alignCast(raw));
        const base = hal_mmio.sci.base(self.channel) orelse return error.IoFailed;
        var count: usize = 0;
        while (count < out.len and (self.mmio.read32(base + hal_mmio.sci.off_csr) & hal_mmio.sci.csr_rdrf) != 0) : (count += 1) {
            out[count] = @truncate(self.mmio.read32(base + hal_mmio.sci.off_rdr));
        }
        return count;
    }
};

/// Borrowed optional telemetry view matching `SettingsApp` & `DapApp` BT fields.
pub const TelemetryView = struct {
    connected: bool = false,
    peer_addr: ?[]const u8 = null,
    peer_name: ?[]const u8 = null,
    codec: ?[]const u8 = null,
    codec_kind: BtCodec = .unknown,
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,
    sample_rate_hz: ?u32 = null,
    peer_battery_pct: ?u8 = null,
    fw_version: ?[]const u8 = null,
};

/// Owned zero-heap FSC-BT1058 telemetry snapshot.
/// Every optional field defaults to `null` until parsed from live AT replies.
pub const BtAudioRole = enum(u8) {
    tx_source = 0,
    rx_sink = 1,

    pub fn atProfileMask(self: BtAudioRole) []const u8 {
        return switch (self) {
            .tx_source => "1195", // A2DP Source + AVRCP + HFP-AG
            .rx_sink => "1199", // A2DP Sink + AVRCP + HFP-HF
        };
    }
};

pub const BtI2sMode = enum(u8) {
    slave_hiz = 0,
    master_rx = 1,

    pub fn atCfgValue(self: BtI2sMode) []const u8 {
        return switch (self) {
            .slave_hiz => "0", // Slave / Hi-Z BCLK+LRCK so RA8P1 SSIE1 owns bus
            .master_rx => "1", // Master only when AUDIO_SRC_SEL=01 (BT RX sink)
        };
    }
};

pub const AvrcpCommand = bt_parse.AvrcpCommand;
pub const AvrcpUrcEvent = bt_parse.AvrcpUrcEvent;
pub const parseAvrcpUrcLine = bt_parse.parseAvrcpUrcLine;

pub const LdacQuality = enum(u8) {
    adaptive = 0,
    mobile_330 = 1,
    standard_660 = 2,
    high_990 = 3,

    pub fn label(self: LdacQuality) []const u8 {
        return switch (self) {
            .adaptive => "ABR",
            .mobile_330 => "330 kbps",
            .standard_660 => "660 kbps",
            .high_990 => "990 kbps",
        };
    }

    pub fn next(self: LdacQuality) LdacQuality {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }

    pub fn atArg(self: LdacQuality) []const u8 {
        return switch (self) {
            .adaptive => "0",
            .mobile_330 => "1",
            .standard_660 => "2",
            .high_990 => "3",
        };
    }
};

pub const BtTelemetry = struct {
    connected: bool = false,
    peer_addr_buf: [max_addr_len]u8 = @splat(0),
    peer_addr_len: u8 = 0,
    peer_name_buf: [max_name_len]u8 = @splat(0),
    peer_name_len: u8 = 0,
    codec_buf: [max_codec_len]u8 = @splat(0),
    codec_len: u8 = 0,
    codec_kind: BtCodec = .unknown,
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,
    sample_rate_hz: ?u32 = null,
    peer_battery_pct: ?u8 = null,
    fw_version_buf: [max_fw_ver_len]u8 = @splat(0),
    fw_version_len: u8 = 0,

    pub fn peerAddr(self: *const BtTelemetry) ?[]const u8 {
        return if (self.peer_addr_len == 0) null else self.peer_addr_buf[0..self.peer_addr_len];
    }
    pub fn peerName(self: *const BtTelemetry) ?[]const u8 {
        return if (self.peer_name_len == 0) null else self.peer_name_buf[0..self.peer_name_len];
    }
    pub fn codec(self: *const BtTelemetry) ?[]const u8 {
        return if (self.codec_len == 0) null else self.codec_buf[0..self.codec_len];
    }
    pub fn fwVersion(self: *const BtTelemetry) ?[]const u8 {
        return if (self.fw_version_len == 0) null else self.fw_version_buf[0..self.fw_version_len];
    }

    pub fn view(self: *const BtTelemetry) TelemetryView {
        return .{
            .connected = self.connected,
            .peer_addr = self.peerAddr(),
            .peer_name = self.peerName(),
            .codec = self.codec(),
            .codec_kind = self.codec_kind,
            .rssi_dbm = self.rssi_dbm,
            .tx_power_dbm = self.tx_power_dbm,
            .snr_db = self.snr_db,
            .link_quality_pct = self.link_quality_pct,
            .bitrate_kbps = self.bitrate_kbps,
            .sample_rate_hz = self.sample_rate_hz,
            .peer_battery_pct = self.peer_battery_pct,
            .fw_version = self.fwVersion(),
        };
    }

    pub fn clearLinkState(self: *BtTelemetry) void {
        self.connected = false;
        self.peer_addr_len = 0;
        self.peer_name_len = 0;
        self.codec_len = 0;
        self.codec_kind = .unknown;
        self.rssi_dbm = null;
        self.tx_power_dbm = null;
        self.snr_db = null;
        self.link_quality_pct = null;
        self.bitrate_kbps = null;
        self.sample_rate_hz = null;
        self.peer_battery_pct = null;
    }
};

fn setCodecField(out: *BtTelemetry, raw: []const u8) void {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) {
        out.codec_len = 0;
        out.codec_kind = .unknown;
        return;
    }
    out.codec_len = copyBounded(max_codec_len, &out.codec_buf, tok);
    out.codec_kind = BtCodec.parse(tok);
}

/// Parse `+VER=FSC-BT1058,QCC5181,V1.4.2` into `out.fw_version_buf`.
pub fn parseVerLine(line: []const u8, out: *BtTelemetry) bool {
    const payload = stripAtPrefix(line, "+VER") orelse return false;
    const clean = trimQuotesAndSpace(payload);
    if (isPlaceholder(clean)) return false;
    out.fw_version_len = copyBounded(max_fw_ver_len, &out.fw_version_buf, clean);
    return true;
}

/// Parse `+CODEC=<label>,<bitrate_kbps>,<sample_rate_hz>` or `+CODEC=NONE`.
pub fn parseCodecLine(line: []const u8, out: *BtTelemetry) bool {
    const payload = stripAtPrefix(line, "+CODEC") orelse return false;
    if (payload.len == 0) return false;

    const trimmed = trimQuotesAndSpace(payload);
    if (isPlaceholder(trimmed)) {
        out.codec_len = 0;
        out.codec_kind = .unknown;
        out.bitrate_kbps = null;
        out.sample_rate_hz = null;
        return true;
    }

    var fields: [3][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count == 0 or isPlaceholder(fields[0])) return false;
    // Reject obvious numeric garbage when codec label has no ASCII letters.
    if (!hasAlpha(fields[0])) return false;

    setCodecField(out, fields[0]);
    if (count >= 2) out.bitrate_kbps = parseOptU16NonZero(fields[1]);
    if (count >= 3) out.sample_rate_hz = parseOptU32NonZero(fields[2]);
    return true;
}

/// Parse `+RSSI=<rssi_dbm>,<tx_power_dbm>,<snr_db>,<link_quality_pct>` or `+RSSI=NONE`.
pub fn parseRssiLine(line: []const u8, out: *BtTelemetry) bool {
    const payload = stripAtPrefix(line, "+RSSI") orelse return false;
    if (payload.len == 0) return false;

    const trimmed = trimQuotesAndSpace(payload);
    if (isPlaceholder(trimmed)) {
        out.rssi_dbm = null;
        out.tx_power_dbm = null;
        out.snr_db = null;
        out.link_quality_pct = null;
        return true;
    }

    var fields: [4][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count == 0) return false;
    const rssi = parseOptI8(fields[0]) orelse return false;
    out.rssi_dbm = rssi;
    if (count >= 2) out.tx_power_dbm = parseOptI8(fields[1]);
    if (count >= 3) out.snr_db = parseOptU8(fields[2]);
    if (count >= 4) out.link_quality_pct = parseOptPct(fields[3]);
    return true;
}

/// Parse `+LINKSTAT=CONNECTED,<addr12hex>,<name>,<rssi_dbm>,<tx_power_dbm>,<snr_db>,<link_quality_pct>,<codec>,<bitrate_kbps>,<peer_battery_pct_or_NA>`
/// or `+LINKSTAT=DISCONNECTED`.
pub fn parseLinkStatLine(line: []const u8, out: *BtTelemetry) bool {
    const payload = stripAtPrefix(line, "+LINKSTAT") orelse return false;
    if (payload.len == 0) return false;

    var fields: [10][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count == 0) return false;

    const conn = parseConnectedToken(fields[0]) orelse return false;
    var parsed: BtTelemetry = .{
        .connected = conn,
        .fw_version_buf = out.fw_version_buf,
        .fw_version_len = out.fw_version_len,
        .sample_rate_hz = if (conn) out.sample_rate_hz else null,
    };
    if (!conn) {
        out.* = parsed;
        return true;
    }

    if (count >= 2 and !isPlaceholder(fields[1])) {
        parsed.peer_addr_len = copyBounded(max_addr_len, &parsed.peer_addr_buf, fields[1]);
    }
    if (count >= 3 and !isPlaceholder(fields[2])) {
        parsed.peer_name_len = copyBounded(max_name_len, &parsed.peer_name_buf, fields[2]);
    }
    if (count >= 4) parsed.rssi_dbm = parseOptI8(fields[3]);
    if (count >= 5) parsed.tx_power_dbm = parseOptI8(fields[4]);
    if (count >= 6) parsed.snr_db = parseOptU8(fields[5]);
    if (count >= 7) parsed.link_quality_pct = parseOptPct(fields[6]);
    if (count >= 8) setCodecField(&parsed, fields[7]);
    if (count >= 9) parsed.bitrate_kbps = parseOptU16NonZero(fields[8]);
    if (count >= 10) parsed.peer_battery_pct = parseOptPct(fields[9]);

    out.* = parsed;
    return true;
}

/// Zero-heap freestanding FSC-BT1058 Bluetooth AT client driver.
pub const BtFscDriver = struct {
    transport: ?ByteTransport = null,
    read_polls: u32 = at_util.default_read_polls,
    timeout_ms: u32 = at_util.default_timeout_ms,
    poll_delay_us: u32 = at_util.default_poll_delay_us,
    rx_buf: [max_response_bytes]u8 = @splat(0),
    telemetry: BtTelemetry = .{},
    audio_role: BtAudioRole = .tx_source,
    i2s_mode: BtI2sMode = .slave_hiz,
    a2dp_resample_48k: bool = false,
    paired_list_synced: bool = false,
    poll_pacer: radio_backoff.PollPacer = .{},
    reconnect: radio_backoff.ReconnectBackoff = .{},
    was_connected: bool = false,
    last_activity_ms: u64 = 0,
    last_peer_addr_buf: [max_addr_len]u8 = @splat(0),
    last_peer_addr_len: u8 = 0,
    ldac_quality: LdacQuality = .adaptive,
    avrcp_abs_vol_enabled: bool = true,
    auto_reconnect_enabled: bool = true,
    pending_scan_after_por: bool = false,
    pending_connect_buf: [max_addr_len]u8 = @splat(0),
    pending_connect_len: u8 = 0,
    auto_reconnect_attempted: bool = false,
    last_avrcp_vol: u8 = 64,
    last_urc_event: AvrcpUrcEvent = .none,

    pub fn init(transport: ?ByteTransport) BtFscDriver {
        return .{ .transport = transport };
    }
    pub fn attach(self: *BtFscDriver, transport: ?ByteTransport) void {
        self.transport = transport;
        if (transport == null) self.telemetry = .{};
    }
    pub fn saveLastPeerAddr(self: *BtFscDriver, addr_raw: []const u8) void {
        if (@intFromPtr(addr_raw.ptr) != @intFromPtr(&self.last_peer_addr_buf[0])) {
            self.last_peer_addr_len = copyBounded(max_addr_len, &self.last_peer_addr_buf, addr_raw);
        }
    }
    pub fn clearLastPeerAddr(self: *BtFscDriver) void {
        self.last_peer_addr_len = 0;
        self.reconnect.reset();
    }
    pub fn lastPeerAddr(self: *const BtFscDriver) ?[]const u8 {
        return if (self.last_peer_addr_len == 0) null else self.last_peer_addr_buf[0..self.last_peer_addr_len];
    }
    pub fn idleSinceMs(self: *const BtFscDriver, now_ms: u64) u64 {
        return if (self.last_activity_ms == 0) 0 else now_ms -| self.last_activity_ms;
    }

    /// Bounded background status poll (<= 5 ms slice) so periodic polling never starves audio.
    pub fn pollTelemetryBounded(self: *BtFscDriver) BtTelemetry {
        const sp = self.read_polls;
        const st = self.timeout_ms;
        const sd = self.poll_delay_us;
        self.read_polls = @min(sp, radio_backoff.background_poll_read_polls);
        self.timeout_ms = @min(st, radio_backoff.background_poll_timeout_ms);
        self.poll_delay_us = @min(sd, radio_backoff.background_poll_delay_us);
        defer {
            self.read_polls = sp;
            self.timeout_ms = st;
            self.poll_delay_us = sd;
        }
        return self.pollTelemetry();
    }

    /// Attempt bounded exponential auto-reconnect to the last connected A2DP headset when due.
    pub fn tryAutoReconnect(self: *BtFscDriver, now_ms: u64) bool {
        if (self.telemetry.connected or self.last_peer_addr_len == 0) return false;
        if (!self.reconnect.isDue(now_ms)) return false;
        var addr_copy: [max_addr_len]u8 = @splat(0);
        const alen: usize = self.last_peer_addr_len;
        @memcpy(addr_copy[0..alen], self.last_peer_addr_buf[0..alen]);
        const ok = if (self.connectA2dp(addr_copy[0..alen])) |_| blk: {
            _ = self.pollTelemetryBounded();
            break :blk self.telemetry.connected;
        } else |_| false;
        self.reconnect.onAttemptResult(now_ms, ok);
        if (ok) {
            self.was_connected = true;
            self.last_activity_ms = now_ms;
        }
        return ok;
    }

    /// Send an AT command over SCI5 / `ByteTransport` and read until `OK` or `ERROR`.
    pub fn exchangeCommand(self: *BtFscDriver, cmd: []const u8) Error![]const u8 {
        return at_util.exchangeCommand(self.transport, cmd, &self.rx_buf, .{
            .read_polls = self.read_polls,
            .timeout_ms = self.timeout_ms,
            .poll_delay_us = self.poll_delay_us,
            .stuck_clock_polls = @max(self.read_polls, 16),
        });
    }

    /// Query `AT+VER` and populate `telemetry.fwVersion()`.
    pub fn queryVersion(self: *BtFscDriver) Error![]const u8 {
        const resp = try self.exchangeCommand("AT+VER");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseVerLine(line, &self.telemetry)) {
                return self.telemetry.fwVersion() orelse error.MalformedResponse;
            }
        }
        return error.MalformedResponse;
    }

    /// Query `AT+PLIST` and fill `out` with paired devices.
    pub fn queryPairedList(self: *BtFscDriver, out: []PairedDevice) Error!usize {
        const resp = try self.exchangeCommand("AT+PLIST");
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (count >= out.len) break;
            if (parsePlistLine(line)) |dev| {
                out[count] = dev;
                count += 1;
            }
        }
        return count;
    }

    /// Query `AT+SCAN` and fill `out` with discovered Bluetooth peers.
    pub fn btScan(self: *BtFscDriver, out: []ScanPeer) Error!usize {
        const resp = try self.exchangeCommand("AT+SCAN");
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (count >= out.len) break;
            if (parseScanLine(line)) |peer| {
                out[count] = peer;
                count += 1;
            }
        }
        return count;
    }

    /// Alias for `btScan` preserved for existing callers.
    pub fn scanPeers(self: *BtFscDriver, out: []ScanPeer) Error!usize {
        return self.btScan(out);
    }

    /// Query `AT+CODEC` and update codec, bitrate, and sample rate fields.
    pub fn queryCodec(self: *BtFscDriver) Error!BtTelemetry {
        const resp = try self.exchangeCommand("AT+CODEC");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseCodecLine(line, &self.telemetry)) return self.telemetry;
        }
        return error.MalformedResponse;
    }

    /// Query `AT+RSSI` and update RSSI, TX power, SNR, and link quality fields.
    pub fn queryRssi(self: *BtFscDriver) Error!BtTelemetry {
        const resp = try self.exchangeCommand("AT+RSSI");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseRssiLine(line, &self.telemetry)) return self.telemetry;
        }
        return error.MalformedResponse;
    }

    /// Query `AT+LINKSTAT` and update full link telemetry snapshot.
    pub fn queryLinkStat(self: *BtFscDriver) Error!BtTelemetry {
        const resp = try self.exchangeCommand("AT+LINKSTAT");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseLinkStatLine(line, &self.telemetry)) return self.telemetry;
        }
        return error.MalformedResponse;
    }

    /// Connect A2DP to a 12-hex-digit BT peer address (`AT+A2DPCONN=<addr12hex>`).
    /// Accepts raw 12-hex or colon/hyphen separated BD_ADDRs and updates peer
    /// identity from `+A2DPCONN=<addr>,<name>` without fabricating RF metrics.
    pub fn connectA2dp(self: *BtFscDriver, addr_hex: []const u8) Error!void {
        var norm: [12]u8 = undefined;
        if (!normalizeBdAddr(addr_hex, &norm)) return error.InvalidArgument;
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+A2DPCONN={s}", .{norm[0..12]}) catch return error.InvalidArgument;
        const resp = try self.exchangeCommand(cmd);
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseA2dpConnLine(line, &self.telemetry)) break;
        }
        self.saveLastPeerAddr(norm[0..12]);
        self.reconnect.reset();
    }

    /// Disconnect A2DP (`AT+A2DPDISC`) and clear cached link telemetry (and cancel auto-reconnect).
    pub fn disconnectA2dp(self: *BtFscDriver) Error!void {
        self.clearLastPeerAddr();
        self.was_connected = false;
        _ = try self.exchangeCommand("AT+A2DPDISC");
        self.telemetry.clearLinkState();
    }

    /// Request an A2DP audio codec (`AT+CODEC=<label>`, matching `parts/fsc_bt1058.zig`).
    /// Rejects `.unknown` honestly with `error.InvalidArgument`.
    pub fn setCodec(self: *BtFscDriver, codec: BtCodec) Error!void {
        const lbl = codec.label() orelse return error.InvalidArgument;
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+CODEC={s}", .{lbl}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
        if (self.telemetry.connected) {
            setCodecField(&self.telemetry, lbl);
            self.telemetry.bitrate_kbps = null;
        }
    }

    /// Deletes a paired peer from FSC-BT1058 NVRAM (`AT+PLIST=0,<addr12hex>`).
    pub fn deletePaired(self: *BtFscDriver, addr_raw: []const u8) Error!void {
        var norm: [12]u8 = undefined;
        if (!normalizeBdAddr(addr_raw, &norm)) return error.InvalidArgument;
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+PLIST=0,{s}", .{norm[0..]}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
    }

    /// Queue a scan/connect tapped during the 125 ms FSC-BT1058 POR window (`RA8FW-2348`).
    pub fn queuePendingConnect(self: *BtFscDriver, addr_raw: []const u8) void {
        self.pending_connect_len = copyBounded(max_addr_len, &self.pending_connect_buf, addr_raw);
    }

    pub fn takePendingConnect(self: *BtFscDriver, out: *[max_addr_len]u8) ?[]const u8 {
        if (self.pending_connect_len == 0) return null;
        const n = self.pending_connect_len;
        @memcpy(out[0..n], self.pending_connect_buf[0..n]);
        self.pending_connect_len = 0;
        return out[0..n];
    }

    /// Set LDAC quality tier (`AT+LDACQ=<0..3>`: ABR / 330 / 660 / 990 kbps, `RA8FW-2345`).
    pub fn setLdacQuality(self: *BtFscDriver, tier: LdacQuality) Error!void {
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+LDACQ={s}", .{tier.atArg()}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
        self.ldac_quality = tier;
    }

    /// Send AVRCP transport command (`AT+PLAYPAUSE` / `AT+FORWARD` / `AT+BACKWARD`, `RA8FW-2346`).
    pub fn sendAvrcpCommand(self: *BtFscDriver, cmd: AvrcpCommand) Error!void {
        _ = try self.exchangeCommand(cmd.atCommand());
    }

    /// Sync AVRCP Absolute Volume (`0..127` -> `AT+SPKVOL=<v>`, `RA8FW-2346`).
    pub fn setAvrcpVolume(self: *BtFscDriver, vol_0_127: u8) Error!void {
        const clamped = @min(vol_0_127, 127);
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+SPKVOL={d}", .{clamped}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
        self.last_avrcp_vol = clamped;
    }

    /// Push local Now Playing metadata to remote AVRCP peer (`AT+TRACKINFO=title,artist,album`, `RA8FW-2346`).
    pub fn pushTrackMetadata(self: *BtFscDriver, title: []const u8, artist: []const u8, album: []const u8) Error!void {
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+TRACKINFO={s},{s},{s}", .{
            title[0..@min(title.len, 24)],
            artist[0..@min(artist.len, 20)],
            album[0..@min(album.len, 20)],
        }) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
    }

    /// Non-blocking drain of unsolicited AVRCP URCs (`+SPKVOL`, `+PLAYSTAT`, `+AVRCPSTAT`, `+TRACKINFO`).
    pub fn pollAvrcpUrcs(self: *BtFscDriver) AvrcpUrcEvent {
        const tr = self.transport orelse return .none;
        var tmp: [128]u8 = @splat(0);
        const n = tr.read(&tmp) catch return .none;
        if (n == 0) return .none;
        var lines = std.mem.splitScalar(u8, tmp[0..n], '\n');
        var found: AvrcpUrcEvent = .none;
        while (lines.next()) |ln| {
            const ev = parseAvrcpUrcLine(ln);
            if (ev != .none) {
                found = ev;
                self.last_urc_event = ev;
                if (ev == .spk_vol) self.last_avrcp_vol = ev.spk_vol;
            }
        }
        return found;
    }

    /// Clears ALL Bluetooth bonds from FSC-BT1058 NVRAM (`AT+PLIST=0`, `RA8FW-2393`, `RA8FW-2521`).
    pub fn clearAllBonds(self: *BtFscDriver) Error!void {
        self.clearLastPeerAddr();
        self.was_connected = false;
        self.paired_list_synced = false;
        _ = self.exchangeCommand("AT+A2DPDISC") catch {};
        _ = try self.exchangeCommand("AT+PLIST=0");
        self.telemetry.clearLinkState();
    }

    /// Configures LDAC quality/bitrate preset (`AT+LDACQ=<0..3>`).
    pub fn setLdacBitrate(self: *BtFscDriver, quality: LdacQuality) Error!void {
        return self.setLdacQuality(quality);
    }", .{@backingInt(quality)}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
    }

    /// Configures FSC-BT1058 internal 48 kHz A2DP resampler (`AT+A2DPRES=0` disables
    /// forced 48 kHz resampling so 44.1/88.2/96 kHz LDAC stays bit-transparent).
    pub fn setA2dpResample48k(self: *BtFscDriver, enable: bool) Error!void {
        _ = try self.exchangeCommand(if (enable) "AT+A2DPRES=1" else "AT+A2DPRES=0");
        self.a2dp_resample_48k = enable;
    }

    /// Configures U405 I2S clock ownership (`slave_hiz` prevents bus contention with SSIE1/XU316).
    pub fn setI2sMode(self: *BtFscDriver, mode: BtI2sMode) Error!void {
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+I2SCFG={s}", .{mode.atCfgValue()}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
        self.i2s_mode = mode;
    }

    /// Switches FSC-BT1058 A2DP role (`tx_source` vs `rx_sink`), always forcing slave/Hi-Z before role change.
    pub fn setAudioRole(self: *BtFscDriver, role: BtAudioRole) Error!void {
        if (role == .tx_source and self.i2s_mode != .slave_hiz) {
            try self.setI2sMode(.slave_hiz);
        }
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+PROFILE={s}", .{role.atProfileMask()}) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
        self.audio_role = role;
    }

    /// Non-throwing poller for UI/runtime loops.
    /// Queries `AT+VER` (once), `AT+LINKSTAT`, and `AT+CODEC` (when connected).
    /// Returns clean all-`null`/disconnected `BtTelemetry` if unattached or failing.
    pub fn pollTelemetry(self: *BtFscDriver) BtTelemetry {
        if (self.transport == null) {
            self.telemetry = .{};
            return self.telemetry;
        }
        if (self.telemetry.fw_version_len == 0) {
            _ = self.queryVersion() catch {};
        }
        const st = self.queryLinkStat() catch {
            self.telemetry.clearLinkState();
            return self.telemetry;
        };
        if (st.connected) {
            _ = self.queryCodec() catch {};
        }
        return self.telemetry;
    }
};

/// Parse `+A2DPCONN=<addr12hex>,<name>` from `parts/fsc_bt1058.zig`.
pub fn parseA2dpConnLine(line: []const u8, out: *BtTelemetry) bool {
    const payload = stripAtPrefix(line, "+A2DPCONN") orelse return false;
    if (payload.len == 0 or isPlaceholder(payload)) return false;
    var it = std.mem.splitScalar(u8, payload, ',');
    const addr_str = trimQuotesAndSpace(it.next() orelse return false);
    if (isPlaceholder(addr_str)) return false;
    const name_str = trimQuotesAndSpace(it.rest());
    out.clearLinkState();
    out.connected = true;
    out.peer_addr_len = copyBounded(max_addr_len, &out.peer_addr_buf, addr_str);
    if (!isPlaceholder(name_str)) {
        out.peer_name_len = copyBounded(max_name_len, &out.peer_name_buf, name_str);
    }
    return true;
}

const MockBtUart = struct {
    connected: bool = true,
    peer_addr: []const u8 = "001122334455",
    peer_name: []const u8 = "Focal Bathys",
    rssi_dbm: i8 = -62,
    tx_power_dbm: i8 = 4,
    snr_db: u8 = 28,
    link_quality_pct: u8 = 94,
    codec: []const u8 = "LDAC",
    bitrate_kbps: u16 = 990,
    sample_rate_hz: u32 = 96_000,
    peer_battery_pct: ?u8 = 85,
    malformed_reply: ?[]const u8 = null,
    silent: bool = false,

    cmd_buf: [128]u8 = @splat(0),
    cmd_len: usize = 0,
    reply_buf: [512]u8 = @splat(0),
    reply_len: usize = 0,
    reply_pos: usize = 0,

    fn transport(self: *MockBtUart) ByteTransport {
        return .{ .ptr = self, .writeFn = writeFn, .readFn = readFn };
    }

    fn writeFn(ptr: *anyopaque, data: []const u8) Error!usize {
        const self: *MockBtUart = @ptrCast(@alignCast(ptr));
        for (data) |b| {
            if (b == '\r' or b == '\n') {
                if (self.cmd_len > 0) {
                    self.handleCmd(self.cmd_buf[0..self.cmd_len]);
                    self.cmd_len = 0;
                }
            } else if (self.cmd_len < self.cmd_buf.len) {
                self.cmd_buf[self.cmd_len] = b;
                self.cmd_len += 1;
            }
        }
        return data.len;
    }

    fn readFn(ptr: *anyopaque, out: []u8) Error!usize {
        const self: *MockBtUart = @ptrCast(@alignCast(ptr));
        if (self.silent or self.reply_pos >= self.reply_len) return 0;
        const avail = self.reply_len - self.reply_pos;
        const n = @min(avail, out.len);
        @memcpy(out[0..n], self.reply_buf[self.reply_pos .. self.reply_pos + n]);
        self.reply_pos += n;
        return n;
    }

    fn setReply(self: *MockBtUart, s: []const u8) void {
        const n = @min(s.len, self.reply_buf.len);
        @memcpy(self.reply_buf[0..n], s[0..n]);
        self.reply_len = n;
        self.reply_pos = 0;
    }

    fn handleCmd(self: *MockBtUart, cmd: []const u8) void {
        if (self.malformed_reply) |m| {
            self.setReply(m);
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+VER")) {
            self.setReply("\r\n+VER=FSC-BT1058,QCC5181,V1.4.2\r\nOK\r\n");
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+PLIST")) {
            self.setReply(
                "\r\n+PLIST=0,001122334455,Focal Bathys\r\n" ++
                    "+PLIST=1,AABBCCDDEEFF,Sennheiser HD 660S2 BT\r\n" ++
                    "OK\r\n",
            );
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+SCAN")) {
            self.setReply("\r\n+SCAN=001122334455,-58,Focal Bathys\r\nOK\r\n");
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+CODEC")) {
            if (!self.connected) {
                self.setReply("\r\n+CODEC=NONE\r\nOK\r\n");
                return;
            }
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+CODEC={s},{d},{d}\r\nOK\r\n",
                .{ self.codec, self.bitrate_kbps, self.sample_rate_hz },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+RSSI")) {
            if (!self.connected) {
                self.setReply("\r\n+RSSI=NONE\r\nOK\r\n");
                return;
            }
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+RSSI={d},{d},{d},{d}\r\nOK\r\n",
                .{ self.rssi_dbm, self.tx_power_dbm, self.snr_db, self.link_quality_pct },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+LINKSTAT")) {
            if (!self.connected) {
                self.setReply("\r\n+LINKSTAT=DISCONNECTED\r\nOK\r\n");
                return;
            }
            var bat_buf: [8]u8 = undefined;
            const bat_str = if (self.peer_battery_pct) |b|
                std.fmt.bufPrint(&bat_buf, "{d}", .{b}) catch "NA"
            else
                "NA";
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+LINKSTAT=CONNECTED,{s},{s},{d},{d},{d},{d},{s},{d},{s}\r\nOK\r\n",
                .{
                    self.peer_addr,
                    self.peer_name,
                    self.rssi_dbm,
                    self.tx_power_dbm,
                    self.snr_db,
                    self.link_quality_pct,
                    self.codec,
                    self.bitrate_kbps,
                    bat_str,
                },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.startsWith(u8, cmd, "AT+CODEC=")) {
            const parsed = BtCodec.parse(cmd["AT+CODEC=".len..]);
            if (parsed == .unknown) {
                self.setReply("\r\nERROR\r\n");
                return;
            }
            self.codec = parsed.label().?;
            self.setReply("\r\nOK\r\n");
            return;
        }
        if (std.mem.startsWith(u8, cmd, "AT+A2DPCONN=")) {
            const target = cmd["AT+A2DPCONN=".len..];
            if (!std.mem.eql(u8, target, self.peer_addr)) {
                self.setReply("\r\nERROR\r\n");
                return;
            }
            self.connected = true;
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+A2DPCONN={s},{s}\r\nOK\r\n",
                .{ self.peer_addr, self.peer_name },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.startsWith(u8, cmd, "AT+PLIST=0,") or
            std.mem.startsWith(u8, cmd, "AT+A2DPRES=") or
            std.mem.startsWith(u8, cmd, "AT+I2SCFG=") or
            std.mem.startsWith(u8, cmd, "AT+PROFILE="))
        {
            self.setReply("\r\nOK\r\n");
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPDISC")) {
            self.connected = false;
            self.setReply("\r\n+A2DPDISC=OK\r\nOK\r\n");
            return;
        }
        self.setReply("\r\nERROR\r\n");
    }
};

test "FSC-BT1058 AT exchange parses VER, PLIST, SCAN, CODEC, RSSI, and LINKSTAT verbatim" {
    var mock: MockBtUart = .{};
    var drv = BtFscDriver.init(mock.transport());

    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("FSC-BT1058,QCC5181,V1.4.2", ver);

    var paired: [4]PairedDevice = @splat(.{});
    const pcount = try drv.queryPairedList(&paired);
    try std.testing.expectEqual(@as(usize, 2), pcount);
    try std.testing.expectEqual(@as(u8, 0), paired[0].index);
    try std.testing.expectEqualStrings("001122334455", paired[0].addr());
    try std.testing.expectEqualStrings("Focal Bathys", paired[0].name());
    try std.testing.expectEqual(@as(u8, 1), paired[1].index);
    try std.testing.expectEqualStrings("Sennheiser HD 660S2 BT", paired[1].name());

    var peers: [4]ScanPeer = @splat(.{});
    const scount = try drv.btScan(&peers);
    try std.testing.expectEqual(@as(usize, 1), scount);
    try std.testing.expectEqual(@as(?i8, -58), peers[0].rssi_dbm);

    // Interactive connectA2dp accepts colon-separated BD_ADDR, normalizes to 12 hex, and populates peer identity.
    try drv.connectA2dp("00:11:22:33:44:55");
    try std.testing.expect(drv.telemetry.connected);
    try std.testing.expectEqualStrings("001122334455", drv.telemetry.peerAddr().?);
    try std.testing.expectEqualStrings("Focal Bathys", drv.telemetry.peerName().?);
    try std.testing.expectEqual(@as(?i8, null), drv.telemetry.rssi_dbm);

    // Interactive setCodec sends AT+CODEC=<label> verbatim and rejects .unknown.
    try std.testing.expectError(error.InvalidArgument, drv.setCodec(.unknown));
    try drv.setCodec(.aptx_hd);
    try std.testing.expectEqualStrings("aptX_HD", mock.codec);
    try std.testing.expectEqual(BtCodec.aptx_hd, drv.telemetry.codec_kind);
    try std.testing.expectEqual(@as(?u16, null), drv.telemetry.bitrate_kbps);
    try drv.setCodec(.ldac);
    try std.testing.expectEqualStrings("LDAC", mock.codec);

    // Unknown peer address rejected by module with ERROR -> CommandRejected.
    try std.testing.expectError(error.CommandRejected, drv.connectA2dp("DEADBEEFCAFE"));
    // Short/invalid BD_ADDR rejected locally before UART I/O.
    try std.testing.expectError(error.InvalidArgument, drv.connectA2dp("001122"));

    const polled = drv.pollTelemetry();
    const v = polled.view();
    try std.testing.expect(v.connected);
    try std.testing.expectEqualStrings("001122334455", v.peer_addr.?);
    try std.testing.expectEqualStrings("Focal Bathys", v.peer_name.?);
    try std.testing.expectEqualStrings("LDAC", v.codec.?);
    try std.testing.expectEqual(BtCodec.ldac, v.codec_kind);
    try std.testing.expectEqual(@as(?i8, -62), v.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, 4), v.tx_power_dbm);
    try std.testing.expectEqual(@as(?u8, 28), v.snr_db);
    try std.testing.expectEqual(@as(?u8, 94), v.link_quality_pct);
    try std.testing.expectEqual(@as(?u16, 990), v.bitrate_kbps);
    try std.testing.expectEqual(@as(?u32, 96_000), v.sample_rate_hz);
    try std.testing.expectEqual(@as(?u8, 85), v.peer_battery_pct);
    try std.testing.expectEqualStrings("FSC-BT1058,QCC5181,V1.4.2", v.fw_version.?);

    // NA peer battery parses cleanly to null rather than fabricating 0% or 100%.
    mock.peer_battery_pct = null;
    mock.codec = "aptX_Lossless";
    mock.bitrate_kbps = 1200;
    const st_na = (try drv.queryLinkStat()).view();
    try std.testing.expectEqual(@as(?u8, null), st_na.peer_battery_pct);
    try std.testing.expectEqual(BtCodec.aptx_lossless, st_na.codec_kind);
    try std.testing.expectEqual(@as(?u16, 1200), st_na.bitrate_kbps);

    // AT+RSSI updates RF fields directly.
    mock.rssi_dbm = -55;
    mock.tx_power_dbm = 2;
    mock.snr_db = 33;
    mock.link_quality_pct = 98;
    const r = (try drv.queryRssi()).view();
    try std.testing.expectEqual(@as(?i8, -55), r.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, 2), r.tx_power_dbm);
    try std.testing.expectEqual(@as(?u8, 33), r.snr_db);
    try std.testing.expectEqual(@as(?u8, 98), r.link_quality_pct);
}

test "disconnected, unattached, and malformed BT replies return honest nulls" {
    var drv = BtFscDriver.init(null);
    try std.testing.expectError(error.NotAttached, drv.queryLinkStat());
    const unattached = drv.pollTelemetry().view();
    try std.testing.expect(!unattached.connected);
    try std.testing.expectEqual(@as(?[]const u8, null), unattached.peer_name);
    try std.testing.expectEqual(@as(?[]const u8, null), unattached.codec);
    try std.testing.expectEqual(@as(?i8, null), unattached.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), unattached.snr_db);
    try std.testing.expectEqual(@as(?u8, null), unattached.peer_battery_pct);
    try std.testing.expectEqual(@as(?[]const u8, null), unattached.fw_version);

    var mock: MockBtUart = .{ .connected = true };
    drv.attach(mock.transport());
    _ = drv.pollTelemetry();
    try drv.disconnectA2dp();

    const disc = (try drv.queryLinkStat()).view();
    try std.testing.expect(!disc.connected);
    try std.testing.expectEqual(@as(?[]const u8, null), disc.peer_name);
    try std.testing.expectEqual(@as(?[]const u8, null), disc.codec);
    try std.testing.expectEqual(@as(?i8, null), disc.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), disc.link_quality_pct);
    try std.testing.expectEqual(@as(?u16, null), disc.bitrate_kbps);

    // +CODEC=NONE and +RSSI=NONE succeed cleanly with null fields.
    _ = try drv.queryCodec();
    _ = try drv.queryRssi();
    try std.testing.expectEqual(@as(?[]const u8, null), drv.telemetry.codec());
    try std.testing.expectEqual(@as(?i8, null), drv.telemetry.rssi_dbm);

    // Out-of-range percentage (>100) rejected to null rather than clamping to fake value.
    mock.malformed_reply = "\r\n+LINKSTAT=CONNECTED,001122334455,Headset,-60,0,30,150,AAC,256,200\r\nOK\r\n";
    const oob = (try drv.queryLinkStat()).view();
    try std.testing.expectEqual(@as(?u8, null), oob.link_quality_pct);
    try std.testing.expectEqual(@as(?u8, null), oob.peer_battery_pct);
    try std.testing.expectEqual(BtCodec.aac, oob.codec_kind);

    // Malformed / rejected / timed-out replies fail cleanly.
    mock.malformed_reply = "\r\n+LINKSTAT=INVALID_STATE\r\nOK\r\n";
    try std.testing.expectError(error.MalformedResponse, drv.queryLinkStat());
    mock.malformed_reply = "\r\n+CODEC=12345\r\nOK\r\n";
    try std.testing.expectError(error.MalformedResponse, drv.queryCodec());
    mock.malformed_reply = "\r\nERROR\r\n";
    try std.testing.expectError(error.CommandRejected, drv.queryVersion());

    mock.malformed_reply = null;
    mock.silent = true;
    drv.read_polls = 4;
    try std.testing.expectError(error.Timeout, drv.queryLinkStat());

    // Invalid address injection rejected before transport.
    try std.testing.expectError(error.InvalidArgument, drv.connectA2dp("BAD\r\nADDR"));
}

test "Sci5Transport drives RA8P1 SCI5 MMIO registers cleanly" {
    const MockSci5 = struct {
        tx: [24]u8 = @splat(0),
        tx_len: usize = 0,
        rx: []const u8 = "\r\n+VER=FSC-BT1058,QCC5181,V1.4.2\r\nOK\r\n",
        rx_pos: usize = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn bar(_: *anyopaque) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const base = hal_mmio.sci.base(sci_channel).?;
            if (addr == base + hal_mmio.sci.off_csr) {
                var flags: u32 = hal_mmio.sci.csr_tdre;
                if (s.rx_pos < s.rx.len) flags |= hal_mmio.sci.csr_rdrf;
                return flags;
            }
            if (addr == base + hal_mmio.sci.off_rdr and s.rx_pos < s.rx.len) {
                const b = s.rx[s.rx_pos];
                s.rx_pos += 1;
                return b;
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const base = hal_mmio.sci.base(sci_channel).?;
            if (addr == base + hal_mmio.sci.off_tdr and s.tx_len < s.tx.len) {
                s.tx[s.tx_len] = @truncate(val);
                s.tx_len += 1;
            }
        }
    };

    var hw: MockSci5 = .{};
    var sci5 = Sci5Transport.init(hw.bus());
    try std.testing.expect(sci5.configure(25, true));
    var drv = BtFscDriver.init(sci5.transport());
    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("AT+VER\r\n", hw.tx[0..hw.tx_len]);
    try std.testing.expectEqualStrings("FSC-BT1058,QCC5181,V1.4.2", ver);
}

test "BtFscDriver honors clock-based timeout and inter-poll pacing on slow UART" {
    _ = at_util;
    const SlowBt = struct {
        now_us: u64 = 0,
        reply_at_ms: u64 = 20,
        reply: []const u8 = "\r\n+VER=FSC-BT1058,QCC5181,V1.4.2\r\nOK\r\n",
        pos: usize = 0,
        delays: u32 = 0,
        silent: bool = false,

        fn xport(self: *@This()) ByteTransport {
            return .{ .ptr = self, .writeFn = w, .readFn = r, .nowMsFn = nowMs, .delayUsFn = delayUs };
        }
        fn w(_: *anyopaque, data: []const u8) Error!usize {
            return data.len;
        }
        fn r(ptr: *anyopaque, out: []u8) Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.silent or self.now_us / 1000 < self.reply_at_ms or self.pos >= self.reply.len) return 0;
            const n = @min(self.reply.len - self.pos, out.len);
            @memcpy(out[0..n], self.reply[self.pos .. self.pos + n]);
            self.pos += n;
            return n;
        }
        fn nowMs(ptr: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.now_us / 1000;
        }
        fn delayUs(ptr: *anyopaque, us: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.delays += 1;
            self.now_us += us;
        }
    };

    var slow: SlowBt = .{};
    var drv = BtFscDriver.init(slow.xport());
    drv.read_polls = 2;
    drv.timeout_ms = 100;
    drv.poll_delay_us = 1000;
    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("FSC-BT1058,QCC5181,V1.4.2", ver);
    try std.testing.expect(slow.delays >= 20);

    slow.silent = true;
    drv.timeout_ms = 30;
    const before_ms = slow.now_us / 1000;
    try std.testing.expectError(error.Timeout, drv.queryVersion());
    try std.testing.expectEqual(@as(u64, 30), slow.now_us / 1000 - before_ms);
}

test "FSC-BT1058 supports PLIST delete, 48 kHz resampler disable, I2S slave/Hi-Z guard, and role switch" {
    var mock: MockBtUart = .{};
    var drv = BtFscDriver.init(mock.transport());

    try drv.setA2dpResample48k(false);
    try std.testing.expect(!drv.a2dp_resample_48k);
    try drv.setI2sMode(.slave_hiz);
    try std.testing.expectEqual(BtI2sMode.slave_hiz, drv.i2s_mode);
    try drv.setAudioRole(.rx_sink);
    try std.testing.expectEqual(BtAudioRole.rx_sink, drv.audio_role);
    try drv.setI2sMode(.master_rx);
    try std.testing.expectEqual(BtI2sMode.master_rx, drv.i2s_mode);
    // Switching back to TX source forces U405 I2S back to slave/Hi-Z first.
    try drv.setAudioRole(.tx_source);
    try std.testing.expectEqual(BtAudioRole.tx_source, drv.audio_role);
    try std.testing.expectEqual(BtI2sMode.slave_hiz, drv.i2s_mode);

    try drv.deletePaired("00:11:22:33:44:55");
    try std.testing.expectError(error.InvalidArgument, drv.deletePaired("bad-addr"));
}
