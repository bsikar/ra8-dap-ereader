//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding `fw_ttf`-backed 4-bit antialiased TrueType font renderer for `ui_gfx`.
//!
//! Supports embedded `literata_latin1.ttf`, compact embedded kana/Joyo-kanji
//! fallback (`cjk_fallback_font.zig`), distinct 3-bit `family_id` reading
//! families (`font_families.zig`), an 8-slot ordered `.TTF`/`.OTF`/`.TTC`
//! fallback chain, optional SDRAM-backed 1024-entry hash-indexed LRU glyph
//! cache (`font_cache.zig`), UAX #9 BiDi + Arabic contextual shaping + combining
//! mark overlay + UAX #14 / Kinsoku wrapping (`bidi_shape.zig`).

const std = @import("std");
const fw_ttf = @import("fw_ttf");
const surface = @import("surface.zig");
const ttf_fallback = @import("ttf_fallback.zig");
const font_cache = @import("font_cache.zig");
const cjk_fallback = @import("cjk_fallback_font.zig");
const font_families = @import("font_families.zig");
const bidi_shape = @import("bidi_shape.zig");

pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;

/// Embedded Latin-1 Literata TrueType face from `ra8-firmware/libs/os/fw_fonts`.
pub const embedded_ttf_bytes: []const u8 = @embedFile("literata_latin1.ttf");

/// Preserved semantic font face identifiers across all `ra8-dap-ereader` apps.
pub const FontId = enum(u8) {
    sans_18 = 0,
    sans_24 = 1,
    sans_34_bold = 2,
    serif_20 = 3,
    serif_24 = 4,
    serif_28 = 5,
    serif_34 = 6,
};

pub const FaceSpec = struct {
    px_height: u8,
    bold: bool,
};

pub const FaceMetrics = struct {
    ascent: u16,
    descent: u16,
    line_height: u16,
};

pub const TextAlign = enum(u8) { left, center, right };

pub const min_px_height: u8 = 8;
pub const max_px_height: u8 = 200;
pub const default_panel_dpi: u16 = 300;

/// Static default LRU cache constants + SDRAM cache recommendations.
pub const cache_pool_bytes: usize = font_cache.cache_pool_bytes;
pub const cache_max_entries: usize = font_cache.cache_max_entries;
pub const sdram_glyph_cache_entries: usize = font_cache.sdram_max_entries;
pub const sdram_glyph_cache_recommended_bytes: usize = font_cache.sdram_recommended_bytes;
pub const CacheStats = font_cache.CacheStats;

/// Ordered multi-slot fallback font chain capacity (`RA8FW-2551`).
pub const max_fallback_slots: usize = 8;

pub const FontFamilyId = font_families.FontFamilyId;
pub const FamilyAvailability = font_families.FamilyAvailability;
pub const MissingCjkCallback = *const fn (ctx: ?*anyopaque, cp: u21) void;
pub const missing_cjk_hint_message: []const u8 = "Install /FONTS/CJK.TTF on SD for full CJK typography";

const CacheKey = font_cache.CacheKey;
const raster_max_dim = font_cache.raster_max_dim;
const source_embedded_cjk: u4 = 10;
const source_combining_synth: u4 = 11;
const source_family_sd: u4 = 12;

var primary_font_parsed: ?fw_ttf.Font = null;
var fallback_slots: [max_fallback_slots]?*const ttf_fallback.FallbackFont = @splat(null);
var family_registry: font_families.FamilyRegistry = .{};
var active_family_id: FontFamilyId = .serif;

var glyph_cache: font_cache.GlyphCache = .{};
var ascii_adv_cache: font_cache.AsciiAdvCache = .{};
var bidi_line_scratch: [bidi_shape.max_line_codepoints]u21 = undefined;

var missing_cjk_seen: bool = false;
var missing_cjk_notified: bool = false;
var missing_cjk_cb: ?MissingCjkCallback = null;
var missing_cjk_cb_ctx: ?*anyopaque = null;

fn getPrimaryFont() *const fw_ttf.Font {
    if (primary_font_parsed == null) {
        primary_font_parsed = fw_ttf.Font.init(embedded_ttf_bytes) catch unreachable;
    }
    return &primary_font_parsed.?;
}

/// Maps semantic `FontId` values to optically matched Literata em sizes so
/// measure, cap-height, and line-height match the ereader UI and reader layouts.
pub fn faceSpec(font_id: FontId) FaceSpec {
    return switch (font_id) {
        .sans_18 => .{ .px_height = 16, .bold = false },
        .sans_24 => .{ .px_height = 21, .bold = false },
        .sans_34_bold => .{ .px_height = 30, .bold = true },
        .serif_20 => .{ .px_height = 17, .bold = false },
        .serif_24 => .{ .px_height = 21, .bold = false },
        .serif_28 => .{ .px_height = 25, .bold = false },
        .serif_34 => .{ .px_height = 30, .bold = false },
    };
}

inline fn clampPxHeight(px_height: u8) u8 {
    return std.math.clamp(px_height, min_px_height, max_px_height);
}

/// Converts typographic points (`pt`) to DPI-accurate pixel em height (`px_height`)
/// clamped to `[min_px_height, max_px_height]` (default `300 DPI` panel -> `48 pt = 200 px`).
pub fn ptToPxHeight(pt: u8, dpi: u16) u8 {
    const eff_dpi: u32 = if (dpi == 0) default_panel_dpi else dpi;
    const scaled: u32 = (@as(u32, pt) * eff_dpi + 36) / 72;
    return clampPxHeight(@intCast(@min(scaled, max_px_height)));
}

/// Computes `(ascent, descent, line_height)` for arbitrary em pixel size `px_height`.
pub fn faceMetricsPx(px_height: u8) FaceMetrics {
    const px = clampPxHeight(px_height);
    const px_f: f32 = @floatFromInt(px);
    const asc_i: i32 = @intFromFloat(@round(px_f * 1.04));
    const desc_i: i32 = @intFromFloat(@round(px_f * 0.28));
    const asc: u16 = @intCast(@max(asc_i, 1));
    const desc: u16 = @intCast(@max(desc_i, 1));
    return .{
        .ascent = asc,
        .descent = desc,
        .line_height = asc +| desc,
    };
}

