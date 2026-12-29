//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party E-Reader `fw_os.App` implementation (`ReaderApp`).
//! Connects `ReaderController` (library, reader, annotations, offline Ethos-U55
//! translate overlay, OPDS/LAN/KOSync/USB-MSC sync, settings) and `render.zig`
//! cleanly to `libs/os/fw_os/` with zero heap allocation in steady-state tick.

const std = @import("std");
const os = @import("fw_os");
const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const layout_mod = @import("layout.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const render_mod = @import("render.zig");
const sheets_mod = @import("render_sheets.zig");
const translate_mod = @import("translate_overlay.zig");
const epub_mod = @import("epub_adapter.zig");
const cbz_mod = @import("cbz_adapter.zig");
const sync_proto_mod = @import("sync_protocol.zig");
const zip_mod = @import("zip_reader.zig");
const search_mod = @import("search.zig");
const dict_mod = @import("dict_popup.zig");
const catalog_mod = @import("catalog_scanner.zig");
const stats_mod = @import("stats.zig");
const export_mod = @import("export_notes.zig");
const cbz_pages_mod = @import("cbz_pages.zig");
const stream_zip_mod = @import("stream_zip.zig");
const stream_book_mod = @import("stream_book.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const SdBookEntry = library_mod.SdBookEntry;
pub const Screen = controller_mod.Screen;
pub const RefreshHint = reader_mod.RefreshHint;
pub const ThemeMode = render_mod.ThemeMode;
pub const RenderStats = render_mod.RenderStats;
pub const OpfPackage = epub_mod.OpfPackage;
pub const ChapterPageIndex = epub_mod.ChapterPageIndex;
pub const CbzAdapter = cbz_mod.CbzAdapter;
pub const LanDropReceiver = sync_proto_mod.LanDropReceiver;
pub const ZipArchive = zip_mod.ZipArchive;
pub const InBookSearch = search_mod.InBookSearch;
pub const DictPopup = dict_mod.DictPopup;
pub const BookCatalogEntry = catalog_mod.BookCatalogEntry;
pub const ReadingStats = stats_mod.ReadingStats;
pub const ImportReport = export_mod.ImportReport;

pub const app_descriptor = os.AppDescriptor{
    .id = "reader",
    .title = "E-Reader",
    .icon = .reader,
    .kind = .first_party,
    .memory_budget_kb = 512,
    .keep_alive_background = false,
};

/// Zero-heap host callback for loading book bytes from microSD into caller-owned SDRAM scratch.
pub const BookLoaderHook = struct {
    ctx: ?*anyopaque = null,
    load_book_fn: *const fn (?*anyopaque, []const u8, []u8) anyerror!usize,
    scratch_buf: []u8,
};

/// Zero-heap host callback invoked whenever active book, chapter, page, or bookmark state changes.
pub const StateChangedHook = struct {
    ctx: ?*anyopaque = null,
    on_state_changed_fn: *const fn (?*anyopaque, *const ReaderApp) void,
};

pub const ReaderApp = struct {
    ctrl: ReaderController = ReaderController.init(),
    epub_pkg: ?OpfPackage = null,
    epub_pages: ChapterPageIndex = .{},
    active_chapter_xhtml: ?[]const u8 = null,
    active_chapter_book_id: u32 = 0,
    active_chapter_spine: u16 = 0,
    active_archive_len: usize = 0,
    active_opf_path_buf: [96]u8 = @splat(0),
    active_opf_path_len: u8 = 0,
    loaded_page_index: u32 = 0,
    cbz: CbzAdapter = CbzAdapter.init(true),
    lan_rx: LanDropReceiver = LanDropReceiver.init(0, null),
    book_search: InBookSearch = InBookSearch.init(),
    dict_popup: DictPopup = DictPopup.init(null),
    stats: ReadingStats = ReadingStats.init(),
    book_loader: ?BookLoaderHook = null,
    stream_book_hook: ?stream_book_mod.StreamBookSourceHook = null,
    rbook_hook: ?stream_book_mod.RbookHostHook = null,
    active_stream_kind: stream_book_mod.ActiveStreamKind = .none,
    active_stream_zip: ?stream_zip_mod.ReadAtHook = null,
    state_changed_hook: ?StateChangedHook = null,
    vocab_ctx: ?*anyopaque = null,
    on_vocab_save: ?*const fn (?*anyopaque, *const dict_mod.DictPopup, []const u8, u64) void = null,
    cbz_pages: cbz_pages_mod.CbzPageRenderer = .{},
    initialized: bool = false,
    frame_count: u32 = 0,
    last_render_stats: RenderStats = .{},
    last_tap_ms: u64 = 0,
    last_tap_x: u16 = 0,
    last_tap_y: u16 = 0,
    last_tap_screen: Screen = .library,
    last_tap_prev_page: u32 = 0,
    last_tap_prev_chapter: u16 = 0,
    last_tap_prev_hud: bool = false,
    last_tap_mutated_reading: bool = false,

    pub fn create() ReaderApp {
        return .{};
    }

    pub fn asApp(self: *ReaderApp) os.App {
        return os.App.from(ReaderApp, self, app_descriptor);
    }

    pub fn attachBookLoader(self: *ReaderApp, hook: ?BookLoaderHook) void {
        self.book_loader = hook;
        if (hook == null) {
            self.active_archive_len = 0;
            self.active_chapter_xhtml = null;
        }
    }

    pub fn attachStateChangedHook(self: *ReaderApp, hook: ?StateChangedHook) void {
        self.state_changed_hook = hook;
    }
    pub fn attachStreamBookHook(self: *ReaderApp, hook: ?stream_book_mod.StreamBookSourceHook) void {
        self.stream_book_hook = hook;
    }
    pub fn attachRbookHook(self: *ReaderApp, hook: ?stream_book_mod.RbookHostHook) void {
        self.rbook_hook = hook;
    }

    /// Binds the long-press dictionary popup to e.g. `SdDict.asDictBackend()` (null = built-in lexicon only).
    pub fn attachDictBackend(self: *ReaderApp, backend: ?dict_mod.DictBackend) void {
        self.dict_popup.setBackend(backend);
    }

    /// Binds the manga translate overlay to e.g. `TranslateBridge.asNpuBackend()` (null = honest fallback).
    pub fn attachTranslateBackend(self: *ReaderApp, backend: ?translate_mod.NpuBackend) void {
        self.ctrl.translate.setBackend(backend);
    }

    /// Binds CBZ page decode: `loader` streams entries from SD (null = resident `BookLoaderHook` archive);
    /// `bufs` is caller-owned SDRAM decode scratch (null disables image rendering).
    pub fn attachCbzPageLoader(self: *ReaderApp, loader: ?cbz_pages_mod.CbzPageLoaderHook, bufs: ?cbz_pages_mod.CbzRenderBuffers) void {
        self.cbz_pages.loader = loader;
        self.cbz_pages.bufs = bufs;
        self.ctrl.needs_redraw = true;
    }

    /// Global `ui_gfx` TrueType fallback font attach (call as `ReaderApp.attachFallbackFont(&font)`).
    pub const attachFallbackFont = ui_gfx.attachFallbackFont;

    fn readStreamedCbzPage(ctx: ?*anyopaque, entry_offset: u64, compressed_size: u32, dst: []u8) @import("cbz_decoder.zig").DecodeError![]const u8 {
        const self: *ReaderApp = @ptrCast(@alignCast(ctx orelse return error.IoFailed));
        const rh = self.active_stream_zip orelse return error.IoFailed;
        const comp: []u8 = if (self.stream_book_hook) |sh| sh.comp_scratch else &.{};
        return stream_book_mod.readStreamCbzEntry(rh, entry_offset, compressed_size, dst, comp);
    }
    fn drawCbzPage(ctx: *anyopaque, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
        const self: *ReaderApp = @ptrCast(@alignCast(ctx));
        const fmt = self.ctrl.engine.format;
        if (fmt == .rbook) {
            const rh = self.rbook_hook orelse return false;
            return rh.render_page_fn(rh.ctx, self.ctrl.engine.current_page, surf, rect);
        }
        if (self.cbz.page_count == 0 or !(fmt == .cbz or fmt == .manga)) return false;
        if (self.active_stream_kind == .stream_cbz and self.active_stream_zip != null) {
            const prev_loader = self.cbz_pages.loader;
            self.cbz_pages.loader = .{ .ctx = self, .read_entry = readStreamedCbzPage };
            defer self.cbz_pages.loader = prev_loader;
            return self.cbz_pages.renderSpread(&self.cbz, self.ctrl.engine.current_page, surf, rect);
        }
        const res: []const u8 = if (self.book_loader) |h| h.scratch_buf[0..@min(self.active_archive_len, h.scratch_buf.len)] else &.{};
        self.cbz_pages.resident_archive = res;
        return self.cbz_pages.renderSpread(&self.cbz, self.ctrl.engine.current_page, surf, rect);
    }

    /// Populates the Library shelf from SD `/BOOKS` entries (`.epub`, `.cbz`, `.txt`),
    /// preserving honest empty state when zero supported books exist and re-applying saved progress.
    pub fn syncLibraryFromSd(self: *ReaderApp, entries: []const SdBookEntry) usize {
        const count = self.ctrl.shelf.syncFromSd(entries);
        self.probeLibraryEpubMetadata();
        for (self.ctrl.saved_positions[0..self.ctrl.saved_position_count]) |pos| {
            if (self.ctrl.shelf.findBookMut(pos.book_id)) |book| {
                book.current_page = pos.page_index;
                book.progress_permille = pos.progress_permille;
                book.last_opened_ts = pos.timestamp_s;
            }
        }
        self.ctrl.clearStatusNotice();
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return count;
    }

    noinline fn probeLibraryEpubMetadata(self: *ReaderApp) void {
        if (self.ctrl.engine.book_open) return;
        const hook = self.book_loader orelse return;
        if (hook.scratch_buf.len < 2048) return;
        for (self.ctrl.shelf.books[0..self.ctrl.shelf.book_count]) |*book| {
            if (book.format != .epub or book.path_len == 0) continue;
            const n = hook.load_book_fn(hook.ctx, book.path(), hook.scratch_buf) catch continue;
            if (n == 0 or n >= hook.scratch_buf.len or hook.scratch_buf.len - n < 512) continue;
            if (catalog_mod.probeEpubOpfMeta(hook.scratch_buf[0..n], hook.scratch_buf[n..])) |sum| {
                self.ctrl.shelf.updateBookMetadata(book.id, sum.title(), sum.author());
            }
        }
    }

    /// Returns the SD path of the currently open book, or `null` if none is open.
    pub fn activeBookPath(self: *const ReaderApp) ?[]const u8 {
        if (!self.ctrl.engine.book_open) return null;
        const book = self.ctrl.shelf.findBook(self.ctrl.engine.book_id) orelse return null;
        if (book.path_len == 0) return null;
        return book.path();
    }

    /// Seeds a persisted reading position (e.g. from `/STATE/READER.BIN` on boot).
    pub fn restoreSavedPosition(self: *ReaderApp, book_id: u32, chapter_index: u16, page_index: u32, timestamp_s: u64) void {
        if (book_id == 0) return;
        const total: u32 = if (self.ctrl.shelf.findBook(book_id)) |b| @max(b.total_pages, page_index +| 1) else page_index +| 1;
        const pm: u16 = if (total <= 1) 1000 else @intCast(@min(((@as(u64, page_index) + 1) * 1000) / @as(u64, total), 1000));
        self.ctrl.recordSavedPosition(.{ .book_id = book_id, .chapter_index = chapter_index, .page_index = page_index, .progress_permille = pm, .timestamp_s = timestamp_s });
    }

    pub fn notifyStateChanged(self: *const ReaderApp) void {
        if (self.state_changed_hook) |hook| hook.on_state_changed_fn(hook.ctx, self);
    }

    pub fn enterReadingView(self: *ReaderApp, book_id: u32) void {
        self.stats.beginSession(book_id, self.ctrl.now_ts);
        self.ctrl.screen = .reading;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
    }

    pub fn reflowConfig(self: *const ReaderApp) epub_mod.ReflowConfig {
        return epub_mod.ReflowConfig.fromSettings(self.ctrl.settings, self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h);
    }

    pub fn loadEpubChapter(self: *ReaderApp, book_id: u32, opf_xml: []const u8, ncx_xml: ?[]const u8, chapter_xhtml: []const u8, spine_index: u16) epub_mod.EpubError!usize {
        self.epub_pkg = .{};
        try epub_mod.parseOpfInto(opf_xml, &self.epub_pkg.?);
        const pkg = &self.epub_pkg.?;
        const cfg = self.reflowConfig();
        self.epub_pages = epub_mod.indexChapterPages(chapter_xhtml, spine_index, cfg);
        const pages_u32: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);

        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .epub,
            .total_pages = pages_u32,
            .total_chapters = @intCast(@min(pkg.spine_count, std.math.maxInt(u16))),
            .rtl_override = if (pkg.rtl_progression) true else null,
        }, self.ctrl.settings);
        self.ctrl.engine.current_chapter = spine_index;
        self.active_chapter_xhtml = chapter_xhtml;
        self.active_chapter_book_id = book_id;
        self.active_chapter_spine = spine_index;
        self.loaded_page_index = 0;
        if (ncx_xml) |ncx| self.applyNcxToc(ncx, spine_index, false);
        self.populatePageTextFromXhtml(chapter_xhtml, 0, cfg);
        self.enterReadingView(book_id);
        return self.epub_pages.page_count;
    }

    /// Natural-sorts loaded CBZ pages and opens the reader engine aligned to spread count.
    pub fn openLoadedCbz(self: *ReaderApp, book_id: u32) cbz_mod.CbzError!usize {
        if (self.cbz.page_count == 0) return error.EmptyArchive;
        self.cbz.sortNatural();
        const spreads = @max(self.cbz.spreadCount(), 1);
        self.active_chapter_xhtml = null;
        self.active_chapter_book_id = book_id;
        self.ctrl.clearPageText();
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = if (self.cbz.rtl) .manga else .cbz,
            .total_pages = @intCast(spreads),
            .rtl_override = self.cbz.rtl,
        }, self.ctrl.settings);
        self.loaded_page_index = 0;
        self.enterReadingView(book_id);
        return spreads;
    }

    /// Decodes a remote KOSync JSON payload and reconciles it through `ReaderController`.
    pub fn ingestKosyncJson(self: *ReaderApp, book_id: u32, remote_json: []const u8) sync_proto_mod.ProtocolError!@import("sync.zig").SyncAction {
        const decoded = try sync_proto_mod.decodeKosyncJson(remote_json);
        return self.ctrl.applyRemoteKosync(decoded.toSnapshot(book_id));
    }

    pub fn openEpubArchive(self: *ReaderApp, book_id: u32, archive_bytes: []const u8, scratch_buf: []u8) (zip_mod.ZipError || epub_mod.EpubError)!usize {
        return self.openEpubArchiveInternal(book_id, archive_bytes, scratch_buf, null, true);
    }

    const ExtractedEpub = struct { summary: epub_mod.OpfSummary, chosen_spine: usize, chosen_xhtml: []const u8, ncx_xml: ?[]const u8 };

    noinline fn tryExtractSpine(self: *ReaderApp, archive_bytes: []const u8, opf_path: []const u8, opf_xml: []const u8, spine_idx: usize, work_buf: []u8, cfg: epub_mod.ReflowConfig) ?usize {
        const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_idx) catch null) orelse return null;
        if (href.len == 0) return null;
        var ch_path_buf: [160]u8 = undefined;
        const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return null;
        const xhtml = zip_mod.readEntryDirect(archive_bytes, ch_path, work_buf) catch return null;
        epub_mod.indexChapterPagesInto(xhtml, @intCast(spine_idx), cfg, &self.epub_pages);
        return xhtml.len;
    }

    noinline fn extractEpubEntries(self: *ReaderApp, archive_bytes: []const u8, scratch_buf: []u8, cfg: epub_mod.ReflowConfig, preferred_spine: ?u16) (zip_mod.ZipError || epub_mod.EpubError)!ExtractedEpub {
        var cont_buf: [1024]u8 = undefined;
        const cont_xml = try zip_mod.readEntryDirect(archive_bytes, "META-INF/container.xml", &cont_buf);
        const opf_path = zip_mod.extractContainerRootfile(cont_xml) orelse return error.InvalidOpf;
        const opf_n = @min(opf_path.len, self.active_opf_path_buf.len);
        @memcpy(self.active_opf_path_buf[0..opf_n], opf_path[0..opf_n]);
        self.active_opf_path_len = @intCast(opf_n);

        const opf_xml = try zip_mod.readEntryDirect(archive_bytes, opf_path, scratch_buf);
        const summary = try epub_mod.parseOpfMetadata(opf_xml);
        if (summary.spine_count == 0) return error.InvalidOpf;
        @import("epub_opf.zig").populateOpfPkgSummary(&self.epub_pkg, summary);

        var ncx_href_buf: [epub_mod.max_href_len]u8 = @splat(0);
        var ncx_href_len: usize = 0;
        if (@import("epub_opf.zig").findNcxHrefInOpf(opf_xml)) |nh| {
            ncx_href_len = @min(nh.len, ncx_href_buf.len);
            @memcpy(ncx_href_buf[0..ncx_href_len], nh[0..ncx_href_len]);
        }

        const work_buf = scratch_buf[opf_xml.len..];
        var chosen_spine: usize = 0;
        var chosen_len: usize = 0;
        if (preferred_spine) |pref| {
            if (pref < summary.spine_count) {
                if (self.tryExtractSpine(archive_bytes, opf_path, opf_xml, pref, work_buf, cfg)) |len| {
                    chosen_spine = pref;
                    chosen_len = len;
                }
            }
        }
        if (chosen_len == 0) {
            for (0..@min(summary.spine_count, 32)) |si| {
                const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, si) catch null) orelse continue;
                if (href.len == 0 or (summary.spine_count > 1 and @import("epub_opf.zig").isFrontMatterHref(href))) continue;
                if (self.tryExtractSpine(archive_bytes, opf_path, opf_xml, si, work_buf, cfg)) |len| {
                    chosen_spine = si;
                    chosen_len = len;
                    if (summary.spine_count == 1 or self.epub_pages.total_lines >= 8) break;
                }
            }
        }
        if (chosen_len == 0) {
            chosen_len = self.tryExtractSpine(archive_bytes, opf_path, opf_xml, 0, work_buf, cfg) orelse return error.InvalidOpf;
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
        return .{ .summary = summary, .chosen_spine = chosen_spine, .chosen_xhtml = chosen_xhtml, .ncx_xml = ncx_xml };
    }

    pub noinline fn applyNcxToc(self: *ReaderApp, ncx_xml: []const u8, chosen_spine: usize, set_heading: bool) void {
        var nav_pts: [24]epub_mod.TocNavPoint = undefined;
        const n = epub_mod.parseNcx(ncx_xml, &nav_pts) catch 0;
        const pkg_opt = if (self.epub_pkg) |*p| (if (p.manifest_count > 0) p else null) else null;
        for (0..n) |i| {
            const pt = nav_pts[i];
            const ch_idx: u16 = if (pkg_opt) |pkg|
                (if (pkg.findSpineByHref(pt.src())) |si| @intCast(si) else @intCast(i))
            else
                @intCast(i);
            self.ctrl.engine.addTocEntry(pt.label(), ch_idx, 0, pt.depth) catch break;
            if (set_heading and ch_idx == chosen_spine) self.ctrl.setChapterHeading(pt.label());
        }
    }

    pub noinline fn openEpubArchiveInternal(
        self: *ReaderApp,
        book_id: u32,
        archive_bytes: []const u8,
        scratch_buf: []u8,
        resume_pos: ?controller_mod.SavedPosition,
        bind_xhtml: bool,
    ) (zip_mod.ZipError || epub_mod.EpubError)!usize {
        const cfg = self.reflowConfig();
        const pref_spine: ?u16 = if (resume_pos) |rp| rp.chapter_index else null;
        const ext = try self.extractEpubEntries(archive_bytes, scratch_buf, cfg, pref_spine);
        const sum = ext.summary;

        const ch_pages: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);
        const total_chapters: u16 = @intCast(@min(sum.spine_count, std.math.maxInt(u16)));
        const resumed_same_ch = if (resume_pos) |rp| (rp.chapter_index == ext.chosen_spine) else false;
        const start_page: u32 = if (resumed_same_ch) @min(resume_pos.?.page_index, ch_pages - 1) else 0;

        self.active_chapter_xhtml = if (bind_xhtml) ext.chosen_xhtml else null;
        self.active_chapter_book_id = book_id;
        self.active_chapter_spine = @intCast(ext.chosen_spine);
        self.loaded_page_index = start_page;

        if (self.ctrl.shelf.findBookMut(book_id)) |shelf_book| {
            if (sum.title().len > 0) shelf_book.setTitle(sum.title());
            if (sum.author().len > 0) shelf_book.setAuthor(sum.author());
            shelf_book.total_pages = ch_pages;
        }

        self.ctrl.clearStatusNotice();
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .epub,
            .total_pages = ch_pages,
            .total_chapters = total_chapters,
            .rtl_override = if (sum.rtl_progression) true else null,
            .resume_pos = if (resumed_same_ch) resume_pos else null,
        }, self.ctrl.settings);
        self.ctrl.engine.current_chapter = @intCast(ext.chosen_spine);
        self.ctrl.engine.current_page = start_page;

        if (ext.ncx_xml) |ncx| self.applyNcxToc(ncx, ext.chosen_spine, true);
        self.populatePageTextFromXhtml(ext.chosen_xhtml, start_page, cfg);
        self.enterReadingView(book_id);
        return self.epub_pages.page_count;
    }

    noinline fn extractSpineChapterFromArchive(self: *ReaderApp, archive_bytes: []const u8, extract_buf: []u8, spine_index: u16) bool {
        if (spine_index >= self.ctrl.engine.total_chapters or self.active_opf_path_len == 0) return false;
        const opf_path = self.active_opf_path_buf[0..self.active_opf_path_len];
        const opf_xml = zip_mod.readEntryDirect(archive_bytes, opf_path, extract_buf) catch return false;
        const href = (epub_mod.resolveSpineHrefInOpf(opf_xml, spine_index) catch null) orelse return false;
        if (href.len == 0) return false;
        var ch_path_buf: [160]u8 = undefined;
        const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return false;
        const xhtml = zip_mod.readEntryDirect(archive_bytes, ch_path, extract_buf) catch return false;
        const cfg = self.reflowConfig();
        epub_mod.indexChapterPagesInto(xhtml, spine_index, cfg, &self.epub_pages);
        const ch_pages: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);
        self.ctrl.engine.total_pages = ch_pages;
        self.ctrl.engine.current_page = @min(self.ctrl.engine.current_page, ch_pages - 1);
        self.active_chapter_xhtml = xhtml;
        self.active_chapter_spine = spine_index;
        self.populatePageTextFromXhtml(xhtml, self.ctrl.engine.current_page, cfg);
        self.loaded_page_index = self.ctrl.engine.current_page;
        self.ctrl.needs_redraw = true;
        return true;
    }

    pub noinline fn openTxtBuffer(self: *ReaderApp, book_id: u32, txt_bytes: []const u8, resume_pos: ?controller_mod.SavedPosition) void {
        const cfg = self.reflowConfig();
        self.epub_pkg = null;
        epub_mod.indexChapterPagesInto(txt_bytes, 0, cfg, &self.epub_pages);
        const pages_u32: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);
        const start_page: u32 = if (resume_pos) |rp| @min(rp.page_index, pages_u32 - 1) else 0;
        if (self.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = pages_u32;
        self.ctrl.clearStatusNotice();
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .txt,
            .total_pages = pages_u32,
            .total_chapters = 1,
            .resume_pos = resume_pos,
        }, self.ctrl.settings);
        self.ctrl.engine.current_page = start_page;
        self.bindChapterXhtml(book_id, 0, txt_bytes);
        self.loaded_page_index = start_page;
        self.populatePageTextFromXhtml(txt_bytes, start_page, cfg);
        self.enterReadingView(book_id);
    }

    pub noinline fn openCbzFromBytes(self: *ReaderApp, book_id: u32, archive_bytes: []const u8) bool {
        if (!cbz_pages_mod.indexCbzArchive(&self.cbz, archive_bytes)) return false;
        const spreads = self.openLoadedCbz(book_id) catch return false;
        if (self.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = @intCast(@max(spreads, 1));
        return true;
    }

    /// Loads a book tapped in Library via `BookLoaderHook`, parses/binds active prose,
    /// enters Reading view, and notifies `on_state_changed_fn`. Fails cleanly with an
    /// honest status notice if no loader is attached or loading fails.
    pub noinline fn openBookFromLibrary(self: *ReaderApp, book_id: u32) bool {
        return stream_book_mod.openBookFromLibraryImpl(self, book_id);
    }

    pub fn failLibraryOpen(self: *ReaderApp, msg: []const u8) bool {
        self.ctrl.setStatusNotice(msg);
        self.ctrl.screen = .library;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .du_fast;
        return true;
    }

    /// Binds a caller-owned chapter XHTML slice so page turns live-extract new page prose.
    pub fn bindChapterXhtml(self: *ReaderApp, book_id: u32, spine_index: u16, chapter_xhtml: ?[]const u8) void {
        self.active_chapter_xhtml = chapter_xhtml;
        self.active_chapter_book_id = book_id;
        self.active_chapter_spine = spine_index;
    }

    /// Re-indexes and re-extracts the active chapter when typography or layout settings change,
    /// preserving the reader's current byte position across page-count changes.
    pub noinline fn reflowActiveChapter(self: *ReaderApp) void {
        const xhtml = self.active_chapter_xhtml orelse return;
        if (!self.ctrl.engine.book_open or self.active_chapter_book_id != self.ctrl.engine.book_id) return;
        const cur_byte: u32 = if (self.epub_pages.page_count > 0)
            self.epub_pages.pages[@min(self.ctrl.engine.current_page, self.epub_pages.page_count - 1)].start_byte
        else
            0;
        const cfg = self.reflowConfig();
        epub_mod.indexChapterPagesInto(xhtml, self.active_chapter_spine, cfg, &self.epub_pages);
        const ch_pages: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);
        self.ctrl.engine.total_pages = ch_pages;
        if (self.ctrl.shelf.findBookMut(self.ctrl.engine.book_id)) |b| b.total_pages = ch_pages;
        const mapped: u32 = @min(self.epub_pages.pageForByteOffset(cur_byte), ch_pages - 1);
        self.ctrl.engine.current_page = mapped;
        self.populatePageTextFromXhtml(xhtml, mapped, cfg);
        self.loaded_page_index = mapped;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
    }

    /// Re-extracts `ctrl.page_lines` for `ctrl.engine.current_page` from `chapter_xhtml`.
    pub fn refreshCurrentPageFromXhtml(self: *ReaderApp, chapter_xhtml: []const u8) void {
        self.populatePageTextFromXhtml(chapter_xhtml, self.ctrl.engine.current_page, self.reflowConfig());
        self.loaded_page_index = self.ctrl.engine.current_page;
        self.ctrl.needs_redraw = true;
    }

    pub noinline fn populatePageTextFromXhtml(self: *ReaderApp, xhtml: []const u8, page_index: u32, cfg: epub_mod.ReflowConfig) void {
        self.ctrl.clearPageText();
        if (self.epub_pages.page_count == 0 or page_index >= self.epub_pages.page_count) return;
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
        var sk = Sink{ .ctrl = &self.ctrl };
        _ = epub_mod.extractPageLinesWithSink(xhtml, &self.epub_pages, page_index, cfg, controller_mod.max_page_text_lines, .{ .ctx = &sk, .emit_fn = Sink.onLine }) catch 0;
    }

    pub fn searchActiveChapter(self: *ReaderApp, query: []const u8, options: search_mod.SearchOptions, chapter_bytes: []const u8) usize {
        self.book_search.startQuery(query, options);
        const found = self.book_search.scanChapter(self.ctrl.engine.book_id, self.ctrl.engine.current_chapter, chapter_bytes, if (self.epub_pages.page_count > 0) &self.epub_pages else null);
        if (found > 0) if (self.book_search.currentHit()) |hit| {
            _ = self.ctrl.engine.jumpToPage(@min(hit.page_index, self.ctrl.engine.total_pages -| 1), true, self.ctrl.settings) catch {};
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .gc16_full;
        };
        return found;
    }

    pub fn scanAndAddEpub(self: *ReaderApp, archive_bytes: []const u8, path: []const u8, scratch_buf: []u8) (catalog_mod.ScanError || library_mod.LibraryError)!BookCatalogEntry {
        const info = try catalog_mod.scanEpubBytes(archive_bytes, scratch_buf);
        _ = try self.ctrl.shelf.addBook(info.toLibraryBookInput(path, self.ctrl.now_ts));
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return info;
    }

    pub fn exportBookNotesJson(self: *const ReaderApp, book_id: u32, out: []u8) export_mod.ExportError![]const u8 {
        return export_mod.exportJson(&self.ctrl.annotations, book_id, out);
    }

    pub fn importBookNotesJson(self: *ReaderApp, json: []const u8) export_mod.ExportError!ImportReport {
        return export_mod.importJson(json, &self.ctrl.annotations);
    }

    pub fn lookupWord(self: *ReaderApp, raw_word: []const u8, x: u16, y: u16) bool {
        const found = self.dict_popup.openForWord(raw_word, x, y, self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h);
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .du_fast;
        return found;
    }

    pub fn init(self: *ReaderApp, ctx: *os.AppContext) anyerror!void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.syncHardwareSettings(ctx);
        self.initialized = true;
    }

    pub fn onEvent(self: *ReaderApp, ctx: *os.AppContext, ev: os.Event) bool {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);

        const prev_open = self.ctrl.engine.book_open;
        const prev_book = self.ctrl.engine.book_id;
        const prev_page = self.ctrl.engine.current_page;
        const prev_chapter = self.ctrl.engine.current_chapter;
        const prev_bm_count = self.ctrl.annotations.bookmark_count;

        const handled: bool = switch (ev) {
            .touch => |t| self.handleTouch(ctx, t),
            .button => |b| self.handleButton(ctx, b),
            .tick => |dt_ms| blk: {
                self.ctrl.onTick(dt_ms);
                break :blk self.ctrl.needs_redraw;
            },
            .memory_pressure => |level| blk: {
                if (level == .critical or level == .low) self.ctrl.translate.onSuspend();
                break :blk false;
            },
            .focus_gained => blk: {
                self.ctrl.onResume();
                break :blk true;
            },
            .focus_lost => blk: {
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                break :blk false;
            },
            .service => false,
        };

        self.syncPageAndStats(prev_open, prev_book, prev_page, prev_chapter, prev_bm_count);
        const settings_changed = self.ctrl.settings_dirty;
        if (self.ctrl.reflow_dirty) {
            self.ctrl.reflow_dirty = false;
            self.reflowActiveChapter();
        }
        if (settings_changed) {
            self.ctrl.settings_dirty = false;
            self.notifyStateChanged();
        }
        self.syncHardwareSettings(ctx);
        return handled;
    }

    pub fn onFrame(self: *ReaderApp, ctx: *os.AppContext, canvas: *os.Canvas) os.RefreshMode {
        self.ctrl.setViewport(canvas.width(), canvas.height());
        if (self.ctrl.reflow_dirty) {
            self.ctrl.reflow_dirty = false;
            self.reflowActiveChapter();
        }
        self.syncHardwareSettings(ctx);

        const hint = self.ctrl.takePendingRefresh();
        if (hint == .none) return .none;

        self.frame_count +|= 1;
        self.ctrl.image_page = .{ .ctx = self, .draw_fn = drawCbzPage };
        var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
        const rctx = ui_gfx.RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };
        self.last_render_stats = render_mod.renderScreenCtx(&self.ctrl, rctx);
        if (self.dict_popup.visible) {
            _ = self.dict_popup.renderCtx(rctx);
        }
        surf.commitToFwOsCanvas(canvas);
        const mode = mapRefreshHint(hint);
        canvas.requestRefresh(canvas.bounds(), mode);
        return mode;
    }

    pub fn onSuspend(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        const had_dirty = self.ctrl.engine.book_open and self.ctrl.engine.progress_dirty;
        _ = self.stats.endSession(ctx.uptime_ms / 1000);
        self.ctrl.onSuspend();
        if (had_dirty) self.notifyStateChanged();
    }

    pub fn onResume(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.ctrl.onResume();
        self.syncHardwareSettings(ctx);
    }

    pub fn deinit(self: *ReaderApp, ctx: *os.AppContext) void {
        self.onSuspend(ctx);
        self.initialized = false;
    }

    fn handleDictPopupTap(self: *ReaderApp, x: u16, y: u16) bool {
        const pb = self.dict_popup.bounds;
        const bar = layout_mod.DictActionBarLayout.compute(ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h), self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h);
        for (bar.pills, 0..) |r, idx| {
            if (!r.contains(x, y)) continue;
            if (!self.dict_popup.entry.found and idx == 0) {
                self.dict_popup.close();
                _ = self.ctrl.toggleTranslateOverlay();
                self.ctrl.pending_refresh = .gc16_full;
                return true;
            }
            const do_hl = if (self.dict_popup.entry.found) (idx == 0 or idx == 1) else (idx == 1);
            if (do_hl and self.ctrl.engine.book_open and self.dict_popup.queryWord().len > 0) {
                const note_txt = if (self.dict_popup.entry.found and idx == 1) "Quick note" else "";
                _ = self.ctrl.annotations.addHighlight(.{ .book_id = self.ctrl.engine.book_id, .chapter_index = self.ctrl.engine.current_chapter, .page_index = self.ctrl.engine.current_page }, .yellow, self.dict_popup.queryWord(), note_txt, self.ctrl.now_ts) catch {};
                if (self.on_vocab_save) |cb| cb(self.vocab_ctx, &self.dict_popup, if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |b| b.title() else "", self.ctrl.now_ts);
                self.ctrl.settings_dirty = true;
            }
            self.dict_popup.close();
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .gc16_full;
            return true;
        }
        _ = self.dict_popup.handleTap(x, y);
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .du_fast;
        return true;
    }

    noinline fn handleTouch(self: *ReaderApp, ctx: *os.AppContext, t: os.TouchEvent) bool {
        return switch (t.action) {
            .tap => blk: {
                if (self.dict_popup.visible) {
                    self.last_tap_ms = 0;
                    self.last_tap_mutated_reading = false;
                    break :blk self.handleDictPopupTap(t.x, t.y);
                }
                const is_double = self.ctrl.screen == .reading and self.last_tap_screen == .reading and self.isDoubleTap(ctx.uptime_ms, t.x, t.y);
                if (is_double) {
                    self.last_tap_ms = 0;
                    if (self.last_tap_mutated_reading and self.ctrl.engine.book_open) {
                        self.ctrl.engine.current_page = @min(self.last_tap_prev_page, self.ctrl.engine.total_pages -| 1);
                        self.ctrl.engine.current_chapter = self.last_tap_prev_chapter;
                        self.ctrl.engine.hud_visible = self.last_tap_prev_hud;
                    }
                    self.last_tap_mutated_reading = false;
                    break :blk self.ctrl.handleDoubleTap(t.x, t.y);
                }
                const prev_screen = self.ctrl.screen;
                const prev_page = self.ctrl.engine.current_page;
                const prev_ch = self.ctrl.engine.current_chapter;
                const prev_hud = self.ctrl.engine.hud_visible;
                if (self.ctrl.screen == .library) {
                    if (self.ctrl.book_sheet.visible) {
                        const slo = layout_mod.BookActionSheetLayout.compute(self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h, self.ctrl.book_sheet.showing_info);
                        if (!self.ctrl.book_sheet.showing_info and slo.action_pills[0].contains(t.x, t.y)) {
                            const bid = self.ctrl.book_sheet.book_id;
                            self.ctrl.closeBookActionSheet();
                            self.last_tap_ms = 0;
                            self.last_tap_mutated_reading = false;
                            break :blk self.openBookFromLibrary(bid);
                        }
                        break :blk self.ctrl.handleTap(t.x, t.y);
                    }
                    if (self.ctrl.hitTestLibraryBook(t.x, t.y)) |book_id| {
                        self.last_tap_ms = 0;
                        self.last_tap_mutated_reading = false;
                        break :blk self.openBookFromLibrary(book_id);
                    }
                }
                const ok = self.ctrl.handleTap(t.x, t.y);
                if (self.ctrl.home_requested) {
                    self.ctrl.home_requested = false;
                    self.last_tap_ms = 0;
                    self.last_tap_mutated_reading = false;
                    _ = self.stats.endSession(ctx.uptime_ms / 1000);
                    self.ctrl.onSuspend();
                    ctx.goHome() catch {};
                    break :blk true;
                }
                if (prev_screen == .reading and self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
                    self.last_tap_ms = ctx.uptime_ms;
                    self.last_tap_x = t.x;
                    self.last_tap_y = t.y;
                    self.last_tap_screen = .reading;
                    self.last_tap_prev_page = prev_page;
                    self.last_tap_prev_chapter = prev_ch;
                    self.last_tap_prev_hud = prev_hud;
                    self.last_tap_mutated_reading = (self.ctrl.engine.current_page != prev_page or
                        self.ctrl.engine.current_chapter != prev_ch or
                        self.ctrl.engine.hud_visible != prev_hud);
                } else {
                    self.last_tap_ms = 0;
                    self.last_tap_mutated_reading = false;
                }
                break :blk ok;
            },
            .long_press => if (self.ctrl.screen == .reading) blk: {
                var word_buf: [48]u8 = undefined;
                if (render_mod.hitTestProseWordRect(&self.ctrl, t.x, t.y, &word_buf)) |hit| {
                    _ = self.dict_popup.openForWordAtRect(
                        hit.word,
                        os.Rect.init(hit.rect.x, hit.rect.y, hit.rect.w, hit.rect.h),
                        self.ctrl.engine.viewport_w,
                        self.ctrl.engine.viewport_h,
                    );
                    self.ctrl.needs_redraw = true;
                    self.ctrl.pending_refresh = .du_fast;
                    break :blk true;
                }
                if (self.ctrl.page_line_count == 0) {
                    _ = self.ctrl.toggleCurrentPageBookmark("Quick Bookmark") catch false;
                    break :blk true;
                }
                break :blk false;
            } else if (self.ctrl.screen == .library) self.ctrl.handleLibraryLongPress(t.x, t.y) else false,
            .swipe_left => self.ctrl.handleSwipe(.left),
            .swipe_right => self.ctrl.handleSwipe(.right),
            .swipe_up => self.ctrl.handleSwipe(.up),
            .swipe_down => self.ctrl.handleSwipe(.down),
            .pinch_in, .pinch_out => self.ctrl.handlePinch(t.scale_permille),
            .move => self.ctrl.handleSettingsSliderDrag(t.x, t.y),
            .down, .up, .cancel => false,
        };
    }

    fn advanceChapterIfResident(self: *ReaderApp, delta: i8) bool {
        if (self.active_archive_len == 0 or !self.ctrl.engine.book_open) return false;
        const hook = self.book_loader orelse return false;
        if (self.active_archive_len >= hook.scratch_buf.len) return false;

        var target: i32 = @as(i32, self.ctrl.engine.current_chapter) + delta;
        while (target >= 0 and target < @as(i32, self.ctrl.engine.total_chapters)) : (target += delta) {
            const spine: u16 = @intCast(target);
            self.ctrl.engine.current_chapter = spine;
            self.ctrl.engine.current_page = if (delta > 0) 0 else std.math.maxInt(u32);
            if (self.extractSpineChapterFromArchive(
                hook.scratch_buf[0..self.active_archive_len],
                hook.scratch_buf[self.active_archive_len..],
                spine,
            )) {
                self.ctrl.recordSavedPosition(self.ctrl.engine.capturePosition(self.ctrl.now_ts));
                self.ctrl.engine.markProgressSaved();
                self.ctrl.pending_refresh = .gc16_full;
                self.notifyStateChanged();
                return true;
            }
        }
        return false;
    }

    fn handleButton(self: *ReaderApp, ctx: *os.AppContext, b: os.ButtonEvent) bool {
        if (!b.pressed) return false;
        return switch (b.button) {
            .page_next => if (self.ctrl.screen == .reading and self.ctrl.engine.book_open and
                self.ctrl.engine.current_page + 1 >= self.ctrl.engine.total_pages and
                self.advanceChapterIfResident(1)) true else self.ctrl.handleButton(.page_next),
            .page_prev => if (self.ctrl.screen == .reading and self.ctrl.engine.book_open and
                self.ctrl.engine.current_page == 0 and
                self.advanceChapterIfResident(-1)) true else self.ctrl.handleButton(.page_prev),
            .back => blk: {
                if (self.dict_popup.visible) {
                    self.dict_popup.close();
                    self.ctrl.needs_redraw = true;
                    self.ctrl.pending_refresh = .gc16_full;
                    break :blk true;
                }
                if (self.ctrl.screen == .library) {
                    if (self.ctrl.book_sheet.visible) {
                        self.ctrl.closeBookActionSheet();
                        break :blk true;
                    }
                    ctx.goHome() catch {};
                    break :blk true;
                }
                break :blk self.ctrl.handleButton(.back);
            },
            .home => blk: {
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            },
            .volume_up => self.ctrl.handleButton(.zoom_in),
            .volume_down => self.ctrl.handleButton(.zoom_out),
            .shutter => self.ctrl.handleButton(.translate_toggle),
            .power, .play_pause => false,
        };
    }

    fn isDoubleTap(self: *const ReaderApp, now_ms: u64, x: u16, y: u16) bool {
        if (self.last_tap_ms == 0 or now_ms < self.last_tap_ms) return false;
        if (now_ms - self.last_tap_ms > 380) return false;
        const dx = if (x >= self.last_tap_x) x - self.last_tap_x else self.last_tap_x - x;
        const dy = if (y >= self.last_tap_y) y - self.last_tap_y else self.last_tap_y - y;
        return dx <= 48 and dy <= 48;
    }

    fn syncPageAndStats(self: *ReaderApp, prev_open: bool, prev_book: u32, prev_page: u32, prev_chapter: u16, prev_bm_count: usize) void {
        if (!self.ctrl.engine.book_open) {
            if (prev_open) {
                _ = self.stats.endSession(self.ctrl.now_ts);
                self.active_chapter_xhtml = null;
                self.active_archive_len = 0;
                if (self.active_stream_kind == .rbook) {
                    if (self.rbook_hook) |rh| if (rh.close_fn) |cf| cf(rh.ctx);
                }
                self.active_stream_kind = .none;
                self.active_stream_zip = null;
                self.ctrl.clearPageText();
                self.notifyStateChanged();
            }
            return;
        }
        if (!prev_open or self.ctrl.engine.book_id != prev_book) {
            self.stats.beginSession(self.ctrl.engine.book_id, self.ctrl.now_ts);
            if (self.active_chapter_book_id != self.ctrl.engine.book_id) {
                self.active_chapter_xhtml = null;
                self.active_archive_len = 0;
            }
            self.loaded_page_index = self.ctrl.engine.current_page;
            return;
        }
        if (!self.stats.session_active or self.stats.session_book_id != self.ctrl.engine.book_id) {
            self.stats.beginSession(self.ctrl.engine.book_id, self.ctrl.now_ts);
        }
        const chapter_changed = self.ctrl.engine.current_chapter != prev_chapter;
        const page_changed = self.ctrl.engine.current_page != prev_page;
        if (self.ctrl.engine.current_chapter != self.active_chapter_spine) {
            if (self.book_loader) |hook| {
                if (self.active_stream_kind == .stream_epub and stream_book_mod.extractStreamSpineChapter(self, hook.scratch_buf, self.ctrl.engine.current_chapter)) {
                    self.notifyStateChanged();
                    return;
                }
                if (self.active_archive_len > 0 and self.active_archive_len < hook.scratch_buf.len and
                    self.extractSpineChapterFromArchive(hook.scratch_buf[0..self.active_archive_len], hook.scratch_buf[self.active_archive_len..], self.ctrl.engine.current_chapter))
                {
                    self.notifyStateChanged();
                    return;
                }
            }
        }
        if (chapter_changed and self.ctrl.engine.current_chapter == self.active_chapter_spine and self.ctrl.engine.current_page == self.loaded_page_index) return;
        if (chapter_changed and self.ctrl.engine.current_chapter != self.active_chapter_spine) {
            self.ctrl.clearPageText();
            self.loaded_page_index = self.ctrl.engine.current_page;
            self.notifyStateChanged();
            return;
        }
        if (page_changed or (chapter_changed and self.ctrl.engine.current_page != self.loaded_page_index)) {
            if (page_changed) self.stats.recordPageTurn(countPageWords(&self.ctrl), self.ctrl.now_ts);
            self.updateReadingEta();
            if (self.active_chapter_xhtml) |xhtml| {
                if (self.active_chapter_book_id == self.ctrl.engine.book_id and self.active_chapter_spine == self.ctrl.engine.current_chapter) {
                    self.refreshCurrentPageFromXhtml(xhtml);
                    self.notifyStateChanged();
                    return;
                }
            }
            self.ctrl.clearPageText();
            self.loaded_page_index = self.ctrl.engine.current_page;
            self.notifyStateChanged();
            return;
        }
        self.updateReadingEta();
        if (chapter_changed or self.ctrl.annotations.bookmark_count != prev_bm_count) self.notifyStateChanged();
    }

    fn updateReadingEta(self: *ReaderApp) void {
        const rem_pages = self.ctrl.engine.total_pages -| (self.ctrl.engine.current_page +| 1);
        self.ctrl.est_minutes_left = self.stats.estimateRemainingMinutes(rem_pages, @max(countPageWords(&self.ctrl), 200));
    }

    fn syncHardwareSettings(self: *ReaderApp, ctx: *os.AppContext) void {
        if (self.ctrl.frontlight_dirty) {
            const fl = self.ctrl.settings.frontlight;
            const b: u16 = @min(fl.brightness_pct, 100);
            const w: u16 = @min(fl.warmth_pct, 100);
            ctx.setFrontlight(@intCast((b * w) / 100), @intCast((b * (100 - w)) / 100));
            self.ctrl.frontlight_dirty = false;
        }
        if (self.ctrl.cadence_dirty) {
            ctx.setGc16Cadence(self.ctrl.settings.gc16_cadence);
            self.ctrl.cadence_dirty = false;
        }
    }
};

