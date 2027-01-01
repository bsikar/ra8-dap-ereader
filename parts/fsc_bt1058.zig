//! Feasycom FSC-BT1058 (QCC5181) virtual Bluetooth 5.4 Audio Sink / Source UART
//! AT controller wired to RA8P1 `SCI5_C` (`BT_UART_TX/RX/RTS/CTS`) with power
//! and reset sequencing on `BT_PWR_EN` (PB07), `BT_RESET_N` (PB04), and
//! `BT_SYS_CTRL` (PB01).
//!
//! Zero external dependencies so this module compiles both standalone
//! (`zig test parts/fsc_bt1058.zig`) and mounted into `ra8-emulator` via
//! `sciFeedThunk` (`ra8.chip.periph.sci.device.Device.feedFn`).
//!
//! Enforces the Feasycom FSC-BT1058 datasheet boot sequence (`BT_PWR_EN=1`,
//! hold `BT_RESET_N=0` >= 100 ms, assert `BT_SYS_CTRL=1` > 20 ms while in
//! reset, then release `BT_RESET_N=1`), preserves all legacy Feasycom AT commands
//! (`AT`, `AT+VER`, `AT+NAME`, `AT+DEVSTAT`, `AT+A2DPSTAT`, `AT+A2DPRES`,
//! `AT+A2DPCFG`, `AT+I2SCFG`, media controls), and adds full link/codec/RF
//! telemetry commands (`AT+SCAN`, `AT+PLIST`, `AT+A2DPCONN=<addr>`,
//! `AT+A2DPDISC`, `AT+CODEC`, `AT+RSSI`, `AT+LINKSTAT`).
const std = @import("std");

pub const sci_channel: usize = 5;
pub const min_reset_hold_ns: u64 = 100_000_000;
pub const min_sys_ctrl_pulse_ns: u64 = 20_000_000;
pub const min_sys_ctrl_delay_ns: u64 = min_reset_hold_ns;
pub const max_bt_peers: usize = 8;
pub const max_at_line_len: usize = 96;
pub const default_fw_version: []const u8 = "FSC-BT1058,QCC5181,V1.4.2";

pub const A2dpState = enum(u8) {
    disconnected = 1,
    connecting = 2,
    connected = 3,
    streaming = 4,
};

pub const BtCodec = enum(u8) {
    sbc = 0,
    aac = 1,
    aptx = 2,
    aptx_hd = 3,
    aptx_adaptive = 4,
    aptx_lossless = 5,
    ldac = 6,

    pub fn label(self: BtCodec) []const u8 {
        return switch (self) {
            .sbc => "SBC",
            .aac => "AAC",
            .aptx => "aptX",
            .aptx_hd => "aptX_HD",
            .aptx_adaptive => "aptX_Adaptive",
            .aptx_lossless => "aptX_Lossless",
            .ldac => "LDAC",
        };
    }

    pub fn defaultBitrateKbps(self: BtCodec) u16 {
        return switch (self) {
            .sbc => 328,
            .aac => 256,
            .aptx => 352,
            .aptx_hd => 576,
            .aptx_adaptive => 420,
            .aptx_lossless => 1100,
            .ldac => 990,
        };
    }

    pub fn parse(raw: []const u8) ?BtCodec {
        if (std.ascii.eqlIgnoreCase(raw, "SBC")) return .sbc;
        if (std.ascii.eqlIgnoreCase(raw, "AAC")) return .aac;
        if (std.ascii.eqlIgnoreCase(raw, "APTX")) return .aptx;
        if (std.ascii.eqlIgnoreCase(raw, "APTX_HD") or std.ascii.eqlIgnoreCase(raw, "APTX HD")) return .aptx_hd;
        if (std.ascii.eqlIgnoreCase(raw, "APTX_ADAPTIVE") or std.ascii.eqlIgnoreCase(raw, "APTX ADAPTIVE")) return .aptx_adaptive;
        if (std.ascii.eqlIgnoreCase(raw, "APTX_LOSSLESS") or std.ascii.eqlIgnoreCase(raw, "APTX LOSSLESS")) return .aptx_lossless;
        if (std.ascii.eqlIgnoreCase(raw, "LDAC")) return .ldac;
        return null;
    }
};

