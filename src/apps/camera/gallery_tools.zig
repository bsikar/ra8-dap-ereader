//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap Camera & Gallery imaging utilities:
//! - Aspect-ratio preserving letterbox/pillarbox geometry (`fitAspectRect`)
//! - Digital zoom & pan crop rectangle math (`zoomCropRect`)
//! - Bayer RGGB8 centered digital-zoom crop (`cropRggbBayerInPlace`)
//! - Adaptive whiteboard / document thresholding (`applyWhiteboardThreshold`)
//! - Honest projection-profile OCR line/block detector (`analyzeDocumentOcr`)
//! - Uncompressed 8/24/32-bit BMP -> Gray8 decoder (`decodeBmpToGray8`)
//! - Compact zero-`std.fmt` zoom and timestamp formatters.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const Rect = ui_gfx.Rect;

pub const CropRect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
};

pub const DecodedGray8 = struct {
    pixels: []const u8,
    width: u16,
    height: u16,
};

pub const BmpError = error{
    InvalidBmp,
    UnsupportedBmp,
    BufferTooSmall,
    InvalidDimensions,
};

pub const OcrAnalysis = struct {
    line_count: u16 = 0,
    word_blocks: u16 = 0,
    ink_pct: u8 = 0,
    high_contrast_ready: bool = false,
};

/// Computes the largest centered rectangle inside `dst` matching `src_w : src_h`
/// without stretching or clipping outside `dst`.
pub fn fitAspectRect(dst: Rect, src_w: u16, src_h: u16) Rect {
    if (dst.isEmpty() or src_w == 0 or src_h == 0) return dst;
    const dw: u64 = dst.w;
    const dh: u64 = dst.h;
    const sw: u64 = src_w;
    const sh: u64 = src_h;

    var out_w: u16 = dst.w;
    var out_h: u16 = dst.h;
    if (dw * sh > dh * sw) {
        // Destination is wider than source -> pillarbox (fit height).
        out_h = dst.h;
        out_w = @intCast(@max(@min((dh * sw + sh / 2) / sh, dw), 1));
    } else {
        // Destination is taller than source -> letterbox (fit width).
        out_w = dst.w;
        out_h = @intCast(@max(@min((dw * sh + sw / 2) / sw, dh), 1));
    }
    return Rect.init(
        dst.x +| (dst.w -| out_w) / 2,
        dst.y +| (dst.h -| out_h) / 2,
        out_w,
        out_h,
    );
}

/// Computes a clamped source crop rectangle for `zoom_permille` (1000..4000)
/// and signed pan offset (`pan_x`, `pan_y` in source pixel units).
pub fn zoomCropRect(
    src_w: u16,
    src_h: u16,
    zoom_permille: u16,
    pan_x: i16,
    pan_y: i16,
) CropRect {
    if (src_w == 0 or src_h == 0) return .{};
    const z: u32 = std.math.clamp(zoom_permille, 1000, 4000);
    if (z <= 1000) return .{ .x = 0, .y = 0, .w = src_w, .h = src_h };

    const min_w: u32 = @min(src_w, 16);
    const min_h: u32 = @min(src_h, 16);
    const cw: u16 = @intCast(@min(@max((@as(u32, src_w) * 1000) / z, min_w), src_w));
    const ch: u16 = @intCast(@min(@max((@as(u32, src_h) * 1000) / z, min_h), src_h));

    const max_x: i32 = @intCast(src_w -| cw);
    const max_y: i32 = @intCast(src_h -| ch);
    const base_x: i32 = @divTrunc(max_x, 2);
    const base_y: i32 = @divTrunc(max_y, 2);
    const cx: u16 = @intCast(std.math.clamp(base_x + @as(i32, pan_x), 0, max_x));
    const cy: u16 = @intCast(std.math.clamp(base_y + @as(i32, pan_y), 0, max_y));
    return .{ .x = cx, .y = cy, .w = cw, .h = ch };
}

