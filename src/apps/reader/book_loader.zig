//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Archive open, spine extraction, NCX TOC streaming, TXT/CBZ opening, and
//! chapter prose reflow helpers extracted from `app.zig`.

const std = @import("std");
const controller_mod = @import("controller.zig");
const epub_mod = @import("epub_adapter.zig");
const epub_opf = @import("epub_opf.zig");
const cbz_mod = @import("cbz_adapter.zig");
const cbz_pages_mod = @import("cbz_pages.zig");
const zip_mod = @import("zip_reader.zig");
const catalog_mod = @import("catalog_scanner.zig");
const stream_zip_mod = @import("stream_zip.zig");
const stream_book_mod = @import("stream_book.zig");

pub const ExtractedEpub = struct {
    summary: epub_mod.OpfSummary,
    chosen_spine: usize,
    chosen_xhtml: []const u8,
    ncx_xml: ?[]const u8,
    nav_xml: ?[]const u8 = null,
};

pub noinline fn probeLibraryEpubMetadata(app: anytype) void {
    if (app.ctrl.engine.book_open) return;
    // Fast path: when StreamBookSourceHook is attached, read ONLY the ZIP central directory,
    // META-INF/container.xml, and root OPF (~4-16 KiB) instead of slurping up to 2 MiB per EPUB!
    if (app.stream_book_hook) |shook| {
        if (app.book_loader) |bh| {
            const raw_buf = bh.scratch_buf;
            if (raw_buf.len >= 4096) {
                const comp_buf = if (shook.comp_scratch.len >= 4096) shook.comp_scratch else raw_buf[raw_buf.len / 2 ..];
                const work_buf = if (shook.comp_scratch.len >= 4096) raw_buf else raw_buf[0 .. raw_buf.len / 2];
                for (app.ctrl.shelf.books[0..app.ctrl.shelf.book_count]) |*book| {
                    if (book.format != .epub or book.path_len == 0) continue;
                    if (book.author_len > 0 and !std.mem.eql(u8, book.author(), "--")) continue;
                    const read_hook = shook.open_fn(shook.ctx, book.path()) catch continue;
                    stream_zip_mod.StreamZipArchive.openInto(read_hook, shook.archive_storage) catch continue;
                    const cont_xml = shook.archive_storage.readEntryByName(read_hook, "META-INF/container.xml", comp_buf, work_buf) catch continue;
                    const opf_raw = zip_mod.extractContainerRootfile(cont_xml) orelse continue;
                    if (opf_raw.len == 0 or opf_raw.len > 160) continue;
                    var opf_path_buf: [160]u8 = undefined;
                    @memcpy(opf_path_buf[0..opf_raw.len], opf_raw);
                    const opf_xml = shook.archive_storage.readEntryByName(read_hook, opf_path_buf[0..opf_raw.len], comp_buf, work_buf) catch continue;
                    if (epub_mod.parseOpfMetadata(opf_xml)) |sum| {
                        app.ctrl.shelf.updateBookMetadata(book.id, sum.title(), sum.author());
                    } else |_| {}
                }
                return;
            }
        }
    }
    const hook = app.book_loader orelse return;
    if (hook.scratch_buf.len < 2048) return;
    for (app.ctrl.shelf.books[0..app.ctrl.shelf.book_count]) |*book| {
        if (book.format != .epub or book.path_len == 0) continue;
        if (book.author_len > 0 and !std.mem.eql(u8, book.author(), "--")) continue;
        // Never stall attempting to slurp >scratch archives when no stream hook is attached.
        if (book.file_size_bytes > 0 and book.file_size_bytes + 512 >= hook.scratch_buf.len) continue;
        const n = hook.load_book_fn(hook.ctx, book.path(), hook.scratch_buf) catch continue;
        if (n == 0 or n >= hook.scratch_buf.len or hook.scratch_buf.len - n < 512) continue;
        if (catalog_mod.probeEpubOpfMeta(hook.scratch_buf[0..n], hook.scratch_buf[n..])) |sum| {
            app.ctrl.shelf.updateBookMetadata(book.id, sum.title(), sum.author());
        }
    }
}

