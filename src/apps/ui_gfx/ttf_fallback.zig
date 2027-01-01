//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, freestanding standard TrueType/OpenType (`.TTF`/`.OTF`/`.TTC`)
//! fallback & primary font loader backed by `fw_ttf` for CJK, Hiragana,
//! Katakana, Cyrillic, Greek, Arabic, and custom user SD fonts (`RA8FW-2433`,
//! `RA8FW-2531`, `RA8FW-2557`).
//!
//! Supports `.TTC` multi-face enumeration & language/style face-index selection,
//! SFNT `name` table inspection, explicit size/format diagnostics, and named
//! microSD font slots (`/FONTS/CJK.TTF`, `/FONTS/CJK_MINCHO.TTF`,
//! `/FONTS/CJK_GOTHIC.TTF`, `/FONTS/OPENDYSLEXIC.TTF`, `/FONTS/*.{ttf,otf,ttc}`).

const std = @import("std");
const fw_ttf = @import("fw_ttf");

/// Default microSD directory scanned for user-supplied `.TTF`/`.OTF`/`.TTC` fonts.
pub const default_sd_dir: []const u8 = "/FONTS";
/// Preferred default microSD CJK/multilingual fallback TrueType font path.
pub const default_sd_path: []const u8 = "/FONTS/CJK.TTF";
/// Named CJK Mincho / Song microSD font path (`RA8FW-2433`, `RA8FW-2531`).
pub const default_cjk_mincho_path: []const u8 = "/FONTS/CJK_MINCHO.TTF";
/// Named CJK Gothic / Sans microSD font path (`RA8FW-2433`).
pub const default_cjk_gothic_path: []const u8 = "/FONTS/CJK_GOTHIC.TTF";
/// Named OpenDyslexic microSD font path (`RA8FW-2531`).
pub const default_dyslexic_path: []const u8 = "/FONTS/OPENDYSLEXIC.TTF";
/// Named custom Sans / Mono microSD font paths (`RA8FW-2531`).
pub const default_sans_path: []const u8 = "/FONTS/SANS.TTF";
pub const default_mono_path: []const u8 = "/FONTS/MONO.TTF";
/// Default Octal-NOR XIP partition base (`linker_contract.nor_fonts_ui.base`).
pub const default_nor_fonts_ui_base: usize = 0x9074_0000;

/// Recommended SDRAM budget for Pan-CJK `.ttc`/`.ttf` fonts (24 MiB, `RA8FW-2433`).
pub const recommended_sd_font_budget_bytes: usize = 24 * 1024 * 1024;
pub const max_ttc_faces: usize = 16;
pub const max_font_name_len: usize = 48;
pub const max_scanned_fonts: usize = 32;

pub const MountError = error{
    InvalidFont,
    IndexOutOfRange,
};

pub const FontFormat = enum(u8) {
    unknown,
    truetype,
    opentype_cff,
    truetype_collection,
};

pub const FontProbeError = error{
    EmptyFile,
    TruncatedHeader,
    UnsupportedFormat,
    CffOutlinesUnsupported,
    FileTooLarge,
    CorruptCollection,
    IndexOutOfRange,
};

pub const CjkLangHint = enum(u8) {
    any,
    jp,
    sc,
    tc,
    kr,
};

pub const SdFontRole = enum(u8) {
    primary,
    fallback,
    cjk_mincho,
    cjk_gothic,
    dyslexic,
    sans,
    mono,
};

pub const FaceInfo = struct {
    face_index: u32 = 0,
    glyph_count: u16 = 0,
    format: FontFormat = .unknown,
    family_buf: [max_font_name_len]u8 = @splat(0),
    family_len: u8 = 0,
    subfamily_buf: [24]u8 = @splat(0),
    subfamily_len: u8 = 0,

    pub fn familyName(self: *const FaceInfo) []const u8 {
        return self.family_buf[0..self.family_len];
    }

    pub fn subfamilyName(self: *const FaceInfo) []const u8 {
        return self.subfamily_buf[0..self.subfamily_len];
    }
};

