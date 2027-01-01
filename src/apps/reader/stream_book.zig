//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming multi-GB `.EPUB`/`.CBZ` (over `stream_zip.ReadAtHook`)
//! and native O(1) `.RBOOK` host hooks for `ReaderApp`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const stream_zip = @import("stream_zip.zig");
const cbr_mod = @import("cbr_stream.zig");
const zip_mod = @import("zip_reader.zig");
const epub_mod = @import("epub_adapter.zig");
const epub_opf = @import("epub_opf.zig");
const cbz_mod = @import("cbz_adapter.zig");
const cbz_pages = @import("cbz_pages.zig");
const cbz_decoder = @import("cbz_decoder.zig");
const controller_mod = @import("controller.zig");

pub const ActiveStreamKind = enum(u8) {
    none = 0,
    stream_epub = 1,
    stream_cbz = 2,
    rbook = 3,
};

/// Host-provided random-access stream opener for multi-GB `.EPUB`/`.CBZ` on SD.
/// `archive_storage` is caller-owned static/SDRAM storage for `StreamZipArchive`
/// (~5.8 KiB) so `ReaderApp` incurs zero extra SRAM `.bss`.
/// `comp_scratch` is optional staging buffer for compressed ZIP entry payloads
/// (e.g. SDRAM window) when inflating streamed CBZ/EPUB entries.
pub const StreamBookSourceHook = struct {
    ctx: ?*anyopaque = null,
    open_fn: *const fn (ctx: ?*anyopaque, path: []const u8) anyerror!stream_zip.ReadAtHook,
    archive_storage: *stream_zip.StreamZipArchive,
    comp_scratch: []u8 = &.{},
};

pub const RbookOpenInfo = struct {
    page_count: u32 = 0,
    panel_w: u16 = 1072,
    panel_h: u16 = 1448,
    is_rtl: bool = false,
    toc_count: u32 = 0,
    title_buf: [44]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [24]u8 = @splat(0),
    author_len: u8 = 0,

    pub fn title(self: *const RbookOpenInfo) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const RbookOpenInfo) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn setTitle(self: *RbookOpenInfo, s: []const u8) void {
        const n = @min(s.len, self.title_buf.len);
        @memcpy(self.title_buf[0..n], s[0..n]);
        self.title_len = @intCast(n);
    }

    pub fn setAuthor(self: *RbookOpenInfo, s: []const u8) void {
        const n = @min(s.len, self.author_buf.len);
        @memcpy(self.author_buf[0..n], s[0..n]);
        self.author_len = @intCast(n);
    }
};

