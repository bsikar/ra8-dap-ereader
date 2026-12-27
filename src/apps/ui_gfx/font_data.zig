//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Embedded pre-baked 4-bit antialiased Liberation 2 font pack (`fonts_pack.bin`).
//! Source fonts: Liberation Sans & Liberation Serif 2.x (SIL Open Font License 1.1).
//! Generated deterministically by `tools/bake_fonts.py` (verify with `--check`).
//!
//! Format v2 (`UIGF` magic): 7 faces x (127 direct RLE4 bitmaps + 53 composite
//! Western European Latin-1 letters = 180 directly renderable Unicode codepoints).

const std = @import("std");
const builtin = @import("builtin");

/// On the Cortex-M85 target the 75 KiB pack lives in Octal NOR XIP (`NOR_FONTS_UI`,
/// `0x9074_0000`, `.nor_fonts_ui` output section) instead of `MRAM_APP_A`; OSPI0 CS1 XIP is
/// brought up by `board_init` (`initOspiNor`) long before the first frame renders.
const pack_in_nor = builtin.os.tag == .freestanding;
const pack_raw = @embedFile("fonts_pack.bin");
const pack_nor_storage: [pack_raw.len]u8 linksection(".nor_fonts_ui") = pack_raw.*;
pub const PACK_BYTES: []const u8 = if (pack_in_nor) &pack_nor_storage else pack_raw;
pub const MAGIC = "UIGF";
pub const PACK_VERSION: u8 = 2;
pub const FACE_COUNT: u8 = 7;
pub const GLYPH_COUNT: u8 = 127;
pub const COMPOSITE_COUNT: u8 = 53;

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

pub const MarkOffset = struct {
    x_off: i8,
    y_off: i8,
};

pub const CompositeRef = struct {
    base_idx: u8,
    mark_idx: u8,
    comp_idx: u8,
};

pub const GlyphLookup = union(enum) {
    direct: u8,
    composite: CompositeRef,
};

// Direct bitmap indices in `fonts_pack.bin` matching `tools/bake_fonts.py` `CODEPOINTS`.
const IDX_MIDDLE_DOT: u8 = 95;
const IDX_LSQUO: u8 = 96;
const IDX_RSQUO: u8 = 97;
const IDX_LDQUO: u8 = 98;
const IDX_RDQUO: u8 = 99;
const IDX_NDASH: u8 = 100;
const IDX_MDASH: u8 = 101;
const IDX_HELLIP: u8 = 102;
const IDX_INV_EXCL: u8 = 103;
const IDX_LAQUO: u8 = 104;
const IDX_DEGREE: u8 = 105;
const IDX_RAQUO: u8 = 106;
const IDX_INV_QUEST: u8 = 107;
const IDX_EURO: u8 = 108;
const IDX_AE_UPPER: u8 = 109;
const IDX_ETH_UPPER: u8 = 110;
const IDX_TIMES: u8 = 111;
const IDX_O_STROKE_UPPER: u8 = 112;
const IDX_THORN_UPPER: u8 = 113;
const IDX_SHARP_S: u8 = 114;
const IDX_AE_LOWER: u8 = 115;
const IDX_ETH_LOWER: u8 = 116;
const IDX_DIVIDE: u8 = 117;
const IDX_O_STROKE_LOWER: u8 = 118;
const IDX_THORN_LOWER: u8 = 119;
const IDX_DOTLESS_I: u8 = 120;
const IDX_GRAVE: u8 = '`' - 0x20;
const IDX_ACUTE: u8 = 121;
const IDX_CIRCUMFLEX: u8 = 122;
const IDX_TILDE: u8 = 123;
const IDX_DIAERESIS: u8 = 124;
const IDX_RING: u8 = 125;
const IDX_CEDILLA: u8 = 126;

const Latin1Raw = union(enum) {
    direct: u8,
    comp: struct { base_idx: u8, mark_idx: u8 },
};

fn compPair(base_idx: u8, mark_idx: u8) Latin1Raw {
    return .{ .comp = .{ .base_idx = base_idx, .mark_idx = mark_idx } };
}

fn asciiIdx(ch: u8) u8 {
    return ch - 0x20;
}

