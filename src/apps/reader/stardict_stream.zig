//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap ranged block-cached streaming I/O (`BlockCacheChunkSource`),
//! LRU lookup cache, StarDict `.ifo`/`.idx`/`.dict` parser (32-bit and 64-bit
//! `idxoffsetbits`), UTF-8/CJK/STEM normalization, and Japanese conjugation /
//! longest-prefix lookup. Lifts the 512 KiB whole-file RAM cap so multi-MiB
//! `.RDIC` and StarDict packs stream directly via `readFileRange` hooks.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dict_popup = @import("dict_popup.zig");
const sd_dict_ja = @import("sd_dict_ja.zig");
const tokenizer = @import("dict_tokenizer.zig");

pub const lru_cache_slots: usize = 16;
pub const max_word_len: usize = dict_popup.max_word_len;
pub const max_def_len: usize = dict_popup.max_def_len;
pub const max_stardict_key_len: usize = 256;
pub const stardict_scan_chunk: usize = 512;
const stardict_linear_window: u64 = 1024;

pub const block_cache_size: usize = 512;
pub const block_cache_slots: usize = 4;

/// Pluggable zero-heap random-access chunk reader (microSD FAT32, QSPI, or ROM slice).
pub const ReadChunkHook = struct {
    ctx: ?*anyopaque = null,
    read_at: *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) bool,

    pub fn read(self: ReadChunkHook, offset: u64, dst: []u8) bool {
        if (dst.len == 0) return true;
        return self.read_at(self.ctx, offset, dst);
    }
};

/// Ranged file reader callback (e.g. FAT32 `readFileRange`), returning bytes read.
pub const ReadRangeHook = struct {
    ctx: ?*anyopaque = null,
    read_range: *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) usize,

    pub fn read(self: ReadRangeHook, offset: u64, dst: []u8) usize {
        if (dst.len == 0) return 0;
        return self.read_range(self.ctx, offset, dst);
    }
};

/// Convenience helper for binding an in-memory byte slice to `ReadChunkHook`.
pub const SliceChunkSource = struct {
    data: []const u8,

    pub fn hook(self: *const SliceChunkSource) ReadChunkHook {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .read_at = readAtImpl,
        };
    }

    fn readAtImpl(ctx: ?*anyopaque, offset: u64, dst: []u8) bool {
        const ptr = ctx orelse return false;
        const self: *const SliceChunkSource = @ptrCast(@alignCast(ptr));
        if (offset > self.data.len) return false;
        const off: usize = @intCast(offset);
        if (dst.len > self.data.len - off) return false;
        @memcpy(dst, self.data[off .. off + dst.len]);
        return true;
    }
};

/// Zero-heap 4 x 512 B (2 KiB) block-cached streaming source backed by a ranged
/// file callback. Enables O(log N) dictionary lookups over arbitrarily large
/// (>512 KiB, e.g. 25 MiB JMdict or Wiktionary) `.RDIC` and StarDict files
/// without buffering the file in RAM.
pub const BlockCacheChunkSource = struct {
    range_hook: ReadRangeHook,
    file_size: u64,
    blocks: [block_cache_slots]BlockSlot = @splat(.{}),
    tick: u64 = 0,
    cache_hits: u32 = 0,
    cache_misses: u32 = 0,
    bytes_fetched: u64 = 0,

    const BlockSlot = struct {
        valid: bool = false,
        block_index: u64 = 0,
        valid_len: usize = 0,
        last_used: u64 = 0,
        data: [block_cache_size]u8 = @splat(0),
    };

    pub fn init(range_hook: ReadRangeHook, file_size: u64) BlockCacheChunkSource {
        return .{
            .range_hook = range_hook,
            .file_size = file_size,
        };
    }

    pub fn resetCache(self: *BlockCacheChunkSource) void {
        self.blocks = @splat(.{});
        self.tick = 0;
        self.cache_hits = 0;
        self.cache_misses = 0;
        self.bytes_fetched = 0;
    }

    pub fn hook(self: *BlockCacheChunkSource) ReadChunkHook {
        return .{
            .ctx = @ptrCast(self),
            .read_at = readAtImpl,
        };
    }

    fn readAtImpl(ctx: ?*anyopaque, offset: u64, dst: []u8) bool {
        const ptr = ctx orelse return false;
        const self: *BlockCacheChunkSource = @ptrCast(@alignCast(ptr));
        if (offset > self.file_size or dst.len > self.file_size - offset) return false;

        var done: usize = 0;
        while (done < dst.len) {
            const cur_off = offset + done;
            const blk_idx = cur_off / block_cache_size;
            const in_blk: usize = @intCast(cur_off % block_cache_size);
            const slot = self.fetchBlock(blk_idx) orelse return false;
            if (in_blk >= slot.valid_len) return false;
            const take = @min(dst.len - done, slot.valid_len - in_blk);
            @memcpy(dst[done .. done + take], slot.data[in_blk .. in_blk + take]);
            done += take;
        }
        return true;
    }

    fn fetchBlock(self: *BlockCacheChunkSource, blk_idx: u64) ?*const BlockSlot {
        self.tick += 1;
        var victim: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        var found_empty = false;

        for (&self.blocks, 0..) |*slot, i| {
            if (slot.valid and slot.block_index == blk_idx) {
                slot.last_used = self.tick;
                self.cache_hits += 1;
                return slot;
            }
            if (!slot.valid and !found_empty) {
                victim = i;
                found_empty = true;
            } else if (!found_empty and slot.last_used < oldest) {
                oldest = slot.last_used;
                victim = i;
            }
        }

        const blk_off = blk_idx * block_cache_size;
        if (blk_off >= self.file_size) return null;
        const want: usize = @intCast(@min(@as(u64, block_cache_size), self.file_size - blk_off));
        var dst = &self.blocks[victim];
        const got = self.range_hook.read(blk_off, dst.data[0..want]);
        if (got == 0) return null;
        dst.valid = true;
        dst.block_index = blk_idx;
        dst.valid_len = got;
        dst.last_used = self.tick;
        self.cache_misses += 1;
        self.bytes_fetched += got;
        return dst;
    }
};

