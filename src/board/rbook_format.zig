//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig, zero-heap, freestanding Cortex-M85 reader, writer, and integrity
//! verifier for the native E-Ink `.RBOOK` v1 pre-baked book/manga pack format.
//!
//! Binary layout (`"RBOK"` v1, little-endian, naturally aligned):
//! - Header (128 bytes at offset 0):
//!     [0..4]     magic[4] = "RBOK"
//!     [4..6]     version(u16) = 1
//!     [6..8]     flags(u16): bit0=rtl, bit1=image_pages, bit2=reflow_text, bit3=crc_stored
//!     [8..12]    page_count(u32)
//!     [12..14]   panel_w(u16) (default 1072)
//!     [14..16]   panel_h(u16) (default 1448)
//!     [16..24]   page_table_offset(u64)
//!     [24..32]   toc_offset(u64)
//!     [32..40]   payload_offset(u64)
//!     [40..48]   total_size(u64)
//!     [48..52]   toc_count(u32)
//!     [52..56]   index_crc32(u32): IEEE CRC-32 over PageRecord table
//!     [56..60]   header_crc32(u32): IEEE CRC-32 over [0..128] with [56..60] zeroed
//!     [60..104]  title[44] (NUL-padded UTF-8/ASCII)
//!     [104..128] author[24] (NUL-padded UTF-8/ASCII)
//! - PageRecord table (page_count * 32 bytes at page_table_offset):
//!     offset(u64), stored_len(u32), raw_len(u32), crc32(u32) over stored bytes
//!     when FLAG_CRC_STORED is set (else uncompressed gray4 bytes for legacy v1),
//!     width(u16), height(u16), codec(u8: 0=raw,1=rle,2=deflate),
//!     flags(u8: bit0=double_spread, bit1=blank, bit2=longstrip_slice),
//!     reserved[6] (zero in v1).
//! - Optional TocRecord table (toc_count * 32 bytes at toc_offset):
//!     page_index(u32), flags(u32), label[24] (NUL-padded UTF-8/ASCII).
//! - Page payloads: packed 4-bit gray4 (((w + 1) / 2) * h bytes, even x in high
//!   nibble, odd x in low nibble, 0=black, 15=white).

const std = @import("std");

pub const MAGIC: [4]u8 = .{ 'R', 'B', 'O', 'K' };
pub const VERSION: u16 = 1;

pub const HEADER_SIZE: usize = 128;
pub const PAGE_RECORD_SIZE: usize = 32;
pub const TOC_RECORD_SIZE: usize = 32;
pub const header_title_len: usize = 44;
pub const header_author_len: usize = 24;
pub const toc_label_len: usize = 24;

pub const default_panel_w: u16 = 1072;
pub const default_panel_h: u16 = 1448;
pub const default_panel_gray4_bytes: usize = (@as(usize, default_panel_w) * @as(usize, default_panel_h)) / 2;
pub const max_panel_dim: u16 = 4096;
pub const max_page_count: u32 = 65_536;
pub const max_toc_count: u32 = 4096;

pub const FLAG_RTL: u16 = 1 << 0;
pub const FLAG_IMAGE_PAGES: u16 = 1 << 1;
pub const FLAG_REFLOW_TEXT: u16 = 1 << 2;
pub const FLAG_CRC_STORED: u16 = 1 << 3;
pub const PAGE_FLAG_DOUBLE_SPREAD: u8 = 1 << 0;
pub const PAGE_FLAG_BLANK: u8 = 1 << 1;
pub const PAGE_FLAG_LONGSTRIP_SLICE: u8 = 1 << 2;
pub const RLE_MAX_LITERAL: usize = 128;
pub const RLE_MAX_RUN: usize = 129;

const HDR_OFF_MAGIC: usize = 0;
const HDR_OFF_VERSION: usize = 4;
const HDR_OFF_FLAGS: usize = 6;
const HDR_OFF_PAGE_COUNT: usize = 8;
const HDR_OFF_PANEL_W: usize = 12;
const HDR_OFF_PANEL_H: usize = 14;
const HDR_OFF_PAGE_TABLE: usize = 16;
const HDR_OFF_TOC_OFFSET: usize = 24;
const HDR_OFF_PAYLOAD_OFFSET: usize = 32;
const HDR_OFF_TOTAL_SIZE: usize = 40;
const HDR_OFF_TOC_COUNT: usize = 48;
const HDR_OFF_INDEX_CRC: usize = 52;
const HDR_OFF_HEADER_CRC: usize = 56;
const HDR_OFF_TITLE: usize = 60;
const HDR_OFF_AUTHOR: usize = 104;

const REC_OFF_OFFSET: usize = 0;
const REC_OFF_STORED_LEN: usize = 8;
const REC_OFF_RAW_LEN: usize = 12;
const REC_OFF_CRC32: usize = 16;
const REC_OFF_WIDTH: usize = 20;
const REC_OFF_HEIGHT: usize = 22;
const REC_OFF_CODEC: usize = 24;
const REC_OFF_FLAGS: usize = 25;
const REC_OFF_RESERVED: usize = 26;

const TOC_OFF_PAGE_INDEX: usize = 0;
const TOC_OFF_FLAGS: usize = 4;
const TOC_OFF_LABEL: usize = 8;

comptime {
    std.debug.assert(HDR_OFF_AUTHOR == HDR_OFF_TITLE + header_title_len);
    std.debug.assert(HDR_OFF_AUTHOR + header_author_len == HEADER_SIZE);
    std.debug.assert(HEADER_SIZE == 128);
    std.debug.assert(REC_OFF_RESERVED + 6 == PAGE_RECORD_SIZE);
    std.debug.assert(PAGE_RECORD_SIZE == 32);
    std.debug.assert(TOC_OFF_LABEL + toc_label_len == TOC_RECORD_SIZE);
    std.debug.assert(TOC_RECORD_SIZE == 32);
}

pub const Error = error{
    IoError,
    OutOfBounds,
    InvalidMagic,
    UnsupportedVersion,
    CorruptHeader,
    HeaderCrcMismatch,
    IndexCrcMismatch,
    PageCrcMismatch,
    InvalidPageIndex,
    InvalidTocIndex,
    InvalidTocEntry,
    InvalidDimensions,
    UnsupportedCodec,
    CorruptPageRecord,
    CorruptRleStream,
    SizeMismatch,
    ScratchTooSmall,
    OutputBufferTooSmall,
    MissingInflateCallback,
    MissingDeflateCallback,
    InflateFailed,
    DeflateFailed,
    TooManyPages,
    TooManyTocEntries,
    Overflow,
};

pub const PageCodec = enum(u8) {
    raw_gray4 = 0,
    rle_gray4 = 1,
    deflate_gray4 = 2,

    pub fn fromByte(b: u8) Error!PageCodec {
        return switch (b) {
            0 => .raw_gray4,
            1 => .rle_gray4,
            2 => .deflate_gray4,
            else => error.UnsupportedCodec,
        };
    }
};

/// Pluggable RFC 1951 raw DEFLATE decompressor (compatible with `zip_reader.inflateRaw`
/// via `adaptInflate`).
pub const InflateFn = *const fn (src: []const u8, dst: []u8) Error!usize;

/// Pluggable RFC 1951 raw DEFLATE compressor for `writeRbookFromPages`.
pub const DeflateFn = *const fn (src: []const u8, dst: []u8) Error!usize;

/// Comptime zero-overhead adapter wrapping `zip_reader.inflateRaw` into `InflateFn`.
pub fn adaptInflate(comptime raw_inflate: anytype) InflateFn {
    return struct {
        fn call(src: []const u8, dst: []u8) Error!usize {
            return raw_inflate(src, dst) catch |err| switch (err) {
                error.OutputBufferTooSmall => error.OutputBufferTooSmall,
                else => error.InflateFailed,
            };
        }
    }.call;
}

/// Pluggable zero-heap random-access reader (microSD FAT32, QSPI, or memory slice).
pub const ReadAtHook = struct {
    ctx: ?*anyopaque = null,
    file_size: u64 = 0,
    read_at_fn: *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) bool,

    pub fn readAt(self: ReadAtHook, offset: u64, dst: []u8) Error!void {
        if (dst.len == 0) return;
        const end = std.math.add(u64, offset, @as(u64, dst.len)) catch return error.OutOfBounds;
        if (end > self.file_size) return error.OutOfBounds;
        if (!self.read_at_fn(self.ctx, offset, dst)) return error.IoError;
    }
};

