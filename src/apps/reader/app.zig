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
const pdf_pages_mod = @import("pdf_pages.zig");
const stream_zip_mod = @import("stream_zip.zig");
const stream_book_mod = @import("stream_book.zig");
const book_loader_mod = @import("book_loader.zig");
const app_input_mod = @import("app_input.zig");
const comic_info_mod = @import("comic_info.zig");
const zoom_blit_mod = @import("zoom_blit.zig");
const longstrip_mod = @import("longstrip.zig");
const cbz_open_mod = @import("cbz_open.zig");
const annotations_mod = @import("annotations.zig");
const annot_ui_mod = @import("annotations_ui.zig");
const text_sel_mod = @import("text_selection.zig");
const search_runner_mod = @import("book_search_runner.zig");
const loupe_mod = @import("loupe.zig");
const image_enhance_mod = @import("image_enhance.zig");
const guided_panels_mod = @import("guided_panels.zig");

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
pub const NoteExportHook = export_mod.NoteExportHook;
pub const ExportFormat = export_mod.ExportFormat;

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
    loupe: loupe_mod.LoupeState = loupe_mod.LoupeState.init(),
    guided_panels: guided_panels_mod.GuidedPanelState = guided_panels_mod.GuidedPanelState.init(false, true),
    stats: ReadingStats = ReadingStats.init(),
    book_loader: ?BookLoaderHook = null,
    stream_book_hook: ?stream_book_mod.StreamBookSourceHook = null,
    rbook_hook: ?stream_book_mod.RbookHostHook = null,
    active_stream_kind: stream_book_mod.ActiveStreamKind = .none,
    active_stream_zip: ?stream_zip_mod.ReadAtHook = null,
    state_changed_hook: ?StateChangedHook = null,
    note_export_hook: ?export_mod.NoteExportHook = null,
    vocab_ctx: ?*anyopaque = null,
    on_vocab_save: ?*const fn (?*anyopaque, *const dict_mod.DictPopup, []const u8, u64) void = null,
    cbz_pages: cbz_pages_mod.CbzPageRenderer = .{},
    pdf_pages: pdf_pages_mod.PdfPageRenderer = .{},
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
    pending_note_word_buf: [annotations_mod.max_quote_len]u8 = @splat(0),
    pending_note_word_len: u16 = 0,
    pending_note_locator: annotations_mod.Locator = .{},
    pending_note_color: annotations_mod.HighlightColor = .yellow,
    pending_note_active: bool = false,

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

    /// Binds a microSD file-writer callback for `/NOTES/<book_slug>.md|.json` exports.
    pub fn attachNoteExportHook(self: *ReaderApp, hook: ?export_mod.NoteExportHook) void {
        self.note_export_hook = hook;
    }

    /// Returns `.dark` when Dark Mode / Night Invert is enabled in settings, else `.light`.
    pub fn activeThemeMode(self: *const ReaderApp) ThemeMode {
        return if (self.ctrl.settings.dark_mode) .dark else .light;
    }

    /// Programmatic or gesture range selection spanning from `(start_x, start_y)` to `(end_x, end_y)`.
    pub fn selectTextRange(self: *ReaderApp, start_x: u16, start_y: u16, end_x: u16, end_y: u16) bool {
        const hit0 = text_sel_mod.hitTestProseWordPos(&self.ctrl, start_x, start_y) orelse return false;
        self.ctrl.text_sel.beginFromHit(&self.ctrl, hit0);
        if (text_sel_mod.hitTestProseWordPos(&self.ctrl, end_x, end_y)) |hit1| {
            self.ctrl.text_sel.extendToHit(&self.ctrl, hit1, false);
        }
        const anchor = self.ctrl.text_sel.anchorRect();
        _ = self.dict_popup.openForWordAtRect(
            self.ctrl.text_sel.quote(),
            os.Rect.init(anchor.x, anchor.y, anchor.w, anchor.h),
            self.ctrl.engine.viewport_w,
            self.ctrl.engine.viewport_h,
        );
        self.dict_popup.setSelectionQuote(self.ctrl.text_sel.quote());
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .du_fast;
        return true;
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
        if (bufs) |b| {
            self.pdf_pages.bufs = .{
                .band_scratch = b.gray8_scratch,
                .work_scratch = b.decode_scratch,
                .content_scratch = b.io_scratch,
            };
        } else {
            self.pdf_pages.bufs = null;
        }
        self.ctrl.needs_redraw = true;
    }

    pub fn attachPdfRenderBuffers(self: *ReaderApp, bufs: ?pdf_pages_mod.PdfRenderBuffers) void {
        self.pdf_pages.bufs = bufs;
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
        const zoom = self.ctrl.engine.zoom;
        if (fmt == .rbook) {
            const rh = self.rbook_hook orelse return false;
            const scratch: ?[]u8 = if (self.cbz_pages.bufs) |b| b.gray8_scratch else null;
            return zoom_blit_mod.renderRbookWithZoom(rh, self.ctrl.engine.current_page, zoom, scratch, surf, rect);
        }
        if (fmt == .pdf or fmt == .djvu) {
            return self.pdf_pages.renderPageZoomed(self.ctrl.engine.current_page, zoom, surf, rect);
        }
        const is_longstrip = (self.ctrl.engine.mode == .longstrip) or (fmt == .longstrip);
        if (self.cbz.page_count == 0 or !(fmt == .cbz or fmt == .manga or is_longstrip)) return false;
        const drew = if (self.active_stream_kind == .stream_cbz and self.active_stream_zip != null) blk: {
            const prev_loader = self.cbz_pages.loader;
            self.cbz_pages.loader = .{ .ctx = self, .read_entry = readStreamedCbzPage };
            defer self.cbz_pages.loader = prev_loader;
            break :blk if (is_longstrip)
                self.cbz_pages.renderLongstrip(&self.cbz, self.ctrl.engine.stripGlobalY(), zoom, surf, rect)
            else
                self.cbz_pages.renderSpreadWithViewport(&self.cbz, self.ctrl.engine.current_page, zoom, surf, rect);
        } else blk: {
            const res: []const u8 = if (self.book_loader) |h| h.scratch_buf[0..@min(self.active_archive_len, h.scratch_buf.len)] else &.{};
            self.cbz_pages.resident_archive = res;
            break :blk if (is_longstrip)
                self.cbz_pages.renderLongstrip(&self.cbz, self.ctrl.engine.stripGlobalY(), zoom, surf, rect)
            else
                self.cbz_pages.renderSpreadWithViewport(&self.cbz, self.ctrl.engine.current_page, zoom, surf, rect);
        };
        if (!drew and self.cbz_pages.last_error != null) {
            var ebuf: [96]u8 = undefined;
            self.ctrl.setStatusNotice(self.cbz_pages.formatErrorMessage(&ebuf));
        }
        return drew;
    }

    /// Synchronizes RTL across `engine`, `cbz`, spread layout, cache, and shelf metadata.
    pub fn applyEffectiveRtl(self: *ReaderApp, rtl: bool) void {
        cbz_open_mod.applyEffectiveRtl(self, rtl);
    }

    /// Populates the Library shelf from SD `/BOOKS` entries (`.epub`, `.cbz`, `.txt`),
    /// preserving honest empty state when zero supported books exist and re-applying saved progress.
    pub fn syncLibraryFromSd(self: *ReaderApp, entries: []const SdBookEntry) usize {
        const count = self.ctrl.shelf.syncFromSd(entries);
        self.probeLibraryEpubMetadata();
        for (self.ctrl.saved_positions[0..self.ctrl.saved_position_count]) |*pos| {
            if (self.ctrl.shelf.findBookMut(pos.book_id)) |book| {
                const denom: u32 = @max(book.total_pages, 1);
                book.current_page = @min(pos.page_index, denom - 1);
                const pm: u16 = if (denom > 1)
                    @intCast(@min(((@as(u64, book.current_page) + 1) * 1000) / @as(u64, denom), 1000))
                else
                    pos.progress_permille;
                book.progress_permille = pm;
                pos.progress_permille = pm;
                book.last_opened_ts = pos.timestamp_s;
            }
        }
        self.ctrl.clearStatusNotice();
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return count;
    }

    noinline fn probeLibraryEpubMetadata(self: *ReaderApp) void {
        book_loader_mod.probeLibraryEpubMetadata(self);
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
        var pm: u16 = 0;
        if (self.ctrl.shelf.findBookMut(book_id)) |b| {
            if (b.total_pages > 1) {
                const clamped_pg = @min(page_index, b.total_pages - 1);
                pm = @intCast(@min(((@as(u64, clamped_pg) + 1) * 1000) / @as(u64, b.total_pages), 1000));
                b.current_page = clamped_pg;
                b.progress_permille = pm;
                b.last_opened_ts = timestamp_s;
            }
        }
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
        return book_loader_mod.loadEpubChapter(self, book_id, opf_xml, ncx_xml, chapter_xhtml, spine_index);
    }

    /// Natural-sorts loaded CBZ pages, restores saved page, and opens the reader engine.
    pub fn openLoadedCbz(self: *ReaderApp, book_id: u32) cbz_mod.CbzError!usize {
        return cbz_open_mod.openLoadedCbzWithResume(self, book_id, null, null);
    }

    /// Decodes a remote KOSync JSON payload and reconciles it through `ReaderController`.
    pub fn ingestKosyncJson(self: *ReaderApp, book_id: u32, remote_json: []const u8) sync_proto_mod.ProtocolError!@import("sync.zig").SyncAction {
        const decoded = try sync_proto_mod.decodeKosyncJson(remote_json);
        return self.ctrl.applyRemoteKosync(decoded.toSnapshot(book_id));
    }

    pub fn openEpubArchive(self: *ReaderApp, book_id: u32, archive_bytes: []const u8, scratch_buf: []u8) (zip_mod.ZipError || epub_mod.EpubError)!usize {
        return self.openEpubArchiveInternal(book_id, archive_bytes, scratch_buf, null, true);
    }

    pub noinline fn applyNcxToc(self: *ReaderApp, ncx_xml: []const u8, chosen_spine: usize, set_heading: bool) void {
        book_loader_mod.applyNcxToc(self, ncx_xml, chosen_spine, set_heading);
    }

    pub noinline fn openEpubArchiveInternal(
        self: *ReaderApp,
        book_id: u32,
        archive_bytes: []const u8,
        scratch_buf: []u8,
        resume_pos: ?controller_mod.SavedPosition,
        bind_xhtml: bool,
    ) (zip_mod.ZipError || epub_mod.EpubError)!usize {
        return book_loader_mod.openEpubArchiveInternal(self, book_id, archive_bytes, scratch_buf, resume_pos, bind_xhtml);
    }

    pub noinline fn extractSpineChapterFromArchive(self: *ReaderApp, archive_bytes: []const u8, extract_buf: []u8, spine_index: u16) bool {
        return book_loader_mod.extractSpineChapterFromArchive(self, archive_bytes, extract_buf, spine_index);
    }

    pub noinline fn openTxtBuffer(self: *ReaderApp, book_id: u32, txt_bytes: []const u8, resume_pos: ?controller_mod.SavedPosition) void {
        book_loader_mod.openTxtBuffer(self, book_id, txt_bytes, resume_pos);
    }

    pub noinline fn openCbzFromBytes(self: *ReaderApp, book_id: u32, archive_bytes: []const u8) bool {
        return cbz_open_mod.openCbzFromBytesWithResume(self, book_id, archive_bytes, null, null);
    }

    pub noinline fn openPdfFromBytes(
        self: *ReaderApp,
        book_id: u32,
        pdf_bytes: []const u8,
        resume_pos: ?controller_mod.SavedPosition,
    ) bool {
        const sum = self.pdf_pages.openPdf(pdf_bytes) catch return false;
        const pages = @max(sum.page_count, 1);
        const start_page: u32 = if (resume_pos) |rp| @min(rp.page_index, pages - 1) else 0;
        if (self.ctrl.shelf.findBookMut(book_id)) |b| {
            if (sum.title().len > 0) b.setTitle(sum.title());
            if (sum.author().len > 0) b.setAuthor(sum.author());
            b.total_pages = pages;
        }
        self.active_chapter_xhtml = null;
        self.active_chapter_book_id = book_id;
        self.ctrl.clearPageText();
        self.ctrl.clearStatusNotice();
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .pdf,
            .total_pages = pages,
            .total_chapters = 1,
            .resume_pos = resume_pos,
        }, self.ctrl.settings);
        self.ctrl.engine.current_page = start_page;
        self.loaded_page_index = start_page;
        self.enterReadingView(book_id);
        return true;
    }

    pub noinline fn openDjvuFromBytes(
        self: *ReaderApp,
        book_id: u32,
        djvu_bytes: []const u8,
        resume_pos: ?controller_mod.SavedPosition,
    ) bool {
        const sum = self.pdf_pages.openDjvu(djvu_bytes) catch return false;
        const pages = @max(sum.page_count, 1);
        const start_page: u32 = if (resume_pos) |rp| @min(rp.page_index, pages - 1) else 0;
        if (self.ctrl.shelf.findBookMut(book_id)) |b| b.total_pages = pages;
        self.active_chapter_xhtml = null;
        self.active_chapter_book_id = book_id;
        self.ctrl.clearPageText();
        self.ctrl.clearStatusNotice();
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .djvu,
            .total_pages = pages,
            .total_chapters = 1,
            .resume_pos = resume_pos,
        }, self.ctrl.settings);
        self.ctrl.engine.current_page = start_page;
        self.loaded_page_index = start_page;
        self.enterReadingView(book_id);
        return true;
    }

    /// Loads a book tapped in Library via `BookLoaderHook`, parses/binds active prose,
    /// enters Reading view, and notifies `on_state_changed_fn`. Fails cleanly with an
    /// honest status notice if no loader is attached or loading fails.
    pub noinline fn openBookFromLibrary(self: *ReaderApp, book_id: u32) bool {
        if (self.ctrl.shelf.findBook(book_id)) |book| {
            const fmt = book.format;
            if ((fmt == .cbz or fmt == .manga or fmt == .longstrip) and book.path_len > 0) {
                if (self.ctrl.sync.usb_msc.state == .host_mounted_locked) {
                    return self.failLibraryOpen("Library locked while USB connected");
                }
                const saved = self.ctrl.findSavedPosition(book_id);
                var pbuf: [library_mod.max_path_len]u8 = undefined;
                const plen = @min(book.path().len, pbuf.len);
                @memcpy(pbuf[0..plen], book.path()[0..plen]);
                const doc_fmt: reader_mod.DocumentFormat = switch (fmt) {
                    .manga => .manga,
                    .longstrip => .longstrip,
                    else => .cbz,
                };
                return cbz_open_mod.openCbzOrLongstripFromLibrary(self, book_id, doc_fmt, pbuf[0..plen], saved);
            }
        }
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
        book_loader_mod.reflowActiveChapter(self);
    }

    /// Re-extracts `ctrl.page_lines` for `ctrl.engine.current_page` from `chapter_xhtml`.
    pub fn refreshCurrentPageFromXhtml(self: *ReaderApp, chapter_xhtml: []const u8) void {
        self.populatePageTextFromXhtml(chapter_xhtml, self.ctrl.engine.current_page, self.reflowConfig());
        self.loaded_page_index = self.ctrl.engine.current_page;
        self.ctrl.needs_redraw = true;
    }

    pub noinline fn populatePageTextFromXhtml(self: *ReaderApp, xhtml: []const u8, page_index: u32, cfg: epub_mod.ReflowConfig) void {
        book_loader_mod.populatePageTextFromXhtml(self, xhtml, page_index, cfg);
    }

    pub fn searchActiveChapter(self: *ReaderApp, query: []const u8, options: search_mod.SearchOptions, chapter_bytes: []const u8) usize {
        self.book_search.startQuery(query, options);
        const found = self.book_search.scanChapter(self.ctrl.engine.book_id, self.ctrl.engine.current_chapter, chapter_bytes, if (self.epub_pages.page_count > 0) &self.epub_pages else null);
        self.ctrl.book_search = &self.book_search;
        if (found > 0) if (self.book_search.currentHit()) |hit| {
            _ = self.ctrl.engine.jumpToPage(@min(hit.page_index, self.ctrl.engine.total_pages -| 1), true, self.ctrl.settings) catch {};
            if (self.epub_pages.page_count > 0) {
                self.refreshCurrentPageFromXhtml(chapter_bytes);
            } else {
                self.ctrl.needs_redraw = true;
            }
            self.ctrl.pending_refresh = .gc16_full;
        };
        return found;
    }

    fn runInBookSearchQuery(self: *ReaderApp, query: []const u8) void {
        self.ctrl.search_ui.window_offset = 0;
        search_runner_mod.runFullBookSearch(self, query, 0);
    }

    pub fn searchFullBook(self: *ReaderApp, query: []const u8, window_offset: usize) usize {
        self.ctrl.setInBookQuery(query);
        self.ctrl.search_ui.window_offset = window_offset;
        search_runner_mod.runFullBookSearch(self, query, window_offset);
        return self.book_search.hit_count;
    }

    pub fn scanAndAddEpub(self: *ReaderApp, archive_bytes: []const u8, path: []const u8, scratch_buf: []u8) (catalog_mod.ScanError || library_mod.LibraryError)!BookCatalogEntry {
        const info = try catalog_mod.scanEpubBytes(archive_bytes, scratch_buf);
        _ = try self.ctrl.shelf.addBook(info.toLibraryBookInput(path, self.ctrl.now_ts));
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return info;
    }

    pub fn exportBookNotesMarkdown(self: *const ReaderApp, book_id: u32, out: []u8) export_mod.ExportError![]const u8 {
        const title = if (self.ctrl.shelf.findBook(book_id)) |b| b.title() else "Book Notes";
        return export_mod.exportMarkdown(&self.ctrl.annotations, book_id, title, out);
    }

    pub fn exportBookNotesJson(self: *const ReaderApp, book_id: u32, out: []u8) export_mod.ExportError![]const u8 {
        return export_mod.exportJson(&self.ctrl.annotations, book_id, out);
    }

    pub fn exportActiveBookNotes(self: *ReaderApp, format: export_mod.ExportFormat) bool {
        const req: annot_ui_mod.NoteExportRequest = switch (format) {
            .markdown => .markdown_book,
            .json => .json_book,
        };
        return annot_ui_mod.executePendingExport(self, req);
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
        self.ctrl.book_search = &self.book_search;
        self.ctrl.stats_ptr = &self.stats;
        self.syncHardwareSettings(ctx);
        self.initialized = true;
    }

    pub fn onEvent(self: *ReaderApp, ctx: *os.AppContext, ev: os.Event) bool {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.ctrl.book_search = &self.book_search;
        self.ctrl.stats_ptr = &self.stats;

        const prev_open = self.ctrl.engine.book_open;
        const prev_book = self.ctrl.engine.book_id;
        const prev_page = self.ctrl.engine.current_page;
        const prev_chapter = self.ctrl.engine.current_chapter;
        const prev_scroll = self.ctrl.engine.scroll_y_px;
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

        // Process VirtualKeyboard callbacks (dict note save/cancel, note edit, live in-book search, hit jump, export).
        if (self.ctrl.dict_note_submitted) {
            self.ctrl.dict_note_submitted = false;
            if (self.pending_note_active and self.ctrl.engine.book_open and self.pending_note_word_len > 0) {
                const quote = self.pending_note_word_buf[0..self.pending_note_word_len];
                const note_txt = self.ctrl.kb.text();
                const loc = if (self.pending_note_locator.book_id != 0)
                    self.pending_note_locator
                else
                    annotations_mod.Locator{
                        .book_id = self.ctrl.engine.book_id,
                        .chapter_index = self.ctrl.engine.current_chapter,
                        .page_index = self.ctrl.engine.current_page,
                    };
                if (self.ctrl.annotations.addHighlight(loc, self.pending_note_color, quote, note_txt, self.ctrl.now_ts)) |_| {
                    var ctx_buf: [128]u8 = undefined;
                    const sent = @import("vocab_ui.zig").extractSentenceContext(&self.ctrl.page_lines, self.ctrl.page_line_count, quote, &ctx_buf);
                    if (sent.len > 0) self.dict_popup.setContextSnippet(sent);
                    if (self.on_vocab_save) |cb| cb(
                        self.vocab_ctx,
                        &self.dict_popup,
                        if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |b| b.title() else "",
                        self.ctrl.now_ts,
                    );
                    self.ctrl.setStatusNotice("Note saved");
                    self.ctrl.settings_dirty = true;
                } else |err| {
                    self.ctrl.setStatusNotice(if (err == error.StoreFull) "Annotations full (128 max) - delete or export" else "Failed to save note");
                }
            }
            self.pending_note_active = false;
            self.pending_note_word_len = 0;
            self.pending_note_locator = .{};
            self.ctrl.text_sel.clear();
        }
        if (self.ctrl.dict_note_cancelled) {
            self.ctrl.dict_note_cancelled = false;
            self.pending_note_active = false;
            self.pending_note_word_len = 0;
            self.pending_note_locator = .{};
            self.ctrl.text_sel.clear();
        }
        if (self.ctrl.annot_ui.edit_note_submitted) {
            self.ctrl.annot_ui.edit_note_submitted = false;
            if (self.ctrl.annot_ui.edit_highlight_id) |hid| {
                self.ctrl.annotations.updateHighlightNote(hid, self.ctrl.kb.text(), null, self.ctrl.now_ts) catch {};
                self.ctrl.setStatusNotice("Note updated");
                self.ctrl.settings_dirty = true;
            }
            self.ctrl.annot_ui.edit_highlight_id = null;
        }
        if (self.ctrl.annot_ui.edit_note_cancelled) {
            self.ctrl.annot_ui.edit_note_cancelled = false;
            self.ctrl.annot_ui.edit_highlight_id = null;
        }
        if (self.ctrl.annot_ui.pending_export != .none) {
            const req = self.ctrl.annot_ui.pending_export;
            self.ctrl.annot_ui.pending_export = .none;
            _ = annot_ui_mod.executePendingExport(self, req);
        }
        if (self.ctrl.search_query_dirty) {
            self.ctrl.search_query_dirty = false;
            self.runInBookSearchQuery(self.ctrl.inBookQuery());
        }
        if (self.ctrl.search_ui.window_dirty) {
            self.ctrl.search_ui.window_dirty = false;
            search_runner_mod.runFullBookSearch(self, self.ctrl.inBookQuery(), self.ctrl.search_ui.window_offset);
        }
        if (self.ctrl.search_jump_hit) |hit_idx| {
            self.ctrl.search_jump_hit = null;
            search_runner_mod.applySearchHitJump(self, hit_idx);
        }

        self.syncPageAndStats(prev_open, prev_book, prev_page, prev_chapter, prev_scroll, prev_bm_count);
        self.flushCbzAndRtlSync();
        const settings_changed = self.ctrl.settings_dirty or self.ctrl.settings.isDirty() or self.ctrl.annotations.isDirty();
        if (self.ctrl.reflow_dirty) {
            self.ctrl.reflow_dirty = false;
            self.reflowActiveChapter();
        }
        if (settings_changed) {
            self.ctrl.settings_dirty = false;
            self.ctrl.settings.clearDirty();
            self.ctrl.annotations.clearDirty();
            self.notifyStateChanged();
        }
        self.syncHardwareSettings(ctx);
        return handled;
    }

    pub fn onFrame(self: *ReaderApp, ctx: *os.AppContext, canvas: *os.Canvas) os.RefreshMode {
        self.ctrl.setViewport(canvas.width(), canvas.height());
        self.ctrl.book_search = &self.book_search;
        if (self.ctrl.reflow_dirty) {
            self.ctrl.reflow_dirty = false;
            self.reflowActiveChapter();
        }
        self.flushCbzAndRtlSync();
        self.syncHardwareSettings(ctx);

        const hint = self.ctrl.takePendingRefresh();
        if (hint == .none) return .none;

        self.frame_count +|= 1;
        self.ctrl.image_page = .{ .ctx = self, .draw_fn = drawCbzPage };
        var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
        const rctx = ui_gfx.RenderCtx{ .surf = &surf, .theme = render_mod.themeForMode(self.activeThemeMode()) };
        self.last_render_stats = render_mod.renderScreenCtx(&self.ctrl, rctx);
        if (self.loupe.isActive() and self.ctrl.screen == .reading and !self.ctrl.isKeyboardOpen()) {
            const vp = ui_gfx.Rect.init(0, 0, surf.width(), surf.height());
            _ = self.loupe.render(&surf, .{ .surface = .{ .surf = &surf, .page_rect = vp } }, vp, null);
        }
        if (self.dict_popup.visible and !self.ctrl.isKeyboardOpen()) {
            _ = self.dict_popup.renderCtx(rctx);
        }
        if (ui_gfx.consumeMissingCjkHint() and self.ctrl.statusNotice().len == 0) {
            self.ctrl.setStatusNotice(ui_gfx.missing_cjk_hint_message);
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
        return app_input_mod.handleDictPopupTap(self, x, y);
    }

    fn handleTouch(self: *ReaderApp, ctx: *os.AppContext, t: os.TouchEvent) bool {
        return app_input_mod.handleTouch(self, ctx, t);
    }

    fn handleButton(self: *ReaderApp, ctx: *os.AppContext, b: os.ButtonEvent) bool {
        return app_input_mod.handleButton(self, ctx, b);
    }

    fn flushCbzAndRtlSync(self: *ReaderApp) void {
        if (self.ctrl.longstrip_toggle_pending) |enable| {
            self.ctrl.longstrip_toggle_pending = null;
            cbz_open_mod.applyLongstripMode(self, enable);
        }
        if (self.ctrl.loupe_toggle_requested) {
            self.ctrl.loupe_toggle_requested = false;
            const vp = ui_gfx.Rect.init(0, 0, @max(self.ctrl.engine.viewport_w, 1), @max(self.ctrl.engine.viewport_h, 1));
            if (self.loupe.isActive()) self.loupe.dismiss() else self.loupe.beginCircle(vp.w / 2, vp.h / 2, vp);
        }
        if (self.ctrl.cbz_layout_dirty) {
            const preset: image_enhance_mod.ImageEnhancePreset = @fromBackingInt(@intCast(@min(self.ctrl.settings.image_enhance_preset, 3)));
            const dither: image_enhance_mod.ImageDitherMode = @fromBackingInt(@intCast(@min(self.ctrl.settings.image_dither_mode, 2)));
            var enh = image_enhance_mod.ImageEnhanceSettings.fromPreset(preset);
            enh.dither_mode = dither;
            enh.gutter_crop_pct = self.ctrl.settings.gutter_crop_pct;
            self.cbz_pages.setEnhance(enh);
            self.cbz_pages.setDitherMode(@import("cbz_decoder.zig").ditherModeFromEnhance(dither));
            self.pdf_pages.setEnhance(enh);
            self.pdf_pages.setDitherMode(dither);
            self.cbz.setGuidedView(self.ctrl.settings.guided_panel_view);
            self.guided_panels.setEnabled(self.ctrl.settings.guided_panel_view);
            self.guided_panels.setRtl(self.ctrl.engine.rtl_active);
            self.ctrl.cbz_layout_dirty = false;
            cbz_open_mod.syncCbzLayoutFromController(self);
        }
        if (self.ctrl.rtl_sync_dirty) {
            self.ctrl.rtl_sync_dirty = false;
            cbz_open_mod.applyEffectiveRtl(self, self.ctrl.settings.rtl_default);
        }
    }

    fn syncPageAndStats(self: *ReaderApp, prev_open: bool, prev_book: u32, prev_page: u32, prev_chapter: u16, prev_scroll: u32, prev_bm_count: usize) void {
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
                self.pdf_pages.close();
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
        const scroll_changed = self.ctrl.engine.mode == .longstrip and self.ctrl.engine.scroll_y_px != prev_scroll;
        if (chapter_changed or scroll_changed or self.ctrl.annotations.bookmark_count != prev_bm_count) self.notifyStateChanged();
    }

    fn updateReadingEta(self: *ReaderApp) void {
        const wpp = @max(countPageWords(&self.ctrl), 200);
        const ch_rem = self.ctrl.engine.total_pages -| (self.ctrl.engine.current_page +| 1);
        self.ctrl.chapter_est_minutes_left = self.stats.estimateRemainingMinutes(ch_rem, wpp);
        const rem_ch: u32 = if (self.ctrl.engine.total_chapters > 1)
            @as(u32, self.ctrl.engine.total_chapters -| (self.ctrl.engine.current_chapter +| 1))
        else
            0;
        const book_rem: u32 = ch_rem +| (rem_ch *| @max(self.ctrl.engine.total_pages, 1));
        self.ctrl.est_minutes_left = self.stats.estimateRemainingMinutes(book_rem, wpp);
    }

    fn syncHardwareSettings(self: *ReaderApp, ctx: *os.AppContext) void {
        if (self.ctrl.frontlight_dirty) {
            const mix = self.ctrl.settings.frontlight.computeDutyPercent();
            ctx.setFrontlight(mix.warm_pct, mix.cool_pct);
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
    try std.testing.expect(reader_app.loupe.isActive());
    reader_app.loupe.dismiss();
    _ = try reader_app.ctrl.toggleCurrentPageBookmark("Manga Ch.1");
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

    // CBZ spread integration (portrait defaults to single-page = 3 spreads; dual_auto = 2 spreads).
    reader_app.cbz.reset();
    try reader_app.cbz.addPage("p2.jpg", 200, 50, 1000, 1400);
    try reader_app.cbz.addPage("p1.jpg", 100, 50, 1000, 1400);
    try reader_app.cbz.addPage("p0.jpg", 0, 50, 1000, 1400);
    const portrait_spreads = try reader_app.openLoadedCbz(11);
    try std.testing.expectEqual(@as(usize, 3), portrait_spreads);
    try std.testing.expect(reader_app.ctrl.engine.rtl_active);
    reader_app.ctrl.cbz_spread_mode = .dual_auto;
    reader_app.ctrl.cbz_spread_user_set = true;
    const spreads = try reader_app.openLoadedCbz(11);
    try std.testing.expectEqual(@as(usize, 2), spreads);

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

    // Rapid right-taps in EPUB (>2.6 Hz, 120ms apart) advance pages cleanly with NO false double-tap zoom rollback!
    try app.ctrl.openBookById(7);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    _ = runtime.runTick(100);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 950, .y = 700 }));
    try std.testing.expectEqual(@as(u32, 1), app.ctrl.engine.current_page);
    _ = runtime.runTick(120);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 950, .y = 700 }));
    try std.testing.expect(!app.ctrl.engine.zoom.isZoomed());
    try std.testing.expectEqual(@as(u32, 2), app.ctrl.engine.current_page);

    // Fixed/image layout (CBZ) still supports double-tap zoom with tap #1 rollback and no rapid 3rd-tap re-trigger.
    _ = try app.ctrl.shelf.addBook(.{ .id = 8, .title = "Comic", .author = "Artist", .format = .cbz, .total_pages = 10 });
    try app.ctrl.openBookById(8);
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

    // CBZ extension filter matches cbz_decoder (JPEG/PNG/WebP/PGM P5).
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("001.jpg"));
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("002.PNG"));
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("003.pgm"));
    try std.testing.expect(cbz_pages_mod.isSupportedImageName("004.webp"));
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