/// Computes family-aware `(ascent, descent, line_height)` (`RA8FW-2531`).
pub fn faceMetricsFamilyPx(family: FontFamilyId, px_height: u8) FaceMetrics {
    const base = faceMetricsPx(px_height);
    const prof = font_families.opticalProfile(family);
    if (prof.line_height_pct == 100) return base;
    const scaled_lh: u16 = @intCast((@as(u32, base.line_height) * prof.line_height_pct + 50) / 100);
    const extra: u16 = scaled_lh -| base.line_height;
    return .{
        .ascent = base.ascent +| (extra / 2),
        .descent = base.descent +| (extra - (extra / 2)),
        .line_height = scaled_lh,
    };
}

// --- Multi-slot fallback, primary, and family font attachment ---

/// Attaches a caller-owned `FallbackFont` into fallback slot `0` (backward-compatible).
pub fn attachFallbackFont(fb: *const ttf_fallback.FallbackFont) void {
    _ = attachFallbackFontSlot(0, fb);
}

/// Detaches fallback slot `0` (backward-compatible).
pub fn detachFallbackFont() void {
    detachFallbackFontSlot(0);
}

/// Returns fallback slot `0`, if attached (backward-compatible).
pub fn attachedFallbackFont() ?*const ttf_fallback.FallbackFont {
    return attachedFallbackFontSlot(0);
}

/// Attaches a caller-owned `FallbackFont` at priority `slot` (`0..7`, searched in order).
pub fn attachFallbackFontSlot(slot: usize, fb: *const ttf_fallback.FallbackFont) bool {
    if (slot >= max_fallback_slots) return false;
    fallback_slots[slot] = fb;
    missing_cjk_seen = false;
    missing_cjk_notified = false;
    resetGlyphCache();
    return true;
}

pub fn detachFallbackFontSlot(slot: usize) void {
    if (slot >= max_fallback_slots) return;
    fallback_slots[slot] = null;
    missing_cjk_seen = false;
    missing_cjk_notified = false;
    resetGlyphCache();
}

pub fn attachedFallbackFontSlot(slot: usize) ?*const ttf_fallback.FallbackFont {
    if (slot >= max_fallback_slots) return null;
    return fallback_slots[slot];
}

pub fn detachAllFallbackFonts() void {
    @memset(&fallback_slots, null);
    missing_cjk_seen = false;
    missing_cjk_notified = false;
    resetGlyphCache();
}

pub fn mountedFallbackCount() usize {
    var n: usize = 0;
    for (fallback_slots) |opt| {
        if (opt) |fb| {
            if (fb.isMounted()) n += 1;
        }
    }
    return n;
}

pub fn attachPrimaryFont(fb: *const ttf_fallback.FallbackFont) void {
    attachFamilyFont(.custom_primary, fb);
}

pub fn detachPrimaryFont() void {
    detachFamilyFont(.custom_primary);
}

pub fn attachedPrimaryFont() ?*const ttf_fallback.FallbackFont {
    return attachedFamilyFont(.custom_primary);
}

pub fn attachFamilyFont(family: FontFamilyId, fb: *const ttf_fallback.FallbackFont) void {
    family_registry.attach(family, fb);
    if (family == .cjk_mincho or family == .cjk_gothic) {
        missing_cjk_seen = false;
        missing_cjk_notified = false;
    }
    resetGlyphCache();
}

pub fn detachFamilyFont(family: FontFamilyId) void {
    family_registry.detach(family);
    resetGlyphCache();
}

pub fn attachedFamilyFont(family: FontFamilyId) ?*const ttf_fallback.FallbackFont {
    return family_registry.get(family);
}

pub fn attachCjkMinchoFont(fb: *const ttf_fallback.FallbackFont) void {
    attachFamilyFont(.cjk_mincho, fb);
}

pub fn detachCjkMinchoFont() void {
    detachFamilyFont(.cjk_mincho);
}

pub fn attachCjkGothicFont(fb: *const ttf_fallback.FallbackFont) void {
    attachFamilyFont(.cjk_gothic, fb);
}

pub fn detachCjkGothicFont() void {
    detachFamilyFont(.cjk_gothic);
}

pub fn setActiveFamily(family: FontFamilyId) void {
    active_family_id = family;
}

pub fn activeFamily() FontFamilyId {
    return active_family_id;
}

pub fn familyAvailability(family: FontFamilyId) FamilyAvailability {
    return family_registry.availability(family);
}

pub fn isSdFontInstalled(family: FontFamilyId) bool {
    return family_registry.isSdInstalled(family);
}

// --- Missing CJK setup hint flag & callback (`RA8FW-2433`) ---

pub fn setMissingCjkCallback(ctx: ?*anyopaque, cb: ?MissingCjkCallback) void {
    missing_cjk_cb_ctx = ctx;
    missing_cjk_cb = cb;
}

pub fn hadMissingCjkFallback() bool {
    return missing_cjk_seen;
}

/// Returns `true` once if CJK glyphs rendered via compact fallback with no SD CJK font mounted.
pub fn consumeMissingCjkHint() bool {
    if (!missing_cjk_seen) return false;
    missing_cjk_seen = false;
    return true;
}

pub fn clearMissingCjkHint() void {
    missing_cjk_seen = false;
    missing_cjk_notified = false;
}

fn noteMissingCjk(cp: u21) void {
    missing_cjk_seen = true;
    if (!missing_cjk_notified) {
        missing_cjk_notified = true;
        if (missing_cjk_cb) |cb| cb(missing_cjk_cb_ctx, cp);
    }
}

// --- SDRAM-backed GlyphCache binding & stats ---

pub fn bindGlyphCacheSdram(buf: []u8) bool {
    const ok = glyph_cache.bindSdram(buf);
    if (ok) ascii_adv_cache.reset();
    return ok;
}

pub fn unbindGlyphCacheSdram() void {
    glyph_cache.unbindSdram();
    ascii_adv_cache.reset();
}