fn countPageWords(ctrl: *const ReaderController) u16 {
    var words: u32 = 0;
    for (ctrl.page_lines[0..ctrl.page_line_count]) |*ln| words += stats_mod.countWordsInSlice(ln.text());
    return @intCast(@min(words, std.math.maxInt(u16)));
}

fn mapRefreshHint(hint: RefreshHint) os.RefreshMode {
    return switch (hint) {
        .none => .none,
        .a2_pan => .a2,
        .du_fast => .du,
        .gc16_full => .gc16,
    };
}

test "ReaderApp integrates cleanly with fw_os.Os lifecycle, events, and rendering" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 1,
        .title = "Dune",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 50,
    });

    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    try std.testing.expect(reader_app.initialized);

    const t0 = runtime.runTick(16);
    try std.testing.expect(t0.flushed);
    try std.testing.expectEqual(@as(u32, 1), reader_app.frame_count);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    try reader_app.ctrl.openBookById(1);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);

    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushTouch(.{ .action = .swipe_left, .x = 500, .y = 700 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 2), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushButton(.{ .button = .volume_up, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    try std.testing.expect(runtime.pushButton(.{ .button = .shutter, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(translate_mod.OverlayStatus.fallback_no_npu, reader_app.ctrl.translate.status);
}

test "ReaderApp renders all screens in Light theme with zero OOB draws" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .format = .manga,
        .total_pages = 30,
    });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    reader_app.ctrl.updateFrontlightPreset(.night_amber);
    reader_app.ctrl.updateGc16Cadence(9);
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.ctrl.frontlight_dirty);
    try std.testing.expect(!reader_app.ctrl.cadence_dirty);

    try reader_app.ctrl.openBookById(2);
    try reader_app.ctrl.engine.addTocEntry("Chapter 1", 0, 0, 0);
    _ = runtime.runTick(16);

    try std.testing.expect(runtime.pushTouch(.{ .action = .long_press, .x = 500, .y = 500 }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.annotations.isPageBookmarked(2, 0));

    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 500, .y = 600 }));
    _ = runtime.runTick(100);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 505, .y = 602 }));
    _ = runtime.runTick(100);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    for ([_]Screen{ .library, .reading, .toc, .annotations, .sync, .settings, .kosync_conflict }) |scr| {
        reader_app.ctrl.navigate(scr);
        const tick = runtime.runTick(16);
        try std.testing.expect(tick.flushed);
        try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);
        try std.testing.expectEqual(ThemeMode.light, reader_app.last_render_stats.theme);
    }

    _ = reader_app.ctrl.toggleTranslateOverlay();
    reader_app.ctrl.onSuspend();
    reader_app.ctrl.onResume();
    _ = runtime.runTick(16);
}

