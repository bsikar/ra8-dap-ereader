//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Unified zero-heap RFC 8259 JSON device state persistence (`/STATE/DEVICE.JSN`),
//! consolidating Reader, DAP, Recent Activity, and Power Governor state into one
//! human-readable, FAT32 8.3-compatible JSON file (replacing bespoke R8RD, R8DP,
//! R8RC, and RPWR binary codecs). Freestanding Cortex-M85 compatible.

const std = @import("std");

pub const state_file_path: []const u8 = "/STATE/DEVICE.JSN";
pub const state_file_name: []const u8 = "DEVICE.JSN";
pub const json_version: u16 = 1;
pub const max_bookmarks: usize = 16;
pub const max_recent: usize = 8;
pub const max_json_bytes: usize = 2048;

pub const StateError = error{
    BufferTooSmall,
    InvalidJson,
    UnsupportedVersion,
    CorruptState,
};

pub const ReaderStateRecord = struct {
    book_id_64: u64 = 0,
    chapter_index: u16 = 0,
    page_index: u16 = 0,
    scroll_y_px: u32 = 0,
    auto_open_last_book: bool = false,
    bookmark_count: u8 = 0,
    bookmarks: [max_bookmarks]u16 = @splat(0),
    active_path_buf: [64]u8 = @splat(0),
    active_path_len: u8 = 0,

    pub fn activePath(self: *const ReaderStateRecord) []const u8 {
        return self.active_path_buf[0..self.active_path_len];
    }

    pub fn setActivePath(self: *ReaderStateRecord, path: []const u8) void {
        const n = @min(path.len, self.active_path_buf.len);
        @memset(&self.active_path_buf, 0);
        @memcpy(self.active_path_buf[0..n], path[0..n]);
        self.active_path_len = @intCast(n);
    }
};

pub const OutputProfileRecord = struct {
    volume_half_db: i16 = -90,
    max_volume_lock: u8 = 199,
    high_gain: bool = false,
    amp_mode: u8 = 0,
    eq_preset: u8 = 0,
    dac_filter: u8 = 0,
};

pub const DapStateRecord = struct {
    volume_half_db: i16 = -90,
    route: u8 = 0,
    amp_mode: u8 = 0,
    eq_preset: u8 = 0,
    dac_filter: u8 = 0,
    last_track_id: u32 = 0,
    resume_pos_ms: u32 = 0,
    balance_half_db: i8 = 0,
    mono_downmix: bool = false,
    max_volume_lock: u8 = 199,
    quiet_mic_mode: bool = true,
    sleep_cover_mode: u8 = 0, // 0=Auto, 1=Book, 2=NowPlaying, 3=Minimal
    has_custom_peq: bool = false,
    peq_preamp_tenth_db: i16 = 0,
    peq_gain_tenth_db: [10]i16 = @splat(0),
    peq_freq_hz: [10]u16 = .{ 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 },
    peq_q_milli: [10]u16 = .{ 707, 1414, 1414, 1414, 1414, 1414, 1414, 1414, 1414, 707 },
    peq_kind: [10]u8 = .{ 2, 1, 1, 1, 1, 1, 1, 1, 1, 3 },
    route_profiles: [4]OutputProfileRecord = @splat(.{}),
    last_bt_addr_buf: [20]u8 = @splat(0),
    last_bt_addr_len: u8 = 0,

    pub fn lastBtAddr(self: *const DapStateRecord) ?[]const u8 {
        return if (self.last_bt_addr_len == 0) null else self.last_bt_addr_buf[0..self.last_bt_addr_len];
    }

    pub fn setLastBtAddr(self: *DapStateRecord, addr: []const u8) void {
        const n = @min(addr.len, self.last_bt_addr_buf.len);
        @memset(&self.last_bt_addr_buf, 0);
        @memcpy(self.last_bt_addr_buf[0..n], addr[0..n]);
        self.last_bt_addr_len = @intCast(n);
    }
};

pub const RecentEntryWire = struct {
    kind: u8 = 0,
    app_id_buf: [16]u8 = @splat(0),
    app_id_len: u8 = 0,
    label_buf: [32]u8 = @splat(0),
    label_len: u8 = 0,
    timestamp_s: u64 = 0,

    pub fn appId(self: *const RecentEntryWire) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }

    pub fn label(self: *const RecentEntryWire) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn init(kind: u8, app_id: []const u8, lbl: []const u8, ts_s: u64) RecentEntryWire {
        var e = RecentEntryWire{ .kind = kind, .timestamp_s = ts_s };
        const an = @min(app_id.len, e.app_id_buf.len);
        const ln = @min(lbl.len, e.label_buf.len);
        @memcpy(e.app_id_buf[0..an], app_id[0..an]);
        @memcpy(e.label_buf[0..ln], lbl[0..ln]);
        e.app_id_len = @intCast(an);
        e.label_len = @intCast(ln);
        return e;
    }
};