pub fn isGlyphCacheSdramBacked() bool {
    return glyph_cache.isSdramBacked();
}

pub fn glyphCacheStats() CacheStats {
    return glyph_cache.stats();
}

pub fn resetGlyphCache() void {
    glyph_cache.reset();
    ascii_adv_cache.reset();
}

// --- UTF-8 utilities ---

pub fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) : (cont += 1) end -= 1;
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    return if (expected <= slice.len - (end - 1)) slice.len else end - 1;
}

pub fn copyUtf8TruncUsize(dst: []u8, src: []const u8) usize {
    const safe_n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return safe_n;
}

pub fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const max_len = @min(dst.len, std.math.maxInt(u8));
    return @intCast(copyUtf8TruncUsize(dst[0..max_len], src));
}

const Utf8CodepointIter = struct {
    text: []const u8,
    idx: usize = 0,

    fn next(self: *Utf8CodepointIter) ?u21 {
        if (self.idx >= self.text.len) return null;
        const b = self.text[self.idx];
        if (b < 0x80) {
            self.idx += 1;
            return if (b == '\n') '\n' else if (b >= 0x20 and b <= 0x7E) b else ' ';
        }
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch {
            self.idx += 1;
            return '?';
        };
        if (self.idx + seq_len > self.text.len) {
            self.idx = self.text.len;
            return '?';
        }
        const cp = std.unicode.utf8Decode(self.text[self.idx .. self.idx + seq_len]) catch {
            self.idx += 1;
            return '?';
        };
        self.idx += seq_len;
        if (cp == 0x00A0) return ' ';
        return cp;
    }
};

const ResolvedKind = enum(u8) {
    ttf,
    embedded_cjk,
    combining_mark,
    invisible,
};

const ResolvedGlyph = struct {
    kind: ResolvedKind = .ttf,
    face: ?*const fw_ttf.Font = null,
    gid: u16 = 0,
    scale_x: f32 = 1.0,
    scale_y: f32 = 1.0,
    key_cp: u21 = '?',
    source_slot: u4 = 0,
    using_sd_family_face: bool = false,
};

fn makeTtfResolved(
    f: *const fw_ttf.Font,
    gid: u16,
    sx: f32,
    sy: f32,
    cp: u21,
    slot: u4,
    sd_fam: bool,
) ResolvedGlyph {
    return .{
        .kind = .ttf,
        .face = f,
        .gid = gid,
        .scale_x = sx,
        .scale_y = sy,
        .key_cp = cp,
        .source_slot = slot,
        .using_sd_family_face = sd_fam,
    };
}

fn tryResolveFromFallback(fb: *const ttf_fallback.FallbackFont, cp: u21, px_f: f32, slot: u4, sd_fam: bool) ?ResolvedGlyph {
    const f = fb.font() orelse return null;
    const gid = f.findGlyphIndex(cp);
    if (gid == 0) return null;
    const sc = f.scaleForMappingEmToPixels(px_f);
    return makeTtfResolved(f, gid, sc, sc, cp, slot, sd_fam);
}

fn resolveCodepoint(family: FontFamilyId, px_h: u8, cp: u21) ResolvedGlyph {
    if (bidi_shape.isInvisibleFormat(cp)) {
        return .{ .kind = .invisible, .key_cp = cp, .source_slot = 0 };
    }
    const px_f: f32 = @floatFromInt(px_h);
    const prof = font_families.opticalProfile(family);
    const is_cjk = cjk_fallback.isCjkCodepoint(cp);

    // 1. Family-specific mounted SD font takes priority when it covers `cp`.
    if (family_registry.get(family)) |fam_fb| {
        if (tryResolveFromFallback(fam_fb, cp, px_f, source_family_sd, true)) |r| return r;
    }

    // 2. Embedded Literata Latin-1 primary font (applies family optical scaling).
    const primary = getPrimaryFont();
    const pgid = primary.findGlyphIndex(cp);
    if (pgid != 0) {
        const base_sc = primary.scaleForMappingEmToPixels(px_f);
        return makeTtfResolved(primary, pgid, base_sc * prof.scale_x, base_sc * prof.scale_y, cp, 0, false);
    }

    // 3. For CJK glyphs, prefer mounted CJK Mincho/Gothic slots before general fallback chain.
    if (is_cjk) {
        const pref_cjk: FontFamilyId = if (family == .cjk_gothic or family == .sans) .cjk_gothic else .cjk_mincho;
        const alt_cjk: FontFamilyId = if (pref_cjk == .cjk_gothic) .cjk_mincho else .cjk_gothic;
        for ([_]FontFamilyId{ pref_cjk, alt_cjk }) |cf| {
            if (family_registry.get(cf)) |cfb| {
                if (tryResolveFromFallback(cfb, cp, px_f, source_family_sd, true)) |r| return r;
            }
        }
    }

    // 4. Ordered 8-slot fallback TTF chain (`RA8FW-2551`).
    for (fallback_slots, 0..) |slot_opt, idx| {
        if (slot_opt) |fb| {
            if (tryResolveFromFallback(fb, cp, px_f, @intCast(idx + 1), false)) |r| return r;
        }
    }

    // 5. Compact embedded kana + Joyo kanji bitmap/stroke fallback (NEVER '?' boxes for CJK!).
    if (is_cjk) {
        noteMissingCjk(cp);
        return .{ .kind = .embedded_cjk, .key_cp = cp, .source_slot = source_embedded_cjk };
    }

    // 6. Combining mark zero-advance synthetic accent when font lacks the combining glyph.
    if (bidi_shape.isCombiningMark(cp)) {
        return .{ .kind = .combining_mark, .key_cp = cp, .source_slot = source_combining_synth };
    }

    // 7. Final fallback: '?' from embedded Literata.
    const qgid = primary.findGlyphIndex('?');
    const qsc = primary.scaleForMappingEmToPixels(px_f);
    return makeTtfResolved(primary, qgid, qsc, qsc, '?', 0, false);
}

