//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic drawing primitives for `ui_gfx` (zero `anytype`, zero float):
//! rounded cards & pills, Bayer dithering & gradients, AA lines/circles/rings/arcs/gauges,
//! elevated paper cards, progress bars, sliders, toggles, and chevrons.

const std = @import("std");
const surface = @import("surface.zig");
const font = @import("font.zig");

pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const FontId = font.FontId;
pub const BAYER_4X4 = surface.BAYER_4X4;
pub const bayerGray4 = surface.bayerGray4;

pub const ChevronDir = enum(u8) { left, right, up, down };

// Quarter-wave sine LUT (Q8 0..255; 91 B) & octant atan LUT (quarter-degrees 0..180; 33 B).
const SIN_Q8: *const [91]u8 =
    "\x00\x04\x09\x0D\x12\x16\x1B\x1F\x23\x28\x2C\x31\x35\x39\x3E\x42\x46\x4B\x4F\x53\x57\x5B\x60\x64\x68\x6C\x70\x74\x78\x7C\x7F\x83\x87\x8B\x8F\x92\x96\x99\x9D\xA0\xA4\xA7\xAB\xAE\xB1\xB4\xB7\xBA\xBE\xC0\xC3\xC6\xC9\xCC\xCE\xD1\xD3\xD6\xD8\xDB\xDD\xDF\xE1\xE3\xE5\xE7\xE9\xEB\xEC\xEE\xF0\xF1\xF3\xF4\xF5\xF6\xF7\xF8\xF9\xFA\xFB\xFC\xFD\xFD\xFE\xFE\xFE\xFF\xFF\xFF\xFF";
const ATAN_Q4: *const [33]u8 =
    "\x00\x07\x0E\x15\x1D\x24\x2A\x31\x38\x3F\x45\x4C\x52\x58\x5F\x64\x6A\x70\x75\x7B\x80\x85\x8A\x8F\x93\x98\x9C\xA1\xA5\xA9\xAD\xB0\xB4";

pub fn sinQ8(deg: i32) i32 {
    const d: usize = @intCast(@mod(deg, 360));
    if (d <= 90) return SIN_Q8[d];
    if (d <= 180) return SIN_Q8[180 - d];
    if (d <= 270) return -@as(i32, SIN_Q8[d - 180]);
    return -@as(i32, SIN_Q8[360 - d]);
}

pub fn cosQ8(deg: i32) i32 {
    return sinQ8(deg + 90);
}

fn atan2ClockDeg4(dx: i32, dy: i32) u16 {
    const ax: u32 = @abs(dx);
    const ay: u32 = @abs(dy);
    const mv = @max(ax, ay);
    if (mv == 0) return 0;
    const sc = @min(ax, ay) * 32;
    const i: usize = @intCast(@min(sc / mv, 32));
    const oct: u16 = if (i >= 32) 180 else @intCast(@as(u32, ATAN_Q4[i]) + ((@as(u32, ATAN_Q4[i + 1]) - ATAN_Q4[i]) * (sc % mv) + mv / 2) / mv);
    if (dx >= 0 and dy <= 0) return if (ax <= ay) oct else 360 - oct;
    if (dx >= 0 and dy > 0) return if (ax >= ay) 360 + oct else 720 - oct;
    if (dx < 0 and dy >= 0) return if (ax <= ay) 720 + oct else 1080 - oct;
    return if (ax >= ay) 1080 + oct else 1440 - oct;
}

inline fn cov16(v: i32) u5 {
    return @intCast(@max(@min(v, 16), 0));
}

fn plot4(surf: *Surface, x0: u16, x1: u16, y0: u16, y1: u16, col: Color, bg: Color, cov: u5) void {
    surf.blendPixelCov16(x0, y0, col, bg, cov);
    surf.blendPixelCov16(x1, y0, col, bg, cov);
    surf.blendPixelCov16(x0, y1, col, bg, cov);
    surf.blendPixelCov16(x1, y1, col, bg, cov);
}

/// Signed distance in Q4 (1/16 px) to a corner of radius `r` at local top-left offset `(dx, dy)`.
fn sdfCorner16(dx: u16, dy: u16, r: u16) i32 {
    const r16: i32 = @as(i32, r) * 16;
    const qx: i32 = r16 - @as(i32, dx) * 16 - 8;
    const qy: i32 = r16 - @as(i32, dy) * 16 - 8;
    if (qx > 0 and qy > 0) {
        const uqx: u32 = @intCast(qx);
        const uqy: u32 = @intCast(qy);
        return @as(i32, @intCast(std.math.sqrt(uqx * uqx + uqy * uqy))) - r16;
    }
    return @max(qx, qy) - r16;
}

/// Signed distance in Q4 (1/16 px) to rounded-rect `r` with corner radius `rad` at pixel `(px, py)`.
fn sdfBox16(px: i32, py: i32, r: Rect, rad: u16) i32 {
    const hw16: i32 = @as(i32, r.w) * 8;
    const hh16: i32 = @as(i32, r.h) * 8;
    const r16: i32 = @as(i32, rad) * 16;
    const ax: i32 = @intCast(@abs((px - @as(i32, r.x)) * 16 + 8 - hw16));
    const ay: i32 = @intCast(@abs((py - @as(i32, r.y)) * 16 + 8 - hh16));
    const qx: i32 = ax - (hw16 - r16);
    const qy: i32 = ay - (hh16 - r16);
    if (qx > 0 and qy > 0) {
        const uqx: u32 = @intCast(qx);
        const uqy: u32 = @intCast(qy);
        return @as(i32, @intCast(std.math.sqrt(uqx * uqx + uqy * uqy))) - r16;
    }
    return @max(qx, qy) - r16;
}

inline fn ditherColorAt(surf: *const Surface, x: u16, y: u16, gray8: u8) Color {
    return switch (surf.format) {
        .gray4 => Color.fromGray4(bayerGray4(x, y, gray8)),
        .gray8 => Color.fromGray8(gray8),
    };
}

