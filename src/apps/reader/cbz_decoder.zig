//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure freestanding, zero-heap CBZ / Manga image decoder and 4-bit E-Ink
//! compositor (`cbz_decoder`). Decodes baseline JPEG (SOF0 grayscale & YCbCr
//! 4:4:4/4:2:2/4:2:0 with DRI), PNG (8-bit gray/gray+alpha/RGB/RGBA with
//! RFC 1951 DEFLATE and Sub/Up/Average/Paeth unfiltering), and PGM P5 into
//! caller-owned buffers, then scales and dithers (4x4 Bayer or Floyd-Steinberg)
//! directly into packed `gray4` E-Ink surfaces with gutter crop, RTL/LTR
//! dual-page spread compositing, and zoom/pan viewport blitting.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const EINK_WIDTH: u16 = 1072;
pub const EINK_HEIGHT: u16 = 1448;
pub const EINK_GRAY4_BYTES: usize = (@as(usize, EINK_WIDTH) * @as(usize, EINK_HEIGHT)) / 2;
pub const MAX_IMAGE_DIM: u16 = 8192;

pub const DecodeError = error{
    UnsupportedFormat,
    UnsupportedProgressive,
    UnsupportedArithmetic,
    UnsupportedColorSpace,
    UnsupportedInterlaced,
    UnsupportedBitDepth,
    InvalidJpeg,
    InvalidPng,
    InvalidPgm,
    InvalidDeflate,
    TruncatedInput,
    BufferTooSmall,
    InvalidDimensions,
    InvalidCropRect,
    IoFailed,
};

pub const ImageFormat = enum(u8) { unknown = 0, jpeg = 1, png = 2, pgm = 3 };
pub const ImageInfo = struct { format: ImageFormat, width: u16, height: u16, components: u8 };
pub const DitherMode = enum(u8) { bayer4x4 = 0, floyd_steinberg = 1, nearest = 2 };
pub const ScaleMode = enum(u8) { fit_contain = 0, fit_cover = 1, stretch = 2 };
pub const CropRect = struct { x: u16 = 0, y: u16 = 0, w: u16 = 0, h: u16 = 0 };
pub const ZoomViewport = struct { scale_pct: u16 = 100, pan_x: i32 = 0, pan_y: i32 = 0 };
pub const Gray8Image = struct { width: u16, height: u16, pixels: []const u8 };

pub const DecodeOptions = struct {
    crop: ?CropRect = null,
    dither: DitherMode = .bayer4x4,
    scale_mode: ScaleMode = .fit_contain,
    bg_gray4: u4 = 15,
    zoom: ZoomViewport = .{},
    /// Required for `.floyd_steinberg`: at least `2 * dst_rect.w` signed error cells.
    fs_error_buf: ?[]i16 = null,
};

/// Zero-heap host callback for streaming a single CBZ page entry into caller scratch.
pub const CbzPageLoaderHook = struct {
    ctx: ?*anyopaque = null,
    read_entry: *const fn (ctx: ?*anyopaque, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8,
    pub fn loadPage(self: CbzPageLoaderHook, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8 {
        return self.read_entry(self.ctx, entry_offset, compressed_size, dst);
    }
};

pub const SpreadPageRef = struct { entry_offset: u64, compressed_size: u32, crop: ?CropRect = null };

pub const SpreadOptions = struct {
    rtl: bool = true,
    gutter_gap_px: u16 = 0,
    gutter_crop_pct: u8 = 0,
    dither: DitherMode = .bayer4x4,
    bg_gray4: u4 = 15,
    fs_error_buf: ?[]i16 = null,
};

const PNG_SIG = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

/// Detects JPEG, PNG, or binary PGM (P5) from leading magic bytes.
pub fn detectFormat(bytes: []const u8) ImageFormat {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], &PNG_SIG)) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (bytes.len >= 3 and bytes[0] == 'P' and bytes[1] == '5' and isAsciiSpace(bytes[2])) return .pgm;
    return .unknown;
}

/// Parses format, dimensions, and component count without decoding image pixels.
pub noinline fn probeHeader(bytes: []const u8) DecodeError!ImageInfo {
    return switch (detectFormat(bytes)) {
        .jpeg => blk: {
            var st: JpegState = undefined;
            try parseJpegMarkers(bytes, true, &st);
            break :blk .{ .format = .jpeg, .width = st.width, .height = st.height, .components = st.num_comps };
        },
        .png => blk: {
            const hdr = try parsePngHeader(bytes);
            break :blk .{ .format = .png, .width = hdr.width, .height = hdr.height, .components = hdr.bpp };
        },
        .pgm => blk: {
            const hdr = try parsePgmHeader(bytes);
            break :blk .{ .format = .pgm, .width = hdr.width, .height = hdr.height, .components = 1 };
        },
        .unknown => error.UnsupportedFormat,
    };
}

/// Decodes JPEG, PNG, or PGM P5 into 8-bit grayscale luma inside `dst_gray8`.
/// `decode_scratch` is used by PNG DEFLATE/unfiltering (`>= height * (1 + width * bpp)`).
pub fn decodeToGray8(bytes: []const u8, dst_gray8: []u8, decode_scratch: []u8) DecodeError!Gray8Image {
    return switch (detectFormat(bytes)) {
        .jpeg => decodeJpegToGray8(bytes, dst_gray8),
        .png => decodePngToGray8(bytes, dst_gray8, decode_scratch),
        .pgm => decodePgmToGray8(bytes, dst_gray8),
        .unknown => error.UnsupportedFormat,
    };
}

/// Decodes an image and scales/dithers it directly into `dst_rect` on `dst`.
pub fn decodeImageToGray4(bytes: []const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: DecodeOptions) DecodeError!ImageInfo {
    const info = try probeHeader(bytes);
    const img = try decodeToGray8(bytes, gray8_scratch, decode_scratch);
    try scaleAndDitherToSurface(img, dst, dst_rect, opts);
    return info;
}

/// Convenience entry point targeting a raw packed `gray4` SDRAM buffer (e.g. 1072x1448).
pub fn decodeImageToGray4Buffer(bytes: []const u8, out_gray4: []u8, dst_w: u16, dst_h: u16, gray8_scratch: []u8, decode_scratch: []u8, opts: DecodeOptions) DecodeError!ImageInfo {
    if (dst_w == 0 or dst_h == 0) return error.InvalidDimensions;
    const needed: usize = ui_gfx.Surface.bytesPerRow(dst_w, .gray4) * @as(usize, dst_h);
    if (out_gray4.len < needed) return error.BufferTooSmall;
    var surf = ui_gfx.Surface.init(dst_w, dst_h, out_gray4[0..needed], .gray4);
    return decodeImageToGray4(bytes, &surf, surf.bounds(), gray8_scratch, decode_scratch, opts);
}

fn renderSpreadHalf(raw: []const u8, explicit_crop: ?CropRect, is_left_slot: ?bool, dst: *ui_gfx.Surface, rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const img = try decodeToGray8(raw, gray8_scratch, decode_scratch);
    const crop = explicit_crop orelse if (is_left_slot) |is_left|
        computeInnerGutterCrop(img.width, img.height, opts.gutter_crop_pct, is_left)
    else
        null;
    try scaleAndDitherToSurface(img, dst, rect, .{
        .crop = crop,
        .dither = opts.dither,
        .scale_mode = .fit_contain,
        .bg_gray4 = opts.bg_gray4,
        .fs_error_buf = opts.fs_error_buf,
    });
}

fn splitSpreadRects(cl: ui_gfx.Rect, gap_px: u16) ?struct { left: ui_gfx.Rect, right: ui_gfx.Rect } {
    const gap = @min(gap_px, cl.w -| 2);
    const half_w = (cl.w -| gap) / 2;
    if (half_w == 0) return null;
    return .{
        .left = ui_gfx.Rect.init(cl.x, cl.y, half_w, cl.h),
        .right = ui_gfx.Rect.init(cl.x +| half_w +| gap, cl.y, cl.w -| half_w -| gap, cl.h),
    };
}

/// Composites explicit visual `left_bytes` and/or `right_bytes` pages onto `dst_rect`.
/// When both pages are present, applies inner-gutter cropping if `opts.gutter_crop_pct > 0`.
pub fn compositeSpreadToSurface(left_bytes: ?[]const u8, right_bytes: ?[]const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    if (left_bytes != null and right_bytes != null) {
        const rects = splitSpreadRects(cl, opts.gutter_gap_px) orelse return;
        try renderSpreadHalf(left_bytes.?, null, true, dst, rects.left, gray8_scratch, decode_scratch, opts);
        try renderSpreadHalf(right_bytes.?, null, false, dst, rects.right, gray8_scratch, decode_scratch, opts);
    } else if (left_bytes orelse right_bytes) |solo| {
        try renderSpreadHalf(solo, null, null, dst, cl, gray8_scratch, decode_scratch, opts);
    }
}

/// Composites reading-order `primary_bytes` + optional `secondary_bytes` using `opts.rtl`.
pub fn compositeSpreadOrdered(primary_bytes: []const u8, secondary_bytes: ?[]const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    if (secondary_bytes) |sec| {
        if (opts.rtl) return compositeSpreadToSurface(sec, primary_bytes, dst, dst_rect, gray8_scratch, decode_scratch, opts);
        return compositeSpreadToSurface(primary_bytes, sec, dst, dst_rect, gray8_scratch, decode_scratch, opts);
    }
    return compositeSpreadToSurface(primary_bytes, null, dst, dst_rect, gray8_scratch, decode_scratch, opts);
}

/// Streams one page at a time via `CbzPageLoaderHook` and composites a solo or RTL/LTR spread.
pub fn loadAndCompositeSpread(hook: CbzPageLoaderHook, primary_page: SpreadPageRef, secondary_page: ?SpreadPageRef, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, io_scratch: []u8, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    if (secondary_page) |sec| {
        const rects = splitSpreadRects(cl, opts.gutter_gap_px) orelse return;
        const left_ref = if (opts.rtl) sec else primary_page;
        const right_ref = if (opts.rtl) primary_page else sec;
        const left_raw = try hook.loadPage(left_ref.entry_offset, left_ref.compressed_size, io_scratch);
        try renderSpreadHalf(left_raw, left_ref.crop, true, dst, rects.left, gray8_scratch, decode_scratch, opts);
        const right_raw = try hook.loadPage(right_ref.entry_offset, right_ref.compressed_size, io_scratch);
        try renderSpreadHalf(right_raw, right_ref.crop, false, dst, rects.right, gray8_scratch, decode_scratch, opts);
    } else {
        const raw = try hook.loadPage(primary_page.entry_offset, primary_page.compressed_size, io_scratch);
        try renderSpreadHalf(raw, primary_page.crop, null, dst, cl, gray8_scratch, decode_scratch, opts);
    }
}

