//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding, zero-heap Bayer-RGB color ISP and ISO/IEC 10918-1 baseline
//! color JPEG (`SOF0`) encoder for the Renesas RA8P1 + Sony IMX708 camera path.
//!
//! Pipeline overview:
//! - Mirror-clamped integer bilinear Bayer RAW8 / RAW10 demosaic (`rggb`,
//!   `bggr`, `grbg`, `gbrg`; IMX708 default `rggb`).
//! - Optional Gray-World AWB with integer Q10 gains strictly clamped to
//!   `0.5x..2.0x` (`[512, 2048]`).
//! - 3x3 Q10 integer Color Correction Matrix (identity default or optional
//!   sRGB preset) and comptime-generated 256-entry IEC 61966-2-1 sRGB gamma LUT.
//! - BT.601 integer `rgbToLumaGray8` (`(77*R + 150*G + 29*B) >> 8`) so the
//!   E-Ink viewfinder stays crisp grayscale while SD captures save 24-bit color.
//! - Streaming zero-heap baseline color JPEG (`SOF0`, YCbCr 4:2:0 or 4:4:4)
//!   using exact integer 8x8 Loeffler-Ligtenberg-Moschytz (LLM) FDCT and
//!   standard Annex K quantization and Huffman tables. Zero `libm`, zero panics.

const std = @import("std");

/// Bayer color filter array (CFA) 2x2 origin layout.
pub const BayerPattern = enum(u8) {
    rggb = 0,
    bggr = 1,
    grbg = 2,
    gbrg = 3,

    /// Sony IMX708 native Bayer layout.
    pub const imx708_default: BayerPattern = .rggb;
};

/// Errors returned by Bayer ISP and JPEG encoding routines.
pub const JpegError = error{
    InvalidDimensions,
    InputTooSmall,
    BufferTooSmall,
};

/// YCbCr chroma subsampling mode written into `SOF0`.
pub const ChromaSubsampling = enum(u8) {
    /// Y 2x2, Cb 1x1, Cr 1x1 (compact SD files, default).
    yuv420 = 0,
    /// Y 1x1, Cb 1x1, Cr 1x1 (full chroma resolution).
    yuv444 = 1,
};

/// Identity 3x3 Color Correction Matrix in Q10 fixed-point (`1024 = 1.0`).
pub const ccm_identity_q10: [9]i16 = .{ 1024, 0, 0, 0, 1024, 0, 0, 0, 1024 };

/// Gentle IMX708-oriented sRGB 3x3 Color Correction Matrix in Q10 fixed-point.
/// Each row sums to 1024 so neutral grays remain exact.
pub const ccm_srgb_default_q10: [9]i16 = .{ 1382, -256, -102, -154, 1332, -154, -51, -307, 1382 };

/// Per-channel Gray-World AWB gains in Q10 fixed-point (`1024 = 1.0x`).
/// Each gain is strictly clamped to `[512, 2048]` (`0.5x..2.0x`).
pub const AwbGains = struct {
    r_q10: u16 = 1024,
    g_q10: u16 = 1024,
    b_q10: u16 = 1024,

    pub const min_q10: u16 = 512;
    pub const unity_q10: u16 = 1024;
    pub const max_q10: u16 = 2048;
};

/// Color ISP configuration used by `demosaicAndEncodeJpeg` and `applyIspInPlace`.
pub const IspConfig = struct {
    pattern: BayerPattern = .rggb,
    enable_awb: bool = false,
    /// Row-major 3x3 Q10 Color Correction Matrix (`1024 = 1.0`).
    ccm_q10: [9]i16 = ccm_identity_q10,
    enable_gamma: bool = true,
    subsampling: ChromaSubsampling = .yuv420,
};

/// Maximum dimension representable in a JFIF `SOF0` 16-bit header field.
pub const max_jpeg_dim: usize = 65535;

/// Comptime-generated 256-entry IEC 61966-2-1 sRGB gamma LUT (power ~1/2.2).
/// Built using pure comptime Newton-Raphson root finding (zero `libm`).
pub const srgb_gamma_lut: [256]u8 = buildSrgbGammaLut();

fn buildSrgbGammaLut() [256]u8 {
    @setEvalBranchQuota(50_000);
    var lut: [256]u8 = undefined;
    lut[0] = 0;
    lut[255] = 255;
    for (1..255) |i| {
        const u: f64 = @as(f64, @floatFromInt(i)) / 255.0;
        const encoded: f64 = if (u <= 0.0031308)
            12.92 * u
        else blk: {
            var r: f64 = 0.85;
            for (0..32) |_| {
                const r2 = r * r;
                const r4 = r2 * r2;
                const r8 = r4 * r4;
                r = (11.0 * r + u / (r8 * r2 * r)) / 12.0;
            }
            const r2 = r * r;
            break :blk 1.055 * (r2 * r2 * r) - 0.055;
        };
        const scaled = encoded * 255.0 + 0.5;
        lut[i] = @intFromFloat(if (scaled < 0.0) 0.0 else if (scaled > 255.0) 255.0 else scaled);
    }
    return lut;
}

const BayerSite = enum(u2) { r = 0, gr = 1, gb = 2, b = 3 };

const bayer_site_lut: [4][4]BayerSite = .{
    .{ .r, .gr, .gb, .b }, // rggb
    .{ .b, .gb, .gr, .r }, // bggr
    .{ .gr, .r, .b, .gb }, // grbg
    .{ .gb, .b, .r, .gr }, // gbrg
};

inline fn bayerSiteAt(pattern: BayerPattern, x: usize, y: usize) BayerSite {
    const idx: usize = ((y & 1) << 1) | (x & 1);
    return bayer_site_lut[@backingInt(pattern)][idx];
}

inline fn mirrorMinus1(i: usize, len: usize) usize {
    return if (i > 0) i - 1 else if (len > 1) 1 else 0;
}

inline fn mirrorPlus1(i: usize, len: usize) usize {
    return if (i + 1 < len) i + 1 else if (len > 1) len - 2 else 0;
}

inline fn clampU8FromI32(v: i32) u8 {
    return if (v <= 0) 0 else if (v >= 255) 255 else @intCast(v);
}

fn validatePixelCount(width: usize, height: usize) JpegError!usize {
    if (width == 0 or height == 0 or width > max_jpeg_dim or height > max_jpeg_dim) {
        return error.InvalidDimensions;
    }
    return std.math.mul(usize, width, height) catch return error.InvalidDimensions;
}

