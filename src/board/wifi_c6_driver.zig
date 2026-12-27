//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding ESP32-C6 Wi-Fi AT client driver over RA8P1 `SCI0`
//! (`TXD0_B` P603 / `RXD0_B` P602) or any mockable `ByteTransport`.
//!
//! Parses `AT+VER`, `AT+STAT`, `AT+RSSI`, and `AT+SCAN` responses into honest
//! optional telemetry (`?i8`, `?u8`, `?u16`, `?[]const u8`). Unattached,
//! disconnected, or malformed replies leave optional fields `null` with zero
//! fabricated fallback values.

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");

pub const sci_channel: u8 = hal_mmio.sci.esp32_channel;
pub const max_ssid_len: usize = 32;
pub const max_ip_len: usize = 20;
pub const max_fw_ver_len: usize = 48;
pub const max_scan_results: usize = 16;
pub const max_response_bytes: usize = 1024;
pub const max_cmd_bytes: usize = 128;

pub const Error = error{
    NotAttached,
    IoFailed,
    Timeout,
    CommandRejected,
    MalformedResponse,
    ResponseTooLarge,
    InvalidArgument,
};

/// Freestanding zero-heap byte transport (mockable on host, SCI0 on silicon).
pub const ByteTransport = struct {
    ptr: *anyopaque,
    writeFn: *const fn (*anyopaque, data: []const u8) Error!usize,
    readFn: *const fn (*anyopaque, out: []u8) Error!usize,

    pub fn writeAll(self: ByteTransport, data: []const u8) Error!void {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = try self.writeFn(self.ptr, data[sent..]);
            if (n == 0) return error.Timeout;
            sent += n;
        }
    }

    pub fn read(self: ByteTransport, out: []u8) Error!usize {
        return self.readFn(self.ptr, out);
    }
};

/// Direct `hal_mmio` RA8P1 `SCI0` UART helper implementing `ByteTransport`.
pub const Sci0Transport = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8 = sci_channel,
    poll_limit: u32 = 4096,

    pub fn init(mmio: hal_mmio.MmioBus) Sci0Transport {
        return .{ .mmio = mmio, .channel = sci_channel };
    }

    pub fn configure(self: *const Sci0Transport, brr: u8, hw_flow_ctrl: bool) bool {
        return hal_mmio.sci.configureAsyncUart(self.mmio, self.channel, brr, hw_flow_ctrl);
    }

    pub fn transport(self: *Sci0Transport) ByteTransport {
        return .{
            .ptr = self,
            .writeFn = writeImpl,
            .readFn = readImpl,
        };
    }

    fn writeImpl(raw: *anyopaque, data: []const u8) Error!usize {
        const self: *Sci0Transport = @ptrCast(@alignCast(raw));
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
        const self: *Sci0Transport = @ptrCast(@alignCast(raw));
        const base = hal_mmio.sci.base(self.channel) orelse return error.IoFailed;
        var count: usize = 0;
        while (count < out.len and (self.mmio.read32(base + hal_mmio.sci.off_csr) & hal_mmio.sci.csr_rdrf) != 0) : (count += 1) {
            out[count] = @truncate(self.mmio.read32(base + hal_mmio.sci.off_rdr));
        }
        return count;
    }
};

pub const WifiSecurity = enum(u8) {
    unknown = 0,
    open = 1,
    wpa2 = 2,
    wpa3 = 3,

    pub fn parse(raw: []const u8) WifiSecurity {
        const tok = trimQuotesAndSpace(raw);
        if (tok.len == 0) return .unknown;
        if (std.ascii.eqlIgnoreCase(tok, "open") or std.mem.eql(u8, tok, "0")) return .open;
        if (std.ascii.eqlIgnoreCase(tok, "wpa2") or std.ascii.eqlIgnoreCase(tok, "wpa2-psk") or std.mem.eql(u8, tok, "1")) return .wpa2;
        if (std.ascii.eqlIgnoreCase(tok, "wpa3") or std.ascii.eqlIgnoreCase(tok, "wpa3-sae") or std.mem.eql(u8, tok, "2")) return .wpa3;
        return .unknown;
    }
};

/// Single Wi-Fi access point entry parsed from an `AT+SCAN` response line.
pub const ScanEntry = struct {
    ssid_buf: [max_ssid_len]u8 = @splat(0),
    ssid_len: u8 = 0,
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    security: WifiSecurity = .unknown,

    pub fn ssid(self: *const ScanEntry) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn computedSnrDb(self: *const ScanEntry) ?u8 {
        if (self.snr_db) |s| return s;
        return computeSnrDb(self.rssi_dbm, self.noise_floor_dbm);
    }
};

/// Borrowed optional telemetry view matching `SettingsApp` radio telemetry fields.
pub const TelemetryView = struct {
    connected: bool = false,
    ssid: ?[]const u8 = null,
    ip: ?[]const u8 = null,
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    link_rate_mbps: ?u16 = null,
    fw_version: ?[]const u8 = null,
};