/// Fills `rect` with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`).
pub fn fillRectDither(surf: *Surface, rect: Rect, gray8: u8) void {
    const c = rect.clamp(surf.width(), surf.height());
    if (c.isEmpty()) return;
    if (surf.format != .gray4 or (gray8 % 17) == 0) {
        surf.fillRect(c, Color.fromGray8(gray8));
        return;
    }
    surf.markDirtyLocal(c);
    if (surf.format == .gray4) {
        const buf = surf.pixels orelse return;
        var tile: [4][4]u8 = undefined;
        for (0..4) |ty| {
            for (0..4) |tx| {
                tile[ty][tx] = bayerGray4(@intCast(tx), @intCast(ty), gray8);
            }
        }
        const gx0: usize = surf.clip.x +| c.x;
        const gx1: usize = @min(gx0 + c.w, surf.fb_w);
        if (gx0 < gx1) {
            for (0..c.h) |dy_idx| {
                const dy: u16 = @intCast(dy_idx);
                const gy: usize = surf.clip.y +| c.y +| dy;
                if (gy >= surf.fb_h) break;
                const row_off = gy * surf.stride_bytes;
                const trow = tile[gy & 3];
                const p0: u8 = (trow[0] << 4) | trow[1];
                const p1: u8 = (trow[2] << 4) | trow[3];
                var x = gx0;
                if ((x & 1) == 1) {
                    const idx = row_off + (x >> 1);
                    if (idx < buf.len) buf[idx] = (buf[idx] & 0xF0) | trow[x & 3];
                    x += 1;
                }
                const even_end = gx1 & ~@as(usize, 1);
                while (x < even_end) : (x += 2) {
                    const idx = row_off + (x >> 1);
                    if (idx < buf.len) buf[idx] = if ((x & 2) == 0) p0 else p1;
                }
                if (x < gx1) {
                    const idx = row_off + (x >> 1);
                    if (idx < buf.len) buf[idx] = (buf[idx] & 0x0F) | (trow[x & 3] << 4);
                }
            }
        }
        return;
    }
    var py: u16 = c.y;
    while (py < c.y +| c.h) : (py += 1) {
        var px: u16 = c.x;
        while (px < c.x +| c.w) : (px += 1) {
            surf.setPixelUncheckedDirty(px, py, ditherColorAt(surf, px, py, gray8));
        }
    }
}

/// Applies a translucent 31.25% sparse 4x4 Bayer dither scrim over `rect`, overwriting
/// only matching pattern pixels (`BAYER_4X4[gy & 3][gx & 3] < 5`) with mid-gray so the
/// underlying UI stays softly legible on 4-bit E-Ink instead of being wiped opaque gray.
pub fn fillRectScrim(surf: *Surface, rect: Rect) void {
    const c = rect.clamp(surf.width(), surf.height());
    if (c.isEmpty()) return;
    surf.markDirtyLocal(c);
    const buf = surf.pixels orelse return;
    const gx0: usize = surf.clip.x +| c.x;
    const gx1: usize = @min(gx0 + c.w, surf.fb_w);
    if (gx0 >= gx1) return;
    const scrim_g4: u8 = 7;
    const scrim_g8: u8 = scrim_g4 * 17;
    for (0..c.h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const gy: usize = surf.clip.y +| c.y +| dy;
        if (gy >= surf.fb_h) break;
        const row_off = gy * surf.stride_bytes;
        const brow = BAYER_4X4[gy & 3];
        if (surf.format == .gray4) {
            var x = gx0;
            if ((x & 1) == 1) {
                if (brow[x & 3] < 5) {
                    const idx = row_off + (x >> 1);
                    if (idx < buf.len) buf[idx] = (buf[idx] & 0xF0) | scrim_g4;
                }
                x += 1;
            }
            const m0 = brow[0] < 5;
            const m1 = brow[1] < 5;
            const m2 = brow[2] < 5;
            const m3 = brow[3] < 5;
            const keep0: u8 = (if (m0) @as(u8, 0x00) else 0xF0) | (if (m1) @as(u8, 0x00) else 0x0F);
            const set0: u8 = (if (m0) scrim_g4 << 4 else 0) | (if (m1) scrim_g4 else 0);
            const keep1: u8 = (if (m2) @as(u8, 0x00) else 0xF0) | (if (m3) @as(u8, 0x00) else 0x0F);
            const set1: u8 = (if (m2) scrim_g4 << 4 else 0) | (if (m3) scrim_g4 else 0);
            const even_end = gx1 & ~@as(usize, 1);
            if (keep0 != 0xFF or keep1 != 0xFF) {
                while (x < even_end) : (x += 2) {
                    const idx = row_off + (x >> 1);
                    if (idx < buf.len) {
                        if ((x & 2) == 0) {
                            if (keep0 != 0xFF) buf[idx] = (buf[idx] & keep0) | set0;
                        } else {
                            if (keep1 != 0xFF) buf[idx] = (buf[idx] & keep1) | set1;
                        }
                    }
                }
            } else {
                x = even_end;
            }
            if (x < gx1 and brow[x & 3] < 5) {
                const idx = row_off + (x >> 1);
                if (idx < buf.len) buf[idx] = (buf[idx] & 0x0F) | (scrim_g4 << 4);
            }
        } else {
            var x = gx0;
            while (x < gx1) : (x += 1) {
                if (brow[x & 3] < 5) {
                    const idx = row_off + x;
                    if (idx < buf.len) buf[idx] = scrim_g8;
                }
            }
        }
    }
}

