//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, freestanding microSD binary dictionary loader implementing
//! `dict_popup.DictBackend` via pluggable `ReadChunkHook` / ranged block cache.
//!
//! Primary format: `"RDIC"` v1/v2 (`/DICTS/EN.RDIC`, `/DICTS/JA.RDIC`) with
//! 64-byte header, 256-entry prefix bucket table (v1 byte-0 or v2 2-byte hash
//! for even CJK distribution), sorted 16-byte index records with inline 4-byte
//! prefixes, optional rich reading/pitch/512 B payload, bounded 16-slot LRU
//! cache, UTF-8/CJK/STEM tokenizer, EN/JA stemming, and longest-prefix matching.
//!
//! Secondary format: streaming StarDict `.ifo`/`.idx`/`.dict` (`StarDictReader`)
//! plus cascading `MultiDictRouter` across multi-language packs and STEM fallback.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dict_popup = @import("dict_popup.zig");
const sd_dict_ja = @import("sd_dict_ja.zig");
pub const tokenizer = @import("dict_tokenizer.zig");
pub const stardict_stream = @import("stardict_stream.zig");

comptime {
    _ = tokenizer;
    _ = stardict_stream;
}

const hasNonAscii = sd_dict_ja.hasNonAscii;
const prevUtf8Boundary = sd_dict_ja.prevUtf8Boundary;
const lookupJapaneseStemmed = sd_dict_ja.lookupJapaneseStemmed;

pub const ReadChunkHook = stardict_stream.ReadChunkHook;
pub const ReadRangeHook = stardict_stream.ReadRangeHook;
pub const SliceChunkSource = stardict_stream.SliceChunkSource;
pub const BlockCacheChunkSource = stardict_stream.BlockCacheChunkSource;
pub const CacheStats = stardict_stream.CacheStats;
pub const LruCache = stardict_stream.LruCache;
pub const StarDictIfo = stardict_stream.StarDictIfo;
pub const parseStarDictIfo = stardict_stream.parseStarDictIfo;
pub const StarDictReader = stardict_stream.StarDictReader;

pub const RichDictEntry = tokenizer.RichDictEntry;
pub const TokenKind = tokenizer.TokenKind;
pub const TokenSpan = tokenizer.TokenSpan;
pub const DictPackFormat = tokenizer.DictPackFormat;
pub const DictPackInfo = tokenizer.DictPackInfo;
pub const normalizeWord = tokenizer.normalizeWord;
pub const extractTokenAtOffset = tokenizer.extractTokenAtOffset;
pub const tokenizeLine = tokenizer.tokenizeLine;
pub const lookupStemFallback = tokenizer.lookupStemFallback;
pub const classifyDictFilename = tokenizer.classifyDictFilename;

pub const default_dicts_dir: []const u8 = "/DICTS";
pub const default_dict_path: []const u8 = "/DICTS/EN.RDIC";
pub const default_ja_dict_path: []const u8 = "/DICTS/JA.RDIC";
pub const max_full_def_len: usize = 1024;
pub const max_scanned_dicts: usize = 16;
pub const RDIC_MAGIC: [4]u8 = .{ 'R', 'D', 'I', 'C' };
pub const RDIC_VERSION: u16 = 1;
pub const RDIC_VERSION_V2: u16 = 2;
pub const RDIC_FLAG_HASH2_BUCKETS: u16 = 0x0001;
pub const RDIC_FLAG_RICH_PAYLOAD: u16 = 0x0002;
pub const RDIC_HEADER_SIZE: usize = 64;
pub const RDIC_PREFIX_BUCKETS: usize = 256;
pub const RDIC_BUCKET_SIZE: usize = 8;
pub const RDIC_PREFIX_TABLE_OFFSET: usize = RDIC_HEADER_SIZE;
pub const RDIC_PREFIX_TABLE_SIZE: usize = RDIC_PREFIX_BUCKETS * RDIC_BUCKET_SIZE;
pub const RDIC_MIN_INDEX_OFFSET: usize = RDIC_PREFIX_TABLE_OFFSET + RDIC_PREFIX_TABLE_SIZE;
pub const RDIC_INDEX_RECORD_SIZE: usize = 16;

pub const lru_cache_slots: usize = stardict_stream.lru_cache_slots;
pub const max_word_len: usize = dict_popup.max_word_len;
pub const max_def_len: usize = dict_popup.max_def_len;
pub const max_stardict_key_len: usize = stardict_stream.max_stardict_key_len;
pub const stardict_scan_chunk: usize = stardict_stream.stardict_scan_chunk;
pub const max_router_packs: usize = 4;

