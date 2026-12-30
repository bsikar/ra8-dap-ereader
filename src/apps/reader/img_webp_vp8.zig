//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming Lossy WebP (`VP8 `) keyframe luma decoder (RFC 6386).
//! Decodes boolean arithmetic partitions, segmentation/quantization tables,
//! 16x16 and 4x4 intra prediction modes, inverse Walsh-Hadamard (Y2) and
//! 4x4 IDCT (Y) one 16-pixel macroblock row at a time straight into
//! `StreamingViewportSink` or `Gray8Image` without whole-image SDRAM buffers.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");
const scaler = @import("img_stream_scaler.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;
pub const Gray8Image = cbz_decoder.Gray8Image;

const BoolDecoder = struct {
    src: []const u8,
    pos: usize = 0,
    range: u32 = 255,
    value: u32 = 0,
    bit_count: u8 = 0,

    noinline fn init(src: []const u8) DecodeError!BoolDecoder {
        if (src.len < 2) return error.TruncatedInput;
        return .{
            .src = src,
            .pos = 2,
            .range = 255,
            .value = (@as(u32, src[0]) << 8) | @as(u32, src[1]),
            .bit_count = 0,
        };
    }

    noinline fn readBool(self: *BoolDecoder, prob: u8) u1 {
        const split: u32 = 1 + (((self.range - 1) * @as(u32, prob)) >> 8);
        const bigsplit: u32 = split << 8;
        var out_bit: u1 = 0;
        if (self.value >= bigsplit) {
            self.range -= split;
            self.value -= bigsplit;
            out_bit = 1;
        } else {
            self.range = split;
        }
        while (self.range < 128) {
            self.range <<= 1;
            self.value <<= 1;
            self.bit_count += 1;
            if (self.bit_count == 8) {
                self.bit_count = 0;
                if (self.pos < self.src.len) {
                    self.value |= self.src[self.pos];
                    self.pos += 1;
                }
            }
        }
        return out_bit;
    }

    noinline fn bit(self: *BoolDecoder) u1 {
        return self.readBool(128);
    }

    noinline fn readLiteral(self: *BoolDecoder, n: u5) u32 {
        var v: u32 = 0;
        var i: u5 = 0;
        while (i < n) : (i += 1) v = (v << 1) | @as(u32, self.bit());
        return v;
    }

    noinline fn readSigned(self: *BoolDecoder, n: u5) i32 {
        const mag: i32 = @intCast(self.readLiteral(n));
        return if (self.bit() == 1) -mag else mag;
    }

    noinline fn readOptSigned(self: *BoolDecoder, n: u5) i32 {
        return if (self.bit() == 1) self.readSigned(n) else 0;
    }

    noinline fn readTree(self: *BoolDecoder, tree: []const i8, probs: []const u8) u8 {
        var i: i8 = 0;
        while (true) {
            const p = probs[@intCast(i >> 1)];
            i = tree[@intCast(i + @as(i8, self.readBool(p)))];
            if (i <= 0) return @intCast(-i);
        }
    }
};

// RFC 6386 quantization lookup tables.

const zigzag4x4 = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
const coeff_bands = [16]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7 };

// RFC 6386 Sec. 11 & Sec. 13 trees and probabilities.
const seg_tree = [6]i8{ 2, 4, 0, -1, -2, -3 };
const kf_ymode_tree = [8]i8{ -4, 2, 4, 6, 0, -1, -2, -3 }; // B_PRED=4, DC=0, V=1, H=2, TM=3
const kf_ymode_probs = [4]u8{ 145, 156, 163, 128 };
const kf_uv_mode_tree = [6]i8{ 0, 2, -1, 4, -2, -3 };
const kf_uv_mode_probs = [3]u8{ 142, 114, 183 };
const bmode_tree = [18]i8{ 0, 2, -1, 4, -2, 6, 8, 12, -3, 10, -4, -5, -6, 14, -7, 16, -8, -9 };

const pcat_probs = [_]u8{
    159, 165, 145, 173, 148, 140, 176, 155, 140, 135, 180, 157, 141, 134, 130,
    254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129,
};
const pcat_meta = [6][3]u8{
    .{ 0, 1, 5 }, .{ 1, 2, 7 }, .{ 3, 3, 11 }, .{ 6, 4, 19 }, .{ 10, 5, 35 }, .{ 15, 11, 67 },
};

