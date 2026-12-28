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

pub const pack_bytes: []const u8 = @embedFile("fonts_pack.bin");
pub const MAGIC = "UIGF";
pub const PACK_VERSION: u8 = 2;
pub const face_count: u8 = 7;
pub const glyph_count: u8 = 127;
pub const composite_count: u8 = 53;

pub const FontId = enum(u8) {
    sans_18 = 0,
    sans_24 = 1,
    sans_34_bold = 2,
    serif_20 = 3,
    serif_24 = 4,
    serif_28 = 5,
    serif_34 = 6,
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
const idx_middle_dot: u8 = 95;
const idx_lsquo: u8 = 96;
const idx_rsquo: u8 = 97;
const idx_ldquo: u8 = 98;
const idx_rdquo: u8 = 99;
const idx_ndash: u8 = 100;
const idx_mdash: u8 = 101;
const idx_hellip: u8 = 102;
const idx_inv_excl: u8 = 103;
const idx_laquo: u8 = 104;
const idx_degree: u8 = 105;
const idx_raquo: u8 = 106;
const idx_inv_quest: u8 = 107;
const idx_euro: u8 = 108;
const idx_ae_upper: u8 = 109;
const idx_eth_upper: u8 = 110;
const idx_times: u8 = 111;
const idx_o_stroke_upper: u8 = 112;
const idx_thorn_upper: u8 = 113;
const idx_sharp_s: u8 = 114;
const idx_ae_lower: u8 = 115;
const idx_eth_lower: u8 = 116;
const idx_divide: u8 = 117;
const idx_o_stroke_lower: u8 = 118;
const idx_thorn_lower: u8 = 119;
const idx_dotless_i: u8 = 120;
const idx_grave: u8 = '`' - 0x20;
const idx_acute: u8 = 121;
const idx_circumflex: u8 = 122;
const idx_tilde: u8 = 123;
const idx_diaeresis: u8 = 124;
const idx_ring: u8 = 125;
const idx_cedilla: u8 = 126;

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
        compPair(asciiIdx('A'), idx_grave),
        compPair(asciiIdx('A'), idx_acute),
        compPair(asciiIdx('A'), idx_circumflex),
        compPair(asciiIdx('A'), idx_tilde),
        compPair(asciiIdx('A'), idx_diaeresis),
        compPair(asciiIdx('A'), idx_ring),
        .{ .direct = idx_ae_upper },
        compPair(asciiIdx('C'), idx_cedilla),
        compPair(asciiIdx('E'), idx_grave),
        compPair(asciiIdx('E'), idx_acute),
        compPair(asciiIdx('E'), idx_circumflex),
        compPair(asciiIdx('E'), idx_diaeresis),
        compPair(asciiIdx('I'), idx_grave),
        compPair(asciiIdx('I'), idx_acute),
        compPair(asciiIdx('I'), idx_circumflex),
        compPair(asciiIdx('I'), idx_diaeresis),
        // 0xD0..0xDF: Eth..sharp-s
        .{ .direct = idx_eth_upper },
        compPair(asciiIdx('N'), idx_tilde),
        compPair(asciiIdx('O'), idx_grave),
        compPair(asciiIdx('O'), idx_acute),
        compPair(asciiIdx('O'), idx_circumflex),
        compPair(asciiIdx('O'), idx_tilde),
        compPair(asciiIdx('O'), idx_diaeresis),
        .{ .direct = idx_times },
        .{ .direct = idx_o_stroke_upper },
        compPair(asciiIdx('U'), idx_grave),
        compPair(asciiIdx('U'), idx_acute),
        compPair(asciiIdx('U'), idx_circumflex),
        compPair(asciiIdx('U'), idx_diaeresis),
        compPair(asciiIdx('Y'), idx_acute),
        .{ .direct = idx_thorn_upper },
        .{ .direct = idx_sharp_s },
        // 0xE0..0xEF: a-grave..i-diaeresis
        compPair(asciiIdx('a'), idx_grave),
        compPair(asciiIdx('a'), idx_acute),
        compPair(asciiIdx('a'), idx_circumflex),
        compPair(asciiIdx('a'), idx_tilde),
        compPair(asciiIdx('a'), idx_diaeresis),
        compPair(asciiIdx('a'), idx_ring),
        .{ .direct = idx_ae_lower },
        compPair(asciiIdx('c'), idx_cedilla),
        compPair(asciiIdx('e'), idx_grave),
        compPair(asciiIdx('e'), idx_acute),
        compPair(asciiIdx('e'), idx_circumflex),
        compPair(asciiIdx('e'), idx_diaeresis),
        compPair(idx_dotless_i, idx_grave),
        compPair(idx_dotless_i, idx_acute),
        compPair(idx_dotless_i, idx_circumflex),
        compPair(idx_dotless_i, idx_diaeresis),
        // 0xF0..0xFF: eth..y-diaeresis
        .{ .direct = idx_eth_lower },
        compPair(asciiIdx('n'), idx_tilde),
        compPair(asciiIdx('o'), idx_grave),
        compPair(asciiIdx('o'), idx_acute),
        compPair(asciiIdx('o'), idx_circumflex),
        compPair(asciiIdx('o'), idx_tilde),
        compPair(asciiIdx('o'), idx_diaeresis),
        .{ .direct = idx_divide },
        .{ .direct = idx_o_stroke_lower },
        compPair(asciiIdx('u'), idx_grave),
        compPair(asciiIdx('u'), idx_acute),
        compPair(asciiIdx('u'), idx_circumflex),
        compPair(asciiIdx('u'), idx_diaeresis),
        compPair(asciiIdx('y'), idx_acute),
        .{ .direct = idx_thorn_lower },
        compPair(asciiIdx('y'), idx_diaeresis),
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
    if (comp_i != composite_count) @compileError("LATIN1_TABLE composite count mismatch");
    break :blk out;
};