fn computeInnerGutterCrop(w: u16, h: u16, pct: u8, is_left_slot: bool) ?CropRect {
    if (pct == 0 or w <= 1 or h == 0) return null;
    const crop_px: u16 = @intCast((@as(u32, w) * @as(u32, @min(pct, 20))) / 100);
    if (crop_px == 0) return null;
    const usable_w: u16 = @max(w -| crop_px, 1);
    return if (is_left_slot) .{ .x = 0, .y = 0, .w = usable_w, .h = h } else .{ .x = @min(crop_px, w - 1), .y = 0, .w = usable_w, .h = h };
}

inline fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}
inline fn readU16Be(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .big);
}
inline fn readU32Be(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .big);
}
inline fn rgbToLuma(r: u8, g: u8, b: u8) u8 {
    return @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
}

inline fn blendOverWhite(luma: u8, alpha: u8) u8 {
    if (alpha == 255) return luma;
    if (alpha == 0) return 255;
    return @intCast((@as(u16, luma) * alpha + 255 * @as(u16, 255 - alpha) + 127) / 255);
}

// --- PGM (P5) Binary Grayscale Decoder ---

const PgmHeader = struct { width: u16, height: u16, maxval: u8, data_offset: usize };

fn parsePgmToken(bytes: []const u8, pos: *usize) DecodeError!u32 {
    while (pos.* < bytes.len) {
        const c = bytes[pos.*];
        if (isAsciiSpace(c)) {
            pos.* += 1;
        } else if (c == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') : (pos.* += 1) {}
        } else break;
    }
    if (pos.* >= bytes.len) return error.TruncatedInput;
    const start = pos.*;
    var val: u32 = 0;
    while (pos.* < bytes.len and bytes[pos.*] >= '0' and bytes[pos.*] <= '9') : (pos.* += 1) {
        if (val > 100_000) return error.InvalidPgm;
        val = val * 10 + (bytes[pos.*] - '0');
    }
    return if (pos.* == start) error.InvalidPgm else val;
}

fn parsePgmHeader(bytes: []const u8) DecodeError!PgmHeader {
    if (bytes.len < 3 or bytes[0] != 'P' or bytes[1] != '5' or !isAsciiSpace(bytes[2])) return error.InvalidPgm;
    var pos: usize = 2;
    const w = try parsePgmToken(bytes, &pos);
    const h = try parsePgmToken(bytes, &pos);
    const maxv = try parsePgmToken(bytes, &pos);
    if (w == 0 or h == 0 or maxv == 0) return error.InvalidPgm;
    if (w > MAX_IMAGE_DIM or h > MAX_IMAGE_DIM) return error.InvalidDimensions;
    if (maxv > 255) return error.UnsupportedBitDepth;
    if (pos >= bytes.len or !isAsciiSpace(bytes[pos])) return error.InvalidPgm;
    return .{ .width = @intCast(w), .height = @intCast(h), .maxval = @intCast(maxv), .data_offset = pos + 1 };
}

/// Decodes a binary PGM (`P5`) grayscale image into 8-bit luma inside `dst_gray8`.
pub noinline fn decodePgmToGray8(bytes: []const u8, dst_gray8: []u8) DecodeError!Gray8Image {
    const hdr = try parsePgmHeader(bytes);
    const px_count: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
    if (bytes.len - hdr.data_offset < px_count) return error.TruncatedInput;
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    const src = bytes[hdr.data_offset .. hdr.data_offset + px_count];
    if (hdr.maxval == 255) {
        @memcpy(dst_gray8[0..px_count], src);
    } else {
        const half: u16 = hdr.maxval / 2;
        for (src, 0..) |v, idx| dst_gray8[idx] = @intCast((@as(u16, @min(v, hdr.maxval)) * 255 + half) / hdr.maxval);
    }
    return .{ .width = hdr.width, .height = hdr.height, .pixels = dst_gray8[0..px_count] };
}

// --- PNG Decoder (Gray / Gray+Alpha / RGB / RGBA, RFC 1951 DEFLATE, All Filters) ---

const PngHeader = struct { width: u16, height: u16, color_type: u8, bpp: u8 };

fn parsePngHeader(bytes: []const u8) DecodeError!PngHeader {
    if (bytes.len < 33) return error.TruncatedInput;
    if (!std.mem.eql(u8, bytes[0..8], &PNG_SIG)) return error.InvalidPng;
    if (readU32Be(bytes, 8) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    if (std.hash.Crc32.hash(bytes[12..29]) != readU32Be(bytes, 29)) return error.InvalidPng;
    const w = readU32Be(bytes, 16);
    const h = readU32Be(bytes, 20);
    if (w == 0 or h == 0) return error.InvalidPng;
    if (w > MAX_IMAGE_DIM or h > MAX_IMAGE_DIM) return error.InvalidDimensions;
    if (bytes[26] != 0 or bytes[27] != 0) return error.InvalidPng;
    if (bytes[28] == 1) return error.UnsupportedInterlaced;
    if (bytes[28] != 0) return error.InvalidPng;
    if (bytes[24] != 8) return error.UnsupportedBitDepth;
    const bpp: u8 = switch (bytes[25]) {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.UnsupportedColorSpace,
    };
    return .{ .width = @intCast(w), .height = @intCast(h), .color_type = bytes[25], .bpp = bpp };
}

const PngIdatReader = struct {
    png_bytes: []const u8,
    chunk_pos: usize = 8,
    idat_cur: usize = 0,
    idat_end: usize = 0,
    buf: [64]u8 = undefined,
    reader: std.Io.Reader = undefined,
    fn ioReader(self: *PngIdatReader) *std.Io.Reader {
        self.reader = .{ .vtable = &.{ .stream = streamIdat }, .buffer = &self.buf, .seek = 0, .end = 0 };
        return &self.reader;
    }
    fn streamIdat(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *PngIdatReader = @alignCast(@fieldParentPtr("reader", r));
        while (self.idat_cur >= self.idat_end) {
            if (self.chunk_pos + 12 > self.png_bytes.len) return error.EndOfStream;
            const len: u64 = readU32Be(self.png_bytes, self.chunk_pos);
            const ctype = self.png_bytes[self.chunk_pos + 4 .. self.chunk_pos + 8];
            const d0: u64 = @as(u64, self.chunk_pos) + 8;
            const next_pos: u64 = d0 + len + 4;
            if (next_pos > self.png_bytes.len or std.mem.eql(u8, ctype, "IEND")) {
                self.chunk_pos = self.png_bytes.len;
                return error.EndOfStream;
            }
            self.chunk_pos = @intCast(next_pos);
            if (std.mem.eql(u8, ctype, "IDAT") and len > 0) {
                self.idat_cur = @intCast(d0);
                self.idat_end = @intCast(d0 + len);
            }
        }
        const avail = self.png_bytes[self.idat_cur..self.idat_end];
        const written = try w.write(avail[0..limit.minInt(avail.len)]);
        self.idat_cur += written;
        return written;
    }
};

fn validatePngChunksAndZlibHeader(bytes: []const u8) DecodeError!void {
    var pos: u64 = 8;
    var saw_idat = false;
    var saw_iend = false;
    var z_head: [2]u8 = undefined;
    var z_got: usize = 0;
    while (pos + 12 <= bytes.len) {
        const cur: usize = @intCast(pos);
        const len: u64 = readU32Be(bytes, cur);
        const d0: u64 = pos + 8;
        const crc_pos: u64 = d0 + len;
        if (crc_pos + 4 > bytes.len) return error.TruncatedInput;
        const ctype = bytes[cur + 4 .. cur + 8];
        const is_idat = std.mem.eql(u8, ctype, "IDAT");
        const is_iend = std.mem.eql(u8, ctype, "IEND");
        if ((is_idat or is_iend) and std.hash.Crc32.hash(bytes[cur + 4 .. @intCast(crc_pos)]) != readU32Be(bytes, @intCast(crc_pos))) {
            return error.InvalidPng;
        }
        if (is_idat) {
            saw_idat = true;
            var i: usize = @intCast(d0);
            while (i < @as(usize, @intCast(crc_pos)) and z_got < 2) : (i += 1) {
                z_head[z_got] = bytes[i];
                z_got += 1;
            }
        } else if (is_iend) {
            saw_iend = true;
            break;
        }
        pos = crc_pos + 4;
    }
    if (!saw_idat or !saw_iend or z_got < 2) return error.TruncatedInput;
    if ((z_head[0] & 0x0F) != 8 or (z_head[0] >> 4) > 7 or (z_head[1] & 0x20) != 0) return error.InvalidDeflate;
    if ((@as(u16, z_head[0]) * 256 + z_head[1]) % 31 != 0) return error.InvalidDeflate;
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// Decodes an 8-bit non-interlaced PNG (gray, gray+alpha, RGB, RGBA) into 8-bit luma.
/// `scratch` must be at least `height * (1 + width * bpp)` bytes.
pub noinline fn decodePngToGray8(bytes: []const u8, dst_gray8: []u8, scratch: []u8) DecodeError!Gray8Image {
    const hdr = try parsePngHeader(bytes);
    try validatePngChunksAndZlibHeader(bytes);
    const px_count: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
    const row_bytes: usize = @as(usize, hdr.width) * @as(usize, hdr.bpp);
    const raw_size: usize = @as(usize, hdr.height) * (1 + row_bytes);
    if (dst_gray8.len < px_count or scratch.len < raw_size) return error.BufferTooSmall;
    var idat_src = PngIdatReader{ .png_bytes = bytes };
    var decomp = std.compress.flate.Decompress.init(idat_src.ioReader(), .zlib, &.{});
    var out_writer = std.Io.Writer.fixed(scratch[0..raw_size]);
    const written = decomp.reader.streamRemaining(&out_writer) catch |err| switch (err) {
        error.WriteFailed => return error.InvalidPng,
        error.ReadFailed => {
            if (decomp.err) |e| if (e == error.EndOfStream) return error.TruncatedInput;
            return error.InvalidDeflate;
        },
    };
    if (written != raw_size) return error.InvalidPng;
    if (std.hash.Adler32.hash(scratch[0..raw_size]) != decomp.container_metadata.zlib.adler) return error.InvalidDeflate;
    const stride = 1 + row_bytes;
    const bpp: usize = hdr.bpp;
    for (0..hdr.height) |y| {
        const rs = y * stride;
        const cur = scratch[rs + 1 .. rs + stride];
        const prev = if (y > 0) scratch[(y - 1) * stride + 1 .. y * stride] else cur;
        switch (scratch[rs]) {
            0 => {},
            1 => for (bpp..row_bytes) |i| {
                cur[i] +%= cur[i - bpp];
            },
            2 => if (y > 0) for (0..row_bytes) |i| {
                cur[i] +%= prev[i];
            },
            3 => for (0..row_bytes) |i| {
                const l: u16 = if (i >= bpp) cur[i - bpp] else 0;
                const u: u16 = if (y > 0) prev[i] else 0;
                cur[i] +%= @intCast((l + u) >> 1);
            },
            4 => for (0..row_bytes) |i| {
                const l: u8 = if (i >= bpp) cur[i - bpp] else 0;
                const u: u8 = if (y > 0) prev[i] else 0;
                const ul: u8 = if (y > 0 and i >= bpp) prev[i - bpp] else 0;
                cur[i] +%= paethPredictor(l, u, ul);
            },
            else => return error.InvalidPng,
        }
        const dst_row = dst_gray8[y * hdr.width .. (y + 1) * hdr.width];
        switch (hdr.color_type) {
            0 => @memcpy(dst_row, cur),
            2 => for (0..hdr.width) |x| {
                dst_row[x] = rgbToLuma(cur[x * 3], cur[x * 3 + 1], cur[x * 3 + 2]);
            },
            4 => for (0..hdr.width) |x| {
                dst_row[x] = blendOverWhite(cur[x * 2], cur[x * 2 + 1]);
            },
            6 => for (0..hdr.width) |x| {
                dst_row[x] = blendOverWhite(rgbToLuma(cur[x * 4], cur[x * 4 + 1], cur[x * 4 + 2]), cur[x * 4 + 3]);
            },
            else => unreachable,
        }
    }
    return .{ .width = hdr.width, .height = hdr.height, .pixels = dst_gray8[0..px_count] };
}

// --- Baseline JPEG Decoder (SOF0, DHT, DQT, DRI, SOS -> Integer 8x8 IDCT) ---

const ZIGZAG = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const IDCT_COS: [8][8]i32 = blk: {
    @setEvalBranchQuota(10_000);
    var tbl: [8][8]i32 = undefined;
    for (0..8) |u| {
        const alpha: f64 = if (u == 0) 1.0 / @sqrt(8.0) else 0.5;
        for (0..8) |x| {
            const angle = @as(f64, @floatFromInt(2 * x + 1)) * @as(f64, @floatFromInt(u)) * std.math.pi / 16.0;
            tbl[u][x] = @intFromFloat(@round(alpha * @cos(angle) * 2048.0));
        }
    }
    break :blk tbl;
};

const JpegHuff = struct {
    defined: bool = false,
    counts: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),
    fn build(self: *JpegHuff, bits: *const [16]u8, syms: []const u8) DecodeError!void {
        self.counts = @splat(0);
        var total: usize = 0;
        var space: i32 = 1;
        for (1..17) |len| {
            const c = bits[len - 1];
            self.counts[len] = c;
            total += c;
            space = (space << 1) - @as(i32, c);
            if (space < 0) return error.InvalidJpeg;
        }
        if (total != syms.len or total > 256) return error.InvalidJpeg;
        @memcpy(self.symbols[0..total], syms);
        self.defined = true;
    }
    fn decode(self: *const JpegHuff, br: *JpegBitReader) DecodeError!u8 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            code = (code << 1) | @as(i32, try br.readBit());
            const count: i32 = self.counts[len];
            if (code - count < first) return self.symbols[index + @as(usize, @intCast(code - first))];
            index += @as(usize, @intCast(count));
            first = (first + count) << 1;
        }
        return error.InvalidJpeg;
    }
};

