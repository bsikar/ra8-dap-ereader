//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Real RA8P1 RTC wall-clock driver (`0x4020_2000`, BCD calendar registers),
//! zero-heap Unix-epoch <-> civil calendar converter with signed timezone
//! offset, and RFC 4330 SNTP UDP request/response parser.
//!
//! Honesty invariant: when the RTC has not been set (neither valid hardware
//! calendar nor SNTP/manual anchor), `nowDateTime()` returns `null` and
//! `formatTimeOrUnset()` returns `"--:--"` instead of fabricating uptime as
//! wall-clock time.

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");

/// RA8P1 RTC peripheral base address (`R_RTC`, HUM Ch 25).
pub const rtc_base_addr: usize = 0x4020_2000;
pub const off_r64cnt: usize = 0x00;
pub const off_rseccnt: usize = 0x02;
pub const off_rmincnt: usize = 0x04;
pub const off_rhrcnt: usize = 0x06;
pub const off_rwkcnt: usize = 0x08;
pub const off_rdaycnt: usize = 0x0A;
pub const off_rmoncnt: usize = 0x0C;
pub const off_ryrcnt: usize = 0x0E; // 16-bit BCD year (00..99 -> 2000..2099)
pub const off_rcr1: usize = 0x22;
pub const off_rcr2: usize = 0x24;
pub const off_rcr4: usize = 0x28;
pub const off_rfrh: usize = 0x2A;
pub const off_rfrl: usize = 0x2C;

pub const rcr2_start: u8 = 1 << 0;
pub const rcr2_reset: u8 = 1 << 1;
pub const rcr2_hr24: u8 = 1 << 6;

/// Seconds between NTP epoch (1900-01-01) and Unix epoch (1970-01-01).
pub const ntp_unix_epoch_delta: u64 = 2_208_988_800;
pub const sntp_packet_len: usize = 48;
pub const min_valid_unix_epoch_s: u64 = 1_704_067_200; // 2024-01-01T00:00:00Z

pub const DateTime = struct {
    year: u16 = 2026,
    month: u8 = 1, // 1..12
    day: u8 = 1, // 1..31
    hour: u8 = 0, // 0..23
    minute: u8 = 0, // 0..59
    second: u8 = 0, // 0..59
    weekday: u8 = 4, // 0=Sun..6=Sat

    pub fn isValid(self: DateTime) bool {
        if (self.year < 2000 or self.year > 2099) return false;
        if (self.month < 1 or self.month > 12) return false;
        const dim = daysInMonth(self.year, self.month);
        if (self.day < 1 or self.day > dim) return false;
        if (self.hour > 23 or self.minute > 59 or self.second > 59) return false;
        return true;
    }

    pub fn formatTime(self: DateTime, use_24h: bool, out: *[12]u8) []const u8 {
        if (use_24h) {
            out[0] = '0' + (self.hour / 10);
            out[1] = '0' + (self.hour % 10);
            out[2] = ':';
            out[3] = '0' + (self.minute / 10);
            out[4] = '0' + (self.minute % 10);
            return out[0..5];
        }
        const pm = self.hour >= 12;
        const h12: u8 = blk: {
            const rem = self.hour % 12;
            break :blk if (rem == 0) 12 else rem;
        };
        var pos: usize = 0;
        if (h12 >= 10) {
            out[pos] = '0' + (h12 / 10);
            pos += 1;
        }
        out[pos] = '0' + (h12 % 10);
        pos += 1;
        out[pos] = ':';
        pos += 1;
        out[pos] = '0' + (self.minute / 10);
        pos += 1;
        out[pos] = '0' + (self.minute % 10);
        pos += 1;
        out[pos] = ' ';
        pos += 1;
        out[pos] = if (pm) 'P' else 'A';
        pos += 1;
        out[pos] = 'M';
        pos += 1;
        return out[0..pos];
    }

    pub fn formatDate(self: DateTime, out: *[16]u8) []const u8 {
        const wdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        const wd = wdays[self.weekday % 7];
        const mo = months[(self.month -| 1) % 12];
        var pos: usize = 0;
        @memcpy(out[pos .. pos + 3], wd);
        pos += 3;
        out[pos] = ',';
        pos += 1;
        out[pos] = ' ';
        pos += 1;
        @memcpy(out[pos .. pos + 3], mo);
        pos += 3;
        out[pos] = ' ';
        pos += 1;
        if (self.day >= 10) {
            out[pos] = '0' + (self.day / 10);
            pos += 1;
        }
        out[pos] = '0' + (self.day % 10);
        pos += 1;
        return out[0..pos];
    }
};

