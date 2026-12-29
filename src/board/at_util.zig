//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared zero-heap AT-command helpers and timed UART exchange loop for
//! `wifi_c6_driver.zig` (SCI0) and `bt_fsc_driver.zig` (SCI5).

const std = @import("std");
const builtin = @import("builtin");

pub const max_cmd_bytes: usize = 128;
pub const default_read_polls: u32 = if (builtin.os.tag == .freestanding) 512 else 64;
pub const default_timeout_ms: u32 = 500;
pub const default_poll_delay_us: u32 = 200;
pub const default_stuck_clock_polls: u32 = 200_000;

pub const Error = error{
    NotAttached,
    IoFailed,
    Timeout,
    CommandRejected,
    MalformedResponse,
    ResponseTooLarge,
    InvalidArgument,
};

/// Freestanding zero-heap byte transport (mockable on host, SCI0/SCI5 on silicon).
pub const ByteTransport = struct {
    ptr: *anyopaque,
    writeFn: *const fn (*anyopaque, data: []const u8) Error!usize,
    readFn: *const fn (*anyopaque, out: []u8) Error!usize,
    /// Optional monotonic millisecond clock (`null` = poll-count fallback).
    nowMsFn: ?*const fn (*anyopaque) u64 = null,
    /// Optional inter-poll yield/delay hook invoked with microseconds on empty reads.
    delayUsFn: ?*const fn (*anyopaque, us: u32) void = null,

    pub fn writeAll(self: ByteTransport, data: []const u8) Error!void {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = try self.writeFn(self.ptr, data[sent..]);
            if (n == 0) return error.Timeout;
            if (n > data.len - sent) return error.IoFailed;
            sent += n;
        }
    }

    pub fn read(self: ByteTransport, out: []u8) Error!usize {
        const n = try self.readFn(self.ptr, out);
        if (n > out.len) return error.IoFailed;
        return n;
    }

    pub fn nowMs(self: ByteTransport) ?u64 {
        const f = self.nowMsFn orelse return null;
        return f(self.ptr);
    }

    pub fn delayUs(self: ByteTransport, us: u32) void {
        if (self.delayUsFn) |f| f(self.ptr, us);
    }
};

pub const ExchangeOptions = struct {
    /// Fallback idle poll budget when `transport.nowMsFn == null`.
    read_polls: u32 = default_read_polls,
    /// Idle timeout in milliseconds when `transport.nowMsFn != null`.
    timeout_ms: u32 = default_timeout_ms,
    /// Total command deadline in milliseconds when `transport.nowMsFn != null`.
    /// Defaults to `max(timeout_ms, 4 * timeout_ms)` when `0`.
    total_timeout_ms: u32 = 0,
    /// Delay/yield requested via `transport.delayUsFn` between empty reads.
    poll_delay_us: u32 = default_poll_delay_us,
    /// Safety ceiling if `transport.nowMsFn` stops advancing across empty reads.
    stuck_clock_polls: u32 = default_stuck_clock_polls,
};

/// Default freestanding microsecond pacing hook when a UART transport has no
/// bound hardware timer callback. No-op on host targets.
pub fn defaultFreestandingDelayUs(_: *anyopaque, us: u32) void {
    if (builtin.os.tag != .freestanding) return;
    // Conservative busy-wait (~256 loop iters/us for dual-issue 1 GHz M85).
    var n: u32 = us *| 256;
    while (n > 0) : (n -= 1) {
        asm volatile ("nop");
    }
}

pub fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n = @min(src.len, N);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

pub fn stripAtPrefix(line: []const u8, prefix: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len <= prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) return null;
    const sep = trimmed[prefix.len];
    if (sep != '=' and sep != ':') return null;
    return std.mem.trim(u8, trimmed[prefix.len + 1 ..], " \t");
}

pub fn findTerminalStatus(buf: []const u8) ?bool {
    var it = std.mem.splitScalar(u8, buf, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.eql(u8, line, "OK")) return true;
        if (std.mem.eql(u8, line, "ERROR")) return false;
    }
    return null;
}