const JpegBitReader = struct {
    src: []const u8,
    pos: usize,
    bit_buf: u32 = 0,
    bit_cnt: u6 = 0,
    marker_hit: u8 = 0,
    fn fillByte(self: *JpegBitReader) DecodeError!void {
        var b: u8 = 0;
        if (self.marker_hit == 0) {
            if (self.pos >= self.src.len) return error.TruncatedInput;
            b = self.src[self.pos];
            self.pos += 1;
            if (b == 0xFF) {
                while (self.pos < self.src.len and self.src[self.pos] == 0xFF) : (self.pos += 1) {}
                if (self.pos >= self.src.len) return error.TruncatedInput;
                const next = self.src[self.pos];
                self.pos += 1;
                if (next != 0x00) {
                    self.marker_hit = next;
                    b = 0;
                }
            }
        }
        self.bit_buf = (self.bit_buf << 8) | b;
        self.bit_cnt += 8;
    }
    fn readBit(self: *JpegBitReader) DecodeError!u1 {
        if (self.bit_cnt == 0) try self.fillByte();
        self.bit_cnt -= 1;
        return @truncate(self.bit_buf >> @as(u5, @intCast(self.bit_cnt)));
    }
    fn receiveExtend(self: *JpegBitReader, n: u5) DecodeError!i32 {
        if (n == 0) return 0;
        while (self.bit_cnt < n) try self.fillByte();
        self.bit_cnt -= n;
        const v: i32 = @intCast((self.bit_buf >> @as(u5, @intCast(self.bit_cnt))) & ((@as(u32, 1) << n) - 1));
        return if (v < (@as(i32, 1) << (n - 1))) v - ((@as(i32, 1) << n) - 1) else v;
    }
    fn consumeRestart(self: *JpegBitReader, expected_rst: u3) DecodeError!void {
        self.bit_buf = 0;
        self.bit_cnt = 0;
        const expected: u8 = 0xD0 + @as(u8, expected_rst);
        if (self.marker_hit != 0) {
            const m = self.marker_hit;
            self.marker_hit = 0;
            return if (m == expected) {} else error.InvalidJpeg;
        }
        while (self.pos < self.src.len and self.src[self.pos] == 0xFF) : (self.pos += 1) {}
        if (self.pos >= self.src.len) return error.TruncatedInput;
        if (self.src[self.pos] != expected) return error.InvalidJpeg;
        self.pos += 1;
    }
};

const JpegComp = struct { id: u8 = 0, h_samp: u8 = 1, v_samp: u8 = 1, qt_id: u8 = 0, dc_tbl: u8 = 0, ac_tbl: u8 = 0 };

const JpegState = struct {
    width: u16 = 0,
    height: u16 = 0,
    num_comps: u8 = 0,
    has_sof: bool = false,
    comps: [3]JpegComp = @splat(.{}),
    qts: [4][64]u8 = @splat(@splat(0)),
    qt_defined: [4]bool = @splat(false),
    dc_huff: [4]JpegHuff = @splat(.{}),
    ac_huff: [4]JpegHuff = @splat(.{}),
    restart_interval: u16 = 0,
    scan_order: [3]u8 = .{ 0, 1, 2 },
    scan_comps: u8 = 0,
    sos_data_pos: usize = 0,
};

noinline fn parseJpegMarkers(bytes: []const u8, stop_at_sof: bool, st: *JpegState) DecodeError!void {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    st.* = .{};
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xFF) return error.InvalidJpeg;
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) return error.TruncatedInput;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xD9) return error.TruncatedInput;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos + 2 > bytes.len) return error.TruncatedInput;
        const seg_len: usize = readU16Be(bytes, pos);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.TruncatedInput;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;
        switch (marker) {
            0xC0 => {
                if (seg.len < 6) return error.InvalidJpeg;
                if (seg[0] != 8) return error.UnsupportedBitDepth;
                const h = readU16Be(seg, 1);
                const w = readU16Be(seg, 3);
                if (w == 0 or h == 0) return error.InvalidJpeg;
                if (w > MAX_IMAGE_DIM or h > MAX_IMAGE_DIM) return error.InvalidDimensions;
                const nf = seg[5];
                if (nf != 1 and nf != 3) return error.UnsupportedColorSpace;
                if (seg.len != 6 + @as(usize, nf) * 3) return error.InvalidJpeg;
                st.width = w;
                st.height = h;
                st.num_comps = nf;
                for (0..nf) |i| {
                    const hs = seg[7 + i * 3] >> 4;
                    const vs = seg[7 + i * 3] & 0x0F;
                    const qid = seg[8 + i * 3];
                    if (hs == 0 or hs > 4 or vs == 0 or vs > 4 or qid >= 4) return error.InvalidJpeg;
                    st.comps[i] = .{ .id = seg[6 + i * 3], .h_samp = hs, .v_samp = vs, .qt_id = qid };
                }
                if (nf == 3 and (st.comps[0].h_samp > 2 or st.comps[0].v_samp > 2 or
                    st.comps[1].h_samp != 1 or st.comps[1].v_samp != 1 or
                    st.comps[2].h_samp != 1 or st.comps[2].v_samp != 1)) return error.UnsupportedColorSpace;
                st.has_sof = true;
                if (stop_at_sof) return;
            },
            0xC2, 0xC6, 0xCA, 0xCE => return error.UnsupportedProgressive,
            0xC9, 0xCB, 0xCC, 0xCD, 0xCF => return error.UnsupportedArithmetic,
            0xC1, 0xC3, 0xC5, 0xC7 => return error.UnsupportedFormat,
            0xDB => {
                var off: usize = 0;
                while (off < seg.len) {
                    if ((seg[off] >> 4) != 0) return error.UnsupportedBitDepth;
                    const tq = seg[off] & 0x0F;
                    off += 1;
                    if (tq >= 4 or off + 64 > seg.len) return error.InvalidJpeg;
                    @memcpy(&st.qts[tq], seg[off .. off + 64]);
                    st.qt_defined[tq] = true;
                    off += 64;
                }
            },
            0xC4 => {
                var off: usize = 0;
                while (off < seg.len) {
                    if (off + 17 > seg.len) return error.InvalidJpeg;
                    const tc = seg[off] >> 4;
                    const th = seg[off] & 0x0F;
                    if (tc > 1 or th >= 4) return error.InvalidJpeg;
                    const bits_ptr: *const [16]u8 = @ptrCast(seg[off + 1 .. off + 17].ptr);
                    var sum: usize = 0;
                    for (bits_ptr) |b| sum += b;
                    off += 17;
                    if (off + sum > seg.len) return error.InvalidJpeg;
                    if (tc == 0) try st.dc_huff[th].build(bits_ptr, seg[off .. off + sum]) else try st.ac_huff[th].build(bits_ptr, seg[off .. off + sum]);
                    off += sum;
                }
            },
            0xDD => {
                if (seg.len != 2) return error.InvalidJpeg;
                st.restart_interval = readU16Be(seg, 0);
            },
            0xDA => {
                if (!st.has_sof or seg.len < 4) return error.InvalidJpeg;
                const ns = seg[0];
                if (ns != st.num_comps or seg.len != 4 + @as(usize, ns) * 2) return error.InvalidJpeg;
                st.scan_comps = ns;
                for (0..ns) |i| {
                    const cs = seg[1 + i * 2];
                    const dc_id = seg[2 + i * 2] >> 4;
                    const ac_id = seg[2 + i * 2] & 0x0F;
                    if (dc_id >= 4 or ac_id >= 4 or !st.dc_huff[dc_id].defined or !st.ac_huff[ac_id].defined) return error.InvalidJpeg;
                    var matched: ?u8 = null;
                    for (0..st.num_comps) |ci| {
                        if (st.comps[ci].id == cs) {
                            matched = @intCast(ci);
                            st.comps[ci].dc_tbl = dc_id;
                            st.comps[ci].ac_tbl = ac_id;
                            break;
                        }
                    }
                    st.scan_order[i] = matched orelse return error.InvalidJpeg;
                }
                const tail = 1 + @as(usize, ns) * 2;
                if (seg[tail] != 0 or seg[tail + 1] != 63 or seg[tail + 2] != 0) return error.UnsupportedProgressive;
                st.sos_data_pos = pos;
                return;
            },
            else => {},
        }
    }
    return error.TruncatedInput;
}