pub const RecentStateRecord = struct {
    count: u8 = 0,
    entries: [max_recent]RecentEntryWire = @splat(.{}),
};

pub const PowerStateRecord = struct {
    profile: u8 = 1,
    charge_limit_80_pct: bool = false,
    hall_cover_enabled: bool = true,
    custom_sleep_timeout_s: u16 = 0,
    custom_deep_standby_s: u16 = 0,
    frontlight_cap_override_permille: u16 = 0,
    lifetime_wfi_ms: u64 = 0,
    sleep_entry_count: u32 = 0,
};

/// Single unified device state container persisted atomically at `/STATE/DEVICE.JSN`.
pub const FrontlightStateRecord = struct {
    cool_pct: u8 = 40,
    warm_pct: u8 = 35,
    enabled: bool = true,
    auto_enabled: bool = false,
};

/// Persisted UI, display, clock, and radio convenience preferences (optional `"ui"` section, v1-compatible).
pub const UiStateRecord = struct {
    theme_preset: u8 = 0, // 0=epaper_light, 1=epaper_dark, 2=hc_light, 3=hc_dark
    simple_mode: bool = true,
    vol_0_100: bool = true,
    temp_fahrenheit: bool = false,
    clock_24h: bool = true,
    tz_offset_min: i16 = 0,
    wifi_country_idx: u8 = 0,
    oobe_done: bool = false,
    airplane_mode: bool = false,
    rotation_locked: bool = false,
    orientation: u8 = 0,
    refresh_pref: u8 = 1,
    gc16_cadence: u8 = 6,
    sleep_mode: u8 = 0,
    vcom_mv: i16 = -1500,
    gamma_idx: u8 = 1,
    pin_enabled: bool = false,
};