fn glyphAdvancePx(face: *const fw_ttf.Font, gid: u16, scale_x: f32, bold: bool) u16 {
    const hm = face.glyphHMetrics(gid);
    const raw = @as(f32, @floatFromInt(hm.advance_width)) * scale_x;
    const rounded: i32 = @intFromFloat(@round(raw));
    const extra: i32 = if (bold and hm.advance_width > 0) 1 else 0;
    const min_adv: i32 = if (hm.advance_width > 0) 1 else 0;
    return @intCast(std.math.clamp(rounded + extra, min_adv, 512));
}

fn resolvedAdvancePx(family: FontFamilyId, px_h: u8, bold: bool, cp: u21, r: ResolvedGlyph) u16 {
    return switch (r.kind) {
        .invisible, .combining_mark => 0,
        .embedded_cjk => blk: {
            const raw = cjk_fallback.advancePx(px_h, bold, cp);
            break :blk font_families.adjustAdvancePx(family, px_h, bold, cp, raw, false);
        },
        .ttf => blk: {
            const raw = glyphAdvancePx(r.face.?, r.gid, r.scale_x, bold);
            break :blk font_families.adjustAdvancePx(family, px_h, bold, cp, raw, r.using_sd_family_face);
        },
    };
}

fn codepointAdvancePx(family: FontFamilyId, px_h: u8, bold: bool, cp: u21) u16 {
    if (cp >= 0x20 and cp <= 0x7E) {
        const slot = ascii_adv_cache.slotFor(px_h, bold, @backingInt(family));
        const idx: usize = @intCast(cp - 0x20);
        const cached = slot[idx];
        if (cached != 0) return cached;
        const r = resolveCodepoint(family, px_h, cp);
        const adv = resolvedAdvancePx(family, px_h, bold, cp, r);
        slot[idx] = adv;
        return adv;
    }
    const r = resolveCodepoint(family, px_h, cp);
    return resolvedAdvancePx(family, px_h, bold, cp, r);
}

pub fn lineHeightPx(px_height: u8) u16 {
    return faceMetricsPx(px_height).line_height;
}

pub fn ascentPx(px_height: u8) u16 {
    return faceMetricsPx(px_height).ascent;
}

pub fn lineHeight(font_id: FontId) u16 {
    return lineHeightPx(faceSpec(font_id).px_height);
}

pub fn ascent(font_id: FontId) u16 {
    return ascentPx(faceSpec(font_id).px_height);
}

/// Measures the exact horizontal advance width in pixels of UTF-8 `text` for `family`.
pub fn measureTextFamilyPx(family: FontFamilyId, px_height: u8, bold: bool, text: []const u8) u16 {
    const px_h = clampPxHeight(px_height);
    if (bidi_shape.needsBidiOrShaping(text)) {
        const n = bidi_shape.shapeAndReorderUtf8(text, .auto, &bidi_line_scratch);
        var total: u32 = 0;
        for (bidi_line_scratch[0..n]) |cp| {
            total += codepointAdvancePx(family, px_h, bold, cp);
        }
        return @intCast(@min(total, std.math.maxInt(u16)));
    }
    const ascii_slot = ascii_adv_cache.slotFor(px_h, bold, @backingInt(family));
    var it = Utf8CodepointIter{ .text = text };
    var total: u32 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        if (cp >= 0x20 and cp <= 0x7E) {
            const idx: usize = @intCast(cp - 0x20);
            var adv = ascii_slot[idx];
            if (adv == 0) {
                const r = resolveCodepoint(family, px_h, cp);
                adv = resolvedAdvancePx(family, px_h, bold, cp, r);
                ascii_slot[idx] = adv;
            }
            total += adv;
        } else {
            total += codepointAdvancePx(family, px_h, bold, cp);
        }
    }
    return @intCast(@min(total, std.math.maxInt(u16)));
}

pub fn measureTextPx(px_height: u8, bold: bool, text: []const u8) u16 {
    return measureTextFamilyPx(active_family_id, px_height, bold, text);
}

pub fn measureText(font_id: FontId, text: []const u8) u16 {
    const spec = faceSpec(font_id);
    return measureTextFamilyPx(active_family_id, spec.px_height, spec.bold, text);
}

// --- Blitters & rasterizers (delegated to `font_cache.GlyphCache`) ---

fn drawLargeGlyphBanded(
    surf: *Surface,
    family: FontFamilyId,
    r: ResolvedGlyph,
    px_h: u8,
    bold: bool,
    base_ascent: i32,
    pen_x: i32,
    top_y: i32,
    fg: Color,
    bg: Color,
) u16 {
    const adv = resolvedAdvancePx(family, px_h, bold, r.key_cp, r);
    if (r.kind == .embedded_cjk) {
        if (cjk_fallback.rasterizeGray8(r.key_cp, px_h, bold, family == .cjk_gothic, &glyph_cache.gray8_buf, raster_max_dim)) |res| {
            font_cache.GlyphCache.blitGray8Band(
                surf,
                glyph_cache.gray8_buf[0 .. @as(usize, res.width) * @as(usize, res.height)],
                res.width,
                res.height,
                res.width,
                pen_x + res.x_off,
                top_y + base_ascent + res.y_off,
                fg,
                bg,
            );
        }
        return adv;
    }
    const face = r.face orelse return adv;
    glyph_cache.drawLargeTtfBanded(surf, face, r.gid, r.scale_x, r.scale_y, bold, base_ascent, pen_x, top_y, fg, bg);
    return adv;
}

fn rasterizeIntoCache(
    family: FontFamilyId,
    key: CacheKey,
    r: ResolvedGlyph,
    px_h: u8,
    bold: bool,
) ?*const font_cache.CacheEntry {
    glyph_cache.misses += 1;
    const adv = resolvedAdvancePx(family, px_h, bold, r.key_cp, r);

    if (r.kind == .embedded_cjk) {
        const res = cjk_fallback.rasterizeGray8(
            r.key_cp,
            px_h,
            bold,
            family == .cjk_gothic,
            &glyph_cache.gray8_buf,
            raster_max_dim,
        ) orelse return null;
        return glyph_cache.insertGray8Buffer(key, res.width, res.height, res.x_off, res.y_off, adv);
    }
    if (r.kind == .combining_mark) {
        return glyph_cache.rasterizeCombiningIntoCache(key, r.key_cp, px_h);
    }
    const face = r.face orelse return null;
    return glyph_cache.rasterizeTtfIntoCache(
        key,
        face,
        r.gid,
        r.scale_x,
        r.scale_y,
        bold,
        adv,
        family == .mono and !r.using_sd_family_face,
        font_families.postFnFor(family, r.using_sd_family_face),
    );
}

