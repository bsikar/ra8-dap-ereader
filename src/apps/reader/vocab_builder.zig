//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding zero-heap Vocabulary Builder store & formatter for
//! `/STATE/VOCAB.TXT`: parse, append, case-insensitive deduplication, lookup,
//! mastery/review state tracking, and exportable tab- or pipe-delimited lines
//! (word, pos, short definition, book title, timestamp, context snippet,
//! mastered flag, lookup count, review count). Strictly bounded, integer math
//! only, zero `std.fmt.bufPrint`.

const std = @import("std");

pub const default_state_path: []const u8 = "/STATE/VOCAB.TXT";
pub const default_anki_export_path: []const u8 = "/VOCAB/ANKI.TSV";
pub const max_entries: usize = 256;
pub const max_word_len: usize = 48;
pub const max_def_len: usize = 160;
pub const max_book_len: usize = 64;
pub const max_context_len: usize = 128;

pub const VocabError = error{
    EmptyWord,
    StoreFull,
    NotFound,
    BufferTooSmall,
    InvalidFormat,
};

pub const Delimiter = enum(u8) {
    tab = '\t',
    pipe = '|',

    pub fn byte(self: Delimiter) u8 {
        return @backingInt(self);
    }
};

/// Part-of-speech enum aligned with `dict_popup.PartOfSpeech` (values 0..5 match 1:1).
pub const PartOfSpeech = enum(u8) {
    unknown = 0,
    noun = 1,
    verb = 2,
    adjective = 3,
    adverb = 4,
    conjunction = 5,
    preposition = 6,
    pronoun = 7,
    interjection = 8,

    pub fn abbrev(self: PartOfSpeech) []const u8 {
        return switch (self) {
            .unknown => "-",
            .noun => "n.",
            .verb => "v.",
            .adjective => "adj.",
            .adverb => "adv.",
            .conjunction => "conj.",
            .preposition => "prep.",
            .pronoun => "pron.",
            .interjection => "interj.",
        };
    }

    pub fn parse(raw: []const u8) PartOfSpeech {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len == 0 or std.mem.eql(u8, s, "-")) return .unknown;
        if (std.ascii.eqlIgnoreCase(s, "n.") or std.ascii.eqlIgnoreCase(s, "n") or std.ascii.eqlIgnoreCase(s, "noun")) return .noun;
        if (std.ascii.eqlIgnoreCase(s, "v.") or std.ascii.eqlIgnoreCase(s, "v") or std.ascii.eqlIgnoreCase(s, "verb")) return .verb;
        if (std.ascii.eqlIgnoreCase(s, "adj.") or std.ascii.eqlIgnoreCase(s, "adj") or std.ascii.eqlIgnoreCase(s, "adjective")) return .adjective;
        if (std.ascii.eqlIgnoreCase(s, "adv.") or std.ascii.eqlIgnoreCase(s, "adv") or std.ascii.eqlIgnoreCase(s, "adverb")) return .adverb;
        if (std.ascii.eqlIgnoreCase(s, "conj.") or std.ascii.eqlIgnoreCase(s, "conj") or std.ascii.eqlIgnoreCase(s, "conjunction")) return .conjunction;
        if (std.ascii.eqlIgnoreCase(s, "prep.") or std.ascii.eqlIgnoreCase(s, "prep") or std.ascii.eqlIgnoreCase(s, "preposition")) return .preposition;
        if (std.ascii.eqlIgnoreCase(s, "pron.") or std.ascii.eqlIgnoreCase(s, "pron") or std.ascii.eqlIgnoreCase(s, "pronoun")) return .pronoun;
        if (std.ascii.eqlIgnoreCase(s, "interj.") or std.ascii.eqlIgnoreCase(s, "interj") or std.ascii.eqlIgnoreCase(s, "interjection")) return .interjection;
        return .unknown;
    }
};