fn decodeJpegBlock(br: *JpegBitReader, dc_h: *const JpegHuff, ac_h: *const JpegHuff, qt: *const [64]u8, dc_pred: *i32, out_coeffs: ?*[64]i32) DecodeError!u8 {
    const dc_cat = try dc_h.decode(br);
    if (dc_cat > 11) return error.InvalidJpeg;
    const next_dc: i64 = @as(i64, dc_pred.*) + @as(i64, try br.receiveExtend(@intCast(dc_cat)));
    dc_pred.* = @intCast(std.math.clamp(next_dc, -65536, 65535));
    if (out_coeffs) |blk| {
        blk.* = @splat(0);
        blk[0] = @intCast(std.math.clamp(@as(i64, dc_pred.*) * @as(i64, qt[0]), -32768, 32767));
    }
    var last_nz: u8 = 0;
    var k: usize = 1;
    while (k < 64) {
        const rs = try ac_h.decode(br);
        if (rs == 0x00) break;
        const size: u8 = rs & 0x0F;
        if (size == 0) {
            if (rs != 0xF0) return error.InvalidJpeg;
            k += 16;
            if (k > 64) return error.InvalidJpeg;
            continue;
        }
        if (size > 10) return error.InvalidJpeg;
        k += rs >> 4;
        if (k >= 64) return error.InvalidJpeg;
        const val = try br.receiveExtend(@intCast(size));
        if (out_coeffs) |blk| blk[ZIGZAG[k]] = std.math.clamp(val * @as(i32, qt[k]), -32768, 32767);
        last_nz = @intCast(k);
        k += 1;
    }
    return last_nz;
}

fn idct8x8ToGray8(coeffs: *const [64]i32, last_nz: u8, out: *[64]u8) void {
    if (last_nz == 0) {
        @memset(out, @intCast(std.math.clamp(((coeffs[0] + 4) >> 3) + 128, 0, 255)));
        return;
    }
    var tmp: [64]i32 = undefined;
    for (0..8) |y| {
        const row = coeffs[y * 8 ..][0..8];
        for (0..8) |x| {
            var sum: i32 = 0;
            for (0..8) |u| {
                if (row[u] != 0) sum += row[u] * IDCT_COS[u][x];
            }
            tmp[y * 8 + x] = std.math.clamp((sum + 128) >> 8, -65536, 65535);
        }
    }
    for (0..8) |x| {
        for (0..8) |y| {
            var sum: i32 = 0;
            for (0..8) |v| {
                if (tmp[v * 8 + x] != 0) sum += tmp[v * 8 + x] * IDCT_COS[v][y];
            }
            out[y * 8 + x] = @intCast(std.math.clamp(((sum + (1 << 13)) >> 14) + 128, 0, 255));
        }
    }
}

/// Decodes a baseline SOF0 JPEG (grayscale or YCbCr 4:4:4/4:2:2/4:2:0) into 8-bit luma.
pub noinline fn decodeJpegToGray8(bytes: []const u8, dst_gray8: []u8) DecodeError!Gray8Image {
    var st: JpegState = undefined;
    try parseJpegMarkers(bytes, false, &st);
    const px_count: usize = @as(usize, st.width) * @as(usize, st.height);
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    for (0..st.num_comps) |ci| {
        if (!st.qt_defined[st.comps[ci].qt_id]) return error.InvalidJpeg;
    }
    const mcu_w: usize = (if (st.num_comps == 1) @as(usize, 1) else st.comps[0].h_samp) * 8;
    const mcu_h: usize = (if (st.num_comps == 1) @as(usize, 1) else st.comps[0].v_samp) * 8;
    const mcus_x: usize = (@as(usize, st.width) + mcu_w - 1) / mcu_w;
    const mcus_y: usize = (@as(usize, st.height) + mcu_h - 1) / mcu_h;
    const total_mcus = mcus_x * mcus_y;
    var br = JpegBitReader{ .src = bytes, .pos = st.sos_data_pos };
    var dc_pred = [3]i32{ 0, 0, 0 };
    var coeffs: [64]i32 = undefined;
    var block_px: [64]u8 = undefined;
    var mcu_idx: usize = 0;
    var rst_idx: u3 = 0;
    for (0..mcus_y) |my| {
        for (0..mcus_x) |mx| {
            for (0..st.scan_comps) |si| {
                const ci = st.scan_order[si];
                const c = st.comps[ci];
                const v_cnt: usize = if (st.num_comps == 1) 1 else c.v_samp;
                const h_cnt: usize = if (st.num_comps == 1) 1 else c.h_samp;
                for (0..v_cnt) |bv| {
                    for (0..h_cnt) |bh| {
                        const out_ptr: ?*[64]i32 = if (ci == 0) &coeffs else null;
                        const last_nz = try decodeJpegBlock(&br, &st.dc_huff[c.dc_tbl], &st.ac_huff[c.ac_tbl], &st.qts[c.qt_id], &dc_pred[ci], out_ptr);
                        if (ci == 0) {
                            idct8x8ToGray8(&coeffs, last_nz, &block_px);
                            const bx = mx * mcu_w + bh * 8;
                            const by = my * mcu_h + bv * 8;
                            const cw = @min(@as(usize, 8), @as(usize, st.width) -| bx);
                            const ch = @min(@as(usize, 8), @as(usize, st.height) -| by);
                            for (0..ch) |ry| {
                                const dst_off = (by + ry) * @as(usize, st.width) + bx;
                                @memcpy(dst_gray8[dst_off .. dst_off + cw], block_px[ry * 8 .. ry * 8 + cw]);
                            }
                        }
                    }
                }
            }
            mcu_idx += 1;
            if (st.restart_interval > 0 and mcu_idx < total_mcus and (mcu_idx % st.restart_interval) == 0) {
                try br.consumeRestart(rst_idx);
                rst_idx +%= 1;
                dc_pred = .{ 0, 0, 0 };
            }
        }
    }
    return .{ .width = st.width, .height = st.height, .pixels = dst_gray8[0..px_count] };
}

// --- 4-bit E-Ink Dithered Scaler (Area/Bilinear + Bayer 4x4 / Floyd-Steinberg) ---

const FP_SHIFT = 16;
const FP_ONE: u64 = 1 << FP_SHIFT;

const SamplePlan = struct {
    out_rect: ui_gfx.Rect,
    min_x: usize,
    max_x: usize,
    min_y: usize,
    max_y: usize,
    src_x0_fp: u64,
    src_y0_fp: u64,
    step_x_fp: u64,
    step_y_fp: u64,
    downscale: bool,
};

fn buildSamplePlan(src_w: u16, src_h: u16, dst_rect: ui_gfx.Rect, opts: DecodeOptions) DecodeError!SamplePlan {
    const crop = opts.crop orelse CropRect{ .x = 0, .y = 0, .w = src_w, .h = src_h };
    if (crop.w == 0 or crop.h == 0) return error.InvalidCropRect;
    if (@as(u32, crop.x) + @as(u32, crop.w) > src_w or @as(u32, crop.y) + @as(u32, crop.h) > src_h) return error.InvalidCropRect;
    var sx0_fp: u64 = @as(u64, crop.x) << FP_SHIFT;
    var sy0_fp: u64 = @as(u64, crop.y) << FP_SHIFT;
    var sw_fp: u64 = @as(u64, crop.w) << FP_SHIFT;
    var sh_fp: u64 = @as(u64, crop.h) << FP_SHIFT;
    var out_rect = dst_rect;
    const zoom_pct: u32 = std.math.clamp(@as(u32, opts.zoom.scale_pct), 100, 400);
    if (zoom_pct > 100) {
        const vis_w_fp = @max((sw_fp * 100) / zoom_pct, FP_ONE);
        const vis_h_fp = @max((sh_fp * 100) / zoom_pct, FP_ONE);
        const max_pan_x: u64 = @max((@as(u64, dst_rect.w) * zoom_pct) / 100, dst_rect.w) - dst_rect.w;
        const max_pan_y: u64 = @max((@as(u64, dst_rect.h) * zoom_pct) / 100, dst_rect.h) - dst_rect.h;
        const px: u64 = @min(@as(u64, @intCast(@max(opts.zoom.pan_x, 0))), max_pan_x);
        const py: u64 = @min(@as(u64, @intCast(@max(opts.zoom.pan_y, 0))), max_pan_y);
        if (max_pan_x > 0) sx0_fp += ((sw_fp - vis_w_fp) * px) / max_pan_x;
        if (max_pan_y > 0) sy0_fp += ((sh_fp - vis_h_fp) * py) / max_pan_y;
        sw_fp = vis_w_fp;
        sh_fp = vis_h_fp;
    } else if (opts.scale_mode == .fit_contain) {
        if (@as(u64, crop.w) * dst_rect.h >= @as(u64, dst_rect.w) * crop.h) {
            const fh: u16 = @min(@as(u16, @intCast(@max((@as(u64, dst_rect.w) * crop.h + crop.w / 2) / crop.w, 1))), dst_rect.h);
            out_rect = ui_gfx.Rect.init(dst_rect.x, dst_rect.y +| (dst_rect.h -| fh) / 2, dst_rect.w, fh);
        } else {
            const fw: u16 = @min(@as(u16, @intCast(@max((@as(u64, dst_rect.h) * crop.w + crop.h / 2) / crop.h, 1))), dst_rect.w);
            out_rect = ui_gfx.Rect.init(dst_rect.x +| (dst_rect.w -| fw) / 2, dst_rect.y, fw, dst_rect.h);
        }
    } else if (opts.scale_mode == .fit_cover) {
        if (@as(u64, crop.w) * dst_rect.h > @as(u64, dst_rect.w) * crop.h) {
            const new_sw_fp = (sh_fp * dst_rect.w) / dst_rect.h;
            sx0_fp += (sw_fp -| new_sw_fp) / 2;
            sw_fp = new_sw_fp;
        } else if (@as(u64, crop.w) * dst_rect.h < @as(u64, dst_rect.w) * crop.h) {
            const new_sh_fp = (sw_fp * dst_rect.h) / dst_rect.w;
            sy0_fp += (sh_fp -| new_sh_fp) / 2;
            sh_fp = new_sh_fp;
        }
    }
    const step_x_fp = @max(sw_fp / out_rect.w, 1);
    const step_y_fp = @max(sh_fp / out_rect.h, 1);
    return .{
        .out_rect = out_rect,
        .min_x = crop.x,
        .max_x = @as(usize, crop.x) + @as(usize, crop.w) - 1,
        .min_y = crop.y,
        .max_y = @as(usize, crop.y) + @as(usize, crop.h) - 1,
        .src_x0_fp = sx0_fp,
        .src_y0_fp = sy0_fp,
        .step_x_fp = step_x_fp,
        .step_y_fp = step_y_fp,
        .downscale = step_x_fp > FP_ONE or step_y_fp > FP_ONE,
    };
}

