//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, freestanding microSD binary dictionary loader implementing
//! `dict_popup.DictBackend` via a pluggable `ReadChunkHook`.
//!
//! Primary format: `"RDIC"` v1 (`/DICTS/EN.RDIC`) with 64-byte header,
//! 256-entry prefix bucket table, sorted 16-byte index records with inline
//! 4-byte headword prefixes and UTF-8 headword/POS/definition offsets,
//! bounded 16-slot LRU cache, lowercase + CJK delimiter normalization,
//! English/Japanese conjugation stemming, and longest-prefix matching.
//!
//! Secondary format: uncompressed StarDict `.idx` / `.dict` reader helper
//! (big-endian `u32` offset + length per NUL-terminated key) so standard
//! open-source StarDict packs also work with zero heap allocation.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dict_popup = @import("dict_popup.zig");

pub const default_dict_path: []const u8 = "/DICTS/EN.RDIC";
pub const RDIC_MAGIC: [4]u8 = .{ 'R', 'D', 'I', 'C' };
pub const RDIC_VERSION: u16 = 1;
pub const RDIC_HEADER_SIZE: usize = 64;
pub const RDIC_PREFIX_BUCKETS: usize = 256;
pub const RDIC_BUCKET_SIZE: usize = 8;
pub const RDIC_PREFIX_TABLE_OFFSET: usize = RDIC_HEADER_SIZE;
pub const RDIC_PREFIX_TABLE_SIZE: usize = RDIC_PREFIX_BUCKETS * RDIC_BUCKET_SIZE;
pub const RDIC_MIN_INDEX_OFFSET: usize = RDIC_PREFIX_TABLE_OFFSET + RDIC_PREFIX_TABLE_SIZE;
pub const RDIC_INDEX_RECORD_SIZE: usize = 16;

pub const lru_cache_slots: usize = 16;
pub const max_word_len: usize = dict_popup.max_word_len;
pub const max_def_len: usize = dict_popup.max_def_len;
pub const max_stardict_key_len: usize = 256;
pub const stardict_scan_chunk: usize = 512;

pub const DictError = error{
    IoError,
    InvalidMagic,
    UnsupportedVersion,
    CorruptHeader,
    CorruptIndex,
    CrcMismatch,
    NotOpen,
};

