//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bookmarks, highlights, notes, zero-heap JSON persistence, and Markdown/JSON
//! export/import round-trip aligned with `packages/fw_library`. Freestanding Zig.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const max_bookmarks: usize = 64;
pub const max_highlights: usize = 128;
pub const max_label_len: usize = 64;
pub const max_quote_len: usize = 256;
pub const max_note_len: usize = 256;

pub const JSON_VERSION: u16 = 1;

pub const AnnotationError = error{
    StoreFull,
    NotFound,
    BufferTooSmall,
    UnsupportedVersion,
    CorruptPayload,
    InvalidJson,
};

pub const HighlightColor = enum(u8) {
    yellow = 0,
    green = 1,
    blue = 2,
    pink = 3,
    orange = 4,
    underline = 5,

    pub fn name(self: HighlightColor) []const u8 {
        return switch (self) {
            .yellow => "yellow",
            .green => "green",
            .blue => "blue",
            .pink => "pink",
            .orange => "orange",
            .underline => "underline",
        };
    }

    pub fn fromName(s: []const u8) ?HighlightColor {
        if (std.ascii.eqlIgnoreCase(s, "yellow")) return .yellow;
        if (std.ascii.eqlIgnoreCase(s, "green")) return .green;
        if (std.ascii.eqlIgnoreCase(s, "blue")) return .blue;
        if (std.ascii.eqlIgnoreCase(s, "pink")) return .pink;
        if (std.ascii.eqlIgnoreCase(s, "orange")) return .orange;
        if (std.ascii.eqlIgnoreCase(s, "underline")) return .underline;
        return null;
    }
};

pub const Locator = struct {
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    start_offset: u32 = 0,
    end_offset: u32 = 0,
    /// Optional normalized PDF page bounding rect in permille (`0..1000`).
    pdf_x0: u16 = 0,
    pdf_y0: u16 = 0,
    pdf_x1: u16 = 0,
    pdf_y1: u16 = 0,

    pub fn hasPdfRect(self: Locator) bool {
        return self.pdf_x1 > self.pdf_x0 and self.pdf_y1 > self.pdf_y0;
    }
};