/// Bounded cursor writer compatible with `ui_gfx.fmt.SliceWriter` with overflow detection.
pub const SliceWriter = struct {
    buf: []u8,
    len: usize = 0,
    overflowed: bool = false,

    pub inline fn init(buf: []u8) SliceWriter {
        return .{ .buf = buf, .len = 0, .overflowed = false };
    }

    pub inline fn remaining(self: *const SliceWriter) usize {
        return self.buf.len - self.len;
    }

    pub inline fn writeByte(self: *SliceWriter, b: u8) void {
        if (self.len < self.buf.len) {
            self.buf[self.len] = b;
            self.len += 1;
        } else {
            self.overflowed = true;
        }
    }

    pub fn writeSlice(self: *SliceWriter, s: []const u8) void {
        if (s.len > self.remaining()) {
            const n = self.remaining();
            if (n > 0) {
                @memcpy(self.buf[self.len..][0..n], s[0..n]);
                self.len += n;
            }
            self.overflowed = true;
            return;
        }
        if (s.len > 0) {
            @memcpy(self.buf[self.len..][0..s.len], s);
            self.len += s.len;
        }
    }

    /// Writes a field value while sanitizing control chars (`\r`, `\n`, `\t`) and `|` to spaces.
    pub fn writeSanitizedField(self: *SliceWriter, s: []const u8) void {
        for (s) |c| {
            const clean: u8 = if (c == '\r' or c == '\n' or c == '\t' or c == '|' or c < 0x20 or c == 0x7F) ' ' else c;
            self.writeByte(clean);
        }
    }

    pub fn writeUint(self: *SliceWriter, val: u64) void {
        var tmp: [20]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        if (v == 0) {
            self.writeByte('0');
            return;
        }
        while (v > 0) : (v /= 10) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
        }
        self.writeSlice(tmp[i..]);
    }

    pub inline fn written(self: *const SliceWriter) []u8 {
        return self.buf[0..self.len];
    }
};

pub const VocabEntry = struct {
    word_buf: [max_word_len]u8 = @splat(0),
    word_len: u8 = 0,
    pos: PartOfSpeech = .unknown,
    def_buf: [max_def_len]u8 = @splat(0),
    def_len: u8 = 0,
    book_buf: [max_book_len]u8 = @splat(0),
    book_len: u8 = 0,
    context_buf: [max_context_len]u8 = @splat(0),
    context_len: u8 = 0,
    timestamp_s: u64 = 0,
    lookup_count: u16 = 1,
    review_count: u16 = 0,
    mastered: bool = false,

    pub fn word(self: *const VocabEntry) []const u8 {
        return self.word_buf[0..self.word_len];
    }

    pub fn definition(self: *const VocabEntry) []const u8 {
        return self.def_buf[0..self.def_len];
    }

    pub fn bookTitle(self: *const VocabEntry) []const u8 {
        return self.book_buf[0..self.book_len];
    }

    pub fn contextSnippet(self: *const VocabEntry) []const u8 {
        return self.context_buf[0..self.context_len];
    }
};

pub const AddInput = struct {
    word: []const u8,
    pos: PartOfSpeech = .unknown,
    definition: []const u8 = "",
    book_title: []const u8 = "",
    timestamp_s: u64 = 0,
    context_snippet: []const u8 = "",
    mastered: bool = false,
};

pub const AddOutcome = enum(u8) {
    inserted = 0,
    updated_duplicate = 1,
};

pub const ParseReport = struct {
    lines_read: usize = 0,
    inserted: usize = 0,
    deduplicated: usize = 0,
    skipped_invalid: usize = 0,
    truncated_full: usize = 0,
};

pub const ReviewStats = struct {
    total: usize = 0,
    mastered: usize = 0,
    learning: usize = 0,
    mastered_pct: u8 = 0,
    total_lookups: u32 = 0,
};

/// Normalizes a tapped/imported word by stripping surrounding whitespace and punctuation.
pub fn normalizeWordSlice(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw, " \t\r\n.,;:!?\"'()[]{}<>|");
}

fn copySanitizedTrunc(dst: []u8, src: []const u8) u8 {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    const limit = @min(dst.len, 255);
    const n = @min(trimmed.len, limit);
    for (0..n) |i| {
        const c = trimmed[i];
        dst[i] = if (c == '\r' or c == '\n' or c == '\t' or c == '|' or c < 0x20 or c == 0x7F) ' ' else c;
    }
    return @intCast(n);
}

fn parseUintDecimal(raw: []const u8) ?u64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    var acc: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        acc = std.math.mul(u64, acc, 10) catch return null;
        acc = std.math.add(u64, acc, c - '0') catch return null;
    }
    return acc;
}

