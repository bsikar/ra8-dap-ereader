//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap recursive `/BOOKS` library indexer and streaming ZIP Central Directory
//! EPUB metadata prober (`RA8FW-2397`):
//! - Removes the 32-entry hardware truncation (`max_dir_list = 32`) by scanning up to
//!   128 entries per directory and indexing up to `library.max_books` (128) books with
//!   explicit `shelf.truncated` + `shelf.total_discovered` tracking.
//! - Recursively traverses Author/Course/Series subfolders under `/BOOKS` up to depth 5
//!   using an iterative static queue (zero recursion, zero heap, zero multi-KiB stack).
//! - Probes EPUB `dc:title`/`dc:creator` strictly via `StreamZipArchive` + `readFileRange`
//!   (~4-16 KiB/book, NEVER slurping >2 MiB archives into RAM) with `/STATE/CATMETA.JSN`
//!   caching keyed by `(path_hash, file_size)`.

const std = @import("std");
const board = @import("board");
const persist_json = @import("hw_reader_persist.zig");

pub const max_indexed_books: usize = 128;
pub const max_scan_depth: u8 = 5;
pub const max_dir_queue: usize = 48;
pub const max_path_len: usize = 128;
pub const file_catalog_meta: []const u8 = "CATMETA.JSN";
pub const path_catalog_meta: []const u8 = "/STATE/CATMETA.JSN";
pub const meta_cache_version: u16 = 1;
pub const min_cache_persist_count: usize = 2;

const max_meta_title: usize = 80;
const max_meta_author: usize = 48;
const max_meta_io_bytes: usize = 12 * 1024;

pub const MetaCacheEntry = struct {
    path_hash: u64 = 0,
    file_size: u64 = 0,
    title_buf: [max_meta_title]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [max_meta_author]u8 = @splat(0),
    author_len: u8 = 0,

    pub fn title(self: *const MetaCacheEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const MetaCacheEntry) []const u8 {
        return self.author_buf[0..self.author_len];
    }
};

pub const MetaCache = struct {
    entries: [max_indexed_books]MetaCacheEntry = @splat(.{}),
    count: usize = 0,

    pub fn clear(self: *MetaCache) void {
        self.count = 0;
    }

    pub fn lookup(self: *const MetaCache, path: []const u8, file_size: u64) ?*const MetaCacheEntry {
        const h = hashPath(path);
        for (self.entries[0..self.count]) |*e| {
            if (e.path_hash == h and e.file_size == file_size) return e;
        }
        return null;
    }

    pub fn upsert(self: *MetaCache, path: []const u8, file_size: u64, title_s: []const u8, author_s: []const u8) void {
        const h = hashPath(path);
        for (self.entries[0..self.count]) |*e| {
            if (e.path_hash == h) {
                fillEntry(e, h, file_size, title_s, author_s);
                return;
            }
        }
        if (self.count >= max_indexed_books) return;
        fillEntry(&self.entries[self.count], h, file_size, title_s, author_s);
        self.count += 1;
    }

    fn fillEntry(e: *MetaCacheEntry, h: u64, file_size: u64, title_s: []const u8, author_s: []const u8) void {
        e.* = .{ .path_hash = h, .file_size = file_size };
        const tn = @min(title_s.len, e.title_buf.len);
        const an = @min(author_s.len, e.author_buf.len);
        @memcpy(e.title_buf[0..tn], title_s[0..tn]);
        @memcpy(e.author_buf[0..an], author_s[0..an]);
        e.title_len = @intCast(tn);
        e.author_len = @intCast(an);
    }

    pub noinline fn encodeJson(self: *const MetaCache, out: []u8) persist_json.PersistError![]const u8 {
        var pos: usize = 0;
        pos = try appendStr(out, pos, "V1\n");
        for (self.entries[0..self.count]) |*e| {
            pos = try appendU64(out, pos, e.path_hash);
            pos = try appendStr(out, pos, "\t");
            pos = try appendU64(out, pos, e.file_size);
            pos = try appendStr(out, pos, "\t");
            pos = try appendClean(out, pos, e.title());
            pos = try appendStr(out, pos, "\t");
            pos = try appendClean(out, pos, e.author());
            pos = try appendStr(out, pos, "\n");
        }
        return out[0..pos];
    }

    pub noinline fn decodeInto(data: []const u8, out: *MetaCache) bool {
        out.clear();
        var lines = std.mem.splitScalar(u8, data, '\n');
        const hdr = lines.next() orelse return false;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, hdr, "\r"), "V1")) return false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            if (out.count >= max_indexed_books) break;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const h = parseU64Simple(cols.next() orelse return false) orelse return false;
            const sz = parseU64Simple(cols.next() orelse return false) orelse return false;
            const t = cols.next() orelse return false;
            const a = cols.next() orelse return false;
            fillEntry(&out.entries[out.count], h, sz, t, a);
            out.count += 1;
        }
        return true;
    }
};