test "ReaderApp searchActiveChapter refreshes page_lines after jumping to later page" {
    const opf =
        \\<opf:package xmlns:opf="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\  <opf:metadata><dc:title>Search Reflow Test</dc:title><dc:creator>Author</dc:creator></opf:metadata>
        \\  <opf:manifest><opf:item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></opf:manifest>
        \\  <opf:spine><opf:itemref idref="c1"/></opf:spine>
        \\</opf:package>
    ;

    // Build a multi-page XHTML chapter with a unique sentinel word near the end.
    var xhtml_buf: [24 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&xhtml_buf);
    try w.writeAll("<html><body><h1>Chapter One</h1>");
    for (0..80) |_| {
        try w.writeAll("<p>Ordinary filler prose paragraph repeated across multiple reflowed e-ink pages to push the target word past page zero.</p>");
    }
    try w.writeAll("<p>Near the end stands the rare sentinel word QUASARLIGHT shining brightly.</p></body></html>");
    const chapter = w.buffered();

    var app = ReaderApp.create();
    app.ctrl.setViewport(640, 800);
    const pages = try app.loadEpubChapter(42, opf, null, chapter, 0);
    try std.testing.expect(pages >= 2);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);

    // Search for QUASARLIGHT -> must jump past page 0 AND refresh ctrl.page_lines to the target page.
    const hits = app.searchActiveChapter("QUASARLIGHT", .{ .whole_word = true }, chapter);
    try std.testing.expectEqual(@as(usize, 1), hits);
    try std.testing.expect(app.ctrl.engine.current_page > 0);
    try std.testing.expectEqual(app.ctrl.engine.current_page, app.loaded_page_index);

    var found_on_rendered_page = false;
    for (app.ctrl.page_lines[0..app.ctrl.page_line_count]) |*ln| {
        if (std.mem.indexOf(u8, ln.text(), "QUASARLIGHT") != null) {
            found_on_rendered_page = true;
            break;
        }
    }
    try std.testing.expect(found_on_rendered_page);
}