/// Single unified device state container persisted atomically at `/STATE/DEVICE.JSN`.
pub const DeviceState = struct {
    has_reader: bool = false,
    reader: ReaderStateRecord = .{},
    has_dap: bool = false,
    dap: DapStateRecord = .{},
    has_recent: bool = false,
    recent: RecentStateRecord = .{},
    has_power: bool = false,
    power: PowerStateRecord = .{},
    has_frontlight: bool = false,
    frontlight: FrontlightStateRecord = .{},
    has_ui: bool = false,
    ui: UiStateRecord = .{},

    /// Encodes all populated subsystems into compact RFC 8259 JSON (zero heap).
    pub noinline fn encode(self: *const DeviceState, out: []u8) StateError![]const u8 {
        var pos: usize = 0;
        pos = try appendStr(out, pos, "{\"version\":");
        pos = try appendU64(out, pos, json_version);

        if (self.has_reader) {
            const r = &self.reader;
            pos = try appendKvU64(out, pos, ",\"reader\":{\"book_id\":", r.book_id_64);
            pos = try appendKvU64(out, pos, ",\"ch\":", r.chapter_index);
            pos = try appendKvU64(out, pos, ",\"page\":", r.page_index);
            pos = try appendStr(out, pos, ",\"bookmarks\":[");
            const bcnt = @min(r.bookmark_count, max_bookmarks);
            for (r.bookmarks[0..bcnt], 0..) |bm, idx| {
                if (idx > 0) pos = try appendStr(out, pos, ",");
                pos = try appendU64(out, pos, bm);
            }
            pos = try appendKvStr(out, pos, "],\"path\":\"", r.activePath());
            if (r.scroll_y_px > 0) pos = try appendKvU64(out, pos, ",\"sy\":", r.scroll_y_px);
            if (r.auto_open_last_book) pos = try appendStr(out, pos, ",\"auto_open\":true");
            pos = try appendStr(out, pos, "}");
        }

        if (self.has_dap) {
            const d = &self.dap;
            pos = try appendStr(out, pos, ",\"dap\":{\"vol_half_db\":");
            pos = try appendI64(out, pos, d.volume_half_db);
            pos = try appendKvU64(out, pos, ",\"route\":", d.route);
            pos = try appendKvU64(out, pos, ",\"amp\":", d.amp_mode);
            pos = try appendKvU64(out, pos, ",\"eq\":", d.eq_preset);
            pos = try appendKvU64(out, pos, ",\"filter\":", d.dac_filter);
            pos = try appendKvU64(out, pos, ",\"track_id\":", d.last_track_id);
            pos = try appendKvU64(out, pos, ",\"pos_ms\":", d.resume_pos_ms);
            pos = try appendStr(out, pos, "}");
        }

        if (self.has_recent) {
            const rc = &self.recent;
            pos = try appendStr(out, pos, ",\"recent\":[");
            const rcnt = @min(rc.count, max_recent);
            for (rc.entries[0..rcnt], 0..) |*e, idx| {
                if (idx > 0) pos = try appendStr(out, pos, ",");
                pos = try appendKvU64(out, pos, "{\"kind\":", e.kind);
                pos = try appendKvStr(out, pos, ",\"app\":\"", e.appId());
                pos = try appendKvStr(out, pos, ",\"label\":\"", e.label());
                pos = try appendKvU64(out, pos, ",\"ts\":", e.timestamp_s);
                pos = try appendStr(out, pos, "}");
            }
            pos = try appendStr(out, pos, "]");
        }

        if (self.has_power) {
            const p = &self.power;
            pos = try appendKvU64(out, pos, ",\"power\":{\"profile\":", p.profile);
            pos = try appendKvBool(out, pos, ",\"limit_80\":", p.charge_limit_80_pct);
            pos = try appendKvBool(out, pos, ",\"hall\":", p.hall_cover_enabled);
            pos = try appendKvU64(out, pos, ",\"sleep_s\":", p.custom_sleep_timeout_s);
            pos = try appendKvU64(out, pos, ",\"deep_s\":", p.custom_deep_standby_s);
            pos = try appendKvU64(out, pos, ",\"fl_cap\":", p.frontlight_cap_override_permille);
            pos = try appendKvU64(out, pos, ",\"wfi_ms\":", p.lifetime_wfi_ms);
            pos = try appendKvU64(out, pos, ",\"sleeps\":", p.sleep_entry_count);
            pos = try appendStr(out, pos, "}");
        }

        if (self.has_frontlight) {
            const fl = &self.frontlight;
            pos = try appendKvU64(out, pos, ",\"fl\":{\"cool\":", @min(fl.cool_pct, 100));
            pos = try appendKvU64(out, pos, ",\"warm\":", @min(fl.warm_pct, 100));
            pos = try appendKvBool(out, pos, ",\"en\":", fl.enabled);
            pos = try appendKvBool(out, pos, ",\"auto\":", fl.auto_enabled);
            pos = try appendStr(out, pos, "}");
        }

        if (self.has_ui) {
            const u = &self.ui;
            pos = try appendKvU64(out, pos, ",\"ui\":{\"theme\":", u.theme_preset);
            pos = try appendKvBool(out, pos, ",\"simple\":", u.simple_mode);
            pos = try appendKvBool(out, pos, ",\"v100\":", u.vol_0_100);
            pos = try appendKvBool(out, pos, ",\"tf\":", u.temp_fahrenheit);
            pos = try appendKvBool(out, pos, ",\"c24\":", u.clock_24h);
            pos = try appendStr(out, pos, ",\"tz\":");
            pos = try appendI64(out, pos, u.tz_offset_min);
            pos = try appendKvU64(out, pos, ",\"cc\":", u.wifi_country_idx);
            pos = try appendKvBool(out, pos, ",\"oobe\":", u.oobe_done);
            pos = try appendKvBool(out, pos, ",\"air\":", u.airplane_mode);
            pos = try appendKvBool(out, pos, ",\"rlk\":", u.rotation_locked);
            pos = try appendKvU64(out, pos, ",\"ori\":", u.orientation);
            pos = try appendKvU64(out, pos, ",\"ref\":", u.refresh_pref);
            pos = try appendKvU64(out, pos, ",\"gc16\":", u.gc16_cadence);
            pos = try appendKvU64(out, pos, ",\"slp\":", u.sleep_mode);
            pos = try appendStr(out, pos, ",\"vcom\":");
            pos = try appendI64(out, pos, u.vcom_mv);
            pos = try appendKvU64(out, pos, ",\"gam\":", u.gamma_idx);
            pos = try appendKvBool(out, pos, ",\"pin\":", u.pin_enabled);
            pos = try appendStr(out, pos, "}");
        }

        pos = try appendStr(out, pos, "}");
        return out[0..pos];
    }

    /// Parses `/STATE/DEVICE.JSN` into `out` atomically (leaves `out` untouched on error).
    pub noinline fn decodeInto(data: []const u8, out: *DeviceState) StateError!void {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (!isBalancedJsonObject(trimmed)) {
            return error.InvalidJson;
        }
        const ver = parseJsonU16(trimmed, "version") orelse return error.InvalidJson;
        if (ver != json_version) return error.UnsupportedVersion;

        var parsed = DeviceState{};

        if (try extractJsonObject(trimmed, "reader")) |robj| {
            var r = ReaderStateRecord{
                .book_id_64 = parseJsonU64(robj, "book_id") orelse return error.InvalidJson,
                .chapter_index = parseJsonU16(robj, "ch") orelse return error.InvalidJson,
                .page_index = parseJsonU16(robj, "page") orelse return error.InvalidJson,
            };
            if (try extractJsonArray(robj, "bookmarks")) |bm_arr| {
                var cur: usize = 0;
                while (nextJsonU16(bm_arr, &cur)) |bm| {
                    if (r.bookmark_count >= max_bookmarks) return error.CorruptState;
                    r.bookmarks[r.bookmark_count] = bm;
                    r.bookmark_count += 1;
                }
                if (!isOnlyWsAndCommas(bm_arr[cur..])) return error.InvalidJson;
            }
            const raw_path = extractJsonStringRaw(robj, "path") orelse return error.InvalidJson;
            const path = try unescapeJsonString(raw_path, &r.active_path_buf);
            r.active_path_len = @intCast(path.len);
            if (parseJsonU32(robj, "sy")) |sy| r.scroll_y_px = sy;
            if (parseJsonBool(robj, "auto_open")) |ao| r.auto_open_last_book = ao;
            parsed.has_reader = true;
            parsed.reader = r;
        }

        if (try extractJsonObject(trimmed, "dap")) |dobj| {
            parsed.dap = .{
                .volume_half_db = parseJsonI16(dobj, "vol_half_db") orelse return error.InvalidJson,
                .route = parseJsonU8(dobj, "route") orelse return error.InvalidJson,
                .amp_mode = parseJsonU8(dobj, "amp") orelse return error.InvalidJson,
                .eq_preset = parseJsonU8(dobj, "eq") orelse return error.InvalidJson,
                .dac_filter = parseJsonU8(dobj, "filter") orelse return error.InvalidJson,
                .last_track_id = parseJsonU32(dobj, "track_id") orelse return error.InvalidJson,
                .resume_pos_ms = parseJsonU32(dobj, "pos_ms") orelse return error.InvalidJson,
            };
            parsed.has_dap = true;
        }

        if (try extractJsonArray(trimmed, "recent")) |rc_arr| {
            var cur: usize = 0;
            while (nextJsonObject(rc_arr, &cur)) |eobj| {
                if (parsed.recent.count >= max_recent) return error.CorruptState;
                var e = RecentEntryWire{
                    .kind = parseJsonU8(eobj, "kind") orelse return error.InvalidJson,
                    .timestamp_s = parseJsonU64(eobj, "ts") orelse return error.InvalidJson,
                };
                const raw_app = extractJsonStringRaw(eobj, "app") orelse return error.InvalidJson;
                const raw_lbl = extractJsonStringRaw(eobj, "label") orelse return error.InvalidJson;
                const app = try unescapeJsonString(raw_app, &e.app_id_buf);
                const lbl = try unescapeJsonString(raw_lbl, &e.label_buf);
                e.app_id_len = @intCast(app.len);
                e.label_len = @intCast(lbl.len);
                parsed.recent.entries[parsed.recent.count] = e;
                parsed.recent.count += 1;
            }
            if (!isOnlyWsAndCommas(rc_arr[cur..])) return error.InvalidJson;
            parsed.has_recent = true;
        }

        if (try extractJsonObject(trimmed, "power")) |pobj| {
            const prof = parseJsonU8(pobj, "profile") orelse return error.InvalidJson;
            if (prof > 2) return error.CorruptState;
            parsed.power = .{
                .profile = prof,
                .charge_limit_80_pct = parseJsonBool(pobj, "limit_80") orelse return error.InvalidJson,
                .hall_cover_enabled = parseJsonBool(pobj, "hall") orelse return error.InvalidJson,
                .custom_sleep_timeout_s = parseJsonU16(pobj, "sleep_s") orelse return error.InvalidJson,
                .custom_deep_standby_s = parseJsonU16(pobj, "deep_s") orelse return error.InvalidJson,
                .frontlight_cap_override_permille = parseJsonU16(pobj, "fl_cap") orelse return error.InvalidJson,
                .lifetime_wfi_ms = parseJsonU64(pobj, "wfi_ms") orelse return error.InvalidJson,
                .sleep_entry_count = parseJsonU32(pobj, "sleeps") orelse return error.InvalidJson,
            };
            parsed.has_power = true;
        }

        if (try extractJsonObject(trimmed, "fl")) |flobj| {
            const cool = parseJsonU8(flobj, "cool") orelse return error.InvalidJson;
            const warm = parseJsonU8(flobj, "warm") orelse return error.InvalidJson;
            if (cool > 100 or warm > 100) return error.CorruptState;
            parsed.frontlight = .{
                .cool_pct = cool,
                .warm_pct = warm,
                .enabled = parseJsonBool(flobj, "en") orelse return error.InvalidJson,
                .auto_enabled = parseJsonBool(flobj, "auto") orelse false,
            };
            parsed.has_frontlight = true;
        }

        if (try extractJsonObject(trimmed, "ui")) |uobj| {
            parsed.ui = .{
                .theme_preset = parseJsonU8(uobj, "theme") orelse 0,
                .simple_mode = parseJsonBool(uobj, "simple") orelse true,
                .vol_0_100 = parseJsonBool(uobj, "v100") orelse true,
                .temp_fahrenheit = parseJsonBool(uobj, "tf") orelse false,
                .clock_24h = parseJsonBool(uobj, "c24") orelse true,
                .tz_offset_min = std.math.clamp(parseJsonI16(uobj, "tz") orelse 0, -720, 840),
                .wifi_country_idx = parseJsonU8(uobj, "cc") orelse 0,
                .oobe_done = parseJsonBool(uobj, "oobe") orelse false,
                .airplane_mode = parseJsonBool(uobj, "air") orelse false,
                .rotation_locked = parseJsonBool(uobj, "rlk") orelse false,
                .orientation = @min(parseJsonU8(uobj, "ori") orelse 0, 3),
                .refresh_pref = @min(parseJsonU8(uobj, "ref") orelse 1, 2),
                .gc16_cadence = std.math.clamp(parseJsonU8(uobj, "gc16") orelse 6, 1, 20),
                .sleep_mode = @min(parseJsonU8(uobj, "slp") orelse 0, 4),
                .vcom_mv = std.math.clamp(parseJsonI16(uobj, "vcom") orelse -1500, -3000, -500),
                .gamma_idx = @min(parseJsonU8(uobj, "gam") orelse 1, 2),
                .pin_enabled = parseJsonBool(uobj, "pin") orelse false,
            };
            parsed.has_ui = true;
        }

        out.* = parsed;
    }

    pub fn decode(data: []const u8) StateError!DeviceState {
        var st = DeviceState{};
        try decodeInto(data, &st);
        return st;
    }
};