pub fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

pub fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 30,
    };
}

pub fn encodeBcd(val: u8) u8 {
    const clamped = @min(val, 99);
    return ((clamped / 10) << 4) | (clamped % 10);
}

pub fn decodeBcd(bcd: u8) ?u8 {
    const hi = (bcd >> 4) & 0x0F;
    const lo = bcd & 0x0F;
    if (hi > 9 or lo > 9) return null;
    return hi * 10 + lo;
}

/// Convert Unix epoch seconds + signed timezone offset (minutes) to calendar `DateTime`.
/// Uses Howard Hinnant's exact civil-from-days algorithm (zero heap, O(1)).
pub fn unixEpochToDateTime(epoch_s: u64, tz_offset_min: i16) DateTime {
    const shifted_i64: i64 = @as(i64, @intCast(@min(epoch_s, @as(u64, std.math.maxInt(i64) - 86_400)))) +
        @as(i64, tz_offset_min) * 60;
    const clamped_s: i64 = @max(shifted_i64, 0);
    const secs_of_day: u32 = @intCast(@mod(clamped_s, 86_400));
    const days_since_epoch: i64 = @divFloor(clamped_s, 86_400);

    // Weekday: 1970-01-01 was Thursday (4).
    const weekday: u8 = @intCast(@mod(days_since_epoch + 4, 7));

    const z = days_since_epoch + 719_468;
    const era: i64 = @divFloor(if (z >= 0) z else z - 146_096, 146_097);
    const doe: u64 = @intCast(z - era * 146_097); // [0, 146096]
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365; // [0, 399]
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    const mp: u64 = (5 * doy + 2) / 153; // [0, 11]
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1); // [1, 31]
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9); // [1, 12]
    const yr: u16 = @intCast(@max(y + @as(i64, if (m <= 2) 1 else 0), 0));

    return .{
        .year = yr,
        .month = m,
        .day = d,
        .hour = @intCast(secs_of_day / 3600),
        .minute = @intCast((secs_of_day % 3600) / 60),
        .second = @intCast(secs_of_day % 60),
        .weekday = weekday,
    };
}

/// Convert local calendar `DateTime` + signed timezone offset (minutes) to UTC Unix epoch seconds.
pub fn dateTimeToUnixEpoch(dt: DateTime, tz_offset_min: i16) ?u64 {
    if (!dt.isValid()) return null;
    const y_adj: i64 = @as(i64, dt.year) - @as(i64, if (dt.month <= 2) 1 else 0);
    const era: i64 = @divFloor(if (y_adj >= 0) y_adj else y_adj - 399, 400);
    const yoe: u64 = @intCast(y_adj - era * 400);
    const m_adj: u64 = if (dt.month > 2) @as(u64, dt.month) - 3 else @as(u64, dt.month) + 9;
    const doy: u64 = (153 * m_adj + 2) / 5 + @as(u64, dt.day) - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days: i64 = era * 146_097 + @as(i64, @intCast(doe)) - 719_468;
    const local_s: i64 = days * 86_400 +
        @as(i64, dt.hour) * 3600 +
        @as(i64, dt.minute) * 60 +
        @as(i64, dt.second);
    const utc_s: i64 = local_s - @as(i64, tz_offset_min) * 60;
    if (utc_s < 0) return null;
    return @intCast(utc_s);
}