/// Value-returned `.RBOOK` TOC entry (no NUL-termination or scalar out-params).
pub const RbookTocEntry = struct {
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,
    page_index: u32 = 0,

    pub fn label(self: *const RbookTocEntry) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

/// Host-provided O(1) `.RBOOK` reader hook backed by `board.rbook_format.RbookReader`
/// and `sd_storage.readFileRange`.
pub const RbookHostHook = struct {
    ctx: ?*anyopaque = null,
    open_fn: *const fn (ctx: ?*anyopaque, path: []const u8) anyerror!RbookOpenInfo,
    read_toc_fn: ?*const fn (ctx: ?*anyopaque, idx: u32) ?RbookTocEntry = null,
    render_page_fn: *const fn (ctx: ?*anyopaque, page_idx: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool,
    close_fn: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// Indexes all image pages of a streamed CBZ archive (up to 4 GiB-1) in O(1) RAM.
pub noinline fn indexStreamCbz(
    arch: *stream_zip.StreamZipArchive,
    read_hook: stream_zip.ReadAtHook,
    cbz: *cbz_mod.CbzAdapter,
) bool {
    stream_zip.StreamZipArchive.openInto(read_hook, arch) catch return false;
    cbz.reset();
    const Ctx = struct {
        cbz: *cbz_mod.CbzAdapter,
        fn onEntry(raw: ?*anyopaque, entry: *const stream_zip.StreamZipEntry) bool {
            const c: *@This() = @ptrCast(@alignCast(raw orelse return false));
            const nm = entry.name();
            if (nm.len == 0 or entry.isDirectory()) return true;
            if (!cbz_pages.isSupportedImageName(nm)) return true;
            c.cbz.total_archive_images +|= 1;
            c.cbz.addPage(nm, entry.local_header_offset, entry.compressed_size, 0, 0) catch {
                c.cbz.truncated = true;
                return true;
            };
            return true;
        }
    };
    var ctx = Ctx{ .cbz = cbz };
    _ = arch.iterateEntries(read_hook, &ctx, Ctx.onEntry) catch return false;
    return cbz.page_count > 0;
}

/// Reads and (if deflated) inflates a single CBZ page entry directly from `read_hook`
/// at `entry_offset` without loading the full archive into RAM.
pub noinline fn readStreamCbzEntry(
    read_hook: stream_zip.ReadAtHook,
    entry_offset: u64,
    compressed_size: u32,
    dst: []u8,
    comp_scratch: []u8,
) cbz_decoder.DecodeError![]const u8 {
    var lfh: [30]u8 = undefined;
    if (read_hook.readAt(entry_offset, &lfh) != 30) return error.TruncatedInput;
    if (std.mem.readInt(u32, lfh[0..4], .little) != 0x0403_4b50) return error.IoFailed;
    const method = std.mem.readInt(u16, lfh[8..10], .little);
    const name_len: u64 = std.mem.readInt(u16, lfh[26..28], .little);
    const extra_len: u64 = std.mem.readInt(u16, lfh[28..30], .little);
    const data_off = std.math.add(u64, entry_offset, 30 + name_len + extra_len) catch return error.TruncatedInput;
    const comp_len: usize = @intCast(compressed_size);

    switch (method) {
        0 => {
            if (comp_len > dst.len) return error.BufferTooSmall;
            if (read_hook.readAt(data_off, dst[0..comp_len]) != comp_len) return error.TruncatedInput;
            return dst[0..comp_len];
        },
        8 => {
            if (comp_len > comp_scratch.len) return error.BufferTooSmall;
            if (read_hook.readAt(data_off, comp_scratch[0..comp_len]) != comp_len) return error.TruncatedInput;
            const n = zip_mod.inflateRaw(comp_scratch[0..comp_len], dst) catch |err| return switch (err) {
                error.OutputBufferTooSmall => error.BufferTooSmall,
                error.TruncatedArchive => error.TruncatedInput,
                else => error.InvalidDeflate,
            };
            return dst[0..n];
        },
        else => return error.UnsupportedFormat,
    }
}

/// Opens a native `.RBOOK` book via `RbookHostHook` with O(1) RAM and binds TOC & metadata.
pub noinline fn openRbookBook(
    app: anytype,
    book_id: u32,
    path: []const u8,
    saved: ?controller_mod.SavedPosition,
) bool {
    const hook = app.rbook_hook orelse return app.failLibraryOpen("RBOOK reader unavailable");
    const info = hook.open_fn(hook.ctx, path) catch |err| {
        return app.failLibraryOpen(switch (err) {
            error.NotFound => "Book file not found",
            error.NotMounted, error.CardNotPresent => "SD card not mounted",
            else => "Invalid RBOOK file",
        });
    };
    const pages: u32 = @max(info.page_count, 1);
    const start_page: u32 = if (saved) |sp| @min(sp.page_index, pages - 1) else 0;

    if (app.ctrl.shelf.findBookMut(book_id)) |shelf_book| {
        if (info.title().len > 0) shelf_book.setTitle(info.title());
        if (info.author().len > 0) shelf_book.setAuthor(info.author());
        shelf_book.total_pages = pages;
    }

    app.active_chapter_xhtml = null;
    app.active_chapter_book_id = book_id;
    app.active_archive_len = 0;
    app.active_stream_kind = .rbook;
    app.active_stream_zip = null;
    app.ctrl.clearPageText();
    app.ctrl.clearStatusNotice();
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = .rbook,
        .total_pages = pages,
        .total_chapters = 1,
        .rtl_override = if (info.is_rtl) true else null,
        .resume_pos = saved,
    }, app.ctrl.settings);
    app.ctrl.engine.current_page = start_page;
    app.loaded_page_index = start_page;

    if (hook.read_toc_fn) |read_toc| {
        const lim: u32 = @min(info.toc_count, 32);
        for (0..lim) |ti| {
            const entry = read_toc(hook.ctx, @intCast(ti)) orelse break;
            const lbl = entry.label();
            if (lbl.len > 0) {
                app.ctrl.engine.addTocEntry(lbl, 0, @min(entry.page_index, pages - 1), 0) catch break;
            }
        }
    }

    app.enterReadingView(book_id);
    return true;
}

/// Opens a streamed `.CBZ`/`.MANGA` book via `StreamBookSourceHook` (O(1) RAM).
pub noinline fn openStreamCbzBook(
    app: anytype,
    book_id: u32,
    path: []const u8,
) bool {
    const sh = app.stream_book_hook orelse return false;
    const read_hook = sh.open_fn(sh.ctx, path) catch return false;
    if (!indexStreamCbz(sh.archive_storage, read_hook, &app.cbz)) return false;
    const spreads = app.openLoadedCbz(book_id) catch return false;
    if (app.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = @intCast(@max(spreads, 1));
    app.active_archive_len = 0;
    app.active_stream_kind = .stream_cbz;
    app.active_stream_zip = read_hook;
    return true;
}

/// Opens a streamed `.EPUB` book via `StreamBookSourceHook` (O(1) archive RAM,
/// loading only `container.xml`, `content.opf`, active chapter XHTML, and NCX).
pub noinline fn openStreamEpubBook(
    app: anytype,
    book_id: u32,
    path: []const u8,
    scratch_buf: []u8,
    saved: ?controller_mod.SavedPosition,
) bool {
    const sh = app.stream_book_hook orelse return false;
    if (scratch_buf.len < 8192) return false;
    const read_hook = sh.open_fn(sh.ctx, path) catch return false;
    stream_zip.StreamZipArchive.openInto(read_hook, sh.archive_storage) catch return false;

    const comp_buf = if (sh.comp_scratch.len >= 4096) sh.comp_scratch else scratch_buf[scratch_buf.len / 2 ..];
    const work_all = if (sh.comp_scratch.len >= 4096) scratch_buf else scratch_buf[0 .. scratch_buf.len / 2];

    // Reuse work_all for META-INF/container.xml to avoid a 1 KiB DTCM stack buffer.
    const cont_xml = sh.archive_storage.readEntryByName(read_hook, "META-INF/container.xml", comp_buf, work_all) catch return false;
    const opf_path_raw = zip_mod.extractContainerRootfile(cont_xml) orelse return false;
    const opf_n = @min(opf_path_raw.len, app.active_opf_path_buf.len);
    @memcpy(app.active_opf_path_buf[0..opf_n], opf_path_raw[0..opf_n]);
    app.active_opf_path_len = @intCast(opf_n);
    const opf_path = app.active_opf_path_buf[0..opf_n];

    const opf_xml = sh.archive_storage.readEntryByName(read_hook, opf_path, comp_buf, work_all) catch return false;
    const summary = epub_mod.parseOpfMetadata(opf_xml) catch return false;
    if (summary.spine_count == 0) return false;
    epub_opf.populateOpfPkgSummary(&app.epub_pkg, summary);

    var ncx_href_buf: [epub_mod.max_href_len]u8 = @splat(0);
    var ncx_href_len: usize = 0;
    if (epub_opf.findNcxHrefInOpf(opf_xml)) |nh| {
        ncx_href_len = @min(nh.len, ncx_href_buf.len);
        @memcpy(ncx_href_buf[0..ncx_href_len], nh[0..ncx_href_len]);
    }

    const cfg = app.reflowConfig();
    const xhtml_work = work_all[opf_xml.len..];
    var chosen_spine: usize = 0;
    var chosen_len: usize = 0;

    if (saved) |rp| {
        if (rp.chapter_index < summary.spine_count) {
            if (tryExtractStreamSpine(app, sh.archive_storage, read_hook, opf_path, opf_xml, rp.chapter_index, xhtml_work, comp_buf, cfg)) |len| {
                chosen_spine = rp.chapter_index;
                chosen_len = len;
            }
        }
    }
    if (chosen_len == 0) {
        for (0..@min(summary.spine_count, 32)) |si| {
            const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, si) catch null) orelse continue;
            if (href.len == 0 or (summary.spine_count > 1 and epub_opf.isFrontMatterHref(href))) continue;
            if (tryExtractStreamSpine(app, sh.archive_storage, read_hook, opf_path, opf_xml, si, xhtml_work, comp_buf, cfg)) |len| {
                chosen_spine = si;
                chosen_len = len;
                if (summary.spine_count == 1 or app.epub_pages.total_lines >= 8) break;
            }
        }
    }
    if (chosen_len == 0) {
        chosen_len = tryExtractStreamSpine(app, sh.archive_storage, read_hook, opf_path, opf_xml, 0, xhtml_work, comp_buf, cfg) orelse return false;
        chosen_spine = 0;
    }

    if (opf_xml.len > 0 and chosen_len > 0) std.mem.copyForwards(u8, work_all[0..chosen_len], xhtml_work[0..chosen_len]);
    const chosen_xhtml = work_all[0..chosen_len];

    var ncx_xml: ?[]const u8 = null;
    if (ncx_href_len > 0 and chosen_len < work_all.len) {
        var ncx_path_buf: [160]u8 = undefined;
        if (zip_mod.resolveOpfHref(opf_path, ncx_href_buf[0..ncx_href_len], &ncx_path_buf)) |ncx_path| {
            ncx_xml = sh.archive_storage.readEntryByName(read_hook, ncx_path, comp_buf, work_all[chosen_len..]) catch null;
        }
    }

    const ch_pages: u32 = @max(@max(app.epub_pages.total_pages, @as(u32, @intCast(app.epub_pages.page_count))), 1);
    const total_chapters: u16 = @intCast(@min(summary.spine_count, std.math.maxInt(u16)));
    const resumed_same_ch = if (saved) |rp| (rp.chapter_index == chosen_spine) else false;
    const start_page: u32 = if (resumed_same_ch) @min(saved.?.page_index, ch_pages - 1) else 0;

    app.active_chapter_xhtml = chosen_xhtml;
    app.active_chapter_book_id = book_id;
    app.active_chapter_spine = @intCast(chosen_spine);
    app.active_archive_len = 0;
    app.active_stream_kind = .stream_epub;
    app.active_stream_zip = read_hook;
    app.loaded_page_index = start_page;

    if (app.ctrl.shelf.findBookMut(book_id)) |shelf_book| {
        if (summary.title().len > 0) shelf_book.setTitle(summary.title());
        if (summary.author().len > 0) shelf_book.setAuthor(summary.author());
        shelf_book.total_pages = @max(ch_pages * @max(@as(u32, total_chapters), 1), shelf_book.total_pages);
    }

    app.ctrl.clearStatusNotice();
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = .epub,
        .total_pages = ch_pages,
        .total_chapters = total_chapters,
        .rtl_override = if (summary.rtl_progression) true else null,
        .resume_pos = if (resumed_same_ch) saved else null,
    }, app.ctrl.settings);
    app.ctrl.engine.current_chapter = @intCast(chosen_spine);
    app.ctrl.engine.current_page = start_page;

    if (ncx_xml) |ncx| app.applyNcxToc(ncx, chosen_spine, true);
    if (app.ctrl.engine.toc_count == 0 and chosen_len < work_all.len) {
        var nav_href_buf: [epub_mod.max_href_len]u8 = undefined;
        if (epub_mod.epub_rich.findNavHrefInOpf(opf_xml, &nav_href_buf)) |nav_href| {
            var nav_path_buf: [160]u8 = undefined;
            if (zip_mod.resolveOpfHref(opf_path, nav_href, &nav_path_buf)) |nav_path| {
                if (sh.archive_storage.readEntryByName(read_hook, nav_path, comp_buf, work_all[chosen_len..])) |nav_xml| {
                    @import("book_loader.zig").applyNavXhtmlToc(app, nav_xml, chosen_spine, true);
                } else |_| {}
            }
        }
    }
    app.populatePageTextFromXhtml(chosen_xhtml, start_page, cfg);
    app.enterReadingView(book_id);
    return true;
}

