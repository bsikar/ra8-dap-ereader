//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Natural numeric sorting, multi-volume series extraction/grouping, next-volume
//! auto-advance lookup, and cached PGM cover thumbnail helpers for `LibraryShelf`.
//! Pure freestanding zero-heap Zig.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const library_mod = @import("library.zig");

pub const max_series_groups: usize = 64;
pub const max_cover_path_len: usize = 48;

pub const SeriesInfo = struct {
    name_buf: [library_mod.max_series_len]u8 = @splat(0),
    name_len: u8 = 0,
    index: u16 = 0,

    pub fn name(self: *const SeriesInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const SeriesGroup = struct {
    name_buf: [library_mod.max_series_len]u8 = @splat(0),
    name_len: u8 = 0,
    book_count: u16 = 0,
    first_book_id: u32 = 0,
    active_book_id: u32 = 0,
    min_index: u16 = 0,
    max_index: u16 = 0,
    avg_progress_permille: u16 = 0,
    format: library_mod.BookFormat = .epub,

    pub fn name(self: *const SeriesGroup) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const CoverThumbView = struct {
    width: u16,
    height: u16,
    pixels: []const u8,
};

/// Natural case-insensitive comparison: compares embedded ASCII digit runs by
/// numeric value so `"Naruto Vol 2.cbz"` sorts before `"Naruto Vol 10.cbz"`.
pub fn compareNaturalIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        const ca = a[ia];
        const cb = b[ib];
        if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            const sa = ia;
            const sb = ib;
            while (ia < a.len and a[ia] == '0') : (ia += 1) {}
            while (ib < b.len and b[ib] == '0') : (ib += 1) {}
            const da_start = ia;
            const db_start = ib;
            while (ia < a.len and std.ascii.isDigit(a[ia])) : (ia += 1) {}
            while (ib < b.len and std.ascii.isDigit(b[ib])) : (ib += 1) {}
            const da_len = ia - da_start;
            const db_len = ib - db_start;
            if (da_len != db_len) return std.math.order(da_len, db_len);
            for (0..da_len) |k| {
                if (a[da_start + k] != b[db_start + k]) {
                    return std.math.order(a[da_start + k], b[db_start + k]);
                }
            }
            // Equal numeric value: prefer fewer leading zeros deterministically if strings otherwise differ later.
            const za = da_start - sa;
            const zb = db_start - sb;
            if (za != zb) return std.math.order(za, zb);
            continue;
        }
        const la = std.ascii.toLower(ca);
        const lb = std.ascii.toLower(cb);
        if (la != lb) return std.math.order(la, lb);
        ia += 1;
        ib += 1;
    }
    return std.math.order(a.len, b.len);
}

/// Parses series name and volume number from explicit metadata, filename patterns
/// (`Vol 2`, `Vol. 02`, `Volume 10`, `v03`, `#4`, Japanese `\xe7\xac\xacN\xe5\xb7\xbb`),
/// and nested subfolder hierarchy (`/BOOKS/Naruto/Vol 01.cbz`).
pub fn parseSeriesAndIndex(
    path: []const u8,
    title: []const u8,
    explicit_series: ?[]const u8,
    explicit_index: u16,
) SeriesInfo {
    var out = SeriesInfo{ .index = explicit_index };
    if (explicit_series) |s| {
        const tr = std.mem.trim(u8, s, " \t\r\n");
        if (tr.len > 0) {
            out.name_len = ui_gfx.copyUtf8Trunc(&out.name_buf, tr);
        }
    }

    // Try extracting volume number (and title prefix series) from title or filename.
    const parsed_title = parseVolumePattern(title);
    if (out.index == 0 and parsed_title.index > 0) {
        out.index = parsed_title.index;
    }
    if (out.name_len == 0 and parsed_title.prefix.len > 0) {
        out.name_len = ui_gfx.copyUtf8Trunc(&out.name_buf, parsed_title.prefix);
    }

    // Fallback to folder hierarchy if series still empty.
    if (out.name_len == 0 and path.len > 0) {
        var folder_buf: [library_mod.max_series_len]u8 = @splat(0);
        const folder_series = library_mod.deriveSeriesFromPath(path, &folder_buf);
        if (folder_series.len > 0) {
            out.name_len = ui_gfx.copyUtf8Trunc(&out.name_buf, folder_series);
        }
    }

    // Also try filename stem if volume index is still 0.
    if (out.index == 0 and path.len > 0) {
        var stem_buf: [library_mod.max_title_len]u8 = @splat(0);
        const stem = library_mod.deriveTitleFromFilename(path, &stem_buf);
        const parsed_stem = parseVolumePattern(stem);
        if (parsed_stem.index > 0) {
            out.index = parsed_stem.index;
            if (out.name_len == 0 and parsed_stem.prefix.len > 0) {
                out.name_len = ui_gfx.copyUtf8Trunc(&out.name_buf, parsed_stem.prefix);
            }
        }
    }

    return out;
}

