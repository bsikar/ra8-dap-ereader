//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, freestanding standard TrueType/OpenType (`.TTF`/`.OTF`/`.TTC`)
//! fallback font loader backed by `fw_ttf` for CJK, Hiragana, Katakana,
//! Cyrillic, Greek, and multilingual text rendering.
//!
//! Replaces the custom `"UIGC"` offline glyph atlas with drop-in standard
//! fonts from microSD (`/FONTS/CJK.TTF` or `/FONTS/*.TTF`) or Octal-NOR XIP
//! (`NOR_FONTS_UI` at `0x9074_0000`).

const std = @import("std");
const fw_ttf = @import("fw_ttf");

/// Default microSD directory scanned for user-supplied fallback `.TTF`/`.OTF`/`.TTC` fonts.
pub const default_sd_dir: []const u8 = "/FONTS";
/// Preferred default microSD CJK/multilingual fallback TrueType font path.
pub const default_sd_path: []const u8 = "/FONTS/CJK.TTF";
/// Default Octal-NOR XIP partition base (`linker_contract.nor_fonts_ui.base`).
pub const default_nor_fonts_ui_base: usize = 0x9074_0000;

pub const MountError = error{
    InvalidFont,
    IndexOutOfRange,
};

/// Returns true if `name` ends with `.ttf`, `.otf`, or `.ttc` (ASCII case-insensitive).
pub fn isSupportedFontFilename(name: []const u8) bool {
    if (name.len < 5) return false;
    const ext = name[name.len - 4 ..];
    return std.ascii.eqlIgnoreCase(ext, ".ttf") or
        std.ascii.eqlIgnoreCase(ext, ".otf") or
        std.ascii.eqlIgnoreCase(ext, ".ttc");
}

/// Returns the number of TrueType faces inside `ttf_bytes` (1 for `.ttf`, N for `.ttc`, 0 invalid).
pub fn fontCountInBytes(ttf_bytes: []const u8) u32 {
    return fw_ttf.getNumberOfFonts(ttf_bytes);
}