const zip_reader = @import("zip_reader.zig");
const vp8_tables_deflate = [_]u8{
    173, 147, 9,   84,  19,  119, 26,  192, 59,  8,   104, 34,  22,  2,   132, 192,
    136, 18,  3,   9,   137, 33,  68,  77,  185, 68,  32,  86,  132, 70,  22,  11,
    172, 83,  144, 174, 203, 150, 35,  186, 118, 21,  4,   60,  120, 178, 188, 241,
    86,  186, 168, 165, 106, 89,  120, 110, 169, 84,  108, 137, 21,  42,  74,  16,
    17,  65,  16,  11,  150, 86,  138, 241, 224, 144, 67,  86,  217, 200, 202, 37,
    71,  142, 201, 127, 195, 196, 204, 196, 150, 174, 237, 190, 253, 242, 230, 205,
    111, 190, 124, 247, 247, 255, 163, 232, 107, 4,   59,  172, 3,   253, 29,  56,
    94,  219, 51,  10,  30,  43,  192, 244, 199, 230, 172, 199, 218, 123, 173, 0,
    232, 17,  138, 159, 2,   131, 125, 56,  94,  62,  240, 92,  215, 165, 4,   249,
    122, 92,  123, 176, 121, 178, 241, 18,  110, 11,  93,  81,  129, 49,  128, 71,
    168, 60,  53,  9,   6,   123, 112, 12,  223, 250, 0,   12,  62,  193, 17,  74,
    210, 128, 17,  131, 65,  201, 71,  35,  218, 65,  67,  92,  118, 122, 195, 88,
    63,  48,  164, 248, 78,  7,   198, 13,  6,   63,  20,  170, 193, 115, 67,  101,
    210, 141, 79,  65,  155, 204, 16,  33,  79,  11,  134, 13,  6,   223, 28,  26,
    3,   202, 94,  28,  35,  246, 180, 129, 27,  134, 108, 16,  4,   140, 13,  77,
    144, 8,   200, 54,  27,  93,  255, 221, 93,  119, 245, 76,  225, 199, 5,   129,
    251, 4,   141, 93,  231, 203, 58,  79,  107, 187, 160, 96,  97,  238, 157, 147,
    231, 186, 206, 128, 110, 20,  58,  57,  2,   186, 122, 240, 114, 42,  115, 148,
    216, 163, 78,  112, 75,  143, 145, 9,   151, 71,  203, 106, 84,  205, 122, 61,
    180, 103, 0,   187, 119, 115, 180, 65,  143, 9,   25,  63,  170, 155, 26,  65,
    179, 222, 128, 241, 126, 209, 104, 201, 213, 201, 31,  167, 13,  190, 157, 0,
    74,  67,  202, 45,  23,  71,  192, 211, 113, 60,  152, 199, 222, 38,  172, 165,
    214, 208, 230, 254, 33,  77,  71,  43,  56,  171, 199, 63,  30,  238, 213, 180,
    215, 224, 90,  135, 196, 11,  227, 85,  159, 227, 217, 160, 10,  21,  24,  120,
    134, 71,  200, 60,  54,  2,   30,  43,  113, 116, 13,  191, 172, 169, 107, 3,
    45,  211, 6,   167, 245, 243, 125, 138, 187, 101, 228, 60,  3,   189, 143, 113,
    20,  36,  84,  107, 234, 31,  130, 30,  124, 14,  26,  160, 48,  212, 112, 27,
    154, 2,   47,  7,   112, 4,   250, 6,   244, 24,  24,  163, 76,  105, 126, 184,
    3,   106, 245, 88,  58,  175, 103, 172, 238, 138, 170, 81,  111, 37,  161, 201,
    186, 62,  47,  31,  60,  7,   148, 40,  20,  55,  137, 221, 149, 227, 158, 67,
    177, 47,  212, 109, 134, 101, 21,  132, 215, 79,  85,  215, 27,  186, 112, 28,
    210, 180, 119, 224, 229, 52,  137, 58,  64,  67,  21,  30,  119, 181, 103, 205,
    80,  83,  59,  232, 159, 54,  184, 174, 49,  38,  238, 62,  171, 50,  150, 147,
    147, 73,  148, 3,   217, 16,  88,  227, 246, 4,   12,  26,  248, 36,  185, 55,
    168, 143, 192, 201, 90,  2,   135, 201, 125, 66,  7,   181, 198, 8,   138, 64,
    181, 17,  125, 54,  0,   244, 215, 74,  179, 163, 226, 89,  213, 245, 206, 194,
    225, 82,  144, 197, 169, 24,  248, 170, 178, 255, 2,   184, 138, 6,   120, 102,
    119, 124, 122, 113, 184, 4,   60,  64,  161, 148, 39,  234, 91,  215, 39,  63,
    211, 7,   47,  222, 210, 175, 109, 187, 15,  46,  232, 221, 220, 195, 207, 12,
    156, 191, 52,  126, 113, 122, 221, 111, 117, 78,  52,  222, 82,  117, 234, 49,
    115, 205, 245, 49,  121, 157, 186, 75,  143, 142, 161, 123, 59,  242, 75,  198,
    42,  166, 13,  42,  122, 85,  29,  195, 248, 90,  78,  158, 234, 211, 62,  104,
    1,   211, 135, 217, 249, 47,  37,  163, 242, 27,  186, 238, 105, 131, 200, 39,
    218, 239, 110, 227, 187, 216, 45,  109, 157, 172, 110, 0,   255, 210, 163, 125,
    220, 223, 199, 190, 248, 26,  220, 158, 110, 243, 209, 20,  120, 160, 192, 235,
    253, 178, 116, 66,  251, 172, 5,   239, 84,  152, 126, 31,  180, 221, 53,  236,
    34,  99,  16,  187, 123, 15,  199, 156, 117, 10,  109, 83,  51,  126, 33,  23,
    71,  20,  14,  159, 185, 98,  56,  48,  228, 80,  95,  144, 248, 220, 228, 138,
    188, 78,  202, 38,  8,   236, 30,  209, 26,  81,  133, 97,  132, 250, 5,   161,
    85,  234, 116, 70,  196, 76,  66,  76,  16,  218, 33,  140, 64,  29,  32,  16,
    76,  17,  168, 49,  209, 154, 8,   233, 166, 209, 205, 24,  65,  135, 25,  63,
    212, 164, 94,  7,   126, 189, 60,  36,  177, 87,  59,  130, 189, 116, 86,  170,
    71,  212, 216, 203, 236, 100, 180, 110, 178, 134, 231, 24,  201, 100, 23,  170,
    153, 51,  147, 51,  153, 252, 5,   3,   66,  173, 157, 185, 202, 153, 231, 107,
    106, 64,  232, 213, 38,  202, 223, 48,  135, 42,  13,  225, 168, 212, 188, 48,
    122, 106, 52,  99,  152, 113, 172, 100, 145, 131, 38,  107, 193, 200, 65,  152,
    108, 72,  55,  99,  106, 221, 12,  253, 252, 66,  145, 191, 165, 244, 255, 171,
    76,  145, 168, 214, 105, 117, 196, 138, 85,  196, 128, 201, 27,  48,  65,  162,
    86,  71,  30,  80,  157, 150, 60,  25,  164, 151, 73,  207, 26,  130, 198, 73,
    196, 200, 161, 234, 167, 74,  196, 197, 102, 156, 20,  121, 76,  84,  166, 106,
    221, 12,  103, 78,  253, 186, 142, 103, 30,  245, 211, 93,  75,  214, 167, 109,
    219, 149, 151, 146, 87,  46,  206, 42,  217, 225, 25,  18,  87,  186, 250, 88,
    4,   18,  245, 78,  193, 70,  223, 229, 84,  89,  251, 53,  218, 188, 188, 227,
    161, 84,  142, 76,  113, 156, 5,   167, 194, 180, 34,  143, 122, 58,  245, 235,
    12,  199, 136, 122, 56,  208, 67,  140, 148, 120, 250, 216, 29,  46,  92,  244,
    125, 104, 144, 253, 156, 212, 212, 59,  86,  148, 190, 72,  238, 220, 63,  85,
    172, 91,  96,  227, 118, 80,  190, 254, 72,  124, 210, 230, 179, 39,  222, 185,
    154, 184, 247, 116, 50,  51,  44,  226, 109, 233, 185, 132, 53,  129, 92,  37,
    202, 243, 162, 92,  28,  201, 129, 231, 124, 184, 233, 93,  171, 249, 15,  65,
    52,  109, 246, 26,  62,  156, 43,  41,  94,  202, 56,  189, 146, 243, 231, 66,
    209, 91,  46,  105, 104, 116, 112, 168, 71,  170, 200, 186, 138, 33,  228, 189,
    185, 181, 66,  78,  167, 221, 120, 91,  224, 36,  189, 121, 141, 97,  235, 16,
    19,  243, 201, 169, 197, 158, 130, 134, 22,  254, 7,   242, 237, 8,   199, 181,
    60,  192, 221, 235, 219, 104, 152, 206, 31,  144, 249, 178, 68,  155, 82,  165,
    11,  54,  132, 127, 232, 205, 132, 69,  80,  36,  223, 197, 221, 25,  145, 45,
    63,  27,  27,  47,  102, 57,  164, 127, 207, 96,  241, 139, 37,  193, 78,  155,
    29,  196, 50,  183, 222, 84,  150, 29,  93,  186, 191, 218, 230, 119, 153, 129,
    182, 107, 227, 16,  191, 101, 75,  68,  117, 73,  174, 159, 221, 79,  94,  239,
    153, 188, 226, 132, 203, 249, 142, 126, 186, 109, 114, 202, 182, 112, 164, 28,
    112, 118, 165, 114, 23,  67,  13,  227, 173, 84,  167, 45,  137, 17,  115, 248,
    249, 144, 8,   14,  141, 225, 47,  248, 91,  177, 130, 205, 207, 15,  8,   90,
    88,  176, 74,  16,  12,  181, 30,  93,  187, 214, 6,   160, 172, 155, 50,  30,
    215, 66,  218, 38,  55,  135, 186, 68,  203, 104, 95,  182, 214, 50,  156, 162,
    254, 26,  191, 56,  102, 19,  178, 189, 52,  42,  110, 157, 215, 122, 52,  113,
    91,  146, 32,  236, 221, 221, 66,  17,  26,  41,  131, 252, 104, 22,  161, 82,
    63,  47,  222, 210, 52,  186, 25,  85,  10,  138, 25,  150, 156, 69,  243, 50,
    252, 36,  48,  132, 240, 168, 171, 178, 195, 183, 198, 10,  83,  147, 22,  216,
    80,  17,  52,  169, 1,   246, 179, 165, 74,  165, 10,  150, 61,  127, 187, 189,
    181, 91,  17,  26,  12,  193, 217, 46,  110, 178, 249, 197, 28,  143, 127, 174,
    138, 94,  254, 85,  84,  26,  236, 95,  30,  228, 31,  123, 201, 191, 120, 131,
    36,  159, 203, 165, 167, 31,  107, 101, 185, 151, 250, 121, 58,  56,  162, 144,
    55,  141, 45,  180, 182, 145, 179, 186, 151, 10,  228, 158, 180, 69,  114, 203,
    120, 107, 166, 124, 37,  83,  146, 230, 140, 50,  208, 22,  238, 44,  74,  154,
    168, 214, 214, 178, 59,  154, 77,  73,  243, 15,  23,  211, 133, 155, 124, 60,
    218, 41,  222, 94,  123, 251, 196, 177, 33,  45,  92,  30,  3,   246, 243, 246,
    75,  169, 180, 224, 113, 138, 21,  11,  89,  240, 129, 188, 116, 42,  243, 96,
    24,  211, 74,  84,  11,  10,  249, 34,  119, 59,  175, 46,  56,  149, 41,  1,
    46,  148, 149, 74,  51,  107, 104, 135, 36,  198, 197, 117, 149, 20,  241, 169,
    66,  124, 233, 140, 100, 255, 22,  1,   187, 214, 135, 19,  146, 41,  145, 66,
    172, 120, 105, 64,  40,  155, 229, 229, 50,  86,  187, 122, 69,  40,  71,  178,
    211, 249, 17,  59,  88,  128, 178, 32,  225, 220, 113, 89,  32,  205, 46,  36,
    23,  241, 9,   12,  9,   179, 166, 80,  196, 160, 114, 167, 13,  155, 207, 206,
    79,  44,  66,  10,  161, 32,  202, 31,  14,  59,  139, 153, 77,  200, 123, 150,
    206, 22,  98,  224, 52,  5,   249, 206, 161, 237, 63,  2,   124, 210, 209, 229,
    214, 246, 81,  135, 252, 224, 12,  238, 23,  203, 92,  142, 228, 31,  112, 114,
    109, 23,  109, 244, 216, 183, 111, 183, 139, 229, 63,  222, 227, 138, 15,  157,
    232, 17,  200, 81,  7,   152, 182, 111, 56,  255, 77,  168, 245, 247, 86,  243,
    188, 107, 65,  176, 208, 89,  96,  67,  127, 95,  252, 104, 54,  116, 211, 151,
    238, 94,  176, 34,  155, 33,  85,  32,  48,  130, 160, 40,  51,  87,  102, 59,
    119, 118, 208, 113, 153, 185, 249, 132, 235, 124, 106, 238, 5,   153, 21,  140,
    214, 68,  184, 38,  92,  138, 200, 242, 22,  32,  89,  194, 232, 50,  17,  207,
    158, 153, 20,  134, 126, 180, 35,  55,  29,  69,  124, 121, 214, 101, 131, 8,
    155, 18,  152, 235, 102, 183, 80,  182, 237, 131, 249, 118, 161, 11,  105, 59,
    119, 0,   154, 109, 118, 18,  103, 69,  182, 79,  8,   31,  62,  154, 45,  8,
    8,   236, 128, 34,  171, 197, 76,  158, 253, 246, 79,  143, 218, 211, 139, 82,
    236, 172, 2,   234, 209, 37,  230, 142, 230, 16,  46,  111, 64,  228, 251, 141,
    151, 63,  66,  249, 138, 197, 79,  212, 63,  151, 87,  255, 54,  51,  51,  211,
    63,  248, 27,  23,  115, 35,  152, 205, 50,  155, 165, 23,  115, 232, 127, 18,
    179, 255, 38,  179, 126, 46,  230, 175, 136, 133, 133, 165, 254, 193, 229, 63,
};
const Vp8Tables = struct {
    probs: [4][8][3][11]u8,
    upd: [4][8][3][11]u8,
    kf_bmode: [10][10][9]u8,
    dc_q_delta: [128]u8,
    ac_q_delta: [128]u8,
};

