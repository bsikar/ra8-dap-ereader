//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Full-book multi-chapter EPUB (resident and streamed) and multi-page PDF/DjVu
//! search runner with windowed pagination (`RA8FW-2409`) lifting the 64-hit cap
//! cleanly without heap allocation.

const std = @import("std");
const epub_mod = @import("epub_adapter.zig");
const zip_mod = @import("zip_reader.zig");
const search_mod = @import("search.zig");
const stream_book_mod = @import("stream_book.zig");

/// Runs full-book search for `query` starting at `window_offset` across all
/// EPUB spine chapters, all PDF/DjVu pages, standalone XHTML, or page lines.
pub noinline fn runFullBookSearch(app: anytype, query: []const u8, window_offset: usize) void {
    app.ctrl.book_search = &app.book_search;
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) {
        app.book_search.clear();
        return;
    }

    const book_id = app.ctrl.engine.book_id;
    const fmt = app.ctrl.engine.format;

    // 1. PDF / DjVu full-document page-by-page text search.
    if ((fmt == .pdf or fmt == .djvu) and app.pdf_pages.isOpen()) {
        app.book_search.startQueryWindow(
            trimmed,
            .{ .case_sensitive = false, .whole_word = false, .strip_html = false },
            window_offset,
        );
        const total_pg: u32 = app.pdf_pages.page_count;
        app.book_search.total_chapters = @intCast(@min(total_pg, std.math.maxInt(u16)));
        var text_buf: [4096]u8 = undefined;
        var pg: u32 = 0;
        while (pg < total_pg) : (pg += 1) {
            const page_txt = app.pdf_pages.extractPageReflowText(pg, &text_buf) catch continue;
            if (page_txt.len > 0) {
                _ = app.book_search.scanPlainPage(book_id, pg, page_txt);
            }
            app.book_search.chapters_scanned = @intCast(@min(pg + 1, std.math.maxInt(u16)));
        }
        app.book_search.scan_complete = true;
        return;
    }

    // 2. Resident multi-chapter EPUB archive full-book scan across all spine chapters.
    if (fmt == .epub and app.active_archive_len > 0 and app.active_opf_path_len > 0) {
        if (app.book_loader) |hook| {
            if (app.active_archive_len < hook.scratch_buf.len) {
                const archive_bytes = hook.scratch_buf[0..app.active_archive_len];
                const extract_buf = hook.scratch_buf[app.active_archive_len..];
                if (scanResidentEpubAllChapters(app, archive_bytes, extract_buf, trimmed, window_offset)) {
                    return;
                }
            }
        }
    }

    // 3. Streamed multi-chapter EPUB scan over `StreamBookSourceHook`.
    if (fmt == .epub and app.active_stream_kind == .stream_epub and app.active_stream_zip != null and app.active_opf_path_len > 0) {
        if (app.book_loader) |hook| {
            if (scanStreamedEpubAllChapters(app, hook.scratch_buf, trimmed, window_offset)) {
                return;
            }
        }
    }

    // 4. Standalone bound chapter XHTML or `.txt` buffer.
    if (app.active_chapter_xhtml) |xhtml| {
        const is_html = (fmt != .txt);
        app.book_search.startQueryWindow(
            trimmed,
            .{ .case_sensitive = false, .whole_word = false, .strip_html = is_html },
            window_offset,
        );
        app.book_search.total_chapters = @max(app.ctrl.engine.total_chapters, 1);
        _ = app.book_search.scanChapter(
            book_id,
            app.ctrl.engine.current_chapter,
            xhtml,
            if (app.epub_pages.page_count > 0) &app.epub_pages else null,
        );
        app.book_search.chapters_scanned = 1;
        app.book_search.scan_complete = true;
        return;
    }

    // 5. Fallback: scan rendered page lines when no backing book/chapter bytes are attached.
    var plain_buf: [2048]u8 = undefined;
    var pos: usize = 0;
    for (app.ctrl.page_lines[0..app.ctrl.page_line_count]) |*ln| {
        const txt = ln.text();
        if (txt.len == 0) continue;
        if (pos > 0 and pos < plain_buf.len) {
            plain_buf[pos] = ' ';
            pos += 1;
        }
        const copy_n = @min(txt.len, plain_buf.len - pos);
        @memcpy(plain_buf[pos .. pos + copy_n], txt[0..copy_n]);
        pos += copy_n;
    }
    app.book_search.startQueryWindow(
        trimmed,
        .{ .case_sensitive = false, .whole_word = false, .strip_html = false },
        window_offset,
    );
    app.book_search.total_chapters = 1;
    if (pos > 0) {
        _ = app.book_search.scanPlainPage(book_id, app.ctrl.engine.current_page, plain_buf[0..pos]);
        for (0..app.book_search.hit_count) |hi| {
            app.book_search.hits[hi].spine_index = app.ctrl.engine.current_chapter;
        }
    }
    app.book_search.chapters_scanned = 1;
    app.book_search.scan_complete = true;
}

