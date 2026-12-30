//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding `fw_ttf`-backed 4-bit antialiased TrueType font renderer for `ui_gfx`.
//!
//! Replaces the offline pre-baked `"UIGF"` (`fonts_pack.bin`) and `"UIGC"`
//! (`CJK_24.UIGC`) binary formats with live TrueType outline rasterization over
//! embedded `literata_latin1.ttf` plus drop-in standard `.TTF`/`.OTF`/`.TTC`
//! fallback fonts from microSD or Octal-NOR XIP, backed by a bounded zero-heap
//! static LRU packed-`gray4` glyph bitmap cache (zero per-pixel integer division).

const std = @import("std");
const fw_ttf = @import("fw_ttf");
const surface = @import("surface.zig");
const ttf_fallback = @import("ttf_fallback.zig");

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

/// Bounded static LRU cache parameters (zero heap, lives in `.bss`).
pub const cache_pool_bytes: usize = 24 * 1024;
pub const cache_max_entries: usize = 192;
const hash_buckets: usize = 256;
const empty_bucket: u8 = 0;
const ttf_scratch_bytes: usize = 24 * 1024;
const raster_max_dim: usize = 64;

pub const CacheStats = struct {
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    compactions: u32 = 0,
    pool_used: usize = 0,
    entry_count: usize = 0,
};

const CacheKey = struct {
    cp: u21,
    px_h: u8,
    flags: u8, // bit 0 = bold, bit 1 = fallback_face
};

const CacheEntry = struct {
    cp: u21 = 0,
    px_h: u8 = 0,
    flags: u8 = 0,
    width: u8 = 0,
    height: u8 = 0,
    x_off: i16 = 0,
    y_off: i16 = 0,
    advance: u16 = 0,
    pool_off: u16 = 0,
    pool_len: u16 = 0,
    last_used: u32 = 0,
};