const QuantFactors = struct {
    y_dc: i16 = 4,
    y_ac: i16 = 4,
    y2_dc: i16 = 8,
    y2_ac: i16 = 8,
};

noinline fn lookupQ(deltas: *const [128]u8, qi: i32) i16 {
    const idx: usize = @intCast(std.math.clamp(qi, 0, 127));
    var sum: i16 = 0;
    for (0..idx + 1) |i| sum += deltas[i];
    return sum;
}

noinline fn computeQuant(tbl: *const Vp8Tables, base_qi: i32, y_dc_d: i32, y2_dc_d: i32, y2_ac_d: i32) QuantFactors {
    const raw_y2_ac = @divTrunc(@as(i32, lookupQ(&tbl.ac_q_delta, base_qi + y2_ac_d)) * 155, 100);
    return .{
        .y_dc = lookupQ(&tbl.dc_q_delta, base_qi + y_dc_d),
        .y_ac = lookupQ(&tbl.ac_q_delta, base_qi),
        .y2_dc = lookupQ(&tbl.dc_q_delta, base_qi + y2_dc_d) * 2,
        .y2_ac = @intCast(@max(raw_y2_ac, 8)),
    };
}

fn readExtraCat(bd: *BoolDecoder, cat: usize) i32 {
    const m = pcat_meta[cat];
    var v: i32 = 0;
    for (pcat_probs[m[0] .. m[0] + m[1]]) |p| v = (v << 1) | @as(i32, bd.readBool(p));
    return @as(i32, m[2]) + v;
}