fn drawCodepointPx(
    surf: *Surface,
    family: FontFamilyId,
    px_h: u8,
    bold: bool,
    base_ascent: i32,
    pen_x: i32,
    prev_base_x: i32,
    prev_base_adv: u16,
    top_y: i32,
    cp: u21,
    fg: Color,
    bg: Color,
) u16 {
    const r = resolveCodepoint(family, px_h, cp);
    if (r.kind == .invisible) return 0;

    if (px_h > raster_max_dim) {
        return drawLargeGlyphBanded(surf, family, r, px_h, bold, base_ascent, pen_x, top_y, fg, bg);
    }

    const flags = CacheKey.makeFlags(bold, @backingInt(family), r.source_slot);
    const key = CacheKey{ .cp = r.key_cp, .px_h = px_h, .flags = flags };

    const entry = glyph_cache.lookup(key) orelse
        rasterizeIntoCache(family, key, r, px_h, bold) orelse
        return drawLargeGlyphBanded(surf, family, r, px_h, bold, base_ascent, pen_x, top_y, fg, bg);

    if (entry.width > 0 and entry.height > 0) {
        const is_comb = bidi_shape.isCombiningMark(cp);
        const gx0: i32 = if (is_comb and prev_base_adv > 0)
            prev_base_x + @divTrunc(@as(i32, prev_base_adv) - @as(i32, entry.width), 2)
        else
            pen_x + entry.x_off;
        font_cache.GlyphCache.blitGray4(
            surf,
            glyph_cache.bitmapSlice(entry),
            entry.width,
            entry.height,
            gx0,
            top_y + base_ascent + entry.y_off,
            fg,
            bg,
        );
    }
    return if (bidi_shape.isCombiningMark(cp)) 0 else entry.advance;
}

/// Draws single-line 4-bit antialiased text for explicit `family` at `px_height`.
pub fn drawTextFamilyPx(
    surf: *Surface,
    family: FontFamilyId,
    px_height: u8,
    bold: bool,
    x: i32,
    y: i32,
    text: []const u8,
    fg: Color,
    bg: Color,
) void {
    const px_h = clampPxHeight(px_height);
    const base_ascent: i32 = @intCast(faceMetricsFamilyPx(family, px_h).ascent);
    var px: i32 = x;
    var prev_base_x: i32 = x;
    var prev_base_adv: u16 = 0;
    const sw: i32 = surf.width();

    if (bidi_shape.needsBidiOrShaping(text)) {
        const n = bidi_shape.shapeAndReorderUtf8(text, .auto, &bidi_line_scratch);
        for (bidi_line_scratch[0..n]) |cp| {
            if (px >= sw) break;
            const adv = drawCodepointPx(surf, family, px_h, bold, base_ascent, px, prev_base_x, prev_base_adv, y, cp, fg, bg);
            if (adv > 0) {
                prev_base_x = px;
                prev_base_adv = adv;
                px += adv;
            }
        }
        return;
    }

    var it = Utf8CodepointIter{ .text = text };
    while (it.next()) |cp| {
        if (cp == '\n' or px >= sw) break;
        const adv = drawCodepointPx(surf, family, px_h, bold, base_ascent, px, prev_base_x, prev_base_adv, y, cp, fg, bg);
        if (adv > 0) {
            prev_base_x = px;
            prev_base_adv = adv;
            px += adv;
        }
    }
}

pub fn drawTextPx(surf: *Surface, px_height: u8, bold: bool, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    drawTextFamilyPx(surf, active_family_id, px_height, bold, x, y, text, fg, bg);
}

pub fn drawText(surf: *Surface, font_id: FontId, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    const spec = faceSpec(font_id);
    drawTextFamilyPx(surf, active_family_id, spec.px_height, spec.bold, x, y, text, fg, bg);
}

fn drawTextClippedFamilyPx(
    surf: *Surface,
    family: FontFamilyId,
    px_height: u8,
    bold: bool,
    x: i32,
    y: i32,
    max_w: u16,
    text: []const u8,
    fg: Color,
    bg: Color,
) void {
    if (max_w == 0 or text.len == 0) return;
    const px_h = clampPxHeight(px_height);
    if (measureTextFamilyPx(family, px_h, bold, text) <= max_w) {
        drawTextFamilyPx(surf, family, px_h, bold, x, y, text, fg, bg);
        return;
    }
    const base_ascent: i32 = @intCast(faceMetricsFamilyPx(family, px_h).ascent);
    const ell_w = measureTextFamilyPx(family, px_h, bold, "\xE2\x80\xA6");
    const limit: u16 = if (max_w > ell_w) max_w - ell_w else max_w;
    var it = Utf8CodepointIter{ .text = text };
    var px: i32 = x;
    var prev_base_x: i32 = x;
    var prev_base_adv: u16 = 0;
    var used: u16 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        const adv: u16 = codepointAdvancePx(family, px_h, bold, cp);
        if (used +| adv > limit) break;
        const drawn_adv = drawCodepointPx(surf, family, px_h, bold, base_ascent, px, prev_base_x, prev_base_adv, y, cp, fg, bg);
        if (drawn_adv > 0) {
            prev_base_x = px;
            prev_base_adv = drawn_adv;
            px += drawn_adv;
            used = used +| drawn_adv;
        }
    }
    if (max_w >= ell_w) drawTextFamilyPx(surf, family, px_h, bold, px, y, "\xE2\x80\xA6", fg, bg);
}