const GlyphCache = struct {
    pool: [cache_pool_bytes]u8 = @splat(0),
    entries: [cache_max_entries]CacheEntry = @splat(.{}),
    hash_table: [hash_buckets]u8 = @splat(empty_bucket),
    ttf_scratch: [ttf_scratch_bytes]u8 = @splat(0),
    gray8_buf: [raster_max_dim * raster_max_dim]u8 = @splat(0),
    pool_used: usize = 0,
    entry_count: usize = 0,
    clock: u32 = 0,
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    compactions: u32 = 0,

    fn reset(self: *GlyphCache) void {
        @memset(&self.hash_table, empty_bucket);
        self.pool_used = 0;
        self.entry_count = 0;
        self.clock = 0;
        self.hits = 0;
        self.misses = 0;
        self.evictions = 0;
        self.compactions = 0;
    }

    inline fn hashKey(key: CacheKey) usize {
        var h: u32 = @as(u32, key.cp) *% 2654435761;
        h ^= (@as(u32, key.px_h) << 8) | @as(u32, key.flags);
        h ^= h >> 16;
        return @intCast(h & (hash_buckets - 1));
    }

    fn lookup(self: *GlyphCache, key: CacheKey) ?*const CacheEntry {
        if (self.entry_count == 0) return null;
        var idx = hashKey(key);
        var probes: usize = 0;
        while (probes < hash_buckets) : (probes += 1) {
            const raw_slot = self.hash_table[idx];
            if (raw_slot == empty_bucket) return null;
            const e = &self.entries[raw_slot - 1];
            if (e.cp == key.cp and e.px_h == key.px_h and e.flags == key.flags) {
                self.clock +%= 1;
                if (self.clock == 0) self.clock = 1;
                e.last_used = self.clock;
                self.hits += 1;
                return e;
            }
            idx = (idx + 1) & (hash_buckets - 1);
        }
        return null;
    }

    fn insertHash(self: *GlyphCache, key: CacheKey, slot: u8) void {
        var idx = hashKey(key);
        var probes: usize = 0;
        while (probes < hash_buckets) : (probes += 1) {
            if (self.hash_table[idx] == empty_bucket) {
                self.hash_table[idx] = slot + 1;
                return;
            }
            idx = (idx + 1) & (hash_buckets - 1);
        }
    }

    fn rebuildHash(self: *GlyphCache) void {
        @memset(&self.hash_table, empty_bucket);
        for (0..self.entry_count) |i| {
            const e = &self.entries[i];
            self.insertHash(.{ .cp = e.cp, .px_h = e.px_h, .flags = e.flags }, @intCast(i));
        }
    }

    fn ensureSpace(self: *GlyphCache, need_bytes: usize) bool {
        if (need_bytes > cache_pool_bytes) return false;
        if (self.entry_count < cache_max_entries and self.pool_used + need_bytes <= cache_pool_bytes) {
            return true;
        }
        const target_free = @max(need_bytes, cache_pool_bytes / 4);
        var dead: [cache_max_entries]bool = @splat(false);
        var live_count: usize = self.entry_count;
        var live_bytes: usize = self.pool_used;

        while (live_count > 0 and (live_count >= cache_max_entries or (cache_pool_bytes - live_bytes) < target_free)) {
            var victim: usize = 0;
            var found = false;
            var min_ts: u32 = std.math.maxInt(u32);
            for (0..self.entry_count) |i| {
                if (dead[i]) continue;
                if (!found or self.entries[i].last_used < min_ts) {
                    min_ts = self.entries[i].last_used;
                    victim = i;
                    found = true;
                }
            }
            if (!found) break;
            dead[victim] = true;
            live_count -= 1;
            live_bytes -= self.entries[victim].pool_len;
            self.evictions += 1;
        }

        // Compact surviving entries in ascending pool_off order (always non-overlapping).
        var dst_idx: usize = 0;
        var dst_off: usize = 0;
        for (0..self.entry_count) |i| {
            if (dead[i]) continue;
            var e = self.entries[i];
            if (e.pool_len > 0 and dst_off != e.pool_off) {
                std.mem.copyForwards(
                    u8,
                    self.pool[dst_off .. dst_off + e.pool_len],
                    self.pool[e.pool_off .. e.pool_off + e.pool_len],
                );
            }
            e.pool_off = @intCast(dst_off);
            dst_off += e.pool_len;
            self.entries[dst_idx] = e;
            dst_idx += 1;
        }
        self.entry_count = dst_idx;
        self.pool_used = dst_off;
        self.compactions += 1;
        self.rebuildHash();
        return self.entry_count < cache_max_entries and self.pool_used + need_bytes <= cache_pool_bytes;
    }

    fn rasterizeAndInsert(
        self: *GlyphCache,
        key: CacheKey,
        face: *const fw_ttf.Font,
        gid: u16,
        scale: f32,
        bold: bool,
    ) ?*const CacheEntry {
        self.misses += 1;
        const adv = glyphAdvancePx(face, gid, scale, bold);
        const bbox = face.glyphBitmapBox(gid, scale, scale) catch fw_ttf.BitmapBox{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };

        var out_w: u8 = 0;
        var out_h: u8 = 0;
        var out_x: i16 = 0;
        var out_y: i16 = 0;
        var need_bytes: usize = 0;

        const raw_w = bbox.width();
        const raw_h = bbox.height();
        const bold_extra: u32 = if (bold and raw_w > 0) 1 else 0;
        const final_w = raw_w + bold_extra;
        if (!bbox.isEmpty() and (final_w > raster_max_dim or raw_h > raster_max_dim)) return null;

        if (!bbox.isEmpty()) {
            const w_usize: usize = @intCast(raw_w);
            const fw_usize: usize = @intCast(final_w);
            const h_usize: usize = @intCast(raw_h);
            var scratch = fw_ttf.Scratch.init(&self.ttf_scratch);
            const gray_slice = self.gray8_buf[0 .. fw_usize * h_usize];
            @memset(gray_slice, 0);

            if (face.makeGlyphBitmap(gid, scale, scale, gray_slice, raw_w, raw_h, fw_usize, &scratch)) |_| {
                if (bold and w_usize > 0) {
                    var ry: usize = 0;
                    while (ry < h_usize) : (ry += 1) {
                        const row = gray_slice[ry * fw_usize .. ry * fw_usize + fw_usize];
                        row[w_usize] = row[w_usize - 1];
                        var rx: usize = w_usize - 1;
                        while (rx > 0) : (rx -= 1) {
                            row[rx] = @max(row[rx], row[rx - 1]);
                        }
                    }
                }
                const stride: usize = (fw_usize + 1) >> 1;
                need_bytes = stride * h_usize;
                out_w = @intCast(final_w);
                out_h = @intCast(raw_h);
                out_x = @intCast(std.math.clamp(bbox.x0, -32768, 32767));
                out_y = @intCast(std.math.clamp(bbox.y0, -32768, 32767));
            } else |_| {}
        }

        if (!self.ensureSpace(need_bytes)) return null;

        const pool_off: u16 = @intCast(self.pool_used);
        if (need_bytes > 0) {
            const fw_usize: usize = out_w;
            const h_usize: usize = out_h;
            const stride: usize = (fw_usize + 1) >> 1;
            const dst = self.pool[self.pool_used .. self.pool_used + need_bytes];
            @memset(dst, 0);
            var ry: usize = 0;
            while (ry < h_usize) : (ry += 1) {
                const src_row = self.gray8_buf[ry * fw_usize .. ry * fw_usize + fw_usize];
                const dst_row = dst[ry * stride .. ry * stride + stride];
                var rx: usize = 0;
                while (rx < fw_usize) : (rx += 1) {
                    // Exact 0..255 -> 0..15 rounding with zero integer division.
                    const a4: u4 = @intCast((@as(u16, src_row[rx]) * 15 + 128) >> 8);
                    if ((rx & 1) == 0) {
                        dst_row[rx >> 1] = @as(u8, a4) << 4;
                    } else {
                        dst_row[rx >> 1] |= a4;
                    }
                }
            }
            self.pool_used += need_bytes;
        }

        self.clock +%= 1;
        if (self.clock == 0) self.clock = 1;
        const slot_idx: usize = self.entry_count;
        self.entries[slot_idx] = .{
            .cp = key.cp,
            .px_h = key.px_h,
            .flags = key.flags,
            .width = out_w,
            .height = out_h,
            .x_off = out_x,
            .y_off = out_y,
            .advance = adv,
            .pool_off = pool_off,
            .pool_len = @intCast(need_bytes),
            .last_used = self.clock,
        };
        self.entry_count += 1;
        self.insertHash(key, @intCast(slot_idx));
        return &self.entries[slot_idx];
    }
};

const ascii_adv_slots: usize = 8;
const ascii_adv_count: usize = 0x7E - 0x20 + 1;

const AsciiAdvSlot = struct {
    valid: bool = false,
    px_h: u8 = 0,
    bold: bool = false,
    adv: [ascii_adv_count]u16 = @splat(0),
};

const AsciiAdvCache = struct {
    slots: [ascii_adv_slots]AsciiAdvSlot = @splat(.{}),
    next_evict: u8 = 0,

    fn reset(self: *AsciiAdvCache) void {
        @memset(&self.slots, .{});
        self.next_evict = 0;
    }

    fn slotFor(self: *AsciiAdvCache, px_h: u8, bold: bool) *[ascii_adv_count]u16 {
        for (&self.slots) |*s| {
            if (s.valid and s.px_h == px_h and s.bold == bold) return &s.adv;
        }
        for (&self.slots) |*s| {
            if (!s.valid) {
                s.* = .{ .valid = true, .px_h = px_h, .bold = bold };
                return &s.adv;
            }
        }
        const idx: usize = self.next_evict % ascii_adv_slots;
        self.next_evict = @intCast((idx + 1) % ascii_adv_slots);
        self.slots[idx] = .{ .valid = true, .px_h = px_h, .bold = bold };
        return &self.slots[idx].adv;
    }
};