pub fn loadEpubChapter(
    app: anytype,
    book_id: u32,
    opf_xml: []const u8,
    ncx_xml: ?[]const u8,
    chapter_xhtml: []const u8,
    spine_index: u16,
) epub_mod.EpubError!usize {
    app.epub_pkg = .{};
    try epub_mod.parseOpfInto(opf_xml, &app.epub_pkg.?);
    const pkg = &app.epub_pkg.?;
    const cfg = app.reflowConfig();
    epub_mod.indexChapterPagesInto(chapter_xhtml, spine_index, cfg, &app.epub_pages);
    const pages_u32: u32 = @max(@as(u32, @intCast(app.epub_pages.page_count)), 1);

    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = .epub,
        .total_pages = pages_u32,
        .total_chapters = @intCast(@min(pkg.spine_count, std.math.maxInt(u16))),
        .rtl_override = if (pkg.rtl_progression) true else null,
    }, app.ctrl.settings);
    app.ctrl.engine.current_chapter = spine_index;
    app.active_chapter_xhtml = chapter_xhtml;
    app.active_chapter_book_id = book_id;
    app.active_chapter_spine = spine_index;
    app.loaded_page_index = 0;
    if (ncx_xml) |ncx| applyNcxToc(app, ncx, spine_index, false);
    populatePageTextFromXhtml(app, chapter_xhtml, 0, cfg);
    app.enterReadingView(book_id);
    return app.epub_pages.page_count;
}

pub fn openLoadedCbz(app: anytype, book_id: u32) cbz_mod.CbzError!usize {
    if (app.cbz.page_count == 0) return error.EmptyArchive;
    app.cbz.sortNatural();
    const spreads = @max(app.cbz.spreadCount(), 1);
    app.active_chapter_xhtml = null;
    app.active_chapter_book_id = book_id;
    app.ctrl.clearPageText();
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = if (app.cbz.rtl) .manga else .cbz,
        .total_pages = @intCast(spreads),
        .rtl_override = app.cbz.rtl,
    }, app.ctrl.settings);
    app.loaded_page_index = 0;
    app.enterReadingView(book_id);
    return spreads;
}

noinline fn tryExtractSpine(
    app: anytype,
    archive_bytes: []const u8,
    opf_path: []const u8,
    opf_xml: []const u8,
    spine_idx: usize,
    work_buf: []u8,
    cfg: epub_mod.ReflowConfig,
) ?usize {
    const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_idx) catch null) orelse return null;
    if (href.len == 0) return null;
    var ch_path_buf: [160]u8 = undefined;
    const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return null;
    const xhtml = zip_mod.readEntryDirect(archive_bytes, ch_path, work_buf) catch return null;
    epub_mod.indexChapterPagesInto(xhtml, @intCast(spine_idx), cfg, &app.epub_pages);
    return xhtml.len;
}

