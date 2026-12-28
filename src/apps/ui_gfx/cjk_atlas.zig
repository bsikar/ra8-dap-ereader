//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, freestanding paged glyph-atlas reader (`"UIGC"` v1) for CJK,
//! Hiragana, Katakana, Cyrillic, Greek, and multilingual fallback rendering.
//!
//! Backed by microSD (`/FONTS/CJK_24.UIGC`) or Octal-NOR XIP (`NOR_FONTS_UI`
//! at `0x9074_0000`) via `AtlasReadHook`. Uses binary search over a sorted `u32`
//! codepoint index and a fixed 64-slot LRU cache so zero MRAM font bloat occurs.

const std = @import("std");

pub const MAGIC: [4]u8 = "UIGC".*;
pub const VERSION: u8 = 1;
pub const HEADER_SIZE: usize = 32;
pub const INDEX_ENTRY_SIZE: usize = 16;
pub const cache_slots: usize = 64;
pub const max_glyph_rle_bytes: usize = 512;

pub const default_sd_path: []const u8 = "/FONTS/CJK_24.UIGC";
/// Default Octal-NOR XIP partition base (`linker_contract.nor_fonts_ui.base`).
pub const default_nor_fonts_ui_base: usize = 0x9074_0000;

/// Storage-agnostic random-access reader hook (microSD FatFS file or XIP NOR).
pub const AtlasReadHook = struct {
    ctx: ?*anyopaque = null,
    read_at: *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) bool,
};

/// Zero-copy slice / XIP NOR reader implementing `AtlasReadHook`.
pub const SliceReader = struct {
    data: []const u8,

    pub fn init(data: []const u8) SliceReader {
        return .{ .data = data };
    }

    /// Maps an XIP flash window (such as `NOR_FONTS_UI`) as a read-only slice.
    pub fn fromXipAddress(base_addr: usize, byte_len: usize) SliceReader {
        const ptr: [*]const u8 = @ptrFromInt(base_addr);
        return .{ .data = ptr[0..byte_len] };
    }

    pub fn hook(self: *const SliceReader) AtlasReadHook {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .read_at = readSliceAt,
        };
    }

    fn readSliceAt(ctx: ?*anyopaque, offset: u64, dst: []u8) bool {
        const self: *const SliceReader = @ptrCast(@alignCast(ctx orelse return false));
        if (offset > self.data.len) return false;
        const off: usize = @intCast(offset);
        if (dst.len > self.data.len - off) return false;
        @memcpy(dst, self.data[off .. off + dst.len]);
        return true;
    }
};

pub const AtlasHeader = struct {
    version: u8,
    px_size: u8,
    ascent: u8,
    descent: u8,
    line_height: u8,
    flags: u8,
    glyph_count: u32,
    index_off: u32,
    blob_off: u32,
    blob_size: u32,
    header_crc32: u32,
};

pub const GlyphMeta = struct {
    width: u8 = 0,
    height: u8 = 0,
    x_off: i8 = 0,
    y_off: i8 = 0,
    advance: u8 = 0,
};

pub const AtlasGlyph = struct {
    codepoint: u32,
    meta: GlyphMeta,
    rle_bytes: []const u8,
};

pub const MountError = error{
    IoFailed,
    BadMagic,
    UnsupportedVersion,
    BadHeaderCrc,
    InvalidLayout,
};

pub const CacheStats = struct {
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    not_found: u32 = 0,
    read_errors: u32 = 0,
    io_reads: u32 = 0,
};

const IndexEntry = struct {
    codepoint: u32,
    data_off: u32,
    data_len: u16,
    meta: GlyphMeta,
};

const CacheSlot = struct {
    valid: bool = false,
    codepoint: u32 = 0,
    last_used: u64 = 0,
    meta: GlyphMeta = .{},
    rle_len: u16 = 0,
    rle_buf: [max_glyph_rle_bytes]u8 = undefined,
};

pub fn crc32Ieee(bytes: []const u8) u32 {
    return std.hash.Crc32.hash(bytes);
}