const VolMatch = struct {
    prefix: []const u8 = "",
    index: u16 = 0,
};

fn parseVolumePattern(text: []const u8) VolMatch {
    if (text.len == 0) return .{};

    // Pattern 1: Japanese "dai N kan" (U+7B2C = E7 AC AC, U+5DFB = E5 B7 BB).
    const dai = "\xe7\xac\xac";
    const kan = "\xe5\xb7\xbb";
    if (std.mem.indexOf(u8, text, dai)) |pos| {
        const num_start = pos + dai.len;
        if (parseDigitsPrefix(text[num_start..])) |d| {
            const after = text[num_start + d.consumed ..];
            if (after.len == 0 or std.mem.startsWith(u8, after, kan) or after[0] == ' ') {
                const pref = trimSeriesPrefix(text[0..pos]);
                return .{ .prefix = pref, .index = d.val };
            }
        }
    }

    // Pattern 2: English "Volume N", "Vol. N", "Vol N", "v02", "#12", "Book N".
    const markers = [_][]const u8{ "volume", "vol.", "vol", "book", "tome", "part", "ch.", "ch" };
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const prev_ok = (i == 0 or text[i - 1] == ' ' or text[i - 1] == '-' or text[i - 1] == '_' or text[i - 1] == '(' or text[i - 1] == '[');
        if (!prev_ok) continue;

        if (text[i] == '#') {
            if (parseDigitsPrefix(text[i + 1 ..])) |d| {
                return .{ .prefix = trimSeriesPrefix(text[0..i]), .index = d.val };
            }
        }
        if ((text[i] == 'v' or text[i] == 'V') and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) {
            if (parseDigitsPrefix(text[i + 1 ..])) |d| {
                return .{ .prefix = trimSeriesPrefix(text[0..i]), .index = d.val };
            }
        }
        for (markers) |m| {
            if (i + m.len <= text.len and asciiEqlIgnoreCase(text[i .. i + m.len], m)) {
                var j = i + m.len;
                while (j < text.len and (text[j] == ' ' or text[j] == '.' or text[j] == '_' or text[j] == '-' or text[j] == '#')) : (j += 1) {}
                if (parseDigitsPrefix(text[j..])) |d| {
                    return .{ .prefix = trimSeriesPrefix(text[0..i]), .index = d.val };
                }
            }
        }
    }
    return .{};
}

const DigitRun = struct { val: u16, consumed: usize };

fn parseDigitsPrefix(s: []const u8) ?DigitRun {
    var j: usize = 0;
    var v: u32 = 0;
    while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {
        v = v * 10 + (s[j] - '0');
        if (v > 65535) v = 65535;
    }
    if (j == 0 or v == 0) return null;
    return .{ .val = @intCast(v), .consumed = j };
}

fn trimSeriesPrefix(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw, " \t-_.:,([");
}

/// Finds the next volume `book_id` in the same series after `current_book_id`.
/// Uses `series_index` ascending first, with natural title fallback when indices match.
pub fn findNextVolume(shelf: *const library_mod.LibraryShelf, current_book_id: u32) ?u32 {
    const cur = shelf.findBook(current_book_id) orelse return null;
    const cur_series = cur.series();
    if (cur_series.len == 0) return null;

    var best_id: ?u32 = null;
    var best_idx: u16 = std.math.maxInt(u16);
    var best_title: []const u8 = "";

    for (shelf.books[0..shelf.book_count]) |*cand| {
        if (cand.id == cur.id) continue;
        if (!asciiEqlIgnoreCase(cand.series(), cur_series)) continue;

        if (cur.series_index > 0 and cand.series_index > 0) {
            if (cand.series_index <= cur.series_index) continue;
            if (best_id == null or cand.series_index < best_idx) {
                best_id = cand.id;
                best_idx = cand.series_index;
                best_title = cand.title();
            }
        } else {
            if (compareNaturalIgnoreCase(cand.title(), cur.title()) != .gt) continue;
            if (best_id == null or compareNaturalIgnoreCase(cand.title(), best_title) == .lt) {
                best_id = cand.id;
                best_idx = cand.series_index;
                best_title = cand.title();
            }
        }
    }
    return best_id;
}