pub const CacheStats = struct {
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,
    io_reads: u32 = 0,
};

const CacheSlot = struct {
    valid: bool = false,
    key_buf: [max_word_len]u8 = @splat(0),
    key_len: u8 = 0,
    entry: dict_popup.DictEntry = .{},
    last_used: u64 = 0,

    fn key(self: *const CacheSlot) []const u8 {
        return self.key_buf[0..self.key_len];
    }
};

pub const LruCache = struct {
    slots: [lru_cache_slots]CacheSlot = @splat(.{}),
    tick: u64 = 0,
    stats: CacheStats = .{},

    pub fn reset(self: *LruCache) void {
        self.slots = @splat(.{});
        self.tick = 0;
        self.stats = .{};
    }

    pub fn get(self: *LruCache, norm_key: []const u8) ?dict_popup.DictEntry {
        for (&self.slots) |*slot| {
            if (slot.valid and std.mem.eql(u8, slot.key(), norm_key)) {
                self.tick += 1;
                slot.last_used = self.tick;
                self.stats.hits += 1;
                return slot.entry;
            }
        }
        self.stats.misses += 1;
        return null;
    }

    pub fn put(self: *LruCache, norm_key: []const u8, entry: dict_popup.DictEntry) void {
        if (norm_key.len == 0 or norm_key.len > max_word_len) return;
        self.tick += 1;

        var target_idx: usize = 0;
        var oldest_tick: u64 = std.math.maxInt(u64);
        var found_empty = false;

        for (&self.slots, 0..) |*slot, i| {
            if (slot.valid and std.mem.eql(u8, slot.key(), norm_key)) {
                slot.entry = entry;
                slot.last_used = self.tick;
                return;
            }
            if (!slot.valid and !found_empty) {
                target_idx = i;
                found_empty = true;
            } else if (!found_empty and slot.last_used < oldest_tick) {
                oldest_tick = slot.last_used;
                target_idx = i;
            }
        }

        if (!found_empty) {
            self.stats.evictions += 1;
        }
        var dst = &self.slots[target_idx];
        dst.valid = true;
        @memcpy(dst.key_buf[0..norm_key.len], norm_key);
        dst.key_len = @intCast(norm_key.len);
        dst.entry = entry;
        dst.last_used = self.tick;
    }
};

pub const StarDictIfo = struct {
    bookname_buf: [64]u8 = @splat(0),
    bookname_len: u8 = 0,
    wordcount: u32 = 0,
    idxfilesize: u64 = 0,
    idxoffsetbits: u8 = 32,
    sametypesequence: u8 = 'm',

    pub fn bookname(self: *const StarDictIfo) []const u8 {
        return self.bookname_buf[0..self.bookname_len];
    }
};

