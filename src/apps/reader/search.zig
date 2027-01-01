//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap in-book full-text search engine over raw XHTML or plain text
//! chapters. Strips tags and decodes common HTML entities on the fly, performs
//! Unicode case-folding and Unicode word-boundary classification across
//! Latin-1, Latin Extended-A/B, Greek, Cyrillic, Vietnamese, Arabic, Hebrew,
//! and CJK (`RA8FW-2551`), maps byte offsets to reflowed pages via
//! `ChapterPageIndex`, and extracts UTF-8-safe context snippets.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const epub_mod = @import("epub_adapter.zig");
const library_mod = @import("library.zig");

pub const max_hits: usize = 64;
pub const max_query_len: usize = 64;
pub const max_snippet_len: usize = 96;

pub const SearchOptions = struct {
    case_sensitive: bool = false,
    whole_word: bool = false,
    strip_html: bool = true,
};

pub const InBookHit = struct {
    book_id: u32 = 0,
    spine_index: u16 = 0,
    page_index: u32 = 0,
    byte_offset: u32 = 0,
    match_len: u16 = 0,
    match_start_in_snippet: u8 = 0,
    snippet_buf: [max_snippet_len]u8 = @splat(0),
    snippet_len: u8 = 0,

    pub fn snippet(self: *const InBookHit) []const u8 {
        return self.snippet_buf[0..self.snippet_len];
    }
};

pub const SearchUiState = struct {
    window_offset: usize = 0,
    window_dirty: bool = false,
};

/// Unicode simple case-folding covering ASCII, Latin-1 Supplement, Latin
/// Extended-A, Greek (including final sigma), Cyrillic, Vietnamese (Latin
/// Extended Additional), and Fullwidth Latin (`RA8FW-2551`).
pub fn unicodeFoldLower(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    if (cp < 0x80) return cp;
    // Latin-1 Supplement uppercase: U+00C0..U+00D6, U+00D8..U+00DE -> +0x20
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return cp + 0x20;
    // Latin Extended-A
    if (cp >= 0x0100 and cp <= 0x017F) {
        if (cp == 0x0130) return 'i'; // Turkish dotted I -> i
        if (cp == 0x0178) return 0x00FF; // Y with diaeresis -> y with diaeresis
        if (cp <= 0x012E and (cp & 1) == 0) return cp + 1;
        if (cp >= 0x0132 and cp <= 0x0136 and (cp & 1) == 0) return cp + 1;
        if (cp >= 0x0139 and cp <= 0x0147 and (cp & 1) == 1) return cp + 1;
        if (cp >= 0x014A and cp <= 0x0176 and (cp & 1) == 0) return cp + 1;
        if (cp >= 0x0179 and cp <= 0x017D and (cp & 1) == 1) return cp + 1;
        return cp;
    }
    // Greek & Coptic
    if (cp >= 0x0386 and cp <= 0x03CE) {
        if (cp == 0x0386) return 0x03AC; // Alpha tonos
        if (cp >= 0x0388 and cp <= 0x038A) return cp + 0x25; // Epsilon/Eta/Iota tonos
        if (cp == 0x038C) return 0x03CC; // Omicron tonos
        if (cp == 0x038E or cp == 0x038F) return cp + 0x3F; // Upsilon/Omega tonos
        if ((cp >= 0x0391 and cp <= 0x03A1) or (cp >= 0x03A3 and cp <= 0x03AB)) return cp + 0x20;
        if (cp == 0x03C2) return 0x03C3; // Final sigma -> medial sigma
        return cp;
    }
    // Cyrillic
    if (cp >= 0x0400 and cp <= 0x040F) return cp + 0x50;
    if (cp >= 0x0410 and cp <= 0x042F) return cp + 0x20;
    if (cp >= 0x0460 and cp <= 0x0480 and (cp & 1) == 0) return cp + 1;
    if (cp >= 0x048A and cp <= 0x04BE and (cp & 1) == 0) return cp + 1;
    if (cp >= 0x04C1 and cp <= 0x04CD and (cp & 1) == 1) return cp + 1;
    if (cp >= 0x04D0 and cp <= 0x04FE and (cp & 1) == 0) return cp + 1;
    // Latin Extended Additional (Vietnamese, German capital sharp-s)
    if (cp == 0x1E9E) return 0x00DF;
    if (cp >= 0x1E00 and cp <= 0x1EFF and (cp & 1) == 0) return cp + 1;
    // Fullwidth ASCII Latin A..Z -> a..z
    if (cp >= 0xFF21 and cp <= 0xFF3A) return cp + 0x20;
    return cp;
}