const RowCtx = struct { fy: u32, r0: usize, r1: usize, xb: u32 };

inline fn rowCtx(src: Gray8Image, plan: SamplePlan, dy: u16) RowCtx {
    const py_fp: u32 = @truncate((plan.src_y0_fp + @as(u64, dy) * plan.step_y_fp + (plan.step_y_fp >> 1)) -| (FP_ONE >> 1));
    const y0 = std.math.clamp(@as(usize, py_fp >> FP_SHIFT), plan.min_y, plan.max_y);
    return .{ .fy = (py_fp >> 8) & 0xFF, .r0 = y0 * src.width, .r1 = @min(y0 + 1, plan.max_y) * src.width, .xb = @truncate(plan.src_x0_fp + (plan.step_x_fp >> 1)) };
}

inline fn sampleBilinearPx(src: Gray8Image, plan: SamplePlan, rc: RowCtx, px_fp: u32) u8 {
    const x0 = std.math.clamp(@as(usize, px_fp >> FP_SHIFT), plan.min_x, plan.max_x);
    const x1 = @min(x0 + 1, plan.max_x);
    const fx: u32 = (px_fp >> 8) & 0xFF;
    const top = @as(u32, src.pixels[rc.r0 + x0]) * (256 - fx) + @as(u32, src.pixels[rc.r0 + x1]) * fx;
    const bot = @as(u32, src.pixels[rc.r1 + x0]) * (256 - fx) + @as(u32, src.pixels[rc.r1 + x1]) * fx;
    return @intCast((top * (256 - rc.fy) + bot * rc.fy + 32768) >> 16);
}

fn sampleDownscale(src: Gray8Image, plan: SamplePlan, dx: u16, dy: u16) u8 {
    const fx0 = plan.src_x0_fp + @as(u64, dx) * plan.step_x_fp;
    const fy0 = plan.src_y0_fp + @as(u64, dy) * plan.step_y_fp;
    const x0 = std.math.clamp(@as(usize, @intCast(fx0 >> FP_SHIFT)), plan.min_x, plan.max_x);
    const y0 = std.math.clamp(@as(usize, @intCast(fy0 >> FP_SHIFT)), plan.min_y, plan.max_y);
    const x1 = std.math.clamp(@as(usize, @intCast((fx0 + plan.step_x_fp -| 1) >> FP_SHIFT)), x0, plan.max_x);
    const y1 = std.math.clamp(@as(usize, @intCast((fy0 + plan.step_y_fp -| 1) >> FP_SHIFT)), y0, plan.max_y);
    var sum: u64 = 0;
    for (y0..y1 + 1) |sy| for (x0..x1 + 1) |sx| {
        sum += src.pixels[sy * src.width + sx];
    };
    const cnt: u64 = @as(u64, y1 - y0 + 1) * @as(u64, x1 - x0 + 1);
    return @intCast((sum + cnt / 2) / cnt);
}

inline fn addErrClamp(cell: *i16, delta: i32) void {
    cell.* = @intCast(std.math.clamp(@as(i32, cell.*) + delta, -512, 512));
}

/// Scales and dithers an 8-bit grayscale image directly into `dst_rect` on `dst`.
pub noinline fn scaleAndDitherToSurface(src: Gray8Image, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, opts: DecodeOptions) DecodeError!void {
    if (src.width == 0 or src.height == 0) return error.InvalidDimensions;
    if (src.pixels.len < @as(usize, src.width) * @as(usize, src.height)) return error.TruncatedInput;
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    const plan = try buildSamplePlan(src.width, src.height, cl, opts);
    const out = plan.out_rect;
    const use_fs = opts.dither == .floyd_steinberg and dst.format == .gray4;
    if (use_fs and (opts.fs_error_buf == null or opts.fs_error_buf.?.len < @as(usize, out.w) * 2)) return error.BufferTooSmall;
    if (out.x > cl.x or out.y > cl.y or out.w < cl.w or out.h < cl.h) dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    dst.markDirtyLocal(out);
    const step_x32: u32 = @truncate(plan.step_x_fp);
    const half32: u32 = FP_ONE >> 1;
    if (use_fs) {
        const eb = opts.fs_error_buf.?;
        var cur = eb[0..out.w];
        var nxt = eb[out.w .. @as(usize, out.w) * 2];
        @memset(cur, 0);
        for (0..out.h) |dy_u| {
            const dy: u16 = @intCast(dy_u);
            const rc = rowCtx(src, plan, dy);
            var ax = rc.xb;
            @memset(nxt, 0);
            for (0..out.w) |dx_u| {
                const dx: u16 = @intCast(dx_u);
                const s_luma = if (plan.downscale) sampleDownscale(src, plan, dx, dy) else sampleBilinearPx(src, plan, rc, ax -| half32);
                ax +%= step_x32;
                const val: i32 = std.math.clamp(@as(i32, s_luma) + cur[dx], 0, 255);
                const q4: u4 = @intCast((@as(u32, @intCast(val)) * 15 + 127) / 255);
                const diff: i32 = val - @as(i32, q4) * 17;
                const e7 = @divTrunc(diff * 7, 16);
                const e3 = @divTrunc(diff * 3, 16);
                const e5 = @divTrunc(diff * 5, 16);
                if (dx + 1 < out.w) addErrClamp(&cur[dx + 1], e7);
                if (dx > 0) addErrClamp(&nxt[dx - 1], e3);
                addErrClamp(&nxt[dx], e5);
                if (dx + 1 < out.w) addErrClamp(&nxt[dx + 1], diff - e7 - e3 - e5);
                dst.setPixelUncheckedDirty(out.x +| dx, out.y +| dy, ui_gfx.Color.fromGray4(q4));
            }
            std.mem.swap([]i16, &cur, &nxt);
        }
        return;
    }
    const fast_g4 = dst.format == .gray4 and dst.pixels != null and !plan.downscale;
    for (0..out.h) |dy_u| {
        const dy: u16 = @intCast(dy_u);
        const py = out.y +| dy;
        const rc = rowCtx(src, plan, dy);
        var ax = rc.xb;
        if (fast_g4) {
            const gy: usize = @as(usize, dst.clip.y) + py;
            if (gy >= dst.fb_h) continue;
            const row_dst = dst.pixels.?[gy * dst.stride_bytes ..];
            const gx0: usize = @as(usize, dst.clip.x) + out.x;
            for (0..out.w) |dx_u| {
                const gx = gx0 + dx_u;
                const px = out.x +| @as(u16, @intCast(dx_u));
                const luma = sampleBilinearPx(src, plan, rc, ax -| half32);
                ax +%= step_x32;
                if (gx >= dst.fb_w) continue;
                const q4: u8 = if (opts.dither == .bayer4x4) ui_gfx.bayerGray4(px, py, luma) else (luma >> 4);
                const bi = gx >> 1;
                row_dst[bi] = if ((gx & 1) == 0) (row_dst[bi] & 0x0F) | (q4 << 4) else (row_dst[bi] & 0xF0) | q4;
            }
        } else for (0..out.w) |dx_u| {
            const dx: u16 = @intCast(dx_u);
            const px = out.x +| dx;
            const luma = if (plan.downscale) sampleDownscale(src, plan, dx, dy) else sampleBilinearPx(src, plan, rc, ax -| half32);
            ax +%= step_x32;
            const col: ui_gfx.Color = if (dst.format == .gray8) ui_gfx.Color.fromGray8(luma) else if (opts.dither == .bayer4x4) ui_gfx.Color.fromGray4(ui_gfx.bayerGray4(px, py, luma)) else ui_gfx.Color.fromGray8(luma);
            dst.setPixelUncheckedDirty(px, py, col);
        }
    }
}
test "detectFormat and PGM P5 decoding with comments, scaling, and fault handling" {
    const pgm_ok = "P5\n# manga page test\n4 2\n255\n\x00\x55\xAA\xFF\x10\x40\x80\xF0";
    try std.testing.expectEqual(ImageFormat.pgm, detectFormat(pgm_ok));
    const info = try probeHeader(pgm_ok);
    try std.testing.expectEqual(@as(u16, 4), info.width);
    try std.testing.expectEqual(@as(u16, 2), info.height);
    try std.testing.expectEqual(@as(u8, 1), info.components);

    var gray: [16]u8 = undefined;
    const img = try decodePgmToGray8(pgm_ok, &gray);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x55, 0xAA, 0xFF, 0x10, 0x40, 0x80, 0xF0 }, img.pixels);

    // Non-255 maxval scales linearly to 0..255.
    const pgm_15 = "P5 3 1 15\n\x00\x08\x0F";
    const img15 = try decodePgmToGray8(pgm_15, &gray);
    try std.testing.expectEqual(@as(u8, 0), img15.pixels[0]);
    try std.testing.expectEqual(@as(u8, 136), img15.pixels[1]);
    try std.testing.expectEqual(@as(u8, 255), img15.pixels[2]);

    // Error paths: 16-bit PGM, truncated payload, too-small buffer, unknown format.
    try std.testing.expectError(error.UnsupportedBitDepth, decodePgmToGray8("P5 2 2 65535\n12345678", &gray));
    try std.testing.expectError(error.TruncatedInput, decodePgmToGray8("P5 4 4 255\n123", &gray));
    try std.testing.expectError(error.BufferTooSmall, decodePgmToGray8(pgm_ok, gray[0..4]));
    try std.testing.expectEqual(ImageFormat.unknown, detectFormat("NOT_AN_IMAGE"));
    try std.testing.expectError(error.UnsupportedFormat, probeHeader("NOT_AN_IMAGE"));
}

const TestBuf = struct {
    data: [8192]u8 = undefined,
    len: usize = 0,

    fn appendByte(self: *TestBuf, b: u8) void {
        self.data[self.len] = b;
        self.len += 1;
    }

    fn appendSlice(self: *TestBuf, s: []const u8) void {
        @memcpy(self.data[self.len .. self.len + s.len], s);
        self.len += s.len;
    }

    fn appendU16Be(self: *TestBuf, v: u16) void {
        var tmp: [2]u8 = undefined;
        std.mem.writeInt(u16, &tmp, v, .big);
        self.appendSlice(&tmp);
    }

    fn appendU32Be(self: *TestBuf, v: u32) void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, v, .big);
        self.appendSlice(&tmp);
    }

    fn slice(self: *const TestBuf) []const u8 {
        return self.data[0..self.len];
    }
};

fn testAppendPngChunk(tb: *TestBuf, ctype: *const [4]u8, payload: []const u8) void {
    tb.appendU32Be(@intCast(payload.len));
    const crc_start = tb.len;
    tb.appendSlice(ctype);
    tb.appendSlice(payload);
    tb.appendU32Be(std.hash.Crc32.hash(tb.data[crc_start..tb.len]));
}

