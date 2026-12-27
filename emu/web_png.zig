//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig PNG encoder for the Virtual Handheld web session (`emu/web_session.zig`).
//!
//! Encodes `ED060KHE` packed 4-bit grayscale (`1072x1448`, high nibble = even X,
//! low nibble = odd X) natively as PNG color type 0, bit depth 4 (`1` filter
//! byte + `536` packed bytes per scanline) with deflate zlib compression via
//! `std.compress.flate.Compress` (or stored zlib blocks when `.stored` is
//! requested), so live E-Ink pages transfer in ~10-60 KiB over cellular links.
const std = @import("std");

pub const png_signature: [8]u8 = .{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
pub const default_width: u16 = 1072;
pub const default_height: u16 = 1448;
pub const packed_gray4_bytes: usize = (@as(usize, default_width) * @as(usize, default_height)) / 2;

pub const Compression = enum {
    /// Fast LZ77 deflate (zlib level 1) -- lowest latency, strong compression on E-Ink UI.
    fast,
    /// Balanced LZ77 deflate (zlib level 3) -- slightly smaller frames for slow links.
    balanced,
    /// Uncompressed RFC 1950 stored zlib blocks (deterministic baseline).
    stored,
};

pub const Error = error{
    InvalidDimensions,
    InputTooSmall,
    BufferTooSmall,
    OutOfMemory,
    WriteFailed,
};

/// Bytes per packed 4-bit grayscale PNG scanline (excluding the 1-byte filter prefix).
pub fn gray4RowBytes(width: u16) usize {
    return (@as(usize, width) + 1) / 2;
}

/// Encode a packed 4-bit grayscale framebuffer (high nibble = even X, low nibble = odd X)
/// into a valid 4-bit grayscale PNG using `.fast` deflate compression.
pub fn encodeGray4PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
) Error![]u8 {
    return encodeGray4PngAllocWithCompression(allocator, width, height, packed_gray4, .fast);
}

/// Encode a packed 4-bit grayscale framebuffer into a valid 4-bit grayscale PNG
/// with explicit compression mode.
pub fn encodeGray4PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
    compression: Compression,
) Error![]u8 {
    return encodeGrayPngAlloc(allocator, width, height, 4, packed_gray4, compression);
}

/// Encode a packed 4-bit grayscale framebuffer into a caller-supplied slice.
/// Returns `error.BufferTooSmall` if `out_buf` cannot hold the resulting PNG.
pub fn encodeGray4PngInto(
    allocator: std.mem.Allocator,
    out_buf: []u8,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
    compression: Compression,
) Error![]u8 {
    const encoded = try encodeGray4PngAllocWithCompression(allocator, width, height, packed_gray4, compression);
    defer allocator.free(encoded);
    if (encoded.len > out_buf.len) return error.BufferTooSmall;
    @memcpy(out_buf[0..encoded.len], encoded);
    return out_buf[0..encoded.len];
}

/// Encode an 8-bit grayscale framebuffer (`1` byte per pixel) into a valid 8-bit
/// grayscale PNG using `.fast` deflate compression.
pub fn encodeGray8PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    gray8: []const u8,
) Error![]u8 {
    return encodeGrayPngAlloc(allocator, width, height, 8, gray8, .fast);
}

/// Encode an 8-bit grayscale framebuffer with explicit compression mode.
pub fn encodeGray8PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    gray8: []const u8,
    compression: Compression,
) Error![]u8 {
    return encodeGrayPngAlloc(allocator, width, height, 8, gray8, compression);
}

fn encodeGrayPngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    bit_depth: u8,
    pixels: []const u8,
    compression: Compression,
) Error![]u8 {
    if (width == 0 or height == 0) return error.InvalidDimensions;
    const row_bytes: usize = switch (bit_depth) {
        4 => gray4RowBytes(width),
        8 => @as(usize, width),
        else => return error.InvalidDimensions,
    };
    const need_bytes = row_bytes * @as(usize, height);
    if (pixels.len < need_bytes) return error.InputTooSmall;

    const idat = try compressScanlinesZlib(allocator, row_bytes, height, pixels[0..need_bytes], compression);
    defer allocator.free(idat);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);
    try png.ensureTotalCapacity(allocator, 8 + 25 + 12 + idat.len + 12);

    try png.appendSlice(allocator, &png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = 0; // Color type 0: grayscale
    ihdr[10] = 0; // Compression method 0: deflate
    ihdr[11] = 0; // Filter method 0: adaptive
    ihdr[12] = 0; // Interlace method 0: none
    try appendPngChunk(&png, allocator, "IHDR", &ihdr);
    try appendPngChunk(&png, allocator, "IDAT", idat);
    try appendPngChunk(&png, allocator, "IEND", &.{});

    return png.toOwnedSlice(allocator);
}