/// Pluggable zero-heap random-access writer (microSD FAT32 temp file or memory buffer).
pub const WriteAtHook = struct {
    ctx: ?*anyopaque = null,
    write_at_fn: *const fn (ctx: ?*anyopaque, offset: u64, src: []const u8) bool,

    pub fn writeAt(self: WriteAtHook, offset: u64, src: []const u8) Error!void {
        if (src.len == 0) return;
        _ = std.math.add(u64, offset, @as(u64, src.len)) catch return error.Overflow;
        if (!self.write_at_fn(self.ctx, offset, src)) return error.IoError;
    }
};

/// In-memory `[]const u8` backing for `ReadAtHook`.
pub const SliceSource = struct {
    data: []const u8,

    pub fn hook(self: *const SliceSource) ReadAtHook {
        return .{ .ctx = @ptrCast(@constCast(self)), .file_size = self.data.len, .read_at_fn = readAtImpl };
    }

    fn readAtImpl(ctx: ?*anyopaque, offset: u64, dst: []u8) bool {
        const ptr = ctx orelse return false;
        const self: *const SliceSource = @ptrCast(@alignCast(ptr));
        if (offset > self.data.len) return false;
        const off: usize = @intCast(offset);
        if (dst.len > self.data.len - off) return false;
        @memcpy(dst, self.data[off .. off + dst.len]);
        return true;
    }
};

/// In-memory `[]u8` backing for `WriteAtHook` tracking highest written offset.
pub const SliceSink = struct {
    buf: []u8,
    written_len: usize = 0,

    pub fn hook(self: *SliceSink) WriteAtHook {
        return .{ .ctx = self, .write_at_fn = writeAtImpl };
    }

    pub fn written(self: *const SliceSink) []const u8 {
        return self.buf[0..self.written_len];
    }

    pub fn asSource(self: *const SliceSink) SliceSource {
        return .{ .data = self.written() };
    }

    fn writeAtImpl(ctx: ?*anyopaque, offset: u64, src: []const u8) bool {
        const ptr = ctx orelse return false;
        const self: *SliceSink = @ptrCast(@alignCast(ptr));
        if (offset > self.buf.len) return false;
        const off: usize = @intCast(offset);
        if (src.len > self.buf.len - off) return false;
        @memcpy(self.buf[off .. off + src.len], src);
        const end = off + src.len;
        if (end > self.written_len) self.written_len = end;
        return true;
    }
};

pub const RbookHeader = struct {
    version: u16 = VERSION,
    flags: u16 = FLAG_IMAGE_PAGES,
    page_count: u32 = 0,
    panel_w: u16 = default_panel_w,
    panel_h: u16 = default_panel_h,
    page_table_offset: u64 = HEADER_SIZE,
    toc_offset: u64 = 0,
    payload_offset: u64 = HEADER_SIZE,
    total_size: u64 = HEADER_SIZE,
    toc_count: u32 = 0,
    index_crc32: u32 = 0,
    header_crc32: u32 = 0,
    title_buf: [header_title_len]u8 = @splat(0),
    author_buf: [header_author_len]u8 = @splat(0),

    pub fn title(self: *const RbookHeader) []const u8 {
        return trimNul(&self.title_buf);
    }

    pub fn author(self: *const RbookHeader) []const u8 {
        return trimNul(&self.author_buf);
    }

    pub fn isRtl(self: *const RbookHeader) bool {
        return (self.flags & FLAG_RTL) != 0;
    }

    pub fn hasImagePages(self: *const RbookHeader) bool {
        return (self.flags & FLAG_IMAGE_PAGES) != 0;
    }

    pub fn hasReflowText(self: *const RbookHeader) bool {
        return (self.flags & FLAG_REFLOW_TEXT) != 0;
    }

    pub fn hasCrcStored(self: *const RbookHeader) bool {
        return (self.flags & FLAG_CRC_STORED) != 0;
    }
};

pub const PageRecord = struct {
    offset: u64 = 0,
    stored_len: u32 = 0,
    raw_len: u32 = 0,
    crc32: u32 = 0,
    width: u16 = default_panel_w,
    height: u16 = default_panel_h,
    codec: PageCodec = .rle_gray4,
    flags: u8 = 0,
    reserved: [6]u8 = @splat(0),
};

pub const TocRecord = struct {
    page_index: u32 = 0,
    flags: u32 = 0,
    label_buf: [toc_label_len]u8 = @splat(0),

    pub fn init(page_index: u32, flags: u32, text: []const u8) TocRecord {
        var rec = TocRecord{ .page_index = page_index, .flags = flags };
        copyTruncNul(&rec.label_buf, text);
        return rec;
    }

    pub fn label(self: *const TocRecord) []const u8 {
        return trimNul(&self.label_buf);
    }
};

pub const VerifyReport = struct {
    page_count: u32 = 0,
    toc_count: u32 = 0,
    total_size: u64 = 0,
    total_raw_bytes: u64 = 0,
    total_stored_bytes: u64 = 0,
};

pub const WriteOptions = struct {
    flags: u16 = FLAG_IMAGE_PAGES | FLAG_CRC_STORED,
    panel_w: u16 = default_panel_w,
    panel_h: u16 = default_panel_h,
    title: []const u8 = "",
    author: []const u8 = "",
    deflate_fn: ?DeflateFn = null,
};

pub const PageMeta = struct {
    width: u16 = default_panel_w,
    height: u16 = default_panel_h,
    codec: PageCodec = .rle_gray4,
    flags: u8 = 0,
};

/// Streaming page provider for `writeRbookFromPages` (one page at a time, zero heap).
pub const PageProviderHook = struct {
    ctx: ?*anyopaque = null,
    fetch_page_fn: *const fn (ctx: ?*anyopaque, page_idx: u32, raw_gray4: []u8) Error!PageMeta,
};

pub const WritePageSpec = struct {
    width: u16 = default_panel_w,
    height: u16 = default_panel_h,
    codec: PageCodec = .rle_gray4,
    flags: u8 = 0,
    raw_gray4: []const u8,
};

/// Convenience `PageProviderHook` backed by an in-memory slice of `WritePageSpec`.
pub const SlicePageProvider = struct {
    pages: []const WritePageSpec,

    pub fn hook(self: *const SlicePageProvider) PageProviderHook {
        return .{ .ctx = @ptrCast(@constCast(self)), .fetch_page_fn = fetchImpl };
    }

    fn fetchImpl(ctx: ?*anyopaque, page_idx: u32, raw_gray4: []u8) Error!PageMeta {
        const ptr = ctx orelse return error.InvalidPageIndex;
        const self: *const SlicePageProvider = @ptrCast(@alignCast(ptr));
        if (page_idx >= self.pages.len) return error.InvalidPageIndex;
        const spec = self.pages[page_idx];
        const expected = try gray4PageByteLen(spec.width, spec.height);
        if (spec.raw_gray4.len != expected) return error.SizeMismatch;
        if (raw_gray4.len < expected) return error.OutputBufferTooSmall;
        @memcpy(raw_gray4[0..expected], spec.raw_gray4);
        return .{ .width = spec.width, .height = spec.height, .codec = spec.codec, .flags = spec.flags };
    }
};

pub const WriteReport = struct {
    page_count: u32 = 0,
    toc_count: u32 = 0,
    total_size: u64 = 0,
    total_raw_bytes: u64 = 0,
    total_stored_bytes: u64 = 0,
    header_crc32: u32 = 0,
    index_crc32: u32 = 0,
};

/// Returns exact packed 4-bit gray4 byte count for a `width x height` page.
pub fn gray4PageByteLen(width: u16, height: u16) Error!u32 {
    if (width == 0 or height == 0 or width > max_panel_dim or height > max_panel_dim) {
        return error.InvalidDimensions;
    }
    return ((@as(u32, width) + 1) / 2) * @as(u32, height);
}