noinline fn extractEpubEntries(
    app: anytype,
    archive_bytes: []const u8,
    scratch_buf: []u8,
    cfg: epub_mod.ReflowConfig,
    preferred_spine: ?u16,
) (zip_mod.ZipError || epub_mod.EpubError)!ExtractedEpub {
    // Reuse scratch_buf for container.xml to avoid a 1 KiB DTCM stack buffer.
    const cont_xml = try zip_mod.readEntryDirect(archive_bytes, "META-INF/container.xml", scratch_buf);
    const opf_path_raw = zip_mod.extractContainerRootfile(cont_xml) orelse return error.InvalidOpf;
    const opf_n = @min(opf_path_raw.len, app.active_opf_path_buf.len);
    @memcpy(app.active_opf_path_buf[0..opf_n], opf_path_raw[0..opf_n]);
    app.active_opf_path_len = @intCast(opf_n);
    const opf_path = app.active_opf_path_buf[0..opf_n];

    const opf_xml = try zip_mod.readEntryDirect(archive_bytes, opf_path, scratch_buf);
    const summary = try epub_mod.parseOpfMetadata(opf_xml);
    if (summary.spine_count == 0) return error.InvalidOpf;
    epub_opf.populateOpfPkgSummary(&app.epub_pkg, summary);

    var ncx_href_buf: [epub_mod.max_href_len]u8 = @splat(0);
    var ncx_href_len: usize = 0;
    if (epub_opf.findNcxHrefInOpf(opf_xml)) |nh| {
        ncx_href_len = @min(nh.len, ncx_href_buf.len);
        @memcpy(ncx_href_buf[0..ncx_href_len], nh[0..ncx_href_len]);
    }

    const work_buf = scratch_buf[opf_xml.len..];
    var chosen_spine: usize = 0;
    var chosen_len: usize = 0;
    if (preferred_spine) |pref| {
        if (pref < summary.spine_count) {
            if (tryExtractSpine(app, archive_bytes, opf_path, opf_xml, pref, work_buf, cfg)) |len| {
                chosen_spine = pref;
                chosen_len = len;
            }
        }
    }
    if (chosen_len == 0) {
        for (0..@min(summary.spine_count, 32)) |si| {
            const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, si) catch null) orelse continue;
            if (href.len == 0 or (summary.spine_count > 1 and epub_opf.isFrontMatterHref(href))) continue;
            if (tryExtractSpine(app, archive_bytes, opf_path, opf_xml, si, work_buf, cfg)) |len| {
                chosen_spine = si;
                chosen_len = len;
                if (summary.spine_count == 1 or app.epub_pages.total_lines >= 8) break;
            }
        }
    }
    if (chosen_len == 0) {
        chosen_len = tryExtractSpine(app, archive_bytes, opf_path, opf_xml, 0, work_buf, cfg) orelse return error.InvalidOpf;
        chosen_spine = 0;
    }

    if (opf_xml.len > 0 and chosen_len > 0) std.mem.copyForwards(u8, scratch_buf[0..chosen_len], work_buf[0..chosen_len]);
    const chosen_xhtml = scratch_buf[0..chosen_len];
    var ncx_xml: ?[]const u8 = null;
    if (ncx_href_len > 0 and chosen_len < scratch_buf.len) {
        var ncx_path_buf: [160]u8 = undefined;
        if (zip_mod.resolveOpfHref(opf_path, ncx_href_buf[0..ncx_href_len], &ncx_path_buf)) |ncx_path| {
            ncx_xml = zip_mod.readEntryDirect(archive_bytes, ncx_path, scratch_buf[chosen_len..]) catch null;
        }
    }
    var nav_xml: ?[]const u8 = null;
    if (ncx_xml == null and chosen_len < scratch_buf.len) {
        var nav_href_buf: [epub_mod.max_href_len]u8 = undefined;
        if (epub_mod.epub_rich.findNavHrefInOpf(opf_xml, &nav_href_buf)) |nav_href| {
            var nav_path_buf: [160]u8 = undefined;
            if (zip_mod.resolveOpfHref(opf_path, nav_href, &nav_path_buf)) |nav_path| {
                nav_xml = zip_mod.readEntryDirect(archive_bytes, nav_path, scratch_buf[chosen_len..]) catch null;
            }
        }
    }
    return .{ .summary = summary, .chosen_spine = chosen_spine, .chosen_xhtml = chosen_xhtml, .ncx_xml = ncx_xml, .nav_xml = nav_xml };
}

/// Streams NCX `<navPoint>` entries directly into `ctrl.engine` TOC without
/// allocating a `[24]TocNavPoint` (~4.7 KiB) array on DTCM stack.
/// Applies EPUB 3 `nav.xhtml` TOC entries (up to 256) when NCX is absent or empty.
pub noinline fn applyNavXhtmlToc(app: anytype, nav_xml: []const u8, chosen_spine: usize, set_heading: bool) void {
    var entries: [32]epub_mod.epub_rich.NavTocEntry = @splat(.{});
    const n = epub_mod.epub_rich.parseNavXhtmlToc(nav_xml, &entries);
    const pkg_opt: ?*const epub_mod.OpfPackage = if (app.epub_pkg) |*p| (if (p.manifest_count > 0) p else null) else null;
    for (0..n) |i| {
        const e = &entries[i];
        const ch_idx: u16 = if (pkg_opt) |pkg|
            (if (pkg.findSpineByHref(e.href())) |si| @intCast(si) else @intCast(i))
        else
            @intCast(i);
        app.ctrl.engine.addTocEntry(e.title(), ch_idx, 0, e.depth) catch break;
        if (set_heading and ch_idx == chosen_spine) app.ctrl.setChapterHeading(e.title());
    }
}