/// Returns `true` for Unicode letters, digits, combining marks, and `'_'` used
/// for whole-word boundary checks across Western, Greek, Cyrillic, Arabic,
/// Hebrew, and Vietnamese scripts (`RA8FW-2551`).
pub fn isUnicodeWordChar(cp: u21) bool {
    if (cp < 0x80) {
        const b: u8 = @intCast(cp);
        return std.ascii.isAlphanumeric(b) or b == '_';
    }
    return (cp >= 0x00C0 and cp <= 0x00D6) or
        (cp >= 0x00D8 and cp <= 0x00F6) or
        (cp >= 0x00F8 and cp <= 0x024F) or
        (cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x0370 and cp <= 0x03FF) or
        (cp >= 0x0400 and cp <= 0x052F) or
        (cp >= 0x05D0 and cp <= 0x05EA) or
        (cp >= 0x0620 and cp <= 0x064A) or
        (cp >= 0x0660 and cp <= 0x06D5) or
        (cp >= 0x0E01 and cp <= 0x0E3A) or
        (cp >= 0x0E40 and cp <= 0x0E4E) or
        (cp >= 0x1E00 and cp <= 0x1EFF) or
        (cp >= 0xFF10 and cp <= 0xFF19) or
        (cp >= 0xFF21 and cp <= 0xFF3A) or
        (cp >= 0xFF41 and cp <= 0xFF5A);
}

fn isCjkUnspaced(cp: u21) bool {
    return (cp >= 0x3040 and cp <= 0x30FF) or
        (cp >= 0x3400 and cp <= 0x9FFF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0x20000 and cp <= 0x323AF);
}

/// Decodes a UTF-8 string into `out_cps` (applying optional Unicode case-folding).
pub fn decodeQueryCodepoints(text: []const u8, case_sensitive: bool, out_cps: []u21) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out_cps.len) {
        const dec = decodeNextUtf8(text, i);
        i = dec.next;
        const cp = if (dec.cp < 0x80 and isAsciiSpace(@intCast(dec.cp))) @as(u21, ' ') else dec.cp;
        out_cps[n] = if (case_sensitive) cp else unicodeFoldLower(cp);
        n += 1;
    }
    return n;
}