/// Caller-owned freestanding fallback TrueType/OpenType font face.
///
/// Holds a parsed `fw_ttf.Font` referencing caller-owned immutable bytes
/// (SDRAM buffer loaded from microSD or XIP Octal-NOR flash). Zero heap.
pub const FallbackFont = struct {
    face: ?fw_ttf.Font = null,
    byte_len: usize = 0,
    generation: u8 = 0,

    pub fn init() FallbackFont {
        return .{};
    }

    /// Mounts face index `0` from standard `.TTF` / `.OTF` / `.TTC` bytes.
    pub fn mountBytes(self: *FallbackFont, ttf_bytes: []const u8) MountError!void {
        return self.mountCollectionIndex(ttf_bytes, 0);
    }

    /// Mounts face `face_index` from a `.TTF` or TrueType Collection (`.TTC`).
    pub fn mountCollectionIndex(self: *FallbackFont, ttf_bytes: []const u8, face_index: u32) MountError!void {
        self.face = null;
        self.byte_len = 0;
        const count = fw_ttf.getNumberOfFonts(ttf_bytes);
        if (count == 0) return MountError.InvalidFont;
        if (face_index >= count) return MountError.IndexOutOfRange;
        const offset = fw_ttf.getFontOffsetForIndex(ttf_bytes, face_index) catch return MountError.InvalidFont;
        const parsed = fw_ttf.Font.initAtOffset(ttf_bytes, offset) catch return MountError.InvalidFont;
        self.face = parsed;
        self.byte_len = ttf_bytes.len;
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    /// Mounts a TrueType font mapped directly in XIP flash (e.g. `NOR_FONTS_UI`).
    pub fn mountXip(self: *FallbackFont, base_addr: usize, byte_len: usize) MountError!void {
        if (base_addr == 0 or byte_len < 12) return MountError.InvalidFont;
        const ptr: [*]const u8 = @ptrFromInt(base_addr);
        return self.mountBytes(ptr[0..byte_len]);
    }

    pub fn unmount(self: *FallbackFont) void {
        self.face = null;
        self.byte_len = 0;
        self.generation +%= 1;
    }

    pub fn isMounted(self: *const FallbackFont) bool {
        return self.face != null;
    }

    pub fn font(self: *const FallbackFont) ?*const fw_ttf.Font {
        if (self.face) |*f| return f;
        return null;
    }

    pub fn glyphCount(self: *const FallbackFont) u16 {
        return if (self.face) |f| f.numGlyphs() else 0;
    }

    pub fn hasCodepoint(self: *const FallbackFont, cp: u21) bool {
        const f = self.face orelse return false;
        return f.findGlyphIndex(cp) != 0;
    }
};

/// Test helper: builds a minimal valid TrueType SFNT in `out` containing a real
/// filled square glyph for each sorted BMP codepoint in `codepoints` (max 16).
pub fn buildSyntheticTestTtf(out: []u8, codepoints: []const u16, advance_fu: u16) []const u8 {
    // Tables (sorted alphabetically by tag per SFNT spec):
    // cmap, glyf, head, hhea, hmtx, loca, maxp
    const num_glyphs: u16 = @intCast(codepoints.len + 1); // gid 0 = .notdef, 1..N = codepoints

    // 1. Build cmap format 4 with 1 segment per codepoint + 0xFFFF sentinel.
    var cmap_buf: [512]u8 = @splat(0);
    const seg_count: u16 = @intCast(codepoints.len + 1);
    const seg_count_x2: u16 = seg_count * 2;
    const fmt4_len: u16 = 16 + seg_count * 8;
    const cmap_len: usize = 12 + fmt4_len;
    std.mem.writeInt(u16, cmap_buf[0..2], 0, .big); // version
    std.mem.writeInt(u16, cmap_buf[2..4], 1, .big); // numTables
    std.mem.writeInt(u16, cmap_buf[4..6], 3, .big); // platformID = Windows
    std.mem.writeInt(u16, cmap_buf[6..8], 1, .big); // encodingID = Unicode BMP
    std.mem.writeInt(u32, cmap_buf[8..12], 12, .big); // offset
    const s = cmap_buf[12..];
    std.mem.writeInt(u16, s[0..2], 4, .big); // format 4
    std.mem.writeInt(u16, s[2..4], fmt4_len, .big);
    std.mem.writeInt(u16, s[4..6], 0, .big); // language
    std.mem.writeInt(u16, s[6..8], seg_count_x2, .big);
    std.mem.writeInt(u16, s[8..10], 2, .big); // searchRange
    std.mem.writeInt(u16, s[10..12], 0, .big); // entrySelector
    std.mem.writeInt(u16, s[12..14], 0, .big); // rangeShift
    const end_off: usize = 14;
    const start_off: usize = end_off + seg_count_x2 + 2;
    const delta_off: usize = start_off + seg_count_x2;
    const ro_off: usize = delta_off + seg_count_x2;
    for (codepoints, 0..) |cp, i| {
        const gid: i32 = @intCast(i + 1);
        const delta: i16 = @truncate(gid - @as(i32, cp));
        std.mem.writeInt(u16, s[end_off + i * 2 ..][0..2], cp, .big);
        std.mem.writeInt(u16, s[start_off + i * 2 ..][0..2], cp, .big);
        std.mem.writeInt(i16, s[delta_off + i * 2 ..][0..2], delta, .big);
        std.mem.writeInt(u16, s[ro_off + i * 2 ..][0..2], 0, .big);
    }
    const last = codepoints.len;
    std.mem.writeInt(u16, s[end_off + last * 2 ..][0..2], 0xFFFF, .big);
    std.mem.writeInt(u16, s[start_off + last * 2 ..][0..2], 0xFFFF, .big);
    std.mem.writeInt(i16, s[delta_off + last * 2 ..][0..2], 1, .big);
    std.mem.writeInt(u16, s[ro_off + last * 2 ..][0..2], 0, .big);

    // 2. Build glyf: simple 4-point clockwise square contour (100,100)-(800,750).
    // Header(10) + endPts(2) + instrLen(2) + flags(4) + xCoords(8) + yCoords(8) = 34 B -> pad to 36 B.
    var one_glyph: [36]u8 = @splat(0);
    std.mem.writeInt(i16, one_glyph[0..2], 1, .big); // numberOfContours
    std.mem.writeInt(i16, one_glyph[2..4], 100, .big); // xMin
    std.mem.writeInt(i16, one_glyph[4..6], 100, .big); // yMin
    std.mem.writeInt(i16, one_glyph[6..8], 800, .big); // xMax
    std.mem.writeInt(i16, one_glyph[8..10], 750, .big); // yMax
    std.mem.writeInt(u16, one_glyph[10..12], 3, .big); // endPtsOfContours[0] = 3
    std.mem.writeInt(u16, one_glyph[12..14], 0, .big); // instructionLength
    // 4 on-curve flags (0x01) using 16-bit deltas (no short/same bits)
    one_glyph[14] = 0x01;
    one_glyph[15] = 0x01;
    one_glyph[16] = 0x01;
    one_glyph[17] = 0x01;
    // Clockwise points: (100,100) -> (100,750) -> (800,750) -> (800,100)
    // dx: +100, 0, +700, 0
    std.mem.writeInt(i16, one_glyph[18..20], 100, .big);
    std.mem.writeInt(i16, one_glyph[20..22], 0, .big);
    std.mem.writeInt(i16, one_glyph[22..24], 700, .big);
    std.mem.writeInt(i16, one_glyph[24..26], 0, .big);
    // dy: +100, +650, 0, -650
    std.mem.writeInt(i16, one_glyph[26..28], 100, .big);
    std.mem.writeInt(i16, one_glyph[28..30], 650, .big);
    std.mem.writeInt(i16, one_glyph[30..32], 0, .big);
    std.mem.writeInt(i16, one_glyph[32..34], -650, .big);

    var glyf_buf: [1024]u8 = @splat(0);
    const glyf_len: usize = @as(usize, num_glyphs) * one_glyph.len;
    for (0..num_glyphs) |g| {
        @memcpy(glyf_buf[g * one_glyph.len .. (g + 1) * one_glyph.len], &one_glyph);
    }

    // 3. head (54 bytes)
    var head_buf: [54]u8 = @splat(0);
    std.mem.writeInt(u32, head_buf[0..4], 0x00010000, .big);
    std.mem.writeInt(u32, head_buf[12..16], 0x5F0F3CF5, .big); // magicNumber
    std.mem.writeInt(u16, head_buf[18..20], 1000, .big); // unitsPerEm
    std.mem.writeInt(i16, head_buf[36..38], 100, .big); // xMin
    std.mem.writeInt(i16, head_buf[38..40], 100, .big); // yMin
    std.mem.writeInt(i16, head_buf[40..42], 800, .big); // xMax
    std.mem.writeInt(i16, head_buf[42..44], 750, .big); // yMax
    std.mem.writeInt(i16, head_buf[50..52], 1, .big); // indexToLocFormat = 1 (long u32)

    // 4. hhea (36 bytes)
    var hhea_buf: [36]u8 = @splat(0);
    std.mem.writeInt(u32, hhea_buf[0..4], 0x00010000, .big);
    std.mem.writeInt(i16, hhea_buf[4..6], 850, .big); // ascent
    std.mem.writeInt(i16, hhea_buf[6..8], -150, .big); // descent
    std.mem.writeInt(i16, hhea_buf[8..10], 0, .big); // lineGap
    std.mem.writeInt(u16, hhea_buf[34..36], num_glyphs, .big); // numberOfHMetrics

    // 5. hmtx (num_glyphs * 4)
    var hmtx_buf: [128]u8 = @splat(0);
    const hmtx_len: usize = @as(usize, num_glyphs) * 4;
    for (0..num_glyphs) |g| {
        std.mem.writeInt(u16, hmtx_buf[g * 4 ..][0..2], advance_fu, .big);
        std.mem.writeInt(i16, hmtx_buf[g * 4 + 2 ..][0..2], 100, .big);
    }

    // 6. loca ((num_glyphs + 1) * 4)
    var loca_buf: [128]u8 = @splat(0);
    const loca_len: usize = (@as(usize, num_glyphs) + 1) * 4;
    for (0..num_glyphs + 1) |g| {
        std.mem.writeInt(u32, loca_buf[g * 4 ..][0..4], @intCast(g * one_glyph.len), .big);
    }

    // 7. maxp (6 bytes)
    var maxp_buf: [6]u8 = @splat(0);
    std.mem.writeInt(u32, maxp_buf[0..4], 0x00005000, .big);
    std.mem.writeInt(u16, maxp_buf[4..6], num_glyphs, .big);

    const TableSpec = struct { tag: [4]u8, data: []const u8 };
    const tables = [_]TableSpec{
        .{ .tag = "cmap".*, .data = cmap_buf[0..cmap_len] },
        .{ .tag = "glyf".*, .data = glyf_buf[0..glyf_len] },
        .{ .tag = "head".*, .data = &head_buf },
        .{ .tag = "hhea".*, .data = &hhea_buf },
        .{ .tag = "hmtx".*, .data = hmtx_buf[0..hmtx_len] },
        .{ .tag = "loca".*, .data = loca_buf[0..loca_len] },
        .{ .tag = "maxp".*, .data = &maxp_buf },
    };

    const dir_size: usize = 12 + tables.len * 16;
    @memset(out[0..dir_size], 0);
    std.mem.writeInt(u32, out[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, out[4..6], tables.len, .big);
    std.mem.writeInt(u16, out[6..8], 64, .big);
    std.mem.writeInt(u16, out[8..10], 2, .big);
    std.mem.writeInt(u16, out[10..12], 48, .big);

    var cursor: usize = dir_size;
    for (tables, 0..) |t, i| {
        const rec = 12 + i * 16;
        @memcpy(out[rec..][0..4], &t.tag);
        std.mem.writeInt(u32, out[rec + 4 ..][0..4], 0, .big);
        std.mem.writeInt(u32, out[rec + 8 ..][0..4], @intCast(cursor), .big);
        std.mem.writeInt(u32, out[rec + 12 ..][0..4], @intCast(t.data.len), .big);
        @memcpy(out[cursor .. cursor + t.data.len], t.data);
        cursor += t.data.len;
        while ((cursor & 3) != 0) : (cursor += 1) out[cursor] = 0;
    }
    return out[0..cursor];
}

test "ttf_fallback mounts valid TrueType fonts, resolves CJK codepoints, and tracks generations" {
    const cps = [_]u16{ 0x3042, 0x65E5, 0x672C };
    var ttf_buf: [2048]u8 = undefined;
    const ttf_bytes = buildSyntheticTestTtf(&ttf_buf, &cps, 900);

    try std.testing.expectEqual(@as(u32, 1), fontCountInBytes(ttf_bytes));

    var fb = FallbackFont.init();
    try std.testing.expect(!fb.isMounted());
    try std.testing.expectEqual(@as(u16, 0), fb.glyphCount());
    try std.testing.expect(!fb.hasCodepoint(0x65E5));

    try fb.mountBytes(ttf_bytes);
    try std.testing.expect(fb.isMounted());
    try std.testing.expectEqual(@as(u16, 4), fb.glyphCount());
    try std.testing.expect(fb.hasCodepoint(0x3042));
    try std.testing.expect(fb.hasCodepoint(0x65E5));
    try std.testing.expect(fb.hasCodepoint(0x672C));
    try std.testing.expect(!fb.hasCodepoint(0x9FFF));

    const gen1 = fb.generation;
    try std.testing.expect(gen1 != 0);
    try fb.mountBytes(ttf_bytes);
    try std.testing.expect(fb.generation != gen1);

    fb.unmount();
    try std.testing.expect(!fb.isMounted());
    try std.testing.expect(fb.font() == null);
}

test "ttf_fallback rejects corrupt fonts, out-of-range TTC indices, and checks font filenames" {
    var fb = FallbackFont.init();
    try std.testing.expectError(MountError.InvalidFont, fb.mountBytes(&.{}));
    try std.testing.expectError(MountError.InvalidFont, fb.mountBytes("UIGC\x01\x00\x00\x00\x00\x00\x00\x00"));
    try std.testing.expectError(MountError.InvalidFont, fb.mountXip(0, 64));

    const cps = [_]u16{0x3042};
    var ttf_buf: [2048]u8 = undefined;
    const ttf_bytes = buildSyntheticTestTtf(&ttf_buf, &cps, 900);
    try std.testing.expectError(MountError.IndexOutOfRange, fb.mountCollectionIndex(ttf_bytes, 1));
    try std.testing.expect(!fb.isMounted());

    try std.testing.expect(isSupportedFontFilename("CJK.TTF"));
    try std.testing.expect(isSupportedFontFilename("NotoSansJP-Regular.otf"));
    try std.testing.expect(isSupportedFontFilename("NotoSansCJK.ttc"));
    try std.testing.expect(!isSupportedFontFilename("CJK_24.UIGC"));
    try std.testing.expect(!isSupportedFontFilename(".ttf"));
    try std.testing.expect(!isSupportedFontFilename("README.MD"));
}