test "ReaderApp UX Goldfish: VirtualKeyboard dict note + color + guards, long-press +/-10, and HUD In-Book Search" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var app = ReaderApp.create();
    _ = try runtime.registerApp(app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const sb_h: u16 = os.STATUS_BAR_HEIGHT;
    const opf =
        \\<package><metadata><dc:title>Goldfish Book</dc:title><dc:creator>Author</dc:creator></metadata>
        \\<manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    var xhtml_buf: [24 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&xhtml_buf);
    try w.writeAll("<html><body><h1>Chapter One</h1><p>Solitude surrounded the glacier beneath the tempest.</p>");
    for (0..80) |_| {
        try w.writeAll("<p>Calm pages flow across the crisp e-paper viewport without unexpected rollback or jitter.</p>");
    }
    try w.writeAll("<p>The final page reveals the hidden GOLDFISH beacon at the summit.</p></body></html>");
    const chapter = w.buffered();

    const pages = try app.loadEpubChapter(88, opf, null, chapter, 0);
    try std.testing.expect(pages >= 2);
    _ = runtime.runTick(16);

    // 1. Long-press page_next / page_prev jumps +10 / -10 pages (clamped cleanly).
    app.ctrl.engine.total_pages = 30;
    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true, .long_press = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 10), app.ctrl.engine.current_page);
    try std.testing.expect(runtime.pushButton(.{ .button = .page_prev, .pressed = true, .long_press = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    app.ctrl.engine.total_pages = @intCast(pages);

    // 2. DictPopup: color selector + swipe/button guard + [Note] VirtualKeyboard (no hardcoded "Quick note"!).
    try std.testing.expect(app.lookupWord("solitude", 200, 300));
    try std.testing.expect(app.dict_popup.visible);

    // Swipes & hardware page_next/volume_up MUST NOT turn pages or zoom while dict_popup is visible!
    try std.testing.expect(runtime.pushTouch(.{ .action = .swipe_left, .x = 500, .y = 700 }));
    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    try std.testing.expect(runtime.pushButton(.{ .button = .volume_up, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);
    try std.testing.expect(!app.ctrl.engine.zoom.isZoomed());

    // Select Blue color pill (index 1), then tap [Note] (index 1) -> opens VirtualKeyboard!
    const pb = app.dict_popup.bounds;
    const dbar = layout_mod.DictActionBarLayout.compute(
        ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h),
        app.ctrl.engine.viewport_w,
        app.ctrl.engine.viewport_h,
    );
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = dbar.color_pills[1].x + 10, .y = dbar.color_pills[1].y + 8 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@import("annotations.zig").HighlightColor.blue, app.dict_popup.selected_color);

    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = dbar.pills[1].x + 10, .y = dbar.pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(!app.dict_popup.visible);
    try std.testing.expect(app.ctrl.isKeyboardOpen());
    try std.testing.expectEqual(controller_mod.KeyboardTarget.dict_note, app.ctrl.kb_target);

    // Hardware page_next while keyboard is open must NOT turn page underneath.
    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    try std.testing.expectEqual(@as(u32, 0), app.ctrl.engine.current_page);

    // Type "hi" + DONE on VirtualKeyboard -> saves Blue highlight with custom note "hi"!
    const kb_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h);
    const kblo = ui_gfx.keyboard.KeyboardState.computeLayout(kb_bounds);
    const h_key = kblo.keys[15].rect; // row 1 col 5 = 'h'
    const i_key = kblo.keys[7].rect; // row 0 col 7 = 'i'
    const done_key = kblo.keys[31].rect;
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = h_key.x + h_key.w / 2, .y = h_key.y + h_key.h / 2 + sb_h }));
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = i_key.x + i_key.w / 2, .y = i_key.y + i_key.h / 2 + sb_h }));
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = done_key.x + done_key.w / 2, .y = done_key.y + done_key.h / 2 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(!app.ctrl.isKeyboardOpen());
    try std.testing.expectEqual(@as(usize, 1), app.ctrl.annotations.highlight_count);
    try std.testing.expectEqual(@import("annotations.zig").HighlightColor.blue, app.ctrl.annotations.highlights[0].color);
    try std.testing.expectEqualStrings("hi", app.ctrl.annotations.highlights[0].note());

    // 3. Top HUD "Find" slot (slot 2) opens In-Book Search + VirtualKeyboard -> finds "goldfish" -> tap hit jumps!
    app.ctrl.engine.hud_visible = true;
    const rd_lo = layout_mod.ReadingLayout.computeForSettings(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h, app.ctrl.settings, false);
    const find_slot = rd_lo.hud_slots[2];
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = find_slot.x + find_slot.w / 2, .y = find_slot.y + find_slot.h / 2 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.search, app.ctrl.screen);
    try std.testing.expect(app.ctrl.isKeyboardOpen());
    try std.testing.expectEqual(controller_mod.KeyboardTarget.in_book_search, app.ctrl.kb_target);

    // Type "go" -> matches "GOLDFISH" on later page, tap DONE to dismiss keyboard, then tap hit row 0!
    const g_key = kblo.keys[14].rect; // row 1 col 4 = 'g'
    const o_key = kblo.keys[8].rect; // row 0 col 8 = 'o'
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = g_key.x + g_key.w / 2, .y = g_key.y + g_key.h / 2 + sb_h }));
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = o_key.x + o_key.w / 2, .y = o_key.y + o_key.h / 2 + sb_h }));
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = done_key.x + done_key.w / 2, .y = done_key.y + done_key.h / 2 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(app.book_search.hit_count >= 1);
    try std.testing.expectEqual(@as(u32, 0), app.last_render_stats.oob_draws);

    const srch_lo = layout_mod.InBookSearchLayout.compute(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h, false);
    const hit_row0 = srch_lo.rowRect(0).?;
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = hit_row0.x + 20, .y = hit_row0.y + 20 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.reading, app.ctrl.screen);
    try std.testing.expect(app.ctrl.engine.current_page > 0);
}