/// Parses a StarDict `.ifo` metadata file (supports 32-bit and 64-bit `idxoffsetbits`).
pub fn parseStarDictIfo(data: []const u8) ?StarDictIfo {
    var it = std.mem.splitScalar(u8, data, '\n');
    const first = std.mem.trim(u8, it.next() orelse return null, " \t\r");
    if (!std.mem.eql(u8, first, "StarDict's dict ifo file")) return null;

    var info = StarDictIfo{};
    var has_wordcount = false;
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = line[0..eq];
        const v = line[eq + 1 ..];
        if (std.mem.eql(u8, k, "bookname")) {
            info.bookname_len = ui_gfx.copyUtf8Trunc(&info.bookname_buf, v);
        } else if (std.mem.eql(u8, k, "wordcount")) {
            info.wordcount = std.fmt.parseInt(u32, v, 10) catch return null;
            has_wordcount = true;
        } else if (std.mem.eql(u8, k, "idxfilesize")) {
            info.idxfilesize = std.fmt.parseInt(u64, v, 10) catch return null;
        } else if (std.mem.eql(u8, k, "idxoffsetbits")) {
            const bits = std.fmt.parseInt(u8, v, 10) catch return null;
            if (bits != 32 and bits != 64) return null;
            info.idxoffsetbits = bits;
        } else if (std.mem.eql(u8, k, "sametypesequence")) {
            if (v.len > 0) info.sametypesequence = v[0];
        }
    }
    if (!has_wordcount) return null;
    return info;
}