/// Full-length dictionary entry supporting `>= 1024 B` definitions (`RA8FW-2557`)
/// without 192 B / 512 B truncation.
pub const FullDictEntry = struct {
    headword_buf: [max_word_len]u8 = @splat(0),
    headword_len: u8 = 0,
    reading_buf: [tokenizer.max_reading_len]u8 = @splat(0),
    reading_len: u8 = 0,
    pitch_accent: i8 = -1,
    pos: dict_popup.PartOfSpeech = .unknown,
    def_buf: [max_full_def_len]u8 = @splat(0),
    def_len: u16 = 0,
    found: bool = false,
    was_stemmed: bool = false,

    pub fn headword(self: *const FullDictEntry) []const u8 {
        return self.headword_buf[0..self.headword_len];
    }

    pub fn reading(self: *const FullDictEntry) []const u8 {
        return self.reading_buf[0..self.reading_len];
    }

    pub fn definition(self: *const FullDictEntry) []const u8 {
        return self.def_buf[0..self.def_len];
    }

    pub fn fromSlices(
        word: []const u8,
        rd: []const u8,
        pitch: i8,
        pos: dict_popup.PartOfSpeech,
        def: []const u8,
        stemmed: bool,
    ) FullDictEntry {
        var e = FullDictEntry{
            .pitch_accent = pitch,
            .pos = pos,
            .found = true,
            .was_stemmed = stemmed,
        };
        e.headword_len = copyTrunc(&e.headword_buf, word);
        e.reading_len = copyTrunc(&e.reading_buf, rd);
        const dn = ui_gfx.utf8SafeLen(def[0..@min(def.len, max_full_def_len)]);
        if (dn > 0) @memcpy(e.def_buf[0..dn], def[0..dn]);
        e.def_len = @intCast(dn);
        return e;
    }

    pub fn toDictEntry(self: *const FullDictEntry) dict_popup.DictEntry {
        if (!self.found) return .{ .found = false };
        return dict_popup.DictEntry.fromSlices(self.headword(), self.pos, self.definition(), self.was_stemmed);
    }
};

/// Metadata for a discovered `/DICTS/*.RDIC` or StarDict pack (`RA8FW-2557`).
pub const ScannedDictPack = struct {
    path_buf: [64]u8 = @splat(0),
    path_len: u8 = 0,
    lang_buf: [8]u8 = @splat(0),
    lang_len: u8 = 0,
    format: DictPackFormat = .rdic,
    file_size: u64 = 0,

    pub fn path(self: *const ScannedDictPack) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn lang(self: *const ScannedDictPack) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }
};

/// Zero-heap catalog for scanning `/DICTS/*.RDIC` and StarDict packs (`RA8FW-2557`).
pub const DictCatalog = struct {
    packs: [max_scanned_dicts]ScannedDictPack = @splat(.{}),
    count: usize = 0,

    pub fn init() DictCatalog {
        return .{};
    }

    pub fn clear(self: *DictCatalog) void {
        self.count = 0;
    }

    pub fn slice(self: *const DictCatalog) []const ScannedDictPack {
        return self.packs[0..self.count];
    }

    pub fn registerFilename(self: *DictCatalog, dir: []const u8, filename: []const u8, file_size: u64) bool {
        if (self.count >= max_scanned_dicts or file_size == 0) return false;
        const info = classifyDictFilename(filename) orelse return false;
        var p = ScannedDictPack{
            .format = info.format,
            .file_size = file_size,
        };
        var n: usize = 0;
        const dlen = @min(dir.len, p.path_buf.len);
        @memcpy(p.path_buf[0..dlen], dir[0..dlen]);
        n += dlen;
        if (n > 0 and p.path_buf[n - 1] != '/' and n < p.path_buf.len) {
            p.path_buf[n] = '/';
            n += 1;
        }
        const flen = @min(filename.len, p.path_buf.len - n);
        @memcpy(p.path_buf[n .. n + flen], filename[0..flen]);
        n += flen;
        p.path_len = @intCast(n);
        p.lang_len = copyTrunc(&p.lang_buf, info.lang());
        self.packs[self.count] = p;
        self.count += 1;
        return true;
    }
};