noinline fn decodeTokenBlock(
    bd: *BoolDecoder,
    probs: *const [4][8][3][11]u8,
    plane: usize,
    start_idx: usize,
    anz_p: *u8,
    lnz_p: *u8,
    dc_q: i16,
    ac_q: i16,
    out: ?*[16]i32,
) bool {
    if (out) |o| @memset(o, 0);
    var ctx: usize = anz_p.* + lnz_p.*;
    var has_nz = false;
    var idx: usize = start_idx;
    var skip_eob = false;

    while (idx < 16) : (idx += 1) {
        const p = &probs[plane][coeff_bands[idx]][ctx];
        if (!skip_eob) {
            if (bd.readBool(p[0]) == 0) break; // EOB
        }
        skip_eob = false;
        if (bd.readBool(p[1]) == 0) {
            ctx = 0;
            skip_eob = true;
            continue;
        }
        has_nz = true;
        var val: i32 = 1;
        if (bd.readBool(p[2]) == 0) {
            val = 1;
            ctx = 1;
        } else {
            ctx = 2;
            if (bd.readBool(p[3]) == 0) {
                if (bd.readBool(p[4]) == 0) {
                    val = 2;
                } else {
                    val = 3 + @as(i32, bd.readBool(p[5]));
                }
            } else {
                const cat: usize = if (bd.readBool(p[6]) == 0)
                    bd.readBool(p[7])
                else if (bd.readBool(p[8]) == 0)
                    @as(usize, 2) + bd.readBool(p[9])
                else
                    @as(usize, 4) + bd.readBool(p[10]);
                val = readExtraCat(bd, cat);
            }
        }
        if (bd.bit() == 1) val = -val;
        if (out) |o| {
            const q: i32 = if (idx == 0) dc_q else ac_q;
            o[zigzag4x4[idx]] = val * q;
        }
    }
    anz_p.* = @intFromBool(has_nz);
    lnz_p.* = @intFromBool(has_nz);
    return has_nz;
}