/// Uncompressed StarDict `.idx` + `.dict` zero-heap lookup reader.
/// Supports 32-bit and 64-bit `idxoffsetbits`, UTF-8/CJK/STEM normalization,
/// English & Japanese conjugation stemming, longest-prefix lookup, HTML tag
/// stripping (`sametypesequence=h`), and rich 512 B definition extraction.
pub const StarDictReader = struct {
    idx_hook: ?ReadChunkHook = null,
    idx_size: u64 = 0,
    dict_hook: ?ReadChunkHook = null,
    dict_size: u64 = 0,
    idx_offset_bits: u8 = 32,
    same_type_seq: u8 = 'm',
    is_open: bool = false,
    cache: LruCache = .{},

    pub fn init() StarDictReader {
        return .{};
    }

    pub fn open(
        self: *StarDictReader,
        idx_hook: ReadChunkHook,
        idx_size: u64,
        dict_hook: ReadChunkHook,
        dict_size: u64,
    ) void {
        self.openEx(idx_hook, idx_size, dict_hook, dict_size, 32, 'm');
    }

    pub fn openWithIfo(
        self: *StarDictReader,
        ifo: StarDictIfo,
        idx_hook: ReadChunkHook,
        idx_size: u64,
        dict_hook: ReadChunkHook,
        dict_size: u64,
    ) void {
        const eff_idx_size = if (ifo.idxfilesize > 0 and ifo.idxfilesize <= idx_size) ifo.idxfilesize else idx_size;
        self.openEx(idx_hook, eff_idx_size, dict_hook, dict_size, ifo.idxoffsetbits, ifo.sametypesequence);
    }

    pub fn openEx(
        self: *StarDictReader,
        idx_hook: ReadChunkHook,
        idx_size: u64,
        dict_hook: ReadChunkHook,
        dict_size: u64,
        idx_offset_bits: u8,
        same_type_seq: u8,
    ) void {
        self.idx_hook = idx_hook;
        self.idx_size = idx_size;
        self.dict_hook = dict_hook;
        self.dict_size = dict_size;
        self.idx_offset_bits = if (idx_offset_bits == 64) 64 else 32;
        self.same_type_seq = same_type_seq;
        self.is_open = idx_size > 0 and dict_size > 0;
        self.cache.reset();
    }

    pub fn close(self: *StarDictReader) void {
        self.idx_hook = null;
        self.idx_size = 0;
        self.dict_hook = null;
        self.dict_size = 0;
        self.idx_offset_bits = 32;
        self.same_type_seq = 'm';
        self.is_open = false;
        self.cache.reset();
    }

    pub fn stats(self: *const StarDictReader) CacheStats {
        return self.cache.stats;
    }

    pub fn asDictBackend(self: *StarDictReader) dict_popup.DictBackend {
        return .{
            .ctx = @ptrCast(self),
            .lookup_fn = backendLookup,
        };
    }

    pub fn lookup(self: *StarDictReader, raw_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = tokenizer.normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.lookupExact(norm)) |hit| return hit;
        if (sd_dict_ja.hasNonAscii(norm)) {
            if (sd_dict_ja.lookupJapaneseStemmed(self, norm, exactAdapter)) |hit| return hit;
            return self.lookupLongestPrefixNorm(norm);
        }
        return lookupEnglishStemmed(self, norm, exactAdapter);
    }

    pub fn lookupLongestPrefix(self: *StarDictReader, raw_text: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = tokenizer.normalizeWord(raw_text, &norm_buf);
        if (norm.len == 0) return null;
        if (self.lookupExact(norm)) |hit| return hit;
        if (sd_dict_ja.hasNonAscii(norm)) {
            if (sd_dict_ja.lookupJapaneseStemmed(self, norm, exactAdapter)) |hit| return hit;
        }
        return self.lookupLongestPrefixNorm(norm);
    }

    pub fn lookupRich(self: *StarDictReader, raw_word: []const u8) ?tokenizer.RichDictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = tokenizer.normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.scanIdxForWord(norm)) |loc| {
            return self.readRichPayload(norm, loc.offset, loc.length, false);
        }
        if (self.lookup(norm)) |hit| {
            if (self.scanIdxForWord(hit.headword())) |loc| {
                return self.readRichPayload(hit.headword(), loc.offset, loc.length, hit.was_stemmed);
            }
            return tokenizer.RichDictEntry.fromSlices(hit.headword(), "", -1, hit.pos, hit.definition(), hit.was_stemmed);
        }
        return null;
    }

    pub fn lookupExact(self: *StarDictReader, norm_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open or norm_word.len == 0 or norm_word.len > max_word_len) return null;
        if (self.cache.get(norm_word)) |cached| {
            return if (cached.found) cached else null;
        }

        const loc = self.scanIdxForWord(norm_word) orelse {
            var miss = dict_popup.DictEntry{ .found = false };
            miss.headword_len = ui_gfx.copyUtf8Trunc(&miss.headword_buf, norm_word);
            self.cache.put(norm_word, miss);
            return null;
        };

        const entry = self.readDictPayload(norm_word, loc.offset, loc.length) orelse return null;
        self.cache.put(norm_word, entry);
        return entry;
    }

    const IdxLocation = struct {
        offset: u64,
        length: u32,
    };

    const SyncedEntry = struct {
        rec_start: u64,
        rec_end: u64,
        key_len: usize,
        offset: u64,
        length: u32,
    };

    fn metaSize(self: *const StarDictReader) u64 {
        return if (self.idx_offset_bits == 64) 12 else 8;
    }

    fn exactAdapter(self: *StarDictReader, stem: []const u8) ?dict_popup.DictEntry {
        return self.lookupExact(stem);
    }

    fn backendLookup(ctx: *anyopaque, normalized_word: []const u8) ?dict_popup.DictEntry {
        const self: *StarDictReader = @ptrCast(@alignCast(ctx));
        return self.lookup(normalized_word);
    }

    fn lookupLongestPrefixNorm(self: *StarDictReader, norm: []const u8) ?dict_popup.DictEntry {
        var end = sd_dict_ja.prevUtf8Boundary(norm, norm.len);
        while (end > 0) : (end = sd_dict_ja.prevUtf8Boundary(norm, end)) {
            if (self.lookupExact(norm[0..end])) |hit| return hit;
        }
        if (sd_dict_ja.hasNonAscii(norm)) {
            end = sd_dict_ja.prevUtf8Boundary(norm, norm.len);
            while (end >= 6) : (end = sd_dict_ja.prevUtf8Boundary(norm, end)) {
                if (sd_dict_ja.lookupJapaneseStemmed(self, norm[0..end], exactAdapter)) |hit| return hit;
            }
        }
        return null;
    }

    fn scanIdxForWord(self: *StarDictReader, target: []const u8) ?IdxLocation {
        const idx_hook = self.idx_hook orelse return null;
        var win: [stardict_scan_chunk]u8 = undefined;
        var win_file_off: u64 = 0;
        var win_len: usize = 0;
        var key_buf: [max_stardict_key_len]u8 = undefined;

        var lo: u64 = 0;
        var hi: u64 = self.idx_size;

        while (hi > lo and hi - lo > stardict_linear_window) {
            const mid: u64 = lo + (hi - lo) / 2;
            const synced = self.syncAndParseMidEntry(
                idx_hook,
                lo,
                hi,
                mid,
                &win,
                &win_file_off,
                &win_len,
                &key_buf,
            ) orelse break;

            const ord = starDictCaseOrder(key_buf[0..synced.key_len], target);
            switch (ord) {
                .eq => return .{ .offset = synced.offset, .length = synced.length },
                .lt => {
                    if (synced.rec_end <= lo or synced.rec_end > hi) break;
                    lo = synced.rec_end;
                },
                .gt => {
                    if (synced.rec_start >= hi or synced.rec_start <= lo) break;
                    hi = synced.rec_start;
                },
            }
        }

        return self.scanIdxLinear(idx_hook, target, lo, hi, &win, &win_file_off, &win_len, &key_buf);
    }

    fn syncAndParseMidEntry(
        self: *StarDictReader,
        hook: ReadChunkHook,
        lo: u64,
        hi: u64,
        mid: u64,
        win: *[stardict_scan_chunk]u8,
        win_file_off: *u64,
        win_len: *usize,
        key_buf: *[max_stardict_key_len]u8,
    ) ?SyncedEntry {
        const msz = self.metaSize();
        const step = msz + 1;
        const scan_start: u64 = if (mid > lo + step) mid - step else lo + 1;
        const scan_limit: u64 = @min(hi, mid + @as(u64, max_stardict_key_len) + 28);
        var p: u64 = scan_start;
        var key2_buf: [max_stardict_key_len]u8 = undefined;

        while (p + step < scan_limit and p + step < hi) : (p += 1) {
            const cur_b = self.readIdxByte(hook, p, win, win_file_off, win_len) orelse return null;
            if (cur_b != 0) continue;

            const prev_b = self.readIdxByte(hook, p - 1, win, win_file_off, win_len) orelse continue;
            if (!isStarDictKeyByte(prev_b)) continue;

            const prev_meta = self.readIdxMeta(hook, p + 1, win, win_file_off, win_len) orelse continue;
            if (prev_meta.offset > self.dict_size or prev_meta.length > self.dict_size - prev_meta.offset) continue;

            const rec_start: u64 = p + step;
            if (rec_start <= lo or rec_start >= hi) continue;

            const e1 = self.parseVerifiedEntryAt(hook, rec_start, hi, win, win_file_off, win_len, key_buf) orelse continue;
            if (e1.rec_end < hi) {
                const e2 = self.parseVerifiedEntryAt(hook, e1.rec_end, hi, win, win_file_off, win_len, &key2_buf) orelse continue;
                if (starDictCaseOrder(key_buf[0..e1.key_len], key2_buf[0..e2.key_len]) == .gt) continue;
            }
            return e1;
        }
        return null;
    }

    fn parseVerifiedEntryAt(
        self: *StarDictReader,
        hook: ReadChunkHook,
        start_pos: u64,
        limit: u64,
        win: *[stardict_scan_chunk]u8,
        win_file_off: *u64,
        win_len: *usize,
        out_key: *[max_stardict_key_len]u8,
    ) ?SyncedEntry {
        const msz = self.metaSize();
        var cursor: u64 = start_pos;
        var key_len: usize = 0;
        var found_nul = false;

        while (cursor < limit) {
            const byte = self.readIdxByte(hook, cursor, win, win_file_off, win_len) orelse return null;
            cursor += 1;
            if (byte == 0) {
                found_nul = true;
                break;
            }
            if (!isStarDictKeyByte(byte) or key_len >= out_key.len) return null;
            out_key[key_len] = byte;
            key_len += 1;
        }
        if (!found_nul or key_len == 0 or cursor + msz > limit) return null;
        const meta = self.readIdxMeta(hook, cursor, win, win_file_off, win_len) orelse return null;
        if (meta.offset > self.dict_size or meta.length > self.dict_size - meta.offset) return null;

        return .{
            .rec_start = start_pos,
            .rec_end = cursor + msz,
            .key_len = key_len,
            .offset = meta.offset,
            .length = meta.length,
        };
    }

    fn readIdxMeta(
        self: *StarDictReader,
        hook: ReadChunkHook,
        pos: u64,
        win: *[stardict_scan_chunk]u8,
        win_file_off: *u64,
        win_len: *usize,
    ) ?IdxLocation {
        const msz = self.metaSize();
        if (pos + msz > self.idx_size) return null;
        if (self.idx_offset_bits == 64) {
            var meta12: [12]u8 = undefined;
            for (0..12) |i| {
                meta12[i] = self.readIdxByte(hook, pos + i, win, win_file_off, win_len) orelse return null;
            }
            return .{
                .offset = std.mem.readInt(u64, meta12[0..8], .big),
                .length = std.mem.readInt(u32, meta12[8..12], .big),
            };
        }
        var meta8: [8]u8 = undefined;
        for (0..8) |i| {
            meta8[i] = self.readIdxByte(hook, pos + i, win, win_file_off, win_len) orelse return null;
        }
        return .{
            .offset = std.mem.readInt(u32, meta8[0..4], .big),
            .length = std.mem.readInt(u32, meta8[4..8], .big),
        };
    }

    fn scanIdxLinear(
        self: *StarDictReader,
        idx_hook: ReadChunkHook,
        target: []const u8,
        start_pos: u64,
        end_pos: u64,
        win: *[stardict_scan_chunk]u8,
        win_file_off: *u64,
        win_len: *usize,
        key_buf: *[max_stardict_key_len]u8,
    ) ?IdxLocation {
        const msz = self.metaSize();
        var cursor: u64 = start_pos;
        const limit: u64 = @min(end_pos, self.idx_size);

        while (cursor < limit) {
            var key_len: usize = 0;
            var key_overflow = false;
            var found_nul = false;

            while (cursor < limit) {
                const byte = self.readIdxByte(idx_hook, cursor, win, win_file_off, win_len) orelse return null;
                cursor += 1;
                if (byte == 0) {
                    found_nul = true;
                    break;
                }
                if (key_len < key_buf.len) {
                    key_buf[key_len] = byte;
                    key_len += 1;
                } else {
                    key_overflow = true;
                }
            }
            if (!found_nul) return null;
            if (cursor + msz > self.idx_size) return null;

            const meta = self.readIdxMeta(idx_hook, cursor, win, win_file_off, win_len) orelse return null;
            cursor += msz;

            if (key_overflow) continue;
            const raw_key = key_buf[0..key_len];
            const ord = starDictCaseOrder(raw_key, target);
            if (ord == .eq) return meta;
            if (ord == .gt) return null;
        }
        return null;
    }

    fn isStarDictKeyByte(b: u8) bool {
        return b >= 0x20 and b != 0x7F;
    }

    fn readIdxByte(
        self: *StarDictReader,
        hook: ReadChunkHook,
        pos: u64,
        win: *[stardict_scan_chunk]u8,
        win_file_off: *u64,
        win_len: *usize,
    ) ?u8 {
        if (pos >= self.idx_size) return null;
        if (win_len.* == 0 or pos < win_file_off.* or pos >= win_file_off.* + win_len.*) {
            const to_read: usize = @intCast(@min(@as(u64, win.len), self.idx_size - pos));
            self.cache.stats.io_reads += 1;
            if (!hook.read(pos, win[0..to_read])) return null;
            win_file_off.* = pos;
            win_len.* = to_read;
        }
        return win[@intCast(pos - win_file_off.*)];
    }

    fn readDictPayload(self: *StarDictReader, headword: []const u8, offset: u64, length: u32) ?dict_popup.DictEntry {
        const rich = self.readRichPayload(headword, offset, length, false) orelse return null;
        return rich.toDictEntry();
    }

    fn readRichPayload(
        self: *StarDictReader,
        headword: []const u8,
        offset: u64,
        length: u32,
        stemmed: bool,
    ) ?tokenizer.RichDictEntry {
        const dict_hook = self.dict_hook orelse return null;
        if (offset > self.dict_size or length > self.dict_size - offset) return null;
        const read_len: usize = @min(@as(usize, length), tokenizer.max_rich_def_len);
        var raw_buf: [tokenizer.max_rich_def_len]u8 = @splat(0);
        if (read_len > 0) {
            self.cache.stats.io_reads += 1;
            if (!dict_hook.read(offset, raw_buf[0..read_len])) return null;
        }

        var clean_buf: [tokenizer.max_rich_def_len]u8 = @splat(0);
        const body = if (self.same_type_seq == 'h' or self.same_type_seq == 'x')
            stripSimpleMarkup(raw_buf[0..read_len], &clean_buf)
        else
            raw_buf[0..read_len];

        const rp = splitLeadingReading(body);
        const parsed = parseLeadingPos(rp.rest);
        return tokenizer.RichDictEntry.fromSlices(headword, rp.reading, rp.pitch, parsed.pos, parsed.def, stemmed);
    }
};

