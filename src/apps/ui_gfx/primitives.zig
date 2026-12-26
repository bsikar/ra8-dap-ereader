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

fn cornerInset(r: u16, dy: u16) u16 {
    if (r == 0 or dy >= r) return 0;
    const ri: i32 = @intCast(r);
    const dist: i32 = ri - 1 - @as(i32, @intCast(dy));
    const rem: i32 = ri * ri - dist * dist;
    if (rem <= 0) return r;
    const inset: i32 = ri - @as(i32, @intCast(std.math.sqrt(@as(u32, @intCast(rem)))));
    return if (inset > 0) @intCast(inset) else 0;
}

inline fn ditherColorAt(surf: *const Surface, x: u16, y: u16, gray8: u8) Color {
    return switch (surf.format) {
        .gray1 => if (@as(u16, gray8) * 16 > (@as(u16, BAYER_4X4[y & 3][x & 3]) + 1) * 255) Color.WHITE else Color.BLACK,
        .gray4 => Color.fromGray4(bayerGray4(x, y, gray8)),
        .gray8, .rgb565, .argb8888 => Color.fromGray8(gray8),
    };
}

/// Fills `rect` with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`).
pub fn fillRectDither(surf: *Surface, rect: Rect, gray8: u8) void {
    const c = rect.clamp(surf.width(), surf.height());
    if (c.isEmpty()) return;
    if (surf.format != .gray1 and (surf.format != .gray4 or (gray8 % 17) == 0)) {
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
            var dy: u16 = 0;
            while (dy < c.h) : (dy += 1) {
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

/// Fills a rounded rectangle with solid `color`.
pub fn fillRoundedRect(surf: *Surface, rect: Rect, radius: u16, color: Color) void {
    if (rect.isEmpty()) return;
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    if (r <= 1) {
        surf.fillRect(rect, color);
        return;
    }
    var row: u16 = 0;
    while (row < r) : (row += 1) {
        const ins = cornerInset(r, row);
        const span = rect.w -| (ins * 2);
        surf.fillRect(Rect.init(rect.x +| ins, rect.y +| row, span, 1), color);
        surf.fillRect(Rect.init(rect.x +| ins, rect.y +| (rect.h - 1 - row), span, 1), color);
    }
    if (rect.h > r * 2) surf.fillRect(Rect.init(rect.x, rect.y +| r, rect.w, rect.h - r * 2), color);
}

/// Fills a rounded rectangle with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`).
pub fn fillRoundedRectDither(surf: *Surface, rect: Rect, radius: u16, gray8: u8) void {
    if (rect.isEmpty()) return;
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    if (r <= 1) {
        fillRectDither(surf, rect, gray8);
        return;
    }
    var row: u16 = 0;
    while (row < r) : (row += 1) {
        const ins = cornerInset(r, row);
        const span = rect.w -| (ins * 2);
        fillRectDither(surf, Rect.init(rect.x +| ins, rect.y +| row, span, 1), gray8);
        fillRectDither(surf, Rect.init(rect.x +| ins, rect.y +| (rect.h - 1 - row), span, 1), gray8);
    }
    if (rect.h > r * 2) fillRectDither(surf, Rect.init(rect.x, rect.y +| r, rect.w, rect.h - r * 2), gray8);
}

/// Strokes a rounded rectangle border of `thickness` pixels.
pub fn strokeRoundedRect(surf: *Surface, rect: Rect, radius: u16, thickness: u16, color: Color) void {
    if (rect.isEmpty()) return;
    const t = @max(thickness, 1);
    const r = @min(radius, @min(rect.w / 2, rect.h / 2));
    if (r <= 1) {
        surf.strokeRect(rect, t, color);
        return;
    }
    var row: u16 = 0;
    while (row < rect.h) : (row += 1) {
        const dy: u16 = if (row < r) row else if (row >= rect.h - r) rect.h - 1 - row else r;
        const ins = cornerInset(r, dy);
        if (row < t or row >= rect.h -| t) {
            surf.fillRect(Rect.init(rect.x +| ins, rect.y +| row, rect.w -| (ins * 2), 1), color);
        } else {
            const inner_ins = if (dy >= t) cornerInset(r -| t, dy -| t) else r;
            const side_w = @min(@max(t, (inner_ins +| t) -| ins), rect.w -| (ins * 2));
            surf.fillRect(Rect.init(rect.x +| ins, rect.y +| row, side_w, 1), color);
            surf.fillRect(Rect.init((rect.x +| rect.w) -| (ins +| side_w), rect.y +| row, side_w, 1), color);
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
    var dy: u16 = 0;
    while (dy < c.h) : (dy += 1) {
        var dx: u16 = 0;
        while (dx < c.w) : (dx += 1) {
            const step: i32 = if (vertical) dy else dx;
            const g8: u8 = @intCast(@max(@min(s0 + @divTrunc(diff * step, denom), 255), 0));
            surf.setPixelUncheckedDirty(c.x +| dx, c.y +| dy, ditherColorAt(surf, c.x +| dx, c.y +| dy, g8));
        }
    }
}

/// Draws a rounded card with optional crisp ink offset shadow.
pub fn drawCard(surf: *Surface, rect: Rect, radius: u16, fill: Color, border: Color, thickness: u16, shadow: bool) void {
    if (shadow) fillRoundedRect(surf, Rect.init(rect.x +| 3, rect.y +| 3, rect.w, rect.h), radius, Color.SILVER);
    fillRoundedRect(surf, rect, radius, fill);
    if (thickness > 0) strokeRoundedRect(surf, rect, radius, thickness, border);
}

/// Draws an elevated paper/glass card with layered Bayer drop shadow (`elevation` 0..3) and top highlight.
pub fn drawCardElevated(surf: *Surface, rect: Rect, radius: u16, fill: Color, border: Color, elevation: u8) void {
    if (rect.isEmpty()) return;
    const luma = fill.toGray8();
    const dark = luma <= 80;
    if (elevation >= 1) {
        const off: u16 = @min(@as(u16, elevation) * 2, 6);
        const r = @min(radius, @min(rect.w / 2, rect.h / 2));
        if (elevation >= 2) {
            const g_far: u8 = if (dark) 28 else 228;
            fillRectDither(surf, Rect.init(rect.x +| r, rect.y +| rect.h, rect.w -| r, off + 2), g_far);
            fillRectDither(surf, Rect.init(rect.x +| rect.w, rect.y +| r, off, rect.h -| r +| (off + 2)), g_far);
        }
        const ox = @max(off / 2, 1);
        const oy = @max(off, 2);
        const g_near: u8 = if (dark) 10 else 188;
        fillRectDither(surf, Rect.init(rect.x +| r, rect.y +| rect.h, rect.w -| r, oy), g_near);
        fillRectDither(surf, Rect.init(rect.x +| rect.w, rect.y +| r, ox, rect.h -| r +| oy), g_near);
    }
    fillRoundedRect(surf, rect, radius, fill);
    const bt: u16 = if (elevation >= 3) 2 else 1;
    strokeRoundedRect(surf, rect, radius, bt, border);
    if (!dark and luma < 250 and rect.w > radius * 2 + 4 and rect.h > 4) {
        const ins = @max(radius, 2);
        surf.hline(rect.x +| ins, rect.y +| bt, rect.w -| (ins * 2), Color.WHITE);
    }
}

/// Draws a rounded pill button/badge with centered AA text.
pub fn drawPill(surf: *Surface, rect: Rect, font_id: FontId, text: []const u8, filled: bool, fg: Color, bg: Color) void {
    const r = rect.h / 2;
    fillRoundedRect(surf, rect, r, if (filled) fg else bg);
    if (!filled) strokeRoundedRect(surf, rect, r, 2, fg);
    font.drawTextAligned(surf, font_id, rect, text, .center, if (filled) bg else fg, if (filled) fg else bg);
}

/// Draws a single hairline or editorial double rule.
pub fn drawRule(surf: *Surface, x: u16, y: u16, w: u16, color: Color, double_rule: bool) void {
    surf.hline(x, y, w, color);
    if (double_rule) surf.hline(x, y +| 4, w, color);
}

/// Draws an anti-aliased line segment `(x0, y0) -> (x1, y1)` of `thickness` px (zero float).
pub fn drawLineAA(surf: *Surface, x0: i32, y0: i32, x1: i32, y1: i32, thickness: u8, fg: Color, bg: Color) void {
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
    var a: i32 = @max(@min(if (xm) x0 else y0, if (xm) x1 else y1) - pad, 0);
    const a_hi = @min(@max(if (xm) x0 else y0, if (xm) x1 else y1) + pad, (if (xm) cw else ch) - 1);
    while (a <= a_hi) : (a += 1) {
        const est: i32 = if (xm) y0 + @as(i32, @intCast(@divTrunc(@as(i64, a - x0) * vy, vx))) else x0 + @as(i32, @intCast(@divTrunc(@as(i64, a - y0) * vx, vy)));
        var b: i32 = @max(est - pad - 1, 0);
        const b_hi = @min(est + pad + 1, (if (xm) ch else cw) - 1);
        while (b <= b_hi) : (b += 1) {
            const px = if (xm) a else b;
            const py = if (xm) b else a;
            const wx: i64 = @as(i64, px) - x0;
            const wy: i64 = @as(i64, py) - y0;
            const dot: i64 = wx * vx + wy * vy;
            const d2: u64 = if (dot <= 0)
                @intCast((wx * wx + wy * wy) * 256)
            else if (dot >= len2)
                @intCast(((@as(i64, px) - x1) * (@as(i64, px) - x1) + (@as(i64, py) - y1) * (@as(i64, py) - y1)) * 256)
            else
                (@as(u64, @intCast((wx * vy - wy * vx) * (wx * vy - wy * vx))) * 256) / @as(u64, @intCast(len2));
            const diff: i32 = hw16 + 8 - @as(i32, @intCast(std.math.sqrt(d2)));
            if (diff > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, @intCast(@min(diff, 16)));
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

/// Draws an anti-aliased circular arc/ring/disk (`start_deg` 0 = 12 o'clock clockwise, `sweep_deg` 0..360).
pub fn drawArcAA(surf: *Surface, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, fg: Color, bg: Color) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const full = sweep_deg >= 360;
    const disk = full and thickness >= r;
    const cw: i32 = surf.width();
    const ch: i32 = surf.height();
    const start4: u16 = @intCast(@mod(@as(i32, start_deg), 360) * 4);
    const sweep4: u16 = @as(u16, @min(sweep_deg, 360)) * 4;
    const r_in: i32 = @max(r - thickness, 0);
    const r_skip: i32 = if (disk) @max(r - 1, 0) else @max(r_in - 1, 0);
    const ro2: i64 = @as(i64, r + 1) * (r + 1);
    const rs2: i64 = @as(i64, r_skip) * r_skip;
    var dy: i32 = -(r + 1);
    while (dy <= r + 1) : (dy += 1) {
        const py = cy + dy;
        const dy2: i64 = @as(i64, dy) * dy;
        if (py < 0 or py >= ch or ro2 < dy2) continue;
        const dx_o: i32 = @intCast(std.math.sqrt(@as(u64, @intCast(ro2 - dy2))));
        const dx_s: i32 = if (r_skip > 0 and rs2 > dy2) @intCast(std.math.sqrt(@as(u64, @intCast(rs2 - dy2)))) else -1;
        if (disk and dx_s >= 0 and @min(cx + dx_s, cw - 1) >= @max(cx - dx_s, 0)) {
            surf.fillRect(Rect.init(@intCast(@max(cx - dx_s, 0)), @intCast(py), @intCast(@min(cx + dx_s, cw - 1) - @max(cx - dx_s, 0) + 1), 1), fg);
        }
        var dx: i32 = -dx_o;
        while (dx <= dx_o) : (dx += 1) {
            if (dx_s >= 0 and dx >= -dx_s and dx <= dx_s) {
                dx = dx_s;
                continue;
            }
            const px = cx + dx;
            if (px < 0 or px >= cw or (!full and (atan2ClockDeg4(dx, dy) + 1440 - start4) % 1440 > sweep4)) continue;
            const d16: i32 = @intCast(std.math.sqrt(@as(u64, @intCast((@as(i64, dx) * dx + dy2) * 256))));
            const cov_o = @max(@min(r * 16 + 8 - d16, 16), 0);
            const cov: u5 = @intCast(if (disk) cov_o else @min(cov_o, @max(@min(d16 - (r_in * 16 - 8), 16), 0)));
            if (cov > 0) surf.blendPixelCov16(@intCast(px), @intCast(py), fg, bg, cov);
        }
    }
    if (!full and thickness >= 3) {
        const rm = r - @divTrunc(thickness, 2);
        const cr = @divTrunc(thickness, 2);
        const ed: i32 = @as(i32, start_deg) + sweep_deg;
        fillCircleAA(surf, cx + @divTrunc(rm * sinQ8(start_deg), 255), cy - @divTrunc(rm * cosQ8(start_deg), 255), cr, fg, bg);
        fillCircleAA(surf, cx + @divTrunc(rm * sinQ8(ed), 255), cy - @divTrunc(rm * cosQ8(ed), 255), cr, fg, bg);
    }
}

/// Draws a complete anti-aliased rotary arc gauge (track + active `permille` 0..1000 fill).
pub fn drawArcGauge(surf: *Surface, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, permille: u16, fg: Color, track: Color, bg: Color) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const sw = @min(sweep_deg, 360);
    drawArcAA(surf, cx, cy, r, thickness, start_deg, sw, track, bg);
    const active: u16 = @intCast((@as(u32, sw) * @min(permille, 1000) + 500) / 1000);
    if (active > 0) drawArcAA(surf, cx, cy, r, thickness, start_deg, active, fg, bg);
}

/// Draws a pill-ended progress bar supporting LTR and RTL fill directions.
pub fn drawProgressBar(surf: *Surface, rect: Rect, permille: u16, fg: Color, track_bg: Color, border: Color, rtl: bool) void {
    if (rect.isEmpty()) return;
    fillRoundedRect(surf, rect, rect.h / 2, track_bg);
    strokeRoundedRect(surf, rect, rect.h / 2, 1, border);
    const iw = rect.w -| 2;
    const fw: u16 = @intCast((@as(u32, iw) * @min(permille, 1000)) / 1000);
    if (fw > 0 and rect.h > 2) {
        const fx = if (rtl) rect.x +| 1 +| (iw -| fw) else rect.x +| 1;
        fillRoundedRect(surf, Rect.init(fx, rect.y +| 1, fw, rect.h -| 2), (rect.h -| 2) / 2, fg);
    }
}

/// Draws a tactile slider track with filled range and crisp AA circular thumb knob.
pub fn drawSlider(surf: *Surface, rect: Rect, pct: u8, fg: Color, bg: Color, track: Color) void {
    if (rect.isEmpty()) return;
    const th: u16 = @max(@min(rect.h / 3, 10), 6);
    const ty: u16 = rect.y +| (rect.h -| th) / 2;
    const track_r = Rect.init(rect.x, ty, rect.w, th);
    fillRoundedRect(surf, track_r, th / 2, track);
    strokeRoundedRect(surf, track_r, th / 2, 1, fg);
    const fw: u16 = @intCast((@as(u32, @min(pct, 100)) * rect.w) / 100);
    if (fw > 0) fillRoundedRect(surf, Rect.init(rect.x, ty, fw, th), th / 2, fg);
    const kr: i32 = @max(@as(i32, @intCast(rect.h / 2)) - 1, 10);
    const cx: i32 = @as(i32, rect.x) + fw;
    const cy: i32 = @as(i32, rect.y) + @as(i32, rect.h / 2);
    fillCircleAA(surf, cx, cy, kr, bg, bg);
    strokeCircleAA(surf, cx, cy, kr, 3, fg, bg);
    fillCircleAA(surf, cx, cy, @max(@divTrunc(kr, 3), 3), fg, bg);
}

/// Draws a tactile pill toggle switch (`96x44` standard hitbox).
pub fn drawToggle(surf: *Surface, x: u16, y: u16, on: bool, fg: Color, bg: Color) void {
    const r = Rect.init(x, y, 96, 44);
    fillRoundedRect(surf, r, 22, if (on) fg else bg);
    if (!on) strokeRoundedRect(surf, r, 22, 2, fg);
    fillCircleAA(surf, @as(i32, x) + (if (on) @as(i32, 72) else 24), @as(i32, y) + 22, if (on) 15 else 14, if (on) bg else fg, if (on) fg else bg);
}

/// Shared 0..16 normalized vector polyline helper for crisp geometric icons & chevrons.
pub fn drawSegs16(surf: *Surface, ix: i32, iy: i32, si: i32, segs: []const [4]u8, t: u8, fg: Color, bg: Color) void {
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