noinline fn iwht4x4(input: *const [16]i32, out: *[16]i32) void {
    var tmp: [16]i32 = undefined;
    for (0..2) |pass| {
        for (0..4) |i| {
            const x0 = if (pass == 0) input[i] else tmp[i * 4];
            const x1 = if (pass == 0) input[4 + i] else tmp[i * 4 + 1];
            const x2 = if (pass == 0) input[8 + i] else tmp[i * 4 + 2];
            const x3 = if (pass == 0) input[12 + i] else tmp[i * 4 + 3];
            const a1 = x0 + x3;
            const b1 = x1 + x2;
            const c1 = x1 - x2;
            const d1 = x0 - x3;
            const v = [4]i32{ a1 + b1, c1 + d1, a1 - b1, d1 - c1 };
            for (0..4) |k| {
                if (pass == 0) tmp[k * 4 + i] = v[k] else out[i * 4 + k] = (v[k] + 3) >> 3;
            }
        }
    }
}

noinline fn idct4x4Add(in_c: *const [16]i32, dst: []u8, stride: usize) void {
    var tmp: [16]i32 = undefined;
    for (0..2) |pass| {
        for (0..4) |i| {
            const x0 = if (pass == 0) in_c[i * 4] else tmp[i];
            const x1 = if (pass == 0) in_c[i * 4 + 1] else tmp[4 + i];
            const x2 = if (pass == 0) in_c[i * 4 + 2] else tmp[8 + i];
            const x3 = if (pass == 0) in_c[i * 4 + 3] else tmp[12 + i];
            const a1 = x0 + x2;
            const b1 = x0 - x2;
            const c_v = ((x1 * 35468) >> 16) - (x3 + ((x3 * 20091) >> 16));
            const d_v = (x1 + ((x1 * 20091) >> 16)) + ((x3 * 35468) >> 16);
            const v = [4]i32{ a1 + d_v, b1 + c_v, b1 - c_v, a1 - d_v };
            for (0..4) |k| {
                if (pass == 0) {
                    tmp[i * 4 + k] = v[k];
                } else {
                    dst[k * stride + i] = @intCast(std.math.clamp(@as(i32, dst[k * stride + i]) + ((v[k] + 4) >> 3), 0, 255));
                }
            }
        }
    }
}

noinline fn predict16x16(mode: u8, mb_x: usize, mb_y: usize, above: []const u8, left: *const [16]u8, top_left: u8, dst: []u8, stride: usize) void {
    switch (mode) {
        0 => { // DC_PRED
            var sum: u32 = 0;
            const sh: u4 = @as(u4, @intFromBool(mb_y > 0)) + @intFromBool(mb_x > 0);
            for (0..16) |i| {
                if (mb_y > 0) sum += above[i];
                if (mb_x > 0) sum += left[i];
            }
            const dc: u8 = if (sh == 0) 128 else if (sh == 1) @intCast((sum + 8) >> 4) else @intCast((sum + 16) >> 5);
            for (0..16) |y| @memset(dst[y * stride .. y * stride + 16], dc);
        },
        1 => { // V_PRED
            for (0..16) |y| @memcpy(dst[y * stride .. y * stride + 16], above[0..16]);
        },
        2 => { // H_PRED
            for (0..16) |y| @memset(dst[y * stride .. y * stride + 16], left[y]);
        },
        else => { // TM_PRED
            const tl: i32 = top_left;
            for (0..16) |y| {
                const lv: i32 = left[y];
                for (0..16) |x| {
                    dst[y * stride + x] = @intCast(std.math.clamp(lv + @as(i32, above[x]) - tl, 0, 255));
                }
            }
        },
    }
}

noinline fn avg2(a: u8, b: u8) u8 {
    return @intCast((@as(u16, a) + @as(u16, b) + 1) >> 1);
}

noinline fn avg3(a: u8, b: u8, c: u8) u8 {
    return @intCast((@as(u16, a) + @as(u16, b) * 2 + @as(u16, c) + 2) >> 2);
}

