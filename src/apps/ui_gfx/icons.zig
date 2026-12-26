//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 31 crisp display-agnostic monochrome/tinted vector icons (24px/32px+) + dynamic
//! battery charge fill and Wi-Fi signal strength helpers for `ui_gfx`.

const surface = @import("surface.zig");
const prim = @import("primitives.zig");

pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;

pub const IconKind = enum(u8) {
    book,
    music,
    camera,
    settings,
    wifi,
    bluetooth,
    display,
    battery,
    storage,
    thermal,
    ota,
    info,
    reset,
    play,
    pause,
    prev,
    next,
    warmth,
    cool,
    check,
    vinyl,
    sun,
    moon,
    back,
    shuffle,
    repeat,
    bookmark,
    toc,
    sliders,
    jack_35,
    jack_44,
};

/// Draws a battery icon with proportional charge fill (`pct` 0..100) and optional charging bolt.
pub fn drawBatteryIcon(surf: *Surface, x: u16, y: u16, size: u16, pct: u8, charging: bool, fg: Color, bg: Color) void {
    if (size < 12) return;
    const bw: u16 = size * 3 / 4;
    const bh: u16 = size / 2;
    const bx: u16 = x +| 2;
    const by: u16 = y +| (size -| bh) / 2;
    const st: u16 = if (size >= 28) 2 else 1;
    prim.strokeRoundedRect(surf, Rect.init(bx, by, bw, bh), 3, st, fg);
    const nub_h = @max(bh / 2, 4);
    prim.fillRoundedRect(surf, Rect.init(bx +| bw, by +| (bh -| nub_h) / 2, @max(size / 10, 2), nub_h), 1, fg);
    const pad = st + 2;
    const fw: u16 = @intCast((@as(u32, bw -| pad * 2) * @min(pct, 100) + 50) / 100);
    if (fw > 0 and bh > pad * 2) {
        prim.fillRoundedRect(surf, Rect.init(bx +| pad, by +| pad, fw, bh -| pad * 2), 1, if (pct <= 15) Color.blend4(fg, bg, 10) else fg);
    }
    if (charging and size >= 20) {
        const bolt_x: i32 = @as(i32, bx) + @as(i32, (bw -| bh) / 2);
        prim.drawSegs16(surf, bolt_x, by, bh, &.{ .{ 11, 2, 6, 8 }, .{ 6, 8, 10, 8 }, .{ 10, 8, 5, 14 } }, 2, if (pct >= 50) bg else fg, fg);
    }
}

/// Draws a transparent Wi-Fi signal arc icon (`bars` 0..3) using anti-aliased round-capped upper arcs.
pub fn drawWifiIcon(surf: *Surface, x: u16, y: u16, size: u16, bars: u8, fg: Color, bg: Color) void {
    if (size < 12) return;
    const s: i32 = size;
    const cx: i32 = @as(i32, x) + @divTrunc(s, 2);
    const by: i32 = @as(i32, y) + @divTrunc(s * 13, 16);
    const tk: i32 = @max(@divTrunc(s, 12), 2);
    const muted = Color.blend4(fg, bg, 4);
    prim.drawArcAA(surf, cx, by, @divTrunc(s * 10, 16), tk, -45, 90, if (bars >= 3) fg else muted, bg);
    prim.drawArcAA(surf, cx, by, @divTrunc(s * 7, 16), tk, -45, 90, if (bars >= 2) fg else muted, bg);
    prim.drawArcAA(surf, cx, by, @divTrunc(s * 4, 16), tk, -43, 86, if (bars >= 1) fg else muted, bg);
    prim.fillCircleAA(surf, cx, by, @max(@divTrunc(s, 12), 2), if (bars >= 1) fg else muted, bg);
}

fn drawRadialSpokes(surf: *Surface, cx: i32, cy: i32, r0: i32, r1: i32, t: u8, fg: Color, bg: Color) void {
    var deg: i32 = 0;
    while (deg < 360) : (deg += 45) {
        prim.drawLineAA(
            surf,
            cx + @divTrunc(r0 * prim.sinQ8(deg), 255),
            cy - @divTrunc(r0 * prim.cosQ8(deg), 255),
            cx + @divTrunc(r1 * prim.sinQ8(deg), 255),
            cy - @divTrunc(r1 * prim.cosQ8(deg), 255),
            t,
            fg,
            bg,
        );
    }
}