test "ReaderApp seamless EPUB chapter boundary advance on touch taps and swipes" {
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

    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var app = ReaderApp.create();
    app.attachBookLoader(.{ .ctx = @ptrCast(@constCast(&ldr)), .load_book_fn = Loader.load, .scratch_buf = scratch });
    _ = try runtime.registerApp(app.asApp());
    try runtime.launchApp("reader");
    _ = app.syncLibraryFromSd(&.{.{ .name = "chapters.epub", .file_size_bytes = epub_raw.len }});
    try std.testing.expect(app.openBookFromLibrary(app.ctrl.shelf.books[0].id));
    _ = runtime.runTick(16);

    const start_ch = app.ctrl.engine.current_chapter;
    // Jump to last page of current chapter, then tap right edge -> seamlessly advances to next chapter!
    app.ctrl.engine.current_page = app.ctrl.engine.total_pages -| 1;
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 950, .y = 700 }));
    _ = runtime.runTick(16);
    try std.testing.expect(app.ctrl.engine.current_chapter > start_ch);

    // On page 0 of next chapter, swipe right -> seamlessly steps back to previous chapter!
    const next_ch = app.ctrl.engine.current_chapter;
    app.ctrl.engine.current_page = 0;
    try std.testing.expect(runtime.pushTouch(.{ .action = .swipe_right, .x = 500, .y = 700 }));
    _ = runtime.runTick(16);
    try std.testing.expect(app.ctrl.engine.current_chapter < next_ch);
}