noinline fn predict4x4(mode: u8, a: *const [8]u8, l: *const [4]u8, tl: u8, dst: []u8, stride: usize) void {
    const e = [13]u8{ l[3], l[2], l[1], l[0], tl, a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7] };
    var dc: u8 = 0;
    if (mode == 0) {
        var sm: u32 = 4;
        for (0..4) |i| sm += @as(u32, a[i]) + @as(u32, l[i]);
        dc = @intCast(sm >> 3);
    }
    for (0..4) |y| {
        for (0..4) |x| {
            const v: u8 = switch (mode) {
                0 => dc,
                1 => @intCast(std.math.clamp(@as(i32, e[3 - y]) + @as(i32, e[5 + x]) - @as(i32, e[4]), 0, 255)),
                2 => avg3(e[4 + x], e[5 + x], e[6 + x]),
                3 => avg3(e[4 - y], e[3 - y], e[if (y == 3) 0 else 2 - y]),
                4 => avg3(e[5 + x + y], e[5 + @min(x + y + 1, 7)], e[5 + @min(x + y + 2, 7)]),
                5 => blk: {
                    const k = 3 + x - y;
                    break :blk avg3(e[k], e[k + 1], e[k + 2]);
                },
                6, 8 => blk: {
                    const is_hd = (mode == 8);
                    const z: i32 = @as(i32, @intCast(2 * (if (is_hd) y else x))) - @as(i32, @intCast(if (is_hd) x else y));
                    if (z >= 0) {
                        const h = z >> 1;
                        const idx: usize = @intCast(if (is_hd) @as(i32, 4) - h else @as(i32, 4) + h);
                        if ((z & 1) == 0) break :blk if (is_hd) avg2(e[idx - 1], e[idx]) else avg2(e[idx], e[idx + 1]);
                        break :blk if (is_hd) avg3(e[idx - 2], e[idx - 1], e[idx]) else avg3(e[idx], e[idx + 1], e[idx + 2]);
                    }
                    const idx: usize = @intCast(if (is_hd) @as(i32, 4) - z else @as(i32, 4) + z);
                    break :blk avg3(e[idx - 1], e[idx], e[idx + 1]);
                },
                7 => blk: {
                    const k = 5 + x + (y >> 1);
                    break :blk if ((y & 1) == 0) avg2(e[k], e[k + 1]) else avg3(e[k], e[k + 1], e[k + 2]);
                },
                else => blk: {
                    const z = x + 2 * y;
                    const li = 3 -| (z >> 1);
                    break :blk if (z >= 6) e[0] else if (z == 5) avg3(e[1], e[0], e[0]) else if ((z & 1) == 0) avg2(e[li], e[li - 1]) else avg3(e[li], e[li - 1], e[li - 2]);
                },
            };
            dst[y * stride + x] = v;
        }
    }
}

noinline fn renderBPredMb(mb_above: []const u8, left_y: *const [16]u8, mb_tl: u8, bmodes: *const [16]u8, y_nz: *const [16]bool, y_blocks: *const [16][16]i32, mb_dst: []u8, stride: usize) void {
    var cv: [17 * 21]u8 = undefined;
    cv[0] = mb_tl;
    @memcpy(cv[1..21], mb_above[0..20]);
    for (0..16) |ry| {
        cv[(ry + 1) * 21] = left_y[ry];
        @memcpy(cv[(ry + 1) * 21 + 17 ..][0..4], mb_above[16..20]);
    }
    for (0..16) |bi| {
        const r0 = (bi >> 2) * 4;
        const c0 = (bi & 3) * 4;
        const sb_a: *const [8]u8 = @ptrCast(cv[r0 * 21 + c0 + 1 ..][0..8]);
        var sb_l: [4]u8 = undefined;
        for (0..4) |k| sb_l[k] = cv[(r0 + 1 + k) * 21 + c0];
        const sb_dst = cv[(r0 + 1) * 21 + c0 + 1 ..];
        predict4x4(bmodes[bi], sb_a, &sb_l, cv[r0 * 21 + c0], sb_dst, 21);
        if (y_nz[bi]) idct4x4Add(&y_blocks[bi], sb_dst, 21);
    }
    for (0..16) |ry| @memcpy(mb_dst[ry * stride ..][0..16], cv[(ry + 1) * 21 + 1 ..][0..16]);
}