pub const ScannedFontEntry = struct {
    path_buf: [64]u8 = @splat(0),
    path_len: u8 = 0,
    display_buf: [max_font_name_len]u8 = @splat(0),
    display_len: u8 = 0,
    file_size: u64 = 0,
    face_index: u32 = 0,
    face_count: u32 = 1,
    format: FontFormat = .unknown,
    role_hint: SdFontRole = .primary,
    valid: bool = true,
    error_msg: []const u8 = "",

    pub fn path(self: *const ScannedFontEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn displayName(self: *const ScannedFontEntry) []const u8 {
        return self.display_buf[0..self.display_len];
    }
};

/// Zero-heap catalog of scanned `/FONTS/*.{ttf,otf,ttc}` entries and `.ttc` faces (`RA8FW-2557`).
pub const SdFontCatalog = struct {
    entries: [max_scanned_fonts]ScannedFontEntry = @splat(.{}),
    count: usize = 0,

    pub fn init() SdFontCatalog {
        return .{};
    }

    pub fn clear(self: *SdFontCatalog) void {
        self.count = 0;
    }

    pub fn slice(self: *const SdFontCatalog) []const ScannedFontEntry {
        return self.entries[0..self.count];
    }

    /// Registers a scanned font file (recording explicit size/format error if invalid).
    pub fn registerFile(
        self: *SdFontCatalog,
        dir: []const u8,
        filename: []const u8,
        file_size: u64,
        header_opt: ?[]const u8,
        max_budget_bytes: usize,
    ) bool {
        if (self.count >= max_scanned_fonts) return false;
        if (!isSupportedFontFilename(filename)) return false;

        var entry = ScannedFontEntry{
            .file_size = file_size,
            .role_hint = classifySdFontFilename(filename),
        };
        entry.path_len = joinPath(&entry.path_buf, dir, filename);
        entry.display_len = stripExtension(&entry.display_buf, filename);

        if (file_size == 0) {
            entry.valid = false;
            entry.error_msg = formatErrorMessage(FontProbeError.EmptyFile);
        } else if (max_budget_bytes > 0 and file_size > max_budget_bytes) {
            entry.valid = false;
            entry.error_msg = formatErrorMessage(FontProbeError.FileTooLarge);
            if (header_opt) |hdr| entry.format = probeFormat(hdr);
        } else if (header_opt) |hdr| {
            entry.format = probeFormat(hdr);
            if (entry.format == .unknown) {
                entry.valid = false;
                entry.error_msg = formatErrorMessage(FontProbeError.UnsupportedFormat);
            } else if (entry.format == .truetype_collection) {
                const fc = fontCountInBytes(hdr);
                entry.face_count = if (fc > 0) fc else 1;
            }
        }

        self.entries[self.count] = entry;
        self.count += 1;
        return true;
    }

    /// Expands a loaded `.ttf`/`.ttc` byte buffer into selectable per-face entries with real SFNT names.
    pub fn registerCollectionFaces(
        self: *SdFontCatalog,
        full_path: []const u8,
        ttf_bytes: []const u8,
        role_hint: SdFontRole,
    ) usize {
        var faces: [max_ttc_faces]FaceInfo = undefined;
        const n = enumerateCollectionFaces(ttf_bytes, &faces);
        var added: usize = 0;
        for (faces[0..n]) |*fi| {
            if (self.count >= max_scanned_fonts) break;
            var entry = ScannedFontEntry{
                .file_size = ttf_bytes.len,
                .face_index = fi.face_index,
                .face_count = @intCast(n),
                .format = fi.format,
                .role_hint = role_hint,
                .valid = true,
            };
            entry.path_len = copyAsciiTrunc(&entry.path_buf, full_path);
            if (fi.family_len > 0) {
                entry.display_len = copyAsciiTrunc(&entry.display_buf, fi.familyName());
            } else {
                entry.display_len = stripExtension(&entry.display_buf, basename(full_path));
            }
            self.entries[self.count] = entry;
            self.count += 1;
            added += 1;
        }
        return added;
    }

    pub fn findByRole(self: *const SdFontCatalog, role: SdFontRole) ?*const ScannedFontEntry {
        for (self.entries[0..self.count]) |*e| {
            if (e.valid and e.role_hint == role) return e;
        }
        return null;
    }
};

/// Returns true if `name` ends with `.ttf`, `.otf`, or `.ttc` (ASCII case-insensitive).
pub fn isSupportedFontFilename(name: []const u8) bool {
    if (name.len < 5) return false;
    const ext = name[name.len - 4 ..];
    return std.ascii.eqlIgnoreCase(ext, ".ttf") or
        std.ascii.eqlIgnoreCase(ext, ".otf") or
        std.ascii.eqlIgnoreCase(ext, ".ttc");
}

/// Classifies a filename under `/FONTS/` into its expected primary/fallback/family role.
pub fn classifySdFontFilename(filename: []const u8) SdFontRole {
    if (containsIgnoreCase(filename, "mincho") or containsIgnoreCase(filename, "serifcjk") or containsIgnoreCase(filename, "song")) {
        return .cjk_mincho;
    }
    if (containsIgnoreCase(filename, "gothic") or containsIgnoreCase(filename, "sanscjk") or containsIgnoreCase(filename, "hei")) {
        return .cjk_gothic;
    }
    if (containsIgnoreCase(filename, "dyslexic") or containsIgnoreCase(filename, "atkinson")) {
        return .dyslexic;
    }
    if (containsIgnoreCase(filename, "mono") or containsIgnoreCase(filename, "code")) {
        return .mono;
    }
    if (containsIgnoreCase(filename, "cjk")) {
        return .fallback;
    }
    if (containsIgnoreCase(filename, "sans")) {
        return .sans;
    }
    return .primary;
}

/// Probes the container format from the first 4..12 bytes of a font file.
pub fn probeFormat(header: []const u8) FontFormat {
    if (header.len < 4) return .unknown;
    if (std.mem.eql(u8, header[0..4], "ttcf")) return .truetype_collection;
    if (std.mem.eql(u8, header[0..4], "OTTO")) return .opentype_cff;
    if (std.mem.eql(u8, header[0..4], "true") or
        (header[0] == 0x00 and header[1] == 0x01 and header[2] == 0x00 and header[3] == 0x00))
    {
        return .truetype;
    }
    return .unknown;
}

/// Validates font buffer size, header magic, and `fw_ttf` parseability with explicit errors.
pub fn validateFontBytes(ttf_bytes: []const u8, max_bytes: usize) FontProbeError!FontFormat {
    if (ttf_bytes.len == 0) return FontProbeError.EmptyFile;
    if (max_bytes > 0 and ttf_bytes.len > max_bytes) return FontProbeError.FileTooLarge;
    if (ttf_bytes.len < 12) return FontProbeError.TruncatedHeader;

    const fmt = probeFormat(ttf_bytes);
    if (fmt == .unknown) return FontProbeError.UnsupportedFormat;

    const count = fw_ttf.getNumberOfFonts(ttf_bytes);
    if (count == 0) {
        return if (fmt == .truetype_collection) FontProbeError.CorruptCollection else FontProbeError.UnsupportedFormat;
    }
    const off = fw_ttf.getFontOffsetForIndex(ttf_bytes, 0) catch return FontProbeError.CorruptCollection;
    _ = fw_ttf.Font.initAtOffset(ttf_bytes, off) catch {
        return if (fmt == .opentype_cff) FontProbeError.CffOutlinesUnsupported else FontProbeError.UnsupportedFormat;
    };
    return fmt;
}

/// Returns a clear user-facing error message for font loading failures (`RA8FW-2557`).
pub fn formatErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        FontProbeError.EmptyFile => "Font file is empty",
        FontProbeError.TruncatedHeader => "Font file header is truncated",
        FontProbeError.UnsupportedFormat => "Unsupported font format (need TTF/OTF/TTC)",
        FontProbeError.CffOutlinesUnsupported => "CFF OpenType (.otf) outlines unsupported; use TrueType (.ttf/.ttc)",
        FontProbeError.FileTooLarge => "Font exceeds SDRAM budget (max 24 MiB)",
        FontProbeError.CorruptCollection => "Corrupt TrueType Collection (.ttc) header",
        FontProbeError.IndexOutOfRange => "TTC face index out of range",
        MountError.InvalidFont => "Invalid or unsupported TrueType font",
        else => "Failed to load font file",
    };
}