pub fn hashPath(path: []const u8) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (path) |b| {
        h ^= @as(u64, std.ascii.toLower(b));
        h *%= 0x0000_0100_0000_01b3;
    }
    return if (h == 0) 1 else h;
}

const DirQueueItem = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    depth: u8 = 0,

    fn path(self: *const DirQueueItem) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

// Resident static `.bss` scan scratch (zero DTCM stack arrays, zero heap).
var scan_dir_chunk: [max_indexed_books]board.sd_storage.MediaEntry = undefined;
var scan_paths: [max_indexed_books][max_path_len]u8 = undefined;
var scan_path_lens: [max_indexed_books]u8 = @splat(0);
var scan_sizes: [max_indexed_books]u64 = @splat(0);
var scan_queue: [max_dir_queue]DirQueueItem = undefined;
var meta_cache: MetaCache = .{};
var meta_io_buf: [max_meta_io_bytes]u8 = undefined;
var probe_comp_buf: [8 * 1024]u8 = undefined;

pub fn BookIndexerOps(comptime Owner: type, comptime ReaderMod: type) type {
    return struct {
        const has_list_dir = (@hasField(Owner, "sd_svc") and
            @hasDecl(@FieldType(Owner, "sd_svc"), "listDir"));
        const has_stream_sd = (@hasField(Owner, "sd_svc") and
            @hasDecl(@FieldType(Owner, "sd_svc"), "statFileSize") and
            @hasDecl(@FieldType(Owner, "sd_svc"), "readFileRange"));
        const has_full_reader = (@hasDecl(ReaderMod, "library") and
            @hasDecl(ReaderMod, "stream_zip") and
            @hasDecl(ReaderMod, "zip_reader") and
            @hasDecl(ReaderMod, "epub_adapter") and
            @hasField(ReaderMod.ReaderApp, "ctrl") and
            @hasField(@FieldType(ReaderMod.ReaderApp, "ctrl"), "shelf"));

        var books_spec_buf: [max_indexed_books]ReaderMod.SdBookEntry = undefined;

        fn isSupportedBookName(name: []const u8) bool {
            if (name.len == 0 or name[0] == '.') return false;
            if (comptime @hasDecl(ReaderMod, "library")) {
                return ReaderMod.library.detectFormatFromName(name) != null;
            }
            const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
            const ext = name[dot..];
            return std.ascii.eqlIgnoreCase(ext, ".epub") or
                std.ascii.eqlIgnoreCase(ext, ".cbz") or
                std.ascii.eqlIgnoreCase(ext, ".rbook") or
                std.ascii.eqlIgnoreCase(ext, ".pdf") or
                std.ascii.eqlIgnoreCase(ext, ".djvu") or
                std.ascii.eqlIgnoreCase(ext, ".txt");
        }

        fn joinSubpath(out: *[max_path_len]u8, dir_path: []const u8, child: []const u8) ?usize {
            const need_slash: usize = if (dir_path.len > 0 and dir_path[dir_path.len - 1] == '/') 0 else 1;
            const total = dir_path.len + need_slash + child.len;
            if (total > out.len) return null;
            @memcpy(out[0..dir_path.len], dir_path);
            if (need_slash == 1) out[dir_path.len] = '/';
            @memcpy(out[dir_path.len + need_slash .. total], child);
            return total;
        }

        /// Recursively indexes `/BOOKS` (Author/Course/Series subfolders up to depth 5,
        /// no 32-entry cap) and probes EPUB metadata via streaming ZIP Central Directory.
        pub noinline fn reloadBooksRecursive(self: *Owner, reader_app: *ReaderMod.ReaderApp) void {
            if (!comptime has_list_dir) {
                const items = self.sd_svc.listBooks(&self.dir_entries_scratch) catch {
                    self.sd_books_count = 0;
                    _ = reader_app.syncLibraryFromSd(&.{});
                    return;
                };
                for (items, 0..) |*it, i| {
                    self.books_scratch[i] = .{
                        .name = it.name(),
                        .file_size_bytes = it.file_size,
                        .is_dir = it.is_dir,
                    };
                }
                self.sd_books_count = @intCast(reader_app.syncLibraryFromSd(self.books_scratch[0..items.len]));
                return;
            }

            if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();

            // Load persisted EPUB metadata cache if present.
            meta_cache.clear();
            if (comptime @hasDecl(@FieldType(Owner, "sd_svc"), "readFile")) {
                if (self.sd_svc.readFile(path_catalog_meta, &meta_io_buf)) |cn| {
                    _ = MetaCache.decodeInto(meta_io_buf[0..cn], &meta_cache);
                } else |_| {}
            }

            // Iterative BFS over /BOOKS up to max_scan_depth.
            var q_head: usize = 0;
            var q_tail: usize = 0;
            scan_queue[0] = .{ .depth = 0 };
            const root_dir = board.sd_storage.dir_books;
            @memcpy(scan_queue[0].path_buf[0..root_dir.len], root_dir);
            scan_queue[0].path_len = @intCast(root_dir.len);
            q_tail = 1;

            var found_count: usize = 0;
            var total_discovered: usize = 0;
            var root_ok = false;

            while (q_head < q_tail) {
                const cur = scan_queue[q_head];
                q_head += 1;
                const cur_path = cur.path();

                const entries = self.sd_svc.listDir(cur_path, &scan_dir_chunk) catch {
                    if (cur.depth == 0) break;
                    continue;
                };
                if (cur.depth == 0) root_ok = true;

                for (entries) |*ent| {
                    const nm = ent.name();
                    if (nm.len == 0 or nm[0] == '.' or std.mem.eql(u8, nm, ".") or std.mem.eql(u8, nm, "..")) continue;
                    if (ent.is_dir) {
                        if (cur.depth + 1 < max_scan_depth and q_tail < max_dir_queue) {
                            var next_item = DirQueueItem{ .depth = cur.depth + 1 };
                            if (joinSubpath(&next_item.path_buf, cur_path, nm)) |plen| {
                                next_item.path_len = @intCast(plen);
                                scan_queue[q_tail] = next_item;
                                q_tail += 1;
                            }
                        }
                        continue;
                    }
                    if (!isSupportedBookName(nm)) continue;
                    total_discovered +|= 1;
                    if (found_count >= max_indexed_books) continue;
                    if (joinSubpath(&scan_paths[found_count], cur_path, nm)) |plen| {
                        scan_path_lens[found_count] = @intCast(plen);
                        scan_sizes[found_count] = ent.file_size;
                        found_count += 1;
                    }
                }
            }

            if (!root_ok) {
                self.sd_books_count = 0;
                _ = reader_app.syncLibraryFromSd(&.{});
                return;
            }

            for (0..found_count) |i| {
                const full_p = scan_paths[i][0..scan_path_lens[i]];
                const cached = meta_cache.lookup(full_p, scan_sizes[i]);
                books_spec_buf[i] = .{
                    .name = full_p,
                    .file_size_bytes = scan_sizes[i],
                    .is_dir = false,
                    .title = if (cached) |c| (if (c.title_len > 0) c.title() else null) else null,
                    .author = if (cached) |c| (if (c.author_len > 0) c.author() else null) else null,
                };
            }

            // Probe uncached EPUBs via streaming ZIP Central Directory BEFORE syncLibraryFromSd
            // so `probeLibraryEpubMetadata` never falls back to slurping >2 MiB archives into scratch!
            var newly_probed: usize = 0;
            if (comptime (has_stream_sd and has_full_reader)) {
                newly_probed = probeUncachedEpubsStreaming(self, found_count);
                for (0..found_count) |i| {
                    if (books_spec_buf[i].author == null) {
                        const full_p = scan_paths[i][0..scan_path_lens[i]];
                        if (meta_cache.lookup(full_p, scan_sizes[i])) |c| {
                            if (c.title_len > 0) books_spec_buf[i].title = c.title();
                            if (c.author_len > 0) books_spec_buf[i].author = c.author();
                        }
                    }
                }
            }

            const synced = reader_app.syncLibraryFromSd(books_spec_buf[0..found_count]);
            self.sd_books_count = @intCast(synced);

            if (comptime has_full_reader) {
                if (total_discovered > reader_app.ctrl.shelf.book_count) {
                    reader_app.ctrl.shelf.truncated = true;
                    reader_app.ctrl.shelf.total_discovered = total_discovered;
                }
            }

            if (newly_probed >= min_cache_persist_count) {
                if (comptime @hasDecl(@FieldType(Owner, "sd_svc"), "writeFileAtomic")) {
                    if (meta_cache.encodeJson(&meta_io_buf)) |enc| {
                        if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
                        _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_state, file_catalog_meta, enc) catch {};
                    } else |_| {}
                }
            }
        }

        noinline fn probeUncachedEpubsStreaming(self: *Owner, count: usize) usize {
            if (!comptime (has_stream_sd and has_full_reader)) return 0;
            const StreamZip = ReaderMod.stream_zip;
            const SdRangeCtx = struct {
                owner: *Owner,
                path: []const u8,
                fn readAt(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
                    const c: *@This() = @ptrCast(@alignCast(raw orelse return 0));
                    if (@hasDecl(Owner, "rebindIoPtrs")) c.owner.rebindIoPtrs();
                    return c.owner.sd_svc.readFileRange(c.path, offset, dst) catch 0;
                }
            };
            const S = struct {
                var arch: StreamZip.StreamZipArchive = undefined;
            };
            @memset(std.mem.asBytes(&S.arch), 0);
            var probed: usize = 0;

            for (0..count) |i| {
                const full_p = scan_paths[i][0..scan_path_lens[i]];
                if (ReaderMod.library.detectFormatFromName(full_p) != .epub) continue;
                if (meta_cache.lookup(full_p, scan_sizes[i]) != null) continue;

                if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
                const fsize = self.sd_svc.statFileSize(full_p) catch continue;
                if (fsize < 22) continue;

                var rctx = SdRangeCtx{ .owner = self, .path = full_p };
                const read_hook = StreamZip.ReadAtHook{
                    .ctx = @ptrCast(&rctx),
                    .file_size = fsize,
                    .read_at = SdRangeCtx.readAt,
                };
                StreamZip.StreamZipArchive.openInto(read_hook, &S.arch) catch continue;
                const cont_xml = S.arch.readEntryByName(read_hook, "META-INF/container.xml", &probe_comp_buf, &meta_io_buf) catch continue;
                const opf_raw = ReaderMod.zip_reader.extractContainerRootfile(cont_xml) orelse continue;
                if (opf_raw.len == 0 or opf_raw.len > 160) continue;
                var opf_path_buf: [160]u8 = undefined;
                @memcpy(opf_path_buf[0..opf_raw.len], opf_raw);
                const opf_xml = S.arch.readEntryByName(read_hook, opf_path_buf[0..opf_raw.len], &probe_comp_buf, &meta_io_buf) catch continue;
                if (ReaderMod.epub_adapter.parseOpfMetadata(opf_xml)) |sum| {
                    if (sum.title().len > 0 or sum.author().len > 0) {
                        meta_cache.upsert(full_p, scan_sizes[i], sum.title(), sum.author());
                        probed += 1;
                    }
                } else |_| {}
            }
            return probed;
        }
    };
}