/// Self-contained zero-SDRAM streaming `.RDIC` slot (`2 KiB` block cache + `SdDict`)
/// capable of serving 15-40 MiB WordNet / JMdict / Wiktionary packs via `ReadRangeHook`.
pub const StreamingRdicSlot = struct {
    block_src: BlockCacheChunkSource = undefined,
    dict: SdDict = SdDict.init(),
    path_buf: [64]u8 = @splat(0),
    path_len: u8 = 0,
    lang_buf: [8]u8 = @splat(0),
    lang_len: u8 = 0,
    active: bool = false,

    pub fn init() StreamingRdicSlot {
        return .{};
    }

    pub fn openStreaming(
        self: *StreamingRdicSlot,
        range_hook: ReadRangeHook,
        file_size: u64,
        pack_path: []const u8,
    ) DictError!void {
        self.close();
        self.block_src = BlockCacheChunkSource.init(range_hook, file_size);
        try self.dict.open(self.block_src.hook());
        self.path_len = copyTrunc(&self.path_buf, pack_path);
        const hdr_lang = self.dict.header.langCode();
        self.lang_len = copyTrunc(&self.lang_buf, if (hdr_lang.len > 0) hdr_lang else "en");
        self.active = true;
    }

    pub fn close(self: *StreamingRdicSlot) void {
        self.dict.close();
        self.path_len = 0;
        self.lang_len = 0;
        self.active = false;
    }

    pub fn lang(self: *const StreamingRdicSlot) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }

    pub fn path(self: *const StreamingRdicSlot) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const DictError = error{
    IoError,
    InvalidMagic,
    UnsupportedVersion,
    CorruptHeader,
    CorruptIndex,
    CrcMismatch,
    NotOpen,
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

    pub fn usesHash2Buckets(self: *const RdicHeader) bool {
        return self.version >= RDIC_VERSION_V2 and (self.flags & RDIC_FLAG_HASH2_BUCKETS) != 0;
    }

    pub fn usesRichPayload(self: *const RdicHeader) bool {
        return self.version >= RDIC_VERSION_V2 and (self.flags & RDIC_FLAG_RICH_PAYLOAD) != 0;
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

/// Computes the 256-entry prefix bucket index for a normalized headword.
/// RDIC v1 uses byte 0; RDIC v2 with `RDIC_FLAG_HASH2_BUCKETS` hashes the first
/// 2 bytes so Japanese/CJK entries (`0xE3..0xE9`) distribute across all 256 buckets.
pub fn rdicBucketKey(word: []const u8, hash2: bool) u8 {
    if (word.len == 0) return 0;
    if (!hash2 or word.len == 1) return word[0];
    return @truncate((@as(u16, word[0]) << 4) ^ @as(u16, word[1]) ^ (@as(u16, word[0]) >> 4));
}

/// Zero-heap `"RDIC"` v1/v2 dictionary reader backed by `ReadChunkHook` (either
/// slice or ranged `BlockCacheChunkSource` for >512 KiB packs) with a 16-slot
/// LRU cache, UTF-8/CJK/STEM normalization, and EN/JA stemming.
pub const SdDict = struct {
    hook: ?ReadChunkHook = null,
    header: RdicHeader = .{},
    is_open: bool = false,
    cache: LruCache = .{},

    pub fn init() SdDict {
        return .{};
    }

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

    pub fn asDictBackend(self: *SdDict) dict_popup.DictBackend {
        return .{
            .ctx = @ptrCast(self),
            .lookup_fn = backendLookup,
        };
    }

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
        return stardict_stream.lookupEnglishStemmed(self, norm, exactAdapter);
    }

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

    /// Full lookup returning up to `1024 B` definitions + kana reading & pitch (`RA8FW-2557`).
    pub fn lookupFull(self: *SdDict, raw_word: []const u8) ?FullDictEntry {
        if (!self.is_open) return null;
        const hook = self.hook orelse return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.searchIndexRecord(hook, norm)) |rec| {
            return self.loadFullEntry(hook, rec, norm, false);
        }
        if (self.lookup(norm)) |hit| {
            if (self.searchIndexRecord(hook, hit.headword())) |rec| {
                return self.loadFullEntry(hook, rec, hit.headword(), hit.was_stemmed);
            }
            return FullDictEntry.fromSlices(hit.headword(), "", -1, hit.pos, hit.definition(), hit.was_stemmed);
        }
        return null;
    }

    /// Rich lookup returning full 512 B definition + kana reading & pitch accent.
    pub fn lookupRich(self: *SdDict, raw_word: []const u8) ?RichDictEntry {
        if (!self.is_open) return null;
        const hook = self.hook orelse return null;
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return null;

        if (self.searchIndexRecord(hook, norm)) |rec| {
            return self.loadRichEntry(hook, rec, norm, false);
        }
        if (self.lookup(norm)) |hit| {
            if (self.searchIndexRecord(hook, hit.headword())) |rec| {
                return self.loadRichEntry(hook, rec, hit.headword(), hit.was_stemmed);
            }
            return RichDictEntry.fromSlices(hit.headword(), "", -1, hit.pos, hit.definition(), hit.was_stemmed);
        }
        return null;
    }

    pub fn lookupExact(self: *SdDict, norm_word: []const u8) ?dict_popup.DictEntry {
        if (!self.is_open or norm_word.len == 0 or norm_word.len > max_word_len) return null;
        if (self.cache.get(norm_word)) |cached| {
            return if (cached.found) cached else null;
        }

        const hook = self.hook orelse return null;
        const found_opt = if (self.searchIndexRecord(hook, norm_word)) |rec|
            self.loadEntry(hook, rec, norm_word)
        else
            null;
        if (found_opt) |entry| {
            self.cache.put(norm_word, entry);
            return entry;
        }
        var miss = dict_popup.DictEntry{ .found = false };
        miss.headword_len = copyTrunc(&miss.headword_buf, norm_word);
        self.cache.put(norm_word, miss);
        return null;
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

    fn readBucket(self: *SdDict, hook: ReadChunkHook, bucket_idx: u8) ?PrefixBucket {
        var raw: [RDIC_BUCKET_SIZE]u8 = undefined;
        const off: u64 = @as(u64, RDIC_PREFIX_TABLE_OFFSET) +
            @as(u64, bucket_idx) * @as(u64, RDIC_BUCKET_SIZE);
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

    fn searchIndexRecord(self: *SdDict, hook: ReadChunkHook, norm_word: []const u8) ?IndexRecord {
        if (self.header.entry_count == 0) return null;
        const bkey = rdicBucketKey(norm_word, self.header.usesHash2Buckets());
        const bucket = self.readBucket(hook, bkey) orelse return null;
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
                .eq => return rec,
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

        if (query.len <= 4 or rec.word_len <= 4) {
            return std.math.order(query.len, @as(usize, rec.word_len));
        }

        if (@as(u64, rec.headword_offset) + @as(u64, rec.word_len) > @as(u64, self.header.data_size)) {
            return null;
        }
        const abs_off: u64 = @as(u64, self.header.data_offset) + @as(u64, rec.headword_offset);
        if (!self.readChecked(hook, abs_off, word_buf[0..rec.word_len])) return null;
        return std.mem.order(u8, query, word_buf[0..rec.word_len]);
    }

    fn loadEntry(self: *SdDict, hook: ReadChunkHook, rec: IndexRecord, matched_word: []const u8) ?dict_popup.DictEntry {
        const rich = self.loadRichEntry(hook, rec, matched_word, false) orelse return null;
        return rich.toDictEntry();
    }

    fn loadRichEntry(
        self: *SdDict,
        hook: ReadChunkHook,
        rec: IndexRecord,
        matched_word: []const u8,
        stemmed: bool,
    ) ?RichDictEntry {
        if (@as(u64, rec.def_offset) + @as(u64, rec.def_len) > @as(u64, self.header.data_size)) {
            return null;
        }
        const read_len: usize = @min(@as(usize, rec.def_len), tokenizer.max_rich_def_len + tokenizer.max_reading_len + 2);
        var buf: [tokenizer.max_rich_def_len + tokenizer.max_reading_len + 2]u8 = @splat(0);
        if (read_len > 0) {
            const abs_def: u64 = @as(u64, self.header.data_offset) + @as(u64, rec.def_offset);
            if (!self.readChecked(hook, abs_def, buf[0..read_len])) return null;
        }
        if (self.header.usesRichPayload() and read_len >= 2) {
            const rlen: usize = buf[0];
            const pitch: i8 = @bitCast(buf[1]);
            if (2 + rlen <= read_len) {
                const reading_slice = buf[2 .. 2 + rlen];
                const def_slice = buf[2 + rlen .. read_len];
                return RichDictEntry.fromSlices(matched_word, reading_slice, pitch, rec.pos, def_slice, stemmed);
            }
        }
        return RichDictEntry.fromSlices(matched_word, "", -1, rec.pos, buf[0..read_len], stemmed);
    }

    fn loadFullEntry(
        self: *SdDict,
        hook: ReadChunkHook,
        rec: IndexRecord,
        matched_word: []const u8,
        stemmed: bool,
    ) ?FullDictEntry {
        if (@as(u64, rec.def_offset) + @as(u64, rec.def_len) > @as(u64, self.header.data_size)) {
            return null;
        }
        const cap: usize = max_full_def_len + tokenizer.max_reading_len + 2;
        const read_len: usize = @min(@as(usize, rec.def_len), cap);
        var buf: [cap]u8 = @splat(0);
        if (read_len > 0) {
            const abs_def: u64 = @as(u64, self.header.data_offset) + @as(u64, rec.def_offset);
            if (!self.readChecked(hook, abs_def, buf[0..read_len])) return null;
        }
        if (self.header.usesRichPayload() and read_len >= 2) {
            const rlen: usize = buf[0];
            const pitch: i8 = @bitCast(buf[1]);
            if (2 + rlen <= read_len) {
                return FullDictEntry.fromSlices(matched_word, buf[2 .. 2 + rlen], pitch, rec.pos, buf[2 + rlen .. read_len], stemmed);
            }
        }
        return FullDictEntry.fromSlices(matched_word, "", -1, rec.pos, buf[0..read_len], stemmed);
    }
};

/// Multi-language cascading dictionary router over up to 4 mounted `.RDIC` /
/// StarDict packs plus the compact STEM/Greek fallback lexicon.
pub const MultiDictRouter = struct {
    const SlotKind = enum(u8) { none, rdic, stardict };
    const Slot = struct {
        kind: SlotKind = .none,
        lang_buf: [8]u8 = @splat(0),
        lang_len: u8 = 0,
        rdic: ?*SdDict = null,
        stardict: ?*StarDictReader = null,

        fn isCjkLang(self: *const Slot) bool {
            const l = self.lang_buf[0..self.lang_len];
            return std.mem.eql(u8, l, "ja") or std.mem.eql(u8, l, "zh") or std.mem.eql(u8, l, "ko");
        }
    };

    slots: [max_router_packs]Slot = @splat(.{}),
    enable_stem_fallback: bool = true,

    pub fn init() MultiDictRouter {
        return .{};
    }

    pub fn mountRdic(self: *MultiDictRouter, lang: []const u8, dict: *SdDict) bool {
        for (&self.slots) |*s| {
            if (s.kind == .none) {
                s.* = .{ .kind = .rdic, .rdic = dict };
                s.lang_len = copyTrunc(&s.lang_buf, lang);
                return true;
            }
        }
        return false;
    }

    pub fn mountStreamingRdicSlot(self: *MultiDictRouter, slot: *StreamingRdicSlot) bool {
        if (!slot.active) return false;
        return self.mountRdic(slot.lang(), &slot.dict);
    }

    pub fn unmountAll(self: *MultiDictRouter) void {
        @memset(&self.slots, .{});
    }

    pub fn mountStarDict(self: *MultiDictRouter, lang: []const u8, reader: *StarDictReader) bool {
        for (&self.slots) |*s| {
            if (s.kind == .none) {
                s.* = .{ .kind = .stardict, .stardict = reader };
                s.lang_len = copyTrunc(&s.lang_buf, lang);
                return true;
            }
        }
        return false;
    }

    pub fn mountedCount(self: *const MultiDictRouter) usize {
        var n: usize = 0;
        for (self.slots) |s| {
            if (s.kind != .none) n += 1;
        }
        return n;
    }

    pub fn asDictBackend(self: *MultiDictRouter) dict_popup.DictBackend {
        return .{
            .ctx = @ptrCast(self),
            .lookup_fn = backendLookup,
        };
    }

    pub fn lookup(self: *MultiDictRouter, raw_word: []const u8) ?dict_popup.DictEntry {
        const want_cjk = tokenizer.containsCjkOrKana(raw_word);
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() != want_cjk) continue;
            if (lookupSlot(s, raw_word)) |hit| return hit;
        }
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() == want_cjk) continue;
            if (lookupSlot(s, raw_word)) |hit| return hit;
        }
        if (self.enable_stem_fallback) {
            if (lookupStemFallback(raw_word)) |rich| return rich.toDictEntry();
        }
        return null;
    }

    pub fn lookupRich(self: *MultiDictRouter, raw_word: []const u8) ?RichDictEntry {
        const want_cjk = tokenizer.containsCjkOrKana(raw_word);
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() != want_cjk) continue;
            if (lookupSlotRich(s, raw_word)) |hit| return hit;
        }
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() == want_cjk) continue;
            if (lookupSlotRich(s, raw_word)) |hit| return hit;
        }
        if (self.enable_stem_fallback) {
            if (lookupStemFallback(raw_word)) |rich| return rich;
        }
        return null;
    }

    /// Full `>= 1024 B` lookup across all mounted streaming `.RDIC` / StarDict packs (`RA8FW-2557`).
    pub fn lookupFull(self: *MultiDictRouter, raw_word: []const u8) ?FullDictEntry {
        const want_cjk = tokenizer.containsCjkOrKana(raw_word);
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() != want_cjk) continue;
            if (lookupSlotFull(s, raw_word)) |hit| return hit;
        }
        for (&self.slots) |*s| {
            if (s.kind == .none or s.isCjkLang() == want_cjk) continue;
            if (lookupSlotFull(s, raw_word)) |hit| return hit;
        }
        if (self.enable_stem_fallback) {
            if (lookupStemFallback(raw_word)) |rich| {
                return FullDictEntry.fromSlices(rich.headword(), rich.reading(), rich.pitch_accent, rich.pos, rich.definition(), rich.was_stemmed);
            }
        }
        return null;
    }

    fn lookupSlotFull(s: *const Slot, raw_word: []const u8) ?FullDictEntry {
        return switch (s.kind) {
            .none => null,
            .rdic => if (s.rdic) |d| d.lookupFull(raw_word) else null,
            .stardict => if (s.stardict) |r| blk: {
                const rich = r.lookupRich(raw_word) orelse break :blk null;
                break :blk FullDictEntry.fromSlices(rich.headword(), rich.reading(), rich.pitch_accent, rich.pos, rich.definition(), rich.was_stemmed);
            } else null,
        };
    }

    fn lookupSlot(s: *const Slot, raw_word: []const u8) ?dict_popup.DictEntry {
        return switch (s.kind) {
            .none => null,
            .rdic => if (s.rdic) |d| d.lookup(raw_word) else null,
            .stardict => if (s.stardict) |r| r.lookup(raw_word) else null,
        };
    }

    fn lookupSlotRich(s: *const Slot, raw_word: []const u8) ?RichDictEntry {
        return switch (s.kind) {
            .none => null,
            .rdic => if (s.rdic) |d| d.lookupRich(raw_word) else null,
            .stardict => if (s.stardict) |r| r.lookupRich(raw_word) else null,
        };
    }

    fn backendLookup(ctx: *anyopaque, raw_word: []const u8) ?dict_popup.DictEntry {
        const self: *MultiDictRouter = @ptrCast(@alignCast(ctx));
        return self.lookup(raw_word);
    }
};