fn parseBoolFlag(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return false;
    return std.mem.eql(u8, s, "1") or
        std.ascii.eqlIgnoreCase(s, "true") or
        std.ascii.eqlIgnoreCase(s, "yes") or
        std.ascii.eqlIgnoreCase(s, "mastered");
}

/// Fixed-capacity freestanding Vocabulary Builder store backed by `/STATE/VOCAB.TXT`.
pub const VocabStore = struct {
    entries: [max_entries]VocabEntry = @splat(.{}),
    count: usize = 0,
    dirty: bool = false,

    pub fn init() VocabStore {
        return .{};
    }

    pub fn clear(self: *VocabStore) void {
        self.count = 0;
        self.dirty = true;
    }

    pub fn len(self: *const VocabStore) usize {
        return self.count;
    }

    pub fn items(self: *const VocabStore) []const VocabEntry {
        return self.entries[0..self.count];
    }

    /// Case-insensitive lookup by normalized word; returns slot index or `null`.
    pub fn findIndex(self: *const VocabStore, raw_word: []const u8) ?usize {
        const needle = normalizeWordSlice(raw_word);
        if (needle.len == 0) return null;
        for (self.entries[0..self.count], 0..) |*entry, idx| {
            if (std.ascii.eqlIgnoreCase(entry.word(), needle)) return idx;
        }
        return null;
    }

    pub fn lookup(self: *const VocabStore, raw_word: []const u8) ?*const VocabEntry {
        const idx = self.findIndex(raw_word) orelse return null;
        return &self.entries[idx];
    }

    /// Appends a new vocabulary entry or updates/deduplicates an existing word case-insensitively.
    pub fn addOrUpdate(self: *VocabStore, input: AddInput) VocabError!AddOutcome {
        const norm = normalizeWordSlice(input.word);
        if (norm.len == 0) return error.EmptyWord;

        if (self.findIndex(norm)) |idx| {
            var e = &self.entries[idx];
            e.lookup_count +|= 1;
            if (input.pos != .unknown) e.pos = input.pos;
            if (input.definition.len > 0) e.def_len = copySanitizedTrunc(&e.def_buf, input.definition);
            if (input.book_title.len > 0) e.book_len = copySanitizedTrunc(&e.book_buf, input.book_title);
            if (input.context_snippet.len > 0) e.context_len = copySanitizedTrunc(&e.context_buf, input.context_snippet);
            if (input.timestamp_s > e.timestamp_s) e.timestamp_s = input.timestamp_s;
            if (input.mastered) e.mastered = true;
            self.dirty = true;
            return .updated_duplicate;
        }

        if (self.count >= max_entries) return error.StoreFull;
        var entry = VocabEntry{
            .pos = input.pos,
            .timestamp_s = input.timestamp_s,
            .lookup_count = 1,
            .review_count = 0,
            .mastered = input.mastered,
        };
        entry.word_len = copySanitizedTrunc(&entry.word_buf, norm);
        if (entry.word_len == 0) return error.EmptyWord;
        entry.def_len = copySanitizedTrunc(&entry.def_buf, input.definition);
        entry.book_len = copySanitizedTrunc(&entry.book_buf, input.book_title);
        entry.context_len = copySanitizedTrunc(&entry.context_buf, input.context_snippet);

        self.entries[self.count] = entry;
        self.count += 1;
        self.dirty = true;
        return .inserted;
    }

    /// Records a flashcard/review attempt for `raw_word` and updates its mastered state.
    pub fn recordReview(self: *VocabStore, raw_word: []const u8, mastered: bool) VocabError!void {
        const idx = self.findIndex(raw_word) orelse return error.NotFound;
        self.entries[idx].review_count +|= 1;
        self.entries[idx].mastered = mastered;
        self.dirty = true;
    }

    /// Sets or clears the mastered flag for `raw_word`.
    pub fn setMastered(self: *VocabStore, raw_word: []const u8, mastered: bool) VocabError!void {
        const idx = self.findIndex(raw_word) orelse return error.NotFound;
        self.entries[idx].mastered = mastered;
        self.dirty = true;
    }

    /// Removes `raw_word` from the store, preserving order of remaining entries.
    pub fn remove(self: *VocabStore, raw_word: []const u8) VocabError!void {
        const idx = self.findIndex(raw_word) orelse return error.NotFound;
        var i: usize = idx;
        while (i + 1 < self.count) : (i += 1) {
            self.entries[i] = self.entries[i + 1];
        }
        self.count -= 1;
        self.entries[self.count] = .{};
        self.dirty = true;
    }

    /// Returns the next unmastered entry index after `start_after_index` (wrapping around), or `null`.
    pub fn nextUnmastered(self: *const VocabStore, start_after_index: ?usize) ?usize {
        if (self.count == 0) return null;
        const start: usize = if (start_after_index) |s| (s + 1) % self.count else 0;
        for (0..self.count) |offset| {
            const idx = (start + offset) % self.count;
            if (!self.entries[idx].mastered) return idx;
        }
        return null;
    }

    /// Computes aggregate vocabulary progress statistics using integer math only.
    pub fn stats(self: *const VocabStore) ReviewStats {
        var mastered_cnt: usize = 0;
        var lookups: u32 = 0;
        for (self.entries[0..self.count]) |*e| {
            if (e.mastered) mastered_cnt += 1;
            lookups +|= e.lookup_count;
        }
        const pct: u8 = if (self.count == 0)
            0
        else
            @intCast((mastered_cnt * 100 + self.count / 2) / self.count);
        return .{
            .total = self.count,
            .mastered = mastered_cnt,
            .learning = self.count - mastered_cnt,
            .mastered_pct = pct,
            .total_lookups = lookups,
        };
    }

    /// Formats one `VocabEntry` as a delimited line (without trailing newline):
    /// `word<D>pos<D>definition<D>book<D>timestamp<D>context<D>mastered<D>lookups<D>reviews`
    pub fn formatLine(entry: *const VocabEntry, delim: Delimiter, out: []u8) VocabError![]const u8 {
        var w = SliceWriter.init(out);
        writeEntryLine(&w, entry, delim);
        if (w.overflowed) return error.BufferTooSmall;
        return w.written();
    }

    /// Serializes the entire vocabulary store for `/STATE/VOCAB.TXT` (LF-terminated lines).
    pub fn formatAll(self: *const VocabStore, delim: Delimiter, include_header: bool, out: []u8) VocabError![]const u8 {
        var w = SliceWriter.init(out);
        const d = delim.byte();
        if (include_header) {
            w.writeSlice("# VOCAB v1");
            w.writeByte(d);
            w.writeSlice("word");
            w.writeByte(d);
            w.writeSlice("pos");
            w.writeByte(d);
            w.writeSlice("definition");
            w.writeByte(d);
            w.writeSlice("book");
            w.writeByte(d);
            w.writeSlice("timestamp");
            w.writeByte(d);
            w.writeSlice("context");
            w.writeByte(d);
            w.writeSlice("mastered");
            w.writeByte(d);
            w.writeSlice("lookups");
            w.writeByte(d);
            w.writeSlice("reviews\n");
        }
        for (self.entries[0..self.count]) |*entry| {
            writeEntryLine(&w, entry, delim);
            w.writeByte('\n');
            if (w.overflowed) return error.BufferTooSmall;
        }
        if (w.overflowed) return error.BufferTooSmall;
        return w.written();
    }

    /// Formats a single `VocabEntry` as an Anki 2.1+ 5-column TSV row
    /// (`word\tpos\tdefinition\tcontext\tbook`) suitable for streaming SD append
    /// to `/VOCAB/ANKI.TSV` even beyond the 256-entry in-RAM cap.
    pub fn formatAnkiRow(entry: *const VocabEntry, out: []u8) VocabError![]const u8 {
        var w = SliceWriter.init(out);
        w.writeSanitizedField(entry.word());
        w.writeByte('\t');
        w.writeSlice(entry.pos.abbrev());
        w.writeByte('\t');
        w.writeSanitizedField(entry.definition());
        w.writeByte('\t');
        w.writeSanitizedField(entry.contextSnippet());
        w.writeByte('\t');
        w.writeSanitizedField(entry.bookTitle());
        w.writeByte('\n');
        if (w.overflowed) return error.BufferTooSmall;
        return w.written();
    }

    /// Exports the vocabulary store with standard Anki 2.1+ TSV directives
    /// (`#separator:tab`, `#html:false`, `#columns:...`) for direct Anki Desktop import.
    pub fn exportAnkiTsv(self: *const VocabStore, out: []u8) VocabError![]const u8 {
        var w = SliceWriter.init(out);
        w.writeSlice("#separator:tab\n#html:false\n#columns:Word\tPartOfSpeech\tDefinition\tContext\tBook\n");
        for (self.entries[0..self.count]) |*entry| {
            w.writeSanitizedField(entry.word());
            w.writeByte('\t');
            w.writeSlice(entry.pos.abbrev());
            w.writeByte('\t');
            w.writeSanitizedField(entry.definition());
            w.writeByte('\t');
            w.writeSanitizedField(entry.contextSnippet());
            w.writeByte('\t');
            w.writeSanitizedField(entry.bookTitle());
            w.writeByte('\n');
            if (w.overflowed) return error.BufferTooSmall;
        }
        if (w.overflowed) return error.BufferTooSmall;
        return w.written();
    }

    /// Parses a single tab- or pipe-delimited line into a `VocabEntry`.
    pub fn parseLine(raw_line: []const u8, delim_hint: ?Delimiter) VocabError!VocabEntry {
        const line = std.mem.trim(u8, raw_line, "\r\n");
        if (line.len == 0 or line[0] == '#') return error.InvalidFormat;

        const sep: u8 = if (delim_hint) |d|
            d.byte()
        else if (std.mem.indexOfScalar(u8, line, '\t') != null)
            '\t'
        else if (std.mem.indexOfScalar(u8, line, '|') != null)
            '|'
        else
            '\t';

        var cols: [9][]const u8 = @splat("");
        var col_count: usize = 0;
        var it = std.mem.splitScalar(u8, line, sep);
        while (it.next()) |field| {
            if (col_count < cols.len) {
                cols[col_count] = field;
            }
            col_count += 1;
        }

        const norm_word = normalizeWordSlice(cols[0]);
        if (norm_word.len == 0) return error.EmptyWord;

        var entry = VocabEntry{};
        entry.word_len = copySanitizedTrunc(&entry.word_buf, norm_word);
        if (entry.word_len == 0) return error.EmptyWord;

        if (col_count >= 2) entry.pos = PartOfSpeech.parse(cols[1]);
        if (col_count >= 3) entry.def_len = copySanitizedTrunc(&entry.def_buf, cols[2]);
        if (col_count >= 4) entry.book_len = copySanitizedTrunc(&entry.book_buf, cols[3]);
        if (col_count >= 5) entry.timestamp_s = parseUintDecimal(cols[4]) orelse 0;
        if (col_count >= 6) entry.context_len = copySanitizedTrunc(&entry.context_buf, cols[5]);
        if (col_count >= 7) entry.mastered = parseBoolFlag(cols[6]);
        if (col_count >= 8) {
            const lc = parseUintDecimal(cols[7]) orelse 1;
            entry.lookup_count = @intCast(@min(@max(lc, 1), std.math.maxInt(u16)));
        }
        if (col_count >= 9) {
            const rc = parseUintDecimal(cols[8]) orelse 0;
            entry.review_count = @intCast(@min(rc, std.math.maxInt(u16)));
        }
        return entry;
    }

    /// Parses multi-line `/STATE/VOCAB.TXT` content into `self` with deduplication and fault tolerance.
    pub fn parseText(self: *VocabStore, text: []const u8, delim_hint: ?Delimiter) ParseReport {
        var report = ParseReport{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const trimmed = std.mem.trim(u8, raw_line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            report.lines_read += 1;

            const parsed = parseLine(raw_line, delim_hint) catch {
                report.skipped_invalid += 1;
                continue;
            };

            if (self.findIndex(parsed.word())) |idx| {
                var e = &self.entries[idx];
                e.lookup_count = @max(e.lookup_count, parsed.lookup_count);
                e.review_count = @max(e.review_count, parsed.review_count);
                if (parsed.pos != .unknown) e.pos = parsed.pos;
                if (parsed.def_len > 0) {
                    e.def_buf = parsed.def_buf;
                    e.def_len = parsed.def_len;
                }
                if (parsed.book_len > 0) {
                    e.book_buf = parsed.book_buf;
                    e.book_len = parsed.book_len;
                }
                if (parsed.context_len > 0) {
                    e.context_buf = parsed.context_buf;
                    e.context_len = parsed.context_len;
                }
                if (parsed.timestamp_s > e.timestamp_s) e.timestamp_s = parsed.timestamp_s;
                e.mastered = e.mastered or parsed.mastered;
                report.deduplicated += 1;
                continue;
            }

            if (self.count >= max_entries) {
                report.truncated_full += 1;
                continue;
            }
            self.entries[self.count] = parsed;
            self.count += 1;
            report.inserted += 1;
        }
        self.dirty = false;
        return report;
    }
};

fn writeEntryLine(w: *SliceWriter, entry: *const VocabEntry, delim: Delimiter) void {
    const d = delim.byte();
    w.writeSanitizedField(entry.word());
    w.writeByte(d);
    w.writeSlice(entry.pos.abbrev());
    w.writeByte(d);
    w.writeSanitizedField(entry.definition());
    w.writeByte(d);
    w.writeSanitizedField(entry.bookTitle());
    w.writeByte(d);
    w.writeUint(entry.timestamp_s);
    w.writeByte(d);
    w.writeSanitizedField(entry.contextSnippet());
    w.writeByte(d);
    w.writeByte(if (entry.mastered) '1' else '0');
    w.writeByte(d);
    w.writeUint(entry.lookup_count);
    w.writeByte(d);
    w.writeUint(entry.review_count);
}

test "VocabStore add, case-insensitive deduplication, review queue, mastery, and removal" {
    var store = VocabStore.init();

    try std.testing.expectError(error.EmptyWord, store.addOrUpdate(.{ .word = "  ...  " }));

    try std.testing.expectEqual(AddOutcome.inserted, try store.addOrUpdate(.{
        .word = "  Alacrity, ",
        .pos = .noun,
        .definition = "Brisk and cheerful readiness.",
        .book_title = "Pride and Prejudice",
        .timestamp_s = 1_700_000_100,
        .context_snippet = "She accepted with alacrity.",
    }));
    try std.testing.expectEqual(@as(usize, 1), store.len());

    // Duplicate with different casing updates count & newer metadata without adding a second row.
    try std.testing.expectEqual(AddOutcome.updated_duplicate, try store.addOrUpdate(.{
        .word = "ALACRITY",
        .timestamp_s = 1_700_000_500,
        .context_snippet = "With notable alacrity.",
    }));
    try std.testing.expectEqual(@as(usize, 1), store.len());
    const entry = store.lookup("alacrity") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 2), entry.lookup_count);
    try std.testing.expectEqual(@as(u64, 1_700_000_500), entry.timestamp_s);
    try std.testing.expectEqualStrings("With notable alacrity.", entry.contextSnippet());
    try std.testing.expectEqualStrings("Brisk and cheerful readiness.", entry.definition());

    _ = try store.addOrUpdate(.{
        .word = "ephemeral",
        .pos = .adjective,
        .definition = "Lasting for a very short time.",
        .book_title = "Walden",
        .timestamp_s = 1_700_000_900,
    });

    try std.testing.expectEqual(@as(?usize, 0), store.nextUnmastered(null));
    try store.recordReview("alacrity", true);
    try std.testing.expectEqual(@as(?usize, 1), store.nextUnmastered(null));
    try std.testing.expectEqual(@as(?usize, 1), store.nextUnmastered(0));

    const st = store.stats();
    try std.testing.expectEqual(@as(usize, 2), st.total);
    try std.testing.expectEqual(@as(usize, 1), st.mastered);
    try std.testing.expectEqual(@as(usize, 1), st.learning);
    try std.testing.expectEqual(@as(u8, 50), st.mastered_pct);
    try std.testing.expectEqual(@as(u32, 3), st.total_lookups);

    try store.remove("alacrity");
    try std.testing.expectEqual(@as(usize, 1), store.len());
    try std.testing.expectEqual(@as(?*const VocabEntry, null), store.lookup("alacrity"));
    try std.testing.expect(store.lookup("ephemeral") != null);
}

