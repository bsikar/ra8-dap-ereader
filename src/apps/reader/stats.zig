//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap reading session timer, rolling WPM estimator, daily reading-goal
//! progress, streak tracker, book completion ETA, and RFC 8259 JSON serializable
//! snapshot. Freestanding Cortex-M85 compatible.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub fn countWordsInSlice(text: []const u8) u32 {
    var words: u32 = 0;
    var in_word = false;
    for (text) |b| {
        const is_ws = (b == ' ' or b == '\t' or b == '\n' or b == '\r');
        if (!is_ws and !in_word) {
            words += 1;
            in_word = true;
        } else if (is_ws) {
            in_word = false;
        }
    }
    return words;
}

pub const max_wpm_samples: usize = 16;
pub const max_daily_log: usize = 30;
pub const default_goal_minutes: u16 = 30;
pub const min_valid_wpm: u16 = 40;
pub const max_valid_wpm: u16 = 1200;
pub const max_page_turn_dt_s: u32 = 300;

pub const STATS_VERSION: u16 = 1;

pub const StatsError = error{
    BufferTooSmall,
    UnsupportedVersion,
    CorruptPayload,
    InvalidJson,
};

pub const WpmSample = struct {
    words: u32 = 0,
    elapsed_s: u32 = 0,
};

pub const DailyReading = struct {
    day_index: u32 = 0,
    seconds_read: u32 = 0,
    pages_read: u32 = 0,
};

pub const SessionSummary = struct {
    book_id: u32 = 0,
    duration_s: u32 = 0,
    pages_turned: u32 = 0,
    words_read: u32 = 0,
    session_wpm: ?u16 = null,
};