/// Owned zero-heap ESP32-C6 Wi-Fi telemetry snapshot.
/// All optional fields default to `null` until parsed from real AT replies.
pub const WifiTelemetry = struct {
    connected: bool = false,
    ssid_buf: [max_ssid_len]u8 = @splat(0),
    ssid_len: u8 = 0,
    ip_buf: [max_ip_len]u8 = @splat(0),
    ip_len: u8 = 0,
    rssi_dbm: ?i8 = null,
    noise_floor_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    channel: ?u8 = null,
    link_rate_mbps: ?u16 = null,
    fw_version_buf: [max_fw_ver_len]u8 = @splat(0),
    fw_version_len: u8 = 0,

    pub fn ssid(self: *const WifiTelemetry) ?[]const u8 {
        if (self.ssid_len == 0) return null;
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn ip(self: *const WifiTelemetry) ?[]const u8 {
        if (self.ip_len == 0) return null;
        return self.ip_buf[0..self.ip_len];
    }

    pub fn fwVersion(self: *const WifiTelemetry) ?[]const u8 {
        if (self.fw_version_len == 0) return null;
        return self.fw_version_buf[0..self.fw_version_len];
    }

    pub fn computedSnrDb(self: *const WifiTelemetry) ?u8 {
        if (self.snr_db) |s| return s;
        return computeSnrDb(self.rssi_dbm, self.noise_floor_dbm);
    }

    pub fn view(self: *const WifiTelemetry) TelemetryView {
        return .{
            .connected = self.connected,
            .ssid = self.ssid(),
            .ip = self.ip(),
            .rssi_dbm = self.rssi_dbm,
            .noise_floor_dbm = self.noise_floor_dbm,
            .snr_db = self.computedSnrDb(),
            .channel = self.channel,
            .link_rate_mbps = self.link_rate_mbps,
            .fw_version = self.fwVersion(),
        };
    }

    pub fn clearLinkState(self: *WifiTelemetry) void {
        self.connected = false;
        self.ssid_len = 0;
        self.ip_len = 0;
        self.rssi_dbm = null;
        self.noise_floor_dbm = null;
        self.snr_db = null;
        self.channel = null;
        self.link_rate_mbps = null;
    }
};

/// Compute SNR in dB (`rssi_dbm - noise_floor_dbm`, clamped to `0..255`).
/// Returns `null` if either measurement is absent.
pub fn computeSnrDb(rssi_dbm: ?i8, noise_floor_dbm: ?i8) ?u8 {
    const r = rssi_dbm orelse return null;
    const nf = noise_floor_dbm orelse return null;
    const diff: i16 = @as(i16, r) - @as(i16, nf);
    return @intCast(std.math.clamp(diff, 0, 255));
}

fn trimQuotesAndSpace(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        s = s[1 .. s.len - 1];
    }
    return s;
}

fn isPlaceholder(tok: []const u8) bool {
    return tok.len == 0 or
        std.mem.eql(u8, tok, "-") or
        std.mem.eql(u8, tok, "--") or
        std.ascii.eqlIgnoreCase(tok, "none") or
        std.ascii.eqlIgnoreCase(tok, "null") or
        std.ascii.eqlIgnoreCase(tok, "na") or
        std.ascii.eqlIgnoreCase(tok, "n/a") or
        std.mem.eql(u8, tok, "0.0.0.0");
}

fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n = @min(src.len, N);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn stripAtPrefix(line: []const u8, prefix: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len <= prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) return null;
    const sep = trimmed[prefix.len];
    if (sep != '=' and sep != ':') return null;
    return std.mem.trim(u8, trimmed[prefix.len + 1 ..], " \t");
}

fn parseOptI8(raw: []const u8) ?i8 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    return std.fmt.parseInt(i8, tok, 10) catch null;
}

fn parseOptU8(raw: []const u8) ?u8 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    return std.fmt.parseInt(u8, tok, 10) catch null;
}

fn parseOptU16(raw: []const u8) ?u16 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    return std.fmt.parseInt(u16, tok, 10) catch null;
}

fn parseConnectedToken(raw: []const u8) ?bool {
    const tok = trimQuotesAndSpace(raw);
    if (tok.len == 0) return null;
    if (std.mem.eql(u8, tok, "1") or
        std.ascii.eqlIgnoreCase(tok, "connected") or
        std.ascii.eqlIgnoreCase(tok, "true") or
        std.ascii.eqlIgnoreCase(tok, "up"))
    {
        return true;
    }
    if (std.mem.eql(u8, tok, "0") or
        std.ascii.eqlIgnoreCase(tok, "disconnected") or
        std.ascii.eqlIgnoreCase(tok, "idle") or
        std.ascii.eqlIgnoreCase(tok, "off") or
        std.ascii.eqlIgnoreCase(tok, "scanning") or
        std.ascii.eqlIgnoreCase(tok, "connecting") or
        std.ascii.eqlIgnoreCase(tok, "faulted") or
        std.ascii.eqlIgnoreCase(tok, "false") or
        std.ascii.eqlIgnoreCase(tok, "down"))
    {
        return false;
    }
    return null;
}

fn hasKeyValuePairs(payload: []const u8) bool {
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (std.mem.indexOfScalar(u8, part, '=') != null) return true;
    }
    return false;
}

/// Parse `+VER=...` / `+VER:...` line into `out.fw_version_buf`.
pub fn parseVerLine(line: []const u8, out: *WifiTelemetry) bool {
    const payload = stripAtPrefix(line, "+VER") orelse return false;
    const clean = trimQuotesAndSpace(payload);
    if (isPlaceholder(clean)) return false;
    out.fw_version_len = copyBounded(max_fw_ver_len, &out.fw_version_buf, clean);
    return true;
}