fn appendPngChunk(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    tag: *const [4]u8,
    data: []const u8,
) Error!void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len_be);
    try out.appendSlice(allocator, tag);
    try out.appendSlice(allocator, data);

    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(allocator, &crc_be);
}

fn compressScanlinesZlib(
    allocator: std.mem.Allocator,
    row_bytes: usize,
    height: u16,
    pixels: []const u8,
    compression: Compression,
) Error![]u8 {
    if (compression == .stored) {
        return encodeStoredZlib(allocator, row_bytes, height, pixels);
    }

    const flate_opts: std.compress.flate.Compress.Options = switch (compression) {
        .fast => .level_1,
        .balanced => .level_3,
        .stored => unreachable,
    };

    // Initial capacity > 8 satisfies `std.compress.flate.Compress.init` assertion.
    var idat_out = try std.Io.Writer.Allocating.initCapacity(allocator, 16 * 1024);
    errdefer idat_out.deinit();

    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);

    // Heap-allocate `Compress` (~224 KiB lookup/token state) to keep thread stacks small.
    const comp = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(comp);

    comp.* = try std.compress.flate.Compress.init(&idat_out.writer, window, .zlib, flate_opts);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        try comp.writer.writeByte(0); // Filter type 0 (None)
        const off = y * row_bytes;
        try comp.writer.writeAll(pixels[off .. off + row_bytes]);
    }
    try comp.finish();

    return try idat_out.toOwnedSlice();
}

fn encodeStoredZlib(
    allocator: std.mem.Allocator,
    row_bytes: usize,
    height: u16,
    pixels: []const u8,
) Error![]u8 {
    const scanline_len = 1 + row_bytes;
    const total_raw = scanline_len * @as(usize, height);

    const raw = try allocator.alloc(u8, total_raw);
    defer allocator.free(raw);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const dst = y * scanline_len;
        const src = y * row_bytes;
        raw[dst] = 0; // Filter type 0 (None)
        @memcpy(raw[dst + 1 .. dst + scanline_len], pixels[src .. src + row_bytes]);
    }

    const block_count = if (total_raw == 0) 1 else (total_raw + 65534) / 65535;
    var zlib: std.ArrayList(u8) = .empty;
    errdefer zlib.deinit(allocator);
    try zlib.ensureTotalCapacity(allocator, 2 + total_raw + block_count * 5 + 4);

    // RFC 1950 zlib header: CMF=0x78 (deflate, 32K window), FLG=0x01 (FCHECK valid).
    try zlib.appendSlice(allocator, &.{ 0x78, 0x01 });

    var pos: usize = 0;
    while (pos < total_raw) {
        const chunk_len: usize = @min(total_raw - pos, 65535);
        const is_final: u8 = if (pos + chunk_len >= total_raw) 1 else 0;
        const len16: u16 = @intCast(chunk_len);
        const nlen16: u16 = ~len16;
        var hdr: [5]u8 = undefined;
        hdr[0] = is_final;
        std.mem.writeInt(u16, hdr[1..3], len16, .little);
        std.mem.writeInt(u16, hdr[3..5], nlen16, .little);
        try zlib.appendSlice(allocator, &hdr);
        try zlib.appendSlice(allocator, raw[pos .. pos + chunk_len]);
        pos += chunk_len;
    }

    var adler: std.hash.Adler32 = .{};
    adler.update(raw);
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler.adler, .big);
    try zlib.appendSlice(allocator, &adler_be);

    return zlib.toOwnedSlice(allocator);
}

test "web_png roundtrips 4-bit grayscale PNG across fast, balanced, and stored compression" {
    const gpa = std.testing.allocator;
    const pixels = [_]u8{ 0x0F, 0x3C, 0x78, 0xA5 };

    inline for (.{ Compression.fast, Compression.balanced, Compression.stored }) |mode| {
        const png = try encodeGray4PngAllocWithCompression(gpa, 4, 2, &pixels, mode);
        defer gpa.free(png);

        try std.testing.expect(png.len > 45);
        try std.testing.expectEqualSlices(u8, &png_signature, png[0..8]);

        // Verify IHDR chunk (offset 8, length 13).
        try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, png[8..12], .big));
        try std.testing.expectEqualStrings("IHDR", png[12..16]);
        try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, png[16..20], .big));
        try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
        try std.testing.expectEqual(@as(u8, 4), png[24]); // 4-bit depth
        try std.testing.expectEqual(@as(u8, 0), png[25]); // grayscale

        var ihdr_crc = std.hash.Crc32.init();
        ihdr_crc.update(png[12..29]);
        try std.testing.expectEqual(ihdr_crc.final(), std.mem.readInt(u32, png[29..33], .big));

        // Verify IDAT chunk and decompress zlib payload back to exact scanlines.
        const idat_len = std.mem.readInt(u32, png[33..37], .big);
        try std.testing.expectEqualStrings("IDAT", png[37..41]);
        const idat_data = png[41 .. 41 + idat_len];

        var idat_crc = std.hash.Crc32.init();
        idat_crc.update(png[37 .. 41 + idat_len]);
        try std.testing.expectEqual(
            idat_crc.final(),
            std.mem.readInt(u32, png[41 + idat_len ..][0..4], .big),
        );

        var reader: std.Io.Reader = .fixed(idat_data);
        const decomp_win = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(decomp_win);
        var decomp = std.compress.flate.Decompress.init(&reader, .zlib, decomp_win);
        var out_scanlines: [6]u8 = undefined;
        try decomp.reader.readSliceAll(&out_scanlines);
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x0F, 0x3C, 0x00, 0x78, 0xA5 }, &out_scanlines);

        // Verify IEND chunk.
        const iend_off = 45 + idat_len;
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, png[iend_off..][0..4], .big));
        try std.testing.expectEqualStrings("IEND", png[iend_off + 4 .. iend_off + 8]);
        var iend_crc = std.hash.Crc32.init();
        iend_crc.update("IEND");
        try std.testing.expectEqual(
            iend_crc.final(),
            std.mem.readInt(u32, png[iend_off + 8 ..][0..4], .big),
        );
    }
}

