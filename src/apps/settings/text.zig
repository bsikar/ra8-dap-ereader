//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-`std.fmt` bounded formatter for Settings sub-pages. Supports only
//! `{d}` (integers) and `{s}` (byte slices) and silently truncates, keeping
//! `.ReleaseSmall` MRAM cost to a few `memcpy`/digit loops per call site.

const std = @import("std");

const Writer = struct {
    buf: []u8,
    len: usize = 0,

    fn str(self: *Writer, s: []const u8) void {
        const n = @min(s.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], s[0..n]);
        self.len += n;
    }

    fn uDec(self: *Writer, val: u64) void {
        var tmp: [20]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        while (true) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
            v /= 10;
            if (v == 0) break;
        }
        self.str(tmp[i..]);
    }

    fn iDec(self: *Writer, val: i64) void {
        if (val < 0) self.str("-");
        self.uDec(@abs(val));
    }
};

/// Formats `args` into `buf` using `{d}` / `{s}` placeholders only; returns the written prefix.
pub fn print(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w = Writer{ .buf = buf };
    comptime var i: usize = 0;
    comptime var arg_i: usize = 0;
    inline while (i < fmt.len) {
        if (fmt[i] == '{') {
            const val = args[arg_i];
            if (comptime fmt[i + 1] == 's') {
                w.str(val);
            } else switch (@typeInfo(@TypeOf(val))) {
                .int => |info| if (comptime info.signedness == .signed) w.iDec(val) else w.uDec(val),
                else => w.uDec(val),
            }
            arg_i += 1;
            i += 3;
        } else {
            comptime var j = i;
            inline while (j < fmt.len and fmt[j] != '{') : (j += 1) {}
            w.str(fmt[i..j]);
            i = j;
        }
    }
    comptime std.debug.assert(arg_i == args.len);
    return buf[0..w.len];
}

test "settings text.print formats {d}/{s} and truncates without std.fmt" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("-1852 mW / 0 KiB", print(&buf, "{d} mW / {d} KiB", .{ @as(i32, -1852), @as(u32, 0) }));
    try std.testing.expectEqualStrings("v0.1.0 (reader) 5", print(&buf, "v{s} ({s}) {d}", .{ "0.1.0", "reader", 5 }));
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("1234", print(&tiny, "{d}", .{@as(u64, 123456)}));
}