fn stripHrefFragment(href: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, href, '#')) |hash| href[0..hash] else href;
}

/// On-demand chapter extraction for an already-opened streamed `.EPUB`.
pub noinline fn extractStreamSpineChapter(app: anytype, scratch_buf: []u8, spine_index: u16) bool {
    if (app.active_stream_kind != .stream_epub) return false;
    const sh = app.stream_book_hook orelse return false;
    const read_hook = app.active_stream_zip orelse return false;
    if (spine_index >= app.ctrl.engine.total_chapters or app.active_opf_path_len == 0) return false;
    if (scratch_buf.len < 4096) return false;

    const comp_buf = if (sh.comp_scratch.len >= 4096) sh.comp_scratch else scratch_buf[scratch_buf.len / 2 ..];
    const work_all = if (sh.comp_scratch.len >= 4096) scratch_buf else scratch_buf[0 .. scratch_buf.len / 2];

    const opf_path = app.active_opf_path_buf[0..app.active_opf_path_len];
    const opf_xml = sh.archive_storage.readEntryByName(read_hook, opf_path, comp_buf, work_all) catch return false;
    const href_raw = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_index) catch null) orelse return false;
    const href = stripHrefFragment(href_raw);
    if (href.len == 0) return false;
    var ch_path_buf: [160]u8 = undefined;
    const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return false;
    const xhtml = sh.archive_storage.readEntryByName(read_hook, ch_path, comp_buf, work_all) catch return false;

    const cfg = app.reflowConfig();
    epub_mod.indexChapterPagesInto(xhtml, spine_index, cfg, &app.epub_pages);
    const ch_pages: u32 = @max(@as(u32, @intCast(app.epub_pages.page_count)), 1);
    app.ctrl.engine.total_pages = ch_pages;
    app.ctrl.engine.current_page = @min(app.ctrl.engine.current_page, ch_pages - 1);
    if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| b.total_pages = ch_pages;
    app.active_chapter_xhtml = xhtml;
    app.active_chapter_spine = spine_index;
    app.ctrl.setChapterHeading("");
    app.populatePageTextFromXhtml(xhtml, app.ctrl.engine.current_page, cfg);
    app.loaded_page_index = app.ctrl.engine.current_page;
    app.ctrl.needs_redraw = true;
    return true;
}

