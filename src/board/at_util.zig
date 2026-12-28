//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared zero-heap AT-command string helpers for `wifi_c6_driver.zig` (SCI0)
//! and `bt_fsc_driver.zig` (SCI5).

const std = @import("std");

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