/// Parse `+STAT=...` / `+STAT:...` into `out` (supports key=value and positional CSV).
/// Positional formats:
/// - `<state>,<ssid>,<ip>,<rssi>,<noise>,<snr>,<ch>,<link_rate_mbps>`
/// - `<state>,<ssid>,<ip>,<rssi>,<noise>,<ch>,<link_rate_mbps>` (auto-derives SNR)
/// - `<state>` (e.g. `0` or `disconnected` -> clears link telemetry cleanly)
pub fn parseStatLine(line: []const u8, out: *WifiTelemetry) bool {
    const payload = stripAtPrefix(line, "+STAT") orelse return false;
    if (payload.len == 0) return false;

    if (hasKeyValuePairs(payload)) {
        var saw_state = false;
        var parsed: WifiTelemetry = .{
            .fw_version_buf = out.fw_version_buf,
            .fw_version_len = out.fw_version_len,
        };
        var it = std.mem.splitScalar(u8, payload, ',');
        while (it.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const k = std.mem.trim(u8, part[0..eq], " \t");
            const v = trimQuotesAndSpace(part[eq + 1 ..]);
            if (std.ascii.eqlIgnoreCase(k, "state") or
                std.ascii.eqlIgnoreCase(k, "connected") or
                std.ascii.eqlIgnoreCase(k, "status"))
            {
                if (parseConnectedToken(v)) |c| {
                    parsed.connected = c;
                    saw_state = true;
                }
            } else if (std.ascii.eqlIgnoreCase(k, "ssid")) {
                if (!isPlaceholder(v)) {
                    parsed.ssid_len = copyBounded(max_ssid_len, &parsed.ssid_buf, v);
                }
            } else if (std.ascii.eqlIgnoreCase(k, "ip") or std.ascii.eqlIgnoreCase(k, "ipv4")) {
                if (!isPlaceholder(v)) {
                    parsed.ip_len = copyBounded(max_ip_len, &parsed.ip_buf, v);
                }
            } else if (std.ascii.eqlIgnoreCase(k, "rssi") or std.ascii.eqlIgnoreCase(k, "rssi_dbm")) {
                parsed.rssi_dbm = parseOptI8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "noise") or
                std.ascii.eqlIgnoreCase(k, "nf") or
                std.ascii.eqlIgnoreCase(k, "noise_floor") or
                std.ascii.eqlIgnoreCase(k, "noise_floor_dbm"))
            {
                parsed.noise_floor_dbm = parseOptI8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "snr") or std.ascii.eqlIgnoreCase(k, "snr_db")) {
                parsed.snr_db = parseOptU8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "ch") or std.ascii.eqlIgnoreCase(k, "channel")) {
                const ch = parseOptU8(v);
                parsed.channel = if (ch != null and ch.? > 0) ch else null;
            } else if (std.ascii.eqlIgnoreCase(k, "rate") or
                std.ascii.eqlIgnoreCase(k, "link_rate") or
                std.ascii.eqlIgnoreCase(k, "link_rate_mbps"))
            {
                const rate = parseOptU16(v);
                parsed.link_rate_mbps = if (rate != null and rate.? > 0) rate else null;
            }
        }
        if (!saw_state) return false;
        if (!parsed.connected) {
            parsed.clearLinkState();
        } else if (parsed.snr_db == null) {
            parsed.snr_db = computeSnrDb(parsed.rssi_dbm, parsed.noise_floor_dbm);
        }
        out.* = parsed;
        return true;
    }

    var fields: [8][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count == 0) return false;

    const conn = parseConnectedToken(fields[0]) orelse return false;
    var parsed: WifiTelemetry = .{
        .connected = conn,
        .fw_version_buf = out.fw_version_buf,
        .fw_version_len = out.fw_version_len,
    };
    if (!conn) {
        out.* = parsed;
        return true;
    }

    if (count >= 2 and !isPlaceholder(fields[1])) {
        parsed.ssid_len = copyBounded(max_ssid_len, &parsed.ssid_buf, fields[1]);
    }
    if (count >= 3 and !isPlaceholder(fields[2])) {
        parsed.ip_len = copyBounded(max_ip_len, &parsed.ip_buf, fields[2]);
    }
    if (count >= 4) parsed.rssi_dbm = parseOptI8(fields[3]);
    if (count >= 5) parsed.noise_floor_dbm = parseOptI8(fields[4]);
    if (count >= 8) {
        parsed.snr_db = parseOptU8(fields[5]);
        const ch = parseOptU8(fields[6]);
        parsed.channel = if (ch != null and ch.? > 0) ch else null;
        const rate = parseOptU16(fields[7]);
        parsed.link_rate_mbps = if (rate != null and rate.? > 0) rate else null;
    } else if (count == 7) {
        // 7-field form: state,ssid,ip,rssi,noise,channel,link_rate_mbps (no explicit snr)
        const ch = parseOptU8(fields[5]);
        parsed.channel = if (ch != null and ch.? > 0) ch else null;
        const rate = parseOptU16(fields[6]);
        parsed.link_rate_mbps = if (rate != null and rate.? > 0) rate else null;
    } else if (count == 6) {
        parsed.snr_db = parseOptU8(fields[5]);
    }
    if (parsed.snr_db == null) {
        parsed.snr_db = computeSnrDb(parsed.rssi_dbm, parsed.noise_floor_dbm);
    }
    out.* = parsed;
    return true;
}