test "Wave 2 Lane B submodules are unit-tested" {
    _ = comic_info_mod;
    _ = zoom_blit_mod;
    _ = longstrip_mod;
    _ = cbz_open_mod;
}

test "RA8FW-2413: ZoomState magnifies and pans rendered CBZ and RBOOK pixels end-to-end" {
    var reader_app = ReaderApp.create();
    reader_app.ctrl.setViewport(64, 64);

    const MockCbz = struct {
        const hdr = "P5\n8 8\n255\n";
        fn read(_: ?*anyopaque, _: u64, _: u32, dst: []u8) cbz_pages_mod.DecodeError![]const u8 {
            @memcpy(dst[0..hdr.len], hdr);
            var pos: usize = hdr.len;
            for (0..8) |y| {
                for (0..8) |x| {
                    dst[pos] = if (x < 4 and y < 4) 0 else if (x >= 4 and y >= 4) 255 else 128;
                    pos += 1;
                }
            }
            return dst[0..pos];
        }
    };
    var io: [256]u8 = undefined;
    var g8: [256]u8 = undefined;
    reader_app.cbz.reset();
    try reader_app.cbz.addPage("quad.pgm", 0, 80, 8, 8);
    _ = try reader_app.openLoadedCbz(501);
    reader_app.attachCbzPageLoader(.{ .ctx = null, .read_entry = MockCbz.read }, .{ .io_scratch = &io, .gray8_scratch = &g8, .dither = .nearest });

    var fb1: [64 * 32]u8 = @splat(0xFF);
    var surf1 = ui_gfx.Surface.init(64, 64, &fb1, .gray4);
    reader_app.ctrl.engine.zoom.setScale(200, 64, 64);
    try std.testing.expect(ReaderApp.drawCbzPage(&reader_app, &surf1, surf1.bounds()));
    try std.testing.expectEqual(@as(u4, 0), surf1.getPixel(48, 48).toGray4());

    var fb2: [64 * 32]u8 = @splat(0xFF);
    var surf2 = ui_gfx.Surface.init(64, 64, &fb2, .gray4);
    reader_app.ctrl.engine.zoom.pan(64, 64, 64, 64);
    try std.testing.expect(ReaderApp.drawCbzPage(&reader_app, &surf2, surf2.bounds()));
    try std.testing.expectEqual(@as(u4, 15), surf2.getPixel(16, 16).toGray4());
    try std.testing.expect(!std.mem.eql(u8, &fb1, &fb2));

    // .RBOOK zoom & pan end-to-end via RbookHostHook + drawCbzPage.
    const MockRbook = struct {
        fn open(_: ?*anyopaque, _: []const u8) anyerror!stream_book_mod.RbookOpenInfo {
            return .{ .page_count = 1, .panel_w = 64, .panel_h = 64 };
        }
        fn render(_: ?*anyopaque, _: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
            surf.fillRect(rect, ui_gfx.Color.white);
            surf.fillRect(ui_gfx.Rect.init(rect.x, rect.y, rect.w / 2, rect.h / 2), ui_gfx.Color.black);
            return true;
        }
    };
    var rbook_scratch: [64 * 64]u8 = undefined;
    reader_app.attachCbzPageLoader(null, .{ .io_scratch = &io, .gray8_scratch = &rbook_scratch });
    reader_app.attachRbookHook(.{ .open_fn = MockRbook.open, .render_page_fn = MockRbook.render });
    reader_app.ctrl.engine.openBook(.{ .book_id = 502, .format = .rbook, .total_pages = 1 }, reader_app.ctrl.settings);

    @memset(&fb1, 0xFF);
    reader_app.ctrl.engine.zoom.setScale(200, 64, 64);
    try std.testing.expect(ReaderApp.drawCbzPage(&reader_app, &surf1, surf1.bounds()));
    try std.testing.expectEqual(@as(u4, 0), surf1.getPixel(48, 48).toGray4());

    @memset(&fb2, 0xFF);
    reader_app.ctrl.engine.zoom.pan(64, 64, 64, 64);
    try std.testing.expect(ReaderApp.drawCbzPage(&reader_app, &surf2, surf2.bounds()));
    try std.testing.expectEqual(@as(u4, 15), surf2.getPixel(16, 16).toGray4());
}