/// Crops a centered, even-aligned RGGB Bayer8 sub-frame in-place for digital zoom capture.
/// Preserves the top-left RGGB Bayer phase (`x` and `y` even) and even dimensions.
pub fn cropRggbBayerInPlace(
    raw8: []u8,
    src_w: u16,
    src_h: u16,
    zoom_permille: u16,
) struct { w: u16, h: u16 } {
    if (src_w < 4 or src_h < 4 or zoom_permille <= 1000) return .{ .w = src_w, .h = src_h };
    const total = std.math.mul(usize, src_w, src_h) catch return .{ .w = src_w, .h = src_h };
    if (raw8.len < total) return .{ .w = src_w, .h = src_h };

    const z: u32 = std.math.clamp(zoom_permille, 1000, 4000);
    const min_w: u32 = @min(src_w, 16);
    const min_h: u32 = @min(src_h, 16);
    var cw: u16 = @intCast(@min(@max((@as(u32, src_w) * 1000) / z, min_w), src_w));
    var ch: u16 = @intCast(@min(@max((@as(u32, src_h) * 1000) / z, min_h), src_h));
    cw &= ~@as(u16, 1);
    ch &= ~@as(u16, 1);
    if (cw < 4 or ch < 4 or (cw == src_w and ch == src_h)) return .{ .w = src_w, .h = src_h };

    const x0: usize = ((src_w -| cw) / 2) & ~@as(u16, 1);
    const y0: usize = ((src_h -| ch) / 2) & ~@as(u16, 1);
    for (0..ch) |dy| {
        const src_off = (y0 + dy) * src_w + x0;
        const dst_off = dy * cw;
        std.mem.copyForwards(u8, raw8[dst_off .. dst_off + cw], raw8[src_off .. src_off + cw]);
    }
    return .{ .w = cw, .h = ch };
}

/// Zero-heap adaptive local thresholding for photographed whiteboards & book pages.
/// Estimates local illumination on an 8x8 tile grid and enhances dark strokes cleanly.
pub fn applyWhiteboardThreshold(src: []const u8, w: u16, h: u16, dst: []u8) bool {
    if (w == 0 or h == 0) return false;
    const total = std.math.mul(usize, w, h) catch return false;
    if (src.len < total or dst.len < total) return false;

    const gx_cnt: usize = 8;
    const gy_cnt: usize = 8;
    var tile_sum: [gx_cnt * gy_cnt]u64 = @splat(0);
    var tile_cnt: [gx_cnt * gy_cnt]u32 = @splat(0);
    const tw: usize = @max((@as(usize, w) + gx_cnt - 1) / gx_cnt, 1);
    const th: usize = @max((@as(usize, h) + gy_cnt - 1) / gy_cnt, 1);

    for (0..h) |y| {
        const ty = @min(y / th, gy_cnt - 1);
        const row = y * w;
        for (0..w) |x| {
            const tx = @min(x / tw, gx_cnt - 1);
            const idx = ty * gx_cnt + tx;
            tile_sum[idx] += src[row + x];
            tile_cnt[idx] += 1;
        }
    }

    var tile_mean: [gx_cnt * gy_cnt]u8 = @splat(128);
    for (0..gx_cnt * gy_cnt) |i| {
        if (tile_cnt[i] > 0) {
            tile_mean[i] = @intCast(@min(tile_sum[i] / tile_cnt[i], 255));
        }
    }

    for (0..h) |y| {
        const ty = @min(y / th, gy_cnt - 1);
        const row = y * w;
        for (0..w) |x| {
            const tx = @min(x / tw, gx_cnt - 1);
            const local_bg: i32 = tile_mean[ty * gx_cnt + tx];
            const px: i32 = src[row + x];
            const thresh: i32 = @max(local_bg - 18, 24);
            dst[row + x] = if (px < thresh)
                0
            else if (px < thresh + 14)
                96
            else
                255;
        }
    }
    return true;
}