var primary_font_parsed: ?fw_ttf.Font = null;
var attached_fallback_font: ?*const ttf_fallback.FallbackFont = null;
var glyph_cache: GlyphCache = .{};
var ascii_adv_cache: AsciiAdvCache = .{};

fn getPrimaryFont() *const fw_ttf.Font {
    if (primary_font_parsed == null) {
        primary_font_parsed = fw_ttf.Font.init(embedded_ttf_bytes) catch unreachable;
    }
    return &primary_font_parsed.?;
}

/// Maps semantic `FontId` values to optically matched Literata em sizes so
/// measure, cap-height, and line-height match the ereader UI and reader layouts.
pub fn faceSpec(font: FontId) FaceSpec {
    return switch (font) {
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

/// Attaches a caller-owned `FallbackFont` (standard `.TTF`/`.OTF`/`.TTC`) for
/// transparent rendering and measurement of codepoints outside `literata_latin1.ttf`.
pub fn attachFallbackFont(fb: *const ttf_fallback.FallbackFont) void {
    attached_fallback_font = fb;
    glyph_cache.reset();
    ascii_adv_cache.reset();
}

/// Detaches any active `FallbackFont` so non-embedded codepoints fall back to `'?'`.
pub fn detachFallbackFont() void {
    attached_fallback_font = null;
    glyph_cache.reset();
    ascii_adv_cache.reset();
}

/// Returns the currently attached `FallbackFont`, if any.
pub fn attachedFallbackFont() ?*const ttf_fallback.FallbackFont {
    return attached_fallback_font;
}

/// Returns current LRU glyph cache hit/miss/eviction statistics.
pub fn glyphCacheStats() CacheStats {
    return .{
        .hits = glyph_cache.hits,
        .misses = glyph_cache.misses,
        .evictions = glyph_cache.evictions,
        .compactions = glyph_cache.compactions,
        .pool_used = glyph_cache.pool_used,
        .entry_count = glyph_cache.entry_count,
    };
}

/// Clears all entries from the static LRU glyph cache.
pub fn resetGlyphCache() void {
    glyph_cache.reset();
    ascii_adv_cache.reset();
}

/// Returns the longest prefix length `<= slice.len` that does not split a UTF-8 codepoint.
pub fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) : (cont += 1) end -= 1;
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    return if (expected <= slice.len - (end - 1)) slice.len else end - 1;
}

/// Copies `src` into `dst`, truncating cleanly on a UTF-8 codepoint boundary.
/// Supports arbitrary buffer sizes without `u8` overflow.
pub fn copyUtf8TruncUsize(dst: []u8, src: []const u8) usize {
    const safe_n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return safe_n;
}

/// Copies `src` into `dst` (capped at 255 bytes) truncating cleanly on a UTF-8
/// codepoint boundary so callers with `u8` length fields never trap on overflow.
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

const ResolvedGlyph = struct {
    face: *const fw_ttf.Font,
    gid: u16,
    scale: f32,
    key_cp: u21,
    is_fallback: bool,
};

fn resolveCodepoint(px_h: u8, cp: u21) ResolvedGlyph {
    const px_f: f32 = @floatFromInt(px_h);
    const primary = getPrimaryFont();
    const pgid = primary.findGlyphIndex(cp);
    if (pgid != 0) {
        return .{
            .face = primary,
            .gid = pgid,
            .scale = primary.scaleForMappingEmToPixels(px_f),
            .key_cp = cp,
            .is_fallback = false,
        };
    }
    if (attached_fallback_font) |fb| {
        if (fb.font()) |fb_face| {
            const fgid = fb_face.findGlyphIndex(cp);
            if (fgid != 0) {
                return .{
                    .face = fb_face,
                    .gid = fgid,
                    .scale = fb_face.scaleForMappingEmToPixels(px_f),
                    .key_cp = cp,
                    .is_fallback = true,
                };
            }
        }
    }
    const qgid = primary.findGlyphIndex('?');
    return .{
        .face = primary,
        .gid = qgid,
        .scale = primary.scaleForMappingEmToPixels(px_f),
        .key_cp = '?',
        .is_fallback = false,
    };
}

fn glyphAdvancePx(face: *const fw_ttf.Font, gid: u16, scale: f32, bold: bool) u16 {
    const hm = face.glyphHMetrics(gid);
    const raw = @as(f32, @floatFromInt(hm.advance_width)) * scale;
    const rounded: i32 = @intFromFloat(@round(raw));
    const extra: i32 = if (bold and hm.advance_width > 0) 1 else 0;
    const min_adv: i32 = if (hm.advance_width > 0) 1 else 0;
    return @intCast(std.math.clamp(rounded + extra, min_adv, 512));
}

fn codepointAdvancePx(px_h: u8, bold: bool, cp: u21) u16 {
    if (cp >= 0x20 and cp <= 0x7E) {
        const slot = ascii_adv_cache.slotFor(px_h, bold);
        const idx: usize = @intCast(cp - 0x20);
        const cached = slot[idx];
        if (cached != 0) return cached;
        const r = resolveCodepoint(px_h, cp);
        const adv = glyphAdvancePx(r.face, r.gid, r.scale, bold);
        slot[idx] = adv;
        return adv;
    }
    const r = resolveCodepoint(px_h, cp);
    return glyphAdvancePx(r.face, r.gid, r.scale, bold);
}