const ReadingSplit = struct {
    reading: []const u8,
    pitch: i8,
    rest: []const u8,
};

pub fn splitLeadingReading(text: []const u8) ReadingSplit {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    if (trimmed.len > 2 and trimmed[0] == '[') {
        if (std.mem.indexOfScalar(u8, trimmed[1..@min(trimmed.len, tokenizer.max_reading_len + 8)], ']')) |close_rel| {
            const inside = trimmed[1 .. 1 + close_rel];
            const rest = std.mem.trimStart(u8, trimmed[close_rel + 2 ..], " \t\r\n");
            if (std.mem.indexOfScalar(u8, inside, '|')) |bar| {
                const pval = std.fmt.parseInt(i8, inside[bar + 1 ..], 10) catch -1;
                return .{ .reading = inside[0..bar], .pitch = pval, .rest = rest };
            }
            return .{ .reading = inside, .pitch = -1, .rest = rest };
        }
    }
    return .{ .reading = "", .pitch = -1, .rest = trimmed };
}

fn stripSimpleMarkup(src: []const u8, dst: []u8) []const u8 {
    var out_i: usize = 0;
    var in_tag = false;
    for (src) |b| {
        if (b == '<') {
            in_tag = true;
            continue;
        }
        if (b == '>') {
            in_tag = false;
            continue;
        }
        if (in_tag) continue;
        if (out_i < dst.len) {
            dst[out_i] = b;
            out_i += 1;
        }
    }
    return dst[0..ui_gfx.utf8SafeLen(dst[0..out_i])];
}