/// Parse `+RSSI=...` / `+RSSI:...` into `out` (key=value or positional CSV).
/// Positional: `<rssi>[,<noise_floor>[,<snr>[,<channel>[,<link_rate_mbps>]]]]`.
pub fn parseRssiLine(line: []const u8, out: *WifiTelemetry) bool {
    const payload = stripAtPrefix(line, "+RSSI") orelse return false;
    if (payload.len == 0) return false;

    if (hasKeyValuePairs(payload)) {
        var matched = false;
        var it = std.mem.splitScalar(u8, payload, ',');
        while (it.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const k = std.mem.trim(u8, part[0..eq], " \t");
            const v = trimQuotesAndSpace(part[eq + 1 ..]);
            if (std.ascii.eqlIgnoreCase(k, "rssi") or std.ascii.eqlIgnoreCase(k, "rssi_dbm")) {
                out.rssi_dbm = parseOptI8(v);
                matched = matched or (out.rssi_dbm != null);
            } else if (std.ascii.eqlIgnoreCase(k, "noise") or
                std.ascii.eqlIgnoreCase(k, "nf") or
                std.ascii.eqlIgnoreCase(k, "noise_floor") or
                std.ascii.eqlIgnoreCase(k, "noise_floor_dbm"))
            {
                out.noise_floor_dbm = parseOptI8(v);
                matched = matched or (out.noise_floor_dbm != null);
            } else if (std.ascii.eqlIgnoreCase(k, "snr") or std.ascii.eqlIgnoreCase(k, "snr_db")) {
                out.snr_db = parseOptU8(v);
                matched = matched or (out.snr_db != null);
            } else if (std.ascii.eqlIgnoreCase(k, "ch") or std.ascii.eqlIgnoreCase(k, "channel")) {
                const ch = parseOptU8(v);
                out.channel = if (ch != null and ch.? > 0) ch else null;
            } else if (std.ascii.eqlIgnoreCase(k, "rate") or
                std.ascii.eqlIgnoreCase(k, "link_rate") or
                std.ascii.eqlIgnoreCase(k, "link_rate_mbps"))
            {
                const rate = parseOptU16(v);
                out.link_rate_mbps = if (rate != null and rate.? > 0) rate else null;
            }
        }
        if (matched and out.snr_db == null) {
            out.snr_db = computeSnrDb(out.rssi_dbm, out.noise_floor_dbm);
        }
        return matched;
    }

    var fields: [5][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count == 0) return false;
    if (count == 1 and isPlaceholder(fields[0])) {
        out.rssi_dbm = null;
        out.noise_floor_dbm = null;
        out.snr_db = null;
        out.channel = null;
        out.link_rate_mbps = null;
        return true;
    }
    const rssi = parseOptI8(fields[0]) orelse return false;
    out.rssi_dbm = rssi;
    if (count >= 2) out.noise_floor_dbm = parseOptI8(fields[1]);
    if (count >= 3) out.snr_db = parseOptU8(fields[2]);
    if (count >= 4) {
        const ch = parseOptU8(fields[3]);
        out.channel = if (ch != null and ch.? > 0) ch else null;
    }
    if (count >= 5) {
        const rate = parseOptU16(fields[4]);
        out.link_rate_mbps = if (rate != null and rate.? > 0) rate else null;
    }
    if (out.snr_db == null) {
        out.snr_db = computeSnrDb(out.rssi_dbm, out.noise_floor_dbm);
    }
    return true;
}

/// Parse one `+SCAN=...` / `+SCAN:...` line into a `ScanEntry`.
/// Supports key=value OR positional:
/// - `<ssid>,<rssi>,<noise>,<snr>,<channel>,<security>`
/// - `<ssid>,<rssi>,<channel>,<security>`
pub fn parseScanLine(line: []const u8) ?ScanEntry {
    const payload = stripAtPrefix(line, "+SCAN") orelse return null;
    if (payload.len == 0) return null;

    var entry: ScanEntry = .{};
    if (hasKeyValuePairs(payload)) {
        var it = std.mem.splitScalar(u8, payload, ',');
        while (it.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const k = std.mem.trim(u8, part[0..eq], " \t");
            const v = trimQuotesAndSpace(part[eq + 1 ..]);
            if (std.ascii.eqlIgnoreCase(k, "ssid")) {
                if (!isPlaceholder(v)) entry.ssid_len = copyBounded(max_ssid_len, &entry.ssid_buf, v);
            } else if (std.ascii.eqlIgnoreCase(k, "rssi") or std.ascii.eqlIgnoreCase(k, "rssi_dbm")) {
                entry.rssi_dbm = parseOptI8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "noise") or
                std.ascii.eqlIgnoreCase(k, "nf") or
                std.ascii.eqlIgnoreCase(k, "noise_floor") or
                std.ascii.eqlIgnoreCase(k, "noise_floor_dbm"))
            {
                entry.noise_floor_dbm = parseOptI8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "snr") or std.ascii.eqlIgnoreCase(k, "snr_db")) {
                entry.snr_db = parseOptU8(v);
            } else if (std.ascii.eqlIgnoreCase(k, "ch") or std.ascii.eqlIgnoreCase(k, "channel")) {
                const ch = parseOptU8(v);
                entry.channel = if (ch != null and ch.? > 0) ch else null;
            } else if (std.ascii.eqlIgnoreCase(k, "auth") or
                std.ascii.eqlIgnoreCase(k, "sec") or
                std.ascii.eqlIgnoreCase(k, "security"))
            {
                entry.security = WifiSecurity.parse(v);
            }
        }
        if (entry.ssid_len == 0) return null;
        if (entry.snr_db == null) entry.snr_db = computeSnrDb(entry.rssi_dbm, entry.noise_floor_dbm);
        return entry;
    }

    var fields: [7][]const u8 = @splat("");
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, payload, ',');
    while (it.next()) |part| {
        if (count >= fields.len) break;
        fields[count] = trimQuotesAndSpace(part);
        count += 1;
    }
    if (count < 2) return null;

    // Optional leading numeric index if `fields[0]` is digits and `fields[1]` is SSID.
    var off: usize = 0;
    if (count >= 5 and parseOptU8(fields[0]) != null and parseOptI8(fields[1]) == null) {
        off = 1;
    }
    const rem = count - off;
    if (rem < 2 or isPlaceholder(fields[off])) return null;

    entry.ssid_len = copyBounded(max_ssid_len, &entry.ssid_buf, fields[off]);
    entry.rssi_dbm = parseOptI8(fields[off + 1]);
    if (rem >= 6) {
        entry.noise_floor_dbm = parseOptI8(fields[off + 2]);
        entry.snr_db = parseOptU8(fields[off + 3]);
        const ch = parseOptU8(fields[off + 4]);
        entry.channel = if (ch != null and ch.? > 0) ch else null;
        entry.security = WifiSecurity.parse(fields[off + 5]);
    } else if (rem == 5) {
        entry.noise_floor_dbm = parseOptI8(fields[off + 2]);
        const ch = parseOptU8(fields[off + 3]);
        entry.channel = if (ch != null and ch.? > 0) ch else null;
        entry.security = WifiSecurity.parse(fields[off + 4]);
    } else if (rem == 4) {
        const ch = parseOptU8(fields[off + 2]);
        entry.channel = if (ch != null and ch.? > 0) ch else null;
        entry.security = WifiSecurity.parse(fields[off + 3]);
    } else if (rem == 3) {
        const ch = parseOptU8(fields[off + 2]);
        entry.channel = if (ch != null and ch.? > 0) ch else null;
    }
    if (entry.snr_db == null) {
        entry.snr_db = computeSnrDb(entry.rssi_dbm, entry.noise_floor_dbm);
    }
    return entry;
}