inline fn alignX(r: Rect, content_w: u16, align_h: TextAlign) i32 {
    const cw = @min(content_w, r.w);
    return switch (align_h) {
        .left => r.x,
        .center => r.x +| (r.w -| cw) / 2,
        .right => r.x +| (r.w -| cw),
    };
}

pub fn drawTextAlignedFamilyPx(
    surf: *Surface,
    family: FontFamilyId,
    px_height: u8,
    bold: bool,
    rect: Rect,
    text: []const u8,
    align_h: TextAlign,
    fg: Color,
    bg: Color,
) void {
    if (rect.isEmpty() or text.len == 0) return;
    const px_h = clampPxHeight(px_height);
    const m = faceMetricsFamilyPx(family, px_h);
    const lh = m.line_height;
    const descent: u16 = m.descent;
    const ty: i32 = if (rect.h > lh) blk: {
        const slack = rect.h - lh;
        const opt_shift: u16 = @min((descent +| 2) / 3, (slack +| 1) / 2);
        break :blk @as(i32, rect.y) + @as(i32, slack / 2) + @as(i32, opt_shift);
    } else rect.y;
    drawTextClippedFamilyPx(surf, family, px_h, bold, alignX(rect, measureTextFamilyPx(family, px_h, bold, text), align_h), ty, rect.w, text, fg, bg);
}

pub fn drawTextAlignedPx(surf: *Surface, px_height: u8, bold: bool, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    drawTextAlignedFamilyPx(surf, active_family_id, px_height, bold, rect, text, align_h, fg, bg);
}

pub fn drawTextAligned(surf: *Surface, font_id: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    const spec = faceSpec(font_id);
    drawTextAlignedFamilyPx(surf, active_family_id, spec.px_height, spec.bold, rect, text, align_h, fg, bg);
}

fn decodeCpAt(text: []const u8, pos: usize) struct { cp: u21, next: usize } {
    if (pos >= text.len) return .{ .cp = 0, .next = text.len };
    const b = text[pos];
    if (b < 0x80) return .{ .cp = b, .next = pos + 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = '?', .next = pos + 1 };
    const nxt = @min(pos + n, text.len);
    const cp = std.unicode.utf8Decode(text[pos..nxt]) catch '?';
    return .{ .cp = cp, .next = nxt };
}

/// Word-wraps and draws AA text using UAX #14 / JIS X 4051 Kinsoku line breaking (`RA8FW-2551`).
pub fn drawTextWrappedFamilyPx(
    surf: *Surface,
    family: FontFamilyId,
    px_height: u8,
    bold: bool,
    rect: Rect,
    text: []const u8,
    align_h: TextAlign,
    fg: Color,
    bg: Color,
    line_gap: u16,
) u16 {
    const px_h = clampPxHeight(px_height);
    const lh = faceMetricsFamilyPx(family, px_h).line_height;
    const step = lh +| line_gap;
    if (rect.w == 0 or rect.h < lh or text.len == 0) return 0;

    var cur_y: u16 = rect.y;
    var lines: u16 = 0;
    var pos: usize = 0;
    while (pos < text.len and cur_y +| lh <= rect.y +| rect.h) {
        if (lines > 0) while (pos < text.len and text[pos] == ' ') : (pos += 1) {};
        if (pos >= text.len) break;
        if (text[pos] == '\n') {
            pos += 1;
            cur_y = cur_y +| step;
            lines += 1;
            continue;
        }
        const start = pos;
        var last_break: usize = start;
        var last_break_was_space = false;
        var scan: usize = start;
        var fit: usize = start;
        var prev_cp: u21 = 0;

        while (scan < text.len and text[scan] != '\n') {
            const dec = decodeCpAt(text, scan);
            if (prev_cp != 0 and bidi_shape.isLineBreakOpportunity(prev_cp, dec.cp)) {
                last_break = scan;
                last_break_was_space = (prev_cp == ' ');
            }
            if (measureTextFamilyPx(family, px_h, bold, text[start..dec.next]) > rect.w) break;
            fit = dec.next;
            prev_cp = dec.cp;
            scan = dec.next;
        }

        const hit_eol = (scan >= text.len or text[scan] == '\n');
        var end: usize = if (!hit_eol and last_break > start)
            last_break
        else
            @max(fit, decodeCpAt(text, start).next);

        const next_pos: usize = if (scan < text.len and text[scan] == '\n')
            scan + 1
        else if (!hit_eol and last_break > start)
            (if (last_break_was_space) last_break else last_break)
        else
            end;

        while (end > start and text[end - 1] == ' ') : (end -= 1) {}
        var rem = next_pos;
        while (rem < text.len and (text[rem] == ' ' or text[rem] == '\n')) : (rem += 1) {}
        if (cur_y +| step +| lh > rect.y +| rect.h and rem < text.len) {
            drawTextClippedFamilyPx(surf, family, px_h, bold, rect.x, cur_y, rect.w, text[start..text.len], fg, bg);
            return lines + 1;
        }
        const slice = text[start..end];
        drawTextFamilyPx(surf, family, px_h, bold, alignX(rect, measureTextFamilyPx(family, px_h, bold, slice), align_h), cur_y, slice, fg, bg);
        lines += 1;
        cur_y = cur_y +| step;
        pos = next_pos;
    }
    return lines;
}

pub fn drawTextWrappedPx(surf: *Surface, px_height: u8, bold: bool, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color, line_gap: u16) u16 {
    return drawTextWrappedFamilyPx(surf, active_family_id, px_height, bold, rect, text, align_h, fg, bg, line_gap);
}

pub fn drawTextWrapped(surf: *Surface, font_id: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color, line_gap: u16) u16 {
    const spec = faceSpec(font_id);
    return drawTextWrappedFamilyPx(surf, active_family_id, spec.px_height, spec.bold, rect, text, align_h, fg, bg, line_gap);
}