pub const ParsedPosDef = struct {
    pos: dict_popup.PartOfSpeech,
    def: []const u8,
};

pub fn parseLeadingPos(text: []const u8) ParsedPosDef {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const prefixes = [_]struct { tag: []const u8, pos: dict_popup.PartOfSpeech }{
        .{ .tag = "conj. ", .pos = .conjunction },
        .{ .tag = "adj. ", .pos = .adjective },
        .{ .tag = "adv. ", .pos = .adverb },
        .{ .tag = "n. ", .pos = .noun },
        .{ .tag = "v. ", .pos = .verb },
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, trimmed, p.tag)) {
            return .{ .pos = p.pos, .def = trimmed[p.tag.len..] };
        }
    }
    return .{ .pos = .unknown, .def = trimmed };
}

pub fn starDictCaseOrder(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca < cb) return .lt;
        if (ca > cb) return .gt;
    }
    return std.math.order(a.len, b.len);
}

pub fn lookupEnglishStemmed(
    ctx: anytype,
    norm: []const u8,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
) ?dict_popup.DictEntry {
    var stem_buf: [max_word_len]u8 = @splat(0);

    const y_suffixes = [_][]const u8{ "iest", "ies", "ied", "ier" };
    for (y_suffixes) |suf| {
        if (norm.len > suf.len + 1 and std.mem.endsWith(u8, norm, suf)) {
            const base = norm.len - suf.len;
            if (base + 1 <= stem_buf.len) {
                @memcpy(stem_buf[0..base], norm[0..base]);
                stem_buf[base] = 'y';
                if (exact_fn(ctx, stem_buf[0 .. base + 1])) |hit| return markStemmed(hit);
            }
        }
    }

    if (norm.len > 4 and std.mem.endsWith(u8, norm, "ves")) {
        const base = norm.len - 3;
        if (base + 2 <= stem_buf.len) {
            @memcpy(stem_buf[0..base], norm[0..base]);
            stem_buf[base] = 'f';
            if (exact_fn(ctx, stem_buf[0 .. base + 1])) |hit| return markStemmed(hit);
            stem_buf[base + 1] = 'e';
            if (exact_fn(ctx, stem_buf[0 .. base + 2])) |hit| return markStemmed(hit);
        }
    }

    const suffixes = [_][]const u8{ "ment", "ness", "ing", "est", "ed", "es", "er", "ly", "s" };
    for (suffixes) |suf| {
        if (norm.len > suf.len + 2 and std.mem.endsWith(u8, norm, suf)) {
            const stem = norm[0 .. norm.len - suf.len];
            if (exact_fn(ctx, stem)) |hit| return markStemmed(hit);

            if (stem.len + 1 <= stem_buf.len) {
                @memcpy(stem_buf[0..stem.len], stem);
                stem_buf[stem.len] = 'e';
                if (exact_fn(ctx, stem_buf[0 .. stem.len + 1])) |hit| return markStemmed(hit);
            }

            if (stem.len >= 3 and stem[stem.len - 1] == stem[stem.len - 2]) {
                if (exact_fn(ctx, stem[0 .. stem.len - 1])) |hit| return markStemmed(hit);
            }
        }
    }
    return null;
}