noinline fn decodeVp8Core(payload: []const u8, work: []u8, sink_opt: ?*scaler.StreamingViewportSink, gray8_dst: ?[]u8) DecodeError!struct { w: u16, h: u16 } {
    if (payload.len < 10) return error.TruncatedInput;
    const tag: u32 = @as(u32, payload[0]) | (@as(u32, payload[1]) << 8) | (@as(u32, payload[2]) << 16);
    if ((tag & 1) != 0) return error.InvalidWebp;
    const first_part_len: usize = tag >> 5;
    if (payload[3] != 0x9D or payload[4] != 0x01 or payload[5] != 0x2A) return error.InvalidWebp;
    const width: u16 = std.mem.readInt(u16, payload[6..8], .little) & 0x3FFF;
    const height: u16 = std.mem.readInt(u16, payload[8..10], .little) & 0x3FFF;
    if (width == 0 or height == 0 or 10 + first_part_len > payload.len) return error.TruncatedInput;

    var hdr_bd = try BoolDecoder.init(payload[10 .. 10 + first_part_len]);
    _ = hdr_bd.readLiteral(2); // color_space, clamping_type

    // Segmentation header.
    var seg_enabled = false;
    var seg_abs = false;
    var seg_quant = [4]i32{ 0, 0, 0, 0 };
    var seg_probs = [3]u8{ 255, 255, 255 };
    if (hdr_bd.bit() == 1) {
        seg_enabled = true;
        const update_map = hdr_bd.bit() == 1;
        if (hdr_bd.bit() == 1) {
            seg_abs = hdr_bd.bit() == 1;
            for (0..4) |i| seg_quant[i] = hdr_bd.readOptSigned(7);
            for (0..4) |_| _ = hdr_bd.readOptSigned(6);
        }
        if (update_map) {
            for (0..3) |i| {
                if (hdr_bd.bit() == 1) seg_probs[i] = @intCast(hdr_bd.readLiteral(8));
            }
        }
    }

    // Loop filter header (skip).
    _ = hdr_bd.readLiteral(10);
    if (hdr_bd.bit() == 1 and hdr_bd.bit() == 1) {
        for (0..8) |_| _ = hdr_bd.readOptSigned(6);
    }

    // Token partitions.
    const log2_parts: u2 = @intCast(hdr_bd.readLiteral(2));
    const num_parts: usize = @as(usize, 1) << log2_parts;
    var tok_bds: [8]BoolDecoder = undefined;
    var part_off: usize = 10 + first_part_len + (num_parts - 1) * 3;
    if (part_off > payload.len) return error.TruncatedInput;
    for (0..num_parts) |pi| {
        const plen: usize = if (pi + 1 < num_parts) blk: {
            const p_hdr = 10 + first_part_len + pi * 3;
            break :blk @as(usize, payload[p_hdr]) | (@as(usize, payload[p_hdr + 1]) << 8) | (@as(usize, payload[p_hdr + 2]) << 16);
        } else payload.len - part_off;
        if (part_off + plen > payload.len) return error.TruncatedInput;
        tok_bds[pi] = try BoolDecoder.init(payload[part_off .. part_off + plen]);
        part_off += plen;
    }

    if (work.len < @sizeOf(Vp8Tables)) return error.BufferTooSmall;
    const tbl_bytes = work[0..@sizeOf(Vp8Tables)];
    _ = zip_reader.inflateRaw(&vp8_tables_deflate, tbl_bytes) catch return error.InvalidWebp;
    const tbl: *Vp8Tables = @ptrCast(tbl_bytes.ptr);

    // Quantization indices.
    const y_ac_qi: i32 = @intCast(hdr_bd.readLiteral(7));
    var qd: [5]i32 = undefined;
    for (0..5) |i| qd[i] = hdr_bd.readOptSigned(4);
    _ = hdr_bd.bit();

    var quants: [4]QuantFactors = undefined;
    for (0..4) |si| {
        const qi = if (!seg_enabled) y_ac_qi else if (seg_abs) seg_quant[si] else y_ac_qi + seg_quant[si];
        quants[si] = computeQuant(tbl, qi, qd[0], qd[1], qd[2]);
    }
    const probs = &tbl.probs;
    const p_flat: *[1056]u8 = @ptrCast(probs);
    const u_flat: *const [1056]u8 = @ptrCast(&tbl.upd);
    for (0..1056) |i| {
        if (hdr_bd.readBool(u_flat[i]) == 1) p_flat[i] = @intCast(hdr_bd.readLiteral(8));
    }

    const mb_no_skip = hdr_bd.bit() == 1;
    const prob_skip_false: u8 = if (mb_no_skip) @intCast(hdr_bd.readLiteral(8)) else 0;

    // Carve streaming MB-row buffers from `work`:
    // mb_cols * 16 * 16 (strip) + (mb_cols * 16 + 4) (above_y) + mb_cols * 4 (above_bmodes) + mb_cols * 9 (above_nz)
    const mb_cols = (@as(usize, width) + 15) / 16;
    const mb_rows = (@as(usize, height) + 15) / 16;
    const stride = mb_cols * 16;
    const strip_len = stride * 16;
    const above_y_len = stride + 4;
    const above_bm_len = mb_cols * 4;
    const above_nz_len = mb_cols * 9; // 4 Y + 1 Y2 + 2 U + 2 V
    const wrem = work[@sizeOf(Vp8Tables)..];
    const total_work = strip_len + above_y_len + above_bm_len + above_nz_len;
    if (wrem.len < total_work) return error.BufferTooSmall;

    const strip = wrem[0..strip_len];
    const o1 = strip_len + above_y_len;
    const o2 = o1 + above_bm_len;
    const above_y = wrem[strip_len..o1];
    const above_bm = wrem[o1..o2];
    const above_nz = wrem[o2..total_work];

    @memset(wrem[strip_len..total_work], 0);
    @memset(above_y, 127);

    for (0..mb_rows) |my| {
        const y0: u32 = @intCast(my * 16);
        if (sink_opt) |s| if (y0 > s.maxSrcY()) break;
        const tok_bd = &tok_bds[my & (num_parts - 1)];
        var left_y: [16]u8 = @splat(129);
        var left_bm: [4]u8 = @splat(0);
        var left_nz: [9]u8 = @splat(0); // [0..4]=Y, [4]=Y2, [5..7]=U, [7..9]=V
        var mb_tl: u8 = if (my == 0) 127 else 129;

        for (0..mb_cols) |mx| {
            const seg_id: usize = if (seg_enabled) hdr_bd.readTree(&seg_tree, &seg_probs) else 0;
            const skip_coeff = if (mb_no_skip) (hdr_bd.readBool(prob_skip_false) == 1) else false;
            const ymode = hdr_bd.readTree(&kf_ymode_tree, &kf_ymode_probs);
            var bmodes: [16]u8 = @splat(0);
            if (ymode == 4) { // B_PRED
                for (0..16) |bi| {
                    const sbx = bi & 3;
                    const sby = bi >> 2;
                    const ab = if (sby == 0) above_bm[mx * 4 + sbx] else bmodes[bi - 4];
                    const lb = if (sbx == 0) left_bm[sby] else bmodes[bi - 1];
                    bmodes[bi] = hdr_bd.readTree(&bmode_tree, &tbl.kf_bmode[ab][lb]);
                }
                for (0..4) |i| {
                    above_bm[mx * 4 + i] = bmodes[12 + i];
                    left_bm[i] = bmodes[i * 4 + 3];
                }
            } else {
                const mapped = ([4]u8{ 0, 2, 3, 1 })[ymode];
                @memset(above_bm[mx * 4 ..][0..4], mapped);
                @memset(&left_bm, mapped);
            }
            _ = hdr_bd.readTree(&kf_uv_mode_tree, &kf_uv_mode_probs);

            const q = quants[seg_id];
            var y2_dc: [16]i32 = @splat(0);
            var y_blocks: [16][16]i32 = undefined;
            var y_nz: [16]bool = @splat(false);

            const anz = above_nz[mx * 9 .. mx * 9 + 9];
            if (skip_coeff) {
                const a4 = anz[4];
                const l4 = left_nz[4];
                @memset(anz, 0);
                @memset(&left_nz, 0);
                if (ymode == 4) {
                    anz[4] = a4;
                    left_nz[4] = l4;
                }
            } else {
                if (ymode != 4) {
                    var y2_raw: [16]i32 = undefined;
                    if (decodeTokenBlock(tok_bd, probs, 1, 0, &anz[4], &left_nz[4], q.y2_dc, q.y2_ac, &y2_raw)) iwht4x4(&y2_raw, &y2_dc);
                }
                const y_plane: usize = if (ymode == 4) 3 else 0;
                const y_start: usize = if (ymode == 4) 0 else 1;
                for (0..16) |bi| {
                    const nz = decodeTokenBlock(tok_bd, probs, y_plane, y_start, &anz[bi & 3], &left_nz[bi >> 2], q.y_dc, q.y_ac, &y_blocks[bi]);
                    if (ymode != 4) y_blocks[bi][0] = y2_dc[bi];
                    y_nz[bi] = nz or (y_blocks[bi][0] != 0);
                }
                for (0..8) |bi| {
                    const base = 5 + (bi >> 2) * 2;
                    _ = decodeTokenBlock(tok_bd, probs, 2, 0, &anz[base + (bi & 1)], &left_nz[base + ((bi >> 1) & 1)], 4, 4, null);
                }
            }

            const mb_dst = strip[mx * 16 ..];
            const mb_above = above_y[mx * 16 .. mx * 16 + 20];
            if (ymode != 4) {
                predict16x16(ymode, mx, my, mb_above, &left_y, mb_tl, mb_dst, stride);
                for (0..16) |bi| if (y_nz[bi]) idct4x4Add(&y_blocks[bi], mb_dst[(bi >> 2) * 4 * stride + (bi & 3) * 4 ..], stride);
            } else {
                renderBPredMb(mb_above, &left_y, mb_tl, &bmodes, &y_nz, &y_blocks, mb_dst, stride);
            }

            mb_tl = mb_above[15];
            for (0..16) |ry| left_y[ry] = mb_dst[ry * stride + 15];
        }

        // Update above_y from bottom scanline of this macroblock row.
        @memcpy(above_y[0..stride], strip[15 * stride .. 16 * stride]);
        @memset(above_y[stride .. stride + 4], strip[16 * stride - 1]);

        const rows_out = @min(@as(usize, 16), @as(usize, height) -| (my * 16));
        for (0..rows_out) |ry| {
            const row = strip[ry * stride .. ry * stride + width];
            if (sink_opt) |s| {
                if (s.pushRow(y0 + @as(u32, @intCast(ry)), row)) return .{ .w = width, .h = height };
            } else if (builtin.os.tag != .freestanding) {
                if (gray8_dst) |g| {
                    const sy = my * 16 + ry;
                    @memcpy(g[sy * width .. (sy + 1) * width], row);
                }
            }
        }
    }
    return .{ .w = width, .h = height };
}