/// Pluggable zero-heap random-access chunk reader (microSD FAT32, QSPI, or ROM slice).
pub const ReadChunkHook = struct {
    ctx: ?*anyopaque = null,
    read_at: *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) bool,

    pub fn read(self: ReadChunkHook, offset: u64, dst: []u8) bool {
        if (dst.len == 0) return true;
        return self.read_at(self.ctx, offset, dst);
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

pub const RdicHeader = struct {
    version: u16 = 0,
    flags: u16 = 0,
    entry_count: u32 = 0,
    index_offset: u32 = 0,
    data_offset: u32 = 0,
    data_size: u32 = 0,
    total_size: u32 = 0,
    crc32: u32 = 0,
    lang_buf: [8]u8 = @splat(0),
    title_buf: [24]u8 = @splat(0),

    pub fn langCode(self: *const RdicHeader) []const u8 {
        return trimNul(&self.lang_buf);
    }

    pub fn title(self: *const RdicHeader) []const u8 {
        return trimNul(&self.title_buf);
    }
};

pub const PrefixBucket = struct {
    start_index: u32 = 0,
    count: u32 = 0,
};

pub const IndexRecord = struct {
    headword_offset: u32 = 0,
    def_offset: u32 = 0,
    word_len: u8 = 0,
    pos: dict_popup.PartOfSpeech = .unknown,
    def_len: u16 = 0,
    word_prefix: [4]u8 = @splat(0),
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

/// Zero-heap `"RDIC"` v1 dictionary reader backed by `ReadChunkHook` with a
/// 16-slot LRU cache and English suffix stemmer fallback.
pub const SdDict = struct {
    hook: ?ReadChunkHook = null,
    header: RdicHeader = .{},
    is_open: bool = false,
    cache: LruCache = .{},

    pub fn init() SdDict {
        return .{};
    }

    /// Validates the 64-byte `"RDIC"` v1 header through `hook` without heap allocation.
    pub fn open(self: *SdDict, hook: ReadChunkHook) DictError!void {
        self.close();
        var raw: [RDIC_HEADER_SIZE]u8 = undefined;
        if (!hook.read(0, &raw)) return error.IoError;

        const hdr = try parseHeader(&raw);
        self.hook = hook;
        self.header = hdr;
        self.is_open = true;
        self.cache.reset();
        self.cache.stats.io_reads = 1;
    }

    pub fn close(self: *SdDict) void {
        self.hook = null;
        self.header = .{};
        self.is_open = false;
        self.cache.reset();
    }

    pub fn clearCache(self: *SdDict) void {
        self.cache.reset();
    }

    pub fn stats(self: *const SdDict) CacheStats {
        return self.cache.stats;
    }

    /// Streams `[32..total_size]` in 256-byte stack chunks and verifies header IEEE CRC-32.
    pub fn verifyIntegrity(self: *SdDict) DictError!void {
        if (!self.is_open) return error.NotOpen;
        const hook = self.hook orelse return error.NotOpen;
        var hasher = std.hash.Crc32.init();
        var buf: [256]u8 = undefined;
        var off: u64 = 32;
        const total: u64 = self.header.total_size;
        while (off < total) {
            const rem: usize = @intCast(@min(@as(u64, buf.len), total - off));
            if (!self.readChecked(hook, off, buf[0..rem])) return error.IoError;
            hasher.update(buf[0..rem]);
            off += rem;
        }
        if (hasher.final() != self.header.crc32) return error.CrcMismatch;
    }

    /// Returns a `dict_popup.DictBackend` vtable bound to this `SdDict` instance.
    pub fn asDictBackend(self: *SdDict) dict_popup.DictBackend {
        return .{
            .ctx = @ptrCast(self),
            .lookup_fn = backendLookup,
        };
    }

    /// Normalizes `raw_word` (trim ASCII + CJK delimiters, ASCII lowercase), checks
    /// the 16-slot LRU cache and RDIC index, and falls back to EN/JA stemming and
    /// longest-prefix matching for unsegmented CJK/Japanese text.
    pub fn lookup(self: *SdDict, raw_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.lookupExact(norm)) |hit| return hit;
        if (hasNonAscii(norm)) {
            if (lookupJapaneseStemmed(self, norm, exactAdapter)) |hit| return hit;
            return self.lookupLongestPrefixNorm(norm);
        }
        return lookupStemmed(self, norm, exactAdapter);
    }

    /// Finds the longest matching headword prefix at the start of `raw_text`
    /// (after trimming leading/trailing ASCII and CJK delimiters), supporting
    /// unsegmented Japanese tap-to-define spans with conjugation fallback.
    pub fn lookupLongestPrefix(self: *SdDict, raw_text: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_text, &norm_buf);
        if (norm.len == 0) return null;
        if (self.lookupExact(norm)) |hit| return hit;
        if (hasNonAscii(norm)) {
            if (lookupJapaneseStemmed(self, norm, exactAdapter)) |hit| return hit;
        }
        return self.lookupLongestPrefixNorm(norm);
    }

    fn lookupLongestPrefixNorm(self: *SdDict, norm: []const u8) ?dict_popup.DictEntry {
        var end = prevUtf8Boundary(norm, norm.len);
        while (end > 0) : (end = prevUtf8Boundary(norm, end)) {
            if (self.lookupExact(norm[0..end])) |hit| return hit;
        }
        if (hasNonAscii(norm)) {
            end = prevUtf8Boundary(norm, norm.len);
            while (end >= 6) : (end = prevUtf8Boundary(norm, end)) {
                if (lookupJapaneseStemmed(self, norm[0..end], exactAdapter)) |hit| return hit;
            }
        }
        return null;
    }

    /// Performs an exact normalized-word lookup (LRU cache -> prefix bucket -> binary search).
    pub fn lookupExact(self: *SdDict, norm_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open or norm_word.len == 0 or norm_word.len > max_word_len) return null;
        if (self.cache.get(norm_word)) |cached| {
            return if (cached.found) cached else null;
        }

        const found_opt = self.searchIndex(norm_word);
        if (found_opt) |entry| {
            self.cache.put(norm_word, entry);
            return entry;
        }
        var miss = dict_popup.DictEntry{ .found = false };
        miss.headword_len = copyTrunc(&miss.headword_buf, norm_word);
        self.cache.put(norm_word, miss);
        return null;
    }

    fn exactAdapter(self: *SdDict, stem: []const u8) ?dict_popup.DictEntry {
        return self.lookupExact(stem);
    }

    fn backendLookup(ctx: *anyopaque, normalized_word: []const u8) ?dict_popup.DictEntry {
        const self: *SdDict = @ptrCast(@alignCast(ctx));
        return self.lookup(normalized_word);
    }

    fn readChecked(self: *SdDict, hook: ReadChunkHook, offset: u64, dst: []u8) bool {
        self.cache.stats.io_reads += 1;
        return hook.read(offset, dst);
    }

    fn readBucket(self: *SdDict, hook: ReadChunkHook, first_byte: u8) ?PrefixBucket {
        var raw: [RDIC_BUCKET_SIZE]u8 = undefined;
        const off: u64 = @as(u64, RDIC_PREFIX_TABLE_OFFSET) +
            @as(u64, first_byte) * @as(u64, RDIC_BUCKET_SIZE);
        if (!self.readChecked(hook, off, &raw)) return null;
        const bucket = PrefixBucket{
            .start_index = std.mem.readInt(u32, raw[0..4], .little),
            .count = std.mem.readInt(u32, raw[4..8], .little),
        };
        if (@as(u64, bucket.start_index) + @as(u64, bucket.count) > @as(u64, self.header.entry_count)) {
            return null;
        }
        return bucket;
    }

    fn readIndexRecord(self: *SdDict, hook: ReadChunkHook, idx: u32) ?IndexRecord {
        if (idx >= self.header.entry_count) return null;
        var raw: [RDIC_INDEX_RECORD_SIZE]u8 = undefined;
        const off: u64 = @as(u64, self.header.index_offset) +
            @as(u64, idx) * @as(u64, RDIC_INDEX_RECORD_SIZE);
        if (!self.readChecked(hook, off, &raw)) return null;
        return IndexRecord{
            .headword_offset = std.mem.readInt(u32, raw[0..4], .little),
            .def_offset = std.mem.readInt(u32, raw[4..8], .little),
            .word_len = raw[8],
            .pos = decodePos(raw[9]),
            .def_len = std.mem.readInt(u16, raw[10..12], .little),
            .word_prefix = raw[12..16].*,
        };
    }

    fn searchIndex(self: *SdDict, norm_word: []const u8) ?dict_popup.DictEntry {
        const hook = self.hook orelse return null;
        if (self.header.entry_count == 0) return null;

        const bucket = self.readBucket(hook, norm_word[0]) orelse return null;
        if (bucket.count == 0) return null;

        var lo: u32 = bucket.start_index;
        var hi: u32 = bucket.start_index + bucket.count;
        var word_buf: [max_word_len]u8 = undefined;

        while (lo < hi) {
            const mid: u32 = lo + (hi - lo) / 2;
            const rec = self.readIndexRecord(hook, mid) orelse return null;
            if (rec.word_len == 0 or rec.word_len > max_word_len) return null;

            const ord = self.compareRecord(hook, norm_word, rec, &word_buf) orelse return null;
            switch (ord) {
                .eq => return self.loadEntry(hook, rec, norm_word),
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return null;
    }

    fn compareRecord(
        self: *SdDict,
        hook: ReadChunkHook,
        query: []const u8,
        rec: IndexRecord,
        word_buf: *[max_word_len]u8,
    ) ?std.math.Order {
        const cmp_len: usize = @min(@as(usize, 4), @min(query.len, @as(usize, rec.word_len)));
        const prefix_ord = std.mem.order(u8, query[0..cmp_len], rec.word_prefix[0..cmp_len]);
        if (prefix_ord != .eq) return prefix_ord;

        // If either word has length <= 4 and the shared prefix matched, length decides order.
        if (query.len <= 4 or rec.word_len <= 4) {
            return std.math.order(query.len, @as(usize, rec.word_len));
        }

        // Both strings are longer than 4 bytes and share the same 4-byte prefix: read headword.
        if (@as(u64, rec.headword_offset) + @as(u64, rec.word_len) > @as(u64, self.header.data_size)) {
            return null;
        }
        const abs_off: u64 = @as(u64, self.header.data_offset) + @as(u64, rec.headword_offset);
        if (!self.readChecked(hook, abs_off, word_buf[0..rec.word_len])) return null;
        return std.mem.order(u8, query, word_buf[0..rec.word_len]);
    }

    fn loadEntry(self: *SdDict, hook: ReadChunkHook, rec: IndexRecord, matched_word: []const u8) ?dict_popup.DictEntry {
        if (@as(u64, rec.def_offset) + @as(u64, rec.def_len) > @as(u64, self.header.data_size)) {
            return null;
        }
        const read_len: usize = @min(@as(usize, rec.def_len), max_def_len);
        var def_buf: [max_def_len]u8 = @splat(0);
        if (read_len > 0) {
            const abs_def: u64 = @as(u64, self.header.data_offset) + @as(u64, rec.def_offset);
            if (!self.readChecked(hook, abs_def, def_buf[0..read_len])) return null;
        }
        return dict_popup.DictEntry.fromSlices(matched_word, rec.pos, def_buf[0..read_len], false);
    }
};

/// Uncompressed StarDict `.idx` + `.dict` zero-heap lookup helper.
/// Parses NUL-terminated UTF-8 keys followed by big-endian `u32` offset + `u32` size.
pub const StarDictReader = struct {
    idx_hook: ?ReadChunkHook = null,
    idx_size: u64 = 0,
    dict_hook: ?ReadChunkHook = null,
    dict_size: u64 = 0,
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
        self.idx_hook = idx_hook;
        self.idx_size = idx_size;
        self.dict_hook = dict_hook;
        self.dict_size = dict_size;
        self.is_open = idx_size > 0 and dict_size > 0;
        self.cache.reset();
    }

    pub fn close(self: *StarDictReader) void {
        self.idx_hook = null;
        self.idx_size = 0;
        self.dict_hook = null;
        self.dict_size = 0;
        self.is_open = false;
        self.cache.reset();
    }

    pub fn stats(self: *const StarDictReader) CacheStats {
        return self.cache.stats;
    }

    /// Returns a `dict_popup.DictBackend` vtable bound to this `StarDictReader`.
    pub fn asDictBackend(self: *StarDictReader) dict_popup.DictBackend {
        return .{
            .ctx = @ptrCast(self),
            .lookup_fn = backendLookup,
        };
    }

    /// Looks up `raw_word` with normalization, LRU cache, and English suffix stemming.
    pub fn lookup(self: *StarDictReader, raw_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open) return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.lookupExact(norm)) |hit| return hit;
        return lookupStemmed(self, norm, exactAdapter);
    }

    /// Exact normalized lookup against uncompressed `.idx` + `.dict`.
    pub fn lookupExact(self: *StarDictReader, norm_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open or norm_word.len == 0 or norm_word.len > max_word_len) return null;
        if (self.cache.get(norm_word)) |cached| {
            return if (cached.found) cached else null;
        }

        const loc = self.scanIdxForWord(norm_word) orelse {
            var miss = dict_popup.DictEntry{ .found = false };
            miss.headword_len = copyTrunc(&miss.headword_buf, norm_word);
            self.cache.put(norm_word, miss);
            return null;
        };

        const entry = self.readDictPayload(norm_word, loc.offset, loc.length) orelse return null;
        self.cache.put(norm_word, entry);
        return entry;
    }

    const IdxLocation = struct {
        offset: u32,
        length: u32,
    };

    fn exactAdapter(self: *StarDictReader, stem: []const u8) ?dict_popup.DictEntry {
        return self.lookupExact(stem);
    }

    fn backendLookup(ctx: *anyopaque, normalized_word: []const u8) ?dict_popup.DictEntry {
        const self: *StarDictReader = @ptrCast(@alignCast(ctx));
        return self.lookup(normalized_word);
    }

    /// Streams `.idx` cleanly in fixed 512-byte chunks so big-endian `u32` zero bytes
    /// are never confused with key NUL terminators. Stops early on sorted order.
    fn scanIdxForWord(self: *StarDictReader, target: []const u8) ?IdxLocation {
        const idx_hook = self.idx_hook orelse return null;
        var win: [stardict_scan_chunk]u8 = undefined;
        var win_file_off: u64 = 0;
        var win_len: usize = 0;
        var cursor: u64 = 0;

        var key_buf: [max_stardict_key_len]u8 = undefined;

        while (cursor < self.idx_size) {
            var key_len: usize = 0;
            var key_overflow = false;
            var found_nul = false;

            while (cursor < self.idx_size) {
                const byte = self.readIdxByte(idx_hook, cursor, &win, &win_file_off, &win_len) orelse return null;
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
            if (cursor + 8 > self.idx_size) return null;

            var meta: [8]u8 = undefined;
            for (0..8) |i| {
                meta[i] = self.readIdxByte(idx_hook, cursor + i, &win, &win_file_off, &win_len) orelse return null;
            }
            cursor += 8;

            if (key_overflow) continue;
            const raw_key = key_buf[0..key_len];
            const ord = starDictCaseOrder(raw_key, target);
            if (ord == .eq) {
                return .{
                    .offset = std.mem.readInt(u32, meta[0..4], .big),
                    .length = std.mem.readInt(u32, meta[4..8], .big),
                };
            }
            // Standard StarDict `.idx` is sorted ascending in ASCII case-insensitive order.
            if (ord == .gt) return null;
        }
        return null;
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

    fn readDictPayload(self: *StarDictReader, headword: []const u8, offset: u32, length: u32) ?dict_popup.DictEntry {
        const dict_hook = self.dict_hook orelse return null;
        if (@as(u64, offset) + @as(u64, length) > self.dict_size) return null;
        const read_len: usize = @min(@as(usize, length), max_def_len);
        var buf: [max_def_len]u8 = @splat(0);
        if (read_len > 0) {
            self.cache.stats.io_reads += 1;
            if (!dict_hook.read(offset, buf[0..read_len])) return null;
        }
        const parsed = parseLeadingPos(buf[0..read_len]);
        return dict_popup.DictEntry.fromSlices(headword, parsed.pos, parsed.def, false);
    }
};

/// Parses and validates a 64-byte `"RDIC"` v1 header buffer.
pub fn parseHeader(raw: *const [RDIC_HEADER_SIZE]u8) DictError!RdicHeader {
    if (!std.mem.eql(u8, raw[0..4], &RDIC_MAGIC)) return error.InvalidMagic;
    const version = std.mem.readInt(u16, raw[4..6], .little);
    if (version != RDIC_VERSION) return error.UnsupportedVersion;

    const flags = std.mem.readInt(u16, raw[6..8], .little);
    const entry_count = std.mem.readInt(u32, raw[8..12], .little);
    const index_offset = std.mem.readInt(u32, raw[12..16], .little);
    const data_offset = std.mem.readInt(u32, raw[16..20], .little);
    const data_size = std.mem.readInt(u32, raw[20..24], .little);
    const total_size = std.mem.readInt(u32, raw[24..28], .little);
    const crc32 = std.mem.readInt(u32, raw[28..32], .little);

    if (index_offset < RDIC_MIN_INDEX_OFFSET) return error.CorruptHeader;
    const index_bytes: u64 = @as(u64, entry_count) * @as(u64, RDIC_INDEX_RECORD_SIZE);
    if (@as(u64, index_offset) + index_bytes > @as(u64, data_offset)) return error.CorruptHeader;
    if (@as(u64, data_offset) + @as(u64, data_size) > @as(u64, total_size)) return error.CorruptHeader;

    var hdr = RdicHeader{
        .version = version,
        .flags = flags,
        .entry_count = entry_count,
        .index_offset = index_offset,
        .data_offset = data_offset,
        .data_size = data_size,
        .total_size = total_size,
        .crc32 = crc32,
    };
    @memcpy(&hdr.lang_buf, raw[32..40]);
    @memcpy(&hdr.title_buf, raw[40..64]);
    return hdr;
}

/// Normalizes a raw word by stripping leading/trailing ASCII punctuation and
/// CJK delimiters (brackets, quotes, fullwidth punctuation/space) and folding
/// ASCII uppercase to lowercase.
pub fn normalizeWord(raw: []const u8, out: []u8) []const u8 {
    var s: usize = 0;
    var e: usize = raw.len;
    while (s < e) {
        if (raw[s] < 0x80) {
            if (std.ascii.isAlphabetic(raw[s])) break;
            s += 1;
        } else if (e - s >= 3 and isCjkDelimiter3(raw[s .. s + 3])) {
            s += 3;
        } else {
            break;
        }
    }
    while (e > s) {
        if (raw[e - 1] < 0x80) {
            if (std.ascii.isAlphabetic(raw[e - 1])) break;
            e -= 1;
        } else if (e - s >= 3 and isCjkDelimiter3(raw[e - 3 .. e])) {
            e -= 3;
        } else {
            break;
        }
    }
    const trimmed = raw[s..e];
    const n = ui_gfx.utf8SafeLen(trimmed[0..@min(trimmed.len, out.len)]);
    for (0..n) |i| {
        out[i] = std.ascii.toLower(trimmed[i]);
    }
    return out[0..n];
}

fn isCjkDelimiter3(seq: []const u8) bool {
    if (seq.len < 3) return false;
    // U+3000..U+3002 (space, ideographic comma/period), U+300A..U+3011 (CJK brackets),
    // U+30FB (katakana middle dot), U+FF01/FF08/FF09/FF0C/FF0E/FF1F (fullwidth punct).
    const delims = [_][3]u8{
        .{ 0xE3, 0x80, 0x80 }, .{ 0xE3, 0x80, 0x81 }, .{ 0xE3, 0x80, 0x82 },
        .{ 0xE3, 0x80, 0x8A }, .{ 0xE3, 0x80, 0x8B }, .{ 0xE3, 0x80, 0x8C },
        .{ 0xE3, 0x80, 0x8D }, .{ 0xE3, 0x80, 0x8E }, .{ 0xE3, 0x80, 0x8F },
        .{ 0xE3, 0x80, 0x90 }, .{ 0xE3, 0x80, 0x91 }, .{ 0xE3, 0x83, 0xBB },
        .{ 0xEF, 0xBC, 0x81 }, .{ 0xEF, 0xBC, 0x88 }, .{ 0xEF, 0xBC, 0x89 },
        .{ 0xEF, 0xBC, 0x8C }, .{ 0xEF, 0xBC, 0x8E }, .{ 0xEF, 0xBC, 0x9F },
    };
    for (delims) |d| {
        if (seq[0] == d[0] and seq[1] == d[1] and seq[2] == d[2]) return true;
    }
    return false;
}

fn hasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

fn prevUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

fn decodePos(raw: u8) dict_popup.PartOfSpeech {
    return switch (raw) {
        1 => .noun,
        2 => .verb,
        3 => .adjective,
        4 => .adverb,
        5 => .conjunction,
        else => .unknown,
    };
}

const ParsedPosDef = struct {
    pos: dict_popup.PartOfSpeech,
    def: []const u8,
};

fn parseLeadingPos(text: []const u8) ParsedPosDef {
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

fn starDictCaseOrder(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca < cb) return .lt;
        if (ca > cb) return .gt;
    }
    return std.math.order(a.len, b.len);
}