/// Computes IEEE CRC-32 over the 128-byte header with `[56..60]` zeroed.
pub fn computeHeaderCrc32(raw_header: *const [HEADER_SIZE]u8) u32 {
    var crc = std.hash.Crc32.init();
    const zero_crc = [4]u8{ 0, 0, 0, 0 };
    crc.update(raw_header[0..HDR_OFF_HEADER_CRC]);
    crc.update(&zero_crc);
    crc.update(raw_header[HDR_OFF_HEADER_CRC + 4 .. HEADER_SIZE]);
    return crc.final();
}

/// Serializes `hdr` into `out` and populates `header_crc32` automatically.
pub fn buildRbookHeader(hdr: RbookHeader, out: *[HEADER_SIZE]u8) void {
    @memset(out, 0);
    @memcpy(out[HDR_OFF_MAGIC .. HDR_OFF_MAGIC + 4], &MAGIC);
    std.mem.writeInt(u16, out[HDR_OFF_VERSION..][0..2], hdr.version, .little);
    std.mem.writeInt(u16, out[HDR_OFF_FLAGS..][0..2], hdr.flags, .little);
    std.mem.writeInt(u32, out[HDR_OFF_PAGE_COUNT..][0..4], hdr.page_count, .little);
    std.mem.writeInt(u16, out[HDR_OFF_PANEL_W..][0..2], hdr.panel_w, .little);
    std.mem.writeInt(u16, out[HDR_OFF_PANEL_H..][0..2], hdr.panel_h, .little);
    std.mem.writeInt(u64, out[HDR_OFF_PAGE_TABLE..][0..8], hdr.page_table_offset, .little);
    std.mem.writeInt(u64, out[HDR_OFF_TOC_OFFSET..][0..8], hdr.toc_offset, .little);
    std.mem.writeInt(u64, out[HDR_OFF_PAYLOAD_OFFSET..][0..8], hdr.payload_offset, .little);
    std.mem.writeInt(u64, out[HDR_OFF_TOTAL_SIZE..][0..8], hdr.total_size, .little);
    std.mem.writeInt(u32, out[HDR_OFF_TOC_COUNT..][0..4], hdr.toc_count, .little);
    std.mem.writeInt(u32, out[HDR_OFF_INDEX_CRC..][0..4], hdr.index_crc32, .little);
    @memcpy(out[HDR_OFF_TITLE .. HDR_OFF_TITLE + header_title_len], &hdr.title_buf);
    @memcpy(out[HDR_OFF_AUTHOR .. HDR_OFF_AUTHOR + header_author_len], &hdr.author_buf);
    std.mem.writeInt(u32, out[HDR_OFF_HEADER_CRC..][0..4], computeHeaderCrc32(out), .little);
}

/// Decodes and validates a 128-byte `.RBOOK` header (magic, version, CRC-32, dimensions).
pub fn decodeRbookHeader(raw: *const [HEADER_SIZE]u8) Error!RbookHeader {
    if (!std.mem.eql(u8, raw[HDR_OFF_MAGIC .. HDR_OFF_MAGIC + 4], &MAGIC)) return error.InvalidMagic;
    const version = std.mem.readInt(u16, raw[HDR_OFF_VERSION..][0..2], .little);
    if (version != VERSION) return error.UnsupportedVersion;
    const stored_crc = std.mem.readInt(u32, raw[HDR_OFF_HEADER_CRC..][0..4], .little);
    if (stored_crc != computeHeaderCrc32(raw)) return error.HeaderCrcMismatch;

    var hdr = RbookHeader{
        .version = version,
        .flags = std.mem.readInt(u16, raw[HDR_OFF_FLAGS..][0..2], .little),
        .page_count = std.mem.readInt(u32, raw[HDR_OFF_PAGE_COUNT..][0..4], .little),
        .panel_w = std.mem.readInt(u16, raw[HDR_OFF_PANEL_W..][0..2], .little),
        .panel_h = std.mem.readInt(u16, raw[HDR_OFF_PANEL_H..][0..2], .little),
        .page_table_offset = std.mem.readInt(u64, raw[HDR_OFF_PAGE_TABLE..][0..8], .little),
        .toc_offset = std.mem.readInt(u64, raw[HDR_OFF_TOC_OFFSET..][0..8], .little),
        .payload_offset = std.mem.readInt(u64, raw[HDR_OFF_PAYLOAD_OFFSET..][0..8], .little),
        .total_size = std.mem.readInt(u64, raw[HDR_OFF_TOTAL_SIZE..][0..8], .little),
        .toc_count = std.mem.readInt(u32, raw[HDR_OFF_TOC_COUNT..][0..4], .little),
        .index_crc32 = std.mem.readInt(u32, raw[HDR_OFF_INDEX_CRC..][0..4], .little),
        .header_crc32 = stored_crc,
    };
    @memcpy(&hdr.title_buf, raw[HDR_OFF_TITLE .. HDR_OFF_TITLE + header_title_len]);
    @memcpy(&hdr.author_buf, raw[HDR_OFF_AUTHOR .. HDR_OFF_AUTHOR + header_author_len]);

    if (hdr.panel_w == 0 or hdr.panel_h == 0 or hdr.panel_w > max_panel_dim or hdr.panel_h > max_panel_dim) {
        return error.InvalidDimensions;
    }
    if (hdr.page_count > max_page_count) return error.TooManyPages;
    if (hdr.toc_count > max_toc_count) return error.TooManyTocEntries;
    return hdr;
}

/// Serializes a 32-byte `PageRecord` in little-endian wire order.
pub fn encodePageRecord(rec: PageRecord, out: *[PAGE_RECORD_SIZE]u8) void {
    std.mem.writeInt(u64, out[REC_OFF_OFFSET..][0..8], rec.offset, .little);
    std.mem.writeInt(u32, out[REC_OFF_STORED_LEN..][0..4], rec.stored_len, .little);
    std.mem.writeInt(u32, out[REC_OFF_RAW_LEN..][0..4], rec.raw_len, .little);
    std.mem.writeInt(u32, out[REC_OFF_CRC32..][0..4], rec.crc32, .little);
    std.mem.writeInt(u16, out[REC_OFF_WIDTH..][0..2], rec.width, .little);
    std.mem.writeInt(u16, out[REC_OFF_HEIGHT..][0..2], rec.height, .little);
    out[REC_OFF_CODEC] = @backingInt(rec.codec);
    out[REC_OFF_FLAGS] = rec.flags;
    @memcpy(out[REC_OFF_RESERVED .. REC_OFF_RESERVED + 6], &rec.reserved);
}

/// Decodes and validates a 32-byte `PageRecord`.
pub fn decodePageRecord(raw: *const [PAGE_RECORD_SIZE]u8) Error!PageRecord {
    const codec = try PageCodec.fromByte(raw[REC_OFF_CODEC]);
    for (raw[REC_OFF_RESERVED .. REC_OFF_RESERVED + 6]) |b| {
        if (b != 0) return error.CorruptPageRecord;
    }
    const width = std.mem.readInt(u16, raw[REC_OFF_WIDTH..][0..2], .little);
    const height = std.mem.readInt(u16, raw[REC_OFF_HEIGHT..][0..2], .little);
    const expected_raw = try gray4PageByteLen(width, height);
    const raw_len = std.mem.readInt(u32, raw[REC_OFF_RAW_LEN..][0..4], .little);
    if (raw_len != expected_raw) return error.CorruptPageRecord;
    const stored_len = std.mem.readInt(u32, raw[REC_OFF_STORED_LEN..][0..4], .little);
    if (stored_len == 0 or (codec == .raw_gray4 and stored_len != raw_len)) return error.CorruptPageRecord;

    return .{
        .offset = std.mem.readInt(u64, raw[REC_OFF_OFFSET..][0..8], .little),
        .stored_len = stored_len,
        .raw_len = raw_len,
        .crc32 = std.mem.readInt(u32, raw[REC_OFF_CRC32..][0..4], .little),
        .width = width,
        .height = height,
        .codec = codec,
        .flags = raw[REC_OFF_FLAGS],
    };
}

/// Serializes a 32-byte `TocRecord` in little-endian wire order.
pub fn encodeTocRecord(rec: TocRecord, out: *[TOC_RECORD_SIZE]u8) void {
    std.mem.writeInt(u32, out[TOC_OFF_PAGE_INDEX..][0..4], rec.page_index, .little);
    std.mem.writeInt(u32, out[TOC_OFF_FLAGS..][0..4], rec.flags, .little);
    @memcpy(out[TOC_OFF_LABEL .. TOC_OFF_LABEL + toc_label_len], &rec.label_buf);
}