pub noinline fn applyNcxToc(app: anytype, ncx_xml: []const u8, chosen_spine: usize, set_heading: bool) void {
    const pkg_opt: ?*const epub_mod.OpfPackage = if (app.epub_pkg) |*p| (if (p.manifest_count > 0) p else null) else null;
    const Ctx = struct {
        ctrl: *controller_mod.ReaderController,
        pkg: ?*const epub_mod.OpfPackage,
        chosen_spine: usize,
        set_heading: bool,
        idx: usize = 0,

        fn onPoint(raw: ?*anyopaque, pt: *const epub_mod.TocNavPoint) bool {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            if (s.idx >= 256) return false;
            const i = s.idx;
            s.idx += 1;
            const ch_idx: u16 = if (s.pkg) |pkg|
                (if (pkg.findSpineByHref(pt.src())) |si| @intCast(si) else @intCast(i))
            else
                @intCast(i);
            s.ctrl.engine.addTocEntry(pt.label(), ch_idx, 0, pt.depth) catch return false;
            if (s.set_heading and ch_idx == s.chosen_spine) s.ctrl.setChapterHeading(pt.label());
            return s.idx < 256;
        }
    };
    var ctx = Ctx{
        .ctrl = &app.ctrl,
        .pkg = pkg_opt,
        .chosen_spine = chosen_spine,
        .set_heading = set_heading,
    };
    _ = epub_mod.parseNcxWithSink(ncx_xml, &ctx, Ctx.onPoint) catch 0;
}

pub noinline fn openEpubArchiveInternal(
    app: anytype,
    book_id: u32,
    archive_bytes: []const u8,
    scratch_buf: []u8,
    resume_pos: ?controller_mod.SavedPosition,
    bind_xhtml: bool,
) (zip_mod.ZipError || epub_mod.EpubError)!usize {
    const cfg = app.reflowConfig();
    const pref_spine: ?u16 = if (resume_pos) |rp| rp.chapter_index else null;
    const ext = try extractEpubEntries(app, archive_bytes, scratch_buf, cfg, pref_spine);
    const sum = ext.summary;

    const ch_pages: u32 = @max(@max(app.epub_pages.total_pages, @as(u32, @intCast(app.epub_pages.page_count))), 1);
    const total_chapters: u16 = @intCast(@min(sum.spine_count, std.math.maxInt(u16)));
    const resumed_same_ch = if (resume_pos) |rp| (rp.chapter_index == ext.chosen_spine) else false;
    const start_page: u32 = if (resumed_same_ch) @min(resume_pos.?.page_index, ch_pages - 1) else 0;

    app.active_chapter_xhtml = if (bind_xhtml) ext.chosen_xhtml else null;
    app.active_chapter_book_id = book_id;
    app.active_chapter_spine = @intCast(ext.chosen_spine);
    app.loaded_page_index = start_page;

    if (app.ctrl.shelf.findBookMut(book_id)) |shelf_book| {
        if (sum.title().len > 0) shelf_book.setTitle(sum.title());
        if (sum.author().len > 0) shelf_book.setAuthor(sum.author());
        shelf_book.total_pages = @max(ch_pages * @max(@as(u32, total_chapters), 1), shelf_book.total_pages);
    }

    app.ctrl.clearStatusNotice();
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = .epub,
        .total_pages = ch_pages,
        .total_chapters = total_chapters,
        .rtl_override = if (sum.rtl_progression) true else null,
        .resume_pos = if (resumed_same_ch) resume_pos else null,
    }, app.ctrl.settings);
    app.ctrl.engine.current_chapter = @intCast(ext.chosen_spine);
    app.ctrl.engine.current_page = start_page;

    if (ext.ncx_xml) |ncx| applyNcxToc(app, ncx, ext.chosen_spine, true);
    if (app.ctrl.engine.toc_count == 0) if (ext.nav_xml) |nav| applyNavXhtmlToc(app, nav, ext.chosen_spine, true);
    populatePageTextFromXhtml(app, ext.chosen_xhtml, start_page, cfg);
    app.enterReadingView(book_id);
    return app.epub_pages.page_count;
}