const appendStr = persist_json.appendStr;
const appendU64 = persist_json.appendU64;

noinline fn appendClean(out: []u8, start_pos: usize, s: []const u8) persist_json.PersistError!usize {
    var pos = start_pos;
    for (s) |ch| {
        if (pos >= out.len) return error.BufferTooSmall;
        out[pos] = if (ch == '\t' or ch == '\n' or ch == '\r') ' ' else ch;
        pos += 1;
    }
    return pos;
}

noinline fn parseU64Simple(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var acc: u64 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        const m = @mulWithOverflow(acc, 10);
        if (m[1] != 0) return null;
        const a = @addWithOverflow(m[0], @as(u64, c - '0'));
        if (a[1] != 0) return null;
        acc = a[0];
    }
    return acc;
}

fn buildTestStoredEpub(title: []const u8, author: []const u8, out: []u8) usize {
    const container_xml =
        \\<?xml version="1.0"?>
        \\<container version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>
    ;
    var opf_buf: [512]u8 = undefined;
    const opf_xml = std.fmt.bufPrint(
        &opf_buf,
        "<package><metadata><dc:title>{s}</dc:title><dc:creator>{s}</dc:creator></metadata><manifest><item id=\"c1\" href=\"ch1.xhtml\"/></manifest><spine><itemref idref=\"c1\"/></spine></package>",
        .{ title, author },
    ) catch unreachable;
    const ch1 = "<html><body><p>Hello</p></body></html>";
    const items = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "OEBPS/content.opf", .data = opf_xml },
        .{ .name = "OEBPS/ch1.xhtml", .data = ch1 },
    };
    var pos: usize = 0;
    var offs: [3]u32 = @splat(0);
    for (items, 0..) |it, i| {
        offs[i] = @intCast(pos);
        const crc = std.hash.Crc32.hash(it.data);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0403_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u32, out[pos + 14 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 18 ..][0..4], @intCast(it.data.len), .little);
        std.mem.writeInt(u32, out[pos + 22 ..][0..4], @intCast(it.data.len), .little);
        std.mem.writeInt(u16, out[pos + 26 ..][0..2], @intCast(it.name.len), .little);
        pos += 30;
        @memcpy(out[pos .. pos + it.name.len], it.name);
        pos += it.name.len;
        @memcpy(out[pos .. pos + it.data.len], it.data);
        pos += it.data.len;
    }
    const cd_off: u32 = @intCast(pos);
    for (items, 0..) |it, i| {
        const crc = std.hash.Crc32.hash(it.data);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0201_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], 20, .little);
        std.mem.writeInt(u32, out[pos + 16 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 20 ..][0..4], @intCast(it.data.len), .little);
        std.mem.writeInt(u32, out[pos + 24 ..][0..4], @intCast(it.data.len), .little);
        std.mem.writeInt(u16, out[pos + 28 ..][0..2], @intCast(it.name.len), .little);
        std.mem.writeInt(u32, out[pos + 42 ..][0..4], offs[i], .little);
        pos += 46;
        @memcpy(out[pos .. pos + it.name.len], it.name);
        pos += it.name.len;
    }
    const cd_sz: u32 = @as(u32, @intCast(pos)) - cd_off;
    std.mem.writeInt(u32, out[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], items.len, .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], items.len, .little);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], cd_sz, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], cd_off, .little);
    pos += 22;
    return pos;
}