/// Decodes a 32-byte `TocRecord`.
pub fn decodeTocRecord(raw: *const [TOC_RECORD_SIZE]u8) TocRecord {
    var rec = TocRecord{
        .page_index = std.mem.readInt(u32, raw[TOC_OFF_PAGE_INDEX..][0..4], .little),
        .flags = std.mem.readInt(u32, raw[TOC_OFF_FLAGS..][0..4], .little),
    };
    @memcpy(&rec.label_buf, raw[TOC_OFF_LABEL .. TOC_OFF_LABEL + toc_label_len]);
    return rec;
}

/// Worst-case encoded byte length of `encodeRleGray4` for `raw_len` input bytes.
pub fn encodeRleWorstCaseLen(raw_len: usize) usize {
    if (raw_len == 0) return 0;
    return raw_len + ((raw_len + RLE_MAX_LITERAL - 1) / RLE_MAX_LITERAL);
}

/// Fast zero-heap PackBits-style byte-run RLE encoder tailored for 4-bit E-Ink pages.
/// Token format: `ctrl < 128` -> `ctrl + 1` literal bytes (`1..=128`);
/// `ctrl >= 128` -> `(ctrl - 128) + 2` copies (`2..=129`) of the next byte.
pub fn encodeRleGray4(src: []const u8, dst: []u8) Error!usize {
    var si: usize = 0;
    var di: usize = 0;
    while (si < src.len) {
        const run = countSameRun(src, si, RLE_MAX_RUN);
        if (run >= 3 or (run == 2 and si + 2 == src.len)) {
            if (dst.len - di < 2) return error.OutputBufferTooSmall;
            dst[di] = @intCast(128 + (run - 2));
            dst[di + 1] = src[si];
            di += 2;
            si += run;
        } else {
            const lit_start = si;
            var lit_len: usize = 0;
            while (si < src.len and lit_len < RLE_MAX_LITERAL) {
                if (countSameRun(src, si, 3) >= 3) break;
                si += 1;
                lit_len += 1;
            }
            if (dst.len - di < 1 + lit_len) return error.OutputBufferTooSmall;
            dst[di] = @intCast(lit_len - 1);
            @memcpy(dst[di + 1 .. di + 1 + lit_len], src[lit_start .. lit_start + lit_len]);
            di += 1 + lit_len;
        }
    }
    return di;
}

/// Fast zero-heap PackBits-style RLE decoder with strict bounds checks.
pub fn decodeRleGray4(src: []const u8, dst: []u8) Error!usize {
    var si: usize = 0;
    var di: usize = 0;
    while (si < src.len) {
        const ctrl = src[si];
        si += 1;
        if (ctrl < 128) {
            const count: usize = @as(usize, ctrl) + 1;
            if (count > src.len - si) return error.CorruptRleStream;
            if (count > dst.len - di) return error.OutputBufferTooSmall;
            @memcpy(dst[di .. di + count], src[si .. si + count]);
            si += count;
            di += count;
        } else {
            const count: usize = @as(usize, ctrl - 128) + 2;
            if (si >= src.len) return error.CorruptRleStream;
            if (count > dst.len - di) return error.OutputBufferTooSmall;
            @memset(dst[di .. di + count], src[si]);
            si += 1;
            di += count;
        }
    }
    return di;
}

/// Zero-heap random-access `.RBOOK` v1 reader.
pub const RbookReader = struct {
    header: RbookHeader,

    /// Opens and validates magic, version, header CRC, index CRC, overflow-safe
    /// offsets, and `total_size <= hook.file_size`.
    pub fn open(hook: ReadAtHook) Error!RbookReader {
        if (hook.file_size < HEADER_SIZE) return error.CorruptHeader;
        var raw_hdr: [HEADER_SIZE]u8 = undefined;
        try hook.readAt(0, &raw_hdr);
        const hdr = try decodeRbookHeader(&raw_hdr);
        if (hdr.total_size < HEADER_SIZE or hdr.total_size > hook.file_size) return error.CorruptHeader;

        const pt_bytes = std.math.mul(u64, @as(u64, hdr.page_count), PAGE_RECORD_SIZE) catch return error.Overflow;
        if (hdr.page_table_offset < HEADER_SIZE) return error.CorruptHeader;
        const pt_end = std.math.add(u64, hdr.page_table_offset, pt_bytes) catch return error.Overflow;
        if (pt_end > hdr.total_size) return error.CorruptHeader;

        var min_payload = pt_end;
        if (hdr.toc_count > 0) {
            const toc_bytes = std.math.mul(u64, @as(u64, hdr.toc_count), TOC_RECORD_SIZE) catch return error.Overflow;
            if (hdr.toc_offset < HEADER_SIZE) return error.CorruptHeader;
            const toc_end = std.math.add(u64, hdr.toc_offset, toc_bytes) catch return error.Overflow;
            if (toc_end > hdr.total_size) return error.CorruptHeader;
            if (rangesOverlap(hdr.page_table_offset, pt_end, hdr.toc_offset, toc_end)) return error.CorruptHeader;
            if (toc_end > min_payload) min_payload = toc_end;
        } else if (hdr.toc_offset != 0 and hdr.toc_offset > hdr.total_size) {
            return error.CorruptHeader;
        }
        if (hdr.payload_offset < min_payload or hdr.payload_offset > hdr.total_size) return error.CorruptHeader;

        var idx_crc = std.hash.Crc32.init();
        var chunk_buf: [512]u8 = undefined;
        var pos: u64 = 0;
        while (pos < pt_bytes) {
            const take: usize = @intCast(@min(pt_bytes - pos, @as(u64, chunk_buf.len)));
            try hook.readAt(hdr.page_table_offset + pos, chunk_buf[0..take]);
            idx_crc.update(chunk_buf[0..take]);
            pos += take;
        }
        if (idx_crc.final() != hdr.index_crc32) return error.IndexCrcMismatch;
        return .{ .header = hdr };
    }

    pub fn pageCount(self: *const RbookReader) u32 {
        return self.header.page_count;
    }

    pub fn tocCount(self: *const RbookReader) u32 {
        return self.header.toc_count;
    }

    /// O(1) single-seek read and bounds validation of `PageRecord`.
    pub fn readPageRecord(self: *const RbookReader, hook: ReadAtHook, page_idx: u32) Error!PageRecord {
        if (page_idx >= self.header.page_count) return error.InvalidPageIndex;
        var raw: [PAGE_RECORD_SIZE]u8 = undefined;
        try hook.readAt(self.header.page_table_offset + @as(u64, page_idx) * PAGE_RECORD_SIZE, &raw);
        const rec = try decodePageRecord(&raw);
        if (rec.offset < self.header.payload_offset) return error.OutOfBounds;
        const end = std.math.add(u64, rec.offset, @as(u64, rec.stored_len)) catch return error.Overflow;
        if (end > self.header.total_size) return error.OutOfBounds;
        return rec;
    }

    /// O(1) single-seek read and validation of `TocRecord`.
    pub fn readTocRecord(self: *const RbookReader, hook: ReadAtHook, toc_idx: u32) Error!TocRecord {
        if (toc_idx >= self.header.toc_count) return error.InvalidTocIndex;
        var raw: [TOC_RECORD_SIZE]u8 = undefined;
        try hook.readAt(self.header.toc_offset + @as(u64, toc_idx) * TOC_RECORD_SIZE, &raw);
        const rec = decodeTocRecord(&raw);
        if (rec.page_index >= self.header.page_count) return error.InvalidTocEntry;
        return rec;
    }

    /// Single-seek O(1) page load into packed 4-bit `out_gray4` + IEEE CRC-32 check.
    pub fn loadPageGray4(
        self: *const RbookReader,
        hook: ReadAtHook,
        page_idx: u32,
        scratch: []u8,
        out_gray4: []u8,
        inflate_fn: ?InflateFn,
    ) Error!usize {
        const rec = try self.readPageRecord(hook, page_idx);
        return self.loadPageRecordGray4(hook, rec, scratch, out_gray4, inflate_fn);
    }

    /// Loads an already-validated `PageRecord` into packed 4-bit `out_gray4` + IEEE CRC-32 check.
    /// When `FLAG_CRC_STORED` is set, validates CRC-32 over the stored payload before decoding.
    pub fn loadPageRecordGray4(
        self: *const RbookReader,
        hook: ReadAtHook,
        rec: PageRecord,
        scratch: []u8,
        out_gray4: []u8,
        inflate_fn: ?InflateFn,
    ) Error!usize {
        const raw_len: usize = @intCast(rec.raw_len);
        const stored_len: usize = @intCast(rec.stored_len);
        if (out_gray4.len < raw_len) return error.OutputBufferTooSmall;
        const dst = out_gray4[0..raw_len];
        const crc_stored = self.header.hasCrcStored();

        switch (rec.codec) {
            .raw_gray4 => {
                if (stored_len != raw_len) return error.SizeMismatch;
                try hook.readAt(rec.offset, dst);
                if (std.hash.Crc32.hash(dst) != rec.crc32) return error.PageCrcMismatch;
            },
            .rle_gray4 => {
                if (scratch.len < stored_len) return error.ScratchTooSmall;
                try hook.readAt(rec.offset, scratch[0..stored_len]);
                if (crc_stored and std.hash.Crc32.hash(scratch[0..stored_len]) != rec.crc32) return error.PageCrcMismatch;
                if (try decodeRleGray4(scratch[0..stored_len], dst) != raw_len) return error.SizeMismatch;
                if (!crc_stored and std.hash.Crc32.hash(dst) != rec.crc32) return error.PageCrcMismatch;
            },
            .deflate_gray4 => {
                const inflate = inflate_fn orelse return error.MissingInflateCallback;
                if (scratch.len < stored_len) return error.ScratchTooSmall;
                try hook.readAt(rec.offset, scratch[0..stored_len]);
                if (crc_stored and std.hash.Crc32.hash(scratch[0..stored_len]) != rec.crc32) return error.PageCrcMismatch;
                if (try inflate(scratch[0..stored_len], dst) != raw_len) return error.SizeMismatch;
                if (!crc_stored and std.hash.Crc32.hash(dst) != rec.crc32) return error.PageCrcMismatch;
            },
        }
        return raw_len;
    }
};