/// Applies a clean, noise-free subtle luminance dim over `rect` for E-Ink overlays
/// (such as QuickShade) without coarse checkerboard speckling.
pub fn fillRectSoftTint(surf: *Surface, rect: Rect, dark_mode: bool) void {
    const c = rect.clamp(surf.width(), surf.height());
    if (c.isEmpty()) return;
    surf.markDirtyLocal(c);
    const buf = surf.pixels orelse return;
    const gx0: usize = surf.clip.x +| c.x;
    const gx1: usize = @min(gx0 + c.w, surf.fb_w);
    if (gx0 >= gx1) return;
    for (0..c.h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const gy: usize = surf.clip.y +| c.y +| dy;
        if (gy >= surf.fb_h) break;
        const row_off = gy * surf.stride_bytes;
        if (surf.format == .gray4) {
            var x = gx0;
            while (x < gx1) : (x += 1) {
                const idx = row_off + (x >> 1);
                if (idx >= buf.len) continue;
                const shift: u3 = if ((x & 1) == 0) 4 else 0;
                const mask: u8 = if ((x & 1) == 0) 0x0F else 0xF0;
                const cur: u8 = (buf[idx] >> shift) & 0x0F;
                const next: u8 = if (dark_mode)
                    (if (cur >= 3) cur - 2 else cur)
                else
                    (if (cur >= 13) cur - 2 else if (cur >= 9) cur - 1 else cur);
                buf[idx] = (buf[idx] & mask) | (next << shift);
            }
        } else {
            var x = gx0;
            while (x < gx1) : (x += 1) {
                const idx = row_off + x;
                if (idx >= buf.len) continue;
                const cur = buf[idx];
                buf[idx] = if (dark_mode)
                    (if (cur >= 48) cur - 32 else cur)
                else
                    (if (cur >= 200) cur - 28 else if (cur >= 140) cur - 14 else cur);
            }
        }
    }
}

/// Unified Q4 integer SDF rounded-rect fill/stroke rasterizer.
/// Straight spans hit `surf.fillRect` (packed `.gray4` fast path); only the 4 symmetric
/// corners run SDF coverage math, eliminating fill-through-border halos cleanly.
noinline fn fillStrokeRoundedRect(surf: *Surface, rect: Rect, radius: u16, fill_opt: ?Color, border: Color, thickness: u16) void {
    if (rect.isEmpty()) return;
    const t = thickness;
    if (fill_opt == null and t == 0) return;
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    if (t > 0 and (t *| 2 >= rect.w or t *| 2 >= rect.h)) {
        fillStrokeRoundedRect(surf, rect, r, border, border, 0);
        return;
    }
    if (r == 0) {
        if (fill_opt) |fill| {
            surf.fillRect(if (t > 0) rect.inset(t) else rect, fill);
        }
        if (t > 0) surf.strokeRect(rect, t, border);
        return;
    }

    const cx: u16 = @min(@max(r, t), rect.w / 2);
    const cy: u16 = @min(@max(r, t), rect.h / 2);
    const mid_w: u16 = rect.w -| (cx * 2);
    const mid_h: u16 = rect.h -| (cy * 2);

    if (t > 0) {
        if (mid_w > 0) {
            surf.fillRect(Rect.init(rect.x +| cx, rect.y, mid_w, t), border);
            surf.fillRect(Rect.init(rect.x +| cx, rect.y +| (rect.h - t), mid_w, t), border);
        }
        if (mid_h > 0) {
            surf.fillRect(Rect.init(rect.x, rect.y +| cy, t, mid_h), border);
            surf.fillRect(Rect.init(rect.x +| (rect.w - t), rect.y +| cy, t, mid_h), border);
        }
    }
    if (fill_opt) |fill| {
        if (mid_h > 0 and rect.w > t * 2) {
            surf.fillRect(Rect.init(rect.x +| t, rect.y +| cy, rect.w - t * 2, mid_h), fill);
        }
        if (mid_w > 0 and cy > t) {
            surf.fillRect(Rect.init(rect.x +| cx, rect.y +| t, mid_w, cy - t), fill);
            surf.fillRect(Rect.init(rect.x +| cx, rect.y +| (rect.h - cy), mid_w, cy - t), fill);
        }
    }

    surf.markDirtyLocal(rect);
    if (surf.pixels == null) return;
    const t16: i32 = @as(i32, t) * 16;
    const x_right: u16 = rect.x +| (rect.w - 1);
    const y_bot: u16 = rect.y +| (rect.h - 1);
    const rx_span: u16 = (rect.x +| rect.w) -| cx;

    for (0..cy) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const y0 = rect.y +| dy;
        const y1 = y_bot -| dy;
        for (0..cx) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const sd16 = sdfCorner16(dx, dy, r);
            const cov_out = cov16(8 - sd16);
            if (cov_out == 0) continue;
            const cov_in: u5 = if (t > 0) cov16(sd16 + t16 + 8) else 0;
            const x0 = rect.x +| dx;
            const x1 = x_right -| dx;

            if (fill_opt) |fill| {
                if (cov_out == 16 and cov_in == 0) {
                    const rem = cx - dx;
                    surf.fillRect(Rect.init(x0, y0, rem, 1), fill);
                    surf.fillRect(Rect.init(rx_span, y0, rem, 1), fill);
                    surf.fillRect(Rect.init(x0, y1, rem, 1), fill);
                    surf.fillRect(Rect.init(rx_span, y1, rem, 1), fill);
                    break;
                }
                const col = if (cov_in == 0) fill else if (cov_in == 16) border else Color.blendCov16(border, fill, cov_in);
                plot4(surf, x0, x1, y0, y1, col, fill, cov_out);
            } else {
                const cov = @min(cov_out, cov_in);
                if (cov == 0) {
                    if (cov_in == 0) break;
                    continue;
                }
                plot4(surf, x0, x1, y0, y1, border, Color.white, cov);
            }
        }
    }
}

/// Fills a rounded rectangle with solid `color` and 4-bit SDF anti-aliased corners.
pub fn fillRoundedRect(surf: *Surface, rect: Rect, radius: u16, color: Color) void {
    fillStrokeRoundedRect(surf, rect, radius, color, color, 0);
}