/// Returns the natural line height in pixels for arbitrary `px_height`.
pub fn lineHeightPx(px_height: u8) u16 {
    return faceMetricsPx(px_height).line_height;
}

/// Returns the ascent (top-of-line to baseline) in pixels for arbitrary `px_height`.
pub fn ascentPx(px_height: u8) u16 {
    return faceMetricsPx(px_height).ascent;
}

/// Returns the natural line height in pixels for `font`.
pub fn lineHeight(font: FontId) u16 {
    return lineHeightPx(faceSpec(font).px_height);
}

/// Returns the ascent (top-of-line to baseline) in pixels for `font`.
pub fn ascent(font: FontId) u16 {
    return ascentPx(faceSpec(font).px_height);
}

/// Measures the exact horizontal advance width in pixels of UTF-8 `text` at `px_height`.
pub fn measureTextPx(px_height: u8, bold: bool, text: []const u8) u16 {
    const px_h = clampPxHeight(px_height);
    const ascii_slot = ascii_adv_cache.slotFor(px_h, bold);
    var it = Utf8CodepointIter{ .text = text };
    var total: u32 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        if (cp >= 0x20 and cp <= 0x7E) {
            const idx: usize = @intCast(cp - 0x20);
            var adv = ascii_slot[idx];
            if (adv == 0) {
                const r = resolveCodepoint(px_h, cp);
                adv = glyphAdvancePx(r.face, r.gid, r.scale, bold);
                ascii_slot[idx] = adv;
            }
            total += adv;
        } else {
            total += codepointAdvancePx(px_h, bold, cp);
        }
    }
    return @intCast(@min(total, std.math.maxInt(u16)));
}

/// Measures the exact horizontal advance width in pixels of UTF-8 `text` up to newline.
pub fn measureText(font: FontId, text: []const u8) u16 {
    const spec = faceSpec(font);
    return measureTextPx(spec.px_height, spec.bold, text);
}

/// Blits a packed 4-bit grayscale glyph bitmap (`2 px/byte`, row-aligned) with
/// pre-clipped bounds and ZERO per-pixel integer division.
fn blitGray4(
    surf: *Surface,
    bits: []const u8,
    width: u8,
    height: u8,
    gx0: i32,
    gy0: i32,
    fg: Color,
    bg: Color,
) void {
    if (width == 0 or height == 0) return;
    const sw: i32 = surf.width();
    const sh: i32 = surf.height();
    if (gx0 >= sw or gy0 >= sh or gx0 + width <= 0 or gy0 + height <= 0) return;

    const stride: usize = (@as(usize, width) + 1) >> 1;
    const rx_start: usize = @intCast(@max(@as(i32, 0), -gx0));
    const ry_start: usize = @intCast(@max(@as(i32, 0), -gy0));
    const rx_end: usize = @intCast(@min(@as(i32, width), sw - gx0));
    const ry_end: usize = @intCast(@min(@as(i32, height), sh - gy0));
    if (rx_start >= rx_end or ry_start >= ry_end) return;

    var ry: usize = ry_start;
    while (ry < ry_end) : (ry += 1) {
        const py: u16 = @intCast(gy0 + @as(i32, @intCast(ry)));
        const row = bits[ry * stride .. ry * stride + stride];
        var rx: usize = rx_start;
        while (rx < rx_end) : (rx += 1) {
            const b = row[rx >> 1];
            const a4: u4 = if ((rx & 1) == 0) @truncate(b >> 4) else @truncate(b & 0x0F);
            if (a4 == 0) continue;
            const px: u16 = @intCast(gx0 + @as(i32, @intCast(rx)));
            if (a4 == 15) {
                surf.setPixelUncheckedDirty(px, py, fg);
            } else {
                const cov: u5 = @intCast(@as(u8, a4) + (if (a4 >= 8) @as(u8, 1) else 0));
                surf.blendPixelCov16(px, py, fg, bg, cov);
            }
        }
    }

    surf.markDirtyLocal(Rect.init(
        @intCast(gx0 + @as(i32, @intCast(rx_start))),
        @intCast(gy0 + @as(i32, @intCast(ry_start))),
        @intCast(rx_end - rx_start),
        @intCast(ry_end - ry_start),
    ));
}

fn blitGray8Band(
    surf: *Surface,
    gray: []const u8,
    width: usize,
    height: usize,
    stride: usize,
    gx0: i32,
    gy0: i32,
    fg: Color,
    bg: Color,
) void {
    if (width == 0 or height == 0) return;
    const sw: i32 = surf.width();
    const sh: i32 = surf.height();
    const w_i32: i32 = @intCast(width);
    const h_i32: i32 = @intCast(height);
    if (gx0 >= sw or gy0 >= sh or gx0 + w_i32 <= 0 or gy0 + h_i32 <= 0) return;

    const rx_start: usize = @intCast(@max(@as(i32, 0), -gx0));
    const ry_start: usize = @intCast(@max(@as(i32, 0), -gy0));
    const rx_end: usize = @intCast(@min(w_i32, sw - gx0));
    const ry_end: usize = @intCast(@min(h_i32, sh - gy0));
    if (rx_start >= rx_end or ry_start >= ry_end) return;

    var ry: usize = ry_start;
    while (ry < ry_end) : (ry += 1) {
        const py: u16 = @intCast(gy0 + @as(i32, @intCast(ry)));
        const row = gray[ry * stride .. ry * stride + width];
        var rx: usize = rx_start;
        while (rx < rx_end) : (rx += 1) {
            const g8 = row[rx];
            if (g8 == 0) continue;
            const a4: u4 = @intCast((@as(u16, g8) * 15 + 128) >> 8);
            if (a4 == 0) continue;
            const px: u16 = @intCast(gx0 + @as(i32, @intCast(rx)));
            if (a4 == 15) {
                surf.setPixelUncheckedDirty(px, py, fg);
            } else {
                const cov: u5 = @intCast(@as(u8, a4) + (if (a4 >= 8) @as(u8, 1) else 0));
                surf.blendPixelCov16(px, py, fg, bg, cov);
            }
        }
    }

    surf.markDirtyLocal(Rect.init(
        @intCast(gx0 + @as(i32, @intCast(rx_start))),
        @intCast(gy0 + @as(i32, @intCast(ry_start))),
        @intCast(rx_end - rx_start),
        @intCast(ry_end - ry_start),
    ));
}