/// Parse `+JOIN=OK,<ssid>,<ipv4>` (from `parts/esp32_c6.zig`) into `out`.
/// Clears stale RF metrics from any prior AP so no stale RSSI/SNR values linger.
pub fn parseJoinLine(line: []const u8, out: *WifiTelemetry) bool {
    const payload = stripAtPrefix(line, "+JOIN") orelse return false;
    if (payload.len == 0) return false;
    var it = std.mem.splitScalar(u8, payload, ',');
    const status = trimQuotesAndSpace(it.next() orelse return false);
    if (!std.ascii.eqlIgnoreCase(status, "OK")) return false;
    const ssid_tok = trimQuotesAndSpace(it.next() orelse "");
    const ip_tok = trimQuotesAndSpace(it.next() orelse "");
    out.clearLinkState();
    out.connected = true;
    if (!isPlaceholder(ssid_tok)) {
        out.ssid_len = copyBounded(max_ssid_len, &out.ssid_buf, ssid_tok);
    }
    if (!isPlaceholder(ip_tok)) {
        out.ip_len = copyBounded(max_ip_len, &out.ip_buf, ip_tok);
    }
    return true;
}

/// Zero-heap freestanding ESP32-C6 AT client driver.
pub const WifiC6Driver = struct {
    transport: ?ByteTransport = null,
    read_polls: u32 = 64,
    rx_buf: [max_response_bytes]u8 = @splat(0),
    telemetry: WifiTelemetry = .{},

    pub fn init(transport: ?ByteTransport) WifiC6Driver {
        return .{ .transport = transport };
    }

    pub fn attach(self: *WifiC6Driver, transport: ?ByteTransport) void {
        self.transport = transport;
        if (transport == null) {
            self.telemetry = .{};
        }
    }

    /// Send an AT command and read reply lines until `OK` or `ERROR`.
    pub fn exchangeCommand(self: *WifiC6Driver, cmd: []const u8) Error![]const u8 {
        const xport = self.transport orelse return error.NotAttached;
        if (cmd.len == 0 or cmd.len + 2 > max_cmd_bytes) return error.InvalidArgument;

        var tx_buf: [max_cmd_bytes]u8 = undefined;
        @memcpy(tx_buf[0..cmd.len], cmd);
        var tx_len = cmd.len;
        if (!std.mem.endsWith(u8, cmd, "\n")) {
            tx_buf[tx_len] = '\r';
            tx_buf[tx_len + 1] = '\n';
            tx_len += 2;
        }
        try xport.writeAll(tx_buf[0..tx_len]);

        var rx_len: usize = 0;
        var idle_polls: u32 = 0;
        while (idle_polls < self.read_polls) {
            if (rx_len >= self.rx_buf.len) return error.ResponseTooLarge;
            const n = try xport.read(self.rx_buf[rx_len..]);
            if (n == 0) {
                idle_polls += 1;
                continue;
            }
            idle_polls = 0;
            rx_len += n;
            const slice = self.rx_buf[0..rx_len];
            if (findTerminalStatus(slice)) |is_ok| {
                if (!is_ok) return error.CommandRejected;
                return slice;
            }
        }
        return error.Timeout;
    }

    /// Query `AT+VER` and populate `telemetry.fwVersion()`.
    pub fn queryVersion(self: *WifiC6Driver) Error![]const u8 {
        const resp = try self.exchangeCommand("AT+VER");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseVerLine(line, &self.telemetry)) {
                return self.telemetry.fwVersion() orelse error.MalformedResponse;
            }
        }
        return error.MalformedResponse;
    }

    /// Query `AT+STAT` (and optional `AT+RSSI` if connected without RSSI) into `WifiTelemetry`.
    pub fn queryStatus(self: *WifiC6Driver) Error!WifiTelemetry {
        const resp = try self.exchangeCommand("AT+STAT");
        var parsed_any = false;
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseStatLine(line, &self.telemetry)) parsed_any = true;
            if (parseRssiLine(line, &self.telemetry)) parsed_any = true;
        }
        if (!parsed_any) return error.MalformedResponse;
        if (self.telemetry.connected and self.telemetry.rssi_dbm == null) {
            _ = self.queryRssi() catch {};
        }
        return self.telemetry;
    }

    /// Query `AT+RSSI` and merge live RF signal fields into `telemetry`.
    pub fn queryRssi(self: *WifiC6Driver) Error!WifiTelemetry {
        const resp = try self.exchangeCommand("AT+RSSI");
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseRssiLine(line, &self.telemetry)) return self.telemetry;
        }
        return error.MalformedResponse;
    }

    /// Query `AT+SCAN` and fill `out` with parsed APs.
    pub fn scan(self: *WifiC6Driver, out: []ScanEntry) Error!usize {
        const resp = try self.exchangeCommand("AT+SCAN");
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (count >= out.len) break;
            if (parseScanLine(line)) |entry| {
                out[count] = entry;
                count += 1;
            }
        }
        return count;
    }

    /// Issue `AT+JOIN=<ssid>,<passphrase>` (or `AT+JOIN=<ssid>` for open APs).
    /// Updates `telemetry` from `+JOIN=OK,<ssid>,<ipv4>` when present, without
    /// fabricating RF metrics.
    pub fn join(self: *WifiC6Driver, ssid_str: []const u8, passphrase: []const u8) Error!void {
        if (ssid_str.len == 0 or ssid_str.len > max_ssid_len) return error.InvalidArgument;
        if (hasControlChars(ssid_str) or std.mem.indexOfScalar(u8, ssid_str, ',') != null or hasControlChars(passphrase)) {
            return error.InvalidArgument;
        }
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const cmd = if (passphrase.len == 0)
            std.fmt.bufPrint(&cmd_buf, "AT+JOIN={s}", .{ssid_str}) catch return error.InvalidArgument
        else
            std.fmt.bufPrint(&cmd_buf, "AT+JOIN={s},{s}", .{ ssid_str, passphrase }) catch return error.InvalidArgument;
        const resp = try self.exchangeCommand(cmd);
        var lines = std.mem.splitScalar(u8, resp, '\n');
        while (lines.next()) |line| {
            if (parseJoinLine(line, &self.telemetry)) break;
        }
    }

    /// Issue `AT+LEAVE` and clear cached link state.
    pub fn leave(self: *WifiC6Driver) Error!void {
        _ = try self.exchangeCommand("AT+LEAVE");
        self.telemetry.clearLinkState();
    }

    /// Non-throwing telemetry poller for UI/runtime loops.
    /// Returns clean all-`null`/disconnected `WifiTelemetry` whenever hardware is
    /// unattached or unresponsive (never returns fabricated fallback values).
    pub fn pollTelemetry(self: *WifiC6Driver) WifiTelemetry {
        if (self.transport == null) {
            self.telemetry = .{};
            return self.telemetry;
        }
        if (self.telemetry.fw_version_len == 0) {
            _ = self.queryVersion() catch {};
        }
        return self.queryStatus() catch blk: {
            self.telemetry.clearLinkState();
            break :blk self.telemetry;
        };
    }
};