/// Returns the number of TrueType faces inside `ttf_bytes` (1 for `.ttf`, N for `.ttc`, 0 invalid).
pub fn fontCountInBytes(ttf_bytes: []const u8) u32 {
    return fw_ttf.getNumberOfFonts(ttf_bytes);
}

/// Inspects metadata (`family`, `subfamily`, `glyph_count`, `format`) for a single face index.
pub fn inspectFace(ttf_bytes: []const u8, face_index: u32) MountError!FaceInfo {
    const count = fw_ttf.getNumberOfFonts(ttf_bytes);
    if (count == 0) return MountError.InvalidFont;
    if (face_index >= count) return MountError.IndexOutOfRange;
    const offset = fw_ttf.getFontOffsetForIndex(ttf_bytes, face_index) catch return MountError.InvalidFont;
    const parsed = fw_ttf.Font.initAtOffset(ttf_bytes, offset) catch return MountError.InvalidFont;

    var info = FaceInfo{
        .face_index = face_index,
        .glyph_count = parsed.numGlyphs(),
        .format = probeFormat(ttf_bytes),
    };
    extractSfntNames(ttf_bytes, offset, &info);
    return info;
}

/// Enumerates all parseable faces in a `.ttf` or `.ttc` container into `out`.
pub fn enumerateCollectionFaces(ttf_bytes: []const u8, out: []FaceInfo) usize {
    const total = fw_ttf.getNumberOfFonts(ttf_bytes);
    if (total == 0 or out.len == 0) return 0;
    const limit: u32 = @intCast(@min(@as(usize, total), out.len));
    var found: usize = 0;
    var idx: u32 = 0;
    while (idx < limit) : (idx += 1) {
        if (inspectFace(ttf_bytes, idx)) |fi| {
            out[found] = fi;
            found += 1;
        } else |_| {}
    }
    return found;
}

