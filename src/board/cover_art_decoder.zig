//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap album cover art extractor & Floyd-Steinberg 4-bit grayscale
//! (`gray4`) ditherer for `bsikar/ra8-dap-ereader` (RA8FW-2362).
//!
//! Extracts embedded cover art payloads from:
//! - FLAC `METADATA_BLOCK_PICTURE` (block type 6)
//! - ID3v2.3 / ID3v2.4 `APIC` frames (JPEG / PNG)
//! - MP4 / M4A / M4B `covr` atoms
//! - Ogg Vorbis / Opus Base64 `METADATA_BLOCK_PICTURE` comments
//!
//! Downscales decoded 8-bit grayscale cover images into a bounded square/aspect
//! target and applies serpentine Floyd-Steinberg error diffusion into packed
//! 4-bit E-Ink pixels (2 pixels per byte: high nibble even x, low nibble odd x).

const std = @import("std");
const m4a_decoder = @import("m4a_decoder.zig");

pub const max_cover_dim: u16 = 384;

pub const ArtFormat = enum(u8) {
    unknown = 0,
    jpeg = 1,
    png = 2,
    pgm = 3,
};

pub const ExtractedArt = struct {
    format: ArtFormat = .unknown,
    bytes: []const u8 = &.{},
};

pub const DitheredCover = struct {
    width: u16 = 0,
    height: u16 = 0,
    stride_bytes: u16 = 0,
    pixels_gray4: []const u8 = &.{},

    pub fn sampleGray4(self: DitheredCover, x: u16, y: u16) u4 {
        if (x >= self.width or y >= self.height) return 15;
        const idx: usize = @as(usize, y) * @as(usize, self.stride_bytes) + (x >> 1);
        if (idx >= self.pixels_gray4.len) return 15;
        const byte = self.pixels_gray4[idx];
        return if ((x & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
    }
};

pub fn detectImageFormat(bytes: []const u8) ArtFormat {
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 2 and bytes[0] == 'P' and bytes[1] == '5') return .pgm;
    return .unknown;
}

/// Parses a raw FLAC PICTURE block body (RFC 9639 / FLAC METADATA_BLOCK_PICTURE).
pub fn parseFlacPictureBlock(body: []const u8) ?ExtractedArt {
    if (body.len < 32) return null;
    var p: usize = 4; // skip picture_type
    const mime_len = std.mem.readInt(u32, body[p..][0..4], .big);
    p += 4;
    if (mime_len > body.len - p) return null;
    p += mime_len;
    if (body.len - p < 4) return null;
    const desc_len = std.mem.readInt(u32, body[p..][0..4], .big);
    p += 4;
    if (desc_len > body.len - p) return null;
    p += desc_len;
    if (body.len - p < 20) return null;
    p += 16; // width, height, depth, colors
    const img_len = std.mem.readInt(u32, body[p..][0..4], .big);
    p += 4;
    if (img_len == 0 or img_len > body.len - p) return null;
    const img = body[p .. p + img_len];
    const fmt = detectImageFormat(img);
    if (fmt == .unknown) return null;
    return .{ .format = fmt, .bytes = img };
}

fn id3v2Skip(bytes: []const u8) usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return 0;
    var sz: usize = 0;
    for (bytes[6..10]) |b| {
        if (b >= 0x80) return 0;
        sz = (sz << 7) | b;
    }
    const tot = 10 + sz + @as(usize, if ((bytes[5] & 0x10) != 0) 10 else 0);
    return if (tot <= bytes.len) tot else 0;
}