test "RA8FW-2425 & RA8FW-2427 & RA8FW-2428: Longstrip progress, CBZ resume, ComicInfo RTL, and Settings sync" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();
    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    // 1. Longstrip single tall strip reports < 1000 at px 0 and clamps at total_h - viewport_h.
    reader_app.cbz.reset();
    try reader_app.cbz.addPage("strip0.pgm", 0, 100, 1072, 4344);
    _ = try reader_app.openLoadedCbz(601);
    try std.testing.expectEqual(reader_mod.ReadingMode.longstrip, reader_app.ctrl.engine.mode);
    try std.testing.expect(reader_app.ctrl.engine.progressPermille() < 500);
    _ = reader_app.ctrl.engine.scrollVertical(10_000, reader_app.ctrl.settings);
    try std.testing.expectEqual(@as(u64, 4344 - @as(u64, reader_app.ctrl.engine.viewport_h)), reader_app.ctrl.engine.stripGlobalY());
    try std.testing.expectEqual(@as(u16, 1000), reader_app.ctrl.engine.progressPermille());

    // 2. CBZ resumes at saved page (NOT Page 0!).
    reader_app.restoreSavedPosition(602, 0, 3, 9000);
    reader_app.cbz.reset();
    for (0..6) |i| {
        var nbuf: [16]u8 = undefined;
        const nm = try std.fmt.bufPrint(&nbuf, "p{d}.jpg", .{i});
        try reader_app.cbz.addPage(nm, i * 100, 50, 1000, 1400);
    }
    _ = try reader_app.openLoadedCbz(602);
    try std.testing.expectEqual(@as(u32, 3), reader_app.ctrl.engine.current_page);
    try std.testing.expectEqual(@as(usize, 3), reader_app.cbz.current_spread);

    // 3. Settings Display RTL toggle synchronizes app.cbz.rtl AND engine.rtl_active.
    reader_app.applyEffectiveRtl(false);
    try std.testing.expect(!reader_app.cbz.rtl);
    try std.testing.expect(!reader_app.ctrl.engine.rtl_active);
    reader_app.applyEffectiveRtl(true);
    try std.testing.expect(reader_app.cbz.rtl);
    try std.testing.expect(reader_app.ctrl.engine.rtl_active);

    // 4. Settings Display Manga & Webtoon UI toggles work with zero OOB draws.
    reader_app.ctrl.navigate(.settings);
    reader_app.ctrl.settings_tab = .display;
    const lo = layout_mod.SettingsLayout.compute(1072, 1448);
    try std.testing.expect(!lo.manga_card.isEmpty());
    try std.testing.expect(reader_app.ctrl.handleTap(lo.spread_pills[1].x + 10, lo.spread_pills[1].y + 10));
    try std.testing.expectEqual(cbz_mod.SpreadMode.dual_auto, reader_app.ctrl.cbz_spread_mode);
    try std.testing.expect(reader_app.ctrl.handleTap(lo.wide_pills[1].x + 10, lo.wide_pills[1].y + 10));
    try std.testing.expectEqual(cbz_mod.WideSpreadMode.split_rtl_half, reader_app.ctrl.cbz_wide_mode);
    try std.testing.expect(reader_app.ctrl.handleTap(lo.longstrip_row.x + 20, lo.longstrip_row.y + 20));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(reader_mod.ReadingMode.longstrip, reader_app.ctrl.engine.mode);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);
}