/// Aggregates books with non-empty `series` into distinct `SeriesGroup` stacks.
pub fn buildSeriesGroups(shelf: *const library_mod.LibraryShelf, out: []SeriesGroup) usize {
    var count: usize = 0;
    for (shelf.books[0..shelf.book_count]) |*b| {
        const ser = b.series();
        if (ser.len == 0) continue;
        var found: ?usize = null;
        for (0..count) |i| {
            if (asciiEqlIgnoreCase(out[i].name(), ser)) {
                found = i;
                break;
            }
        }
        if (found) |idx| {
            var g = &out[idx];
            const prev_sum: u32 = @as(u32, g.avg_progress_permille) * @as(u32, g.book_count);
            g.book_count +|= 1;
            g.avg_progress_permille = @intCast((prev_sum + b.progress_permille) / g.book_count);
            if (b.series_index > 0) {
                if (g.min_index == 0 or b.series_index < g.min_index) {
                    g.min_index = b.series_index;
                    g.first_book_id = b.id;
                }
                if (b.series_index > g.max_index) g.max_index = b.series_index;
            }
            if (b.readStatus() == .reading) g.active_book_id = b.id;
        } else if (count < out.len) {
            var g = SeriesGroup{
                .book_count = 1,
                .first_book_id = b.id,
                .active_book_id = b.id,
                .min_index = b.series_index,
                .max_index = b.series_index,
                .avg_progress_permille = b.progress_permille,
                .format = b.format,
            };
            g.name_len = ui_gfx.copyUtf8Trunc(&g.name_buf, ser);
            out[count] = g;
            count += 1;
        }
    }
    return count;
}

/// Formats `/STATE/COVERS/<book_id>.PGM` into `out` (zero `std.fmt`).
pub fn coverCachePath(book_id: u32, out: *[max_cover_path_len]u8) []const u8 {
    var sw = ui_gfx.fmt.SliceWriter.init(out);
    sw.writeSlice("/STATE/COVERS/");
    sw.writeUint(book_id);
    sw.writeSlice(".PGM");
    return sw.written();
}

/// Parses a binary P5 PGM thumbnail into a zero-copy `CoverThumbView`.
pub fn parsePgmThumbnail(data: []const u8) ?CoverThumbView {
    if (data.len < 9 or data[0] != 'P' or data[1] != '5') return null;
    var i: usize = 2;
    const w = parsePgmUint(data, &i) orelse return null;
    const h = parsePgmUint(data, &i) orelse return null;
    const maxv = parsePgmUint(data, &i) orelse return null;
    if (w == 0 or h == 0 or w > 1024 or h > 1024 or maxv == 0 or maxv > 255) return null;
    if (i >= data.len) return null;
    // Exactly one whitespace delimiter follows maxval per PGM P5 spec.
    if (data[i] == ' ' or data[i] == '\n' or data[i] == '\r' or data[i] == '\t') i += 1;
    const need: usize = @as(usize, w) * @as(usize, h);
    if (data.len - i < need) return null;
    return .{
        .width = @intCast(w),
        .height = @intCast(h),
        .pixels = data[i .. i + need],
    };
}

/// Blits a decoded grayscale PGM thumbnail into `dst_rect` using nearest scaling.
pub fn blitCoverThumbnail(surf: *ui_gfx.Surface, dst: ui_gfx.Rect, thumb: CoverThumbView) void {
    if (dst.w == 0 or dst.h == 0 or thumb.width == 0 or thumb.height == 0) return;
    const tw: u32 = thumb.width;
    const th: u32 = thumb.height;
    var dy: u16 = 0;
    while (dy < dst.h) : (dy += 1) {
        const sy: usize = (@as(u32, dy) * th) / dst.h;
        const row_off = sy * thumb.width;
        var dx: u16 = 0;
        while (dx < dst.w) : (dx += 1) {
            const sx: usize = (@as(u32, dx) * tw) / dst.w;
            const g8 = thumb.pixels[row_off + sx];
            surf.setPixel(dst.x +| dx, dst.y +| dy, ui_gfx.Color.fromGray8(g8));
        }
    }
}