fn validateRgbBytes(width: usize, height: usize) JpegError!usize {
    const px = try validatePixelCount(width, height);
    return std.math.mul(usize, px, 3) catch return error.InvalidDimensions;
}

inline fn readBayerSample(comptime T: type, raw: []const T, idx: usize) u32 {
    return if (T == u8) raw[idx] else @min(@as(u32, raw[idx]), 1023);
}

inline fn demosaicPixel(
    comptime T: type,
    raw: []const T,
    width: usize,
    height: usize,
    x: usize,
    y: usize,
    pattern: BayerPattern,
) [3]u8 {
    const xm = mirrorMinus1(x, width);
    const xp = mirrorPlus1(x, width);
    const ym = mirrorMinus1(y, height);
    const yp = mirrorPlus1(y, height);

    const row_m = ym * width;
    const row_c = y * width;
    const row_p = yp * width;

    const c = readBayerSample(T, raw, row_c + x);
    const h2 = (readBayerSample(T, raw, row_c + xm) + readBayerSample(T, raw, row_c + xp) + 1) >> 1;
    const v2 = (readBayerSample(T, raw, row_m + x) + readBayerSample(T, raw, row_p + x) + 1) >> 1;
    const ortho4 = (readBayerSample(T, raw, row_c + xm) + readBayerSample(T, raw, row_c + xp) +
        readBayerSample(T, raw, row_m + x) + readBayerSample(T, raw, row_p + x) + 2) >> 2;
    const diag4 = (readBayerSample(T, raw, row_m + xm) + readBayerSample(T, raw, row_m + xp) +
        readBayerSample(T, raw, row_p + xm) + readBayerSample(T, raw, row_p + xp) + 2) >> 2;

    const rgb_raw: [3]u32 = switch (bayerSiteAt(pattern, x, y)) {
        .r => .{ c, ortho4, diag4 },
        .b => .{ diag4, ortho4, c },
        .gr => .{ h2, c, v2 },
        .gb => .{ v2, c, h2 },
    };
    const shift: u5 = if (T == u8) 0 else 2;
    return .{ @intCast(rgb_raw[0] >> shift), @intCast(rgb_raw[1] >> shift), @intCast(rgb_raw[2] >> shift) };
}

fn demosaicGeneric(
    comptime T: type,
    raw: []const T,
    width: usize,
    height: usize,
    pattern: BayerPattern,
    out_rgb: []u8,
) JpegError!void {
    const px = try validatePixelCount(width, height);
    const rgb_bytes = try validateRgbBytes(width, height);
    if (raw.len < px) return error.InputTooSmall;
    if (out_rgb.len < rgb_bytes) return error.BufferTooSmall;

    var dst: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            const p = demosaicPixel(T, raw, width, height, x, y, pattern);
            out_rgb[dst] = p[0];
            out_rgb[dst + 1] = p[1];
            out_rgb[dst + 2] = p[2];
            dst += 3;
        }
    }
}

/// Bilinearly demosaic an 8-bit Bayer CFA image into tightly packed RGB888.
pub fn demosaicBayer8ToRgb(
    raw8: []const u8,
    width: usize,
    height: usize,
    pattern: BayerPattern,
    out_rgb: []u8,
) JpegError!void {
    return demosaicGeneric(u8, raw8, width, height, pattern, out_rgb);
}

/// Bilinearly demosaic an unpacked 10-bit Bayer CFA image (`0..1023` in `u16`)
/// into tightly packed RGB888, preserving 10-bit precision through interpolation.
pub fn demosaicBayer10ToRgb(
    raw10: []const u16,
    width: usize,
    height: usize,
    pattern: BayerPattern,
    out_rgb: []u8,
) JpegError!void {
    return demosaicGeneric(u16, raw10, width, height, pattern, out_rgb);
}

fn gainsFromChannelSums(sum_r: u64, cnt_r: u64, sum_g: u64, cnt_g: u64, sum_b: u64, cnt_b: u64) AwbGains {
    if (cnt_r == 0 or cnt_g == 0 or cnt_b == 0) return .{};
    const avg_r = (sum_r << 8) / cnt_r;
    const avg_g = (sum_g << 8) / cnt_g;
    const avg_b = (sum_b << 8) / cnt_b;
    const gray = (avg_r + avg_g + avg_b) / 3;
    if (gray == 0) return .{};
    return .{
        .r_q10 = if (avg_r == 0) AwbGains.unity_q10 else @intCast(std.math.clamp((gray * 1024 + avg_r / 2) / avg_r, AwbGains.min_q10, AwbGains.max_q10)),
        .g_q10 = if (avg_g == 0) AwbGains.unity_q10 else @intCast(std.math.clamp((gray * 1024 + avg_g / 2) / avg_g, AwbGains.min_q10, AwbGains.max_q10)),
        .b_q10 = if (avg_b == 0) AwbGains.unity_q10 else @intCast(std.math.clamp((gray * 1024 + avg_b / 2) / avg_b, AwbGains.min_q10, AwbGains.max_q10)),
    };
}

/// Compute bounded Gray-World AWB gains (`0.5x..2.0x` in Q10) directly from a
/// RAW8 Bayer buffer without allocating an intermediate RGB frame.
pub fn computeGrayWorldAwbBayer8(
    raw8: []const u8,
    width: usize,
    height: usize,
    pattern: BayerPattern,
) JpegError!AwbGains {
    const px = try validatePixelCount(width, height);
    if (raw8.len < px) return error.InputTooSmall;

    var sum_r: u64 = 0;
    var sum_g: u64 = 0;
    var sum_b: u64 = 0;
    var cnt_r: u64 = 0;
    var cnt_g: u64 = 0;
    var cnt_b: u64 = 0;
    for (0..height) |y| {
        const row = y * width;
        for (0..width) |x| {
            const v: u64 = raw8[row + x];
            switch (bayerSiteAt(pattern, x, y)) {
                .r => {
                    sum_r += v;
                    cnt_r += 1;
                },
                .gr, .gb => {
                    sum_g += v;
                    cnt_g += 1;
                },
                .b => {
                    sum_b += v;
                    cnt_b += 1;
                },
            }
        }
    }
    return gainsFromChannelSums(sum_r, cnt_r, sum_g, cnt_g, sum_b, cnt_b);
}

