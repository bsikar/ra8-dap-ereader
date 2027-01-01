//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding LRU glyph cache for `ui_gfx/font.zig`.
//! Supports both a compact static `.bss` default backing (24 KiB / 192 entries)
//! and an optional caller-bound SDRAM backing (256-512 KiB / 1024+ entries)
//! with power-of-two open-addressing hash lookup and O(N) batch-age LRU eviction.

const std = @import("std");
const builtin = @import("builtin");
const fw_ttf = @import("fw_ttf");
const surface = @import("surface.zig");

pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;

/// Default bounded static LRU cache parameters (zero heap, lives in `.bss`).
/// On freestanding, `hw_wavec_hooks` binds the 320 KiB SDRAM cache at boot, so
/// the static `.bss` fallback stays tiny to preserve `SRAM_CPU0` headroom.
pub const cache_pool_bytes: usize = if (builtin.os.tag == .freestanding) 2 * 1024 else 24 * 1024;
pub const cache_max_entries: usize = if (builtin.os.tag == .freestanding) 32 else 192;
pub const default_hash_buckets: usize = if (builtin.os.tag == .freestanding) 64 else 256;

/// SDRAM-backed CJK cache parameters (`RA8FW-2433` / `RA8FW-2551`).
pub const sdram_max_entries: usize = 1024;
pub const sdram_hash_buckets: usize = 2048;
pub const sdram_recommended_bytes: usize = 320 * 1024;

pub const ttf_scratch_bytes: usize = 24 * 1024;
pub const raster_max_dim: usize = 64;
const empty_bucket: u16 = 0;

pub const CacheStats = struct {
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    compactions: u32 = 0,
    pool_used: usize = 0,
    entry_count: usize = 0,
    pool_capacity: usize = cache_pool_bytes,
    entry_capacity: usize = cache_max_entries,
    sdram_backed: bool = false,
};

/// Cache lookup key packing `bold` (bit 0), 3-bit `family_id` (bits 1..3),
/// and 4-bit `source_slot` (bits 4..7) into a single `flags` byte.
pub const CacheKey = struct {
    cp: u21,
    px_h: u8,
    flags: u8,

    pub inline fn makeFlags(bold: bool, family_id: u3, source_slot: u4) u8 {
        return @as(u8, @intFromBool(bold)) |
            (@as(u8, family_id) << 1) |
            (@as(u8, source_slot) << 4);
    }

    pub inline fn isBold(flags: u8) bool {
        return (flags & 0x01) != 0;
    }

    pub inline fn familyId(flags: u8) u3 {
        return @truncate((flags >> 1) & 0x07);
    }

    pub inline fn sourceSlot(flags: u8) u4 {
        return @truncate((flags >> 4) & 0x0F);
    }
};

pub const CacheEntry = struct {
    cp: u21 = 0,
    px_h: u8 = 0,
    flags: u8 = 0,
    width: u8 = 0,
    height: u8 = 0,
    x_off: i16 = 0,
    y_off: i16 = 0,
    advance: u16 = 0,
    pool_len: u16 = 0,
    pool_off: u32 = 0,
    last_used: u32 = 0,
};