/// Fills a rounded rectangle with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`) and AA corners.
pub fn fillRoundedRectDither(surf: *Surface, rect: Rect, radius: u16, gray8: u8) void {
    if (rect.isEmpty()) return;
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    if (r == 0) {
        fillRectDither(surf, rect, gray8);
        return;
    }
    if (rect.h > r * 2) fillRectDither(surf, Rect.init(rect.x, rect.y +| r, rect.w, rect.h - r * 2), gray8);
    if (rect.w > r * 2) {
        fillRectDither(surf, Rect.init(rect.x +| r, rect.y, rect.w - r * 2, r), gray8);
        fillRectDither(surf, Rect.init(rect.x +| r, rect.y +| (rect.h - r), rect.w - r * 2, r), gray8);
    }
    surf.markDirtyLocal(rect);
    if (surf.pixels == null) return;
    const x_right: u16 = rect.x +| (rect.w - 1);
    const y_bot: u16 = rect.y +| (rect.h - 1);
    for (0..r) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const y0 = rect.y +| dy;
        const y1 = y_bot -| dy;
        for (0..r) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const cov = cov16(8 - sdfCorner16(dx, dy, r));
            if (cov == 0) continue;
            const x0 = rect.x +| dx;
            const x1 = x_right -| dx;
            surf.blendPixelCov16(x0, y0, ditherColorAt(surf, x0, y0, gray8), Color.white, cov);
            surf.blendPixelCov16(x1, y0, ditherColorAt(surf, x1, y0, gray8), Color.white, cov);
            surf.blendPixelCov16(x0, y1, ditherColorAt(surf, x0, y1, gray8), Color.white, cov);
            surf.blendPixelCov16(x1, y1, ditherColorAt(surf, x1, y1, gray8), Color.white, cov);
        }
    }
}

/// Strokes a rounded rectangle border of `thickness` pixels with 4-bit SDF anti-aliased corners.
pub fn strokeRoundedRect(surf: *Surface, rect: Rect, radius: u16, thickness: u16, color: Color) void {
    fillStrokeRoundedRect(surf, rect, radius, null, color, @max(thickness, 1));
}

/// Smooth perimeter-only Q4 SDF drop shadow blending translucent black over the canvas.
/// Skips the interior covered by `rect` (~40x fewer pixels), produces smooth speckle-free
/// E-Ink grayscale steps and zero bright halo on inverted surfaces.
noinline fn drawDropShadow(surf: *Surface, rect: Rect, radius: u16, elevation: u8) void {
    if (rect.isEmpty() or elevation == 0) return;
    const elev: u16 = @min(elevation, 3);
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    const ox: u16 = @max(elev / 2, 1);
    const oy: u16 = elev;
    const blur: u16 = elev + 2;
    const max_cov: i32 = @as(i32, elev) + 2;
    const srect = Rect.init(rect.x +| ox, rect.y +| oy, rect.w, rect.h);
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    const x0: i32 = @max(@as(i32, rect.x), 0);
    const y0: i32 = @max(@as(i32, rect.y), 0);
    const x1: i32 = @min(@as(i32, srect.x) + @as(i32, srect.w) + @as(i32, blur), cw);
    const y1: i32 = @min(@as(i32, srect.y) + @as(i32, srect.h) + @as(i32, blur), ch);
    if (x0 >= x1 or y0 >= y1) return;
    surf.markDirtyLocal(Rect.init(@intCast(x0), @intCast(y0), @intCast(x1 - x0), @intCast(y1 - y0)));
    if (surf.pixels == null) return;

    const rx0: i32 = rect.x;
    const ry0: i32 = rect.y;
    const rx1: i32 = @as(i32, rect.x) + rect.w;
    const ry1: i32 = @as(i32, rect.y) + rect.h;
    const ri: i32 = r;
    const blur16: i32 = @as(i32, blur) * 16;
    const span16: i32 = blur16 + 8;

    var py: i32 = y0;
    while (py < y1) : (py += 1) {
        const in_mid_y = py >= ry0 + ri and py < ry1 - ri;
        const in_rect_y = py >= ry0 and py < ry1;
        const skip_x0: i32 = if (in_mid_y) rx0 else if (in_rect_y) rx0 + ri else x1;
        const skip_x1: i32 = if (in_mid_y) rx1 else if (in_rect_y) rx1 - ri else x1;
        var px: i32 = x0;
        while (px < x1) : (px += 1) {
            if (px >= skip_x0 and px < skip_x1) {
                px = skip_x1 - 1;
                continue;
            }
            const sd16 = sdfBox16(px, py, srect, r);
            if (sd16 >= blur16) continue;
            const num: i32 = (blur16 - @max(sd16, -8)) * max_cov;
            const cov = cov16(@divTrunc(num + @divTrunc(span16, 2), span16));
            if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), Color.black, Color.white, cov);
        }
    }
}

/// Draws a smooth ordered-dithered luminance gradient across `rect`.
pub fn drawGradientBand(surf: *Surface, rect: Rect, start_gray8: u8, end_gray8: u8, vertical: bool) void {
    const c = rect.clamp(surf.width(), surf.height());
    if (c.isEmpty()) return;
    if (start_gray8 == end_gray8) {
        fillRectDither(surf, c, start_gray8);
        return;
    }
    surf.markDirtyLocal(c);
    const s0: i32 = start_gray8;
    const diff: i32 = @as(i32, end_gray8) - s0;
    const denom: i32 = @max(@as(i32, if (vertical) c.h else c.w) - 1, 1);
    for (0..c.h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        for (0..c.w) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const step: i32 = if (vertical) dy else dx;
            const g8: u8 = @intCast(@max(@min(s0 + @divTrunc(diff * step, denom), 255), 0));
            surf.setPixelUncheckedDirty(c.x +| dx, c.y +| dy, ditherColorAt(surf, c.x +| dx, c.y +| dy, g8));
        }
    }
}

/// Draws a rounded card with optional subtle AA drop shadow.
pub fn drawCard(surf: *Surface, rect: Rect, radius: u16, fill: Color, border: Color, thickness: u16, shadow: bool) void {
    if (shadow) drawDropShadow(surf, rect, radius, 1);
    fillStrokeRoundedRect(surf, rect, radius, fill, border, thickness);
}

/// Draws an elevated paper/glass card with smooth SDF drop shadow (`elevation` 0..3) and top highlight.
pub fn drawCardElevated(surf: *Surface, rect: Rect, radius: u16, fill: Color, border: Color, elevation: u8) void {
    if (rect.isEmpty()) return;
    const luma = fill.toGray8();
    const dark = luma <= 80;
    if (elevation >= 1) drawDropShadow(surf, rect, radius, elevation);
    const bt: u16 = if (elevation >= 3) 2 else 1;
    fillStrokeRoundedRect(surf, rect, radius, fill, border, bt);
    if (!dark and luma < 250 and rect.w > radius * 2 + 4 and rect.h > 4) {
        const ins = @max(radius, 2);
        surf.hline(rect.x +| ins, rect.y +| bt, rect.w -| (ins * 2), Color.white);
    }
}