test "ReaderApp Phase 3 EPUB reflow, CBZ spread, and KOSync JSON integration" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const opf =
        \\<package><metadata><dc:title>Phase 3 Book</dc:title><dc:creator>Author</dc:creator></metadata>
        \\<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    const ncx = "<ncx><navMap><navPoint id=\"n1\"><navLabel><text>Intro</text></navLabel><content src=\"ch1.xhtml\"/></navPoint></navMap></ncx>";
    const xhtml = "<html><body><h1>Intro</h1><p>Streaming EPUB reflow without full-book buffering &amp; entity decoding.</p></body></html>";

    const pages = try reader_app.loadEpubChapter(10, opf, ncx, xhtml, 0);
    try std.testing.expect(pages >= 1);
    try std.testing.expectEqual(@as(usize, 1), reader_app.ctrl.engine.toc_count);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // CBZ spread integration.
    reader_app.cbz.reset();
    try reader_app.cbz.addPage("p2.jpg", 200, 50, 1000, 1400);
    try reader_app.cbz.addPage("p1.jpg", 100, 50, 1000, 1400);
    try reader_app.cbz.addPage("p0.jpg", 0, 50, 1000, 1400);
    const spreads = try reader_app.openLoadedCbz(11);
    try std.testing.expectEqual(@as(usize, 2), spreads);
    try std.testing.expect(reader_app.ctrl.engine.rtl_active);

    // KOSync JSON reconciliation through ReaderApp.
    reader_app.ctrl.sync.kosync.policy = .furthest_progress;
    const action = try reader_app.ingestKosyncJson(11, "{\"document\":\"h11\",\"progress\":\"p.1\",\"percentage\":0.800,\"device\":\"tablet\",\"timestamp\":2000}");
    try std.testing.expectEqual(@import("sync.zig").SyncAction.pull_remote, action);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);
}