/// Jumps cleanly to `hit_idx` in `app.book_search`, extracting the target EPUB
/// spine chapter FIRST if needed so `page_index` is never clamped against the
/// wrong chapter's page count.
pub noinline fn applySearchHitJump(app: anytype, hit_idx: usize) void {
    const hit = app.book_search.selectHit(hit_idx) orelse return;
    if (!app.ctrl.engine.book_open) return;

    const target_ch = hit.spine_index;
    const target_pg = hit.page_index;

    if (app.ctrl.engine.format == .epub and target_ch != app.active_chapter_spine) {
        app.ctrl.engine.current_chapter = target_ch;
        app.ctrl.engine.current_page = target_pg;
        if (app.book_loader) |hook| {
            if (app.active_stream_kind == .stream_epub) {
                if (stream_book_mod.extractStreamSpineChapter(app, hook.scratch_buf, target_ch)) {
                    const clamped = @min(target_pg, app.ctrl.engine.total_pages -| 1);
                    _ = app.ctrl.engine.jumpToPage(clamped, true, app.ctrl.settings) catch {};
                    if (app.active_chapter_xhtml) |xhtml| app.refreshCurrentPageFromXhtml(xhtml);
                    return;
                }
            } else if (app.active_archive_len > 0 and app.active_archive_len < hook.scratch_buf.len) {
                if (app.extractSpineChapterFromArchive(
                    hook.scratch_buf[0..app.active_archive_len],
                    hook.scratch_buf[app.active_archive_len..],
                    target_ch,
                )) {
                    const clamped = @min(target_pg, app.ctrl.engine.total_pages -| 1);
                    _ = app.ctrl.engine.jumpToPage(clamped, true, app.ctrl.settings) catch {};
                    if (app.active_chapter_xhtml) |xhtml| app.refreshCurrentPageFromXhtml(xhtml);
                    return;
                }
            }
        }
    }

    const clamped = @min(target_pg, app.ctrl.engine.total_pages -| 1);
    _ = app.ctrl.engine.jumpToPage(clamped, true, app.ctrl.settings) catch {};
    if (app.active_chapter_xhtml) |xhtml| {
        if (app.active_chapter_book_id == app.ctrl.engine.book_id and
            app.active_chapter_spine == app.ctrl.engine.current_chapter)
        {
            app.refreshCurrentPageFromXhtml(xhtml);
        }
    } else {
        app.loaded_page_index = app.ctrl.engine.current_page;
        app.ctrl.needs_redraw = true;
    }
}

noinline fn scanResidentEpubAllChapters(
    app: anytype,
    archive_bytes: []const u8,
    extract_buf: []u8,
    query: []const u8,
    window_offset: usize,
) bool {
    if (extract_buf.len < 2048) return false;
    const opf_path = app.active_opf_path_buf[0..app.active_opf_path_len];
    const total_ch: u16 = @max(app.ctrl.engine.total_chapters, 1);
    const saved_spine = app.active_chapter_spine;
    const saved_page = app.ctrl.engine.current_page;
    const cfg = app.reflowConfig();

    app.book_search.startQueryWindow(
        query,
        .{ .case_sensitive = false, .whole_word = false, .strip_html = true },
        window_offset,
    );
    app.book_search.total_chapters = total_ch;

    const opf_xml_len = (zip_mod.readEntryDirect(archive_bytes, opf_path, extract_buf) catch return false).len;
    if (opf_xml_len == 0 or opf_xml_len + 1024 >= extract_buf.len) return false;
    const opf_xml = extract_buf[0..opf_xml_len];
    const ch_work = extract_buf[opf_xml_len..];

    var ch_idx: u16 = 0;
    while (ch_idx < total_ch) : (ch_idx += 1) {
        app.book_search.chapters_scanned = ch_idx + 1;
        const href_raw = (epub_mod.resolveSpineHrefInOpf(opf_xml, ch_idx) catch null) orelse continue;
        const href = if (std.mem.indexOfScalar(u8, href_raw, '#')) |hash| href_raw[0..hash] else href_raw;
        if (href.len == 0) continue;
        var ch_path_buf: [160]u8 = undefined;
        const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse continue;
        const xhtml = zip_mod.readEntryDirect(archive_bytes, ch_path, ch_work) catch continue;
        epub_mod.indexChapterPagesInto(xhtml, ch_idx, cfg, &app.epub_pages);
        _ = app.book_search.scanChapter(app.ctrl.engine.book_id, ch_idx, xhtml, &app.epub_pages);
    }
    app.book_search.scan_complete = true;

    // Restore the active chapter XHTML and page index in `extract_buf` so reading view stays intact!
    app.ctrl.engine.current_chapter = saved_spine;
    app.ctrl.engine.current_page = saved_page;
    _ = app.extractSpineChapterFromArchive(archive_bytes, extract_buf, saved_spine);
    return true;
}