/// Draws a rounded pill button/badge with centered AA text and true semicircular endcaps.
pub fn drawPill(surf: *Surface, rect: Rect, font_id: FontId, text: []const u8, filled: bool, fg: Color, bg: Color) void {
    const r = @min(rect.h / 2, @as(u16, 36));
    if (filled) {
        fillRoundedRect(surf, rect, r, fg);
    } else {
        fillStrokeRoundedRect(surf, rect, r, bg, fg, 2);
    }
    font.drawTextAligned(surf, font_id, rect, text, .center, if (filled) bg else fg, if (filled) fg else bg);
}

/// Draws a single hairline or editorial double rule.
pub fn drawRule(surf: *Surface, x: u16, y: u16, w: u16, color: Color, double_rule: bool) void {
    surf.hline(x, y, w, color);
    if (double_rule) surf.hline(x, y +| 4, w, color);
}

fn segDist2Q8(px: i32, py: i32, x0: i32, y0: i32, x1: i32, y1: i32, vx: i64, vy: i64, len2: i64) u64 {
    const wx: i64 = @as(i64, px) - x0;
    const wy: i64 = @as(i64, py) - y0;
    if (len2 == 0) return @intCast((wx * wx + wy * wy) * 256);
    const dot: i64 = wx * vx + wy * vy;
    if (dot <= 0) return @intCast((wx * wx + wy * wy) * 256);
    if (dot >= len2) {
        const ux: i64 = @as(i64, px) - x1;
        const uy: i64 = @as(i64, py) - y1;
        return @intCast((ux * ux + uy * uy) * 256);
    }
    const cross: i64 = wx * vy - wy * vx;
    return (@as(u64, @intCast(cross * cross)) * 256) / @as(u64, @intCast(len2));
}

/// Draws an anti-aliased line segment `(x0, y0) -> (x1, y1)` of `thickness` px (zero float).
pub noinline fn drawLineAA(surf: *Surface, x0: i32, y0: i32, x1: i32, y1: i32, thickness: u8, fg: Color, bg: Color) void {
    const t: i32 = @max(thickness, 1);
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    if (cw == 0 or ch == 0) return;
    const vx: i64 = @as(i64, x1) - x0;
    const vy: i64 = @as(i64, y1) - y0;
    const len2: i64 = vx * vx + vy * vy;
    if (len2 == 0) {
        fillCircleAA(surf, x0, y0, @max(@divTrunc(t, 2), 1), fg, bg);
        return;
    }
    const pad: i32 = @divTrunc(t, 2) + 2;
    const hw16: i32 = t * 8;
    const xm = @abs(x1 - x0) >= @abs(y1 - y0);
    const a_lo_seg: i32 = @min(if (xm) x0 else y0, if (xm) x1 else y1);
    const a_hi_seg: i32 = @max(if (xm) x0 else y0, if (xm) x1 else y1);
    var a: i32 = @max(a_lo_seg - pad, 0);
    const a_hi = @min(a_hi_seg + pad, (if (xm) cw else ch) - 1);
    while (a <= a_hi) : (a += 1) {
        const ac: i32 = @max(@min(a, a_hi_seg), a_lo_seg);
        const est: i32 = if (xm) y0 + @as(i32, @intCast(@divTrunc(@as(i64, ac - x0) * vy, vx))) else x0 + @as(i32, @intCast(@divTrunc(@as(i64, ac - y0) * vx, vy)));
        var b: i32 = @max(est - pad - 1, 0);
        const b_hi = @min(est + pad + 1, (if (xm) ch else cw) - 1);
        while (b <= b_hi) : (b += 1) {
            const px = if (xm) a else b;
            const py = if (xm) b else a;
            const d2 = segDist2Q8(px, py, x0, y0, x1, y1, vx, vy, len2);
            const cov = cov16(hw16 + 8 - @as(i32, @intCast(std.math.sqrt(d2))));
            if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, cov);
        }
    }
}

/// Draws a smooth anti-aliased filled triangle via integer Q4 signed edge distance.
pub noinline fn fillTriangleAA(surf: *Surface, x0: i32, y0: i32, x1: i32, y1: i32, x2: i32, y2: i32, fg: Color, bg: Color) void {
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    if (cw == 0 or ch == 0) return;
    const area2: i32 = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
    if (area2 == 0) return;
    const vx = [3]i32{ x0, if (area2 > 0) x1 else x2, if (area2 > 0) x2 else x1 };
    const vy = [3]i32{ y0, if (area2 > 0) y1 else y2, if (area2 > 0) y2 else y1 };
    var ex: [3]i32 = undefined;
    var ey: [3]i32 = undefined;
    var len16: [3]i32 = undefined;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        ex[i] = vx[j] - vx[i];
        ey[i] = vy[j] - vy[i];
        const l2: u32 = @intCast((ex[i] * ex[i] + ey[i] * ey[i]) * 256);
        len16[i] = @max(@as(i32, @intCast(std.math.sqrt(l2))), 1);
    }
    const bx0 = @max(@min(vx[0], @min(vx[1], vx[2])) - 1, 0);
    const by0 = @max(@min(vy[0], @min(vy[1], vy[2])) - 1, 0);
    const bx1 = @min(@max(vx[0], @max(vx[1], vx[2])) + 1, cw - 1);
    const by1 = @min(@max(vy[0], @max(vy[1], vy[2])) + 1, ch - 1);
    if (bx0 > bx1 or by0 > by1) return;

    var py: i32 = by0;
    while (py <= by1) : (py += 1) {
        const py2: i32 = py * 2 + 1;
        var px: i32 = bx0;
        while (px <= bx1) : (px += 1) {
            const px2: i32 = px * 2 + 1;
            var min_d16: i32 = 16;
            for (0..3) |i| {
                const cross2: i32 = ex[i] * (py2 - vy[i] * 2) - ey[i] * (px2 - vx[i] * 2);
                const d16: i32 = @divTrunc(cross2 * 128, len16[i]);
                if (d16 < min_d16) min_d16 = d16;
            }
            const cov = cov16(min_d16 + 8);
            if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, cov);
        }
    }
}