/// Parses and validates a 64-byte `"RDIC"` v1 or v2 header buffer.
pub fn parseHeader(raw: *const [RDIC_HEADER_SIZE]u8) DictError!RdicHeader {
    if (!std.mem.eql(u8, raw[0..4], &RDIC_MAGIC)) return error.InvalidMagic;
    const version = std.mem.readInt(u16, raw[4..6], .little);
    if (version != RDIC_VERSION and version != RDIC_VERSION_V2) return error.UnsupportedVersion;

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

    const arc = dict.lookup("ARC!") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("arc", arc.headword());
    try std.testing.expectEqual(dict_popup.PartOfSpeech.noun, arc.pos);
    try std.testing.expect(!arc.was_stemmed);

    const mel = dict.lookup("\"Melange,\"") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("melange", mel.headword());
    try std.testing.expectEqualStrings("A varied mixture or medley.", mel.definition());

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

    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("nonexistent"));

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

    for (items[0..16]) |it| {
        const hit = dict.lookupExact(it.word) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(it.def, hit.definition());
    }
    try std.testing.expectEqual(@as(u32, 0), dict.stats().evictions);

    const reads_before = dict.stats().io_reads;
    const hit0 = dict.lookupExact("w00") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("def00", hit0.definition());
    try std.testing.expectEqual(reads_before, dict.stats().io_reads);
    try std.testing.expectEqual(@as(u32, 1), dict.stats().hits);

    _ = dict.lookupExact("w16") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), dict.stats().evictions);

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

    var bad_magic = try std.testing.allocator.dupe(u8, pack);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] = 'X';
    const bad_src = SliceChunkSource{ .data = bad_magic };
    var dict = SdDict.init();
    try std.testing.expectError(error.InvalidMagic, dict.open(bad_src.hook()));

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

    const k = reader.lookup("kindling") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("kindle", k.headword());
    try std.testing.expectEqual(dict_popup.PartOfSpeech.verb, k.pos);
    try std.testing.expect(k.was_stemmed);

    const io_before = reader.stats().io_reads;
    _ = reader.lookupExact("beacon") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(io_before, reader.stats().io_reads);

    var popup = dict_popup.DictPopup.init(reader.asDictBackend());
    try std.testing.expect(popup.openForWord("zenith", 300, 300, 1072, 1448));
    try std.testing.expectEqualStrings("The highest point reached in the heavens.", popup.entry.definition());
}