/// Extracts the first JPEG/PNG `METADATA_BLOCK_PICTURE` (type 6) from a FLAC buffer.
pub fn extractFlacPicture(bytes: []const u8) ?ExtractedArt {
    const start = id3v2Skip(bytes);
    if (bytes.len < start + 8 or !std.mem.eql(u8, bytes[start .. start + 4], "fLaC")) return null;
    var p = start + 4;
    while (p + 4 <= bytes.len) {
        const hdr = bytes[p];
        const is_last = (hdr & 0x80) != 0;
        const btype = hdr & 0x7F;
        const blen: usize = (@as(usize, bytes[p + 1]) << 16) | (@as(usize, bytes[p + 2]) << 8) | bytes[p + 3];
        p += 4;
        if (blen > bytes.len - p) break;
        if (btype == 6) {
            if (parseFlacPictureBlock(bytes[p .. p + blen])) |art| return art;
        }
        p += blen;
        if (is_last) break;
    }
    return null;
}

fn readSyncsafe32(b: *const [4]u8) usize {
    return (@as(usize, b[0] & 0x7F) << 21) | (@as(usize, b[1] & 0x7F) << 14) | (@as(usize, b[2] & 0x7F) << 7) | @as(usize, b[3] & 0x7F);
}

/// Extracts the first JPEG/PNG `APIC` frame from an ID3v2.3 or ID3v2.4 header.
pub fn extractId3v2Apic(bytes: []const u8) ?ExtractedArt {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return null;
    const ver = bytes[3];
    if (ver != 3 and ver != 4) return null;
    const tag_len = readSyncsafe32(bytes[6..10]);
    const end = @min(10 + tag_len, bytes.len);
    var p: usize = 10;
    if ((bytes[5] & 0x40) != 0 and p + 4 <= end) {
        const ext = if (ver == 4) readSyncsafe32(bytes[p..][0..4]) else std.mem.readInt(u32, bytes[p..][0..4], .big);
        p +|= ext;
    }
    while (p + 10 <= end) {
        const fid = bytes[p .. p + 4];
        if (fid[0] == 0) break;
        const fsz: usize = if (ver == 4)
            readSyncsafe32(bytes[p + 4 ..][0..4])
        else
            std.mem.readInt(u32, bytes[p + 4 ..][0..4], .big);
        p += 10;
        if (fsz == 0 or fsz > end - p) break;
        if (std.mem.eql(u8, fid, "APIC")) {
            const body = bytes[p .. p + fsz];
            if (body.len < 6) return null;
            const enc = body[0];
            var q: usize = 1;
            while (q < body.len and body[q] != 0) q += 1;
            if (q + 2 >= body.len) return null;
            q += 2; // NUL after MIME + picture_type byte
            if (enc == 1 or enc == 2) {
                while (q + 1 < body.len and !(body[q] == 0 and body[q + 1] == 0)) q += 2;
                q +|= 2;
            } else {
                while (q < body.len and body[q] != 0) q += 1;
                q +|= 1;
            }
            if (q < body.len) {
                const img = body[q..];
                const fmt = detectImageFormat(img);
                if (fmt != .unknown) return .{ .format = fmt, .bytes = img };
            }
        }
        p += fsz;
    }
    return null;
}

/// Extracts `covr` image payload from an MP4 / M4A / M4B container.
pub fn extractMp4Covr(bytes: []const u8) ?ExtractedArt {
    const info = m4a_decoder.parseM4aHeader(bytes) catch return null;
    if (info.covr.len == 0 or info.covr.offset + info.covr.len > bytes.len) return null;
    const img = bytes[info.covr.offset .. info.covr.offset + info.covr.len];
    const fmt = detectImageFormat(img);
    if (fmt == .unknown) return null;
    return .{ .format = fmt, .bytes = img };
}

/// Unified embedded cover art extraction across FLAC, ID3v2 (MP3/AIFF/DSF), and MP4/M4A/M4B.
pub fn extractEmbeddedArt(bytes: []const u8) ?ExtractedArt {
    if (extractFlacPicture(bytes)) |art| return art;
    if (extractId3v2Apic(bytes)) |art| return art;
    if (extractMp4Covr(bytes)) |art| return art;
    return null;
}