test "font decodes and renders UTF-8 typographic punctuation across all 4 serif sizes" {
    const sample = "\xE2\x80\x9CWait\xE2\x80\x94don\xE2\x80\x99t go\xE2\x80\xA6\xE2\x80\x9D \xE2\x80\x98a\xE2\x80\x93b\xE2\x80\x99 \xC2\xB7 end";
    const ascii_fallback = "\"Wait--don't go...\" 'a-b' . end";
    const serifs = [_]FontId{ .serif_20, .serif_24, .serif_28, .serif_34 };

    var prev_w: u16 = 0;
    for (serifs) |fid| {
        const w = measureText(fid, sample);
        try std.testing.expect(w > prev_w);
        prev_w = w;
        try std.testing.expect(measureText(fid, "\xE2\x80\x94") > measureText(fid, "-"));
        try std.testing.expect(measureText(fid, "\xE2\x80\x93") > measureText(fid, "-"));
    }

    var fb1: [(360 * 64) / 2]u8 = undefined;
    var fb2: [(360 * 64) / 2]u8 = undefined;
    var s1 = Surface.init(360, 64, &fb1, .gray4);
    var s2 = Surface.init(360, 64, &fb2, .gray4);
    s1.clear(Color.white);
    s2.clear(Color.white);
    drawText(&s1, .serif_24, 8, 12, sample, Color.black, Color.white);
    drawText(&s2, .serif_24, 8, 12, ascii_fallback, Color.black, Color.white);
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s1.oob_writes);
}

test "font renders real Western European Latin-1 diacritics and symbols without ASCII folding" {
    const accented = "\xC2\xA1Caf\xC3\xA9 \xC2\xAB12\xC2\xB0C\xC2\xBB \xC2\xBF\xC2\xA39? \xC3\x80\xC3\x87\xC3\x91\xC3\x9F\xC3\xB1\xC3\xBC\xC3\xBF";
    const folded = "!Cafe <<12*C>> ?L9? ACN?nuy";

    var fb1: [(480 * 64) / 2]u8 = undefined;
    var fb2: [(480 * 64) / 2]u8 = undefined;
    var s1 = Surface.init(480, 64, &fb1, .gray4);
    var s2 = Surface.init(480, 64, &fb2, .gray4);
    s1.clear(Color.white);
    s2.clear(Color.white);
    drawText(&s1, .serif_24, 8, 12, accented, Color.black, Color.white);
    drawText(&s2, .serif_24, 8, 12, folded, Color.black, Color.white);
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s1.oob_writes);
}

test "RA8FW-2433: embedded CJK fallback renders non-question glyphs, triggers setup hint, and upgrades on TTF attach" {
    detachAllFallbackFonts();
    clearMissingCjkHint();
    defer detachAllFallbackFonts();
    defer clearMissingCjkHint();

    const jp = "\xE6\x97\xA5\xE6\x9C\xAC\xE3\x81\x82"; // Nihon + a
    const q3 = "???";

    // Out of the box (zero SD font), CJK renders recognizable embedded glyphs -- NEVER '???'!
    var fb_no: [(160 * 48) / 2]u8 = undefined;
    var fb_q: [(160 * 48) / 2]u8 = undefined;
    var s_no = Surface.init(160, 48, &fb_no, .gray4);
    var s_q = Surface.init(160, 48, &fb_q, .gray4);
    s_no.clear(Color.white);
    s_q.clear(Color.white);
    drawText(&s_no, .serif_24, 6, 8, jp, Color.black, Color.white);
    drawText(&s_q, .serif_24, 6, 8, q3, Color.black, Color.white);
    try std.testing.expect(s_no.crc32() != s_q.crc32());
    try std.testing.expect(hadMissingCjkFallback());
    try std.testing.expect(consumeMissingCjkHint());
    try std.testing.expect(!consumeMissingCjkHint());

    // Mount synthetic TrueType fallback font -> upgrades rendering and clears missing hint!
    const cps = [_]u16{ 0x3042, 0x65E5, 0x672C };
    var ttf_buf: [2048]u8 = undefined;
    const ttf_bytes = ttf_fallback.buildSyntheticTestTtf(&ttf_buf, &cps, 900);
    var fallback = ttf_fallback.FallbackFont.init();
    try fallback.mountBytes(ttf_bytes);
    attachFallbackFont(&fallback);
    try std.testing.expect(attachedFallbackFont() != null);
    try std.testing.expectEqual(@as(usize, 1), mountedFallbackCount());

    var fb_yes: [(160 * 48) / 2]u8 = undefined;
    var s_yes = Surface.init(160, 48, &fb_yes, .gray4);
    s_yes.clear(Color.white);
    drawText(&s_yes, .serif_24, 6, 8, jp, Color.black, Color.white);
    try std.testing.expect(s_yes.crc32() != s_q.crc32());
    try std.testing.expect(s_yes.crc32() != s_no.crc32());
    try std.testing.expect(!hadMissingCjkFallback());

    // Second render hits glyph cache with zero extra misses.
    const misses_before = glyphCacheStats().misses;
    drawText(&s_yes, .serif_24, 6, 8, jp, Color.black, Color.white);
    try std.testing.expectEqual(misses_before, glyphCacheStats().misses);
}

test "RA8FW-2531: distinct OpenDyslexic, Sans, Mono, Mincho, and Serif rendering via 3-bit family_id" {
    resetGlyphCache();
    const sample = "b d p q Typography 123";
    const families = [_]FontFamilyId{ .serif, .sans, .mono, .dyslexic, .cjk_mincho };
    var crcs: [families.len]u32 = undefined;
    var fb: [(380 * 56) / 2]u8 = undefined;

    for (families, 0..) |fam, i| {
        var surf = Surface.init(380, 56, &fb, .gray4);
        surf.clear(Color.white);
        drawTextFamilyPx(&surf, fam, 24, false, 6, 8, sample, Color.black, Color.white);
        crcs[i] = surf.crc32();
    }
    // Every family must render genuinely distinct pixels (no placebo Literata clones!).
    for (0..families.len) |i| {
        for (i + 1..families.len) |j| {
            try std.testing.expect(crcs[i] != crcs[j]);
        }
    }
    // OpenDyslexic has wider tracking than Serif; Mono matches exact East Asian Width cells.
    try std.testing.expect(measureTextFamilyPx(.dyslexic, 24, false, sample) > measureTextFamilyPx(.serif, 24, false, sample));
    const mono_ascii = measureTextFamilyPx(.mono, 24, false, "A");
    const mono_cjk = measureTextFamilyPx(.mono, 24, false, "\xE6\x97\xA5");
    try std.testing.expectEqual(mono_ascii * 2, mono_cjk);
}