pub const InBookSearch = struct {
    query_buf: [max_query_len]u8 = @splat(0),
    query_len: u8 = 0,
    options: SearchOptions = .{},
    hits: [max_hits]InBookHit = @splat(.{}),
    hit_count: usize = 0,
    active_hit: usize = 0,
    truncated: bool = false,
    window_offset: usize = 0,
    total_matches: usize = 0,
    chapters_scanned: u16 = 0,
    total_chapters: u16 = 0,
    scan_complete: bool = false,

    pub fn init() InBookSearch {
        return .{};
    }

    pub fn clear(self: *InBookSearch) void {
        self.query_len = 0;
        self.hit_count = 0;
        self.active_hit = 0;
        self.truncated = false;
        self.window_offset = 0;
        self.total_matches = 0;
        self.chapters_scanned = 0;
        self.total_chapters = 0;
        self.scan_complete = false;
    }

    pub fn queryText(self: *const InBookSearch) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn startQuery(self: *InBookSearch, query: []const u8, options: SearchOptions) void {
        self.startQueryWindow(query, options, 0);
    }

    pub fn startQueryWindow(self: *InBookSearch, query: []const u8, options: SearchOptions, window_offset: usize) void {
        self.clear();
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        const n = ui_gfx.utf8SafeLen(trimmed[0..@min(trimmed.len, max_query_len)]);
        @memcpy(self.query_buf[0..n], trimmed[0..n]);
        self.query_len = @intCast(n);
        self.options = options;
        self.window_offset = window_offset;
    }

    pub fn hasPrevWindow(self: *const InBookSearch) bool {
        return self.window_offset > 0;
    }

    pub fn hasNextWindow(self: *const InBookSearch) bool {
        return self.window_offset + self.hit_count < self.total_matches;
    }

    pub fn nextWindowOffset(self: *const InBookSearch) usize {
        return self.window_offset + max_hits;
    }

    pub fn prevWindowOffset(self: *const InBookSearch) usize {
        return self.window_offset -| max_hits;
    }

    pub fn scanPlainPage(self: *InBookSearch, book_id: u32, page_index: u32, page_text: []const u8) usize {
        const saved_strip = self.options.strip_html;
        self.options.strip_html = false;
        defer self.options.strip_html = saved_strip;
        const before = self.hit_count;
        const added = self.scanChapter(book_id, 0, page_text, null);
        for (before..self.hit_count) |idx| {
            self.hits[idx].page_index = page_index;
        }
        return added;
    }

    /// Scans `chapter_bytes` (XHTML or plain text) with Unicode case-folding &
    /// Unicode word-boundary checks, appending matching hits into `self.hits`.
    pub fn scanChapter(
        self: *InBookSearch,
        book_id: u32,
        spine_index: u16,
        chapter_bytes: []const u8,
        page_index_opt: ?*const epub_mod.ChapterPageIndex,
    ) usize {
        const needle = self.queryText();
        if (needle.len == 0 or chapter_bytes.len == 0) return 0;

        var needle_cps: [max_query_len]u21 = undefined;
        const needle_len = decodeQueryCodepoints(needle, self.options.case_sensitive, &needle_cps);
        if (needle_len == 0) return 0;
        const needle_first_cjk = isCjkUnspaced(needle_cps[0]);
        const needle_last_cjk = isCjkUnspaced(needle_cps[needle_len - 1]);

        var added: usize = 0;
        const ring_cap = max_query_len + 16;
        var ring_cps: [ring_cap]u21 = @splat(0);
        var ring_offsets: [ring_cap]u32 = @splat(0);
        var ring_end_offsets: [ring_cap]u32 = @splat(0);
        var ring_len: usize = 0;

        var skip_depth: usize = 0;
        var last_was_space = true;
        var prev_boundary_ok = true;
        var i: usize = 0;

        while (i < chapter_bytes.len) {
            const b = chapter_bytes[i];

            if (self.options.strip_html and b == '<') {
                if (std.mem.startsWith(u8, chapter_bytes[i..], "<!--")) {
                    const close_rel = std.mem.indexOf(u8, chapter_bytes[i + 4 ..], "-->") orelse break;
                    i = i + 4 + close_rel + 3;
                    continue;
                }
                const gt = std.mem.indexOfScalar(u8, chapter_bytes[i..], '>') orelse break;
                const tag = chapter_bytes[i .. i + gt + 1];
                if (isSkipOpen(tag) and !isSelfClosingTag(tag)) {
                    skip_depth +|= 1;
                } else if (isSkipClose(tag)) {
                    if (skip_depth > 0) skip_depth -= 1;
                } else if (skip_depth == 0 and isBlockTag(tag) and !last_was_space) {
                    pushCpRing(&ring_cps, &ring_offsets, &ring_end_offsets, &ring_len, ' ', @intCast(i), @intCast(i + gt + 1));
                    last_was_space = true;
                }
                i += gt + 1;
                continue;
            }

            if (skip_depth > 0) {
                i += 1;
                continue;
            }

            const src_off: u32 = @intCast(i);
            var dec_buf: [8]u8 = undefined;
            var chunk: []const u8 = undefined;
            var step: usize = 0;

            if (self.options.strip_html and b == '&') {
                if (std.mem.indexOfScalar(u8, chapter_bytes[i..@min(i + 12, chapter_bytes.len)], ';')) |semi| {
                    const dlen = epub_mod.decodeEntity(chapter_bytes[i + 1 .. i + semi], &dec_buf);
                    if (dlen > 0) {
                        chunk = dec_buf[0..dlen];
                        step = semi + 1;
                    }
                }
            }
            if (step == 0) {
                const dec = decodeNextUtf8(chapter_bytes, i);
                step = dec.next - i;
                chunk = chapter_bytes[i..dec.next];
            }
            i += step;
            const src_end: u32 = @intCast(i);

            var ci: usize = 0;
            while (ci < chunk.len) {
                const dec = decodeNextUtf8(chunk, ci);
                ci = dec.next;
                const norm_cp: u21 = if (dec.cp < 0x80 and isAsciiSpace(@intCast(dec.cp))) ' ' else dec.cp;
                if (norm_cp == ' ' and last_was_space) continue;
                last_was_space = (norm_cp == ' ');
                const folded_cp = if (self.options.case_sensitive) norm_cp else unicodeFoldLower(norm_cp);
                pushCpRing(&ring_cps, &ring_offsets, &ring_end_offsets, &ring_len, folded_cp, src_off, src_end);

                if (ring_len >= needle_len) {
                    const cand_start = ring_len - needle_len;
                    if (std.mem.eql(u21, ring_cps[cand_start..ring_len], needle_cps[0..needle_len])) {
                        const left_ok = if (!self.options.whole_word or needle_first_cjk) true else blk: {
                            if (cand_start == 0) break :blk prev_boundary_ok;
                            break :blk !isUnicodeWordChar(ring_cps[cand_start - 1]);
                        };
                        const right_ok = if (!self.options.whole_word or needle_last_cjk) true else blk: {
                            const next_cp = peekNextPlainCodepoint(chapter_bytes, i, self.options.strip_html);
                            break :blk if (next_cp) |ncp| !isUnicodeWordChar(ncp) else true;
                        };

                        if (left_ok and right_ok) {
                            const global_idx = self.total_matches;
                            self.total_matches += 1;
                            if (global_idx >= self.window_offset) {
                                if (self.hit_count < max_hits) {
                                    const match_off = ring_offsets[cand_start];
                                    const match_end = ring_end_offsets[ring_len - 1];
                                    const match_bytes: u16 = @intCast(@min(match_end -| match_off, std.math.maxInt(u16)));
                                    const pg: u32 = if (page_index_opt) |pidx| pidx.pageForByteOffset(match_off) else 0;
                                    var hit = InBookHit{
                                        .book_id = book_id,
                                        .spine_index = spine_index,
                                        .page_index = pg,
                                        .byte_offset = match_off,
                                        .match_len = if (match_bytes > 0) match_bytes else @intCast(needle.len),
                                    };
                                    buildSnippet(chapter_bytes, match_off, hit.match_len, self.options.strip_html, &hit);
                                    self.hits[self.hit_count] = hit;
                                    self.hit_count += 1;
                                    added += 1;
                                } else {
                                    self.truncated = true;
                                }
                            }
                        }
                    }
                }
                if (ring_len == ring_cps.len) {
                    prev_boundary_ok = !isUnicodeWordChar(ring_cps[0]);
                }
            }
        }
        return added;
    }

    pub fn currentHit(self: *const InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0 or self.active_hit >= self.hit_count) return null;
        return &self.hits[self.active_hit];
    }

    pub fn nextHit(self: *InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0) return null;
        self.active_hit = (self.active_hit + 1) % self.hit_count;
        return &self.hits[self.active_hit];
    }

    pub fn prevHit(self: *InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0) return null;
        self.active_hit = if (self.active_hit == 0) self.hit_count - 1 else self.active_hit - 1;
        return &self.hits[self.active_hit];
    }

    pub fn selectHit(self: *InBookSearch, idx: usize) ?*const InBookHit {
        if (idx >= self.hit_count) return null;
        self.active_hit = idx;
        return &self.hits[idx];
    }

    pub fn hasHits(self: *const InBookSearch) bool {
        return self.hit_count > 0;
    }

    pub fn exportToLibraryHits(self: *const InBookSearch, out: []library_mod.SearchHit) usize {
        const count = @min(self.hit_count, out.len);
        for (0..count) |idx| {
            const src = &self.hits[idx];
            var dst = library_mod.SearchHit{
                .book_id = src.book_id,
                .chapter = src.spine_index,
                .page = src.page_index,
                .byte_offset = src.byte_offset,
                .score = 1000 -| @as(u16, @intCast(idx)),
                .from_full_text = true,
            };
            const sn = @min(src.snippet_len, library_mod.max_snippet_len);
            @memcpy(dst.snippet_buf[0..sn], src.snippet_buf[0..sn]);
            dst.snippet_len = @intCast(sn);
            out[idx] = dst;
        }
        return count;
    }
};