fn parsePgmUint(data: []const u8, idx: *usize) ?u32 {
    while (idx.* < data.len) {
        const b = data[idx.*];
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            idx.* += 1;
        } else if (b == '#') {
            while (idx.* < data.len and data[idx.*] != '\n') : (idx.* += 1) {}
        } else break;
    }
    var val: u32 = 0;
    var digits: usize = 0;
    while (idx.* < data.len and std.ascii.isDigit(data[idx.*])) : (idx.* += 1) {
        val = val * 10 + (data[idx.*] - '0');
        digits += 1;
        if (digits > 6) return null;
    }
    return if (digits > 0) val else null;
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "natural sort orders Vol 2 before Vol 10 and parses English/Japanese series patterns" {
    try std.testing.expectEqual(std.math.Order.lt, compareNaturalIgnoreCase("Naruto Vol 2.cbz", "Naruto Vol 10.cbz"));
    try std.testing.expectEqual(std.math.Order.lt, compareNaturalIgnoreCase("Book 1", "Book 2"));
    try std.testing.expectEqual(std.math.Order.gt, compareNaturalIgnoreCase("Vol 12", "Vol 3"));

    const s1 = parseSeriesAndIndex("/BOOKS/Naruto/Naruto Vol 02.cbz", "Naruto Vol 02", null, 0);
    try std.testing.expectEqualStrings("Naruto", s1.name());
    try std.testing.expectEqual(@as(u16, 2), s1.index);

    const jp_title = "ReZero \xe7\xac\xac" ++ "12" ++ "\xe5\xb7\xbb";
    const s2 = parseSeriesAndIndex("/BOOKS/rezero.epub", jp_title, null, 0);
    try std.testing.expectEqualStrings("ReZero", s2.name());
    try std.testing.expectEqual(@as(u16, 12), s2.index);

    const s3 = parseSeriesAndIndex("/BOOKS/One_Piece/v07.cbz", "v07", null, 0);
    try std.testing.expectEqualStrings("One Piece", s3.name());
    try std.testing.expectEqual(@as(u16, 7), s3.index);
}

test "series grouping, next-volume lookup, and PGM thumbnail cache decode" {
    var shelf = library_mod.LibraryShelf.init();
    _ = try shelf.addBook(.{ .id = 10, .title = "Dune Vol 1", .series = "Dune", .series_index = 1, .total_pages = 200 });
    _ = try shelf.addBook(.{ .id = 11, .title = "Dune Vol 2", .series = "Dune", .series_index = 2, .total_pages = 220 });
    _ = try shelf.addBook(.{ .id = 12, .title = "Dune Vol 10", .series = "Dune", .series_index = 10, .total_pages = 300 });

    try std.testing.expectEqual(@as(?u32, 11), findNextVolume(&shelf, 10));
    try std.testing.expectEqual(@as(?u32, 12), findNextVolume(&shelf, 11));
    try std.testing.expectEqual(@as(?u32, null), findNextVolume(&shelf, 12));

    var groups: [8]SeriesGroup = @splat(.{});
    const gcount = buildSeriesGroups(&shelf, &groups);
    try std.testing.expectEqual(@as(usize, 1), gcount);
    try std.testing.expectEqualStrings("Dune", groups[0].name());
    try std.testing.expectEqual(@as(u16, 3), groups[0].book_count);

    var pbuf: [max_cover_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("/STATE/COVERS/42.PGM", coverCachePath(42, &pbuf));

    const pgm = "P5\n2 2\n255\n\x00\x80\xC0\xFF";
    const thumb = parsePgmThumbnail(pgm).?;
    try std.testing.expectEqual(@as(u16, 2), thumb.width);
    try std.testing.expectEqual(@as(u16, 2), thumb.height);
    var fb: [(16 * 16) / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(16, 16, &fb, .gray4);
    blitCoverThumbnail(&surf, ui_gfx.Rect.init(0, 0, 8, 8), thumb);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(0, 0).toGray4());
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(6, 6).toGray4());
}