/// Evaluates a single pixel through local-mean whiteboard thresholding using a precomputed 8x8 tile map.
pub const WhiteboardGrid = struct {
    means: [64]u8 = @splat(128),
    tw: u16 = 1,
    th: u16 = 1,

    pub fn compute(src: []const u8, w: u16, h: u16) WhiteboardGrid {
        var g = WhiteboardGrid{};
        if (w == 0 or h == 0) return g;
        const total = std.math.mul(usize, w, h) catch return g;
        if (src.len < total) return g;
        g.tw = @intCast(@max((@as(usize, w) + 7) / 8, 1));
        g.th = @intCast(@max((@as(usize, h) + 7) / 8, 1));
        var sums: [64]u64 = @splat(0);
        var cnts: [64]u32 = @splat(0);
        const step_y: usize = if (h > 128) 2 else 1;
        const step_x: usize = if (w > 128) 2 else 1;
        var y: usize = 0;
        while (y < h) : (y += step_y) {
            const ty: usize = @min(y / g.th, 7);
            const row = y * w;
            var x: usize = 0;
            while (x < w) : (x += step_x) {
                const tx: usize = @min(x / g.tw, 7);
                const idx = ty * 8 + tx;
                sums[idx] += src[row + x];
                cnts[idx] += 1;
            }
        }
        for (0..64) |i| {
            if (cnts[i] > 0) g.means[i] = @intCast(@min(sums[i] / cnts[i], 255));
        }
        return g;
    }

    pub fn mapPixel(self: *const WhiteboardGrid, x: usize, y: usize, raw: u8) u8 {
        const tx: usize = @min(x / @max(self.tw, 1), 7);
        const ty: usize = @min(y / @max(self.th, 1), 7);
        const local_bg: i32 = self.means[ty * 8 + tx];
        const px: i32 = raw;
        const thresh: i32 = @max(local_bg - 18, 24);
        return if (px < thresh) 0 else if (px < thresh + 14) 96 else 255;
    }
};

/// Honest zero-heap document projection-profile analyzer for OCR pre-flight / text-line detection.
/// Never fabricates text: measures actual dark-ink bands, word runs, and ink density.
pub fn analyzeDocumentOcr(pixels: []const u8, w: u16, h: u16) OcrAnalysis {
    if (w < 8 or h < 8) return .{};
    const total = std.math.mul(usize, w, h) catch return .{};
    if (pixels.len < total) return .{};

    const grid = WhiteboardGrid.compute(pixels, w, h);
    var total_ink: u64 = 0;
    var line_count: u16 = 0;
    var word_blocks: u16 = 0;
    var in_line = false;
    var cur_line_words: u16 = 0;

    for (0..h) |y| {
        const row = y * w;
        var row_ink: usize = 0;
        var in_run = false;
        var row_runs: u16 = 0;
        for (0..w) |x| {
            const is_ink = grid.mapPixel(x, y, pixels[row + x]) < 64;
            if (is_ink) {
                row_ink += 1;
                if (!in_run) {
                    in_run = true;
                    row_runs +|= 1;
                }
            } else {
                in_run = false;
            }
        }
        total_ink += row_ink;
        const has_text = row_ink * 100 >= @as(usize, w) * 2 and row_ink * 100 <= @as(usize, w) * 75;
        if (has_text) {
            if (!in_line) {
                in_line = true;
                line_count +|= 1;
                cur_line_words = row_runs;
            } else if (row_runs > cur_line_words) {
                cur_line_words = row_runs;
            }
        } else if (in_line) {
            in_line = false;
            word_blocks +|= cur_line_words;
            cur_line_words = 0;
        }
    }
    if (in_line) word_blocks +|= cur_line_words;

    const ink_pct: u8 = @intCast(@min((total_ink * 100) / total, 100));
    return .{
        .line_count = line_count,
        .word_blocks = word_blocks,
        .ink_pct = ink_pct,
        .high_contrast_ready = line_count > 0 and ink_pct >= 1 and ink_pct <= 60,
    };
}

pub fn formatOcrSummary(an: OcrAnalysis, out: []u8) []const u8 {
    var sw = ui_gfx.fmt.SliceWriter.init(out);
    if (an.line_count == 0) {
        sw.writeSlice("OCR: No text bands (");
        sw.writeUint(an.ink_pct);
        sw.writeSlice("% ink)");
        return sw.written();
    }
    sw.writeSlice("OCR: ");
    sw.writeUint(an.line_count);
    sw.writeSlice(if (an.line_count == 1) " line, " else " lines, ");
    sw.writeUint(an.word_blocks);
    sw.writeSlice(" blk (");
    sw.writeUint(an.ink_pct);
    sw.writeSlice("% ink)");
    return sw.written();
}

fn readLeU16(bytes: []const u8, off: usize) u16 {
    return @as(u16, bytes[off]) | (@as(u16, bytes[off + 1]) << 8);
}

fn readLeU32(bytes: []const u8, off: usize) u32 {
    return @as(u32, bytes[off]) |
        (@as(u32, bytes[off + 1]) << 8) |
        (@as(u32, bytes[off + 2]) << 16) |
        (@as(u32, bytes[off + 3]) << 24);
}