fn decodeNextUtf8(src: []const u8, start: usize) struct { cp: u21, next: usize } {
    if (start >= src.len) return .{ .cp = 0, .next = src.len };
    const b = src[start];
    if (b < 0x80) return .{ .cp = b, .next = start + 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = b, .next = start + 1 };
    if (start + n > src.len) return .{ .cp = b, .next = start + 1 };
    const cp = std.unicode.utf8Decode(src[start .. start + n]) catch return .{ .cp = b, .next = start + 1 };
    return .{ .cp = cp, .next = start + n };
}

fn pushCpRing(
    cps: []u21,
    offsets: []u32,
    end_offsets: []u32,
    len: *usize,
    cp: u21,
    off: u32,
    end_off: u32,
) void {
    if (len.* < cps.len) {
        cps[len.*] = cp;
        offsets[len.*] = off;
        end_offsets[len.*] = end_off;
        len.* += 1;
        return;
    }
    const keep = cps.len - 1;
    std.mem.copyForwards(u21, cps[0..keep], cps[1..]);
    std.mem.copyForwards(u32, offsets[0..keep], offsets[1..]);
    std.mem.copyForwards(u32, end_offsets[0..keep], end_offsets[1..]);
    cps[keep] = cp;
    offsets[keep] = off;
    end_offsets[keep] = end_off;
}