test "sd_dict StarDict binary search is O(log N) over 4096-entry idx with zero-byte metadata" {
    const entry_count: usize = 4096;
    const items = try std.testing.allocator.alloc(TestPackItem, entry_count);
    defer std.testing.allocator.free(items);
    const word_storage = try std.testing.allocator.alloc([12]u8, entry_count);
    defer std.testing.allocator.free(word_storage);
    const def_storage = try std.testing.allocator.alloc([24]u8, entry_count);
    defer std.testing.allocator.free(def_storage);

    for (0..entry_count) |i| {
        const w = std.fmt.bufPrint(&word_storage[i], "word_{d:0>4}", .{i}) catch unreachable;
        const d = std.fmt.bufPrint(&def_storage[i], "n. entry #{d:0>4}", .{i}) catch unreachable;
        items[i] = .{ .word = w, .pos = .noun, .def = d };
    }

    const sd = try buildTestStarDict(std.testing.allocator, items);
    defer std.testing.allocator.free(sd.idx);
    defer std.testing.allocator.free(sd.dict);
    try std.testing.expect(sd.idx.len > 64 * 1024);

    const idx_src = SliceChunkSource{ .data = sd.idx };
    const dict_src = SliceChunkSource{ .data = sd.dict };
    var reader = StarDictReader.init();
    reader.open(idx_src.hook(), sd.idx.len, dict_src.hook(), sd.dict.len);

    const probe_indices = [_]usize{ 0, 1, 17, 511, 1024, 2047, 2048, 3333, 4094, 4095 };
    for (probe_indices) |idx| {
        reader.cache.reset();
        const hit = reader.lookupExact(items[idx].word) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(items[idx].word, hit.headword());
        try std.testing.expectEqualStrings(items[idx].def[3..], hit.definition());
        try std.testing.expect(reader.stats().io_reads <= 24);
    }

    const misses = [_][]const u8{ "aaaa", "word_0000a", "word_2047z", "zzzz" };
    for (misses) |miss| {
        reader.cache.reset();
        try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), reader.lookupExact(miss));
        try std.testing.expect(reader.stats().io_reads <= 24);
    }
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

    const c1 = dict.lookup("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", c1.headword());
    try std.testing.expect(!c1.was_stemmed);

    const c2 = dict.lookup("\xe3\x80\x8c\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x81\xae\xe6\x9c\xac\xe3\x80\x8d") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", c2.headword());
    try std.testing.expectEqualStrings("Japanese language.", c2.definition());

    const c3 = dict.lookupLongestPrefix("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xe3\x82\x92\xe8\xaa\xad\xe3\x82\x80") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", c3.headword());

    const c4 = dict.lookup("\xe8\xaa\xad\xe3\x81\xbf\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", c4.headword());
    try std.testing.expect(c4.was_stemmed);

    const c5 = dict.lookup("\xe6\x9b\xb8\xe3\x81\x8d\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f\xe3\x80\x82") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe6\x9b\xb8\xe3\x81\x8f", c5.headword());
    try std.testing.expect(c5.was_stemmed);

    const c6 = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xbe\xe3\x81\x99") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", c6.headword());
    try std.testing.expect(c6.was_stemmed);

    const c7 = dict.lookup("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x8f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", c7.headword());
    try std.testing.expect(c7.was_stemmed);

    const c8 = dict.lookup("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", c8.headword());
    try std.testing.expect(c8.was_stemmed);

    const neg = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", neg.headword());
    const te = dict.lookup("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xa6") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", te.headword());
    const nda = dict.lookup("\xe8\xaa\xad\xe3\x82\x93\xe3\x81\xa0") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", nda.headword());
    const par = dict.lookup("\xef\xbc\x88\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xef\xbc\x89") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", par.headword());

    try std.testing.expectEqual(@as(?dict_popup.DictEntry, null), dict.lookup("\xe6\x9c\xaa\xe7\x9f\xa5\xe3\x81\xae\xe8\xaa\x9e"));
}