fn testMakeSyntheticPng(
    tb: *TestBuf,
    width: u16,
    height: u16,
    color_type: u8,
    bpp: usize,
    raw_pixels: []const u8,
    row_filters: []const u8,
    split_idat: bool,
    interlace: u8,
) void {
    tb.len = 0;
    tb.appendSlice(&PNG_SIG);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    testAppendPngChunk(tb, "IHDR", &ihdr);

    const row_bytes = @as(usize, width) * bpp;
    var filtered: [2048]u8 = undefined;
    var flen: usize = 0;
    for (0..height) |y| {
        const ftype = row_filters[y % row_filters.len];
        filtered[flen] = ftype;
        flen += 1;
        const cur = raw_pixels[y * row_bytes .. (y + 1) * row_bytes];
        const prev = if (y > 0) raw_pixels[(y - 1) * row_bytes .. y * row_bytes] else cur;
        for (0..row_bytes) |i| {
            const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
            const up: u8 = if (y > 0) prev[i] else 0;
            const ul: u8 = if (y > 0 and i >= bpp) prev[i - bpp] else 0;
            const pred: u8 = switch (ftype) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + @as(u16, up)) >> 1),
                4 => paethPredictor(left, up, ul),
                else => 0,
            };
            filtered[flen] = cur[i] -% pred;
            flen += 1;
        }
    }

    // Wrap filtered scanlines in valid RFC 1950 zlib (stored DEFLATE block + Adler32).
    var zbuf: [2100]u8 = undefined;
    var zlen: usize = 0;
    zbuf[zlen] = 0x78;
    zlen += 1;
    zbuf[zlen] = 0x01;
    zlen += 1;
    zbuf[zlen] = 0x01; // BFINAL=1, BTYPE=00 (stored)
    zlen += 1;
    std.mem.writeInt(u16, zbuf[zlen..][0..2], @intCast(flen), .little);
    zlen += 2;
    std.mem.writeInt(u16, zbuf[zlen..][0..2], ~@as(u16, @intCast(flen)), .little);
    zlen += 2;
    @memcpy(zbuf[zlen .. zlen + flen], filtered[0..flen]);
    zlen += flen;
    std.mem.writeInt(u32, zbuf[zlen..][0..4], std.hash.Adler32.hash(filtered[0..flen]), .big);
    zlen += 4;

    if (split_idat and zlen > 6) {
        testAppendPngChunk(tb, "IDAT", zbuf[0..1]);
        testAppendPngChunk(tb, "IDAT", zbuf[1 .. zlen / 2]);
        testAppendPngChunk(tb, "IDAT", zbuf[zlen / 2 .. zlen]);
    } else {
        testAppendPngChunk(tb, "IDAT", zbuf[0..zlen]);
    }
    testAppendPngChunk(tb, "IEND", &.{});
}

test "PNG decoder handles None/Sub/Up/Average/Paeth filters, multi-IDAT, Gray/RGB/GrayA/RGBA, and errors" {
    var tb = TestBuf{};
    var dst: [256]u8 = undefined;
    var scratch: [2048]u8 = undefined;

    // 1. 8x5 grayscale PNG cycling all 5 PNG filter modes + split across 3 IDAT chunks.
    var gray_src: [40]u8 = undefined;
    for (0..40) |i| gray_src[i] = @intCast((i * 37 + 13) & 0xFF);
    testMakeSyntheticPng(&tb, 8, 5, 0, 1, &gray_src, &.{ 0, 1, 2, 3, 4 }, true, 0);
    try std.testing.expectEqual(ImageFormat.png, detectFormat(tb.slice()));
    const g_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqual(@as(u16, 8), g_img.width);
    try std.testing.expectEqual(@as(u16, 5), g_img.height);
    try std.testing.expectEqualSlices(u8, &gray_src, g_img.pixels);

    // 2. 4x4 RGB PNG using Sub/Up/Average/Paeth filters -> verify BT.601 luma.
    var rgb_src: [4 * 4 * 3]u8 = undefined;
    for (0..16) |p| {
        rgb_src[p * 3 + 0] = @intCast((p * 17) & 0xFF);
        rgb_src[p * 3 + 1] = @intCast((p * 41 + 20) & 0xFF);
        rgb_src[p * 3 + 2] = @intCast((p * 73 + 5) & 0xFF);
    }
    testMakeSyntheticPng(&tb, 4, 4, 2, 3, &rgb_src, &.{ 1, 2, 3, 4 }, true, 0);
    const rgb_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    for (0..16) |p| {
        try std.testing.expectEqual(rgbToLuma(rgb_src[p * 3], rgb_src[p * 3 + 1], rgb_src[p * 3 + 2]), rgb_img.pixels[p]);
    }

    // 3. 2x2 Gray+Alpha and RGBA PNG -> verify white-paper alpha compositing.
    const ga_src = [_]u8{ 0, 255, 0, 0, 100, 128, 200, 255 };
    testMakeSyntheticPng(&tb, 2, 2, 4, 2, &ga_src, &.{ 1, 4 }, false, 0);
    const ga_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqual(@as(u8, 0), ga_img.pixels[0]);
    try std.testing.expectEqual(@as(u8, 255), ga_img.pixels[1]);
    try std.testing.expectEqual(blendOverWhite(100, 128), ga_img.pixels[2]);
    try std.testing.expectEqual(@as(u8, 200), ga_img.pixels[3]);

    const rgba_src = [_]u8{ 255, 0, 0, 255, 0, 0, 0, 0, 0, 255, 0, 128, 255, 255, 255, 255 };
    testMakeSyntheticPng(&tb, 2, 2, 6, 4, &rgba_src, &.{ 4, 3 }, false, 0);
    const rgba_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqual(rgbToLuma(255, 0, 0), rgba_img.pixels[0]);
    try std.testing.expectEqual(@as(u8, 255), rgba_img.pixels[1]);
    try std.testing.expectEqual(blendOverWhite(rgbToLuma(0, 255, 0), 128), rgba_img.pixels[2]);
    try std.testing.expectEqual(@as(u8, 255), rgba_img.pixels[3]);

    // 4. Reject interlaced PNG, 16-bit PNG, palette PNG, bad CRC, bad Adler32, truncated, small scratch.
    testMakeSyntheticPng(&tb, 4, 4, 0, 1, gray_src[0..16], &.{0}, false, 1);
    try std.testing.expectError(error.UnsupportedInterlaced, decodePngToGray8(tb.slice(), &dst, &scratch));

    testMakeSyntheticPng(&tb, 4, 4, 0, 1, gray_src[0..16], &.{0}, false, 0);
    // Patch bit_depth=16 and recompute IHDR CRC -> UnsupportedBitDepth.
    tb.data[24] = 16;
    std.mem.writeInt(u32, tb.data[29..33], std.hash.Crc32.hash(tb.data[12..29]), .big);
    try std.testing.expectError(error.UnsupportedBitDepth, decodePngToGray8(tb.slice(), &dst, &scratch));
    // Patch bit_depth=8, color_type=3 (indexed) -> UnsupportedColorSpace.
    tb.data[24] = 8;
    tb.data[25] = 3;
    std.mem.writeInt(u32, tb.data[29..33], std.hash.Crc32.hash(tb.data[12..29]), .big);
    try std.testing.expectError(error.UnsupportedColorSpace, decodePngToGray8(tb.slice(), &dst, &scratch));

    testMakeSyntheticPng(&tb, 4, 4, 0, 1, gray_src[0..16], &.{0}, false, 0);
    try std.testing.expectError(error.BufferTooSmall, decodePngToGray8(tb.slice(), &dst, scratch[0..8]));
    try std.testing.expectError(error.TruncatedInput, decodePngToGray8(tb.slice()[0 .. tb.len - 8], &dst, &scratch));
    // Corrupt Adler32 inside IDAT and recompute valid IDAT CRC -> InvalidDeflate.
    const idat_len = readU32Be(tb.slice(), 33);
    const idat_crc_pos: usize = 33 + 8 + idat_len;
    tb.data[idat_crc_pos - 1] ^= 0x01;
    std.mem.writeInt(u32, tb.data[idat_crc_pos..][0..4], std.hash.Crc32.hash(tb.data[37..idat_crc_pos]), .big);
    try std.testing.expectError(error.InvalidDeflate, decodePngToGray8(tb.slice(), &dst, &scratch));
    // Corrupt IDAT CRC -> InvalidPng.
    tb.data[idat_crc_pos] ^= 0xFF;
    try std.testing.expectError(error.InvalidPng, decodePngToGray8(tb.slice(), &dst, &scratch));
}

test "PNG decoder inflates compressed fixed-Huffman DEFLATE IDAT stream" {
    // 4x2 grayscale PNG whose filtered scanlines (all 0x42, filter=None) are compressed with
    // real RFC 1951 fixed-Huffman DEFLATE (BTYPE=01 + LZ77 match len=7, dist=1).
    var tb = TestBuf{};
    tb.appendSlice(&PNG_SIG);
    var ihdr = [13]u8{ 0, 0, 0, 4, 0, 0, 0, 2, 8, 0, 0, 0, 0 };
    testAppendPngChunk(&tb, "IHDR", &ihdr);

    // Uncompressed scanlines: [0, 0x42,0x42,0x42,0x42, 0, 0x42,0x42,0x42,0x42] (10 bytes).
    // Encode using fixed Huffman literals via LSB-first bit packer:
    // BFINAL=1 (1b), BTYPE=01 (2b), lit 0x00 (8b rev), lit 0x42 (8b rev), match len=3 dist=1,
    // lit 0x00, lit 0x42, match len=3 dist=1, EOB 256 (7b 0000000).
    var raw: [10]u8 = .{ 0, 0x42, 0x42, 0x42, 0x42, 0, 0x42, 0x42, 0x42, 0x42 };
    var zbuf: [64]u8 = undefined;
    zbuf[0] = 0x78;
    zbuf[1] = 0x9C;
    var bits: u64 = 0;
    var nb: u6 = 0;
    var zlen: usize = 2;
    const putLsb = struct {
        fn f(b: *u64, n: *u6, out: []u8, out_len: *usize, val: u32, count: u5) void {
            b.* |= @as(u64, val) << n.*;
            n.* += count;
            while (n.* >= 8) {
                out[out_len.*] = @truncate(b.*);
                out_len.* += 1;
                b.* >>= 8;
                n.* -= 8;
            }
        }
        fn lit(b: *u64, n: *u6, out: []u8, out_len: *usize, sym: u8) void {
            const code8: u8 = @bitReverse(sym + 48); // fixed Huffman 0..143: 0x30+sym MSB-first
            f(b, n, out, out_len, code8, 8);
        }
    };
    putLsb.f(&bits, &nb, &zbuf, &zlen, 1, 1); // BFINAL=1
    putLsb.f(&bits, &nb, &zbuf, &zlen, 1, 2); // BTYPE=01 (fixed Huffman)
    for (0..2) |_| {
        putLsb.lit(&bits, &nb, &zbuf, &zlen, 0x00);
        putLsb.lit(&bits, &nb, &zbuf, &zlen, 0x42);
        // Sym 257 (match len=3): 7-bit code 0000001 MSB-first -> bitReverse(1,7) = 0b1000000
        putLsb.f(&bits, &nb, &zbuf, &zlen, @bitReverse(@as(u7, 1)), 7);
        putLsb.f(&bits, &nb, &zbuf, &zlen, 0, 5); // dist code 0 -> distance 1
    }
    putLsb.f(&bits, &nb, &zbuf, &zlen, 0, 7); // EOB (sym 256)
    if (nb > 0) {
        zbuf[zlen] = @truncate(bits);
        zlen += 1;
    }
    std.mem.writeInt(u32, zbuf[zlen..][0..4], std.hash.Adler32.hash(&raw), .big);
    zlen += 4;
    testAppendPngChunk(&tb, "IDAT", zbuf[0..zlen]);
    testAppendPngChunk(&tb, "IEND", &.{});

    var dst: [16]u8 = undefined;
    var scratch: [32]u8 = undefined;
    const img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqualSlices(u8, &.{ 0x42, 0x42, 0x42, 0x42, 0x42, 0x42, 0x42, 0x42 }, img.pixels);
}