fn lookupStemmed(
    ctx: anytype,
    norm: []const u8,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
) ?dict_popup.DictEntry {
    var stem_buf: [max_word_len]u8 = @splat(0);

    // -ies / -ied / -ier -> -y; -iest -> -y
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

    // -ves -> -f or -fe (e.g. wolves -> wolf, knives -> knife)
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

            // Restore silent 'e' (e.g. resolving -> resolve, glided -> glide).
            if (stem.len + 1 <= stem_buf.len) {
                @memcpy(stem_buf[0..stem.len], stem);
                stem_buf[stem.len] = 'e';
                if (exact_fn(ctx, stem_buf[0 .. stem.len + 1])) |hit| return markStemmed(hit);
            }

            // Collapse doubled trailing consonant (e.g. running -> run, stopped -> stop).
            if (stem.len >= 3 and stem[stem.len - 1] == stem[stem.len - 2]) {
                if (exact_fn(ctx, stem[0 .. stem.len - 1])) |hit| return markStemmed(hit);
            }
        }
    }
    return null;
}

fn tryCandidate(
    ctx: anytype,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
    base: []const u8,
    tail: []const u8,
    buf: *[max_word_len]u8,
) ?dict_popup.DictEntry {
    if (base.len == 0 or base.len + tail.len > buf.len) return null;
    @memcpy(buf[0..base.len], base);
    @memcpy(buf[base.len .. base.len + tail.len], tail);
    if (exact_fn(ctx, buf[0 .. base.len + tail.len])) |hit| return markStemmed(hit);
    return null;
}