/// Build a 48-byte RFC 4330 SNTPv4 client request packet (LI=0, VN=4, Mode=3).
pub fn buildSntpRequest() [sntp_packet_len]u8 {
    var pkt: [sntp_packet_len]u8 = @splat(0);
    pkt[0] = (0 << 6) | (4 << 3) | 3; // 0x23
    return pkt;
}

/// Parse a 48-byte SNTP server response into UTC Unix epoch seconds.
/// Rejects Kiss-o'-Death (stratum 0), invalid mode (must be server=4 or broadcast=5),
/// unsynchronized LI=3, or pre-1970 timestamps.
pub fn parseSntpResponse(pkt: []const u8) ?u64 {
    if (pkt.len < sntp_packet_len) return null;
    const li = (pkt[0] >> 6) & 0x03;
    const mode = pkt[0] & 0x07;
    const stratum = pkt[1];
    if (li == 3) return null; // clock unsynchronized
    if (mode != 4 and mode != 5) return null;
    if (stratum == 0 or stratum > 15) return null;
    const tx_secs: u64 = std.mem.readInt(u32, pkt[40..44], .big);
    if (tx_secs < ntp_unix_epoch_delta) return null;
    return tx_secs - ntp_unix_epoch_delta;
}

/// Read RA8P1 hardware RTC calendar registers (`0x4020_2000`).
/// Returns `null` when RTC is stopped (`RCR2.START == 0`) or registers are uninitialized/invalid.
pub fn readHardwareRtc(mmio: hal_mmio.MmioBus) ?DateTime {
    const rcr2 = mmio.read8(rtc_base_addr + off_rcr2);
    if ((rcr2 & rcr2_start) == 0) return null;
    const sec = decodeBcd(mmio.read8(rtc_base_addr + off_rseccnt) & 0x7F) orelse return null;
    const min = decodeBcd(mmio.read8(rtc_base_addr + off_rmincnt) & 0x7F) orelse return null;
    const hr = decodeBcd(mmio.read8(rtc_base_addr + off_rhrcnt) & 0x3F) orelse return null;
    const wk = mmio.read8(rtc_base_addr + off_rwkcnt) & 0x07;
    const day = decodeBcd(mmio.read8(rtc_base_addr + off_rdaycnt) & 0x3F) orelse return null;
    const mon = decodeBcd(mmio.read8(rtc_base_addr + off_rmoncnt) & 0x1F) orelse return null;
    const yr_raw = mmio.read16(rtc_base_addr + off_ryrcnt);
    const yr_lo = decodeBcd(@truncate(yr_raw & 0xFF)) orelse return null;
    const dt = DateTime{
        .year = 2000 + @as(u16, yr_lo),
        .month = mon,
        .day = day,
        .hour = hr,
        .minute = min,
        .second = sec,
        .weekday = wk % 7,
    };
    if (!dt.isValid()) return null;
    return dt;
}

/// Program RA8P1 hardware RTC calendar registers in 24-hour BCD mode and start counting.
pub fn writeHardwareRtc(mmio: hal_mmio.MmioBus, dt: DateTime) bool {
    if (!dt.isValid()) return false;
    // Stop RTC, set 24-hour mode, write BCD calendar registers, then restart.
    mmio.write8(rtc_base_addr + off_rcr2, rcr2_hr24);
    mmio.barrier();
    mmio.write8(rtc_base_addr + off_rseccnt, encodeBcd(dt.second));
    mmio.write8(rtc_base_addr + off_rmincnt, encodeBcd(dt.minute));
    mmio.write8(rtc_base_addr + off_rhrcnt, encodeBcd(dt.hour));
    mmio.write8(rtc_base_addr + off_rwkcnt, dt.weekday % 7);
    mmio.write8(rtc_base_addr + off_rdaycnt, encodeBcd(dt.day));
    mmio.write8(rtc_base_addr + off_rmoncnt, encodeBcd(dt.month));
    mmio.write16(rtc_base_addr + off_ryrcnt, encodeBcd(@intCast(dt.year - 2000)));
    mmio.write8(rtc_base_addr + off_rcr2, rcr2_hr24 | rcr2_start);
    mmio.barrier();
    return true;
}