pub const Bookmark = struct {
    id: u32 = 0,
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    created_ts: u64 = 0,
    label_buf: [max_label_len]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn label(self: *const Bookmark) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub const Highlight = struct {
    id: u32 = 0,
    locator: Locator = .{},
    color: HighlightColor = .yellow,
    created_ts: u64 = 0,
    updated_ts: u64 = 0,
    quote_buf: [max_quote_len]u8 = @splat(0),
    quote_len: u16 = 0,
    note_buf: [max_note_len]u8 = @splat(0),
    note_len: u16 = 0,

    pub fn quote(self: *const Highlight) []const u8 {
        return self.quote_buf[0..self.quote_len];
    }

    pub fn note(self: *const Highlight) []const u8 {
        return self.note_buf[0..self.note_len];
    }
};

pub const AnnotationManager = struct {
    bookmarks: [max_bookmarks]Bookmark = @splat(.{}),
    bookmark_count: usize = 0,
    highlights: [max_highlights]Highlight = @splat(.{}),
    highlight_count: usize = 0,
    next_id: u32 = 1,
    dirty: bool = false,

    pub fn init() AnnotationManager {
        return .{};
    }

    pub fn markDirty(self: *AnnotationManager) void {
        self.dirty = true;
    }

    pub fn clearDirty(self: *AnnotationManager) void {
        self.dirty = false;
    }

    pub fn isDirty(self: *const AnnotationManager) bool {
        return self.dirty;
    }

    /// Alias for `serialize` matching `ReaderSettings.encode`.
    pub fn encode(self: *const AnnotationManager, out: []u8) AnnotationError!usize {
        return self.serialize(out);
    }

    /// Alias for `deserialize` matching `ReaderSettings.decode`.
    pub fn decode(data: []const u8) AnnotationError!AnnotationManager {
        return deserialize(data);
    }

    pub fn addBookmark(
        self: *AnnotationManager,
        book_id: u32,
        chapter_index: u16,
        page_index: u32,
        label_text: []const u8,
        ts: u64,
    ) AnnotationError!u32 {
        if (self.bookmark_count >= max_bookmarks) return error.StoreFull;
        const id = self.allocNextId();

        var bm = Bookmark{
            .id = id,
            .book_id = book_id,
            .chapter_index = chapter_index,
            .page_index = page_index,
            .created_ts = ts,
        };
        bm.label_len = copyTruncU8(&bm.label_buf, label_text);
        self.bookmarks[self.bookmark_count] = bm;
        self.bookmark_count += 1;
        self.dirty = true;
        return id;
    }

    /// Toggles a bookmark on `(book_id, chapter_index, page_index)`.
    /// Returns `true` if added, `false` if removed. Keyed per chapter so
    /// multi-chapter books never collide on matching page numbers (`RA8FW-2407`).
    pub fn toggleBookmark(
        self: *AnnotationManager,
        book_id: u32,
        chapter_index: u16,
        page_index: u32,
        label_text: []const u8,
        ts: u64,
    ) AnnotationError!bool {
        for (0..self.bookmark_count) |i| {
            const bm = &self.bookmarks[i];
            if (bm.book_id == book_id and bm.chapter_index == chapter_index and bm.page_index == page_index) {
                try self.removeBookmark(bm.id);
                return false;
            }
        }
        _ = try self.addBookmark(book_id, chapter_index, page_index, label_text, ts);
        return true;
    }

    pub fn isChapterPageBookmarked(self: *const AnnotationManager, book_id: u32, chapter_index: u16, page_index: u32) bool {
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id == book_id and bm.chapter_index == chapter_index and bm.page_index == page_index) return true;
        }
        return false;
    }

    pub fn isPageBookmarked(self: *const AnnotationManager, book_id: u32, page_index: u32) bool {
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id == book_id and bm.page_index == page_index) return true;
        }
        return false;
    }

    pub fn removeBookmark(self: *AnnotationManager, id: u32) AnnotationError!void {
        for (0..self.bookmark_count) |i| {
            if (self.bookmarks[i].id == id) {
                var j = i;
                while (j + 1 < self.bookmark_count) : (j += 1) {
                    self.bookmarks[j] = self.bookmarks[j + 1];
                }
                self.bookmark_count -= 1;
                self.bookmarks[self.bookmark_count] = .{};
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn addHighlight(
        self: *AnnotationManager,
        locator: Locator,
        color: HighlightColor,
        quote_text: []const u8,
        note_text: []const u8,
        ts: u64,
    ) AnnotationError!u32 {
        if (self.highlight_count >= max_highlights) return error.StoreFull;
        const id = self.allocNextId();

        var hl = Highlight{
            .id = id,
            .locator = locator,
            .color = color,
            .created_ts = ts,
            .updated_ts = ts,
        };
        hl.quote_len = copyTruncU16(&hl.quote_buf, quote_text);
        hl.note_len = copyTruncU16(&hl.note_buf, note_text);
        self.highlights[self.highlight_count] = hl;
        self.highlight_count += 1;
        self.dirty = true;
        return id;
    }

    pub fn updateHighlightNote(
        self: *AnnotationManager,
        id: u32,
        new_note: []const u8,
        color: ?HighlightColor,
        ts: u64,
    ) AnnotationError!void {
        for (self.highlights[0..self.highlight_count]) |*hl| {
            if (hl.id == id) {
                @memset(&hl.note_buf, 0);
                hl.note_len = copyTruncU16(&hl.note_buf, new_note);
                if (color) |c| hl.color = c;
                hl.updated_ts = ts;
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn removeHighlight(self: *AnnotationManager, id: u32) AnnotationError!void {
        for (0..self.highlight_count) |i| {
            if (self.highlights[i].id == id) {
                var j = i;
                while (j + 1 < self.highlight_count) : (j += 1) {
                    self.highlights[j] = self.highlights[j + 1];
                }
                self.highlight_count -= 1;
                self.highlights[self.highlight_count] = .{};
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn bookmarksForBook(self: *const AnnotationManager, book_id: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.bookmark_count) |i| {
            if (self.bookmarks[i].book_id == book_id and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    pub fn highlightsForBook(self: *const AnnotationManager, book_id: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.highlight_count) |i| {
            if (self.highlights[i].locator.book_id == book_id and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    pub fn highlightsOnPage(self: *const AnnotationManager, book_id: u32, page_index: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.highlight_count) |i| {
            const loc = self.highlights[i].locator;
            if (loc.book_id == book_id and loc.page_index == page_index and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    pub fn highlightsOnChapterPage(
        self: *const AnnotationManager,
        book_id: u32,
        chapter_index: u16,
        page_index: u32,
        out_indices: []usize,
    ) usize {
        var n: usize = 0;
        for (0..self.highlight_count) |i| {
            const loc = self.highlights[i].locator;
            if (loc.book_id == book_id and loc.chapter_index == chapter_index and loc.page_index == page_index and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    /// Serializes all bookmarks and highlights into deterministic RFC 8259 JSON (zero heap).
    pub noinline fn serialize(self: *const AnnotationManager, out: []u8) AnnotationError!usize {
        if (self.bookmark_count > max_bookmarks or self.highlight_count > max_highlights) return error.StoreFull;
        var pos: usize = 0;
        pos = try appendKvUint(out, pos, "{\"version\":", JSON_VERSION);
        pos = try appendKvUint(out, pos, ",\"next_id\":", self.next_id);
        pos = try appendStr(out, pos, ",\"bookmarks\":[");

        for (self.bookmarks[0..self.bookmark_count], 0..) |bm, idx| {
            if (idx > 0) pos = try appendStr(out, pos, ",");
            pos = try appendKvUint(out, pos, "{\"id\":", bm.id);
            pos = try appendKvUint(out, pos, ",\"book_id\":", bm.book_id);
            pos = try appendKvUint(out, pos, ",\"ch\":", bm.chapter_index);
            pos = try appendKvUint(out, pos, ",\"page\":", bm.page_index);
            pos = try appendKvUint(out, pos, ",\"ts\":", bm.created_ts);
            pos = try appendKvStr(out, pos, ",\"label\":\"", bm.label());
            pos = try appendStr(out, pos, "}");
        }

        pos = try appendStr(out, pos, "],\"highlights\":[");
        for (self.highlights[0..self.highlight_count], 0..) |hl, idx| {
            if (idx > 0) pos = try appendStr(out, pos, ",");
            pos = try appendKvUint(out, pos, "{\"id\":", hl.id);
            pos = try appendKvUint(out, pos, ",\"book_id\":", hl.locator.book_id);
            pos = try appendKvUint(out, pos, ",\"ch\":", hl.locator.chapter_index);
            pos = try appendKvUint(out, pos, ",\"page\":", hl.locator.page_index);
            pos = try appendKvUint(out, pos, ",\"start\":", hl.locator.start_offset);
            pos = try appendKvUint(out, pos, ",\"end\":", hl.locator.end_offset);
            pos = try appendKvStr(out, pos, ",\"color\":\"", hl.color.name());
            pos = try appendKvUint(out, pos, ",\"ts\":", hl.created_ts);
            pos = try appendKvUint(out, pos, ",\"updated_ts\":", hl.updated_ts);
            pos = try appendKvStr(out, pos, ",\"quote\":\"", hl.quote());
            pos = try appendKvStr(out, pos, ",\"note\":\"", hl.note());
            pos = try appendStr(out, pos, "}");
        }
        pos = try appendStr(out, pos, "]}");
        return pos;
    }

    /// Parses strict zero-heap RFC 8259 JSON in-place into `out` (zero 77 KiB stack copy or `.rodata` template).
    pub noinline fn deserializeInto(data: []const u8, out: *AnnotationManager) AnnotationError!void {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
            return error.InvalidJson;
        }
        const ver = parseJsonU32(trimmed, "version") orelse return error.InvalidJson;
        if (ver != JSON_VERSION) return error.UnsupportedVersion;
        var next_id = @max(parseJsonU32(trimmed, "next_id") orelse return error.InvalidJson, 1);
        const bm_arr = (try extractJsonArray(trimmed, "bookmarks")) orelse return error.InvalidJson;
        const hl_arr = (try extractJsonArray(trimmed, "highlights")) orelse return error.InvalidJson;

        var bm_cnt: usize = 0;
        var bm_cur: usize = 0;
        while (nextJsonObject(bm_arr, &bm_cur)) |obj| {
            if (bm_cnt >= max_bookmarks) return error.StoreFull;
            const ch_u32 = parseJsonU32(obj, "ch") orelse return error.InvalidJson;
            if (ch_u32 > std.math.maxInt(u16)) return error.CorruptPayload;
            const raw_lbl = extractJsonStringRaw(obj, "label") orelse return error.InvalidJson;
            const bm = &out.bookmarks[bm_cnt];
            bm.* = .{
                .id = parseJsonU32(obj, "id") orelse return error.InvalidJson,
                .book_id = parseJsonU32(obj, "book_id") orelse return error.InvalidJson,
                .chapter_index = @intCast(ch_u32),
                .page_index = parseJsonU32(obj, "page") orelse return error.InvalidJson,
                .created_ts = parseJsonU64(obj, "ts") orelse return error.InvalidJson,
            };
            const lbl = try unescapeJsonString(raw_lbl, &bm.label_buf);
            bm.label_len = @intCast(ui_gfx.utf8SafeLen(lbl));
            bm_cnt += 1;
            if (bm.id >= next_id) next_id = if (bm.id == std.math.maxInt(u32)) 1 else bm.id + 1;
        }
        if (!isOnlyWsAndCommas(bm_arr[bm_cur..])) return error.InvalidJson;

        var hl_cnt: usize = 0;
        var hl_cur: usize = 0;
        while (nextJsonObject(hl_arr, &hl_cur)) |obj| {
            if (hl_cnt >= max_highlights) return error.StoreFull;
            const ch_u32 = parseJsonU32(obj, "ch") orelse return error.InvalidJson;
            if (ch_u32 > std.math.maxInt(u16)) return error.CorruptPayload;
            const color_raw = extractJsonStringRaw(obj, "color") orelse return error.InvalidJson;
            const color = HighlightColor.fromName(color_raw) orelse return error.CorruptPayload;
            const raw_q = extractJsonStringRaw(obj, "quote") orelse return error.InvalidJson;
            const raw_n = extractJsonStringRaw(obj, "note") orelse return error.InvalidJson;
            const hl = &out.highlights[hl_cnt];
            hl.* = .{
                .id = parseJsonU32(obj, "id") orelse return error.InvalidJson,
                .locator = .{
                    .book_id = parseJsonU32(obj, "book_id") orelse return error.InvalidJson,
                    .chapter_index = @intCast(ch_u32),
                    .page_index = parseJsonU32(obj, "page") orelse return error.InvalidJson,
                    .start_offset = parseJsonU32(obj, "start") orelse return error.InvalidJson,
                    .end_offset = parseJsonU32(obj, "end") orelse return error.InvalidJson,
                },
                .color = color,
                .created_ts = parseJsonU64(obj, "ts") orelse return error.InvalidJson,
                .updated_ts = parseJsonU64(obj, "updated_ts") orelse return error.InvalidJson,
            };
            const q = try unescapeJsonString(raw_q, &hl.quote_buf);
            hl.quote_len = @intCast(ui_gfx.utf8SafeLen(q));
            const n = try unescapeJsonString(raw_n, &hl.note_buf);
            hl.note_len = @intCast(ui_gfx.utf8SafeLen(n));
            hl_cnt += 1;
            if (hl.id >= next_id) next_id = if (hl.id == std.math.maxInt(u32)) 1 else hl.id + 1;
        }
        if (!isOnlyWsAndCommas(hl_arr[hl_cur..])) return error.InvalidJson;

        out.bookmark_count = bm_cnt;
        out.highlight_count = hl_cnt;
        out.next_id = next_id;
        out.dirty = false;
    }

    /// Parses strict zero-heap RFC 8259 JSON produced by `serialize` back into `AnnotationManager`.
    pub fn deserialize(data: []const u8) AnnotationError!AnnotationManager {
        var mgr: AnnotationManager = undefined;
        @memset(std.mem.asBytes(&mgr), 0);
        mgr.next_id = 1;
        try deserializeInto(data, &mgr);
        return mgr;
    }

    /// Exports bookmarks and highlights for `book_id` to clean Markdown in `out`.
    pub fn exportMarkdown(
        self: *const AnnotationManager,
        book_id: u32,
        book_title: []const u8,
        out: []u8,
    ) AnnotationError![]const u8 {
        var pos: usize = 0;
        pos = try appendStr(out, pos, "# ");
        pos = try appendStr(out, pos, book_title);
        pos = try appendStr(out, pos, "\n\n## Bookmarks\n");
        var bm_found = false;
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id != book_id) continue;
            bm_found = true;
            pos = try appendStr(out, pos, "- Ch.");
            pos = try appendUint(out, pos, @as(u32, bm.chapter_index) + 1);
            pos = try appendStr(out, pos, " p.");
            pos = try appendUint(out, pos, @as(u64, bm.page_index) + 1);
            pos = try appendStr(out, pos, ": ");
            pos = try appendStr(out, pos, bm.label());
            pos = try appendStr(out, pos, "\n");
        }
        if (!bm_found) pos = try appendStr(out, pos, "- (none)\n");

        pos = try appendStr(out, pos, "\n## Highlights\n");
        var hl_found = false;
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.locator.book_id != book_id) continue;
            hl_found = true;
            pos = try appendStr(out, pos, "> ");
            pos = try appendStr(out, pos, hl.quote());
            pos = try appendStr(out, pos, "\n- [");
            pos = try appendStr(out, pos, hl.color.name());
            pos = try appendStr(out, pos, "] Ch.");
            pos = try appendUint(out, pos, @as(u32, hl.locator.chapter_index) + 1);
            pos = try appendStr(out, pos, " p.");
            pos = try appendUint(out, pos, @as(u64, hl.locator.page_index) + 1);
            pos = try appendStr(out, pos, "\n");
            if (hl.note_len > 0) {
                pos = try appendStr(out, pos, "- Note: ");
                pos = try appendStr(out, pos, hl.note());
                pos = try appendStr(out, pos, "\n");
            }
            pos = try appendStr(out, pos, "\n");
        }
        if (!hl_found) pos = try appendStr(out, pos, "- (none)\n");
        return out[0..pos];
    }

    /// Exports bookmarks and highlights for `book_id` as JSON into `out`.
    pub fn exportJson(self: *const AnnotationManager, book_id: u32, out: []u8) AnnotationError![]const u8 {
        var pos: usize = 0;
        pos = try appendStr(out, pos, "{\"book_id\":");
        pos = try appendUint(out, pos, book_id);
        pos = try appendStr(out, pos, ",\"bookmarks\":[");
        var first = true;
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id != book_id) continue;
            if (!first) pos = try appendStr(out, pos, ",");
            first = false;
            pos = try appendStr(out, pos, "{\"id\":");
            pos = try appendUint(out, pos, bm.id);
            pos = try appendStr(out, pos, ",\"ch\":");
            pos = try appendUint(out, pos, bm.chapter_index);
            pos = try appendStr(out, pos, ",\"page\":");
            pos = try appendUint(out, pos, bm.page_index);
            pos = try appendStr(out, pos, ",\"label\":\"");
            pos = try appendJsonEscaped(out, pos, bm.label());
            pos = try appendStr(out, pos, "\"}");
        }
        pos = try appendStr(out, pos, "],\"highlights\":[");
        first = true;
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.locator.book_id != book_id) continue;
            if (!first) pos = try appendStr(out, pos, ",");
            first = false;
            pos = try appendStr(out, pos, "{\"id\":");
            pos = try appendUint(out, pos, hl.id);
            pos = try appendStr(out, pos, ",\"ch\":");
            pos = try appendUint(out, pos, hl.locator.chapter_index);
            pos = try appendStr(out, pos, ",\"page\":");
            pos = try appendUint(out, pos, hl.locator.page_index);
            pos = try appendStr(out, pos, ",\"color\":\"");
            pos = try appendStr(out, pos, hl.color.name());
            pos = try appendStr(out, pos, "\",\"quote\":\"");
            pos = try appendJsonEscaped(out, pos, hl.quote());
            pos = try appendStr(out, pos, "\",\"note\":\"");
            pos = try appendJsonEscaped(out, pos, hl.note());
            pos = try appendStr(out, pos, "\"}");
        }
        pos = try appendStr(out, pos, "]}");
        return out[0..pos];
    }

    fn allocNextId(self: *AnnotationManager) u32 {
        var candidate: u32 = if (self.next_id == 0) 1 else self.next_id;
        for (0..max_bookmarks + max_highlights + 2) |_| {
            if (!self.idInUse(candidate)) break;
            candidate = if (candidate == std.math.maxInt(u32)) 1 else candidate + 1;
        }
        self.next_id = if (candidate == std.math.maxInt(u32)) 1 else candidate + 1;
        return candidate;
    }

    fn idInUse(self: *const AnnotationManager, id: u32) bool {
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.id == id) return true;
        }
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.id == id) return true;
        }
        return false;
    }
};

fn ensureRoom(buf: []const u8, pos: usize, needed: usize) AnnotationError!void {
    if (pos > buf.len or needed > buf.len - pos) return error.BufferTooSmall;
}

fn copyTruncU8(dst: []u8, src: []const u8) u8 {
    const n = ui_gfx.utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn copyTruncU16(dst: []u8, src: []const u8) u16 {
    const n = ui_gfx.utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

noinline fn appendKvUint(out: []u8, pos: usize, prefix: []const u8, val: u64) AnnotationError!usize {
    const p1 = try appendStr(out, pos, prefix);
    return appendUint(out, p1, val);
}

noinline fn appendKvStr(out: []u8, pos: usize, prefix: []const u8, val: []const u8) AnnotationError!usize {
    const p1 = try appendStr(out, pos, prefix);
    const p2 = try appendJsonEscaped(out, p1, val);
    return appendStr(out, p2, "\"");
}

noinline fn appendStr(out: []u8, pos: usize, s: []const u8) AnnotationError!usize {
    try ensureRoom(out, pos, s.len);
    @memcpy(out[pos .. pos + s.len], s);
    return pos + s.len;
}

noinline fn appendUint(out: []u8, pos: usize, val: u64) AnnotationError!usize {
    var tmp: [20]u8 = undefined;
    return appendStr(out, pos, ui_gfx.fmt.fmtUint(&tmp, val));
}

const appendHexEscape = ui_gfx.fmt.appendHexEscape;

noinline fn appendJsonEscaped(out: []u8, start_pos: usize, s: []const u8) AnnotationError!usize {
    var pos = start_pos;
    for (s) |ch| {
        switch (ch) {
            '"' => pos = try appendStr(out, pos, "\\\""),
            '\\' => pos = try appendStr(out, pos, "\\\\"),
            '\n' => pos = try appendStr(out, pos, "\\n"),
            '\r' => pos = try appendStr(out, pos, "\\r"),
            '\t' => pos = try appendStr(out, pos, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                pos = try appendHexEscape(out, pos, ch);
            },
            else => {
                try ensureRoom(out, pos, 1);
                out[pos] = ch;
                pos += 1;
            },
        }
    }
    return pos;
}

fn findJsonValueStart(obj: []const u8, key: []const u8) ?usize {
    var i: usize = 0;
    var depth: usize = 0;
    while (i < obj.len) {
        const c = obj[i];
        if (c == '"') {
            const start = i + 1;
            i += 1;
            while (i < obj.len) : (i += 1) {
                if (obj[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (obj[i] == '"') break;
            }
            if (i >= obj.len) return null;
            const str_slice = obj[start..i];
            i += 1;
            var j = i;
            while (j < obj.len and isWs(obj[j])) : (j += 1) {}
            if (j < obj.len and obj[j] == ':') {
                if (depth == 1 and std.mem.eql(u8, str_slice, key)) {
                    j += 1;
                    while (j < obj.len and isWs(obj[j])) : (j += 1) {}
                    return if (j < obj.len) j else null;
                }
                i = j + 1;
            }
            continue;
        }
        if (c == '{' or c == '[') depth += 1 else if ((c == '}' or c == ']') and depth > 0) depth -= 1;
        i += 1;
    }
    return null;
}

noinline fn parseJsonU64(obj: []const u8, key: []const u8) ?u64 {
    var i = findJsonValueStart(obj, key) orelse return null;
    if (i >= obj.len or !std.ascii.isDigit(obj[i])) return null;
    var acc: u64 = 0;
    while (i < obj.len and std.ascii.isDigit(obj[i])) : (i += 1) {
        const mul = @mulWithOverflow(acc, 10);
        if (mul[1] != 0) return null;
        const add = @addWithOverflow(mul[0], @as(u64, obj[i] - '0'));
        if (add[1] != 0) return null;
        acc = add[0];
    }
    return acc;
}

noinline fn parseJsonU32(obj: []const u8, key: []const u8) ?u32 {
    const v = parseJsonU64(obj, key) orelse return null;
    return std.math.cast(u32, v);
}

noinline fn extractJsonStringRaw(obj: []const u8, key: []const u8) ?[]const u8 {
    var i = findJsonValueStart(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < obj.len) : (i += 1) {
        if (obj[i] == '\\') {
            if (i + 1 >= obj.len) return null;
            i += 1;
            continue;
        }
        if (obj[i] == '"') return obj[start..i];
    }
    return null;
}

noinline fn extractJsonArray(obj: []const u8, key: []const u8) AnnotationError!?[]const u8 {
    var i = findJsonValueStart(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != '[') return error.InvalidJson;
    const start = i + 1;
    var depth: usize = 1;
    var in_str = false;
    i += 1;
    while (i < obj.len) : (i += 1) {
        const c = obj[i];
        if (in_str) {
            if (c == '\\') {
                if (i + 1 >= obj.len) return error.InvalidJson;
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') in_str = true else if (c == '[') depth += 1 else if (c == ']') {
            depth -= 1;
            if (depth == 0) return obj[start..i];
        }
    }
    return error.InvalidJson;
}

noinline fn nextJsonObject(arr: []const u8, cursor: *usize) ?[]const u8 {
    var i = cursor.*;
    while (i < arr.len and (isWs(arr[i]) or arr[i] == ',')) : (i += 1) {}
    if (i >= arr.len or arr[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    var in_str = false;
    while (i < arr.len) : (i += 1) {
        const c = arr[i];
        if (in_str) {
            if (c == '\\') {
                if (i + 1 >= arr.len) return null;
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') in_str = true else if (c == '{') depth += 1 else if (c == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) {
                cursor.* = i + 1;
                return arr[start .. i + 1];
            }
        }
    }
    return null;
}

noinline fn unescapeJsonString(raw: []const u8, out: []u8) AnnotationError![]const u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            if (raw.len - i < 2) return error.InvalidJson;
            const esc = raw[i + 1];
            switch (esc) {
                '"', '\\', '/' => {
                    if (out_i < out.len) {
                        out[out_i] = esc;
                        out_i += 1;
                    }
                    i += 2;
                },
                'b', 'f', 'n', 'r', 't' => {
                    const ch: u8 = switch (esc) {
                        'b' => 0x08,
                        'f' => 0x0C,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => unreachable,
                    };
                    if (out_i < out.len) {
                        out[out_i] = ch;
                        out_i += 1;
                    }
                    i += 2;
                },
                'u' => {
                    if (raw.len - i < 6) return error.InvalidJson;
                    const cp = parseHex4(raw[i + 2 .. i + 6]) orelse return error.InvalidJson;
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch return error.InvalidJson;
                    if (out_i + ulen <= out.len) {
                        @memcpy(out[out_i .. out_i + ulen], ubuf[0..ulen]);
                        out_i += ulen;
                    }
                    i += 6;
                },
                else => return error.InvalidJson,
            }
        } else {
            if (raw[i] < 0x20) return error.InvalidJson;
            if (out_i < out.len) {
                out[out_i] = raw[i];
                out_i += 1;
            }
            i += 1;
        }
    }
    return out[0..out_i];
}

fn parseHex4(s: []const u8) ?u21 {
    if (s.len != 4) return null;
    var v: u21 = 0;
    for (s) |c| {
        const d: u21 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        v = (v << 4) | d;
    }
    return v;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isOnlyWsAndCommas(s: []const u8) bool {
    for (s) |c| {
        if (!isWs(c) and c != ',') return false;
    }
    return true;
}

test "bookmark toggle and highlight CRUD" {
    var mgr = AnnotationManager.init();
    const added = try mgr.toggleBookmark(7, 2, 18, "Turning point", 1000);
    try std.testing.expect(added);
    try std.testing.expect(mgr.isPageBookmarked(7, 18));

    const removed = try mgr.toggleBookmark(7, 2, 18, "Turning point", 1005);
    try std.testing.expect(!removed);
    try std.testing.expect(!mgr.isPageBookmarked(7, 18));

    const hl_id = try mgr.addHighlight(
        .{ .book_id = 7, .chapter_index = 2, .page_index = 18, .start_offset = 10, .end_offset = 54 },
        .yellow,
        "Fear is the mind-killer.",
        "Litany",
        1010,
    );
    try mgr.updateHighlightNote(hl_id, "Litany against fear", .blue, 1020);

    var idxs: [8]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsOnPage(7, 18, &idxs));
    try std.testing.expectEqual(HighlightColor.blue, mgr.highlights[idxs[0]].color);
    try std.testing.expectEqualStrings("Litany against fear", mgr.highlights[idxs[0]].note());

    try mgr.removeHighlight(hl_id);
    try std.testing.expectEqual(@as(usize, 0), mgr.highlightsOnPage(7, 18, &idxs));
}

test "annotations zero-heap JSON serialize/deserialize round-trip and validation" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(42, 1, 5, "Intro", 5000);
    _ = try mgr.addBookmark(42, 4, 88, "Climax", 5500);
    _ = try mgr.addHighlight(
        .{ .book_id = 42, .chapter_index = 4, .page_index = 88, .start_offset = 100, .end_offset = 140 },
        .pink,
        "The sleeper must awaken.",
        "Key motif",
        5600,
    );

    var wire: [2048]u8 = undefined;
    const len = try mgr.serialize(&wire);
    try std.testing.expectEqual(@as(u8, '{'), wire[0]);
    try std.testing.expectEqual(@as(u8, '}'), wire[len - 1]);

    const restored = try AnnotationManager.deserialize(wire[0..len]);
    try std.testing.expectEqual(mgr.bookmark_count, restored.bookmark_count);
    try std.testing.expectEqual(mgr.highlight_count, restored.highlight_count);
    try std.testing.expectEqual(mgr.next_id, restored.next_id);
    try std.testing.expectEqualStrings("Climax", restored.bookmarks[1].label());
    try std.testing.expectEqualStrings("The sleeper must awaken.", restored.highlights[0].quote());
    try std.testing.expectEqualStrings("Key motif", restored.highlights[0].note());
    try std.testing.expectEqual(HighlightColor.pink, restored.highlights[0].color);

    // Truncated JSON, bad version, and invalid highlight color rejected cleanly.
    try std.testing.expectError(error.InvalidJson, AnnotationManager.deserialize(wire[0 .. len - 1]));
    try std.testing.expectError(error.UnsupportedVersion, AnnotationManager.deserialize("{\"version\":99,\"next_id\":1,\"bookmarks\":[],\"highlights\":[]}"));
    try std.testing.expectError(error.CorruptPayload, AnnotationManager.deserialize("{\"version\":1,\"next_id\":2,\"bookmarks\":[],\"highlights\":[{\"id\":1,\"book_id\":1,\"ch\":0,\"page\":0,\"start\":0,\"end\":1,\"color\":\"neon\",\"ts\":0,\"updated_ts\":0,\"quote\":\"a\",\"note\":\"\"}]}"));
}

test "annotations markdown and json export" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(3, 0, 9, "Chapter \"One\"", 100);
    _ = try mgr.addHighlight(
        .{ .book_id = 3, .chapter_index = 0, .page_index = 9, .start_offset = 0, .end_offset = 20 },
        .green,
        "Line 1\nLine 2",
        "Check \"quote\"",
        120,
    );

    var md_buf: [1024]u8 = undefined;
    const md = try mgr.exportMarkdown(3, "Sample Book", &md_buf);
    try std.testing.expect(std.mem.indexOf(u8, md, "# Sample Book") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "[green] Ch.1 p.10") != null);

    var json_buf: [1024]u8 = undefined;
    const js = try mgr.exportJson(3, &json_buf);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"book_id\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "Line 1\\nLine 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "Check \\\"quote\\\"") != null);
}

test "annotations multi-book isolation, empty export, and error handling" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(1, 0, 2, "Book1 BM", 10);
    _ = try mgr.addBookmark(2, 1, 8, "Book2 BM", 20);
    _ = try mgr.addHighlight(.{ .book_id = 1, .chapter_index = 0, .page_index = 2 }, .orange, "Quote1", "", 30);

    var idxs: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), mgr.bookmarksForBook(1, &idxs));
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsForBook(1, &idxs));
    try std.testing.expectEqual(@as(usize, 0), mgr.highlightsForBook(2, &idxs));

    try std.testing.expectError(error.NotFound, mgr.removeBookmark(999));
    try std.testing.expectError(error.NotFound, mgr.removeHighlight(999));
    try std.testing.expectError(error.NotFound, mgr.updateHighlightNote(999, "x", null, 0));

    var md_buf: [256]u8 = undefined;
    const md = try mgr.exportMarkdown(99, "Empty Book", &md_buf);
    try std.testing.expect(std.mem.indexOf(u8, md, "- (none)") != null);

    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, mgr.serialize(&tiny));
    try std.testing.expectError(error.InvalidJson, AnnotationManager.deserialize(&tiny));
}