test "sd_dict RA8FW-2410 RDIC v2 hash2 + rich reading/pitch + >512 KiB ranged stream + MultiDictRouter" {
    const rich_items = [_]TestRichPackItem{
        .{ .word = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", .reading = "\xe3\x81\xab\xe3\x81\xbb\xe3\x82\x93\xe3\x81\x94", .pitch = 0, .pos = .noun, .def = "Japanese language spoken across the Japanese archipelago." },
        .{ .word = "\xe8\xaa\xad\xe3\x82\x80", .reading = "\xe3\x82\x88\xe3\x82\x80", .pitch = 1, .pos = .verb, .def = "To read written text, books, or light novels aloud or silently." },
    };
    const ja_pack = try buildTestRdicV2Pack(std.testing.allocator, &rich_items, 600 * 1024);
    defer std.testing.allocator.free(ja_pack);
    try std.testing.expect(ja_pack.len > 512 * 1024);

    const SliceRangeAdapter = struct {
        data: []const u8,
        fn readRange(ctx: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (offset >= self.data.len) return 0;
            const off: usize = @intCast(offset);
            const n = @min(dst.len, self.data.len - off);
            @memcpy(dst[0..n], self.data[off .. off + n]);
            return n;
        }
    };
    const range_ctx = SliceRangeAdapter{ .data = ja_pack };
    var blk_src = BlockCacheChunkSource.init(.{
        .ctx = @ptrCast(@constCast(&range_ctx)),
        .read_range = SliceRangeAdapter.readRange,
    }, ja_pack.len);

    var ja_dict = SdDict.init();
    try ja_dict.open(blk_src.hook());
    try std.testing.expect(ja_dict.header.usesHash2Buckets());
    try std.testing.expect(ja_dict.header.usesRichPayload());

    const en_items = [_]TestPackItem{
        .{ .word = "802.11ax", .pos = .noun, .def = "High-efficiency Wi-Fi 6 protocol." },
        .{ .word = "ephemeral", .pos = .adjective, .def = "Lasting for a very short time." },
    };
    const en_sd = try buildTestStarDict(std.testing.allocator, &en_items);
    defer std.testing.allocator.free(en_sd.idx);
    defer std.testing.allocator.free(en_sd.dict);
    const idx_src = SliceChunkSource{ .data = en_sd.idx };
    const dict_src = SliceChunkSource{ .data = en_sd.dict };
    var en_reader = StarDictReader.init();
    en_reader.open(idx_src.hook(), en_sd.idx.len, dict_src.hook(), en_sd.dict.len);

    var router = MultiDictRouter.init();
    try std.testing.expect(router.mountRdic("ja", &ja_dict));
    try std.testing.expect(router.mountStarDict("en", &en_reader));
    try std.testing.expectEqual(@as(usize, 2), router.mountedCount());

    const jr = router.lookupRich("\xe8\xaa\xad\xe3\x81\xbf\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\xe8\xaa\xad\xe3\x82\x80", jr.headword());
    try std.testing.expectEqualStrings("\xe3\x82\x88\xe3\x82\x80", jr.reading());
    try std.testing.expectEqual(@as(i8, 1), jr.pitch_accent);
    try std.testing.expect(blk_src.bytes_fetched < 16 * 1024);

    const er = router.lookup("802.11ax") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("High-efficiency Wi-Fi 6 protocol.", er.definition());

    const gr = router.lookupRich("\xce\xa9") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("omega", gr.reading());
    const h2o = router.lookup("H\xe2\x82\x82O") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, h2o.definition(), "water") != null);
}

