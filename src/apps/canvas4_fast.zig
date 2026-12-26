//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Packed-framebuffer fast paths for `canvas4` on `fw_os.Canvas`-compatible surfaces.
//! Preserves bit-identical pixels and coalescing dirty-rect semantics while avoiding
//! per-pixel `DirtyTracker.mark()` overhead and scalar nibble loops on Cortex-M85.

const std = @import("std");

pub const BAYER_4X4: [4][4]u8 = .{
    .{ 0, 8, 2, 10 },
    .{ 12, 4, 14, 6 },
    .{ 3, 11, 1, 9 },
    .{ 15, 7, 13, 5 },
};

fn BaseType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}

pub fn isFwCanvas(comptime T: type) bool {
    const B = BaseType(T);
    return @hasField(B, "pixels") and
        @hasField(B, "fb_width") and
        @hasField(B, "fb_height") and
        @hasField(B, "format") and
        @hasField(B, "viewport") and
        @hasField(B, "dirty");
}

pub inline fn markDirtyFast(canvas: anytype, x: u16, y: u16, w: u16, h: u16) void {
    const d = canvas.dirty;
    if (d.count == 1 and @backingInt(d.requested_mode) >= 2) {
        const gx = @as(u32, canvas.viewport.x) + x;
        const gy = @as(u32, canvas.viewport.y) + y;
        const r = d.rects[0];
        if (gx >= r.x and gy >= r.y and gx + w <= @as(u32, r.x) + r.w and gy + h <= @as(u32, r.y) + r.h) return;
    }
    canvas.markDirty(.{ .x = x, .y = y, .w = w, .h = h });
}

pub inline fn writeAbsPixel(buf: []u8, fb_width: u16, is_gray4: bool, gx: usize, gy: usize, color: u4) void {
    if (is_gray4) {
        const stride: usize = (@as(usize, fb_width) + 1) / 2;
        const idx = gy * stride + (gx >> 1);
        if (idx < buf.len) {
            buf[idx] = if ((gx & 1) == 0)
                (buf[idx] & 0x0F) | (@as(u8, color) << 4)
            else
                (buf[idx] & 0xF0) | color;
        }
    } else {
        const idx = gy * @as(usize, fb_width) + gx;
        if (idx < buf.len) buf[idx] = @as(u8, color) | (@as(u8, color) << 4);
    }
}

pub inline fn setPixel(canvas: anytype, x: u16, y: u16, color: u4) void {
    if (x >= canvas.width() or y >= canvas.height()) return;
    if (comptime isFwCanvas(@TypeOf(canvas))) {
        markDirtyFast(canvas, x, y, 1, 1);
        const buf = canvas.pixels orelse return;
        const gx = @as(usize, canvas.viewport.x) + x;
        const gy = @as(usize, canvas.viewport.y) + y;
        if (gx < canvas.fb_width and gy < canvas.fb_height) {
            writeAbsPixel(buf, canvas.fb_width, canvas.format == .gray4_packed, gx, gy, color);
        }
        return;
    }
    if (@hasDecl(BaseType(@TypeOf(canvas)), "setPixel")) {
        canvas.setPixel(x, y, color);
    } else {
        canvas.fillRect(.{ .x = x, .y = y, .w = 1, .h = 1 }, color);
    }
}

pub fn fillRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, color: u4) void {
    const cw = canvas.width();
    const ch = canvas.height();
    if (w == 0 or h == 0 or x >= cw or y >= ch) return;
    const rw = @min(w, cw - x);
    const rh = @min(h, ch - y);
    if (comptime isFwCanvas(@TypeOf(canvas))) {
        markDirtyFast(canvas, x, y, rw, rh);
        const buf = canvas.pixels orelse return;
        const gx0: usize = @as(usize, canvas.viewport.x) + x;
        const gy0: usize = @as(usize, canvas.viewport.y) + y;
        if (gx0 >= canvas.fb_width or gy0 >= canvas.fb_height) return;
        const gx1: usize = @min(gx0 + rw, canvas.fb_width);
        const gy1: usize = @min(gy0 + rh, canvas.fb_height);
        const packed_px: u8 = (@as(u8, color) << 4) | color;
        const is_gray4 = canvas.format == .gray4_packed;
        const stride: usize = if (is_gray4) (@as(usize, canvas.fb_width) + 1) / 2 else canvas.fb_width;
        var gy: usize = gy0;
        while (gy < gy1) : (gy += 1) {
            const row = gy * stride;
            if (is_gray4) {
                var gx = gx0;
                if ((gx & 1) != 0 and gx < gx1) {
                    const idx = row + (gx >> 1);
                    if (idx < buf.len) buf[idx] = (buf[idx] & 0xF0) | color;
                    gx += 1;
                }
                const b0 = row + (gx >> 1);
                const b1 = @min(row + (gx1 >> 1), buf.len);
                if (b0 < b1) @memset(buf[b0..b1], packed_px);
                if ((gx1 & 1) != 0 and gx1 > gx) {
                    const ti = row + ((gx1 - 1) >> 1);
                    if (ti < buf.len) buf[ti] = (buf[ti] & 0x0F) | (@as(u8, color) << 4);
                }
            } else {
                const s0 = row + gx0;
                const s1 = @min(row + gx1, buf.len);
                if (s0 < s1) @memset(buf[s0..s1], packed_px);
            }
        }
        return;
    }
    canvas.fillRect(.{ .x = x, .y = y, .w = rw, .h = rh }, color);
}