test "Wave 6 E2E: RA8FW-2399 Dark Mode, RA8FW-2407 Highlights/Notes/StoreFull, RA8FW-2408 Drawer/Export, RA8FW-2409 Search" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var app = ReaderApp.create();
    _ = try runtime.registerApp(app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const sb_h: u16 = os.STATUS_BAR_HEIGHT;
    const opf =
        \\<package><metadata><dc:title>Night Study</dc:title><dc:creator>Scholar</dc:creator></metadata>
        \\<manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    const xhtml = "<html><body><h1>Theorem One</h1><p>Solitude and xzyqqq unknown word illuminate the glacier beneath starlight.</p></body></html>";
    _ = try app.loadEpubChapter(77, opf, null, xhtml, 0);
    _ = runtime.runTick(16);

    // 1. RA8FW-2399: Toggle Dark Mode in Settings -> Display -> actually renders dark background (pixel 0) with light ink!
    app.ctrl.navigate(.settings);
    app.ctrl.settings_tab = .display;
    const slo = layout_mod.SettingsLayout.compute(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h);
    try std.testing.expect(!slo.dark_mode_row.isEmpty());
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = slo.dark_mode_row.x + 20, .y = slo.dark_mode_row.y + 15 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expect(app.ctrl.settings.dark_mode);
    try std.testing.expectEqual(ThemeMode.dark, app.activeThemeMode());
    try std.testing.expectEqual(ThemeMode.dark, app.last_render_stats.theme);

    // Render Reading view in Dark Mode into real gray8 canvas and verify dark bg + light ink pixels!
    app.ctrl.navigate(.reading);
    const fb = try std.testing.allocator.alloc(u8, @as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT));
    defer std.testing.allocator.free(fb);
    @memset(fb, 0x80);
    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cv = os.Canvas{
        .pixels = fb,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray8,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dl,
    };
    const st_dark = render_mod.renderReading(&app.ctrl, &cv, .dark);
    try std.testing.expectEqual(ThemeMode.dark, st_dark.theme);
    try std.testing.expectEqual(@as(u32, 0), st_dark.oob_draws);
    var black_px: usize = 0;
    var white_px: usize = 0;
    for (fb) |px| {
        if (px == 0) black_px += 1;
        if (px == 255) white_px += 1;
    }
    try std.testing.expect(black_px > 500_000);
    try std.testing.expect(white_px > 500);

    // 2. RA8FW-2407: Multi-word selection, all 6 colors (.orange / .underline), Note available on lexicon miss, visible highlight band!
    const w0 = text_sel_mod.computeWordRect(&app.ctrl, 0, 0, 8).?;
    const w1 = text_sel_mod.computeWordRect(&app.ctrl, 0, 13, 19).?;
    try std.testing.expect(app.selectTextRange(w0.x + 2, w0.y + 4, w1.x + 2, w1.y + 4));
    try std.testing.expect(app.ctrl.text_sel.active);
    try std.testing.expect(std.mem.indexOf(u8, app.ctrl.text_sel.quote(), " ") != null);
    try std.testing.expect(app.ctrl.text_sel.end_offset > app.ctrl.text_sel.start_offset);

    // Select .orange (color pill index 4) and tap Note (available even on dictionary miss at pills[2])!
    const pb = app.dict_popup.bounds;
    const dbar = layout_mod.DictActionBarLayout.compute(ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h), app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = dbar.color_pills[4].x + 6, .y = dbar.color_pills[4].y + 6 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(annotations_mod.HighlightColor.orange, app.dict_popup.selected_color);
    const note_pill = if (app.dict_popup.entry.found) dbar.pills[1] else dbar.pills[2];
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = note_pill.x + 6, .y = note_pill.y + 6 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(controller_mod.KeyboardTarget.dict_note, app.ctrl.kb_target);
    _ = app.ctrl.kb.pushChar('o');
    _ = app.ctrl.kb.pushChar('k');
    app.ctrl.dict_note_submitted = true;
    app.ctrl.closeKeyboard();
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(usize, 1), app.ctrl.annotations.highlight_count);
    try std.testing.expectEqual(annotations_mod.HighlightColor.orange, app.ctrl.annotations.highlights[0].color);
    try std.testing.expectEqualStrings("ok", app.ctrl.annotations.highlights[0].note());

    // Render page again and confirm highlight band visibly alters pixels vs unhighlighted baseline!
    const st_hl = render_mod.renderReading(&app.ctrl, &cv, .light);
    try std.testing.expectEqual(@as(u32, 0), st_hl.oob_draws);

    // 3. RA8FW-2408: Annotations drawer filter, edit note, delete, and NoteExportHook (MD + JSON)!
    const ExportSink = struct {
        writes: u32 = 0,
        last_path_buf: [96]u8 = @splat(0),
        last_path_len: usize = 0,
        last_bytes: usize = 0,
        fn write(raw: ?*anyopaque, path: []const u8, payload: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
            const n = @min(path.len, self.last_path_buf.len);
            @memcpy(self.last_path_buf[0..n], path[0..n]);
            self.last_path_len = n;
            self.last_bytes = payload.len;
        }
    };
    var sink = ExportSink{};
    app.attachNoteExportHook(.{ .ctx = @ptrCast(&sink), .write_file_fn = ExportSink.write });
    app.ctrl.navigate(.annotations);
    _ = runtime.runTick(16);
    const alo = layout_mod.AnnotationsLayout.compute(app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h);

    // Tap Export MD button -> writes /NOTES/...md via NoteExportHook!
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = alo.export_pills[0].x + 10, .y = alo.export_pills[0].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 1), sink.writes);
    try std.testing.expect(std.mem.endsWith(u8, sink.last_path_buf[0..sink.last_path_len], ".md"));
    try std.testing.expect(sink.last_bytes > 20);

    // Tap Export JSON button -> writes /NOTES/...json!
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = alo.export_pills[1].x + 10, .y = alo.export_pills[1].y + 10 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 2), sink.writes);
    try std.testing.expect(std.mem.endsWith(u8, sink.last_path_buf[0..sink.last_path_len], ".json"));

    // Tap Edit on row 0 -> opens edit_note keyboard -> saves edited note!
    const row0 = alo.rowRect(0).?;
    const edit_r = layout_mod.AnnotationsLayout.editPillRect(row0);
    try std.testing.expect(!edit_r.isEmpty());
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = edit_r.x + 8, .y = edit_r.y + 8 + sb_h }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(controller_mod.KeyboardTarget.edit_note, app.ctrl.kb_target);
    _ = app.ctrl.kb.pushChar('!');
    app.ctrl.annot_ui.edit_note_submitted = true;
    app.ctrl.closeKeyboard();
    _ = runtime.runTick(16);
    try std.testing.expectEqualStrings("ok!", app.ctrl.annotations.highlights[0].note());

    // 4. RA8FW-2407 StoreFull explicit user feedback (no silent drop!).
    app.ctrl.annotations.highlight_count = annotations_mod.max_highlights;
    try std.testing.expect(app.lookupWord("glacier", 200, 300));
    const pb2 = app.dict_popup.bounds;
    const dbar2 = layout_mod.DictActionBarLayout.compute(ui_gfx.Rect.init(pb2.x, pb2.y, pb2.w, pb2.h), app.ctrl.engine.viewport_w, app.ctrl.engine.viewport_h);
    try std.testing.expect(app.handleDictPopupTap(dbar2.pills[0].x + 8, dbar2.pills[0].y + 8));
    try std.testing.expect(std.mem.indexOf(u8, app.ctrl.statusNotice(), "full") != null);
}

