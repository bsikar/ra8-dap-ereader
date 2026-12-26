//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Display-agnostic concrete rendering surface (`gray1`, `gray4`, `gray8`, `rgb565`,
//! `argb8888`), `Color`, and `Rect` layout combinators for `ra8-dap-ereader`.

const std = @import("std");

pub const PixelFormat = enum(u8) {
    gray1,
    gray4,
    gray8,
    rgb565,
    argb8888,
};

/// Ordered 4x4 Bayer threshold matrix (values 0..15) for smooth E-Ink/1-bit dithering.
pub const BAYER_4X4: [4][4]u8 = .{
    .{ 0, 8, 2, 10 },
    .{ 12, 4, 14, 6 },
    .{ 3, 11, 1, 9 },
    .{ 15, 7, 13, 5 },
};

/// Quantizes 8-bit grayscale (`0..255`) to 4-bit E-Ink (`0..15`) via ordered 4x4 Bayer dithering.
pub fn bayerGray4(x: u16, y: u16, gray8: u8) u4 {
    const scaled: u16 = @as(u16, gray8) * 15;
    const base: u4 = @intCast(scaled / 255);
    const rem: u16 = scaled % 255;
    return if (rem == 0 or base == 15) base else if ((rem * 16) / 255 > BAYER_4X4[y & 3][x & 3]) base + 1 else base;
}