pub const ReadingStats = struct {
    daily_goal_minutes: u16 = default_goal_minutes,
    longest_streak_days: u16 = 0,
    total_seconds_read: u64 = 0,
    total_pages_read: u64 = 0,

    // Active reading session state.
    session_active: bool = false,
    session_book_id: u32 = 0,
    session_last_ts: u64 = 0,
    session_elapsed_s: u32 = 0,
    session_pages: u32 = 0,
    session_words: u32 = 0,

    // Rolling WPM sample ring.
    wpm_samples: [max_wpm_samples]WpmSample = @splat(.{}),
    wpm_sample_count: u8 = 0,
    wpm_sample_head: u8 = 0,

    // Rolling 30-day log sorted chronologically (newest at end).
    days: [max_daily_log]DailyReading = @splat(.{}),
    day_count: u8 = 0,

    pub fn init() ReadingStats {
        return .{};
    }

    pub fn setDailyGoalMinutes(self: *ReadingStats, minutes: u16) void {
        self.daily_goal_minutes = std.math.clamp(minutes, 1, 600);
    }

    pub fn beginSession(self: *ReadingStats, book_id: u32, now_ts: u64) void {
        if (self.session_active) {
            _ = self.endSession(now_ts);
        }
        self.session_active = true;
        self.session_book_id = book_id;
        self.session_last_ts = now_ts;
        self.session_elapsed_s = 0;
        self.session_pages = 0;
        self.session_words = 0;
    }

    /// Records a page turn inside the active session, clamping idle gaps cleanly.
    pub fn recordPageTurn(self: *ReadingStats, words_on_page: u16, now_ts: u64) void {
        if (!self.session_active) return;
        const raw_dt: u64 = if (now_ts >= self.session_last_ts) now_ts - self.session_last_ts else 0;
        const dt_s: u32 = @intCast(@min(raw_dt, max_page_turn_dt_s));
        self.session_last_ts = now_ts;

        self.session_elapsed_s +|= dt_s;
        self.session_pages +|= 1;
        self.session_words +|= words_on_page;
        self.total_seconds_read +|= dt_s;
        self.total_pages_read +|= 1;

        if (dt_s >= 3 and words_on_page >= 15) {
            const inst_wpm = (@as(u64, words_on_page) * 60) / @as(u64, dt_s);
            if (inst_wpm >= min_valid_wpm and inst_wpm <= max_valid_wpm) {
                self.pushWpmSample(words_on_page, dt_s);
            }
        }

        const day_idx: u32 = @intCast(@min(now_ts / 86400, std.math.maxInt(u32)));
        self.addDailyReading(day_idx, dt_s, 1);
    }

    /// Accumulates reading time (e.g. from periodic tick or pause) without a page turn.
    pub fn recordElapsed(self: *ReadingStats, now_ts: u64) void {
        if (!self.session_active) return;
        const raw_dt: u64 = if (now_ts >= self.session_last_ts) now_ts - self.session_last_ts else 0;
        const dt_s: u32 = @intCast(@min(raw_dt, max_page_turn_dt_s));
        self.session_last_ts = now_ts;
        if (dt_s == 0) return;

        self.session_elapsed_s +|= dt_s;
        self.total_seconds_read +|= dt_s;
        const day_idx: u32 = @intCast(@min(now_ts / 86400, std.math.maxInt(u32)));
        self.addDailyReading(day_idx, dt_s, 0);
    }

    pub fn endSession(self: *ReadingStats, now_ts: u64) SessionSummary {
        if (!self.session_active) return .{};
        self.recordElapsed(now_ts);
        const wpm: ?u16 = if (self.session_elapsed_s > 0 and self.session_words > 0)
            @intCast(std.math.clamp((@as(u64, self.session_words) * 60) / @as(u64, self.session_elapsed_s), min_valid_wpm, max_valid_wpm))
        else
            self.rollingWpm();

        const summary = SessionSummary{
            .book_id = self.session_book_id,
            .duration_s = self.session_elapsed_s,
            .pages_turned = self.session_pages,
            .words_read = self.session_words,
            .session_wpm = wpm,
        };
        self.session_active = false;
        return summary;
    }

    /// Computes rolling words-per-minute across recent valid page turns, or `null` when unmeasured.
    pub fn rollingWpm(self: *const ReadingStats) ?u16 {
        if (self.wpm_sample_count == 0) return null;
        var sum_words: u64 = 0;
        var sum_sec: u64 = 0;
        for (self.wpm_samples[0..self.wpm_sample_count]) |s| {
            sum_words += s.words;
            sum_sec += s.elapsed_s;
        }
        if (sum_sec == 0) return null;
        const wpm = (sum_words * 60) / sum_sec;
        return @intCast(std.math.clamp(wpm, min_valid_wpm, max_valid_wpm));
    }

    /// Formats rolling WPM honestly (`"-- WPM"` until real reading samples exist).
    pub fn formatWpm(self: *const ReadingStats, out: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (self.rollingWpm()) |wpm| {
            var num_buf: [20]u8 = undefined;
            const num = ui_gfx.fmt.fmtUint(&num_buf, wpm);
            if (num.len + 4 > out.len) return "-- WPM";
            w.writeSlice(num);
            w.writeSlice(" WPM");
            return w.written();
        }
        if (out.len < 6) return "";
        w.writeSlice("-- WPM");
        return w.written();
    }

    /// Estimates remaining minutes to finish a book given remaining pages & words/page,
    /// returning `null` until real WPM samples have been recorded.
    pub fn estimateRemainingMinutes(self: *const ReadingStats, remaining_pages: u32, avg_words_per_page: u16) ?u32 {
        if (remaining_pages == 0 or avg_words_per_page == 0) return 0;
        const measured = self.rollingWpm() orelse return null;
        const wpm: u64 = @max(measured, min_valid_wpm);
        const total_words: u64 = @as(u64, remaining_pages) * @as(u64, avg_words_per_page);
        const mins: u64 = (total_words +| (wpm - 1)) / wpm;
        return @intCast(@min(mins, std.math.maxInt(u32)));
    }

    pub fn secondsReadOnDay(self: *const ReadingStats, day_index: u32) u32 {
        for (self.days[0..self.day_count]) |d| {
            if (d.day_index == day_index) return d.seconds_read;
        }
        return 0;
    }

    /// Returns daily goal completion in 0..1000 permille for `today_day_index`.
    pub fn dailyGoalPermille(self: *const ReadingStats, today_day_index: u32) u16 {
        const goal_s: u64 = @as(u64, @max(self.daily_goal_minutes, 1)) * 60;
        const read_s: u64 = self.secondsReadOnDay(today_day_index);
        return @intCast(@min((read_s * 1000) / goal_s, 1000));
    }

    /// Computes active consecutive-day streak meeting `daily_goal_minutes`.
    /// If today's goal is not met yet, counts backward starting from yesterday.
    pub fn currentStreakDays(self: *const ReadingStats, today_day_index: u32) u16 {
        const goal_s: u32 = @as(u32, @max(self.daily_goal_minutes, 1)) * 60;
        var day: u32 = today_day_index;
        if (self.secondsReadOnDay(day) < goal_s) {
            if (day == 0) return 0;
            day -= 1;
        }
        var streak: u16 = 0;
        while (self.secondsReadOnDay(day) >= goal_s) {
            streak += 1;
            if (day == 0 or streak >= max_daily_log) break;
            day -= 1;
        }
        return streak;
    }

    /// Serializes stats snapshot into compact RFC 8259 JSON (zero heap).
    pub fn serialize(self: *const ReadingStats, out: []u8) StatsError!usize {
        var pos: usize = 0;
        pos = try appendStr(out, pos, "{\"version\":");
        pos = try appendUint(out, pos, STATS_VERSION);
        pos = try appendStr(out, pos, ",\"goal_min\":");
        pos = try appendUint(out, pos, self.daily_goal_minutes);
        pos = try appendStr(out, pos, ",\"longest_streak\":");
        pos = try appendUint(out, pos, self.longest_streak_days);
        pos = try appendStr(out, pos, ",\"total_sec\":");
        pos = try appendUint(out, pos, self.total_seconds_read);
        pos = try appendStr(out, pos, ",\"total_pages\":");
        pos = try appendUint(out, pos, self.total_pages_read);
        pos = try appendStr(out, pos, ",\"wpm_head\":");
        pos = try appendUint(out, pos, self.wpm_sample_head);
        pos = try appendStr(out, pos, ",\"wpm\":[");
        for (self.wpm_samples[0..self.wpm_sample_count], 0..) |s, idx| {
            if (idx > 0) pos = try appendStr(out, pos, ",");
            pos = try appendStr(out, pos, "{\"w\":");
            pos = try appendUint(out, pos, s.words);
            pos = try appendStr(out, pos, ",\"s\":");
            pos = try appendUint(out, pos, s.elapsed_s);
            pos = try appendStr(out, pos, "}");
        }
        pos = try appendStr(out, pos, "],\"days\":[");
        for (self.days[0..self.day_count], 0..) |d, idx| {
            if (idx > 0) pos = try appendStr(out, pos, ",");
            pos = try appendStr(out, pos, "{\"d\":");
            pos = try appendUint(out, pos, d.day_index);
            pos = try appendStr(out, pos, ",\"s\":");
            pos = try appendUint(out, pos, d.seconds_read);
            pos = try appendStr(out, pos, ",\"p\":");
            pos = try appendUint(out, pos, d.pages_read);
            pos = try appendStr(out, pos, "}");
        }
        pos = try appendStr(out, pos, "]}");
        return pos;
    }

    /// Parses strict zero-heap RFC 8259 JSON produced by `serialize` back into `ReadingStats`.
    pub fn deserialize(data: []const u8) StatsError!ReadingStats {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
            return error.InvalidJson;
        }
        const ver = parseJsonU32(trimmed, "version") orelse return error.InvalidJson;
        if (ver != STATS_VERSION) return error.UnsupportedVersion;

        var st = ReadingStats.init();
        const goal = parseJsonU32(trimmed, "goal_min") orelse return error.InvalidJson;
        st.daily_goal_minutes = @intCast(std.math.clamp(goal, 1, 600));
        const streak = parseJsonU32(trimmed, "longest_streak") orelse return error.InvalidJson;
        if (streak > std.math.maxInt(u16)) return error.CorruptPayload;
        st.longest_streak_days = @intCast(streak);
        st.total_seconds_read = parseJsonU64(trimmed, "total_sec") orelse return error.InvalidJson;
        st.total_pages_read = parseJsonU64(trimmed, "total_pages") orelse return error.InvalidJson;

        const wpm_head_u32 = parseJsonU32(trimmed, "wpm_head") orelse return error.InvalidJson;
        if (wpm_head_u32 >= max_wpm_samples) return error.CorruptPayload;
        st.wpm_sample_head = @intCast(wpm_head_u32);

        const wpm_arr = (try extractJsonArray(trimmed, "wpm")) orelse return error.InvalidJson;
        var cur: usize = 0;
        while (nextJsonObject(wpm_arr, &cur)) |obj| {
            if (st.wpm_sample_count >= max_wpm_samples) return error.CorruptPayload;
            st.wpm_samples[st.wpm_sample_count] = .{
                .words = parseJsonU32(obj, "w") orelse return error.InvalidJson,
                .elapsed_s = parseJsonU32(obj, "s") orelse return error.InvalidJson,
            };
            st.wpm_sample_count += 1;
        }
        if (!isOnlyWsAndCommas(wpm_arr[cur..])) return error.InvalidJson;

        if (st.wpm_sample_count < max_wpm_samples and st.wpm_sample_head != st.wpm_sample_count) {
            return error.CorruptPayload;
        }

        const days_arr = (try extractJsonArray(trimmed, "days")) orelse return error.InvalidJson;
        var dcur: usize = 0;
        while (nextJsonObject(days_arr, &dcur)) |obj| {
            if (st.day_count >= max_daily_log) return error.CorruptPayload;
            st.days[st.day_count] = .{
                .day_index = parseJsonU32(obj, "d") orelse return error.InvalidJson,
                .seconds_read = parseJsonU32(obj, "s") orelse return error.InvalidJson,
                .pages_read = parseJsonU32(obj, "p") orelse return error.InvalidJson,
            };
            st.day_count += 1;
        }
        if (!isOnlyWsAndCommas(days_arr[dcur..])) return error.InvalidJson;

        return st;
    }

    fn pushWpmSample(self: *ReadingStats, words: u32, elapsed_s: u32) void {
        self.wpm_samples[self.wpm_sample_head] = .{ .words = words, .elapsed_s = elapsed_s };
        self.wpm_sample_head = @intCast((@as(usize, self.wpm_sample_head) + 1) % max_wpm_samples);
        if (self.wpm_sample_count < max_wpm_samples) {
            self.wpm_sample_count += 1;
        }
    }

    fn addDailyReading(self: *ReadingStats, day_index: u32, add_sec: u32, add_pages: u32) void {
        for (self.days[0..self.day_count]) |*d| {
            if (d.day_index == day_index) {
                d.seconds_read +|= add_sec;
                d.pages_read +|= add_pages;
                const streak = self.currentStreakDays(day_index);
                if (streak > self.longest_streak_days) self.longest_streak_days = streak;
                return;
            }
        }
        if (self.day_count < max_daily_log) {
            self.days[self.day_count] = .{
                .day_index = day_index,
                .seconds_read = add_sec,
                .pages_read = add_pages,
            };
            self.day_count += 1;
        } else {
            for (0..max_daily_log - 1) |i| {
                self.days[i] = self.days[i + 1];
            }
            self.days[max_daily_log - 1] = .{
                .day_index = day_index,
                .seconds_read = add_sec,
                .pages_read = add_pages,
            };
        }
        const streak = self.currentStreakDays(day_index);
        if (streak > self.longest_streak_days) self.longest_streak_days = streak;
    }
};