/// Resolves any codepoint baked into `fonts_pack.bin` (direct or composite).
pub fn lookupEmbedded(cp: u21) ?GlyphLookup {
    if (cp >= 0x20 and cp <= 0x7E) return .{ .direct = @intCast(cp - 0x20) };
    if (cp >= 0x00C0 and cp <= 0x00FF) return LATIN1_TABLE[cp - 0x00C0];
    return switch (cp) {
        0x00A1 => .{ .direct = idx_inv_excl },
        0x00A8 => .{ .direct = idx_diaeresis },
        0x00AB => .{ .direct = idx_laquo },
        0x00B0 => .{ .direct = idx_degree },
        0x00B4 => .{ .direct = idx_acute },
        0x00B7, 0x2022 => .{ .direct = idx_middle_dot },
        0x00B8 => .{ .direct = idx_cedilla },
        0x00BB => .{ .direct = idx_raquo },
        0x00BF => .{ .direct = idx_inv_quest },
        0x0131 => .{ .direct = idx_dotless_i },
        0x02C6 => .{ .direct = idx_circumflex },
        0x02DA => .{ .direct = idx_ring },
        0x02DC => .{ .direct = idx_tilde },
        0x2013 => .{ .direct = idx_ndash },
        0x2014 => .{ .direct = idx_mdash },
        0x2018 => .{ .direct = idx_lsquo },
        0x2019 => .{ .direct = idx_rsquo },
        0x201C => .{ .direct = idx_ldquo },
        0x201D => .{ .direct = idx_rdquo },
        0x2026 => .{ .direct = idx_hellip },
        0x20AC => .{ .direct = idx_euro },
        else => null,
    };
}

pub fn faceCount() u8 {
    return if (pack_bytes.len >= 8) pack_bytes[5] else 0;
}

pub fn faceHeader(id: FontId) FaceHeader {
    const off: usize = 8 + @as(usize, @backingInt(id)) * 12;
    return .{
        .ascent = pack_bytes[off],
        .descent = pack_bytes[off + 1],
        .line_height = pack_bytes[off + 2],
        .px_size = pack_bytes[off + 3],
        .table_off = std.mem.readInt(u32, pack_bytes[off + 4 ..][0..4], .little),
        .blob_off = std.mem.readInt(u32, pack_bytes[off + 8 ..][0..4], .little),
    };
}

pub fn glyphMeta(id: FontId, glyph_idx: u8) GlyphMeta {
    const hdr = faceHeader(id);
    const idx: usize = if (glyph_idx < glyph_count) glyph_idx else ('?' - 0x20);
    const off: usize = @as(usize, hdr.table_off) + idx * 7;
    return .{
        .data_off = std.mem.readInt(u16, pack_bytes[off..][0..2], .little),
        .width = pack_bytes[off + 2],
        .height = pack_bytes[off + 3],
        .x_off = @bitCast(pack_bytes[off + 4]),
        .y_off = @bitCast(pack_bytes[off + 5]),
        .advance = pack_bytes[off + 6],
    };
}

pub fn compositeMarkOffset(id: FontId, comp_idx: u8) MarkOffset {
    const hdr = faceHeader(id);
    const idx: usize = if (comp_idx < composite_count) comp_idx else 0;
    const off: usize = @as(usize, hdr.table_off) + @as(usize, glyph_count) * 7 + idx * 2;
    return .{
        .x_off = @bitCast(pack_bytes[off]),
        .y_off = @bitCast(pack_bytes[off + 1]),
    };
}

pub fn glyphRleBytes(id: FontId, meta: GlyphMeta) []const u8 {
    const hdr = faceHeader(id);
    const start: usize = @as(usize, hdr.blob_off) + meta.data_off;
    return if (start < pack_bytes.len) pack_bytes[start..] else &.{};
}

test "font_data v2 exposes 7 faces with 127 direct + 53 composite Latin-1 glyphs" {
    try std.testing.expectEqualStrings(MAGIC, pack_bytes[0..4]);
    try std.testing.expectEqual(PACK_VERSION, pack_bytes[4]);
    try std.testing.expectEqual(face_count, faceCount());
    try std.testing.expectEqual(glyph_count, pack_bytes[6]);
    try std.testing.expectEqual(composite_count, pack_bytes[7]);

    const h20 = faceHeader(.serif_20);
    const h24 = faceHeader(.serif_24);
    const h28 = faceHeader(.serif_28);
    const h34 = faceHeader(.serif_34);
    try std.testing.expect(h20.line_height < h24.line_height);
    try std.testing.expect(h24.line_height < h28.line_height);
    try std.testing.expect(h28.line_height < h34.line_height);

    // Every direct extended glyph (indices 95..126) has non-zero advance & bitmap.
    for (std.enums.values(FontId)) |fid| {
        for (95..glyph_count) |gi| {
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