fn lookupJapaneseStemmed(
    ctx: anytype,
    norm: []const u8,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
) ?dict_popup.DictEntry {
    var buf: [max_word_len]u8 = @splat(0);

    // Polite verb endings: mashita, masen, mashite, masu (3-byte hiragana UTF-8).
    const polite_sufs = [_][]const u8{
        "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f", // mashita
        "\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93", // masen
        "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\xa6", // mashite
        "\xe3\x81\xbe\xe3\x81\x99", // masu
    };
    const godan_i_to_u = [_]struct { i_kana: [3]u8, u_kana: [3]u8 }{
        .{ .i_kana = .{ 0xE3, 0x81, 0x84 }, .u_kana = .{ 0xE3, 0x81, 0x86 } }, // i -> u
        .{ .i_kana = .{ 0xE3, 0x81, 0x8D }, .u_kana = .{ 0xE3, 0x81, 0x8F } }, // ki -> ku
        .{ .i_kana = .{ 0xE3, 0x81, 0x8E }, .u_kana = .{ 0xE3, 0x81, 0x90 } }, // gi -> gu
        .{ .i_kana = .{ 0xE3, 0x81, 0x97 }, .u_kana = .{ 0xE3, 0x81, 0x99 } }, // shi -> su
        .{ .i_kana = .{ 0xE3, 0x81, 0xA1 }, .u_kana = .{ 0xE3, 0x81, 0xA4 } }, // chi -> tsu
        .{ .i_kana = .{ 0xE3, 0x81, 0xAB }, .u_kana = .{ 0xE3, 0x81, 0xAC } }, // ni -> nu
        .{ .i_kana = .{ 0xE3, 0x81, 0xB3 }, .u_kana = .{ 0xE3, 0x81, 0xB6 } }, // bi -> bu
        .{ .i_kana = .{ 0xE3, 0x81, 0xBF }, .u_kana = .{ 0xE3, 0x82, 0x80 } }, // mi -> mu
        .{ .i_kana = .{ 0xE3, 0x82, 0x8A }, .u_kana = .{ 0xE3, 0x82, 0x8B } }, // ri -> ru
    };
    const kana_ru = "\xe3\x82\x8b";
    const kana_i = "\xe3\x81\x84";
    const kana_shi = "\xe3\x81\x97";

    for (polite_sufs) |suf| {
        if (norm.len > suf.len and std.mem.endsWith(u8, norm, suf)) {
            const stem = norm[0 .. norm.len - suf.len];
            // Ichidan verb: stem + ru (tabemasu -> taberu).
            if (tryCandidate(ctx, exact_fn, stem, kana_ru, &buf)) |hit| return hit;
            // Godan continuative stem: i-row -> u-row (yomimashita -> yomu, kakimashita -> kaku).
            if (stem.len >= 3) {
                const last3 = stem[stem.len - 3 ..];
                for (godan_i_to_u) |pair| {
                    if (std.mem.eql(u8, last3, &pair.i_kana)) {
                        if (tryCandidate(ctx, exact_fn, stem[0 .. stem.len - 3], &pair.u_kana, &buf)) |hit| return hit;
                    }
                }
                // Suru-verb stem ending in shi -> bare verbal noun.
                if (stem.len > 3 and std.mem.eql(u8, last3, kana_shi)) {
                    if (exact_fn(ctx, stem[0 .. stem.len - 3])) |hit| return markStemmed(hit);
                }
            }
            if (exact_fn(ctx, stem)) |hit| return markStemmed(hit);
        }
    }

    // i-adjective conjugations: katta, kunai, kute, ku, sa -> + i (utsukushiku -> utsukushii).
    const adj_sufs = [_][]const u8{
        "\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", // katta
        "\xe3\x81\x8f\xe3\x81\xaa\xe3\x81\x84", // kunai
        "\xe3\x81\x8f\xe3\x81\xa6", // kute
        "\xe3\x81\x8f", // ku
        "\xe3\x81\x95", // sa
    };
    for (adj_sufs) |suf| {
        if (norm.len > suf.len and std.mem.endsWith(u8, norm, suf)) {
            if (tryCandidate(ctx, exact_fn, norm[0 .. norm.len - suf.len], kana_i, &buf)) |hit| return hit;
        }
    }

    // Plain past/te-form euphonic stems (onbin) & ichidan te/ta.
    const onbin_rules = [_]struct { suf: []const u8, tails: []const []const u8 }{
        .{ .suf = "\xe3\x81\xa3\xe3\x81\x9f", .tails = &.{ "\xe3\x81\x86", "\xe3\x81\xa4", kana_ru } }, // tta
        .{ .suf = "\xe3\x81\xa3\xe3\x81\xa6", .tails = &.{ "\xe3\x81\x86", "\xe3\x81\xa4", kana_ru } }, // tte
        .{ .suf = "\xe3\x82\x93\xe3\x81\xa0", .tails = &.{ "\xe3\x82\x80", "\xe3\x81\xb6", "\xe3\x81\xac" } }, // nda
        .{ .suf = "\xe3\x82\x93\xe3\x81\xa7", .tails = &.{ "\xe3\x82\x80", "\xe3\x81\xb6", "\xe3\x81\xac" } }, // nde
        .{ .suf = "\xe3\x81\x84\xe3\x81\x9f", .tails = &.{"\xe3\x81\x8f"} }, // ita -> ku
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa6", .tails = &.{"\xe3\x81\x8f"} }, // ite -> ku
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa0", .tails = &.{"\xe3\x81\x90"} }, // ida -> gu
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa7", .tails = &.{"\xe3\x81\x90"} }, // ide -> gu
        .{ .suf = "\xe3\x81\x97\xe3\x81\x9f", .tails = &.{ "\xe3\x81\x99", "" } }, // shita
        .{ .suf = "\xe3\x81\x97\xe3\x81\xa6", .tails = &.{ "\xe3\x81\x99", "" } }, // shite
        .{ .suf = "\xe3\x81\xa6", .tails = &.{kana_ru} }, // te (ichidan)
        .{ .suf = "\xe3\x81\x9f", .tails = &.{kana_ru} }, // ta (ichidan)
    };
    for (onbin_rules) |rule| {
        if (norm.len > rule.suf.len and std.mem.endsWith(u8, norm, rule.suf)) {
            const stem = norm[0 .. norm.len - rule.suf.len];
            for (rule.tails) |t| {
                if (t.len == 0) {
                    if (exact_fn(ctx, stem)) |hit| return markStemmed(hit);
                } else if (tryCandidate(ctx, exact_fn, stem, t, &buf)) |hit| {
                    return hit;
                }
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

fn trimNul(buf: []const u8) []const u8 {
    for (buf, 0..) |b, i| {
        if (b == 0) return buf[0..i];
    }
    return buf;
}

const copyTrunc = ui_gfx.copyUtf8Trunc;

test "sd_dict RDIC v1 open, integrity check, exact lookup, stemming, and DictPopup integration" {
    const items = [_]TestPackItem{
        .{ .word = "arc", .pos = .noun, .def = "A curved line segment." },
        .{ .word = "arch", .pos = .noun, .def = "A curved symmetrical structure." },
        .{ .word = "carry", .pos = .verb, .def = "To support and move from one place to another." },
        .{ .word = "epilogue", .pos = .noun, .def = "A closing section at the end of a book." },
        .{ .word = "glide", .pos = .verb, .def = "To move with a smooth, quiet motion." },
        .{ .word = "melange", .pos = .noun, .def = "A varied mixture or medley." },
        .{ .word = "run", .pos = .verb, .def = "To move swiftly on foot." },
        .{ .word = "wolf", .pos = .noun, .def = "A wild carnivorous canine." },
    };

    const pack = try buildTestRdicPack(std.testing.allocator, &items);
    defer std.testing.allocator.free(pack);

    const src = SliceChunkSource{ .data = pack };
    var dict = SdDict.init();
    try dict.open(src.hook());
    try dict.verifyIntegrity();
    try std.testing.expectEqualStrings("en", dict.header.langCode());
    try std.testing.expectEqualStrings("Test Pack", dict.header.title());

    // Exact matches (short <= 4 bytes and long > 4 bytes).
    const arc = dict.lookup("ARC!") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("arc", arc.headword());
    try std.testing.expectEqual(dict_popup.PartOfSpeech.noun, arc.pos);
    try std.testing.expect(!arc.was_stemmed);

    const mel = dict.lookup("\"Melange,\"") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("melange", mel.headword());
    try std.testing.expectEqualStrings("A varied mixture or medley.", mel.definition());

    // Stemming: -ied -> -y, -ves -> -f, silent -e, doubled consonant.
    const carried = dict.lookup("carried") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("carry", carried.headword());
    try std.testing.expect(carried.was_stemmed);

    const wolves = dict.lookup("wolves") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("wolf", wolves.headword());
    try std.testing.expect(wolves.was_stemmed);

    const glided = dict.lookup("glided") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("glide", glided.headword());
    try std.testing.expect(glided.was_stemmed);

    const running = dict.lookup("running") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("run", running.headword());
    try std.testing.expect(running.was_stemmed);

    // Miss returns null.
    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("nonexistent"));

    // Drop-in integration with DictPopup via DictBackend vtable.
    var popup = dict_popup.DictPopup.init(dict.asDictBackend());
    try std.testing.expect(popup.openForWord("Epilogue", 400, 500, 1072, 1448));
    try std.testing.expectEqualStrings("epilogue", popup.entry.headword());
    try std.testing.expectEqualStrings("A closing section at the end of a book.", popup.entry.definition());
}

test "sd_dict 16-slot LRU cache hits and deterministic eviction" {
    const items = [_]TestPackItem{
        .{ .word = "w00", .pos = .noun, .def = "def00" },
        .{ .word = "w01", .pos = .noun, .def = "def01" },
        .{ .word = "w02", .pos = .noun, .def = "def02" },
        .{ .word = "w03", .pos = .noun, .def = "def03" },
        .{ .word = "w04", .pos = .noun, .def = "def04" },
        .{ .word = "w05", .pos = .noun, .def = "def05" },
        .{ .word = "w06", .pos = .noun, .def = "def06" },
        .{ .word = "w07", .pos = .noun, .def = "def07" },
        .{ .word = "w08", .pos = .noun, .def = "def08" },
        .{ .word = "w09", .pos = .noun, .def = "def09" },
        .{ .word = "w10", .pos = .noun, .def = "def10" },
        .{ .word = "w11", .pos = .noun, .def = "def11" },
        .{ .word = "w12", .pos = .noun, .def = "def12" },
        .{ .word = "w13", .pos = .noun, .def = "def13" },
        .{ .word = "w14", .pos = .noun, .def = "def14" },
        .{ .word = "w15", .pos = .noun, .def = "def15" },
        .{ .word = "w16", .pos = .noun, .def = "def16" },
        .{ .word = "w17", .pos = .noun, .def = "def17" },
    };

    const pack = try buildTestRdicPack(std.testing.allocator, &items);
    defer std.testing.allocator.free(pack);

    const src = SliceChunkSource{ .data = pack };
    var dict = SdDict.init();
    try dict.open(src.hook());

    // Fill all 16 slots.
    for (items[0..16]) |it| {
        const hit = dict.lookupExact(it.word) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(it.def, hit.definition());
    }
    try std.testing.expectEqual(@as(u32, 0), dict.stats().evictions);

    // Touch w00 so w01 becomes LRU; verify zero additional IO reads on cache hit.
    const reads_before = dict.stats().io_reads;
    const hit0 = dict.lookupExact("w00") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("def00", hit0.definition());
    try std.testing.expectEqual(reads_before, dict.stats().io_reads);
    try std.testing.expectEqual(@as(u32, 1), dict.stats().hits);

    // Insert w16 -> must evict w01 (not w00).
    _ = dict.lookupExact("w16") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), dict.stats().evictions);

    // w00 must still be cached (zero IO reads).
    const reads_after = dict.stats().io_reads;
    _ = dict.lookupExact("w00") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(reads_after, dict.stats().io_reads);
}

test "sd_dict rejects corrupt RDIC header and CRC mismatch" {
    const items = [_]TestPackItem{
        .{ .word = "alpha", .pos = .noun, .def = "First Greek letter." },
    };
    const pack = try buildTestRdicPack(std.testing.allocator, &items);
    defer std.testing.allocator.free(pack);

    // Corrupt magic.
    var bad_magic = try std.testing.allocator.dupe(u8, pack);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] = 'X';
    const bad_src = SliceChunkSource{ .data = bad_magic };
    var dict = SdDict.init();
    try std.testing.expectError(error.InvalidMagic, dict.open(bad_src.hook()));

    // Corrupt payload byte -> CRC mismatch.
    var bad_crc = try std.testing.allocator.dupe(u8, pack);
    defer std.testing.allocator.free(bad_crc);
    bad_crc[bad_crc.len - 1] ^= 0xFF;
    const crc_src = SliceChunkSource{ .data = bad_crc };
    try dict.open(crc_src.hook());
    try std.testing.expectError(error.CrcMismatch, dict.verifyIntegrity());
}