fn hasControlChars(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7F) return true;
    }
    return false;
}

fn findTerminalStatus(buf: []const u8) ?bool {
    var it = std.mem.splitScalar(u8, buf, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.eql(u8, line, "OK")) return true;
        if (std.mem.eql(u8, line, "ERROR")) return false;
    }
    return null;
}

const MockEsp32Uart = struct {
    connected: bool = true,
    ssid: []const u8 = "RA8-Lab-5G",
    ip: []const u8 = "192.0.2.42",
    rssi_dbm: i8 = -54,
    noise_floor_dbm: i8 = -92,
    channel: u8 = 36,
    link_rate_mbps: u16 = 866,
    malformed_reply: ?[]const u8 = null,
    silent: bool = false,
    use_kv_format: bool = false,

    cmd_buf: [128]u8 = @splat(0),
    cmd_len: usize = 0,
    reply_buf: [512]u8 = @splat(0),
    reply_len: usize = 0,
    reply_pos: usize = 0,

    fn transport(self: *MockEsp32Uart) ByteTransport {
        return .{ .ptr = self, .writeFn = writeFn, .readFn = readFn };
    }

    fn writeFn(ptr: *anyopaque, data: []const u8) Error!usize {
        const self: *MockEsp32Uart = @ptrCast(@alignCast(ptr));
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
        const self: *MockEsp32Uart = @ptrCast(@alignCast(ptr));
        if (self.silent or self.reply_pos >= self.reply_len) return 0;
        const avail = self.reply_len - self.reply_pos;
        const n = @min(avail, out.len);
        @memcpy(out[0..n], self.reply_buf[self.reply_pos .. self.reply_pos + n]);
        self.reply_pos += n;
        return n;
    }

    fn setReply(self: *MockEsp32Uart, s: []const u8) void {
        const n = @min(s.len, self.reply_buf.len);
        @memcpy(self.reply_buf[0..n], s[0..n]);
        self.reply_len = n;
        self.reply_pos = 0;
    }

    fn handleCmd(self: *MockEsp32Uart, cmd: []const u8) void {
        if (self.malformed_reply) |m| {
            self.setReply(m);
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+VER")) {
            self.setReply("\r\n+VER=ESP32-C6,V1.2.0\r\nOK\r\n");
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+STAT")) {
            if (!self.connected) {
                self.setReply("\r\n+STAT=DISCONNECTED\r\nOK\r\n");
                return;
            }
            const snr: u8 = computeSnrDb(self.rssi_dbm, self.noise_floor_dbm) orelse 0;
            const formatted = if (self.use_kv_format)
                std.fmt.bufPrint(
                    &self.reply_buf,
                    "\r\n+STAT:state=connected,ssid={s},ip={s},rssi={d},noise={d},ch={d},rate={d}\r\nOK\r\n",
                    .{ self.ssid, self.ip, self.rssi_dbm, self.noise_floor_dbm, self.channel, self.link_rate_mbps },
                ) catch "\r\nERROR\r\n"
            else
                std.fmt.bufPrint(
                    &self.reply_buf,
                    "\r\n+STAT=CONNECTED,{s},{s},{d},{d},{d},{d},{d}\r\nOK\r\n",
                    .{ self.ssid, self.ip, self.rssi_dbm, self.noise_floor_dbm, snr, self.channel, self.link_rate_mbps },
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
            const snr: u8 = computeSnrDb(self.rssi_dbm, self.noise_floor_dbm) orelse 0;
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+RSSI={d},{d},{d},{d},{d}\r\nOK\r\n",
                .{ self.rssi_dbm, self.noise_floor_dbm, snr, self.channel, self.link_rate_mbps },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+SCAN")) {
            self.setReply(
                "\r\n+SCAN=RA8-Lab-5G,-48,-92,44,36,WPA3\r\n" ++
                    "+SCAN=Library-WiFi,-63,-91,28,6,WPA2\r\n" ++
                    "+SCAN=Cafe-Guest,-74,-92,18,1,OPEN\r\n" ++
                    "OK\r\n",
            );
            return;
        }
        if (std.mem.startsWith(u8, cmd, "AT+JOIN=")) {
            const arg = cmd["AT+JOIN=".len..];
            const comma = std.mem.indexOfScalar(u8, arg, ',');
            const target_ssid = if (comma) |idx| arg[0..idx] else arg;
            const pass = if (comma) |idx| arg[idx + 1 ..] else "";
            if (!std.mem.eql(u8, target_ssid, "Cafe-Guest") and pass.len < 8) {
                self.setReply("\r\n+ERR=AuthFailed\r\nERROR\r\n");
                return;
            }
            self.connected = true;
            self.ssid = target_ssid;
            const formatted = std.fmt.bufPrint(
                &self.reply_buf,
                "\r\n+JOIN=OK,{s},{s}\r\nOK\r\n",
                .{ target_ssid, self.ip },
            ) catch "\r\nERROR\r\n";
            self.reply_len = formatted.len;
            self.reply_pos = 0;
            return;
        }
        if (std.mem.eql(u8, cmd, "AT+LEAVE")) {
            self.connected = false;
            self.setReply("\r\n+LEAVE=OK\r\nOK\r\n");
            return;
        }
        self.setReply("\r\nERROR\r\n");
    }
};

test "ESP32-C6 AT exchange parses VER, STAT (CSV and KV), RSSI, SCAN, and computes SNR" {
    var mock: MockEsp32Uart = .{};
    var drv = WifiC6Driver.init(mock.transport());

    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("ESP32-C6,V1.2.0", ver);

    const st_csv = try drv.queryStatus();
    const v1 = st_csv.view();
    try std.testing.expect(v1.connected);
    try std.testing.expectEqualStrings("RA8-Lab-5G", v1.ssid.?);
    try std.testing.expectEqualStrings("192.0.2.42", v1.ip.?);
    try std.testing.expectEqual(@as(?i8, -54), v1.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, -92), v1.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, 38), v1.snr_db);
    try std.testing.expectEqual(@as(?u8, 36), v1.channel);
    try std.testing.expectEqual(@as(?u16, 866), v1.link_rate_mbps);
    try std.testing.expectEqualStrings("ESP32-C6,V1.2.0", v1.fw_version.?);

    // Key=value AT format parses identically and derives SNR when omitted.
    mock.use_kv_format = true;
    mock.rssi_dbm = -60;
    mock.noise_floor_dbm = -95;
    mock.channel = 149;
    mock.link_rate_mbps = 1200;
    const st_kv = try drv.queryStatus();
    try std.testing.expectEqual(@as(?i8, -60), st_kv.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, 35), st_kv.computedSnrDb());
    try std.testing.expectEqual(@as(?u8, 149), st_kv.channel);
    try std.testing.expectEqual(@as(?u16, 1200), st_kv.link_rate_mbps);

    // AT+RSSI parses live 5-field response cleanly.
    const rssi_live = try drv.queryRssi();
    try std.testing.expectEqual(@as(?i8, -60), rssi_live.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, -95), rssi_live.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, 35), rssi_live.snr_db);

    // AT+SCAN parses exact parts/esp32_c6.zig format cleanly.
    var aps: [4]ScanEntry = @splat(.{});
    const ap_count = try drv.scan(&aps);
    try std.testing.expectEqual(@as(usize, 3), ap_count);
    try std.testing.expectEqualStrings("RA8-Lab-5G", aps[0].ssid());
    try std.testing.expectEqual(@as(?u8, 44), aps[0].computedSnrDb());
    try std.testing.expectEqual(WifiSecurity.wpa3, aps[0].security);
    try std.testing.expectEqualStrings("Library-WiFi", aps[1].ssid());
    try std.testing.expectEqual(@as(?u8, 28), aps[1].computedSnrDb());
    try std.testing.expectEqual(WifiSecurity.wpa2, aps[1].security);
    try std.testing.expectEqualStrings("Cafe-Guest", aps[2].ssid());
    try std.testing.expectEqual(WifiSecurity.open, aps[2].security);

    // Open AP join sends AT+JOIN=<ssid> cleanly and updates SSID/IP without fabricating RF metrics.
    try drv.join("Cafe-Guest", "");
    try std.testing.expect(drv.telemetry.connected);
    try std.testing.expectEqualStrings("Cafe-Guest", drv.telemetry.ssid().?);
    try std.testing.expectEqualStrings("192.0.2.42", drv.telemetry.ip().?);
    try std.testing.expectEqual(@as(?i8, null), drv.telemetry.rssi_dbm);

    // WPA join with short passphrase is rejected honestly (+ERR=AuthFailed / ERROR).
    try std.testing.expectError(error.CommandRejected, drv.join("RA8-Lab-5G", "short"));
    // Valid WPA passphrase joins cleanly (and permits commas inside passphrase).
    try drv.join("RA8-Lab-5G", "pass,word123");
    try std.testing.expectEqualStrings("RA8-Lab-5G", drv.telemetry.ssid().?);
    try std.testing.expectError(error.InvalidArgument, drv.join("Bad,SSID", "password123"));
}

