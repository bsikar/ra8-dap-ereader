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
const builtin = @import("builtin");
const gpio = @import("gpio.zig");
const at_util = @import("at_util.zig");
const hal_mmio = @import("hal_mmio.zig");
pub const radio_backoff = @import("radio_backoff.zig");
const copyBounded = at_util.copyBounded;
const stripAtPrefix = at_util.stripAtPrefix;
const mcu = @import("mcu.zig");

pub const sci_channel: u8 = hal_mmio.sci.esp32_channel;
pub const max_2g4_channel: u8 = 14;
pub const sdio_strap_hold_ms: u32 = 3;
pub const power_rail_settle_ms: u32 = 5;
pub const uart_rts_port: mcu.PortId = mcu.PortId.init(0x6, 4); // P604 RADIO_UART_RTS -> ESP32-C6 IO4 strap
pub const max_ssid_len: usize = 32;
pub const max_ip_len: usize = 20;
pub const max_fw_ver_len: usize = 48;
pub const max_scan_results: usize = 16;
pub const max_response_bytes: usize = 1024;
pub const max_cmd_bytes: usize = at_util.max_cmd_bytes;
pub const Error = at_util.Error;
/// Freestanding zero-heap byte transport (mockable on host, SCI0 on silicon).
pub const ByteTransport = at_util.ByteTransport;

/// Direct `hal_mmio` RA8P1 `SCI0` UART helper implementing `ByteTransport`.
pub const Sci0Transport = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8 = sci_channel,
    poll_limit: u32 = 4096,
    clock_ctx: ?*anyopaque = null,
    now_ms_fn: ?*const fn (?*anyopaque) u64 = null,
    delay_us_fn: ?*const fn (?*anyopaque, us: u32) void = null,

    pub fn init(mmio: hal_mmio.MmioBus) Sci0Transport {
        return .{ .mmio = mmio, .channel = sci_channel };
    }

    pub fn configure(self: *const Sci0Transport, brr: u8, hw_flow_ctrl: bool) bool {
        return hal_mmio.sci.configureAsyncUart(self.mmio, self.channel, brr, hw_flow_ctrl);
    }

    pub fn transport(self: *Sci0Transport) ByteTransport {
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
        const self: *Sci0Transport = @ptrCast(@alignCast(raw));
        return self.now_ms_fn.?(self.clock_ctx);
    }

    fn delayUsImpl(raw: *anyopaque, us: u32) void {
        const self: *Sci0Transport = @ptrCast(@alignCast(raw));
        self.delay_us_fn.?(self.clock_ctx, us);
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

/// ESP32-C6 is strictly 2.4 GHz (IEEE 802.11ax 20 MHz, channels 1..14, <= 143.4 Mbps).
pub fn isValid2g4Channel(channel: u8) bool {
    return channel >= 1 and channel <= max_2g4_channel;
}

pub const BootMode = enum(u1) {
    normal = 0,
    download = 1,
};

fn drivePortPin(mmio: hal_mmio.MmioBus, p: mcu.PortId, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    mmio.write32(hal_mmio.port_io.pcntr3Addr(p.bank), if (high) bit else (bit << 16));
    const pcntr1_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1_addr);
    if ((cur & bit) == 0) {
        const podr_bit: u32 = bit << 16;
        const next = if (high) (cur | bit | podr_bit) else ((cur | bit) & ~podr_bit);
        mmio.write32(pcntr1_addr, next);
    }
}

fn writePfsDualUnlock(mmio: hal_mmio.MmioBus, p: mcu.PortId, pfs_val: u32) void {
    mmio.write8(hal_mmio.port_io.pwpr_addr, 0);
    mmio.write8(hal_mmio.port_io.pwpr_addr, hal_mmio.port_io.pwpr_pfswe);
    mmio.write8(hal_mmio.port_io.pwprs_addr, 0);
    mmio.write8(hal_mmio.port_io.pwprs_addr, hal_mmio.port_io.pwpr_pfswe);
    mmio.write32(hal_mmio.port_io.pfsAddr(p), pfs_val);
    mmio.write8(hal_mmio.port_io.pwpr_addr, 0);
    mmio.write8(hal_mmio.port_io.pwpr_addr, hal_mmio.port_io.pwpr_b0wi);
    mmio.write8(hal_mmio.port_io.pwprs_addr, 0);
    mmio.write8(hal_mmio.port_io.pwprs_addr, hal_mmio.port_io.pwpr_b0wi);
}