/// Full read-back integrity audit verifying header CRC, index CRC, TOC bounds,
/// and every page's decoded length and IEEE CRC-32 in O(1) RAM for raw/RLE.
pub fn verifyRbook(hook: ReadAtHook, scratch: []u8, inflate_fn: ?InflateFn) Error!VerifyReport {
    if (scratch.len == 0) return error.ScratchTooSmall;
    const reader = try RbookReader.open(hook);
    for (0..reader.header.toc_count) |ti_idx| {
        const ti: u32 = @intCast(ti_idx);
        _ = try reader.readTocRecord(hook, ti);
    }

    var report = VerifyReport{
        .page_count = reader.header.page_count,
        .toc_count = reader.header.toc_count,
        .total_size = reader.header.total_size,
    };
    const crc_stored = reader.header.hasCrcStored();
    for (0..reader.header.page_count) |pi_idx| {
        const pi: u32 = @intCast(pi_idx);
        const rec = try reader.readPageRecord(hook, pi);
        try verifySinglePage(hook, rec, crc_stored, scratch, inflate_fn);
        report.total_raw_bytes += rec.raw_len;
        report.total_stored_bytes += rec.stored_len;
    }
    return report;
}

/// Streams pages one-by-one from `provider` into `sink` with zero heap and O(1) metadata RAM.
pub fn writeRbookFromPages(
    sink: WriteAtHook,
    opts: WriteOptions,
    page_count: u32,
    provider: PageProviderHook,
    toc: []const TocRecord,
    raw_scratch: []u8,
    enc_scratch: []u8,
) Error!WriteReport {
    if (opts.panel_w == 0 or opts.panel_h == 0 or opts.panel_w > max_panel_dim or opts.panel_h > max_panel_dim) {
        return error.InvalidDimensions;
    }
    if (page_count > max_page_count) return error.TooManyPages;
    if (toc.len > max_toc_count) return error.TooManyTocEntries;
    for (toc) |entry| {
        if (entry.page_index >= page_count) return error.InvalidTocEntry;
    }

    const pt_off: u64 = HEADER_SIZE;
    const pt_bytes: u64 = @as(u64, page_count) * PAGE_RECORD_SIZE;
    const toc_bytes: u64 = @as(u64, toc.len) * TOC_RECORD_SIZE;
    const toc_off: u64 = if (toc.len > 0) pt_off + pt_bytes else 0;
    const payload_off: u64 = pt_off + pt_bytes + toc_bytes;

    var cursor: u64 = payload_off;
    var index_crc = std.hash.Crc32.init();
    var total_raw: u64 = 0;
    var total_stored: u64 = 0;

    const crc_stored = (opts.flags & FLAG_CRC_STORED) != 0;
    for (0..page_count) |pi_idx| {
        const pi: u32 = @intCast(pi_idx);
        const meta = try provider.fetch_page_fn(provider.ctx, pi, raw_scratch);
        const raw_len_u32 = try gray4PageByteLen(meta.width, meta.height);
        const raw_len: usize = @intCast(raw_len_u32);
        if (raw_scratch.len < raw_len) return error.OutputBufferTooSmall;
        const raw_px = raw_scratch[0..raw_len];

        const stored: []const u8 = switch (meta.codec) {
            .raw_gray4 => raw_px,
            .rle_gray4 => enc_scratch[0..try encodeRleGray4(raw_px, enc_scratch)],
            .deflate_gray4 => blk: {
                const deflate = opts.deflate_fn orelse return error.MissingDeflateCallback;
                break :blk enc_scratch[0..try deflate(raw_px, enc_scratch)];
            },
        };
        if (stored.len == 0 or stored.len > std.math.maxInt(u32)) return error.SizeMismatch;
        const page_crc = if (crc_stored) std.hash.Crc32.hash(stored) else std.hash.Crc32.hash(raw_px);
        try sink.writeAt(cursor, stored);

        var raw_rec: [PAGE_RECORD_SIZE]u8 = undefined;
        encodePageRecord(.{
            .offset = cursor,
            .stored_len = @intCast(stored.len),
            .raw_len = raw_len_u32,
            .crc32 = page_crc,
            .width = meta.width,
            .height = meta.height,
            .codec = meta.codec,
            .flags = meta.flags,
        }, &raw_rec);
        index_crc.update(&raw_rec);
        try sink.writeAt(pt_off + @as(u64, pi) * PAGE_RECORD_SIZE, &raw_rec);

        cursor = std.math.add(u64, cursor, @as(u64, stored.len)) catch return error.Overflow;
        total_raw += raw_len_u32;
        total_stored += stored.len;
    }

    for (toc, 0..) |entry, ti| {
        var raw_toc: [TOC_RECORD_SIZE]u8 = undefined;
        encodeTocRecord(entry, &raw_toc);
        try sink.writeAt(toc_off + @as(u64, ti) * TOC_RECORD_SIZE, &raw_toc);
    }

    const final_idx_crc = index_crc.final();
    var hdr = RbookHeader{
        .version = VERSION,
        .flags = opts.flags,
        .page_count = page_count,
        .panel_w = opts.panel_w,
        .panel_h = opts.panel_h,
        .page_table_offset = pt_off,
        .toc_offset = toc_off,
        .payload_offset = payload_off,
        .total_size = cursor,
        .toc_count = @intCast(toc.len),
        .index_crc32 = final_idx_crc,
    };
    copyTruncNul(&hdr.title_buf, opts.title);
    copyTruncNul(&hdr.author_buf, opts.author);

    var raw_hdr: [HEADER_SIZE]u8 = undefined;
    buildRbookHeader(hdr, &raw_hdr);
    try sink.writeAt(0, &raw_hdr);

    return .{
        .page_count = page_count,
        .toc_count = @intCast(toc.len),
        .total_size = cursor,
        .total_raw_bytes = total_raw,
        .total_stored_bytes = total_stored,
        .header_crc32 = std.mem.readInt(u32, raw_hdr[HDR_OFF_HEADER_CRC..][0..4], .little),
        .index_crc32 = final_idx_crc,
    };
}