test "sd_dict StarDict .idx/.dict zero-heap lookup, POS extraction, and DictBackend integration" {
    const items = [_]TestPackItem{
        .{ .word = "almanac", .pos = .noun, .def = "n. An annual calendar containing data and forecasts." },
        .{ .word = "beacon", .pos = .noun, .def = "n. A guiding light or signal on a high point." },
        .{ .word = "kindle", .pos = .verb, .def = "v. To light or set on fire; to arouse an emotion." },
        .{ .word = "zenith", .pos = .noun, .def = "n. The highest point reached in the heavens." },
    };
    const sd = try buildTestStarDict(std.testing.allocator, &items);
    defer std.testing.allocator.free(sd.idx);
    defer std.testing.allocator.free(sd.dict);

    const idx_src = SliceChunkSource{ .data = sd.idx };
    const dict_src = SliceChunkSource{ .data = sd.dict };
    var reader = StarDictReader.init();
    reader.open(idx_src.hook(), sd.idx.len, dict_src.hook(), sd.dict.len);

    const b = reader.lookup("Beacon!") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("beacon", b.headword());
    try std.testing.expectEqual(dict_popup.PartOfSpeech.noun, b.pos);
    try std.testing.expectEqualStrings("A guiding light or signal on a high point.", b.definition());

    // Stemming over StarDict ("kindling" -> "kindle").
    const k = reader.lookup("kindling") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("kindle", k.headword());
    try std.testing.expectEqual(dict_popup.PartOfSpeech.verb, k.pos);
    try std.testing.expect(k.was_stemmed);

    // Cache hit uses zero additional reads.
    const io_before = reader.stats().io_reads;
    _ = reader.lookupExact("beacon") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(io_before, reader.stats().io_reads);

    // Drop-in DictPopup backend check.
    var popup = dict_popup.DictPopup.init(reader.asDictBackend());
    try std.testing.expect(popup.openForWord("zenith", 300, 300, 1072, 1448));
    try std.testing.expectEqualStrings("The highest point reached in the heavens.", popup.entry.definition());
}