pub const CjkAtlas = struct {
    hook: ?AtlasReadHook = null,
    hdr: AtlasHeader = .{
        .version = 0,
        .px_size = 0,
        .ascent = 0,
        .descent = 0,
        .line_height = 0,
        .flags = 0,
        .glyph_count = 0,
        .index_off = 0,
        .blob_off = 0,
        .blob_size = 0,
        .header_crc32 = 0,
    },
    mounted: bool = false,
    lru_clock: u64 = 0,
    cache_stats: CacheStats = .{},
    slots: [cache_slots]CacheSlot = @splat(.{}),

    pub fn init() CjkAtlas {
        return .{};
    }

    pub fn mount(self: *CjkAtlas, read_hook: AtlasReadHook) MountError!void {
        self.unmount();
        var raw: [HEADER_SIZE]u8 = undefined;
        self.cache_stats.io_reads += 1;
        if (!read_hook.read_at(read_hook.ctx, 0, &raw)) return MountError.IoFailed;
        if (!std.mem.eql(u8, raw[0..4], &MAGIC)) return MountError.BadMagic;
        const ver = raw[4];
        if (ver != VERSION) return MountError.UnsupportedVersion;

        const stored_crc = std.mem.readInt(u32, raw[28..32], .little);
        if (stored_crc != crc32Ieee(raw[0..28])) return MountError.BadHeaderCrc;

        const parsed = AtlasHeader{
            .version = ver,
            .px_size = raw[5],
            .ascent = raw[6],
            .descent = raw[7],
            .line_height = raw[8],
            .flags = raw[9],
            .glyph_count = std.mem.readInt(u32, raw[12..16], .little),
            .index_off = std.mem.readInt(u32, raw[16..20], .little),
            .blob_off = std.mem.readInt(u32, raw[20..24], .little),
            .blob_size = std.mem.readInt(u32, raw[24..28], .little),
            .header_crc32 = stored_crc,
        };
        if (parsed.px_size == 0 or parsed.line_height == 0) return MountError.InvalidLayout;
        if (parsed.index_off < HEADER_SIZE) return MountError.InvalidLayout;
        const index_bytes: u64 = @as(u64, parsed.glyph_count) * INDEX_ENTRY_SIZE;
        if (@as(u64, parsed.index_off) + index_bytes > parsed.blob_off) {
            return MountError.InvalidLayout;
        }

        self.hook = read_hook;
        self.hdr = parsed;
        self.mounted = true;
    }

    pub fn unmount(self: *CjkAtlas) void {
        self.hook = null;
        self.mounted = false;
        self.clearCache();
        self.cache_stats = .{};
    }

    pub fn isMounted(self: *const CjkAtlas) bool {
        return self.mounted and self.hook != null;
    }

    pub fn header(self: *const CjkAtlas) ?AtlasHeader {
        return if (self.isMounted()) self.hdr else null;
    }

    pub fn stats(self: *const CjkAtlas) CacheStats {
        return self.cache_stats;
    }

    pub fn clearCache(self: *CjkAtlas) void {
        for (&self.slots) |*slot| {
            slot.valid = false;
            slot.codepoint = 0;
            slot.last_used = 0;
            slot.rle_len = 0;
        }
        self.lru_clock = 0;
    }

    pub fn cachedCount(self: *const CjkAtlas) usize {
        var count: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.valid) count += 1;
        }
        return count;
    }

    /// Looks up `codepoint` in the 64-slot LRU cache, paging from storage on miss.
    /// Returned `rle_bytes` slice remains valid until the next `lookup` or `clearCache`.
    pub fn lookup(self: *CjkAtlas, codepoint: u32) ?AtlasGlyph {
        if (!self.isMounted() or self.hdr.glyph_count == 0) return null;

        self.lru_clock +%= 1;
        const tick = self.lru_clock;

        for (&self.slots) |*slot| {
            if (slot.valid and slot.codepoint == codepoint) {
                slot.last_used = tick;
                self.cache_stats.hits += 1;
                return .{
                    .codepoint = codepoint,
                    .meta = slot.meta,
                    .rle_bytes = slot.rle_buf[0..slot.rle_len],
                };
            }
        }

        const entry = self.binarySearchIndex(codepoint) orelse return null;
        if (entry.data_len > max_glyph_rle_bytes) {
            self.cache_stats.read_errors += 1;
            return null;
        }
        if (@as(u64, entry.data_off) + entry.data_len > self.hdr.blob_size) {
            self.cache_stats.read_errors += 1;
            return null;
        }

        const victim_idx = self.selectVictimSlot();
        const victim = &self.slots[victim_idx];
        const was_valid = victim.valid;

        if (entry.data_len > 0) {
            const r_off: u64 = @as(u64, self.hdr.blob_off) + entry.data_off;
            if (!self.readAt(r_off, victim.rle_buf[0..entry.data_len])) {
                victim.valid = false;
                self.cache_stats.read_errors += 1;
                return null;
            }
        }

        if (was_valid) self.cache_stats.evictions += 1;
        victim.valid = true;
        victim.codepoint = codepoint;
        victim.last_used = tick;
        victim.meta = entry.meta;
        victim.rle_len = entry.data_len;
        self.cache_stats.misses += 1;

        return .{
            .codepoint = codepoint,
            .meta = victim.meta,
            .rle_bytes = victim.rle_buf[0..victim.rle_len],
        };
    }

    fn readAt(self: *CjkAtlas, offset: u64, dst: []u8) bool {
        const h = self.hook orelse return false;
        self.cache_stats.io_reads += 1;
        return h.read_at(h.ctx, offset, dst);
    }

    fn selectVictimSlot(self: *const CjkAtlas) usize {
        var best_idx: usize = 0;
        var oldest_tick: u64 = std.math.maxInt(u64);
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.valid) return i;
            if (slot.last_used < oldest_tick) {
                oldest_tick = slot.last_used;
                best_idx = i;
            }
        }
        return best_idx;
    }

    fn binarySearchIndex(self: *CjkAtlas, codepoint: u32) ?IndexEntry {
        var lo: u32 = 0;
        var hi: u32 = self.hdr.glyph_count;
        var raw: [INDEX_ENTRY_SIZE]u8 = undefined;

        while (lo < hi) {
            const mid: u32 = lo + (hi - lo) / 2;
            const entry_off: u64 = @as(u64, self.hdr.index_off) + @as(u64, mid) * INDEX_ENTRY_SIZE;
            if (!self.readAt(entry_off, &raw)) {
                self.cache_stats.read_errors += 1;
                return null;
            }
            const mid_cp = std.mem.readInt(u32, raw[0..4], .little);
            if (mid_cp == codepoint) {
                return .{
                    .codepoint = mid_cp,
                    .data_off = std.mem.readInt(u32, raw[4..8], .little),
                    .data_len = std.mem.readInt(u16, raw[8..10], .little),
                    .meta = .{
                        .width = raw[10],
                        .height = raw[11],
                        .x_off = @bitCast(raw[12]),
                        .y_off = @bitCast(raw[13]),
                        .advance = raw[14],
                    },
                };
            }
            if (mid_cp < codepoint) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        self.cache_stats.not_found += 1;
        return null;
    }
};