/// Draws a smooth anti-aliased filled circle.
pub fn fillCircleAA(surf: *Surface, cx: i32, cy: i32, r: i32, fg: Color, bg: Color) void {
    if (r > 0) drawArcAA(surf, cx, cy, r, r, 0, 360, fg, bg);
}

/// Draws a smooth anti-aliased circular ring of `thickness` pixels.
pub fn strokeCircleAA(surf: *Surface, cx: i32, cy: i32, r: i32, thickness: i32, fg: Color, bg: Color) void {
    if (r > 0 and thickness > 0) drawArcAA(surf, cx, cy, r, @min(thickness, r), 0, 360, fg, bg);
}

/// Draws an anti-aliased circular arc/ring/disk (`start_deg` 0 = 12 o'clock clockwise, `sweep_deg` 0..360)
/// with seamless inline Q4 round endcaps for all thicknesses >= 1.
pub noinline fn drawArcAA(surf: *Surface, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, fg: Color, bg: Color) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const t_eff: i32 = @min(thickness, r);
    const full = sweep_deg >= 360;
    const disk = full and t_eff >= r;
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    const start4: u16 = @intCast(@mod(@as(i32, start_deg), 360) * 4);
    const sweep4: u16 = @as(u16, @min(sweep_deg, 360)) * 4;
    const r_in: i32 = @max(r - t_eff, 0);
    const r_skip: i32 = if (disk) @max(r - 1, 0) else @max(r_in - 1, 0);
    const ro2: i64 = @as(i64, r + 1) * (r + 1);
    const rs2: i64 = @as(i64, r_skip) * r_skip;

    const ht16: i32 = t_eff * 8;
    const rm16: i32 = r * 16 - ht16;
    const ed: i32 = @as(i32, start_deg) + sweep_deg;
    const sx16: i32 = @divTrunc(rm16 * sinQ8(start_deg), 255);
    const sy16: i32 = -@divTrunc(rm16 * cosQ8(start_deg), 255);
    const ex16: i32 = @divTrunc(rm16 * sinQ8(ed), 255);
    const ey16: i32 = -@divTrunc(rm16 * cosQ8(ed), 255);
    const cap_r: i32 = ht16 + 8;
    const cap_lim: u32 = @intCast(cap_r * cap_r);

    var dy: i32 = -(r + 1);
    while (dy <= r + 1) : (dy += 1) {
        const py = cy + dy;
        const dy2: i64 = @as(i64, dy) * dy;
        if (py < 0 or py >= ch or ro2 < dy2) continue;
        const dx_o: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(ro2 - dy2))));
        const dx_s: i32 = if (r_skip > 0 and rs2 > dy2) @intCast(std.math.sqrt(@as(u32, @intCast(rs2 - dy2)))) else -1;
        if (disk and dx_s >= 0 and @min(cx + dx_s, cw - 1) >= @max(cx - dx_s, 0)) {
            surf.fillRect(Rect.init(@intCast(@max(cx - dx_s, 0)), @intCast(py), @intCast(@min(cx + dx_s, cw - 1) - @max(cx - dx_s, 0) + 1), 1), fg);
        }
        const dy16: i32 = dy * 16;
        var dx: i32 = -dx_o;
        while (dx <= dx_o) : (dx += 1) {
            if (dx_s >= 0 and dx >= -dx_s and dx <= dx_s) {
                dx = dx_s;
                continue;
            }
            const px = cx + dx;
            if (px < 0 or px >= cw) continue;
            const in_sweep = full or ((atan2ClockDeg4(dx, dy) + 1440 - start4) % 1440 <= sweep4);
            var cov: u5 = 0;
            if (in_sweep) {
                const d16: i32 = @intCast(std.math.sqrt(@as(u32, @intCast((@as(i64, dx) * dx + dy2) * 256))));
                const cov_o = cov16(r * 16 + 8 - d16);
                cov = if (disk) cov_o else @min(cov_o, cov16(d16 - (r_in * 16 - 8)));
            } else {
                const dx16: i32 = dx * 16;
                var cap_d2: u32 = cap_lim;
                const dxs: i32 = dx16 - sx16;
                const dys: i32 = dy16 - sy16;
                if (@abs(dxs) < cap_r and @abs(dys) < cap_r) {
                    cap_d2 = @intCast(dxs * dxs + dys * dys);
                }
                const dxe: i32 = dx16 - ex16;
                const dye: i32 = dy16 - ey16;
                if (@abs(dxe) < cap_r and @abs(dye) < cap_r) {
                    cap_d2 = @min(cap_d2, @as(u32, @intCast(dxe * dxe + dye * dye)));
                }
                if (cap_d2 < cap_lim) {
                    cov = cov16(cap_r - @as(i32, @intCast(std.math.sqrt(cap_d2))));
                }
            }
            if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, cov);
        }
    }
}

/// Draws a complete anti-aliased rotary arc gauge (halo-free split track + active `permille` 0..1000 fill).
pub fn drawArcGauge(surf: *Surface, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, permille: u16, fg: Color, track: Color, bg: Color) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const sw = @min(sweep_deg, 360);
    const active: u16 = @intCast((@as(u32, sw) * @min(permille, 1000) + 500) / 1000);
    if (active < sw) {
        const rem_start: i16 = @intCast(@mod(@as(i32, start_deg) + active, 360));
        drawArcAA(surf, cx, cy, r, thickness, rem_start, sw - active, track, bg);
    }
    if (active > 0) drawArcAA(surf, cx, cy, r, thickness, start_deg, active, fg, bg);
}