test "ReaderApp opens real Gutenberg EPUB archive, searches chapter, and opens dict popup" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const epub_raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/The Importance of Being Earnest - Oscar Wilde.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(epub_raw);

    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);

    const pages = try reader_app.openEpubArchive(42, epub_raw, scratch);
    try std.testing.expect(pages >= 1);
    try std.testing.expect(reader_app.epub_pkg != null);
    try std.testing.expect(std.mem.indexOf(u8, reader_app.epub_pkg.?.title(), "Earnest") != null);

    // Run in-book search over a synthetic chapter slice and verify jump + dict popup render.
    const sample_ch = "<html><body><p>A solitary glacier loomed above Geneva.</p></body></html>";
    const hits = reader_app.searchActiveChapter("glacier", .{ .whole_word = true }, sample_ch);
    try std.testing.expectEqual(@as(usize, 1), hits);

    try std.testing.expect(reader_app.lookupWord("glacier", 400, 600));
    try std.testing.expect(reader_app.dict_popup.visible);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // Back button dismisses dictionary popup cleanly without exiting book.
    try std.testing.expect(runtime.pushButton(.{ .button = .back, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.dict_popup.visible);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);
}

test "ReaderApp parses >64-manifest-item EPUB and populates real reflowed page text lines" {
    var opf_buf: [16384]u8 = undefined;
    var pos: usize = 0;
    const hdr = "<package version=\"3.0\"><metadata><dc:title>Wonderland</dc:title><dc:creator>Carroll</dc:creator></metadata><manifest>";
    @memcpy(opf_buf[pos .. pos + hdr.len], hdr);
    pos += hdr.len;
    for (0..75) |i| {
        const chunk = try std.fmt.bufPrint(opf_buf[pos..], "<item id=\"img-{d}\" href=\"images/p{d}.png\" media-type=\"image/png\"/>", .{ i, i });
        pos += chunk.len;
    }
    const tail = "<item id=\"ch1\" href=\"text/ch1.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/></manifest><spine toc=\"ncx\"><itemref idref=\"ch1\"/></spine></package>";
    @memcpy(opf_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    const ncx =
        "<ncx><navMap><navPoint id=\"n1\"><navLabel><text>Down the Rabbit-Hole</text></navLabel><content src=\"text/ch1.xhtml\"/></navPoint></navMap></ncx>";
    const xhtml =
        "<html><body><h1>Chapter I</h1><p>Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do.</p></body></html>";

    var app = ReaderApp.create();
    const pages = try app.loadEpubChapter(42, opf_buf[0..pos], ncx, xhtml, 0);
    try std.testing.expect(pages >= 1);
    try std.testing.expect(app.epub_pkg != null);
    try std.testing.expectEqual(@as(u32, 77), app.epub_pkg.?.total_manifest_count);
    try std.testing.expect(app.ctrl.page_line_count >= 1);
    try std.testing.expect(app.ctrl.engine.toc_count == 1);

    // Render into real 1072x1448 gray8 canvas and confirm non-blank real text pixels in E-Paper light mode.
    const fb_l = try std.testing.allocator.alloc(u8, @as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT));
    defer std.testing.allocator.free(fb_l);
    @memset(fb_l, 0xFF);
    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb_l,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray8,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dl,
    };
    const st = render_mod.renderReading(&app.ctrl, &cl, .light);
    try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
    var ink_px: usize = 0;
    for (fb_l) |px| {
        if (px == 0) ink_px += 1;
    }
    try std.testing.expect(ink_px > 500);
}