pub noinline fn decodeVp8ToGray8(payload: []const u8, dst_gray8: []u8, scratch: []u8) DecodeError!Gray8Image {
    var stack_work: [4096]u8 = undefined;
    const work = if (scratch.len >= stack_work.len) scratch else &stack_work;
    const dims = try decodeVp8Core(payload, work, null, dst_gray8);
    const px_count: usize = @as(usize, dims.w) * @as(usize, dims.h);
    return .{ .width = dims.w, .height = dims.h, .pixels = dst_gray8[0..px_count] };
}

pub noinline fn decodeVp8ToSink(payload: []const u8, work_buf: []u8, sink: *scaler.StreamingViewportSink) DecodeError!void {
    _ = try decodeVp8Core(payload, work_buf, sink, null);
}

test "RA8FW-2424: real WebP lossy fixture decodes cleanly via streaming VP8" {
    const vp8l = @import("img_webp_vp8l.zig");
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fixtures/webp/fixture_lossy.webp",
        std.testing.allocator,
        .limited(16 * 1024),
    );
    defer std.testing.allocator.free(raw);

    const info = try vp8l.probeWebpHeader(raw);
    try std.testing.expectEqual(cbz_decoder.ImageFormat.webp, info.format);
    try std.testing.expectEqual(@as(u16, 8), info.width);
    try std.testing.expectEqual(@as(u16, 8), info.height);

    var dst: [64]u8 = undefined;
    var scratch: [8192]u8 = undefined;
    const img = try vp8l.decodeWebpToGray8(raw, &dst, &scratch);
    try std.testing.expectEqual(@as(u16, 8), img.width);
    try std.testing.expectEqual(@as(u16, 8), img.height);
    var sum: u32 = 0;
    for (img.pixels) |p| sum += p;
    try std.testing.expect(sum > 0);

    // Streaming viewport surface decode on the real lossy fixture.
    var fb: [8 * 4]u8 = @splat(0);
    var surf = ui_gfx.Surface.init(8, 8, &fb, .gray4);
    _ = try vp8l.decodeWebpToSurface(raw, &surf, surf.bounds(), &scratch, &.{}, .{ .scale_mode = .stretch, .dither = .nearest });
}