pub noinline fn appendKvU64(out: []u8, pos: usize, prefix: []const u8, val: u64) StateError!usize {
    const p1 = try appendStr(out, pos, prefix);
    return appendU64(out, p1, val);
}

pub noinline fn appendKvBool(out: []u8, pos: usize, prefix: []const u8, val: bool) StateError!usize {
    const p1 = try appendStr(out, pos, prefix);
    return appendStr(out, p1, if (val) "true" else "false");
}

pub noinline fn appendKvStr(out: []u8, pos: usize, prefix: []const u8, val: []const u8) StateError!usize {
    const p1 = try appendStr(out, pos, prefix);
    const p2 = try appendJsonEscaped(out, p1, val);
    return appendStr(out, p2, "\"");
}

pub noinline fn appendStr(out: []u8, pos: usize, s: []const u8) StateError!usize {
    if (pos > out.len or s.len > out.len - pos) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + s.len], s);
    return pos + s.len;
}

pub noinline fn appendU64(out: []u8, pos: usize, val: u64) StateError!usize {
    var tmp: [20]u8 = undefined;
    var v = val;
    var i: usize = tmp.len;
    while (true) {
        i -= 1;
        tmp[i] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    return appendStr(out, pos, tmp[i..]);
}

pub noinline fn appendI64(out: []u8, pos: usize, val: i64) StateError!usize {
    var p = pos;
    if (val < 0) {
        p = try appendStr(out, p, "-");
        return appendU64(out, p, @intCast(-@as(i128, val)));
    }
    return appendU64(out, p, @intCast(val));
}

pub noinline fn appendJsonEscaped(out: []u8, start_pos: usize, s: []const u8) StateError!usize {
    var pos = start_pos;
    const hex = "0123456789abcdef";
    for (s) |ch| {
        switch (ch) {
            '"' => pos = try appendStr(out, pos, "\\\""),
            '\\' => pos = try appendStr(out, pos, "\\\\"),
            '\n' => pos = try appendStr(out, pos, "\\n"),
            '\r' => pos = try appendStr(out, pos, "\\r"),
            '\t' => pos = try appendStr(out, pos, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                const esc = [_]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F] };
                pos = try appendStr(out, pos, &esc);
            },
            else => {
                if (pos >= out.len) return error.BufferTooSmall;
                out[pos] = ch;
                pos += 1;
            },
        }
    }
    return pos;
}