fn buildSnippet(src: []const u8, match_off: u32, match_len: usize, strip_html: bool, hit: *InBookHit) void {
    if (match_off >= src.len) return;
    var start_scan: usize = if (match_off > 32) @as(usize, match_off) - 32 else 0;
    while (start_scan < match_off and (src[start_scan] & 0xC0) == 0x80) : (start_scan += 1) {}
    const end_u64: u64 = @as(u64, match_off) + @as(u64, match_len) + 56;
    const end_scan: usize = @intCast(@min(end_u64, @as(u64, src.len)));
    var out_i: usize = 0;
    var last_space = true;
    var match_marked = false;
    var i: usize = start_scan;

    while (i < end_scan and out_i < max_snippet_len) {
        if (!match_marked and i >= match_off) {
            hit.match_start_in_snippet = @intCast(out_i);
            match_marked = true;
        }
        const b = src[i];
        if (strip_html and b == '<') {
            if (std.mem.startsWith(u8, src[i..end_scan], "<!--")) {
                const close_rel = std.mem.indexOf(u8, src[i + 4 .. end_scan], "-->") orelse break;
                i = i + 4 + close_rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, src[i..end_scan], '>') orelse break;
            const tag = src[i .. i + gt + 1];
            if (isBlockTag(tag) and !last_space and out_i < max_snippet_len) {
                hit.snippet_buf[out_i] = ' ';
                out_i += 1;
                last_space = true;
            }
            i += gt + 1;
            continue;
        }
        if (strip_html and b == '&') {
            if (std.mem.indexOfScalar(u8, src[i..@min(i + 12, end_scan)], ';')) |semi| {
                var dec_buf: [8]u8 = undefined;
                const dlen = epub_mod.decodeEntity(src[i + 1 .. i + semi], &dec_buf);
                if (dlen > 0) {
                    const copy_n = @min(dlen, max_snippet_len - out_i);
                    @memcpy(hit.snippet_buf[out_i .. out_i + copy_n], dec_buf[0..copy_n]);
                    out_i += copy_n;
                    last_space = (dec_buf[copy_n - 1] == ' ');
                    i += semi + 1;
                    continue;
                }
            }
        }
        if (isAsciiSpace(b)) {
            if (!last_space) {
                hit.snippet_buf[out_i] = ' ';
                out_i += 1;
                last_space = true;
            }
            i += 1;
            continue;
        }
        hit.snippet_buf[out_i] = b;
        out_i += 1;
        last_space = false;
        i += 1;
    }
    hit.snippet_len = @intCast(ui_gfx.utf8SafeLen(hit.snippet_buf[0..out_i]));
}

