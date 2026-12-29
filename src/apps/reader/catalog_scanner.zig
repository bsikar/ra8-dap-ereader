//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap EPUB metadata catalog scanner built on `zip_reader` and
//! `epub_adapter`. Extracts title, author, language, RTL/LTR progression,
//! spine count, archive byte size, and deterministic 64-bit book ID in
//! O(1) RAM regardless of archive entry count. Freestanding Cortex-M85 safe.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const zip_mod = @import("zip_reader.zig");
const epub_mod = @import("epub_adapter.zig");
const library_mod = @import("library.zig");

pub const max_title_len: usize = 96;
pub const max_author_len: usize = 64;
pub const max_lang_len: usize = 16;
pub const max_opf_path_len: usize = 96;

pub const ScanError = zip_mod.ZipError || epub_mod.EpubError || error{
    MissingRootfile,
};

pub const BookCatalogEntry = struct {
    book_id_64: u64 = 0,
    title_buf: [max_title_len]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [max_author_len]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [max_lang_len]u8 = @splat(0),
    lang_len: u8 = 0,
    opf_path_buf: [max_opf_path_len]u8 = @splat(0),
    opf_path_len: u8 = 0,
    rtl_progression: bool = false,
    manifest_count: u32 = 0,
    spine_count: u32 = 0,
    zip_file_count: u32 = 0,
    archive_size_bytes: u64 = 0,

    pub fn title(self: *const BookCatalogEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const BookCatalogEntry) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn language(self: *const BookCatalogEntry) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }

    pub fn opfPath(self: *const BookCatalogEntry) []const u8 {
        return self.opf_path_buf[0..self.opf_path_len];
    }

    pub fn bookId32(self: *const BookCatalogEntry) u32 {
        const folded: u32 = @truncate(self.book_id_64 ^ (self.book_id_64 >> 32));
        return if (folded == 0) 1 else folded;
    }

    pub fn toLibraryBookInput(self: *const BookCatalogEntry, path: []const u8, added_ts: u64) library_mod.BookInput {
        return .{
            .id = self.bookId32(),
            .title = self.title(),
            .author = if (self.author_len > 0) self.author() else "Unknown",
            .path = path,
            .format = .epub,
            .file_size_bytes = self.archive_size_bytes,
            .total_pages = @max(self.spine_count, 1),
            .added_ts = added_ts,
            .rtl_override = if (self.rtl_progression) true else null,
        };
    }
};

/// Extracts `dc:title` and `dc:creator` from an EPUB archive using caller-owned `opf_scratch`.
/// Reuses `opf_scratch` for `META-INF/container.xml` to avoid a 1 KiB DTCM stack buffer.
pub noinline fn probeEpubOpfMeta(archive_bytes: []const u8, opf_scratch: []u8) ?epub_mod.OpfSummary {
    if (opf_scratch.len < 256) return null;
    const cont_xml = zip_mod.readEntryDirect(archive_bytes, "META-INF/container.xml", opf_scratch) catch return null;
    const opf_path_raw = zip_mod.extractContainerRootfile(cont_xml) orelse return null;
    var opf_path_buf: [160]u8 = undefined;
    if (opf_path_raw.len == 0 or opf_path_raw.len > opf_path_buf.len) return null;
    @memcpy(opf_path_buf[0..opf_path_raw.len], opf_path_raw);
    const opf_path = opf_path_buf[0..opf_path_raw.len];
    const opf_xml = zip_mod.readEntryDirect(archive_bytes, opf_path, opf_scratch) catch return null;
    return epub_mod.parseOpfMetadata(opf_xml) catch null;
}