const TestBitWriter = struct {
    tb: *TestBuf,
    bit_buf: u32 = 0,
    bit_cnt: u6 = 0,

    fn writeBits(self: *TestBitWriter, val: u32, n: u5) void {
        if (n == 0) return;
        self.bit_buf = (self.bit_buf << n) | (val & ((@as(u32, 1) << n) - 1));
        self.bit_cnt += n;
        while (self.bit_cnt >= 8) {
            self.bit_cnt -= 8;
            const byte: u8 = @truncate(self.bit_buf >> @as(u5, @intCast(self.bit_cnt)));
            self.tb.appendByte(byte);
            if (byte == 0xFF) self.tb.appendByte(0x00);
        }
    }

    fn flush(self: *TestBitWriter) void {
        if (self.bit_cnt > 0) {
            const pad: u5 = @intCast(8 - self.bit_cnt);
            self.writeBits((@as(u32, 1) << pad) - 1, pad);
        }
    }
};

fn testJpegBitSize(v: i32) u5 {
    var a: u32 = @abs(v);
    var n: u5 = 0;
    while (a > 0) : (a >>= 1) n += 1;
    return n;
}

fn testWriteJpegDcAc(bw: *TestBitWriter, dc_val: i32, ac1_val: i32, dc_pred: *i32) void {
    const diff = dc_val - dc_pred.*;
    dc_pred.* = dc_val;
    const cat = testJpegBitSize(diff);
    bw.writeBits(cat, 4);
    if (cat > 0) {
        const enc: u32 = if (diff >= 0) @intCast(diff) else @intCast(diff + ((@as(i32, 1) << cat) - 1));
        bw.writeBits(enc, cat);
    }
    if (ac1_val != 0) {
        const ac_cat = testJpegBitSize(ac1_val);
        bw.writeBits(ac_cat, 4);
        const enc: u32 = if (ac1_val >= 0) @intCast(ac1_val) else @intCast(ac1_val + ((@as(i32, 1) << ac_cat) - 1));
        bw.writeBits(enc, ac_cat);
    }
    bw.writeBits(0, 4);
}

fn testMakeSyntheticJpeg(
    tb: *TestBuf,
    width: u16,
    height: u16,
    nf: u8,
    y_h: u8,
    y_v: u8,
    restart_interval: u16,
    block_luma: []const u8,
    ac1_coeff: i32,
) void {
    tb.len = 0;
    tb.appendSlice(&.{ 0xFF, 0xD8, 0xFF, 0xDB });
    tb.appendU16Be(67);
    tb.appendByte(0x00);
    for (0..64) |_| tb.appendByte(1);

    tb.appendSlice(&.{ 0xFF, 0xC0 });
    tb.appendU16Be(8 + @as(u16, nf) * 3);
    tb.appendByte(8);
    tb.appendU16Be(height);
    tb.appendU16Be(width);
    tb.appendByte(nf);
    tb.appendSlice(&.{ 1, (y_h << 4) | y_v, 0 });
    if (nf == 3) {
        tb.appendSlice(&.{ 2, 0x11, 0, 3, 0x11, 0 });
    }

    tb.appendSlice(&.{ 0xFF, 0xC4 });
    tb.appendU16Be(2 + 29 + 28);
    tb.appendByte(0x00);
    tb.appendSlice(&.{ 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..12) |s| tb.appendByte(@intCast(s));
    tb.appendByte(0x10);
    tb.appendSlice(&.{ 0, 0, 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..11) |s| tb.appendByte(@intCast(s));

    if (restart_interval > 0) {
        tb.appendSlice(&.{ 0xFF, 0xDD });
        tb.appendU16Be(4);
        tb.appendU16Be(restart_interval);
    }

    tb.appendSlice(&.{ 0xFF, 0xDA });
    tb.appendU16Be(6 + @as(u16, nf) * 2);
    tb.appendByte(nf);
    for (0..nf) |i| tb.appendSlice(&.{ @intCast(i + 1), 0x00 });
    tb.appendSlice(&.{ 0, 63, 0 });

    const mcu_w: usize = @as(usize, if (nf == 1) 1 else y_h) * 8;
    const mcu_h: usize = @as(usize, if (nf == 1) 1 else y_v) * 8;
    const mcus_x = (@as(usize, width) + mcu_w - 1) / mcu_w;
    const mcus_y = (@as(usize, height) + mcu_h - 1) / mcu_h;
    const total_mcus = mcus_x * mcus_y;
    var bw = TestBitWriter{ .tb = tb };
    var dc_pred = [3]i32{ 0, 0, 0 };
    var mcu_idx: usize = 0;
    var blk_idx: usize = 0;
    var rst_idx: u3 = 0;

    for (0..mcus_y) |_| {
        for (0..mcus_x) |_| {
            const y_blocks: usize = if (nf == 1) 1 else @as(usize, y_h) * @as(usize, y_v);
            for (0..y_blocks) |_| {
                const luma = block_luma[blk_idx % block_luma.len];
                blk_idx += 1;
                testWriteJpegDcAc(&bw, (@as(i32, luma) - 128) * 8, ac1_coeff, &dc_pred[0]);
            }
            if (nf == 3) {
                testWriteJpegDcAc(&bw, 24, 0, &dc_pred[1]);
                testWriteJpegDcAc(&bw, -16, 0, &dc_pred[2]);
            }
            mcu_idx += 1;
            if (restart_interval > 0 and mcu_idx < total_mcus and (mcu_idx % restart_interval) == 0) {
                bw.flush();
                tb.appendSlice(&.{ 0xFF, 0xD0 + @as(u8, rst_idx) });
                rst_idx +%= 1;
                dc_pred = .{ 0, 0, 0 };
            }
        }
    }
    bw.flush();
    tb.appendSlice(&.{ 0xFF, 0xD9 });
}

test "Baseline JPEG decoder decodes grayscale, 4:4:4, 4:2:2, 4:2:0 YCbCr, AC IDCT, and DRI restarts" {
    var tb = TestBuf{};
    var dst: [1024]u8 = undefined;

    // 1. Grayscale 16x8 with 2 distinct 8x8 blocks + DRI=1 restart marker.
    testMakeSyntheticJpeg(&tb, 16, 8, 1, 1, 1, 1, &.{ 20, 220 }, 0);
    try std.testing.expectEqual(ImageFormat.jpeg, detectFormat(tb.slice()));
    const info_g = try probeHeader(tb.slice());
    try std.testing.expectEqual(@as(u16, 16), info_g.width);
    try std.testing.expectEqual(@as(u16, 8), info_g.height);
    try std.testing.expectEqual(@as(u8, 1), info_g.components);
    const img_g = try decodeJpegToGray8(tb.slice(), &dst);
    try std.testing.expectEqual(@as(u8, 20), img_g.pixels[0]);
    try std.testing.expectEqual(@as(u8, 220), img_g.pixels[8]);

    // 2. 4:2:0 YCbCr 20x18 (non-MCU-aligned) with 4 distinct Y quadrants + DRI=1.
    testMakeSyntheticJpeg(&tb, 20, 18, 3, 2, 2, 1, &.{ 32, 96, 160, 224 }, 0);
    const img_420 = try decodeJpegToGray8(tb.slice(), &dst);
    try std.testing.expectEqual(@as(u8, 32), img_420.pixels[0]);
    try std.testing.expectEqual(@as(u8, 96), img_420.pixels[10]);
    try std.testing.expectEqual(@as(u8, 160), img_420.pixels[10 * 20 + 2]);
    try std.testing.expectEqual(@as(u8, 224), img_420.pixels[10 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 32), img_420.pixels[17 * 20 + 19]);

    // 3. 4:2:2 YCbCr 16x8 and 4:4:4 YCbCr 8x8.
    testMakeSyntheticJpeg(&tb, 16, 8, 3, 2, 1, 0, &.{ 48, 208 }, 0);
    const img_422 = try decodeJpegToGray8(tb.slice(), &dst);
    try std.testing.expectEqual(@as(u8, 48), img_422.pixels[0]);
    try std.testing.expectEqual(@as(u8, 208), img_422.pixels[8]);

    testMakeSyntheticJpeg(&tb, 8, 8, 3, 1, 1, 0, &.{144}, 0);
    const img_444 = try decodeJpegToGray8(tb.slice(), &dst);
    try std.testing.expectEqual(@as(u8, 144), img_444.pixels[35]);

    // 4. Full 2D IDCT with horizontal AC1=511 (9 ones forces 0xFF 0x00 byte stuffing!).
    testMakeSyntheticJpeg(&tb, 8, 8, 1, 1, 1, 0, &.{128}, 511);
    try std.testing.expect(std.mem.indexOf(u8, tb.slice(), &.{ 0xFF, 0x00 }) != null);
    const img_ac = try decodeJpegToGray8(tb.slice(), &dst);
    try std.testing.expect(img_ac.pixels[0] >= 214 and img_ac.pixels[0] <= 219);
    try std.testing.expect(img_ac.pixels[7] >= 37 and img_ac.pixels[7] <= 42);
    try std.testing.expect(img_ac.pixels[0] > img_ac.pixels[2] and img_ac.pixels[2] > img_ac.pixels[5]);

    // 5. Corrupted DRI restart marker (RST1 where RST0 expected) rejected cleanly.
    testMakeSyntheticJpeg(&tb, 16, 8, 1, 1, 1, 1, &.{ 20, 220 }, 0);
    const rst_pos = std.mem.indexOf(u8, tb.slice(), &.{ 0xFF, 0xD0 }) orelse return error.TestUnexpectedResult;
    tb.data[rst_pos + 1] = 0xD1;
    try std.testing.expectError(error.InvalidJpeg, decodeJpegToGray8(tb.slice(), &dst));
}

test "Baseline JPEG rejects progressive SOF2, arithmetic, 4-comp CMYK, and truncated headers" {
    var dst: [256]u8 = undefined;
    const sof2 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC2, 0x00, 0x0B, 8, 0, 8, 0, 8, 1, 1, 0x11, 0, 0xFF, 0xD9 };
    try std.testing.expectError(error.UnsupportedProgressive, decodeJpegToGray8(&sof2, &dst));

    const sof9 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC9, 0x00, 0x0B, 8, 0, 8, 0, 8, 1, 1, 0x11, 0, 0xFF, 0xD9 };
    try std.testing.expectError(error.UnsupportedArithmetic, decodeJpegToGray8(&sof9, &dst));

    const cmyk = [_]u8{
        0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x14, 8, 0,    8, 0, 8,    4,
        1,    0x11, 0,    2,    0x11, 0,    3, 0x11, 0, 4, 0x11, 0,
        0xFF, 0xD9,
    };
    try std.testing.expectError(error.UnsupportedColorSpace, decodeJpegToGray8(&cmyk, &dst));
    try std.testing.expectError(error.TruncatedInput, decodeJpegToGray8(&.{ 0xFF, 0xD8, 0xFF, 0xC0, 0x00 }, &dst));
    try std.testing.expectError(error.InvalidJpeg, decodeJpegToGray8(&.{ 0x00, 0x00, 0x00, 0x00 }, &dst));
}