test "ReaderApp honest chapter pagination, live page-turn re-extraction, and real stats tracking" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    // Before any reading samples, WPM and ETA are honestly null.
    try std.testing.expectEqual(@as(?u16, null), reader_app.stats.rollingWpm());
    try std.testing.expectEqual(@as(?u32, null), reader_app.stats.estimateRemainingMinutes(10, 250));

    // Build a 2-page chapter with distinct sentinel text on page 0 vs page 1.
    const opf =
        \\<package><metadata><dc:title>Honest Book</dc:title><dc:creator>Author</dc:creator></metadata>
        \\<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>
    ;
    var xhtml_buf: [12288]u8 = undefined;
    var pos: usize = 0;
    const lead = "<html><body><p>Alpha opening paragraph on the very first page of this chapter.</p>";
    @memcpy(xhtml_buf[pos .. pos + lead.len], lead);
    pos += lead.len;
    for (0..38) |_| {
        const para = "<p>Middle prose sentence filling lines across the first page cleanly without truncation.</p>";
        @memcpy(xhtml_buf[pos .. pos + para.len], para);
        pos += para.len;
    }
    const tail = "<p>Omega closing paragraph appearing strictly on a later page of the chapter.</p></body></html>";
    @memcpy(xhtml_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    const pages = try reader_app.loadEpubChapter(55, opf, null, xhtml_buf[0..pos], 0);
    try std.testing.expect(pages >= 2);
    // Honest chapter-local total_pages & real spine chapter count.
    try std.testing.expectEqual(@as(u32, @intCast(pages)), reader_app.ctrl.engine.total_pages);
    try std.testing.expectEqual(@as(u16, 2), reader_app.ctrl.engine.total_chapters);
    try std.testing.expect(reader_app.stats.session_active);
    try std.testing.expect(reader_app.ctrl.page_line_count > 0);

    var p0_first: [128]u8 = undefined;
    const p0_len = reader_app.ctrl.page_lines[0].len;
    @memcpy(p0_first[0..p0_len], reader_app.ctrl.page_lines[0].text());

    // Advance 60 seconds and turn to page 1 -> real page 1 prose re-extracted + real WPM recorded!
    _ = runtime.runTick(60_000);
    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);
    try std.testing.expect(reader_app.ctrl.page_line_count > 0);
    try std.testing.expect(!std.mem.eql(u8, p0_first[0..p0_len], reader_app.ctrl.page_lines[0].text()));
    try std.testing.expectEqual(@as(u64, 1), reader_app.stats.total_pages_read);
    try std.testing.expect(reader_app.stats.rollingWpm() != null);
}

