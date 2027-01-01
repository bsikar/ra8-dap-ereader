//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Bluetooth AT token parsers & BD_ADDR normalization helpers
//! extracted from `bt_fsc_driver.zig`.

const std = @import("std");
const at_util = @import("at_util.zig");

pub const max_name_len: usize = 40;
pub const max_addr_len: usize = 17;
pub const max_codec_len: usize = 20;
pub const max_fw_ver_len: usize = 48;

pub const BtCodec = enum(u8) {
    unknown = 0,
    sbc = 1,
    aac = 2,
    aptx = 3,
    aptx_hd = 4,
    aptx_adaptive = 5,
    aptx_lossless = 6,
    ldac = 7,

    pub fn parse(raw: []const u8) BtCodec {
        const tok = trimQuotesAndSpace(raw);
        if (isPlaceholder(tok)) return .unknown;
        if (std.ascii.eqlIgnoreCase(tok, "sbc")) return .sbc;
        if (std.ascii.eqlIgnoreCase(tok, "aac")) return .aac;
        if (std.ascii.eqlIgnoreCase(tok, "aptx")) return .aptx;
        if (std.ascii.eqlIgnoreCase(tok, "aptx_hd") or std.ascii.eqlIgnoreCase(tok, "aptx hd")) return .aptx_hd;
        if (std.ascii.eqlIgnoreCase(tok, "aptx_adaptive") or std.ascii.eqlIgnoreCase(tok, "aptx adaptive")) return .aptx_adaptive;
        if (std.ascii.eqlIgnoreCase(tok, "aptx_lossless") or std.ascii.eqlIgnoreCase(tok, "aptx lossless")) return .aptx_lossless;
        if (std.ascii.eqlIgnoreCase(tok, "ldac")) return .ldac;
        return .unknown;
    }

    pub fn label(self: BtCodec) ?[]const u8 {
        return switch (self) {
            .unknown => null,
            .sbc => "SBC",
            .aac => "AAC",
            .aptx => "aptX",
            .aptx_hd => "aptX_HD",
            .aptx_adaptive => "aptX_Adaptive",
            .aptx_lossless => "aptX_Lossless",
            .ldac => "LDAC",
        };
    }
};

/// Single paired Bluetooth peer entry parsed from `AT+PLIST`.
pub const PairedDevice = struct {
    index: u8 = 0,
    addr_buf: [max_addr_len]u8 = @splat(0),
    addr_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn addr(self: *const PairedDevice) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    pub fn name(self: *const PairedDevice) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Single discovered Bluetooth peer entry parsed from `AT+SCAN`.
pub const ScanPeer = struct {
    addr_buf: [max_addr_len]u8 = @splat(0),
    addr_len: u8 = 0,
    rssi_dbm: ?i8 = null,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn addr(self: *const ScanPeer) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    pub fn name(self: *const ScanPeer) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub fn trimQuotesAndSpace(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        s = s[1 .. s.len - 1];
    }
    return s;
}

pub fn isPlaceholder(tok: []const u8) bool {
    return tok.len == 0 or
        std.mem.eql(u8, tok, "-") or
        std.mem.eql(u8, tok, "--") or
        std.ascii.eqlIgnoreCase(tok, "none") or
        std.ascii.eqlIgnoreCase(tok, "null") or
        std.ascii.eqlIgnoreCase(tok, "na") or
        std.ascii.eqlIgnoreCase(tok, "n/a");
}

pub fn parseOptI8(raw: []const u8) ?i8 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    return std.fmt.parseInt(i8, tok, 10) catch null;
}

pub fn parseOptU8(raw: []const u8) ?u8 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    return std.fmt.parseInt(u8, tok, 10) catch null;
}

pub fn parseOptPct(raw: []const u8) ?u8 {
    const val = parseOptU8(raw) orelse return null;
    if (val > 100) return null;
    return val;
}

pub fn parseOptU16NonZero(raw: []const u8) ?u16 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    const v = std.fmt.parseInt(u16, tok, 10) catch return null;
    return if (v > 0) v else null;
}

pub fn parseOptU32NonZero(raw: []const u8) ?u32 {
    const tok = trimQuotesAndSpace(raw);
    if (isPlaceholder(tok)) return null;
    const v = std.fmt.parseInt(u32, tok, 10) catch return null;
    return if (v > 0) v else null;
}

pub fn parseConnectedToken(raw: []const u8) ?bool {
    const tok = trimQuotesAndSpace(raw);
    if (tok.len == 0) return null;
    if (std.mem.eql(u8, tok, "1") or
        std.ascii.eqlIgnoreCase(tok, "connected") or
        std.ascii.eqlIgnoreCase(tok, "streaming") or
        std.ascii.eqlIgnoreCase(tok, "true"))
    {
        return true;
    }
    if (std.mem.eql(u8, tok, "0") or
        std.ascii.eqlIgnoreCase(tok, "disconnected") or
        std.ascii.eqlIgnoreCase(tok, "idle") or
        std.ascii.eqlIgnoreCase(tok, "none") or
        std.ascii.eqlIgnoreCase(tok, "false"))
    {
        return false;
    }
    return null;
}