test "BookIndexerOps recursively indexes >32 books across Author/Course/Series subfolders and probes EPUBs via streaming ZIP CD" {
    const reader = @import("apps/reader/root.zig");
    const MockTreeSd = struct {
        epub_bytes: [2048]u8 = @splat(0),
        epub_len: usize = 0,
        range_bytes_read: usize = 0,
        cache_buf: [4096]u8 = @splat(0),
        cache_len: usize = 0,
        cache_writes: u32 = 0,

        fn makeMedia(nm: []const u8, is_dir: bool, sz: u32) board.sd_storage.MediaEntry {
            var m = board.sd_storage.MediaEntry{ .is_dir = is_dir, .file_size = sz, .name_len = @intCast(nm.len) };
            @memcpy(m.name_buf[0..nm.len], nm);
            return m;
        }

        pub fn listDir(_: *@This(), abs_path: []const u8, out: []board.sd_storage.MediaEntry) board.sd_storage.StorageError![]board.sd_storage.MediaEntry {
            var n: usize = 0;
            if (std.mem.eql(u8, abs_path, "/BOOKS")) {
                // 38 flat books (>32!) + 2 Author/Course subfolders
                for (0..38) |i| {
                    if (n >= out.len) break;
                    var nb: [24]u8 = undefined;
                    const nm = std.fmt.bufPrint(&nb, "flat_{d:0>2}.txt", .{i}) catch unreachable;
                    out[n] = makeMedia(nm, false, 1024);
                    n += 1;
                }
                out[n] = makeMedia("Frank_Herbert", true, 0);
                n += 1;
                out[n] = makeMedia("EE301", true, 0);
                n += 1;
                return out[0..n];
            }
            if (std.mem.eql(u8, abs_path, "/BOOKS/Frank_Herbert")) {
                out[0] = makeMedia("Dune_Series", true, 0);
                return out[0..1];
            }
            if (std.mem.eql(u8, abs_path, "/BOOKS/Frank_Herbert/Dune_Series")) {
                out[0] = makeMedia("dune.epub", false, 3_500_000);
                out[1] = makeMedia("messiah.epub", false, 3_600_000);
                return out[0..2];
            }
            if (std.mem.eql(u8, abs_path, "/BOOKS/EE301")) {
                out[0] = makeMedia("signals.pdf", false, 500_000);
                return out[0..1];
            }
            return error.NotFound;
        }

        pub fn statFileSize(self: *const @This(), _: []const u8) board.sd_storage.StorageError!u32 {
            return @intCast(self.epub_len);
        }

        pub fn readFileRange(self: *@This(), _: []const u8, offset: u64, dst: []u8) board.sd_storage.StorageError!usize {
            if (offset >= self.epub_len) return 0;
            const off: usize = @intCast(offset);
            const take = @min(dst.len, self.epub_len - off);
            @memcpy(dst[0..take], self.epub_bytes[off .. off + take]);
            self.range_bytes_read += take;
            return take;
        }

        pub fn readFile(self: *const @This(), abs_path: []const u8, out: []u8) board.sd_storage.StorageError!usize {
            if (std.mem.eql(u8, abs_path, path_catalog_meta) and self.cache_len > 0) {
                @memcpy(out[0..self.cache_len], self.cache_buf[0..self.cache_len]);
                return self.cache_len;
            }
            return error.NotFound;
        }

        pub fn writeFileAtomic(self: *@This(), _: []const u8, fname: []const u8, data: []const u8) board.sd_storage.StorageError!void {
            if (std.mem.eql(u8, fname, file_catalog_meta) and data.len <= self.cache_buf.len) {
                @memcpy(self.cache_buf[0..data.len], data);
                self.cache_len = data.len;
                self.cache_writes += 1;
            }
        }
    };
    const MockOwner = struct {
        sd_svc: MockTreeSd = .{},
        sd_books_count: u16 = 0,
    };

    var owner = MockOwner{};
    owner.sd_svc.epub_len = buildTestStoredEpub("Dune", "Frank Herbert", &owner.sd_svc.epub_bytes);
    var app = reader.ReaderApp.create();

    const Indexer = BookIndexerOps(MockOwner, reader);
    Indexer.reloadBooksRecursive(&owner, &app);

    // 38 flat + 2 nested EPUBs + 1 nested course PDF = 41 books (breaks old 32-book hardware cap!).
    try std.testing.expectEqual(@as(u16, 41), owner.sd_books_count);
    try std.testing.expectEqual(@as(usize, 41), app.ctrl.shelf.book_count);
    try std.testing.expect(!app.ctrl.shelf.truncated);

    // Verify nested EPUB metadata was probed via streaming ZIP CD & subfolder series derived.
    var found_dune = false;
    var found_ee301 = false;
    for (app.ctrl.shelf.books[0..app.ctrl.shelf.book_count]) |*b| {
        if (std.mem.eql(u8, b.path(), "/BOOKS/Frank_Herbert/Dune_Series/dune.epub")) {
            found_dune = true;
            try std.testing.expectEqualStrings("Dune", b.title());
            try std.testing.expectEqualStrings("Frank Herbert", b.author());
            try std.testing.expectEqualStrings("Frank Herbert / Dune Series", b.series());
        }
        if (std.mem.eql(u8, b.path(), "/BOOKS/EE301/signals.pdf")) {
            found_ee301 = true;
            try std.testing.expectEqualStrings("EE301", b.series());
        }
    }
    try std.testing.expect(found_dune and found_ee301);
    try std.testing.expectEqual(@as(u32, 1), owner.sd_svc.cache_writes);

    // Second reload hits CATMETA.JSN cache with ZERO streaming ZIP reads!
    const prev_reads = owner.sd_svc.range_bytes_read;
    Indexer.reloadBooksRecursive(&owner, &app);
    try std.testing.expectEqual(prev_reads, owner.sd_svc.range_bytes_read);
}