/// Compute bounded Gray-World AWB gains (`0.5x..2.0x` in Q10) from packed RGB888.
pub fn computeGrayWorldAwbRgb(rgb: []const u8, width: usize, height: usize) JpegError!AwbGains {
    const px = try validatePixelCount(width, height);
    const rgb_bytes = try validateRgbBytes(width, height);
    if (rgb.len < rgb_bytes) return error.InputTooSmall;

    var sum_r: u64 = 0;
    var sum_g: u64 = 0;
    var sum_b: u64 = 0;
    var i: usize = 0;
    while (i < rgb_bytes) : (i += 3) {
        sum_r += rgb[i];
        sum_g += rgb[i + 1];
        sum_b += rgb[i + 2];
    }
    return gainsFromChannelSums(sum_r, px, sum_g, px, sum_b, px);
}

inline fn isIdentityCcm(ccm: [9]i16) bool {
    return std.mem.eql(i16, &ccm, &ccm_identity_q10);
}

inline fn applyIspPixel(
    rgb: [3]u8,
    awb: AwbGains,
    apply_awb: bool,
    ccm: [9]i16,
    apply_ccm: bool,
    apply_gamma: bool,
) [3]u8 {
    var r: u8 = rgb[0];
    var g: u8 = rgb[1];
    var b: u8 = rgb[2];

    if (apply_awb) {
        r = @intCast(@min(@as(u32, 255), (@as(u32, r) * awb.r_q10 + 512) >> 10));
        g = @intCast(@min(@as(u32, 255), (@as(u32, g) * awb.g_q10 + 512) >> 10));
        b = @intCast(@min(@as(u32, 255), (@as(u32, b) * awb.b_q10 + 512) >> 10));
    }
    if (apply_ccm) {
        const ri: i32 = r;
        const gi: i32 = g;
        const bi: i32 = b;
        r = clampU8FromI32((ri * ccm[0] + gi * ccm[1] + bi * ccm[2] + 512) >> 10);
        g = clampU8FromI32((ri * ccm[3] + gi * ccm[4] + bi * ccm[5] + 512) >> 10);
        b = clampU8FromI32((ri * ccm[6] + gi * ccm[7] + bi * ccm[8] + 512) >> 10);
    }
    if (apply_gamma) {
        r = srgb_gamma_lut[r];
        g = srgb_gamma_lut[g];
        b = srgb_gamma_lut[b];
    }
    return .{ r, g, b };
}

/// Apply AWB, 3x3 Q10 CCM, and sRGB gamma LUT in place on a packed RGB888 buffer.
pub fn applyIspInPlace(rgb: []u8, width: usize, height: usize, isp: IspConfig) JpegError!void {
    const rgb_bytes = try validateRgbBytes(width, height);
    if (rgb.len < rgb_bytes) return error.InputTooSmall;

    const awb = if (isp.enable_awb) try computeGrayWorldAwbRgb(rgb, width, height) else AwbGains{};
    const use_ccm = !isIdentityCcm(isp.ccm_q10);

    var i: usize = 0;
    while (i < rgb_bytes) : (i += 3) {
        const p = applyIspPixel(
            .{ rgb[i], rgb[i + 1], rgb[i + 2] },
            awb,
            isp.enable_awb,
            isp.ccm_q10,
            use_ccm,
            isp.enable_gamma,
        );
        rgb[i] = p[0];
        rgb[i + 1] = p[1];
        rgb[i + 2] = p[2];
    }
}

/// Convert packed RGB888 to 8-bit grayscale luma using BT.601 integer weights
/// `(77*R + 150*G + 29*B) >> 8` for crisp E-Ink viewfinder rendering.
pub fn rgbToLumaGray8(
    rgb: []const u8,
    width: usize,
    height: usize,
    out_gray: []u8,
) JpegError!void {
    const px = try validatePixelCount(width, height);
    const rgb_bytes = try validateRgbBytes(width, height);
    if (rgb.len < rgb_bytes) return error.InputTooSmall;
    if (out_gray.len < px) return error.BufferTooSmall;

    var src: usize = 0;
    for (0..px) |i| {
        const r: u32 = rgb[src];
        const g: u32 = rgb[src + 1];
        const b: u32 = rgb[src + 2];
        out_gray[i] = @intCast((77 * r + 150 * g + 29 * b) >> 8);
        src += 3;
    }
}

/// Conservative upper-bound buffer size estimate in bytes for baseline color JPEG.
/// Overflow-safe; returns `0` when either dimension is zero or exceeds `max_jpeg_dim`.
pub fn estimateJpegBytes(width: usize, height: usize, quality: u8) usize {
    if (width == 0 or height == 0 or width > max_jpeg_dim or height > max_jpeg_dim) return 0;
    const q: usize = std.math.clamp(quality, 1, 100);
    const pixels = std.math.mul(usize, width, height) catch return std.math.maxInt(usize);
    const bpp_sixteenths: usize = 8 + (q * 24 + 50) / 100;
    const payload = (std.math.mul(usize, pixels, bpp_sixteenths) catch return std.math.maxInt(usize)) / 16;
    return std.math.add(usize, 1024, payload) catch std.math.maxInt(usize);
}

// ISO/IEC 10918-1 zigzag scan index -> natural row-major 8x8 index.
const zigzag_to_natural: [64]u8 = .{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

// Standard ISO/IEC 10918-1 Annex K.1 luminance quantization table (row-major).
const std_luma_qtable: [64]u8 = .{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};

// Standard ISO/IEC 10918-1 Annex K.2 chrominance quantization table (row-major).
const std_chroma_qtable: [64]u8 = .{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

// Standard ISO/IEC 10918-1 Annex K.3..K.6 Huffman tables.
const bits_dc_luma: [16]u8 = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
const vals_dc_luma: [12]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const bits_dc_chroma: [16]u8 = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 };
const vals_dc_chroma: [12]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

const bits_ac_luma: [16]u8 = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d };
const vals_ac_luma: [162]u8 = .{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
    0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
    0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};

const bits_ac_chroma: [16]u8 = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 };
const vals_ac_chroma: [162]u8 = .{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
    0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};

const HuffLut = struct {
    code: [256]u16 = @splat(0),
    len: [256]u8 = @splat(0),
};