/// Uncached horizontal band rasterizer for large glyphs (`> 64 px`, up to `200 px` em)
/// reusing static `.bss` buffers with zero heap allocation.
fn drawLargeGlyphBanded(
    surf: *Surface,
    r: ResolvedGlyph,
    bold: bool,
    base_ascent: i32,
    pen_x: i32,
    top_y: i32,
    fg: Color,
    bg: Color,
) u16 {
    const adv = glyphAdvancePx(r.face, r.gid, r.scale, bold);
    const bbox = r.face.glyphBitmapBox(r.gid, r.scale, r.scale) catch return adv;
    if (bbox.isEmpty()) return adv;
    const raw_w = bbox.width();
    const raw_h = bbox.height();
    const bold_extra: u32 = if (bold and raw_w > 0) 1 else 0;
    const final_w = raw_w + bold_extra;
    const w_usize: usize = @intCast(raw_w);
    const fw_usize: usize = @intCast(final_w);
    if (fw_usize == 0 or fw_usize > glyph_cache.gray8_buf.len) return adv;

    var scratch = fw_ttf.Scratch.init(&glyph_cache.ttf_scratch);
    const verts = r.face.decodeGlyphOutline(r.gid, &scratch) catch return adv;
    const edges = fw_ttf.flatten.flattenVertices(
        verts,
        r.scale,
        r.scale,
        0.0,
        0.0,
        @floatFromInt(bbox.x0),
        @floatFromInt(bbox.y0),
        0.35,
        &scratch,
    ) catch return adv;

    const max_band_h: u32 = @max(@as(u32, 1), @as(u32, @intCast(glyph_cache.gray8_buf.len / fw_usize)));
    var band_y: u32 = 0;
    while (band_y < raw_h) {
        const cur_h: u32 = @min(max_band_h, raw_h - band_y);
        const h_usize: usize = @intCast(cur_h);
        const gray_slice = glyph_cache.gray8_buf[0 .. fw_usize * h_usize];
        @memset(gray_slice, 0);
        const fmark = scratch.saveFront();
        const bmark = scratch.saveBack();
        const ok = if (fw_ttf.raster.rasterizeGray8(edges, gray_slice, raw_w, cur_h, fw_usize, &scratch)) |_| true else |_| false;
        scratch.restoreFront(fmark);
        scratch.restoreBack(bmark);
        if (ok) {
            if (bold and w_usize > 0) {
                var ry: usize = 0;
                while (ry < h_usize) : (ry += 1) {
                    const row = gray_slice[ry * fw_usize .. ry * fw_usize + fw_usize];
                    row[w_usize] = row[w_usize - 1];
                    var rx: usize = w_usize - 1;
                    while (rx > 0) : (rx -= 1) row[rx] = @max(row[rx], row[rx - 1]);
                }
            }
            blitGray8Band(
                surf,
                gray_slice,
                fw_usize,
                h_usize,
                fw_usize,
                pen_x + bbox.x0,
                top_y + base_ascent + bbox.y0 + @as(i32, @intCast(band_y)),
                fg,
                bg,
            );
        }
        const shift_f: f32 = @floatFromInt(cur_h);
        for (edges) |*e| {
            e.y0 -= shift_f;
            e.y1 -= shift_f;
        }
        band_y += cur_h;
    }
    return adv;
}

fn drawCodepointPx(
    surf: *Surface,
    px_h: u8,
    bold: bool,
    base_ascent: i32,
    pen_x: i32,
    top_y: i32,
    cp: u21,
    fg: Color,
    bg: Color,
) u16 {
    const r = resolveCodepoint(px_h, cp);
    if (px_h > raster_max_dim) {
        return drawLargeGlyphBanded(surf, r, bold, base_ascent, pen_x, top_y, fg, bg);
    }
    const flags: u8 = (@as(u8, @intFromBool(bold))) | (@as(u8, @intFromBool(r.is_fallback)) << 1);
    const key = CacheKey{ .cp = r.key_cp, .px_h = px_h, .flags = flags };

    const entry = glyph_cache.lookup(key) orelse
        glyph_cache.rasterizeAndInsert(key, r.face, r.gid, r.scale, bold) orelse
        return drawLargeGlyphBanded(surf, r, bold, base_ascent, pen_x, top_y, fg, bg);

    if (entry.width > 0 and entry.height > 0) {
        const bits = glyph_cache.pool[entry.pool_off .. entry.pool_off + entry.pool_len];
        blitGray4(
            surf,
            bits,
            entry.width,
            entry.height,
            pen_x + entry.x_off,
            top_y + base_ascent + entry.y_off,
            fg,
            bg,
        );
    }
    return entry.advance;
}

/// Draws single-line 4-bit antialiased text at arbitrary pixel height `px_height`.
pub fn drawTextPx(surf: *Surface, px_height: u8, bold: bool, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    const px_h = clampPxHeight(px_height);
    const base_ascent: i32 = @intCast(faceMetricsPx(px_h).ascent);
    var it = Utf8CodepointIter{ .text = text };
    var px: i32 = x;
    const sw: i32 = surf.width();
    while (it.next()) |cp| {
        if (cp == '\n' or px >= sw) break;
        px += drawCodepointPx(surf, px_h, bold, base_ascent, px, y, cp, fg, bg);
    }
}