test "4-bit Bayer and Floyd-Steinberg dithering, packed gray4 buffer, gutter crop, and zoom/pan" {
    var ramp_px: [256 * 16]u8 = undefined;
    for (0..16) |y| {
        for (0..256) |x| ramp_px[y * 256 + x] = @intCast(x);
    }
    const ramp = Gray8Image{ .width = 256, .height = 16, .pixels = &ramp_px };

    var fb: [(128 * 16) / 2]u8 = undefined;
    var surf = ui_gfx.Surface.init(128, 16, &fb, .gray4);
    try scaleAndDitherToSurface(ramp, &surf, surf.bounds(), .{ .dither = .bayer4x4, .scale_mode = .stretch });

    var seen_levels: [16]bool = @splat(false);
    for (0..16) |y| {
        for (0..128) |x| seen_levels[surf.getPixel(@intCast(x), @intCast(y)).toGray4()] = true;
    }
    for (seen_levels) |seen| try std.testing.expect(seen);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(0, 0).toGray4());
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(127, 0).toGray4());

    // Floyd-Steinberg on flat mid-gray (128): error-diffused average matches 128 (~7.53 in gray4).
    var flat_px: [32 * 32]u8 = @splat(128);
    const flat = Gray8Image{ .width = 32, .height = 32, .pixels = &flat_px };
    var fs_fb: [(32 * 32) / 2]u8 = undefined;
    var fs_surf = ui_gfx.Surface.init(32, 32, &fs_fb, .gray4);
    try std.testing.expectError(error.BufferTooSmall, scaleAndDitherToSurface(flat, &fs_surf, fs_surf.bounds(), .{ .dither = .floyd_steinberg }));
    var fs_err: [64]i16 = undefined;
    try scaleAndDitherToSurface(flat, &fs_surf, fs_surf.bounds(), .{ .dither = .floyd_steinberg, .fs_error_buf = &fs_err });
    var sum_g4: u32 = 0;
    var has_7 = false;
    var has_8 = false;
    for (0..32) |y| {
        for (0..32) |x| {
            const g4 = fs_surf.getPixel(@intCast(x), @intCast(y)).toGray4();
            sum_g4 += g4;
            if (g4 == 7) has_7 = true;
            if (g4 == 8) has_8 = true;
        }
    }
    try std.testing.expect(has_7 and has_8);
    const avg_g8 = (sum_g4 * 17) / (32 * 32);
    try std.testing.expect(avg_g8 >= 125 and avg_g8 <= 131);

    // Zoom/pan viewport blitting: 4-quadrant image (TL=0, TR=85, BL=170, BR=255) zoomed 200%.
    var quad_px: [16 * 16]u8 = undefined;
    for (0..16) |y| {
        for (0..16) |x| quad_px[y * 16 + x] = if (y < 8) (if (x < 8) 0 else 85) else (if (x < 8) 170 else 255);
    }
    const quad = Gray8Image{ .width = 16, .height = 16, .pixels = &quad_px };
    var z_fb: [(16 * 16) / 2]u8 = undefined;
    var z_surf = ui_gfx.Surface.init(16, 16, &z_fb, .gray4);
    try scaleAndDitherToSurface(quad, &z_surf, z_surf.bounds(), .{ .dither = .nearest, .zoom = .{ .scale_pct = 200, .pan_x = 16, .pan_y = 16 } });
    try std.testing.expectEqual(@as(u4, 15), z_surf.getPixel(8, 8).toGray4());
    try scaleAndDitherToSurface(quad, &z_surf, z_surf.bounds(), .{ .dither = .nearest, .zoom = .{ .scale_pct = 200, .pan_x = 0, .pan_y = 0 } });
    try std.testing.expectEqual(@as(u4, 0), z_surf.getPixel(4, 4).toGray4());
    try std.testing.expectError(error.InvalidCropRect, scaleAndDitherToSurface(quad, &z_surf, z_surf.bounds(), .{ .crop = .{ .x = 10, .y = 0, .w = 10, .h = 8 } }));

    // Area downscale averages fine 2x2 checkerboard cleanly (no aliasing to 0 or 255).
    var chk_px: [8 * 8]u8 = undefined;
    for (0..8) |y| {
        for (0..8) |x| chk_px[y * 8 + x] = if (((x + y) & 1) == 0) 0 else 255;
    }
    var g8_fb: [4 * 4]u8 = undefined;
    var g8_surf = ui_gfx.Surface.init(4, 4, &g8_fb, .gray8);
    try scaleAndDitherToSurface(.{ .width = 8, .height = 8, .pixels = &chk_px }, &g8_surf, g8_surf.bounds(), .{ .scale_mode = .stretch });
    for (g8_fb) |px| try std.testing.expectEqual(@as(u8, 128), px);
}

test "RTL/LTR manga spread compositing, inner gutter crop, and CbzPageLoaderHook streaming" {
    var p1_buf: [128]u8 = undefined;
    var p2_buf: [128]u8 = undefined;
    const hdr = "P5 10 10 255\n";
    @memcpy(p1_buf[0..hdr.len], hdr);
    @memcpy(p2_buf[0..hdr.len], hdr);
    for (0..10) |y| {
        for (0..10) |x| {
            p1_buf[hdr.len + y * 10 + x] = if (x < 2) 0 else 238;
            p2_buf[hdr.len + y * 10 + x] = if (x >= 8) 0 else 68;
        }
    }
    const p1 = p1_buf[0 .. hdr.len + 100];
    const p2 = p2_buf[0 .. hdr.len + 100];

    const MockArchive = struct {
        pages: [2][]const u8,
        calls: u32 = 0,
        fn readEntry(ctx: ?*anyopaque, offset: u64, size: u32, dst: []u8) DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            const idx: usize = @intCast(offset);
            if (idx >= self.pages.len) return error.IoFailed;
            const src = self.pages[idx];
            if (size != src.len or dst.len < src.len) return error.BufferTooSmall;
            @memcpy(dst[0..src.len], src);
            return dst[0..src.len];
        }
    };

    var mock = MockArchive{ .pages = .{ p1, p2 } };
    const hook = CbzPageLoaderHook{ .ctx = &mock, .read_entry = MockArchive.readEntry };

    var io_scratch: [256]u8 = undefined;
    var gray_scratch: [256]u8 = undefined;
    var dec_scratch: [256]u8 = undefined;
    var fb: [(40 * 20) / 2]u8 = undefined;
    var surf = ui_gfx.Surface.init(40, 20, &fb, .gray4);

    // RTL spread with 20% inner gutter crop: zero black bleed across cropped gutter seams!
    try loadAndCompositeSpread(
        hook,
        .{ .entry_offset = 0, .compressed_size = @intCast(p1.len) },
        .{ .entry_offset = 1, .compressed_size = @intCast(p2.len) },
        &surf,
        surf.bounds(),
        &io_scratch,
        &gray_scratch,
        &dec_scratch,
        .{ .rtl = true, .gutter_crop_pct = 20, .dither = .nearest },
    );
    try std.testing.expectEqual(@as(u32, 2), mock.calls);
    try std.testing.expectEqual(@as(u4, 4), surf.getPixel(10, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 4), surf.getPixel(17, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(22, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(30, 10).toGray4());

    // LTR spread flips sides: primary on LEFT, secondary on RIGHT.
    try compositeSpreadOrdered(p1, p2, &surf, surf.bounds(), &gray_scratch, &dec_scratch, .{ .rtl = false, .gutter_crop_pct = 0, .dither = .nearest });
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(14, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 4), surf.getPixel(26, 10).toGray4());

    // Solo cover page via CbzPageLoaderHook renders centered across full spread surface.
    try loadAndCompositeSpread(
        hook,
        .{ .entry_offset = 0, .compressed_size = @intCast(p1.len) },
        null,
        &surf,
        surf.bounds(),
        &io_scratch,
        &gray_scratch,
        &dec_scratch,
        .{ .rtl = true, .dither = .nearest },
    );
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(20, 10).toGray4());

    // Packed gray4 SDRAM buffer entry point + EINK_GRAY4_BYTES constant.
    try std.testing.expectEqual(@as(usize, 776_128), EINK_GRAY4_BYTES);
    var out_buf: [(20 * 20) / 2]u8 = undefined;
    const decoded_info = try decodeImageToGray4Buffer(p1, &out_buf, 20, 20, &gray_scratch, &dec_scratch, .{ .dither = .bayer4x4 });
    try std.testing.expectEqual(ImageFormat.pgm, decoded_info.format);
    try std.testing.expectEqual(@as(u16, 10), decoded_info.width);
}

test "cbz_decoder saturates untrusted JPEG DC predictor in i64 without overflow" {
    var dc_h = JpegHuff{};
    var ac_h = JpegHuff{};
    const bits_one = [16]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try dc_h.build(&bits_one, &.{11}); // cat=11 (+2047)
    try ac_h.build(&bits_one, &.{0x00}); // EOB
    const qt: [64]u8 = @splat(255);
    var dc_pred: i32 = 65_000;
    var coeffs: [64]i32 = undefined;
    // Bit 0 -> dc_cat=11, next 11 ones -> +2047, then 0 -> AC EOB.
    const stream = [_]u8{ 0x7F, 0xF0, 0x00 };
    var br = JpegBitReader{ .src = &stream, .pos = 0 };
    _ = try decodeJpegBlock(&br, &dc_h, &ac_h, &qt, &dc_pred, &coeffs);
    try std.testing.expectEqual(@as(i32, 65535), dc_pred);
    try std.testing.expectEqual(@as(i32, 32767), coeffs[0]);
}
