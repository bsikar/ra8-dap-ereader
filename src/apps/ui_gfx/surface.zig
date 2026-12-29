//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete rendering surface (`gray4`, `gray8`), `Color`, and `Rect`
//! layout combinators for `ra8-dap-ereader`.

const std = @import("std");

pub const PixelFormat = enum(u8) {
    gray4,
    gray8,
};

/// Ordered 4x4 Bayer threshold matrix (values 0..15) for smooth E-Ink/1-bit dithering.
pub const BAYER_4X4: [4][4]u8 = .{
    .{ 0, 8, 2, 10 },
    .{ 12, 4, 14, 6 },
    .{ 3, 11, 1, 9 },
    .{ 15, 7, 13, 5 },
};

const bayer_lut: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        const scaled: u16 = @as(u16, @intCast(i)) * 15;
        const base: u8 = @intCast(scaled / 255);
        const rem: u16 = scaled % 255;
        const thr: u8 = if (rem == 0 or base == 15) 0 else @intCast((rem * 16) / 255);
        t[i] = (base << 4) | (thr & 0x0F);
    }
    break :blk t;
};

/// Quantizes 8-bit grayscale (`0..255`) to 4-bit E-Ink (`0..15`) via ordered 4x4 Bayer dithering.
pub inline fn bayerGray4(x: u16, y: u16, gray8: u8) u4 {
    const entry = bayer_lut[gray8];
    const base: u4 = @truncate(entry >> 4);
    const thr: u8 = entry & 0x0F;
    return if (thr > BAYER_4X4[y & 3][x & 3]) base + 1 else base;
}