fn readLeI32(bytes: []const u8, off: usize) i32 {
    return @bitCast(readLeU32(bytes, off));
}

/// Zero-heap decoder for uncompressed 8-bit paletted, 24-bit BGR, and 32-bit BGRA BMP files.
pub fn decodeBmpToGray8(bytes: []const u8, dst: []u8) BmpError!DecodedGray8 {
    if (bytes.len < 54 or bytes[0] != 'B' or bytes[1] != 'M') return error.InvalidBmp;
    const pixel_off: usize = readLeU32(bytes, 10);
    const dib_size: u32 = readLeU32(bytes, 14);
    if (dib_size < 40 or 14 + dib_size > bytes.len) return error.InvalidBmp;

    const raw_w = readLeI32(bytes, 18);
    const raw_h = readLeI32(bytes, 22);
    const planes = readLeU16(bytes, 26);
    const bpp = readLeU16(bytes, 28);
    const compression = readLeU32(bytes, 30);

    if (planes != 1 or raw_w <= 0 or raw_h == 0) return error.InvalidDimensions;
    if (compression != 0) return error.UnsupportedBmp;
    if (bpp != 8 and bpp != 24 and bpp != 32) return error.UnsupportedBmp;

    const top_down = raw_h < 0;
    const abs_h: u32 = if (top_down) @intCast(-@as(i64, raw_h)) else @intCast(raw_h);
    if (raw_w > std.math.maxInt(u16) or abs_h > std.math.maxInt(u16)) return error.InvalidDimensions;
    const w: u16 = @intCast(raw_w);
    const h: u16 = @intCast(abs_h);

    const out_len = std.math.mul(usize, w, h) catch return error.InvalidDimensions;
    if (out_len > dst.len) return error.BufferTooSmall;

    const bytes_per_px: usize = bpp / 8;
    const row_raw = std.math.mul(usize, w, bytes_per_px) catch return error.InvalidDimensions;
    const row_stride = std.mem.alignForward(usize, row_raw, 4);
    const need_src = std.math.mul(usize, row_stride, h) catch return error.InvalidBmp;
    if (pixel_off > bytes.len or bytes.len - pixel_off < need_src) return error.InvalidBmp;

    const pal_off: usize = 14 + @as(usize, dib_size);
    for (0..h) |y| {
        const src_y = if (top_down) y else (@as(usize, h) - 1 - y);
        const srow = pixel_off + src_y * row_stride;
        const drow = y * w;
        for (0..w) |x| {
            const p = srow + x * bytes_per_px;
            dst[drow + x] = switch (bpp) {
                8 => blk: {
                    const idx: usize = bytes[p];
                    const po = pal_off + idx * 4;
                    if (po + 3 <= pixel_off and po + 3 <= bytes.len) {
                        const b: u32 = bytes[po];
                        const g: u32 = bytes[po + 1];
                        const r: u32 = bytes[po + 2];
                        break :blk @intCast((r * 77 + g * 150 + b * 29) >> 8);
                    }
                    break :blk bytes[p];
                },
                24, 32 => blk: {
                    const b: u32 = bytes[p];
                    const g: u32 = bytes[p + 1];
                    const r: u32 = bytes[p + 2];
                    break :blk @intCast((r * 77 + g * 150 + b * 29) >> 8);
                },
                else => unreachable,
            };
        }
    }
    return .{ .pixels = dst[0..out_len], .width = w, .height = h };
}