/// Seamless forward/backward spine navigation for streamed (>2 MiB) `.EPUB` books.
/// Preserves current chapter/page intact when already at start or end of book.
pub noinline fn advanceStreamChapter(app: anytype, delta: i8) bool {
    if (!app.ctrl.engine.book_open or app.active_stream_kind != .stream_epub or delta == 0) return false;
    const hook = app.book_loader orelse return false;
    if (hook.scratch_buf.len < 4096) return false;

    const prev_chapter = app.ctrl.engine.current_chapter;
    const prev_page = app.ctrl.engine.current_page;
    var target: i32 = @as(i32, prev_chapter) + delta;
    while (target >= 0 and target < @as(i32, app.ctrl.engine.total_chapters)) : (target += delta) {
        const spine: u16 = @intCast(target);
        app.ctrl.engine.current_chapter = spine;
        app.ctrl.engine.current_page = if (delta > 0) 0 else std.math.maxInt(u32);
        if (extractStreamSpineChapter(app, hook.scratch_buf, spine)) {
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

fn tryExtractStreamSpine(
    app: anytype,
    arch: *const stream_zip.StreamZipArchive,
    read_hook: stream_zip.ReadAtHook,
    opf_path: []const u8,
    opf_xml: []const u8,
    spine_idx: usize,
    work_buf: []u8,
    comp_buf: []u8,
    cfg: epub_mod.ReflowConfig,
) ?usize {
    const href_raw = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_idx) catch null) orelse return null;
    const href = stripHrefFragment(href_raw);
    if (href.len == 0) return null;
    var ch_path_buf: [160]u8 = undefined;
    const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return null;
    const xhtml = arch.readEntryByName(read_hook, ch_path, comp_buf, work_buf) catch return null;
    epub_mod.indexChapterPagesInto(xhtml, @intCast(spine_idx), cfg, &app.epub_pages);
    return xhtml.len;
}

const library_mod = @import("library.zig");

/// Unified book open dispatcher supporting native `.RBOOK`, resident `.EPUB`/`.CBZ`/`.TXT`,
/// and automatic `stream_zip` fallback when `.EPUB`/`.CBZ` exceeds `scratch_buf`.
pub noinline fn openBookFromLibraryImpl(app: anytype, book_id: u32) bool {
    const book = app.ctrl.shelf.findBook(book_id) orelse return false;
    app.ctrl.clearStatusNotice();
    if (app.ctrl.sync.usb_msc.isLibraryWriteLocked()) return app.failLibraryOpen("Library locked by USB");
    if (book.path_len == 0) return app.failLibraryOpen("Book file path missing");

    var path_buf: [library_mod.max_path_len]u8 = undefined;
    const path_len = book.path_len;
    @memcpy(path_buf[0..path_len], book.path());
    const path = path_buf[0..path_len];
    const format = book.format;
    const saved = app.ctrl.findSavedPosition(book_id);

    app.active_chapter_xhtml = null;
    app.active_archive_len = 0;
    app.active_stream_kind = .none;
    app.active_stream_zip = null;

    if (format == .rbook) {
        if (!openRbookBook(app, book_id, path, saved)) return true;
        app.ctrl.recordSavedPosition(app.ctrl.engine.capturePosition(app.ctrl.now_ts));
        app.ctrl.engine.markProgressSaved();
        app.notifyStateChanged();
        return true;
    }

    const hook = app.book_loader orelse return app.failLibraryOpen("No book loader attached");
    if (hook.scratch_buf.len == 0) return app.failLibraryOpen("Book buffer unavailable");

    if (hook.load_book_fn(hook.ctx, path, hook.scratch_buf)) |n| {
        if (n == 0 or n > hook.scratch_buf.len) return app.failLibraryOpen("Book file is empty");
        const raw_bytes = hook.scratch_buf[0..n];
        switch (format) {
            .epub => {
                if (hook.scratch_buf.len - n < 4096 and app.stream_book_hook != null) {
                    if (!openStreamEpubBook(app, book_id, path, hook.scratch_buf, saved))
                        return app.failLibraryOpen("Invalid EPUB archive");
                } else {
                    if (hook.scratch_buf.len - n < 1024) return app.failLibraryOpen("Book buffer too small");
                    _ = app.openEpubArchiveInternal(book_id, raw_bytes, hook.scratch_buf[n..], saved, true) catch
                        return app.failLibraryOpen("Invalid EPUB archive");
                    app.active_archive_len = n;
                }
            },
            .txt => app.openTxtBuffer(book_id, raw_bytes, saved),
            .cbz, .manga => {
                if (!app.openCbzFromBytes(book_id, raw_bytes)) return app.failLibraryOpen("Invalid CBZ archive");
                app.active_archive_len = n;
            },
            .cbr => {
                const SliceCtx = struct {
                    bytes: []const u8,
                    fn readAt(raw: ?*anyopaque, off: u64, dst: []u8) usize {
                        const s: *const @This() = @ptrCast(@alignCast(raw.?));
                        if (off >= s.bytes.len) return 0;
                        const o: usize = @intCast(off);
                        const take = @min(dst.len, s.bytes.len - o);
                        @memcpy(dst[0..take], s.bytes[o .. o + take]);
                        return take;
                    }
                };
                var sctx = SliceCtx{ .bytes = raw_bytes };
                const rhook = stream_zip.ReadAtHook{ .ctx = &sctx, .file_size = raw_bytes.len, .read_at = SliceCtx.readAt };
                var cbr_arch: cbr_mod.StreamCbrArchive = undefined;
                cbr_mod.StreamCbrArchive.openInto(rhook, &cbr_arch) catch |e| {
                    return app.failLibraryOpen(cbr_mod.errorMessage(e));
                };
                if (cbr_arch.entry_count == 0) {
                    return app.failLibraryOpen(if (cbr_arch.hasCompressedOnlyEntries())
                        "Compressed RAR unsupported - convert to CBZ"
                    else
                        "Empty CBR archive");
                }
                app.cbz.reset();
                for (cbr_arch.entries[0..cbr_arch.entry_count]) |*ent| {
                    app.cbz.addPage(ent.name(), ent.data_offset, @intCast(@min(ent.packed_size, std.math.maxInt(u32))), 0, 0) catch break;
                }
                _ = app.openLoadedCbz(book_id) catch return app.failLibraryOpen("Invalid CBR archive");
                app.active_archive_len = n;
            },
            .pdf => {
                if (!app.openPdfFromBytes(book_id, raw_bytes, saved)) return app.failLibraryOpen("Invalid PDF document");
                app.active_archive_len = n;
            },
            .djvu => {
                if (!app.openDjvuFromBytes(book_id, raw_bytes, saved)) return app.failLibraryOpen("Invalid DjVu document");
                app.active_archive_len = n;
            },
            else => return app.failLibraryOpen("Unsupported book format"),
        }
    } else |err| {
        if (err == error.BufferTooSmall and app.stream_book_hook != null) {
            switch (format) {
                .epub => if (!openStreamEpubBook(app, book_id, path, hook.scratch_buf, saved))
                    return app.failLibraryOpen("Invalid EPUB archive"),
                .cbz, .manga => if (!openStreamCbzBook(app, book_id, path))
                    return app.failLibraryOpen("Invalid CBZ archive"),
                else => return app.failLibraryOpen("Book exceeds memory limit"),
            }
        } else {
            return app.failLibraryOpen(switch (err) {
                error.BufferTooSmall => "Book exceeds memory limit",
                error.NotFound => "Book file not found",
                error.NotMounted, error.CardNotPresent => "SD card not mounted",
                else => "Failed to read book",
            });
        }
    }

    app.ctrl.recordSavedPosition(app.ctrl.engine.capturePosition(app.ctrl.now_ts));
    app.ctrl.engine.markProgressSaved();
    app.notifyStateChanged();
    return true;
}

test "stream_book indexStreamCbz and readStreamCbzEntry decode stored PGM without loading whole archive" {
    const pgm = "P5\n4 4\n255\n" ++ "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80";
    var zip_buf: [512]u8 = @splat(0);
    var pos: usize = 0;
    const name = "001.pgm";
    const crc = std.hash.Crc32.hash(pgm);

    // Local file header
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u32, zip_buf[pos + 14 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 18 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 22 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 26 ..][0..2], name.len, .little);
    pos += 30;
    @memcpy(zip_buf[pos .. pos + name.len], name);
    pos += name.len;
    @memcpy(zip_buf[pos .. pos + pgm.len], pgm);
    pos += pgm.len;

    const cd_off: u32 = @intCast(pos);
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0201_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, zip_buf[pos + 6 ..][0..2], 20, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 20 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 24 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 28 ..][0..2], name.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 42 ..][0..4], 0, .little);
    pos += 46;
    @memcpy(zip_buf[pos .. pos + name.len], name);
    pos += name.len;

    const cd_sz: u32 = @as(u32, @intCast(pos)) - cd_off;
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, zip_buf[pos + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, zip_buf[pos + 12 ..][0..4], cd_sz, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], cd_off, .little);
    pos += 22;

    var src = stream_zip.SliceSource.init(zip_buf[0..pos]);
    var arch: stream_zip.StreamZipArchive = .{};
    var cbz = cbz_mod.CbzAdapter.init(true);
    try std.testing.expect(indexStreamCbz(&arch, src.hook(), &cbz));
    try std.testing.expectEqual(@as(usize, 1), cbz.page_count);

    var dst: [128]u8 = undefined;
    var comp: [128]u8 = undefined;
    const out = try readStreamCbzEntry(src.hook(), cbz.pages[0].archive_offset, cbz.pages[0].compressed_size, &dst, &comp);
    try std.testing.expectEqualSlices(u8, pgm, out);
}