fn isBalancedJsonObject(s: []const u8) bool {
    if (s.len < 2 or s[0] != '{' or s[s.len - 1] != '}') return false;
    var depth: usize = 0;
    var in_str = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str) {
            if (c < 0x20) return false;
            if (c == '\\') {
                if (i + 1 >= s.len) return false;
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '{' or c == '[') {
            depth += 1;
        } else if (c == '}' or c == ']') {
            if (depth == 0) return false;
            depth -= 1;
            if (depth == 0 and i != s.len - 1) return false;
        }
    }
    return !in_str and depth == 0;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

pub fn isOnlyWsAndCommas(s: []const u8) bool {
    for (s) |c| {
        if (!isWs(c) and c != ',') return false;
    }
    return true;
}

pub fn findKeyVal(obj: []const u8, key: []const u8) ?usize {
    var i: usize = 0;
    var depth: usize = 0;
    while (i < obj.len) {
        const c = obj[i];
        if (c == '"') {
            const start = i + 1;
            i += 1;
            while (i < obj.len) : (i += 1) {
                if (obj[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (obj[i] == '"') break;
            }
            if (i >= obj.len) return null;
            const k = obj[start..i];
            i += 1;
            var j = i;
            while (j < obj.len and isWs(obj[j])) : (j += 1) {}
            if (j < obj.len and obj[j] == ':') {
                if (depth == 1 and std.mem.eql(u8, k, key)) {
                    j += 1;
                    while (j < obj.len and isWs(obj[j])) : (j += 1) {}
                    return if (j < obj.len) j else null;
                }
                i = j + 1;
            }
            continue;
        }
        if (c == '{' or c == '[') depth += 1 else if ((c == '}' or c == ']') and depth > 0) depth -= 1;
        i += 1;
    }
    return null;
}

pub noinline fn parseJsonU64(obj: []const u8, key: []const u8) ?u64 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len or !std.ascii.isDigit(obj[i])) return null;
    var acc: u64 = 0;
    while (i < obj.len and std.ascii.isDigit(obj[i])) : (i += 1) {
        const mul = @mulWithOverflow(acc, 10);
        if (mul[1] != 0) return null;
        const add = @addWithOverflow(mul[0], @as(u64, obj[i] - '0'));
        if (add[1] != 0) return null;
        acc = add[0];
    }
    return acc;
}