fn appendStr(out: []u8, pos: usize, s: []const u8) StatsError!usize {
    if (pos > out.len or s.len > out.len - pos) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + s.len], s);
    return pos + s.len;
}

fn appendUint(out: []u8, pos: usize, val: u64) StatsError!usize {
    var tmp: [20]u8 = undefined;
    return appendStr(out, pos, ui_gfx.fmt.fmtUint(&tmp, val));
}

fn findJsonValueStart(obj: []const u8, key: []const u8) ?usize {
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
            const str_slice = obj[start..i];
            i += 1;
            var j = i;
            while (j < obj.len and isWs(obj[j])) : (j += 1) {}
            if (j < obj.len and obj[j] == ':') {
                if (depth == 1 and std.mem.eql(u8, str_slice, key)) {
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

fn parseJsonU64(obj: []const u8, key: []const u8) ?u64 {
    var i = findJsonValueStart(obj, key) orelse return null;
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

fn parseJsonU32(obj: []const u8, key: []const u8) ?u32 {
    const v = parseJsonU64(obj, key) orelse return null;
    return std.math.cast(u32, v);
}

fn extractJsonArray(obj: []const u8, key: []const u8) StatsError!?[]const u8 {
    var i = findJsonValueStart(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != '[') return error.InvalidJson;
    const start = i + 1;
    var depth: usize = 1;
    i += 1;
    while (i < obj.len) : (i += 1) {
        if (obj[i] == '[') depth += 1 else if (obj[i] == ']') {
            depth -= 1;
            if (depth == 0) return obj[start..i];
        }
    }
    return error.InvalidJson;
}

fn nextJsonObject(arr: []const u8, cursor: *usize) ?[]const u8 {
    var i = cursor.*;
    while (i < arr.len and (isWs(arr[i]) or arr[i] == ',')) : (i += 1) {}
    if (i >= arr.len or arr[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    while (i < arr.len) : (i += 1) {
        if (arr[i] == '{') depth += 1 else if (arr[i] == '}') {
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

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isOnlyWsAndCommas(s: []const u8) bool {
    for (s) |c| {
        if (!isWs(c) and c != ',') return false;
    }
    return true;
}

test "reading stats session WPM, ETA, daily goal, and multi-day streak" {
    var st = ReadingStats.init();
    try std.testing.expectEqual(@as(?u16, null), st.rollingWpm());
    try std.testing.expectEqual(@as(?u32, null), st.estimateRemainingMinutes(60, 300));
    var wpm_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-- WPM", st.formatWpm(&wpm_buf));
    st.setDailyGoalMinutes(10); // 600s/day

    const day100: u64 = 100 * 86400;
    st.beginSession(1, day100);
    for (1..13) |i| {
        st.recordPageTurn(250, day100 + @as(u64, @intCast(i)) * 50);
    }
    const sum1 = st.endSession(day100 + 600);
    try std.testing.expectEqual(@as(u32, 12), sum1.pages_turned);
    try std.testing.expectEqual(@as(?u16, 300), st.rollingWpm());
    try std.testing.expectEqualStrings("300 WPM", st.formatWpm(&wpm_buf));
    try std.testing.expectEqual(@as(u16, 1000), st.dailyGoalPermille(100));
    try std.testing.expectEqual(@as(u16, 1), st.currentStreakDays(100));

    const day101: u64 = 101 * 86400;
    st.beginSession(1, day101);
    for (1..13) |i| {
        st.recordPageTurn(250, day101 + @as(u64, @intCast(i)) * 50);
    }
    _ = st.endSession(day101 + 600);
    try std.testing.expectEqual(@as(u16, 2), st.currentStreakDays(101));
    try std.testing.expectEqual(@as(u16, 2), st.currentStreakDays(102));
    try std.testing.expectEqual(@as(u16, 0), st.currentStreakDays(103));
    try std.testing.expectEqual(@as(u16, 2), st.longest_streak_days);

    try std.testing.expectEqual(@as(?u32, 60), st.estimateRemainingMinutes(60, 300));
}

test "reading stats zero-heap JSON serialize/deserialize round-trip and validation" {
    var st = ReadingStats.init();
    st.setDailyGoalMinutes(20);
    const base_ts: u64 = 200 * 86400;
    st.beginSession(9, base_ts);
    st.recordPageTurn(240, base_ts + 60);
    st.recordPageTurn(260, base_ts + 120);
    _ = st.endSession(base_ts + 120);

    var buf: [1024]u8 = undefined;
    const len = try st.serialize(&buf);
    try std.testing.expectEqual(@as(u8, '{'), buf[0]);
    try std.testing.expectEqual(@as(u8, '}'), buf[len - 1]);

    const restored = try ReadingStats.deserialize(buf[0..len]);
    try std.testing.expectEqual(st.daily_goal_minutes, restored.daily_goal_minutes);
    try std.testing.expectEqual(st.total_seconds_read, restored.total_seconds_read);
    try std.testing.expectEqual(st.total_pages_read, restored.total_pages_read);
    try std.testing.expectEqual(st.rollingWpm(), restored.rollingWpm());
    try std.testing.expectEqual(st.day_count, restored.day_count);

    // Truncation, bad version, and ring-gap corruption rejected cleanly.
    try std.testing.expectError(error.InvalidJson, ReadingStats.deserialize(buf[0 .. len - 1]));
    try std.testing.expectError(error.InvalidJson, ReadingStats.deserialize(buf[0..10]));
    try std.testing.expectError(error.UnsupportedVersion, ReadingStats.deserialize("{\"version\":2,\"goal_min\":20,\"longest_streak\":0,\"total_sec\":0,\"total_pages\":0,\"wpm_head\":0,\"wpm\":[],\"days\":[]}"));
    try std.testing.expectError(error.CorruptPayload, ReadingStats.deserialize("{\"version\":1,\"goal_min\":20,\"longest_streak\":0,\"total_sec\":0,\"total_pages\":0,\"wpm_head\":3,\"wpm\":[],\"days\":[]}"));
}
