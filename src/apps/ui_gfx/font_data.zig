//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Embedded pre-baked 4-bit antialiased Liberation 2 font pack (`fonts_pack.bin`).
//! Source fonts: Liberation Sans & Liberation Serif 2.x (SIL Open Font License 1.1).
//! Generated deterministically by `tools/bake_fonts.py` (verify with `--check`).

const std = @import("std");

pub const PACK_BYTES: []const u8 = @embedFile("fonts_pack.bin");
pub const MAGIC = "UIGF";
pub const FACE_COUNT: u8 = 7;
pub const GLYPH_COUNT: u8 = 103; // ASCII 0x20..0x7E + middle dot + smart quotes + en/em-dash + ellipsis

pub const FontId = enum(u8) {
    sans_18 = 0,
    sans_24 = 1,
    sans_34_bold = 2,
    serif_20 = 3,
    serif_24 = 4,
    serif_28 = 5,
    serif_34 = 6,

    /// Backwards-compatible alias for unowned `theme.zig` / `ui_gfx/root.zig` callers.
    pub const serif_26: FontId = .serif_24;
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

test "font_data exposes 7 faces with 103 glyphs and monotonic serif metrics" {
    try std.testing.expectEqualStrings(MAGIC, PACK_BYTES[0..4]);
    try std.testing.expectEqual(FACE_COUNT, faceCount());
    try std.testing.expectEqual(GLYPH_COUNT, PACK_BYTES[6]);
    try std.testing.expectEqual(FontId.serif_24, FontId.serif_26);

    const h20 = faceHeader(.serif_20);
    const h24 = faceHeader(.serif_24);
    const h28 = faceHeader(.serif_28);
    const h34 = faceHeader(.serif_34);
    try std.testing.expect(h20.line_height < h24.line_height);
    try std.testing.expect(h24.line_height < h28.line_height);
    try std.testing.expect(h28.line_height < h34.line_height);

    // Verify all 8 extended typographic glyphs (indices 95..102) have non-zero advance & bitmap.
    for (std.enums.values(FontId)) |fid| {
        for (95..103) |gi| {
            const m = glyphMeta(fid, @intCast(gi));
            try std.testing.expect(m.advance > 0);
            try std.testing.expect(m.width > 0 and m.height > 0);
        }
    }
}