/// Scans an EPUB archive byte slice in O(1) RAM using `scratch_buf` for both
/// `META-INF/container.xml` and the OPF XML (avoiding a 2 KiB DTCM stack buffer).
pub fn scanEpubBytes(archive_bytes: []const u8, scratch_buf: []u8) ScanError!BookCatalogEntry {
    const cd_info = try zip_mod.inspectCentralDir(archive_bytes);

    const cont_xml = try zip_mod.readEntryByNameStreaming(archive_bytes, "META-INF/container.xml", scratch_buf);
    const opf_path_raw = zip_mod.extractContainerRootfile(cont_xml) orelse return error.MissingRootfile;
    var opf_path_buf: [160]u8 = undefined;
    if (opf_path_raw.len == 0 or opf_path_raw.len > opf_path_buf.len) return error.MissingRootfile;
    @memcpy(opf_path_buf[0..opf_path_raw.len], opf_path_raw);
    const opf_path = opf_path_buf[0..opf_path_raw.len];

    const opf_xml = try zip_mod.readEntryByNameStreaming(archive_bytes, opf_path, scratch_buf);
    const summary = try epub_mod.parseOpfMetadata(opf_xml);

    var entry = BookCatalogEntry{
        .rtl_progression = summary.rtl_progression,
        .manifest_count = summary.manifest_count,
        .spine_count = summary.spine_count,
        .zip_file_count = cd_info.file_count,
        .archive_size_bytes = archive_bytes.len,
    };
    entry.title_len = copyTrunc(&entry.title_buf, summary.title());
    entry.author_len = copyTrunc(&entry.author_buf, summary.author());
    entry.lang_len = copyTrunc(&entry.lang_buf, summary.language());
    entry.opf_path_len = copyTrunc(&entry.opf_path_buf, opf_path);
    entry.book_id_64 = computeDeterministicBookId(
        entry.title(),
        entry.author(),
        opf_path,
        entry.archive_size_bytes,
        entry.spine_count,
    );
    return entry;
}

/// Deterministic 64-bit FNV-1a book identifier derived from immutable EPUB metadata.
pub fn computeDeterministicBookId(
    title: []const u8,
    author: []const u8,
    opf_path: []const u8,
    archive_size_bytes: u64,
    spine_count: u32,
) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    h = fnvUpdate(h, title);
    h = fnvUpdate(h, "\x00");
    h = fnvUpdate(h, author);
    h = fnvUpdate(h, "\x00");
    h = fnvUpdate(h, opf_path);
    var num_buf: [12]u8 = undefined;
    std.mem.writeInt(u64, num_buf[0..8], archive_size_bytes, .little);
    std.mem.writeInt(u32, num_buf[8..12], spine_count, .little);
    h = fnvUpdate(h, &num_buf);
    return if (h == 0) 1 else h;
}

fn fnvUpdate(seed: u64, bytes: []const u8) u64 {
    var h = seed;
    for (bytes) |b| {
        h ^= @as(u64, b);
        h *%= 0x0000_0100_0000_01b3;
    }
    return h;
}

const copyTrunc = ui_gfx.copyUtf8Trunc;

test "catalog_scanner sweeps all 4 fixture EPUBs in content/library with zero failures" {
    var lib_dir = try std.Io.Dir.cwd().openDir(std.testing.io, "content/library", .{ .iterate = true });
    defer lib_dir.close(std.testing.io);

    const scratch = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(scratch);

    var seen_ids: [128]u64 = @splat(0);
    var scanned: usize = 0;

    var it = lib_dir.iterate();
    while (try it.next(std.testing.io)) |dirent| {
        if (!std.mem.endsWith(u8, dirent.name, ".epub")) continue;
        const raw = try lib_dir.readFileAlloc(
            std.testing.io,
            dirent.name,
            std.testing.allocator,
            .limited(16 * 1024 * 1024),
        );
        defer std.testing.allocator.free(raw);

        const info = try scanEpubBytes(raw, scratch);
        try std.testing.expect(info.title().len > 0);
        try std.testing.expect(info.author().len > 0);
        try std.testing.expect(info.spine_count >= 1);
        try std.testing.expect(info.zip_file_count >= 3);
        try std.testing.expectEqual(@as(u64, raw.len), info.archive_size_bytes);
        try std.testing.expect(info.book_id_64 != 0);

        // Verify deterministic re-scan produces exact same 64-bit book ID.
        const info2 = try scanEpubBytes(raw, scratch);
        try std.testing.expectEqual(info.book_id_64, info2.book_id_64);

        // Verify unique IDs across the entire 64-book library.
        for (seen_ids[0..scanned]) |prev_id| {
            try std.testing.expect(prev_id != info.book_id_64);
        }
        seen_ids[scanned] = info.book_id_64;
        scanned += 1;
    }

    try std.testing.expectEqual(@as(usize, 4), scanned);
}