fn writeSyntheticTestAtlas(buf: []u8, codepoints: []const u32) usize {
    const n: u32 = @intCast(codepoints.len);
    const index_off: u32 = HEADER_SIZE;
    const blob_off: u32 = index_off + n * @as(u32, INDEX_ENTRY_SIZE);
    // Each glyph is a compact 8x8 solid-frame RLE4 blob (6 bytes per glyph).
    const rle_pattern = [_]u8{
        0x47, // row 0: 8 px alpha 15
        0x40, 0x05, 0x40, // row 1: 1 full, 6 zero, 1 full
        0x40, 0x05, 0x40, // row 2
        0x40, 0x05, 0x40, // row 3
        0x40, 0x05, 0x40, // row 4
        0x40, 0x05, 0x40, // row 5
        0x40, 0x05, 0x40, // row 6
        0x47, // row 7: 8 px alpha 15
    };
    const per_glyph: u32 = rle_pattern.len;
    const blob_size: u32 = n * per_glyph;

    @memcpy(buf[0..4], &MAGIC);
    buf[4] = VERSION;
    buf[5] = 24;
    buf[6] = 20;
    buf[7] = 4;
    buf[8] = 24;
    buf[9] = 0;
    std.mem.writeInt(u16, buf[10..12], 0, .little);
    std.mem.writeInt(u32, buf[12..16], n, .little);
    std.mem.writeInt(u32, buf[16..20], index_off, .little);
    std.mem.writeInt(u32, buf[20..24], blob_off, .little);
    std.mem.writeInt(u32, buf[24..28], blob_size, .little);
    std.mem.writeInt(u32, buf[28..32], crc32Ieee(buf[0..28]), .little);

    for (codepoints, 0..) |cp, i| {
        const ioff: usize = index_off + i * INDEX_ENTRY_SIZE;
        const doff: u32 = @intCast(i * per_glyph);
        std.mem.writeInt(u32, buf[ioff..][0..4], cp, .little);
        std.mem.writeInt(u32, buf[ioff + 4 ..][0..4], doff, .little);
        std.mem.writeInt(u16, buf[ioff + 8 ..][0..2], @intCast(per_glyph), .little);
        buf[ioff + 10] = 8;
        buf[ioff + 11] = 8;
        buf[ioff + 12] = 1;
        buf[ioff + 13] = 4;
        buf[ioff + 14] = @intCast(12 + (i % 10));
        buf[ioff + 15] = 0;

        const boff: usize = blob_off + doff;
        @memcpy(buf[boff .. boff + per_glyph], &rle_pattern);
    }
    return blob_off + blob_size;
}