pub noinline fn extractSpineChapterFromArchive(
    app: anytype,
    archive_bytes: []const u8,
    extract_buf: []u8,
    spine_index: u16,
) bool {
    if (spine_index >= app.ctrl.engine.total_chapters or app.active_opf_path_len == 0) return false;
    const opf_path = app.active_opf_path_buf[0..app.active_opf_path_len];
    const opf_xml = zip_mod.readEntryDirect(archive_bytes, opf_path, extract_buf) catch return false;
    const href_raw = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_index) catch null) orelse return false;
    const href = if (std.mem.indexOfScalar(u8, href_raw, '#')) |hash| href_raw[0..hash] else href_raw;
    if (href.len == 0) return false;
    var ch_path_buf: [160]u8 = undefined;
    const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return false;
    const xhtml = zip_mod.readEntryDirect(archive_bytes, ch_path, extract_buf) catch return false;
    const cfg = app.reflowConfig();
    epub_mod.indexChapterPagesInto(xhtml, spine_index, cfg, &app.epub_pages);
    const ch_pages: u32 = @max(@max(app.epub_pages.total_pages, @as(u32, @intCast(app.epub_pages.page_count))), 1);
    app.ctrl.engine.total_pages = ch_pages;
    app.ctrl.engine.current_page = @min(app.ctrl.engine.current_page, ch_pages - 1);
    if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| b.total_pages = ch_pages;
    app.active_chapter_xhtml = xhtml;
    app.active_chapter_spine = spine_index;
    app.ctrl.setChapterHeading("");
    populatePageTextFromXhtml(app, xhtml, app.ctrl.engine.current_page, cfg);
    app.loaded_page_index = app.ctrl.engine.current_page;
    app.ctrl.needs_redraw = true;
    return true;
}

pub noinline fn openTxtBuffer(app: anytype, book_id: u32, txt_bytes: []const u8, resume_pos: ?controller_mod.SavedPosition) void {
    const cfg = app.reflowConfig();
    app.epub_pkg = null;
    epub_mod.indexChapterPagesInto(txt_bytes, 0, cfg, &app.epub_pages);
    const pages_u32: u32 = @max(@as(u32, @intCast(app.epub_pages.page_count)), 1);
    const start_page: u32 = if (resume_pos) |rp| @min(rp.page_index, pages_u32 - 1) else 0;
    if (app.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = pages_u32;
    app.ctrl.clearStatusNotice();
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = .txt,
        .total_pages = pages_u32,
        .total_chapters = 1,
        .resume_pos = resume_pos,
    }, app.ctrl.settings);
    app.ctrl.engine.current_page = start_page;
    app.bindChapterXhtml(book_id, 0, txt_bytes);
    app.loaded_page_index = start_page;
    populatePageTextFromXhtml(app, txt_bytes, start_page, cfg);
    app.enterReadingView(book_id);
}