pub const BtPeer = struct {
    addr_buf: [12]u8 = @splat('0'),
    addr_len: usize = 0,
    name_buf: [32]u8 = @splat(0),
    name_len: usize = 0,
    paired: bool = false,
    rssi_dbm: i8 = -60,
    codec: BtCodec = .ldac,
    battery_pct: ?u8 = null,

    pub fn init(
        peer_addr: []const u8,
        peer_name: []const u8,
        paired: bool,
        rssi_dbm: i8,
        codec: BtCodec,
        battery_pct: ?u8,
    ) BtPeer {
        var p = BtPeer{
            .paired = paired,
            .rssi_dbm = rssi_dbm,
            .codec = codec,
            .battery_pct = if (battery_pct) |b| @min(b, 100) else null,
        };
        p.addr_len = normalizeAddr(peer_addr, &p.addr_buf);
        const n = @min(peer_name.len, p.name_buf.len);
        @memcpy(p.name_buf[0..n], peer_name[0..n]);
        p.name_len = n;
        return p;
    }

    pub fn addr(self: *const BtPeer) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    pub fn name(self: *const BtPeer) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Honest optional radio telemetry contract matching `#2496` DAP and `#2497`
/// Settings `BtRadioTelemetry`. Every field is `null` when disconnected or off.
pub const BtRadioTelemetry = struct {
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    codec: ?BtCodec = null,
    bitrate_kbps: ?u16 = null,
    peer_battery_pct: ?u8 = null,
    ldac_quality_tier: u8 = 0,
    avrcp_spk_vol: u8 = 64,
};

pub const Telemetry = struct {
    powered: bool,
    ready: bool,
    connected: bool,
    a2dp_native_rate: bool,
    a2dp_state: A2dpState,
    sample_rate_hz: u32,
    codec: BtCodec,
    rssi_dbm: ?i8,
    tx_power_dbm: ?i8,
    snr_db: ?u8,
    link_quality_pct: ?u8,
    bitrate_kbps: ?u16,
    peer_battery_pct: ?u8,
    radio: BtRadioTelemetry,
    command_count: u32,
    seq_violation_count: u32,
    fw_version: []const u8,
};

pub const FscBt1058 = struct {
    pwr_en: bool = true,
    reset_n: bool = true,
    sys_ctrl: bool = true,
    powered_since_ns: u64 = 0,
    sys_ctrl_since_ns: u64 = 0,
    sys_ctrl_valid: bool = true,
    seq_violation_count: u32 = 0,

    a2dp_native_rate: bool = false, // HW default AT+A2DPRES=1 (fixed 48k); 0 = native
    a2dp_state: A2dpState = .disconnected,
    sample_rate_hz: u32 = 48_000,
    i2s_cfg: u8 = 0,
    name_buf: [32]u8 = initName("RA8-EReader-BT"),
    name_len: usize = 14,
    fw_ver_buf: [48]u8 = initFwVer(default_fw_version),
    fw_ver_len: usize = default_fw_version.len,
    command_count: u32 = 0,

    peers: [max_bt_peers]BtPeer = defaultPeers(),
    peer_len: usize = 2,
    connected_peer_idx: ?usize = null,

    active_codec: BtCodec = .ldac,
    rssi_dbm: ?i8 = null,
    tx_power_dbm: ?i8 = null,
    snr_db: ?u8 = null,
    link_quality_pct: ?u8 = null,
    bitrate_kbps: ?u16 = null,
    peer_battery_pct: ?u8 = null,
    ldac_quality_tier: u8 = 0,
    avrcp_spk_vol: u8 = 64,

    rx_line: [max_at_line_len]u8 = @splat(0),
    rx_len: usize = 0,
    rx_overflow: bool = false,
    tx_buf: [768]u8 = @splat(0),
    tx_len: usize = 0,

    fn initName(comptime s: []const u8) [32]u8 {
        var out: [32]u8 = @splat(0);
        @memcpy(out[0..s.len], s);
        return out;
    }

    fn initFwVer(comptime s: []const u8) [48]u8 {
        var out: [48]u8 = @splat(0);
        @memcpy(out[0..s.len], s);
        return out;
    }

    fn defaultPeers() [max_bt_peers]BtPeer {
        var tbl: [max_bt_peers]BtPeer = @splat(.{});
        // IEEE locally administered test BD_ADDRs (no PII / vendor OUI).
        tbl[0] = BtPeer.init("020000001001", "Studio-Headphones", true, -58, .ldac, 84);
        tbl[1] = BtPeer.init("020000001002", "Reference-IEM", false, -66, .aptx_adaptive, 92);
        return tbl;
    }

    /// Enforces Feasycom FSC-BT1058 boot sequence:
    /// 1. Assert `BT_PWR_EN=1` while holding `BT_RESET_N=0` for >= 100 ms.
    /// 2. Assert `BT_SYS_CTRL=1` for > 20 ms while `BT_RESET_N=0`.
    /// 3. Release `BT_RESET_N=1`.
    pub fn setControlPins(self: *FscBt1058, pwr_en: bool, reset_n: bool, sys_ctrl: bool, now_ns: u64) void {
        if (pwr_en and !self.pwr_en) {
            self.powered_since_ns = now_ns;
            self.sys_ctrl_valid = false;
            self.sys_ctrl_since_ns = if (sys_ctrl) now_ns else 0;
        }
        if (!pwr_en) {
            self.sys_ctrl_valid = false;
        }
        if (sys_ctrl and !self.sys_ctrl) {
            if (!pwr_en) {
                self.seq_violation_count +|= 1;
            } else {
                self.sys_ctrl_since_ns = now_ns;
            }
        }
        if (!sys_ctrl and self.sys_ctrl and pwr_en) {
            if ((now_ns -| self.sys_ctrl_since_ns) > min_sys_ctrl_pulse_ns) {
                self.sys_ctrl_valid = true;
            }
        }
        if (reset_n and !self.reset_n) {
            if (!pwr_en) {
                self.seq_violation_count +|= 1;
            } else {
                const reset_held_ok = (now_ns -| self.powered_since_ns) >= min_reset_hold_ns;
                const sys_ctrl_held_ok = self.sys_ctrl and ((now_ns -| self.sys_ctrl_since_ns) > min_sys_ctrl_pulse_ns);
                if (sys_ctrl_held_ok) {
                    self.sys_ctrl_valid = true;
                }
                if (!reset_held_ok or !self.sys_ctrl_valid) {
                    self.seq_violation_count +|= 1;
                }
            }
        }
        self.pwr_en = pwr_en;
        self.reset_n = reset_n;
        self.sys_ctrl = sys_ctrl;
        if (!pwr_en or !reset_n) {
            self.rx_len = 0;
            self.rx_overflow = false;
            self.tx_len = 0;
            self.disconnectPeer();
        }
    }

    pub fn isReady(self: *const FscBt1058) bool {
        return self.pwr_en and self.reset_n and (self.sys_ctrl or self.sys_ctrl_valid);
    }

    pub fn isConnected(self: *const FscBt1058) bool {
        return self.isReady() and (self.a2dp_state == .connected or self.a2dp_state == .streaming);
    }

    pub fn fwVersion(self: *const FscBt1058) []const u8 {
        return self.fw_ver_buf[0..self.fw_ver_len];
    }

    pub fn setStreamState(self: *FscBt1058, state: A2dpState, sample_rate_hz: u32) void {
        self.a2dp_state = state;
        self.sample_rate_hz = if (self.a2dp_native_rate) sample_rate_hz else 48_000;
        if (state == .disconnected) {
            self.connected_peer_idx = null;
            self.clearLiveLinkMetrics();
        }
    }

    fn clearLiveLinkMetrics(self: *FscBt1058) void {
        self.rssi_dbm = null;
        self.tx_power_dbm = null;
        self.snr_db = null;
        self.link_quality_pct = null;
        self.bitrate_kbps = null;
        self.peer_battery_pct = null;
    }

    pub fn clearPeers(self: *FscBt1058) void {
        self.peer_len = 0;
        self.connected_peer_idx = null;
        self.disconnectPeer();
    }

    pub fn addPeer(
        self: *FscBt1058,
        addr: []const u8,
        peer_name: []const u8,
        paired: bool,
        rssi_dbm: i8,
        codec: BtCodec,
        battery_pct: ?u8,
    ) error{ InvalidAddr, PeerTableFull }!void {
        var norm: [12]u8 = undefined;
        const norm_len = normalizeAddr(addr, &norm);
        if (norm_len != 12) return error.InvalidAddr;
        const peer = BtPeer.init(norm[0..12], peer_name, paired, rssi_dbm, codec, battery_pct);
        for (self.peers[0..self.peer_len]) |*existing| {
            if (std.mem.eql(u8, existing.addr(), peer.addr())) {
                existing.* = peer;
                return;
            }
        }
        if (self.peer_len >= max_bt_peers) return error.PeerTableFull;
        self.peers[self.peer_len] = peer;
        self.peer_len += 1;
    }

    /// Host setter for live BT RF/link telemetry matching `#2496` & `#2497`.
    pub fn setLinkTelemetry(
        self: *FscBt1058,
        rssi_dbm: i8,
        tx_power_dbm: i8,
        snr_db: u8,
        link_quality_pct: u8,
        codec: BtCodec,
        bitrate_kbps: u16,
        peer_battery_pct: ?u8,
    ) void {
        self.rssi_dbm = rssi_dbm;
        self.tx_power_dbm = tx_power_dbm;
        self.snr_db = snr_db;
        self.link_quality_pct = @min(link_quality_pct, 100);
        self.active_codec = codec;
        self.bitrate_kbps = bitrate_kbps;
        self.peer_battery_pct = if (peer_battery_pct) |b| @min(b, 100) else null;
        if (self.connected_peer_idx) |idx| {
            if (idx < self.peer_len) {
                self.peers[idx].rssi_dbm = rssi_dbm;
                self.peers[idx].codec = codec;
                self.peers[idx].battery_pct = self.peer_battery_pct;
            }
        }
    }

    /// Host setter to connect a virtual BT audio peer (adds or updates peer table).
    pub fn setConnectedPeer(
        self: *FscBt1058,
        addr: []const u8,
        peer_name: []const u8,
        codec: BtCodec,
        peer_battery_pct: ?u8,
    ) void {
        var norm: [12]u8 = undefined;
        const norm_len = normalizeAddr(addr, &norm);
        const key = if (norm_len == 12) norm[0..12] else "020000001099";

        var slot: ?usize = null;
        for (self.peers[0..self.peer_len], 0..) |*existing, i| {
            if (std.mem.eql(u8, existing.addr(), key)) {
                existing.* = BtPeer.init(key, peer_name, true, self.rssi_dbm orelse existing.rssi_dbm, codec, peer_battery_pct);
                slot = i;
                break;
            }
        }
        if (slot == null) {
            const idx = if (self.peer_len < max_bt_peers) blk: {
                const n = self.peer_len;
                self.peer_len += 1;
                break :blk n;
            } else max_bt_peers - 1;
            self.peers[idx] = BtPeer.init(key, peer_name, true, self.rssi_dbm orelse -58, codec, peer_battery_pct);
            slot = idx;
        }
        self.attachPeerIndex(slot.?);
    }

    fn attachPeerIndex(self: *FscBt1058, idx: usize) void {
        const switching_peer = self.connected_peer_idx == null or self.connected_peer_idx.? != idx;
        self.peers[idx].paired = true;
        self.connected_peer_idx = idx;
        if (self.a2dp_state != .streaming) {
            self.a2dp_state = .connected;
        }
        const peer = &self.peers[idx];
        const codec_changed = self.active_codec != peer.codec;
        self.active_codec = peer.codec;
        if (self.rssi_dbm == null) self.rssi_dbm = peer.rssi_dbm;
        if (self.tx_power_dbm == null) self.tx_power_dbm = 4;
        if (self.snr_db == null) self.snr_db = deriveSnrFromRssi(self.rssi_dbm.?);
        if (self.link_quality_pct == null) self.link_quality_pct = deriveLqFromRssi(self.rssi_dbm.?);
        if (self.bitrate_kbps == null or switching_peer or codec_changed) {
            self.bitrate_kbps = peer.codec.defaultBitrateKbps();
        }
        self.peer_battery_pct = peer.battery_pct;
    }

    pub fn disconnectPeer(self: *FscBt1058) void {
        self.connected_peer_idx = null;
        self.a2dp_state = .disconnected;
        self.clearLiveLinkMetrics();
    }

    pub fn connectedPeer(self: *const FscBt1058) ?*const BtPeer {
        if (!self.isConnected()) return null;
        const idx = self.connected_peer_idx orelse return null;
        if (idx >= self.peer_len) return null;
        return &self.peers[idx];
    }

    /// Honest optional radio telemetry (`null` fields whenever disconnected or not ready).
    pub fn radioTelemetry(self: *const FscBt1058) BtRadioTelemetry {
        if (!self.isConnected()) return .{};
        return .{
            .rssi_dbm = self.rssi_dbm,
            .tx_power_dbm = self.tx_power_dbm,
            .snr_db = self.snr_db,
            .link_quality_pct = self.link_quality_pct,
            .codec = self.active_codec,
            .bitrate_kbps = self.bitrate_kbps,
            .peer_battery_pct = self.peer_battery_pct,
        };
    }

    /// Feed a single UART TX byte from RA8P1 `SCI5` and return any immediate reply slice.
    pub fn feedByte(self: *FscBt1058, byte: u8) []const u8 {
        if (!self.isReady()) return &.{};
        if (byte == '\r' or byte == '\n') {
            if (self.rx_overflow) {
                self.rx_len = 0;
                self.rx_overflow = false;
                return "\r\nERROR\r\n";
            }
            if (self.rx_len == 0) return &.{};
            const cmd = self.rx_line[0..self.rx_len];
            self.rx_len = 0;
            return self.handleCommand(cmd);
        }
        if (self.rx_len < self.rx_line.len) {
            self.rx_line[self.rx_len] = byte;
            self.rx_len += 1;
        } else {
            self.rx_overflow = true;
        }
        return &.{};
    }

    pub fn feedSlice(self: *FscBt1058, bytes: []const u8, out: []u8) usize {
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
        const self: *FscBt1058 = @ptrCast(@alignCast(ctx));
        return self.feedByte(byte);
    }

    fn replyFmt(self: *FscBt1058, comptime fmt: []const u8, args: anytype) []const u8 {
        const slice = std.fmt.bufPrint(&self.tx_buf, fmt, args) catch return "\r\nERROR\r\n";
        self.tx_len = slice.len;
        return slice;
    }

    fn handleCommand(self: *FscBt1058, raw: []const u8) []const u8 {
        const cmd = std.mem.trim(u8, raw, " \t\r\n");
        self.command_count += 1;
        if (std.mem.eql(u8, cmd, "AT")) {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+VER")) {
            return self.replyFmt("\r\n+VER={s}\r\nOK\r\n", .{self.fwVersion()});
        }
        if (std.mem.eql(u8, cmd, "AT+NAME")) {
            return self.replyFmt("\r\n+NAME={s}\r\nOK\r\n", .{self.name_buf[0..self.name_len]});
        }
        if (std.mem.startsWith(u8, cmd, "AT+NAME=")) {
            const val = cmd["AT+NAME=".len..];
            const n = @min(val.len, self.name_buf.len);
            @memcpy(self.name_buf[0..n], val[0..n]);
            self.name_len = n;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES")) {
            const flag: u8 = if (self.a2dp_native_rate) 0 else 1;
            return self.replyFmt("\r\n+A2DPRES={d}\r\nOK\r\n", .{flag});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES=0")) {
            self.a2dp_native_rate = true;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES=1")) {
            self.a2dp_native_rate = false;
            self.sample_rate_hz = 48_000;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPSTAT")) {
            return self.replyFmt("\r\n+A2DPSTAT={d}\r\nOK\r\n", .{@backingInt(self.a2dp_state)});
        }
        if (std.mem.eql(u8, cmd, "AT+DEVSTAT")) {
            return self.replyFmt("\r\n+DEVSTAT=1\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPCFG")) {
            return self.replyFmt("\r\n+A2DPCFG=1F\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+I2SCFG")) {
            return self.replyFmt("\r\n+I2SCFG={d}\r\nOK\r\n", .{self.i2s_cfg});
        }
        if (std.mem.startsWith(u8, cmd, "AT+I2SCFG=")) {
            self.i2s_cfg = std.fmt.parseInt(u8, cmd["AT+I2SCFG=".len..], 10) catch return self.replyFmt("\r\nERROR\r\n", .{});
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+SCAN")) {
            return self.formatScanReply();
        }
        if (std.mem.eql(u8, cmd, "AT+PLIST")) {
            return self.formatPlistReply();
        }
        if (std.mem.startsWith(u8, cmd, "AT+A2DPCONN=")) {
            return self.handleA2dpConn(cmd["AT+A2DPCONN=".len..]);
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPDISC")) {
            self.disconnectPeer();
            return self.replyFmt("\r\n+A2DPDISC=OK\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+CODEC")) {
            if (!self.isConnected()) {
                return self.replyFmt("\r\n+CODEC=NONE\r\nOK\r\n", .{});
            }
            return self.replyFmt(
                "\r\n+CODEC={s},{d},{d}\r\nOK\r\n",
                .{ self.active_codec.label(), self.bitrate_kbps orelse self.active_codec.defaultBitrateKbps(), self.sample_rate_hz },
            );
        }
        if (std.mem.startsWith(u8, cmd, "AT+CODEC=")) {
            const parsed = BtCodec.parse(cmd["AT+CODEC=".len..]) orelse return self.replyFmt("\r\nERROR\r\n", .{});
            self.active_codec = parsed;
            if (self.isConnected()) {
                self.bitrate_kbps = parsed.defaultBitrateKbps();
                if (self.connected_peer_idx) |idx| {
                    if (idx < self.peer_len) self.peers[idx].codec = parsed;
                }
            }
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+RSSI")) {
            const radio = self.radioTelemetry();
            if (radio.rssi_dbm == null or radio.tx_power_dbm == null or radio.snr_db == null or radio.link_quality_pct == null) {
                return self.replyFmt("\r\n+RSSI=NONE\r\nOK\r\n", .{});
            }
            return self.replyFmt(
                "\r\n+RSSI={d},{d},{d},{d}\r\nOK\r\n",
                .{ radio.rssi_dbm.?, radio.tx_power_dbm.?, radio.snr_db.?, radio.link_quality_pct.? },
            );
        }
        if (std.mem.eql(u8, cmd, "AT+LINKSTAT")) {
            return self.formatLinkStatReply();
        }
        if (std.mem.startsWith(u8, cmd, "AT+LDACQ=")) {
            const arg = cmd["AT+LDACQ=".len..];
            const tier = std.fmt.parseInt(u8, arg, 10) catch return self.replyFmt("\r\nERROR\r\n", .{});
            if (tier > 3) return self.replyFmt("\r\nERROR\r\n", .{});
            self.ldac_quality_tier = tier;
            if (self.isConnected() and self.active_codec == .ldac) {
                self.bitrate_kbps = switch (tier) {
                    1 => 330,
                    2 => 660,
                    3 => 990,
                    else => 660,
                };
            }
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.startsWith(u8, cmd, "AT+SPKVOL=")) {
            const arg = cmd["AT+SPKVOL=".len..];
            const v = std.fmt.parseInt(u8, arg, 10) catch return self.replyFmt("\r\nERROR\r\n", .{});
            self.avrcp_spk_vol = @min(v, 127);
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.startsWith(u8, cmd, "AT+TRACKINFO=")) {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+PLAYPAUSE") or
            std.mem.eql(u8, cmd, "AT+FORWARD") or
            std.mem.eql(u8, cmd, "AT+BACKWARD") or
            std.mem.eql(u8, cmd, "AT+REBOOT"))
        {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        return self.replyFmt("\r\nERROR\r\n", .{});
    }

    fn formatScanReply(self: *FscBt1058) []const u8 {
        var pos: usize = 0;
        const head = std.fmt.bufPrint(self.tx_buf[pos..], "\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += head.len;
        for (self.peers[0..self.peer_len]) |p| {
            const line = std.fmt.bufPrint(
                self.tx_buf[pos..],
                "+SCAN={s},{d},{s}\r\n",
                .{ p.addr(), p.rssi_dbm, p.name() },
            ) catch return "\r\nERROR\r\n";
            pos += line.len;
        }
        const tail = std.fmt.bufPrint(self.tx_buf[pos..], "OK\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += tail.len;
        self.tx_len = pos;
        return self.tx_buf[0..pos];
    }

    fn formatPlistReply(self: *FscBt1058) []const u8 {
        var pos: usize = 0;
        const head = std.fmt.bufPrint(self.tx_buf[pos..], "\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += head.len;
        var slot: usize = 0;
        for (self.peers[0..self.peer_len]) |p| {
            if (!p.paired) continue;
            const line = std.fmt.bufPrint(
                self.tx_buf[pos..],
                "+PLIST={d},{s},{s}\r\n",
                .{ slot, p.addr(), p.name() },
            ) catch return "\r\nERROR\r\n";
            pos += line.len;
            slot += 1;
        }
        const tail = std.fmt.bufPrint(self.tx_buf[pos..], "OK\r\n", .{}) catch return "\r\nERROR\r\n";
        pos += tail.len;
        self.tx_len = pos;
        return self.tx_buf[0..pos];
    }

    fn handleA2dpConn(self: *FscBt1058, raw_addr: []const u8) []const u8 {
        var norm: [12]u8 = undefined;
        if (normalizeAddr(raw_addr, &norm) != 12) return self.replyFmt("\r\nERROR\r\n", .{});
        for (self.peers[0..self.peer_len], 0..) |p, idx| {
            if (std.mem.eql(u8, p.addr(), norm[0..12])) {
                self.clearLiveLinkMetrics();
                self.attachPeerIndex(idx);
                return self.replyFmt("\r\n+A2DPCONN={s},{s}\r\nOK\r\n", .{ p.addr(), p.name() });
            }
        }
        return self.replyFmt("\r\nERROR\r\n", .{});
    }

    fn formatLinkStatReply(self: *FscBt1058) []const u8 {
        const peer = self.connectedPeer() orelse return self.replyFmt("\r\n+LINKSTAT=DISCONNECTED\r\nOK\r\n", .{});
        const radio = self.radioTelemetry();
        var batt_buf: [8]u8 = undefined;
        const batt_str = if (radio.peer_battery_pct) |pct|
            (std.fmt.bufPrint(&batt_buf, "{d}", .{pct}) catch "NA")
        else
            "NA";
        return self.replyFmt(
            "\r\n+LINKSTAT=CONNECTED,{s},{s},{d},{d},{d},{d},{s},{d},{s}\r\nOK\r\n",
            .{
                peer.addr(),
                peer.name(),
                radio.rssi_dbm orelse peer.rssi_dbm,
                radio.tx_power_dbm orelse @as(i8, 4),
                radio.snr_db orelse deriveSnrFromRssi(peer.rssi_dbm),
                radio.link_quality_pct orelse deriveLqFromRssi(peer.rssi_dbm),
                (radio.codec orelse self.active_codec).label(),
                radio.bitrate_kbps orelse self.active_codec.defaultBitrateKbps(),
                batt_str,
            },
        );
    }

    pub fn telemetry(self: *const FscBt1058) Telemetry {
        const radio = self.radioTelemetry();
        return .{
            .powered = self.pwr_en,
            .ready = self.isReady(),
            .connected = self.isConnected(),
            .a2dp_native_rate = self.a2dp_native_rate,
            .a2dp_state = self.a2dp_state,
            .sample_rate_hz = self.sample_rate_hz,
            .codec = self.active_codec,
            .rssi_dbm = radio.rssi_dbm,
            .tx_power_dbm = radio.tx_power_dbm,
            .snr_db = radio.snr_db,
            .link_quality_pct = radio.link_quality_pct,
            .bitrate_kbps = radio.bitrate_kbps,
            .peer_battery_pct = radio.peer_battery_pct,
            .radio = radio,
            .command_count = self.command_count,
            .seq_violation_count = self.seq_violation_count,
            .fw_version = self.fwVersion(),
        };
    }
};

fn normalizeAddr(raw: []const u8, dst: *[12]u8) usize {
    var out_len: usize = 0;
    for (raw) |ch| {
        if (ch == ':' or ch == '-' or ch == ' ') continue;
        if (!std.ascii.isHex(ch) or out_len >= dst.len) return 0;
        dst[out_len] = std.ascii.toUpper(ch);
        out_len += 1;
    }
    return out_len;
}

fn deriveSnrFromRssi(rssi_dbm: i8) u8 {
    const diff: i16 = @as(i16, rssi_dbm) - @as(i16, -90);
    return @intCast(@max(diff, 0));
}

fn deriveLqFromRssi(rssi_dbm: i8) u8 {
    if (rssi_dbm >= -55) return 98;
    if (rssi_dbm >= -65) return 92;
    if (rssi_dbm >= -75) return 80;
    if (rssi_dbm >= -85) return 60;
    return 35;
}

test "FSC-BT1058 answers AT commands and enforces datasheet boot sequencing" {
    var bt = FscBt1058{};
    bt.setControlPins(false, false, false, 0);
    // Releasing RESET_N before PWR_EN counts as a sequence violation.
    bt.setControlPins(false, true, false, 5_000_000);
    try std.testing.expectEqual(@as(u32, 1), bt.seq_violation_count);

    // Releasing RESET_N after only 30 ms (and without >20 ms SYS_CTRL) violates boot sequence.
    bt.setControlPins(false, false, false, 8_000_000);
    bt.setControlPins(true, false, false, 10_000_000);
    bt.setControlPins(true, true, false, 40_000_000);
    try std.testing.expectEqual(@as(u32, 2), bt.seq_violation_count);

    // Datasheet-compliant sequence: PWR_EN=1 with RESET_N=0 >=100 ms, SYS_CTRL=1 >20 ms, then RESET_N=1.
    bt.setControlPins(false, false, false, 50_000_000);
    bt.setControlPins(true, false, false, 60_000_000);
    bt.setControlPins(true, false, true, 120_000_000); // SYS_CTRL=1 while RESET_N=0 (valid!)
    bt.setControlPins(true, true, true, 165_000_000); // 105 ms reset hold, 45 ms SYS_CTRL pulse
    try std.testing.expectEqual(@as(u32, 2), bt.seq_violation_count);
    try std.testing.expect(bt.isReady());

    var out: [256]u8 = undefined;
    const n1 = bt.feedSlice("AT+VER\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n1], "FSC-BT1058") != null);

    const n2 = bt.feedSlice("AT+A2DPRES=0\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n2], "OK") != null);
    bt.setStreamState(.streaming, 96_000);
    try std.testing.expectEqual(@as(u32, 96_000), bt.telemetry().sample_rate_hz);
}

test "FSC-BT1058 SCAN, PLIST, A2DPCONN, CODEC, RSSI, LINKSTAT, and A2DPDISC match radio telemetry" {
    var bt = FscBt1058{};
    var out: [768]u8 = undefined;

    // Disconnected telemetry is strictly null.
    try std.testing.expectEqual(@as(?i8, null), bt.telemetry().rssi_dbm);
    try std.testing.expectEqual(@as(?u8, null), bt.telemetry().snr_db);

    var n = bt.feedSlice("AT+RSSI\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+RSSI=NONE\r\nOK\r\n", out[0..n]);
    n = bt.feedSlice("AT+LINKSTAT\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+LINKSTAT=DISCONNECTED\r\nOK\r\n", out[0..n]);
    n = bt.feedSlice("AT+CODEC\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+CODEC=NONE\r\nOK\r\n", out[0..n]);

    // Scan lists all peers; PLIST lists only paired peers.
    n = bt.feedSlice("AT+SCAN\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "+SCAN=020000001001,-58,Studio-Headphones\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "+SCAN=020000001002,-66,Reference-IEM\r\n") != null);

    n = bt.feedSlice("AT+PLIST\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "+PLIST=0,020000001001,Studio-Headphones\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n], "Reference-IEM") == null);

    // Connect using colon-separated BD_ADDR format and verify live telemetry.
    n = bt.feedSlice("AT+A2DPCONN=02:00:00:00:10:02\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+A2DPCONN=020000001002,Reference-IEM\r\nOK\r\n", out[0..n]);
    try std.testing.expect(bt.isConnected());

    // Host overrides exact RF metrics matching #2496/#2497 tests.
    bt.setLinkTelemetry(-62, 2, 28, 94, .ldac, 990, 77);
    n = bt.feedSlice("AT+RSSI\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+RSSI=-62,2,28,94\r\nOK\r\n", out[0..n]);

    n = bt.feedSlice("AT+CODEC\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+CODEC=LDAC,990,48000\r\nOK\r\n", out[0..n]);

    n = bt.feedSlice("AT+LINKSTAT\r\n", &out);
    try std.testing.expectEqualStrings(
        "\r\n+LINKSTAT=CONNECTED,020000001002,Reference-IEM,-62,2,28,94,LDAC,990,77\r\nOK\r\n",
        out[0..n],
    );

    const t = bt.telemetry();
    try std.testing.expectEqual(@as(?i8, -62), t.radio.rssi_dbm);
    try std.testing.expectEqual(@as(?i8, 2), t.radio.tx_power_dbm);
    try std.testing.expectEqual(@as(?u8, 28), t.radio.snr_db);
    try std.testing.expectEqual(@as(?u8, 94), t.radio.link_quality_pct);
    try std.testing.expectEqual(@as(?BtCodec, .ldac), t.radio.codec);
    try std.testing.expectEqual(@as(?u16, 990), t.radio.bitrate_kbps);
    try std.testing.expectEqual(@as(?u8, 77), t.radio.peer_battery_pct);

    // Disconnect clears live telemetry back to null.
    n = bt.feedSlice("AT+A2DPDISC\r\n", &out);
    try std.testing.expectEqualStrings("\r\n+A2DPDISC=OK\r\nOK\r\n", out[0..n]);
    try std.testing.expect(!bt.isConnected());
    try std.testing.expectEqual(@as(?i8, null), bt.telemetry().radio.rssi_dbm);
}

test "FSC-BT1058 host setConnectedPeer, sciFeedThunk, and overlong AT recovery" {
    var bt = FscBt1058{};
    bt.setControlPins(false, false, false, 0);
    bt.setControlPins(true, false, false, 10_000_000);
    bt.setControlPins(true, false, true, 80_000_000);
    bt.setControlPins(true, true, true, 120_000_000);
    try std.testing.expectEqual(@as(u32, 0), bt.seq_violation_count);

    bt.setConnectedPeer("02:00:00:00:10:55", "Balanced-Monitor", .aptx_lossless, null);
    var out: [256]u8 = undefined;
    const n_stat = bt.feedSlice("AT+LINKSTAT\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n_stat], "Balanced-Monitor") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n_stat], ",aptX_Lossless,1100,NA\r\n") != null);

    // Reject overlong line cleanly and recover.
    var long_cmd: [120]u8 = @splat('A');
    long_cmd[0] = 'A';
    long_cmd[1] = 'T';
    long_cmd[118] = '\r';
    long_cmd[119] = '\n';

    const n1 = bt.feedSlice(&long_cmd, &out);
    try std.testing.expectEqualStrings("\r\nERROR\r\n", out[0..n1]);

    // Drive AT via sciFeedThunk directly (SCI5 Device.feedFn contract).
    _ = FscBt1058.sciFeedThunk(&bt, 'A');
    _ = FscBt1058.sciFeedThunk(&bt, 'T');
    try std.testing.expectEqualStrings("\r\nOK\r\n", FscBt1058.sciFeedThunk(&bt, '\r'));
}