pub noinline fn parseJsonU32(obj: []const u8, key: []const u8) ?u32 {
    return std.math.cast(u32, parseJsonU64(obj, key) orelse return null);
}

noinline fn parseJsonU16(obj: []const u8, key: []const u8) ?u16 {
    return std.math.cast(u16, parseJsonU64(obj, key) orelse return null);
}

noinline fn parseJsonU8(obj: []const u8, key: []const u8) ?u8 {
    return std.math.cast(u8, parseJsonU64(obj, key) orelse return null);
}

noinline fn parseJsonI16(obj: []const u8, key: []const u8) ?i16 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len) return null;
    var neg = false;
    if (obj[i] == '-') {
        neg = true;
        i += 1;
    }
    if (i >= obj.len or !std.ascii.isDigit(obj[i])) return null;
    var acc: i32 = 0;
    while (i < obj.len and std.ascii.isDigit(obj[i])) : (i += 1) {
        acc = acc * 10 + @as(i32, obj[i] - '0');
        if (acc > 32768) return null;
    }
    const signed: i32 = if (neg) -acc else acc;
    return std.math.cast(i16, signed);
}

noinline fn parseJsonBool(obj: []const u8, key: []const u8) ?bool {
    const i = findKeyVal(obj, key) orelse return null;
    if (std.mem.startsWith(u8, obj[i..], "true")) return true;
    if (std.mem.startsWith(u8, obj[i..], "false")) return false;
    return null;
}

pub noinline fn extractJsonStringRaw(obj: []const u8, key: []const u8) ?[]const u8 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < obj.len) : (i += 1) {
        if (obj[i] == '\\') {
            if (i + 1 >= obj.len) return null;
            i += 1;
            continue;
        }
        if (obj[i] == '"') return obj[start..i];
    }
    return null;
}

fn extractJsonDelimited(obj: []const u8, key: []const u8, open: u8, close: u8) StateError!?[]const u8 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != open) return error.InvalidJson;
    const start = i;
    var depth: usize = 0;
    var in_str = false;
    while (i < obj.len) : (i += 1) {
        const c = obj[i];
        if (in_str) {
            if (c == '\\') {
                if (i + 1 >= obj.len) return error.InvalidJson;
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') in_str = true else if (c == open) depth += 1 else if (c == close) {
            if (depth == 0) return error.InvalidJson;
            depth -= 1;
            if (depth == 0) return obj[start .. i + 1];
        }
    }
    return error.InvalidJson;
}

noinline fn extractJsonObject(obj: []const u8, key: []const u8) StateError!?[]const u8 {
    return extractJsonDelimited(obj, key, '{', '}');
}

pub noinline fn extractJsonArray(obj: []const u8, key: []const u8) StateError!?[]const u8 {
    const wrapped = (try extractJsonDelimited(obj, key, '[', ']')) orelse return null;
    return wrapped[1 .. wrapped.len - 1];
}