test "ReaderApp streams >scratch CBZ via StreamBookSourceHook and renders native .RBOOK via RbookHostHook" {
    const app_mod = @import("app.zig");
    const pgm = "P5\n4 4\n255\n\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10\x10";
    var zip_buf: [512]u8 = @splat(0);
    var pos: usize = 0;
    const name = "001.pgm";
    const crc = std.hash.Crc32.hash(pgm);
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u32, zip_buf[pos + 14 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 18 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 22 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 26 ..][0..2], name.len, .little);
    pos += 30;
    @memcpy(zip_buf[pos .. pos + name.len], name);
    pos += name.len;
    @memcpy(zip_buf[pos .. pos + pgm.len], pgm);
    pos += pgm.len;
    const cd_off: u32 = @intCast(pos);
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0201_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, zip_buf[pos + 6 ..][0..2], 20, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 20 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 24 ..][0..4], pgm.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 28 ..][0..2], name.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 42 ..][0..4], 0, .little);
    pos += 46;
    @memcpy(zip_buf[pos .. pos + name.len], name);
    pos += name.len;
    const cd_sz: u32 = @as(u32, @intCast(pos)) - cd_off;
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, zip_buf[pos + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, zip_buf[pos + 12 ..][0..4], cd_sz, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], cd_off, .little);
    pos += 22;

    const TooBigLoader = struct {
        fn load(_: ?*anyopaque, _: []const u8, _: []u8) anyerror!usize {
            return error.BufferTooSmall;
        }
    };
    const StreamHost = struct {
        src: stream_zip.SliceSource,
        fn open(raw: ?*anyopaque, _: []const u8) anyerror!stream_zip.ReadAtHook {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.src.hook();
        }
    };
    var shost = StreamHost{ .src = stream_zip.SliceSource.init(zip_buf[0..pos]) };
    var arch: stream_zip.StreamZipArchive = .{};
    var tiny_scratch: [64]u8 = undefined;
    var comp_s: [256]u8 = undefined;
    var io_s: [256]u8 = undefined;
    var g8_s: [256]u8 = undefined;

    var app = app_mod.ReaderApp.create();
    app.attachBookLoader(.{ .ctx = null, .load_book_fn = TooBigLoader.load, .scratch_buf = &tiny_scratch });
    app.attachStreamBookHook(.{ .ctx = &shost, .open_fn = StreamHost.open, .archive_storage = &arch, .comp_scratch = &comp_s });
    app.attachCbzPageLoader(null, .{ .io_scratch = &io_s, .gray8_scratch = &g8_s });

    // Sync both giant.cbz and native.rbook into library.
    const n_books = app.syncLibraryFromSd(&.{
        .{ .name = "giant.cbz", .file_size_bytes = 3_000_000_000 },
        .{ .name = "native.rbook", .file_size_bytes = 12_345 },
    });
    try std.testing.expectEqual(@as(usize, 2), n_books);

    // Open giant.cbz -> load_book_fn returns BufferTooSmall -> seamlessly falls back to stream_zip!
    const cbz_id = app.ctrl.shelf.books[0].id;
    try std.testing.expect(app.openBookFromLibrary(cbz_id));
    try std.testing.expectEqual(ActiveStreamKind.stream_cbz, app.active_stream_kind);
    try std.testing.expectEqual(@as(usize, 1), app.cbz.page_count);

    // Open native.rbook -> uses RbookHostHook directly with O(1) RAM!
    const MockRbook = struct {
        opens: u32 = 0,
        renders: u32 = 0,
        fn open(raw: ?*anyopaque, _: []const u8) anyerror!RbookOpenInfo {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.opens += 1;
            var info = RbookOpenInfo{ .page_count = 5, .is_rtl = true, .toc_count = 1 };
            info.setTitle("Baked Manga");
            info.setAuthor("Studio");
            return info;
        }
        fn render(raw: ?*anyopaque, _: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.renders += 1;
            surf.fillRect(rect, ui_gfx.Color.black);
            return true;
        }
    };
    var mr = MockRbook{};
    app.attachRbookHook(.{ .ctx = &mr, .open_fn = MockRbook.open, .render_page_fn = MockRbook.render });
    const rb_id = app.ctrl.shelf.books[1].id;
    try std.testing.expect(app.openBookFromLibrary(rb_id));
    try std.testing.expectEqual(@as(u32, 1), mr.opens);
    try std.testing.expectEqual(ActiveStreamKind.rbook, app.active_stream_kind);
    try std.testing.expectEqual(@as(u32, 5), app.ctrl.engine.total_pages);
    try std.testing.expectEqualStrings("Baked Manga", app.ctrl.shelf.findBook(rb_id).?.title());
}