test "sd_dict empty pack and failing I/O hook handled cleanly" {
    const empty_pack = try buildTestRdicPack(std.testing.allocator, &.{});
    defer std.testing.allocator.free(empty_pack);
    const empty_src = SliceChunkSource{ .data = empty_pack };
    var dict = SdDict.init();
    try dict.open(empty_src.hook());
    try dict.verifyIntegrity();
    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("anything"));

    const FailIo = struct {
        fn read(_: ?*anyopaque, _: u64, _: []u8) bool {
            return false;
        }
    };
    try std.testing.expectError(error.IoError, dict.open(.{ .read_at = FailIo.read }));
    try std.testing.expect(!dict.is_open);
    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("arc"));
}

test "sd_dict RDIC v1 Japanese tap-to-define 8/8 conjugation, CJK delimiters, and longest-prefix" {
    // Entries sorted strictly by UTF-8 bytes:
    //   utsukushii (E7 BE 8E), yomu (E8 AA AD), kaku (E6 9B B8),
    //   nihongo (E6 97 A5), denshi shoseki (E9 9B BB), taberu (E9 A3 9F).
    const items = [_]TestPackItem{
        .{ .word = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", .pos = .noun, .def = "Japanese language." },
        .{ .word = "\xe6\x9b\xb8\xe3\x81\x8f", .pos = .verb, .def = "To write." },
        .{ .word = "\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", .pos = .adjective, .def = "Beautiful." },
        .{ .word = "\xe8\xaa\xad\xe3\x82\x80", .pos = .verb, .def = "To read." },
        .{ .word = "\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", .pos = .noun, .def = "Electronic book (e-book)." },
        .{ .word = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", .pos = .verb, .def = "To eat." },
    };

    const pack = try buildTestRdicPack(std.testing.allocator, &items);
    defer std.testing.allocator.free(pack);

    const src = SliceChunkSource{ .data = pack };
    var dict = SdDict.init();
    try dict.open(src.hook());
    try dict.verifyIntegrity();

    // 1. Exact kanji headword: nihongo
    const c1 = dict.lookup("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", c1.headword());
    try std.testing.expect(!c1.was_stemmed);

    // 2. CJK brackets + unsegmented phrase: [nihongo no hon] -> nihongo
    const c2 = dict.lookup("\xe3\x80\x8c\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x81\xae\xe6\x9c\xac\xe3\x80\x8d") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", c2.headword());
    try std.testing.expectEqualStrings("Japanese language.", c2.definition());

    // 3. Unsegmented sentence longest-prefix: denshi-shoseki wo yomu -> denshi-shoseki
    const c3 = dict.lookupLongestPrefix("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xe3\x82\x92\xe8\xaa\xad\xe3\x82\x80") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", c3.headword());

    // 4. Godan polite past (mi -> mu): yomimashita -> yomu
    const c4 = dict.lookup("\xe8\xaa\xad\xe3\x81\xbf\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", c4.headword());
    try std.testing.expect(c4.was_stemmed);

    // 5. Godan polite past + CJK period (ki -> ku): kakimashita. -> kaku
    const c5 = dict.lookup("\xe6\x9b\xb8\xe3\x81\x8d\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f\xe3\x80\x82") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x9b\xb8\xe3\x81\x8f", c5.headword());
    try std.testing.expect(c5.was_stemmed);

    // 6. Ichidan polite (masu -> ru): tabemasu -> taberu
    const c6 = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xbe\xe3\x81\x99") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", c6.headword());
    try std.testing.expect(c6.was_stemmed);

    // 7. i-adjective adverbial (ku -> i): utsukushiku -> utsukushii
    const c7 = dict.lookup("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x8f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", c7.headword());
    try std.testing.expect(c7.was_stemmed);

    // 8. i-adjective past (katta -> i): utsukushikatta -> utsukushii
    const c8 = dict.lookup("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", c8.headword());
    try std.testing.expect(c8.was_stemmed);

    // Extra forms: polite negative (tabemasen), te-form (tabete), onbin past (yonda), fullwidth parens.
    const neg = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", neg.headword());
    const te = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xa6") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", te.headword());
    const nda = dict.lookup("\xe8\xaa\xad\xe3\x82\x93\xe3\x81\xa0") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", nda.headword());
    const par = dict.lookup("\xef\xbc\x88\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xef\xbc\x89") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", par.headword());

    // Genuine miss still returns null cleanly.
    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("\xe6\x9c\xaa\xe7\x9f\xa5\xe3\x81\xae\xe8\xaa\x9e"));
}