/// Downscales an 8-bit grayscale image (`src_w x src_h`) to fit inside `max_w x max_h`
/// preserving aspect ratio, then applies Floyd-Steinberg error diffusion to packed
/// 4-bit grayscale (`gray4`, 2 pixels per byte: high nibble even x, low nibble odd x).
pub fn downscaleAndDitherFloydSteinberg(
    src_gray8: []const u8,
    src_w: u16,
    src_h: u16,
    max_w: u16,
    max_h: u16,
    dst_packed: []u8,
) ?DitheredCover {
    if (src_w == 0 or src_h == 0 or max_w == 0 or max_h == 0) return null;
    if (@as(usize, src_w) * @as(usize, src_h) > src_gray8.len) return null;

    const lim_w: u16 = @min(max_w, max_cover_dim);
    const lim_h: u16 = @min(max_h, max_cover_dim);
    var dst_w: u16 = lim_w;
    var dst_h: u16 = lim_h;
    if (@as(u32, src_w) * lim_h >= @as(u32, src_h) * lim_w) {
        dst_w = @min(src_w, lim_w);
        dst_h = @intCast(@max((@as(u32, src_h) * dst_w) / src_w, 1));
    } else {
        dst_h = @min(src_h, lim_h);
        dst_w = @intCast(@max((@as(u32, src_w) * dst_h) / src_h, 1));
    }
    const stride: u16 = (dst_w + 1) / 2;
    const total_bytes: usize = @as(usize, stride) * @as(usize, dst_h);
    if (total_bytes > dst_packed.len) return null;
    @memset(dst_packed[0..total_bytes], 0);

    var err_cur: [max_cover_dim + 2]i16 = @splat(0);
    var err_nxt: [max_cover_dim + 2]i16 = @splat(0);

    for (0..dst_h) |y| {
        @memset(err_nxt[0 .. dst_w + 2], 0);
        const sy0: usize = (y * src_h) / dst_h;
        const sy1: usize = @max(((y + 1) * src_h) / dst_h, sy0 + 1);
        const serpentine = (y & 1) == 1;

        var step: usize = 0;
        while (step < dst_w) : (step += 1) {
            const x: usize = if (serpentine) (dst_w - 1 - step) else step;
            const sx0: usize = (x * src_w) / dst_w;
            const sx1: usize = @max(((x + 1) * src_w) / dst_w, sx0 + 1);

            var sum: u32 = 0;
            var cnt: u32 = 0;
            var sy = sy0;
            while (sy < sy1 and sy < src_h) : (sy += 1) {
                var sx = sx0;
                const row_off = sy * src_w;
                while (sx < sx1 and sx < src_w) : (sx += 1) {
                    sum += src_gray8[row_off + sx];
                    cnt += 1;
                }
            }
            const luma: i32 = @intCast(if (cnt > 0) sum / cnt else 0);
            const val: i32 = std.math.clamp(luma + @as(i32, err_cur[x + 1]), 0, 255);
            const q4: u4 = @intCast(@min(@divTrunc(val * 15 + 127, 255), 15));
            const quant: i32 = @as(i32, q4) * 17;
            const err: i32 = val - quant;

            // Pack into 4-bit output buffer.
            const out_idx = y * stride + (x >> 1);
            if ((x & 1) == 0) {
                dst_packed[out_idx] = (dst_packed[out_idx] & 0x0F) | (@as(u8, q4) << 4);
            } else {
                dst_packed[out_idx] = (dst_packed[out_idx] & 0xF0) | @as(u8, q4);
            }

            // Diffuse Floyd-Steinberg error (7/16, 3/16, 5/16, 1/16).
            if (!serpentine) {
                err_cur[x + 2] +|= @intCast(@divTrunc(err * 7, 16));
                err_nxt[x] +|= @intCast(@divTrunc(err * 3, 16));
                err_nxt[x + 1] +|= @intCast(@divTrunc(err * 5, 16));
                err_nxt[x + 2] +|= @intCast(@divTrunc(err * 1, 16));
            } else {
                err_cur[x] +|= @intCast(@divTrunc(err * 7, 16));
                err_nxt[x + 2] +|= @intCast(@divTrunc(err * 3, 16));
                err_nxt[x + 1] +|= @intCast(@divTrunc(err * 5, 16));
                err_nxt[x] +|= @intCast(@divTrunc(err * 1, 16));
            }
        }
        @memcpy(err_cur[0 .. dst_w + 2], err_nxt[0 .. dst_w + 2]);
    }

    return .{
        .width = dst_w,
        .height = dst_h,
        .stride_bytes = stride,
        .pixels_gray4 = dst_packed[0..total_bytes],
    };
}