test "disconnected, unattached, and malformed Wi-Fi replies return honest nulls with zero fallbacks" {
    // Unattached hardware returns all-null telemetry and NotAttached on commands.
    var drv = WifiC6Driver.init(null);
    try std.testing.expectError(error.NotAttached, drv.queryStatus());
    const unattached = drv.pollTelemetry().view();
    try std.testing.expect(!unattached.connected);
    try std.testing.expectEqual(@as(?[]const u8, null), unattached.ssid);
    try std.testing.expectEqual(@as(?i8, null), unattached.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), unattached.snr_db);
    try std.testing.expectEqual(@as(?[]const u8, null), unattached.fw_version);

    // Disconnected radio clears all stale link fields cleanly.
    var mock: MockEsp32Uart = .{ .connected = true };
    drv.attach(mock.transport());
    _ = try drv.queryStatus();
    try drv.leave();
    const disc = (try drv.queryStatus()).view();
    try std.testing.expect(!disc.connected);
    try std.testing.expectEqual(@as(?[]const u8, null), disc.ssid);
    try std.testing.expectEqual(@as(?[]const u8, null), disc.ip);
    try std.testing.expectEqual(@as(?i8, null), disc.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), disc.snr_db);
    try std.testing.expectEqual(@as(?u8, null), disc.channel);
    try std.testing.expectEqual(@as(?u16, null), disc.link_rate_mbps);

    // Disconnected AT+RSSI (+RSSI=NONE) keeps all RF fields null cleanly.
    const disc_rssi = (try drv.queryRssi()).view();
    try std.testing.expectEqual(@as(?i8, null), disc_rssi.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), disc_rssi.snr_db);

    // Malformed reply resilience and timeout handling.
    mock.malformed_reply = "\r\n+STAT=GARBAGE_NO_STATE\r\nOK\r\n";
    try std.testing.expectError(error.MalformedResponse, drv.queryStatus());
    mock.malformed_reply = "\r\n+RSSI=not_a_number\r\nOK\r\n";
    try std.testing.expectError(error.MalformedResponse, drv.queryRssi());
    mock.malformed_reply = "\r\nERROR\r\n";
    try std.testing.expectError(error.CommandRejected, drv.queryVersion());

    mock.malformed_reply = null;
    mock.silent = true;
    drv.read_polls = 4;
    try std.testing.expectError(error.Timeout, drv.queryStatus());

    // Control-char injection rejected before hitting transport.
    try std.testing.expectError(error.InvalidArgument, drv.join("Bad\r\nSSID", "password123"));
}

test "SNR calculation clamps negative differences to 0 and preserves nulls" {
    try std.testing.expectEqual(@as(?u8, 38), computeSnrDb(-54, -92));
    try std.testing.expectEqual(@as(?u8, 0), computeSnrDb(-95, -90));
    try std.testing.expectEqual(@as(?u8, null), computeSnrDb(-54, null));
    try std.testing.expectEqual(@as(?u8, null), computeSnrDb(null, -92));
    try std.testing.expectEqual(@as(?u8, null), computeSnrDb(null, null));
}

test "Sci0Transport drives RA8P1 SCI0 MMIO registers cleanly" {
    const MockSci0 = struct {
        tx: [16]u8 = @splat(0),
        tx_len: usize = 0,
        rx: []const u8 = "\r\nOK\r\n",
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

    var hw: MockSci0 = .{};
    var sci0 = Sci0Transport.init(hw.bus());
    try std.testing.expect(sci0.configure(25, false));
    var drv = WifiC6Driver.init(sci0.transport());
    const resp = try drv.exchangeCommand("AT");
    try std.testing.expectEqualStrings("AT\r\n", hw.tx[0..hw.tx_len]);
    try std.testing.expect(std.mem.indexOf(u8, resp, "OK") != null);
}