/// Runtime wall-clock tracker combining RA8P1 RTC, manual Date/Time edits, and SNTP sync.
pub const RtcClock = struct {
    initialized: bool = false,
    base_epoch_s: u64 = 0,
    base_uptime_ms: u64 = 0,
    tz_offset_min: i16 = 0,
    use_24h: bool = true,
    sntp_synced: bool = false,

    pub fn setEpoch(self: *RtcClock, utc_epoch_s: u64, uptime_ms: u64) void {
        self.base_epoch_s = utc_epoch_s;
        self.base_uptime_ms = uptime_ms;
        self.initialized = true;
    }

    pub fn setTzOffsetMin(self: *RtcClock, tz_min: i16) void {
        self.tz_offset_min = std.math.clamp(tz_min, -720, 840);
    }

    pub fn setLocalDateTime(self: *RtcClock, dt: DateTime, uptime_ms: u64, mmio_opt: ?hal_mmio.MmioBus) bool {
        const utc_s = dateTimeToUnixEpoch(dt, self.tz_offset_min) orelse return false;
        self.setEpoch(utc_s, uptime_ms);
        if (mmio_opt) |mmio| {
            _ = writeHardwareRtc(mmio, unixEpochToDateTime(utc_s, 0));
        }
        return true;
    }

    pub fn syncFromHardware(self: *RtcClock, mmio: hal_mmio.MmioBus, uptime_ms: u64) bool {
        const hw_utc = readHardwareRtc(mmio) orelse return false;
        const epoch_s = dateTimeToUnixEpoch(hw_utc, 0) orelse return false;
        if (epoch_s < min_valid_unix_epoch_s) return false;
        self.setEpoch(epoch_s, uptime_ms);
        return true;
    }

    pub fn applySntpResponse(self: *RtcClock, pkt: []const u8, uptime_ms: u64, mmio_opt: ?hal_mmio.MmioBus) bool {
        const epoch_s = parseSntpResponse(pkt) orelse return false;
        if (epoch_s < min_valid_unix_epoch_s) return false;
        self.setEpoch(epoch_s, uptime_ms);
        self.sntp_synced = true;
        if (mmio_opt) |mmio| {
            _ = writeHardwareRtc(mmio, unixEpochToDateTime(epoch_s, 0));
        }
        return true;
    }

    pub fn nowEpoch(self: *const RtcClock, uptime_ms: u64) ?u64 {
        if (!self.initialized) return null;
        return self.base_epoch_s +| ((uptime_ms -| self.base_uptime_ms) / 1000);
    }

    pub fn nowDateTime(self: *const RtcClock, uptime_ms: u64) ?DateTime {
        const ep = self.nowEpoch(uptime_ms) orelse return null;
        return unixEpochToDateTime(ep, self.tz_offset_min);
    }

    pub fn formatTimeOrUnset(self: *const RtcClock, uptime_ms: u64, out: *[12]u8) []const u8 {
        const dt = self.nowDateTime(uptime_ms) orelse {
            @memcpy(out[0..5], "--:--");
            return out[0..5];
        };
        return dt.formatTime(self.use_24h, out);
    }
};