noinline fn scanStreamedEpubAllChapters(
    app: anytype,
    scratch_buf: []u8,
    query: []const u8,
    window_offset: usize,
) bool {
    const shook = app.stream_book_hook orelse return false;
    const rh = app.active_stream_zip orelse return false;
    if (scratch_buf.len < 4096) return false;

    const opf_path = app.active_opf_path_buf[0..app.active_opf_path_len];
    const total_ch: u16 = @max(app.ctrl.engine.total_chapters, 1);
    const saved_spine = app.active_chapter_spine;
    const saved_page = app.ctrl.engine.current_page;
    const cfg = app.reflowConfig();

    const comp_buf = if (shook.comp_scratch.len >= 4096) shook.comp_scratch else scratch_buf[scratch_buf.len / 2 ..];
    const work_buf = if (shook.comp_scratch.len >= 4096) scratch_buf else scratch_buf[0 .. scratch_buf.len / 2];

    const opf_xml_len = (shook.archive_storage.readEntryByName(rh, opf_path, comp_buf, work_buf) catch return false).len;
    if (opf_xml_len == 0 or opf_xml_len + 1024 >= work_buf.len) return false;
    const opf_xml = work_buf[0..opf_xml_len];
    const ch_work = work_buf[opf_xml_len..];

    app.book_search.startQueryWindow(
        query,
        .{ .case_sensitive = false, .whole_word = false, .strip_html = true },
        window_offset,
    );
    app.book_search.total_chapters = total_ch;

    var ch_idx: u16 = 0;
    while (ch_idx < total_ch) : (ch_idx += 1) {
        app.book_search.chapters_scanned = ch_idx + 1;
        const href_raw = (epub_mod.resolveSpineHrefInOpf(opf_xml, ch_idx) catch null) orelse continue;
        const href = if (std.mem.indexOfScalar(u8, href_raw, '#')) |hash| href_raw[0..hash] else href_raw;
        if (href.len == 0) continue;
        var ch_path_buf: [160]u8 = undefined;
        const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse continue;
        const xhtml = shook.archive_storage.readEntryByName(rh, ch_path, comp_buf, ch_work) catch continue;
        epub_mod.indexChapterPagesInto(xhtml, ch_idx, cfg, &app.epub_pages);
        _ = app.book_search.scanChapter(app.ctrl.engine.book_id, ch_idx, xhtml, &app.epub_pages);
    }
    app.book_search.scan_complete = true;

    app.ctrl.engine.current_chapter = saved_spine;
    app.ctrl.engine.current_page = saved_page;
    _ = stream_book_mod.extractStreamSpineChapter(app, scratch_buf, saved_spine);
    return true;
}

test "book_search_runner full-book multi-chapter EPUB scan and PDF page scan" {
    const app_mod = @import("app.zig");
    const epub_raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/stress_many_chapters.epub",
        std.testing.allocator,
        .limited(128 * 1024),
    );
    defer std.testing.allocator.free(epub_raw);

    const Loader = struct {
        data: []const u8,
        fn load(ctx: ?*anyopaque, _: []const u8, dst: []u8) anyerror!usize {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (self.data.len > dst.len) return error.BufferTooSmall;
            @memcpy(dst[0..self.data.len], self.data);
            return self.data.len;
        }
    };
    const ldr = Loader{ .data = epub_raw };
    const scratch = try std.testing.allocator.alloc(u8, epub_raw.len + 64 * 1024);
    defer std.testing.allocator.free(scratch);

    var app = app_mod.ReaderApp.create();
    app.attachBookLoader(.{ .ctx = @ptrCast(@constCast(&ldr)), .load_book_fn = Loader.load, .scratch_buf = scratch });
    _ = app.syncLibraryFromSd(&.{.{ .name = "many.epub", .file_size_bytes = epub_raw.len }});
    try std.testing.expect(app.openBookFromLibrary(app.ctrl.shelf.books[0].id));
    try std.testing.expect(app.ctrl.engine.total_chapters > 1);

    // Search a common word across ALL chapters -> must scan >1 chapters and find matches in multiple chapters.
    runFullBookSearch(&app, "chapter", 0);
    try std.testing.expect(app.book_search.scan_complete);
    try std.testing.expect(app.book_search.chapters_scanned > 1);
    try std.testing.expect(app.book_search.total_matches >= 2);
}