fn verifySinglePage(hook: ReadAtHook, rec: PageRecord, crc_stored: bool, scratch: []u8, inflate_fn: ?InflateFn) Error!void {
    switch (rec.codec) {
        .raw_gray4 => {
            if (rec.stored_len != rec.raw_len) return error.SizeMismatch;
            var crc = std.hash.Crc32.init();
            var pos: u64 = 0;
            while (pos < rec.stored_len) {
                const take: usize = @intCast(@min(@as(u64, rec.stored_len) - pos, @as(u64, scratch.len)));
                try hook.readAt(rec.offset + pos, scratch[0..take]);
                crc.update(scratch[0..take]);
                pos += take;
            }
            if (crc.final() != rec.crc32) return error.PageCrcMismatch;
        },
        .rle_gray4 => try verifyRlePageStreaming(hook, rec, crc_stored, scratch),
        .deflate_gray4 => {
            const inflate = inflate_fn orelse return error.MissingInflateCallback;
            const stored_len: usize = @intCast(rec.stored_len);
            const raw_len: usize = @intCast(rec.raw_len);
            const needed = std.math.add(usize, stored_len, raw_len) catch return error.ScratchTooSmall;
            if (scratch.len < needed) return error.ScratchTooSmall;
            try hook.readAt(rec.offset, scratch[0..stored_len]);
            if (crc_stored and std.hash.Crc32.hash(scratch[0..stored_len]) != rec.crc32) return error.PageCrcMismatch;
            const out = scratch[stored_len .. stored_len + raw_len];
            if (try inflate(scratch[0..stored_len], out) != raw_len) return error.SizeMismatch;
            if (!crc_stored and std.hash.Crc32.hash(out) != rec.crc32) return error.PageCrcMismatch;
        },
    }
}

fn verifyRlePageStreaming(hook: ReadAtHook, rec: PageRecord, crc_stored: bool, scratch: []u8) Error!void {
    const State = enum { ctrl, literal, repeat_val };
    var state: State = .ctrl;
    var rem_lit: usize = 0;
    var rep_count: usize = 0;
    var decoded_len: u64 = 0;
    var crc = std.hash.Crc32.init();
    var repeat_buf: [RLE_MAX_RUN]u8 = undefined;

    var pos: u64 = 0;
    while (pos < rec.stored_len) {
        const take: usize = @intCast(@min(@as(u64, rec.stored_len) - pos, @as(u64, scratch.len)));
        try hook.readAt(rec.offset + pos, scratch[0..take]);
        if (crc_stored) crc.update(scratch[0..take]);
        pos += take;

        var i: usize = 0;
        while (i < take) {
            switch (state) {
                .ctrl => {
                    const ctrl = scratch[i];
                    i += 1;
                    if (ctrl < 128) {
                        rem_lit = @as(usize, ctrl) + 1;
                        state = .literal;
                    } else {
                        rep_count = @as(usize, ctrl - 128) + 2;
                        state = .repeat_val;
                    }
                },
                .literal => {
                    const step = @min(rem_lit, take - i);
                    if (!crc_stored) crc.update(scratch[i .. i + step]);
                    decoded_len += step;
                    if (decoded_len > rec.raw_len) return error.SizeMismatch;
                    i += step;
                    rem_lit -= step;
                    if (rem_lit == 0) state = .ctrl;
                },
                .repeat_val => {
                    const val = scratch[i];
                    i += 1;
                    decoded_len += rep_count;
                    if (decoded_len > rec.raw_len) return error.SizeMismatch;
                    if (!crc_stored) {
                        @memset(repeat_buf[0..rep_count], val);
                        crc.update(repeat_buf[0..rep_count]);
                    }
                    state = .ctrl;
                },
            }
        }
    }
    if (state != .ctrl) return error.CorruptRleStream;
    if (decoded_len != rec.raw_len) return error.SizeMismatch;
    if (crc.final() != rec.crc32) return error.PageCrcMismatch;
}

fn countSameRun(src: []const u8, start: usize, max_len: usize) usize {
    const val = src[start];
    const limit = @min(src.len - start, max_len);
    var n: usize = 1;
    while (n < limit and src[start + n] == val) : (n += 1) {}
    return n;
}

fn rangesOverlap(a_start: u64, a_end: u64, b_start: u64, b_end: u64) bool {
    return a_start < b_end and b_start < a_end;
}

fn trimNul(buf: []const u8) []const u8 {
    for (buf, 0..) |b, i| {
        if (b == 0) return buf[0..i];
    }
    return buf;
}

fn copyTruncNul(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
}

test "rbook header, page record, and toc record binary layout proofs" {
    try std.testing.expectEqual(@as(usize, 128), HEADER_SIZE);
    try std.testing.expectEqual(@as(usize, 32), PAGE_RECORD_SIZE);
    try std.testing.expectEqual(@as(usize, 32), TOC_RECORD_SIZE);
    try std.testing.expectEqual(@as(usize, 776_128), default_panel_gray4_bytes);

    var hdr = RbookHeader{
        .flags = FLAG_RTL | FLAG_IMAGE_PAGES,
        .page_count = 12,
        .panel_w = default_panel_w,
        .panel_h = default_panel_h,
        .page_table_offset = HEADER_SIZE,
        .toc_offset = HEADER_SIZE + 12 * PAGE_RECORD_SIZE,
        .payload_offset = HEADER_SIZE + 12 * PAGE_RECORD_SIZE + 2 * TOC_RECORD_SIZE,
        .total_size = 65_536,
        .toc_count = 2,
        .index_crc32 = 0x1234_5678,
    };
    copyTruncNul(&hdr.title_buf, "Berserk Vol 01");
    copyTruncNul(&hdr.author_buf, "Kentaro Miura");

    var raw_hdr: [HEADER_SIZE]u8 = undefined;
    buildRbookHeader(hdr, &raw_hdr);
    try std.testing.expectEqualStrings("RBOK", raw_hdr[0..4]);

    const decoded = try decodeRbookHeader(&raw_hdr);
    try std.testing.expectEqual(@as(u16, 1), decoded.version);
    try std.testing.expect(decoded.isRtl());
    try std.testing.expect(decoded.hasImagePages());
    try std.testing.expect(!decoded.hasReflowText());
    try std.testing.expectEqual(@as(u32, 12), decoded.page_count);
    try std.testing.expectEqualStrings("Berserk Vol 01", decoded.title());
    try std.testing.expectEqualStrings("Kentaro Miura", decoded.author());

    const rec = PageRecord{
        .offset = 512,
        .stored_len = 1200,
        .raw_len = try gray4PageByteLen(64, 32),
        .crc32 = 0xDEAD_BEEF,
        .width = 64,
        .height = 32,
        .codec = .rle_gray4,
        .flags = PAGE_FLAG_DOUBLE_SPREAD,
    };
    var raw_rec: [PAGE_RECORD_SIZE]u8 = undefined;
    encodePageRecord(rec, &raw_rec);
    const dec_rec = try decodePageRecord(&raw_rec);
    try std.testing.expectEqual(rec.offset, dec_rec.offset);
    try std.testing.expectEqual(rec.crc32, dec_rec.crc32);
    try std.testing.expectEqual(PageCodec.rle_gray4, dec_rec.codec);

    const toc = TocRecord.init(5, 1, "Chapter 2: Arrival");
    var raw_toc: [TOC_RECORD_SIZE]u8 = undefined;
    encodeTocRecord(toc, &raw_toc);
    const dec_toc = decodeTocRecord(&raw_toc);
    try std.testing.expectEqual(@as(u32, 5), dec_toc.page_index);
    try std.testing.expectEqualStrings("Chapter 2: Arrival", dec_toc.label());
}