/// Picks the best `.ttc` face index matching `prefer_lang` by inspecting SFNT `name` records.
pub fn findPreferredCjkFaceIndex(ttf_bytes: []const u8, prefer_lang: CjkLangHint) u32 {
    const total = fw_ttf.getNumberOfFonts(ttf_bytes);
    if (total <= 1 or prefer_lang == .any) return 0;
    const limit: u32 = @min(total, @as(u32, max_ttc_faces));
    var idx: u32 = 0;
    while (idx < limit) : (idx += 1) {
        const fi = inspectFace(ttf_bytes, idx) catch continue;
        const fam = fi.familyName();
        const hit = switch (prefer_lang) {
            .any => true,
            .jp => containsIgnoreCase(fam, "jp") or containsIgnoreCase(fam, "mincho") or containsIgnoreCase(fam, "gothic"),
            .sc => containsIgnoreCase(fam, "sc") or containsIgnoreCase(fam, "hans") or containsIgnoreCase(fam, "song"),
            .tc => containsIgnoreCase(fam, "tc") or containsIgnoreCase(fam, "hant") or containsIgnoreCase(fam, "hk"),
            .kr => containsIgnoreCase(fam, "kr") or containsIgnoreCase(fam, "hangul"),
        };
        if (hit) return idx;
    }
    return 0;
}