pub fn fillRectDither(canvas: anytype, x: u16, y: u16, w: u16, h: u16, gray8: u8) void {
    const cw = canvas.width();
    const ch = canvas.height();
    if (w == 0 or h == 0 or x >= cw or y >= ch) return;
    const rw = @min(w, cw - x);
    const rh = @min(h, ch - y);
    if ((gray8 % 17) == 0) return fillRect(canvas, x, y, rw, rh, @intCast(gray8 / 17));
    const base: u4 = @intCast(gray8 / 17);
    const thr: u8 = @intCast((@as(u16, gray8 % 17) * 16) / 255);
    if (comptime isFwCanvas(@TypeOf(canvas))) {
        markDirtyFast(canvas, x, y, rw, rh);
        const buf = canvas.pixels orelse return;
        const vx: usize = canvas.viewport.x;
        const gx0: usize = vx + x;
        const gy0: usize = @as(usize, canvas.viewport.y) + y;
        if (gx0 >= canvas.fb_width or gy0 >= canvas.fb_height) return;
        const gx1: usize = @min(gx0 + rw, canvas.fb_width);
        const gy1: usize = @min(gy0 + rh, canvas.fb_height);
        if (canvas.format == .gray4_packed) {
            const stride: usize = (@as(usize, canvas.fb_width) + 1) / 2;
            var py: u16 = y;
            var gy: usize = gy0;
            while (gy < gy1) : ({
                gy += 1;
                py += 1;
            }) {
                const rb = BAYER_4X4[py & 3];
                const n = [4]u4{
                    if (thr > rb[0]) base + 1 else base,
                    if (thr > rb[1]) base + 1 else base,
                    if (thr > rb[2]) base + 1 else base,
                    if (thr > rb[3]) base + 1 else base,
                };
                const pair = [2]u8{
                    (@as(u8, n[(0 -% vx) & 3]) << 4) | n[(1 -% vx) & 3],
                    (@as(u8, n[(2 -% vx) & 3]) << 4) | n[(3 -% vx) & 3],
                };
                const row = gy * stride;
                var gx = gx0;
                if ((gx & 1) != 0 and gx < gx1) {
                    const idx = row + (gx >> 1);
                    if (idx < buf.len) buf[idx] = (buf[idx] & 0xF0) | n[(gx - vx) & 3];
                    gx += 1;
                }
                var bi = gx >> 1;
                const b_end = gx1 >> 1;
                while (bi < b_end and row + bi < buf.len) : (bi += 1) {
                    buf[row + bi] = pair[bi & 1];
                }
                if ((gx1 & 1) != 0 and gx1 > gx) {
                    const ti = row + ((gx1 - 1) >> 1);
                    if (ti < buf.len) buf[ti] = (buf[ti] & 0x0F) | (@as(u8, n[((gx1 - 1) - vx) & 3]) << 4);
                }
            }
            return;
        }
    }
    var py: u16 = y;
    while (py < y +| rh) : (py += 1) {
        const rb = BAYER_4X4[py & 3];
        var px: u16 = x;
        while (px < x +| rw) : (px += 1) {
            setPixel(canvas, px, py, if (thr > rb[px & 3]) base + 1 else base);
        }
    }
}