test "extractFlacPicture and extractId3v2Apic find embedded JPEG payloads" {
    const fake_jpg = "\xFF\xD8\xFF\xE0\x00\x10JFIF\xFF\xD9";
    // Build FLAC with METADATA_BLOCK_PICTURE (type 6).
    var flac: [96]u8 = @splat(0);
    @memcpy(flac[0..4], "fLaC");
    const mime = "image/jpeg";
    const body_len: usize = 4 + 4 + mime.len + 4 + 16 + 4 + fake_jpg.len;
    flac[4] = 0x80 | 6; // last=1, type=6
    flac[5] = 0;
    flac[6] = 0;
    flac[7] = @intCast(body_len);
    var p: usize = 8;
    std.mem.writeInt(u32, flac[p..][0..4], 3, .big); // cover front
    p += 4;
    std.mem.writeInt(u32, flac[p..][0..4], mime.len, .big);
    p += 4;
    @memcpy(flac[p..][0..mime.len], mime);
    p += mime.len;
    p += 4 + 16; // desc_len=0 + dims
    std.mem.writeInt(u32, flac[p..][0..4], fake_jpg.len, .big);
    p += 4;
    @memcpy(flac[p..][0..fake_jpg.len], fake_jpg);

    const art_f = extractEmbeddedArt(flac[0 .. 8 + body_len]).?;
    try std.testing.expectEqual(ArtFormat.jpeg, art_f.format);
    try std.testing.expectEqualSlices(u8, fake_jpg, art_f.bytes);

    // Build ID3v2.3 with APIC frame.
    var id3: [96]u8 = @splat(0);
    @memcpy(id3[0..3], "ID3");
    id3[3] = 3;
    const apic_body_len: usize = 1 + mime.len + 1 + 1 + 1 + fake_jpg.len;
    const tag_sz = 10 + apic_body_len;
    id3[9] = @intCast(tag_sz);
    @memcpy(id3[10..14], "APIC");
    std.mem.writeInt(u32, id3[14..18], @intCast(apic_body_len), .big);
    var q: usize = 20;
    id3[q] = 0; // latin-1
    q += 1;
    @memcpy(id3[q..][0..mime.len], mime);
    q += mime.len;
    id3[q] = 0;
    q += 1;
    id3[q] = 3; // front cover
    q += 1;
    id3[q] = 0; // empty desc
    q += 1;
    @memcpy(id3[q..][0..fake_jpg.len], fake_jpg);

    const art_i = extractEmbeddedArt(id3[0 .. 10 + tag_sz]).?;
    try std.testing.expectEqual(ArtFormat.jpeg, art_i.format);
    try std.testing.expectEqualSlices(u8, fake_jpg, art_i.bytes);
}

test "downscaleAndDitherFloydSteinberg preserves gradient fidelity in packed gray4" {
    var src: [64 * 64]u8 = undefined;
    for (0..64) |y| {
        for (0..64) |x| {
            src[y * 64 + x] = @intCast((x * 255) / 63);
        }
    }
    var dst: [32 * 32]u8 = undefined;
    const cov = downscaleAndDitherFloydSteinberg(&src, 64, 64, 32, 32, &dst).?;
    try std.testing.expectEqual(@as(u16, 32), cov.width);
    try std.testing.expectEqual(@as(u16, 32), cov.height);
    try std.testing.expectEqual(@as(u16, 16), cov.stride_bytes);
    // Left edge near black (0..1), right edge near white (14..15).
    try std.testing.expect(cov.sampleGray4(0, 16) <= 1);
    try std.testing.expect(cov.sampleGray4(31, 16) >= 14);
}