/// Caller-owned freestanding fallback/primary TrueType/OpenType font face.
///
/// Holds a parsed `fw_ttf.Font` referencing caller-owned immutable bytes
/// (SDRAM buffer loaded from microSD or XIP Octal-NOR flash). Zero heap.
pub const FallbackFont = struct {
    face: ?fw_ttf.Font = null,
    byte_len: usize = 0,
    generation: u8 = 0,
    face_index: u32 = 0,
    format: FontFormat = .unknown,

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
        self.face_index = 0;
        self.format = .unknown;
        const count = fw_ttf.getNumberOfFonts(ttf_bytes);
        if (count == 0) return MountError.InvalidFont;
        if (face_index >= count) return MountError.IndexOutOfRange;
        const offset = fw_ttf.getFontOffsetForIndex(ttf_bytes, face_index) catch return MountError.InvalidFont;
        const parsed = fw_ttf.Font.initAtOffset(ttf_bytes, offset) catch return MountError.InvalidFont;
        self.face = parsed;
        self.byte_len = ttf_bytes.len;
        self.face_index = face_index;
        self.format = probeFormat(ttf_bytes);
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    /// Mounts the preferred CJK face from a `.TTC` collection (or index 0 for single `.TTF`).
    pub fn mountPreferredCjk(self: *FallbackFont, ttf_bytes: []const u8, prefer_lang: CjkLangHint) MountError!void {
        const idx = findPreferredCjkFaceIndex(ttf_bytes, prefer_lang);
        return self.mountCollectionIndex(ttf_bytes, idx);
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
        self.face_index = 0;
        self.format = .unknown;
        self.generation +%= 1;
    }

    pub fn isMounted(self: *const FallbackFont) bool {
        return self.face != null;
    }

    pub fn faceIndex(self: *const FallbackFont) u32 {
        return self.face_index;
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

fn extractSfntNames(ttf_bytes: []const u8, face_offset: usize, info: *FaceInfo) void {
    if (face_offset + 12 > ttf_bytes.len) return;
    const num_tables = std.mem.readInt(u16, ttf_bytes[face_offset + 4 ..][0..2], .big);
    const dir_end = face_offset + 12 + @as(usize, num_tables) * 16;
    if (dir_end > ttf_bytes.len) return;

    var name_off: usize = 0;
    var name_len: usize = 0;
    for (0..num_tables) |i| {
        const rec = face_offset + 12 + i * 16;
        if (std.mem.eql(u8, ttf_bytes[rec..][0..4], "name")) {
            name_off = std.mem.readInt(u32, ttf_bytes[rec + 8 ..][0..4], .big);
            name_len = std.mem.readInt(u32, ttf_bytes[rec + 12 ..][0..4], .big);
            break;
        }
    }
    if (name_len < 6 or name_off + name_len > ttf_bytes.len) return;
    const tbl = ttf_bytes[name_off .. name_off + name_len];
    const rec_count = std.mem.readInt(u16, tbl[2..4], .big);
    const str_off: usize = std.mem.readInt(u16, tbl[4..6], .big);
    if (str_off > tbl.len) return;

    for (0..rec_count) |i| {
        const ro = 6 + i * 12;
        if (ro + 12 > tbl.len) break;
        const plat = std.mem.readInt(u16, tbl[ro..][0..2], .big);
        const name_id = std.mem.readInt(u16, tbl[ro + 6 ..][0..2], .big);
        const len = std.mem.readInt(u16, tbl[ro + 8 ..][0..2], .big);
        const off = std.mem.readInt(u16, tbl[ro + 10 ..][0..2], .big);
        if (name_id != 1 and name_id != 2) continue;
        if (str_off + off + len > tbl.len) continue;
        const raw = tbl[str_off + off .. str_off + off + len];

        const target_buf: []u8 = if (name_id == 1) &info.family_buf else &info.subfamily_buf;
        const target_len: *u8 = if (name_id == 1) &info.family_len else &info.subfamily_len;
        if (target_len.* > 0 and plat != 3) continue; // prefer Windows UTF-16BE over MacRoman

        if (plat == 3 or plat == 0) {
            target_len.* = decodeUtf16BeToAscii(target_buf, raw);
        } else if (plat == 1) {
            target_len.* = copyAsciiTrunc(target_buf, raw);
        }
    }
}

fn decodeUtf16BeToAscii(dst: []u8, src: []const u8) u8 {
    var out_n: usize = 0;
    var i: usize = 0;
    while (i + 1 < src.len and out_n < dst.len) : (i += 2) {
        const u16v = std.mem.readInt(u16, src[i..][0..2], .big);
        if (u16v >= 0x20 and u16v <= 0x7E) {
            dst[out_n] = @intCast(u16v);
            out_n += 1;
        }
    }
    return @intCast(out_n);
}

fn copyAsciiTrunc(dst: []u8, src: []const u8) u8 {
    var out_n: usize = 0;
    for (src) |b| {
        if (out_n >= dst.len) break;
        if (b >= 0x20 and b <= 0x7E) {
            dst[out_n] = b;
            out_n += 1;
        }
    }
    return @intCast(out_n);
}

fn joinPath(dst: []u8, dir: []const u8, file: []const u8) u8 {
    var n: usize = 0;
    const dlen = @min(dir.len, dst.len);
    @memcpy(dst[0..dlen], dir[0..dlen]);
    n += dlen;
    if (n > 0 and dst[n - 1] != '/' and n < dst.len) {
        dst[n] = '/';
        n += 1;
    }
    const flen = @min(file.len, dst.len - n);
    @memcpy(dst[n .. n + flen], file[0..flen]);
    n += flen;
    return @intCast(n);
}

fn stripExtension(dst: []u8, name: []const u8) u8 {
    const end = if (name.len > 4 and name[name.len - 4] == '.') name.len - 4 else name.len;
    return copyAsciiTrunc(dst, name[0..end]);
}

fn basename(path_str: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path_str, '/')) |idx| return path_str[idx + 1 ..];
    return path_str;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Test helper: builds a minimal valid TrueType SFNT in `out` containing a real
/// filled square glyph for each sorted BMP codepoint in `codepoints` (max 16).
pub fn buildSyntheticTestTtf(out: []u8, codepoints: []const u16, advance_fu: u16) []const u8 {
    return buildSyntheticTestTtfNamed(out, codepoints, advance_fu, "");
}

/// Test helper: builds a minimal valid TrueType SFNT with an optional SFNT `name` table.
pub fn buildSyntheticTestTtfNamed(
    out: []u8,
    codepoints: []const u16,
    advance_fu: u16,
    family_name: []const u8,
) []const u8 {
    const num_glyphs: u16 = @intCast(codepoints.len + 1);

    // 1. cmap format 4
    var cmap_buf: [512]u8 = @splat(0);
    const seg_count: u16 = @intCast(codepoints.len + 1);
    const seg_count_x2: u16 = seg_count * 2;
    const fmt4_len: u16 = 16 + seg_count * 8;
    const cmap_len: usize = 12 + fmt4_len;
    std.mem.writeInt(u16, cmap_buf[0..2], 0, .big);
    std.mem.writeInt(u16, cmap_buf[2..4], 1, .big);
    std.mem.writeInt(u16, cmap_buf[4..6], 3, .big);
    std.mem.writeInt(u16, cmap_buf[6..8], 1, .big);
    std.mem.writeInt(u32, cmap_buf[8..12], 12, .big);
    const s = cmap_buf[12..];
    std.mem.writeInt(u16, s[0..2], 4, .big);
    std.mem.writeInt(u16, s[2..4], fmt4_len, .big);
    std.mem.writeInt(u16, s[4..6], 0, .big);
    std.mem.writeInt(u16, s[6..8], seg_count_x2, .big);
    std.mem.writeInt(u16, s[8..10], 2, .big);
    std.mem.writeInt(u16, s[10..12], 0, .big);
    std.mem.writeInt(u16, s[12..14], 0, .big);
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

    // 2. glyf
    var one_glyph: [36]u8 = @splat(0);
    std.mem.writeInt(i16, one_glyph[0..2], 1, .big);
    std.mem.writeInt(i16, one_glyph[2..4], 100, .big);
    std.mem.writeInt(i16, one_glyph[4..6], 100, .big);
    std.mem.writeInt(i16, one_glyph[6..8], 800, .big);
    std.mem.writeInt(i16, one_glyph[8..10], 750, .big);
    std.mem.writeInt(u16, one_glyph[10..12], 3, .big);
    std.mem.writeInt(u16, one_glyph[12..14], 0, .big);
    one_glyph[14] = 0x01;
    one_glyph[15] = 0x01;
    one_glyph[16] = 0x01;
    one_glyph[17] = 0x01;
    std.mem.writeInt(i16, one_glyph[18..20], 100, .big);
    std.mem.writeInt(i16, one_glyph[20..22], 0, .big);
    std.mem.writeInt(i16, one_glyph[22..24], 700, .big);
    std.mem.writeInt(i16, one_glyph[24..26], 0, .big);
    std.mem.writeInt(i16, one_glyph[26..28], 100, .big);
    std.mem.writeInt(i16, one_glyph[28..30], 650, .big);
    std.mem.writeInt(i16, one_glyph[30..32], 0, .big);
    std.mem.writeInt(i16, one_glyph[32..34], -650, .big);

    var glyf_buf: [1024]u8 = @splat(0);
    const glyf_len: usize = @as(usize, num_glyphs) * one_glyph.len;
    for (0..num_glyphs) |g| {
        @memcpy(glyf_buf[g * one_glyph.len .. (g + 1) * one_glyph.len], &one_glyph);
    }

    // 3. head
    var head_buf: [54]u8 = @splat(0);
    std.mem.writeInt(u32, head_buf[0..4], 0x00010000, .big);
    std.mem.writeInt(u32, head_buf[12..16], 0x5F0F3CF5, .big);
    std.mem.writeInt(u16, head_buf[18..20], 1000, .big);
    std.mem.writeInt(i16, head_buf[36..38], 100, .big);
    std.mem.writeInt(i16, head_buf[38..40], 100, .big);
    std.mem.writeInt(i16, head_buf[40..42], 800, .big);
    std.mem.writeInt(i16, head_buf[42..44], 750, .big);
    std.mem.writeInt(i16, head_buf[50..52], 1, .big);

    // 4. hhea
    var hhea_buf: [36]u8 = @splat(0);
    std.mem.writeInt(u32, hhea_buf[0..4], 0x00010000, .big);
    std.mem.writeInt(i16, hhea_buf[4..6], 850, .big);
    std.mem.writeInt(i16, hhea_buf[6..8], -150, .big);
    std.mem.writeInt(u16, hhea_buf[34..36], num_glyphs, .big);

    // 5. hmtx
    var hmtx_buf: [128]u8 = @splat(0);
    const hmtx_len: usize = @as(usize, num_glyphs) * 4;
    for (0..num_glyphs) |g| {
        std.mem.writeInt(u16, hmtx_buf[g * 4 ..][0..2], advance_fu, .big);
        std.mem.writeInt(i16, hmtx_buf[g * 4 + 2 ..][0..2], 100, .big);
    }

    // 6. loca
    var loca_buf: [128]u8 = @splat(0);
    const loca_len: usize = (@as(usize, num_glyphs) + 1) * 4;
    for (0..num_glyphs + 1) |g| {
        std.mem.writeInt(u32, loca_buf[g * 4 ..][0..4], @intCast(g * one_glyph.len), .big);
    }

    // 7. maxp
    var maxp_buf: [6]u8 = @splat(0);
    std.mem.writeInt(u32, maxp_buf[0..4], 0x00005000, .big);
    std.mem.writeInt(u16, maxp_buf[4..6], num_glyphs, .big);

    // 8. Optional name table (platform 3, encoding 1, UTF-16BE, nameID 1)
    var name_buf: [128]u8 = @splat(0);
    var name_len: usize = 0;
    if (family_name.len > 0) {
        const clamped = @min(family_name.len, 40);
        const str_bytes: u16 = @intCast(clamped * 2);
        std.mem.writeInt(u16, name_buf[0..2], 0, .big); // format
        std.mem.writeInt(u16, name_buf[2..4], 1, .big); // count
        std.mem.writeInt(u16, name_buf[4..6], 18, .big); // stringOffset
        std.mem.writeInt(u16, name_buf[6..8], 3, .big); // platformID = Windows
        std.mem.writeInt(u16, name_buf[8..10], 1, .big); // encodingID = Unicode BMP
        std.mem.writeInt(u16, name_buf[10..12], 0x0409, .big); // langID = en-US
        std.mem.writeInt(u16, name_buf[12..14], 1, .big); // nameID = Font Family
        std.mem.writeInt(u16, name_buf[14..16], str_bytes, .big);
        std.mem.writeInt(u16, name_buf[16..18], 0, .big);
        for (family_name[0..clamped], 0..) |ch, ci| {
            name_buf[18 + ci * 2] = 0;
            name_buf[18 + ci * 2 + 1] = ch;
        }
        name_len = 18 + str_bytes;
    }

    const TableSpec = struct { tag: [4]u8, data: []const u8 };
    var tables: [8]TableSpec = undefined;
    tables[0] = .{ .tag = "cmap".*, .data = cmap_buf[0..cmap_len] };
    tables[1] = .{ .tag = "glyf".*, .data = glyf_buf[0..glyf_len] };
    tables[2] = .{ .tag = "head".*, .data = &head_buf };
    tables[3] = .{ .tag = "hhea".*, .data = &hhea_buf };
    tables[4] = .{ .tag = "hmtx".*, .data = hmtx_buf[0..hmtx_len] };
    tables[5] = .{ .tag = "loca".*, .data = loca_buf[0..loca_len] };
    tables[6] = .{ .tag = "maxp".*, .data = &maxp_buf };
    var n_tables: usize = 7;
    if (name_len > 0) {
        tables[7] = .{ .tag = "name".*, .data = name_buf[0..name_len] };
        n_tables = 8;
    }

    const dir_size: usize = 12 + n_tables * 16;
    @memset(out[0..dir_size], 0);
    std.mem.writeInt(u32, out[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, out[4..6], @intCast(n_tables), .big);
    std.mem.writeInt(u16, out[6..8], 64, .big);
    std.mem.writeInt(u16, out[8..10], 2, .big);
    std.mem.writeInt(u16, out[10..12], 48, .big);

    var cursor: usize = dir_size;
    for (tables[0..n_tables], 0..) |t, i| {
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

/// Test helper: bundles 2+ standalone synthetic TTF slices into a valid TrueType Collection (`.TTC`).
pub fn buildSyntheticTestTtc(out: []u8, ttf_faces: []const []const u8) []const u8 {
    const n: usize = ttf_faces.len;
    const hdr_len: usize = 12 + n * 4;
    @memcpy(out[0..4], "ttcf");
    std.mem.writeInt(u32, out[4..8], 0x00010000, .big);
    std.mem.writeInt(u32, out[8..12], @intCast(n), .big);

    var cursor: usize = hdr_len;
    for (ttf_faces, 0..) |face, idx| {
        std.mem.writeInt(u32, out[12 + idx * 4 ..][0..4], @intCast(cursor), .big);
        @memcpy(out[cursor .. cursor + face.len], face);
        // Relocate SFNT table offsets inside this face from face-relative to TTC-file-relative!
        const num_tables = std.mem.readInt(u16, out[cursor + 4 ..][0..2], .big);
        for (0..num_tables) |ti| {
            const rec = cursor + 12 + ti * 16;
            const old_off = std.mem.readInt(u32, out[rec + 8 ..][0..4], .big);
            std.mem.writeInt(u32, out[rec + 8 ..][0..4], old_off + @as(u32, @intCast(cursor)), .big);
        }
        cursor += face.len;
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

test "RA8FW-2433 & RA8FW-2557: TTC face enumeration, JP face selection, size/format errors, and SD catalog" {
    var face0_buf: [2048]u8 = undefined;
    var face1_buf: [2048]u8 = undefined;
    const f0 = buildSyntheticTestTtfNamed(&face0_buf, &.{0x4E2D}, 900, "Noto Serif CJK SC");
    const f1 = buildSyntheticTestTtfNamed(&face1_buf, &.{ 0x3042, 0x65E5 }, 950, "Noto Serif CJK JP");

    var ttc_buf: [4096]u8 = undefined;
    const ttc = buildSyntheticTestTtc(&ttc_buf, &.{ f0, f1 });

    try std.testing.expectEqual(FontFormat.truetype_collection, try validateFontBytes(ttc, recommended_sd_font_budget_bytes));
    try std.testing.expectEqual(@as(u32, 2), fontCountInBytes(ttc));

    var faces: [4]FaceInfo = undefined;
    const n_faces = enumerateCollectionFaces(ttc, &faces);
    try std.testing.expectEqual(@as(usize, 2), n_faces);
    try std.testing.expectEqualStrings("Noto Serif CJK SC", faces[0].familyName());
    try std.testing.expectEqualStrings("Noto Serif CJK JP", faces[1].familyName());

    // Language hint picks face 1 for JP and face 0 for SC!
    try std.testing.expectEqual(@as(u32, 1), findPreferredCjkFaceIndex(ttc, .jp));
    try std.testing.expectEqual(@as(u32, 0), findPreferredCjkFaceIndex(ttc, .sc));

    var fb = FallbackFont.init();
    try fb.mountPreferredCjk(ttc, .jp);
    try std.testing.expectEqual(@as(u32, 1), fb.faceIndex());
    try std.testing.expect(fb.hasCodepoint(0x3042));
    try std.testing.expect(!fb.hasCodepoint(0x4E2D));

    // Explicit error diagnostics for oversized files and invalid formats.
    try std.testing.expectError(FontProbeError.FileTooLarge, validateFontBytes(ttc, 100));
    try std.testing.expect(std.mem.indexOf(u8, formatErrorMessage(FontProbeError.FileTooLarge), "24 MiB") != null);
    try std.testing.expectError(FontProbeError.UnsupportedFormat, validateFontBytes("NOTAFONT12345678", 1024));

    // SD font catalog registers files, classifies roles, and expands TTC faces.
    var cat = SdFontCatalog.init();
    try std.testing.expect(cat.registerFile("/FONTS", "OpenDyslexic.ttf", 256 * 1024, f0, recommended_sd_font_budget_bytes));
    try std.testing.expect(cat.registerFile("/FONTS", "TooBig.ttc", 40 * 1024 * 1024, ttc, recommended_sd_font_budget_bytes));
    try std.testing.expectEqual(@as(usize, 2), cat.slice().len);
    try std.testing.expect(cat.findByRole(.dyslexic) != null);
    try std.testing.expect(!cat.slice()[1].valid);
    try std.testing.expect(cat.slice()[1].error_msg.len > 0);
    try std.testing.expectEqual(@as(usize, 2), cat.registerCollectionFaces("/FONTS/NotoCJK.ttc", ttc, .cjk_mincho));
    try std.testing.expect(cat.findByRole(.cjk_mincho) != null);
}