fn buildHuffLut(comptime bits: [16]u8, comptime vals: []const u8) HuffLut {
    @setEvalBranchQuota(10_000);
    var lut: HuffLut = .{};
    var code: u32 = 0;
    var idx: usize = 0;
    for (bits, 1..) |count, bit_len| {
        for (0..count) |_| {
            const sym = vals[idx];
            if (lut.len[sym] != 0) @compileError("duplicate Huffman symbol");
            if (code >= (@as(u32, 1) << @intCast(bit_len)) - 1) @compileError("invalid Huffman code");
            lut.code[sym] = @intCast(code);
            lut.len[sym] = @intCast(bit_len);
            code += 1;
            idx += 1;
        }
        code <<= 1;
    }
    if (idx != vals.len) @compileError("Huffman bits sum mismatch");
    return lut;
}

const lut_dc_luma: HuffLut = buildHuffLut(bits_dc_luma, &vals_dc_luma);
const lut_dc_chroma: HuffLut = buildHuffLut(bits_dc_chroma, &vals_dc_chroma);
const lut_ac_luma: HuffLut = buildHuffLut(bits_ac_luma, &vals_ac_luma);
const lut_ac_chroma: HuffLut = buildHuffLut(bits_ac_chroma, &vals_ac_chroma);

fn scaleQuantTable(base: [64]u8, quality: u8) [64]u8 {
    const q: u32 = std.math.clamp(quality, 1, 100);
    const scale: u32 = if (q < 50) 5000 / q else 200 - q * 2;
    var out: [64]u8 = undefined;
    for (0..64) |i| {
        out[i] = @intCast(std.math.clamp((@as(u32, base[i]) * scale + 50) / 100, 1, 255));
    }
    return out;
}