pub fn drawGradientBand(canvas: anytype, x: u16, y: u16, w: u16, h: u16, start_gray8: u8, end_gray8: u8, vertical: bool) void {
    const cw = canvas.width();
    const ch = canvas.height();
    if (w == 0 or h == 0 or x >= cw or y >= ch) return;
    const rw = @min(w, cw - x);
    const rh = @min(h, ch - y);
    if (start_gray8 == end_gray8) return fillRectDither(canvas, x, y, rw, rh, start_gray8);
    const s0: i32 = start_gray8;
    const diff: i32 = @as(i32, end_gray8) - s0;
    const denom: i32 = @max(@as(i32, if (vertical) rh else rw) - 1, 1);
    if (vertical) {
        if (comptime isFwCanvas(@TypeOf(canvas))) markDirtyFast(canvas, x, y, rw, rh);
        var dy: u16 = 0;
        while (dy < rh) : (dy += 1) {
            const g8: u8 = @intCast(@max(@min(s0 + @divTrunc(diff * @as(i32, dy), denom), 255), 0));
            fillRectDither(canvas, x, y +| dy, rw, 1, g8);
        }
        return;
    }
    if (comptime isFwCanvas(@TypeOf(canvas))) markDirtyFast(canvas, x, y, rw, rh);
    var dx: u16 = 0;
    while (dx < rw) : (dx += 1) {
        const g8: u8 = @intCast(@max(@min(s0 + @divTrunc(diff * @as(i32, dx), denom), 255), 0));
        fillRectDither(canvas, x +| dx, y, 1, rh, g8);
    }
}

test "canvas4_fast matches scalar fillRect and Bayer dither on aligned and odd viewports" {
    const MockRect = struct { x: u16 = 0, y: u16 = 0, w: u16 = 0, h: u16 = 0 };
    const MockMode = enum(u8) { none = 0, a2 = 1, du = 2, gc4 = 3, gc16 = 4 };
    const MockFormat = enum(u8) { gray4_packed = 0, gray8 = 1 };
    const MockDirty = struct {
        rects: [4]MockRect = @splat(.{}),
        count: usize = 0,
        requested_mode: MockMode = .none,
        marks: u32 = 0,
    };
    const MockCanvas = struct {
        pixels: ?[]u8 = null,
        fb_width: u16 = 32,
        fb_height: u16 = 24,
        format: MockFormat = .gray4_packed,
        viewport: MockRect = .{ .x = 0, .y = 0, .w = 32, .h = 24 },
        dirty: *MockDirty,
        pub fn width(self: *const @This()) u16 {
            return self.viewport.w;
        }
        pub fn height(self: *const @This()) u16 {
            return self.viewport.h;
        }
        pub fn markDirty(self: *@This(), r: MockRect) void {
            self.dirty.marks += 1;
            if (self.dirty.count == 0) {
                self.dirty.rects[0] = .{
                    .x = self.viewport.x + r.x,
                    .y = self.viewport.y + r.y,
                    .w = r.w,
                    .h = r.h,
                };
                self.dirty.count = 1;
                self.dirty.requested_mode = .du;
            }
        }
        fn readPx(self: *const @This(), x: u16, y: u16) u4 {
            const buf = self.pixels.?;
            const gx: usize = @as(usize, self.viewport.x) + x;
            const gy: usize = @as(usize, self.viewport.y) + y;
            const stride: usize = (@as(usize, self.fb_width) + 1) / 2;
            const b = buf[gy * stride + (gx >> 1)];
            return if ((gx & 1) == 0) @truncate(b >> 4) else @truncate(b & 0x0F);
        }
    };

    for ([_]u16{ 0, 1 }) |vx| {
        var fb: [16 * 24]u8 = @splat(0xFF);
        var dirty = MockDirty{};
        var canvas = MockCanvas{
            .pixels = &fb,
            .viewport = .{ .x = vx, .y = 2, .w = 24, .h = 18 },
            .dirty = &dirty,
        };
        // Pre-mark whole viewport dirty (like canvas.clear) and verify zero extra dirty marks.
        canvas.markDirty(.{ .x = 0, .y = 0, .w = 24, .h = 18 });
        try std.testing.expectEqual(@as(u32, 1), dirty.marks);

        fillRect(&canvas, 1, 1, 13, 5, 6);
        try std.testing.expectEqual(@as(u32, 1), dirty.marks);
        try std.testing.expectEqual(@as(u4, 15), canvas.readPx(0, 1));
        try std.testing.expectEqual(@as(u4, 6), canvas.readPx(1, 1));
        try std.testing.expectEqual(@as(u4, 6), canvas.readPx(13, 5));
        try std.testing.expectEqual(@as(u4, 15), canvas.readPx(14, 1));

        fillRectDither(&canvas, 1, 7, 15, 7, 188);
        try std.testing.expectEqual(@as(u32, 1), dirty.marks);
        const base: u4 = 188 / 17;
        const thr: u8 = (@as(u16, 188 % 17) * 16) / 255;
        var py: u16 = 7;
        while (py < 14) : (py += 1) {
            var px: u16 = 1;
            while (px < 16) : (px += 1) {
                const want: u4 = if (thr > BAYER_4X4[py & 3][px & 3]) base + 1 else base;
                try std.testing.expectEqual(want, canvas.readPx(px, py));
            }
        }
    }
}