test "ReaderApp syncLibraryFromSd, BookLoaderHook live EPUB/TXT loading, error honesty, and state callback" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    // 1. Honest empty SD library sync.
    try std.testing.expectEqual(@as(usize, 0), reader_app.syncLibraryFromSd(&.{}));
    try std.testing.expectEqual(@as(usize, 0), reader_app.ctrl.shelf.book_count);

    // 2. Sync SD /BOOKS entries (EPUB + TXT + ignored junk).
    const sd_entries = [_]SdBookEntry{
        .{ .name = "EARNEST.EPUB", .file_size_bytes = 200_000 },
        .{ .name = "NOTES.TXT", .file_size_bytes = 256 },
        .{ .name = "IGNORE.BIN", .file_size_bytes = 64 },
    };
    try std.testing.expectEqual(@as(usize, 2), reader_app.syncLibraryFromSd(&sd_entries));
    try std.testing.expectEqual(@as(usize, 2), reader_app.ctrl.shelf.book_count);
    _ = runtime.runTick(16);

    // 3. Tapping book 0 without BookLoaderHook fails cleanly with honest status notice.
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 120, .y = 220 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.library, reader_app.ctrl.screen);
    try std.testing.expectEqualStrings("No book loader attached", reader_app.ctrl.statusNotice());
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // 4. Attach BookLoaderHook + StateChangedHook backed by real Gutenberg EPUB + TXT fixture.
    const epub_raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/The Importance of Being Earnest - Oscar Wilde.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(epub_raw);

    const scratch = try std.testing.allocator.alloc(u8, epub_raw.len + 256 * 1024);
    defer std.testing.allocator.free(scratch);

    const MockHost = struct {
        epub: []const u8,
        txt: []const u8,
        fail_reads: bool = false,
        state_saves: u32 = 0,
        last_book_id: u32 = 0,
        last_chapter: u16 = 0,
        last_page: u32 = 0,

        fn loadBook(raw: ?*anyopaque, path: []const u8, dst: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail_reads) return error.NotFound;
            const src = if (std.mem.eql(u8, path, "/BOOKS/EARNEST.EPUB"))
                self.epub
            else if (std.mem.eql(u8, path, "/BOOKS/NOTES.TXT"))
                self.txt
            else
                return error.NotFound;
            if (src.len > dst.len) return error.BufferTooSmall;
            @memcpy(dst[0..src.len], src);
            return src.len;
        }

        fn onStateChanged(raw: ?*anyopaque, app_ro: *const ReaderApp) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.state_saves += 1;
            self.last_book_id = app_ro.ctrl.engine.book_id;
            self.last_chapter = app_ro.ctrl.engine.current_chapter;
            self.last_page = app_ro.ctrl.engine.current_page;
        }
    };

    var host = MockHost{
        .epub = epub_raw,
        .txt = "Plain text line one for SD TXT book test.\nSecond sentence on the page.",
        .fail_reads = true,
    };
    reader_app.attachBookLoader(.{
        .ctx = @ptrCast(&host),
        .load_book_fn = MockHost.loadBook,
        .scratch_buf = scratch,
    });
    reader_app.attachStateChangedHook(.{
        .ctx = @ptrCast(&host),
        .on_state_changed_fn = MockHost.onStateChanged,
    });

    // 4a. Read error fails cleanly with honest notice and stays on Library.
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 120, .y = 220 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.library, reader_app.ctrl.screen);
    try std.testing.expectEqualStrings("Book file not found", reader_app.ctrl.statusNotice());
    try std.testing.expectEqual(@as(u32, 0), host.state_saves);

    // 4b. Real EPUB read succeeds -> binds active chapter XHTML -> enters Reading -> saves state!
    host.fail_reads = false;
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 120, .y = 220 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);
    try std.testing.expect(reader_app.active_chapter_xhtml != null);
    try std.testing.expect(reader_app.ctrl.page_line_count > 0);
    try std.testing.expectEqual(@as(u32, 1), host.state_saves);
    try std.testing.expectEqualStrings("/BOOKS/EARNEST.EPUB", reader_app.activeBookPath().?);

    var p0_buf: [128]u8 = undefined;
    const p0_len = reader_app.ctrl.page_lines[0].len;
    @memcpy(p0_buf[0..p0_len], reader_app.ctrl.page_lines[0].text());

    // 4c. Live page turn advances page or next spine chapter, re-extracts prose, and saves state!
    const before_ch = reader_app.ctrl.engine.current_chapter;
    const before_pg = reader_app.ctrl.engine.current_page;
    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.engine.current_page != before_pg or reader_app.ctrl.engine.current_chapter != before_ch);
    try std.testing.expect(reader_app.ctrl.page_line_count > 0);
    try std.testing.expect(!std.mem.eql(u8, p0_buf[0..p0_len], reader_app.ctrl.page_lines[0].text()));
    try std.testing.expectEqual(@as(u32, 2), host.state_saves);
    try std.testing.expect(host.last_page != before_pg or host.last_chapter != before_ch);

    // 5. Cold reboot simulation: fresh ReaderApp restores saved position & reopens at page 1.
    const saved_book = host.last_book_id;
    const saved_ch = host.last_chapter;
    const saved_pg = host.last_page;

    var rebooted = ReaderApp.create();
    rebooted.attachBookLoader(.{
        .ctx = @ptrCast(&host),
        .load_book_fn = MockHost.loadBook,
        .scratch_buf = scratch,
    });
    rebooted.attachStateChangedHook(.{
        .ctx = @ptrCast(&host),
        .on_state_changed_fn = MockHost.onStateChanged,
    });
    _ = rebooted.syncLibraryFromSd(&sd_entries);
    rebooted.restoreSavedPosition(saved_book, saved_ch, saved_pg, 5000);
    try std.testing.expect(rebooted.openBookFromLibrary(saved_book));
    try std.testing.expectEqual(Screen.reading, rebooted.ctrl.screen);
    try std.testing.expectEqual(saved_ch, rebooted.ctrl.engine.current_chapter);
    try std.testing.expectEqual(saved_pg, rebooted.ctrl.engine.current_page);
    try std.testing.expect(rebooted.ctrl.page_line_count > 0);

    // 6. Opening a TXT book via BookLoaderHook works cleanly.
    const txt_id = library_mod.deterministicSdBookId("/BOOKS/NOTES.TXT");
    try std.testing.expect(rebooted.openBookFromLibrary(txt_id));
    try std.testing.expectEqual(Screen.reading, rebooted.ctrl.screen);
    try std.testing.expect(rebooted.ctrl.page_line_count > 0);
}