const BitWriter = struct {
    out: []u8,
    pos: usize = 0,
    bit_buf: u32 = 0,
    bit_count: u5 = 0,

    fn writeByteRaw(self: *BitWriter, b: u8) JpegError!void {
        if (self.pos >= self.out.len) return error.BufferTooSmall;
        self.out[self.pos] = b;
        self.pos += 1;
    }

    fn writeSliceRaw(self: *BitWriter, bytes: []const u8) JpegError!void {
        if (bytes.len > self.out.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.out[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    fn writeBe16(self: *BitWriter, v: u16) JpegError!void {
        try self.writeByteRaw(@intCast(v >> 8));
        try self.writeByteRaw(@intCast(v & 0xFF));
    }

    fn writeStuffedByte(self: *BitWriter, b: u8) JpegError!void {
        try self.writeByteRaw(b);
        if (b == 0xFF) try self.writeByteRaw(0x00);
    }

    fn putBits(self: *BitWriter, bits: u16, count: u5) JpegError!void {
        if (count == 0) return;
        const shift: u5 = @intCast(32 - @as(u6, self.bit_count) - @as(u6, count));
        self.bit_buf |= @as(u32, bits) << shift;
        self.bit_count += count;
        while (self.bit_count >= 8) {
            try self.writeStuffedByte(@intCast(self.bit_buf >> 24));
            self.bit_buf <<= 8;
            self.bit_count -= 8;
        }
    }

    fn flushBits(self: *BitWriter) JpegError!void {
        if (self.bit_count > 0) {
            const pad_len: u4 = @intCast(8 - self.bit_count);
            try self.putBits((@as(u16, 1) << pad_len) - 1, pad_len);
        }
    }
};

// Exact integer 8x8 Forward DCT (Loeffler-Ligtenberg-Moschytz, 13-bit Q13).
// Outputs 8 * F(u, v) in row-major order so quantization divides by 8 * Q(u, v).
const dct_const_bits: u5 = 13;
const dct_pass1_bits: u5 = 2;

inline fn descale(x: i32, comptime n: u5) i32 {
    return (x + (@as(i32, 1) << (n - 1))) >> n;
}

inline fn llm1d(d: [8]i32, comptime pass1: bool) [8]i32 {
    const tmp0 = d[0] + d[7];
    const tmp7 = d[0] - d[7];
    const tmp1 = d[1] + d[6];
    const tmp6 = d[1] - d[6];
    const tmp2 = d[2] + d[5];
    const tmp5 = d[2] - d[5];
    const tmp3 = d[3] + d[4];
    const tmp4 = d[3] - d[4];

    const tmp10 = tmp0 + tmp3;
    const tmp13 = tmp0 - tmp3;
    const tmp11 = tmp1 + tmp2;
    const tmp12 = tmp1 - tmp2;

    const rot_shift: u5 = if (pass1) dct_const_bits - dct_pass1_bits else dct_const_bits + dct_pass1_bits;
    const z1e = (tmp12 + tmp13) * 4433; // FIX_0_541196100

    const z1 = tmp4 + tmp7;
    const z2 = tmp5 + tmp6;
    const z3 = tmp4 + tmp6;
    const z4 = tmp5 + tmp7;
    const z5 = (z3 + z4) * 9633; // FIX_1_175875602

    const s1 = z1 * -7373; // -FIX_0_899976223
    const s2 = z2 * -20995; // -FIX_2_562915447
    const s3 = z3 * -16069 + z5; // -FIX_1_961570560
    const s4 = z4 * -3196 + z5; // -FIX_0_390180644

    return .{
        if (pass1) (tmp10 + tmp11) << dct_pass1_bits else descale(tmp10 + tmp11, dct_pass1_bits),
        descale(tmp7 * 12299 + s1 + s4, rot_shift), // FIX_1_501321110
        descale(z1e + tmp13 * 6270, rot_shift), // FIX_0_765366865
        descale(tmp6 * 25172 + s2 + s3, rot_shift), // FIX_3_072711026
        if (pass1) (tmp10 - tmp11) << dct_pass1_bits else descale(tmp10 - tmp11, dct_pass1_bits),
        descale(tmp5 * 16819 + s2 + s4, rot_shift), // FIX_2_053119869
        descale(z1e - tmp12 * 15137, rot_shift), // -FIX_1_847759065
        descale(tmp4 * 2446 + s1 + s3, rot_shift), // FIX_0_298631336
    };
}

fn fdct8x8(block: *[64]i32) void {
    for (0..8) |r| {
        const base = r * 8;
        const out = llm1d(block[base..][0..8].*, true);
        block[base..][0..8].* = out;
    }
    for (0..8) |c| {
        const col = [8]i32{
            block[0 * 8 + c], block[1 * 8 + c], block[2 * 8 + c], block[3 * 8 + c],
            block[4 * 8 + c], block[5 * 8 + c], block[6 * 8 + c], block[7 * 8 + c],
        };
        const out = llm1d(col, false);
        for (0..8) |r| block[r * 8 + c] = out[r];
    }
}

inline fn quantizeCoeff(val: i32, q: u8) i32 {
    const divisor: i32 = @as(i32, q) * 8;
    const half: i32 = @as(i32, q) * 4;
    return if (val >= 0) @divTrunc(val + half, divisor) else -@divTrunc(-val + half, divisor);
}

inline fn categoryBits(v: i32) struct { cat: u5, bits: u16 } {
    if (v == 0) return .{ .cat = 0, .bits = 0 };
    const abs_v: u32 = @intCast(if (v < 0) -v else v);
    const cat: u5 = @intCast(32 - @clz(abs_v));
    const encoded: u32 = if (v > 0) abs_v else (@as(u32, 1) << cat) - 1 - abs_v;
    return .{ .cat = cat, .bits = @intCast(encoded) };
}

fn encodeBlock(
    bw: *BitWriter,
    block: *[64]i32,
    qtable: *const [64]u8,
    dc_lut: *const HuffLut,
    ac_lut: *const HuffLut,
    prev_dc: *i32,
) JpegError!void {
    fdct8x8(block);

    var zz: [64]i32 = undefined;
    for (0..64) |k| {
        const nat = zigzag_to_natural[k];
        const qv = quantizeCoeff(block[nat], qtable[nat]);
        zz[k] = if (k == 0) std.math.clamp(qv, -1024, 1016) else std.math.clamp(qv, -1023, 1023);
    }

    const dc_diff = zz[0] - prev_dc.*;
    prev_dc.* = zz[0];
    const dc_enc = categoryBits(dc_diff);
    try bw.putBits(dc_lut.code[dc_enc.cat], @intCast(dc_lut.len[dc_enc.cat]));
    try bw.putBits(dc_enc.bits, dc_enc.cat);

    var last_nz: usize = 0;
    var idx: usize = 63;
    while (idx >= 1) : (idx -= 1) {
        if (zz[idx] != 0) {
            last_nz = idx;
            break;
        }
    }

    var run: u8 = 0;
    for (1..last_nz + 1) |k| {
        const v = zz[k];
        if (v == 0) {
            run += 1;
        } else {
            while (run >= 16) {
                try bw.putBits(ac_lut.code[0xF0], @intCast(ac_lut.len[0xF0]));
                run -= 16;
            }
            const ac_enc = categoryBits(v);
            const sym: u8 = (run << 4) | @as(u8, ac_enc.cat);
            try bw.putBits(ac_lut.code[sym], @intCast(ac_lut.len[sym]));
            try bw.putBits(ac_enc.bits, ac_enc.cat);
            run = 0;
        }
    }
    if (last_nz < 63) {
        try bw.putBits(ac_lut.code[0x00], @intCast(ac_lut.len[0x00]));
    }
}

fn writeDqt(bw: *BitWriter, table_id: u8, qtable: *const [64]u8) JpegError!void {
    try bw.writeSliceRaw(&.{ 0xFF, 0xDB, 0x00, 0x43, table_id });
    for (0..64) |k| try bw.writeByteRaw(qtable[zigzag_to_natural[k]]);
}

fn writeDht(bw: *BitWriter, tc_th: u8, bits: *const [16]u8, vals: []const u8) JpegError!void {
    try bw.writeSliceRaw(&.{ 0xFF, 0xC4 });
    try bw.writeBe16(@intCast(19 + vals.len));
    try bw.writeByteRaw(tc_th);
    try bw.writeSliceRaw(bits);
    try bw.writeSliceRaw(vals);
}

fn writeJfifHeaders(
    bw: *BitWriter,
    width: u16,
    height: u16,
    subsampling: ChromaSubsampling,
    q_luma: *const [64]u8,
    q_chroma: *const [64]u8,
) JpegError!void {
    // SOI + JFIF APP0 v1.01 (1:1 aspect ratio, no thumbnail).
    try bw.writeSliceRaw("\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    try writeDqt(bw, 0x00, q_luma);
    try writeDqt(bw, 0x01, q_chroma);

    // SOF0: baseline DCT, 8-bit, 3 components (Y 2x2 or 1x1, Cb 1x1, Cr 1x1).
    const y_samp: u8 = if (subsampling == .yuv420) 0x22 else 0x11;
    try bw.writeSliceRaw("\xFF\xC0\x00\x11\x08");
    try bw.writeBe16(height);
    try bw.writeBe16(width);
    try bw.writeSliceRaw(&.{ 0x03, 0x01, y_samp, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01 });

    // Standard Annex K DHT tables + SOS marker.
    try writeDht(bw, 0x00, &bits_dc_luma, &vals_dc_luma);
    try writeDht(bw, 0x10, &bits_ac_luma, &vals_ac_luma);
    try writeDht(bw, 0x01, &bits_dc_chroma, &vals_dc_chroma);
    try writeDht(bw, 0x11, &bits_ac_chroma, &vals_ac_chroma);
    try bw.writeSliceRaw("\xFF\xDA\x00\x0C\x03\x01\x00\x02\x11\x03\x11\x00\x3F\x00");
}

inline fn rgbToYLevelShifted(r: i32, g: i32, b: i32) i32 {
    return std.math.clamp(((19595 * r + 38470 * g + 7471 * b + 32768) >> 16) - 128, -128, 127);
}

inline fn rgbToCbLevelShifted(r: i32, g: i32, b: i32) i32 {
    return std.math.clamp((-11059 * r - 21709 * g + 32768 * b + 32768) >> 16, -128, 127);
}

inline fn rgbToCrLevelShifted(r: i32, g: i32, b: i32) i32 {
    return std.math.clamp((32768 * r - 27439 * g - 5329 * b + 32768) >> 16, -128, 127);
}

const PixelSource = union(enum) {
    rgb: struct { data: []const u8, width: usize, height: usize },
    bayer8: struct {
        raw8: []const u8,
        width: usize,
        height: usize,
        pattern: BayerPattern,
        awb: AwbGains,
        enable_awb: bool,
        ccm: [9]i16,
        use_ccm: bool,
        enable_gamma: bool,
    },

    inline fn sample(self: PixelSource, x: usize, y: usize) [3]u8 {
        switch (self) {
            .rgb => |s| {
                const off = (@min(y, s.height - 1) * s.width + @min(x, s.width - 1)) * 3;
                return .{ s.data[off], s.data[off + 1], s.data[off + 2] };
            },
            .bayer8 => |s| {
                const raw_rgb = demosaicPixel(u8, s.raw8, s.width, s.height, @min(x, s.width - 1), @min(y, s.height - 1), s.pattern);
                return applyIspPixel(raw_rgb, s.awb, s.enable_awb, s.ccm, s.use_ccm, s.enable_gamma);
            },
        }
    }
};

fn encodePixelSourceToJpeg(
    src: PixelSource,
    width: usize,
    height: usize,
    quality: u8,
    subsampling: ChromaSubsampling,
    out_buf: []u8,
) JpegError!usize {
    const q_luma = scaleQuantTable(std_luma_qtable, quality);
    const q_chroma = scaleQuantTable(std_chroma_qtable, quality);

    var bw: BitWriter = .{ .out = out_buf };
    try writeJfifHeaders(&bw, @intCast(width), @intCast(height), subsampling, &q_luma, &q_chroma);

    var prev_dc_y: i32 = 0;
    var prev_dc_cb: i32 = 0;
    var prev_dc_cr: i32 = 0;

    if (subsampling == .yuv420) {
        var tile_r: [256]u8 = undefined;
        var tile_g: [256]u8 = undefined;
        var tile_b: [256]u8 = undefined;
        var block_y: [64]i32 = undefined;
        var block_cb: [64]i32 = undefined;
        var block_cr: [64]i32 = undefined;

        var mcu_y: usize = 0;
        while (mcu_y < height) : (mcu_y += 16) {
            var mcu_x: usize = 0;
            while (mcu_x < width) : (mcu_x += 16) {
                for (0..16) |dy| {
                    const row = dy * 16;
                    for (0..16) |dx| {
                        const p = src.sample(mcu_x + dx, mcu_y + dy);
                        tile_r[row + dx] = p[0];
                        tile_g[row + dx] = p[1];
                        tile_b[row + dx] = p[2];
                    }
                }

                // 4 luminance blocks in raster order: (0,0), (8,0), (0,8), (8,8).
                const sub_offsets = [_][2]usize{ .{ 0, 0 }, .{ 8, 0 }, .{ 0, 8 }, .{ 8, 8 } };
                for (sub_offsets) |off| {
                    for (0..8) |by| {
                        const src_row = (off[1] + by) * 16 + off[0];
                        const dst_row = by * 8;
                        for (0..8) |bx| {
                            const idx = src_row + bx;
                            block_y[dst_row + bx] = rgbToYLevelShifted(tile_r[idx], tile_g[idx], tile_b[idx]);
                        }
                    }
                    try encodeBlock(&bw, &block_y, &q_luma, &lut_dc_luma, &lut_ac_luma, &prev_dc_y);
                }

                // 1 subsampled Cb + 1 subsampled Cr block (2x2 box average).
                for (0..8) |cy| {
                    const r0 = (cy * 2) * 16;
                    const r1 = r0 + 16;
                    const dst_row = cy * 8;
                    for (0..8) |cx| {
                        const c0 = cx * 2;
                        const c1 = c0 + 1;
                        const r4: i32 = @as(i32, tile_r[r0 + c0]) + tile_r[r0 + c1] + tile_r[r1 + c0] + tile_r[r1 + c1];
                        const g4: i32 = @as(i32, tile_g[r0 + c0]) + tile_g[r0 + c1] + tile_g[r1 + c0] + tile_g[r1 + c1];
                        const b4: i32 = @as(i32, tile_b[r0 + c0]) + tile_b[r0 + c1] + tile_b[r1 + c0] + tile_b[r1 + c1];
                        block_cb[dst_row + cx] = std.math.clamp((-11059 * r4 - 21709 * g4 + 32768 * b4 + 131072) >> 18, -128, 127);
                        block_cr[dst_row + cx] = std.math.clamp((32768 * r4 - 27439 * g4 - 5329 * b4 + 131072) >> 18, -128, 127);
                    }
                }
                try encodeBlock(&bw, &block_cb, &q_chroma, &lut_dc_chroma, &lut_ac_chroma, &prev_dc_cb);
                try encodeBlock(&bw, &block_cr, &q_chroma, &lut_dc_chroma, &lut_ac_chroma, &prev_dc_cr);
            }
        }
    } else {
        var block_y: [64]i32 = undefined;
        var block_cb: [64]i32 = undefined;
        var block_cr: [64]i32 = undefined;

        var mcu_y: usize = 0;
        while (mcu_y < height) : (mcu_y += 8) {
            var mcu_x: usize = 0;
            while (mcu_x < width) : (mcu_x += 8) {
                for (0..8) |dy| {
                    const dst_row = dy * 8;
                    for (0..8) |dx| {
                        const p = src.sample(mcu_x + dx, mcu_y + dy);
                        block_y[dst_row + dx] = rgbToYLevelShifted(p[0], p[1], p[2]);
                        block_cb[dst_row + dx] = rgbToCbLevelShifted(p[0], p[1], p[2]);
                        block_cr[dst_row + dx] = rgbToCrLevelShifted(p[0], p[1], p[2]);
                    }
                }
                try encodeBlock(&bw, &block_y, &q_luma, &lut_dc_luma, &lut_ac_luma, &prev_dc_y);
                try encodeBlock(&bw, &block_cb, &q_chroma, &lut_dc_chroma, &lut_ac_chroma, &prev_dc_cb);
                try encodeBlock(&bw, &block_cr, &q_chroma, &lut_dc_chroma, &lut_ac_chroma, &prev_dc_cr);
            }
        }
    }

    try bw.flushBits();
    try bw.writeSliceRaw("\xFF\xD9");
    return bw.pos;
}

/// Encode tightly packed RGB888 to a baseline color JFIF JPEG (`SOF0`) using
/// the requested `ChromaSubsampling` (4:2:0 or 4:4:4).
pub fn encodeRgbToJpegWithSubsampling(
    rgb: []const u8,
    width: usize,
    height: usize,
    quality: u8,
    subsampling: ChromaSubsampling,
    out_buf: []u8,
) JpegError!usize {
    const rgb_bytes = try validateRgbBytes(width, height);
    if (rgb.len < rgb_bytes) return error.InputTooSmall;
    return encodePixelSourceToJpeg(
        .{ .rgb = .{ .data = rgb, .width = width, .height = height } },
        width,
        height,
        quality,
        subsampling,
        out_buf,
    );
}

/// Encode tightly packed RGB888 to a baseline color JFIF JPEG (`SOF0`, YCbCr 4:2:0).
/// `quality` is clamped safely to `1..100`.
pub fn encodeRgbToJpeg(
    rgb: []const u8,
    width: usize,
    height: usize,
    quality: u8,
    out_buf: []u8,
) JpegError!usize {
    return encodeRgbToJpegWithSubsampling(rgb, width, height, quality, .yuv420, out_buf);
}

/// Streaming zero-heap Bayer RAW8 -> ISP (AWB + Q10 CCM + sRGB gamma) ->
/// baseline color JFIF JPEG (`SOF0`) encoder. Uses ~2 KB of stack regardless
/// of frame resolution.
pub fn demosaicAndEncodeJpeg(
    raw8: []const u8,
    width: usize,
    height: usize,
    isp: IspConfig,
    quality: u8,
    out_buf: []u8,
) JpegError!usize {
    const px = try validatePixelCount(width, height);
    if (raw8.len < px) return error.InputTooSmall;

    const awb = if (isp.enable_awb)
        try computeGrayWorldAwbBayer8(raw8, width, height, isp.pattern)
    else
        AwbGains{};
    const use_ccm = !isIdentityCcm(isp.ccm_q10);

    return encodePixelSourceToJpeg(
        .{ .bayer8 = .{
            .raw8 = raw8,
            .width = width,
            .height = height,
            .pattern = isp.pattern,
            .awb = awb,
            .enable_awb = isp.enable_awb,
            .ccm = isp.ccm_q10,
            .use_ccm = use_ccm,
            .enable_gamma = isp.enable_gamma,
        } },
        width,
        height,
        quality,
        isp.subsampling,
        out_buf,
    );
}

test "sRGB gamma LUT endpoints, monotonicity, and midtone accuracy" {
    try std.testing.expectEqual(@as(u8, 0), srgb_gamma_lut[0]);
    try std.testing.expectEqual(@as(u8, 255), srgb_gamma_lut[255]);
    try std.testing.expect(srgb_gamma_lut[128] >= 184 and srgb_gamma_lut[128] <= 190);
    for (1..256) |i| {
        try std.testing.expect(srgb_gamma_lut[i] >= srgb_gamma_lut[i - 1]);
    }
}

fn fillSolidBayer8(
    pattern: BayerPattern,
    width: usize,
    height: usize,
    r: u8,
    g: u8,
    b: u8,
    out: []u8,
) void {
    for (0..height) |y| {
        for (0..width) |x| {
            out[y * width + x] = switch (bayerSiteAt(pattern, x, y)) {
                .r => r,
                .gr, .gb => g,
                .b => b,
            };
        }
    }
}

fn findMarker(jpeg: []const u8, marker_lo: u8) ?usize {
    var i: usize = 2;
    while (i + 1 < jpeg.len) {
        if (jpeg[i] != 0xFF) return null;
        const m = jpeg[i + 1];
        if (m == marker_lo) return i;
        if (m == 0xD9 or m == 0xDA) return null;
        if (i + 3 >= jpeg.len) return null;
        const seg_len: usize = (@as(usize, jpeg[i + 2]) << 8) | jpeg[i + 3];
        if (seg_len < 2) return null;
        i += 2 + seg_len;
    }
    return null;
}

test "Bayer RAW8 and RAW10 demosaic separate pure R/G/B across all 4 patterns" {
    const w: usize = 8;
    const h: usize = 8;
    var raw8: [w * h]u8 = undefined;
    var raw10: [w * h]u16 = undefined;
    var rgb: [w * h * 3]u8 = undefined;

    const patterns = [_]BayerPattern{ .rggb, .bggr, .grbg, .gbrg };
    const primaries = [_][3]u8{
        .{ 240, 0, 0 },
        .{ 0, 220, 0 },
        .{ 0, 0, 200 },
        .{ 180, 120, 60 },
    };

    for (patterns) |pat| {
        for (primaries) |col| {
            fillSolidBayer8(pat, w, h, col[0], col[1], col[2], &raw8);
            try demosaicBayer8ToRgb(&raw8, w, h, pat, &rgb);
            for (0..w * h) |i| {
                try std.testing.expectEqual(col[0], rgb[i * 3]);
                try std.testing.expectEqual(col[1], rgb[i * 3 + 1]);
                try std.testing.expectEqual(col[2], rgb[i * 3 + 2]);
            }

            for (0..w * h) |i| raw10[i] = @as(u16, raw8[i]) << 2;
            try demosaicBayer10ToRgb(&raw10, w, h, pat, &rgb);
            for (0..w * h) |i| {
                try std.testing.expectEqual(col[0], rgb[i * 3]);
                try std.testing.expectEqual(col[1], rgb[i * 3 + 1]);
                try std.testing.expectEqual(col[2], rgb[i * 3 + 2]);
            }
        }
    }

    // Out-of-range RAW10 values > 1023 clamp cleanly to 255 without panicking.
    @memset(&raw10, 0xFFFF);
    try demosaicBayer10ToRgb(&raw10, w, h, .rggb, &rgb);
    for (rgb) |v| try std.testing.expectEqual(@as(u8, 255), v);
}

test "Gray-World AWB clamps extreme tint gains strictly to 0.5x..2.0x and CCM preserves neutral gray" {
    const w: usize = 8;
    const h: usize = 8;
    var raw8: [w * h]u8 = undefined;

    fillSolidBayer8(.rggb, w, h, 240, 20, 10, &raw8);
    const extreme = try computeGrayWorldAwbBayer8(&raw8, w, h, .rggb);
    try std.testing.expectEqual(AwbGains.min_q10, extreme.r_q10);
    try std.testing.expectEqual(AwbGains.max_q10, extreme.b_q10);
    try std.testing.expect(extreme.g_q10 >= AwbGains.min_q10 and extreme.g_q10 <= AwbGains.max_q10);

    fillSolidBayer8(.rggb, w, h, 128, 128, 128, &raw8);
    const neutral = try computeGrayWorldAwbBayer8(&raw8, w, h, .rggb);
    try std.testing.expectEqual(AwbGains.unity_q10, neutral.r_q10);
    try std.testing.expectEqual(AwbGains.unity_q10, neutral.g_q10);
    try std.testing.expectEqual(AwbGains.unity_q10, neutral.b_q10);

    @memset(&raw8, 0);
    const black = try computeGrayWorldAwbBayer8(&raw8, w, h, .rggb);
    try std.testing.expectEqual(AwbGains.unity_q10, black.r_q10);

    var gray_rgb = [_]u8{ 120, 120, 120, 200, 200, 200 };
    try applyIspInPlace(&gray_rgb, 2, 1, .{
        .enable_awb = true,
        .ccm_q10 = ccm_srgb_default_q10,
        .enable_gamma = false,
    });
    try std.testing.expectEqualSlices(u8, &.{ 120, 120, 120, 200, 200, 200 }, &gray_rgb);
}

test "BT.601 integer rgbToLumaGray8 matches exact weights" {
    const rgb = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0 };
    var gray: [5]u8 = undefined;
    try rgbToLumaGray8(&rgb, 5, 1, &gray);
    try std.testing.expectEqual(@as(u8, (77 * 255) >> 8), gray[0]);
    try std.testing.expectEqual(@as(u8, (150 * 255) >> 8), gray[1]);
    try std.testing.expectEqual(@as(u8, (29 * 255) >> 8), gray[2]);
    try std.testing.expectEqual(@as(u8, 255), gray[3]);
    try std.testing.expectEqual(@as(u8, 0), gray[4]);
}

test "LLM integer fdct8x8 matches exact constant block response" {
    var block: [64]i32 = @splat(100);
    fdct8x8(&block);
    try std.testing.expectEqual(@as(i32, 6400), block[0]);
    for (1..64) |i| try std.testing.expectEqual(@as(i32, 0), block[i]);
}

test "encodeRgbToJpeg emits valid JFIF APP0, 3-component SOF0, DHT, SOS, EOI and handles bounds" {
    const w: usize = 32;
    const h: usize = 24;
    var rgb: [w * h * 3]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 3;
            const bar = x / 8;
            rgb[off] = if (bar == 0 or bar == 3) 235 else 20;
            rgb[off + 1] = if (bar == 1 or bar == 3) 235 else 20;
            rgb[off + 2] = if (bar == 2 or bar == 3) 235 else 20;
        }
    }

    var out: [8192]u8 = undefined;
    const n420 = try encodeRgbToJpeg(&rgb, w, h, 85, &out);
    try std.testing.expect(n420 > 600 and n420 <= estimateJpegBytes(w, h, 85));
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD8, 0xFF, 0xE0 }, out[0..4]);
    try std.testing.expectEqualSlices(u8, "JFIF\x00", out[6..11]);
    try std.testing.expectEqual(@as(u8, 1), out[11]);
    try std.testing.expectEqual(@as(u8, 1), out[12]);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD9 }, out[n420 - 2 .. n420]);

    const sof_pos = findMarker(out[0..n420], 0xC0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 8), out[sof_pos + 4]);
    try std.testing.expectEqual(@as(u16, h), (@as(u16, out[sof_pos + 5]) << 8) | out[sof_pos + 6]);
    try std.testing.expectEqual(@as(u16, w), (@as(u16, out[sof_pos + 7]) << 8) | out[sof_pos + 8]);
    try std.testing.expectEqual(@as(u8, 3), out[sof_pos + 9]);
    try std.testing.expectEqual(@as(u8, 0x22), out[sof_pos + 11]);
    try std.testing.expectEqual(@as(u8, 0x11), out[sof_pos + 14]);
    try std.testing.expectEqual(@as(u8, 0x11), out[sof_pos + 17]);

    const n444 = try encodeRgbToJpegWithSubsampling(&rgb, w, h, 85, .yuv444, &out);
    const sof444 = findMarker(out[0..n444], 0xC0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0x11), out[sof444 + 11]);

    // 1x1 degenerate image encodes cleanly without panics.
    const one_px = [_]u8{ 200, 100, 50 };
    const n1 = try encodeRgbToJpeg(&one_px, 1, 1, 80, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD9 }, out[n1 - 2 .. n1]);

    // Bounds & overflow safety.
    try std.testing.expectEqual(@as(usize, 0), estimateJpegBytes(0, 10, 80));
    try std.testing.expectEqual(@as(usize, 0), estimateJpegBytes(max_jpeg_dim + 1, 10, 80));
    try std.testing.expectError(error.BufferTooSmall, encodeRgbToJpeg(&rgb, w, h, 85, out[0..10]));
    try std.testing.expectError(error.BufferTooSmall, encodeRgbToJpeg(&rgb, w, h, 85, out[0 .. n420 - 1]));
    try std.testing.expectError(error.InvalidDimensions, encodeRgbToJpeg(&rgb, 0, h, 85, &out));
    try std.testing.expectError(error.InvalidDimensions, encodeRgbToJpeg(&rgb, w, 0, 85, &out));
    try std.testing.expectError(error.InvalidDimensions, encodeRgbToJpeg(&rgb, max_jpeg_dim + 1, 1, 85, &out));
    try std.testing.expectError(error.InputTooSmall, encodeRgbToJpeg(rgb[0..10], w, h, 85, &out));
}

test "demosaicAndEncodeJpeg handles odd non-MCU dimensions, AWB, CCM, and quality extremes" {
    const w: usize = 19;
    const h: usize = 13;
    var raw8: [w * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            raw8[y * w + x] = switch (bayerSiteAt(.rggb, x, y)) {
                .r => if (x < 9) 220 else 40,
                .gr, .gb => if (y < 6) 200 else 60,
                .b => if (x >= 9 and y >= 6) 230 else 30,
            };
        }
    }

    var out_lo: [4096]u8 = undefined;
    var out_hi: [4096]u8 = undefined;
    const isp: IspConfig = .{
        .pattern = .rggb,
        .enable_awb = true,
        .ccm_q10 = ccm_srgb_default_q10,
        .enable_gamma = true,
        .subsampling = .yuv420,
    };
    const n_lo = try demosaicAndEncodeJpeg(&raw8, w, h, isp, 0, &out_lo);
    const n_hi = try demosaicAndEncodeJpeg(&raw8, w, h, isp, 255, &out_hi);
    try std.testing.expect(n_lo > 500 and n_hi > n_lo);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD9 }, out_lo[n_lo - 2 .. n_lo]);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xD9 }, out_hi[n_hi - 2 .. n_hi]);
}