test "rle gray4 manga compression ratio > 10x, random noise worst case, and corrupt rejection" {
    const TestBufs = struct {
        var manga_page: [default_panel_gray4_bytes]u8 = undefined;
        var encoded: [default_panel_gray4_bytes + 8192]u8 = undefined;
        var decoded: [default_panel_gray4_bytes]u8 = undefined;
    };

    @memset(&TestBufs.manga_page, 0xFF);
    const row_bytes: usize = default_panel_w / 2;
    for (80..1368) |y| {
        const row_off = y * row_bytes;
        if (y < 92 or y >= 1356 or (y >= 700 and y < 712)) {
            @memset(TestBufs.manga_page[row_off + 30 .. row_off + row_bytes - 30], 0x00);
        } else {
            @memset(TestBufs.manga_page[row_off + 30 .. row_off + 36], 0x00);
            @memset(TestBufs.manga_page[row_off + row_bytes - 36 .. row_off + row_bytes - 30], 0x00);
            if (y >= 200 and y < 500) {
                @memset(TestBufs.manga_page[row_off + 80 .. row_off + 420], 0xCC);
            }
        }
    }

    const enc_len = try encodeRleGray4(&TestBufs.manga_page, &TestBufs.encoded);
    try std.testing.expect(enc_len * 10 < TestBufs.manga_page.len);
    const dec_len = try decodeRleGray4(TestBufs.encoded[0..enc_len], &TestBufs.decoded);
    try std.testing.expectEqual(TestBufs.manga_page.len, dec_len);
    try std.testing.expectEqualSlices(u8, &TestBufs.manga_page, &TestBufs.decoded);

    @memset(&TestBufs.manga_page, 0x00);
    const black_len = try encodeRleGray4(&TestBufs.manga_page, &TestBufs.encoded);
    try std.testing.expect(black_len * 50 < TestBufs.manga_page.len);
    try std.testing.expectEqual(TestBufs.manga_page.len, try decodeRleGray4(TestBufs.encoded[0..black_len], &TestBufs.decoded));
    try std.testing.expectEqualSlices(u8, &TestBufs.manga_page, &TestBufs.decoded);

    var noise: [4099]u8 = undefined;
    var state: u32 = 0xA5A5_1337;
    for (&noise) |*b| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        b.* = @truncate(state);
    }
    var noise_enc: [4200]u8 = undefined;
    var noise_dec: [4099]u8 = undefined;
    const n_enc = try encodeRleGray4(&noise, &noise_enc);
    try std.testing.expect(n_enc <= encodeRleWorstCaseLen(noise.len));
    try std.testing.expectEqual(noise.len, try decodeRleGray4(noise_enc[0..n_enc], &noise_dec));
    try std.testing.expectEqualSlices(u8, &noise, &noise_dec);

    var small_enc: [32]u8 = undefined;
    var small_dec: [140]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try encodeRleGray4(&.{}, &small_enc));
    try std.testing.expectEqual(@as(usize, 0), try decodeRleGray4(&.{}, &small_dec));
    const run130: [130]u8 = @splat(0x77);
    const e130 = try encodeRleGray4(&run130, &small_enc);
    try std.testing.expectEqual(@as(usize, 4), e130);
    try std.testing.expectEqual(@as(usize, 130), try decodeRleGray4(small_enc[0..e130], &small_dec));
    try std.testing.expectEqualSlices(u8, &run130, small_dec[0..130]);

    var tiny_out: [4]u8 = undefined;
    try std.testing.expectError(error.CorruptRleStream, decodeRleGray4(&.{ 0x03, 0xAA, 0xBB }, &tiny_out));
    try std.testing.expectError(error.CorruptRleStream, decodeRleGray4(&.{0x82}, &tiny_out));
    try std.testing.expectError(error.OutputBufferTooSmall, decodeRleGray4(&.{ 0x04, 1, 2, 3, 4, 5 }, &tiny_out));
    try std.testing.expectError(error.OutputBufferTooSmall, decodeRleGray4(&.{ 0x83, 0xFF }, &tiny_out));
}

test "rbook full writer, O(1) reader load, verifyRbook, and tamper rejection" {
    const w: u16 = 64;
    const h: u16 = 32;
    try std.testing.expectEqual(@as(u32, 1024), try gray4PageByteLen(w, h));

    var p0: [1024]u8 = @splat(0xFF);
    @memset(p0[128..384], 0x00);
    var p1: [1024]u8 = undefined;
    for (&p1, 0..) |*b, i| b.* = @truncate((i * 37) ^ 0x5A);
    var p2: [1024]u8 = @splat(0xEE);
    @memset(p2[0..64], 0x11);

    const specs = [_]WritePageSpec{
        .{ .width = w, .height = h, .codec = .rle_gray4, .raw_gray4 = &p0 },
        .{ .width = w, .height = h, .codec = .raw_gray4, .raw_gray4 = &p1 },
        .{ .width = w, .height = h, .codec = .rle_gray4, .raw_gray4 = &p2 },
    };
    const toc = [_]TocRecord{
        TocRecord.init(0, 0, "Cover"),
        TocRecord.init(1, 0, "Chapter 1"),
    };

    var file_buf: [8192]u8 = undefined;
    var sink = SliceSink{ .buf = &file_buf };
    var raw_scratch: [1024]u8 = undefined;
    var enc_scratch: [1200]u8 = undefined;
    const prov = SlicePageProvider{ .pages = &specs };

    const wr = try writeRbookFromPages(
        sink.hook(),
        .{ .flags = FLAG_RTL | FLAG_IMAGE_PAGES, .panel_w = w, .panel_h = h, .title = "Test Manga", .author = "Test Author" },
        specs.len,
        prov.hook(),
        &toc,
        &raw_scratch,
        &enc_scratch,
    );
    try std.testing.expectEqual(@as(u32, 3), wr.page_count);
    try std.testing.expect(wr.total_stored_bytes < wr.total_raw_bytes);

    const src = sink.asSource();
    const reader = try RbookReader.open(src.hook());
    try std.testing.expectEqualStrings("Test Manga", reader.header.title());
    try std.testing.expectEqualStrings("Test Author", reader.header.author());
    try std.testing.expect(reader.header.isRtl());

    const toc1 = try reader.readTocRecord(src.hook(), 1);
    try std.testing.expectEqual(@as(u32, 1), toc1.page_index);
    try std.testing.expectEqualStrings("Chapter 1", toc1.label());

    var out_page: [1024]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1024), try reader.loadPageGray4(src.hook(), 0, &enc_scratch, &out_page, null));
    try std.testing.expectEqualSlices(u8, &p0, &out_page);
    try std.testing.expectEqual(@as(usize, 1024), try reader.loadPageGray4(src.hook(), 1, &enc_scratch, &out_page, null));
    try std.testing.expectEqualSlices(u8, &p1, &out_page);
    try std.testing.expectEqual(@as(usize, 1024), try reader.loadPageGray4(src.hook(), 2, &enc_scratch, &out_page, null));
    try std.testing.expectEqualSlices(u8, &p2, &out_page);

    var tiny_scratch: [64]u8 = undefined;
    const vr = try verifyRbook(src.hook(), &tiny_scratch, null);
    try std.testing.expectEqual(@as(u32, 3), vr.page_count);
    try std.testing.expectEqual(wr.total_size, vr.total_size);

    var tampered: [8192]u8 = undefined;
    @memcpy(tampered[0..sink.written_len], sink.written());
    tampered[HDR_OFF_TITLE] ^= 0x01;
    try std.testing.expectError(error.HeaderCrcMismatch, RbookReader.open((SliceSource{ .data = tampered[0..sink.written_len] }).hook()));

    @memcpy(tampered[0..sink.written_len], sink.written());
    tampered[HEADER_SIZE + REC_OFF_CRC32] ^= 0x80;
    try std.testing.expectError(error.IndexCrcMismatch, RbookReader.open((SliceSource{ .data = tampered[0..sink.written_len] }).hook()));

    @memcpy(tampered[0..sink.written_len], sink.written());
    const rec1 = try reader.readPageRecord(src.hook(), 1);
    tampered[@intCast(rec1.offset + 10)] ^= 0xFF;
    const bad_src = SliceSource{ .data = tampered[0..sink.written_len] };
    try std.testing.expectError(error.PageCrcMismatch, reader.loadPageGray4(bad_src.hook(), 1, &enc_scratch, &out_page, null));
    try std.testing.expectError(error.PageCrcMismatch, verifyRbook(bad_src.hook(), &tiny_scratch, null));

    const trunc_src = SliceSource{ .data = sink.written()[0 .. sink.written_len - 1] };
    try std.testing.expectError(error.CorruptHeader, RbookReader.open(trunc_src.hook()));
}