test "cjk_atlas mounts UIGC v1, binary-searches sorted codepoints, and enforces 64-slot LRU" {
    var cps: [72]u32 = undefined;
    // Include Greek, Cyrillic, Hiragana, Katakana, and CJK in strictly ascending order.
    const featured = [_]u32{ 0x0391, 0x03A9, 0x0414, 0x042F, 0x3042, 0x30A2, 0x4E2D, 0x65E5 };
    for (featured, 0..) |cp, i| cps[i] = cp;
    for (featured.len..cps.len) |i| cps[i] = @intCast(0x6600 + i);

    var raw: [4096]u8 = undefined;
    const total = writeSyntheticTestAtlas(&raw, &cps);

    const reader = SliceReader.init(raw[0..total]);
    var atlas = CjkAtlas.init();
    try std.testing.expect(!atlas.isMounted());
    try atlas.mount(reader.hook());
    try std.testing.expect(atlas.isMounted());

    const hdr = atlas.header().?;
    try std.testing.expectEqual(@as(u8, 24), hdr.px_size);
    try std.testing.expectEqual(@as(u32, 72), hdr.glyph_count);

    // Lookup first, middle, and last codepoints; second lookup hits cache with zero extra I/O.
    const g0 = atlas.lookup(0x0391).?;
    try std.testing.expectEqual(@as(u8, 8), g0.meta.width);
    try std.testing.expectEqual(@as(u8, 12), g0.meta.advance);
    const reads_before_hit = atlas.stats().io_reads;
    const g0_hit = atlas.lookup(0x0391).?;
    try std.testing.expectEqual(g0.meta.advance, g0_hit.meta.advance);
    try std.testing.expectEqual(reads_before_hit, atlas.stats().io_reads);
    try std.testing.expectEqual(@as(u32, 1), atlas.stats().hits);

    // Missing codepoints return null and do not pollute cache.
    try std.testing.expect(atlas.lookup(0x0100) == null);
    try std.testing.expect(atlas.lookup(0x3050) == null);
    try std.testing.expect(atlas.lookup(0x9FFF) == null);
    try std.testing.expectEqual(@as(usize, 1), atlas.cachedCount());
    try std.testing.expectEqual(@as(u32, 3), atlas.stats().not_found);

    // Fill all 64 slots, re-touch 0x0391 so it becomes MRU, then insert 65th glyph (0x6600+64).
    for (1..64) |i| {
        try std.testing.expect(atlas.lookup(cps[i]) != null);
    }
    try std.testing.expectEqual(@as(usize, cache_slots), atlas.cachedCount());
    try std.testing.expectEqual(@as(u32, 0), atlas.stats().evictions);

    // Touch cps[0] so cps[1] (0x03A9) is now the LRU victim.
    _ = atlas.lookup(cps[0]);
    try std.testing.expect(atlas.lookup(cps[64]) != null);
    try std.testing.expectEqual(@as(u32, 1), atlas.stats().evictions);
    try std.testing.expectEqual(@as(usize, cache_slots), atlas.cachedCount());

    // cps[0] must still be a zero-I/O cache hit; cps[1] was evicted and triggers a miss.
    const reads_chk = atlas.stats().io_reads;
    try std.testing.expect(atlas.lookup(cps[0]) != null);
    try std.testing.expectEqual(reads_chk, atlas.stats().io_reads);
    try std.testing.expect(atlas.lookup(cps[1]) != null);
    try std.testing.expect(atlas.stats().io_reads > reads_chk);
    try std.testing.expectEqual(@as(u32, 2), atlas.stats().evictions);
}

test "cjk_atlas rejects corrupt magic, version, CRC, and truncated I/O cleanly" {
    var cps = [_]u32{ 0x3042, 0x65E5 };
    var raw: [512]u8 = undefined;
    const total = writeSyntheticTestAtlas(&raw, &cps);

    var atlas = CjkAtlas.init();
    // Truncated buffer -> IoFailed
    const short_reader = SliceReader.init(raw[0..16]);
    try std.testing.expectError(MountError.IoFailed, atlas.mount(short_reader.hook()));

    // Bad magic
    var bad_magic: [512]u8 = raw;
    bad_magic[0] = 'X';
    const r_magic = SliceReader.init(bad_magic[0..total]);
    try std.testing.expectError(MountError.BadMagic, atlas.mount(r_magic.hook()));

    // Bad version
    var bad_ver: [512]u8 = raw;
    bad_ver[4] = 9;
    std.mem.writeInt(u32, bad_ver[28..32], crc32Ieee(bad_ver[0..28]), .little);
    const r_ver = SliceReader.init(bad_ver[0..total]);
    try std.testing.expectError(MountError.UnsupportedVersion, atlas.mount(r_ver.hook()));

    // Bad CRC
    var bad_crc: [512]u8 = raw;
    bad_crc[28] ^= 0xFF;
    const r_crc = SliceReader.init(bad_crc[0..total]);
    try std.testing.expectError(MountError.BadHeaderCrc, atlas.mount(r_crc.hook()));

    try std.testing.expect(!atlas.isMounted());
}