fn peekNextPlainCodepoint(src: []const u8, start: usize, strip_html: bool) ?u21 {
    var i = start;
    while (i < src.len) {
        if (strip_html and src[i] == '<') {
            if (std.mem.startsWith(u8, src[i..], "<!--")) {
                const close_rel = std.mem.indexOf(u8, src[i + 4 ..], "-->") orelse return null;
                i = i + 4 + close_rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, src[i..], '>') orelse return null;
            const tag = src[i .. i + gt + 1];
            i += gt + 1;
            if (isBlockTag(tag)) return ' ';
            continue;
        }
        return decodeNextUtf8(src, i).cp;
    }
    return null;
}

const isAsciiSpace = @import("epub_opf.zig").isAsciiSpace;

fn isSelfClosingTag(tag: []const u8) bool {
    return tag.len >= 2 and tag[tag.len - 2] == '/';
}

fn isBlockTag(tag: []const u8) bool {
    const names = [_][]const u8{
        "<p",       "</p",       "<br",  "<div", "</div",       "<li",          "</li",
        "<h1",      "</h1",      "<h2",  "</h2", "<h3",         "</h3",         "<h4",
        "</h4",     "<h5",       "</h5", "<h6",  "</h6",        "<tr",          "</tr",
        "<td",      "</td",      "<th",  "</th", "<blockquote", "</blockquote", "<hr",
        "<section", "</section",
    };
    inline for (names) |nm| {
        if (startsWithTag(tag, nm)) return true;
    }
    return false;
}

fn isSkipOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

fn isSkipClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
}

fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or tag[prefix.len] == '>' or tag[prefix.len] == '/' or isAsciiSpace(tag[prefix.len]);
}

test "in-book search strips HTML, decodes entities, honors whole-word, and maps pages" {
    const xhtml =
        \\<html><head><title>monster ignored</title></head>
        \\<body>
        \\<p>The monster &amp; monsters walked across Geneva.</p>
        \\<p>Another Monster appeared near the glacier.</p>
        \\</body></html>
    ;

    const page_idx = epub_mod.indexChapterPages(xhtml, 2, .{});
    var search = InBookSearch.init();

    search.startQuery("monster", .{ .whole_word = true, .case_sensitive = false });
    const found = search.scanChapter(7, 2, xhtml, &page_idx);
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expectEqual(@as(u16, 2), search.hits[0].spine_index);
    try std.testing.expect(search.hits[0].snippet().len > 0);
    try std.testing.expect(std.mem.indexOf(u8, search.hits[0].snippet(), "monster") != null);

    try std.testing.expectEqual(search.hits[0].byte_offset, search.currentHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[1].byte_offset, search.nextHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[0].byte_offset, search.nextHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[1].byte_offset, search.prevHit().?.byte_offset);

    var lib_hits: [4]library_mod.SearchHit = undefined;
    try std.testing.expectEqual(@as(usize, 2), search.exportToLibraryHits(&lib_hits));
    try std.testing.expect(lib_hits[0].from_full_text);
    try std.testing.expectEqual(@as(u32, 7), lib_hits[0].book_id);
}