fn markStemmed(entry: dict_popup.DictEntry) dict_popup.DictEntry {
    var out = entry;
    out.was_stemmed = true;
    return out;
}

test "stardict_stream BlockCacheChunkSource streams >512 KiB virtual file with 2 KiB RAM" {
    const Virtual16M = struct {
        const size: u64 = 16 * 1024 * 1024;
        calls: u32 = 0,
        fn readRange(ctx: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (offset >= size) return 0;
            const n: usize = @intCast(@min(@as(u64, dst.len), size - offset));
            for (0..n) |i| {
                const pos = offset + i;
                dst[i] = @truncate((pos *% 31) +% 7);
            }
            return n;
        }
    };
    var vfile = Virtual16M{};
    var cached = BlockCacheChunkSource.init(.{
        .ctx = @ptrCast(&vfile),
        .read_range = Virtual16M.readRange,
    }, Virtual16M.size);
    const hk = cached.hook();

    var buf: [64]u8 = undefined;
    const off: u64 = 12 * 1024 * 1024 + 500;
    try std.testing.expect(hk.read(off, &buf));
    for (0..buf.len) |i| {
        const expected: u8 = @truncate(((off + i) *% 31) +% 7);
        try std.testing.expectEqual(expected, buf[i]);
    }
    try std.testing.expectEqual(@as(u32, 2), vfile.calls);

    try std.testing.expect(hk.read(off, &buf));
    try std.testing.expectEqual(@as(u32, 2), vfile.calls);
    try std.testing.expect(cached.cache_hits >= 2);
}