/// Send an AT command over `transport` (appending `\r\n` if missing) and read
/// into `rx_buf` until a terminal `OK` or `ERROR` line arrives.
pub fn exchangeCommand(
    transport: ?ByteTransport,
    cmd: []const u8,
    rx_buf: []u8,
    opts: ExchangeOptions,
) Error![]const u8 {
    const xport = transport orelse return error.NotAttached;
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

    const start_ms: ?u64 = xport.nowMs();
    var last_rx_ms: ?u64 = start_ms;
    var prev_now_ms: ?u64 = start_ms;
    const total_ms: u32 = if (opts.total_timeout_ms > 0) opts.total_timeout_ms else @max(opts.timeout_ms, opts.timeout_ms *| 4);
    if (start_ms == null and opts.read_polls == 0) return error.Timeout;

    var rx_len: usize = 0;
    var idle_polls: u32 = 0;
    while (true) {
        if (rx_len >= rx_buf.len) return error.ResponseTooLarge;
        const n = try xport.read(rx_buf[rx_len..]);
        if (n == 0) {
            if (start_ms) |s_ms| {
                const now = xport.nowMs() orelse s_ms;
                if (last_rx_ms) |lrx| {
                    if (now -% lrx >= opts.timeout_ms) return error.Timeout;
                }
                if (now -% s_ms >= total_ms) return error.Timeout;
                if (prev_now_ms != null and now != prev_now_ms.?) {
                    idle_polls = 0;
                    prev_now_ms = now;
                } else {
                    idle_polls +|= 1;
                    if (idle_polls >= opts.stuck_clock_polls) return error.Timeout;
                }
            } else {
                idle_polls +|= 1;
                if (idle_polls >= opts.read_polls) return error.Timeout;
            }
            if (opts.poll_delay_us > 0) xport.delayUs(opts.poll_delay_us);
            continue;
        }
        idle_polls = 0;
        rx_len += n;
        if (xport.nowMs()) |now| {
            last_rx_ms = now;
            prev_now_ms = now;
        }
        const slice = rx_buf[0..rx_len];
        if (findTerminalStatus(slice)) |is_ok| {
            if (!is_ok) return error.CommandRejected;
            return slice;
        }
    }
}

const MockClockUart = struct {
    now_us: u64 = 0,
    reply: []const u8 = "",
    reply_at_ms: u64 = 0,
    trickle_every_ms: u64 = 0,
    next_trickle_ms: u64 = 0,
    pos: usize = 0,
    delay_calls: u32 = 0,
    last_delay_us: u32 = 0,
    use_clock: bool = true,
    freeze_clock: bool = false,
    tx_buf: [64]u8 = @splat(0),
    tx_len: usize = 0,

    fn transport(self: *MockClockUart) ByteTransport {
        return .{
            .ptr = self,
            .writeFn = writeFn,
            .readFn = readFn,
            .nowMsFn = if (self.use_clock) nowMsFn else null,
            .delayUsFn = delayUsFn,
        };
    }

    fn writeFn(ptr: *anyopaque, data: []const u8) Error!usize {
        const self: *MockClockUart = @ptrCast(@alignCast(ptr));
        const n = @min(data.len, self.tx_buf.len - self.tx_len);
        @memcpy(self.tx_buf[self.tx_len .. self.tx_len + n], data[0..n]);
        self.tx_len += n;
        return data.len;
    }

    fn readFn(ptr: *anyopaque, out: []u8) Error!usize {
        const self: *MockClockUart = @ptrCast(@alignCast(ptr));
        const ms = self.now_us / 1000;
        if (self.trickle_every_ms > 0) {
            if (ms < self.next_trickle_ms or out.len == 0) return 0;
            self.next_trickle_ms = ms + self.trickle_every_ms;
            out[0] = 'x';
            return 1;
        }
        if (ms < self.reply_at_ms or self.pos >= self.reply.len) return 0;
        const n = @min(@min(8, self.reply.len - self.pos), out.len);
        @memcpy(out[0..n], self.reply[self.pos .. self.pos + n]);
        self.pos += n;
        return n;
    }

    fn nowMsFn(ptr: *anyopaque) u64 {
        const self: *MockClockUart = @ptrCast(@alignCast(ptr));
        if (self.freeze_clock) return 0;
        return self.now_us / 1000;
    }

    fn delayUsFn(ptr: *anyopaque, us: u32) void {
        const self: *MockClockUart = @ptrCast(@alignCast(ptr));
        self.delay_calls += 1;
        self.last_delay_us = us;
        self.now_us += us;
    }
};