/// Draws crisp geometric vector icons scaled cleanly to `size` x `size`.
pub fn drawIcon(surf: *Surface, kind: IconKind, x: u16, y: u16, size: u16, fg: Color, bg: Color) void {
    if (size < 12) return;
    const s = size;
    const si: i32 = s;
    const ix: i32 = x;
    const iy: i32 = y;
    const cx: i32 = ix + @divTrunc(si, 2);
    const cy: i32 = iy + @divTrunc(si, 2);
    const t: u8 = @intCast(@max(@min(s / 12, 4), 2));
    const ti: i32 = t;

    switch (kind) {
        .book => {
            prim.strokeRoundedRect(surf, Rect.init(x +| s / 10, y +| s / 6, s -| s / 5, s * 2 / 3), 3, t, fg);
            prim.drawSegs16(surf, ix, iy, si, &.{ .{ 8, 3, 8, 13 }, .{ 3, 6, 6, 6 }, .{ 3, 9, 6, 9 }, .{ 10, 6, 13, 6 }, .{ 10, 9, 13, 9 } }, @max(t -| 1, 1), fg, bg);
            surf.fillRect(Rect.init(x +| s * 7 / 10, y +| s / 6, @max(s / 10, 3), s / 6), fg);
        },
        .music => {
            const nr: i32 = @max(@divTrunc(si, 8), 3);
            prim.fillCircleAA(surf, ix + @divTrunc(si * 5, 16), iy + @divTrunc(si * 12, 16), nr, fg, bg);
            prim.fillCircleAA(surf, ix + @divTrunc(si * 11, 16), iy + @divTrunc(si * 10, 16), nr, fg, bg);
            prim.drawSegs16(surf, ix, iy, si, &.{ .{ 7, 12, 7, 4 }, .{ 13, 10, 13, 3 }, .{ 7, 4, 13, 3 } }, t, fg, bg);
        },
        .vinyl => {
            const ro = @divTrunc(si * 4, 9);
            const gr = Color.blend4(fg, bg, 6);
            prim.strokeCircleAA(surf, cx, cy, ro, ti, fg, bg);
            prim.strokeCircleAA(surf, cx, cy, @divTrunc(ro * 3, 4), 1, gr, bg);
            prim.strokeCircleAA(surf, cx, cy, @divTrunc(ro * 9, 16), 1, gr, bg);
            prim.drawArcAA(surf, cx, cy, @divTrunc(ro * 13, 16), 2, -55, 40, fg, bg);
            prim.strokeCircleAA(surf, cx, cy, @max(@divTrunc(ro, 3), 3), ti, fg, bg);
            prim.fillCircleAA(surf, cx, cy, @max(@divTrunc(si, 14), 2), fg, bg);
        },
        .camera => {
            prim.fillRoundedRect(surf, Rect.init(x +| s / 5, y +| s / 6, s / 3, s / 7), 2, fg);
            prim.strokeRoundedRect(surf, Rect.init(x +| s / 10, y +| s * 7 / 24, s * 4 / 5, s * 7 / 12), 5, t, fg);
            prim.fillCircleAA(surf, ix + @divTrunc(si * 3, 4), iy + @divTrunc(si * 5, 12), @max(@divTrunc(si, 16), 2), fg, bg);
            prim.strokeCircleAA(surf, cx, cy + @divTrunc(si, 12), @divTrunc(si * 7, 32), ti, fg, bg);
            prim.fillCircleAA(surf, cx, cy + @divTrunc(si, 12), @max(@divTrunc(si, 12), 2), fg, bg);
        },
        .settings => {
            const rr = @divTrunc(si * 5, 16);
            prim.strokeCircleAA(surf, cx, cy, rr, @max(ti, 2), fg, bg);
            prim.strokeCircleAA(surf, cx, cy, @max(@divTrunc(si, 8), 2), 1, fg, bg);
            drawRadialSpokes(surf, cx, cy, rr - 1, @divTrunc(si * 7, 16), @max(t, 2), fg, bg);
        },
        .wifi => drawWifiIcon(surf, x, y, s, 3, fg, bg),
        .bluetooth => prim.drawSegs16(surf, ix, iy, si, &.{ .{ 8, 2, 8, 14 }, .{ 8, 2, 12, 5 }, .{ 12, 5, 4, 11 }, .{ 4, 5, 12, 11 }, .{ 12, 11, 8, 14 } }, t, fg, bg),
        .display, .warmth, .sun => {
            const rc = @max(@divTrunc(si, 5), 3);
            if (kind == .display) prim.strokeCircleAA(surf, cx, cy, rc, ti, fg, bg) else prim.fillCircleAA(surf, cx, cy, rc, fg, bg);
            drawRadialSpokes(surf, cx, cy, rc + @max(@divTrunc(si, 10), 3), @divTrunc(si * 7, 16), @max(t -| 1, 2), fg, bg);
        },
        .cool, .moon => {
            const rm = @max(@divTrunc(si * 3, 8), 5);
            prim.fillCircleAA(surf, cx, cy, rm, fg, bg);
            prim.fillCircleAA(surf, cx + @divTrunc(si, 6), cy - @divTrunc(si, 10), @max(@divTrunc(rm * 4, 5), 4), bg, bg);
        },
        .battery => drawBatteryIcon(surf, x, y, s, 75, false, fg, bg),
        .storage => {
            prim.strokeRoundedRect(surf, Rect.init(x +| s / 5, y +| s / 8, s * 3 / 5, s * 3 / 4), 3, t, fg);
            prim.drawSegs16(surf, ix, iy, si, &.{ .{ 5, 4, 5, 7 }, .{ 8, 4, 8, 7 }, .{ 11, 4, 11, 7 } }, 2, fg, bg);
        },
        .thermal => {
            prim.fillCircleAA(surf, cx, iy + @divTrunc(si * 3, 4), @max(@divTrunc(si, 6), 4), fg, bg);
            prim.strokeRoundedRect(surf, Rect.init(x +| s / 2 -| 4, y +| s / 8, 8, s * 5 / 8), 4, 2, fg);
            surf.fillRect(Rect.init(x +| s / 2 -| 2, y +| s / 3, 4, s * 3 / 8), fg);
        },
        .ota => prim.drawSegs16(surf, ix, iy, si, &.{ .{ 8, 2, 8, 11 }, .{ 4, 8, 8, 12 }, .{ 12, 8, 8, 12 }, .{ 3, 14, 13, 14 } }, t, fg, bg),
        .info => {
            prim.strokeCircleAA(surf, cx, cy, @divTrunc(si * 2, 5), ti, fg, bg);
            prim.fillCircleAA(surf, cx, iy + @divTrunc(si * 3, 10), @max(@divTrunc(si, 14), 2), fg, bg);
            prim.drawSegs16(surf, ix, iy, si, &.{.{ 8, 7, 8, 11 }}, t, fg, bg);
        },
        .reset => {
            prim.drawArcAA(surf, cx, cy, @divTrunc(si * 3, 8), ti, 35, 290, fg, bg);
            prim.drawSegs16(surf, ix, iy, si, &.{ .{ 9, 3, 12, 5 }, .{ 12, 2, 12, 5 } }, t, fg, bg);
        },
        .play => {
            const ht: i32 = @divTrunc(si * 2, 3);
            const wt: i32 = @max(@divTrunc(si * 7, 12), 6);
            const px0: i32 = ix + @divTrunc(si * 7, 24);
            const py0: i32 = iy + @divTrunc(si - ht, 2);
            prim.fillTriangleAA(surf, px0, py0, px0 + wt, cy, px0, py0 + ht, fg, bg);
        },
        .pause => {
            const bw: u16 = @max(s / 5, 4);
            const bh: u16 = s * 2 / 3;
            prim.fillRoundedRect(surf, Rect.init(x +| s / 4, y +| (s -| bh) / 2, bw, bh), 2, fg);
            prim.fillRoundedRect(surf, Rect.init(x +| s -| s / 4 -| bw, y +| (s -| bh) / 2, bw, bh), 2, fg);
        },
        .prev, .next => {
            const bh: u16 = s * 3 / 5;
            const py = y +| (s -| bh) / 2;
            const bw: u16 = @max(s / 8, 3);
            prim.fillRoundedRect(surf, Rect.init(if (kind == .prev) x +| s / 5 else x +| s * 4 / 5 -| bw, py, bw, bh), 1, fg);
            const pyi: i32 = py;
            const bhi: i32 = bh;
            const bwi: i32 = bw;
            if (kind == .prev) {
                const tx_base: i32 = ix + @divTrunc(si * 4, 5);
                const tx_tip: i32 = ix + @divTrunc(si, 5) + bwi + 1;
                prim.fillTriangleAA(surf, tx_base, pyi, tx_base, pyi + bhi, tx_tip, pyi + @divTrunc(bhi, 2), fg, bg);
            } else {
                const tx_base: i32 = ix + @divTrunc(si, 5);
                const tx_tip: i32 = ix + @divTrunc(si * 4, 5) - bwi - 1;
                prim.fillTriangleAA(surf, tx_base, pyi, tx_tip, pyi + @divTrunc(bhi, 2), tx_base, pyi + bhi, fg, bg);
            }
        },
        .check => prim.drawSegs16(surf, ix, iy, si, &.{ .{ 3, 9, 6, 12 }, .{ 6, 12, 13, 4 } }, @max(t, 3), fg, bg),
        .back => prim.drawChevron(surf, x, y, s, .left, fg, bg),
        .shuffle => prim.drawSegs16(surf, ix, iy, si, &.{ .{ 2, 5, 8, 11 }, .{ 8, 11, 14, 11 }, .{ 2, 11, 8, 5 }, .{ 8, 5, 14, 5 }, .{ 12, 3, 14, 5 }, .{ 12, 7, 14, 5 }, .{ 12, 9, 14, 11 }, .{ 12, 13, 14, 11 } }, t, fg, bg),
        .repeat => {
            prim.strokeRoundedRect(surf, Rect.init(x +| s / 6, y +| s / 4, s * 2 / 3, s / 2), @max(s / 6, 4), t, fg);
            prim.drawSegs16(surf, ix, iy, si, &.{ .{ 9, 2, 11, 4 }, .{ 9, 6, 11, 4 }, .{ 7, 10, 5, 12 }, .{ 7, 14, 5, 12 } }, t, fg, bg);
        },
        .bookmark => {
            const bw: u16 = s / 2;
            const bh: u16 = s * 3 / 4;
            const bx: u16 = x +| (s -| bw) / 2;
            const by: u16 = y +| s / 8;
            prim.fillRoundedRect(surf, Rect.init(bx, by, bw, bh), 2, fg);
            const nh: i32 = @max(@as(i32, bh / 4), 4);
            const bxi: i32 = bx;
            const byi: i32 = by;
            const bwi: i32 = bw;
            const bhi: i32 = bh;
            prim.fillTriangleAA(surf, bxi + 2, byi + bhi + 1, bxi + bwi - 2, byi + bhi + 1, bxi + @divTrunc(bwi, 2), byi + bhi - nh, bg, fg);
        },
        .toc => for ([_]i32{ iy + @divTrunc(si, 4), cy, iy + @divTrunc(si * 3, 4) }) |ry| {
            prim.fillCircleAA(surf, ix + @divTrunc(si * 7, 32), ry, @max(@divTrunc(si, 12), 2), fg, bg);
            prim.fillRoundedRect(surf, Rect.init(x +| s * 3 / 8, @intCast(@max(ry - @divTrunc(ti, 2), 0)), s / 2, @max(t, 2)), 1, fg);
        },
        .sliders => for ([_]i32{ iy + @divTrunc(si, 4), cy, iy + @divTrunc(si * 3, 4) }, [_]i32{ ix + @divTrunc(si * 3, 8), ix + @divTrunc(si * 5, 8), ix + @divTrunc(si * 7, 16) }) |ry, kx| {
            const kr: i32 = @max(@divTrunc(si, 9), 3);
            surf.fillRect(Rect.init(x +| s / 8, @intCast(@max(ry - 1, 0)), s * 3 / 4, 2), fg);
            prim.fillCircleAA(surf, kx, ry, kr - 1, bg, bg);
            prim.strokeCircleAA(surf, kx, ry, kr, @max(ti - 1, 2), fg, bg);
        },
        .jack_35, .jack_44 => {
            const bal = kind == .jack_44;
            const gw: u16 = if (bal) @max(s * 7 / 16, 8) else @max(s * 5 / 16, 6);
            const sw: u16 = if (bal) @max(s / 4, 6) else @max(s / 6, 4);
            const gh: u16 = s * 5 / 12;
            const gy: u16 = y +| s -| gh -| s / 12;
            const sx: u16 = x +| (s -| sw) / 2;
            const sy: u16 = gy -| gh;
            prim.fillRoundedRect(surf, Rect.init(x +| (s -| gw) / 2, gy, gw, gh), if (bal) 3 else 2, fg);
            prim.fillRoundedRect(surf, Rect.init(sx, sy, sw, gh), if (bal) 2 else 1, fg);
            const rings: u16 = if (bal) 4 else 2;
            var ri: u16 = 1;
            while (ri <= rings) : (ri += 1) surf.fillRect(Rect.init(sx, sy +| (gh * ri) / (rings + 1), sw, 1), bg);
            if (bal) {
                surf.fillRect(Rect.init(x +| (s -| gw) / 2 +| 2, gy +| gh / 3, gw -| 4, 1), bg);
                surf.fillRect(Rect.init(x +| (s -| gw) / 2 +| 2, gy +| gh * 2 / 3, gw -| 4, 1), bg);
            } else {
                prim.fillCircleAA(surf, cx, sy, @max(@as(i32, sw / 2), 2), fg, bg);
            }
        },
    }
}