test "stardict_stream .ifo parsing, 64-bit idxoffsetbits, HTML strip, and Japanese stemming" {
    const ifo_txt =
        \\StarDict's dict ifo file
        \\version=2.4.2
        \\bookname=JMdict Mini 64
        \\wordcount=2
        \\idxfilesize=46
        \\idxoffsetbits=64
        \\sametypesequence=h
    ;
    const ifo = parseStarDictIfo(ifo_txt) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("JMdict Mini 64", ifo.bookname());
    try std.testing.expectEqual(@as(u32, 2), ifo.wordcount);
    try std.testing.expectEqual(@as(u8, 64), ifo.idxoffsetbits);
    try std.testing.expectEqual(@as(u8, 'h'), ifo.sametypesequence);

    const def0 = "<b>n.</b> Carbon dioxide gas.";
    const def1 = "[<i>\xe3\x82\x88\xe3\x82\x80</i>|1] v. To read a book or text.";
    var dict_buf: [128]u8 = undefined;
    @memcpy(dict_buf[0..def0.len], def0);
    @memcpy(dict_buf[def0.len .. def0.len + def1.len], def1);
    const dict_slice = dict_buf[0 .. def0.len + def1.len];

    var idx_buf: [128]u8 = undefined;
    var io: usize = 0;
    const k0 = "co2";
    @memcpy(idx_buf[io .. io + k0.len], k0);
    io += k0.len;
    idx_buf[io] = 0;
    io += 1;
    std.mem.writeInt(u64, idx_buf[io..][0..8], 0, .big);
    io += 8;
    std.mem.writeInt(u32, idx_buf[io..][0..4], @intCast(def0.len), .big);
    io += 4;

    const k1 = "\xe8\xaa\xad\xe3\x82\x80";
    @memcpy(idx_buf[io .. io + k1.len], k1);
    io += k1.len;
    idx_buf[io] = 0;
    io += 1;
    std.mem.writeInt(u64, idx_buf[io..][0..8], @intCast(def0.len), .big);
    io += 8;
    std.mem.writeInt(u32, idx_buf[io..][0..4], @intCast(def1.len), .big);
    io += 4;

    const idx_src = SliceChunkSource{ .data = idx_buf[0..io] };
    const dict_src = SliceChunkSource{ .data = dict_slice };
    var reader = StarDictReader.init();
    reader.openWithIfo(ifo, idx_src.hook(), io, dict_src.hook(), dict_slice.len);

    const r0 = reader.lookupRich("CO\xe2\x82\x82") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(dict_popup.PartOfSpeech.noun, r0.pos);
    try std.testing.expectEqualStrings("Carbon dioxide gas.", r0.definition());

    const r1 = reader.lookupRich("\xe8\xaa\xad\xe3\x81\xbf\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", r1.headword());
    try std.testing.expectEqualStrings("\xe3\x82\x88\xe3\x82\x80", r1.reading());
    try std.testing.expectEqual(@as(i8, 1), r1.pitch_accent);
    try std.testing.expectEqual(dict_popup.PartOfSpeech.verb, r1.pos);
    try std.testing.expectEqualStrings("To read a book or text.", r1.definition());
    try std.testing.expect(r1.was_stemmed);
}