/// Draws single-line 4-bit antialiased text at `(x, y)` (top of line box).
pub fn drawText(surf: *Surface, font: FontId, x: i32, y: i32, text: []const u8, fg: Color, bg: Color) void {
    const spec = faceSpec(font);
    drawTextPx(surf, spec.px_height, spec.bold, x, y, text, fg, bg);
}

fn drawTextClippedPx(surf: *Surface, px_height: u8, bold: bool, x: i32, y: i32, max_w: u16, text: []const u8, fg: Color, bg: Color) void {
    if (max_w == 0 or text.len == 0) return;
    const px_h = clampPxHeight(px_height);
    if (measureTextPx(px_h, bold, text) <= max_w) {
        drawTextPx(surf, px_h, bold, x, y, text, fg, bg);
        return;
    }
    const base_ascent: i32 = @intCast(faceMetricsPx(px_h).ascent);
    const ell_w = measureTextPx(px_h, bold, "\xE2\x80\xA6");
    const limit: u16 = if (max_w > ell_w) max_w - ell_w else max_w;
    var it = Utf8CodepointIter{ .text = text };
    var px: i32 = x;
    var used: u16 = 0;
    while (it.next()) |cp| {
        if (cp == '\n') break;
        const adv: u16 = codepointAdvancePx(px_h, bold, cp);
        if (used +| adv > limit) break;
        px += drawCodepointPx(surf, px_h, bold, base_ascent, px, y, cp, fg, bg);
        used = used +| adv;
    }
    if (max_w >= ell_w) drawTextPx(surf, px_h, bold, px, y, "\xE2\x80\xA6", fg, bg);
}

inline fn alignX(r: Rect, content_w: u16, align_h: TextAlign) i32 {
    const cw = @min(content_w, r.w);
    return switch (align_h) {
        .left => r.x,
        .center => r.x +| (r.w -| cw) / 2,
        .right => r.x +| (r.w -| cw),
    };
}

/// Draws single-line AA text at arbitrary pixel height `px_height` aligned inside `rect`.
pub fn drawTextAlignedPx(surf: *Surface, px_height: u8, bold: bool, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    if (rect.isEmpty() or text.len == 0) return;
    const px_h = clampPxHeight(px_height);
    const m = faceMetricsPx(px_h);
    const lh = m.line_height;
    const descent: u16 = m.descent;
    const ty: i32 = if (rect.h > lh) blk: {
        const slack = rect.h - lh;
        const opt_shift: u16 = @min((descent +| 2) / 3, (slack +| 1) / 2);
        break :blk @as(i32, rect.y) + @as(i32, slack / 2) + @as(i32, opt_shift);
    } else rect.y;
    drawTextClippedPx(surf, px_h, bold, alignX(rect, measureTextPx(px_h, bold, text), align_h), ty, rect.w, text, fg, bg);
}

/// Draws single-line AA text aligned inside `rect` (vertically centered with optical
/// ascent/descent compensation so ALL-CAPS pill labels sit dead-center, elided with ellipsis).
pub fn drawTextAligned(surf: *Surface, font: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    const spec = faceSpec(font);
    drawTextAlignedPx(surf, spec.px_height, spec.bold, rect, text, align_h, fg, bg);
}

/// Word-wraps and draws AA text at arbitrary pixel height `px_height` inside `rect`.
/// Returns the number of lines rendered.
pub fn drawTextWrappedPx(surf: *Surface, px_height: u8, bold: bool, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color, line_gap: u16) u16 {
    const px_h = clampPxHeight(px_height);
    const lh = lineHeightPx(px_h);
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
        var last_sp = start;
        var scan = start;
        var fit = start;
        while (scan < text.len and text[scan] != '\n') {
            const nxt = @min(scan + (std.unicode.utf8ByteSequenceLength(text[scan]) catch 1), text.len);
            if (measureTextPx(px_h, bold, text[start..nxt]) > rect.w) break;
            fit = nxt;
            if (text[scan] == ' ') last_sp = scan;
            scan = nxt;
        }
        var end = if (scan < text.len and text[scan] != '\n' and last_sp > start) last_sp else @max(fit, @min(start + (std.unicode.utf8ByteSequenceLength(text[start]) catch 1), text.len));
        const next_pos = if (scan < text.len and text[scan] == '\n') scan + 1 else if (scan < text.len and last_sp > start) last_sp + 1 else end;
        while (end > start and text[end - 1] == ' ') : (end -= 1) {}
        var rem = next_pos;
        while (rem < text.len and (text[rem] == ' ' or text[rem] == '\n')) : (rem += 1) {}
        if (cur_y +| step +| lh > rect.y +| rect.h and rem < text.len) {
            drawTextClippedPx(surf, px_h, bold, rect.x, cur_y, rect.w, text[start..text.len], fg, bg);
            return lines + 1;
        }
        const slice = text[start..end];
        drawTextPx(surf, px_h, bold, alignX(rect, measureTextPx(px_h, bold, slice), align_h), cur_y, slice, fg, bg);
        lines += 1;
        cur_y = cur_y +| step;
        pos = next_pos;
    }
    return lines;
}