/// Draws a pill-ended progress bar supporting LTR and RTL fill directions.
pub fn drawProgressBar(surf: *Surface, rect: Rect, permille: u16, fg: Color, track_bg: Color, border: Color, rtl: bool) void {
    if (rect.isEmpty()) return;
    fillStrokeRoundedRect(surf, rect, rect.h / 2, track_bg, border, 1);
    const iw = rect.w -| 2;
    const ih = rect.h -| 2;
    const fw: u16 = @intCast((@as(u32, iw) * @min(permille, 1000)) / 1000);
    if (fw > 0 and ih > 0) {
        const fh: u16 = @min(ih, @max(fw, 2));
        const fy: u16 = rect.y +| 1 +| (ih -| fh) / 2;
        const fx: u16 = if (rtl) rect.x +| 1 +| (iw -| fw) else rect.x +| 1;
        fillRoundedRect(surf, Rect.init(fx, fy, fw, fh), fh / 2, fg);
    }
}

/// Draws a tactile slider track with filled range and crisp halo-free AA circular thumb knob.
/// Insets track endpoints by the thumb knob radius so 0%/100% thumbs stay strictly inside `rect`.
pub fn drawSlider(surf: *Surface, rect: Rect, pct: u8, fg: Color, bg: Color, track: Color) void {
    if (rect.isEmpty()) return;
    const th: u16 = @max(@min(rect.h / 3, 10), 6);
    const ty: u16 = rect.y +| (rect.h -| th) / 2;
    const kr: i32 = @max(@as(i32, @intCast(rect.h / 2)) - 1, 10);
    const kr_u: u16 = @intCast(kr);
    const inset_x: u16 = if (rect.w > kr_u *| 2 +| 8) kr_u else 0;
    const tx0: u16 = rect.x +| inset_x;
    const tw: u16 = rect.w -| (inset_x *| 2);
    const track_r = Rect.init(tx0, ty, tw, th);
    fillStrokeRoundedRect(surf, track_r, th / 2, track, fg, 1);
    const fw: u16 = @intCast((@as(u32, @min(pct, 100)) * tw) / 100);
    if (fw > 0) {
        const fh: u16 = @min(th, @max(fw, 2));
        const fy: u16 = ty +| (th -| fh) / 2;
        fillRoundedRect(surf, Rect.init(tx0, fy, fw, fh), fh / 2, fg);
    }
    const cx: i32 = @as(i32, tx0) + fw;
    const cy: i32 = @as(i32, rect.y) + @as(i32, rect.h / 2);
    fillCircleAA(surf, cx, cy, kr - 1, bg, bg);
    strokeCircleAA(surf, cx, cy, kr, 3, fg, bg);
    fillCircleAA(surf, cx, cy, @max(@divTrunc(kr, 3), 3), fg, bg);
}

/// Draws a tactile pill toggle switch (`96x44` standard hitbox).
pub fn drawToggle(surf: *Surface, x: u16, y: u16, on: bool, fg: Color, bg: Color) void {
    const r = Rect.init(x, y, 96, 44);
    if (on) {
        fillRoundedRect(surf, r, 22, fg);
    } else {
        fillStrokeRoundedRect(surf, r, 22, bg, fg, 2);
    }
    fillCircleAA(surf, @as(i32, x) + (if (on) @as(i32, 72) else 24), @as(i32, y) + 22, 15, if (on) bg else fg, if (on) fg else bg);
}

/// Shared 0..16 normalized vector polyline helper rendered single-pass via union SDF
/// to prevent double-blended dark blobs at shared joints and crossings.
pub noinline fn drawSegs16(surf: *Surface, ix: i32, iy: i32, si: i32, segs: []const [4]u8, t: u8, fg: Color, bg: Color) void {
    if (segs.len == 0) return;
    if (segs.len == 1 or segs.len > 12) {
        for (segs) |sg| {
            drawLineAA(
                surf,
                ix + @divTrunc(si * sg[0], 16),
                iy + @divTrunc(si * sg[1], 16),
                ix + @divTrunc(si * sg[2], 16),
                iy + @divTrunc(si * sg[3], 16),
                t,
                fg,
                bg,
            );
        }
        return;
    }
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    if (cw == 0 or ch == 0) return;
    const ti: i32 = @max(t, 1);
    const hw16: i32 = ti * 8;
    const pad: i32 = @divTrunc(ti, 2) + 2;
    const lim_d2: u64 = @intCast(@as(i64, hw16 + 8) * (hw16 + 8));

    const Seg = struct { x0: i32, y0: i32, x1: i32, y1: i32, vx: i64, vy: i64, len2: i64 };
    var pre: [12]Seg = undefined;
    var min_x: i32 = cw;
    var min_y: i32 = ch;
    var max_x: ?i32 = null;
    var max_y: ?i32 = null;
    for (segs, 0..) |sg, i| {
        const x0 = ix + @divTrunc(si * sg[0], 16);
        const y0 = iy + @divTrunc(si * sg[1], 16);
        const x1 = ix + @divTrunc(si * sg[2], 16);
        const y1 = iy + @divTrunc(si * sg[3], 16);
        const vx: i64 = @as(i64, x1) - x0;
        const vy: i64 = @as(i64, y1) - y0;
        pre[i] = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .vx = vx, .vy = vy, .len2 = vx * vx + vy * vy };
        min_x = @min(min_x, @min(x0, x1));
        min_y = @min(min_y, @min(y0, y1));
        const hi_x = @max(x0, x1);
        const hi_y = @max(y0, y1);
        max_x = if (max_x) |cur| @max(cur, hi_x) else hi_x;
        max_y = if (max_y) |cur| @max(cur, hi_y) else hi_y;
    }
    const bx0 = @max(min_x - pad, 0);
    const by0 = @max(min_y - pad, 0);
    const bx1 = @min((max_x orelse return) + pad, cw - 1);
    const by1 = @min((max_y orelse return) + pad, ch - 1);
    if (bx0 > bx1 or by0 > by1) return;

    var py: i32 = by0;
    while (py <= by1) : (py += 1) {
        var px: i32 = bx0;
        while (px <= bx1) : (px += 1) {
            var best: u64 = lim_d2;
            for (pre[0..segs.len]) |s| {
                const d2 = segDist2Q8(px, py, s.x0, s.y0, s.x1, s.y1, s.vx, s.vy, s.len2);
                if (d2 < best) best = d2;
            }
            if (best < lim_d2) {
                const cov = cov16(hw16 + 8 - @as(i32, @intCast(std.math.sqrt(best))));
                if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, cov);
            }
        }
    }
}