test "ReaderApp live KOReader formatting reflow, 3-tab touches, StateChangedHook, and v2 settings persistence" {
    const settings_mod = @import("settings.zig");

    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    const StateTracker = struct {
        saves: u32 = 0,
        last_encoded: [settings_mod.ENCODED_LEN]u8 = @splat(0),
        last_len: usize = 0,
        fn onChanged(raw: ?*anyopaque, app_ro: *const ReaderApp) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.saves += 1;
            self.last_len = app_ro.ctrl.settings.encode(&self.last_encoded) catch 0;
        }
    };
    var tracker = StateTracker{};

    var reader_app = ReaderApp.create();
    reader_app.attachStateChangedHook(.{
        .ctx = @ptrCast(&tracker),
        .on_state_changed_fn = StateTracker.onChanged,
    });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const opf =
        \\<package><metadata><dc:title>Reflow Test</dc:title><dc:creator>Author</dc:creator></metadata>
        \\<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    var xhtml_buf: [16384]u8 = undefined;
    var pos: usize = 0;
    const head = "<html><body><h1>Chapter One</h1>";
    @memcpy(xhtml_buf[pos .. pos + head.len], head);
    pos += head.len;
    for (0..45) |_| {
        const para = "<p>Carefully calibrated typography turns long reading sessions into effortless focus across crisp E-Paper.</p>";
        @memcpy(xhtml_buf[pos .. pos + para.len], para);
        pos += para.len;
    }
    const tail = "</body></html>";
    @memcpy(xhtml_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    const base_pages = try reader_app.loadEpubChapter(99, opf, null, xhtml_buf[0..pos], 0);
    try std.testing.expect(base_pages >= 2);
    _ = runtime.runTick(16);

    const lo = layout_mod.SettingsLayout.compute(reader_app.ctrl.engine.viewport_w, reader_app.ctrl.engine.viewport_h);
    const sb_h: u16 = os.STATUS_BAR_HEIGHT;
    reader_app.ctrl.navigate(.settings);
    _ = runtime.runTick(16);

    // 1. Typography tab: bump font size to 26 pt (5 taps of +2 pt) -> live reflow increases page count & fires hook!
    const saves_before = tracker.saves;
    for (0..5) |_| {
        try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.font_size_row.inc_pill.x + 10, .y = lo.font_size_row.inc_pill.y + 10 + sb_h }));
        _ = runtime.runTick(16);
    }
    try std.testing.expectEqual(@as(u8, 26), reader_app.ctrl.settings.font_size_pt);
    try std.testing.expect(reader_app.epub_pages.page_count > base_pages);
    try std.testing.expectEqual(@as(u32, @intCast(reader_app.epub_pages.page_count)), reader_app.ctrl.engine.total_pages);
    try std.testing.expect(tracker.saves >= saves_before + 5);

    // Toggle Bold Contrast on Typography tab.
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.bold_row.x + 20, .y = lo.bold_row.y + 20 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.settings.font_bold);

    // 2. Layout tab: increase H-Margin, V-Margin, Line Spacing, Paragraph Gap, and switch to Left alignment.
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.tab_pills[1].x + 10, .y = lo.tab_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    const pages_before_layout = reader_app.epub_pages.page_count;
    for (0..3) |_| {
        try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.margin_h_row.inc_pill.x + 10, .y = lo.margin_h_row.inc_pill.y + 10 + sb_h }));
        _ = runtime.runTick(16);
        try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.line_space_row.inc_pill.x + 10, .y = lo.line_space_row.inc_pill.y + 10 + sb_h }));
        _ = runtime.runTick(16);
        try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.para_gap_row.inc_pill.x + 10, .y = lo.para_gap_row.inc_pill.y + 10 + sb_h }));
        _ = runtime.runTick(16);
    }
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.align_pills[1].x + 10, .y = lo.align_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(settings_mod.TextAlignment.left, reader_app.ctrl.settings.text_align);
    try std.testing.expect(reader_app.epub_pages.page_count > pages_before_layout);

    // 3. Display tab: GC16=12, Footer=Compact, StatusBar=Hide, TapZones=One-Hand Left (no dark mode row).
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.tab_pills[2].x + 10, .y = lo.tab_pills[2].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.gc16_pills[3].x + 10, .y = lo.gc16_pills[3].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.footer_pills[1].x + 10, .y = lo.footer_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.status_bar_pills[1].x + 10, .y = lo.status_bar_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = lo.tap_zone_pills[1].x + 10, .y = lo.tap_zone_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // 4. Verify persisted v2 settings payload decodes identically for cold reboot!
    const restored = try settings_mod.ReaderSettings.decode(tracker.last_encoded[0..tracker.last_len]);
    try std.testing.expectEqual(reader_app.ctrl.settings, restored);
}