fn buildStoredZipArchive(entries: []const struct { name: []const u8, data: []const u8 }, out: []u8) usize {
    var pos: usize = 0;
    var offsets: [16]u32 = @splat(0);
    for (entries, 0..) |e, i| {
        offsets[i] = @intCast(pos);
        const crc = std.hash.Crc32.hash(e.data);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0403_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
        std.mem.writeInt(u32, out[pos + 14 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 18 ..][0..4], @intCast(e.data.len), .little);
        std.mem.writeInt(u32, out[pos + 22 ..][0..4], @intCast(e.data.len), .little);
        std.mem.writeInt(u16, out[pos + 26 ..][0..2], @intCast(e.name.len), .little);
        pos += 30;
        @memcpy(out[pos .. pos + e.name.len], e.name);
        pos += e.name.len;
        @memcpy(out[pos .. pos + e.data.len], e.data);
        pos += e.data.len;
    }
    const cd_off: u32 = @intCast(pos);
    for (entries, 0..) |e, i| {
        const crc = std.hash.Crc32.hash(e.data);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0201_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
        std.mem.writeInt(u32, out[pos + 16 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 20 ..][0..4], @intCast(e.data.len), .little);
        std.mem.writeInt(u32, out[pos + 24 ..][0..4], @intCast(e.data.len), .little);
        std.mem.writeInt(u16, out[pos + 28 ..][0..2], @intCast(e.name.len), .little);
        std.mem.writeInt(u32, out[pos + 42 ..][0..4], offsets[i], .little);
        pos += 46;
        @memcpy(out[pos .. pos + e.name.len], e.name);
        pos += e.name.len;
    }
    const cd_sz: u32 = @as(u32, @intCast(pos)) - cd_off;
    std.mem.writeInt(u32, out[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], @intCast(entries.len), .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], @intCast(entries.len), .little);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], cd_sz, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], cd_off, .little);
    pos += 22;
    return pos;
}