test "VocabStore tab and pipe round-trip serialization, sanitization, and buffer bounds" {
    var src = VocabStore.init();
    _ = try src.addOrUpdate(.{
        .word = "labyrinth",
        .pos = .noun,
        .definition = "A maze\twith|delimiters\nand newlines.",
        .book_title = "The Odyssey",
        .timestamp_s = 42_000,
        .context_snippet = "Deep inside the labyrinth.",
        .mastered = false,
    });
    _ = try src.addOrUpdate(.{
        .word = "resolve",
        .pos = .verb,
        .definition = "To settle or find a firm solution.",
        .book_title = "Frankenstein",
        .timestamp_s = 99_999,
        .context_snippet = "Firm resolve carried him onward.",
        .mastered = true,
    });
    try src.recordReview("resolve", true);

    for ([_]Delimiter{ .tab, .pipe }) |delim| {
        var buf: [2048]u8 = undefined;
        const text = try src.formatAll(delim, true, &buf);

        var dst = VocabStore.init();
        const report = dst.parseText(text, null);
        try std.testing.expectEqual(@as(usize, 2), report.lines_read);
        try std.testing.expectEqual(@as(usize, 2), report.inserted);
        try std.testing.expectEqual(@as(usize, 0), report.skipped_invalid);
        try std.testing.expectEqual(@as(usize, 2), dst.len());

        const e0 = dst.lookup("labyrinth") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(PartOfSpeech.noun, e0.pos);
        try std.testing.expectEqualStrings("A maze with delimiters and newlines.", e0.definition());
        try std.testing.expectEqualStrings("The Odyssey", e0.bookTitle());
        try std.testing.expectEqual(@as(u64, 42_000), e0.timestamp_s);
        try std.testing.expect(!e0.mastered);

        const e1 = dst.lookup("resolve") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(PartOfSpeech.verb, e1.pos);
        try std.testing.expect(e1.mastered);
        try std.testing.expectEqual(@as(u16, 1), e1.review_count);
    }

    // Small buffer returns BufferTooSmall without panicking.
    var tiny: [16]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, src.formatAll(.tab, false, &tiny));
}