/// Word-wraps and draws AA text inside `rect`, eliding vertical overflow with ellipsis.
/// Returns the number of lines rendered.
pub fn drawTextWrapped(surf: *Surface, font: FontId, rect: Rect, text: []const u8, align_h: TextAlign, fg: Color, bg: Color, line_gap: u16) u16 {
    const spec = faceSpec(font);
    return drawTextWrappedPx(surf, spec.px_height, spec.bold, rect, text, align_h, fg, bg, line_gap);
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

        // Real em-dash and en-dash are strictly wider than ASCII hyphen.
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

    // Individual diacritic check: 'e' with acute (U+00E9) renders distinct pixels from 'e'.
    var fb_e: [(48 * 48) / 2]u8 = undefined;
    var fb_ea: [(48 * 48) / 2]u8 = undefined;
    var se = Surface.init(48, 48, &fb_e, .gray4);
    var sea = Surface.init(48, 48, &fb_ea, .gray4);
    se.clear(Color.white);
    sea.clear(Color.white);
    drawText(&se, .serif_28, 8, 8, "e", Color.black, Color.white);
    drawText(&sea, .serif_28, 8, 8, "\xC3\xA9", Color.black, Color.white);
    try std.testing.expect(se.crc32() != sea.crc32());

    // Sharp-s (U+00DF) and Pound (U+00A3) are distinct from '?'.
    var fb_q: [(48 * 48) / 2]u8 = undefined;
    var fb_ss: [(48 * 48) / 2]u8 = undefined;
    var fb_gbp: [(48 * 48) / 2]u8 = undefined;
    var sq = Surface.init(48, 48, &fb_q, .gray4);
    var sss = Surface.init(48, 48, &fb_ss, .gray4);
    var sgbp = Surface.init(48, 48, &fb_gbp, .gray4);
    sq.clear(Color.white);
    sss.clear(Color.white);
    sgbp.clear(Color.white);
    drawText(&sq, .sans_24, 8, 8, "?", Color.black, Color.white);
    drawText(&sss, .sans_24, 8, 8, "\xC3\x9F", Color.black, Color.white);
    drawText(&sgbp, .sans_24, 8, 8, "\xC2\xA3", Color.black, Color.white);
    try std.testing.expect(sss.crc32() != sq.crc32());
    try std.testing.expect(sgbp.crc32() != sq.crc32());
}

test "font transparently falls back to attached TTF FallbackFont for CJK and reverts when detached" {
    detachFallbackFont();
    defer detachFallbackFont();

    // U+65E5 U+672C (Nihon) + U+3042 (Hiragana a)
    const jp = "\xE6\x97\xA5\xE6\x9C\xAC\xE3\x81\x82";
    const q3 = "???";

    // Without fallback TTF mounted, measurement and pixels match '???'.
    try std.testing.expectEqual(measureText(.serif_24, q3), measureText(.serif_24, jp));
    var fb_no: [(160 * 48) / 2]u8 = undefined;
    var fb_q: [(160 * 48) / 2]u8 = undefined;
    var s_no = Surface.init(160, 48, &fb_no, .gray4);
    var s_q = Surface.init(160, 48, &fb_q, .gray4);
    s_no.clear(Color.white);
    s_q.clear(Color.white);
    drawText(&s_no, .serif_24, 6, 8, jp, Color.black, Color.white);
    drawText(&s_q, .serif_24, 6, 8, q3, Color.black, Color.white);
    try std.testing.expectEqual(s_q.crc32(), s_no.crc32());

    // Mount synthetic TrueType fallback font containing U+3042, U+65E5, U+672C.
    const cps = [_]u16{ 0x3042, 0x65E5, 0x672C };
    var ttf_buf: [2048]u8 = undefined;
    const ttf_bytes = ttf_fallback.buildSyntheticTestTtf(&ttf_buf, &cps, 900);
    var fallback = ttf_fallback.FallbackFont.init();
    try fallback.mountBytes(ttf_bytes);
    attachFallbackFont(&fallback);
    try std.testing.expect(attachedFallbackFont() != null);

    // Measure scales dynamically with FontId (serif_24 -> 28px * 0.9 = 25px * 3 = 75px; serif_34 larger).
    const w24 = measureText(.serif_24, jp);
    const w34 = measureText(.serif_34, jp);
    try std.testing.expect(w24 > measureText(.serif_24, q3));
    try std.testing.expect(w34 > w24);

    var fb_yes: [(160 * 48) / 2]u8 = undefined;
    var s_yes = Surface.init(160, 48, &fb_yes, .gray4);
    s_yes.clear(Color.white);
    const crc_blank = s_yes.crc32();
    drawText(&s_yes, .serif_24, 6, 8, jp, Color.black, Color.white);
    try std.testing.expect(s_yes.crc32() != crc_blank);
    try std.testing.expect(s_yes.crc32() != s_q.crc32());
    try std.testing.expectEqual(@as(u32, 0), s_yes.oob_writes);

    // Second render hits the unified LRU glyph cache with zero extra misses.
    const misses_before = glyphCacheStats().misses;
    drawText(&s_yes, .serif_24, 6, 8, jp, Color.black, Color.white);
    try std.testing.expectEqual(misses_before, glyphCacheStats().misses);
    try std.testing.expect(glyphCacheStats().hits >= 3);

    // Detach cleanly restores '?' fallback.
    detachFallbackFont();
    try std.testing.expect(attachedFallbackFont() == null);
    try std.testing.expectEqual(measureText(.serif_24, q3), measureText(.serif_24, jp));
}

test "font supports arbitrary pixel heights, faux-bold, and bounded LRU cache compaction" {
    resetGlyphCache();

    // Arbitrary sizes scale monotonically.
    const w14 = measureTextPx(14, false, "Typography 123");
    const w26 = measureTextPx(26, false, "Typography 123");
    const w44 = measureTextPx(44, false, "Typography 123");
    try std.testing.expect(w14 > 0 and w14 < w26 and w26 < w44);
    try std.testing.expect(lineHeightPx(14) < lineHeightPx(26));
    try std.testing.expect(lineHeightPx(26) < lineHeightPx(44));

    // Bold face is strictly wider than regular at identical size.
    try std.testing.expect(measureText(.sans_34_bold, "HEADING") > measureText(.serif_34, "HEADING"));

    var fb: [(320 * 80) / 2]u8 = undefined;
    var surf = Surface.init(320, 80, &fb, .gray4);
    surf.clear(Color.white);
    drawTextPx(&surf, 44, false, 4, 4, "Custom 44px", Color.black, Color.white);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    // Drive > cache_max_entries unique glyphs to verify LRU eviction + in-place compaction.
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

    // Re-rendering after compaction still produces valid deterministic output.
    var fb_a: [(200 * 48) / 2]u8 = undefined;
    var fb_b: [(200 * 48) / 2]u8 = undefined;
    var sa = Surface.init(200, 48, &fb_a, .gray4);
    var sb = Surface.init(200, 48, &fb_b, .gray4);
    sa.clear(Color.white);
    sb.clear(Color.white);
    drawText(&sa, .serif_24, 4, 4, "Cache check!", Color.black, Color.white);
    resetGlyphCache();
    drawText(&sb, .serif_24, 4, 4, "Cache check!", Color.black, Color.white);
    try std.testing.expectEqual(sa.crc32(), sb.crc32());
}