test "streamed >2 MiB EPUB advances seamlessly across chapters and preserves state at boundaries" {
    const app_mod = @import("app.zig");
    const book_loader_mod = @import("book_loader.zig");
    const container_xml =
        \\<?xml version="1.0"?>
        \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        \\  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        \\</container>
    ;
    const opf_xml =
        \\<?xml version="1.0"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
        \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title>Streamed Odyssey</dc:title>
        \\    <dc:creator>Homer</dc:creator>
        \\  </metadata>
        \\  <manifest>
        \\    <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
        \\    <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
        \\    <item id="c3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
        \\  </manifest>
        \\  <spine>
        \\    <itemref idref="c1"/>
        \\    <itemref idref="c2"/>
        \\    <itemref idref="c3"/>
        \\  </spine>
        \\</package>
    ;
    const ch1 = "<html><body><h1>Chapter One</h1><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p><p>First chapter prose line for streaming chapter turn verification.</p></body></html>";
    const ch2 = "<html><body><h1>Chapter Two</h1><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p><p>Second chapter prose line proving user is never trapped on chapter one.</p></body></html>";
    const ch3 = "<html><body><h1>Chapter Three</h1><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p><p>Final chapter prose line proving end-of-book rollback safety.</p></body></html>";

    var zip_buf: [8192]u8 = @splat(0);
    const zlen = buildStoredZipArchive(&.{
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "OEBPS/content.opf", .data = opf_xml },
        .{ .name = "OEBPS/ch1.xhtml", .data = ch1 },
        .{ .name = "OEBPS/ch2.xhtml", .data = ch2 },
        .{ .name = "OEBPS/ch3.xhtml", .data = ch3 },
    }, &zip_buf);

    const TooBigLoader = struct {
        fn load(_: ?*anyopaque, _: []const u8, _: []u8) anyerror!usize {
            return error.BufferTooSmall;
        }
    };
    const StreamHost = struct {
        src: stream_zip.SliceSource,
        fn open(raw: ?*anyopaque, _: []const u8) anyerror!stream_zip.ReadAtHook {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.src.hook();
        }
    };
    var shost = StreamHost{ .src = stream_zip.SliceSource.init(zip_buf[0..zlen]) };
    var arch: stream_zip.StreamZipArchive = .{};
    var scratch: [16 * 1024]u8 = @splat(0);

    var app = app_mod.ReaderApp.create();
    app.attachBookLoader(.{ .ctx = null, .load_book_fn = TooBigLoader.load, .scratch_buf = &scratch });
    app.attachStreamBookHook(.{ .ctx = &shost, .open_fn = StreamHost.open, .archive_storage = &arch, .comp_scratch = &.{} });

    const n_books = app.syncLibraryFromSd(&.{.{ .name = "odyssey.epub", .file_size_bytes = 4 * 1024 * 1024 }});
    try std.testing.expectEqual(@as(usize, 1), n_books);
    // Streaming ZIP central directory metadata probe populated title/author without whole-EPUB slurp!
    try std.testing.expectEqualStrings("Streamed Odyssey", app.ctrl.shelf.books[0].title());
    try std.testing.expectEqualStrings("Homer", app.ctrl.shelf.books[0].author());

    const bid = app.ctrl.shelf.books[0].id;
    try std.testing.expect(app.openBookFromLibrary(bid));
    try std.testing.expectEqual(ActiveStreamKind.stream_epub, app.active_stream_kind);
    try std.testing.expectEqual(@as(usize, 0), app.active_archive_len);
    try std.testing.expectEqual(@as(u16, 0), app.ctrl.engine.current_chapter);
    try std.testing.expectEqual(@as(u16, 3), app.ctrl.engine.total_chapters);

    // Advance from Chapter 1 -> Chapter 2 -> Chapter 3 via unified advanceChapterIfResident.
    try std.testing.expect(book_loader_mod.advanceChapterIfResident(&app, 1));
    try std.testing.expectEqual(@as(u16, 1), app.ctrl.engine.current_chapter);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    try std.testing.expectEqualStrings("Chapter Two", app.ctrl.chapterHeading());

    try std.testing.expect(book_loader_mod.advanceChapterIfResident(&app, 1));
    try std.testing.expectEqual(@as(u16, 2), app.ctrl.engine.current_chapter);
    try std.testing.expectEqualStrings("Chapter Three", app.ctrl.chapterHeading());

    // Advancing past final chapter returns false and does NOT corrupt chapter or page!
    try std.testing.expect(!book_loader_mod.advanceChapterIfResident(&app, 1));
    try std.testing.expectEqual(@as(u16, 2), app.ctrl.engine.current_chapter);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);

    // Turning backward returns to Chapter 2 and then Chapter 1 cleanly.
    try std.testing.expect(book_loader_mod.advanceChapterIfResident(&app, -1));
    try std.testing.expectEqual(@as(u16, 1), app.ctrl.engine.current_chapter);
    try std.testing.expect(book_loader_mod.advanceChapterIfResident(&app, -1));
    try std.testing.expectEqual(@as(u16, 0), app.ctrl.engine.current_chapter);
    try std.testing.expect(!book_loader_mod.advanceChapterIfResident(&app, -1));
    try std.testing.expectEqual(@as(u16, 0), app.ctrl.engine.current_chapter);
}
