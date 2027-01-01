//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Bayer RAW8 EV-bias & spectral monochrome optical filter
//! processor and ROI contrast-detect autofocus scorer for the rear IMX708 camera.

const std = @import("std");
const sensor = @import("sensor.zig");

/// Compute integer ROI Laplacian/gradient sharpness score from a grayscale preview frame.
/// Bounded, deterministic, zero-heap, and strictly clamped inside `(w, h)`.
pub fn computeRoiContrastScore(
    luma: []const u8,
    w: usize,
    h: usize,
    roi: sensor.AfRoi,
) u16 {
    if (w < 4 or h < 4 or luma.len < w * h) return 0;
    const cx: usize = (@as(usize, std.math.clamp(roi.x_pct, 10, 90)) * w) / 100;
    const cy: usize = (@as(usize, std.math.clamp(roi.y_pct, 10, 90)) * h) / 100;
    const half_w: usize = @max(w / 6, 4);
    const half_h: usize = @max(h / 6, 4);
    const x0: usize = @max(if (cx > half_w) cx - half_w else 1, 1);
    const x1: usize = @min(cx + half_w, w - 2);
    const y0: usize = @max(if (cy > half_h) cy - half_h else 1, 1);
    const y1: usize = @min(cy + half_h, h - 2);
    if (x1 <= x0 or y1 <= y0) return 0;

    var sum: u64 = 0;
    var count: u64 = 0;
    var y: usize = y0;
    while (y <= y1) : (y += 1) {
        const row = y * w;
        const up = (y - 1) * w;
        const dn = (y + 1) * w;
        var x: usize = x0;
        while (x <= x1) : (x += 1) {
            const c: i32 = luma[row + x];
            const gx = @abs(@as(i32, luma[row + x + 1]) - @as(i32, luma[row + x - 1]));
            const gy = @abs(@as(i32, luma[dn + x]) - @as(i32, luma[up + x]));
            const lap = @abs(
                4 * c - @as(i32, luma[row + x - 1]) - @as(i32, luma[row + x + 1]) -
                    @as(i32, luma[up + x]) - @as(i32, luma[dn + x]),
            );
            sum += @as(u64, gx) + @as(u64, gy) + @as(u64, lap);
            count += 1;
        }
    }
    if (count == 0) return 0;
    const scaled = (sum * 4) / count;
    return @intCast(@min(scaled, 4095));
}

/// Compute average scene luminance (0..255) from a grayscale preview buffer.
pub fn computeMeanLuma(luma: []const u8) u8 {
    if (luma.len == 0) return 0;
    var sum: u64 = 0;
    var count: u64 = 0;
    var idx: usize = 0;
    while (idx < luma.len) : (idx += 4) {
        sum += luma[idx];
        count += 1;
    }
    if (count == 0) return 0;
    return @intCast(sum / count);
}

/// Monotonic IMX708 coarse exposure lines and analog gain derived from scene luma and EV thirds.
pub const EvAeParams = struct {
    exposure_lines: u16,
    ana_gain_milli: u32,
    ana_gain_code: u16,
};

pub fn computeEvAeParams(scene_luma: u8, ev_thirds: i8) EvAeParams {
    const base_lines: i32 = if (scene_luma < 40)
        1200
    else if (scene_luma < 100)
        600
    else
        250;
    var lines: i32 = base_lines;
    var steps: i8 = std.math.clamp(ev_thirds, sensor.ev_min_thirds, sensor.ev_max_thirds);
    while (steps > 0) : (steps -= 1) {
        lines = @divTrunc(lines * 5, 4);
    }
    while (steps < 0) : (steps += 1) {
        lines = @divTrunc(lines * 4, 5);
    }
    const clamped_lines: u16 = @intCast(std.math.clamp(lines, 16, 4096));
    const ana_gain_milli: u32 = if (scene_luma < 40)
        4000
    else if (scene_luma < 100)
        2000
    else
        1000;
    const denom: u32 = @max(ana_gain_milli, 1000);
    const inv: u32 = (1024 * 1000) / denom;
    const code: u16 = @intCast(@min(1024 -| inv, 978));
    return .{
        .exposure_lines = clamped_lines,
        .ana_gain_milli = ana_gain_milli,
        .ana_gain_code = code,
    };
}

/// Build a 256-entry EV gain LUT for color (`.standard`) Bayer8 captures.
pub fn buildEvGainLut(ev_thirds: i8) [256]u8 {
    const clamped = std.math.clamp(ev_thirds, sensor.ev_min_thirds, sensor.ev_max_thirds);
    var lut: [256]u8 = undefined;
    for (0..256) |i| {
        var v: i32 = @intCast(i);
        var s: i8 = clamped;
        while (s > 0) : (s -= 1) {
            v = @divTrunc(v * 5 + 2, 4);
        }
        while (s < 0) : (s += 1) {
            v = @divTrunc(v * 4 + 2, 5);
        }
        lut[i] = @intCast(std.math.clamp(v, 0, 255));
    }
    return lut;
}