/// Power on `ESP32-C6-WROOM-1-N8` driving `WIFI_PWR_EN` (P707), `RADIO_RESET_REQ_N` (P706),
/// and `RADIO_BOOT` (P601) while holding `RADIO_UART_RTS` (P604 / IO4) LOW for `>= 3 ms`
/// across the `C6_EN` rising edge so `{IO4, IO5} = 00` latches the SDIO strap.
pub fn powerOnSequence(
    mmio: hal_mmio.MmioBus,
    delay_ctx: *anyopaque,
    delay_ms_fn: *const fn (*anyopaque, u32) void,
    mode: BootMode,
) void {
    // 1. Keep C6_EN low via RADIO_RESET_REQ_N=0, set RADIO_BOOT, and force P604 GPIO_OUT LOW.
    drivePortPin(mmio, gpio.radio.reset_req_n.port, false);
    drivePortPin(mmio, gpio.radio.boot.port, mode == .normal);
    // Temporarily switch P604 to GPIO_OUT (PMR=0, PDR=1, PODR=0) for SDIO strapping.
    writePfsDualUnlock(mmio, uart_rts_port, 0x0000_0404);
    drivePortPin(mmio, uart_rts_port, false);
    mmio.barrier();

    // 2. Enable +3V3_RADIO load switch (U310) and wait for rail ramp + strap setup.
    drivePortPin(mmio, gpio.radio.wifi_pwr_en.port, true);
    mmio.barrier();
    delay_ms_fn(delay_ctx, power_rail_settle_ms);

    // 3. Release C6_EN rising edge while holding RADIO_UART_RTS (P604) LOW >= 3 ms across edge.
    delay_ms_fn(delay_ctx, sdio_strap_hold_ms);
    drivePortPin(mmio, gpio.radio.reset_req_n.port, true);
    mmio.barrier();
    delay_ms_fn(delay_ctx, sdio_strap_hold_ms);

    // 4. Restore P604 to SCI0_B CTS_RTS0_B (PMR=1, PSEL=0x04, DSCR=medium).
    writePfsDualUnlock(mmio, uart_rts_port, (0x04 << 24) | (1 << 16) | (1 << 10));
    mmio.barrier();
}

/// Cleanly power down `ESP32-C6` with all control lines LOW to prevent back-powering.
pub fn powerOffSequence(mmio: hal_mmio.MmioBus) void {
    drivePortPin(mmio, gpio.radio.reset_req_n.port, false);
    drivePortPin(mmio, uart_rts_port, false);
    drivePortPin(mmio, gpio.radio.boot.port, false);
    drivePortPin(mmio, gpio.radio.wifi_pwr_en.port, false);
    mmio.barrier();
}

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

/// Detect asynchronous ESP-AT Wi-Fi disconnect URCs (`WIFI DISCONNECT`, `+STAT=0`, `+STAT=DISCONNECTED`).
pub fn isDisconnectUrcLine(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "WIFI DISCONNECT") or
        std.ascii.eqlIgnoreCase(trimmed, "+STAT=0") or
        std.ascii.eqlIgnoreCase(trimmed, "+STAT=DISCONNECTED");
}

pub const max_passphrase_len: usize = 64;