test "annotations ensureRoom overflow safety and malformed JSON rejection" {
    const buf: [16]u8 = @splat(0);
    try std.testing.expectError(error.BufferTooSmall, ensureRoom(&buf, 8, std.math.maxInt(usize)));
    try std.testing.expectError(error.BufferTooSmall, ensureRoom(&buf, 20, 1));
    try ensureRoom(&buf, 16, 0);

    var bad_mgr = AnnotationManager.init();
    bad_mgr.bookmark_count = max_bookmarks + 1;
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.StoreFull, bad_mgr.serialize(&out));

    try std.testing.expectError(error.InvalidJson, AnnotationManager.deserialize("{\"version\":1,\"next_id\":1,\"bookmarks\":[{\"id\":1}],\"highlights\":[]}"));
    try std.testing.expectError(error.InvalidJson, AnnotationManager.deserialize("{\"version\":1,\"next_id\":1,\"bookmarks\":[],\"highlights\":[{\"id\":1}]}"));
}

test "AnnotationManager dirty tracking hooks and encode/decode aliases" {
    var mgr = AnnotationManager.init();
    try std.testing.expect(!mgr.isDirty());

    _ = try mgr.addBookmark(42, 1, 5, "Ch 2 start", 100);
    try std.testing.expect(mgr.isDirty());
    mgr.clearDirty();
    try std.testing.expect(!mgr.isDirty());

    mgr.markDirty();
    try std.testing.expect(mgr.isDirty());

    var buf: [2048]u8 = undefined;
    const len = try mgr.encode(&buf);
    const dec = try AnnotationManager.decode(buf[0..len]);
    try std.testing.expect(!dec.isDirty());
    try std.testing.expectEqual(@as(usize, 1), dec.bookmark_count);
    try std.testing.expectEqualStrings("Ch 2 start", dec.bookmarks[0].label());
}