pub noinline fn nextJsonObject(arr: []const u8, cursor: *usize) ?[]const u8 {
    var i = cursor.*;
    while (i < arr.len and (isWs(arr[i]) or arr[i] == ',')) : (i += 1) {}
    if (i >= arr.len or arr[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    var in_str = false;
    while (i < arr.len) : (i += 1) {
        const c = arr[i];
        if (in_str) {
            if (c == '\\') {
                if (i + 1 >= arr.len) return null;
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') in_str = true else if (c == '{') depth += 1 else if (c == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) {
                cursor.* = i + 1;
                return arr[start .. i + 1];
            }
        }
    }
    return null;
}

fn nextJsonU16(arr: []const u8, cursor: *usize) ?u16 {
    var i = cursor.*;
    while (i < arr.len and (isWs(arr[i]) or arr[i] == ',')) : (i += 1) {}
    if (i >= arr.len or !std.ascii.isDigit(arr[i])) return null;
    var acc: u32 = 0;
    while (i < arr.len and std.ascii.isDigit(arr[i])) : (i += 1) {
        acc = acc * 10 + (arr[i] - '0');
        if (acc > std.math.maxInt(u16)) return null;
    }
    cursor.* = i;
    return @intCast(acc);
}

pub noinline fn unescapeJsonString(raw: []const u8, out: []u8) StateError![]const u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            if (raw.len - i < 2) return error.InvalidJson;
            const esc = raw[i + 1];
            switch (esc) {
                '"', '\\', '/' => {
                    if (out_i < out.len) {
                        out[out_i] = esc;
                        out_i += 1;
                    }
                    i += 2;
                },
                'b', 'f', 'n', 'r', 't' => {
                    const ch: u8 = switch (esc) {
                        'b' => 0x08,
                        'f' => 0x0C,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => unreachable,
                    };
                    if (out_i < out.len) {
                        out[out_i] = ch;
                        out_i += 1;
                    }
                    i += 2;
                },
                'u' => {
                    if (raw.len - i < 6) return error.InvalidJson;
                    var cp: u21 = 0;
                    for (raw[i + 2 .. i + 6]) |c| {
                        const d: u21 = switch (c) {
                            '0'...'9' => c - '0',
                            'a'...'f' => c - 'a' + 10,
                            'A'...'F' => c - 'A' + 10,
                            else => return error.InvalidJson,
                        };
                        cp = (cp << 4) | d;
                    }
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch return error.InvalidJson;
                    if (out_i + ulen <= out.len) {
                        @memcpy(out[out_i .. out_i + ulen], ubuf[0..ulen]);
                        out_i += ulen;
                    }
                    i += 6;
                },
                else => return error.InvalidJson,
            }
        } else {
            if (raw[i] < 0x20) return error.InvalidJson;
            if (out_i < out.len) {
                out[out_i] = raw[i];
                out_i += 1;
            }
            i += 1;
        }
    }
    return out[0..out_i];
}

test "DeviceState unified JSON roundtrips reader, dap, recent, and power and rejects corruption" {
    var st = DeviceState{
        .has_reader = true,
        .reader = .{
            .book_id_64 = 0xDEAD_BEEF_1234_5678,
            .chapter_index = 4,
            .page_index = 123,
            .bookmark_count = 2,
        },
        .has_dap = true,
        .dap = .{
            .volume_half_db = -36,
            .route = 1,
            .amp_mode = 2,
            .eq_preset = 3,
            .dac_filter = 4,
            .last_track_id = 42,
            .resume_pos_ms = 98_765,
        },
        .has_recent = true,
        .recent = .{ .count = 2 },
        .has_power = true,
        .power = .{
            .profile = 2,
            .charge_limit_80_pct = true,
            .hall_cover_enabled = false,
            .custom_sleep_timeout_s = 90,
            .custom_deep_standby_s = 600,
            .frontlight_cap_override_permille = 800,
            .lifetime_wfi_ms = 45_678,
            .sleep_entry_count = 7,
        },
    };
    st.reader.bookmarks[0] = 12;
    st.reader.bookmarks[1] = 89;
    st.reader.setActivePath("/BOOKS/DUNE.EPUB");
    st.recent.entries[0] = RecentEntryWire.init(1, "reader", "Dune", 1000);
    st.recent.entries[1] = RecentEntryWire.init(3, "camera", "IMG_0001.JPG", 2000);

    var buf: [max_json_bytes]u8 = undefined;
    const enc = try st.encode(&buf);
    try std.testing.expectEqual(@as(u8, '{'), enc[0]);
    try std.testing.expectEqual(@as(u8, '}'), enc[enc.len - 1]);

    const dec = try DeviceState.decode(enc);
    try std.testing.expect(dec.has_reader and dec.has_dap and dec.has_recent and dec.has_power);
    try std.testing.expectEqual(st.reader.book_id_64, dec.reader.book_id_64);
    try std.testing.expectEqual(st.reader.page_index, dec.reader.page_index);
    try std.testing.expectEqual(@as(u16, 89), dec.reader.bookmarks[1]);
    try std.testing.expectEqualStrings("/BOOKS/DUNE.EPUB", dec.reader.activePath());
    try std.testing.expectEqual(@as(i16, -36), dec.dap.volume_half_db);
    try std.testing.expectEqual(@as(u32, 98_765), dec.dap.resume_pos_ms);
    try std.testing.expectEqual(@as(u8, 2), dec.recent.count);
    try std.testing.expectEqualStrings("IMG_0001.JPG", dec.recent.entries[1].label());
    try std.testing.expectEqual(@as(u8, 2), dec.power.profile);
    try std.testing.expect(dec.power.charge_limit_80_pct);
    try std.testing.expectEqual(@as(u64, 45_678), dec.power.lifetime_wfi_ms);

    // Atomic decodeInto preserves existing state on error.
    var preserved = dec;
    try std.testing.expectError(error.InvalidJson, DeviceState.decodeInto(enc[0 .. enc.len - 1], &preserved));
    try std.testing.expectError(error.UnsupportedVersion, DeviceState.decodeInto("{\"version\":9}", &preserved));
    try std.testing.expectError(error.CorruptState, DeviceState.decodeInto("{\"version\":1,\"power\":{\"profile\":9,\"limit_80\":false,\"hall\":true,\"sleep_s\":0,\"deep_s\":0,\"fl_cap\":0,\"wfi_ms\":0,\"sleeps\":0}}", &preserved));
    try std.testing.expectEqual(st.reader.book_id_64, preserved.reader.book_id_64);
}