test "web_png compresses realistic 1072x1448 Carta 1300 E-Ink page tightly and losslessly" {
    const gpa = std.testing.allocator;
    const fb = try gpa.alloc(u8, packed_gray4_bytes);
    defer gpa.free(fb);
    @memset(fb, 0xFF); // Crisp white E-Paper canvas

    const row_bytes = gray4RowBytes(default_width);
    // Simulate a 40px top OS status bar + 35 lines of book text + gray footer rule.
    for (0..40) |y| {
        const off = y * row_bytes;
        @memset(fb[off .. off + row_bytes], 0xEE);
        if (y == 39) @memset(fb[off .. off + row_bytes], 0x22);
    }
    var line: usize = 0;
    while (line < 35) : (line += 1) {
        const base_y = 90 + line * 36;
        for (0..18) |dy| {
            const off = (base_y + dy) * row_bytes;
            for (24..row_bytes - 24) |x| {
                if (((x + dy + line * 3) & 7) < 3) {
                    fb[off + x] = if ((x & 1) == 0) 0x0F else 0xF0;
                }
            }
        }
    }

    const png = try encodeGray4PngAlloc(gpa, default_width, default_height, fb);
    defer gpa.free(png);

    // Must compress well below raw 777 KiB (typically < 30 KiB on text pages).
    try std.testing.expect(png.len < 64 * 1024);

    // Decompress IDAT and verify every single scanline matches the packed framebuffer.
    const idat_len = std.mem.readInt(u32, png[33..37], .big);
    var reader: std.Io.Reader = .fixed(png[41 .. 41 + idat_len]);
    const decomp_win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(decomp_win);
    var decomp = std.compress.flate.Decompress.init(&reader, .zlib, decomp_win);

    var row_buf: [1 + (default_width / 2)]u8 = undefined;
    for (0..default_height) |y| {
        try decomp.reader.readSliceAll(&row_buf);
        try std.testing.expectEqual(@as(u8, 0), row_buf[0]);
        const src = fb[y * row_bytes .. (y + 1) * row_bytes];
        try std.testing.expectEqualSlices(u8, src, row_buf[1..]);
    }
}

test "web_png validates inputs, gray8 encoding, and fixed-buffer output" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidDimensions, encodeGray4PngAlloc(gpa, 0, 10, &.{}));
    try std.testing.expectError(error.InvalidDimensions, encodeGray4PngAlloc(gpa, 10, 0, &.{}));
    try std.testing.expectError(error.InputTooSmall, encodeGray4PngAlloc(gpa, 4, 2, &.{0xFF}));

    const g8 = [_]u8{ 0x00, 0x55, 0xAA, 0xFF };
    const png8 = try encodeGray8PngAlloc(gpa, 2, 2, &g8);
    defer gpa.free(png8);
    try std.testing.expectEqual(@as(u8, 8), png8[24]);
    try std.testing.expectEqual(@as(u8, 0), png8[25]);

    var tiny: [16]u8 = undefined;
    try std.testing.expectError(
        error.BufferTooSmall,
        encodeGray4PngInto(gpa, &tiny, 4, 2, &.{ 0x0F, 0x3C, 0x78, 0xA5 }, .fast),
    );
    var ok_buf: [512]u8 = undefined;
    const written = try encodeGray4PngInto(gpa, &ok_buf, 4, 2, &.{ 0x0F, 0x3C, 0x78, 0xA5 }, .fast);
    try std.testing.expectEqualSlices(u8, &png_signature, written[0..8]);
}