test "RA8FW-2407: (chapter, page) bookmark keying prevents multi-chapter collisions" {
    var mgr = AnnotationManager.init();
    try std.testing.expect(try mgr.toggleBookmark(10, 0, 1, "Ch 1 p 2", 100));
    try std.testing.expect(mgr.isChapterPageBookmarked(10, 0, 1));
    try std.testing.expect(!mgr.isChapterPageBookmarked(10, 7, 1));

    // Toggling Ch 8 p 2 adds a second bookmark instead of deleting Ch 1's bookmark!
    try std.testing.expect(try mgr.toggleBookmark(10, 7, 1, "Ch 8 p 2", 200));
    try std.testing.expectEqual(@as(usize, 2), mgr.bookmark_count);
    try std.testing.expect(mgr.isChapterPageBookmarked(10, 0, 1));
    try std.testing.expect(mgr.isChapterPageBookmarked(10, 7, 1));

    // Removing Ch 8 p 2 leaves Ch 1 p 2 intact.
    try std.testing.expect(!try mgr.toggleBookmark(10, 7, 1, "Ch 8 p 2", 300));
    try std.testing.expectEqual(@as(usize, 1), mgr.bookmark_count);
    try std.testing.expect(mgr.isChapterPageBookmarked(10, 0, 1));
    try std.testing.expect(!mgr.isChapterPageBookmarked(10, 7, 1));

    // Chapter-scoped highlight lookup isolates chapters cleanly.
    _ = try mgr.addHighlight(.{ .book_id = 10, .chapter_index = 0, .page_index = 1, .start_offset = 0, .end_offset = 5 }, .yellow, "Alpha", "", 310);
    _ = try mgr.addHighlight(.{ .book_id = 10, .chapter_index = 3, .page_index = 1, .start_offset = 0, .end_offset = 4 }, .blue, "Beta", "Note", 320);
    var idxs: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsOnChapterPage(10, 0, 1, &idxs));
    try std.testing.expectEqualStrings("Alpha", mgr.highlights[idxs[0]].quote());
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsOnChapterPage(10, 3, 1, &idxs));
    try std.testing.expectEqualStrings("Beta", mgr.highlights[idxs[0]].quote());
}