/// Decodes JPEG/PNG/WebP/BMP photo bytes in `dst[0..n]` into Gray8 pixels using `jscratch`
/// as staging scratch when large enough; returns `null` when `dst[0..n]` is not an encoded image
/// (allowing callers to fall through to PGM decoding).
pub fn decodeEncodedPhoto(comptime ReaderMod: type, dst: []u8, n: usize, jscratch: []u8) anyerror!?DecodedGray8 {
    const is_jpg = n >= 2 and dst[0] == 0xFF and dst[1] == 0xD8;
    const is_png = n >= 8 and dst[0] == 0x89 and dst[1] == 'P' and dst[2] == 'N' and dst[3] == 'G';
    const is_webp = n >= 12 and std.mem.eql(u8, dst[0..4], "RIFF") and std.mem.eql(u8, dst[8..12], "WEBP");
    const is_bmp = n >= 54 and dst[0] == 'B' and dst[1] == 'M';
    if (!is_jpg and !is_png and !is_webp and !is_bmp) return null;

    const use_j = jscratch.len >= n;
    const src_copy = if (use_j) blk: {
        @memcpy(jscratch[0..n], dst[0..n]);
        break :blk jscratch[0..n];
    } else dst[0..n];
    const out_px = if (use_j) dst else if (n < dst.len) dst[n..] else return error.BufferTooSmall;
    if (is_jpg) {
        const img = try ReaderMod.cbz_decoder.decodeJpegToGray8(src_copy, out_px);
        return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
    }
    if (comptime @hasDecl(ReaderMod, "cbz_decoder")) {
        if (is_png or is_webp) {
            const pix_dst = if (use_j and jscratch.len > n) out_px else out_px[0 .. out_px.len / 2];
            const dec_s = if (use_j and jscratch.len > n) jscratch[n..] else out_px[out_px.len / 2 ..];
            const img = if (is_png)
                try ReaderMod.cbz_decoder.decodePngToGray8(src_copy, pix_dst, dec_s)
            else
                try ReaderMod.cbz_decoder.decodeWebpToGray8(src_copy, pix_dst, dec_s);
            return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
        }
    }
    if (is_bmp) {
        return try decodeBmpToGray8(src_copy, out_px);
    }
    return null;
}

/// Formats `zoom_permille` (`1000..4000`) as `"1.0x"` .. `"4.0x"`.
pub fn formatZoom(zoom_permille: u16, out: []u8) []const u8 {
    const z = std.math.clamp(zoom_permille, 1000, 4000);
    const tenths: u16 = (z + 50) / 100;
    var sw = ui_gfx.fmt.SliceWriter.init(out);
    sw.writeUint(tenths / 10);
    sw.writeByte('.');
    sw.writeUint(tenths % 10);
    sw.writeByte('x');
    return sw.written();
}

/// Formats a Unix or uptime timestamp into compact `HH:MM:SS` or `T+Ns` for EXIF plates.
pub fn formatTimestampCompact(timestamp_s: u64, out: []u8) []const u8 {
    var sw = ui_gfx.fmt.SliceWriter.init(out);
    if (timestamp_s == 0) {
        sw.writeSlice("00:00:00");
        return sw.written();
    }
    const day_s = timestamp_s % 86_400;
    const hh = day_s / 3600;
    const mm = (day_s % 3600) / 60;
    const ss = day_s % 60;
    if (hh < 10) sw.writeByte('0');
    sw.writeUint(hh);
    sw.writeByte(':');
    if (mm < 10) sw.writeByte('0');
    sw.writeUint(mm);
    sw.writeByte(':');
    if (ss < 10) sw.writeByte('0');
    sw.writeUint(ss);
    return sw.written();
}

test "RA8FW-2444: fitAspectRect preserves 4:3 and 1:1 aspect ratios inside portrait rects" {
    // 4:3 (160x120) inside 1072x1132 portrait viewfinder -> 1072x804 centered vertically
    const vf = Rect.init(0, 72, 1072, 1132);
    const fit_vf = fitAspectRect(vf, 160, 120);
    try std.testing.expectEqual(@as(u16, 1072), fit_vf.w);
    try std.testing.expectEqual(@as(u16, 804), fit_vf.h);
    try std.testing.expectEqual(@as(u16, 0), fit_vf.x);
    try std.testing.expectEqual(@as(u16, 72 + (1132 - 804) / 2), fit_vf.y);

    // 1:1 (224x224) inside 972x800 card -> 800x800 centered horizontally
    const card = Rect.init(50, 100, 972, 800);
    const fit_sq = fitAspectRect(card, 224, 224);
    try std.testing.expectEqual(@as(u16, 800), fit_sq.w);
    try std.testing.expectEqual(@as(u16, 800), fit_sq.h);
    try std.testing.expectEqual(@as(u16, 50 + (972 - 800) / 2), fit_sq.x);
    try std.testing.expectEqual(@as(u16, 100), fit_sq.y);
}