/// Draws a crisp anti-aliased chevron (`<`, `>`, `^`, `v`).
pub fn drawChevron(surf: *Surface, x: u16, y: u16, size: u16, dir: ChevronDir, fg: Color, bg: Color) void {
    const t: u8 = @intCast(@max(@min(size / 8, 4), 2));
    const segs: [2][4]u8 = switch (dir) {
        .right => .{ .{ 4, 2, 12, 8 }, .{ 12, 8, 4, 14 } },
        .left => .{ .{ 12, 2, 4, 8 }, .{ 4, 8, 12, 14 } },
        .down => .{ .{ 2, 4, 8, 12 }, .{ 8, 12, 14, 4 } },
        .up => .{ .{ 2, 12, 8, 4 }, .{ 8, 4, 14, 12 } },
    };
    drawSegs16(surf, x, y, @max(@as(i32, size), 8), &segs, t, fg, bg);
}

test "SDF rounded-rect AA corners, speckle-free shadow, and zero inverted-surface halo" {
    var fb: [(160 * 120) / 2]u8 = undefined;
    var surf = Surface.init(160, 120, &fb, .gray4);
    surf.clear(Color.white);

    // 1. Rounded rect produces genuine 4-bit AA mid-tones on corners and solid straight interior.
    fillRoundedRect(&surf, Rect.init(16, 16, 64, 48), 14, Color.black);
    var has_aa = false;
    for (16..30) |y_idx| {
        const y: u16 = @intCast(y_idx);
        for (16..30) |x_idx| {
            const x: u16 = @intCast(x_idx);
            const g4 = surf.getPixel(x, y).toGray4();
            if (g4 > 0 and g4 < 15) has_aa = true;
        }
    }
    try std.testing.expect(has_aa);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(48, 16).toGray4());
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(48, 15).toGray4());

    // 2. Elevated card shadow fades monotonically without Bayer checkerboard oscillation.
    surf.clear(Color.white);
    drawCardElevated(&surf, Rect.init(20, 20, 100, 60), 14, Color.paper_warm, Color.black, 2);
    const s0 = surf.getPixel(70, 80).toGray4();
    const s2 = surf.getPixel(70, 82).toGray4();
    const s4 = surf.getPixel(70, 84).toGray4();
    try std.testing.expect(s0 < 15 and s0 <= s2 and s2 <= s4);
    // Horizontal uniformity across straight bottom shadow (no 4x4 Bayer speckle).
    try std.testing.expectEqual(s2, surf.getPixel(71, 82).toGray4());
    try std.testing.expectEqual(s2, surf.getPixel(72, 82).toGray4());
    try std.testing.expectEqual(s2, surf.getPixel(73, 82).toGray4());

    // 3. Inverted-surface elevated card emits ZERO bright-gray shadow halo on BLACK bg.
    surf.clear(Color.black);
    drawCardElevated(&surf, Rect.init(20, 20, 100, 60), 14, Color.fromGray4(2), Color.white, 2);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(70, 81).toGray4());
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(70, 83).toGray4());
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(122, 50).toGray4());

    // 4. AA triangle, low-permille progress bar, slider, toggle, and round-capped thin arc.
    surf.clear(Color.white);
    fillTriangleAA(&surf, 12, 12, 36, 24, 12, 36, Color.black, Color.white);
    var tri_aa = false;
    var ty: u16 = 12;
    while (ty <= 36) : (ty += 1) {
        var tx: u16 = 12;
        while (tx <= 36) : (tx += 1) {
            const g4 = surf.getPixel(tx, ty).toGray4();
            if (g4 > 0 and g4 < 15) tri_aa = true;
        }
    }
    try std.testing.expect(tri_aa);
    drawProgressBar(&surf, Rect.init(10, 50, 120, 16), 15, Color.black, Color.paper_warm, Color.black, false);
    drawSlider(&surf, Rect.init(16, 76, 120, 28), 35, Color.black, Color.white, Color.light_gray);
    drawToggle(&surf, 48, 4, false, Color.black, Color.white);
    drawArcAA(&surf, 120, 28, 16, 2, -45, 90, Color.black, Color.white);
    drawChevron(&surf, 134, 14, 20, .right, Color.black, Color.white);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    // 5. Gray8 elevated card darkens paper background cleanly without bright halo.
    var fb8: [120 * 100]u8 = undefined;
    var s8 = Surface.init(120, 100, &fb8, .gray8);
    s8.clear(Color.white);
    drawCardElevated(&s8, Rect.init(16, 16, 80, 56), 14, Color.paper_warm, Color.black, 2);
    const sh_px = s8.getPixel(56, 73);
    try std.testing.expect(sh_px.toGray8() < Color.white.toGray8());
    try std.testing.expectEqual(@as(u32, 0), s8.oob_writes);

    // 6. Sparse Bayer scrim preserves 68.75% of underlying black & white pixels (never opaque).
    surf.clear(Color.white);
    surf.fillRect(Rect.init(16, 16, 32, 32), Color.black);
    fillRectScrim(&surf, Rect.init(0, 0, 160, 120));
    var preserved_white: u32 = 0;
    var preserved_black: u32 = 0;
    var scrimmed_px: u32 = 0;
    for (16..48) |sy_idx| {
        const sy: u16 = @intCast(sy_idx);
        for (16..80) |sx_idx| {
            const sx: u16 = @intCast(sx_idx);
            const g4 = surf.getPixel(sx, sy).toGray4();
            if (sx < 48) {
                if (g4 == 0) preserved_black += 1 else scrimmed_px += 1;
            } else {
                if (g4 == 15) preserved_white += 1 else scrimmed_px += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 704), preserved_black);
    try std.testing.expectEqual(@as(u32, 704), preserved_white);
    try std.testing.expectEqual(@as(u32, 640), scrimmed_px);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