/// Zero-heap freestanding ESP32-C6 AT client driver.
pub const WifiC6Driver = struct {
    transport: ?ByteTransport = null,
    read_polls: u32 = at_util.default_read_polls,
    timeout_ms: u32 = at_util.default_timeout_ms,
    poll_delay_us: u32 = at_util.default_poll_delay_us,
    rx_buf: [max_response_bytes]u8 = @splat(0),
    telemetry: WifiTelemetry = .{},
    poll_pacer: radio_backoff.PollPacer = .{},
    reconnect: radio_backoff.ReconnectBackoff = .{},
    was_connected: bool = false,
    last_activity_ms: u64 = 0,
    saved_ssid_buf: [max_ssid_len]u8 = @splat(0),
    saved_ssid_len: u8 = 0,
    saved_pass_buf: [max_passphrase_len]u8 = @splat(0),
    saved_pass_len: u8 = 0,

    pub fn init(transport: ?ByteTransport) WifiC6Driver {
        return .{ .transport = transport };
    }

    pub fn attach(self: *WifiC6Driver, transport: ?ByteTransport) void {
        self.transport = transport;
        if (transport == null) {
            self.telemetry = .{};
        }
    }

    pub fn saveCredentials(self: *WifiC6Driver, ssid_str: []const u8, passphrase: []const u8) void {
        if (@intFromPtr(ssid_str.ptr) != @intFromPtr(&self.saved_ssid_buf[0])) {
            self.saved_ssid_len = copyBounded(max_ssid_len, &self.saved_ssid_buf, ssid_str);
        }
        if (@intFromPtr(passphrase.ptr) != @intFromPtr(&self.saved_pass_buf[0])) {
            @memset(&self.saved_pass_buf, 0);
            self.saved_pass_len = copyBounded(max_passphrase_len, &self.saved_pass_buf, passphrase);
        }
    }

    pub fn clearSavedCredentials(self: *WifiC6Driver) void {
        self.saved_ssid_len = 0;
        @memset(&self.saved_pass_buf, 0);
        self.saved_pass_len = 0;
        self.reconnect.reset();
    }

    pub fn savedSsid(self: *const WifiC6Driver) ?[]const u8 {
        if (self.saved_ssid_len == 0) return null;
        return self.saved_ssid_buf[0..self.saved_ssid_len];
    }

    pub fn idleSinceMs(self: *const WifiC6Driver, now_ms: u64) u64 {
        if (self.last_activity_ms == 0) return 0;
        return now_ms -| self.last_activity_ms;
    }

    /// Bounded background status poll (<= 5 ms slice) so periodic polling never starves audio.
    pub fn pollTelemetryBounded(self: *WifiC6Driver) WifiTelemetry {
        const saved_polls = self.read_polls;
        const saved_timeout = self.timeout_ms;
        const saved_delay = self.poll_delay_us;
        self.read_polls = @min(saved_polls, radio_backoff.background_poll_read_polls);
        self.timeout_ms = @min(saved_timeout, radio_backoff.background_poll_timeout_ms);
        self.poll_delay_us = @min(saved_delay, radio_backoff.background_poll_delay_us);
        defer {
            self.read_polls = saved_polls;
            self.timeout_ms = saved_timeout;
            self.poll_delay_us = saved_delay;
        }
        return self.pollTelemetry();
    }

    /// Attempt bounded exponential auto-reconnect to the last saved AP when due.
    pub fn tryAutoReconnect(self: *WifiC6Driver, now_ms: u64) bool {
        if (self.telemetry.connected or self.saved_ssid_len == 0) return false;
        if (!self.reconnect.isDue(now_ms)) return false;
        var ssid_copy: [max_ssid_len]u8 = @splat(0);
        var pass_copy: [max_passphrase_len]u8 = @splat(0);
        defer @memset(&pass_copy, 0);
        const slen: usize = self.saved_ssid_len;
        const plen: usize = self.saved_pass_len;
        @memcpy(ssid_copy[0..slen], self.saved_ssid_buf[0..slen]);
        if (plen > 0) @memcpy(pass_copy[0..plen], self.saved_pass_buf[0..plen]);
        const ok = if (self.join(ssid_copy[0..slen], pass_copy[0..plen])) |_| blk: {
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

    /// Send an AT command and read reply lines until `OK` or `ERROR`.
    pub fn exchangeCommand(self: *WifiC6Driver, cmd: []const u8) Error![]const u8 {
        return at_util.exchangeCommand(self.transport, cmd, &self.rx_buf, .{
            .read_polls = self.read_polls,
            .timeout_ms = self.timeout_ms,
            .poll_delay_us = self.poll_delay_us,
            .stuck_clock_polls = @max(self.read_polls, 16),
        });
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
            if (isDisconnectUrcLine(line)) {
                self.telemetry.clearLinkState();
                parsed_any = true;
                continue;
            }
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
        self.saveCredentials(ssid_str, passphrase);
        self.reconnect.reset();
    }

    /// Issue `AT+LEAVE` and clear cached link state (and cancel auto-reconnect).
    pub fn leave(self: *WifiC6Driver) Error!void {
        self.clearSavedCredentials();
        self.was_connected = false;
        _ = try self.exchangeCommand("AT+LEAVE");
        self.telemetry.clearLinkState();
    }

    /// Set 2-letter ISO-3166 Wi-Fi regulatory country code (`AT+CWCOUNTRY=0,<CC>,1,13`, `RA8FW-2539`).
    pub fn setCountryCode(self: *WifiC6Driver, cc: []const u8) Error!void {
        if (cc.len != 2 or !std.ascii.isAlphabetic(cc[0]) or !std.ascii.isAlphabetic(cc[1])) {
            return error.InvalidArgument;
        }
        var cmd_buf: [max_cmd_bytes]u8 = undefined;
        const max_ch: u8 = if (std.ascii.eqlIgnoreCase(cc, "US") or std.ascii.eqlIgnoreCase(cc, "CA")) 11 else 13;
        const cmd = std.fmt.bufPrint(&cmd_buf, "AT+CWCOUNTRY=0,\"{c}{c}\",1,{d}", .{
            std.ascii.toUpper(cc[0]),
            std.ascii.toUpper(cc[1]),
            max_ch,
        }) catch return error.InvalidArgument;
        _ = try self.exchangeCommand(cmd);
    }

    /// Erase stored Wi-Fi credentials in ESP32-C6 NVS for Factory Reset (`RA8FW-2393`, `RA8FW-2521`).
    pub fn eraseStoredCredentials(self: *WifiC6Driver) Error!void {
        self.clearSavedCredentials();
        self.was_connected = false;
        _ = self.exchangeCommand("AT+LEAVE") catch {};
        _ = try self.exchangeCommand("AT+RESTORE");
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

test "ESP32-C6 AT exchange parses VER, STAT (CSV and KV), RSSI, SCAN, and computes SNR" {
    var mock: MockEsp32Uart = .{};
    var drv = WifiC6Driver.init(mock.transport());

    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("ESP32-C6,V1.2.0", ver);

    const st_csv = try drv.queryStatus();
    const v1 = st_csv.view();
    try std.testing.expect(v1.connected);
    try std.testing.expectEqualStrings("RA8-Lab-2G4", v1.ssid.?);
    try std.testing.expectEqualStrings("192.0.2.42", v1.ip.?);
    try std.testing.expectEqual(@as(?i8, -54), v1.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, -92), v1.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, 38), v1.snr_db);
    try std.testing.expectEqual(@as(?u8, 6), v1.channel);
    try std.testing.expect(isValid2g4Channel(v1.channel.?));
    try std.testing.expectEqual(@as(?u16, 143), v1.link_rate_mbps);
    try std.testing.expectEqualStrings("ESP32-C6,V1.2.0", v1.fw_version.?);

    // Key=value AT format parses identically and derives SNR when omitted.
    mock.use_kv_format = true;
    mock.rssi_dbm = -60;
    mock.noise_floor_dbm = -95;
    mock.channel = 11;
    mock.link_rate_mbps = 114;
    const st_kv = try drv.queryStatus();
    try std.testing.expectEqual(@as(?i8, -60), st_kv.rssi_dbm);
    try std.testing.expectEqual(@as(?u8, 35), st_kv.computedSnrDb());
    try std.testing.expectEqual(@as(?u8, 11), st_kv.channel);
    try std.testing.expect(isValid2g4Channel(st_kv.channel.?));
    try std.testing.expectEqual(@as(?u16, 114), st_kv.link_rate_mbps);

    // AT+RSSI parses live 5-field response cleanly.
    const rssi_live = try drv.queryRssi();
    try std.testing.expectEqual(@as(?i8, -60), rssi_live.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, -95), rssi_live.noise_floor_dbm);
    try std.testing.expectEqual(@as(?u8, 35), rssi_live.snr_db);

    // AT+SCAN parses 2.4 GHz APs cleanly (ESP32-C6 is strictly 2.4 GHz).
    var aps: [4]ScanEntry = @splat(.{});
    const ap_count = try drv.scan(&aps);
    try std.testing.expectEqual(@as(usize, 3), ap_count);
    try std.testing.expectEqualStrings("RA8-Lab-2G4", aps[0].ssid());
    try std.testing.expectEqual(@as(?u8, 11), aps[0].channel);
    try std.testing.expectEqual(@as(?u8, 44), aps[0].computedSnrDb());
    try std.testing.expectEqual(WifiSecurity.wpa3, aps[0].security);
    try std.testing.expectEqualStrings("Library-WiFi", aps[1].ssid());
    try std.testing.expectEqual(@as(?u8, 28), aps[1].computedSnrDb());
    try std.testing.expectEqual(WifiSecurity.wpa2, aps[1].security);
    try std.testing.expectEqualStrings("Cafe-Guest", aps[2].ssid());
    try std.testing.expectEqual(WifiSecurity.open, aps[2].security);
    for (aps[0..ap_count]) |ap| {
        try std.testing.expect(isValid2g4Channel(ap.channel.?));
    }

    // Open AP join sends AT+JOIN=<ssid> cleanly and updates SSID/IP without fabricating RF metrics.
    try drv.join("Cafe-Guest", "");
    try std.testing.expect(drv.telemetry.connected);
    try std.testing.expectEqualStrings("Cafe-Guest", drv.telemetry.ssid().?);
    try std.testing.expectEqualStrings("192.0.2.42", drv.telemetry.ip().?);
    try std.testing.expectEqual(@as(?i8, null), drv.telemetry.rssi_dbm);

    // WPA join with short passphrase is rejected honestly (+ERR=AuthFailed / ERROR).
    try std.testing.expectError(error.CommandRejected, drv.join("RA8-Lab-2G4", "short"));
    // Valid WPA passphrase joins cleanly (and permits commas inside passphrase).
    try drv.join("RA8-Lab-2G4", "pass,word123");
    try std.testing.expectEqualStrings("RA8-Lab-2G4", drv.telemetry.ssid().?);
    try std.testing.expectError(error.InvalidArgument, drv.join("Bad,SSID", "password123"));
}

test "ESP32-C6 powerOnSequence drives WIFI_PWR_EN/RADIO_BOOT/RESET and holds P604 LOW >= 3 ms across C6_EN edge" {
    const StrapTrace = struct {
        port_state: [16]u16 = @splat(0),
        now_ms: u32 = 0,
        rts_low_at_reset_rise: bool = false,
        pwr_high_at_reset_rise: bool = false,
        boot_level_at_reset_rise: bool = false,
        reset_rise_ms: u32 = 0,
        rts_pfs_restored: bool = false,
        pwpr_unlocked: bool = false,
        pwprs_unlocked: bool = false,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn pinHigh(self: *const @This(), p: mcu.PortId) bool {
            return ((self.port_state[p.bank] >> p.pin) & 1) != 0;
        }
        fn delayMs(raw: *anyopaque, ms: u32) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.now_ms += ms;
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(raw: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            if (addr == hal_mmio.port_io.pwpr_addr and val == hal_mmio.port_io.pwpr_pfswe) s.pwpr_unlocked = true;
            if (addr == hal_mmio.port_io.pwprs_addr and val == hal_mmio.port_io.pwpr_pfswe) s.pwprs_unlocked = true;
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(raw: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            if (addr == hal_mmio.port_io.pfsAddr(uart_rts_port)) {
                if ((val & (1 << 16)) != 0 and ((val >> 24) & 0x1F) == 0x04) {
                    s.rts_pfs_restored = true;
                }
                return;
            }
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const rel = addr - hal_mmio.port_io.port0_base;
                if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr3) {
                    const bank = rel / hal_mmio.port_io.port_stride;
                    const was_rst = s.pinHigh(gpio.radio.reset_req_n.port);
                    s.port_state[bank] = (s.port_state[bank] | @as(u16, @truncate(val))) & ~@as(u16, @truncate(val >> 16));
                    if (!was_rst and s.pinHigh(gpio.radio.reset_req_n.port)) {
                        s.rts_low_at_reset_rise = !s.pinHigh(uart_rts_port);
                        s.pwr_high_at_reset_rise = s.pinHigh(gpio.radio.wifi_pwr_en.port);
                        s.boot_level_at_reset_rise = s.pinHigh(gpio.radio.boot.port);
                        s.reset_rise_ms = s.now_ms;
                    }
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var tr: StrapTrace = .{};
    powerOnSequence(tr.bus(), &tr, StrapTrace.delayMs, .normal);
    try std.testing.expect(tr.pwpr_unlocked);
    try std.testing.expect(tr.pwprs_unlocked);
    try std.testing.expect(tr.pwr_high_at_reset_rise);
    try std.testing.expect(tr.boot_level_at_reset_rise);
    try std.testing.expect(tr.rts_low_at_reset_rise);
    try std.testing.expect(tr.reset_rise_ms >= power_rail_settle_ms + sdio_strap_hold_ms);
    try std.testing.expect(tr.now_ms - tr.reset_rise_ms >= sdio_strap_hold_ms);
    try std.testing.expect(tr.rts_pfs_restored);

    powerOffSequence(tr.bus());
    try std.testing.expect(!tr.pinHigh(gpio.radio.wifi_pwr_en.port));
    try std.testing.expect(!tr.pinHigh(gpio.radio.reset_req_n.port));
    try std.testing.expect(!tr.pinHigh(gpio.radio.boot.port));
    try std.testing.expect(!tr.pinHigh(uart_rts_port));
    try std.testing.expect(!isValid2g4Channel(0));
    try std.testing.expect(!isValid2g4Channel(36));
    try std.testing.expect(!isValid2g4Channel(44));
    try std.testing.expect(isValid2g4Channel(1));
    try std.testing.expect(isValid2g4Channel(14));
}

const MockEsp32Uart = struct {
    connected: bool = true,
    ssid: []const u8 = "RA8-Lab-2G4",
    ip: []const u8 = "192.0.2.42",
    rssi_dbm: i8 = -54,
    noise_floor_dbm: i8 = -92,
    channel: u8 = 6,
    link_rate_mbps: u16 = 143,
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
                "\r\n+SCAN=RA8-Lab-2G4,-48,-92,44,11,WPA3\r\n" ++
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

test "WifiC6Driver honors clock-based timeout and Sci0Transport clock hooks" {
    const ClockedSci0 = struct {
        now_us: u64 = 0,
        delays: u32 = 0,
        rx: []const u8 = "\r\n+VER=ESP32-C6,V1.2.0\r\nOK\r\n",
        rx_pos: usize = 0,
        silent: bool = false,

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
                if (!s.silent and s.now_us / 1000 >= 20 and s.rx_pos < s.rx.len) flags |= hal_mmio.sci.csr_rdrf;
                return flags;
            }
            if (addr == base + hal_mmio.sci.off_rdr and !s.silent and s.rx_pos < s.rx.len) {
                const b = s.rx[s.rx_pos];
                s.rx_pos += 1;
                return b;
            }
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn nowMs(raw: ?*anyopaque) u64 {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            return s.now_us / 1000;
        }
        fn delayUs(raw: ?*anyopaque, us: u32) void {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            s.delays += 1;
            s.now_us += us;
        }
    };

    var hw: ClockedSci0 = .{};
    var sci0 = Sci0Transport.init(hw.bus());
    sci0.clock_ctx = &hw;
    sci0.now_ms_fn = ClockedSci0.nowMs;
    sci0.delay_us_fn = ClockedSci0.delayUs;

    var drv = WifiC6Driver.init(sci0.transport());
    drv.read_polls = 2;
    drv.timeout_ms = 100;
    drv.poll_delay_us = 1000;
    const ver = try drv.queryVersion();
    try std.testing.expectEqualStrings("ESP32-C6,V1.2.0", ver);
    try std.testing.expect(hw.delays >= 20);

    hw.silent = true;
    drv.timeout_ms = 30;
    const before_ms = hw.now_us / 1000;
    try std.testing.expectError(error.Timeout, drv.queryVersion());
    try std.testing.expectEqual(@as(u64, 30), hw.now_us / 1000 - before_ms);
}

test {
    _ = radio_backoff;
}

test "WifiC6Driver detects WIFI DISCONNECT URC and runs bounded exponential auto-reconnect" {
    var mock: MockEsp32Uart = .{};
    var drv = WifiC6Driver.init(mock.transport());
    try drv.join("RA8-Lab-2G4", "pass,word123");
    try std.testing.expectEqualStrings("RA8-Lab-2G4", drv.savedSsid().?);

    // Unexpected disconnect URC clears link state cleanly.
    mock.malformed_reply = "\r\nWIFI DISCONNECT\r\nOK\r\n";
    const st_drop = try drv.queryStatus();
    try std.testing.expect(!st_drop.connected);

    // Arm backoff and verify failed attempt doubles delay, then recovers when AP returns.
    mock.malformed_reply = "\r\nERROR\r\n";
    drv.reconnect.arm(10_000);
    try std.testing.expect(!drv.tryAutoReconnect(11_000));
    try std.testing.expect(!drv.tryAutoReconnect(12_000));
    try std.testing.expectEqual(@as(u8, 1), drv.reconnect.attempts);
    try std.testing.expectEqual(@as(u32, 4_000), drv.reconnect.current_delay_ms);

    mock.malformed_reply = null;
    try std.testing.expect(!drv.tryAutoReconnect(15_999));
    try std.testing.expect(drv.tryAutoReconnect(16_000));
    try std.testing.expect(drv.telemetry.connected);
    try std.testing.expect(!drv.reconnect.armed);
}