test "RA8FW-2444: zoomCropRect and cropRggbBayerInPlace preserve Bayer alignment and bounds" {
    const z2 = zoomCropRect(160, 120, 2000, 0, 0);
    try std.testing.expectEqual(@as(u16, 40), z2.x);
    try std.testing.expectEqual(@as(u16, 30), z2.y);
    try std.testing.expectEqual(@as(u16, 80), z2.w);
    try std.testing.expectEqual(@as(u16, 60), z2.h);

    // Extreme pan clamps strictly inside source bounds.
    const zp = zoomCropRect(160, 120, 2000, 500, -500);
    try std.testing.expectEqual(@as(u16, 80), zp.x);
    try std.testing.expectEqual(@as(u16, 0), zp.y);

    var raw: [64 * 48]u8 = undefined;
    for (0..48) |y| {
        for (0..64) |x| raw[y * 64 + x] = @intCast((x + y) & 0xFF);
    }
    const cropped = cropRggbBayerInPlace(&raw, 64, 48, 2000);
    try std.testing.expectEqual(@as(u16, 32), cropped.w);
    try std.testing.expectEqual(@as(u16, 24), cropped.h);
    // Top-left pixel of centered 2x crop is (16, 12) -> value (16+12)=28.
    try std.testing.expectEqual(@as(u8, 28), raw[0]);
}

test "RA8FW-2445: whiteboard adaptive threshold, OCR line detection, and 24-bit BMP decode" {
    // Construct a 32x24 whiteboard image with two dark text lines on uneven light gray background.
    var img: [32 * 24]u8 = undefined;
    for (0..24) |y| {
        for (0..32) |x| {
            const bg: u8 = @intCast(190 + (x / 2));
            const on_line1 = (y >= 5 and y <= 7) and ((x >= 4 and x <= 12) or (x >= 16 and x <= 26));
            const on_line2 = (y >= 14 and y <= 16) and (x >= 6 and x <= 24);
            img[y * 32 + x] = if (on_line1 or on_line2) 45 else bg;
        }
    }
    var wb: [32 * 24]u8 = undefined;
    try std.testing.expect(applyWhiteboardThreshold(&img, 32, 24, &wb));
    try std.testing.expectEqual(@as(u8, 0), wb[6 * 32 + 6]);
    try std.testing.expectEqual(@as(u8, 255), wb[0]);

    const ocr = analyzeDocumentOcr(&img, 32, 24);
    try std.testing.expectEqual(@as(u16, 2), ocr.line_count);
    try std.testing.expect(ocr.word_blocks >= 3);
    try std.testing.expect(ocr.high_contrast_ready);
    var sbuf: [64]u8 = undefined;
    const summary = formatOcrSummary(ocr, &sbuf);
    try std.testing.expect(std.mem.indexOf(u8, summary, "2 lines") != null);

    // Build a valid 2x2 24-bit bottom-up BMP (row stride = 8 bytes padded to 4).
    var bmp: [54 + 16]u8 = @splat(0);
    bmp[0] = 'B';
    bmp[1] = 'M';
    bmp[10] = 54; // pixel offset
    bmp[14] = 40; // BITMAPINFOHEADER
    bmp[18] = 2; // width=2
    bmp[22] = 2; // height=2 (bottom-up)
    bmp[26] = 1; // planes=1
    bmp[28] = 24; // bpp=24
    // Bottom row (y=1): pure white (255,255,255), pure black (0,0,0)
    bmp[54] = 255;
    bmp[55] = 255;
    bmp[56] = 255;
    // Top row (y=0): pure green (B=0, G=255, R=0) -> luma ~149, pure blue (255,0,0) -> luma ~28
    bmp[62] = 0;
    bmp[63] = 255;
    bmp[64] = 0;
    bmp[65] = 255;
    bmp[66] = 0;
    bmp[67] = 0;

    var gray: [16]u8 = undefined;
    const dec = try decodeBmpToGray8(&bmp, &gray);
    try std.testing.expectEqual(@as(u16, 2), dec.width);
    try std.testing.expectEqual(@as(u16, 2), dec.height);
    try std.testing.expect(dec.pixels[0] >= 140 and dec.pixels[0] <= 155);
    try std.testing.expect(dec.pixels[1] >= 25 and dec.pixels[1] <= 35);
    try std.testing.expect(dec.pixels[2] >= 250);
    try std.testing.expectEqual(@as(u8, 0), dec.pixels[3]);

    var zbuf: [12]u8 = undefined;
    try std.testing.expectEqualStrings("1.0x", formatZoom(1000, &zbuf));
    try std.testing.expectEqualStrings("2.5x", formatZoom(2500, &zbuf));
    var tbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("01:02:03", formatTimestampCompact(3723, &tbuf));
}