test "DeviceState roundtrips frontlight, scroll_y_px, and auto_open_last_book with v1 compatibility" {
    var st = DeviceState{
        .has_reader = true,
        .reader = .{
            .book_id_64 = 0x1234,
            .chapter_index = 2,
            .page_index = 17,
            .scroll_y_px = 420,
            .auto_open_last_book = true,
            .bookmark_count = 1,
        },
        .has_frontlight = true,
        .frontlight = .{
            .cool_pct = 62,
            .warm_pct = 48,
            .enabled = true,
            .auto_enabled = true,
        },
    };
    st.reader.bookmarks[0] = 17;
    st.reader.setActivePath("/BOOKS/SciFi/Dune.epub");

    var buf: [max_json_bytes]u8 = undefined;
    const enc = try st.encode(&buf);
    const dec = try DeviceState.decode(enc);
    try std.testing.expect(dec.has_reader and dec.has_frontlight);
    try std.testing.expectEqual(@as(u32, 420), dec.reader.scroll_y_px);
    try std.testing.expect(dec.reader.auto_open_last_book);
    try std.testing.expectEqual(@as(u8, 62), dec.frontlight.cool_pct);
    try std.testing.expectEqual(@as(u8, 48), dec.frontlight.warm_pct);
    try std.testing.expect(dec.frontlight.enabled);
    try std.testing.expect(dec.frontlight.auto_enabled);

    // Reject out-of-range frontlight percentages.
    try std.testing.expectError(
        error.CorruptState,
        DeviceState.decode("{\"version\":1,\"fl\":{\"cool\":101,\"warm\":50,\"en\":true,\"auto\":false}}"),
    );

    // Backwards-compatible decode of legacy v1 JSON without fl/sy/auto_open.
    const legacy = try DeviceState.decode("{\"version\":1,\"reader\":{\"book_id\":9,\"ch\":1,\"page\":3,\"bookmarks\":[3],\"path\":\"/BOOKS/alice.epub\"}}");
    try std.testing.expect(legacy.has_reader);
    try std.testing.expect(!legacy.has_frontlight);
    try std.testing.expectEqual(@as(u32, 0), legacy.reader.scroll_y_px);
    try std.testing.expect(!legacy.reader.auto_open_last_book);
    try std.testing.expect(!legacy.has_ui);
}

test "DeviceState roundtrips optional ui preferences section (theme, TZ, OOBE, VCOM, rotation)" {
    var st = DeviceState{
        .has_ui = true,
        .ui = .{
            .theme_preset = 1,
            .simple_mode = false,
            .vol_0_100 = false,
            .temp_fahrenheit = true,
            .clock_24h = false,
            .tz_offset_min = -480,
            .wifi_country_idx = 3,
            .oobe_done = true,
            .airplane_mode = true,
            .rotation_locked = true,
            .orientation = 2,
            .refresh_pref = 0,
            .gc16_cadence = 10,
            .sleep_mode = 3,
            .vcom_mv = -1650,
            .gamma_idx = 2,
            .pin_enabled = true,
        },
    };
    var buf: [max_json_bytes]u8 = undefined;
    const enc = try st.encode(&buf);
    const dec = try DeviceState.decode(enc);
    try std.testing.expect(dec.has_ui);
    try std.testing.expectEqual(@as(u8, 1), dec.ui.theme_preset);
    try std.testing.expectEqual(@as(i16, -480), dec.ui.tz_offset_min);
    try std.testing.expectEqual(@as(i16, -1650), dec.ui.vcom_mv);
    try std.testing.expect(dec.ui.oobe_done and dec.ui.airplane_mode and dec.ui.temp_fahrenheit);
}