test "ReaderApp long-press word opens dict popup with Highlight/Note and library long-press opens Book Action Sheet" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{ .id = 701, .title = "Frankenstein", .author = "Mary Shelley", .format = .epub, .total_pages = 30 });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const sb_h: u16 = os.STATUS_BAR_HEIGHT;

    // 1. Long-press book card in Library -> Book Action Sheet opens -> Back dismisses cleanly.
    try std.testing.expect(runtime.pushTouch(.{ .action = .long_press, .x = 120, .y = 220 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.book_sheet.visible);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);
    try std.testing.expect(runtime.pushButton(.{ .button = .back, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.ctrl.book_sheet.visible);
    try std.testing.expectEqual(Screen.library, reader_app.ctrl.screen);

    // 2. Open book with prose containing "Solitude" -> long-press word -> DictPopup + Highlight/Note bar!
    try reader_app.ctrl.openBookById(701);
    reader_app.ctrl.setChapterHeading("Chapter 1");
    reader_app.ctrl.appendPageTextLineIndented("Solitude surrounded the glacier beneath the tempest.", true, false, false);
    _ = runtime.runTick(16);

    try std.testing.expect(runtime.pushTouch(.{ .action = .long_press, .x = 100, .y = 175 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.dict_popup.visible);
    try std.testing.expectEqualStrings("solitude", reader_app.dict_popup.entry.headword());
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // Tap Highlight pill in DictActionBar -> adds highlight annotation and closes popup.
    const pb = reader_app.dict_popup.bounds;
    const dbar = layout_mod.DictActionBarLayout.compute(
        ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h),
        reader_app.ctrl.engine.viewport_w,
        reader_app.ctrl.engine.viewport_h,
    );
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = dbar.pills[0].x + 12, .y = dbar.pills[0].y + 12 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.dict_popup.visible);
    try std.testing.expectEqual(@as(usize, 1), reader_app.ctrl.annotations.highlight_count);
    try std.testing.expectEqualStrings("solitude", reader_app.ctrl.annotations.highlights[0].quote());
}

test "ReaderApp host bindings: dict backend, NPU translate backend, CJK atlas, and CBZ page loader" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();
    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{ .id = 900, .title = "Mock Manga", .author = "Test", .format = .manga, .total_pages = 1 });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    // (a) Dictionary backend (e.g. `SdDict.asDictBackend()`).
    const MockDict = struct {
        fn lookup(_: *anyopaque, word: []const u8) ?dict_mod.DictEntry {
            if (!std.mem.eql(u8, word, "melange")) return null;
            return dict_mod.DictEntry.fromSlices("melange", .noun, "Spice.", false);
        }
    };
    var dummy: u8 = 0;
    reader_app.attachDictBackend(.{ .ctx = &dummy, .lookup_fn = MockDict.lookup });
    try std.testing.expect(reader_app.lookupWord("Melange!", 300, 300));
    reader_app.dict_popup.close();
    reader_app.attachDictBackend(null);
    try std.testing.expect(!reader_app.lookupWord("melange", 300, 300));
    reader_app.dict_popup.close();

    // (d) TrueType fallback font passthrough to the global `ui_gfx` font engine.
    var fb_font = ui_gfx.FallbackFont.init();
    ReaderApp.attachFallbackFont(&fb_font);
    try std.testing.expect(ui_gfx.attachedFallbackFont() == &fb_font);
    ui_gfx.detachFallbackFont();

    // (c) CBZ page loader bound to a mock SD reader + caller-owned decode scratch.
    const MockSd = struct {
        calls: u32 = 0,
        const pgm = "P5\n4 4\n255\n\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
        fn read(ctx: ?*anyopaque, _: u64, _: u32, dst: []u8) cbz_pages_mod.DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            @memcpy(dst[0..pgm.len], pgm);
            return dst[0..pgm.len];
        }
    };
    var sd = MockSd{};
    var io: [256]u8 = undefined;
    var g8: [256]u8 = undefined;
    try reader_app.cbz.addPage("p0.pgm", 0, MockSd.pgm.len, 0, 0);
    _ = try reader_app.openLoadedCbz(900);
    reader_app.attachCbzPageLoader(.{ .ctx = &sd, .read_entry = MockSd.read }, .{ .io_scratch = &io, .gray8_scratch = &g8 });
    _ = runtime.runTick(16);
    try std.testing.expect(sd.calls >= 1);
    try std.testing.expect(reader_app.cbz_pages.pages_drawn >= 1);
    try std.testing.expect(reader_app.cbz_pages.last_error == null);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // (b) NPU translate backend (e.g. `TranslateBridge.asNpuBackend()`).
    const MockNpu = struct {
        submits: u32 = 0,
        fn avail(_: *anyopaque, _: translate_mod.Language, _: translate_mod.Language) translate_mod.NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: translate_mod.TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.submits += 1;
            return true;
        }
        fn poll(_: *anyopaque, _: []translate_mod.TranslatedBubble) translate_mod.PollOutcome {
            return .pending_detect;
        }
        fn cancel(_: *anyopaque) void {}
    };
    var npu = MockNpu{};
    reader_app.attachTranslateBackend(.{ .ctx = &npu, .availability_fn = MockNpu.avail, .submit_fn = MockNpu.submit, .poll_fn = MockNpu.poll, .cancel_fn = MockNpu.cancel });
    try std.testing.expect(runtime.pushButton(.{ .button = .shutter, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(npu.submits >= 1);
    try std.testing.expect(reader_app.ctrl.translate.status != .fallback_no_npu);
    reader_app.attachCbzPageLoader(null, null);
    reader_app.attachTranslateBackend(null);
}

test "ReaderApp Stage 10: double/triple-tap undo, empty-reading CTA, pagination clamp, HUD dismiss, honest battery" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var app = ReaderApp.create();
    // Honest battery default is null until synced from live fuel gauge.
    try std.testing.expectEqual(@as(?u8, null), app.ctrl.battery_pct);

    _ = try app.ctrl.shelf.addBook(.{
        .id = 7,
        .title = "Short Book",
        .author = "Author",
        .format = .epub,
        .total_pages = 10,
    });
    _ = try runtime.registerApp(app.asApp());
    try runtime.launchApp("reader");

    // Library page_next clamps at single page instead of advancing into blank pages.
    try std.testing.expect(!runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    try std.testing.expectEqual(@as(usize, 0), app.ctrl.shelf.page_index);

    // Empty reading screen recovery CTA navigates back to library.
    app.ctrl.screen = .reading;
    app.ctrl.engine.book_open = false;
    const rd_lo = layout_mod.ReadingLayout.compute(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h, app.ctrl.settings.margins, false);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = rd_lo.empty_open_lib_pill.x + 20, .y = rd_lo.empty_open_lib_pill.y + 12 + os.STATUS_BAR_HEIGHT }));
    try std.testing.expectEqual(Screen.library, app.ctrl.screen);

    // Double-tap zooms without leaving accidental tap #1 page-turn; rapid 3rd tap does not re-trigger zoom.
    try app.ctrl.openBookById(7);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    _ = runtime.runTick(100);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 950, .y = 700 }));
    try std.testing.expectEqual(@as(u32, 1), app.ctrl.engine.current_page);
    _ = runtime.runTick(120);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 950, .y = 700 }));
    try std.testing.expect(app.ctrl.engine.zoom.isZoomed());
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    _ = runtime.runTick(120);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 536, .y = 700 }));
    try std.testing.expect(app.ctrl.engine.zoom.isZoomed());
    try std.testing.expect(app.ctrl.engine.hud_visible);

    // Opening Settings from HUD dismisses HUD so returning via < Back leaves HUD closed (fixes Stage 9 CBZ sequence).
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 980, .y = 70 }));
    try std.testing.expectEqual(Screen.settings, app.ctrl.screen);
    try std.testing.expect(!app.ctrl.engine.hud_visible);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 80, .y = 74 }));
    try std.testing.expectEqual(Screen.reading, app.ctrl.screen);
    try std.testing.expect(!app.ctrl.engine.hud_visible);

    // CBZ extension filter matches cbz_decoder (JPEG/PNG/PGM P5 only).
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("001.jpg"));
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("002.PNG"));
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("003.pgm"));
    try std.testing.expect(!cbz_pages_mod.isSupportedImageName("004.webp"));
    try std.testing.expect(!cbz_pages_mod.isSupportedImageName("005.bmp"));
}

test "ReaderApp syncLibraryFromSd probes real EPUB dc:title/dc:creator and DictPopup miss triggers Translate" {
    const alice_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/stress_many_chapters.epub",
        std.testing.allocator,
        .limited(128 * 1024),
    );
    defer std.testing.allocator.free(alice_bytes);

    const Loader = struct {
        data: []const u8,
        fn load(ctx: ?*anyopaque, _: []const u8, dst: []u8) anyerror!usize {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (self.data.len > dst.len) return error.BufferTooSmall;
            @memcpy(dst[0..self.data.len], self.data);
            return self.data.len;
        }
    };
    const ldr = Loader{ .data = alice_bytes };
    const scratch = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(scratch);

    var app = ReaderApp.create();
    app.attachBookLoader(.{ .ctx = @ptrCast(@constCast(&ldr)), .load_book_fn = Loader.load, .scratch_buf = scratch });
    const count = app.syncLibraryFromSd(&.{.{ .name = "raw_slug.epub", .file_size_bytes = alice_bytes.len }});
    try std.testing.expectEqual(@as(usize, 1), count);
    // Metadata parsed from OPF replaces raw filename slug & `--` author!
    try std.testing.expect(!std.mem.eql(u8, app.ctrl.shelf.books[0].title(), "raw slug"));
    try std.testing.expect(!std.mem.eql(u8, app.ctrl.shelf.books[0].author(), "--"));

    // Lexicon miss -> tapping button 0 (Translate) closes popup and enables translate overlay.
    _ = app.openBookFromLibrary(app.ctrl.shelf.books[0].id);
    _ = app.dict_popup.openForWordAtRect("zzzznotaword", os.Rect.init(200, 200, 80, 28), 1072, 1408);
    try std.testing.expect(app.dict_popup.visible and !app.dict_popup.entry.found);
    const pb = app.dict_popup.bounds;
    const bar = layout_mod.DictActionBarLayout.compute(ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h), 1072, 1408);
    try std.testing.expect(app.handleDictPopupTap(bar.pills[0].x + 10, bar.pills[0].y + 10));
    try std.testing.expect(!app.dict_popup.visible);
    try std.testing.expect(app.ctrl.translate.enabled);
}