test "RA8FW-2557 & RA8FW-2434: StreamingRdicSlot, DictCatalog, 1024B full definitions, and sd_dict_ja tests" {
    std.testing.refAllDecls(sd_dict_ja);

    var cat = DictCatalog.init();
    try std.testing.expect(cat.registerFilename(default_dicts_dir, "EN.RDIC", 18 * 1024 * 1024));
    try std.testing.expect(cat.registerFilename(default_dicts_dir, "JA.RDIC", 32 * 1024 * 1024));
    try std.testing.expect(!cat.registerFilename(default_dicts_dir, "README.TXT", 128));
    try std.testing.expectEqual(@as(usize, 2), cat.slice().len);
    try std.testing.expectEqualStrings("/DICTS/EN.RDIC", cat.slice()[0].path());
    try std.testing.expectEqualStrings("/DICTS/JA.RDIC", cat.slice()[1].path());

    // Build a pack with a 900-byte definition (> 512 B) and stream via StreamingRdicSlot.
    var long_def: [900]u8 = undefined;
    @memset(&long_def, 'x');
    @memcpy(long_def[0..14], "1. First sense");
    @memcpy(long_def[885..900], "2. Final sense.");

    const items = [_]TestPackItem{
        .{ .word = "polysemy", .pos = .noun, .def = &long_def },
    };
    const pack = try buildTestRdicPack(std.testing.allocator, &items);
    defer std.testing.allocator.free(pack);

    const RangeCtx = struct {
        data: []const u8,
        fn read(ctx: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (offset >= self.data.len) return 0;
            const off: usize = @intCast(offset);
            const n = @min(dst.len, self.data.len - off);
            @memcpy(dst[0..n], self.data[off .. off + n]);
            return n;
        }
    };
    const rctx = RangeCtx{ .data = pack };
    var slot = StreamingRdicSlot.init();
    try slot.openStreaming(.{ .ctx = @ptrCast(@constCast(&rctx)), .read_range = RangeCtx.read }, pack.len, "/DICTS/EN.RDIC");

    var router = MultiDictRouter.init();
    try std.testing.expect(router.mountStreamingRdicSlot(&slot));
    const full = router.lookupFull("polysemy") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 900), full.definition().len);
    try std.testing.expect(std.mem.endsWith(u8, full.definition(), "2. Final sense."));
    router.unmountAll();
    try std.testing.expectEqual(@as(usize, 0), router.mountedCount());
}