pub const GlyphCache = struct {
    static_pool: [cache_pool_bytes]u8 = @splat(0),
    static_entries: [cache_max_entries]CacheEntry = @splat(.{}),
    static_hash: [default_hash_buckets]u16 = @splat(empty_bucket),
    ttf_scratch: [ttf_scratch_bytes]u8 = @splat(0),
    gray8_buf: [raster_max_dim * raster_max_dim]u8 = @splat(0),

    sdram_pool: ?[]u8 = null,
    sdram_entries: ?[]CacheEntry = null,
    sdram_hash: ?[]u16 = null,

    pool_used: usize = 0,
    entry_count: usize = 0,
    clock: u32 = 0,
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    compactions: u32 = 0,

    pub fn isSdramBacked(self: *const GlyphCache) bool {
        return self.sdram_pool != null and self.sdram_entries != null and self.sdram_hash != null;
    }

    pub fn activePool(self: *GlyphCache) []u8 {
        return self.sdram_pool orelse &self.static_pool;
    }

    pub fn activePoolConst(self: *const GlyphCache) []const u8 {
        return self.sdram_pool orelse &self.static_pool;
    }

    pub fn activeEntries(self: *GlyphCache) []CacheEntry {
        return self.sdram_entries orelse &self.static_entries;
    }

    pub fn activeHash(self: *GlyphCache) []u16 {
        return self.sdram_hash orelse &self.static_hash;
    }

    pub fn capacityEntries(self: *const GlyphCache) usize {
        return if (self.sdram_entries) |e| e.len else cache_max_entries;
    }

    pub fn capacityPoolBytes(self: *const GlyphCache) usize {
        return if (self.sdram_pool) |p| p.len else cache_pool_bytes;
    }

    /// Binds an external SDRAM byte buffer (recommended `>= 320 KiB`) to hold
    /// `1024` hash-indexed glyph entries + a large packed-gray4 bitmap pool.
    /// Returns `false` if `buf` is too small to beat the static cache.
    pub fn bindSdram(self: *GlyphCache, buf: []u8) bool {
        const entry_align = @alignOf(CacheEntry);
        const hash_align = @alignOf(u16);

        const base_addr = @intFromPtr(buf.ptr);
        const aligned_entries_addr = std.mem.alignForward(usize, base_addr, entry_align);
        const entries_off = aligned_entries_addr - base_addr;
        const entries_bytes = sdram_max_entries * @sizeOf(CacheEntry);

        const after_entries_addr = aligned_entries_addr + entries_bytes;
        const aligned_hash_addr = std.mem.alignForward(usize, after_entries_addr, hash_align);
        const hash_off = aligned_hash_addr - base_addr;
        const hash_bytes = sdram_hash_buckets * @sizeOf(u16);
        const pool_off = hash_off + hash_bytes;

        if (entries_off > buf.len or pool_off >= buf.len) return false;
        const pool_len = buf.len - pool_off;
        if (pool_len < cache_pool_bytes) return false;

        const entries_ptr: [*]CacheEntry = @ptrFromInt(aligned_entries_addr);
        const hash_ptr: [*]u16 = @ptrFromInt(aligned_hash_addr);
        self.sdram_entries = entries_ptr[0..sdram_max_entries];
        self.sdram_hash = hash_ptr[0..sdram_hash_buckets];
        self.sdram_pool = buf[pool_off..buf.len];
        self.reset();
        return true;
    }

    pub fn unbindSdram(self: *GlyphCache) void {
        self.sdram_pool = null;
        self.sdram_entries = null;
        self.sdram_hash = null;
        self.reset();
    }

    pub fn reset(self: *GlyphCache) void {
        @memset(self.activeHash(), empty_bucket);
        self.pool_used = 0;
        self.entry_count = 0;
        self.clock = 0;
        self.hits = 0;
        self.misses = 0;
        self.evictions = 0;
        self.compactions = 0;
    }

    pub fn stats(self: *const GlyphCache) CacheStats {
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
            .compactions = self.compactions,
            .pool_used = self.pool_used,
            .entry_count = self.entry_count,
            .pool_capacity = self.capacityPoolBytes(),
            .entry_capacity = self.capacityEntries(),
            .sdram_backed = self.isSdramBacked(),
        };
    }

    inline fn hashKey(key: CacheKey, mask: usize) usize {
        var h: u32 = @as(u32, key.cp) *% 2654435761;
        h ^= (@as(u32, key.px_h) << 8) | @as(u32, key.flags);
        h ^= h >> 16;
        return @intCast(@as(usize, h) & mask);
    }

    pub fn lookup(self: *GlyphCache, key: CacheKey) ?*const CacheEntry {
        if (self.entry_count == 0) return null;
        const hash_tbl = self.activeHash();
        const entries = self.activeEntries();
        const mask = hash_tbl.len - 1;
        var idx = hashKey(key, mask);
        var probes: usize = 0;
        while (probes < hash_tbl.len) : (probes += 1) {
            const raw_slot = hash_tbl[idx];
            if (raw_slot == empty_bucket) return null;
            const e = &entries[raw_slot - 1];
            if (e.cp == key.cp and e.px_h == key.px_h and e.flags == key.flags) {
                self.clock +%= 1;
                if (self.clock == 0) self.clock = 1;
                e.last_used = self.clock;
                self.hits += 1;
                return e;
            }
            idx = (idx + 1) & mask;
        }
        return null;
    }

    fn insertHash(self: *GlyphCache, key: CacheKey, slot: u16) void {
        const hash_tbl = self.activeHash();
        const mask = hash_tbl.len - 1;
        var idx = hashKey(key, mask);
        var probes: usize = 0;
        while (probes < hash_tbl.len) : (probes += 1) {
            if (hash_tbl[idx] == empty_bucket) {
                hash_tbl[idx] = slot + 1;
                return;
            }
            idx = (idx + 1) & mask;
        }
    }

    fn rebuildHash(self: *GlyphCache) void {
        const hash_tbl = self.activeHash();
        const entries = self.activeEntries();
        @memset(hash_tbl, empty_bucket);
        for (0..self.entry_count) |i| {
            const e = &entries[i];
            self.insertHash(.{ .cp = e.cp, .px_h = e.px_h, .flags = e.flags }, @intCast(i));
        }
    }

    /// O(N) age-threshold LRU eviction + single-pass in-place pool compaction.
    /// Avoids O(N^2) per-victim scans when running with 1024+ SDRAM entries.
    pub fn ensureSpace(self: *GlyphCache, need_bytes: usize) bool {
        const pool = self.activePool();
        const entries = self.activeEntries();
        const max_entries = entries.len;
        const pool_cap = pool.len;

        if (need_bytes > pool_cap) return false;
        if (self.entry_count < max_entries and self.pool_used + need_bytes <= pool_cap) {
            return true;
        }

        const target_free = @max(need_bytes, pool_cap / 4);
        const target_entries = max_entries - @max(@as(usize, 1), max_entries / 4);

        // Compute min/max timestamp across active entries in O(N).
        var min_ts: u32 = std.math.maxInt(u32);
        var max_ts: u32 = 0;
        for (0..self.entry_count) |i| {
            const ts = entries[i].last_used;
            if (ts < min_ts) min_ts = ts;
            if (ts > max_ts) max_ts = ts;
        }

        // Choose an age cutoff (quarter span -> half -> full) that frees enough slots & bytes in O(N).
        const span: u32 = max_ts -| min_ts;
        const cutoffs = [_]u32{
            min_ts +| (span / 4),
            min_ts +| (span / 2),
            min_ts +| ((span * 3) / 4),
            max_ts,
        };

        var chosen_cutoff: u32 = max_ts;
        for (cutoffs) |cut| {
            var rem_entries: usize = 0;
            var rem_bytes: usize = 0;
            for (0..self.entry_count) |i| {
                if (entries[i].last_used > cut) {
                    rem_entries += 1;
                    rem_bytes += entries[i].pool_len;
                }
            }
            if (rem_entries <= target_entries and (pool_cap - rem_bytes) >= target_free) {
                chosen_cutoff = cut;
                break;
            }
        }

        // Single-pass compaction preserving ascending pool_off order.
        var dst_idx: usize = 0;
        var dst_off: usize = 0;
        for (0..self.entry_count) |i| {
            var e = entries[i];
            const evict = (e.last_used <= chosen_cutoff) and
                (dst_idx >= target_entries or (pool_cap - dst_off) < target_free or e.last_used <= cutoffs[0]);
            if (evict) {
                self.evictions += 1;
                continue;
            }
            if (e.pool_len > 0 and dst_off != e.pool_off) {
                const src_off: usize = e.pool_off;
                std.mem.copyForwards(
                    u8,
                    pool[dst_off .. dst_off + e.pool_len],
                    pool[src_off .. src_off + e.pool_len],
                );
            }
            e.pool_off = @intCast(dst_off);
            dst_off += e.pool_len;
            entries[dst_idx] = e;
            dst_idx += 1;
        }

        // Fallback guarantee if all timestamps were identical.
        if (dst_idx >= max_entries or dst_off + need_bytes > pool_cap) {
            const drop_n = @min(dst_idx, @max(@as(usize, 1), dst_idx / 2));
            var ndst: usize = 0;
            var noff: usize = 0;
            for (drop_n..dst_idx) |i| {
                var e = entries[i];
                if (e.pool_len > 0 and noff != e.pool_off) {
                    const src_off: usize = e.pool_off;
                    std.mem.copyForwards(
                        u8,
                        pool[noff .. noff + e.pool_len],
                        pool[src_off .. src_off + e.pool_len],
                    );
                }
                e.pool_off = @intCast(noff);
                noff += e.pool_len;
                entries[ndst] = e;
                ndst += 1;
            }
            self.evictions += @intCast(drop_n);
            dst_idx = ndst;
            dst_off = noff;
        }

        self.entry_count = dst_idx;
        self.pool_used = dst_off;
        self.compactions += 1;
        self.rebuildHash();
        return self.entry_count < max_entries and self.pool_used + need_bytes <= pool_cap;
    }

    /// Inserts a pre-rasterized `gray8` bitmap (`out_w * out_h` tightly packed in
    /// `self.gray8_buf[0 .. out_w * out_h]`) as packed 4-bit grayscale into the cache.
    pub fn insertGray8Buffer(
        self: *GlyphCache,
        key: CacheKey,
        out_w: u8,
        out_h: u8,
        out_x: i16,
        out_y: i16,
        advance: u16,
    ) ?*const CacheEntry {
        const fw_usize: usize = out_w;
        const h_usize: usize = out_h;
        const stride: usize = (fw_usize + 1) >> 1;
        const need_bytes: usize = stride * h_usize;

        if (!self.ensureSpace(need_bytes)) return null;

        const pool = self.activePool();
        const pool_off: u32 = @intCast(self.pool_used);
        if (need_bytes > 0) {
            const dst = pool[self.pool_used .. self.pool_used + need_bytes];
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
        const entries = self.activeEntries();
        const slot_idx: usize = self.entry_count;
        entries[slot_idx] = .{
            .cp = key.cp,
            .px_h = key.px_h,
            .flags = key.flags,
            .width = out_w,
            .height = out_h,
            .x_off = out_x,
            .y_off = out_y,
            .advance = advance,
            .pool_off = pool_off,
            .pool_len = @intCast(need_bytes),
            .last_used = self.clock,
        };
        self.entry_count += 1;
        self.insertHash(key, @intCast(slot_idx));
        return &entries[slot_idx];
    }

    pub fn rasterizeCombiningIntoCache(self: *GlyphCache, key: CacheKey, cp: u21, px_h: u8) ?*const CacheEntry {
        const mw: usize = @max(@as(usize, px_h) / 4, 4);
        const mh: usize = @max(@as(usize, px_h) / 6, 3);
        if (mw > raster_max_dim or mh > raster_max_dim) return null;
        const g = self.gray8_buf[0 .. mw * mh];
        @memset(g, 0);
        if (cp == 0x0300) {
            for (0..mh) |ry| g[ry * mw + @min(ry, mw - 1)] = 255;
        } else if (cp == 0x0301 or cp == 0x064E) {
            for (0..mh) |ry| g[ry * mw + (mw - 1 - @min(ry, mw - 1))] = 255;
        } else if (cp == 0x0308) {
            g[(mh / 2) * mw] = 255;
            g[(mh / 2) * mw + (mw - 1)] = 255;
        } else {
            const mid = mh / 2;
            for (0..mw) |rx| g[mid * mw + rx] = 255;
        }
        const y_above: i16 = if (cp == 0x0650 or cp == 0x0323)
            @as(i16, @intCast(@max(@as(usize, px_h) / 8, 2)))
        else
            -@as(i16, @intCast((@as(usize, px_h) * 4) / 5));
        return self.insertGray8Buffer(key, @intCast(mw), @intCast(mh), 0, y_above, 0);
    }

    pub fn rasterizeTtfIntoCache(
        self: *GlyphCache,
        key: CacheKey,
        face: *const fw_ttf.Font,
        gid: u16,
        scale_x: f32,
        scale_y: f32,
        bold: bool,
        adv: u16,
        center_mono: bool,
        post_fn: *const fn ([]u8, usize, usize) void,
    ) ?*const CacheEntry {
        const bbox = face.glyphBitmapBox(gid, scale_x, scale_y) catch
            fw_ttf.BitmapBox{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        var out_w: u8 = 0;
        var out_h: u8 = 0;
        var out_x: i16 = 0;
        var out_y: i16 = 0;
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
            if (face.makeGlyphBitmap(gid, scale_x, scale_y, gray_slice, raw_w, raw_h, fw_usize, &scratch)) |_| {
                if (bold and w_usize > 0) {
                    var ry: usize = 0;
                    while (ry < h_usize) : (ry += 1) {
                        const row = gray_slice[ry * fw_usize .. ry * fw_usize + fw_usize];
                        row[w_usize] = row[w_usize - 1];
                        var rx: usize = w_usize - 1;
                        while (rx > 0) : (rx -= 1) row[rx] = @max(row[rx], row[rx - 1]);
                    }
                }
                post_fn(gray_slice, fw_usize, h_usize);
                out_w = @intCast(final_w);
                out_h = @intCast(raw_h);
                out_x = @intCast(std.math.clamp(bbox.x0, -32768, 32767));
                out_y = @intCast(std.math.clamp(bbox.y0, -32768, 32767));
                if (center_mono and adv > out_w) {
                    out_x = @intCast(@divTrunc(@as(i32, adv) - @as(i32, out_w), 2));
                }
            } else |_| {}
        }
        return self.insertGray8Buffer(key, out_w, out_h, out_x, out_y, adv);
    }

    pub fn bitmapSlice(self: *const GlyphCache, entry: *const CacheEntry) []const u8 {
        const pool = self.activePoolConst();
        const off: usize = entry.pool_off;
        return pool[off .. off + entry.pool_len];
    }

    /// Blits a packed 4-bit grayscale glyph bitmap (`2 px/byte`, row-aligned) with
    /// pre-clipped bounds and zero per-pixel integer division.
    pub fn blitGray4(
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

    pub fn blitGray8Band(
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

    /// Uncached horizontal band rasterizer for large glyphs (`> 64 px`, up to `200 px`).
    pub fn drawLargeTtfBanded(
        self: *GlyphCache,
        surf: *Surface,
        face: *const fw_ttf.Font,
        gid: u16,
        scale_x: f32,
        scale_y: f32,
        bold: bool,
        base_ascent: i32,
        pen_x: i32,
        top_y: i32,
        fg: Color,
        bg: Color,
    ) void {
        const bbox = face.glyphBitmapBox(gid, scale_x, scale_y) catch return;
        if (bbox.isEmpty()) return;
        const raw_w = bbox.width();
        const raw_h = bbox.height();
        const bold_extra: u32 = if (bold and raw_w > 0) 1 else 0;
        const final_w = raw_w + bold_extra;
        const w_usize: usize = @intCast(raw_w);
        const fw_usize: usize = @intCast(final_w);
        if (fw_usize == 0 or fw_usize > self.gray8_buf.len) return;

        var scratch = fw_ttf.Scratch.init(&self.ttf_scratch);
        const verts = face.decodeGlyphOutline(gid, &scratch) catch return;
        const edges = fw_ttf.flatten.flattenVertices(
            verts,
            scale_x,
            scale_y,
            0.0,
            0.0,
            @floatFromInt(bbox.x0),
            @floatFromInt(bbox.y0),
            0.35,
            &scratch,
        ) catch return;

        const max_band_h: u32 = @max(@as(u32, 1), @as(u32, @intCast(self.gray8_buf.len / fw_usize)));
        var band_y: u32 = 0;
        while (band_y < raw_h) {
            const cur_h: u32 = @min(max_band_h, raw_h - band_y);
            const h_usize: usize = @intCast(cur_h);
            const gray_slice = self.gray8_buf[0 .. fw_usize * h_usize];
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
    }
};

pub const ascii_adv_slots: usize = 12;
pub const ascii_adv_count: usize = 0x7E - 0x20 + 1;

const AsciiAdvSlot = struct {
    valid: bool = false,
    px_h: u8 = 0,
    bold: bool = false,
    family_id: u3 = 0,
    adv: [ascii_adv_count]u16 = @splat(0),
};

pub const AsciiAdvCache = struct {
    slots: [ascii_adv_slots]AsciiAdvSlot = @splat(.{}),
    next_evict: u8 = 0,

    pub fn reset(self: *AsciiAdvCache) void {
        @memset(&self.slots, .{});
        self.next_evict = 0;
    }

    pub fn slotFor(self: *AsciiAdvCache, px_h: u8, bold: bool, family_id: u3) *[ascii_adv_count]u16 {
        for (&self.slots) |*s| {
            if (s.valid and s.px_h == px_h and s.bold == bold and s.family_id == family_id) return &s.adv;
        }
        for (&self.slots) |*s| {
            if (!s.valid) {
                s.* = .{ .valid = true, .px_h = px_h, .bold = bold, .family_id = family_id };
                return &s.adv;
            }
        }
        const idx: usize = self.next_evict % ascii_adv_slots;
        self.next_evict = @intCast((idx + 1) % ascii_adv_slots);
        self.slots[idx] = .{ .valid = true, .px_h = px_h, .bold = bold, .family_id = family_id };
        return &self.slots[idx].adv;
    }
};

test "GlyphCache supports SDRAM-backed 1024-entry capacity and O(N) LRU compaction" {
    var cache = try std.testing.allocator.create(GlyphCache);
    defer std.testing.allocator.destroy(cache);
    cache.* = .{};

    try std.testing.expect(!cache.isSdramBacked());
    try std.testing.expectEqual(cache_max_entries, cache.capacityEntries());

    const sdram = try std.testing.allocator.alloc(u8, sdram_recommended_bytes);
    defer std.testing.allocator.free(sdram);
    @memset(sdram, 0);

    try std.testing.expect(cache.bindSdram(sdram));
    try std.testing.expect(cache.isSdramBacked());
    try std.testing.expectEqual(sdram_max_entries, cache.capacityEntries());
    try std.testing.expect(cache.capacityPoolBytes() >= 256 * 1024);

    // Insert 1100 unique CJK codepoints at 24px -> fits 1024, then compacts cleanly without thrashing.
    var i: u21 = 0;
    while (i < 1100) : (i += 1) {
        const key = CacheKey{
            .cp = 0x4E00 + i,
            .px_h = 24,
            .flags = CacheKey.makeFlags(false, 4, 1),
        };
        @memset(cache.gray8_buf[0 .. 16 * 16], 0xAA);
        const inserted = cache.insertGray8Buffer(key, 16, 16, 1, -18, 24);
        try std.testing.expect(inserted != null);
    }

    const st = cache.stats();
    try std.testing.expect(st.sdram_backed);
    try std.testing.expect(st.entry_count <= sdram_max_entries);
    try std.testing.expect(st.entry_count >= 500);
    try std.testing.expect(st.evictions > 0);
    try std.testing.expect(st.compactions >= 1);

    // Recent entry hits with O(1) hash lookup.
    const recent_key = CacheKey{
        .cp = 0x4E00 + 1099,
        .px_h = 24,
        .flags = CacheKey.makeFlags(false, 4, 1),
    };
    const hit = cache.lookup(recent_key) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 24), hit.advance);
    try std.testing.expectEqual(@as(u8, 16), hit.width);
    try std.testing.expect(cache.bitmapSlice(hit).len == 128);

    // Unbind returns cleanly to static cache.
    cache.unbindSdram();
    try std.testing.expect(!cache.isSdramBacked());
    try std.testing.expectEqual(cache_max_entries, cache.capacityEntries());
}

test "CacheKey flags pack bold, 3-bit family_id, and 4-bit source_slot losslessly" {
    for (0..8) |fam| {
        for (0..16) |slot| {
            for ([_]bool{ false, true }) |bold| {
                const f = CacheKey.makeFlags(bold, @intCast(fam), @intCast(slot));
                try std.testing.expectEqual(bold, CacheKey.isBold(f));
                try std.testing.expectEqual(@as(u3, @intCast(fam)), CacheKey.familyId(f));
                try std.testing.expectEqual(@as(u4, @intCast(slot)), CacheKey.sourceSlot(f));
            }
        }
    }
}