test "RtcClock returns --:-- when unset, converts epoch/TZ/leap-year, and parses SNTP + hardware RTC" {
    try std.testing.expectEqual(@as(usize, 0x4020_2000), rtc_base_addr);
    var clk: RtcClock = .{};
    var tbuf: [12]u8 = undefined;
    try std.testing.expectEqual(@as(?DateTime, null), clk.nowDateTime(123_456));
    try std.testing.expectEqualStrings("--:--", clk.formatTimeOrUnset(123_456, &tbuf));

    // 2026-03-01 01:30:00 UTC -> UTC-8 => 2026-02-28 17:30:00 (Sat).
    const dt_utc = DateTime{ .year = 2026, .month = 3, .day = 1, .hour = 1, .minute = 30, .second = 0 };
    const ep = dateTimeToUnixEpoch(dt_utc, 0).?;
    const round = unixEpochToDateTime(ep, 0);
    try std.testing.expectEqual(@as(u16, 2026), round.year);
    try std.testing.expectEqual(@as(u8, 3), round.month);
    try std.testing.expectEqual(@as(u8, 1), round.day);
    try std.testing.expectEqual(@as(u8, 0), round.weekday); // Sunday

    clk.setTzOffsetMin(-480);
    clk.setEpoch(ep, 1000);
    const local = clk.nowDateTime(1000 + 15 * 60_000).?;
    try std.testing.expectEqual(@as(u16, 2026), local.year);
    try std.testing.expectEqual(@as(u8, 2), local.month);
    try std.testing.expectEqual(@as(u8, 28), local.day);
    try std.testing.expectEqual(@as(u8, 17), local.hour);
    try std.testing.expectEqual(@as(u8, 45), local.minute);
    try std.testing.expectEqualStrings("17:45", clk.formatTimeOrUnset(1000 + 15 * 60_000, &tbuf));
    clk.use_24h = false;
    try std.testing.expectEqualStrings("5:45 PM", clk.formatTimeOrUnset(1000 + 15 * 60_000, &tbuf));

    // Leap year check: 2024-02-29 is valid, 2026-02-29 is invalid.
    try std.testing.expect((DateTime{ .year = 2024, .month = 2, .day = 29 }).isValid());
    try std.testing.expect(!(DateTime{ .year = 2026, .month = 2, .day = 29 }).isValid());

    // SNTP request & response parsing.
    const req = buildSntpRequest();
    try std.testing.expectEqual(@as(u8, 0x23), req[0]);
    var resp: [sntp_packet_len]u8 = @splat(0);
    resp[0] = (0 << 6) | (4 << 3) | 4; // LI=0, VN=4, Mode=4 (Server)
    resp[1] = 2; // Stratum 2
    std.mem.writeInt(u32, resp[40..44], @intCast(ep + ntp_unix_epoch_delta), .big);
    try std.testing.expectEqual(@as(?u64, ep), parseSntpResponse(&resp));
    resp[1] = 0; // Kiss-o'-Death rejected
    try std.testing.expectEqual(@as(?u64, null), parseSntpResponse(&resp));

    // Hardware RTC MMIO round-trip.
    const MockRtc = struct {
        regs: [64]u8 = @splat(0),
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(p: *anyopaque, a: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(p));
            const off = a -| rtc_base_addr;
            return if (off < s.regs.len) s.regs[off] else 0;
        }
        fn w8(p: *anyopaque, a: usize, v: u8) void {
            const s: *@This() = @ptrCast(@alignCast(p));
            const off = a -| rtc_base_addr;
            if (off < s.regs.len) s.regs[off] = v;
        }
        fn r16(p: *anyopaque, a: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(p));
            const off = a -| rtc_base_addr;
            return if (off + 1 < s.regs.len) @as(u16, s.regs[off]) | (@as(u16, s.regs[off + 1]) << 8) else 0;
        }
        fn w16(p: *anyopaque, a: usize, v: u16) void {
            const s: *@This() = @ptrCast(@alignCast(p));
            const off = a -| rtc_base_addr;
            if (off + 1 < s.regs.len) {
                s.regs[off] = @truncate(v);
                s.regs[off + 1] = @truncate(v >> 8);
            }
        }
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var hw: MockRtc = .{};
    try std.testing.expectEqual(@as(?DateTime, null), readHardwareRtc(hw.bus()));
    try std.testing.expect(writeHardwareRtc(hw.bus(), round));
    const read_back = readHardwareRtc(hw.bus()).?;
    try std.testing.expectEqual(round.year, read_back.year);
    try std.testing.expectEqual(round.month, read_back.month);
    try std.testing.expectEqual(round.day, read_back.day);
    try std.testing.expectEqual(round.hour, read_back.hour);
    try std.testing.expectEqual(round.minute, read_back.minute);
}