pub const Color = packed struct(u32) {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const black = fromGray4(0);
    pub const ink = fromGray4(0);
    pub const ink_soft = fromGray4(2);
    pub const dark_gray = fromGray4(4);
    pub const slate = fromGray4(6);
    pub const mid_gray = fromGray4(8);
    pub const silver = fromGray4(11);
    pub const light_gray = fromGray4(12);
    pub const paper_tint = fromGray4(13);
    pub const paper_warm = fromGray4(14);
    pub const white = fromGray4(15);
    pub const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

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
            .gray4 => (@as(u32, w) + 1) / 2,
            .gray8 => @as(u32, w),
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
        }
    }

    inline fn readAbsPixel(self: *const Surface, gx: u16, gy: u16, fallback: Color) Color {
        const buf = self.pixels orelse return fallback;
        if (gx >= self.fb_w or gy >= self.fb_h) return fallback;
        const row_off: usize = @as(usize, gy) * self.stride_bytes;
        return switch (self.format) {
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
        if (x >= self.clip.w or y >= self.clip.h) return Color.white;
        return self.readAbsPixel(self.clip.x +| x, self.clip.y +| y, Color.white);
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
        // Fast full-buffer memset when filling the entire gray4/gray8 surface.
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
        }
        if (self.format == .gray4) {
            const buf = self.pixels.?;
            const g4: u8 = color.toGray4();
            const pair: u8 = (g4 << 4) | g4;
            const gx0: usize = self.clip.x +| cl.x;
            const gx1: usize = @min(gx0 + cl.w, self.fb_w);
            if (gx0 < gx1) {
                for (0..cl.h) |dy_idx| {
                    const dy: u16 = @intCast(dy_idx);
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
        for (0..cl.h) |dy_idx| {
            const dy: u16 = @intCast(dy_idx);
            const gy = self.clip.y +| cl.y +| dy;
            for (0..cl.w) |dx_idx| {
                const dx: u16 = @intCast(dx_idx);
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

    /// Blits an 8-bit grayscale buffer into `dst`, using 4x4 Bayer dithering on `gray4`.
    pub fn blitGray8Dither(self: *Surface, dst: Rect, src: []const u8, src_stride: u16) void {
        const cl = dst.clamp(self.clip.w, self.clip.h);
        if (cl.isEmpty()) return;
        self.markDirtyLocal(cl);
        if (self.pixels == null) return;
        for (0..cl.h) |dy_idx| {
            const dy: u16 = @intCast(dy_idx);
            const off: usize = @as(usize, dy) * src_stride;
            const py = cl.y +| dy;
            const gy = self.clip.y +| py;
            var dx: u16 = 0;
            while (dx < cl.w and off + dx < src.len) : (dx += 1) {
                const px = cl.x +| dx;
                const g8 = src[off + dx];
                const col: Color = switch (self.format) {
                    .gray4 => Color.fromGray4(bayerGray4(px, py, g8)),
                    .gray8 => Color.fromGray8(g8),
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

/// Shared `fw_os.AppDescriptor` builder for first-party apps.
pub fn firstPartyDescriptor(
    comptime Os: type,
    id: []const u8,
    title: []const u8,
    icon: Os.IconId,
    memory_budget_kb: u32,
    keep_alive_background: bool,
) Os.AppDescriptor {
    return .{
        .id = id,
        .title = title,
        .icon = icon,
        .kind = .first_party,
        .memory_budget_kb = memory_budget_kb,
        .keep_alive_background = keep_alive_background,
    };
}

/// Maps any app `RefreshHint` enum (`.none`, `.fast_du`, optional `.ultra_a2`,
/// `.quality_gc16`) onto the host OS `RefreshMode` enum.
pub fn mapRefreshHint(comptime RefreshMode: type, hint: anytype) RefreshMode {
    if (hint == .none) return .none;
    if (hint == .fast_du) return .du;
    if (comptime @hasField(@TypeOf(hint), "ultra_a2")) {
        if (hint == .ultra_a2) {
            return if (comptime @hasField(RefreshMode, "a2")) .a2 else .du;
        }
    }
    return .gc16;
}

/// Shared `fw_os.App.onFrame` pipeline: consumes the app refresh hint, wraps
/// `canvas` in a zero-copy `Surface`, runs `draw_fn(inner, .{ .surf, .theme })`,
/// commits the coalesced dirty bounding box, and returns the mapped `RefreshMode`.
pub fn renderAdapterFrame(
    comptime Os: type,
    inner: anytype,
    canvas: *Os.Canvas,
    comptime draw_fn: anytype,
) Os.RefreshMode {
    const hint = inner.consumeRefreshHint();
    if (hint == .none) return .none;
    var surf = Surface.fromFwOsCanvas(canvas);
    const theme: *const @import("theme.zig").Theme = &@import("theme.zig").Theme.epaper_light;
    _ = draw_fn(inner, .{ .surf = &surf, .theme = theme });
    surf.commitToFwOsCanvas(canvas);
    return mapRefreshHint(Os.RefreshMode, hint);
}

/// Best-effort return to the launcher home screen.
pub inline fn goHome(ctx: anytype) void {
    ctx.goHome() catch {};
}

test "surface Rect combinators handle saturation, clamping, splits, and grid edges" {
    const full = Rect.init(0, 0, 100, 80);
    try std.testing.expect(!full.isEmpty());
    try std.testing.expect((Rect{}).isEmpty());
    try std.testing.expectEqual(@as(u16, 100), full.right());
    try std.testing.expectEqual(@as(u16, 80), full.bottom());

    // Saturating right/bottom at u16 max.
    const huge = Rect.init(65530, 65530, 100, 100);
    try std.testing.expectEqual(std.math.maxInt(u16), huge.right());
    try std.testing.expectEqual(std.math.maxInt(u16), huge.bottom());

    // contains rejects negative and exclusive edge coordinates.
    try std.testing.expect(full.contains(0, 0));
    try std.testing.expect(full.contains(99, 79));
    try std.testing.expect(!full.contains(100, 0));
    try std.testing.expect(!full.contains(0, 80));
    try std.testing.expect(!full.contains(-1, 0));
    try std.testing.expect(!(Rect{}).contains(0, 0));

    // Over-inset saturates cleanly to empty dimensions.
    const over = full.insetXY(60, 50);
    try std.testing.expect(over.isEmpty());
    try std.testing.expectEqual(@as(u16, 0), over.w);
    try std.testing.expectEqual(@as(u16, 0), over.h);

    // Splits clamp when requested size exceeds rect size.
    const st = full.splitTop(200);
    try std.testing.expectEqual(@as(u16, 80), st.top.h);
    try std.testing.expect(st.rest.isEmpty());
    const sb = full.splitBottom(200);
    try std.testing.expectEqual(@as(u16, 80), sb.bottom.h);
    try std.testing.expectEqual(@as(u16, 0), sb.bottom.y);
    const sl = full.splitLeft(200);
    try std.testing.expectEqual(@as(u16, 100), sl.left.w);
    const sr = full.splitRight(200);
    try std.testing.expectEqual(@as(u16, 100), sr.right.w);
    try std.testing.expectEqual(@as(u16, 0), sr.right.x);

    // gridCell rejects invalid indices and zero dimensions.
    try std.testing.expect(full.gridCell(0, 2, 0, 0, 4, 4).isEmpty());
    try std.testing.expect(full.gridCell(2, 0, 0, 0, 4, 4).isEmpty());
    try std.testing.expect(full.gridCell(2, 2, 2, 0, 4, 4).isEmpty());
    try std.testing.expect(full.gridCell(2, 2, 0, 2, 4, 4).isEmpty());
    const c = full.gridCell(2, 2, 1, 1, 10, 10);
    try std.testing.expectEqual(Rect.init(55, 45, 45, 35), c);

    // intersect, clamp, and unionWith edge cases.
    try std.testing.expect(Rect.init(0, 0, 10, 10).intersect(Rect.init(10, 0, 10, 10)).isEmpty());
    try std.testing.expectEqual(Rect.init(5, 5, 5, 5), Rect.init(0, 0, 10, 10).intersect(Rect.init(5, 5, 20, 20)));
    try std.testing.expect(Rect.init(100, 0, 10, 10).clamp(100, 80).isEmpty());
    try std.testing.expectEqual(Rect.init(90, 70, 10, 10), Rect.init(90, 70, 50, 50).clamp(100, 80));
    try std.testing.expectEqual(c, (Rect{}).unionWith(c));
    try std.testing.expectEqual(c, c.unionWith(.{}));
    try std.testing.expectEqual(Rect.init(0, 0, 100, 80), Rect.init(0, 0, 20, 20).unionWith(Rect.init(80, 60, 20, 20)));
}

test "surface Color blending, Bayer dithering, and gray4/gray8 clipping invariants" {
    // Luma ordering: green > red > blue.
    try std.testing.expect(Color.fromRgb(0, 255, 0).toGray8() > Color.fromRgb(255, 0, 0).toGray8());
    try std.testing.expect(Color.fromRgb(255, 0, 0).toGray8() > Color.fromRgb(0, 0, 255).toGray8());
    try std.testing.expectEqual(Color.white, Color.blend(Color.black, Color.white, 0));
    try std.testing.expectEqual(Color.black, Color.blend(Color.black, Color.white, 255));
    try std.testing.expectEqual(Color.white, Color.blendCov16(Color.black, Color.white, 0));
    try std.testing.expectEqual(Color.black, Color.blendCov16(Color.black, Color.white, 16));
    try std.testing.expectEqual(Color.black, Color.blendCov16(Color.black, Color.white, 31));
    const mid = Color.blend4(Color.white, Color.black, 8);
    try std.testing.expect(mid.r > 120 and mid.r < 145);

    // Bayer dithering stays in bounds and spreads mid-gray across two adjacent levels.
    try std.testing.expectEqual(@as(u4, 0), bayerGray4(0, 0, 0));
    try std.testing.expectEqual(@as(u4, 15), bayerGray4(3, 3, 255));
    var saw_low = false;
    var saw_high = false;
    for (0..4) |y| {
        for (0..4) |x| {
            const g = bayerGray4(@intCast(x), @intCast(y), 128);
            if (g == 7) saw_low = true;
            if (g == 8) saw_high = true;
        }
    }
    try std.testing.expect(saw_low and saw_high);

    // Odd-width gray4 stride rounds up cleanly; unaligned fillRect isolates packed nibbles.
    try std.testing.expectEqual(@as(u32, 3), Surface.bytesPerRow(5, .gray4));
    try std.testing.expectEqual(@as(u32, 5), Surface.bytesPerRow(5, .gray8));
    var fb4: [3 * 6]u8 = undefined;
    var s4 = Surface.init(5, 6, &fb4, .gray4);
    s4.clear(Color.white);
    const white_crc = s4.crc32();
    s4.fillRect(Rect.init(1, 1, 3, 2), Color.black);
    try std.testing.expect(s4.crc32() != white_crc);
    try std.testing.expectEqual(@as(u4, 15), s4.getPixel(0, 1).toGray4());
    try std.testing.expectEqual(@as(u4, 0), s4.getPixel(1, 1).toGray4());
    try std.testing.expectEqual(@as(u4, 0), s4.getPixel(3, 2).toGray4());
    try std.testing.expectEqual(@as(u4, 15), s4.getPixel(4, 1).toGray4());
    try std.testing.expectEqual(@as(u4, 15), s4.getPixel(2, 3).toGray4());

    // OOB pixel writes are counted and ignored; subSurface clips without touching neighbors.
    s4.setPixel(5, 0, Color.black);
    s4.setPixel(0, 6, Color.black);
    try std.testing.expectEqual(@as(u32, 2), s4.oob_writes);
    var sub = s4.subSurface(Rect.init(1, 3, 2, 2));
    sub.fillRect(Rect.init(0, 0, 10, 10), Color.mid_gray);
    try std.testing.expectEqual(@as(u4, 8), s4.getPixel(1, 3).toGray4());
    try std.testing.expectEqual(@as(u4, 15), s4.getPixel(3, 3).toGray4());
    try std.testing.expectEqual(@as(u32, 0), sub.oob_writes);

    // gray8 blendPixelCov16 and blitGray8Dither stay strictly clipped.
    var fb8: [16 * 16]u8 = @splat(255);
    var s8 = Surface.init(16, 16, &fb8, .gray8);
    s8.blendPixelCov16(2, 2, Color.black, Color.white, 8);
    try std.testing.expect(s8.getPixel(2, 2).toGray8() > 115 and s8.getPixel(2, 2).toGray8() < 140);
    s8.strokeRect(Rect.init(4, 4, 6, 5), 1, Color.black);
    try std.testing.expectEqual(@as(u8, 0), s8.getPixel(4, 4).toGray8());
    try std.testing.expectEqual(@as(u8, 255), s8.getPixel(6, 6).toGray8());
    const src8 = [_]u8{ 0, 64, 128, 192, 255 };
    s8.blitGray8Dither(Rect.init(12, 12, 10, 4), &src8, 5);
    try std.testing.expectEqual(@as(u8, 0), s8.getPixel(12, 12).toGray8());
    try std.testing.expectEqual(@as(u8, 192), s8.getPixel(15, 12).toGray8());
    try std.testing.expectEqual(@as(u32, 0), s8.oob_writes);

    // Headless surface coalesces dirty bounds with zero pixel storage.
    var hs = Surface.headless(100, 100, .gray4);
    try std.testing.expect(!hs.has_dirty);
    try std.testing.expectEqual(@as(u32, 0), hs.crc32());
    hs.hline(10, 20, 30, Color.black);
    hs.vline(5, 10, 40, Color.black);
    try std.testing.expect(hs.has_dirty);
    try std.testing.expectEqual(Rect.init(5, 10, 35, 40), hs.dirty_bounds);
}

test "surface adapter helpers map refresh hints, descriptors, and frame rendering" {
    const MockOs = @import("mock_os.zig").MockOs;
    const Hint3 = enum(u8) { none, fast_du, quality_gc16 };
    const Hint4 = enum(u8) { none, fast_du, ultra_a2, quality_gc16 };
    const ModeNoA2 = enum(u8) { none, du, gc16 };

    try std.testing.expectEqual(MockOs.RefreshMode.none, mapRefreshHint(MockOs.RefreshMode, Hint3.none));
    try std.testing.expectEqual(MockOs.RefreshMode.du, mapRefreshHint(MockOs.RefreshMode, Hint3.fast_du));
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, mapRefreshHint(MockOs.RefreshMode, Hint3.quality_gc16));
    try std.testing.expectEqual(MockOs.RefreshMode.a2, mapRefreshHint(MockOs.RefreshMode, Hint4.ultra_a2));
    try std.testing.expectEqual(ModeNoA2.du, mapRefreshHint(ModeNoA2, Hint4.ultra_a2));

    const desc = firstPartyDescriptor(MockOs, "demo", "Demo", .settings, 128, true);
    try std.testing.expectEqualStrings("demo", desc.id);
    try std.testing.expectEqualStrings("Demo", desc.title);
    try std.testing.expectEqual(MockOs.IconId.settings, desc.icon);
    try std.testing.expectEqual(MockOs.AppKind.first_party, desc.kind);
    try std.testing.expectEqual(@as(u32, 128), desc.memory_budget_kb);
    try std.testing.expect(desc.keep_alive_background);

    const DummyInner = struct {
        hint: Hint4 = .none,
        draws: u32 = 0,
        fn consumeRefreshHint(self: *@This()) Hint4 {
            const h = self.hint;
            self.hint = .none;
            return h;
        }
    };
    const DummyCtx = struct { surf: *Surface, theme: *const @import("theme.zig").Theme };
    const drawDummy = struct {
        fn draw(inner: *DummyInner, rctx: DummyCtx) bool {
            inner.draws += 1;
            rctx.surf.fillRect(Rect.init(0, 0, 8, 8), rctx.theme.ink);
            return true;
        }
    }.draw;

    var inner = DummyInner{};
    var canvas = MockOs.Canvas{};
    try std.testing.expectEqual(MockOs.RefreshMode.none, renderAdapterFrame(MockOs, &inner, &canvas, drawDummy));
    try std.testing.expectEqual(@as(u32, 0), inner.draws);
    try std.testing.expectEqual(@as(u32, 0), canvas.draw_calls);

    inner.hint = .ultra_a2;
    try std.testing.expectEqual(MockOs.RefreshMode.a2, renderAdapterFrame(MockOs, &inner, &canvas, drawDummy));
    try std.testing.expectEqual(@as(u32, 1), inner.draws);
    try std.testing.expectEqual(@as(u32, 1), canvas.draw_calls);

    var ctx = MockOs.AppContext{};
    goHome(&ctx);
    try std.testing.expect(ctx.went_home);
}