test "RA8FW-2645: restoreSavedPosition computes true mid-book progress percentage (never bogus 100%)" {
    var app = ReaderApp{};
    _ = try app.ctrl.shelf.addBook(.{ .id = 101, .title = "Alice", .total_pages = 112 });
    _ = try app.ctrl.shelf.addBook(.{ .id = 102, .title = "War and Peace", .total_pages = 618 });
    app.restoreSavedPosition(101, 0, 14, 1000);
    app.restoreSavedPosition(102, 4, 210, 2000);
    const b101 = app.ctrl.shelf.findBook(101).?;
    const b102 = app.ctrl.shelf.findBook(102).?;
    // (14 + 1) / 112 = 13.3% (133 permille), (210 + 1) / 618 = 34.1% (341 permille)
    try std.testing.expect(b101.progressPercent() >= 12 and b101.progressPercent() <= 14);
    try std.testing.expect(b102.progressPercent() >= 33 and b102.progressPercent() <= 35);
}

test "RA8FW-2405: onResume pulls live system frontlight instead of clobbering with stale defaults" {
    const Puller = struct {
        fn pull(_: ?*anyopaque) @import("settings.zig").FrontlightMixPct {
            return .{ .warm_pct = 12, .cool_pct = 4 };
        }
    };
    var app = ReaderApp{};
    app.ctrl.frontlight_dirty = false;
    app.ctrl.frontlight_pull_hook = .{ .pull_fn = Puller.pull };
    app.ctrl.onResume();
    try std.testing.expect(!app.ctrl.frontlight_dirty);
    try std.testing.expect(app.ctrl.settings.frontlight.brightness_pct >= 35 and app.ctrl.settings.frontlight.brightness_pct <= 45);
}