test "RA8FW-2551: 8-slot fallback chain, BiDi Arabic shaping, combining overlay, and Kinsoku wrap" {
    detachAllFallbackFonts();
    defer detachAllFallbackFonts();

    // Mount two distinct fallback fonts in slot 0 and slot 3 -> both resolve seamlessly.
    var ttf0_buf: [2048]u8 = undefined;
    var ttf3_buf: [2048]u8 = undefined;
    const f0_bytes = ttf_fallback.buildSyntheticTestTtf(&ttf0_buf, &.{0x0391}, 700); // Greek Alpha
    const f3_bytes = ttf_fallback.buildSyntheticTestTtf(&ttf3_buf, &.{0x0414}, 800); // Cyrillic De
    var fb0 = ttf_fallback.FallbackFont.init();
    var fb3 = ttf_fallback.FallbackFont.init();
    try fb0.mountBytes(f0_bytes);
    try fb3.mountBytes(f3_bytes);
    try std.testing.expect(attachFallbackFontSlot(0, &fb0));
    try std.testing.expect(attachFallbackFontSlot(3, &fb3));
    try std.testing.expectEqual(@as(usize, 2), mountedFallbackCount());
    try std.testing.expect(measureTextPx(24, false, "\xCE\x91\xD0\x94") > 24);

    // Combining acute accent (e + U+0301) has zero extra horizontal advance over plain "e".
    const w_e = measureTextPx(24, false, "e");
    const w_e_comb = measureTextPx(24, false, "e\xCC\x81");
    try std.testing.expectEqual(w_e, w_e_comb);

    // UAX #14 / Kinsoku wraps continuous Japanese text cleanly without ASCII spaces.
    var fb: [(160 * 140) / 2]u8 = undefined;
    var surf = Surface.init(160, 140, &fb, .gray4);
    surf.clear(Color.white);
    const jp_para = "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E\xE3\x81\xAE\xE6\x9C\xAC\xE3\x82\x92\xE8\xAA\xAD\xE3\x82\x80\xE3\x80\x82";
    const wrapped = drawTextWrappedPx(&surf, 24, false, Rect.init(4, 4, 120, 130), jp_para, .left, Color.black, Color.white, 4);
    try std.testing.expect(wrapped >= 2);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

test "font supports arbitrary pixel heights, faux-bold, SDRAM cache, and bounded LRU compaction" {
    resetGlyphCache();
    const w14 = measureTextPx(14, false, "Typography 123");
    const w26 = measureTextPx(26, false, "Typography 123");
    const w44 = measureTextPx(44, false, "Typography 123");
    try std.testing.expect(w14 > 0 and w14 < w26 and w26 < w44);
    try std.testing.expect(measureText(.sans_34_bold, "HEADING") > measureText(.serif_34, "HEADING"));

    var fb: [(320 * 80) / 2]u8 = undefined;
    var surf = Surface.init(320, 80, &fb, .gray4);
    surf.clear(Color.white);
    const sizes = [_]u8{ 16, 22, 30, 38 };
    const chunks = [_][]const u8{
        "ABCDEFGH", "IJKLMNOP", "QRSTUVWX", "YZabcdef",
        "ghijklmn", "opqrstuv", "wxyz0123", "456789!?",
    };
    for (sizes) |sz| {
        for (chunks) |ch| {
            drawTextPx(&surf, sz, false, 0, 0, ch, Color.black, Color.white);
        }
    }
    const st = glyphCacheStats();
    try std.testing.expect(st.evictions > 0);
    try std.testing.expect(st.compactions > 0);
    try std.testing.expect(st.entry_count <= cache_max_entries);
    try std.testing.expect(st.pool_used <= cache_pool_bytes);

    // Bind SDRAM buffer and verify 1024-entry capacity.
    const sdram = try std.testing.allocator.alloc(u8, sdram_glyph_cache_recommended_bytes);
    defer std.testing.allocator.free(sdram);
    try std.testing.expect(bindGlyphCacheSdram(sdram));
    defer unbindGlyphCacheSdram();
    try std.testing.expect(isGlyphCacheSdramBacked());
    try std.testing.expectEqual(sdram_glyph_cache_entries, glyphCacheStats().entry_capacity);
}

test "copyUtf8Trunc handles >255-byte buffers without u8 overflow and respects UTF-8 boundaries" {
    var src: [320]u8 = @splat('a');
    var dst: [320]u8 = @splat(0);
    try std.testing.expectEqual(@as(u8, 0), copyUtf8Trunc(dst[0..0], src[0..10]));
    try std.testing.expectEqual(@as(u8, 5), copyUtf8Trunc(dst[0..5], "hello world"));
    try std.testing.expectEqual(@as(u8, 255), copyUtf8Trunc(&dst, &src));
    try std.testing.expectEqual(@as(usize, 320), copyUtf8TruncUsize(&dst, &src));
    @memset(&src, 'c');
    src[253] = 0xE2;
    src[254] = 0x82;
    src[255] = 0xAC;
    try std.testing.expectEqual(@as(u8, 253), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..253]));
}

test "font lifts max_px_height to 200px with banded large-glyph rasterizer and DPI conversion" {
    resetGlyphCache();
    try std.testing.expectEqual(@as(u8, 200), max_px_height);
    try std.testing.expectEqual(@as(u8, 150), ptToPxHeight(36, 300));
    try std.testing.expectEqual(@as(u8, 200), ptToPxHeight(48, 300));
    var fb: [(320 * 280) / 2]u8 = undefined;
    var surf = Surface.init(320, 280, &fb, .gray4);
    surf.clear(Color.white);
    const before_entries = glyphCacheStats().entry_count;
    drawTextPx(&surf, 180, false, 8, 8, "Ag", Color.black, Color.white);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expectEqual(before_entries, glyphCacheStats().entry_count);
}