/// Apply EV bias and optional monochrome optical/tonal filter (`high_contrast`, `yellow`, `red`)
/// in-place to an RGGB Bayer8 capture buffer before JPEG encoding.
/// Returns `true` when monochrome filter was baked in-place (all CFA sites equal).
pub fn applyEvAndFilterToRggb8InPlace(
    raw8: []u8,
    width: usize,
    height: usize,
    ev_thirds: i8,
    mono_filter: sensor.MonoFilter,
) bool {
    const total = std.math.mul(usize, width, height) catch return false;
    if (width < 2 or height < 2 or raw8.len < total) return false;

    if (mono_filter == .standard) {
        if (ev_thirds == 0) return false;
        const lut = buildEvGainLut(ev_thirds);
        for (raw8[0..total]) |*px| {
            px.* = lut[px.*];
        }
        return false;
    }

    var lut: [256]u8 = undefined;
    for (0..256) |i| {
        lut[i] = mono_filter.mapLuma(@intCast(i), ev_thirds, false);
    }

    var y: usize = 0;
    while (y + 1 < height) : (y += 2) {
        const row0 = y * width;
        const row1 = (y + 1) * width;
        var x: usize = 0;
        while (x + 1 < width) : (x += 2) {
            const r: u32 = raw8[row0 + x];
            const gr: u32 = raw8[row0 + x + 1];
            const gb: u32 = raw8[row1 + x];
            const b: u32 = raw8[row1 + x + 1];
            const g: u32 = (gr + gb + 1) >> 1;

            const luma_raw: u8 = switch (mono_filter) {
                .standard => unreachable,
                .high_contrast, .document => @intCast((77 * r + 150 * g + 29 * b + 128) >> 8),
                .yellow => @intCast((115 * r + 128 * g + 13 * b + 128) >> 8),
                .red => @intCast((192 * r + 51 * g + 13 * b + 128) >> 8),
            };
            const mapped = lut[luma_raw];
            raw8[row0 + x] = mapped;
            raw8[row0 + x + 1] = mapped;
            raw8[row1 + x] = mapped;
            raw8[row1 + x + 1] = mapped;
        }
        if ((width & 1) != 0) {
            const lx = width - 1;
            raw8[row0 + lx] = lut[raw8[row0 + lx]];
            raw8[row1 + lx] = lut[raw8[row1 + lx]];
        }
    }
    if ((height & 1) != 0) {
        const ly = (height - 1) * width;
        for (0..width) |x| {
            raw8[ly + x] = lut[raw8[ly + x]];
        }
    }
    return true;
}

test "ROI contrast scorer distinguishes sharp edges from flat scenes and tracks EV/AE monotonically" {
    var flat: [64 * 48]u8 = @splat(120);
    try std.testing.expectEqual(@as(u16, 0), computeRoiContrastScore(&flat, 64, 48, .{}));

    var sharp: [64 * 48]u8 = @splat(30);
    for (0..48) |y| {
        for (0..64) |x| {
            sharp[y * 64 + x] = if (((x / 2) + (y / 2)) % 2 == 0) 230 else 20;
        }
    }
    const sharp_score = computeRoiContrastScore(&sharp, 64, 48, .{ .x_pct = 50, .y_pct = 50 });
    try std.testing.expect(sharp_score > 100);

    const ae_neg = computeEvAeParams(120, -3);
    const ae_zero = computeEvAeParams(120, 0);
    const ae_pos = computeEvAeParams(120, 3);
    try std.testing.expect(ae_neg.exposure_lines < ae_zero.exposure_lines);
    try std.testing.expect(ae_zero.exposure_lines < ae_pos.exposure_lines);
    try std.testing.expectEqual(@as(u16, 0), ae_zero.ana_gain_code);
    try std.testing.expect(computeEvAeParams(20, 0).ana_gain_code > 500);
}

test "Bayer8 EV bias and spectral monochrome filters transform pixels deterministically" {
    var red_buf = [_]u8{ 220, 40, 40, 20 };
    var blue_buf = [_]u8{ 20, 40, 40, 220 };
    try std.testing.expect(applyEvAndFilterToRggb8InPlace(&red_buf, 2, 2, 0, .red));
    try std.testing.expect(applyEvAndFilterToRggb8InPlace(&blue_buf, 2, 2, 0, .red));
    try std.testing.expectEqual(red_buf[0], red_buf[1]);
    try std.testing.expectEqual(red_buf[0], red_buf[3]);
    try std.testing.expect(red_buf[0] > blue_buf[0] + 80);

    var ev_buf = [_]u8{ 80, 80, 80, 80 };
    try std.testing.expect(!applyEvAndFilterToRggb8InPlace(&ev_buf, 2, 2, 3, .standard));
    try std.testing.expect(ev_buf[0] > 120);
}

test "RA8FW-2444: Bayer8 document/whiteboard preset produces high-contrast monochrome ink and paper" {
    var ink = [_]u8{ 80, 80, 80, 80 };
    var paper = [_]u8{ 185, 185, 185, 185 };
    try std.testing.expect(applyEvAndFilterToRggb8InPlace(&ink, 2, 2, 0, .document));
    try std.testing.expect(applyEvAndFilterToRggb8InPlace(&paper, 2, 2, 0, .document));
    try std.testing.expect(ink[0] < 25);
    try std.testing.expect(paper[0] > 235);
}