test "rbook deflate_gray4 pluggable callback roundtrip and error paths" {
    const StoredDeflate = struct {
        const MockErr = error{ OutputBufferTooSmall, InvalidDeflateStream };

        fn deflate(src: []const u8, dst: []u8) Error!usize {
            if (src.len > 65_535) return error.DeflateFailed;
            if (dst.len < src.len + 5) return error.OutputBufferTooSmall;
            const len16: u16 = @intCast(src.len);
            dst[0] = 0x01;
            std.mem.writeInt(u16, dst[1..3], len16, .little);
            std.mem.writeInt(u16, dst[3..5], ~len16, .little);
            @memcpy(dst[5 .. 5 + src.len], src);
            return 5 + src.len;
        }

        fn inflateRawLikeZipReader(src: []const u8, dst: []u8) MockErr!usize {
            if (src.len < 5 or src[0] != 0x01) return error.InvalidDeflateStream;
            const len16 = std.mem.readInt(u16, src[1..3], .little);
            if ((len16 ^ std.mem.readInt(u16, src[3..5], .little)) != 0xFFFF) return error.InvalidDeflateStream;
            if (src.len != 5 + @as(usize, len16)) return error.InvalidDeflateStream;
            if (dst.len < len16) return error.OutputBufferTooSmall;
            @memcpy(dst[0..len16], src[5 .. 5 + len16]);
            return len16;
        }
    };

    var page: [512]u8 = undefined;
    for (&page, 0..) |*b, i| b.* = @truncate((i * 13) + 7);
    const specs = [_]WritePageSpec{
        .{ .width = 32, .height = 32, .codec = .deflate_gray4, .raw_gray4 = &page },
    };
    const prov = SlicePageProvider{ .pages = &specs };

    var file_buf: [2048]u8 = undefined;
    var sink = SliceSink{ .buf = &file_buf };
    var raw_scratch: [512]u8 = undefined;
    var enc_scratch: [600]u8 = undefined;

    _ = try writeRbookFromPages(
        sink.hook(),
        .{ .panel_w = 32, .panel_h = 32, .title = "Deflate Book", .deflate_fn = StoredDeflate.deflate },
        specs.len,
        prov.hook(),
        &.{},
        &raw_scratch,
        &enc_scratch,
    );

    const src = sink.asSource();
    const reader = try RbookReader.open(src.hook());
    const adapted_inflate = adaptInflate(StoredDeflate.inflateRawLikeZipReader);

    var out_page: [512]u8 = undefined;
    try std.testing.expectError(error.MissingInflateCallback, reader.loadPageGray4(src.hook(), 0, &enc_scratch, &out_page, null));
    try std.testing.expectEqual(@as(usize, 512), try reader.loadPageGray4(src.hook(), 0, &enc_scratch, &out_page, adapted_inflate));
    try std.testing.expectEqualSlices(u8, &page, &out_page);

    var verify_scratch: [1200]u8 = undefined;
    const vr = try verifyRbook(src.hook(), &verify_scratch, adapted_inflate);
    try std.testing.expectEqual(@as(u32, 1), vr.page_count);
    try std.testing.expect(reader.header.hasCrcStored());

    // Tampering stored deflate payload fails immediately with PageCrcMismatch (before inflate).
    var tampered: [2048]u8 = undefined;
    @memcpy(tampered[0..sink.written_len], sink.written());
    const rec0 = try reader.readPageRecord(src.hook(), 0);
    try std.testing.expectEqual(
        std.hash.Crc32.hash(sink.written()[@intCast(rec0.offset)..@intCast(rec0.offset + rec0.stored_len)]),
        rec0.crc32,
    );
    try std.testing.expect(rec0.crc32 != std.hash.Crc32.hash(&page));
    tampered[@intCast(rec0.offset + 2)] ^= 0x55;
    const bad_src = SliceSource{ .data = tampered[0..sink.written_len] };
    try std.testing.expectError(error.PageCrcMismatch, reader.loadPageGray4(bad_src.hook(), 0, &enc_scratch, &out_page, adapted_inflate));
    try std.testing.expectError(error.PageCrcMismatch, verifyRbook(bad_src.hook(), &verify_scratch, adapted_inflate));
}

test "rbook FLAG_CRC_STORED vs legacy v1 uncompressed CRC backward compatibility and longstrip page flag" {
    const w: u16 = 64;
    const h: u16 = 32;
    var p0: [1024]u8 = @splat(0xEE);
    @memset(p0[64..320], 0x22);
    const specs = [_]WritePageSpec{
        .{ .width = w, .height = h, .codec = .rle_gray4, .flags = PAGE_FLAG_LONGSTRIP_SLICE, .raw_gray4 = &p0 },
    };
    const prov = SlicePageProvider{ .pages = &specs };
    var raw_scratch: [1024]u8 = undefined;
    var enc_scratch: [1200]u8 = undefined;
    var out_page: [1024]u8 = undefined;
    var tiny_scratch: [64]u8 = undefined;

    // 1. Default WriteOptions sets FLAG_CRC_STORED -> crc32 covers stored RLE bytes.
    var stored_buf: [4096]u8 = undefined;
    var stored_sink = SliceSink{ .buf = &stored_buf };
    _ = try writeRbookFromPages(
        stored_sink.hook(),
        .{ .panel_w = w, .panel_h = h, .title = "Fast CRC" },
        specs.len,
        prov.hook(),
        &.{},
        &raw_scratch,
        &enc_scratch,
    );
    const s_src = stored_sink.asSource();
    const s_reader = try RbookReader.open(s_src.hook());
    try std.testing.expect(s_reader.header.hasCrcStored());
    const s_rec = try s_reader.readPageRecord(s_src.hook(), 0);
    try std.testing.expectEqual(PAGE_FLAG_LONGSTRIP_SLICE, s_rec.flags);
    try std.testing.expectEqual(
        std.hash.Crc32.hash(stored_sink.written()[@intCast(s_rec.offset)..@intCast(s_rec.offset + s_rec.stored_len)]),
        s_rec.crc32,
    );
    try std.testing.expect(s_rec.crc32 != std.hash.Crc32.hash(&p0));
    try std.testing.expectEqual(@as(usize, 1024), try s_reader.loadPageGray4(s_src.hook(), 0, &enc_scratch, &out_page, null));
    try std.testing.expectEqualSlices(u8, &p0, &out_page);
    _ = try verifyRbook(s_src.hook(), &tiny_scratch, null);

    // Tamper stored RLE byte -> rejected by both loadPageGray4 and verifyRbook.
    var bad_buf: [4096]u8 = undefined;
    @memcpy(bad_buf[0..stored_sink.written_len], stored_sink.written());
    bad_buf[@intCast(s_rec.offset + 1)] ^= 0xFF;
    const bad_s = SliceSource{ .data = bad_buf[0..stored_sink.written_len] };
    try std.testing.expectError(error.PageCrcMismatch, s_reader.loadPageGray4(bad_s.hook(), 0, &enc_scratch, &out_page, null));
    try std.testing.expectError(error.PageCrcMismatch, verifyRbook(bad_s.hook(), &tiny_scratch, null));

    // 2. Legacy v1 without FLAG_CRC_STORED -> crc32 covers uncompressed raw_gray4 bytes.
    var legacy_buf: [4096]u8 = undefined;
    var legacy_sink = SliceSink{ .buf = &legacy_buf };
    _ = try writeRbookFromPages(
        legacy_sink.hook(),
        .{ .flags = FLAG_IMAGE_PAGES, .panel_w = w, .panel_h = h, .title = "Legacy v1" },
        specs.len,
        prov.hook(),
        &.{},
        &raw_scratch,
        &enc_scratch,
    );
    const l_src = legacy_sink.asSource();
    const l_reader = try RbookReader.open(l_src.hook());
    try std.testing.expect(!l_reader.header.hasCrcStored());
    const l_rec = try l_reader.readPageRecord(l_src.hook(), 0);
    try std.testing.expectEqual(std.hash.Crc32.hash(&p0), l_rec.crc32);
    try std.testing.expectEqual(@as(usize, 1024), try l_reader.loadPageGray4(l_src.hook(), 0, &enc_scratch, &out_page, null));
    try std.testing.expectEqualSlices(u8, &p0, &out_page);
    _ = try verifyRbook(l_src.hook(), &tiny_scratch, null);
}