const TestPackItem = struct {
    word: []const u8,
    pos: dict_popup.PartOfSpeech,
    def: []const u8,
};

const TestRichPackItem = struct {
    word: []const u8,
    reading: []const u8,
    pitch: i8,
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

fn buildTestRdicV2Pack(
    allocator: std.mem.Allocator,
    items: []const TestRichPackItem,
    min_total_size: usize,
) ![]u8 {
    const order = try allocator.alloc(usize, items.len);
    defer allocator.free(order);
    for (0..items.len) |i| order[i] = i;
    for (0..order.len) |i| {
        for (i + 1..order.len) |j| {
            const a = items[order[i]].word;
            const b = items[order[j]].word;
            const ba = rdicBucketKey(a, true);
            const bb = rdicBucketKey(b, true);
            if (bb < ba or (ba == bb and std.mem.order(u8, b, a) == .lt)) {
                const tmp = order[i];
                order[i] = order[j];
                order[j] = tmp;
            }
        }
    }

    const index_offset: u32 = RDIC_MIN_INDEX_OFFSET;
    const index_size: u32 = @intCast(items.len * RDIC_INDEX_RECORD_SIZE);
    const data_offset: u32 = index_offset + index_size;

    var data_size: u32 = 0;
    for (items) |it| {
        data_size += @intCast(it.word.len + 2 + it.reading.len + it.def.len);
    }
    const raw_total: usize = data_offset + data_size;
    const total_size: u32 = @intCast(@max(raw_total, min_total_size));
    const padded_data_size: u32 = total_size - data_offset;

    const buf = try allocator.alloc(u8, total_size);
    @memset(buf, 0);

    @memcpy(buf[0..4], &RDIC_MAGIC);
    std.mem.writeInt(u16, buf[4..6], RDIC_VERSION_V2, .little);
    std.mem.writeInt(u16, buf[6..8], RDIC_FLAG_HASH2_BUCKETS | RDIC_FLAG_RICH_PAYLOAD, .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(items.len), .little);
    std.mem.writeInt(u32, buf[12..16], index_offset, .little);
    std.mem.writeInt(u32, buf[16..20], data_offset, .little);
    std.mem.writeInt(u32, buf[20..24], padded_data_size, .little);
    std.mem.writeInt(u32, buf[24..28], total_size, .little);
    @memcpy(buf[32..34], "ja");
    @memcpy(buf[40..49], "JMdict v2");

    var bucket_start: [256]u32 = @splat(0);
    var bucket_count: [256]u32 = @splat(0);
    var cur_data: u32 = 0;

    for (order, 0..) |oi, idx| {
        const it = items[oi];
        const bk = rdicBucketKey(it.word, true);
        if (bucket_count[bk] == 0) bucket_start[bk] = @intCast(idx);
        bucket_count[bk] += 1;

        const hw_off = cur_data;
        @memcpy(buf[data_offset + hw_off .. data_offset + hw_off + it.word.len], it.word);
        cur_data += @intCast(it.word.len);

        const def_off = cur_data;
        const payload_len: usize = 2 + it.reading.len + it.def.len;
        buf[data_offset + def_off] = @intCast(it.reading.len);
        buf[data_offset + def_off + 1] = @bitCast(it.pitch);
        @memcpy(buf[data_offset + def_off + 2 .. data_offset + def_off + 2 + it.reading.len], it.reading);
        @memcpy(buf[data_offset + def_off + 2 + it.reading.len .. data_offset + def_off + payload_len], it.def);
        cur_data += @intCast(payload_len);

        const rec_off: usize = index_offset + idx * RDIC_INDEX_RECORD_SIZE;
        std.mem.writeInt(u32, buf[rec_off..][0..4], hw_off, .little);
        std.mem.writeInt(u32, buf[rec_off + 4 ..][0..4], def_off, .little);
        buf[rec_off + 8] = @intCast(it.word.len);
        buf[rec_off + 9] = @backingInt(it.pos);
        std.mem.writeInt(u16, buf[rec_off + 10 ..][0..2], @intCast(payload_len), .little);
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