/// Parse `+PLIST=<idx>,<addr12hex>,<name>` into a `PairedDevice`.
pub fn parsePlistLine(line: []const u8) ?PairedDevice {
    const payload = at_util.stripAtPrefix(line, "+PLIST") orelse return null;
    if (payload.len == 0 or isPlaceholder(payload)) return null;

    var it = std.mem.splitScalar(u8, payload, ',');
    const idx_str = it.next() orelse return null;
    const addr_str = trimQuotesAndSpace(it.next() orelse return null);
    const name_str = trimQuotesAndSpace(it.rest());

    const idx = parseOptU8(idx_str) orelse return null;
    if (isPlaceholder(addr_str)) return null;

    var dev: PairedDevice = .{ .index = idx };
    dev.addr_len = at_util.copyBounded(max_addr_len, &dev.addr_buf, addr_str);
    if (!isPlaceholder(name_str)) {
        dev.name_len = at_util.copyBounded(max_name_len, &dev.name_buf, name_str);
    }
    return dev;
}

/// Parse `+SCAN=<addr12hex>,<rssi_dbm>,<name>` into a `ScanPeer`.
pub fn parseScanLine(line: []const u8) ?ScanPeer {
    const payload = at_util.stripAtPrefix(line, "+SCAN") orelse return null;
    if (payload.len == 0 or isPlaceholder(payload)) return null;

    var it = std.mem.splitScalar(u8, payload, ',');
    const addr_str = trimQuotesAndSpace(it.next() orelse return null);
    const rssi_str = it.next() orelse return null;
    const name_str = trimQuotesAndSpace(it.rest());
    if (isPlaceholder(addr_str)) return null;

    var peer: ScanPeer = .{
        .rssi_dbm = parseOptI8(rssi_str),
    };
    peer.addr_len = at_util.copyBounded(max_addr_len, &peer.addr_buf, addr_str);
    if (!isPlaceholder(name_str)) {
        peer.name_len = at_util.copyBounded(max_name_len, &peer.name_buf, name_str);
    }
    return peer;
}

pub fn normalizeBdAddr(raw: []const u8, dst: *[12]u8) bool {
    var out_len: usize = 0;
    for (raw) |ch| {
        if (ch == ':' or ch == '-') continue;
        if (!std.ascii.isHex(ch) or out_len >= dst.len) return false;
        dst[out_len] = std.ascii.toUpper(ch);
        out_len += 1;
    }
    return out_len == 12;
}

pub fn hasAlpha(s: []const u8) bool {
    for (s) |ch| {
        if (std.ascii.isAlphabetic(ch)) return true;
    }
    return false;
}

pub const AvrcpCommand = enum(u8) {
    play_pause,
    next_track,
    prev_track,

    pub fn atCommand(self: AvrcpCommand) []const u8 {
        return switch (self) {
            .play_pause => "AT+PLAYPAUSE",
            .next_track => "AT+FORWARD",
            .prev_track => "AT+BACKWARD",
        };
    }
};

pub const AvrcpUrcEvent = union(enum) {
    none,
    play_state: u8, // 0=stopped, 1=playing, 2=paused
    avrcp_stat: u8,
    spk_vol: u8, // 0..127 Absolute Volume
    track_info: struct {
        title_buf: [48]u8 = @splat(0),
        title_len: u8 = 0,
        artist_buf: [48]u8 = @splat(0),
        artist_len: u8 = 0,
        album_buf: [48]u8 = @splat(0),
        album_len: u8 = 0,
    },
};

pub fn parseAvrcpUrcLine(line: []const u8) AvrcpUrcEvent {
    if (at_util.stripAtPrefix(line, "+SPKVOL")) |p| {
        const clean = trimQuotesAndSpace(p);
        if (std.fmt.parseInt(u8, clean, 10)) |v| {
            return .{ .spk_vol = @min(v, 127) };
        } else |_| {}
    }
    if (at_util.stripAtPrefix(line, "+PLAYSTAT")) |p| {
        const clean = trimQuotesAndSpace(p);
        if (std.fmt.parseInt(u8, clean, 10)) |v| {
            return .{ .play_state = v };
        } else |_| {}
    }
    if (at_util.stripAtPrefix(line, "+AVRCPSTAT")) |p| {
        const clean = trimQuotesAndSpace(p);
        if (std.fmt.parseInt(u8, clean, 10)) |v| {
            return .{ .avrcp_stat = v };
        } else |_| {}
    }
    if (at_util.stripAtPrefix(line, "+TRACKINFO")) |p| {
        var it = std.mem.splitScalar(u8, p, ',');
        const t = trimQuotesAndSpace(it.next() orelse "");
        const ar = trimQuotesAndSpace(it.next() orelse "");
        const al = trimQuotesAndSpace(it.rest());
        var ev: @FieldType(AvrcpUrcEvent, "track_info") = .{};
        ev.title_len = at_util.copyBounded(48, &ev.title_buf, t);
        ev.artist_len = at_util.copyBounded(48, &ev.artist_buf, ar);
        ev.album_len = at_util.copyBounded(48, &ev.album_buf, al);
        return .{ .track_info = ev };
    }
    return .none;
}