pub noinline fn openCbzFromBytes(app: anytype, book_id: u32, archive_bytes: []const u8) bool {
    if (!cbz_pages_mod.indexCbzArchive(&app.cbz, archive_bytes)) return false;
    const spreads = openLoadedCbz(app, book_id) catch return false;
    if (app.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = @intCast(@max(spreads, 1));
    return true;
}

pub noinline fn reflowActiveChapter(app: anytype) void {
    const xhtml = app.active_chapter_xhtml orelse return;
    if (!app.ctrl.engine.book_open or app.active_chapter_book_id != app.ctrl.engine.book_id) return;
    const cur_byte: u32 = if (app.epub_pages.page_count > 0)
        app.epub_pages.pages[@min(app.ctrl.engine.current_page, app.epub_pages.page_count - 1)].start_byte
    else
        0;
    const cfg = app.reflowConfig();
    epub_mod.indexChapterPagesInto(xhtml, app.active_chapter_spine, cfg, &app.epub_pages);
    const ch_pages: u32 = @max(@max(app.epub_pages.total_pages, @as(u32, @intCast(app.epub_pages.page_count))), 1);
    app.ctrl.engine.total_pages = ch_pages;
    if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| b.total_pages = ch_pages;
    const mapped: u32 = @min(app.epub_pages.pageForByteOffset(cur_byte), ch_pages - 1);
    app.ctrl.engine.current_page = mapped;
    populatePageTextFromXhtml(app, xhtml, mapped, cfg);
    app.loaded_page_index = mapped;
    app.ctrl.needs_redraw = true;
    app.ctrl.pending_refresh = .gc16_full;
}

pub noinline fn populatePageTextFromXhtml(app: anytype, xhtml: []const u8, page_index: u32, cfg: epub_mod.ReflowConfig) void {
    app.ctrl.clearPageText();
    if (app.epub_pages.page_count == 0 or page_index >= app.epub_pages.page_count) return;
    const Sink = struct {
        ctrl: *controller_mod.ReaderController,
        idx: usize = 0,
        fn onLine(ctx: *anyopaque, ln: *const epub_mod.ReflowLine) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const idx = s.idx;
            s.idx += 1;
            const txt = ln.text();
            if (txt.len == 0) return;
            const is_hdr = ln.is_heading or (idx == 0 and ln.is_paragraph_end and txt.len <= 48);
            if (is_hdr and s.ctrl.chapterHeading().len == 0) {
                s.ctrl.setChapterHeading(txt);
                return;
            }
            s.ctrl.appendPageTextLineIndented(txt, ln.is_paragraph_end, is_hdr, ln.is_indented);
        }
    };
    var sk = Sink{ .ctrl = &app.ctrl };
    _ = epub_mod.extractPageLinesWithSink(xhtml, &app.epub_pages, page_index, cfg, controller_mod.max_page_text_lines, .{ .ctx = &sk, .emit_fn = Sink.onLine }) catch 0;
}

pub fn advanceChapterIfResident(app: anytype, delta: i8) bool {
    if (!app.ctrl.engine.book_open or delta == 0) return false;
    if (app.active_archive_len == 0) {
        if (app.active_stream_kind == .stream_epub) {
            return stream_book_mod.advanceStreamChapter(app, delta);
        }
        return false;
    }
    const hook = app.book_loader orelse return false;
    if (app.active_archive_len >= hook.scratch_buf.len) return false;

    const prev_chapter = app.ctrl.engine.current_chapter;
    const prev_page = app.ctrl.engine.current_page;
    var target: i32 = @as(i32, prev_chapter) + delta;
    while (target >= 0 and target < @as(i32, app.ctrl.engine.total_chapters)) : (target += delta) {
        const spine: u16 = @intCast(target);
        app.ctrl.engine.current_chapter = spine;
        app.ctrl.engine.current_page = if (delta > 0) 0 else std.math.maxInt(u32);
        if (extractSpineChapterFromArchive(
            app,
            hook.scratch_buf[0..app.active_archive_len],
            hook.scratch_buf[app.active_archive_len..],
            spine,
        )) {
            app.ctrl.recordSavedPosition(app.ctrl.engine.capturePosition(app.ctrl.now_ts));
            app.ctrl.engine.markProgressSaved();
            app.ctrl.pending_refresh = .gc16_full;
            app.notifyStateChanged();
            return true;
        }
    }
    app.ctrl.engine.current_chapter = prev_chapter;
    app.ctrl.engine.current_page = prev_page;
    return false;
}