const LATIN1_TABLE: [64]GlyphLookup = blk: {
    const raw = [64]Latin1Raw{
        // 0xC0..0xCF: A-grave..I-diaeresis
        compPair(asciiIdx('A'), IDX_GRAVE),
        compPair(asciiIdx('A'), IDX_ACUTE),
        compPair(asciiIdx('A'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('A'), IDX_TILDE),
        compPair(asciiIdx('A'), IDX_DIAERESIS),
        compPair(asciiIdx('A'), IDX_RING),
        .{ .direct = IDX_AE_UPPER },
        compPair(asciiIdx('C'), IDX_CEDILLA),
        compPair(asciiIdx('E'), IDX_GRAVE),
        compPair(asciiIdx('E'), IDX_ACUTE),
        compPair(asciiIdx('E'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('E'), IDX_DIAERESIS),
        compPair(asciiIdx('I'), IDX_GRAVE),
        compPair(asciiIdx('I'), IDX_ACUTE),
        compPair(asciiIdx('I'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('I'), IDX_DIAERESIS),
        // 0xD0..0xDF: Eth..sharp-s
        .{ .direct = IDX_ETH_UPPER },
        compPair(asciiIdx('N'), IDX_TILDE),
        compPair(asciiIdx('O'), IDX_GRAVE),
        compPair(asciiIdx('O'), IDX_ACUTE),
        compPair(asciiIdx('O'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('O'), IDX_TILDE),
        compPair(asciiIdx('O'), IDX_DIAERESIS),
        .{ .direct = IDX_TIMES },
        .{ .direct = IDX_O_STROKE_UPPER },
        compPair(asciiIdx('U'), IDX_GRAVE),
        compPair(asciiIdx('U'), IDX_ACUTE),
        compPair(asciiIdx('U'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('U'), IDX_DIAERESIS),
        compPair(asciiIdx('Y'), IDX_ACUTE),
        .{ .direct = IDX_THORN_UPPER },
        .{ .direct = IDX_SHARP_S },
        // 0xE0..0xEF: a-grave..i-diaeresis
        compPair(asciiIdx('a'), IDX_GRAVE),
        compPair(asciiIdx('a'), IDX_ACUTE),
        compPair(asciiIdx('a'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('a'), IDX_TILDE),
        compPair(asciiIdx('a'), IDX_DIAERESIS),
        compPair(asciiIdx('a'), IDX_RING),
        .{ .direct = IDX_AE_LOWER },
        compPair(asciiIdx('c'), IDX_CEDILLA),
        compPair(asciiIdx('e'), IDX_GRAVE),
        compPair(asciiIdx('e'), IDX_ACUTE),
        compPair(asciiIdx('e'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('e'), IDX_DIAERESIS),
        compPair(IDX_DOTLESS_I, IDX_GRAVE),
        compPair(IDX_DOTLESS_I, IDX_ACUTE),
        compPair(IDX_DOTLESS_I, IDX_CIRCUMFLEX),
        compPair(IDX_DOTLESS_I, IDX_DIAERESIS),
        // 0xF0..0xFF: eth..y-diaeresis
        .{ .direct = IDX_ETH_LOWER },
        compPair(asciiIdx('n'), IDX_TILDE),
        compPair(asciiIdx('o'), IDX_GRAVE),
        compPair(asciiIdx('o'), IDX_ACUTE),
        compPair(asciiIdx('o'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('o'), IDX_TILDE),
        compPair(asciiIdx('o'), IDX_DIAERESIS),
        .{ .direct = IDX_DIVIDE },
        .{ .direct = IDX_O_STROKE_LOWER },
        compPair(asciiIdx('u'), IDX_GRAVE),
        compPair(asciiIdx('u'), IDX_ACUTE),
        compPair(asciiIdx('u'), IDX_CIRCUMFLEX),
        compPair(asciiIdx('u'), IDX_DIAERESIS),
        compPair(asciiIdx('y'), IDX_ACUTE),
        .{ .direct = IDX_THORN_LOWER },
        compPair(asciiIdx('y'), IDX_DIAERESIS),
    };
    var out: [64]GlyphLookup = undefined;
    var comp_i: u8 = 0;
    for (raw, 0..) |entry, i| {
        out[i] = switch (entry) {
            .direct => |idx| .{ .direct = idx },
            .comp => |c| blk2: {
                const ref = CompositeRef{
                    .base_idx = c.base_idx,
                    .mark_idx = c.mark_idx,
                    .comp_idx = comp_i,
                };
                comp_i += 1;
                break :blk2 .{ .composite = ref };
            },
        };
    }
    if (comp_i != COMPOSITE_COUNT) @compileError("LATIN1_TABLE composite count mismatch");
    break :blk out;
};

/// Resolves any codepoint baked into `fonts_pack.bin` (direct or composite).
pub fn lookupEmbedded(cp: u21) ?GlyphLookup {
    if (cp >= 0x20 and cp <= 0x7E) return .{ .direct = @intCast(cp - 0x20) };
    if (cp >= 0x00C0 and cp <= 0x00FF) return LATIN1_TABLE[cp - 0x00C0];
    return switch (cp) {
        0x00A1 => .{ .direct = IDX_INV_EXCL },
        0x00A8 => .{ .direct = IDX_DIAERESIS },
        0x00AB => .{ .direct = IDX_LAQUO },
        0x00B0 => .{ .direct = IDX_DEGREE },
        0x00B4 => .{ .direct = IDX_ACUTE },
        0x00B7, 0x2022 => .{ .direct = IDX_MIDDLE_DOT },
        0x00B8 => .{ .direct = IDX_CEDILLA },
        0x00BB => .{ .direct = IDX_RAQUO },
        0x00BF => .{ .direct = IDX_INV_QUEST },
        0x0131 => .{ .direct = IDX_DOTLESS_I },
        0x02C6 => .{ .direct = IDX_CIRCUMFLEX },
        0x02DA => .{ .direct = IDX_RING },
        0x02DC => .{ .direct = IDX_TILDE },
        0x2013 => .{ .direct = IDX_NDASH },
        0x2014 => .{ .direct = IDX_MDASH },
        0x2018 => .{ .direct = IDX_LSQUO },
        0x2019 => .{ .direct = IDX_RSQUO },
        0x201C => .{ .direct = IDX_LDQUO },
        0x201D => .{ .direct = IDX_RDQUO },
        0x2026 => .{ .direct = IDX_HELLIP },
        0x20AC => .{ .direct = IDX_EURO },
        else => null,
    };
}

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

pub fn compositeMarkOffset(id: FontId, comp_idx: u8) MarkOffset {
    const hdr = faceHeader(id);
    const idx: usize = if (comp_idx < COMPOSITE_COUNT) comp_idx else 0;
    const off: usize = @as(usize, hdr.table_off) + @as(usize, GLYPH_COUNT) * 7 + idx * 2;
    return .{
        .x_off = @bitCast(PACK_BYTES[off]),
        .y_off = @bitCast(PACK_BYTES[off + 1]),
    };
}

pub fn glyphRleBytes(id: FontId, meta: GlyphMeta) []const u8 {
    const hdr = faceHeader(id);
    const start: usize = @as(usize, hdr.blob_off) + meta.data_off;
    return if (start < PACK_BYTES.len) PACK_BYTES[start..] else &.{};
}

test "font_data v2 exposes 7 faces with 127 direct + 53 composite Latin-1 glyphs" {
    try std.testing.expectEqualStrings(MAGIC, PACK_BYTES[0..4]);
    try std.testing.expectEqual(PACK_VERSION, PACK_BYTES[4]);
    try std.testing.expectEqual(FACE_COUNT, faceCount());
    try std.testing.expectEqual(GLYPH_COUNT, PACK_BYTES[6]);
    try std.testing.expectEqual(COMPOSITE_COUNT, PACK_BYTES[7]);
    try std.testing.expectEqual(FontId.serif_24, FontId.serif_26);

    const h20 = faceHeader(.serif_20);
    const h24 = faceHeader(.serif_24);
    const h28 = faceHeader(.serif_28);
    const h34 = faceHeader(.serif_34);
    try std.testing.expect(h20.line_height < h24.line_height);
    try std.testing.expect(h24.line_height < h28.line_height);
    try std.testing.expect(h28.line_height < h34.line_height);

    // Every direct extended glyph (indices 95..126) has non-zero advance & bitmap.
    for (std.enums.values(FontId)) |fid| {
        for (95..GLYPH_COUNT) |gi| {
            const m = glyphMeta(fid, @intCast(gi));
            try std.testing.expect(m.advance > 0);
            try std.testing.expect(m.width > 0 and m.height > 0);
        }
    }

    // Every Western European symbol and full U+00C0..U+00FF resolves cleanly.
    const symbols = [_]u21{ 0x00A1, 0x00AB, 0x00B0, 0x00BB, 0x00BF, 0x20AC };
    for (symbols) |cp| {
        const res = lookupEmbedded(cp) orelse return error.MissingSymbol;
        switch (res) {
            .direct => |idx| {
                const m = glyphMeta(.serif_24, idx);
                try std.testing.expect(m.advance > 0 and m.width > 0 and m.height > 0);
            },
            .composite => return error.UnexpectedComposite,
        }
    }
    var cp: u21 = 0x00C0;
    while (cp <= 0x00FF) : (cp += 1) {
        const res = lookupEmbedded(cp) orelse return error.MissingLatin1;
        switch (res) {
            .direct => |idx| {
                const m = glyphMeta(.serif_24, idx);
                try std.testing.expect(m.advance > 0 and m.width > 0 and m.height > 0);
            },
            .composite => |c| {
                const bm = glyphMeta(.serif_24, c.base_idx);
                const mm = glyphMeta(.serif_24, c.mark_idx);
                const off = compositeMarkOffset(.serif_24, c.comp_idx);
                try std.testing.expect(bm.advance > 0 and bm.width > 0 and bm.height > 0);
                try std.testing.expect(mm.width > 0 and mm.height > 0);
                try std.testing.expect(off.x_off >= -64 and off.y_off >= -64);
            },
        }
    }
    // Non-embedded multilingual codepoints return null so CJK atlas hook handles them.
    try std.testing.expect(lookupEmbedded(0x3042) == null);
    try std.testing.expect(lookupEmbedded(0x65E5) == null);
    try std.testing.expect(lookupEmbedded(0x0414) == null);
    try std.testing.expect(lookupEmbedded(0x03A9) == null);
}