pub const Color = packed struct(u32) {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const BLACK = fromGray4(0);
    pub const INK = fromGray4(0);
    pub const INK_SOFT = fromGray4(2);
    pub const DARK_GRAY = fromGray4(4);
    pub const SLATE = fromGray4(6);
    pub const MID_GRAY = fromGray4(8);
    pub const SILVER = fromGray4(11);
    pub const LIGHT_GRAY = fromGray4(12);
    pub const PAPER_TINT = fromGray4(13);
    pub const PAPER_WARM = fromGray4(14);
    pub const WHITE = fromGray4(15);
    pub const TRANSPARENT = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub inline fn fromRgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = 255 };
    }

    pub inline fn fromRgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub inline fn fromGray4(level: u4) Color {
        const v: u8 = @as(u8, level) * 17;
        return .{ .r = v, .g = v, .b = v, .a = 255 };
    }

    pub inline fn fromGray8(gray: u8) Color {
        return .{ .r = gray, .g = gray, .b = gray, .a = 255 };
    }

    pub inline fn toGray8(self: Color) u8 {
        if (self.r == self.g and self.g == self.b) return self.r;
        const luma: u32 = @as(u32, self.r) * 77 + @as(u32, self.g) * 150 + @as(u32, self.b) * 29 + 128;
        return @intCast(luma >> 8);
    }

    pub inline fn toGray4(self: Color) u4 {
        return @intCast((@as(u16, self.toGray8()) * 15 + 127) / 255);
    }

    pub inline fn toRgb565(self: Color) u16 {
        const r5: u16 = @as(u16, self.r >> 3) << 11;
        const g6: u16 = @as(u16, self.g >> 2) << 5;
        const b5: u16 = self.b >> 3;
        return r5 | g6 | b5;
    }

    pub inline fn fromRgb565(v: u16) Color {
        const r5: u8 = @intCast((v >> 11) & 0x1F);
        const g6: u8 = @intCast((v >> 5) & 0x3F);
        const b5: u8 = @intCast(v & 0x1F);
        return .{
            .r = (r5 << 3) | (r5 >> 2),
            .g = (g6 << 2) | (g6 >> 4),
            .b = (b5 << 3) | (b5 >> 2),
            .a = 255,
        };
    }

    pub inline fn toArgb8888(self: Color) u32 {
        return (@as(u32, self.a) << 24) | (@as(u32, self.r) << 16) | (@as(u32, self.g) << 8) | self.b;
    }

    pub inline fn fromArgb8888(v: u32) Color {
        return .{
            .a = @intCast((v >> 24) & 0xFF),
            .r = @intCast((v >> 16) & 0xFF),
            .g = @intCast((v >> 8) & 0xFF),
            .b = @intCast(v & 0xFF),
        };
    }

    /// Blends `fg` over `bg` using `alpha` in `0..255` (`0 = bg`, `255 = fg`).
    pub inline fn blend(fg: Color, bg: Color, alpha: u8) Color {
        if (alpha == 0) return bg;
        if (alpha == 255) return fg;
        const inv: u16 = 255 - alpha;
        return .{
            .r = @intCast((@as(u16, fg.r) * alpha + @as(u16, bg.r) * inv + 127) / 255),
            .g = @intCast((@as(u16, fg.g) * alpha + @as(u16, bg.g) * inv + 127) / 255),
            .b = @intCast((@as(u16, fg.b) * alpha + @as(u16, bg.b) * inv + 127) / 255),
            .a = 255,
        };
    }

    /// Blends `fg` over `bg` using 4-bit `alpha4` in `0..15` (`0 = bg`, `15 = fg`).
    pub inline fn blend4(fg: Color, bg: Color, alpha4: u4) Color {
        return blend(fg, bg, @as(u8, alpha4) * 17);
    }

    /// Fast shift-only AA blend using coverage `cov` in `0..16` (`0 = bg`, `16 = fg`).
    pub inline fn blendCov16(fg: Color, bg: Color, cov: u5) Color {
        if (cov == 0) return bg;
        if (cov >= 16) return fg;
        const inv: u16 = 16 - cov;
        return .{
            .r = @intCast((@as(u16, fg.r) * cov + @as(u16, bg.r) * inv + 8) >> 4),
            .g = @intCast((@as(u16, fg.g) * cov + @as(u16, bg.g) * inv + 8) >> 4),
            .b = @intCast((@as(u16, fg.b) * cov + @as(u16, bg.b) * inv + 8) >> 4),
            .a = 255,
        };
    }
};

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub inline fn init(x: u16, y: u16, w: u16, h: u16) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub inline fn isEmpty(self: Rect) bool {
        return self.w == 0 or self.h == 0;
    }

    pub inline fn right(self: Rect) u16 {
        return self.x +| self.w;
    }

    pub inline fn bottom(self: Rect) u16 {
        return self.y +| self.h;
    }

    pub inline fn contains(self: Rect, px: i32, py: i32) bool {
        if (self.isEmpty() or px < 0 or py < 0) return false;
        const x0: i32 = self.x;
        const y0: i32 = self.y;
        return px >= x0 and px < x0 + @as(i32, self.w) and py >= y0 and py < y0 + @as(i32, self.h);
    }

    pub inline fn inset(self: Rect, pad: u16) Rect {
        return self.insetXY(pad, pad);
    }

    pub inline fn insetXY(self: Rect, pad_x: u16, pad_y: u16) Rect {
        return .{
            .x = self.x +| pad_x,
            .y = self.y +| pad_y,
            .w = self.w -| (pad_x *| 2),
            .h = self.h -| (pad_y *| 2),
        };
    }

    pub inline fn splitTop(self: Rect, top_h: u16) struct { top: Rect, rest: Rect } {
        const th = @min(top_h, self.h);
        return .{
            .top = .{ .x = self.x, .y = self.y, .w = self.w, .h = th },
            .rest = .{ .x = self.x, .y = self.y +| th, .w = self.w, .h = self.h -| th },
        };
    }

    pub inline fn splitBottom(self: Rect, bot_h: u16) struct { rest: Rect, bottom: Rect } {
        const bh = @min(bot_h, self.h);
        const rh = self.h -| bh;
        return .{
            .rest = .{ .x = self.x, .y = self.y, .w = self.w, .h = rh },
            .bottom = .{ .x = self.x, .y = self.y +| rh, .w = self.w, .h = bh },
        };
    }

    pub inline fn splitLeft(self: Rect, left_w: u16) struct { left: Rect, rest: Rect } {
        const lw = @min(left_w, self.w);
        return .{
            .left = .{ .x = self.x, .y = self.y, .w = lw, .h = self.h },
            .rest = .{ .x = self.x +| lw, .y = self.y, .w = self.w -| lw, .h = self.h },
        };
    }

    pub inline fn splitRight(self: Rect, right_w: u16) struct { rest: Rect, right: Rect } {
        const rw = @min(right_w, self.w);
        const lw = self.w -| rw;
        return .{
            .rest = .{ .x = self.x, .y = self.y, .w = lw, .h = self.h },
            .right = .{ .x = self.x +| lw, .y = self.y, .w = rw, .h = self.h },
        };
    }

    pub fn gridCell(self: Rect, cols: u16, rows: u16, col: u16, row: u16, gap_x: u16, gap_y: u16) Rect {
        if (cols == 0 or rows == 0 or col >= cols or row >= rows) return .{};
        const total_gx = gap_x *| (cols - 1);
        const total_gy = gap_y *| (rows - 1);
        const cell_w = (self.w -| total_gx) / cols;
        const cell_h = (self.h -| total_gy) / rows;
        return .{
            .x = self.x +| col *| (cell_w +| gap_x),
            .y = self.y +| row *| (cell_h +| gap_y),
            .w = cell_w,
            .h = cell_h,
        };
    }

    pub fn intersect(self: Rect, other: Rect) Rect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        if (x1 <= x0 or y1 <= y0) return .{};
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn clamp(self: Rect, max_w: u16, max_h: u16) Rect {
        if (self.x >= max_w or self.y >= max_h) return .{};
        return .{ .x = self.x, .y = self.y, .w = @min(self.w, max_w - self.x), .h = @min(self.h, max_h - self.y) };
    }

    pub fn unionWith(self: Rect, other: Rect) Rect {
        if (self.isEmpty()) return other;
        if (other.isEmpty()) return self;
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.right(), other.right());
        const y1 = @max(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

fn BasePtrType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}

