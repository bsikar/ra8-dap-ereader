//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Embedded pre-baked 4-bit antialiased Liberation 2 font pack (`fonts_pack.bin`).
//! Source fonts: Liberation Sans & Liberation Serif 2.x (SIL Open Font License 1.1).
//! Generated deterministically by `tools/bake_fonts.py` (verify with `--check`).

const std = @import("std");

pub const PACK_BYTES: []const u8 = @embedFile("fonts_pack.bin");
pub const MAGIC = "UIGF";
pub const GLYPH_COUNT: u8 = 96; // Printable ASCII 0x20..0x7E + 0x7F middle dot (U+00B7)

pub const FontId = enum(u8) {
    sans_18 = 0,
    sans_24 = 1,
    sans_34_bold = 2,
    serif_26 = 3,
};

pub const FaceHeader = struct {
    ascent: u8,
    descent: u8,
    line_height: u8,
    px_size: u8,
    table_off: u32,
    blob_off: u32,
};

pub const GlyphMeta = struct {
    data_off: u16,
    width: u8,
    height: u8,
    x_off: i8,
    y_off: i8,
    advance: u8,
};

pub fn faceCount() u8 {
    return if (PACK_BYTES.len >= 8) PACK_BYTES[5] else 0;
}

pub fn faceHeader(id: FontId) FaceHeader {
    const off: usize = 8 + @as(usize, @backingInt(id)) * 12;
    return .{
        .ascent = PACK_BYTES[off],
        .descent = PACK_BYTES[off + 1],
        .line_height = PACK_BYTES[off + 2],
        .px_size = PACK_BYTES[off + 3],
        .table_off = std.mem.readInt(u32, PACK_BYTES[off + 4 ..][0..4], .little),
        .blob_off = std.mem.readInt(u32, PACK_BYTES[off + 8 ..][0..4], .little),
    };
}

pub fn glyphMeta(id: FontId, glyph_idx: u8) GlyphMeta {
    const hdr = faceHeader(id);
    const idx: usize = if (glyph_idx < GLYPH_COUNT) glyph_idx else ('?' - 0x20);
    const off: usize = @as(usize, hdr.table_off) + idx * 7;
    return .{
        .data_off = std.mem.readInt(u16, PACK_BYTES[off..][0..2], .little),
        .width = PACK_BYTES[off + 2],
        .height = PACK_BYTES[off + 3],
        .x_off = @bitCast(PACK_BYTES[off + 4]),
        .y_off = @bitCast(PACK_BYTES[off + 5]),
        .advance = PACK_BYTES[off + 6],
    };
}

pub fn glyphRleBytes(id: FontId, meta: GlyphMeta) []const u8 {
    const hdr = faceHeader(id);
    const start: usize = @as(usize, hdr.blob_off) + meta.data_off;
    return if (start < PACK_BYTES.len) PACK_BYTES[start..] else &.{};
}