const TestPackItem = struct {
    word: []const u8,
    pos: dict_popup.PartOfSpeech,
    def: []const u8,
};

fn buildTestRdicPack(allocator: std.mem.Allocator, items: []const TestPackItem) ![]u8 {
    const index_offset: u32 = RDIC_MIN_INDEX_OFFSET;
    const index_size: u32 = @intCast(items.len * RDIC_INDEX_RECORD_SIZE);
    const data_offset: u32 = index_offset + index_size;

    var data_size: u32 = 0;
    for (items) |it| {
        data_size += @intCast(it.word.len + it.def.len);
    }
    const total_size: u32 = data_offset + data_size;

    const buf = try allocator.alloc(u8, total_size);
    @memset(buf, 0);

    @memcpy(buf[0..4], &RDIC_MAGIC);
    std.mem.writeInt(u16, buf[4..6], RDIC_VERSION, .little);
    std.mem.writeInt(u16, buf[6..8], 0, .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(items.len), .little);
    std.mem.writeInt(u32, buf[12..16], index_offset, .little);
    std.mem.writeInt(u32, buf[16..20], data_offset, .little);
    std.mem.writeInt(u32, buf[20..24], data_size, .little);
    std.mem.writeInt(u32, buf[24..28], total_size, .little);
    @memcpy(buf[32..34], "en");
    @memcpy(buf[40..49], "Test Pack");

    var bucket_start: [256]u32 = @splat(0);
    var bucket_count: [256]u32 = @splat(0);
    var cur_data: u32 = 0;

    for (items, 0..) |it, idx| {
        const fb = it.word[0];
        if (bucket_count[fb] == 0) {
            bucket_start[fb] = @intCast(idx);
        }
        bucket_count[fb] += 1;

        const hw_off = cur_data;
        @memcpy(buf[data_offset + hw_off .. data_offset + hw_off + it.word.len], it.word);
        cur_data += @intCast(it.word.len);

        const def_off = cur_data;
        @memcpy(buf[data_offset + def_off .. data_offset + def_off + it.def.len], it.def);
        cur_data += @intCast(it.def.len);

        const rec_off: usize = index_offset + idx * RDIC_INDEX_RECORD_SIZE;
        std.mem.writeInt(u32, buf[rec_off..][0..4], hw_off, .little);
        std.mem.writeInt(u32, buf[rec_off + 4 ..][0..4], def_off, .little);
        buf[rec_off + 8] = @intCast(it.word.len);
        buf[rec_off + 9] = @backingInt(it.pos);
        std.mem.writeInt(u16, buf[rec_off + 10 ..][0..2], @intCast(it.def.len), .little);
        const plen = @min(it.word.len, 4);
        @memcpy(buf[rec_off + 12 .. rec_off + 12 + plen], it.word[0..plen]);
    }

    for (0..256) |b| {
        const boff = RDIC_PREFIX_TABLE_OFFSET + b * RDIC_BUCKET_SIZE;
        std.mem.writeInt(u32, buf[boff..][0..4], bucket_start[b], .little);
        std.mem.writeInt(u32, buf[boff + 4 ..][0..4], bucket_count[b], .little);
    }

    const crc = std.hash.Crc32.hash(buf[32..total_size]);
    std.mem.writeInt(u32, buf[28..32], crc, .little);
    return buf;
}

fn buildTestStarDict(
    allocator: std.mem.Allocator,
    items: []const TestPackItem,
) !struct { idx: []u8, dict: []u8 } {
    var idx_len: usize = 0;
    var dict_len: usize = 0;
    for (items) |it| {
        idx_len += it.word.len + 1 + 8;
        dict_len += it.def.len;
    }
    const idx = try allocator.alloc(u8, idx_len);
    const dict = try allocator.alloc(u8, dict_len);
    var io: usize = 0;
    var do: usize = 0;
    for (items) |it| {
        @memcpy(idx[io .. io + it.word.len], it.word);
        io += it.word.len;
        idx[io] = 0;
        io += 1;
        std.mem.writeInt(u32, idx[io..][0..4], @intCast(do), .big);
        io += 4;
        std.mem.writeInt(u32, idx[io..][0..4], @intCast(it.def.len), .big);
        io += 4;

        @memcpy(dict[do .. do + it.def.len], it.def);
        do += it.def.len;
    }
    return .{ .idx = idx, .dict = dict };
}