test "exchangeCommand waits across empty polls using nowMs clock and delayUs pacing" {
    var mock: MockClockUart = .{
        .reply = "\r\n+PING=1\r\nOK\r\n",
        .reply_at_ms = 50,
    };
    var rx: [64]u8 = undefined;
    const resp = try exchangeCommand(mock.transport(), "AT+PING", &rx, .{
        .read_polls = 2,
        .timeout_ms = 200,
        .poll_delay_us = 1000,
    });
    try std.testing.expectEqualStrings("AT+PING\r\n", mock.tx_buf[0..mock.tx_len]);
    try std.testing.expectEqualStrings("\r\n+PING=1\r\nOK\r\n", resp);
    try std.testing.expect(mock.delay_calls >= 50);
    try std.testing.expectEqual(@as(u32, 1000), mock.last_delay_us);
}

test "exchangeCommand times out on idle deadline, total deadline, and stuck clock guard" {
    var rx: [64]u8 = undefined;

    var silent: MockClockUart = .{ .reply_at_ms = 10_000 };
    try std.testing.expectError(error.Timeout, exchangeCommand(silent.transport(), "AT", &rx, .{
        .timeout_ms = 25,
        .poll_delay_us = 1000,
    }));
    try std.testing.expectEqual(@as(u64, 25), silent.now_us / 1000);

    var trickle: MockClockUart = .{ .trickle_every_ms = 10, .next_trickle_ms = 10 };
    try std.testing.expectError(error.Timeout, exchangeCommand(trickle.transport(), "AT", &rx, .{
        .timeout_ms = 20,
        .total_timeout_ms = 35,
        .poll_delay_us = 1000,
    }));
    try std.testing.expectEqual(@as(u64, 35), trickle.now_us / 1000);

    var frozen: MockClockUart = .{ .reply_at_ms = 10, .freeze_clock = true };
    try std.testing.expectError(error.Timeout, exchangeCommand(frozen.transport(), "AT", &rx, .{
        .timeout_ms = 500,
        .poll_delay_us = 250,
        .stuck_clock_polls = 5,
    }));
    try std.testing.expectEqual(@as(u32, 4), frozen.delay_calls);
}

test "exchangeCommand unclocked fallback respects read_polls and validates args" {
    var rx: [8]u8 = undefined;
    try std.testing.expectError(error.NotAttached, exchangeCommand(null, "AT", &rx, .{}));

    var mock: MockClockUart = .{ .use_clock = false, .reply_at_ms = 10_000 };
    try std.testing.expectError(error.InvalidArgument, exchangeCommand(mock.transport(), "", &rx, .{}));
    try std.testing.expectError(error.Timeout, exchangeCommand(mock.transport(), "AT", &rx, .{
        .read_polls = 0,
    }));
    try std.testing.expectEqual(@as(u32, 0), mock.delay_calls);

    try std.testing.expectError(error.Timeout, exchangeCommand(mock.transport(), "AT", &rx, .{
        .read_polls = 4,
        .poll_delay_us = 200,
    }));
    try std.testing.expectEqual(@as(u32, 3), mock.delay_calls);
    try std.testing.expectEqual(@as(u32, 200), mock.last_delay_us);

    mock.reply = "\r\nERROR\r\n";
    mock.reply_at_ms = 0;
    mock.pos = 0;
    try std.testing.expectError(error.CommandRejected, exchangeCommand(mock.transport(), "AT", &rx, .{
        .read_polls = 4,
    }));
}