test "RA8FW-2551: Unicode case-folding and whole-word classification across Latin-1, Greek, Cyrillic, and CJK" {
    const doc =
        "<p>CAF\xC3\x89 caf\xC3\xA9 caf\xC3\xA9s \xCE\x9B\xCF\x8C\xCE\xB3\xCE\xBF\xCF\x82 " ++
        "\xCE\xBB\xCF\x8C\xCE\xB3\xCE\xBF\xCF\x83 \xD0\x9C\xD0\x98\xD0\xA0 \xD0\xBC\xD0\xB8\xD1\x80 " ++
        "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E\xE3\x81\xAE\xE6\x9C\xAC</p>";

    var search = InBookSearch.init();

    // Latin-1 accented case-fold + whole-word skips "cafes" (plural with 's').
    search.startQuery("caf\xC3\xA9", .{ .whole_word = true, .case_sensitive = false });
    try std.testing.expectEqual(@as(usize, 2), search.scanChapter(1, 0, doc, null));

    // Greek case-folding + final sigma normalization (Logos / logos).
    search.startQuery("\xCE\xBB\xCF\x8C\xCE\xB3\xCE\xBF\xCF\x82", .{ .whole_word = true, .case_sensitive = false });
    try std.testing.expectEqual(@as(usize, 2), search.scanChapter(1, 0, doc, null));

    // Cyrillic case-folding (MIR / mir).
    search.startQuery("\xD0\xBC\xD0\xB8\xD1\x80", .{ .whole_word = true, .case_sensitive = false });
    try std.testing.expectEqual(@as(usize, 2), search.scanChapter(1, 0, doc, null));

    // CJK matches inside unspaced text even when whole_word = true.
    search.startQuery("\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E", .{ .whole_word = true, .case_sensitive = false });
    try std.testing.expectEqual(@as(usize, 1), search.scanChapter(1, 0, doc, null));
}

test "in-book search runs directly over real inflated Importance of Being Earnest EPUB chapter" {
    const zip_mod = @import("zip_reader.zig");
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/The Importance of Being Earnest - Oscar Wilde.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(raw);

    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);

    const archive = try zip_mod.ZipArchive.parse(raw);
    var cont_buf: [1024]u8 = undefined;
    const cont = try archive.readEntryByName(raw, "META-INF/container.xml", &cont_buf);
    const opf_path = zip_mod.extractContainerRootfile(cont).?;
    const opf = try archive.readEntryByName(raw, opf_path, scratch);
    const pkg = try epub_mod.parseOpf(opf);

    var search = InBookSearch.init();
    search.startQuery("Algernon", .{ .whole_word = true, .case_sensitive = false });

    var total_hits: usize = 0;
    var path_buf: [160]u8 = undefined;
    const limit = @min(pkg.spine_count, 8);
    for (0..limit) |si| {
        const ch_path = zip_mod.resolveOpfHref(opf_path, pkg.spine[si].href(), &path_buf) orelse continue;
        const xhtml = archive.readEntryByName(raw, ch_path, scratch) catch continue;
        const pidx = epub_mod.indexChapterPages(xhtml, @intCast(si), .{});
        total_hits += search.scanChapter(1, @intCast(si), xhtml, &pidx);
    }
    try std.testing.expect(total_hits >= 1);
    try std.testing.expect(search.currentHit() != null);
}

test "RA8FW-2409: windowed in-book search lifts 64-hit cap and scans multi-page PDF text" {
    var search = InBookSearch.init();
    var page_buf: [600]u8 = undefined;
    var pos: usize = 0;
    for (0..30) |_| {
        const tok = "lemma theorem ";
        @memcpy(page_buf[pos .. pos + tok.len], tok);
        pos += tok.len;
    }
    const page_txt = page_buf[0..pos];

    search.startQueryWindow("lemma", .{ .whole_word = true }, 0);
    _ = search.scanPlainPage(9, 0, page_txt);
    _ = search.scanPlainPage(9, 1, page_txt);
    _ = search.scanPlainPage(9, 2, page_txt);
    try std.testing.expectEqual(@as(usize, 90), search.total_matches);
    try std.testing.expectEqual(@as(usize, max_hits), search.hit_count);
    try std.testing.expect(search.truncated);
    try std.testing.expect(search.hasNextWindow());
    try std.testing.expect(!search.hasPrevWindow());

    const next_off = search.nextWindowOffset();
    search.startQueryWindow("lemma", .{ .whole_word = true }, next_off);
    _ = search.scanPlainPage(9, 0, page_txt);
    _ = search.scanPlainPage(9, 1, page_txt);
    _ = search.scanPlainPage(9, 2, page_txt);
    try std.testing.expectEqual(@as(usize, 90), search.total_matches);
    try std.testing.expectEqual(@as(usize, 26), search.hit_count);
    try std.testing.expectEqual(@as(u32, 2), search.hits[0].page_index);
    try std.testing.expect(search.hasPrevWindow());
    try std.testing.expect(!search.hasNextWindow());
}