test "copyUtf8Trunc handles >255-byte buffers without u8 overflow and respects UTF-8 boundaries" {
    var src: [320]u8 = @splat('a');
    var dst: [320]u8 = @splat(0);

    // Empty inputs and short ASCII copy.
    try std.testing.expectEqual(@as(u8, 0), copyUtf8Trunc(dst[0..0], src[0..10]));
    try std.testing.expectEqual(@as(u8, 0), copyUtf8Trunc(&dst, ""));
    try std.testing.expectEqual(@as(u8, 5), copyUtf8Trunc(dst[0..5], "hello world"));
    try std.testing.expectEqualStrings("hello", dst[0..5]);

    // >255-byte buffer caps at 255 instead of trapping on @intCast(u8).
    try std.testing.expectEqual(@as(u8, 255), copyUtf8Trunc(&dst, &src));
    try std.testing.expectEqualStrings(src[0..255], dst[0..255]);

    // Full-width copyUtf8TruncUsize preserves >255 bytes cleanly.
    try std.testing.expectEqual(@as(usize, 320), copyUtf8TruncUsize(&dst, &src));
    try std.testing.expectEqualStrings(&src, &dst);

    // 2-byte UTF-8 sequence (U+00E9) straddling byte 255 truncates to 254.
    @memset(&src, 'b');
    src[254] = 0xC3;
    src[255] = 0xA9;
    try std.testing.expectEqual(@as(u8, 254), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..254]));
    try std.testing.expectEqual(@as(usize, 320), copyUtf8TruncUsize(&dst, &src));

    // 3-byte UTF-8 sequence (U+20AC) straddling byte 255 truncates to 253.
    @memset(&src, 'c');
    src[253] = 0xE2;
    src[254] = 0x82;
    src[255] = 0xAC;
    try std.testing.expectEqual(@as(u8, 253), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..253]));

    // 4-byte UTF-8 sequence (U+1F600) straddling byte 255 truncates to 252.
    @memset(&src, 'd');
    src[252] = 0xF0;
    src[253] = 0x9F;
    src[254] = 0x98;
    src[255] = 0x80;
    try std.testing.expectEqual(@as(u8, 252), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..252]));

    // Exact multi-byte completion ending at byte 255 keeps all 255 bytes.
    @memset(&src, 'e');
    src[252] = 0xE2;
    src[253] = 0x82;
    src[254] = 0xAC;
    try std.testing.expectEqual(@as(u8, 255), copyUtf8Trunc(&dst, &src));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dst[0..255]));
}

test "font lifts max_px_height to 200px with banded large-glyph rasterizer and DPI conversion" {
    resetGlyphCache();
    try std.testing.expectEqual(@as(u8, 200), max_px_height);
    try std.testing.expectEqual(@as(u8, 150), ptToPxHeight(36, 300));
    try std.testing.expectEqual(@as(u8, 200), ptToPxHeight(48, 300));
    try std.testing.expectEqual(@as(u8, 200), ptToPxHeight(60, 300));
    try std.testing.expectEqual(@as(u8, 36), ptToPxHeight(36, 72));

    // Monotonic widths and line heights up to 200 px (36-48 pt at 300 PPI).
    const w30 = measureTextPx(30, false, "Ag");
    const w100 = measureTextPx(100, false, "Ag");
    const w150 = measureTextPx(150, false, "Ag");
    const w200 = measureTextPx(200, false, "Ag");
    try std.testing.expect(w30 < w100 and w100 < w150 and w150 < w200);
    try std.testing.expect(lineHeightPx(100) < lineHeightPx(150));
    try std.testing.expect(lineHeightPx(150) < lineHeightPx(200));

    // Banded rasterizer draws real antialiased pixels at 180 px without OOB or cache bloat.
    var fb: [(320 * 280) / 2]u8 = undefined;
    var surf = Surface.init(320, 280, &fb, .gray4);
    surf.clear(Color.white);
    const before_entries = glyphCacheStats().entry_count;
    drawTextPx(&surf, 180, false, 8, 8, "Ag", Color.black, Color.white);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expectEqual(before_entries, glyphCacheStats().entry_count);

    var dark_px: usize = 0;
    var aa_px: usize = 0;
    var min_y: u16 = 280;
    var max_y: u16 = 0;
    for (0..280) |yy| {
        const y: u16 = @intCast(yy);
        for (0..320) |xx| {
            const g4 = surf.getPixel(@intCast(xx), y).toGray4();
            if (g4 < 15) {
                dark_px += 1;
                if (y < min_y) min_y = y;
                if (y > max_y) max_y = y;
                if (g4 > 0) aa_px += 1;
            }
        }
    }
    try std.testing.expect(dark_px > 500);
    try std.testing.expect(aa_px > 40);
    // True glyph vertical span at 180 px must far exceed the legacy 30 px / 64 px ceiling.
    try std.testing.expect(max_y - min_y > 100);
}