test "VocabStore parseText tolerates CRLF, comments, 7-column legacy lines, duplicates, and store capacity" {
    const sample =
        "# comment header\r\n" ++
        "\r\n" ++
        "ardor|n.|Intense warmth of feeling.|Frankenstein|12345|With ardor.|1\r\n" ++
        "ARDOR|n.|Intense warmth of feeling.|Frankenstein|12346|More ardor.|0\r\n" ++
        "   \t\r\n" ++
        "verdant\tadj.\tGreen with grass.\tWalden\t54321\tVerdant hills.\tfalse\n";

    var store = VocabStore.init();
    const rep = store.parseText(sample, null);
    try std.testing.expectEqual(@as(usize, 3), rep.lines_read);
    try std.testing.expectEqual(@as(usize, 2), rep.inserted);
    try std.testing.expectEqual(@as(usize, 1), rep.deduplicated);
    try std.testing.expectEqual(@as(usize, 0), rep.skipped_invalid);

    const ardor = store.lookup("ardor") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ardor.mastered);
    try std.testing.expectEqual(@as(u64, 12346), ardor.timestamp_s);

    // Fill store to MAX_ENTRIES and verify StoreFull guard.
    var full = VocabStore.init();
    var word_buf: [16]u8 = undefined;
    for (0..max_entries) |i| {
        var w = SliceWriter.init(&word_buf);
        w.writeSlice("word");
        w.writeUint(i);
        _ = try full.addOrUpdate(.{ .word = w.written() });
    }
    try std.testing.expectEqual(max_entries, full.len());
    try std.testing.expectError(error.StoreFull, full.addOrUpdate(.{ .word = "overflowword" }));
}

test "RA8FW-2411: exportAnkiTsv emits Anki 2.1+ directives and formatAnkiRow formats 5-column TSV" {
    var store = VocabStore.init();
    _ = try store.addOrUpdate(.{
        .word = "ubiquitous",
        .pos = .adjective,
        .definition = "Present everywhere.",
        .book_title = "Design Notes",
        .context_snippet = "Sensors became ubiquitous in modern cities.",
    });
    var buf: [1024]u8 = undefined;
    const tsv = try store.exportAnkiTsv(&buf);
    try std.testing.expect(std.mem.startsWith(u8, tsv, "#separator:tab\n#html:false\n#columns:"));
    try std.testing.expect(std.mem.indexOf(u8, tsv, "ubiquitous\tadj.\tPresent everywhere.\tSensors became ubiquitous in modern cities.\tDesign Notes\n") != null);
    var rbuf: [512]u8 = undefined;
    const row = try VocabStore.formatAnkiRow(&store.entries[0], &rbuf);
    try std.testing.expect(std.mem.startsWith(u8, row, "ubiquitous\tadj.\t"));
}