/// Concrete display-agnostic drawing surface (zero `anytype` in all drawing primitives).
/// Supports zero-copy viewport clipping into a parent framebuffer (e.g. `fw_os.Canvas` SDRAM)
/// or headless dirty-rect tracking (`pixels == null`).
pub const Surface = struct {
    pixels: ?[]u8 = null,
    fb_w: u16 = 0,
    fb_h: u16 = 0,
    clip: Rect = .{},
    format: PixelFormat = .gray4,
    stride_bytes: u32 = 0,
    dirty_bounds: Rect = .{},
    has_dirty: bool = false,
    oob_writes: u32 = 0,

    pub fn bytesPerRow(w: u16, format: PixelFormat) u32 {
        return switch (format) {
            .gray1 => (@as(u32, w) + 7) / 8,
            .gray4 => (@as(u32, w) + 1) / 2,
            .gray8 => @as(u32, w),
            .rgb565 => @as(u32, w) * 2,
            .argb8888 => @as(u32, w) * 4,
        };
    }

    pub fn init(w: u16, h: u16, pixels: []u8, format: PixelFormat) Surface {
        return .{
            .pixels = pixels,
            .fb_w = w,
            .fb_h = h,
            .clip = Rect.init(0, 0, w, h),
            .format = format,
            .stride_bytes = bytesPerRow(w, format),
        };
    }

    pub fn headless(w: u16, h: u16, format: PixelFormat) Surface {
        return .{
            .pixels = null,
            .fb_w = w,
            .fb_h = h,
            .clip = Rect.init(0, 0, w, h),
            .format = format,
            .stride_bytes = bytesPerRow(w, format),
        };
    }

    /// Zero-copy boundary adapter for `*fw_os.Canvas` (shares backing SDRAM `pixels` and
    /// `viewport` directly) or headless fallback for `MockOs.Canvas` in unit tests.
    pub fn fromFwOsCanvas(canvas: anytype) Surface {
        const Base = BasePtrType(@TypeOf(canvas));
        if (@hasField(Base, "pixels") and @hasField(Base, "viewport") and @hasField(Base, "fb_width") and @hasField(Base, "fb_height")) {
            const fmt: PixelFormat = if (@hasField(Base, "format") and @backingInt(canvas.format) == 1) .gray8 else .gray4;
            return .{
                .pixels = canvas.pixels,
                .fb_w = canvas.fb_width,
                .fb_h = canvas.fb_height,
                .clip = Rect.init(canvas.viewport.x, canvas.viewport.y, canvas.viewport.w, canvas.viewport.h),
                .format = fmt,
                .stride_bytes = bytesPerRow(canvas.fb_width, fmt),
            };
        }
        return headless(canvas.width(), canvas.height(), .gray4);
    }

    /// Flushes this surface's coalesced dirty bounding box back to `*fw_os.Canvas` (O(1) single
    /// `markDirty` call) or triggers one draw notification on `MockOs.Canvas`.
    pub fn commitToFwOsCanvas(self: *const Surface, canvas: anytype) void {
        if (!self.has_dirty or self.dirty_bounds.isEmpty()) return;
        const d = self.dirty_bounds;
        const Base = BasePtrType(@TypeOf(canvas));
        if (@hasDecl(Base, "markDirty")) {
            canvas.markDirty(.{ .x = d.x, .y = d.y, .w = d.w, .h = d.h });
        } else if (!@hasField(Base, "pixels") and @hasDecl(Base, "fillRect")) {
            canvas.fillRect(.{ .x = d.x, .y = d.y, .w = d.w, .h = d.h }, 15);
        }
    }

    /// Returns a clipped sub-surface view sharing the same backing pixel slice.
    pub fn subSurface(self: *const Surface, local_rect: Rect) Surface {
        const clamped = local_rect.clamp(self.clip.w, self.clip.h);
        return .{
            .pixels = self.pixels,
            .fb_w = self.fb_w,
            .fb_h = self.fb_h,
            .clip = Rect.init(self.clip.x +| clamped.x, self.clip.y +| clamped.y, clamped.w, clamped.h),
            .format = self.format,
            .stride_bytes = self.stride_bytes,
        };
    }

    pub inline fn width(self: *const Surface) u16 {
        return self.clip.w;
    }

    pub inline fn height(self: *const Surface) u16 {
        return self.clip.h;
    }

    pub inline fn bounds(self: *const Surface) Rect {
        return Rect.init(0, 0, self.clip.w, self.clip.h);
    }

    pub inline fn markDirtyLocal(self: *Surface, r: Rect) void {
        const cl = r.clamp(self.clip.w, self.clip.h);
        if (cl.isEmpty()) return;
        self.dirty_bounds = if (self.has_dirty) self.dirty_bounds.unionWith(cl) else cl;
        self.has_dirty = true;
    }

    inline fn writeAbsPixel(self: *Surface, gx: u16, gy: u16, color: Color) void {
        const buf = self.pixels orelse return;
        if (gx >= self.fb_w or gy >= self.fb_h) {
            self.oob_writes += 1;
            return;
        }
        const row_off: usize = @as(usize, gy) * self.stride_bytes;
        switch (self.format) {
            .gray1 => {
                const idx = row_off + (gx >> 3);
                if (idx >= buf.len) {
                    self.oob_writes += 1;
                    return;
                }
                const mask: u8 = @as(u8, 0x80) >> @intCast(gx & 7);
                if (color.toGray8() >= 128) buf[idx] |= mask else buf[idx] &= ~mask;
            },
            .gray4 => {
                const idx = row_off + (gx >> 1);
                if (idx >= buf.len) {
                    self.oob_writes += 1;
                    return;
                }
                const g4: u8 = color.toGray4();
                buf[idx] = if ((gx & 1) == 0) (buf[idx] & 0x0F) | (g4 << 4) else (buf[idx] & 0xF0) | g4;
            },
            .gray8 => {
                const idx = row_off + gx;
                if (idx >= buf.len) {
                    self.oob_writes += 1;
                    return;
                }
                buf[idx] = color.toGray8();
            },
            .rgb565 => {
                const idx = row_off + @as(usize, gx) * 2;
                if (idx + 1 >= buf.len) {
                    self.oob_writes += 1;
                    return;
                }
                const v = color.toRgb565();
                buf[idx] = @truncate(v);
                buf[idx + 1] = @truncate(v >> 8);
            },
            .argb8888 => {
                const idx = row_off + @as(usize, gx) * 4;
                if (idx + 3 >= buf.len) {
                    self.oob_writes += 1;
                    return;
                }
                const v = color.toArgb8888();
                buf[idx] = @truncate(v);
                buf[idx + 1] = @truncate(v >> 8);
                buf[idx + 2] = @truncate(v >> 16);
                buf[idx + 3] = @truncate(v >> 24);
            },
        }
    }

    inline fn readAbsPixel(self: *const Surface, gx: u16, gy: u16, fallback: Color) Color {
        const buf = self.pixels orelse return fallback;
        if (gx >= self.fb_w or gy >= self.fb_h) return fallback;
        const row_off: usize = @as(usize, gy) * self.stride_bytes;
        return switch (self.format) {
            .gray1 => blk: {
                const idx = row_off + (gx >> 3);
                if (idx >= buf.len) break :blk fallback;
                const mask: u8 = @as(u8, 0x80) >> @intCast(gx & 7);
                break :blk if ((buf[idx] & mask) != 0) Color.WHITE else Color.BLACK;
            },
            .gray4 => blk: {
                const idx = row_off + (gx >> 1);
                if (idx >= buf.len) break :blk fallback;
                const g4: u4 = if ((gx & 1) == 0) @truncate(buf[idx] >> 4) else @truncate(buf[idx] & 0x0F);
                break :blk Color.fromGray4(g4);
            },
            .gray8 => blk: {
                const idx = row_off + gx;
                if (idx >= buf.len) break :blk fallback;
                break :blk Color.fromGray8(buf[idx]);
            },
            .rgb565 => blk: {
                const idx = row_off + @as(usize, gx) * 2;
                if (idx + 1 >= buf.len) break :blk fallback;
                const v: u16 = @as(u16, buf[idx]) | (@as(u16, buf[idx + 1]) << 8);
                break :blk Color.fromRgb565(v);
            },
            .argb8888 => blk: {
                const idx = row_off + @as(usize, gx) * 4;
                if (idx + 3 >= buf.len) break :blk fallback;
                const v: u32 = @as(u32, buf[idx]) | (@as(u32, buf[idx + 1]) << 8) | (@as(u32, buf[idx + 2]) << 16) | (@as(u32, buf[idx + 3]) << 24);
                break :blk Color.fromArgb8888(v);
            },
        };
    }

    pub fn setPixel(self: *Surface, x: u16, y: u16, color: Color) void {
        if (x >= self.clip.w or y >= self.clip.h) {
            self.oob_writes += 1;
            return;
        }
        self.writeAbsPixel(self.clip.x +| x, self.clip.y +| y, color);
        self.markDirtyLocal(Rect.init(x, y, 1, 1));
    }

    pub inline fn setPixelUncheckedDirty(self: *Surface, x: u16, y: u16, color: Color) void {
        if (x >= self.clip.w or y >= self.clip.h) return;
        self.writeAbsPixel(self.clip.x +| x, self.clip.y +| y, color);
    }

    pub fn getPixel(self: *const Surface, x: u16, y: u16) Color {
        if (x >= self.clip.w or y >= self.clip.h) return Color.WHITE;
        return self.readAbsPixel(self.clip.x +| x, self.clip.y +| y, Color.WHITE);
    }

    pub fn blendPixelCov16(self: *Surface, x: u16, y: u16, fg: Color, bg_fallback: Color, cov: u5) void {
        if (cov == 0 or x >= self.clip.w or y >= self.clip.h) return;
        const gx = self.clip.x +| x;
        const gy = self.clip.y +| y;
        if (cov >= 16) {
            self.writeAbsPixel(gx, gy, fg);
        } else {
            const base = self.readAbsPixel(gx, gy, bg_fallback);
            self.writeAbsPixel(gx, gy, Color.blendCov16(fg, base, cov));
        }
        self.markDirtyLocal(Rect.init(x, y, 1, 1));
    }

    pub fn clear(self: *Surface, color: Color) void {
        self.fillRect(self.bounds(), color);
    }

    pub fn fillRect(self: *Surface, r: Rect, color: Color) void {
        const cl = r.clamp(self.clip.w, self.clip.h);
        if (cl.isEmpty()) return;
        self.markDirtyLocal(cl);
        if (self.pixels == null) return;
        // Fast full-buffer memset when filling the entire gray4/gray8/gray1 surface.
        if (self.clip.x == 0 and self.clip.y == 0 and cl.x == 0 and cl.y == 0 and cl.w == self.fb_w and cl.h == self.fb_h) {
            const buf = self.pixels.?;
            if (self.format == .gray4) {
                const g4: u8 = color.toGray4();
                @memset(buf, (g4 << 4) | g4);
                return;
            }
            if (self.format == .gray8) {
                @memset(buf, color.toGray8());
                return;
            }
            if (self.format == .gray1) {
                @memset(buf, if (color.toGray8() >= 128) 0xFF else 0x00);
                return;
            }
        }
        if (self.format == .gray4) {
            const buf = self.pixels.?;
            const g4: u8 = color.toGray4();
            const pair: u8 = (g4 << 4) | g4;
            const gx0: usize = self.clip.x +| cl.x;
            const gx1: usize = @min(gx0 + cl.w, self.fb_w);
            if (gx0 < gx1) {
                var dy: u16 = 0;
                while (dy < cl.h) : (dy += 1) {
                    const gy: usize = self.clip.y +| cl.y +| dy;
                    if (gy >= self.fb_h) break;
                    const row_off = gy * self.stride_bytes;
                    var x = gx0;
                    if ((x & 1) == 1) {
                        const idx = row_off + (x >> 1);
                        if (idx < buf.len) buf[idx] = (buf[idx] & 0xF0) | g4;
                        x += 1;
                    }
                    const even_end = gx1 & ~@as(usize, 1);
                    if (x < even_end) {
                        const b0 = row_off + (x >> 1);
                        const b1 = row_off + (even_end >> 1);
                        if (b1 <= buf.len) @memset(buf[b0..b1], pair);
                        x = even_end;
                    }
                    if (x < gx1) {
                        const idx = row_off + (x >> 1);
                        if (idx < buf.len) buf[idx] = (buf[idx] & 0x0F) | (g4 << 4);
                    }
                }
            }
            return;
        }
        var dy: u16 = 0;
        while (dy < cl.h) : (dy += 1) {
            const gy = self.clip.y +| cl.y +| dy;
            var dx: u16 = 0;
            while (dx < cl.w) : (dx += 1) {
                self.writeAbsPixel(self.clip.x +| cl.x +| dx, gy, color);
            }
        }
    }

    pub fn strokeRect(self: *Surface, r: Rect, thickness: u16, color: Color) void {
        if (r.isEmpty()) return;
        const t = @max(thickness, 1);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = (r.y +| r.h) -| t, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
        self.fillRect(.{ .x = (r.x +| r.w) -| t, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
    }

    pub fn hline(self: *Surface, x: u16, y: u16, len: u16, color: Color) void {
        self.fillRect(Rect.init(x, y, len, 1), color);
    }

    pub fn vline(self: *Surface, x: u16, y: u16, len: u16, color: Color) void {
        self.fillRect(Rect.init(x, y, 1, len), color);
    }

    /// Blits an 8-bit grayscale buffer into `dst`, using 4x4 Bayer dithering on `gray4`/`gray1`.
    pub fn blitGray8Dither(self: *Surface, dst: Rect, src: []const u8, src_stride: u16) void {
        const cl = dst.clamp(self.clip.w, self.clip.h);
        if (cl.isEmpty()) return;
        self.markDirtyLocal(cl);
        if (self.pixels == null) return;
        var dy: u16 = 0;
        while (dy < cl.h) : (dy += 1) {
            const off: usize = @as(usize, dy) * src_stride;
            const py = cl.y +| dy;
            const gy = self.clip.y +| py;
            var dx: u16 = 0;
            while (dx < cl.w and off + dx < src.len) : (dx += 1) {
                const px = cl.x +| dx;
                const g8 = src[off + dx];
                const col: Color = switch (self.format) {
                    .gray1 => if (@as(u16, g8) * 16 > (@as(u16, BAYER_4X4[py & 3][px & 3]) + 1) * 255) Color.WHITE else Color.BLACK,
                    .gray4 => Color.fromGray4(bayerGray4(px, py, g8)),
                    .gray8, .rgb565, .argb8888 => Color.fromGray8(g8),
                };
                self.writeAbsPixel(self.clip.x +| px, gy, col);
            }
        }
    }

    pub fn crc32(self: *const Surface) u32 {
        const buf = self.pixels orelse return 0;
        return std.hash.Crc32.hash(buf);
    }
};
